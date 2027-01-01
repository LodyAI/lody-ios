import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange, IDBObjectStore } from 'fake-indexeddb';
import { LoroDoc, LoroMap, LoroList, LoroText } from 'loro-crdt/base64';
import { Flock } from '@loro-dev/flock-wasm/base64';
import {
  openTestSession,
  loadRuntime,
  frame,
  fromApplicationJson,
  createMemoryLocalStorage,
  createMockRoostStreamsServer,
  createRoostFrameProducer,
} from '../helpers.mjs';

test('an empty session opens on the next 250 ms routing metadata check', async (t) => {
  const runtime = await loadRuntime();
  const snapshot = new LoroDoc().export({ mode: 'snapshot' });
  globalThis.__sessionClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: snapshot },
          updates: [],
        },
      };
    }
    readOnce({ signal }) {
      return new Promise((_, reject) => {
        signal.addEventListener('abort', () => reject(signal.reason), {
          once: true,
        });
      });
    }
  };
  t.after(() => {
    runtime.stopSessions();
    delete globalThis.__sessionClient;
  });
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'] });
  const drain = () => new Promise((resolve) => setImmediate(resolve));
  const checking = Promise.withResolvers();
  const events = [];
  let target;
  await runtime.openSession(
    's1',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    ({ session }) => {
      if (session) events.push(JSON.parse(session));
    },
    async () => {},
    true,
    () => {
      checking.resolve();
      return target;
    },
  );
  await checking.promise;
  await drain();
  t.mock.timers.tick(250);
  await drain();
  assert.equal(events.at(-1)?.reason, 'metadata_not_ready');

  target = { backend: 'loro' };
  t.mock.timers.tick(249);
  await drain();
  assert.equal(events.at(-1)?.status, 'syncing');
  assert.equal(
    events.filter((e) => e.reason === 'metadata_not_ready').length,
    1,
  );
  t.mock.timers.tick(1);
  await drain();
  assert.equal(events.at(-1)?.status, 'live');
  assert.deepEqual(events.at(-1)?.entries, []);
});

test(
  'a reopened Loro conversation projects its previously paged window from current history',
  { timeout: 5000 },
  async () => {
    const turn = (index) => ({
      id: `turn-${index}`,
      role: 'user',
      timestamp: '2026-01-01',
      items: [{ type: 'text', text: `Message ${index}` }],
    });
    let historyStart;
    const fixture = await openTestSession({
      resolveTarget: () => ({ backend: 'loro' }),
      onEvent(event) {
        if (event.type === 'session' && event.synced)
          historyStart = event.historyStart;
      },
      seedServer(doc) {
        const history = doc.getList('history');
        for (let index = 0; index < 18; index++) history.push(turn(index));
        doc.commit();
      },
    });
    try {
      assert.equal(historyStart, 12);
      const earlier = fixture.nextEmit();
      await fixture.runtime.loadOlderSession('s1');
      assert.equal((await earlier).entries[0].id, 'turn-6');
      assert.equal(historyStart, 6);

      fixture.runtime.closeSession();
      const history = fixture.server.getList('history');
      history.delete(8, 1);
      history.push(turn(18));
      fixture.server.commit();
      const resumed = fixture.nextEmit();
      await fixture.reopen(historyStart);
      const snapshot = await resumed;
      assert.deepEqual(
        snapshot.entries.map((entry) => entry.id),
        [6, 7, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18].map(
          (index) => `turn-${index}`,
        ),
      );
      assert.equal(snapshot.historyHasMore, true);
    } finally {
      fixture.close();
    }
  },
);

test('live checkpoints renew the read budget without removing the replica or catch-up limits', async () => {
  for (const mode of ['replay', 'growing', 'pending', 'catchup']) {
    let duplicate;
    let fresh;
    let remaining = 33;
    const source = new LoroDoc();
    // Updates after this missing dependency stay pending in the receiver.
    if (mode === 'pending') source.getMap('metadata').set('missing', true);
    const fixture = await openTestSession({
      seedServer(doc) {
        doc.getMap('metadata').set('value', 'x'.repeat(1024 * 1024));
        duplicate = frame(doc.export({ mode: 'update' }));
        const next = new LoroDoc();
        next.getList('history').push({ id: 'fresh', role: 'user', items: [] });
        fresh = frame(next.export({ mode: 'update' }));
        next.free();
      },
      readSession({ offset, signal }) {
        if (remaining < 0)
          return new Promise((_, reject) =>
            signal.addEventListener('abort', () => reject(signal.reason), {
              once: true,
            }),
          );
        const repeated = remaining-- > 0;
        let body = repeated ? duplicate : fresh;
        if (repeated && (mode === 'growing' || mode === 'pending')) {
          const from = source.version();
          source
            .getMap('metadata')
            .set(String(remaining), 'x'.repeat(1024 * 1024));
          body = frame(source.export({ mode: 'update', from }));
          from.free();
        }
        return {
          ok: true,
          result: {
            nextOffset: String(Number(offset) + 1),
            upToDate: !repeated || mode !== 'catchup',
            payload: { body },
          },
        };
      },
      readyWhen: (s) => s.overflow || s.entries?.at(-1)?.id === 'fresh',
    });
    try {
      const result = fixture.events.at(-1);
      if (mode === 'replay') {
        assert.equal(result.status, 'live');
        assert.equal(result.entries.at(-1).id, 'fresh');
      } else {
        assert.deepEqual(result, { v: 1, overflow: true });
        // A catalog refresh cannot make a partially imported document readable.
        fixture.runtime.setSessionUsageReader(() => ({
          context: null,
          quota: null,
          quotaEligible: true,
        }));
        fixture.runtime.refreshSessionUsage();
        assert.deepEqual(fixture.events.at(-1), { v: 1, overflow: true });
        if (mode === 'growing') {
          // A fresh bootstrap may already have compacted the large document.
          remaining = 0;
          const reopened = fixture.nextEmit(
            (s) => s.overflow || s.entries?.at(-1)?.id === 'fresh',
          );
          await fixture.reopen();
          assert.equal((await reopened).status, 'live');
        }
      }
    } finally {
      source.free();
      await fixture.close();
    }
  }
});

test('one oversized assistant response stays readable and live without rewriting history', async () => {
  const text = 'Start ' + '🙂'.repeat(3300000) + ' End';
  const sizes = [];
  const fixture = await openTestSession({
    seedServer(doc) {
      const history = doc.getList('history');
      history.push({
        id: 'u',
        role: 'user',
        items: [{ type: 'text', text: 'Question' }],
      });
      history.push({
        id: 'a',
        role: 'assistant',
        userTurnId: 'u',
        finished: true,
        items: [{ type: 'text', text }],
      });
    },
    onEvent({ session }) {
      if (session) sizes.push(Buffer.byteLength(session));
    },
  });
  try {
    const snapshot = fixture.events.at(-1);
    assert.ok(Math.max(...sizes) <= 8 * 1024 * 1024);
    assert.equal(snapshot.status, 'live');
    assert.equal(snapshot.entries[0].items[0].text, 'Question');
    const preview = snapshot.entries[1].items[0].text;
    assert.ok(
      preview.startsWith('Start ') &&
        preview.includes('…') &&
        preview.endsWith(' End'),
    );
    assert.ok(preview.isWellFormed());
    assert.equal(
      (await fixture.runtime.readyHistory('s1'))[1].items[0].text.length,
      text.length,
    );

    fixture.server
      .getList('history')
      .push({ id: 'next', role: 'user', items: [] });
    const latest = await fixture.pushUpdate();
    assert.equal(latest.entries.at(-1).id, 'next');
    assert.ok(Math.max(...sizes) <= 8 * 1024 * 1024);
  } finally {
    await fixture.close();
  }
});

test('multiple long output blocks retain their permission request and the next edit', async () => {
  const body = '\u0001'.repeat(1100000);
  let reply;
  const fixture = await openTestSession({
    seedServer(doc) {
      const history = doc.getList('history');
      history.push({ id: 'u', role: 'user', items: [] });
      const turn = history.pushContainer(new LoroMap());
      turn.set('id', 'a');
      turn.set('role', 'assistant');
      const items = turn.setContainer('items', new LoroList());
      for (const type of ['thought', 'text']) {
        const item = items.pushContainer(new LoroMap());
        item.set('type', type);
        reply = item.setContainer('text', new LoroText());
        reply.insert(0, body);
      }
      items.push({
        type: 'tool_call',
        toolCallId: 'tool',
        status: 'pending',
        permissionRequest: {
          requestId: 'approve',
          options: [{ optionId: 'yes', name: 'Approve', kind: 'allow_once' }],
        },
      });
    },
  });
  try {
    const first = fixture.events.at(-1);
    assert.ok(Buffer.byteLength(JSON.stringify(first)) <= 8 * 1024 * 1024);
    const items = first.entries.at(-1).items;
    assert.equal(items[2].permission.requestId, 'approve');
    assert.ok(items[1].text.includes('…'));
    reply.delete(0, reply.length);
    reply.insert(0, 'Final answer');
    const next = await fixture.pushUpdate();
    assert.equal(next.entries.at(-1).items[1].text, 'Final answer');
  } finally {
    await fixture.close();
  }
});

test('a user input over the host cap fails closed and a later small live window recovers', async () => {
  const text = '\u0001'.repeat(2200000);
  const events = [];
  const fixture = await openTestSession({
    seedServer(doc) {
      doc
        .getList('history')
        .push({ id: 'large', role: 'user', items: [{ type: 'text', text }] });
    },
    onEvent(event) {
      if (event.session) events.push(event);
    },
    readyWhen: (s) => s.overflow || s.status === 'live',
  });
  try {
    assert.deepEqual(fixture.events.at(-1), { v: 1, overflow: true });
    assert.equal(events.at(-1).synced, false);
    assert.equal(events.at(-1).historyStart, undefined);
    assert.equal(
      (await fixture.runtime.readyHistory('s1'))[0].items[0].text.length,
      text.length,
    );
    fixture.server
      .getList('history')
      .push({ id: 'small', role: 'user', items: [] });
    const recovered = await fixture.pushUpdate();
    assert.deepEqual(
      recovered.entries.map((entry) => entry.id),
      ['small'],
    );
    assert.equal(events.at(-1).synced, true);
    assert.equal(events.at(-1).historyStart, 1);
    assert.equal(fixture.appends.length, 0);
  } finally {
    await fixture.close();
  }
});

test('Roost clips an oversized older page and resumes from the visible live window', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 37);
  let fixture;
  const sizes = [];
  let anchor;
  try {
    // Escaped control characters cross the wire budget with a smaller fixture.
    for (let i = 0; i < 64; i++) {
      const items = await producer.acceptTurn({
        id: 't-' + i,
        role: i % 2 === 0 ? 'user' : 'assistant',
        timestamp: new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString(),
        status: 'completed',
        finished: true,
        items: [
          { type: 'text', text: '\u0001'.repeat((i < 16 ? 40 : 30) * 1024) },
        ],
      });
      roostServer.appendItems(items, { broadcast: false });
    }
    fixture = await openTestSession({
      target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
      roostServer,
      readyWhen: (s) =>
        s.status === 'offline' || (s.status === 'live' && s.sendReady),
      onEvent(event) {
        if (event.session) sizes.push(Buffer.byteLength(event.session));
        if (event.historyAnchorId) anchor = event.historyAnchorId;
      },
    });
    const initial = fixture.events.at(-1);
    assert.equal(initial.historyHasMore, true);
    const loaded = fixture.nextEmit(
      (s) => !s.historyLoading && !s.historyHasMore,
    );
    await fixture.runtime.loadOlderSession('s1');
    const clipped = await loaded;
    assert.ok(Math.max(...sizes) <= 8 * 1024 * 1024);
    assert.ok(clipped.entries.length > initial.entries.length);
    assert.equal(clipped.entries.at(-1).id, 't-63');
    assert.equal(clipped.entries[0].role, 'user');
    assert.equal(anchor, clipped.entries[0].id);
    assert.equal(clipped.sendReady, true);
    assert.equal(clipped.controlReady, true);
    assert.equal(clipped.billableTurnCount, initial.billableTurnCount);
    assert.equal((await fixture.runtime.readyHistory('s1')).length, 64);

    fixture.runtime.closeSession();
    const reopened = fixture.nextEmit((s) => s.sendReady);
    await fixture.reopen(undefined, anchor);
    const restored = await reopened;
    assert.equal(restored.entries[0].id, clipped.entries[0].id);
    assert.equal(restored.entries.at(-1).id, 't-63');
    const live = fixture.nextEmit((s) => s.entries.at(-1)?.id === 'new');
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 'new',
        role: 'user',
        timestamp: '2026-01-01T00:01:00.000Z',
        items: [{ type: 'text', text: 'new message' }],
      }),
    );
    const updated = await live;
    assert.equal(updated.entries[0].id, clipped.entries[0].id);
    assert.equal(updated.entries.at(-1).items[0].text, 'new message');
    assert.ok(Math.max(...sizes) <= 8 * 1024 * 1024);
  } finally {
    await fixture?.close();
    await producer.close();
  }
});

test('an existing legacy Loro history opens while session metadata is unavailable', async () => {
  const resolveTarget = () => undefined;
  resolveTarget.isCurrent = () => true;
  resolveTarget.legacyFallbackAllowed = () => true;
  const fixture = await openTestSession({
    resolveTarget,
    seedServer(doc) {
      doc.getList('history').push({
        id: 'legacy',
        role: 'user',
        timestamp: '2026-01-01',
        items: [{ type: 'text', text: 'Earlier' }],
      });
      doc.commit();
    },
  });
  try {
    assert.equal(fixture.events.at(-1).entries[0].id, 'legacy');
    assert.equal(
      fixture.runtime.canUseLegacyHistory(fixture.server, false),
      false,
    );
    fixture.server.getMap('roostHistoryCursor').set('cursor', 'retired');
    fixture.server.commit();
    assert.equal(
      fixture.runtime.canUseLegacyHistory(fixture.server, true),
      false,
    );
  } finally {
    fixture.close();
  }
});

test('control stream catchup happens before choosing a legacy history backend', async () => {
  let caughtUp = false;
  const roostServer = createMockRoostStreamsServer();
  const resolveTarget = () =>
    caughtUp
      ? {
          backend: 'roost',
          machineId: 'm1',
          protocolSupported: true,
        }
      : undefined;
  resolveTarget.isCurrent = () => true;
  resolveTarget.legacyFallbackAllowed = () => true;
  const fixture = await openTestSession({
    resolveTarget,
    roostServer,
    seedServer(doc) {
      doc.getList('history').push({
        id: 'stale',
        role: 'user',
        timestamp: '2026-01-01',
        items: [],
      });
      doc.commit();
    },
    catchupServer(doc) {
      doc.getMap('roostHistoryCursor').set('cursor', 'retired');
      doc.commit();
      caughtUp = true;
    },
  });
  try {
    assert.deepEqual(fixture.events.at(-1).entries, []);
    assert.ok(
      roostServer.requestedUrls.some((req) =>
        req.url.includes('/ds/lody/w1%3Ash%3As1'),
      ),
      'After catchup marks Roost, history must open via Streams :sh:',
    );
  } finally {
    await fixture.close();
  }
});

test('a Loro send with a lost append response can be forgotten locally without Roost input state', async () => {
  let current = true;
  const resolveTarget = () => ({ backend: 'loro' });
  resolveTarget.isCurrent = () => current;
  const fixture = await openTestSession({
    resolveTarget,
    afterAppend(url) {
      if (!url.includes(':rpc:')) throw new Error('lost_response_after_commit');
    },
  });
  try {
    const result = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000001',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic unconfirmed input',
    });
    assert.equal(result.state, 'unknown');
    const persisted = fixture.server.toJSON();
    assert.deepEqual(
      persisted.history.map((entry) => entry.id),
      [result.id],
    );
    await fixture.runtime.actOnPendingInput('s1', result.id, 'forget');
    assert.deepEqual(
      fixture.server.toJSON(),
      persisted,
      'Local removal must not alter or resend remote history',
    );
    await assert.rejects(
      fixture.runtime.actOnPendingInput('s1', result.id, 'retry'),
      /session_not_ready/,
    );
    current = false;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', result.id, 'forget'),
      { state: 'pending' },
      'Local forget must be idempotent when the session is no longer current',
    );
    await assert.rejects(
      fixture.runtime.actOnPendingInput('s1', result.id, 'retry'),
      /workspace_changed/,
    );
  } finally {
    fixture.close();
  }
});

test('actOnPendingInput forget succeeds idempotently for missing, unready, and non-current sessions while retry still rejects', async (t) => {
  const runtime = await loadRuntime();
  const snapshot = new LoroDoc().export({ mode: 'snapshot' });
  globalThis.__sessionClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: snapshot },
          updates: [],
        },
      };
    }
    readOnce({ signal }) {
      return new Promise((_, reject) => {
        signal.addEventListener('abort', () => reject(signal.reason), {
          once: true,
        });
      });
    }
  };
  t.after(() => {
    runtime.stopSessions();
    delete globalThis.__sessionClient;
  });

  // 1. Missing session: forget is idempotent, retry rejects with workspace_changed.
  assert.deepEqual(
    await runtime.actOnPendingInput(
      'missing-session',
      '00000000-0000-4000-8000-000000000099',
      'forget',
    ),
    { state: 'pending' },
  );
  await assert.rejects(
    runtime.actOnPendingInput(
      'missing-session',
      '00000000-0000-4000-8000-000000000099',
      'retry',
      () => ({ userId: 'u1', machineId: 'm1' }),
    ),
    /workspace_changed/,
  );

  // 2. Tracked session without a ready backend: forget is idempotent, retry rejects with session_not_ready.
  let current = true;
  let target;
  const resolveTarget = () => target;
  resolveTarget.isCurrent = () => current;
  await runtime.openSession(
    's1',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    () => {},
    async () => {},
    true,
    resolveTarget,
  );
  assert.deepEqual(
    await runtime.actOnPendingInput(
      's1',
      '00000000-0000-4000-8000-000000000098',
      'forget',
    ),
    { state: 'pending' },
  );
  await assert.rejects(
    runtime.actOnPendingInput(
      's1',
      '00000000-0000-4000-8000-000000000098',
      'retry',
      () => ({ userId: 'u1', machineId: 'm1' }),
    ),
    /session_not_ready/,
  );

  // 3. Non-current session: forget is idempotent without throwing, retry rejects with workspace_changed.
  target = { backend: 'loro' };
  current = false;
  assert.deepEqual(
    await runtime.actOnPendingInput(
      's1',
      '00000000-0000-4000-8000-000000000097',
      'forget',
    ),
    { state: 'pending' },
  );
  await assert.rejects(
    runtime.actOnPendingInput(
      's1',
      '00000000-0000-4000-8000-000000000097',
      'retry',
      () => ({ userId: 'u1', machineId: 'm1' }),
    ),
    /workspace_changed/,
  );
});

for (const failure of ['lost_append_response', 'metadata_handoff_failed']) {
  test(`explicit Loro recovery repairs ${failure} with the original persisted input`, async () => {
    const fixture = await openTestSession({
      afterAppend(url) {
        if (failure === 'lost_append_response' && !url.includes(':rpc:'))
          throw new Error(failure);
      },
      markDispatch() {
        throw new Error('metadata_handoff_failed');
      },
      onRpc: async (request) => {
        assert.equal(request.method, 'session/dispatch-turn');
        const original = fixture.server.toJSON().history[0];
        assert.deepEqual(request.params, {
          sessionId: 's1',
          userTurnId: original.id,
          userId: original.userId,
          timestamp: original.timestamp,
          inputConfig: original.inputConfig,
        });
        return { result: { accepted: true, disposition: 'accepted' } };
      },
    });
    try {
      const sent = await fixture.runtime.sendTurn({
        id: '00000000-0000-4000-8000-000000000002',
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'claude',
        text: 'Original synthetic input',
        model: 'original-model',
      });
      assert.equal(
        sent.state,
        failure === 'lost_append_response' ? 'unknown' : 'uploaded',
      );
      const persisted = fixture.server.toJSON();
      assert.deepEqual(
        await fixture.runtime.actOnPendingInput('s1', sent.id, 'retry', () => ({
          userId: 'u1',
          machineId: 'm1',
        })),
        { state: 'accepted' },
      );
      assert.deepEqual(fixture.server.toJSON(), persisted);
      assert.equal(
        fixture.appends.filter((url) => !url.includes(':rpc:')).length,
        1,
      );
      assert.equal(
        fixture.appends.filter((url) => url.includes(':rpc:req:')).length,
        1,
      );
    } finally {
      fixture.close();
    }
  });
}

test('sendTurn overlaps RPC reply stream preparation with markDispatch', async () => {
  let releaseMarkDispatch;
  let markDispatchEntered;
  const markEntered = new Promise((resolve) => {
    markDispatchEntered = resolve;
  });
  const markGate = new Promise((resolve) => {
    releaseMarkDispatch = resolve;
  });
  let replyStreamCreated = false;
  let replyStreamReady;
  const replyReady = new Promise((resolve) => {
    replyStreamReady = resolve;
  });
  const fixture = await openTestSession({
    async markDispatch() {
      markDispatchEntered();
      await markGate;
    },
    onRpc: async (request) => {
      assert.equal(request.method, 'session/dispatch-turn');
      return { result: { accepted: true } };
    },
  });
  const origCreate = globalThis.__sessionClient.prototype.create;
  globalThis.__sessionClient.prototype.create = async function (...args) {
    if (this.url.includes(':rpc:res:')) {
      replyStreamCreated = true;
      replyStreamReady();
    }
    return origCreate.apply(this, args);
  };
  try {
    const pendingSend = fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000099',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Overlap dispatch reply PUT',
    });
    await markEntered;
    await replyReady;
    assert.equal(
      replyStreamCreated,
      true,
      'RPC reply stream create must start while markDispatch is still in flight',
    );
    releaseMarkDispatch();
    const sent = await pendingSend;
    assert.deepEqual(sent, {
      id: '00000000-0000-4000-8000-000000000099',
      state: 'accepted',
    });
  } finally {
    globalThis.__sessionClient.prototype.create = origCreate;
    fixture.close();
  }
});

test('Loro recovery imports catch-up before deciding that an input needs dispatch', async () => {
  let recovering = false;
  const fixture = await openTestSession({
    seedServer(doc) {
      doc
        .getList('history')
        .pushContainer(new LoroMap())
        .set('id', 'terminal-input');
      const entry = doc.getList('history').get(0);
      for (const [key, value] of Object.entries({
        role: 'user',
        userId: 'u1',
        status: 'pending',
        timestamp: '2026-01-01',
        inputConfig: { prompt: 'Synthetic' },
      }))
        entry.set(key, value);
    },
    catchupServer(doc) {
      if (recovering) doc.getList('history').get(0).set('status', 'handled');
    },
  });
  try {
    recovering = true;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'terminal-input',
        'retry',
        () => ({ userId: 'u1', machineId: 'm1' }),
      ),
      { state: 'settled' },
    );
    assert.equal(fixture.appends.length, 0);
  } finally {
    fixture.close();
  }
});

test('a failed Loro recovery remains explicitly retryable without resending history', async () => {
  let fail = true;
  const fixture = await openTestSession({
    markDispatch() {
      throw new Error('metadata_handoff_failed');
    },
    onRpc: async () => {
      if (fail) throw new Error('lost_dispatch_response');
      return { result: { accepted: true, disposition: 'duplicate' } };
    },
  });
  try {
    const sent = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000006',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic RPC uncertainty',
    });
    const retry = () =>
      fixture.runtime.actOnPendingInput('s1', sent.id, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
      }));
    await assert.rejects(retry(), /lost_dispatch_response/);
    fail = false;
    assert.deepEqual(await retry(), { state: 'accepted' });
    assert.equal(fixture.server.toJSON().history.length, 1);
    assert.equal(
      fixture.appends.filter((url) => !url.includes(':rpc:')).length,
      1,
    );
    assert.equal(
      fixture.appends.filter((url) => url.includes(':rpc:req:')).length,
      2,
    );
  } finally {
    fixture.close();
  }
});

test('Loro staging fork isolates failed appends and recovery returns not_saved to unlock safe retry', async () => {
  let fail = true;
  const dispatched = [];
  const fixture = await openTestSession({
    failAppend: () => fail,
    markDispatch: async (_sessionId, turnId) => {
      dispatched.push(turnId);
    },
    onRpc: async () => ({
      result: { accepted: true, disposition: 'accepted' },
    }),
  });
  try {
    const sent = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000003',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic local only',
    });
    assert.equal(sent.state, 'unknown');
    // Failed append must never pollute live state.doc.
    assert.equal(
      fixture.runtime.sessionDoc('s1').toJSON().history?.length ?? 0,
      0,
    );
    // Before authoritative reconciliation, duplicate sendTurn still fences replay.
    const blocked = await fixture.runtime.sendTurn({
      id: sent.id,
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic local only',
    });
    assert.equal(blocked.state, 'unknown');
    assert.equal(blocked.reason, 'turn_already_exists');
    // Authoritative server check proves the write never landed.
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', sent.id, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
      })),
      { state: 'not_saved' },
    );
    assert.equal(fixture.server.toJSON().history?.length ?? 0, 0);
    assert.equal(
      fixture.appends.filter((url) => url.includes(':rpc:')).length,
      0,
    );
    // Once reconciled as not_saved, explicit retry with the same id succeeds cleanly.
    fail = false;
    const retried = await fixture.runtime.sendTurn({
      id: sent.id,
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic local only',
    });
    assert.equal(retried.state, 'accepted');
    assert.deepEqual(dispatched, [sent.id]);
    assert.equal(fixture.server.toJSON().history.length, 1);
  } finally {
    fixture.close();
  }
});

test('Loro sendTurn completes durable handoff when computer RPC fails and recoverLoroInput repairs latestUserMsgId with newer-pointer guard', async () => {
  const dispatches = [];
  let failMark = false;
  let failRpc = true;
  const fixture = await openTestSession({
    markDispatch: async (sessionId, turnId, queued = false) => {
      if (failMark) throw new Error('meta_offline');
      dispatches.push({ sessionId, turnId, queued });
    },
    onRpc: async () => {
      if (failRpc) throw new Error('machine_sleeping');
      return { result: { accepted: true, disposition: 'accepted' } };
    },
  });
  try {
    // 1. Durable handoff (:s:<id> + :meta) succeeds even while computer RPC fails.
    const first = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000011',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Offline computer turn',
    });
    assert.deepEqual(first, {
      id: '00000000-0000-4000-8000-000000000011',
      state: 'accepted',
      rpcAccepted: false,
    });
    assert.deepEqual(dispatches, [
      { sessionId: 's1', turnId: first.id, queued: false },
    ]);

    // 2. When markDispatch fails during sendTurn, recoverLoroInput repairs :meta.latestUserMsgId
    //    and succeeds even while the computer is still offline.
    fixture.server.getList('history').get(0).set('status', 'handled');
    fixture.server.commit();
    await fixture.pushUpdate();
    failMark = true;
    const second = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000012',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Needs meta pointer repair',
    });
    assert.equal(second.state, 'uploaded');
    failMark = false;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', second.id, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
        latestUserMsgId: first.id,
      })),
      { state: 'accepted' },
    );
    assert.deepEqual(dispatches.at(-1), {
      sessionId: 's1',
      turnId: second.id,
      queued: false,
    });

    // 3. Never rewrite a newer latestUserMsgId pointer backwards.
    fixture.runtime.appendUserTurn(
      fixture.server,
      '00000000-0000-4000-8000-000000000013',
      'Newer turn',
      'u1',
      { prompt: 'Newer turn' },
      '2026-01-02',
    );
    const beforeCount = dispatches.length;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', second.id, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
        latestUserMsgId: '00000000-0000-4000-8000-000000000013',
      })),
      { state: 'accepted' },
    );
    assert.equal(
      dispatches.length,
      beforeCount,
      'recovery must not overwrite a newer latestUserMsgId pointer',
    );

    // 4. An assistant turn appearing after an un-replied older user turn settles it.
    fixture.server.getList('history').push({
      id: 'assistant-after-second',
      role: 'assistant',
      userTurnId: '00000000-0000-4000-8000-000000000013',
      finished: true,
      items: [{ itemId: 'r-after', type: 'text', text: 'Done' }],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', second.id, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
        latestUserMsgId: '00000000-0000-4000-8000-000000000013',
      })),
      { state: 'settled' },
    );
  } finally {
    fixture.close();
  }
});

test('Loro queue staging fork isolates failed appends and recovers dynamic mq entries as queued', async () => {
  const dispatches = [];
  let failAppend = true;
  let failMark = false;
  const fixture = await openTestSession({
    seedServer(doc) {
      doc.getList('history').push({
        id: 'running-assistant',
        role: 'assistant',
        finished: false,
        items: [],
      });
      doc.commit();
    },
    failAppend: () => failAppend,
    markDispatch: async (sessionId, turnId, queued = false) => {
      if (failMark) throw new Error('meta_offline');
      dispatches.push({ sessionId, turnId, queued });
    },
  });
  try {
    // Failed queue append must not pollute state.doc.mq.
    const failedQueue = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000021',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Dynamic queue failure',
      queue: false,
    });
    assert.equal(failedQueue.state, 'unknown');
    assert.equal(fixture.runtime.sessionDoc('s1').toJSON().mq?.length ?? 0, 0);
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        failedQueue.id,
        'retry',
        () => ({ userId: 'u1', machineId: 'm1' }),
      ),
      { state: 'not_saved' },
    );

    // Retry succeeds append to mq, but markDispatch fails -> uploaded -> recovery bumps mq dispatch and returns queued.
    failAppend = false;
    failMark = true;
    const uploadedQueue = await fixture.runtime.sendTurn({
      id: failedQueue.id,
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Dynamic queue failure',
      queue: false,
    });
    assert.equal(uploadedQueue.state, 'uploaded');
    failMark = false;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        failedQueue.id,
        'retry',
        () => ({ userId: 'u1', machineId: 'm1' }),
      ),
      { state: 'queued' },
    );
    assert.deepEqual(dispatches, [
      { sessionId: 's1', turnId: failedQueue.id, queued: true },
    ]);
  } finally {
    fixture.close();
  }
});

test('Loro recovery falls back to bootstrap when incremental cursor expires and sendTurn honors pre-write abort signal', async () => {
  let bootstraps = 0;
  let expiredOnce = false;
  const fixture = await openTestSession({
    beforeBootstrap: async () => {
      bootstraps++;
    },
    readCatchup: async () => {
      if (!expiredOnce) {
        expiredOnce = true;
        return { ok: false, result: { code: 'invalid_cursor' } };
      }
      return undefined;
    },
  });
  try {
    const initialBootstraps = bootstraps;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        '00000000-0000-4000-8000-000000000031',
        'retry',
        () => ({ userId: 'u1', machineId: 'm1' }),
      ),
      { state: 'not_saved' },
    );
    assert.ok(
      bootstraps > initialBootstraps,
      'invalid_cursor must fall back to full bootstrap',
    );

    // Pre-write abort signal cleanly returns not_sent and releases state.sending.
    const abort = new AbortController();
    const pendingSend = fixture.runtime.sendTurn(
      {
        id: '00000000-0000-4000-8000-000000000032',
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'claude',
        text: 'Aborted before write',
      },
      async () => new Promise(() => {}),
      undefined,
      abort.signal,
    );
    abort.abort(new Error('timeout'));
    const abortedResult = await pendingSend;
    assert.equal(abortedResult.state, 'not_sent');
    assert.equal(abortedResult.reason, 'send_timeout');
    assert.equal(fixture.appends.length, 0);
    // Session is no longer locked after pre-write abort.
    const followUp = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000033',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'After abort',
    });
    assert.equal(followUp.state, 'accepted');
  } finally {
    fixture.close();
  }
});

test('Loro recovery coalesces the same input and local removal fences a late server read', async () => {
  let release, entered;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  const started = new Promise((resolve) => {
    entered = resolve;
  });
  let recovering = false;
  const fixture = await openTestSession({
    beforeBootstrap: async () => {
      if (recovering) {
        entered();
        await gate;
      }
    },
    markDispatch() {
      throw new Error('metadata_handoff_failed');
    },
  });
  try {
    const sent = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000004',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic cancellation',
    });
    recovering = true;
    const target = () => ({ userId: 'u1', machineId: 'm1' });
    const first = fixture.runtime.actOnPendingInput(
      's1',
      sent.id,
      'retry',
      target,
    );
    const second = fixture.runtime.actOnPendingInput(
      's1',
      sent.id,
      'retry',
      target,
    );
    const stopped = Promise.all([
      assert.rejects(first),
      assert.rejects(second),
    ]);
    await started;
    await assert.rejects(
      fixture.runtime.actOnPendingInput('s1', 'other-id', 'retry', target),
      /send_in_progress/,
    );
    await fixture.runtime.actOnPendingInput('s1', sent.id, 'forget');
    const replacement = await fixture.runtime.sendTurn({
      id: '00000000-0000-4000-8000-000000000007',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Synthetic replacement after removal',
    });
    assert.equal(
      replacement.state,
      'uploaded',
      'Removal releases the session while an aborted read is still returning',
    );
    release();
    await stopped;
    assert.equal(
      fixture.appends.filter((url) => url.includes(':rpc:')).length,
      0,
    );
    recovering = false;
    fixture.server.getList('history').get(0).set('status', 'canceled');
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', sent.id, 'retry', target),
      { state: 'settled' },
    );
    assert.equal(
      fixture.appends.filter((url) => url.includes(':rpc:')).length,
      0,
    );
  } finally {
    release();
    fixture.close();
  }
});

