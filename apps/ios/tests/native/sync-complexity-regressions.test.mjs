import assert from 'node:assert/strict';
import { test } from 'node:test';
import { build } from 'esbuild';
import * as flockBase64 from '@loro-dev/flock-wasm/base64';
import * as loroBase64 from 'loro-crdt/base64';

const { Flock } = flockBase64;
const { LoroDoc } = loroBase64;
globalThis.__testFlockBase64 = flockBase64;
globalThis.__testLoroBase64 = loroBase64;

const sharedWasmPlugin = {
  name: 'shared-wasm',
  setup(b) {
    b.onResolve({ filter: /^@loro-dev\/flock-wasm\/base64$/ }, () => ({
      path: 'shared-flock',
      namespace: 'test',
    }));
    b.onLoad({ filter: /^shared-flock$/, namespace: 'test' }, () => ({
      contents: `export const { Flock } = globalThis.__testFlockBase64;`,
      resolveDir: '/',
    }));
    b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
      path: 'shared-loro',
      namespace: 'test',
    }));
    b.onLoad({ filter: /^shared-loro$/, namespace: 'test' }, () => ({
      contents: `export const { LoroDoc, VersionVector, EphemeralStore, LoroList, LoroMap, LoroText } = globalThis.__testLoroBase64;`,
      resolveDir: '/',
    }));
  },
};

const flockStageBundle = await build({
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/flock-stage.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  plugins: [sharedWasmPlugin],
  write: false,
});
const {
  buildFlockDelta,
  stageFlockAppend,
  bindMetaClient,
  retireMetaPeer,
  flockMutationGeneration,
} = await import(
  `data:text/javascript;base64,${Buffer.from(flockStageBundle.outputFiles[0].text).toString('base64')}`
);

const sessionBundle = await build({
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/session.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  plugins: [sharedWasmPlugin],
  write: false,
});
const { stageSessionDocWrite, disposeStagedSessionDoc } = await import(
  `data:text/javascript;base64,${Buffer.from(sessionBundle.outputFiles[0].text).toString('base64')}`
);

