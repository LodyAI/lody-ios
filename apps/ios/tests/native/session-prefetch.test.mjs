import assert from 'node:assert/strict';
import test from 'node:test';
import 'fake-indexeddb/auto';
import { LoroDoc } from 'loro-crdt/base64';
import {
  createLocalStorageHighWaterStore,
  createLocalStoragePrefetchCrashGuard,
  createSessionPrefetchCoordinator,
  isSessionUnreadForPrefetch,
  MOBILE_SESSION_PREFETCH_POLICY,
} from '../../../../packages/cloud-runtime/src/runtime/session-prefetch.ts';
import {
  classifyStreamsIngressUrl,
  installFetchIngressMeter,
  NetworkIngressMeter,
} from '../../../../packages/cloud-runtime/src/runtime/network-ingress.ts';
import { openWorkspaceRepo } from '../../../../packages/cloud-runtime/src/runtime/workspace-repo.ts';

function createFakeScheduler() {
  let now = 1_000;
  let nextId = 1;
  const timers = new Map();

  const clock = { now: () => now };
  const scheduler = {
    setTimeout(handler, ms) {
      const id = nextId++;
      timers.set(id, { at: now + Math.max(0, ms), handler });
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
  };

  async function flushMicrotasks(rounds = 6) {
    for (let i = 0; i < rounds; i += 1) {
      await Promise.resolve();
    }
  }

  async function advance(ms) {
    const target = now + ms;
    while (true) {
      let nextEntry = null;
      for (const [id, entry] of timers.entries()) {
        if (entry.at <= target && (!nextEntry || entry.at < nextEntry.at)) {
          nextEntry = { id, ...entry };
        }
      }
      if (!nextEntry) break;
      timers.delete(nextEntry.id);
      now = nextEntry.at;
      nextEntry.handler();
      await flushMicrotasks();
    }
    now = target;
    await flushMicrotasks();
  }

  return {
    clock,
    scheduler,
    advance,
    flushMicrotasks,
    pendingCount: () => timers.size,
  };
}

function createMemoryStorage() {
  const map = new Map();
  return {
    getItem: (key) => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => {
      map.set(key, String(value));
    },
    snapshot: () => Object.fromEntries(map),
  };
}

test('unread-first priority orders unread idle ahead of unread running, pinned, and read, within the 20-session window', async () => {
  const { clock, scheduler, advance } = createFakeScheduler();
  const started = [];
  const coordinator = createSessionPrefetchCoordinator({
    canRun: () => true,
    isSessionLive: (id) => id === 'live-unread',
    prefetch: async (sessionId) => {
      started.push(sessionId);
      return 'synced';
    },
    policy: {
      candidateWindow: 20,
      initialDelayMs: 100,
      burstDebounceMs: 50,
      batchCooldownMs: 10,
      prefetchTimeoutMs: 5_000,
      failedCooldownMs: 1_000,
    },
    clock,
    scheduler,
  });

  const extraRead = Array.from({ length: 22 }, (_, index) => ({
    id: `read-${String(index).padStart(2, '0')}`,
    lastMessageAt: 100 + index,
    lastReadAt: 100 + index,
    status: 'idle',
  }));

  coordinator.updateSessions([
    ...extraRead,
    {
      id: 'archived-unread',
      lastMessageAt: 999,
      archived: true,
      status: 'idle',
    },
    {
      id: 'closed-tab-unread',
      lastMessageAt: 998,
      isTabClosed: true,
      status: 'idle',
    },
    { id: 'empty-session', status: 'idle' },
    { id: 'live-unread', lastMessageAt: 997, status: 'idle' },
    {
      id: 'read-pinned',
      lastMessageAt: 200,
      lastReadAt: 200,
      pinned: true,
      status: 'idle',
    },
    {
      id: 'read-running',
      lastMessageAt: 210,
      lastReadAt: 210,
      status: 'running',
    },
    {
      id: 'unread-running',
      lastMessageAt: 300,
      lastReadAt: 100,
      status: 'running',
    },
    {
      id: 'unread-idle-older',
      lastMessageAt: 250,
      lastReadAt: 100,
      status: 'idle',
    },
    {
      id: 'unread-permission',
      lastMessageAt: 280,
      lastReadAt: 100,
      status: 'requestPermission',
    },
    {
      id: 'unread-pinned-idle',
      lastMessageAt: 220,
      lastReadAt: 100,
      pinned: true,
      status: 'idle',
    },
  ]);

  assert.equal(
    isSessionUnreadForPrefetch({ id: 'a', lastMessageAt: 10, lastReadAt: 5 }),
    true,
  );
  assert.equal(
    isSessionUnreadForPrefetch({ id: 'b', lastMessageAt: 10, lastReadAt: 10 }),
    false,
  );
  assert.equal(isSessionUnreadForPrefetch({ id: 'c' }), false);

  await advance(50);
  assert.deepEqual(
    started,
    [],
    'respects initialDelayMs before starting first prefetch',
  );

  await advance(1_000);
  assert.deepEqual(started.slice(0, 6), [
    'unread-pinned-idle',
    'unread-permission',
    'unread-idle-older',
    'unread-running',
    'read-pinned',
    'read-running',
  ]);
  assert.equal(started.length, 19, '20-session window minus 1 live session');
  assert.equal(started.includes('archived-unread'), false);
  assert.equal(started.includes('closed-tab-unread'), false);
  assert.equal(started.includes('empty-session'), false);
  assert.equal(started.includes('live-unread'), false);
  assert.equal(
    started.includes('read-00'),
    false,
    'oldest sessions outside 20-session window stay on-demand',
  );
  coordinator.stop();
});

test('high-water store deduplicates covered sessions across restarts, isolates scopes, and bounds entries', async () => {
  const storage = createMemoryStorage();
  const storeA = createLocalStorageHighWaterStore('u1', 'ws1', {
    storage,
    suffix: 'test',
    maxEntries: 3,
  });
  storeA.set('s1', 100);
  storeA.set('s2', 200);
  storeA.set('s3', 300);
  storeA.set('s4', 400);

  const reloadedA = createLocalStorageHighWaterStore('u1', 'ws1', {
    storage,
    suffix: 'test',
    maxEntries: 3,
  });
  assert.equal(
    reloadedA.get('s1'),
    undefined,
    'oldest entry evicted past maxEntries',
  );
  assert.equal(reloadedA.get('s2'), 200);
  assert.equal(reloadedA.get('s3'), 300);
  assert.equal(reloadedA.get('s4'), 400);

  const storeB = createLocalStorageHighWaterStore('u1', 'ws2', {
    storage,
    suffix: 'test',
    maxEntries: 3,
  });
  assert.equal(storeB.get('s4'), undefined, 'workspace scopes remain isolated');

  const { clock, scheduler, advance } = createFakeScheduler();
  const started = [];
  const coordinator = createSessionPrefetchCoordinator({
    canRun: () => true,
    isSessionLive: () => false,
    highWaterStore: reloadedA,
    prefetch: async (id) => {
      started.push(id);
      return 'synced';
    },
    policy: { initialDelayMs: 10, burstDebounceMs: 10, batchCooldownMs: 10 },
    clock,
    scheduler,
  });

  coordinator.recordSynced('s5', 500);
  coordinator.updateSessions([
    { id: 's4', lastMessageAt: 400, lastReadAt: 100 },
    { id: 's5', lastMessageAt: 500, lastReadAt: 100 },
    { id: 's6', lastMessageAt: 600, lastReadAt: 100 },
  ]);

  await advance(100);
  assert.deepEqual(started, ['s6']);

  coordinator.updateSessions([
    { id: 's4', lastMessageAt: 450, lastReadAt: 100 },
    { id: 's6', lastMessageAt: 600, lastReadAt: 100 },
  ]);
  await advance(100);
  assert.deepEqual(
    started,
    ['s6', 's4'],
    'advancing lastMessageAt re-enqueues the session',
  );
  coordinator.stop();
});

test('running sessions respect runningRePrefetchCooldownMs after initial prefetch and re-sync immediately on settle', async () => {
  const { clock, scheduler, advance } = createFakeScheduler();
  const started = [];
  const coordinator = createSessionPrefetchCoordinator({
    canRun: () => true,
    isSessionLive: () => false,
    prefetch: async (id) => {
      started.push(id);
      return 'synced';
    },
    policy: {
      initialDelayMs: 10,
      burstDebounceMs: 10,
      batchCooldownMs: 10,
      runningRePrefetchCooldownMs: 300_000,
    },
    clock,
    scheduler,
  });

  // First prefetch of an uncovered running session succeeds.
  coordinator.updateSessions([
    { id: 's-run', lastMessageAt: 100, lastReadAt: 50, status: 'running' },
  ]);
  await advance(50);
  assert.deepEqual(started, ['s-run']);

  // Rapid lastMessageAt ticks while still running do not re-prefetch during cooldown.
  for (let i = 1; i <= 5; i += 1) {
    coordinator.updateSessions([
      {
        id: 's-run',
        lastMessageAt: 100 + i * 10,
        lastReadAt: 50,
        status: 'running',
      },
    ]);
    await advance(5_000);
  }
  assert.deepEqual(
    started,
    ['s-run'],
    'running session must not thrash re-prefetch during cooldown',
  );

  // Transitioning out of running immediately makes the settled transcript eligible.
  coordinator.updateSessions([
    { id: 's-run', lastMessageAt: 200, lastReadAt: 50, status: 'idle' },
  ]);
  await advance(50);
  assert.deepEqual(started, ['s-run', 's-run']);

  // Advancing past runningRePrefetchCooldownMs also allows a fresh running catch-up.
  coordinator.updateSessions([
    { id: 's-run', lastMessageAt: 250, lastReadAt: 50, status: 'running' },
  ]);
  await advance(200_000);
  assert.deepEqual(started, ['s-run', 's-run']);
  await advance(120_000);
  assert.deepEqual(started, ['s-run', 's-run', 's-run']);
  coordinator.stop();
});

test('foreground open cancels in-flight prefetch immediately and pausing yields until resumed', async () => {
  const { clock, scheduler, advance, flushMicrotasks } = createFakeScheduler();
  let canRun = true;
  const live = new Set();
  const inFlightSignals = new Map();
  const resolvers = new Map();
  const started = [];

  const coordinator = createSessionPrefetchCoordinator({
    canRun: () => canRun,
    isSessionLive: (id) => live.has(id),
    prefetch: (id, _at, signal) => {
      started.push(id);
      inFlightSignals.set(id, signal);
      return new Promise((resolve) => {
        resolvers.set(id, resolve);
        signal.addEventListener('abort', () => resolve('skipped'), {
          once: true,
        });
      });
    },
    policy: { initialDelayMs: 10, burstDebounceMs: 10, batchCooldownMs: 100 },
    clock,
    scheduler,
  });

  coordinator.updateSessions([
    { id: 's1', lastMessageAt: 200, lastReadAt: 100 },
    { id: 's2', lastMessageAt: 190, lastReadAt: 100 },
  ]);

  await advance(10);
  assert.deepEqual(started, ['s1']);
  assert.equal(coordinator.getState().inFlight, 's1');

  // User taps s1: foreground opens s1 and cancels its background prefetch immediately.
  live.add('s1');
  coordinator.cancel('s1');
  assert.equal(inFlightSignals.get('s1')?.aborted, true);
  await flushMicrotasks();

  // Next candidate s2 starts without waiting for batch cooldown after cancellation.
  await advance(0);
  assert.deepEqual(started, ['s1', 's2']);
  assert.equal(coordinator.getState().inFlight, 's2');

  // App goes to background (or foreground session starts syncing): abort in-flight prefetch.
  canRun = false;
  coordinator.refresh();
  assert.equal(inFlightSignals.get('s2')?.aborted, true);
  await flushMicrotasks();
  assert.equal(coordinator.getState().inFlight, null);

  // Resume foreground: s2 restarts and finishes.
  canRun = true;
  coordinator.refresh();
  await advance(10);
  assert.deepEqual(started, ['s1', 's2', 's2']);
  resolvers.get('s2')('synced');
  await flushMicrotasks();
  assert.equal(coordinator.getState().inFlight, null);
  assert.deepEqual(coordinator.getState().candidates, []);
  coordinator.stop();
});

test('failure containment backs off failed sessions, times out hung runs, and avoids hot loops on not_found/skipped', async () => {
  const { clock, scheduler, advance } = createFakeScheduler();
  const attempts = [];
  const outcomes = [];
  const behavior = new Map([
    ['s-not-found', 'not_found'],
    ['s-skipped', 'skipped'],
    ['s-fail', 'failed'],
    ['s-hang', 'hang'],
  ]);

  const coordinator = createSessionPrefetchCoordinator({
    canRun: () => true,
    isSessionLive: () => false,
    prefetch: (id, _at, signal) => {
      attempts.push(id);
      const mode = behavior.get(id) ?? 'synced';
      if (mode === 'hang') {
        return new Promise((resolve) => {
          signal.addEventListener('abort', () => resolve('failed'), {
            once: true,
          });
        });
      }
      return Promise.resolve(mode);
    },
    onOutcome: (id, outcome) => outcomes.push([id, outcome]),
    policy: {
      initialDelayMs: 10,
      burstDebounceMs: 10,
      batchCooldownMs: 50,
      prefetchTimeoutMs: 500,
      failedCooldownMs: 2_000,
    },
    clock,
    scheduler,
  });

  coordinator.updateSessions([
    { id: 's-not-found', lastMessageAt: 400, lastReadAt: 100 },
    { id: 's-skipped', lastMessageAt: 350, lastReadAt: 100 },
    { id: 's-fail', lastMessageAt: 300, lastReadAt: 100 },
    { id: 's-hang', lastMessageAt: 250, lastReadAt: 100 },
    { id: 's-ok', lastMessageAt: 200, lastReadAt: 100 },
  ]);

  // Run through all candidates including the 500ms timeout on s-hang.
  await advance(1_200);
  assert.deepEqual(attempts, [
    's-not-found',
    's-skipped',
    's-fail',
    's-hang',
    's-ok',
  ]);
  assert.deepEqual(outcomes, [
    ['s-not-found', 'not_found'],
    ['s-skipped', 'skipped'],
    ['s-fail', 'failed'],
    ['s-hang', 'failed'],
    ['s-ok', 'synced'],
  ]);

  // After failure cooldown elapses, failed sessions retry while not_found/skipped stay quiet.
  behavior.set('s-fail', 'synced');
  behavior.set('s-hang', 'synced');
  await advance(3_000);
  assert.deepEqual(attempts, [
    's-not-found',
    's-skipped',
    's-fail',
    's-hang',
    's-ok',
    's-fail',
    's-hang',
  ]);

  // Advancing lastMessageAt on s-not-found re-enables it cleanly.
  behavior.set('s-not-found', 'synced');
  coordinator.updateSessions([
    { id: 's-not-found', lastMessageAt: 450, lastReadAt: 100 },
    { id: 's-skipped', lastMessageAt: 350, lastReadAt: 100 },
  ]);
  await advance(200);
  assert.equal(attempts.at(-1), 's-not-found');
  coordinator.stop();
});

test('WorkspaceRepoSession.syncSessionDocOnce persists synced updates, unloads memory, and respects foreground handoff', async () => {
  const previousFetch = globalThis.fetch;
  const sourceDoc = new LoroDoc();
  const history = sourceDoc.getList('history');
  history.push({ id: 'u1', role: 'user', content: 'Unread prompt' });
  history.push({ id: 'a1', role: 'assistant', content: 'Prefetched reply' });
  sourceDoc.commit();
  const snapshotBytes = sourceDoc.export({ mode: 'snapshot' });
  const remoteStreamName = 'ws-prefetch:s:s-unread';
  let bootstrapCalls = 0;
  let readCalls = 0;

  globalThis.fetch = async (input, init) => {
    const url = typeof input === 'string' ? input : input.url;
    const method = (
      init?.method ??
      (typeof input === 'string' ? 'GET' : input.method) ??
      'GET'
    ).toUpperCase();
    const parsed = new URL(url);
    const tail = decodeURIComponent(
      parsed.pathname.split('/ds/lody/')[1] ?? '',
    );

    if (tail === `${remoteStreamName}/bootstrap`) {
      bootstrapCalls += 1;
      const enc = new TextEncoder();
      const head = enc.encode(
        '--b\r\nContent-Type: application/octet-stream\r\n\r\n',
      );
      const foot = enc.encode('\r\n--b--\r\n');
      const body = new Uint8Array(
        head.byteLength + snapshotBytes.byteLength + foot.byteLength,
      );
      body.set(head, 0);
      body.set(snapshotBytes, head.byteLength);
      body.set(foot, head.byteLength + snapshotBytes.byteLength);
      return new Response(body, {
        status: 200,
        headers: {
          'Content-Type': 'multipart/mixed; boundary=b',
          'Stream-Next-Offset': '00000000000000000001',
          'Stream-Snapshot-Offset': '00000000000000000001',
          'Stream-Up-To-Date': 'true',
          'Stream-Cursor': 'c1',
        },
      });
    }
    if (tail === remoteStreamName) {
      if (method === 'HEAD') {
        return new Response(null, {
          status: 200,
          headers: {
            'Stream-Next-Offset': '00000000000000000001',
            'Stream-Snapshot-Offset': '00000000000000000001',
          },
        });
      }
      readCalls += 1;
      return new Response(new Uint8Array(0), {
        status: 200,
        headers: {
          'Content-Type': 'application/octet-stream',
          'Stream-Next-Offset': '00000000000000000001',
          'Stream-Up-To-Date': 'true',
          'Stream-Cursor': 'c1',
        },
      });
    }
    return new Response(null, { status: 404 });
  };

  let session;
  try {
    session = await openWorkspaceRepo({
      accountId: 'acc-prefetch',
      workspaceId: 'ws-prefetch',
      storageSuffix: `prefetch-${Date.now()}-${Math.random().toString(36).slice(2)}`,
      webSocketEnabled: false,
      getGrant: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'https://streams.example.invalid',
        expiresIn: 3600,
      }),
    });

    const first = await session.syncSessionDocOnce('s-unread');
    assert.equal(first.ok, true);
    assert.equal(
      bootstrapCalls,
      1,
      'initial prefetch bootstraps the unread session doc',
    );

    // Foreground open reads the persisted doc immediately and catches up incrementally without re-bootstrapping.
    const joined = await session.joinSessionDoc('s-unread');
    try {
      const entries = joined.doc.getList('history').toJSON();
      assert.equal(entries.length, 2);
      assert.equal(entries[0].content, 'Unread prompt');
      assert.equal(entries[1].content, 'Prefetched reply');
      const waited = await joined.subscription.waitFor({
        phase: 'caught-up',
        timeout: 5_000,
      });
      assert.equal(waited.status, 'complete');
      assert.equal(
        bootstrapCalls,
        1,
        'saved cursor prevents redundant re-bootstrap after prefetch unload',
      );
      assert.ok(readCalls >= 1);
    } finally {
      joined.subscription.unsubscribe();
    }

    // When shouldUnload returns false (foreground took ownership), syncSessionDocOnce keeps the doc loaded.
    let keptLoaded = false;
    const second = await session.syncSessionDocOnce('s-unread', {
      shouldUnload: () => {
        keptLoaded = true;
        return false;
      },
    });
    assert.equal(second.ok, true);
    assert.equal(keptLoaded, true);
    await session.unloadSessionDoc('s-unread');
  } finally {
    await session?.destroy();
    globalThis.fetch = previousFetch;
    sourceDoc.free();
  }
});