test('cold Outbox checks one exact input without subscriptions, Roost paging or replay', async () => {
  const f = await openTestSession({});
  const prev = globalThis.fetch;
  const server = createMockRoostStreamsServer();
  globalThis.fetch = server.fetch;
  try {
    f.runtime.stopSessions();
    const flock = new Flock('cold');
    const state = {
      workspace: 'w1',
      userId: 'u1',
      metaReplica: { flock },
      unhealthy: new Set(),
    };
    const handlers = new Map();
    const marks = [];
    let grants = 0;
    f.runtime.registerSessions({
      state,
      channel: { handle: (k, v) => handlers.set(k, v) },
      getGrant: async () => {
        grants++;
        return { token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' };
      },
      markDispatch: async (...args) => marks.push(args),
    });
    const check = (inputId) =>
      handlers.get('retryPendingInput')({
        sessionId: 's1',
        inputId,
        background: true,
      });
    flock.set(['m', 'session-s1'], {
      machineId: 'm1',
      historyBackend: 'roost',
      isArchived: true,
    });
    await assert.rejects(check('missing'), /session_not_ready/);
    assert.equal(grants, 0);
    flock.set(['m', 'session-s1', 'isArchived'], false);
    assert.deepEqual(await check('missing'), { state: 'pending' });
    f.server.getMovableList('mq').push({ userTurnId: 'queued', userId: 'u1' });
    assert.deepEqual(await check('queued'), { state: 'queued' });
    assert.deepEqual(marks, [['s1', 'queued', true]]);
    assert.deepEqual(server.requestedUrls, []);
    flock.set(['m', 'session-s1', 'historyBackend'], 'loro');
    assert.deepEqual(await check('missing'), { state: 'not_saved' });
    f.runtime.appendUserTurn(
      f.server,
      'done',
      'Synthetic',
      'u1',
      {},
      '2026-01-01',
    );
    f.server.getList('history').get(0).set('status', 'handled');
    assert.deepEqual(await check('done'), { state: 'settled' });
    assert.deepEqual(f.runtime.retainedSessionIds(), []);
    assert.deepEqual(f.runtime.reservedSessionIds(), []);
    assert.equal(f.appends.length, 0);
  } finally {
    globalThis.fetch = prev;
    server.closeSse();
    await f.close();
  }
});

test('forgetting an exact input during cold readback cancels later dispatch', async () => {
  const started = Promise.withResolvers();
  const unblock = Promise.withResolvers();
  let checking = false;
  const fixture = await openTestSession({
    beforeBootstrap: async () => {
      if (!checking) return;
      started.resolve();
      await unblock.promise;
    },
  });
  try {
    const { runtime, server } = fixture;
    runtime.stopSessions();
    server.getMovableList('mq').push({ userTurnId: 'q1', userId: 'u1' });
    checking = true;
    const marks = [];
    const reading = runtime.actOnPendingInput(
      's1',
      'q1',
      'retry',
      () => ({ userId: 'u1', machineId: 'm1', historyBackend: 'loro' }),
      {
        background: {
          workspace: 'w1',
          getGrant: async () => ({
            token: 'synthetic',
            gatewayBaseUrl: 'https://x.invalid',
          }),
          markDispatch: async (...args) => marks.push(args),
          encrypted: false,
          workspaceReadOnly: false,
        },
      },
    );
    await started.promise;
    const rejected = assert.rejects(reading);
    await runtime.actOnPendingInput('s1', 'q1', 'forget');
    unblock.resolve();
    await rejected;
    assert.deepEqual(marks, []);
    assert.deepEqual(runtime.retainedSessionIds(), []);
    assert.deepEqual(runtime.reservedSessionIds(), []);
  } finally {
    unblock.resolve();
    await fixture.close();
  }
});

test('the recovery handler uses current metadata and fences account or machine changes after readback', async () => {
  let readStarted, releaseRead;
  let recovering = false;
  let read;
  const fixture = await openTestSession({
    beforeBootstrap: async () => {
      if (recovering) {
        readStarted();
        await read;
      }
    },
  });
  try {
    const inputId = '00000000-0000-4000-8000-000000000005';
    fixture.runtime.appendUserTurn(
      fixture.server,
      inputId,
      'Synthetic retained input',
      'u1',
      { prompt: 'Original input' },
      '2026-01-01',
    );
    let flock = new Flock('recovery-test');
    flock.set(['m', 'session-s1'], { machineId: 'm1', historyBackend: 'loro' });
    const state = {
      workspace: 'w1',
      userId: 'u1',
      metaReplica: { flock },
      catalogs: new Map(),
      machineReplicas: new Map(),
      unhealthy: new Set(),
    };
    const handlers = new Map();
    fixture.runtime.registerSessions({
      state,
      channel: { handle: (name, handler) => handlers.set(name, handler) },
    });
    const retry = () =>
      handlers.get('retryPendingInput')({ sessionId: 's1', inputId });
    for (const change of ['account', 'machine', 'missing-history', 'archive']) {
      state.userId = 'u1';
      flock = new Flock('recovery-test-' + change);
      state.metaReplica.flock = flock;
      flock.set(['m', 'session-s1'], {
        machineId: 'm1',
        historyBackend: 'loro',
      });
      const started = new Promise((resolve) => {
        readStarted = resolve;
      });
      read = new Promise((resolve) => {
        releaseRead = resolve;
      });
      recovering = true;
      const result = retry();
      const outcome =
        change === 'missing-history'
          ? result
          : assert.rejects(
              result,
              /workspace_changed|input_already_terminal|session_not_ready/,
            );
      await started;
      if (change === 'account') state.userId = 'u2';
      if (change === 'machine')
        flock.set(['m', 'session-s1', 'machineId'], 'm2');
      if (change === 'missing-history')
        flock.set(['m', 'session-s1', 'missingHistoryUserMsgIds'], {
          [inputId]: true,
        });
      if (change === 'archive')
        flock.set(['m', 'session-s1', 'isArchived'], true);
      releaseRead();
      if (change === 'missing-history')
        assert.deepEqual(await outcome, { state: 'terminal' });
      else await outcome;
    }
    assert.equal(
      fixture.appends.length,
      0,
      'A stale scope must not issue a handoff or rewrite history',
    );
  } finally {
    releaseRead?.();
    fixture.close();
  }
});

test('continuing a Role session preserves its frozen identity through dispatch and queue', async () => {
  const calls = [];
  const fixture = await openTestSession({
    onRpc: (request) => {
      calls.push(request);
      return { result: { accepted: true } };
    },
  });
  const previous = {
    cliType: 'builtin',
    agentType: 'codex',
    modelId: 'frozen-model',
    modeId: 'plan',
    configOptionValues: { effort: 'high', fast: false },
    agentRoleId: 'role-coder',
    agentRoleRevision: 7,
    mcpServerIds: ['workspace-files'],
  };
  try {
    fixture.server.getList('history').push({
      id: 'previous',
      role: 'user',
      status: 'handled',
      finished: true,
      inputConfig: previous,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const args = {
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Continue the review',
    };
    assert.equal((await fixture.runtime.sendTurn(args)).state, 'accepted');
    const input = calls[0].params.inputConfig;
    for (const key of Object.keys(previous))
      assert.deepEqual(input[key], previous[key]);
    assert.deepEqual(fixture.server.toJSON().history.at(-1).inputConfig, input);
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, queue: true })).state,
      'queued',
    );
    const queued = fixture.server.toJSON().mq[0].acpSessionConfig;
    for (const key of Object.keys(previous))
      assert.deepEqual(queued[key], previous[key]);
    for (const override of [
      { modelId: 'different-model' },
      { modelId: null },
      { modeId: 'code' },
      { reasoningEffort: 'low' },
      { configOptionValues: { fast: true } },
    ]) {
      assert.equal(
        (await fixture.runtime.sendTurn({ ...args, ...override, queue: true }))
          .state,
        'queued',
      );
      const changed = fixture.server.toJSON().mq.at(-1).acpSessionConfig;
      assert.equal(
        changed.agentRoleId,
        null,
        'Overrides explicitly detach the frozen Role',
      );
      assert.equal(changed.agentRoleRevision, undefined);
    }
    assert.equal(
      (
        await fixture.runtime.sendTurn({
          ...args,
          queue: true,
          modelId: previous.modelId,
          configOptionValues: { fast: false, effort: 'high' },
        })
      ).state,
      'queued',
    );
    assert.equal(
      fixture.server.toJSON().mq.at(-1).acpSessionConfig.agentRoleId,
      previous.agentRoleId,
      'Restored composer values do not detach an unchanged Role',
    );
  } finally {
    fixture.close();
  }
});

test('independent configuration reaches durable history before RPC, inherits on later turns and rejects malformed overrides', async () => {
  const calls = [];
  const fixture = await openTestSession({
    onRpc: (request) => {
      calls.push(request);
      const persisted = fixture.server
        .toJSON()
        .history.find((entry) => entry.id === request.params.userTurnId);
      assert.deepEqual(
        persisted.inputConfig.configOptionValues,
        request.params.inputConfig.configOptionValues,
      );
      return { result: { accepted: true } };
    },
  });
  const args = {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    cliType: 'builtin',
    agentType: 'grok',
    text: 'Synthetic configuration check',
  };
  try {
    for (const configOptionValues of [
      null,
      [],
      { fast: 1 },
      { permission_mode: {} },
      { secret_token: 'synthetic' },
    ]) {
      assert.equal(
        (await fixture.runtime.sendTurn({ ...args, configOptionValues })).state,
        'not_sent',
      );
    }
    assert.equal(
      fixture.appends.length,
      0,
      'invalid configuration cannot write or dispatch',
    );
    const configOptionValues = {
      permission_mode: 'always-approve',
      fast: false,
      collaboration_mode: 'plan',
      agent_preset: 'coder',
    };
    assert.equal(
      (
        await fixture.runtime.sendTurn({
          ...args,
          configOptionValues,
          reasoningEffort: 'high',
          reasoningEffortConfigId: 'effort',
        })
      ).state,
      'accepted',
    );
    assert.deepEqual(calls[0].params.inputConfig.configOptionValues, {
      ...configOptionValues,
      effort: 'high',
    });
    assert.deepEqual(
      fixture.runtime.projectSession(fixture.server, 'live').composer
        .configOptionValues,
      configOptionValues,
      'Reopened composer restores permission and other agent choices, including explicit Fast off',
    );
    assert.equal((await fixture.runtime.sendTurn(args)).state, 'queued');
    assert.deepEqual(
      fixture.server.toJSON().mq[0].acpSessionConfig.configOptionValues,
      calls[0].params.inputConfig.configOptionValues,
    );
    assert.equal(
      (
        await fixture.runtime.sendTurn({
          ...args,
          configOptionValues: { permission_mode: 'ask' },
        })
      ).state,
      'queued',
    );
    assert.equal(
      fixture.server.toJSON().mq[1].acpSessionConfig.configOptionValues
        .permission_mode,
      'ask',
    );
    assert.equal(
      fixture.server.toJSON().mq[1].acpSessionConfig.configOptionValues.fast,
      false,
    );
  } finally {
    fixture.close();
  }
});

test('reply metadata preserves each recorded model and updates when it arrives after completion', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const history = doc.getList('history');
  history.push({
    id: 'old',
    role: 'assistant',
    finished: true,
    modelInfo: { modelId: 'old-model', name: 'Old Model' },
    items: [{ type: 'text', text: 'Earlier answer' }],
  });
  history.push({
    id: 'input',
    role: 'user',
    finished: true,
    inputConfig: { modelId: 'selected-model' },
    items: [],
  });
  const reply = history.pushContainer(new LoroMap());
  reply.set('id', 'reply');
  reply.set('role', 'assistant');
  reply.set('finished', true);
  reply.set('items', [{ type: 'text', text: 'Answer' }]);
  doc.commit();
  const before = projectSession(doc, 'live');
  assert.equal(before.entries[0].modelInfo.name, 'Old Model');
  assert.equal(
    before.entries[2].modelInfo,
    undefined,
    'Never infer history metadata from the current composer',
  );
  reply.set('modelInfo', {
    modelId: 'actual-model',
    name: ' Actual Model ',
    _meta: { lodyThoughtLevel: ' High ', unrelated: 'not for display' },
  });
  doc.commit();
  const after = projectSession(doc, 'live');
  assert.equal(after.entries[0].modelInfo.name, 'Old Model');
  assert.deepEqual(after.entries[2].modelInfo, {
    modelId: 'actual-model',
    name: 'Actual Model',
    thoughtLevel: 'High',
  });
  assert.ok(after.entries[2].rev > before.entries[2].rev);
  const usage = {
    inputTokens: 1234,
    outputTokens: 6640,
    reasoningOutputTokens: 2000,
    cacheReadInputTokens: 120000,
    cacheCreationInputTokens: 4096,
  };
  reply.set('tokenUsage', usage);
  reply.set('inputConfig', {
    modeId: 'plan',
    configOptionValues: {
      fast: false,
      effort: 'high',
      secret_token: 'hidden',
      invalid: {},
    },
  });
  doc.commit();
  const late = projectSession(doc, 'live').entries[2];
  assert.deepEqual(late.tokenUsage, usage);
  assert.deepEqual(late.inputConfig, {
    modeId: 'plan',
    configOptionValues: { fast: false, effort: 'high' },
  });
  assert.ok(
    late.rev > after.entries[2].rev,
    'Late usage invalidates the rendered entry',
  );
  assert.equal(projectSession(doc, 'live').entries[0].tokenUsage, undefined);
  for (const invalid of [
    { ...usage, inputTokens: -1 },
    { ...usage, outputTokens: '20' },
    { inputTokens: 20 },
  ]) {
    reply.set('tokenUsage', invalid);
    doc.commit();
    assert.equal(projectSession(doc, 'live').entries[2].tokenUsage, undefined);
  }
  reply.set('modelInfo', {
    modelId: 'id-only',
    name: 42,
    _meta: { lodyThoughtLevel: {} },
  });
  doc.commit();
  const sanitized = projectSession(doc, 'live').entries[2].modelInfo;
  assert.equal(sanitized.modelId, 'id-only');
  assert.equal(sanitized.name, undefined);
  assert.equal(sanitized.thoughtLevel, undefined);
});

test('system notice identity survives projection updates without changing the completed reply', async () => {
  const { projectSession } = await loadRuntime();
  const doc = new LoroDoc();
  doc.getList('history').push({
    id: 'done',
    role: 'assistant',
    finished: true,
    items: [{ type: 'text', text: 'done' }],
  });
  const notice = doc.getList('history').pushContainer(new LoroMap());
  notice.set('id', 'notice');
  notice.set('role', 'system');
  const item = notice
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  item.set('type', 'system_notice');
  item.set('name', 'agent_warning');
  doc.commit();
  const before = projectSession(doc, 'live');
  assert.equal(before.entries[0].finished, true);
  assert.equal(before.entries[1].items[0].name, 'agent_warning');
  item.set('name', 'chat_failed');
  doc.commit();
  const after = projectSession(doc, 'live');
  assert.equal(after.entries[1].items[0].name, 'chat_failed');
  assert.ok(after.entries[1].rev > before.entries[1].rev);
  assert.equal(after.entries[0].finished, true);
});

test('send persists user before dispatch; duplicate incremental imports preserve one ordered streaming reply', async () => {
  const server = new LoroDoc();
  let sessionRead,
    rpc,
    appends = 0,
    acknowledged = true,
    loseAppendAck = false;
  const frame = (bytes) => {
    const result = new Uint8Array(bytes.length + 4);
    new DataView(result.buffer).setUint32(0, bytes.length, false);
    result.set(bytes, 4);
    return result;
  };
  const ok = (result) => ({ ok: true, result });
  const live = (payload, offset = '2') =>
    ok({ nextOffset: offset, upToDate: true, closed: false, payload });
  globalThis.__sessionClient = class {
    constructor({ url }) {
      this.url = decodeURIComponent(url);
    }
    async bootstrap() {
      return ok({
        snapshotOffset: '1',
        nextOffset: '1',
        upToDate: true,
        snapshot: { body: server.export({ mode: 'snapshot' }) },
        updates: [],
      });
    }
    readOnce() {
      if (this.url.includes(':rpc:res:'))
        return Promise.resolve(
          live({
            body: new TextEncoder().encode(
              JSON.stringify([
                { id: rpc.id, result: { accepted: acknowledged } },
              ]),
            ),
          }),
        );
      return new Promise((resolve) => {
        sessionRead = resolve;
      });
    }
    async create() {
      return ok({});
    }
    async append({ part }) {
      if (this.url.includes(':rpc:req:')) {
        rpc = JSON.parse(part.body);
        assert.equal(server.toJSON().history[0].id, rpc.params.userTurnId);
      } else {
        appends++;
        assert.equal(
          new DataView(part.body.buffer, part.body.byteOffset).getUint32(
            0,
            false,
          ),
          part.body.length - 4,
        );
        server.import(part.body.subarray(4));
      }
      if (loseAppendAck && !this.url.includes(':rpc:req:'))
        return { ok: false, result: { code: 'timeout' } };
      return ok({ nextOffset: '2' });
    }
  };
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/session.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'stream',
        setup(b) {
          b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
            path: 'mock',
            namespace: 'test',
          }));
          b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
            contents: `export * from ${JSON.stringify(fileURLToPath(import.meta.resolve('@loro-dev/streams-client')))}; export const StreamsClient=globalThis.__sessionClient;`,
            resolveDir: '/',
          }));
        },
      },
    ],
  });
  const runtime = await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
  const events = [];
  const background = [];
  let resolveLive;
  const nextLive = () =>
    new Promise((resolve) => {
      resolveLive = resolve;
    });
  const initial = nextLive();
  await runtime.openSession(
    's1',
    'w1',
    async () => ({
      token: 'synthetic',
      gatewayBaseUrl: 'https://example.invalid',
    }),
    (e) => {
      if (e.backgroundWork) background.push(e.backgroundWork);
      if (!e.session) return;
      const value = JSON.parse(e.session);
      events.push(value);
      if (value.status === 'live') resolveLive?.(value);
    },
    async (sessionId, turnId) => {
      assert.equal(sessionId, 's1');
      assert.equal(server.toJSON().history[0].id, turnId);
    },
  );
  await initial;
  const attachments = [
    {
      type: 'image',
      imageId: 'img1',
      mimeType: 'image/png',
      sizeBytes: 12,
      fileName: '照片.png',
    },
    {
      type: 'file',
      fileId: 'file1',
      fileName: 'note.txt',
      mimeType: 'text/plain',
      sizeBytes: 3,
      sha256: 'abc',
      textPreview: true,
      transport: 'r2',
      uploadedAt: 1,
    },
  ];
  const invalid = await runtime.sendTurn({
    sessionId: 's1',
    text: '',
    attachmentBlocks: [{ type: 'image', uri: 'file:///private/test' }],
  });
  assert.equal(invalid.state, 'not_sent');
  assert.equal(appends, 0);
  const turn = {
    id: '2B066292-A94B-4383-B3C5-A0A7522F31CD',
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    text: 'POC hello',
    backgroundTaskId: 'background-test',
    attachmentBlocks: attachments,
    cliType: 'builtin',
    agentType: 'codex',
    modelId: 'gpt-test',
    reasoningEffort: 'high',
    reasoningEffortConfigId: 'effort',
  };
  assert.equal(
    (await runtime.sendTurn({ ...turn, id: 'not-a-uuid' })).state,
    'not_sent',
  );
  assert.equal(appends, 0);
  const sending = runtime.sendTurn(turn);
  assert.equal(
    (await runtime.sendTurn(turn)).reason,
    'turn_already_exists',
    'an in-flight duplicate must not be treated as safe to retry',
  );
  const result = await sending;
  assert.equal(result.state, 'accepted');
  assert.equal(result.id, turn.id);
  assert.equal(rpc.params.userTurnId, turn.id);
  const firstRPC = rpc;
  const repeatedTurn = await runtime.sendTurn(turn);
  assert.equal(repeatedTurn.state, 'unknown');
  assert.equal(repeatedTurn.reason, 'turn_already_exists');
  assert.equal(rpc, firstRPC, 'duplicate identity must not dispatch again');
  assert.equal(background.at(-1).state, 'sent'); // Machine ACK is not completion.
  assert.equal(background.at(-1).id, 'background-test');
  assert.equal(appends, 1);
  const user = server.toJSON().history[0];
  assert.equal(user.items[0].text, 'POC hello');
  assert.deepEqual(user.items.slice(1), attachments);
  assert.deepEqual(
    rpc.params.inputConfig.inputBlocks,
    user.inputConfig.inputBlocks,
  );
  assert.deepEqual(user.inputConfig.inputBlocks.slice(1), attachments);
  assert.equal(rpc.params.inputConfig.modelId, 'gpt-test');
  assert.deepEqual(rpc.params.inputConfig.configOptionValues, {
    effort: 'high',
  });
  const projection = runtime.projectSession(server, 'live');
  assert.deepEqual(projection.composer, {
    modelId: 'gpt-test',
    effort: 'high',
    mcpServerIds: [],
  });
  const projectedImage = projection.entries[0].items[1];
  assert.equal(projectedImage.type, 'image');
  assert.equal(projectedImage.image.id, 'img1');
  assert.equal(projectedImage.image.fileName, '照片.png');
  assert.equal(projectedImage.text, undefined);
  const projectedFile = projection.entries[0].items[2];
  assert.equal(projectedFile.type, 'file');
  assert.equal(projectedFile.file.id, attachments[1].fileId);
  assert.equal(projectedFile.file.fileName, attachments[1].fileName);
  assert.equal(
    projectedFile.text,
    undefined,
    'Filenames must not be appended to the message text',
  );

  assert.deepEqual(user.inputConfig.mcpServerIds, []);
  const version = server.version();
  const entry = server.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'reply');
  entry.set('userTurnId', 'another-turn');
  const item = entry
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  item.set('type', 'text');
  item.setContainer('text', new LoroText()).insert(0, 'stream');
  entry.set('role', 'assistant');
  entry.set('finished', true);
  server.commit();
  const update = server.export({ mode: 'update', from: version });
  const firstReply = nextLive();
  sessionRead(live({ body: frame(update) }));
  assert.equal((await firstReply).entries[1].items[0].text, 'stream');
  assert.equal(background.at(-1).state, 'sent'); // Another turn's completion cannot end this task.
  const correlatedVersion = server.version();
  entry.set('userTurnId', result.id);
  entry.set('finished', false);
  server.commit();
  const correlated = nextLive();
  sessionRead(
    live(
      {
        body: frame(server.export({ mode: 'update', from: correlatedVersion })),
      },
      '2a',
    ),
  );
  await correlated;
  assert.equal(background.at(-1).state, 'receiving');
  const v2 = server.version();
  entry.get('items').get(0).get('text').insert(6, ' complete');
  entry.set('finished', true);
  server.commit();
  const fullUpdate = server.export({ mode: 'update', from: v2 });
  const finalReply = nextLive();
  sessionRead(live({ body: frame(fullUpdate) }, '3'));
  const final = await finalReply;
  assert.equal(background.at(-1).state, 'completed');
  assert.equal(final.entries.length, 2);
  assert.equal(final.entries[1].items[0].text, 'stream complete');
  assert.equal(final.entries[1].finished, true);
  const duplicate = nextLive();
  sessionRead(live({ body: frame(fullUpdate) }, '4'));
  assert.equal((await duplicate).entries.length, 2);
  const misordered = new LoroDoc();
  const assistant = misordered.getList('history').pushContainer(new LoroMap());
  assistant.set('id', 'a');
  assistant.set('role', 'assistant');
  assistant.set('userTurnId', 'u');
  const parent = misordered.getList('history').pushContainer(new LoroMap());
  parent.set('id', 'u');
  parent.set('role', 'user');
  assert.deepEqual(
    runtime.projectSession(misordered, 'live').entries.map((e) => e.id),
    ['u', 'a'],
  );
  const oldRead = sessionRead;
  runtime.stopSessions();
  oldRead(live({ body: frame(update) }, '5'));
  assert.equal(
    (await runtime.sendTurn({ sessionId: 's1', text: 'no' })).state,
    'not_sent',
  );
  assert.equal(appends, 1);
  const reopen = nextLive();
  await runtime.openSession(
    's1',
    'w1',
    async () => ({
      token: 'synthetic',
      gatewayBaseUrl: 'https://example.invalid',
    }),
    (e) => {
      const value = JSON.parse(e.session);
      if (value.status === 'live') resolveLive?.(value);
    },
    async () => {},
  );
  await reopen;
  loseAppendAck = true;
  const uncertain = await runtime.sendTurn({
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    text: '',
    attachmentBlocks: attachments,
    cliType: 'builtin',
    agentType: 'codex',
  });
  assert.equal(uncertain.state, 'unknown');
  assert.deepEqual(server.toJSON().history.at(-1).items, attachments);
  assert.equal(
    server.toJSON().history.filter((e) => e.id === uncertain.id).length,
    1,
  );
  assert.equal(appends, 2);
  assert.equal(
    (await runtime.sendTurn({ ...turn, id: uncertain.id })).reason,
    'turn_already_exists',
  );
  assert.equal(appends, 2, 'ambiguous append must not be replayed');
  runtime.stopSessions();
  delete globalThis.__sessionClient;
});

async function loadProject() {
  const bundle = await build({
    entryPoints: [
      new URL(
        '../../../../packages/cloud-runtime/src/runtime/project.ts',
        import.meta.url,
      ).pathname,
    ],
    bundle: true,
    format: 'esm',
    platform: 'neutral',
    write: false,
    external: ['loro-crdt/base64'],
  });
  return import(
    'data:text/javascript;base64,' +
      Buffer.from(bundle.outputFiles[0].text).toString('base64')
  );
}

test('projection carries stable item ids, tool summaries, and diff counts', async () => {
  const mod = await loadProject();

  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'e1');
  entry.set('role', 'assistant');
  entry.set('finished', false);
  const items = entry.setContainer('items', new LoroList());

  const prose = items.pushContainer(new LoroMap());
  prose.set('type', 'text');
  prose.setContainer('text', new LoroText()).insert(0, '看了一眼 auth.ts');

  const call = items.pushContainer(new LoroMap());
  call.set('type', 'tool_call');
  call.set('toolCallId', 'tc_1');
  call.set('kind', 'edit');
  call.set('title', 'Edit src/auth.ts');
  call.set('status', 'completed');
  call.set('content', [
    {
      type: 'diff',
      path: 'src/auth.ts',
      oldText: 'a\nb\nc\n',
      newText: 'a\nB\nc\nd\n',
    },
  ]);
  doc.commit();

  const first = mod.projectSession(doc, 'live');
  assert.equal(first.v, 1);
  assert.equal(first.entries.length, 1);

  const [textItem, toolItem] = first.entries[0].items;
  assert.equal(textItem.type, 'text');
  assert.equal(textItem.text, '看了一眼 auth.ts');
  assert.match(textItem.itemId, /^\d+:\d+$/);

  assert.equal(toolItem.itemId, 'tc_1');
  assert.equal(toolItem.kind, 'edit');
  assert.equal(toolItem.path, 'src/auth.ts');
  assert.equal(toolItem.added, 2);
  assert.equal(toolItem.removed, 1);
  assert.equal(toolItem.hasDetail, true);
  assert.equal(toolItem.permission, undefined);

  const idBefore = textItem.itemId;
  prose.get('text').insert(11, '，超时来自 fetch');
  doc.commit();
  const second = mod.projectSession(doc, 'live');
  assert.equal(second.entries[0].items[0].itemId, idBefore);
  assert.ok(second.entries[0].items[0].rev > textItem.rev);
  assert.equal(second.entries[0].items[1].rev, toolItem.rev);
  assert.ok(second.revision > first.revision);
});

test('projection keeps subagent task identity and live fields', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'e-task');
  entry.set('role', 'assistant');
  const task = entry
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  task.set('type', 'subagent_task');
  task.set('taskId', 't1');
  task.set('status', 'in_progress');
  task.set('actor', 'Explore');
  task.set('description', 'Find overlay chrome');
  task.set('lastToolName', 'Read');
  task.set('summary', 'Still looking');
  task.set('error', 'none');
  task.set('isBackgrounded', true);
  task.set('skipTranscript', false);
  doc.commit();
  const item = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(item.type, 'subagent_task');
  assert.equal(item.taskId, 't1');
  assert.equal(item.status, 'in_progress');
  assert.equal(item.actor, 'Explore');
  assert.equal(item.description, 'Find overlay chrome');
  assert.equal(item.lastToolName, 'Read');
  assert.equal(item.summary, 'Still looking');
  assert.equal(item.error, 'none');
  assert.equal(item.isBackgrounded, true);
  assert.equal(item.skipTranscript, false);
});

test('subtask run projection and tool details survive live updates and cache restoration', async () => {
  const fixture = await openTestSession();
  try {
    const run = {
      sessionId: 'child',
      snapshot: { state: 'running' },
      items: [
        { type: 'thought', text: 'Trace the composer' },
        {
          type: 'tool_call',
          toolCallId: 'read',
          kind: 'read',
          title: 'Read composer',
          status: 'completed',
          content: [{ type: 'output', output: 'first' }],
        },
        {
          type: 'plan',
          entries: [{ content: 'Move task chip', status: 'in_progress' }],
        },
        { type: 'text', text: 'Found the chip row' },
        { type: 'subagent_task', taskId: 'ignored' },
      ],
    };
    const entry = fixture.server
      .getList('history')
      .pushContainer(new LoroMap());
    entry.set('id', 'reply');
    entry.set('role', 'assistant');
    const task = entry
      .setContainer('items', new LoroList())
      .pushContainer(new LoroMap());
    task.set('type', 'subagent_task');
    task.set('taskId', 'task');
    task.set('status', 'in_progress');
    task.set('run', run);
    fixture.server.commit();
    await fixture.pushUpdate();
    const before = fixture.runtime.projectSession(fixture.server, 'live')
      .entries[0].items[0];
    assert.deepEqual(
      before.run.items.map((item) => item.type),
      ['thought', 'tool_call', 'plan', 'text'],
    );
    assert.equal(before.run.items[0].text, 'Trace the composer');
    const tool = before.run.items[1];
    assert.equal(tool.hasDetail, true);
    const detail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'reply',
      itemId: tool.itemId,
    });
    assert.equal(detail.blocks[0].output, 'first');
    run.items[1].content[0].output = 'updated';
    run.snapshot.state = 'completed';
    task.set('run', run);
    fixture.server.commit();
    await fixture.pushUpdate();
    const after = fixture.runtime.projectSession(fixture.server, 'live')
      .entries[0].items[0];
    assert.equal(after.run.items[1].itemId, tool.itemId);
    assert.ok(after.run.items[1].rev > tool.rev);
    assert.ok(after.rev > before.rev);
    assert.equal(
      (
        await fixture.runtime.itemDetail({
          sessionId: 's1',
          entryId: 'reply',
          itemId: tool.itemId,
        })
      ).blocks[0].output,
      'updated',
    );
    const restored = new LoroDoc();
    restored.import(fixture.server.export({ mode: 'snapshot' }));
    assert.equal(
      fixture.runtime.projectSession(restored, 'live').entries[0].items[0].run
        .state,
      'completed',
    );
    await assert.rejects(
      fixture.runtime.itemDetail({
        sessionId: 's1',
        entryId: 'reply',
        itemId: JSON.stringify(['missing', 'read']),
      }),
      /item_not_found/,
    );
  } finally {
    fixture.close();
  }
});

test('MCP image groups survive projection, cache updates and history bootstrap', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'upload');
  entry.set('role', 'assistant');
  const group = entry
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  group.set('type', 'image_group');
  const photo = {
    imageId: 'photo',
    fileName: 'photo.png',
    storageSessionId: 'source',
    width: 600,
    height: 400,
  };
  group.set('images', [photo]);
  doc.commit();
  const first = projectSession(doc, 'live').entries[0].items[0];
  assert.deepEqual(first.images, [
    {
      id: 'photo',
      fileName: 'photo.png',
      storageSessionId: 'source',
      width: 600,
      height: 400,
    },
  ]);
  group.set('images', [
    photo,
    { ...photo, imageId: 'second' },
    null,
    { imageId: '' },
  ]);
  doc.commit();
  const second = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(second.itemId, first.itemId);
  assert.ok(second.rev > first.rev);
  assert.deepEqual(
    second.images.map((image) => image.id),
    ['photo', 'second'],
  );
  const restored = new LoroDoc();
  restored.import(doc.export({ mode: 'snapshot' }));
  assert.deepEqual(
    projectSession(restored, 'live').entries[0].items[0].images,
    second.images,
  );
});

test('MCP files retain their download target and update when local upload completes', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'files');
  entry.set('role', 'assistant');
  const file = entry
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  for (const [key, value] of Object.entries({
    type: 'file',
    fileId: 'clip',
    fileName: 'clip.mp4',
    mimeType: 'video/mp4',
    storageSessionId: 'source',
    transport: 'local',
    sizeBytes: 1024,
  }))
    file.set(key, value);
  doc.commit();
  const first = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(first.file.transport, 'local');
  file.set('transport', 'r2');
  doc.commit();
  const uploaded = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(uploaded.itemId, first.itemId);
  assert.ok(uploaded.rev > first.rev);
  assert.deepEqual(uploaded.file, {
    id: 'clip',
    fileName: 'clip.mp4',
    mimeType: 'video/mp4',
    storageSessionId: 'source',
    transport: 'r2',
    sizeBytes: 1024,
  });
  const restored = new LoroDoc();
  restored.import(doc.export({ mode: 'snapshot' }));
  assert.deepEqual(
    projectSession(restored, 'live').entries[0].items[0].file,
    uploaded.file,
  );
});