const ephemeralBundle = await build({
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/ephemeral-channel.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'mock-ephemeral-deps',
      setup(b) {
        b.onResolve({ filter: /^@loro-dev\/streams-crdt\/loro$/ }, () => ({
          path: 'mock-streams-loro',
          namespace: 'test',
        }));
        b.onLoad({ filter: /^mock-streams-loro$/, namespace: 'test' }, () => ({
          contents: `
            export const EphemeralStoreAdaptor = (store) => ({ store });
            export class EphemeralStreamCrdt { constructor(args) { return new globalThis.__mockEphemeralRoom(args); } }
          `,
          resolveDir: '/',
        }));
        b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
          path: 'mock-loro-base64',
          namespace: 'test',
        }));
        b.onLoad({ filter: /^mock-loro-base64$/, namespace: 'test' }, () => ({
          contents: `export class EphemeralStore { constructor(timeout) { return new globalThis.__mockEphemeralStore(timeout); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const { watchMetaEphemeral } = await import(
  `data:text/javascript;base64,${Buffer.from(ephemeralBundle.outputFiles[0].text).toString('base64')}`
);

const parseClock = (clockStr) => {
  const [physicalTime, logicalCounter, peerId] = clockStr.split(',');
  return {
    physicalTime: Number(physicalTime),
    logicalCounter: Number(logicalCounter),
    peerId,
  };
};

test('buildFlockDelta matches exportJson, distinguishes values vs tombstones, and sorts clocks ascending', () => {
  const src = new Flock('delta-peer');
  src.set(['k', 'z'], { label: 'first' });
  src.set(['k', 'falseVal'], false);
  src.set(['k', 'nullVal'], null);
  src.set(['k', 'zeroVal'], 0);
  src.set(['k', 'deleted'], 'temp');
  src.commit();
  src.delete(['k', 'deleted']);
  src.set(['k', 'a'], 'last');
  src.commit();

  // Pass keys in reverse / unsorted order and with a duplicate key.
  const bundle = buildFlockDelta(src, [
    ['k', 'a'],
    ['k', 'deleted'],
    ['k', 'zeroVal'],
    ['k', 'nullVal'],
    ['k', 'falseVal'],
    ['k', 'z'],
    ['k', 'a'],
  ]);

  assert.equal(bundle.version, 0);
  assert.deepEqual(bundle, src.exportJson());

  const records = Object.entries(bundle.entries);
  assert.equal(records.length, 6);

  // Verify ascending clock order across entries.
  for (let i = 1; i < records.length; i += 1) {
    const prev = parseClock(records[i - 1][1].c);
    const curr = parseClock(records[i][1].c);
    const ordered =
      prev.physicalTime < curr.physicalTime ||
      (prev.physicalTime === curr.physicalTime &&
        prev.logicalCounter <= curr.logicalCounter);
    assert.equal(
      ordered,
      true,
      `expected ascending clock at index ${i}: ${JSON.stringify(prev)} <= ${JSON.stringify(curr)}`,
    );
  }

  // Verify tombstone omits `d` while null/false/0 preserve `d`.
  assert.equal('d' in bundle.entries[JSON.stringify(['k', 'deleted'])], false);
  assert.equal(bundle.entries[JSON.stringify(['k', 'nullVal'])].d, null);
  assert.equal(bundle.entries[JSON.stringify(['k', 'falseVal'])].d, false);
  assert.equal(bundle.entries[JSON.stringify(['k', 'zeroVal'])].d, 0);

  // Verify round-trip onto another replica that previously held the deleted key.
  const dst = new Flock('receiver');
  dst.set(['k', 'deleted'], 'old-value', 1000);
  dst.commit();
  dst.importJson(bundle);

  assert.deepEqual(dst.get(['k', 'z']), { label: 'first' });
  assert.equal(dst.get(['k', 'falseVal']), false);
  assert.equal(dst.get(['k', 'nullVal']), null);
  assert.equal(dst.get(['k', 'zeroVal']), 0);
  assert.equal(dst.get(['k', 'a']), 'last');
  assert.equal(dst.get(['k', 'deleted']), undefined);
  assert.equal(dst.getEntry(['k', 'deleted'])?.data, undefined);
});

test('stageFlockAppend avoids flock.version/exportJson/exportFile, reuses peer ID, and stays monotonic after failure', async () => {
  const live = new Flock('live-replica');
  live.set(['e', 'session-1'], true);
  live.set(['m', 'session-1'], { title: 'Initial' });
  live.commit();

  live.version = () => {
    throw new Error('flock.version() must not be called in steady-state write');
  };
  live.exportJson = () => {
    throw new Error(
      'flock.exportJson() must not be called in steady-state write',
    );
  };
  live.exportFile = () => {
    throw new Error(
      'flock.exportFile() must not be called in steady-state write',
    );
  };

  const remote = new Flock('remote-replica');
  const seenClocks = [];
  const beforeGen = flockMutationGeneration(live);
  let shouldFail = false;
  const client = {
    async append({ part }) {
      const parsed = JSON.parse(
        new TextDecoder().decode(part.body.subarray(4)),
      );
      const firstRecord = Object.values(parsed.entries)[0];
      seenClocks.push(parseClock(firstRecord.c));
      if (shouldFail) throw new Error('network_lost');
      remote.importJson(parsed);
      return { ok: true };
    },
  };

  for (let i = 1; i <= 3; i += 1) {
    const delta = await stageFlockAppend(live, client, (staged) => {
      staged.set(['m', 'session-1', 'title'], `Title ${i}`);
    });
    assert.equal(Object.keys(delta.entries).length, 1);
  }

  // All 3 acknowledged writes share one stable staging peer ID.
  assert.equal(new Set(seenClocks.map((c) => c.peerId)).size, 1);
  assert.notEqual(seenClocks[0].peerId, live.peerId());
  assert.equal(live.get(['m', 'session-1', 'title']), 'Title 3');
  assert.equal(remote.get(['m', 'session-1', 'title']), 'Title 3');
  assert.equal(flockMutationGeneration(live), beforeGen + 3);

  // An append failure leaves live untouched, and a subsequent retry advances HLC physical time strictly.
  shouldFail = true;
  await assert.rejects(
    stageFlockAppend(live, client, (staged) => {
      staged.set(['m', 'session-1', 'title'], 'Lost Write');
    }),
    /network_lost/,
  );
  assert.equal(live.get(['m', 'session-1', 'title']), 'Title 3');

  shouldFail = false;
  await stageFlockAppend(live, client, (staged) => {
    staged.set(['m', 'session-1', 'title'], 'Recovered');
  });
  assert.equal(live.get(['m', 'session-1', 'title']), 'Recovered');
  assert.equal(remote.get(['m', 'session-1', 'title']), 'Recovered');
  assert.notEqual(seenClocks.at(-1).peerId, seenClocks.at(-2).peerId);
  assert.equal(
    seenClocks.at(-1).physicalTime > seenClocks.at(-2).physicalTime,
    true,
  );
});

test('stageSessionDocWrite reuses one peer ID, syncs incrementally, recovers pre-shallow-root branches, and rotates on ambiguous failure', async () => {
  const live = new LoroDoc();
  live.setPeerId(1001n);
  live.getList('history').push({ type: 'user', id: 'u0' });
  live.commit();

  // Create a remote peer that forks BEFORE our staged shallow root is built.
  const preRootBranch = new LoroDoc();
  preRootBranch.setPeerId(2002n);
  preRootBranch.import(live.export({ mode: 'snapshot' }));

  const remote = new LoroDoc();
  remote.setPeerId(3003n);
  remote.import(live.export({ mode: 'snapshot' }));

  const stagedPeerIds = [];
  const exportModes = [];
  const origExport = live.export.bind(live);
  live.export = (param) => {
    exportModes.push(param.mode);
    return origExport(param);
  };

  try {
    // 1. First write initializes the reusable shallow staged doc.
    await stageSessionDocWrite(
      live,
      async ({ staged, markAppending, markCommitted }) => {
        stagedPeerIds.push(staged.peerIdStr);
        staged.getList('history').push({ type: 'user', id: 'u1' });
        staged.commit();
        markAppending();
        const delta = staged.export({ mode: 'update', from: live.version() });
        remote.import(delta);
        live.import(delta);
        markCommitted();
      },
    );

    // 2. Second write must reuse the same peer ID and sync incrementally via 'update' (not 'shallow-snapshot').
    exportModes.length = 0;
    await stageSessionDocWrite(
      live,
      async ({ staged, markAppending, markCommitted }) => {
        stagedPeerIds.push(staged.peerIdStr);
        staged.getList('history').push({ type: 'user', id: 'u2' });
        staged.commit();
        markAppending();
        const delta = staged.export({ mode: 'update', from: live.version() });
        remote.import(delta);
        live.import(delta);
        markCommitted();
      },
    );

    assert.equal(stagedPeerIds[0], stagedPeerIds[1]);
    assert.notEqual(stagedPeerIds[0], live.peerIdStr);
    assert.deepEqual(exportModes, ['update']);

    // 3. Concurrent remote update branching from BEFORE staged's shallow root triggers safe rebuild
    //    while keeping the SAME stable staging peer ID.
    preRootBranch.getList('history').push({ type: 'assistant', id: 'a0' });
    preRootBranch.commit();
    live.import(preRootBranch.export({ mode: 'update' }));

    await stageSessionDocWrite(
      live,
      async ({ staged, markAppending, markCommitted }) => {
        stagedPeerIds.push(staged.peerIdStr);
        staged.getList('history').push({ type: 'user', id: 'u3' });
        staged.commit();
        markAppending();
        const delta = staged.export({ mode: 'update', from: live.version() });
        remote.import(delta);
        live.import(delta);
        markCommitted();
      },
    );

    assert.equal(stagedPeerIds[2], stagedPeerIds[0]);
    const historyIds = live
      .getList('history')
      .toArray()
      .map((item) => item.id);
    assert.equal(historyIds.includes('u1'), true);
    assert.equal(historyIds.includes('u2'), true);
    assert.equal(historyIds.includes('u3'), true);
    assert.equal(historyIds.includes('a0'), true);

    // 4. Ambiguous append failure (markAppending without markCommitted) discards staged doc and rotates peer ID.
    await assert.rejects(
      stageSessionDocWrite(live, async ({ staged, markAppending }) => {
        staged.getList('history').push({ type: 'user', id: 'u-lost' });
        staged.commit();
        markAppending();
        throw new Error('ambiguous_timeout');
      }),
      /ambiguous_timeout/,
    );

    let peerAfterFailure = '';
    await stageSessionDocWrite(
      live,
      async ({ staged, markAppending, markCommitted }) => {
        peerAfterFailure = staged.peerIdStr;
        staged.getList('history').push({ type: 'user', id: 'u4' });
        staged.commit();
        markAppending();
        const delta = staged.export({ mode: 'update', from: live.version() });
        live.import(delta);
        markCommitted();
      },
    );

    assert.notEqual(peerAfterFailure, stagedPeerIds[0]);
    const finalIds = live
      .getList('history')
      .toArray()
      .map((item) => item.id);
    assert.equal(finalIds.includes('u-lost'), false);
    assert.equal(finalIds.includes('u4'), true);
  } finally {
    disposeStagedSessionDoc(live);
  }
});

test('watchMetaEphemeral maintains incremental mirror via store.get without repeated getAllStates scans', async () => {
  let getAllStatesCalls = 0;
  let getCalls = 0;
  let listener;
  const backing = new Map([['machine-a', { machineId: 'a', updatedAt: 1 }]]);

  globalThis.__mockEphemeralStore = class {
    subscribe(fn) {
      listener = fn;
      return () => {
        listener = undefined;
      };
    }
    getAllStates() {
      getAllStatesCalls += 1;
      return Object.fromEntries(backing);
    }
    get(key) {
      getCalls += 1;
      return backing.get(key);
    }
    destroy() {}
  };
  globalThis.__mockEphemeralRoom = class {
    async join({ onStatusChange }) {
      onStatusChange('joined');
      return { ok: true };
    }
    async close() {}
    async disposeLegacy() {}
  };

  const observed = [];
  const stop = watchMetaEphemeral({
    channel: 'presence',
    workspace: 'w1',
    getGrant: async () => ({
      token: 'tok',
      gatewayBaseUrl: 'https://streams.example.test',
      bucketId: 'b1',
    }),
    onSnapshot: (states) => {
      observed.push(Object.keys(states).sort());
    },
    onDisconnect: () => {},
  });

  // Wait for initial join microtask.
  await new Promise((resolve) => setTimeout(resolve, 25));
  assert.equal(getAllStatesCalls, 1);
  assert.deepEqual(observed.at(-1), ['machine-a']);

  // Incremental add, update, and remove must use store.get(key) with zero extra getAllStates() calls.
  backing.set('machine-b', { machineId: 'b', updatedAt: 2 });
  listener({ added: ['machine-b'], updated: [], removed: [] });
  assert.deepEqual(observed.at(-1), ['machine-a', 'machine-b']);

  backing.set('machine-a', { machineId: 'a', updatedAt: 3 });
  listener({ added: [], updated: ['machine-a'], removed: [] });
  assert.deepEqual(observed.at(-1), ['machine-a', 'machine-b']);

  backing.delete('machine-b');
  listener({ added: [], updated: [], removed: ['machine-b'] });
  assert.deepEqual(observed.at(-1), ['machine-a']);

  assert.equal(getAllStatesCalls, 1);
  assert.equal(getCalls, 2);
  stop();
});

test('stageFlockAppend serializes cross-instance writes sharing a peerKey in the same millisecond and converges', async () => {
  const flockA = new Flock('replica-a');
  const flockB = new Flock('replica-b');
  const peerKey = `stream:same-ms:${crypto.randomUUID()}`;
  const fixedNow = 1_800_000_000_000;
  const origDateNow = Date.now;
  Date.now = () => fixedNow;

  const events = [];
  const deltas = [];
  const gate = Promise.withResolvers();
  const started = Promise.withResolvers();
  let callIndex = 0;
  const makeClient = (label) => ({
    async append({ part }) {
      const idx = ++callIndex;
      events.push(`start:${label}:${idx}`);
      if (idx === 1) {
        started.resolve();
        await gate.promise;
      }
      const parsed = JSON.parse(
        new TextDecoder().decode(part.body.subarray(4)),
      );
      deltas.push(parsed);
      events.push(`end:${label}:${idx}`);
      return { ok: true };
    },
  });

  try {
    const pA = stageFlockAppend(
      flockA,
      makeClient('A'),
      (staged) => {
        staged.set(['role', 'r1'], { name: 'From A' });
      },
      { peerKey },
    );
    const pB = stageFlockAppend(
      flockB,
      makeClient('B'),
      (staged) => {
        staged.set(['role', 'r1'], { name: 'From B' });
      },
      { peerKey },
    );

    await started.promise;
    assert.deepEqual(events, ['start:A:1']);
    gate.resolve();

    const [deltaA, deltaB] = await Promise.all([pA, pB]);
    assert.deepEqual(events, ['start:A:1', 'end:A:1', 'start:B:2', 'end:B:2']);

    const clockA = parseClock(Object.values(deltaA.entries)[0].c);
    const clockB = parseClock(Object.values(deltaB.entries)[0].c);
    assert.equal(clockA.peerId, clockB.peerId);
    assert.equal(
      clockB.physicalTime > clockA.physicalTime,
      true,
      `expected strictly increasing physicalTime: ${clockB.physicalTime} > ${clockA.physicalTime}`,
    );

    // Cross-importing both deltas must converge both replicas identically.
    flockA.importJson(deltaB);
    flockB.importJson(deltaA);
    assert.deepEqual(flockA.get(['role', 'r1']), { name: 'From B' });
    assert.deepEqual(flockB.get(['role', 'r1']), { name: 'From B' });
  } finally {
    Date.now = origDateNow;
  }
});

test('stageFlockAppend advances stream-scoped HLC past a lost ACK across separate Flock instances', async () => {
  const remote = new Flock('remote-server');
  const flockA = new Flock('replica-a');
  const flockB = new Flock('replica-b');
  const peerKey = `stream:lost-ack:${crypto.randomUUID()}`;
  const fixedNow = 1_800_000_010_000;
  const origDateNow = Date.now;
  Date.now = () => fixedNow;

  try {
    // Write 1 persists on the server, but its ACK is lost so flockA never imports it.
    let deltaLost;
    await assert.rejects(
      stageFlockAppend(
        flockA,
        {
          async append({ part }) {
            deltaLost = JSON.parse(
              new TextDecoder().decode(part.body.subarray(4)),
            );
            remote.importJson(deltaLost);
            throw new Error('ack_timeout');
          },
        },
        (staged) => {
          staged.set(['role', 'r1'], { name: 'Persisted But Unacked' });
          staged.set(['role', 'late'], true);
        },
        { peerKey },
      ),
      /ack_timeout/,
    );
    assert.equal(flockA.get(['role', 'r1']), undefined);
    assert.deepEqual(remote.get(['role', 'r1']), {
      name: 'Persisted But Unacked',
    });

    // Write 2 runs on a fresh Flock instance sharing peerKey in the exact same millisecond.
    const deltaRetry = await stageFlockAppend(
      flockB,
      {
        async append({ part }) {
          const parsed = JSON.parse(
            new TextDecoder().decode(part.body.subarray(4)),
          );
          remote.importJson(parsed);
          return { ok: true };
        },
      },
      (staged) => {
        staged.set(['role', 'r1'], { name: 'Winning Retry' });
      },
      { peerKey },
    );

    const clockLost = parseClock(Object.values(deltaLost.entries)[0].c);
    const clockRetry = parseClock(Object.values(deltaRetry.entries)[0].c);
    assert.notEqual(clockLost.peerId, clockRetry.peerId);
    assert.equal(clockRetry.physicalTime > clockLost.physicalTime, true);
    assert.deepEqual(remote.get(['role', 'r1']), { name: 'Winning Retry' });

    // A higher clock on the same peer would suppress the other, late key.
    flockB.importJson(remote.exportJson(flockB.version()));
    assert.equal(flockB.get(['role', 'late']), true);
    assert.deepEqual(flockB.get(['role', 'r1']), { name: 'Winning Retry' });
  } finally {
    Date.now = origDateNow;
  }
});

test('Meta replicas share a queue across reconnect, keep pending leases under cache pressure and isolate streams', async () => {
  const remote = new Flock('server');
  const target = {
    gatewayBaseUrl: 'https://example.invalid/',
    bucketId: 'lody',
  };
  const stream = 'workspace:meta';
  const blocked = Promise.withResolvers();
  const started = Promise.withResolvers();
  const client = (account = 'account', endpoint = target, name = stream) => {
    const value = {
      async append({ part }) {
        const delta = JSON.parse(
          new TextDecoder().decode(part.body.subarray(4)),
        );
        if (delta.entries['["a"]']) {
          started.resolve();
          await blocked.promise;
        }
        remote.importJson(delta);
        return { ok: true };
      },
    };
    bindMetaClient(value, account, endpoint, name, () => ({
      userId: account,
      workspace: name.slice(0, -':meta'.length),
    }));
    return value;
  };
  const write = async (c, field, options) => {
    const live = new Flock('reader');
    const delta = await stageFlockAppend(
      live,
      c,
      (staged) => staged.set([field], true),
      options,
    );
    assert.equal(live.get([field]), true);
    return parseClock(Object.values(delta.entries)[0].c);
  };
  const old = client();
  const first = write(old, 'a');
  await started.promise;
  for (let i = 0; i < 70; i++) await write(client('other-' + i), 'other');
  const second = write(
    client('account', { gatewayBaseUrl: 'https://example.invalid' }),
    'b',
    { peerKey: stream },
  );
  await Promise.resolve();
  assert.equal(remote.get(['b']), undefined);
  blocked.resolve();
  const [a, b] = await Promise.all([first, second]);
  assert.equal(a.peerId, b.peerId);
  assert.ok(b.physicalTime > a.physicalTime);
  assert.equal((await write(old, 'c')).peerId, a.peerId);
  for (const other of [
    client('other'),
    client('account', { ...target, bucketId: 'other' }),
    client('account', { gatewayBaseUrl: 'https://other.invalid' }),
    client('account', target, 'other:meta'),
  ])
    assert.notEqual(
      (await write(other, 'x', { peerKey: stream })).peerId,
      a.peerId,
    );
  const unknown = await write(client(''), 'unknown', { peerKey: stream });
  const otherUnknown = await write(client(''), 'otherUnknown', {
    peerKey: stream,
  });
  assert.notEqual(unknown.peerId, otherUnknown.peerId);
  const delay = Promise.withResolvers();
  const staged = Promise.withResolvers();
  const prior = write(old, 'd', {
    beforeAppend() {
      staged.resolve();
      return delay.promise;
    },
  });
  await staged.promise;
  retireMetaPeer(old);
  delay.resolve();
  await assert.rejects(prior, /flock_peer_retired/);
  assert.equal(remote.get(['d']), undefined);
  assert.notEqual((await write(client(), 'e')).peerId, a.peerId);
});

test('Meta rejects a clock that cannot advance without losing precision', async () => {
  const live = new Flock('reader');
  const remote = new Flock('server');
  live.set(['future'], true, Number.MAX_SAFE_INTEGER);
  live.commit();
  const client = {
    async append({ part }) {
      remote.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      return { ok: true };
    },
  };
  await assert.rejects(
    stageFlockAppend(live, client, (staged) => staged.set(['title'], 'lost')),
    /flock_clock_overflow/,
  );
  assert.equal(remote.get(['title']), undefined);
});

test('Meta rejects stale queued writes and cancelled preflights before submission', async () => {
  const remote = new Flock('server');
  const identity = { userId: 'a', workspace: 'workspace' };
  const client = {
    async append({ part }) {
      remote.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      return { ok: true };
    },
  };
  bindMetaClient(
    client,
    'a',
    { gatewayBaseUrl: 'https://example.invalid' },
    'workspace:meta',
    () => identity,
  );
  const write = (key, options) =>
    stageFlockAppend(
      new Flock('reader'),
      client,
      (staged) => staged.set([key], true),
      options,
    );
  const hold = Promise.withResolvers();
  const staged = Promise.withResolvers();
  const first = write('first', {
    beforeAppend() {
      staged.resolve();
      return hold.promise;
    },
  });
  await staged.promise;
  const second = write('waiting');
  identity.userId = 'b';
  hold.resolve();
  await Promise.all([
    assert.rejects(first, /workspace_changed/),
    assert.rejects(second, /workspace_changed/),
  ]);
  identity.userId = 'a';
  identity.workspace = 'another';
  await assert.rejects(write('wrong-workspace'), /workspace_changed/);
  identity.workspace = 'workspace';
  const abort = new AbortController();
  const cancel = write('cancelled', {
    signal: abort.signal,
    beforeAppend: async () => {
      abort.abort(new Error('cancelled'));
    },
  });
  await assert.rejects(cancel, /cancelled/);
  await write('restored');
  assert.deepEqual(
    remote.scan().map((row) => row.key),
    [['restored']],
  );
});