test('MOBILE_SESSION_PREFETCH_POLICY uses conservative mobile window and cooldowns', () => {
  assert.equal(MOBILE_SESSION_PREFETCH_POLICY.candidateWindow, 10);
  assert.ok(MOBILE_SESSION_PREFETCH_POLICY.initialDelayMs >= 5_000);
  assert.ok(MOBILE_SESSION_PREFETCH_POLICY.batchCooldownMs >= 20_000);
  assert.ok(
    MOBILE_SESSION_PREFETCH_POLICY.runningRePrefetchCooldownMs >= 10 * 60_000,
  );
});

test('NetworkIngressMeter classifies Streams URLs into coarse buckets and meters fetch content-length', async () => {
  assert.equal(
    classifyStreamsIngressUrl(
      'https://streams.example.invalid/ds/lody/ws-1%3Ameta/bootstrap',
    ),
    'meta',
  );
  assert.equal(
    classifyStreamsIngressUrl(
      'https://streams.example.invalid/ds/lody/ws-1%3Awf%3Aworkspace',
    ),
    'workspace',
  );
  assert.equal(
    classifyStreamsIngressUrl(
      'https://streams.example.invalid/ds/lody/ws-1%3Amf%3Amachine-1',
    ),
    'machine',
  );
  assert.equal(
    classifyStreamsIngressUrl(
      'https://streams.example.invalid/ds/lody/ws-1%3Ash%3Asess-1',
    ),
    'roost',
  );
  assert.equal(
    classifyStreamsIngressUrl(
      'https://streams.example.invalid/ds/lody/ws-1%3As%3Asess-1',
    ),
    'session',
  );
  assert.equal(
    classifyStreamsIngressUrl('https://convex.example.invalid/api/query'),
    'other',
  );

  const meter = new NetworkIngressMeter();
  const previousFetch = globalThis.fetch;
  globalThis.fetch = async () =>
    new Response(new Uint8Array(100), {
      status: 200,
      headers: { 'content-length': String(128 * 1024) },
    });
  const uninstall = installFetchIngressMeter(meter);
  try {
    await globalThis.fetch(
      'https://streams.example.invalid/ds/lody/ws-1%3Ash%3Asess-42',
    );
    await globalThis.fetch(
      'https://streams.example.invalid/ds/lody/ws-1%3Ameta',
    );
    const drained = meter.drain(64 * 1024);
    assert.deepEqual(
      drained.sort((a, b) => a.bucket.localeCompare(b.bucket)),
      [
        { bucket: 'meta', bytes: 128 * 1024 },
        { bucket: 'roost', bytes: 128 * 1024 },
      ],
    );
    assert.deepEqual(meter.drain(1), []);
  } finally {
    uninstall();
    globalThis.fetch = previousFetch;
  }
});