test('unchanged entries keep their summary objects; prose is coalesced, status is not', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const first = doc.getList('history').pushContainer(new LoroMap());
  first.set('id', 'e1');
  first.set('role', 'user');
  const second = doc.getList('history').pushContainer(new LoroMap());
  second.set('id', 'e2');
  second.set('role', 'assistant');
  const items = second.setContainer('items', new LoroList());
  const prose = items.pushContainer(new LoroMap());
  prose.set('type', 'text');
  prose.setContainer('text', new LoroText()).insert(0, 'hi');
  doc.commit();

  const a = projectSession(doc, 'live');
  prose.get('text').insert(2, ' there');
  doc.commit();
  const b = projectSession(doc, 'live');

  assert.equal(a.entries[0].rev, b.entries[0].rev);
  assert.ok(b.entries[1].rev > a.entries[1].rev);
});

test('itemDetail 按需取回 blocks，超限分页，缺失明确报错', async () => {
  const { runtime, server, pushUpdate, close } = await openTestSession();
  const entry = server.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'e9');
  entry.set('role', 'assistant');
  const items = entry.setContainer('items', new LoroList());
  const call = items.pushContainer(new LoroMap());
  call.set('type', 'tool_call');
  call.set('toolCallId', 'tc_9');
  call.set('kind', 'execute');
  call.set('status', 'completed');
  call.set('content', [
    { type: 'terminal_command', command: 'pnpm', args: ['test'], cwd: '/w' },
    { type: 'terminal_output', output: 'ok\n', stream: 'combined' },
  ]);
  server.commit();
  await pushUpdate();

  const detail = await runtime.itemDetail({
    sessionId: 's1',
    entryId: 'e9',
    itemId: 'tc_9',
  });
  assert.equal(detail.itemId, 'tc_9');
  assert.equal(detail.blocks.length, 2);
  assert.equal(detail.blocks[0].command, 'pnpm');
  assert.equal(detail.truncated, false);
  assert.equal(detail.nextCursor, undefined);
  assert.ok(detail.rev > 0);

  call.set('content', [
    { type: 'terminal_output', output: 'x'.repeat(400 * 1024) },
    { type: 'terminal_output', output: 'y'.repeat(400 * 1024) },
  ]);
  server.commit();
  await pushUpdate();

  const page1 = await runtime.itemDetail({
    sessionId: 's1',
    entryId: 'e9',
    itemId: 'tc_9',
  });
  assert.equal(page1.truncated, true);
  assert.equal(page1.blocks.length, 1);
  assert.ok(page1.nextCursor);

  const page2 = await runtime.itemDetail({
    sessionId: 's1',
    entryId: 'e9',
    itemId: 'tc_9',
    cursor: page1.nextCursor,
  });
  assert.equal(page2.blocks.length, 1);
  assert.equal(page2.truncated, false);

  await assert.rejects(
    runtime.itemDetail({ sessionId: 's1', entryId: 'e9', itemId: 'nope' }),
    /item_not_found/,
  );

  await assert.rejects(
    runtime.itemDetail({ sessionId: 'other', entryId: 'e9', itemId: 'tc_9' }),
    /session_not_ready/,
  );
  close();
});

test('tool calls whose toolCallId is a LoroText still resolve for detail and permission answers', async () => {
  const { runtime, server, pushUpdate, close } = await openTestSession();
  const entry = server.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'e10');
  entry.set('role', 'assistant');
  const items = entry.setContainer('items', new LoroList());
  const call = items.pushContainer(new LoroMap());
  call.setContainer('type', new LoroText()).insert(0, 'tool_call');
  call.setContainer('toolCallId', new LoroText()).insert(0, 'exec-text');
  call.set('kind', 'execute');
  call.set('status', 'pending');
  call.set('content', [
    { type: 'terminal_command', command: 'pnpm', args: [], cwd: '/w' },
  ]);
  call.set('permissionRequest', {
    requestId: 'req-1',
    options: [{ optionId: 'allow_once', name: 'Yes', kind: 'allow_once' }],
  });
  server.commit();
  await pushUpdate();

  const detail = await runtime.itemDetail({
    sessionId: 's1',
    entryId: 'e10',
    itemId: 'exec-text',
  });
  assert.equal(detail.blocks.length, 1);
  assert.equal(detail.options.length, 1);

  const answer = await runtime.respondPermission({
    sessionId: 's1',
    entryId: 'e10',
    itemId: 'exec-text',
    requestId: 'req-1',
    optionId: 'allow_once',
  });
  assert.equal(answer.state, 'accepted');
  close();
});

test(
  'background Sessions keep syncing, visits promote LRU, eviction aborts reads and preserves the final cache',
  { timeout: 15000 },
  async (t) => {
    const servers = new Map();
    const clients = [];
    const events = [];
    const waiters = [];
    const ok = (result) => ({ ok: true, result });
    const until = (predicate) =>
      new Promise((resolve) => waiters.push({ predicate, resolve }));
    const emit = (event) => {
      if (!event.session) return;
      const value = { ...event, data: JSON.parse(event.session) };
      events.push(value);
      for (const waiter of [...waiters]) {
        if (waiter.predicate(value)) {
          waiters.splice(waiters.indexOf(waiter), 1);
          waiter.resolve(value);
        }
      }
    };
    globalThis.__sessionClient = class {
      constructor({ url }) {
        this.id = decodeURIComponent(url).split(':s:')[1];
        clients.push(this);
      }
      async bootstrap({ signal }) {
        this.signal = signal;
        const server = servers.get(this.id) ?? new LoroDoc();
        if (!server.getList('history').length) {
          const entry = server.getList('history').pushContainer(new LoroMap());
          entry.set('id', 'same-entry');
          entry.set('role', 'assistant');
          entry.set('finished', this.id.startsWith('idle-'));
          const item = entry
            .setContainer('items', new LoroList())
            .pushContainer(new LoroMap());
          item.set('type', 'tool_call');
          item.set('toolCallId', 'same-tool');
        }
        servers.set(this.id, server);
        this.version = server.version();
        return ok({
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: server.export({ mode: 'snapshot' }) },
          updates: [],
        });
      }
      readOnce(request) {
        this.request = request;
        return new Promise((resolve, reject) => {
          this.resolve = resolve;
          request.signal.addEventListener(
            'abort',
            () => reject(new Error('aborted')),
            { once: true },
          );
        });
      }
      push(text) {
        const server = servers.get(this.id);
        let entry = server.getList('history').get(0);
        if (!entry) {
          entry = server.getList('history').pushContainer(new LoroMap());
          // Deliberately collide across Sessions to exercise projection isolation.
          entry.set('id', 'same-entry');
          entry.set('role', 'assistant');
          const item = entry
            .setContainer('items', new LoroList())
            .pushContainer(new LoroMap());
          item.set('type', 'tool_call');
          item.set('toolCallId', 'same-tool');
        }
        entry.set('finished', false);
        entry.get('items').get(0).set('title', text);
        server.commit();
        const body = frame(
          server.export({ mode: 'update', from: this.version }),
        );
        this.version = server.version();
        this.resolve(
          ok({
            nextOffset: String(Number(this.request.offset) + 1),
            upToDate: true,
            closed: false,
            payload: { body },
          }),
        );
      }
    };
    const runtime = await loadRuntime();
    t.after(() => {
      runtime.stopSessions();
      delete globalThis.__sessionClient;
    });
    const open = async (id, workspace = 'w1') => {
      const ready = until(
        (e) =>
          e.sessionId === id &&
          e.type === 'session' &&
          e.data.status === 'live',
      );
      await runtime.openSession(
        id,
        workspace,
        async () => ({
          token: 'synthetic',
          gatewayBaseUrl: 'https://x.invalid',
        }),
        emit,
        async () => {},
      );
      return ready;
    };
    const client = (id) => clients.findLast((c) => c.id === id);
    await open('a');
    await open('b');
    await open('c');
    runtime.closeSession();
    for (const id of ['idle-one', 'idle-two', 'idle-three']) await open(id);
    assert.ok(
      ['a', 'b', 'c'].every((id) => !client(id).signal.aborted),
      'idle visits must not evict working sessions',
    );
    assert.ok(
      client('idle-one').signal.aborted && client('idle-two').signal.aborted,
      'idle sessions must not remain in the background LRU',
    );
    runtime.closeSession();
    assert.equal(client('idle-three').signal.aborted, true);
    await open('d');
    assert.equal(clients.filter((c) => !c.signal.aborted).length, 4);
    const background = until(
      (e) =>
        e.sessionId === 'a' &&
        e.type === 'sessionCache' &&
        e.data.entries.length,
    );
    client('a').push('changed while away');
    const cached = await background;
    assert.equal(cached.synced, true);
    assert.equal(cached.data.entries[0].items[0].title, 'changed while away');
    assert.equal(
      events.filter((e) => e.sessionId === 'a' && e.type === 'session').length,
      2,
    );

    await open('e');
    assert.equal(
      client('a').signal.aborted,
      true,
      'updates must not promote a',
    );
    const bCount = clients.filter((c) => c.id === 'b').length;
    await open('b');
    assert.equal(
      clients.filter((c) => c.id === 'b').length,
      bCount,
      'retained replica needs no bootstrap',
    );
    await open('f');
    assert.equal(client('c').signal.aborted, true, 'visiting b protects it');
    assert.equal(client('b').signal.aborted, false);

    const bUpdate = until(
      (e) =>
        e.sessionId === 'b' &&
        e.type === 'sessionCache' &&
        e.data.entries.length,
    );
    client('b').push('b version one');
    const before = await bUpdate;
    const fUpdate = until((e) => e.sessionId === 'f' && e.data.entries.length);
    client('f').push('different session');
    await fUpdate;
    const reopened = await open('b');
    assert.equal(reopened.data.entries[0].items[0].title, 'b version one');
    assert.equal(
      reopened.data.entries[0].items[0].rev,
      before.data.entries[0].items[0].rev,
    );
    assert.equal(
      (
        await runtime.itemDetail({
          sessionId: 'b',
          entryId: 'same-entry',
          itemId: 'same-tool',
        })
      ).rev,
      before.data.entries[0].items[0].rev,
    );

    runtime.closeSession();
    assert.equal(
      clients.filter((c) => !c.signal.aborted).length,
      3,
      'no foreground means only three subscriptions',
    );
    assert.equal(
      (await runtime.sendTurn({ sessionId: 'b', text: 'hidden' })).state,
      'not_sent',
    );
    const afterClose = until(
      (e) =>
        e.sessionId === 'b' &&
        e.type === 'sessionCache' &&
        e.data.entries[0]?.items[0]?.title === 'after close',
    );
    client('b').push('after close');
    await afterClose;
    const count = clients.length;
    assert.equal(
      (await open('b')).data.entries[0].items[0].title,
      'after close',
    );
    assert.equal(clients.length, count);

    // Queue an update on the oldest Session and evict before its cache timer fires.
    client('e').push('last before eviction');
    await new Promise((resolve) => setImmediate(resolve));
    await open('g');
    await open('h');
    assert.equal(client('e').signal.aborted, true);
    assert.ok(
      events.some(
        (e) =>
          e.sessionId === 'e' &&
          e.type === 'sessionCache' &&
          e.data.entries[0]?.items[0]?.title === 'last before eviction',
      ),
    );
    const oldClients = [...clients];
    await open('b', 'other-workspace');
    assert.ok(oldClients.every((c) => c.signal.aborted));
    await open('idle-start', 'other-workspace');
    const started = until(
      (e) =>
        e.sessionId === 'idle-start' && e.data.entries[0]?.finished === false,
    );
    client('idle-start').push('actually working now');
    await started;
    runtime.closeSession();
    assert.equal(
      client('idle-start').signal.aborted,
      false,
      'an idle foreground session enters the LRU once it starts working',
    );
    runtime.stopSessions();
    assert.ok(clients.every((c) => c.signal.aborted));
  },
);

test('closeSession does not abort an in-flight send or block a later send on the retained replica', async () => {
  let releaseExpand;
  const fixture = await openTestSession({
    onRpc: () => ({ result: { accepted: true } }),
  });
  const args = {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    cliType: 'builtin',
    agentType: 'grok',
    text: 'keep sending',
  };
  try {
    const sending = fixture.runtime.sendTurn(args, async (text) => {
      await new Promise((resolve) => {
        releaseExpand = resolve;
      });
      return text;
    });
    fixture.runtime.closeSession();
    releaseExpand();
    assert.equal((await sending).state, 'accepted');
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, text: 'second' })).state,
      'queued',
    );
  } finally {
    fixture.close();
  }
});

test(
  'ensureSession reserves a replica so visit-order LRU cannot evict it until release',
  { timeout: 15000 },
  async (t) => {
    const servers = new Map();
    const clients = [];
    const events = [];
    const waiters = [];
    const ok = (result) => ({ ok: true, result });
    const until = (predicate) =>
      new Promise((resolve) => waiters.push({ predicate, resolve }));
    const emit = (event) => {
      if (!event.session) return;
      const value = { ...event, data: JSON.parse(event.session) };
      events.push(value);
      for (const waiter of [...waiters]) {
        if (waiter.predicate(value)) {
          waiters.splice(waiters.indexOf(waiter), 1);
          waiter.resolve(value);
        }
      }
    };
    const grant = async () => ({
      token: 'synthetic',
      gatewayBaseUrl: 'https://x.invalid',
    });
    globalThis.__sessionClient = class {
      constructor({ url }) {
        this.id = decodeURIComponent(url).split(':s:')[1];
        clients.push(this);
      }
      async bootstrap({ signal }) {
        this.signal = signal;
        const server = servers.get(this.id) ?? new LoroDoc();
        if (!server.getList('history').length)
          server.getList('history').push({
            id: 'working',
            role: 'assistant',
            finished: false,
            items: [],
          });
        servers.set(this.id, server);
        this.version = server.version();
        return ok({
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: server.export({ mode: 'snapshot' }) },
          updates: [],
        });
      }
      readOnce(request) {
        this.request = request;
        return new Promise((resolve, reject) => {
          this.resolve = resolve;
          request.signal.addEventListener(
            'abort',
            () => reject(new Error('aborted')),
            { once: true },
          );
        });
      }
    };
    const runtime = await loadRuntime();
    t.after(() => {
      runtime.stopSessions();
      delete globalThis.__sessionClient;
    });
    const live = (id) =>
      until((e) => e.sessionId === id && e.data.status === 'live');
    const open = async (id) => {
      const ready = live(id);
      await runtime.openSession(id, 'w1', grant, emit, async () => {});
      return ready;
    };
    const ensure = async (id) => {
      const ready = live(id);
      await runtime.ensureSession(id, 'w1', grant, emit, async () => {});
      return ready;
    };
    const client = (id) => clients.findLast((c) => c.id === id);

    await ensure('held');
    assert.equal(
      events.filter((e) => e.sessionId === 'held' && e.type === 'session')
        .length,
      0,
      'ensure must not steal the foreground pointer',
    );
    const heldCount = clients.filter((c) => c.id === 'held').length;
    await ensure('held');
    assert.equal(
      clients.filter((c) => c.id === 'held').length,
      heldCount,
      'ensure of a live replica must not bootstrap again',
    );

    await open('b');
    await open('c');
    await open('d');
    await open('e');
    assert.equal(client('held').signal.aborted, false);
    assert.equal(
      clients.filter((c) => !c.signal.aborted).length,
      5,
      'one reserved replica sits outside the three background LRU slots',
    );

    runtime.releaseReserve('held');
    await open('f');
    await open('g');
    await open('h');
    await open('i');
    assert.equal(
      client('held').signal.aborted,
      true,
      'a graduated replica returns to visit-order eviction',
    );
  },
);

test(
  'eviction during authorization cannot start a late bootstrap',
  { timeout: 5000 },
  async (t) => {
    const bootstraps = [];
    globalThis.__sessionClient = class {
      constructor({ url }) {
        this.url = url;
      }
      async bootstrap() {
        bootstraps.push(this.url);
        return { ok: false, result: { code: 'synthetic_offline' } };
      }
    };
    const runtime = await loadRuntime();
    t.after(() => {
      runtime.stopSessions();
      delete globalThis.__sessionClient;
    });
    let authorize;
    const grant = new Promise((resolve) => {
      authorize = resolve;
    });
    const events = [];
    for (const id of ['late-a', 'late-b', 'late-c', 'late-d', 'late-e'])
      await runtime.openSession(
        id,
        'w1',
        () => grant,
        (e) => events.push(e),
        async () => {},
      );
    authorize({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' });
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(bootstraps.length, 1);
    assert.ok(
      bootstraps.every((url) => !decodeURIComponent(url).endsWith(':late-a')),
    );
    assert.ok(
      events
        .filter((e) => e.sessionId === 'late-a')
        .filter((e) => e.session)
        .every((e) => JSON.parse(e.session).status === 'syncing'),
    );
    const before = bootstraps.length;
    await runtime.openSession(
      'late-e',
      'w1',
      () => grant,
      () => {},
      async () => {},
    );
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(
      bootstraps.length,
      before,
      'opening a reconnecting Session reuses its automatic retry',
    );
  },
);

test(
  'session bootstrap and stream reads recover without another watch or writes',
  { timeout: 8000 },
  async (t) => {
    let bootstraps = 0;
    const reads = [];
    const events = [];
    const history = new LoroDoc();
    let recovered;
    const recovery = new Promise((resolve) => {
      recovered = resolve;
    });
    globalThis.__sessionClient = class {
      async bootstrap() {
        if (++bootstraps === 1) throw new Error('network unavailable');
        return {
          ok: true,
          result: {
            snapshotOffset: '7',
            snapshot: { body: history.export({ mode: 'snapshot' }) },
            updates: [],
            nextOffset: '7',
            cursor: 'cursor-7',
            upToDate: true,
          },
        };
      }
      async readOnce(request) {
        reads.push({ offset: request.offset, cursor: request.cursor });
        if (reads.length === 1)
          return { ok: false, result: { code: 'network_error' } };
        if (reads.length === 2)
          return {
            ok: true,
            result: {
              nextOffset: '8',
              cursor: 'cursor-8',
              upToDate: true,
              closed: false,
            },
          };
        recovered();
        return new Promise((resolve, reject) => {
          request.signal.addEventListener(
            'abort',
            () => reject(request.signal.reason),
            { once: true },
          );
        });
      }
      append() {
        assert.fail('read recovery must never append');
      }
    };
    const runtime = await loadRuntime();
    runtime.appendUserTurn(
      history,
      'saved-turn',
      'Existing message',
      'u1',
      {},
      '2026-09-11T00:00:00Z',
    );
    t.after(() => {
      runtime.stopSessions();
      delete globalThis.__sessionClient;
    });
    await runtime.openSession(
      'recovery',
      'w1',
      async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
      }),
      (event) => events.push(JSON.parse(event.session)),
      async () => {
        assert.fail('read recovery must never dispatch');
      },
    );
    await recovery;
    assert.equal(bootstraps, 2);
    assert.deepEqual(reads, [
      { offset: '7', cursor: 'cursor-7' },
      { offset: '7', cursor: 'cursor-7' },
      { offset: '8', cursor: 'cursor-8' },
    ]);
    assert.equal(events.at(-1).status, 'live');
    const firstLive = events.find((event) => event.status === 'live');
    assert.equal(firstLive.entries.length, 1);
    assert.deepEqual(events.at(-1).entries, firstLive.entries);
    assert.ok(events.every((event) => event.status !== 'offline'));
  },
);

test('busy turns use the OSS FIFO queue, durable before watermark; lost ACK is never replayed', async () => {
  let fail = false;
  const watermarks = [];
  const fixture = await openTestSession({
    failAppend: () => fail,
    markDispatch: async (sessionId, turnId, queued) => {
      assert.equal(queued, true);
      assert.ok(
        fixture.server.toJSON().mq.some((item) => item.userTurnId === turnId),
      );
      watermarks.push(turnId);
    },
  });
  try {
    const args = {
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      text: 'next',
      cliType: 'builtin',
      agentType: 'codex',
      modelId: 'picked',
    };
    // Catalog busy can arrive before the first assistant history entry.
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, queue: true })).state,
      'queued',
    );
    assert.equal((fixture.server.toJSON().history ?? []).length, 0);
    fixture.server.getMovableList('mq').delete(0, 1);
    watermarks.length = 0;
    fixture.server
      .getList('history')
      .push({ id: 'running', role: 'assistant', finished: false, items: [] });
    fixture.server.commit();
    await fixture.pushUpdate();
    const first = await fixture.runtime.sendTurn(args);
    const image = {
      type: 'image',
      imageId: 'queued-image',
      mimeType: 'image/png',
      sizeBytes: 12,
    };
    const second = await fixture.runtime.sendTurn({
      ...args,
      text: 'then',
      attachmentBlocks: [image],
    });
    assert.equal(first.state, 'queued');
    assert.equal(second.state, 'queued');
    assert.deepEqual(
      fixture.server.toJSON().mq.map((item) => item.userTurnId),
      [first.id, second.id],
    );
    assert.deepEqual(watermarks, [first.id, second.id]);
    assert.deepEqual(
      fixture.server.toJSON().mq[1].acpSessionConfig.inputBlocks,
      [{ type: 'text', text: 'then' }, image],
    );
    assert.equal(
      fixture.server.toJSON().history.length,
      1,
      'queue must not create a dispatchable user history entry',
    );
    assert.equal(
      fixture.server.toJSON().mq[0].acpSessionConfig.modelId,
      'picked',
    );
    assert.ok(
      fixture.appends.every((url) => !url.includes(':rpc:')),
      'queue must not call dispatch-turn',
    );
    const projected = fixture.runtime.projectSession(fixture.server, 'live');
    assert.deepEqual(
      projected.entries.slice(1).map((entry) => entry.status),
      ['queued', 'queued'],
    );
    assert.equal(projected.entries[1].items[0].text, 'next');
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, id: first.id })).state,
      'unknown',
    );
    fail = true;
    const lost = await fixture.runtime.sendTurn(args);
    assert.equal(lost.state, 'unknown');
    const count = fixture.appends.length;
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, id: lost.id })).state,
      'unknown',
    );
    assert.equal(fixture.appends.length, count);
    assert.equal(watermarks.length, 2);
  } finally {
    fixture.close();
  }
});

test('guide writes a steer history turn instead of the FIFO queue and retains its Role', async () => {
  const requests = [];
  const receipt = Promise.withResolvers();
  const fixture = await openTestSession({
    onEvent(event) {
      if (event.steerReceipt?.delivery === 'accepted')
        receipt.resolve(event.steerReceipt);
    },
    onRpc: (request) => {
      requests.push(request);
      const raw = fixture.server.toJSON();
      const entry = raw.history.find(
        (item) => item.id === request.params.userTurnId,
      );
      assert.equal(
        entry.status,
        'pending_apply',
        'guide intent must be durable before RPC',
      );
      assert.equal((raw.mq ?? []).length, 0);
      return { result: { applied: true } };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'role-input',
      role: 'user',
      finished: true,
      status: 'handled',
      items: [],
      inputConfig: {
        cliType: 'builtin',
        agentType: 'codex',
        agentRoleId: 'role-coder',
        agentRoleRevision: 3,
      },
    });
    fixture.server.getList('history').push({
      id: 'running',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    // A guide never moves the dispatch pointer, yet it is a send: the runtime
    // must hear of it to clear Later / Settled.
    const sends = [];
    fixture.runtime.setSessionSendObserver((id) => sends.push(id));
    const result = await fixture.runtime
      .sendTurn({
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'steer now',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
      })
      .finally(() => fixture.runtime.setSessionSendObserver(() => {}));
    assert.equal(result.state, 'uploaded');
    assert.deepEqual(sends, ['s1']);
    assert.deepEqual(await receipt.promise, {
      inputId: result.id,
      targetId: 'running',
      delivery: 'accepted',
    });
    const raw = fixture.server.toJSON();
    assert.equal((raw.mq ?? []).length, 0);
    const entry = raw.history.find((item) => item.id === result.id);
    assert.equal(entry.role, 'user');
    // Only execution may project processing. A client ACK is not a history write.
    assert.equal(entry.status, 'pending_apply');
    assert.equal(entry.inputConfig?._lodyDeliveryKind, undefined);
    const projected = fixture.runtime
      .projectSession(fixture.server, 'live')
      .entries.find((item) => item.id === result.id);
    assert.equal(projected.status, 'pending_apply');
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'session/steer');
    assert.equal(requests[0].params.expectedTurnId, 'running');
    assert.equal(requests[0].params.userTurnId, result.id);
    assert.equal(requests[0].params.inputConfig.agentRoleId, 'role-coder');
    assert.equal(requests[0].params.inputConfig.agentRoleRevision, 3);
    assert.equal(entry.inputConfig.agentRoleId, 'role-coder');
  } finally {
    fixture.close();
  }
});

test('foreground sends retain their replica through page changes and only released reserves enter the LRU', async () => {
  const fixture = await openTestSession({
    onRpc: () => ({ result: { accepted: true } }),
  });
  const grant = async () => ({
    token: 'synthetic',
    gatewayBaseUrl: 'https://x.invalid',
  });
  try {
    let resume;
    const send = fixture.runtime.sendTurn(
      {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'expanded',
        cliType: 'builtin',
        agentType: 'codex',
      },
      () =>
        new Promise((resolve) => {
          resume = resolve;
        }),
    );
    fixture.runtime.closeSession();
    for (let i = 0; i < 6; i++)
      await fixture.runtime.openSession(
        `visit-${i}`,
        'w1',
        grant,
        () => {},
        async () => {},
      );
    assert.ok(fixture.runtime.retainedSessionIds().includes('s1'));
    resume('expanded');
    assert.equal((await send).state, 'accepted');
    fixture.runtime.releaseReserve('s1');
    assert.ok(
      fixture.runtime.retainedSessionIds().includes('s1'),
      'a submitted turn stays subscribed before its first assistant event',
    );
    for (let i = 6; i < 10; i++) {
      await fixture.runtime.openSession(
        `visit-${i}`,
        'w1',
        grant,
        () => {},
        async () => {},
      );
      await new Promise((resolve) => setImmediate(resolve));
    }
    assert.ok(!fixture.runtime.retainedSessionIds().includes('s1'));
  } finally {
    fixture.close();
  }
});

test('completed background work retires its idle replica without reporting a failure', async () => {
  const fixture = await openTestSession({
    onRpc: () => ({ result: { accepted: true } }),
  });
  try {
    const sent = await fixture.runtime.sendTurn({
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      text: 'finish offscreen',
      cliType: 'builtin',
      agentType: 'codex',
      backgroundTaskId: 'completion',
    });
    assert.equal(sent.state, 'accepted');
    fixture.runtime.releaseReserve('s1');
    fixture.runtime.closeSession();
    fixture.server.getList('history').push({
      id: 'reply',
      role: 'assistant',
      userTurnId: sent.id,
      finished: true,
      items: [],
    });
    await fixture.pushUpdate();
    assert.deepEqual(fixture.background.at(-1), {
      id: 'completion',
      state: 'completed',
    });
    assert.deepEqual(fixture.runtime.retainedSessionIds(), []);
  } finally {
    fixture.close();
  }
});

test('restoring ordinary background visits does not reserve them', async () => {
  const fixture = await openTestSession();
  const grant = async () => ({
    token: 'synthetic',
    gatewayBaseUrl: 'https://x.invalid',
  });
  try {
    fixture.runtime.stopSessions();
    for (const id of ['old-a', 'old-b', 'old-c'])
      await fixture.runtime.openSession(
        id,
        'w1',
        grant,
        () => {},
        async () => {},
        false,
      );
    for (let i = 0; i < 6; i++)
      await fixture.runtime.openSession(
        `new-${i}`,
        'w1',
        grant,
        () => {},
        async () => {},
      );
    assert.ok(
      fixture.runtime.retainedSessionIds().every((id) => id.startsWith('new-')),
    );
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(fixture.runtime.retainedSessionIds().length, 1);
    assert.equal(fixture.runtime.reservedSessionIds().length, 0);
  } finally {
    fixture.close();
  }
});

test('a bound Steer never switches to a different assistant during preparation', async () => {
  const requests = [];
  const dispatch = Promise.withResolvers();
  const fixture = await openTestSession({
    onRpc(request) {
      requests.push(request);
      dispatch.resolve();
      return { result: { applied: true } };
    },
  });
  try {
    const history = fixture.server.getList('history');
    const running = {
      id: 'first',
      role: 'assistant',
      finished: false,
      items: [],
    };
    history.push(running);
    fixture.server.commit();
    await fixture.pushUpdate();
    const result = await fixture.runtime.sendTurn(
      {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'for the first turn',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
        steerTarget: 'first',
      },
      async (text) => {
        history.delete(0, 1);
        history.push({ ...running, finished: true });
        history.push({ ...running, id: 'second' });
        fixture.server.commit();
        await fixture.pushUpdate();
        return text;
      },
    );
    if (result.awaitingGuide) await dispatch.promise;
    const raw = fixture.server.toJSON();
    assert.deepEqual(
      {
        route: result.state,
        targets: requests.map((r) => r.params.expectedTurnId),
        history: raw.history
          .filter((e) => e.id === result.id)
          .map((e) => e.status),
        queued: (raw.mq ?? []).map((item) => item.userTurnId),
      },
      { route: 'queued', targets: [], history: [], queued: [result.id] },
    );
  } finally {
    await fixture.close();
  }
});

for (const [route, repairDispatch] of [
  ['queued', true],
  ['accepted', false],
  ['accepted', true],
]) {
  test(
    (repairDispatch ? 'Background repair: ' : '') +
      'Loro recovers a downgraded Steer after a lost ' +
      route +
      ' append acknowledgement',
    async (t) => {
      const id = '00000000-0000-4000-8000-000000000753';
      const meta = { userId: 'u1', machineId: 'm1', historyBackend: 'loro' };
      const dispatched = [],
        rpc = [];
      let fail = true;
      const fixture = await openTestSession({
        target: { backend: 'loro', machineId: 'm1' },
        seedServer(doc) {
          if (route === 'queued')
            doc.getList('history').push({
              id: 'newer',
              role: 'assistant',
              finished: false,
              items: [],
            });
          doc.commit();
        },
        afterAppend(url) {
          if (fail && !url.includes(':rpc:')) {
            fail = false;
            throw new Error('lost_ack');
          }
        },
        async markDispatch(_sid, input, queue = false) {
          dispatched.push([input, queue]);
          if (!queue) meta.latestUserMsgId = input;
        },
        onRpc(req) {
          rpc.push([req.method, req.params.userTurnId]);
          return { result: { accepted: true } };
        },
      });
      t.after(() => fixture.close());
      const sent = await fixture.runtime.sendTurn({
        sessionId: 's1',
        id,
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
        steerTarget: 'ended-turn',
        text: 'A fallback',
      });
      assert.equal(sent.state, 'unknown');
      fixture.runtime.stopSessions();
      const next = fixture.nextEmit();
      await fixture.reopen();
      await next;
      const retry = (options) =>
        fixture.runtime.actOnPendingInput(
          's1',
          id,
          'retry',
          () => ({ ...meta }),
          options,
        );
      assert.deepEqual(
        await retry({ steerTarget: 'ended-turn', readOnly: true }),
        { state: route },
      );
      assert.deepEqual([dispatched, rpc], [[], []]);
      assert.deepEqual(await retry({ repairDispatch }), { state: route });
      if (route === 'accepted')
        assert.deepEqual(await retry(), { state: 'accepted' });
      assert.deepEqual(dispatched, [[id, route === 'queued']]);
      assert.deepEqual(
        rpc,
        repairDispatch ? [] : [['session/dispatch-turn', id]],
      );
      const raw = fixture.server.toJSON();
      assert.equal(
        [...(raw.mq ?? []), ...(raw.history ?? [])].filter(
          (e) => e.userTurnId === id || e.id === id,
        ).length,
        1,
      );
    },
  );
}

for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' lets a new input preempt dispatch repair for a downgraded Steer',
    async (t) => {
      const seen = Promise.withResolvers(),
        proceed = Promise.withResolvers();
      const id = '00000000-0000-4000-8000-000000000754';
      const next = '00000000-0000-4000-8000-000000000755';
      const dispatched = [],
        rpc = [];
      const meta = { userId: 'u1', machineId: 'm1', historyBackend: backend };
      let paused = false;
      const fixture = await openTestSession({
        target: { backend, machineId: 'm1', protocolSupported: true },
        beforeBootstrap: () => {
          if (paused) {
            seen.resolve();
            return proceed.promise;
          }
        },
        markDispatch: async (_sid, input, queued) => {
          dispatched.push([input, queued]);
        },
        onRpc: (req) => {
          rpc.push(req.method);
          return { result: { accepted: true } };
        },
      });
      t.after(() => fixture.close());
      const send = (id) =>
        fixture.runtime.sendTurn({
          id,
          machineId: 'm1',
          userId: 'u1',
          sessionId: 's1',
          queue: true,
          agentType: 'codex',
          cliType: 'builtin',
          text: 'Ordinary queue',
        });
      assert.equal((await send(id)).state, 'queued');
      paused = true;
      const check = fixture.runtime
        .actOnPendingInput('s1', id, 'retry', () => ({ ...meta }), {
          repairDispatch: true,
        })
        .catch(() => 'cancelled');
      await seen.promise;
      paused = false;
      let sent;
      try {
        sent = await send(next);
      } finally {
        proceed.resolve();
      }
      const stopped = await check;
      assert.equal(sent.state, 'queued');
      assert.equal(stopped, 'cancelled');
      assert.deepEqual(dispatched, [
        [id, true],
        [next, true],
      ]);
      assert.deepEqual(rpc, []);
      assert.deepEqual(
        fixture.server
          .getMovableList('mq')
          .toJSON()
          .map((row) => row.userTurnId),
        [id, next],
      );
    },
  );
}

