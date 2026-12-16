import test from 'node:test';
import assert from 'node:assert/strict';

let harness = {
  rooms: [],
  getAllStatesCalls: 0,
  order: [],
  closeReject: false,
};

function resetHarness() {
  harness = {
    rooms: [],
    getAllStatesCalls: 0,
    order: [],
    closeReject: false,
  };
  return harness;
}

class MockStore {
  states = {};
  destroyCount = 0;
  getAllStates() {
    harness.getAllStatesCalls += 1;
    return this.states;
  }
  subscribe(listener) {
    this.listener = listener;
    return () => {
      this.listener = undefined;
    };
  }
  destroy() {
    this.destroyCount += 1;
    this.destroyed = true;
    harness.order.push('destroy');
  }
}

class MockRoom {
  closeCount = 0;
  constructor({ streamUrl, auth, adaptor }) {
    this.streamUrl = streamUrl;
    this.auth = auth;
    this.store = adaptor;
    harness.rooms.push(this);
  }
  async join({ onStatusChange }) {
    this.status = onStatusChange;
    return { ok: true };
  }
  async close() {
    this.closeCount += 1;
    this.closed = true;
    harness.order.push('close');
    if (harness.closeReject) throw new Error('close_failed');
  }
}

const flush = async () => {
  for (let i = 0; i < 8; i++) await Promise.resolve();
};