test('Streams diagnostics use the grant origin and discard private device fields', async () => {
  const { setStreamsAppVersion } =
    await import('../../../../packages/cloud-runtime/src/runtime/network-ingress.ts');
  const original = globalThis.fetch;
  const requests = [];
  globalThis.fetch = async (url, init) => {
    requests.push(new Request(url, init));
    return new Response(null);
  };
  const origins = new Set(['https://example.org']);
  const stop = installFetchIngressMeter(new NetworkIngressMeter(), origins);
  try {
    setStreamsAppVersion('0.122.0');
    const url = 'https://example.org/ds/lody/synthetic/bootstrap';
    await fetch(url, { headers: { authorization: 'Bearer secret' } });
    assert.equal(requests[0].headers.get('authorization'), 'Bearer secret');
    assert.equal(requests[0].redirect, 'error');
    assert.match(
      requests[0].headers.get('X-Loro-Client'),
      /app_version=0.122.0;runtime=mobile;platform=ios;sdk=js;sdk_version=0.17.1;crdt_version=0.26.2$/,
    );
    const context = requests[0].headers.get('X-Loro-Context');
    assert.match(
      context,
      /^entry=shared;action=sync;phase=bootstrap;instance=[a-f0-9]{16}$/,
    );
    assert.match(requests[0].headers.get('X-Loro-Client'), /^[ -~]{1,512}$/);
    setStreamsAppVersion('1.2.3-private');
    await fetch(url);
    assert.ok(
      !requests[1].headers.get('X-Loro-Client').includes('app_version'),
    );
    assert.equal(requests[1].headers.get('X-Loro-Context'), context);
    origins.clear();
    await fetch(url);
    assert.equal(requests[2].headers.has('X-Loro-Client'), false);
  } finally {
    setStreamsAppVersion();
    stop();
    globalThis.fetch = original;
  }
});