async function interruptedQueueMove(
  t,
  {
    backend = 'roost',
    guide = true,
    failure = 'before_remove',
    paused = false,
    beforeBootstrap,
    beforeDispatch,
    steerReply,
    beforeMove,
    attachmentBlocks,
    afterWrite,
  } = {},
) {
  const source = '00000000-0000-4000-8000-000000000751';
  const inputId = paused ? 'queue-resend:' + source : source;
  const running = {
    id: 'bound',
    role: 'assistant',
    finished: false,
    timestamp: '2026-11-01T00:00:01.000Z',
    items: [{ itemId: 'a', type: 'text', text: 'Working' }],
  };
  const producer =
    backend === 'roost'
      ? await createRoostFrameProducer('w1', 's1', 43)
      : undefined;
  if (producer) t.after(() => producer.close());
  const roostServer = producer ? createMockRoostStreamsServer() : undefined;
  if (producer && guide)
    roostServer.appendItems(await producer.acceptTurn(running));
  const requests = [],
    dispatches = [];
  const meta = { userId: 'u1', machineId: 'm1', historyBackend: backend };
  let step = -1;
  const remove = producer && (guide || paused) ? 2 : 1;
  const target = { backend, machineId: 'm1', protocolSupported: true };
  const fixture = await openTestSession({
    target,
    roostServer,
    beforeBootstrap,
    seedServer(doc) {
      if (!producer && guide) doc.getList('history').push(running);
      if (paused) {
        const item = doc.getMovableList('mq').pushContainer(new LoroMap());
        for (const [key, val] of Object.entries({
          userTurnId: source,
          userId: 'u1',
          timestamp: '2026-11-01T00:00:00.000Z',
          paused: true,
          userName: 'Former label',
          task: 'Resume this',
        }))
          item.set(key, val);
        const config = item.setContainer('acpSessionConfig', new LoroMap());
        for (const [key, val] of Object.entries({
          cliType: 'builtin',
          agentType: 'codex',
          prompt: 'Resume this',
          inputBlocks: [{ type: 'text', text: 'Resume this' }],
        }))
          config.set(key, val);
      }
      doc.commit();
    },
    failAppend(url) {
      if (step < 0 || url.includes(':rpc:')) return false;
      step++;
      return step === remove && failure === 'before_remove';
    },
    async afterAppend(url) {
      if (step < 0 || url.includes(':rpc:')) return;
      if (step === remove && failure === 'lost_remove')
        throw new Error('lost_queue_ack');
      if (step === 1 && failure === 'lost_control')
        throw new Error('lost_receipt_ack');
      await afterWrite?.(step, fixture);
    },
    onRpc(request) {
      requests.push([request.method, request.params.userTurnId]);
      if (request.method === 'session/steer' && steerReply)
        return { result: steerReply };
      return { result: { applied: true, accepted: true } };
    },
    async markDispatch(_sid, id, queued, repair) {
      if (queued) return;
      await beforeDispatch?.(meta);
      if (repair && !repair.eligible(meta.latestUserMsgId))
        throw new Error('steer_recovery_superseded');
      dispatches.push(id);
      meta.latestUserMsgId = id;
    },
  });
  t.after(() => fixture.close());
  const { runtime, server } = fixture;
  const common = { sessionId: 's1', machineId: 'm1', userId: 'u1' };
  if (!paused) {
    const sent = await runtime.sendTurn({
      ...common,
      id: source,
      text: 'Queued only once',
      attachmentBlocks,
      queue: true,
      agentType: 'codex',
      cliType: 'builtin',
    });
    assert.equal(sent.state, 'queued');
  }
  const list = server.getMovableList('mq');
  const queueSourceCid = list.get(0).id;
  const visible = (s) =>
    s.queuedMessages?.some((item) => item.cid === queueSourceCid);
  const page =
    fixture.events.find(visible) ?? (await fixture.nextEmit(visible));
  const queueSourceRevision = page.queuedMessages.find(
    (item) => item.cid === queueSourceCid,
  ).revision;
  assert.equal(queueSourceRevision?.length, 64);
  const recovery = {
    queueSourceId: source,
    queueSourceCid,
    queueSourceRevision,
    ...(guide ? { steerTarget: running.id } : {}),
  };
  const move = () =>
    guide
      ? runtime.controlTurn({
          ...common,
          action: 'steer',
          turnId: running.id,
          messageId: source,
          queueSourceCid,
          queueSourceRevision,
        })
      : runtime.manageMessageQueue({
          ...common,
          action: 'send',
          itemId: queueSourceCid,
          queueSourceCid,
          queueSourceRevision,
        });
  const retry = (opts = {}) =>
    runtime.actOnPendingInput('s1', inputId, 'retry', () => ({ ...meta }), {
      ...recovery,
      ...opts,
    });
  const reopen = async () => {
    runtime.stopSessions();
    const next = fixture.nextEmit();
    await fixture.reopen();
    return next;
  };
  await beforeMove?.(fixture);
  step = 0;
  const result = await move().catch((e) => ({
    state: 'error',
    reason: e.message,
  }));
  step = -1;
  if (failure)
    assert.ok(
      ['unknown', 'error'].includes(result.state),
      JSON.stringify(result),
    );
  return {
    fixture,
    source,
    inputId,
    meta,
    requests,
    dispatches,
    list,
    move,
    retry,
    reopen,
    result,
    queueSourceCid,
    target,
  };
}

test('Roost queue transfer shares a single dispatch marker with a live retry', async (t) => {
  const entered = Promise.withResolvers(),
    release = Promise.withResolvers();
  let phase = 'initial';
  const { retry, meta, dispatches, list, inputId, result, fixture } =
    await interruptedQueueMove(t, {
      guide: false,
      failure: null,
      beforeDispatch: async () => {
        if (phase === 'initial') {
          phase = 'retry';
          throw new Error('metadata_offline');
        }
        if (phase === 'retry') {
          phase = 'held';
          entered.resolve();
          await release.promise;
        }
      },
    });
  assert.equal(result.state, 'ok');
  await entered.promise;
  assert.equal(list.length, 0);
  const accelerated = fixture.nextEmit((page) =>
    page.entries.some((turn) => turn.id === inputId && turn.delivered === true),
  );
  let during;
  try {
    during = {
      result: await retry(),
      latest: meta.latestUserMsgId,
      published: [...dispatches],
    };
  } finally {
    release.resolve();
  }
  await accelerated;
  assert.deepEqual(await retry(), { state: 'accepted' });
  assert.equal(meta.latestUserMsgId, inputId);
  assert.deepEqual(dispatches, [inputId]);
  assert.deepEqual(during, {
    result: { state: 'pending' },
    latest: undefined,
    published: [],
  });
});

test('Roost queue transfer retains the attachment when both stores contain its body', async (t) => {
  const image = {
    type: 'image',
    imageId: 'queued-image',
    mimeType: 'image/png',
    sizeBytes: 12,
  };
  const { retry, reopen, list, fixture, inputId, requests } =
    await interruptedQueueMove(t, { attachmentBlocks: [image] });
  await reopen();
  assert.deepEqual(await retry(), { state: 'steer_unknown' });
  assert.equal(list.length, 0);
  const turns = (await fixture.runtime.readyHistory('s1')).filter(
    (turn) => turn.id === inputId,
  );
  assert.equal(turns.length, 1);
  assert.equal(
    turns[0].items.find((item) => item.type === 'image')?.imageId,
    image.imageId,
  );
  assert.deepEqual(requests, []);
});

test('Roost queue transfer waits for history upload and current write access before retiring its source', async (t) => {
  const {
    fixture,
    list,
    target,
    inputId,
    requests,
    dispatches,
    retry,
    reopen,
  } = await interruptedQueueMove(t, {
    beforeMove: ({ roostServer }) => roostServer.setReadOnlyPosts(true),
  });
  const turns = async () =>
    (await fixture.runtime.readyHistory('s1')).filter(
      (turn) => turn.id === inputId,
    );
  await assert.rejects(retry(), { status: 403 });
  assert.deepEqual(
    (await turns()).map((turn) => turn.status),
    ['pending_apply'],
  );
  assert.equal(list.length, 1);
  assert.deepEqual(fixture.roostServer.postedBatches, []);
  fixture.roostServer.setReadOnlyPosts(false);
  await reopen();
  target.workspaceReadOnly = true;
  assert.deepEqual(await retry(), { state: 'pending' });
  assert.equal(list.length, 1);
  assert.ok(fixture.roostServer.postedBatches.length > 0);
  target.workspaceReadOnly = false;
  assert.deepEqual(await retry(), { state: 'steer_unknown' });
  assert.equal(list.length, 0);
  assert.deepEqual(
    (await turns()).map((turn) => turn.status),
    ['pending_apply'],
  );
  assert.deepEqual([requests, dispatches], [[], []]);
});

for (const guide of [true, false]) {
  test(
    'Roost matches the paused source container for an interrupted ' +
      (guide ? 'Steer' : 'Send'),
    async (t) => {
      const { list, retry, inputId, reopen, requests, dispatches, fixture } =
        await interruptedQueueMove(t, { paused: true, guide });
      assert.equal(list.length, 1);
      const timestamp = list.get(0).get('timestamp');
      await reopen();
      assert.deepEqual(await retry({ queueSourceCid: 'foreign' }), {
        state: 'pending',
      });
      assert.equal(list.length, 1);
      assert.deepEqual(await retry(), {
        state: guide ? 'steer_unknown' : 'accepted',
      });
      assert.equal(list.length, 0);
      const rows = fixture.runtime
        .sessionHistory('s1')
        .filter((row) => row.id === inputId);
      assert.deepEqual(
        rows.map((t) => t.status),
        [guide ? 'pending_apply' : 'pending'],
      );
      assert.equal(rows[0].timestamp, timestamp);
      assert.equal(rows[0].author?.name, undefined);
      assert.deepEqual(requests, []);
      assert.deepEqual(dispatches, guide ? [] : [inputId]);
    },
  );
}

for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' queue transfer rejects an edit after native staging and preserves the new body',
    async (t) => {
      const { list, move, reopen, retry, requests, dispatches, fixture } =
        await interruptedQueueMove(t, {
          backend,
          failure: backend === 'loro' ? 'before_remove' : 'lost_control',
        });
      list.get(0).set('task', 'Changed elsewhere');
      list
        .get(0)
        .get('acpSessionConfig')
        .set('inputBlocks', [{ type: 'text', text: 'Changed elsewhere' }]);
      fixture.server.commit();
      await reopen();
      await assert.rejects(move(), /message_not_queued/);
      assert.deepEqual(await retry(), { state: 'queued' });
      assert.equal(list.get(0).get('task'), 'Changed elsewhere');
      assert.deepEqual(requests, []);
      assert.deepEqual(dispatches, []);
    },
  );
}
test('Roost queue transfer rechecks the source after signing and before persisting history', async (t) => {
  const { list, source, reopen, requests, dispatches, fixture } =
    await interruptedQueueMove(t, { failure: 'lost_control' });
  await reopen();
  const original = list.get(0);
  const result = await fixture.runtime.manageMessageQueue(
    {
      sessionId: 's1',
      action: 'send',
      machineId: 'm1',
      userId: 'u1',
      itemId: source,
    },
    undefined,
    undefined,
    undefined,
    async () => {
      original.set('task', 'New task');
      original
        .get('acpSessionConfig')
        .set('inputBlocks', [{ type: 'text', text: 'New task' }]);
      fixture.server.commit();
      await fixture.pushUpdate();
      return 'synthetic';
    },
  );
  assert.equal(result.state, 'unknown');
  assert.equal(list.get(0).get('task'), 'New task');
  await reopen();
  assert.equal(
    fixture.runtime.sessionHistory('s1').some((turn) => turn.id === source),
    false,
  );
  assert.deepEqual(requests, []);
  assert.deepEqual(dispatches, []);
});

test('Roost queue recovery refuses an edit, a changed target, owner or replacement container', async (t) => {
  const { list, reopen, retry, requests, dispatches, fixture, meta, source } =
    await interruptedQueueMove(t);
  await reopen();
  await assert.rejects(
    retry({ queueSourceId: 'different' }),
    /invalid_queue_source/,
  );
  assert.deepEqual(await retry({ steerTarget: 'new-assistant' }), {
    state: 'pending',
  });
  meta.userId = 'other';
  await assert.rejects(retry(), /input_owner_changed/);
  meta.userId = 'u1';
  const row = list.get(0);
  row.set('task', 'Edited task');
  fixture.server.commit();
  assert.deepEqual(await retry(), { state: 'pending' });
  assert.deepEqual(await retry({ queueSourceRevision: undefined }), {
    state: 'pending',
  });
  const config = row.get('acpSessionConfig');
  config.set('prompt', 'Edited');
  config.set('inputBlocks', [{ type: 'text', text: 'Edited' }]);
  fixture.server.commit();
  assert.deepEqual(await retry({ queueSourceRevision: undefined }), {
    state: 'pending',
  });
  assert.equal(list.get(0).get('task'), 'Edited task');
  list.delete(0, 1);
  const replaced = list.pushContainer(new LoroMap());
  replaced.set('userTurnId', source);
  replaced.set('userId', 'u1');
  fixture.server.commit();
  assert.deepEqual(await retry(), { state: 'pending' });
  assert.equal(list.get(0).id, replaced.id);
  assert.deepEqual(requests, []);
  assert.deepEqual(dispatches, []);
});

test('Roost refuses to remove a source belonging to another Steer operation or a duplicate queue ID', async (t) => {
  const { list, reopen, retry, fixture, meta, source, inputId, requests } =
    await interruptedQueueMove(t);
  await reopen();
  const operationId = 'steer:' + inputId;
  meta.steerOperationLedger = {
    [operationId]: {
      operationId,
      userTurnId: inputId,
      expectedTurnId: 'different',
      phase: 'submitted',
      delivery: 'applied',
    },
  };
  assert.deepEqual(await retry(), { state: 'pending' });
  assert.equal(list.length, 1);
  delete meta.steerOperationLedger;
  const duplicate = list.pushContainer(new LoroMap());
  duplicate.set('userTurnId', source);
  duplicate.set('userId', 'u1');
  fixture.server.commit();
  assert.deepEqual(await retry(), { state: 'pending' });
  assert.equal(list.length, 2);
  assert.deepEqual(requests, []);
});

for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' cancels a late queue transfer read before local removal or a new send',
    async (t) => {
      let gate;
      const { fixture, retry, reopen, list, inputId, requests, dispatches } =
        await interruptedQueueMove(t, {
          backend,
          beforeBootstrap: () => gate?.(),
        });
      await reopen();
      for (const forget of [true, false]) {
        const seen = Promise.withResolvers(),
          proceed = Promise.withResolvers();
        gate = () => {
          seen.resolve();
          return proceed.promise;
        };
        const stopped = assert.rejects(retry());
        await seen.promise;
        gate = undefined;
        try {
          if (forget)
            await fixture.runtime.actOnPendingInput('s1', inputId, 'forget');
          else {
            const next = await fixture.runtime.sendTurn({
              sessionId: 's1',
              userId: 'u1',
              machineId: 'm1',
              id: '00000000-0000-4000-8000-000000000752',
              queue: true,
              text: 'Next input',
              cliType: 'builtin',
              agentType: 'codex',
            });
            assert.equal(next.state, 'queued');
          }
        } finally {
          proceed.resolve();
          await stopped;
        }
        assert.equal(list.get(0).get('userTurnId'), inputId);
        assert.deepEqual([requests, dispatches], [[], []]);
      }
      assert.equal(list.length, 2);
    },
  );

  test(
    backend +
      ' queue transfer never replaces a newer pointer while waiting to commit',
    async (t) => {
      const { reopen, retry, list, requests, dispatches, meta } =
        await interruptedQueueMove(t, {
          backend,
          guide: false,
          failure: backend === 'loro' ? 'lost_remove' : 'before_remove',
          beforeDispatch(current) {
            current.latestUserMsgId = 'newer';
          },
        });
      await reopen();
      await assert.rejects(retry(), /steer_recovery_superseded/);
      assert.equal(meta.latestUserMsgId, 'newer');
      assert.equal(list.length, 0);
      assert.deepEqual([requests, dispatches], [[], []]);
    },
  );
}

test('Roost interrupted cleanup tolerates another lost response and preserves a sibling', async (t) => {
  const { list, retry, reopen, requests, dispatches, fixture, inputId, meta } =
    await interruptedQueueMove(t);
  const sibling = list.pushContainer(new LoroMap());
  sibling.set('userTurnId', 'unrelated');
  sibling.set('userId', 'u1');
  sibling.set('task', 'unrelated');
  fixture.server.commit();
  await reopen();
  const original = globalThis.__sessionClient.prototype.append;
  const cut = t.mock.method(
    globalThis.__sessionClient.prototype,
    'append',
    async function (...args) {
      const result = await original.apply(this, args);
      if (!this.url.includes(':rpc:')) throw new Error('lost_dequeue_ack');
      return result;
    },
  );
  await assert.rejects(retry(), /lost_dequeue_ack/);
  cut.mock.restore();
  meta.steerTurnStatuses = { [inputId]: 'handled' };
  await reopen();
  assert.deepEqual(await retry(), { state: 'steer_applied' });
  assert.deepEqual(
    list.toJSON().map((item) => item.userTurnId),
    ['unrelated'],
  );
  assert.deepEqual(requests, []);
  assert.deepEqual(dispatches, []);
});

for (const marker of ['attemptId', 'turnIdHex']) {
  test(
    'Roost queue transfer survives a local storage failure at ' + marker,
    async (t) => {
      const original = IDBObjectStore.prototype.put;
      let interrupted = false;
      const write = t.mock.method(
        IDBObjectStore.prototype,
        'put',
        function (value, key) {
          if (
            !interrupted &&
            String(key?.[0]).endsWith('lody_roost_local_upload_pending_v1') &&
            new TextDecoder().decode(value).includes(marker)
          ) {
            interrupted = true;
            throw new DOMException('Storage full', 'QuotaExceededError');
          }
          return original.apply(this, arguments);
        },
      );
      const { list, retry, reopen, requests, dispatches, fixture, inputId } =
        await interruptedQueueMove(t, { failure: 'storage' });
      write.mock.restore();
      assert.ok(interrupted);
      assert.equal(list.length, 1);
      await reopen();
      const committed = marker === 'turnIdHex';
      assert.deepEqual(await retry(), {
        state: committed ? 'steer_unknown' : 'queued',
      });
      assert.equal(list.length, committed ? 0 : 1);
      assert.equal(
        fixture.runtime.sessionHistory('s1').filter((row) => row.id === inputId)
          .length,
        committed ? 1 : 0,
      );
      assert.deepEqual(requests, []);
      assert.deepEqual(dispatches, []);
    },
  );
}

test('Loro queue transfer unlocks a failed atomic append without closing the session', async (t) => {
  const { retry, move, list, requests, source } = await interruptedQueueMove(
    t,
    { backend: 'loro' },
  );
  assert.deepEqual(await retry(), { state: 'queued' });
  assert.equal(list.length, 1);
  assert.deepEqual(requests, []);
  assert.equal((await move()).state, 'applied');
  assert.equal(list.length, 0);
  assert.deepEqual(requests, [['session/steer', source]]);
});

test('Loro queue Steer repairs only the ordinary pointer after a delegated promotion', async (t) => {
  let offline = true;
  const { list, reopen, retry, requests, dispatches, inputId, result } =
    await interruptedQueueMove(t, {
      backend: 'loro',
      failure: null,
      steerReply: { applied: false, disposition: 'no-active-turn' },
      beforeDispatch() {
        if (offline) throw new Error('metadata_offline');
      },
    });
  assert.equal(result.state, 'not_applied');
  assert.equal(list.length, 0);
  offline = false;
  await reopen();
  assert.deepEqual(await retry({ readOnly: true }), { state: 'pending' });
  assert.deepEqual(dispatches, []);
  assert.deepEqual(await retry(), { state: 'steer_waiting' });
  await reopen();
  assert.deepEqual(await retry(), { state: 'steer_waiting' });
  assert.deepEqual(dispatches, [inputId]);
  assert.deepEqual(requests, [['session/steer', inputId]]);
});

test('Loro queue transfer repairs a lost ordinary dispatch pointer once, never resurrecting a terminal duplicate', async (t) => {
  const { list, reopen, retry, requests, dispatches, meta, inputId, fixture } =
    await interruptedQueueMove(t, {
      backend: 'loro',
      guide: false,
      failure: 'lost_remove',
    });
  assert.equal(list.length, 0);
  await reopen();
  assert.deepEqual(await retry(), { state: 'accepted' });
  assert.deepEqual(await retry(), { state: 'accepted' });
  assert.deepEqual(dispatches, [inputId]);
  const history = fixture.server.getList('history');
  history.push({ ...history.get(0).toJSON(), status: 'handled' });
  fixture.server.commit();
  meta.latestUserMsgId = undefined;
  assert.deepEqual(await retry(), { state: 'settled' });
  assert.deepEqual(dispatches, [inputId]);
  assert.deepEqual(requests, []);
});

for (const guide of [true, false]) {
  test(
    'Roost reopens a queue transfer split after history acceptance for ' +
      (guide ? 'Steer' : 'Send'),
    async (t) => {
      const { list, reopen, inputId, retry, requests, dispatches, fixture } =
        await interruptedQueueMove(t, { guide });
      assert.equal(list.length, 1);
      await reopen();
      const before = await retry({ readOnly: true });
      assert.equal(
        list.length,
        1,
        'only explicit transfer recovery may retire the source',
      );
      assert.deepEqual(dispatches, []);
      assert.deepEqual(requests, []);
      const first = await retry();
      const second = await retry();
      const history = fixture.runtime
        .sessionHistory('s1')
        .filter((turn) => turn.id === inputId);
      assert.deepEqual(
        {
          remaining: list.length,
          history: history.map((t) => t.status),
          states: [first.state, second.state],
          dispatches,
          requests,
        },
        {
          remaining: 0,
          history: [guide ? 'pending_apply' : 'pending'],
          states: guide
            ? ['steer_unknown', 'steer_unknown']
            : ['accepted', 'accepted'],
          dispatches: guide ? [] : [inputId],
          requests: [],
        },
        JSON.stringify(before),
      );
    },
  );
}
for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' reopens a queue transfer after the removal response is lost without resubmitting',
    async (t) => {
      const { list, reopen, inputId, retry, requests, dispatches, fixture } =
        await interruptedQueueMove(t, { backend, failure: 'lost_remove' });
      await reopen();
      assert.equal(list.length, 0);
      assert.deepEqual(await retry(), { state: 'steer_unknown' });
      assert.deepEqual(requests, []);
      assert.deepEqual(dispatches, []);
      assert.deepEqual(
        fixture.runtime
          .sessionHistory('s1')
          .filter((t) => t.id === inputId)
          .map((t) => t.status),
        ['pending_apply'],
      );
    },
  );
  test(
    backend +
      ' unlocks the original queued input when only control metadata landed',
    async (t) => {
      const { list, reopen, retry, requests, dispatches, move, source } =
        await interruptedQueueMove(t, {
          backend,
          failure: backend === 'loro' ? 'before_remove' : 'lost_control',
        });
      await reopen();
      assert.deepEqual(await retry(), { state: 'queued' });
      assert.equal(list.length, 1);
      assert.deepEqual(dispatches, []);
      assert.deepEqual(requests, []);
      assert.equal((await move()).state, 'applied');
      assert.equal(list.length, 0);
      assert.deepEqual(requests, [['session/steer', source]]);
    },
  );
}

for (const backend of ['loro', 'roost']) {
  test(
    backend + ' allows the next input while a queue Steer RPC is pending',
    async () => {
      const first = '00000000-0000-4000-8000-000000000741';
      const second = '00000000-0000-4000-8000-000000000742';
      const running = {
        id: 'active',
        role: 'assistant',
        finished: false,
        timestamp: '2026-11-01T00:00:01.000Z',
        items: [{ itemId: 'a', type: 'text', text: 'Working' }],
      };
      const roostServer = createMockRoostStreamsServer();
      const producer =
        backend === 'roost'
          ? await createRoostFrameProducer('w1', 's1', 39)
          : undefined;
      if (producer) roostServer.appendItems(await producer.acceptTurn(running));
      const started = Promise.withResolvers(),
        response = Promise.withResolvers(),
        received = Promise.withResolvers();
      const verdicts = [];
      const fixture = await openTestSession({
        target: { backend, machineId: 'm1', protocolSupported: true },
        roostServer,
        seedServer(doc) {
          if (!producer) {
            doc.getList('history').push(running);
            doc.commit();
          }
        },
        onEvent(event) {
          const receipt = event.steerReceipt;
          if (!receipt || receipt.delivery === 'confirming') return;
          verdicts.push([receipt.inputId, receipt.delivery]);
          if (receipt.inputId === second) received.resolve();
        },
        onRpc(request) {
          if (
            request.method === 'session/steer' &&
            request.params.userTurnId === first
          ) {
            started.resolve();
            return response.promise;
          }
          return { result: { applied: true } };
        },
      });
      const common = {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'codex',
      };
      let control;
      try {
        const queued = await fixture.runtime.sendTurn({
          ...common,
          id: first,
          text: 'in queue',
          queue: true,
        });
        assert.equal(queued.state, 'queued');
        control = fixture.runtime.controlTurn({
          action: 'steer',
          sessionId: 's1',
          machineId: 'm1',
          turnId: running.id,
          messageId: first,
          interrupt: false,
        });
        await Promise.race([
          started.promise,
          control.then(() => assert.fail('Steer returned without submission')),
        ]);
        assert.equal(fixture.server.getMovableList('mq').length, 0);
        const next = await fixture.runtime.sendTurn({
          ...common,
          id: second,
          text: 'next direction',
          guide: true,
          steerTarget: running.id,
        });
        assert.deepEqual(
          [next.state, next.awaitingGuide],
          ['uploaded', true],
          JSON.stringify(next),
        );
        await received.promise;
        assert.deepEqual(verdicts, [[second, 'accepted']]);
        response.resolve({ error: { message: 'lost_ack' } });
        assert.equal((await control).state, 'unknown');
        assert.deepEqual(verdicts, [
          [second, 'accepted'],
          [first, 'unknown'],
        ]);
      } finally {
        response.resolve({ error: { message: 'lost_ack' } });
        await control?.catch(() => {});
        await fixture.close();
        await producer?.close();
      }
    },
  );

  test(
    backend +
      ' reconciles a lost Steer receipt by exact identity after reopening',
    async () => {
      const id = '00000000-0000-4000-8000-000000000731';
      const running = {
        id: 'first',
        role: 'assistant',
        finished: false,
        timestamp: '2026-11-01T00:00:00.000Z',
        items: [{ itemId: 't', type: 'text', text: 'Working' }],
      };
      const roostServer = createMockRoostStreamsServer();
      const producer =
        backend === 'roost'
          ? await createRoostFrameProducer('w1', 's1', 38)
          : undefined;
      if (producer) roostServer.appendItems(await producer.acceptTurn(running));
      const requests = [],
        pointers = [];
      const failed = Promise.withResolvers();
      const fixture = await openTestSession({
        target: { backend, machineId: 'm1', protocolSupported: true },
        roostServer,
        markDispatch: async (_session, turn) => {
          pointers.push(turn);
        },
        onEvent(e) {
          if (
            e.backgroundWork?.id === 'work' &&
            e.backgroundWork.state === 'failed'
          )
            failed.resolve();
        },
        onRpc(request) {
          requests.push([request.method, request.params.userTurnId]);
          return { error: { message: 'lost_ack' } };
        },
      });
      try {
        if (!producer) {
          fixture.server.getList('history').push(running);
          fixture.server.commit();
          await fixture.pushUpdate();
        }
        const original = await fixture.runtime.sendTurn({
          sessionId: 's1',
          id,
          machineId: 'm1',
          userId: 'u1',
          text: 'a direction',
          cliType: 'builtin',
          agentType: 'codex',
          guide: true,
          steerTarget: 'first',
          backgroundTaskId: 'work',
        });
        assert.equal(original.awaitingGuide, true);
        await failed.promise;
        fixture.runtime.stopSessions();
        const next = fixture.nextEmit();
        await fixture.reopen();
        const reopened = await next;
        const pending = reopened.entries.find((e) => e.id === id);
        const target = {
          userId: 'u1',
          machineId: 'm1',
          historyBackend: backend,
        };
        const inspect = async (evidence) =>
          (
            await fixture.runtime.actOnPendingInput(
              's1',
              id,
              'retry',
              () => ({ ...target, ...evidence }),
              { readOnly: true, steerTarget: 'first' },
            )
          ).state;
        const operationId = 'steer:' + id;
        const applied = {
          operationId,
          userTurnId: id,
          expectedTurnId: 'first',
          phase: 'settled',
          delivery: 'applied',
          status: 'processing',
          cancellationPolicy: 'promote',
          updatedAt: 1,
        };
        const before = await inspect({});
        const unrelated = await inspect({
          steerOperationLedger: {
            [operationId]: { ...applied, expectedTurnId: 'second' },
          },
        });
        const actual = await inspect({
          steerOperationLedger: { [operationId]: applied },
        });
        const withOperation = (patch) =>
          inspect({
            steerOperationLedger: { [operationId]: { ...applied, ...patch } },
          });
        assert.equal(
          await withOperation({ phase: 'submitted', delivery: 'unknown' }),
          'steer_unknown',
        );
        assert.equal(
          await withOperation({ phase: 'prepared', delivery: 'not_submitted' }),
          'steer_unknown',
        );
        assert.equal(
          await withOperation({ userTurnId: 'unrelated' }),
          'steer_unknown',
        );
        assert.equal(
          await withOperation({ status: 'pending', delivery: 'not_applied' }),
          'steer_waiting',
        );
        assert.equal(
          await withOperation({
            status: 'pending',
            delivery: 'not_applied',
            cancellationPolicy: 'preserve',
          }),
          'steer_rejected',
        );
        assert.equal(
          await inspect({ steerTurnStatuses: { [id]: 'processing' } }),
          'steer_unknown',
        );
        assert.equal(
          await inspect({ steerTurnStatuses: { [id]: 'pending' } }),
          'steer_waiting',
        );
        const missing = '00000000-0000-4000-8000-000000000732';
        const missingOperation = 'steer:' + missing;
        const absent = await fixture.runtime.actOnPendingInput(
          's1',
          missing,
          'retry',
          () => ({
            ...target,
            steerOperationLedger: {
              [missingOperation]: {
                ...applied,
                operationId: missingOperation,
                userTurnId: missing,
                phase: 'submitted',
                delivery: 'unknown',
              },
            },
          }),
          { readOnly: true, steerTarget: 'first' },
        );
        assert.equal(
          absent.state,
          'steer_unknown',
          'A missing body cannot undo execution evidence',
        );
        assert.deepEqual(
          {
            status: pending?.status,
            delivery: pending?.delivery,
            before,
            unrelated,
            actual,
          },
          {
            status: 'pending_apply',
            delivery: 'unknown',
            before: 'steer_unknown',
            unrelated: 'steer_unknown',
            actual: 'steer_applied',
          },
        );
        assert.deepEqual(pointers, []);
        assert.deepEqual(requests, [['session/steer', id]]);
      } finally {
        await fixture.close();
        await producer?.close();
      }
    },
  );
}

test('guide rechecks the target after preparation and dispatches normally if it ended', async () => {
  const requests = [];
  const fixture = await openTestSession({
    onRpc: (request) => {
      requests.push(request);
      return { result: { accepted: true } };
    },
  });
  try {
    fixture.server
      .getList('history')
      .push({ id: 'running', role: 'assistant', finished: false, items: [] });
    fixture.server.commit();
    await fixture.pushUpdate();
    const result = await fixture.runtime.sendTurn(
      {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'follow-up',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
      },
      async (text) => {
        fixture.server.getList('history').delete(0, 1);
        fixture.server.getList('history').push({
          id: 'running',
          role: 'assistant',
          finished: true,
          items: [],
        });
        fixture.server.commit();
        await fixture.pushUpdate();
        fixture.runtime.closeSession();
        return text;
      },
    );
    assert.equal(result.state, 'accepted');
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'session/dispatch-turn');
    assert.equal(
      fixture.server.toJSON().history.find((entry) => entry.id === result.id)
        .status,
      'pending',
    );
  } finally {
    fixture.close();
  }
});