test('shared ephemeral-channel lifecycle: stalled join, fencing, single-shot teardown ordering, and plaintext-only E2EE enforcement', async (t) => {
  t.mock.module('loro-crdt/base64', {
    namedExports: { EphemeralStore: MockStore },
  });
  t.mock.module('@loro-dev/streams-crdt/loro', {
    namedExports: {
      EphemeralStreamCrdt: MockRoom,
      EphemeralStoreAdaptor: (store) => store,
    },
  });

  const { watchMachinePresence } =
    await import('../../../../packages/cloud-runtime/src/runtime/machine-presence.ts');
  const { watchPromptSuggestions, promptSuggestionKey } =
    await import('../../../../packages/cloud-runtime/src/runtime/prompt-suggestions.ts');

  await t.test(
    'presence reconnects a stalled join, expires heartbeats and fences replaced transports and teardown',
    async (st) => {
      const h = resetHarness();
      st.mock.timers.enable({
        apis: ['setTimeout', 'setInterval', 'Date'],
        now: 100_000,
      });
      const events = [];
      const stop = watchMachinePresence(
        'w',
        async () => ({
          token: 'fixture',
          gatewayBaseUrl: 'https://example.invalid',
        }),
        (value) => events.push(value),
      );
      st.after(stop);
      await flush();
      assert.equal(events.at(-1).state, 'unknown');
      assert.equal(h.rooms.length, 1);

      st.mock.timers.tick(25_000);
      assert.equal(
        h.rooms[0].closed,
        true,
        'a permanently connecting room must be replaced',
      );
      await flush();
      assert.deepEqual(
        h.order,
        ['close', 'destroy'],
        'transport closes before WASM store.destroy()',
      );

      st.mock.timers.tick(3_000);
      await flush();
      assert.equal(h.rooms.length, 2);
      h.rooms[0].status('joined');
      assert.equal(
        events.at(-1).state,
        'unknown',
        'late old callbacks cannot make the workspace live',
      );

      const room = h.rooms[1];
      room.store.states = {
        a: {
          kind: 'machine',
          machineId: 'a',
          instanceId: 'one',
          updatedAt: Date.now(),
        },
      };
      room.status('joined');
      assert.deepEqual(events.at(-1), {
        state: 'live',
        onlineMachineIds: ['a'],
      });

      st.mock.timers.tick(90_000);
      assert.deepEqual(
        events.at(-1),
        { state: 'live', onlineMachineIds: [] },
        'registration and old heartbeats cannot keep a machine online',
      );

      room.status('reconnecting');
      assert.equal(
        events.at(-1).state,
        'unknown',
        'network uncertainty is not a machine-offline observation',
      );
      st.mock.timers.tick(25_000);
      assert.equal(
        room.closed,
        true,
        'reconnecting after an earlier successful join also has a deadline',
      );
      stop();
      stop();
      await flush();
      assert.equal(
        room.closeCount,
        1,
        'repeated stop/reconnect must not double-close or double-free WASM store',
      );
      assert.equal(room.store.destroyCount, 1);

      st.mock.timers.tick(60_000);
      await flush();
      assert.equal(
        h.rooms.length,
        2,
        'suspension/logout cancels pending reconnects',
      );
      room.status('joined');
      assert.equal(events.at(-1).state, 'unknown');
    },
  );

  await t.test(
    'grant failure after an active room never double-closes or double-destroys the prior store',
    async (st) => {
      const h = resetHarness();
      st.mock.timers.enable({
        apis: ['setTimeout', 'setInterval', 'Date'],
        now: 100_000,
      });
      let grantCalls = 0;
      const stop = watchMachinePresence(
        'w',
        async () => {
          grantCalls += 1;
          if (grantCalls === 1) {
            return {
              token: 'fixture',
              gatewayBaseUrl: 'https://example.invalid',
            };
          }
          throw new Error('grant_unavailable');
        },
        () => {},
      );
      st.after(stop);
      await flush();
      assert.equal(h.rooms.length, 1);

      h.rooms[0].status('disconnected');
      await flush();
      st.mock.timers.tick(3_000);
      await flush();
      stop();
      await flush();
      assert.equal(h.rooms[0].closeCount, 1);
      assert.equal(h.rooms[0].store.destroyCount, 1);
    },
  );

  await t.test(
    'plaintext-only prompt-suggestions channel skips encrypted grants and fails closed if auth refresh turns encrypted',
    async (st) => {
      const h = resetHarness();
      st.mock.timers.enable({
        apis: ['setTimeout', 'setInterval', 'Date'],
        now: 100_000,
      });

      const encryptedEvents = [];
      const stopEncrypted = watchPromptSuggestions(
        'w-e2ee',
        async () => ({
          token: 'fixture',
          gatewayBaseUrl: 'https://example.invalid',
          encrypted: true,
        }),
        (entries) => encryptedEvents.push(entries),
      );
      await flush();
      assert.equal(h.rooms.length, 0);
      assert.deepEqual(encryptedEvents, [[]]);
      stopEncrypted();

      let grant = {
        token: 'plain-1',
        gatewayBaseUrl: 'https://example.invalid',
      };
      const events = [];
      const stop = watchPromptSuggestions(
        'w-plain',
        async () => grant,
        (entries) => events.push(entries),
      );
      st.after(stop);
      await flush();
      assert.equal(h.rooms.length, 1);
      const room = h.rooms[0];
      room.store.states = {
        [promptSuggestionKey('m1', 's1')]: {
          machineId: 'm1',
          sessionId: 's1',
          result: { type: 'completed', text: 'Run tests' },
        },
      };
      room.status('joined');
      assert.deepEqual(events.at(-1), [
        { machineId: 'm1', sessionId: 's1', text: 'Run tests' },
      ]);

      // Mid-session flip to encrypted must fail closed on auth refresh, clear, and not reconnect.
      grant = {
        token: 'enc-2',
        gatewayBaseUrl: 'https://example.invalid',
        encrypted: true,
      };
      await assert.rejects(
        () => room.auth(),
        /ephemeral_channel_plaintext_only:prompt-suggestions/,
      );
      await flush();
      assert.equal(room.closeCount, 1);
      assert.equal(room.store.destroyCount, 1);
      assert.deepEqual(events.at(-1), []);
      st.mock.timers.tick(60_000);
      await flush();
      assert.equal(h.rooms.length, 1);
    },
  );

  await t.test(
    'presence readers serve cached O(1) lookups without calling store.getAllStates() and expire across TTL',
    async (st) => {
      const h = resetHarness();
      st.mock.timers.enable({
        apis: ['setTimeout', 'setInterval', 'Date'],
        now: 100_000,
      });
      let sessionReader;
      let liveSessionReader;
      const stop = watchMachinePresence(
        'w',
        async () => ({
          token: 'fixture',
          gatewayBaseUrl: 'https://example.invalid',
        }),
        () => {},
        (reader) => {
          sessionReader = reader;
        },
        (reader) => {
          liveSessionReader = reader;
        },
      );
      st.after(stop);
      await flush();

      const room = h.rooms[0];
      room.store.states = {
        s1: {
          kind: 'session',
          sessionId: 's1',
          status: { type: 'running' },
          updatedAt: 13_000,
        },
        s2: {
          kind: 'session',
          sessionId: 's2',
          status: { type: 'requestPermission', requestId: 'req-1' },
          updatedAt: 95_000,
        },
      };
      room.status('joined');
      assert.ok(sessionReader);
      assert.ok(liveSessionReader);

      const callsAfterJoin = h.getAllStatesCalls;
      for (let i = 0; i < 100; i += 1) {
        assert.equal(sessionReader('s1'), 'running');
        assert.equal(sessionReader('s2'), 'waiting');
        assert.equal(sessionReader('missing'), undefined);
        assert.deepEqual(liveSessionReader('s1'), { type: 'running' });
        assert.deepEqual(liveSessionReader('s2'), {
          type: 'requestPermission',
        });
        assert.equal(liveSessionReader('missing'), undefined);
      }
      assert.equal(
        h.getAllStatesCalls,
        callsAfterJoin,
        'repeated reads must not invoke store.getAllStates()',
      );

      // Advance 4s (before 5s tick): s1 (updatedAt=13_000) crosses 90s TTL at 103_000.
      st.mock.timers.tick(4_000);
      assert.equal(h.getAllStatesCalls, callsAfterJoin);
      assert.equal(liveSessionReader('s1'), undefined);
      assert.equal(sessionReader('s1'), undefined);
      assert.equal(sessionReader('s2'), 'waiting');
      assert.equal(h.getAllStatesCalls, callsAfterJoin);
    },
  );
});