test('prefetch crash guard quarantines a session whose WebContent process terminated mid-prefetch, clears on clean pause/sync, and debounces foreground resume', async () => {
  const storage = createMemoryStorage();
  const { clock, scheduler, advance, flushMicrotasks } = createFakeScheduler();

  // 1. First runtime starts prefetching s-huge and dies abruptly without settling.
  const guard1 = createLocalStoragePrefetchCrashGuard('u1', 'ws1', {
    storage,
    suffix: '',
    quarantineMs: 60_000,
    clock,
  });
  let started1 = [];
  const coordinator1 = createSessionPrefetchCoordinator({
    canRun: () => true,
    isSessionLive: () => false,
    crashGuard: guard1,
    prefetch: (sessionId) => {
      started1.push(sessionId);
      return new Promise(() => {});
    },
    policy: {
      initialDelayMs: 50,
      burstDebounceMs: 25,
      batchCooldownMs: 10,
      prefetchTimeoutMs: 5_000,
    },
    clock,
    scheduler,
  });
  coordinator1.updateSessions([
    { id: 's-huge', lastMessageAt: 300, lastReadAt: 100 },
    { id: 's-good', lastMessageAt: 200, lastReadAt: 100 },
  ]);
  await advance(50);
  assert.deepEqual(started1, ['s-huge']);

  // 2. Next runtime boots after process_terminated: leftover inFlight quarantines s-huge and prefetches s-good instead.
  const guard2 = createLocalStoragePrefetchCrashGuard('u1', 'ws1', {
    storage,
    suffix: '',
    quarantineMs: 60_000,
    clock,
  });
  assert.equal(guard2.isQuarantined('s-huge', clock.now()), true);
  let canRun = true;
  const started2 = [];
  const pendingResolvers = new Map();
  const coordinator2 = createSessionPrefetchCoordinator({
    canRun: () => canRun,
    isSessionLive: () => false,
    crashGuard: guard2,
    prefetch: (sessionId, _lastMessageAt, signal) => {
      started2.push(sessionId);
      return new Promise((resolve) => {
        pendingResolvers.set(sessionId, resolve);
        signal.addEventListener('abort', () => resolve('skipped'), {
          once: true,
        });
      });
    },
    policy: {
      initialDelayMs: 50,
      burstDebounceMs: 25,
      batchCooldownMs: 10,
      prefetchTimeoutMs: 5_000,
    },
    clock,
    scheduler,
  });
  coordinator2.updateSessions([
    { id: 's-huge', lastMessageAt: 300, lastReadAt: 100 },
    { id: 's-good', lastMessageAt: 200, lastReadAt: 100 },
  ]);
  await advance(50);
  assert.deepEqual(started2, ['s-good']);

  // 3. Normal background pause clears inFlight synchronously (never falsely quarantining s-good),
  // and returning to foreground waits burstDebounceMs instead of firing at 0ms.
  canRun = false;
  coordinator2.refresh();
  await flushMicrotasks();
  const guardAfterPause = createLocalStoragePrefetchCrashGuard('u1', 'ws1', {
    storage,
    suffix: '',
    quarantineMs: 60_000,
    clock,
  });
  assert.equal(guardAfterPause.isQuarantined('s-good', clock.now()), false);

  canRun = true;
  coordinator2.refresh();
  await advance(10);
  assert.deepEqual(started2, ['s-good']);
  await advance(15);
  assert.deepEqual(started2, ['s-good', 's-good']);
  pendingResolvers.get('s-good')('synced');
  await flushMicrotasks();

  // 4. Clean foreground sync clears quarantine for s-huge.
  coordinator2.recordSynced('s-huge', 300);
  assert.equal(guard2.isQuarantined('s-huge', clock.now()), false);
  coordinator2.stop();
});