test('a Steer receipt distinguishes daemon ownership, lost verdicts and legacy promotion', async () => {
  for (const [reply, expected, loseMarker] of [
    [
      { applied: false, disposition: 'promotion-failed', recoveryOwned: true },
      'rejected',
    ],
    [
      { applied: false, disposition: 'stale-turn', recoveryOwned: true },
      'unknown',
    ],
    [
      { applied: false, disposition: 'unsupported', recoveryOwned: true },
      'waiting',
    ],
    [
      { applied: false, disposition: 'delivery-unknown', recoveryOwned: true },
      'unknown',
    ],
    [{ applied: true, userTurnId: 'another-input' }, 'unknown'],
    [{ applied: true, sessionId: 'another-session' }, 'unknown'],
    [{ applied: true, disposition: 'error' }, 'unknown'],
    [{ disposition: 'promotion-failed' }, 'unknown'],
    [{ applied: false, disposition: 'promotion-failed' }, 'waiting'],
    [{ applied: false, disposition: 'unsupported' }, 'waiting'],
    [{ applied: false, disposition: 'no-active-turn' }, 'waiting'],
    [{ applied: false, disposition: 'no-active-turn' }, 'rejected', true],
    [{ applied: false, disposition: 'promotion-failed' }, 'rejected', true],
  ]) {
    const done = Promise.withResolvers();
    const meta = { machineId: 'm1', userId: 'u1', historyBackend: 'loro' };
    let offline = loseMarker;
    const receipts = [],
      requests = [],
      pointers = [];
    const fixture = await openTestSession({
      seedServer(doc) {
        doc.getList('history').push({
          id: 'running',
          role: 'assistant',
          finished: false,
          items: [],
        });
        doc.commit();
      },
      markDispatch: async (_session, id, _queued, repair) => {
        if (offline) throw new Error('offline');
        const op = meta.steerOperationLedger?.['steer:' + id];
        if (
          (op &&
            !fixture.runtime.isDelegatedRefusal(
              op,
              id,
              repair.promotionTarget,
            )) ||
          !repair.eligible(meta.latestUserMsgId)
        )
          throw new Error('steer_recovery_superseded');
        pointers.push(id);
        meta.latestUserMsgId = id;
      },
      onEvent(event) {
        if (event.steerReceipt) receipts.push(event.steerReceipt);
        if (event.backgroundWork?.id === 'steer-done') done.resolve();
      },
      onRpc(request) {
        requests.push([request.method, request.params.userTurnId]);
        return {
          result:
            request.method === 'session/steer' ? reply : { accepted: true },
        };
      },
    });
    try {
      const result = await fixture.runtime.sendTurn({
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'direction',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
        steerTarget: 'running',
        backgroundTaskId: 'steer-done',
      });
      assert.equal(result.awaitingGuide, true);
      await done.promise;
      const legacy = expected === 'waiting' && !reply.recoveryOwned;
      assert.deepEqual(
        receipts,
        ['confirming', expected].map((delivery) => ({
          inputId: result.id,
          targetId: 'running',
          delivery,
        })),
        JSON.stringify(reply),
      );
      assert.deepEqual(pointers, legacy ? [result.id] : []);
      const methods = legacy
        ? ['session/steer', 'session/dispatch-turn']
        : ['session/steer'];
      assert.deepEqual(
        requests,
        methods.map((method) => [method, result.id]),
      );
      const copies = fixture.server
        .toJSON()
        .history.filter((entry) => entry.id === result.id);
      assert.deepEqual(
        copies.map((entry) => entry.status),
        [legacy || loseMarker ? 'pending' : 'pending_apply'],
      );
      if (!loseMarker) continue;
      fixture.runtime.stopSessions();
      const next = fixture.nextEmit();
      await fixture.reopen();
      await next;
      offline = false;
      const retry = (options) =>
        fixture.runtime.actOnPendingInput(
          's1',
          result.id,
          'retry',
          () => ({ ...meta }),
          { steerTarget: 'running', ...options },
        );
      if (reply.disposition === 'no-active-turn') {
        const operationId = 'steer:' + result.id;
        const refusal = {
          operationId,
          userTurnId: result.id,
          expectedTurnId: 'running',
          phase: 'settled',
          status: 'pending',
          delivery: 'not_applied',
          cancellationPolicy: 'preserve',
        };
        meta.steerOperationLedger = { [operationId]: refusal };
        for (const conflict of [
          { expectedTurnId: 'another' },
          { delivery: 'unknown' },
          { status: 'handled' },
          { cancellationPolicy: 'promote' },
        ]) {
          meta.steerOperationLedger[operationId] = { ...refusal, ...conflict };
          assert.deepEqual(await retry({ repairDispatch: true }), {
            state: 'steer_unknown',
          });
        }
        meta.steerOperationLedger[operationId] = refusal;
      }
      assert.deepEqual(await retry({ readOnly: true }), { state: 'pending' });
      assert.deepEqual(
        await retry({ repairDispatch: true, steerTarget: 'another' }),
        { state: 'steer_unknown' },
      );
      meta.latestUserMsgId = 'newer';
      assert.deepEqual(await retry({ repairDispatch: true }), {
        state: 'pending',
      });
      assert.deepEqual(pointers, []);
      delete meta.latestUserMsgId;
      assert.deepEqual(await retry({ repairDispatch: true }), {
        state: 'steer_waiting',
      });
      assert.deepEqual(await retry({ readOnly: true }), {
        state: 'steer_waiting',
      });
      assert.deepEqual(pointers, [result.id]);
      assert.deepEqual(requests, [['session/steer', result.id]]);
    } finally {
      await fixture.close();
    }
  }
});

test('a late legacy rejection cannot reclaim a started, removed or superseded turn', async () => {
  for (const state of [
    'seen',
    'processing',
    'handled',
    'removed',
    'newer',
    'metadata-first',
  ]) {
    const rpc = Promise.withResolvers(),
      done = Promise.withResolvers();
    const pointers = [],
      delivered = [];
    const fixture = await openTestSession({
      seedServer(doc) {
        doc.getList('history').push({
          id: 'active',
          role: 'assistant',
          finished: false,
          items: [],
        });
        doc.commit();
      },
      onEvent(event) {
        if (event.backgroundWork?.id === 'done') done.resolve();
      },
      markDispatch: async (_session, id, _queued, repair) => {
        if (!repair.eligible(state === 'metadata-first' ? 'next' : undefined))
          throw new Error('steer_recovery_superseded');
        pointers.push(id);
      },
      onRpc(request) {
        if (request.method === 'session/steer') return rpc.promise;
        delivered.push(request.params.userTurnId);
        return { result: { accepted: true } };
      },
    });
    try {
      const sent = await fixture.runtime.sendTurn({
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'direction',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
        steerTarget: 'active',
        backgroundTaskId: 'done',
      });
      assert.equal(sent.awaitingGuide, true);
      const history = fixture.server.getList('history');
      if (state === 'removed') history.delete(1, 1);
      else if (state === 'newer')
        history.push({
          id: 'next',
          role: 'user',
          status: 'pending',
          userId: 'u1',
          items: [],
        });
      else if (state !== 'metadata-first') history.get(1).set('status', state);
      if (state !== 'metadata-first') {
        fixture.server.commit();
        await fixture.pushUpdate();
      }
      rpc.resolve({
        result: { applied: false, disposition: 'promotion-failed' },
      });
      await done.promise;
      const expected = state === 'seen' ? [sent.id] : [];
      assert.deepEqual(pointers, expected, state);
      assert.deepEqual(delivered, expected, state);
      const turn = fixture.server
        .toJSON()
        .history.find((row) => row.id === sent.id);
      if (state === 'removed') assert.equal(turn, undefined);
      if (['seen', 'processing', 'handled'].includes(state))
        assert.equal(turn.status, state);
    } finally {
      await fixture.close();
    }
  }
});

test('guide continues offscreen and an uncertain or rejected steer never masquerades as an accepted send or replays', async () => {
  for (const outcome of ['applied', 'no-active-turn', 'lost-ack']) {
    const requests = [];
    const fixture = await openTestSession({
      onRpc: (request) => {
        requests.push(request.method);
        if (outcome === 'lost-ack') throw new Error('reply_stream_lost');
        return {
          result: {
            applied: outcome === 'applied',
            disposition: outcome,
            recoveryOwned: true,
          },
        };
      },
    });
    try {
      fixture.server
        .getList('history')
        .push({ id: 'running', role: 'assistant', finished: false, items: [] });
      fixture.server.commit();
      await fixture.pushUpdate();
      const args = {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'guide',
        cliType: 'builtin',
        agentType: 'codex',
        guide: true,
      };
      fixture.runtime.closeSession();
      const result = await fixture.runtime.sendTurn(args);
      assert.equal(result.state, 'uploaded');
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(requests, ['session/steer']);
      const appends = fixture.appends.length;
      assert.equal(
        (await fixture.runtime.sendTurn({ ...args, id: result.id })).state,
        'unknown',
      );
      assert.equal(fixture.appends.length, appends);
    } finally {
      fixture.close();
    }
  }
});

test('chat failures retain raw diagnostics and update when only metadata changes', async () => {
  const { projectSession } = await loadRuntime();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'failure');
  entry.set('role', 'system');
  const item = entry
    .setContainer('items', new LoroList())
    .pushContainer(new LoroMap());
  item.set('type', 'system_notice');
  item.set('name', 'chat_failed');
  item.set('meta', { reason: 'acp_unknown_error', message: 'raw\nerror' });
  doc.commit();
  const before = projectSession(doc, 'live');
  assert.equal(before.entries[0].items[0].meta.message, 'raw\nerror');
  item.set('meta', {
    reason: 'future_reason',
    code: 'future_code',
    message: 'updated',
  });
  doc.commit();
  const after = projectSession(doc, 'live');
  assert.deepEqual(after.entries[0].items[0].meta, {
    reason: 'future_reason',
    code: 'future_code',
    message: 'updated',
  });
  assert.ok(after.entries[0].rev > before.entries[0].rev);
  assert.ok(after.entries[0].items[0].rev > before.entries[0].items[0].rev);
  item.set('meta', { message: 42 });
  doc.commit();
  assert.equal(
    projectSession(doc, 'live').entries[0].items[0].meta.message,
    undefined,
  );
});

for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' keeps ten Steer identities across reversed acknowledgments and duplicate submission',
    async () => {
      const running = {
        id: 'running',
        role: 'assistant',
        finished: false,
        timestamp: '2026-11-01T00:00:00.000Z',
        items: [{ itemId: 'work', type: 'text', text: 'Working' }],
      };
      const roostServer = createMockRoostStreamsServer();
      const producer =
        backend === 'roost'
          ? await createRoostFrameProducer('w1', 's1', 41)
          : undefined;
      if (producer) roostServer.appendItems(await producer.acceptTurn(running));
      const turns = Array.from({ length: 10 }, (_, i) => ({
        id: '00000000-0000-4000-8000-00000000022' + i,
        text: 'Direction ' + i,
        requested: Promise.withResolvers(),
        receipt: Promise.withResolvers(),
      }));
      const requests = [];
      const fixture = await openTestSession({
        target: { backend, machineId: 'm1', protocolSupported: true },
        roostServer,
        onRpc(request) {
          if (request.method !== 'session/steer')
            return { result: { accepted: true } };
          const turn = turns.find((t) => t.id === request.params.userTurnId);
          requests.push(turn.id);
          turn.requested.resolve();
          return turn.receipt.promise;
        },
      });
      const send = ({ id, text }) =>
        fixture.runtime.sendTurn({
          id,
          text,
          guide: true,
          sessionId: 's1',
          machineId: 'm1',
          userId: 'u1',
          cliType: 'builtin',
          agentType: 'codex',
        });
      try {
        if (!producer) {
          fixture.server.getList('history').push(running);
          fixture.server.commit();
          await fixture.pushUpdate();
        }
        for (const turn of turns) {
          const result = await send(turn);
          assert.equal(result.state, 'uploaded');
          assert.equal(result.awaitingGuide, true);
          assert.equal(result.id, turn.id);
          await turn.requested.promise;
        }
        const acknowledged = new Set();
        for (const turn of turns.toReversed()) {
          const applied = fixture.nextEmit((s) =>
            s.entries.some(
              (e) => e.id === turn.id && e.delivery === 'accepted',
            ),
          );
          turn.receipt.resolve({ result: { applied: true } });
          const snapshot = await applied;
          acknowledged.add(turn.id);
          const users = snapshot.entries.filter((e) => e.role === 'user');
          assert.equal(new Set(users.map((e) => e.id)).size, users.length);
          for (const user of users) {
            const original = turns.find((t) => t.id === user.id);
            assert.equal(user.items[0].text, original.text);
            assert.equal(
              user.delivery === 'accepted',
              acknowledged.has(user.id),
            );
          }
          for (const id of acknowledged)
            assert.ok(users.some((e) => e.id === id));
        }
        assert.equal((await send(turns[3])).state, 'unknown');
        assert.deepEqual(
          requests,
          turns.map((t) => t.id),
        );
      } finally {
        for (const turn of turns)
          turn.receipt.resolve({ result: { applied: true } });
        await fixture.close();
        await producer?.close();
      }
    },
  );
}

test('multiple durable guides await independent receipts without locking the session or replaying', async () => {
  const receipts = new Map();
  const twoRequests = Promise.withResolvers(),
    thirdRequest = Promise.withResolvers();
  const delivered = new Map(),
    twoVerdicts = Promise.withResolvers(),
    thirdVerdict = Promise.withResolvers();
  const fixture = await openTestSession({
    onEvent({ steerReceipt }) {
      if (!steerReceipt || steerReceipt.delivery === 'confirming') return;
      delivered.set(steerReceipt.inputId, steerReceipt.delivery);
      if (delivered.size === 2) twoVerdicts.resolve();
      if (delivered.size === 3) thirdVerdict.resolve();
    },
    onRpc: (request) =>
      new Promise((resolve) => {
        receipts.set(request.params.userTurnId, resolve);
        if (receipts.size === 2) twoRequests.resolve();
        if (receipts.size === 3) thirdRequest.resolve();
      }),
  });
  try {
    fixture.server
      .getList('history')
      .push({ id: 'running', role: 'assistant', finished: false, items: [] });
    fixture.server.commit();
    await fixture.pushUpdate();
    const args = {
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      text: 'guide',
      cliType: 'builtin',
      agentType: 'codex',
      guide: true,
    };
    const first = await fixture.runtime.sendTurn(args);
    const second = await fixture.runtime.sendTurn(args);
    await twoRequests.promise;
    assert.equal(first.state, 'uploaded');
    assert.equal(second.state, 'uploaded');
    assert.notEqual(first.id, second.id);
    assert.equal(receipts.size, 2);
    assert.equal(
      fixture.server
        .toJSON()
        .history.filter((entry) => entry.status === 'pending_apply').length,
      2,
    );
    receipts.get(second.id)({ result: { applied: true } });
    receipts.get(first.id)({ error: { message: 'lost_ack' } });
    await twoVerdicts.promise;
    assert.equal(delivered.get(first.id), 'unknown');
    assert.equal(delivered.get(second.id), 'accepted');
    const history = fixture.server.toJSON().history;
    assert.equal(
      history.find((entry) => entry.id === second.id).status,
      'pending_apply',
    );
    assert.equal(
      history.find((entry) => entry.id === first.id).status,
      'pending_apply',
    );
    assert.equal(
      (await fixture.runtime.sendTurn({ ...args, id: first.id })).state,
      'unknown',
    );
    const third = await fixture.runtime.sendTurn(args);
    await thirdRequest.promise;
    assert.equal(third.state, 'uploaded');
    assert.equal(receipts.size, 3);
    receipts.get(third.id)({ result: { applied: true } });
    await thirdVerdict.promise;
  } finally {
    fixture.close();
  }
});

test('proposed documents preserve identity across streaming, completion and clearing', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'plan');
  entry.set('role', 'assistant');
  const items = entry.setContainer('items', new LoroList());
  const plan = items.pushContainer(new LoroMap());
  for (const [key, value] of Object.entries({
    type: 'proposed_plan',
    markdown: '# Plan',
    turnId: 'turn',
    status: 'delta',
    isLatest: true,
  }))
    plan.set(key, value);
  doc.commit();
  const first = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(first.markdown, '# Plan');
  plan.set('markdown', '# Plan\n\nComplete body');
  plan.set('status', 'completed');
  doc.commit();
  const complete = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(complete.itemId, first.itemId);
  assert.notEqual(complete.rev, first.rev);
  assert.equal(complete.markdown, '# Plan\n\nComplete body');
  assert.equal(complete.status, 'completed');
  plan.set('isLatest', false);
  doc.commit();
  const historical = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(historical.isLatest, false);
  assert.notEqual(historical.rev, complete.rev);
  plan.set('status', 'cleared');
  doc.commit();
  assert.equal(
    projectSession(doc, 'live').entries[0].items[0].status,
    'cleared',
  );
});

test('operation receipts project creation progress, replies, problems and uncertain batches without duplicate successes', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'operations');
  entry.set('role', 'system');
  const items = entry.setContainer('items', new LoroList());
  const target = { sessionId: 'child', userTurnId: 'user-turn' };
  const succeeded = {
    status: 'succeeded',
    target,
    assistantTurnId: 'answer',
    output: {
      text: '# Reply\n\nFull result',
      truncated: true,
      omittedBytes: 20,
    },
  };
  const receipt = {
    type: 'operation_completion',
    deliveryId: 'receipt',
    operationId: 'op_create',
    operationKind: 'session_create',
    progressMessageId: 'progress',
    completion: { type: 'result', value: { items: [succeeded] } },
  };
  function add(value) {
    const item = items.pushContainer(new LoroMap());
    for (const [key, field] of Object.entries(value)) item.set(key, field);
    return item;
  }
  const progress = add({
    type: 'operation_progress',
    operationId: 'op_create',
    operationKind: 'session_create',
    items: [{ target, label: 'Worker', status: 'running' }],
  });
  add(receipt);
  add({
    ...receipt,
    deliveryId: 'reply',
    operationKind: 'session_chat',
    completion: { type: 'result', value: { items: [succeeded] } },
  });
  add({
    ...receipt,
    deliveryId: 'mixed',
    completion: {
      type: 'result',
      value: {
        items: [
          succeeded,
          {
            status: 'failed',
            target,
            error: {
              code: 'failed',
              message: 'Command rejected',
              retryable: false,
            },
          },
          { status: 'cancelled', label: 'Unstarted' },
        ],
      },
    },
  });
  add({
    type: 'operation_completion_batch',
    batchId: '00000000-0000-4000-8000-000000000001',
    memberCount: 1,
    members: [receipt],
    deliveryStatus: 'settled',
  });
  add({
    type: 'operation_completion_batch',
    batchId: '00000000-0000-4000-8000-000000000002',
    memberCount: 2,
    members: [receipt],
    deliveryStatus: 'unknown',
  });
  add({
    ...receipt,
    deliveryId: 'error',
    completion: {
      type: 'error',
      error: {
        code: 'offline',
        message: 'Machine unavailable',
        retryable: true,
      },
    },
  });
  add({
    ...receipt,
    deliveryId: 'cancel',
    completion: {
      type: 'cancelled',
      partial: { items: [{ status: 'cancelled', target }] },
    },
  });
  doc.commit();
  const before = doc.toJSON();
  const projected = projectSession(doc, 'live').entries[0].items;
  assert.equal(projected[0].operation.cards[0].sessionId, 'child');
  assert.equal(projected[0].operation.cards[0].status, 'running');
  assert.deepEqual(projected[1].operation, { cards: [], notices: [] });
  assert.equal(projected[2].operation.cards[0].kind, 'reply');
  assert.equal(projected[2].operation.cards[0].replyTruncated, true);
  assert.equal(projected[2].operation.cards[0].reply, '# Reply\n\nFull result');
  assert.equal(projected[3].operation.cards.length, 1);
  assert.equal(projected[3].operation.cards[0].detail, 'Command rejected');
  assert.deepEqual(
    projected[3].operation.notices.map((n) => n.kind),
    ['partial', 'cancelled'],
  );
  assert.deepEqual(projected[4].operation, { cards: [], notices: [] });
  assert.equal(projected[5].operation.notices[0].kind, 'batchUnknown');
  assert.equal(projected[5].operation.notices[0].count, 2);
  assert.equal(projected[6].operation.notices[0].detail, 'Machine unavailable');
  assert.equal(projected[7].operation.cards[0].status, 'cancelled');
  assert.deepEqual(
    doc.toJSON().history,
    before.history,
    'Presentation must not alter durable receipts',
  );
  progress.set('items', [{ target, label: 'Worker', status: 'succeeded' }]);
  doc.commit();
  const updated = projectSession(doc, 'live').entries[0].items[0];
  assert.equal(updated.operation.cards[0].status, 'succeeded');
  assert.ok(updated.rev > projected[0].rev);
  const restored = new LoroDoc();
  restored.import(doc.export({ mode: 'snapshot' }));
  assert.deepEqual(
    projectSession(restored, 'live').entries[0].items.map((i) => i.operation),
    projectSession(doc, 'live').entries[0].items.map((i) => i.operation),
  );
});

test('operation progress projects session_chat and session_chat_many as reply cards while keeping creation progress as created', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const entry = doc.getList('history').pushContainer(new LoroMap());
  entry.set('id', 'chat-operations');
  entry.set('role', 'system');
  const items = entry.setContainer('items', new LoroList());
  function add(value) {
    const item = items.pushContainer(new LoroMap());
    for (const [key, field] of Object.entries(value)) item.set(key, field);
    return item;
  }
  const chatTarget = { sessionId: 'peer-1', userTurnId: 'turn-1' };
  const chatProgress = add({
    type: 'operation_progress',
    operationId: 'op_chat',
    operationKind: 'session_chat',
    items: [{ target: chatTarget, label: 'Reviewer', status: 'created' }],
  });
  add({
    type: 'operation_progress',
    operationId: 'op_chat_many',
    operationKind: 'session_chat_many',
    items: [
      {
        target: { sessionId: 'peer-a', userTurnId: 'turn-a' },
        label: 'Alpha',
        status: 'created',
      },
      {
        target: { sessionId: 'peer-b', userTurnId: 'turn-b' },
        label: 'Beta',
        status: 'running',
      },
      {
        target: { sessionId: 'peer-c', userTurnId: 'turn-c' },
        label: 'Gamma',
        status: 'succeeded',
      },
      {
        target: { sessionId: 'peer-d', userTurnId: 'turn-d' },
        label: 'Delta',
        status: 'failed',
      },
      {
        target: { sessionId: 'peer-e', userTurnId: 'turn-e' },
        label: 'Epsilon',
        status: 'cancelled',
      },
    ],
  });
  add({
    type: 'operation_progress',
    operationId: 'op_create',
    operationKind: 'session_create',
    items: [
      {
        target: { sessionId: 'child-1', userTurnId: 'create-turn-1' },
        label: 'Child 1',
        status: 'running',
      },
    ],
  });
  add({
    type: 'operation_progress',
    operationId: 'op_create_many',
    operationKind: 'session_create_many',
    items: [
      {
        target: { sessionId: 'child-2', userTurnId: 'create-turn-2' },
        label: 'Child 2',
        status: 'created',
      },
      {
        target: { sessionId: 'child-3', userTurnId: 'create-turn-3' },
        label: 'Child 3',
        status: 'succeeded',
      },
    ],
  });
  add({
    type: 'operation_completion',
    deliveryId: 'chat-receipt',
    operationId: 'op_chat',
    operationKind: 'session_chat',
    progressMessageId: 'chat-progress',
    completion: {
      type: 'result',
      value: {
        items: [
          {
            status: 'succeeded',
            target: chatTarget,
            label: 'Reviewer',
            assistantTurnId: 'ans-1',
            output: { text: 'Looks good' },
          },
        ],
      },
    },
  });
  add({
    type: 'operation_completion',
    deliveryId: 'chat-many-receipt',
    operationId: 'op_chat_many',
    operationKind: 'session_chat_many',
    progressMessageId: 'chat-many-progress',
    completion: {
      type: 'result',
      value: {
        items: [
          {
            status: 'succeeded',
            target: { sessionId: 'peer-c', userTurnId: 'turn-c' },
            label: 'Gamma',
            assistantTurnId: 'ans-c',
            output: { text: 'Gamma reply', truncated: true },
          },
        ],
      },
    },
  });
  add({
    type: 'operation_completion',
    deliveryId: 'create-many-receipt',
    operationId: 'op_create_many',
    operationKind: 'session_create_many',
    progressMessageId: 'create-many-progress',
    completion: {
      type: 'result',
      value: {
        items: [
          {
            status: 'succeeded',
            target: { sessionId: 'child-3', userTurnId: 'create-turn-3' },
            label: 'Child 3',
            assistantTurnId: 'ans-3',
          },
        ],
      },
    },
  });
  add({
    type: 'operation_progress',
    operationId: 'op_future',
    operationKind: 'session_future',
    items: [
      {
        target: { sessionId: 'peer-future', userTurnId: 'turn-future' },
        label: 'Future',
        status: 'running',
      },
    ],
  });
  add({
    type: 'operation_progress',
    operationId: 'op_malformed_target',
    operationKind: 'session_chat',
    items: [
      { label: 'Missing target', status: 'running' },
      {
        target: { sessionId: 'peer-ok', userTurnId: 'turn-ok' },
        label: 'Valid',
        status: 'running',
      },
    ],
  });
  doc.commit();

  const before = doc.toJSON();
  const projected = projectSession(doc, 'live').entries[0].items;
  assert.deepEqual(projected[0].operation, {
    cards: [
      {
        id: '0',
        kind: 'reply',
        sessionId: 'peer-1',
        label: 'Reviewer',
        status: 'created',
      },
    ],
    notices: [],
  });
  assert.deepEqual(projected[1].operation, {
    cards: [
      {
        id: '0',
        kind: 'reply',
        sessionId: 'peer-a',
        label: 'Alpha',
        status: 'created',
      },
      {
        id: '1',
        kind: 'reply',
        sessionId: 'peer-b',
        label: 'Beta',
        status: 'running',
      },
      {
        id: '2',
        kind: 'reply',
        sessionId: 'peer-c',
        label: 'Gamma',
        status: 'succeeded',
      },
      {
        id: '3',
        kind: 'reply',
        sessionId: 'peer-d',
        label: 'Delta',
        status: 'failed',
      },
      {
        id: '4',
        kind: 'reply',
        sessionId: 'peer-e',
        label: 'Epsilon',
        status: 'cancelled',
      },
    ],
    notices: [],
  });
  assert.equal(projected[2].operation.cards[0].kind, 'created');
  assert.deepEqual(
    projected[3].operation.cards.map((card) => ({
      kind: card.kind,
      status: card.status,
    })),
    [
      { kind: 'created', status: 'created' },
      { kind: 'created', status: 'succeeded' },
    ],
  );
  // session_chat and session_chat_many completions stay visible even with progressMessageId.
  assert.equal(projected[4].operation.cards.length, 1);
  assert.equal(projected[4].operation.cards[0].kind, 'reply');
  assert.equal(projected[4].operation.cards[0].reply, 'Looks good');
  assert.equal(projected[5].operation.cards.length, 1);
  assert.equal(projected[5].operation.cards[0].kind, 'reply');
  assert.equal(projected[5].operation.cards[0].reply, 'Gamma reply');
  assert.equal(projected[5].operation.cards[0].replyTruncated, true);
  // session_create_many completions remain suppressed when owned by progress.
  assert.deepEqual(projected[6].operation, { cards: [], notices: [] });
  assert.deepEqual(projected[7].operation, { cards: [], notices: [] });
  assert.deepEqual(projected[8].operation, {
    cards: [
      {
        id: '1',
        kind: 'reply',
        sessionId: 'peer-ok',
        label: 'Valid',
        status: 'running',
      },
    ],
    notices: [],
  });
  assert.deepEqual(doc.toJSON().history, before.history);

  let previousRev = projected[0].rev;
  for (const status of ['running', 'succeeded', 'failed', 'cancelled']) {
    chatProgress.set('items', [
      { target: chatTarget, label: 'Reviewer', status },
    ]);
    doc.commit();
    const next = projectSession(doc, 'live').entries[0].items[0];
    assert.equal(next.operation.cards[0].kind, 'reply');
    assert.equal(next.operation.cards[0].status, status);
    assert.equal(next.operation.cards[0].reply, undefined);
    assert.ok(next.rev > previousRev);
    previousRev = next.rev;
  }
});

test('windowed Loro projection reads full-history metadata and streams without full history.toJSON()', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const history = doc.getList('history');
  for (let turn = 0; turn < 30; turn++) {
    const user = history.pushContainer(new LoroMap());
    user.set('id', `u-${turn}`);
    user.set('role', 'user');
    user.set('status', 'handled');
    user.set('finished', true);
    user.set('timestamp', '2026-01-01T00:00:00Z');
    const uItems = user.setContainer('items', new LoroList());
    const uText = uItems.pushContainer(new LoroMap());
    uText.set('type', 'text');
    uText.setContainer('text', new LoroText()).insert(0, `prompt ${turn}`);
    const inputConfig = user.setContainer('inputConfig', new LoroMap());
    inputConfig.set('modeId', 'code');
    inputConfig.set('modelId', turn === 29 ? 'gpt-5' : 'gpt-4');
    if (turn === 0) {
      inputConfig.set('agentRoleId', 'role-pinned');
      inputConfig.set('mcpServerIds', ['docs']);
    }

    const assistant = history.pushContainer(new LoroMap());
    assistant.set('id', `a-${turn}`);
    assistant.set('role', 'assistant');
    assistant.set('userTurnId', `u-${turn}`);
    assistant.set('finished', turn < 29);
    const aItems = assistant.setContainer('items', new LoroList());
    if (turn === 1) {
      const compact = aItems.pushContainer(new LoroMap());
      compact.set('type', 'tool_call');
      compact.set('toolCallId', 'compact-old');
      compact.set('activityKind', 'context_compaction');
      compact.set('status', 'completed');
    }
    const tool = aItems.pushContainer(new LoroMap());
    tool.set('type', 'tool_call');
    tool.set('toolCallId', `tc-${turn}`);
    tool.set('kind', 'read');
    tool.set('status', 'completed');
    tool.set('title', `Read file ${turn}`);
    const prose = aItems.pushContainer(new LoroMap());
    prose.set('type', 'text');
    prose.setContainer('text', new LoroText()).insert(0, `reply ${turn}`);
  }
  doc.commit();

  const origDocToJSON = doc.toJSON;
  const origListToJSON = history.toJSON;
  doc.toJSON = () => {
    throw new Error('unexpected full doc.toJSON() during projection');
  };
  history.toJSON = () => {
    throw new Error('unexpected full history.toJSON() during projection');
  };
  try {
    const first = projectSession(
      doc,
      'live',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      54,
    );
    assert.equal(first.entries.length, 6);
    assert.equal(first.entries[0].id, 'u-27');
    assert.equal(first.billableTurnCount, 30);
    assert.equal(first.composer?.modelId, 'gpt-5');
    assert.equal(first.composer?.agentRoleId, 'role-pinned');
    assert.deepEqual(first.composer?.mcpServerIds, ['docs']);
    assert.equal(first.usage?.isContextCompacting, false);

    // Stream delta into the last assistant turn; untouched entries and tools stay cached.
    const lastItems = history.get(59).get('items');
    const lastProse = lastItems.get(1).get('text');
    lastProse.insert(lastProse.length, ' streaming chunk');
    doc.commit();

    const second = projectSession(
      doc,
      'live',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      54,
    );
    assert.strictEqual(second.entries[0], first.entries[0]);
    assert.strictEqual(second.entries[4], first.entries[4]);
    assert.strictEqual(second.entries[5].items[0], first.entries[5].items[0]);
    assert.equal(second.entries[5].items[1].text, 'reply 29 streaming chunk');
    assert.ok(second.entries[5].rev > first.entries[5].rev);

    // Live context compaction on the streaming turn flips isContextCompacting.
    const liveCompact = lastItems.pushContainer(new LoroMap());
    liveCompact.set('type', 'tool_call');
    liveCompact.set('toolCallId', 'compact-live');
    liveCompact.set('activityKind', 'context_compaction');
    liveCompact.set('status', 'in_progress');
    doc.commit();

    const third = projectSession(
      doc,
      'live',
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      54,
    );
    assert.equal(third.usage?.isContextCompacting, true);
  } finally {
    doc.toJSON = origDocToJSON;
    history.toJSON = origListToJSON;
    doc.free();
  }
});

test('Loro sendTurn uses local metadata and shallow staging without full history.toJSON()', async () => {
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
    seedServer(doc) {
      const history = doc.getList('history');
      for (let i = 0; i < 12; i++) {
        const user = history.pushContainer(new LoroMap());
        user.set('id', `u-${i}`);
        user.set('role', 'user');
        user.set('status', 'handled');
        user.set('finished', true);
        user.set('timestamp', '2026-01-01T00:00:00Z');
        const input = user.setContainer('inputConfig', new LoroMap());
        input.set('modeId', 'code');
        input.set('modelId', 'claude-sonnet');
        input.set('mcpServerIds', ['docs']);
        const assistant = history.pushContainer(new LoroMap());
        assistant.set('id', `a-${i}`);
        assistant.set('role', 'assistant');
        assistant.set('userTurnId', `u-${i}`);
        assistant.set('finished', true);
        const items = assistant.setContainer('items', new LoroList());
        const text = items
          .pushContainer(new LoroMap())
          .setContainer('text', new LoroText());
        for (let k = 0; k < 20; k++) {
          text.insert(text.length, `chunk-${k} `);
          doc.commit();
        }
      }
    },
  });
  try {
    const liveDoc = fixture.runtime.sessionDoc('s1');
    const liveHistory = liveDoc.getList('history');
    const origDocToJSON = liveDoc.toJSON;
    const origHistoryToJSON = liveHistory.toJSON;
    liveDoc.toJSON = () => {
      throw new Error('unexpected doc.toJSON() during sendTurn');
    };
    liveHistory.toJSON = () => {
      throw new Error('unexpected history.toJSON() during sendTurn');
    };
    try {
      const result = await fixture.runtime.sendTurn({
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'claude',
        text: 'follow up on long session',
      });
      assert.equal(result.state, 'accepted');
      assert.equal(fixture.server.getList('history').length, 25);
      const persisted = fixture.server.getList('history').get(24).toJSON();
      assert.equal(persisted.id, result.id);
      assert.equal(persisted.inputConfig.modelId, 'claude-sonnet');
      assert.deepEqual(persisted.inputConfig.mcpServerIds, ['docs']);
    } finally {
      liveDoc.toJSON = origDocToJSON;
      liveHistory.toJSON = origHistoryToJSON;
    }
  } finally {
    fixture.close();
  }
});

test('importUpdatesYielding yields between frames so pings run and honors abort', async () => {
  const runtime = await loadRuntime();
  const source = new LoroDoc();
  const frames = [];
  for (let i = 0; i < 6; i++) {
    const before = source.version();
    source.getList('history').push({ id: `t-${i}`, role: 'user', items: [] });
    source.commit();
    frames.push(frame(source.export({ mode: 'update', from: before })));
  }
  const combined = new Uint8Array(
    frames.reduce((sum, chunk) => sum + chunk.length, 0),
  );
  let offset = 0;
  for (const chunk of frames) {
    combined.set(chunk, offset);
    offset += chunk.length;
  }

  const target = new LoroDoc();
  const controller = new AbortController();
  let pingRanDuringImport = false;
  setTimeout(() => {
    pingRanDuringImport = target.getList('history').length < 6;
  }, 0);
  await runtime.importUpdatesYielding(target, combined, controller.signal, 0);
  assert.equal(pingRanDuringImport, true);
  assert.equal(target.getList('history').length, 6);
  target.free();

  const abortedTarget = new LoroDoc();
  const abortController = new AbortController();
  setTimeout(() => abortController.abort(new Error('cancelled')), 0);
  await assert.rejects(
    runtime.importUpdatesYielding(
      abortedTarget,
      combined,
      abortController.signal,
      0,
    ),
    /cancelled/,
  );
  assert.ok(abortedTarget.getList('history').length < 6);
  abortedTarget.free();
  source.free();
});