test('bounded prefetch ranking matches a full stable sort after edits, reorders and removal', async () => {
  const { comparePrefetchCandidates } =
    await import('../../../../packages/cloud-runtime/src/runtime/session-prefetch.ts');
  const { clock, scheduler } = createFakeScheduler();
  const c = createSessionPrefetchCoordinator({
    clock,
    scheduler,
    canRun: () => true,
    isSessionLive: () => false,
    prefetch: async () => 'synced',
    policy: { runningRePrefetchCooldownMs: 0 },
  });
  const sessions = Array.from({ length: 200 }, (_, i) => ({
    id: String(i),
    lastMessageAt: 1 + ((i * 47) % 37),
    lastReadAt: i % 3 ? 4 : 55,
    pinned: i % 7 === 0,
    status: i % 4 ? 'idle' : 'running',
    archived: i % 11 === 0,
    isTabClosed: i % 17 === 0,
  }));
  for (const rows of [
    sessions,
    [...sessions].reverse(),
    [
      ...sessions,
      { ...sessions[1], lastMessageAt: 9999, pinned: true, status: 'idle' },
    ],
    sessions.slice(7, 15),
    [],
  ]) {
    c.updateSessions(rows);
    const valid = [...new Map(rows.map((s) => [s.id, s])).values()].filter(
      (s) => !s.archived && !s.isTabClosed,
    );
    const expected = valid
      .sort(comparePrefetchCandidates)
      .slice(0, 10)
      .map((s) => s.id);
    assert.deepEqual(c.getState().candidates, expected);
    assert.deepEqual(c.getState().candidates, expected);
  }
  c.stop();
});

test('sparse prefetch updates keep ranking across unrelated ticks and re-evaluate eligibility', async () => {
  const { clock, scheduler } = createFakeScheduler();
  let reads = 0;
  const fixed = {
    id: 'a',
    get lastMessageAt() {
      reads++;
      return 200;
    },
  };
  const coordinator = createSessionPrefetchCoordinator({
    clock,
    scheduler,
    canRun: () => true,
    isSessionLive: () => false,
    prefetch: async () => 'synced',
    policy: { candidateWindow: 1, runningRePrefetchCooldownMs: 0 },
  });
  let changed = { id: 'b', lastMessageAt: 100 };
  const update = (patch) => {
    changed = { ...changed, ...patch };
    coordinator.updateSessions([fixed, changed]);
    return coordinator.getState().candidates;
  };
  assert.deepEqual(update({}), ['a']);
  reads = 0;
  assert.deepEqual(update({ title: 'new' }), ['a']);
  assert.equal(reads, 1);
  assert.deepEqual(update({ pinned: true }), ['b']);
  assert.deepEqual(update({ isTabClosed: true }), ['a']);
  assert.deepEqual(update({ isTabClosed: false, status: 'running' }), ['a']);
  assert.deepEqual(update({ status: 'idle', lastReadAt: 150 }), ['a']);
  assert.deepEqual(update({ lastMessageAt: 300 }), ['b']);
  assert.deepEqual(update({ archived: true }), ['a']);
  coordinator.stop();
});