test('stopSessions during an in-flight send defers LoroDoc.free() until the send exits', async () => {
  const expandGate = Promise.withResolvers();
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
  });
  try {
    const pendingSend = fixture.runtime.sendTurn(
      {
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'claude',
        text: 'hello',
      },
      async (text) => {
        await expandGate.promise;
        return text;
      },
    );
    await new Promise((resolve) => setImmediate(resolve));
    fixture.runtime.stopSessions();
    expandGate.resolve();
    const result = await pendingSend;
    assert.equal(result.state, 'not_sent');
  } finally {
    fixture.close();
  }
});

test('stopSessions during an in-flight guide steer holds LoroDoc until steer settles', async () => {
  for (const mode of ['promotion-failed', 'applied']) {
    const steerGate = Promise.withResolvers();
    const backgroundWorkDone = Promise.withResolvers();
    const fixture = await openTestSession({
      resolveTarget: () => ({ backend: 'loro' }),
      seedServer(doc) {
        doc.getList('history').push({
          id: 'running',
          role: 'assistant',
          finished: false,
          items: [],
        });
        doc.commit();
      },
      readSession({ signal }) {
        return new Promise((_, reject) => {
          if (signal.aborted) reject(signal.reason);
          else
            signal.addEventListener('abort', () => reject(signal.reason), {
              once: true,
            });
        });
      },
      onEvent(event) {
        if (event.type === 'sessionCache' && event.backgroundWork)
          backgroundWorkDone.resolve(event.backgroundWork);
      },
      onRpc(request) {
        if (request.method === 'session/steer') return steerGate.promise;
        return { result: { accepted: true } };
      },
    });
    try {
      const liveDoc = fixture.runtime.sessionDoc('s1');
      let docFreed = false;
      const origFree = liveDoc.free.bind(liveDoc);
      liveDoc.free = () => {
        docFreed = true;
        return origFree();
      };

      const sent = await fixture.runtime.sendTurn({
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'codex',
        text: `guide during stop (${mode})`,
        guide: true,
        backgroundTaskId: `bg-${mode}`,
      });
      assert.equal(sent.state, 'uploaded');
      assert.equal(sent.awaitingGuide, true);
      await new Promise((resolve) => setImmediate(resolve));

      fixture.runtime.stopSessions();
      await new Promise((resolve) => setImmediate(resolve));
      assert.equal(
        docFreed,
        false,
        `LoroDoc should remain held while steer (${mode}) is in flight`,
      );

      if (mode === 'promotion-failed') {
        steerGate.resolve({
          result: { applied: false, disposition: 'promotion-failed' },
        });
      } else {
        steerGate.resolve({ result: { applied: true } });
      }

      const work = await backgroundWorkDone.promise;
      assert.equal(work.id, `bg-${mode}`);
      assert.equal(work.state, mode === 'applied' ? 'completed' : 'failed');
      assert.equal(docFreed, true);

      const persisted = fixture.server
        .toJSON()
        .history.find((entry) => entry.id === sent.id);
      assert.equal(
        persisted?.status,
        'pending_apply',
        'A retired session cannot write either an application verdict or a legacy activation',
      );
    } finally {
      fixture.close();
    }
  }
});

test('Roost tail-joins latest page, pages older chunks by cursor, restores to historyAnchorId on reopen, and exports full readyHistory', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 11);
  // Seed 46 turns across 3 chunks so the initial 40-turn tail-join leaves an older page.
  const chunks = [15, 15, 16];
  let index = 0;
  for (const count of chunks) {
    for (let i = 0; i < count; i++) {
      const id = `t-${String(index).padStart(2, '0')}`;
      await producer.runWithIdb(async () => {
        const parent = await producer.history.latestSealedTurn();
        await producer.history.accept(
          {
            kind: 'message',
            businessId: id,
            segmentId: 'primary',
            parents: parent ? [parent] : [],
            content: fromApplicationJson({
              id,
              role: index % 2 === 0 ? 'user' : 'assistant',
              timestamp: `2026-11-01T00:00:${String(index).padStart(2, '0')}.000Z`,
              status: 'completed',
              finished: true,
              items: [
                { itemId: `item-${id}`, type: 'text', text: `Msg ${index}` },
              ],
            }),
          },
          { seal: true },
        );
      });
      index += 1;
    }
    roostServer.appendItems(await producer.pullChunk());
  }
  let lastAnchorId;
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    onEvent(event) {
      if (event.type === 'session' && event.synced) {
        lastAnchorId = event.historyAnchorId;
      }
    },
  });
  try {
    const initial = fixture.events.at(-1);
    assert.equal(initial.status, 'live');
    assert.equal(initial.historyHasMore, true);
    assert.equal(initial.entries.at(-1).id, 't-45');
    assert.equal(lastAnchorId, initial.entries[0].id);

    const olderEvent = fixture.nextEmit(
      (snapshot) => snapshot.entries.length > initial.entries.length,
    );
    await fixture.runtime.loadOlderSession('s1');
    const expanded = await olderEvent;
    assert.equal(expanded.entries[0].id, 't-00');
    assert.equal(expanded.historyHasMore, false);
    assert.equal(lastAnchorId, 't-00');

    // Full export reads all 46 turns via readPublishedSnapshot.
    const full = await fixture.runtime.readyHistory('s1');
    assert.equal(full.length, 46);
    assert.equal(full[0].id, 't-00');
    assert.equal(full.at(-1).id, 't-45');

    // Close and reopen with historyAnchorId restores the window back to t-00.
    fixture.runtime.closeSession();
    const restored = fixture.nextEmit(
      (snapshot) => snapshot.entries[0]?.id === 't-00',
    );
    await fixture.reopen(undefined, 't-00');
    const reopened = await restored;
    assert.equal(reopened.entries[0].id, 't-00');
    assert.equal(reopened.entries.at(-1).id, 't-45');

    // Live remote SSE push updates the open window without losing older turns.
    const liveUpdate = fixture.nextEmit(
      (snapshot) => snapshot.entries.at(-1)?.id === 't-46',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 't-46',
        role: 'assistant',
        timestamp: '2026-11-01T00:01:00.000Z',
        finished: true,
        items: [{ itemId: 'item-46', type: 'text', text: 'Live push' }],
      }),
    );
    const updated = await liveUpdate;
    assert.equal(updated.entries[0].id, 't-00');
    assert.equal(updated.entries.at(-1).id, 't-46');
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost reconciles an interrupted pending upload marker against the original turn on reopen', async (t) => {
  for (const [marker, expected] of [
    ['attemptId', 'not_saved'],
    ['turnIdHex', 'accepted'],
  ]) {
    const roostServer = createMockRoostStreamsServer();
    const fixture = await openTestSession({
      target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
      roostServer,
    });
    // The attempt marker precedes local history. Pinning its turn ID follows the commit.
    const put = IDBObjectStore.prototype.put;
    let interrupted = false;
    const write = t.mock.method(
      IDBObjectStore.prototype,
      'put',
      function (value, key) {
        if (
          !interrupted &&
          String(key?.[0]).endsWith('lody_roost_local_upload_pending_v1') &&
          new TextDecoder().decode(value).includes(marker)
        ) {
          interrupted = true;
          throw new DOMException('Storage full', 'QuotaExceededError');
        }
        return put.apply(this, arguments);
      },
    );
    try {
      const id = '00000000-0000-4000-8000-000000000103';
      const result = await fixture.runtime.sendTurn({
        sessionId: 's1',
        id,
        machineId: 'm1',
        userId: 'u1',
        cliType: 'builtin',
        agentType: 'claude',
        text: 'Interrupted send',
      });
      assert.equal(interrupted, true);
      const restored = fixture.nextEmit((session) => session.status === 'live');
      fixture.runtime.stopSessions();
      await fixture.reopen();
      const entries = (await restored).entries.filter(
        (entry) => entry.id === id,
      );
      assert.equal(entries.length, expected === 'accepted' ? 1 : 0);
      const recovery = await fixture.runtime.actOnPendingInput(
        's1',
        id,
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
        }),
      );
      assert.equal(recovery.state, expected);
      assert.equal(result.state, 'unknown');
    } finally {
      write.mock.restore();
      await fixture.close();
    }
  }
});

test('Roost sendTurn persists humanInputReceipts, writes directly to :sh:, marks dispatch, and tolerates offline RPC', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 23, {
    initialClockMs: BigInt(Date.now() + 60_000),
  });
  const dispatches = [];
  const rpcCalls = [];
  let rpcOnline = true;
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    markDispatch(sessionId, turnId, queued) {
      dispatches.push([sessionId, turnId, Boolean(queued)]);
    },
    onRpc(request) {
      rpcCalls.push(request);
      if (!rpcOnline) return { error: { message: 'daemon_offline' } };
      return { result: { accepted: true } };
    },
  });
  try {
    const first = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000101',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Direct Roost send',
    });
    assert.deepEqual(first, {
      id: '00000000-0000-4000-8000-000000000101',
      state: 'accepted',
    });
    assert.equal(roostServer.postedBatches.length >= 1, true);
    assert.equal(
      fixture.server.getMap('humanInputReceipts').get(first.id)?.userId,
      'u1',
    );
    assert.deepEqual(dispatches, [['s1', first.id, false]]);
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].method, 'session/dispatch-turn');

    // Complete the first turn so the next sendTurn takes the direct path rather than queueing.
    const replyVisible = fixture.nextEmit(
      (snapshot) => snapshot.entries.at(-1)?.id === 'assistant-reply-101',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 'assistant-reply-101',
        role: 'assistant',
        userTurnId: first.id,
        timestamp: '2026-11-01T00:00:02.000Z',
        finished: true,
        items: [{ itemId: 'r1', type: 'text', text: 'Done' }],
      }),
    );
    await replyVisible;

    // Offline daemon RPC still completes durable handoff with rpcAccepted: false.
    rpcOnline = false;
    const second = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000102',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Offline daemon send',
    });
    assert.deepEqual(second, {
      id: '00000000-0000-4000-8000-000000000102',
      state: 'accepted',
      rpcAccepted: false,
    });
    assert.deepEqual(dispatches.at(-1), ['s1', second.id, false]);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

function coldRoostProbe(fixture, marked) {
  return (id, latestUserMsgId, readOnly = false) =>
    fixture.runtime.actOnPendingInput(
      's1',
      id,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
        latestUserMsgId,
      }),
      {
        readOnly,
        background: {
          workspace: 'w1',
          encrypted: false,
          workspaceReadOnly: false,
          getGrant: async () => ({
            token: 'synthetic',
            gatewayBaseUrl: 'https://x.invalid',
          }),
          markDispatch: async (session, turn, queued) =>
            marked.push([session, turn, Boolean(queued)]),
        },
      },
    );
}

test('Roost resumes an interrupted local upload on cold recovery before marking dispatch', async () => {
  const roostServer = createMockRoostStreamsServer();
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
  });
  try {
    roostServer.setPostStatus(503);
    const sent = await fixture.runtime.sendTurn({
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Interrupt upload',
    });
    assert.ok(['unknown', 'uploaded'].includes(sent.state), sent.state);
    fixture.runtime.stopSessions();
    await fixture.runtime.suspendAllMobileRoostReplicas();
    assert.equal(roostServer.postedBatches.length, 0);
    roostServer.setPostStatus(null);
    const marked = [];
    const probe = coldRoostProbe(fixture, marked);
    assert.deepEqual(await probe(sent.id, undefined, true), {
      state: 'pending',
    });
    assert.equal(roostServer.postedBatches.length, 0);
    assert.deepEqual(await probe(sent.id), { state: 'accepted' });
    assert.deepEqual(await probe(sent.id, sent.id), { state: 'accepted' });
    assert.equal(roostServer.postedBatches.length, 1);
    assert.deepEqual(marked, [['s1', sent.id, false]]);
    assert.deepEqual(fixture.runtime.retainedSessionIds(), []);
  } finally {
    await fixture.close();
  }
});

test('Roost RetryPendingInput reconciles pending upload, repairs dispatch with newer-pointer guard, and reports not_saved/settled', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 12);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'older-turn',
      role: 'user',
      status: 'pending',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 'i1', type: 'text', text: 'older' }],
    }),
  );
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'newer-turn',
      role: 'user',
      status: 'pending',
      timestamp: '2026-11-01T00:00:02.000Z',
      items: [{ itemId: 'i2', type: 'text', text: 'newer' }],
    }),
  );
  const marked = [];
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    markDispatch(sessionId, turnId, queued) {
      marked.push([sessionId, turnId, Boolean(queued)]);
    },
  });
  try {
    // Missing turn returns not_saved.
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'missing-turn',
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
        }),
      ),
      { state: 'not_saved' },
    );

    fixture.runtime.stopSessions();
    await fixture.runtime.suspendAllMobileRoostReplicas();
    // Background recovery must make progress with a confirmed pair, but
    // cannot replace a pointer missing from the local index or fetch pages.
    const probe = coldRoostProbe(fixture, marked);
    const requests = roostServer.requestedUrls.length;
    assert.deepEqual(await probe('newer-turn', 'unobserved'), {
      state: 'pending',
    });
    assert.deepEqual(await probe('older-turn', 'newer-turn'), {
      state: 'accepted',
    });
    assert.deepEqual(marked, []);
    assert.deepEqual(await probe('newer-turn', 'older-turn'), {
      state: 'accepted',
    });
    assert.deepEqual(marked.splice(0), [['s1', 'newer-turn', false]]);
    assert.equal(roostServer.requestedUrls.length, requests);

    assert.deepEqual(fixture.runtime.retainedSessionIds(), []);
    const reopened = fixture.nextEmit();
    await fixture.reopen();
    await reopened;
    // Older turn must not overwrite a newer dispatch pointer.
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'older-turn',
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
          latestUserMsgId: 'newer-turn',
        }),
      ),
      { state: 'accepted' },
    );
    assert.deepEqual(marked, []);

    // Newer turn repairs the dispatch pointer.
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'newer-turn',
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
          latestUserMsgId: 'older-turn',
        }),
      ),
      { state: 'accepted' },
    );
    assert.deepEqual(marked, [['s1', 'newer-turn', false]]);

    // Assistant reply settles the user turn.
    const replied = fixture.nextEmit(
      (snapshot) => snapshot.entries.at(-1)?.id === 'assistant-reply',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 'assistant-reply',
        role: 'assistant',
        userTurnId: 'newer-turn',
        timestamp: '2026-11-01T00:00:03.000Z',
        finished: true,
        items: [{ itemId: 'a1', type: 'text', text: 'done' }],
      }),
    );
    await replied;
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'newer-turn',
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
        }),
      ),
      { state: 'settled' },
    );

    // An older pending turn superseded by a later assistant turn also settles.
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput(
        's1',
        'older-turn',
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          historyBackend: 'roost',
          latestUserMsgId: 'newer-turn',
        }),
      ),
      { state: 'settled' },
    );

    // Queued mq item reconciles as queued and bumps queue dispatch.
    const mqId = '00000000-0000-4000-8000-000000000155';
    fixture.server.getMovableList('mq').push({
      cid: mqId,
      id: mqId,
      userTurnId: mqId,
      task: 'Queued turn',
      userId: 'u1',
      timestamp: '2026-11-01T00:00:04.000Z',
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.deepEqual(
      await fixture.runtime.actOnPendingInput('s1', mqId, 'retry', () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
      })),
      { state: 'queued' },
    );
    assert.deepEqual(marked.at(-1), ['s1', mqId, true]);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost respondPermission writes directly to :sh:, rejects stale requests, and reports upload_failed on read-only workspace', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 13);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'assistant-perm',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: false,
      items: [
        {
          itemId: 'tool-1',
          type: 'tool_call',
          toolCallId: 'tool-1',
          title: 'Run shell',
          status: 'in_progress',
          permissionRequest: {
            requestId: 'perm-req-1',
            options: [
              { optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
            ],
          },
        },
      ],
    }),
  );
  const rpcCalls = [];
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    onRpc(request) {
      rpcCalls.push(request);
      return { result: { accepted: true } };
    },
  });
  try {
    // Stale/wrong requestId returns stale without writing.
    const stale = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'assistant-perm',
      itemId: 'tool-1',
      requestId: 'wrong-req',
      optionId: 'allow_once',
    });
    assert.deepEqual(stale, { state: 'stale' });

    const beforePosts = roostServer.postedBatches.length;
    const accepted = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'assistant-perm',
      itemId: 'tool-1',
      requestId: 'perm-req-1',
      optionId: 'allow_once',
    });
    assert.deepEqual(accepted, { state: 'accepted' });
    assert.equal(roostServer.postedBatches.length > beforePosts, true);
    assert.equal(
      rpcCalls.length,
      0,
      'Permission reply must not call owner history-write RPC',
    );

    // A second reply for the same requestId never writes a duplicate response to :sh:.
    const postsAfterFirst = roostServer.postedBatches.length;
    const duplicate = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'assistant-perm',
      itemId: 'tool-1',
      requestId: 'perm-req-1',
      optionId: 'allow_once',
    });
    assert.ok(duplicate.state === 'accepted' || duplicate.state === 'stale');
    assert.equal(roostServer.postedBatches.length, postsAfterFirst);

    // Read-only workspace (403 space_read_only) rejects a new permission reply with upload_failed.
    const secondPerm = fixture.nextEmit(
      (snapshot) => snapshot.entries.at(-1)?.id === 'assistant-perm-2',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 'assistant-perm-2',
        role: 'assistant',
        timestamp: '2026-11-01T00:00:05.000Z',
        finished: false,
        items: [
          {
            itemId: 'tool-2',
            type: 'tool_call',
            toolCallId: 'tool-2',
            title: 'Run shell 2',
            status: 'in_progress',
            permissionRequest: {
              requestId: 'perm-req-2',
              options: [
                { optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
              ],
            },
          },
        ],
      }),
    );
    await secondPerm;
    roostServer.setReadOnlyPosts(true);
    await assert.rejects(
      fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'assistant-perm-2',
        itemId: 'tool-2',
        requestId: 'perm-req-2',
        optionId: 'allow_once',
      }),
      /upload_failed/,
    );
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost writeNoticeMeta updates proposal notices directly on :sh: while preserving sibling items', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 14);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'assistant-proposal',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: true,
      items: [
        { itemId: 'keep-text', type: 'text', text: 'Proposed schedule change' },
        {
          itemId: 'notice-1',
          type: 'system_notice',
          name: 'schedule_proposal',
          meta: { proposalId: 'p1', status: 'pending' },
        },
      ],
    }),
  );
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
  });
  try {
    const noticeItemId = 'idx:assistant-proposal:1';
    const noticeBefore = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'assistant-proposal',
      itemId: noticeItemId,
    });
    assert.equal(noticeBefore?.meta?.status, 'pending');

    await fixture.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'assistant-proposal',
      itemId: noticeItemId,
      name: 'schedule_proposal',
      patch: { status: 'applied', appliedAt: 1700000000000 },
    });

    const noticeAfter = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'assistant-proposal',
      itemId: noticeItemId,
    });
    assert.equal(noticeAfter?.meta?.status, 'applied');
    assert.equal(noticeAfter?.meta?.appliedAt, 1700000000000);
    const full = await fixture.runtime.readyHistory('s1');
    const updatedTurn = full.find((turn) => turn.id === 'assistant-proposal');
    assert.equal(updatedTurn.items.length, 2);
    assert.equal(updatedTurn.items[0].text, 'Proposed schedule change');
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost guide, queued send, and queue-to-steer controlTurn use direct :sh: writes and session/steer RPC', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 15);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'running-assistant',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: false,
      items: [{ itemId: 'r1', type: 'text', text: 'Working...' }],
    }),
  );
  const rpcCalls = [];
  const guideSteerSeen = Promise.withResolvers();
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    onRpc(request) {
      rpcCalls.push(request);
      if (request.method === 'session/steer') {
        if (
          request.params.userTurnId === '00000000-0000-4000-8000-000000000201'
        ) {
          guideSteerSeen.resolve(request);
        }
        return { result: { applied: true } };
      }
      return { result: { accepted: true } };
    },
  });
  try {
    // Guide send writes directly to Roost CRDT + humanInputReceipts and fires session/steer.
    const guide = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000201',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Steer now',
      guide: true,
    });
    assert.equal(guide.state, 'uploaded');
    assert.equal(guide.awaitingGuide, true);
    const seenSteer = await guideSteerSeen.promise;
    assert.equal(seenSteer.params.userTurnId, guide.id);

    // Queued send writes to :s:<id> mq control document.
    const queued = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000202',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Queued follow-up',
      queue: true,
    });
    assert.equal(queued.state, 'queued');
    assert.equal(
      fixture.server
        .getMovableList('mq')
        .toJSON()
        .some((item) => item.userTurnId === queued.id || item.id === queued.id),
      true,
    );

    // A desktop-created row carries the sender's display name. Both devices
    // must write the same Roost primary for the same Steer.
    const source = fixture.server.getMovableList('mq').get(0);
    const timestamp = source.get('timestamp');
    source.set('userName', 'Desk Author');
    fixture.server.commit();
    await fixture.pushUpdate();
    const steered = await fixture.runtime.controlTurn({
      action: 'steer',
      sessionId: 's1',
      machineId: 'm1',
      turnId: 'running-assistant',
      messageId: queued.id,
      interrupt: false,
    });
    assert.deepEqual(steered, { state: 'applied' });
    assert.equal(
      fixture.server
        .getMovableList('mq')
        .toJSON()
        .some((item) => item.userTurnId === queued.id || item.id === queued.id),
      false,
    );
    assert.equal(
      rpcCalls.some(
        (c) =>
          c.method === 'session/steer' && c.params.userTurnId === queued.id,
      ),
      true,
    );
    const snapshot = await fixture.runtime.readMobileRoostSnapshot({
      accountId: 'u1',
      workspaceId: 'w1',
      sessionId: 's1',
      getGrant: async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
      }),
      signal: new AbortController().signal,
      webSocketEnabled: false,
    });
    const turn = snapshot.find((entry) => entry.id === queued.id);
    assert.equal(turn.timestamp, timestamp);
    assert.deepEqual(turn.author, {
      v: 1,
      kind: 'human',
      userId: 'u1',
      name: 'Desk Author',
    });
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost refuses v4 daemons with roost_input_unsupported and surfaces 403 space_read_only as workspace_read_only', async () => {
  // 1. v4 daemon refusal before any write.
  const v4Server = createMockRoostStreamsServer();
  const v4Fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: false },
    roostServer: v4Server,
  });
  try {
    const refused = await v4Fixture.runtime.sendTurn({
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Should not write',
    });
    assert.equal(refused.state, 'not_sent');
    assert.equal(refused.reason, 'roost_input_unsupported');
    assert.equal(v4Server.postedBatches.length, 0);
  } finally {
    await v4Fixture.close();
  }

  // 2. Read-only workspace (403 space_read_only) latches writeBlocked while keeping reads live.
  const roServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 16);
  roServer.appendItems(
    await producer.acceptTurn({
      id: 'existing-turn',
      role: 'user',
      status: 'completed',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 'e1', type: 'text', text: 'Readable turn' }],
    }),
  );
  roServer.setReadOnlyPosts(true);
  const roFixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer: roServer,
  });
  try {
    assert.equal(roFixture.events.at(-1).entries[0].id, 'existing-turn');
    const firstBlocked = await roFixture.runtime.sendTurn({
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Blocked write',
    });
    assert.equal(firstBlocked.state, 'unknown');
    assert.equal(firstBlocked.reason, 'workspace_read_only');
    assert.equal(roFixture.events.at(-1).status, 'live');
    assert.equal(roFixture.events.at(-1).historySync?.writeBlocked, true);
    const postsAfterLatch = roServer.postedBatches.length;
    const secondBlocked = await roFixture.runtime.sendTurn({
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Blocked after latch',
    });
    assert.equal(secondBlocked.state, 'not_sent');
    assert.equal(secondBlocked.reason, 'workspace_read_only');
    assert.equal(roServer.postedBatches.length, postsAfterLatch);
  } finally {
    await roFixture.close();
    await producer.close();
  }
});

test('Roost serializes concurrent sibling writeNoticeMeta and preserves queue-resend steer ids when paused', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 17);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'notice-turn',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: false,
      items: [
        {
          itemId: 'notice-a',
          type: 'system_notice',
          name: 'schedule_proposal',
          meta: { proposalId: 'p-a', status: 'pending' },
        },
        {
          itemId: 'notice-b',
          type: 'system_notice',
          name: 'schedule_proposal',
          meta: { proposalId: 'p-b', status: 'pending' },
        },
      ],
    }),
  );
  const rpcCalls = [];
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    onRpc(request) {
      rpcCalls.push(request);
      if (request.method === 'session/steer') {
        return { result: { applied: true } };
      }
      return { result: { accepted: true } };
    },
  });
  try {
    await Promise.all([
      fixture.runtime.writeNoticeMeta({
        sessionId: 's1',
        entryId: 'notice-turn',
        itemId: 'idx:notice-turn:0',
        name: 'schedule_proposal',
        patch: { status: 'applied' },
      }),
      fixture.runtime.writeNoticeMeta({
        sessionId: 's1',
        entryId: 'notice-turn',
        itemId: 'idx:notice-turn:1',
        name: 'schedule_proposal',
        patch: { status: 'dismissed' },
      }),
    ]);
    const noticeA = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'notice-turn',
      itemId: 'idx:notice-turn:0',
    });
    const noticeB = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'notice-turn',
      itemId: 'idx:notice-turn:1',
    });
    assert.equal(noticeA?.meta?.status, 'applied');
    assert.equal(noticeB?.meta?.status, 'dismissed');

    const queued = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000301',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Paused steer message',
      queue: true,
    });
    assert.equal(queued.state, 'queued');
    const mqItem = fixture.server.getMovableList('mq').get(0);
    mqItem.set('paused', true);
    mqItem.get('acpSessionConfig')?.set('_lodyDeliveryKind', 'queue');
    fixture.server.commit();
    await fixture.pushUpdate();
    const steered = await fixture.runtime.controlTurn({
      action: 'steer',
      sessionId: 's1',
      machineId: 'm1',
      turnId: 'notice-turn',
      messageId: queued.id,
      interrupt: false,
    });
    assert.deepEqual(steered, { state: 'applied' });
    const steerCall = rpcCalls.find((c) => c.method === 'session/steer');
    assert.ok(steerCall);
    assert.equal(steerCall.params.userTurnId, `queue-resend:${queued.id}`);
    assert.equal(steerCall.params.inputConfig?._lodyDeliveryKind, undefined);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Shared Roost replica keeps active grant resolver when a second holder sharing the same getGrant releases', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's-shared-holder', 18);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'initial-shared-turn',
      role: 'user',
      status: 'completed',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 's1', type: 'text', text: 'Initial turn' }],
    }),
  );
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
  });
  const sessionController = new AbortController();
  let grantCalls = 0;
  const sharedGetGrant = async () => {
    grantCalls += 1;
    return {
      token: `tok-${grantCalls}`,
      gatewayBaseUrl: 'https://streams.test',
    };
  };
  sharedGetGrant.invalidate = () => {};
  const history = fixture.runtime.createUpstreamRoostHistory({
    accountId: 'acct-shared-holder',
    workspaceId: 'w1',
    sessionId: 's-shared-holder',
    getGrant: sharedGetGrant,
    signal: sessionController.signal,
    webSocketEnabled: false,
  });
  try {
    const initial = await history.latest();
    assert.equal(initial.turns[0]?.id, 'initial-shared-turn');

    // Second holder (conversation share snapshot) reuses the exact same getGrant reference and releases immediately.
    const snapshot = await fixture.runtime.readMobileRoostSnapshot({
      accountId: 'acct-shared-holder',
      workspaceId: 'w1',
      sessionId: 's-shared-holder',
      getGrant: sharedGetGrant,
      signal: new AbortController().signal,
      webSocketEnabled: false,
    });
    assert.equal(snapshot.length, 1);
    assert.equal(snapshot[0]?.id, 'initial-shared-turn');

    // First holder must still resolve grants after a suspend/wake cycle and upload after the second holder released.
    const callsBeforeResume = grantCalls;
    await history.replica.suspendSync();
    history.wake();
    const accepted = await history.acceptUserTurn({
      id: '00000000-0000-4000-8000-000000000401',
      role: 'user',
      status: 'pending',
      timestamp: '2026-11-01T00:00:02.000Z',
      items: [{ itemId: 'u2', type: 'text', text: 'Follow-up after share' }],
    });
    const acked = await accepted.waitForUploadAck(
      5_000,
      sessionController.signal,
    );
    assert.equal(acked, true);
    assert.ok(grantCalls > callsBeforeResume);
    assert.ok(roostServer.postedBatches.length >= 1);

    // Aborted snapshot read rejects promptly without hanging.
    const aborted = new AbortController();
    aborted.abort(new Error('cancelled_share'));
    await assert.rejects(
      fixture.runtime.readMobileRoostSnapshot({
        accountId: 'acct-shared-holder',
        workspaceId: 'w1',
        sessionId: 's-shared-holder',
        getGrant: sharedGetGrant,
        signal: aborted.signal,
        webSocketEnabled: false,
      }),
      /cancelled_share/,
    );
  } finally {
    sessionController.abort();
    history.dispose();
    await fixture.close();
    await producer.close();
  }
});

test('Roost recovers pending dispatch for promoted queue sends after transient :sh: outage and gates sendReady while retrying', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 19);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'initial-turn',
      role: 'user',
      status: 'handled',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 't1', type: 'text', text: 'Initial' }],
    }),
  );
  const marked = [];
  const dispatchSeen = Promise.withResolvers();
  const dispatchRpcSeen = Promise.withResolvers();
  const retryingSeen = Promise.withResolvers();
  let sawRetrying = false;
  const recoveredReadySeen = Promise.withResolvers();
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    markDispatch(sessionId, turnId, queued) {
      marked.push([sessionId, turnId, Boolean(queued)]);
      if (turnId === '00000000-0000-4000-8000-000000000501' && !queued) {
        dispatchSeen.resolve(turnId);
      }
    },
    onRpc(request) {
      if (
        request.method === 'session/dispatch-turn' &&
        request.params?.userTurnId === '00000000-0000-4000-8000-000000000501'
      ) {
        dispatchRpcSeen.resolve(request.params.userTurnId);
      }
      return { result: { accepted: true } };
    },
    onEvent(event) {
      if (!event.session) return;
      const snapshot = JSON.parse(event.session);
      if (snapshot.historySync?.phase === 'retrying') {
        sawRetrying = true;
        retryingSeen.resolve(snapshot);
      } else if (
        sawRetrying &&
        snapshot.sendReady === true &&
        snapshot.historySync?.phase !== 'retrying'
      ) {
        recoveredReadySeen.resolve(snapshot);
      }
    },
  });
  try {
    const queued = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: '00000000-0000-4000-8000-000000000501',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Promote during outage',
      queue: true,
    });
    assert.equal(queued.state, 'queued');

    // Take :sh: offline before promoting the queued row so waitForUploadAck immediately returns false.
    roostServer.setRefuseStatus(503);
    roostServer.closeSse();
    await fixture.runtime.suspendAllMobileRoostReplicas();

    const promoted = await fixture.runtime.manageMessageQueue({
      sessionId: 's1',
      action: 'send',
      itemId: queued.id,
      machineId: 'm1',
      userId: 'u1',
    });
    assert.deepEqual(promoted, { state: 'ok' });
    assert.equal(fixture.server.getMovableList('mq').length, 0);
    assert.equal(
      marked.some(([_, turnId, q]) => turnId === queued.id && !q),
      false,
    );

    // Wake while :sh: is still failing with 503 -> must enter retrying and gate sendReady=false.
    fixture.runtime.resumeSessions();
    const retryingSnapshot = await retryingSeen.promise;
    assert.equal(retryingSnapshot.sendReady, false);

    // Recover :sh: -> sendReady must transition back to true AND pending dispatch must drain automatically.
    roostServer.setRefuseStatus(null);
    fixture.runtime.resumeSessions();
    const [dispatchedId, rpcTurnId, recoveredSnapshot] = await Promise.all([
      dispatchSeen.promise,
      dispatchRpcSeen.promise,
      recoveredReadySeen.promise,
    ]);
    assert.equal(dispatchedId, queued.id);
    assert.equal(rpcTurnId, queued.id);
    assert.equal(recoveredSnapshot.sendReady, true);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost RetryPendingInput performs authoritative forward sync before declaring not_saved on daemon-promoted turns', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 20);
  // Start with a brand-new session where :sh: returns 404 (so backward.reachedStart === true at join time).
  const marked = [];
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    markDispatch(sessionId, turnId, queued) {
      marked.push([sessionId, turnId, Boolean(queued)]);
    },
  });
  try {
    // Daemon pops an mq item and writes the user turn directly to :sh: without pushing SSE to mobile.
    const daemonPromotedId = '00000000-0000-4000-8000-000000000601';
    roostServer.appendItems(
      await producer.acceptTurn({
        id: daemonPromotedId,
        role: 'user',
        status: 'pending',
        timestamp: '2026-11-01T00:00:05.000Z',
        items: [{ itemId: 'dp1', type: 'text', text: 'Promoted by daemon' }],
      }),
      { broadcast: false },
    );

    // Immediately reconcile (before any background probe) with empty mq on :s: -> must NOT report not_saved!
    const reconciled = await fixture.runtime.actOnPendingInput(
      's1',
      daemonPromotedId,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
      }),
    );
    assert.deepEqual(reconciled, { state: 'accepted' });
    assert.deepEqual(marked.at(-1), ['s1', daemonPromotedId, false]);

    // A genuinely absent turn on the same session still reports not_saved.
    const absent = await fixture.runtime.actOnPendingInput(
      's1',
      '00000000-0000-4000-8000-000000000699',
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
      }),
    );
    assert.deepEqual(absent, { state: 'not_saved' });
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost masks unconfirmed permission replies and proposal notices in projection and noticeAt, and allows retry after writeBlocked lifts', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 21);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'assistant-mask',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: false,
      items: [
        {
          itemId: 'tool-mask',
          type: 'tool_call',
          toolCallId: 'tool-mask',
          title: 'Run command',
          status: 'pending',
          permissionRequest: {
            requestId: 'perm-mask',
            toolCallId: 'tool-mask',
            title: 'Allow command?',
            options: [
              { optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
            ],
          },
        },
        {
          itemId: 'notice-mask',
          type: 'system_notice',
          name: 'agent_role_proposal',
          meta: {
            roleId: 'r-mask',
            requesterUserId: 'u1',
            command: {
              action: 'create',
              requestId: 'req-mask',
              machineId: 'm1',
              agentConfigId: 'cfg-1',
              name: 'Reviewer',
            },
          },
        },
      ],
    }),
  );
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
  });
  try {
    // 1. Permission reply fails while read-only (403 space_read_only):
    // local IndexedDB has the written outcome, yet live projection MUST stay pending!
    roostServer.setReadOnlyPosts(true);
    await assert.rejects(
      fixture.runtime.respondPermission({
        sessionId: 's1',
        entryId: 'assistant-mask',
        itemId: 'tool-mask',
        requestId: 'perm-mask',
        optionId: 'allow_once',
      }),
      /upload_failed/,
    );
    const localAfterPermFail = await fixture.runtime.readyHistory('s1');
    assert.equal(
      localAfterPermFail[0]?.items?.[0]?.permissionRequest?.outcome?.optionId,
      'allow_once',
      'local Roost CRDT already holds the unconfirmed permission outcome',
    );
    const maskedPermItem = fixture.events
      .at(-1)
      ?.entries?.find((e) => e.id === 'assistant-mask')
      ?.items?.find((i) => i.itemId === 'tool-mask');
    assert.equal(maskedPermItem?.permission?.pending, true);

    // Clear read-only -> retry must succeed with resumeWriteBlocked and unmask pending to false.
    roostServer.setReadOnlyPosts(false);
    const permUnmasked = fixture.nextEmit(
      (snapshot) =>
        snapshot.entries
          .find((e) => e.id === 'assistant-mask')
          ?.items?.find((i) => i.itemId === 'tool-mask')?.permission
          ?.pending === false,
    );
    const permRetry = await fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'assistant-mask',
      itemId: 'tool-mask',
      requestId: 'perm-mask',
      optionId: 'allow_once',
    });
    assert.deepEqual(permRetry, { state: 'accepted' });
    const confirmedPermSnapshot = await permUnmasked;
    const confirmedPermItem = confirmedPermSnapshot.entries
      .find((e) => e.id === 'assistant-mask')
      ?.items?.find((i) => i.itemId === 'tool-mask');
    assert.equal(confirmedPermItem?.permission?.pending, false);
    assert.equal(confirmedPermItem?.permission?.chosenOptionId, 'allow_once');

    // 2. Proposal decision fails while read-only: BOTH projection and noticeAt must keep outcome unset!
    const noticeItemId = 'idx:assistant-mask:1';
    roostServer.setReadOnlyPosts(true);
    await assert.rejects(
      fixture.runtime.writeNoticeMeta({
        sessionId: 's1',
        entryId: 'assistant-mask',
        itemId: noticeItemId,
        name: 'agent_role_proposal',
        patch: { outcome: 'dismissed' },
      }),
      /proposal_write_unknown|403|refused|read_only/i,
    );
    const localAfterNoticeFail = await fixture.runtime.readyHistory('s1');
    assert.equal(
      localAfterNoticeFail[0]?.items?.[1]?.meta?.outcome,
      'dismissed',
      'local Roost CRDT already holds the unconfirmed proposal outcome',
    );
    const maskedNotice = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'assistant-mask',
      itemId: noticeItemId,
    });
    assert.equal(maskedNotice?.meta?.outcome, undefined);
    const maskedNoticeItem = fixture.events
      .at(-1)
      ?.entries?.find((e) => e.id === 'assistant-mask')
      ?.items?.find((i) => i.itemId === noticeItemId);
    assert.ok(maskedNoticeItem?.proposal);
    assert.equal(maskedNoticeItem?.proposal?.outcome, undefined);

    // Clear read-only -> retry must succeed and reveal outcome in both noticeAt and projection.
    roostServer.setReadOnlyPosts(false);
    const noticeUnmasked = fixture.nextEmit(
      (snapshot) =>
        snapshot.entries
          .find((e) => e.id === 'assistant-mask')
          ?.items?.find((i) => i.itemId === noticeItemId)?.proposal?.outcome ===
        'dismissed',
    );
    await fixture.runtime.writeNoticeMeta({
      sessionId: 's1',
      entryId: 'assistant-mask',
      itemId: noticeItemId,
      name: 'agent_role_proposal',
      patch: { outcome: 'dismissed' },
    });
    const confirmedNotice = await fixture.runtime.noticeAt({
      sessionId: 's1',
      entryId: 'assistant-mask',
      itemId: noticeItemId,
    });
    assert.equal(confirmedNotice?.meta?.outcome, 'dismissed');
    const confirmedNoticeSnapshot = await noticeUnmasked;
    const confirmedNoticeItem = confirmedNoticeSnapshot.entries
      .find((e) => e.id === 'assistant-mask')
      ?.items?.find((i) => i.itemId === noticeItemId);
    assert.equal(confirmedNoticeItem?.proposal?.outcome, 'dismissed');
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost manageMessageQueue(send) retries markDispatch via pendingRoostDispatches when :meta fails transiently', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 22);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'base-turn',
      role: 'user',
      status: 'handled',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 'b1', type: 'text', text: 'Base' }],
    }),
  );
  let failNextDispatch = true;
  let dispatchAttempts = 0;
  const dispatchRecovered = Promise.withResolvers();
  const dispatchRpcRecovered = Promise.withResolvers();
  const promotedTurnId = '00000000-0000-4000-8000-000000000701';
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    async markDispatch(_sessionId, turnId, queued) {
      if (turnId === promotedTurnId && !queued) {
        dispatchAttempts += 1;
        if (failNextDispatch) {
          failNextDispatch = false;
          throw new Error('meta_temporarily_unavailable');
        }
        dispatchRecovered.resolve(turnId);
      }
    },
    onRpc(request) {
      if (
        request.method === 'session/dispatch-turn' &&
        request.params?.userTurnId === promotedTurnId
      ) {
        dispatchRpcRecovered.resolve(promotedTurnId);
      }
      return { result: { accepted: true } };
    },
  });
  try {
    const queued = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: promotedTurnId,
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'codex',
      text: 'Promote with transient meta failure',
      queue: true,
    });
    assert.equal(queued.state, 'queued');

    const result = await fixture.runtime.manageMessageQueue({
      sessionId: 's1',
      action: 'send',
      itemId: promotedTurnId,
      machineId: 'm1',
      userId: 'u1',
    });
    assert.deepEqual(result, { state: 'ok' });

    // Closing the active session must retain it while pendingRoostDispatches is non-empty!
    fixture.runtime.closeSession();
    assert.equal(fixture.runtime.retainedSessionIds().includes('s1'), true);

    fixture.runtime.resumeSessions();
    const [recoveredId, rpcId] = await Promise.all([
      dispatchRecovered.promise,
      dispatchRpcRecovered.promise,
    ]);
    assert.equal(recoveredId, promotedTurnId);
    assert.equal(rpcId, promotedTurnId);
    assert.ok(dispatchAttempts >= 2);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test(
  'releaseReserve evicts non-active unready sessions after ensureSession timeout or terminal failure',
  { timeout: 5000 },
  async (t) => {
    const signals = new Map();
    const bootstrapStarted = new Map();
    globalThis.__sessionClient = class {
      constructor({ url }) {
        this.id = decodeURIComponent(url).split(':s:')[1];
      }
      bootstrap({ signal }) {
        signals.set(this.id, signal);
        bootstrapStarted.get(this.id)?.resolve();
        if (this.id === 'failed') {
          return Promise.resolve({
            ok: true,
            result: {
              snapshotOffset: '-1',
              nextOffset: '0',
              upToDate: false,
              updates: [],
            },
          });
        }
        return new Promise((_resolve, reject) => {
          signal.addEventListener('abort', () => reject(new Error('aborted')), {
            once: true,
          });
        });
      }
      readOnce() {
        if (this.id === 'failed') {
          return Promise.resolve({
            ok: true,
            result: { nextOffset: '0', upToDate: false },
          });
        }
        return new Promise(() => {});
      }
    };
    const runtime = await loadRuntime();
    const events = [];
    const grant = async () => ({
      token: 'synthetic',
      gatewayBaseUrl: 'https://x.invalid',
    });
    t.after(() => {
      runtime.stopSessions();
      delete globalThis.__sessionClient;
    });

    // 1. Stalled ensureSession (caller timed out before state.ready): releaseReserve must evict and abort.
    const stalledStart = Promise.withResolvers();
    bootstrapStarted.set('stalled', stalledStart);
    const pendingEnsure = runtime.ensureSession(
      'stalled',
      'w1',
      grant,
      (event) => events.push(event),
      async () => {},
    );
    await stalledStart.promise;
    assert.deepEqual(runtime.retainedSessionIds(), ['stalled']);
    assert.equal(signals.get('stalled').aborted, false);
    runtime.releaseReserve('stalled');
    await assert.rejects(pendingEnsure, /session_not_ready/);
    assert.equal(signals.get('stalled').aborted, true);
    assert.deepEqual(runtime.retainedSessionIds(), []);
    assert.deepEqual(
      events.findLast((e) => e.type === 'sessionSubscriptions'),
      { type: 'sessionSubscriptions', ids: [], reserved: [] },
    );

    // 2. Terminal failure before state.ready: releaseReserve must evict the dead session.
    await assert.rejects(
      runtime.ensureSession(
        'failed',
        'w1',
        grant,
        (event) => events.push(event),
        async () => {},
      ),
      /stalled_cursor/,
    );
    assert.deepEqual(runtime.retainedSessionIds(), ['failed']);
    runtime.releaseReserve('failed');
    assert.deepEqual(runtime.retainedSessionIds(), []);
  },
);

test('projectSession overlays delivered for RPC-acked turns, accepted steers, and replied pending turns without mutating status', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  try {
    const history = doc.getList('history');
    const appendUser = (id, status) => {
      const entry = history.pushContainer(new LoroMap());
      entry.set('id', id);
      entry.set('role', 'user');
      entry.set('status', status);
      entry.set('finished', true);
      const items = entry.setContainer('items', new LoroList());
      const item = items.pushContainer(new LoroMap());
      item.set('type', 'text');
      item.set('text', id);
    };
    const appendAssistant = (id, userTurnId) => {
      const entry = history.pushContainer(new LoroMap());
      entry.set('id', id);
      entry.set('role', 'assistant');
      if (userTurnId) entry.set('userTurnId', userTurnId);
      entry.set('finished', false);
      const items = entry.setContainer('items', new LoroList());
      const item = items.pushContainer(new LoroMap());
      item.set('type', 'text');
      item.set('text', 'reply');
    };

    appendUser('u-replied', 'pending');
    appendAssistant('a-replied', 'u-replied');
    appendUser('u-rpc', 'pending');
    appendUser('u-offline', 'pending');
    appendUser('u-steer-accepted', 'pending_apply');
    appendUser('u-steer-unknown', 'delivery_unknown');
    appendAssistant('late', 'u-steer-unknown');
    doc.commit();

    const steerReceipts = new Map([
      ['u-steer-accepted', { targetId: 'a-replied', state: 'accepted' }],
      ['u-steer-unknown', { targetId: 'a-replied', state: 'accepted' }],
    ]);
    const projected = projectSession(
      doc,
      'live',
      undefined,
      undefined,
      steerReceipts,
      undefined,
      undefined,
      0,
      new Set(['u-rpc', 'u-steer-unknown']),
    );
    const byId = new Map(projected.entries.map((entry) => [entry.id, entry]));

    assert.equal(byId.get('u-replied')?.status, 'pending');
    assert.equal(byId.get('u-replied')?.delivered, true);

    assert.equal(byId.get('u-rpc')?.status, 'pending');
    assert.equal(byId.get('u-rpc')?.delivered, true);

    assert.equal(byId.get('u-offline')?.status, 'pending');
    assert.equal(byId.get('u-offline')?.delivered, undefined);

    assert.equal(byId.get('u-steer-accepted')?.status, 'pending_apply');
    assert.equal(byId.get('u-steer-accepted')?.delivery, 'accepted');
    assert.equal(byId.get('u-steer-accepted')?.delivered, true);

    assert.equal(byId.get('u-steer-unknown')?.status, 'delivery_unknown');
    assert.equal(byId.get('u-steer-unknown')?.delivered, undefined);
    assert.equal(byId.get('u-steer-unknown')?.delivery, 'unknown');
  } finally {
    doc.free();
  }
});

test('sendTurn emits delivered overlay immediately on fast-path RPC ACK and omits it when RPC fails', async () => {
  const onlineFixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
    onRpc: async (request) => {
      if (request.method === 'session/dispatch-turn') {
        return { result: { accepted: true } };
      }
      return { result: {} };
    },
  });
  try {
    const firstId = '00000000-0000-4000-8000-000000000701';
    const first = await onlineFixture.runtime.sendTurn({
      sessionId: 's1',
      id: firstId,
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Fast path acked',
    });
    assert.deepEqual(first, { id: firstId, state: 'accepted' });
    const latestAfterAck = onlineFixture.events.at(-1);
    const ackedEntry = latestAfterAck.entries.find((e) => e.id === firstId);
    assert.equal(ackedEntry?.status, 'pending');
    assert.equal(ackedEntry?.delivered, true);
  } finally {
    await onlineFixture.close();
  }

  const offlineFixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
    onRpc: async (request) => {
      if (request.method === 'session/dispatch-turn') {
        return { error: { message: 'offline' } };
      }
      return { result: {} };
    },
  });
  try {
    const secondId = '00000000-0000-4000-8000-000000000702';
    const second = await offlineFixture.runtime.sendTurn({
      sessionId: 's1',
      id: secondId,
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Offline handoff',
    });
    assert.deepEqual(second, {
      id: secondId,
      state: 'accepted',
      rpcAccepted: false,
    });
    const latestAfterOffline = offlineFixture.events.at(-1);
    const offlineEntry = latestAfterOffline.entries.find(
      (e) => e.id === secondId,
    );
    assert.equal(offlineEntry?.status, 'pending');
    assert.equal(offlineEntry?.delivered, undefined);
  } finally {
    await offlineFixture.close();
  }
});

test('projectSession deduplicates entry IDs, toolCallIds, queued IDs, and operation cards', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const history = doc.getList('history');

  const notice1 = history.pushContainer(new LoroMap());
  notice1.set('id', 'system-notice-1700000000000');
  notice1.set('role', 'system');
  const n1Items = notice1.setContainer('items', new LoroList());
  const n1 = n1Items.pushContainer(new LoroMap());
  n1.set('type', 'system_notice');
  n1.set('name', 'chat_failed');
  n1.set('meta', { reason: 'agent_disconnected' });

  const notice2 = history.pushContainer(new LoroMap());
  notice2.set('id', 'system-notice-1700000000000');
  notice2.set('role', 'system');
  const n2Items = notice2.setContainer('items', new LoroList());
  const n2 = n2Items.pushContainer(new LoroMap());
  n2.set('type', 'system_notice');
  n2.set('name', 'chat_failed');
  n2.set('meta', { reason: 'acp_internal_error' });

  const assistant = history.pushContainer(new LoroMap());
  assistant.set('id', 'a1');
  assistant.set('role', 'assistant');
  assistant.set('timestamp', 1700000000000);
  assistant.set('startedAt', 'bad-number');
  const aItems = assistant.setContainer('items', new LoroList());
  for (const title of ['first call', 'duplicate call']) {
    const tc = aItems.pushContainer(new LoroMap());
    tc.set('type', 'tool_call');
    tc.set('toolCallId', 'dup-tc');
    tc.set('kind', 'execute');
    tc.set('title', title);
    tc.set('status', 'completed');
  }
  const emptyTc = aItems.pushContainer(new LoroMap());
  emptyTc.set('type', 'tool_call');
  emptyTc.set('toolCallId', '');
  emptyTc.set('kind', 'read');
  emptyTc.set('title', 'empty id');
  emptyTc.set('status', 'completed');

  const batchEntry = history.pushContainer(new LoroMap());
  batchEntry.set('id', 'op1');
  batchEntry.set('role', 'system');
  const bItems = batchEntry.setContainer('items', new LoroList());
  const batch = bItems.pushContainer(new LoroMap());
  batch.set('type', 'operation_completion_batch');
  batch.set('memberCount', 2);
  batch.set('members', [
    {
      type: 'operation_completion',
      operationKind: 'session_chat',
      completion: {
        type: 'result',
        value: {
          items: [{ target: { sessionId: 'child-1' }, label: 'one' }],
        },
      },
    },
    {
      type: 'operation_completion',
      operationKind: 'session_chat',
      completion: {
        type: 'result',
        value: {
          items: [
            {
              target: { sessionId: 'child-2' },
              label: 'two',
              status: 'failed',
            },
          ],
        },
      },
    },
  ]);

  const mq = doc.getMovableList('mq');
  const qBlank = mq.pushContainer(new LoroMap());
  qBlank.set('userTurnId', '   ');
  qBlank.set('task', 'blank turn id');
  const q1 = mq.pushContainer(new LoroMap());
  q1.set('userTurnId', 'q-dup');
  q1.set('task', 'first queued');
  const q2 = mq.pushContainer(new LoroMap());
  q2.set('userTurnId', 'q-dup');
  q2.set('task', 'second queued');
  doc.commit();

  const loroEnvelope = projectSession(doc, 'live');
  const loroIds = loroEnvelope.entries.map((entry) => entry.id);
  assert.equal(new Set(loroIds).size, loroIds.length);
  assert.ok(loroIds.every((id) => typeof id === 'string' && id.length > 0));
  assert.equal(loroIds.filter((id) => id === 'q-dup').length, 1);

  const projectedAssistant = loroEnvelope.entries.find((e) => e.id === 'a1');
  assert.ok(projectedAssistant);
  assert.equal(projectedAssistant.timestamp, undefined);
  assert.equal(projectedAssistant.startedAt, undefined);
  const itemIds = projectedAssistant.items.map((item) => item.itemId);
  assert.equal(new Set(itemIds).size, itemIds.length);
  assert.ok(itemIds.every((id) => id.length > 0));

  const projectedOp = loroEnvelope.entries.find((e) => e.id === 'op1');
  const cards = projectedOp.items[0].operation.cards;
  assert.equal(cards.length, 2);
  assert.equal(new Set(cards.map((c) => c.id)).size, 2);
  assert.equal(cards[0].status, 'unknown');
  assert.equal(cards[1].status, 'failed');

  // Verify the same invariants on the Roost / historyOverride projection path.
  const roostEnvelope = projectSession(
    doc,
    'live',
    undefined,
    undefined,
    undefined,
    [
      {
        id: 'dup-entry',
        role: 'user',
        status: 'handled',
        items: [{ type: 'text', text: 'hi' }],
      },
      {
        id: 'dup-entry',
        role: 'user',
        status: 'handled',
        items: [{ type: 'text', text: 'hi again' }],
      },
      {
        id: 'ra1',
        role: 'assistant',
        userTurnId: 'dup-entry',
        timestamp: 12345,
        endedAt: 'not-a-number',
        items: [
          {
            type: 'tool_call',
            toolCallId: 'same',
            kind: 'execute',
            title: 'a',
            status: 'completed',
          },
          {
            type: 'tool_call',
            toolCallId: 'same',
            kind: 'execute',
            title: 'b',
            status: 'completed',
          },
        ],
      },
    ],
  );
  const roostIds = roostEnvelope.entries.map((entry) => entry.id);
  assert.equal(new Set(roostIds).size, roostIds.length);
  const ra1 = roostEnvelope.entries.find((e) => e.id === 'ra1');
  assert.equal(ra1.timestamp, undefined);
  assert.equal(ra1.endedAt, undefined);
  assert.equal(new Set(ra1.items.map((i) => i.itemId)).size, 2);
});

async function openSpiedRoostRuntime({
  roostServer,
  storageSuffix = '',
  seedMeta,
} = {}) {
  const previousIndexedDB = globalThis.indexedDB;
  const previousIDBKeyRange = globalThis.IDBKeyRange;
  const previousFetch = globalThis.fetch;
  const previousWebSocket = globalThis.WebSocket;
  const previousLocalStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  const previousRoostSpy = globalThis.__roostSpy;
  const previousSessionClient = globalThis.__sessionClient;

  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: createMemoryLocalStorage(),
  });
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  globalThis.fetch = roostServer.fetch;
  globalThis.WebSocket = undefined;

  const stats = {
    readLatestDirectoryPage: 0,
    readOlderDirectoryPage: 0,
    readTurn: 0,
    readTurns: [],
    readMetadata: 0,
    readPublishedSnapshot: 0,
    suspendSync: 0,
    refresh: 0,
    reset() {
      this.readLatestDirectoryPage = 0;
      this.readOlderDirectoryPage = 0;
      this.readTurn = 0;
      this.readTurns = [];
      this.readMetadata = 0;
      this.readPublishedSnapshot = 0;
      this.suspendSync = 0;
      this.refresh = 0;
    },
  };
  globalThis.__roostSpy = stats;

  const serverDoc = new LoroDoc();
  globalThis.__sessionClient = class {
    constructor({ url }) {
      this.url = decodeURIComponent(url);
    }
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: serverDoc.export({ mode: 'snapshot' }) },
          updates: [],
        },
      };
    }
    async readOnce() {
      return new Promise(() => {});
    }
    async create() {
      return { ok: true, result: {} };
    }
    async append() {
      return { ok: true, result: { nextOffset: '2' } };
    }
  };

  const runtimeDir = fileURLToPath(
    new URL('../../../../packages/cloud-runtime/src/runtime/', import.meta.url),
  );
  const upstreamRoostPath = fileURLToPath(
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/upstream-roost.js',
      import.meta.url,
    ),
  );
  const realStreamsClientHref = import.meta.resolve('@loro-dev/streams-client');
  const bundle = await build({
    define: {
      LODY_MOBILE_STORAGE_SUFFIX: JSON.stringify(storageSuffix),
      LODY_MOBILE_STREAMS_WS: 'false',
    },
    stdin: {
      contents:
        "export * from './session.ts'; export { createChannel } from './channel.ts'; export { registerLifecycle } from './handlers/lifecycle.ts'; export { suspendAllMobileRoostReplicas, createUpstreamRoostHistory } from './upstream-roost-history.ts';",
      resolveDir: runtimeDir,
      loader: 'ts',
    },
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'roost-spy-runtime',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
            path: pathToFileURL(
              createRequire(import.meta.url).resolve('loro-crdt/base64'),
            ).href,
            external: true,
          }));
          b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, (args) => {
            if (args.namespace === 'streams-proxy') {
              return { path: realStreamsClientHref, external: true };
            }
            return {
              path: 'streams-proxy',
              namespace: 'streams-proxy',
            };
          });
          b.onLoad({ filter: /.*/, namespace: 'streams-proxy' }, () => ({
            contents: `
              export * from '@loro-dev/streams-client';
              import { StreamsClient as RealStreamsClient } from '@loro-dev/streams-client';
              export class StreamsClient {
                constructor(a) {
                  if (a && typeof a.url === 'string' && decodeURIComponent(a.url).includes(':sh:')) {
                    return new RealStreamsClient(a);
                  }
                  return new globalThis.__sessionClient(a);
                }
              }
            `,
          }));
          b.onResolve({ filter: /\/upstream-roost\.js$/ }, (args) => {
            if (args.namespace === 'roost-spy') {
              return { path: upstreamRoostPath };
            }
            return { path: 'roost-spy', namespace: 'roost-spy' };
          });
          b.onLoad({ filter: /.*/, namespace: 'roost-spy' }, () => ({
            contents: `
              export * from './upstream-roost.js';
              import { createRoostHistoryReplica as realCreate } from './upstream-roost.js';
              export function createRoostHistoryReplica(options) {
                const replica = realCreate(options);
                const spy = globalThis.__roostSpy;
                if (!spy) return replica;
                const h = replica.history;
                return {
                  ...replica,
                  history: {
                    ...h,
                    readLatestDirectoryPage: (...args) => {
                      spy.readLatestDirectoryPage += 1;
                      return h.readLatestDirectoryPage(...args);
                    },
                    readOlderDirectoryPage: (...args) => {
                      spy.readOlderDirectoryPage += 1;
                      return h.readOlderDirectoryPage(...args);
                    },
                    readTurn: (...args) => {
                      spy.readTurn += 1;
                      return h.readTurn(...args);
                    },
                    readTurns: h.readTurns
                      ? (ids, ...rest) => {
                          spy.readTurns.push([...ids]);
                          return h.readTurns(ids, ...rest);
                        }
                      : undefined,
                    readMetadata: h.readMetadata
                      ? (...args) => {
                          spy.readMetadata += 1;
                          return h.readMetadata(...args);
                        }
                      : undefined,
                  },
                  readPublishedSnapshot: (...args) => {
                    spy.readPublishedSnapshot += 1;
                    return replica.readPublishedSnapshot(...args);
                  },
                  suspendSync: (...args) => {
                    spy.suspendSync += 1;
                    return replica.suspendSync(...args);
                  },
                  refresh: (...args) => {
                    spy.refresh += 1;
                    return replica.refresh(...args);
                  },
                };
              }
            `,
            resolveDir: runtimeDir,
            loader: 'js',
          }));
        },
      },
    ],
  });
  const runtime = await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );

  const events = [];
  const waiters = [];
  const nextEmit = (matches = () => true) =>
    new Promise((resolve) => {
      const check = (value) => {
        if (!matches(value)) return false;
        resolve(value);
        return true;
      };
      waiters.push(check);
    });
  const emitSession = (e) => {
    if (!e.session) return;
    const value = JSON.parse(e.session);
    events.push(value);
    for (let i = waiters.length - 1; i >= 0; i -= 1) {
      if (waiters[i](value)) waiters.splice(i, 1);
    }
  };

  let lifecycleCall;
  if (seedMeta) {
    const metaFlock = new Flock('roost-lifecycle-meta');
    seedMeta(metaFlock);
    const state = {
      workspace: 'w1',
      userId: 'u1',
      metaReplica: { flock: metaFlock },
      knownProjects: [],
      unhealthy: new Set(),
    };
    const replies = new Map();
    const channel = runtime.createChannel((raw) => {
      const msg = JSON.parse(raw);
      if (msg.kind === 'result' || msg.kind === 'error') {
        replies.get(msg.id)?.(msg);
        replies.delete(msg.id);
      }
    });
    runtime.registerLifecycle({
      channel,
      state,
      getGrant: async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
        expiresIn: 3600,
      }),
      emitSession,
      markDispatch: async () => {},
      publishSubscriptions: () => {},
      publish: () => {},
      watch: () => {},
      refreshWorkspace: () => {},
      startPresence: () => {},
      stopPresence: () => {},
    });
    let seq = 0;
    lifecycleCall = (method, payload = {}) => {
      const id = `call-${++seq}`;
      return new Promise((resolve) => {
        replies.set(id, resolve);
        channel.receive(
          JSON.stringify({
            v: 1,
            gen: 0,
            kind: 'request',
            id,
            method,
            payload,
          }),
        );
      });
    };
  }

  const close = async () => {
    runtime.stopSessions();
    roostServer.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    if (previousSessionClient === undefined) delete globalThis.__sessionClient;
    else globalThis.__sessionClient = previousSessionClient;
    if (previousRoostSpy === undefined) delete globalThis.__roostSpy;
    else globalThis.__roostSpy = previousRoostSpy;
    if (previousLocalStorage) {
      Object.defineProperty(globalThis, 'localStorage', previousLocalStorage);
    } else {
      delete globalThis.localStorage;
    }
    globalThis.fetch = previousFetch;
    globalThis.WebSocket = previousWebSocket;
    globalThis.indexedDB = previousIndexedDB;
    globalThis.IDBKeyRange = previousIDBKeyRange;
  };

  return {
    runtime,
    stats,
    events,
    nextEmit,
    emitSession,
    lifecycleCall,
    close,
  };
}

test('Roost streaming update does not double-read the window or re-read unchanged turns, and coalesces rapid deltas', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 24);
  for (let i = 0; i < 39; i += 1) {
    const id = `turn-${String(i).padStart(2, '0')}`;
    await producer.runWithIdb(async () => {
      const parent = await producer.history.latestSealedTurn();
      await producer.history.accept(
        {
          kind: 'message',
          businessId: id,
          segmentId: 'primary',
          parents: parent ? [parent] : [],
          content: fromApplicationJson({
            id,
            role: i % 2 === 0 ? 'user' : 'assistant',
            timestamp: `2026-11-01T00:00:${String(i).padStart(2, '0')}.000Z`,
            status: 'completed',
            finished: true,
            items: [{ itemId: `item-${i}`, type: 'text', text: `Turn ${i}` }],
          }),
        },
        { seal: true },
      );
    });
  }
  let streamingTurnId;
  await producer.runWithIdb(async () => {
    const parent = await producer.history.latestSealedTurn();
    const created = await producer.history.accept(
      {
        kind: 'message',
        businessId: 'turn-stream',
        segmentId: 'primary',
        parents: parent ? [parent] : [],
        content: fromApplicationJson({
          id: 'turn-stream',
          role: 'assistant',
          timestamp: '2026-11-01T00:00:50.000Z',
          finished: false,
          items: [{ itemId: 's-0', type: 'text', text: 'Start' }],
        }),
      },
      { seal: false },
    );
    streamingTurnId = created.turnId;
  });
  roostServer.appendItems(await producer.pullChunk());

  const spied = await openSpiedRoostRuntime({
    roostServer,
    storageSuffix: 'roost-stream-coalesce',
  });
  try {
    const liveReady = spied.nextEmit(
      (s) =>
        s.status === 'live' &&
        s.entries.length === 40 &&
        s.entries.at(-1)?.id === 'turn-stream',
    );
    await spied.runtime.openSession(
      's1',
      'w1',
      async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
        expiresIn: 3600,
      }),
      spied.emitSession,
      async () => {},
      true,
      () => ({
        backend: 'roost',
        accountId: 'u1',
        machineId: 'm1',
        protocolSupported: true,
      }),
    );
    await liveReady;

    // Initial load uses batched readTurns (never 40 individual readTurn calls).
    assert.equal(spied.stats.readTurn, 0);
    assert.equal(spied.stats.readTurns.length, 1);
    assert.equal(spied.stats.readTurns[0].length, 40);

    spied.stats.reset();

    // Emit 1 incremental delta on the active turn: must NOT double-read or re-read all 40 turns.
    const firstDelta = spied.nextEmit((s) =>
      s.entries.at(-1)?.items?.[0]?.text?.includes(' delta-1'),
    );
    let nextSeq = 1n;
    await producer.runWithIdb(async () => {
      await producer.history.append(streamingTurnId, nextSeq, [
        {
          kind: 'appendText',
          path: [{ key: 'items' }, { index: 0n }, { key: 'text' }],
          text: ' delta-1',
        },
      ]);
      nextSeq += 1n;
    });
    roostServer.appendItems(await producer.pullChunk());
    await firstDelta;

    assert.equal(
      spied.stats.readLatestDirectoryPage,
      0,
      'incremental changed update must not re-read the directory page',
    );
    assert.equal(spied.stats.readOlderDirectoryPage, 0);
    assert.equal(spied.stats.readTurn, 0);
    assert.deepEqual(spied.stats.readTurns, [['turn-stream']]);

    // Emit 5 rapid streaming deltas 10ms apart: coalescing limits turn reads well below 5.
    spied.stats.reset();
    const fifthDelta = spied.nextEmit((s) =>
      s.entries.at(-1)?.items?.[0]?.text?.includes(' delta-6'),
    );
    // Produce the frames first: writing one can take longer than the delay between deltas.
    const chunks = [];
    for (let k = 2; k <= 6; k += 1) {
      await producer.runWithIdb(async () => {
        await producer.history.append(streamingTurnId, nextSeq, [
          {
            kind: 'appendText',
            path: [{ key: 'items' }, { index: 0n }, { key: 'text' }],
            text: ` delta-${k}`,
          },
        ]);
        nextSeq += 1n;
      });
      chunks.push(await producer.pullChunk());
    }
    for (const chunk of chunks) {
      roostServer.appendItems(chunk);
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    await fifthDelta;

    assert.equal(spied.stats.readLatestDirectoryPage, 0);
    assert.equal(spied.stats.readTurn, 0);
    assert.ok(
      spied.stats.readTurns.length >= 1 && spied.stats.readTurns.length < 5,
      `expected coalesced reads (<5), got ${spied.stats.readTurns.length}`,
    );
    assert.ok(
      spied.stats.readTurns.every(
        (ids) => ids.length === 1 && ids[0] === 'turn-stream',
      ),
    );
  } finally {
    await spied.close();
    await producer.close();
  }
});

test('Roost >40-turn session patches metadata incrementally without re-running readPublishedSnapshot on new turns', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 25);
  // Seed 45 turns (23 user, 22 assistant) across 3 chunks so hasMore === true on the initial 40-turn window.
  for (let i = 0; i < 45; i += 1) {
    const id = `t-${String(i).padStart(2, '0')}`;
    const isUser = i % 2 === 0;
    await producer.runWithIdb(async () => {
      const parent = await producer.history.latestSealedTurn();
      await producer.history.accept(
        {
          kind: 'message',
          businessId: id,
          segmentId: 'primary',
          parents: parent ? [parent] : [],
          content: fromApplicationJson({
            id,
            role: isUser ? 'user' : 'assistant',
            timestamp: `2026-11-01T00:00:${String(i).padStart(2, '0')}.000Z`,
            status: 'completed',
            finished: true,
            ...(isUser
              ? {
                  inputConfig: {
                    cliType: 'builtin',
                    agentType: 'claude',
                    modelId: 'initial-model',
                    agentRoleId: 'role-sticky',
                  },
                }
              : {}),
            items: [{ itemId: `item-${i}`, type: 'text', text: `Turn ${i}` }],
          }),
        },
        { seal: true },
      );
    });
    if ((i + 1) % 15 === 0) {
      roostServer.appendItems(await producer.pullChunk());
    }
  }

  const spied = await openSpiedRoostRuntime({
    roostServer,
    storageSuffix: 'roost-metadata-incremental',
  });
  try {
    const initialReady = spied.nextEmit(
      (s) =>
        s.status === 'live' &&
        s.historyHasMore === true &&
        s.billableTurnCount === 23 &&
        s.composer?.modelId === 'initial-model',
    );
    await spied.runtime.openSession(
      's1',
      'w1',
      async () => ({
        token: 'synthetic',
        gatewayBaseUrl: 'https://x.invalid',
        expiresIn: 3600,
      }),
      spied.emitSession,
      async () => {},
      true,
      () => ({
        backend: 'roost',
        accountId: 'u1',
        machineId: 'm1',
        protocolSupported: true,
      }),
    );
    const initial = await initialReady;
    assert.equal(initial.billableTurnCount, 23);
    assert.equal(initial.composer?.agentRoleId, 'role-sticky');
    const initialMetadataCalls = spied.stats.readMetadata;
    assert.equal(initialMetadataCalls, 1);

    // Append new turns (structure changes) while hasMore remains true.
    const nextUser = spied.nextEmit(
      (s) =>
        s.entries.at(-1)?.id === 't-45' &&
        s.billableTurnCount === 24 &&
        s.composer?.modelId === 'next-model',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 't-45',
        role: 'user',
        timestamp: '2026-11-01T00:01:00.000Z',
        status: 'pending',
        inputConfig: {
          cliType: 'builtin',
          agentType: 'claude',
          modelId: 'next-model',
        },
        items: [{ itemId: 'item-45', type: 'text', text: 'Turn 45' }],
      }),
    );
    const afterUser = await nextUser;
    assert.equal(afterUser.billableTurnCount, 24);
    assert.equal(afterUser.composer?.modelId, 'next-model');
    assert.equal(afterUser.composer?.agentRoleId, 'role-sticky');
    assert.equal(
      spied.stats.readMetadata,
      initialMetadataCalls,
      'new user turn must patch metadata incrementally without full readPublishedSnapshot backfill',
    );

    const nextAssistant = spied.nextEmit(
      (s) => s.entries.at(-1)?.id === 't-46',
    );
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 't-46',
        role: 'assistant',
        userTurnId: 't-45',
        timestamp: '2026-11-01T00:01:01.000Z',
        finished: true,
        items: [{ itemId: 'item-46', type: 'text', text: 'Reply 46' }],
      }),
    );
    const afterAssistant = await nextAssistant;
    assert.equal(afterAssistant.billableTurnCount, 24);
    assert.equal(afterAssistant.composer?.modelId, 'next-model');
    assert.equal(spied.stats.readMetadata, initialMetadataCalls);
    assert.equal(spied.stats.readPublishedSnapshot, 0);
  } finally {
    await spied.close();
    await producer.close();
  }
});

test('setActive(false) suspends Roost replicas and setActive(true) resumes cleanly', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 26);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'bg-turn-1',
      role: 'user',
      status: 'completed',
      timestamp: '2026-11-01T00:00:01.000Z',
      items: [{ itemId: 'bg1', type: 'text', text: 'Before background' }],
    }),
  );

  const spied = await openSpiedRoostRuntime({
    roostServer,
    storageSuffix: 'roost-lifecycle-suspend',
    seedMeta(flock) {
      flock.set(['e', 'session-s1'], true, 1);
      flock.set(
        ['m', 'session-s1'],
        { machineId: 'm1', historyBackend: 'roost' },
        1,
      );
      flock.set(['e', 'machine-m1'], true, 1);
      flock.set(
        ['m', 'machine-m1'],
        { protocolCapabilities: { sessionHistory: 5 } },
        1,
      );
    },
  });
  try {
    const initialLive = spied.nextEmit(
      (s) =>
        s.status === 'live' &&
        s.historySync?.phase === 'ready' &&
        s.entries.at(-1)?.id === 'bg-turn-1',
    );
    await spied.lifecycleCall('openSession', { sessionId: 's1' });
    await initialLive;

    spied.stats.reset();
    const suspendedSync = spied.nextEmit(
      (s) => s.historySync?.phase === 'idle',
    );
    const bgResult = await spied.lifecycleCall('setActive', { active: false });
    assert.equal(bgResult.kind, 'result');
    await suspendedSync;
    assert.equal(spied.stats.suspendSync, 1);

    // While suspended, appending to the server must not trigger replica reads.
    const readsWhileSuspended = spied.stats.readLatestDirectoryPage;
    const forwardWhileSuspended = roostServer.forwardReadCount;
    roostServer.appendItems(
      await producer.acceptTurn({
        id: 'bg-turn-2',
        role: 'assistant',
        timestamp: '2026-11-01T00:00:02.000Z',
        finished: true,
        items: [{ itemId: 'bg2', type: 'text', text: 'Arrived in background' }],
      }),
    );
    await new Promise((resolve) => setTimeout(resolve, 60));
    assert.equal(spied.stats.readLatestDirectoryPage, readsWhileSuspended);
    assert.equal(roostServer.forwardReadCount, forwardWhileSuspended);

    // Foreground resume wakes the replica and catches up the missed turn.
    const resumedLive = spied.nextEmit(
      (s) =>
        s.status === 'live' &&
        s.historySync?.phase === 'ready' &&
        s.entries.at(-1)?.id === 'bg-turn-2',
    );
    const fgResult = await spied.lifecycleCall('setActive', { active: true });
    assert.equal(fgResult.kind, 'result');
    const resumed = await resumedLive;
    assert.ok(spied.stats.refresh >= 1);
    assert.equal(resumed.entries.at(-1)?.id, 'bg-turn-2');
  } finally {
    await spied.close();
    await producer.close();
  }
});

test('subagent_task projects timing, observed model, reasoning effort, usage and resolves nested run tool details', async () => {
  const fixture = await openTestSession({
    seedServer(doc) {
      const history = doc.getList('history');
      const entry = history.pushContainer(new LoroMap());
      entry.set('id', 'assistant-subagent-1');
      entry.set('role', 'assistant');
      entry.set('status', 'in_progress');
      entry.set('finished', false);
      const items = entry.setContainer('items', new LoroList());

      const builtin = items.pushContainer(new LoroMap());
      builtin.set('type', 'subagent_task');
      builtin.set('taskId', 'run-1');
      builtin.set('status', 'in_progress');
      builtin.set('actor', 'Explore');
      builtin.set('description', 'Inspect runtime');
      builtin.set('startedAtEpochSeconds', 1700000100);
      builtin.set('modelId', 'stale-legacy-model');
      const run = builtin.setContainer('run', new LoroMap());
      run.set('sessionId', 'root-acp');
      const snapshot = run.setContainer('snapshot', new LoroMap());
      snapshot.set('state', 'running');
      snapshot.set('modelId', 'claude-sonnet-4-6');
      snapshot.set('reasoningEffort', 'high');
      snapshot.set('startedAtEpochSeconds', 1700000100);
      const progress = run.setContainer('progress', new LoroMap());
      progress.set('summary', 'Checking subagent panels');
      progress.set('lastToolName', 'codemode');
      progress.set('totalTokens', 4200);
      progress.set('toolCallCount', 3);
      const runItems = run.setContainer('items', new LoroList());

      const bashStep = runItems.pushContainer(new LoroMap());
      bashStep.set('type', 'tool_call');
      bashStep.set('toolCallId', 'call-bash-1');
      bashStep.set('kind', 'execute');
      bashStep.set('title', 'git status');
      bashStep.set('status', 'completed');
      bashStep.set('content', [
        { type: 'terminal_command', command: 'git status' },
        { type: 'terminal_output', output: 'clean' },
      ]);

      const codemodeStep = runItems.pushContainer(new LoroMap());
      codemodeStep.set('type', 'tool_call');
      codemodeStep.set('toolCallId', '');
      codemodeStep.set('kind', 'other');
      codemodeStep.set('title', 'codemode');
      codemodeStep.set('status', 'completed');
      codemodeStep.set('rawInput', { code: 'return 1 + 1;' });
      codemodeStep.set('rawOutput', { result: 2 });

      const legacy = items.pushContainer(new LoroMap());
      legacy.set('type', 'subagent_task');
      legacy.set('taskId', 'legacy-1');
      legacy.set('status', 'completed');
      legacy.set('taskType', 'local_bash');
      legacy.set('description', 'Run tests');
      legacy.set('modelId', 'legacy-model');
      legacy.set('startedAtEpochSeconds', 1700000000);
      legacy.set('endedAtEpochSeconds', 1700000045);
      legacy.set('usage', { totalTokens: 500, toolUses: 2 });
    },
  });
  try {
    const entry = fixture.events
      .at(-1)
      ?.entries.find((e) => e.id === 'assistant-subagent-1');
    assert.ok(entry);
    const builtinTask = entry.items.find((item) => item.taskId === 'run-1');
    assert.ok(builtinTask);
    assert.equal(builtinTask.startedAtEpochSeconds, 1700000100);
    assert.equal(builtinTask.endedAtEpochSeconds, undefined);
    assert.equal(builtinTask.modelId, 'claude-sonnet-4-6');
    assert.equal(builtinTask.reasoningEffort, 'high');
    assert.equal(builtinTask.progressSummary, 'Checking subagent panels');
    assert.equal(builtinTask.lastToolName, 'codemode');
    assert.equal(builtinTask.totalTokens, 4200);
    assert.equal(builtinTask.toolCallCount, 3);
    assert.equal(builtinTask.run.items.length, 2);

    const bashItem = builtinTask.run.items[0];
    const codemodeItem = builtinTask.run.items[1];
    assert.equal(bashItem.hasDetail, true);
    assert.equal(codemodeItem.hasDetail, true);

    const bashDetail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'assistant-subagent-1',
      itemId: bashItem.itemId,
    });
    assert.equal(bashDetail.blocks.length, 2);

    const codemodeDetail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'assistant-subagent-1',
      itemId: codemodeItem.itemId,
    });
    assert.deepEqual(codemodeDetail.rawInput, { code: 'return 1 + 1;' });
    assert.deepEqual(codemodeDetail.rawOutput, { result: 2 });

    const legacyTask = entry.items.find((item) => item.taskId === 'legacy-1');
    assert.ok(legacyTask);
    assert.equal(legacyTask.actor, 'Bash');
    assert.equal(legacyTask.group, 'tasks');
    assert.equal(legacyTask.modelId, 'legacy-model');
    assert.equal(legacyTask.reasoningEffort, undefined);
    assert.equal(legacyTask.startedAtEpochSeconds, 1700000000);
    assert.equal(legacyTask.endedAtEpochSeconds, 1700000045);
    assert.equal(legacyTask.totalTokens, 500);
    assert.equal(legacyTask.toolCallCount, 2);
  } finally {
    fixture.close();
  }
});

test('projectSession projects session_settled system_notice targets, deferred flag, and sourceSession', async () => {
  const { projectSession } = await loadProject();
  const doc = new LoroDoc();
  const history = doc.getList('history');

  const parentNotice = history.pushContainer(new LoroMap());
  parentNotice.set('id', 'settled-parent');
  parentNotice.set('role', 'system');
  const pItems = parentNotice.setContainer('items', new LoroList());
  const p1 = pItems.pushContainer(new LoroMap());
  p1.set('type', 'system_notice');
  p1.set('name', 'session_settled');
  p1.set('meta', {
    targets: [
      {
        sessionId: 'child-1',
        title: 'Audit PR 2799 security',
        settledAt: 1797480200000,
        deferred: false,
      },
      {
        sessionId: ' child-2 ',
        title: 'Verify lockfile consistency',
        settledAt: 1797480205000,
        deferred: true,
      },
      { sessionId: '   ', title: 'Ignored invalid target' },
    ],
    sourceTurnId: 'turn-1',
  });

  const childNotice = history.pushContainer(new LoroMap());
  childNotice.set('id', 'settled-child');
  childNotice.set('role', 'system');
  const cItems = childNotice.setContainer('items', new LoroList());
  const c1 = cItems.pushContainer(new LoroMap());
  c1.set('type', 'system_notice');
  c1.set('name', 'session_settled');
  c1.set('meta', {
    targets: [{ sessionId: 'child-1', settledAt: 1797480200000 }],
    sourceSession: {
      sessionId: 'parent-1',
      title: 'Refactor message stream',
    },
  });

  const snapshot = projectSession(doc, new Map(), 'live');
  assert.equal(snapshot.entries.length, 2);
  const parentItem = snapshot.entries[0].items[0];
  assert.equal(parentItem.type, 'system_notice');
  assert.equal(parentItem.name, 'session_settled');
  assert.deepEqual(parentItem.meta?.targets, [
    {
      sessionId: 'child-1',
      title: 'Audit PR 2799 security',
      settledAt: 1797480200000,
      deferred: false,
    },
    {
      sessionId: 'child-2',
      title: 'Verify lockfile consistency',
      settledAt: 1797480205000,
      deferred: true,
    },
  ]);
  assert.equal(parentItem.meta?.sourceTurnId, 'turn-1');
  assert.equal(parentItem.meta?.sourceSession, undefined);

  const childItem = snapshot.entries[1].items[0];
  assert.deepEqual(childItem.meta?.targets, [
    { sessionId: 'child-1', settledAt: 1797480200000 },
  ]);
  assert.deepEqual(childItem.meta?.sourceSession, {
    sessionId: 'parent-1',
    title: 'Refactor message stream',
  });
});

test('Loro recovery respects causal userTurnId for out-of-order replies, supports readOnly inspection without RPC, and yields to sendTurn', async () => {
  const turnA = '00000000-0000-4000-8000-000000000801';
  const turnB = '00000000-0000-4000-8000-000000000802';
  const turnC = '00000000-0000-4000-8000-000000000803';
  const rpcMethods = [];
  const dispatches = [];
  let holdRead;
  let readBlocked = false;
  const readStarted = new Promise((resolve) => {
    holdRead = resolve;
  });
  let releaseRead;
  const readGate = new Promise((resolve) => {
    releaseRead = resolve;
  });

  const fixture = await openTestSession({
    seedServer(doc) {
      const history = doc.getList('history');
      const a = history.pushContainer(new LoroMap());
      a.set('id', turnA);
      a.set('role', 'user');
      a.set('userId', 'u1');
      a.set('status', 'handled');
      a.set('timestamp', '2026-12-18T00:00:01.000Z');
      a.set('inputConfig', { text: 'A' });

      const b = history.pushContainer(new LoroMap());
      b.set('id', turnB);
      b.set('role', 'user');
      b.set('userId', 'u1');
      b.set('status', 'pending');
      b.set('timestamp', '2026-12-18T00:00:02.000Z');
      b.set('inputConfig', { text: 'B' });

      // Out-of-order reply to A arriving after B must NOT settle pending turn B.
      const replyA = history.pushContainer(new LoroMap());
      replyA.set('id', 'assistant-for-a');
      replyA.set('role', 'assistant');
      replyA.set('userTurnId', turnA);
      replyA.set('finished', true);
      doc.commit();
    },
    readCatchup: async () => {
      if (readBlocked) {
        holdRead();
        await readGate;
      }
      return undefined;
    },
    markDispatch: async (sessionId, turnId, queued = false) => {
      dispatches.push({ sessionId, turnId, queued });
    },
    onRpc: async (request) => {
      rpcMethods.push(request.method);
      if (request.method === 'session/dispatch-turn') {
        return { result: { accepted: true } };
      }
      return { result: {} };
    },
  });
  try {
    // 1. Read-only post-handoff inspection must NOT settle B from reply(A), and must NOT call dispatch-turn or markDispatch.
    const inspected = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => ({ userId: 'u1', machineId: 'm1', latestUserMsgId: turnA }),
      { readOnly: true },
    );
    assert.deepEqual(inspected, { state: 'accepted' });
    assert.deepEqual(rpcMethods, []);
    assert.deepEqual(dispatches, []);

    // 2. Active recovery repairs B's dispatch pointer and dispatches B (never falsely settles B from reply(A)).
    const recovered = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => ({ userId: 'u1', machineId: 'm1', latestUserMsgId: turnA }),
    );
    assert.deepEqual(recovered, { state: 'accepted' });
    assert.deepEqual(dispatches, [
      { sessionId: 's1', turnId: turnB, queued: false },
    ]);
    assert.deepEqual(rpcMethods, ['session/dispatch-turn']);

    // 3. A concurrent sendTurn aborts an in-flight readOnly inspection instead of failing with session_not_ready.
    readBlocked = true;
    const inspectPromise = fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => ({ userId: 'u1', machineId: 'm1', latestUserMsgId: turnB }),
      { readOnly: true },
    );
    await readStarted;
    const nextSend = await fixture.runtime.sendTurn({
      sessionId: 's1',
      id: turnC,
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'C',
    });
    assert.equal(nextSend.state, 'accepted');
    readBlocked = false;
    releaseRead();
    await assert.rejects(inspectPromise);
  } finally {
    await fixture.close();
  }
});

test('Roost recovery respects causal userTurnId for out-of-order replies and guards async dispatch pointer updates against concurrent advances and forget', async () => {
  const turnA = '00000000-0000-4000-8000-000000000811';
  const turnB = '00000000-0000-4000-8000-000000000812';
  const turnC = '00000000-0000-4000-8000-000000000813';
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 25);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: turnA,
      role: 'user',
      status: 'handled',
      timestamp: '2026-12-18T00:00:01.000Z',
      items: [{ itemId: 'ua', type: 'text', text: 'A' }],
    }),
    { broadcast: false },
  );
  roostServer.appendItems(
    await producer.acceptTurn({
      id: turnB,
      role: 'user',
      status: 'pending',
      timestamp: '2026-12-18T00:00:02.000Z',
      items: [{ itemId: 'ub', type: 'text', text: 'B' }],
    }),
    { broadcast: false },
  );
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'assistant-for-a',
      role: 'assistant',
      userTurnId: turnA,
      finished: true,
      timestamp: '2026-12-18T00:00:03.000Z',
      items: [{ itemId: 'aa', type: 'text', text: 'Reply to A' }],
    }),
    { broadcast: false },
  );

  const marked = [];
  let liveLatest = turnA;
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    markDispatch(sessionId, turnId, queued) {
      marked.push([sessionId, turnId, Boolean(queued)]);
    },
  });
  try {
    // 1. Out-of-order reply(A) after B must NOT settle B; active recovery repairs latestUserMsgId to B.
    const result = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        latestUserMsgId: liveLatest,
        historyBackend: 'roost',
      }),
    );
    assert.deepEqual(result, { state: 'accepted' });
    assert.deepEqual(marked, [['s1', turnB, false]]);

    // 2. Another device writes newer turn C on :sh: and advances :meta latestUserMsgId to C BEFORE
    // this device's Roost replica has synced C (broadcast: false). Recovery forward-syncs C and does NOT overwrite C with B.
    roostServer.appendItems(
      await producer.acceptTurn({
        id: turnC,
        role: 'user',
        status: 'pending',
        timestamp: '2026-12-18T00:00:04.000Z',
        items: [{ itemId: 'uc', type: 'text', text: 'C' }],
      }),
      { broadcast: false },
    );
    marked.length = 0;
    liveLatest = turnA;
    let reads = 0;
    const raced = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => {
        reads += 1;
        // Advance latestUserMsgId from A -> C right after repairRoostDispatchPointer captures observedLatest=A.
        if (reads >= 5) liveLatest = turnC;
        return {
          userId: 'u1',
          machineId: 'm1',
          latestUserMsgId: liveLatest,
          historyBackend: 'roost',
        };
      },
    );
    assert.deepEqual(raced, { state: 'accepted' });
    assert.deepEqual(marked, []);

    // 3. Read-only inspection never writes markDispatch even when pointer is behind,
    // and never drops an in-flight pendingRoostDispatches retry entry.
    liveLatest = turnA;
    const inspected = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        latestUserMsgId: liveLatest,
        historyBackend: 'roost',
      }),
      { readOnly: true },
    );
    assert.deepEqual(inspected, { state: 'accepted' });
    assert.deepEqual(marked, []);

    // 4. Pointer changing on every attempt returns pending instead of falsely reporting accepted.
    let churn = 0;
    const contended = await fixture.runtime.actOnPendingInput(
      's1',
      turnB,
      'retry',
      () => {
        churn += 1;
        return {
          userId: 'u1',
          machineId: 'm1',
          latestUserMsgId: churn % 2 === 0 ? turnA : turnC,
          historyBackend: 'roost',
        };
      },
    );
    assert.deepEqual(contended, { state: 'pending' });
    assert.deepEqual(marked, []);
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('Roost readOnly inspection preserves pendingRoostDispatches so resumeSessions still completes deferred dispatch', async () => {
  const turnD = '00000000-0000-4000-8000-000000000821';
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 26);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'base-turn-d',
      role: 'user',
      status: 'handled',
      timestamp: '2026-12-18T00:00:01.000Z',
      items: [{ itemId: 'bd1', type: 'text', text: 'Base' }],
    }),
  );
  let failMark = true;
  const marked = [];
  const rpcTurnIds = [];
  const markSeen = Promise.withResolvers();
  const rpcSeen = Promise.withResolvers();
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    async markDispatch(sessionId, turnId, queued) {
      if (turnId === turnD && !queued) {
        if (failMark) throw new Error('meta_offline');
        marked.push([sessionId, turnId, Boolean(queued)]);
        markSeen.resolve();
      }
    },
    onRpc: async (request) => {
      if (
        request.method === 'session/dispatch-turn' &&
        request.params?.userTurnId === turnD
      ) {
        rpcTurnIds.push(request.params.userTurnId);
        rpcSeen.resolve();
        return { result: { accepted: true } };
      }
      return { result: {} };
    },
  });
  try {
    // 1. Queue message, then promote via manageMessageQueue(send) while :meta markDispatch fails -> queued in pendingRoostDispatches.
    const queued = await fixture.runtime.sendTurn({
      id: turnD,
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      cliType: 'builtin',
      agentType: 'claude',
      text: 'Deferred dispatch',
      queue: true,
    });
    assert.equal(queued.state, 'queued');

    const promoted = await fixture.runtime.manageMessageQueue({
      sessionId: 's1',
      action: 'send',
      itemId: turnD,
      machineId: 'm1',
      userId: 'u1',
    });
    assert.deepEqual(promoted, { state: 'ok' });
    assert.equal(marked.length, 0);

    // 2. Read-only inspection sees the turn in :sh: and returns accepted WITHOUT erasing pendingRoostDispatches.
    const inspected = await fixture.runtime.actOnPendingInput(
      's1',
      turnD,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
      }),
      { readOnly: true },
    );
    assert.deepEqual(inspected, { state: 'accepted' });

    // 3. When network recovers and resumeSessions() drains pendingRoostDispatches, dispatch still completes.
    failMark = false;
    fixture.runtime.resumeSessions();
    await Promise.all([markSeen.promise, rpcSeen.promise]);
    assert.deepEqual(marked, [['s1', turnD, false]]);
    assert.ok(rpcTurnIds.includes(turnD));
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('oversized Loro session stops with overflow marker without retrying or falling back to HTTP', async (t) => {
  const runtime = await loadRuntime();
  const {
    SessionLimitError,
    isSessionLimitError,
    isWorkspaceRepoStorageError,
  } =
    await import('../../../../packages/cloud-runtime/src/runtime/workspace-repo-errors.ts');
  const { mobileSnapshotCodec, MAX_MOBILE_SNAPSHOT_BYTES } =
    await import('../../../../packages/cloud-runtime/src/runtime/workspace-repo.ts');

  const limitErr = new SessionLimitError('session_limit');
  assert.equal(isSessionLimitError(limitErr), true);
  assert.equal(isWorkspaceRepoStorageError(limitErr), false);

  await assert.rejects(
    () =>
      mobileSnapshotCodec.decompress(
        new Uint8Array(MAX_MOBILE_SNAPSHOT_BYTES + 1),
      ),
    (err) => isSessionLimitError(err) && !isWorkspaceRepoStorageError(err),
  );

  let httpBootstrapCalls = 0;
  let joinCalls = 0;
  globalThis.__sessionClient = class {
    async bootstrap() {
      httpBootstrapCalls += 1;
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: new LoroDoc().export({ mode: 'snapshot' }) },
          updates: [],
        },
      };
    }
    readOnce({ signal }) {
      return new Promise((_, reject) => {
        signal.addEventListener('abort', () => reject(signal.reason), {
          once: true,
        });
      });
    }
  };
  runtime.setSessionWorkspaceRepo(async () => ({
    workspaceId: 'w1',
    destroyed: () => false,
    async joinSessionDoc(sessionId) {
      if (sessionId === 's-huge') {
        joinCalls += 1;
        throw new SessionLimitError('session_limit');
      }
      const doc = new LoroDoc();
      return {
        doc,
        subscription: {
          onStatusChange: () => () => {},
          waitFor: async () => ({ status: 'complete' }),
          unsubscribe: () => {},
        },
      };
    },
    unloadSessionDoc: async () => {},
  }));
  t.after(() => {
    runtime.setSessionWorkspaceRepo(undefined);
    runtime.stopSessions();
    delete globalThis.__sessionClient;
  });

  const hugeEvents = [];
  const hugeOverflow = Promise.withResolvers();
  await runtime.openSession(
    's-huge',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    (ev) => {
      hugeEvents.push(ev);
      if (ev.session && JSON.parse(ev.session).overflow === true) {
        hugeOverflow.resolve();
      }
    },
    async () => {},
    true,
    () => ({ backend: 'loro' }),
  );
  await hugeOverflow.promise;

  assert.equal(joinCalls, 1, 'session_limit must not retry joinSessionDoc');
  assert.equal(
    httpBootstrapCalls,
    0,
    'session_limit must not fall back to standalone HTTP bootstrap',
  );
  assert.deepEqual(JSON.parse(hugeEvents.at(-1).session), {
    v: 1,
    overflow: true,
  });
  assert.equal(hugeEvents.at(-1).synced, false);

  // Other sessions in the same runtime continue opening normally.
  const goodLive = Promise.withResolvers();
  await runtime.openSession(
    's-good',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    (ev) => {
      if (ev.session && JSON.parse(ev.session).status === 'live') {
        goodLive.resolve(JSON.parse(ev.session));
      }
    },
    async () => {},
    true,
    () => ({ backend: 'loro' }),
  );
  const goodSnapshot = await goodLive.promise;
  assert.equal(goodSnapshot.status, 'live');
});

test('repeated non-retryable bootstrap internal_error stops retrying that session while keeping transient glitches recoverable', async (t) => {
  const runtime = await loadRuntime();
  const realSetTimeout = globalThis.setTimeout;
  t.mock.method(globalThis, 'setTimeout', (fn, ms, ...args) =>
    realSetTimeout(fn, typeof ms === 'number' && ms >= 500 ? 1 : ms, ...args),
  );
  const attemptsBySession = new Map();
  globalThis.__sessionClient = class {
    constructor() {}
    bootstrap() {
      throw new Error('unexpected_http_bootstrap');
    }
  };
  runtime.setSessionWorkspaceRepo(async () => ({
    workspaceId: 'w1',
    destroyed: () => false,
    async joinSessionDoc(sessionId) {
      const attempt = (attemptsBySession.get(sessionId) ?? 0) + 1;
      attemptsBySession.set(sessionId, attempt);
      const doc = new LoroDoc();
      return {
        doc,
        subscription: {
          onStatusChange: () => () => {},
          waitFor: async () => {
            if (sessionId === 's-broken') {
              return {
                status: 'error',
                error: Object.assign(
                  new Error('Streams sync failed: internal_error'),
                  {
                    streamsCode: 'internal_error',
                    retryable: false,
                  },
                ),
              };
            }
            if (sessionId === 's-payload') {
              return {
                status: 'error',
                error: Object.assign(
                  new Error('Streams sync failed: payload_too_large'),
                  {
                    streamsCode: 'payload_too_large',
                    retryable: false,
                  },
                ),
              };
            }
            if (sessionId === 's-transient' && attempt === 1) {
              return {
                status: 'error',
                error: Object.assign(
                  new Error('Streams sync failed: internal_error'),
                  {
                    streamsCode: 'internal_error',
                    retryable: false,
                  },
                ),
              };
            }
            return { status: 'complete' };
          },
          unsubscribe: () => {},
        },
      };
    },
    unloadSessionDoc: async () => {},
  }));
  t.after(() => {
    runtime.setSessionWorkspaceRepo(undefined);
    runtime.stopSessions();
    delete globalThis.__sessionClient;
  });

  const brokenOverflow = Promise.withResolvers();
  const brokenEvents = [];
  await runtime.openSession(
    's-broken',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    (ev) => {
      brokenEvents.push(ev);
      if (ev.session && JSON.parse(ev.session).overflow === true) {
        brokenOverflow.resolve();
      }
    },
    async () => {},
    true,
    () => ({ backend: 'loro' }),
  );
  await brokenOverflow.promise;
  assert.equal(attemptsBySession.get('s-broken'), 2);
  assert.deepEqual(JSON.parse(brokenEvents.at(-1).session), {
    v: 1,
    overflow: true,
  });
  assert.equal(brokenEvents.at(-1).synced, false);

  const payloadOverflow = Promise.withResolvers();
  await runtime.openSession(
    's-payload',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    (ev) => {
      if (ev.session && JSON.parse(ev.session).overflow === true) {
        payloadOverflow.resolve();
      }
    },
    async () => {},
    true,
    () => ({ backend: 'loro' }),
  );
  await payloadOverflow.promise;
  assert.equal(attemptsBySession.get('s-payload'), 1);

  const transientLive = Promise.withResolvers();
  await runtime.openSession(
    's-transient',
    'w1',
    async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
    (ev) => {
      if (ev.session && JSON.parse(ev.session).status === 'live') {
        transientLive.resolve(JSON.parse(ev.session));
      }
    },
    async () => {},
    true,
    () => ({ backend: 'loro' }),
  );
  assert.equal((await transientLive.promise).status, 'live');
  assert.equal(attemptsBySession.get('s-transient'), 2);
});

test('an oversized transcript keeps its accepted window and receives tool-only edits and new replies', async () => {
  const large = '长🙂'.repeat(225000);
  const fixture = await openTestSession({
    resolveTarget: () => ({ backend: 'loro' }),
    seedServer(doc) {
      const rows = doc.getList('history');
      for (let i = 0; i < 6; i++) {
        rows.push({
          id: 'u' + i,
          role: 'user',
          items: [{ type: 'text', text: 'hello' }],
        });
        const reply = rows.pushContainer(new LoroMap());
        reply.set('role', 'assistant');
        reply.set('id', 'r' + i);
        reply.set('userTurnId', 'u' + i);
        const items = reply.setContainer('items', new LoroList());
        const body = items.pushContainer(new LoroMap());
        body.set('type', 'text');
        body.set('text', large);
        const tool = items.pushContainer(new LoroMap());
        tool.set('type', 'tool_call');
        tool.set('toolCallId', 'tool-' + i);
        const block = tool
          .setContainer('content', new LoroList())
          .pushContainer(new LoroMap());
        block.set('type', 'terminal_output');
        block.set('output', 'before');
      }
      doc.commit();
    },
  });
  try {
    const first = fixture.events.at(-1);
    assert.equal(first.status, 'live');
    assert.equal(first.billableTurnCount, 6);
    // Five complete turns fit. Keep them through edits, even after the last
    // reply gets small enough that the discarded turn would fit again.
    assert.equal(first.entries[0].id, 'u1');
    assert.ok(Buffer.byteLength(JSON.stringify(first)) <= 8 * 1024 * 1024);
    assert.equal(first.entries.at(-1).items[0].text, large);
    assert.equal(first.historyHasMore, false);
    const rows = fixture.server.getList('history');
    const items = rows.get(11).get('items');
    items.get(1).get('content').get(0).set('output', 'after');
    fixture.server.commit();
    const next = await fixture.pushUpdate();
    assert.equal(next.entries[0].id, 'u1');
    assert.ok(
      next.entries.at(-1).items[1].rev > first.entries.at(-1).items[1].rev,
    );
    const detail = await fixture.runtime.itemDetail({
      sessionId: 's1',
      entryId: 'r5',
      itemId: 'tool-5',
    });
    assert.equal(detail.blocks[0].output, 'after');
    items.get(0).set('text', 'done');
    fixture.server.commit();
    const final = await fixture.pushUpdate();
    assert.equal(final.entries[0].id, 'u1');
    assert.equal(final.entries.at(-1).items[0].text, 'done');
    assert.equal(final.billableTurnCount, 6);
  } finally {
    await fixture.close();
  }
});
