import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';

const DAY = 86_400_000;

// The production runtime bundle over synthetic streams: meta, the workspace
// settings Flock and one machine. Nothing reaches the network.
async function runtimeFixture({
  signal,
  serverOffset,
  streamHead,
  workspaceMissing = false,
  openedBySessionId,
  failAppend = () => false,
  beforeAppend = undefined,
  serverTime = () => Date.now() + serverOffset,
}) {
  const now = Date.now();
  const meta = new Flock('meta');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { name: 'Mac', ownerUserId: 'u1' });
  for (const [id, fields] of [
    // Quiet for a day on the device clock, eleven days on the server's.
    ['recent', { lastMessageAt: now - DAY, openedBySessionId }],
    ['other', { lastMessageAt: now + serverOffset - 60_000 }],
  ]) {
    meta.set(['e', `session-${id}`], true);
    meta.set(['m', `session-${id}`], {
      id,
      machineId: 'm1',
      userId: 'u1',
      title: id,
      status: { type: 'idle' },
      createdAt: new Date(now - 2 * DAY).toISOString(),
      lastReadAt: now + serverOffset,
      ...fields,
    });
  }
  const workspace = new Flock('workspace');
  workspace.set(['pinSection', 's1'], {
    id: 's1',
    name: 'One',
    orderKey: '80',
  });
  const snapshots = {
    'w1:meta': meta.exportFile(),
    ...(workspaceMissing ? {} : { 'w1:wf:workspace': workspace.exportFile() }),
    'w1:mf:m1': new Flock('machine').exportFile(),
  };
  // A stream is its snapshot plus every accepted append, as the server keeps it.
  const accepted = new Map();
  const created = [];
  const appends = [];
  const bootstraps = [];
  const pollers = new Map();
  const pollerWaiters = new Map();
  globalThis.__statusClient = class {
    constructor({ url }) {
      this.stream = decodeURIComponent(url.split('/ds/lody/')[1]);
    }
    async head() {
      return streamHead(this.stream);
    }
    async bootstrap() {
      bootstraps.push(this.stream);
      const body = snapshots[this.stream];
      const parts = accepted.get(this.stream) ?? [];
      if (!body && !created.includes(this.stream))
        return { ok: false, result: { code: 'not_found' } };
      return {
        ok: true,
        result: {
          snapshotOffset: body ? '1' : '-1',
          nextOffset: String(1 + parts.length),
          upToDate: true,
          ...(body ? { snapshot: { body } } : {}),
          updates: parts.map((part) => ({ body: part })),
        },
      };
    }
    readOnce({ offset }) {
      return new Promise((resolve) => {
        const entry = { offset, resolve };
        pollers.set(this.stream, entry);
        const waiting = pollerWaiters.get(this.stream);
        if (waiting) {
          pollerWaiters.delete(this.stream);
          waiting(entry);
        }
      });
    }
    async create() {
      const exists = !!snapshots[this.stream] || created.includes(this.stream);
      if (!exists) created.push(this.stream);
      return { ok: true, result: { created: !exists } };
    }
    async append({ part }) {
      const update = JSON.parse(
        new TextDecoder().decode(part.body.subarray(4)),
      );
      if (beforeAppend) await beforeAppend(this.stream, update);
      if (failAppend(this.stream, update))
        return { ok: false, result: { code: 'network_error' } };
      if (!snapshots[this.stream] && !created.includes(this.stream))
        return { ok: false, result: { code: 'not_found' } };
      appends.push({ stream: this.stream, update });
      accepted.set(this.stream, [
        ...(accepted.get(this.stream) ?? []),
        part.body,
      ]);
      return { ok: true };
    }
  };
  const previousFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    assert.match(String(url), /\/api\/time$/);
    return new Response(JSON.stringify({ serverTime: serverTime() }));
  };
  const catalogs = [];
  const waiters = [];
  const eventWaiters = [];
  const replies = new Map();
  const events = [];
  globalThis.webkit = {
    messageHandlers: {
      dataRuntime: {
        postMessage(event) {
          if (event.type !== 'envelope') return;
          const message = JSON.parse(event.envelope);
          if (message.kind === 'event') {
            events.push(message);
            for (const waiter of [...eventWaiters])
              if (waiter.match(events)) {
                eventWaiters.splice(eventWaiters.indexOf(waiter), 1);
                waiter.resolve(message);
              }
          }
          replies.get(message.id)?.(message);
          if (message.kind === 'request' && message.method === 'grant')
            queueMicrotask(() =>
              globalThis.dataRuntime.receive(
                JSON.stringify({
                  v: 1,
                  gen: message.gen,
                  kind: 'result',
                  id: message.id,
                  method: 'grant',
                  payload: {
                    token: 'synthetic',
                    gatewayBaseUrl: 'https://example.invalid',
                    expiresIn: 3600,
                  },
                }),
              ),
            );
          if (message.kind === 'event' && message.method === 'catalog') {
            const catalog = JSON.parse(message.payload.catalog);
            catalogs.push(catalog);
            for (const waiter of [...waiters])
              if (waiter.match(catalog)) {
                waiters.splice(waiters.indexOf(waiter), 1);
                waiter.resolve(catalog);
              }
          }
        },
      },
    },
  };
  const root = new URL('../../../../', import.meta.url).pathname;
  const bundle = await build({
    absWorkingDir: root,
    entryPoints: ['packages/cloud-runtime/src/runtime/index.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'synthetic-streams',
        setup(build) {
          build.onResolve({ filter: /^loro-crdt$/ }, () =>
            build.resolve('loro-crdt/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          build.onResolve({ filter: /\.\/workspace-repo(\.ts)?$/ }, () => ({
            path: 'workspace-repo',
            namespace: 'workspace-repo-stub',
          }));
          build.onLoad(
            { filter: /.*/, namespace: 'workspace-repo-stub' },
            () => ({
              contents:
                'export class WorkspaceRepoStorageError extends Error {}; export const getLoroStreamsShardUrls = () => undefined; export const workspaceRepoErrorCode = () => "unknown"; export const isWorkspaceRepoAvailable = () => false; export const isStreamNotFoundError = () => false; export const isWorkspaceRepoStorageError = () => false; export const openWorkspaceRepo = async () => { throw new Error("stub"); };',
            }),
          );
          build.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
            build.resolve('@loro-dev/flock-wasm/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          build.onResolve(
            { filter: /^@loro-dev\/streams-crdt\/loro$/ },
            () => ({ path: 'presence', namespace: 'status-test' }),
          );
          build.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
            path: 'client',
            namespace: 'status-test',
          }));
          build.onLoad({ filter: /.*/, namespace: 'status-test' }, (args) => ({
            contents:
              args.path === 'client'
                ? `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export const StreamsClient = globalThis.__statusClient;`
                : `export const EphemeralStoreAdaptor = store => store;
                   export class EphemeralStreamCrdt {
                     constructor({streamUrl, adaptor}) {
                       if (streamUrl.endsWith('?ephemeral=presence')) globalThis.__statusPresence = adaptor;
                     }
                     async join({ onStatusChange }) {
                       onStatusChange('joined');
                       return { ok: true, value: { unsubscribe() {} } };
                     }
                     async close() {}
                   }`,
            resolveDir: '/',
          }));
        },
      },
    ],
  });
  const previousBroadcastChannel = globalThis.BroadcastChannel;
  globalThis.BroadcastChannel = undefined;
  await import(
    `data:text/javascript;base64,${Buffer.from(`${bundle.outputFiles[0].text}\n// ${crypto.randomUUID()}`).toString('base64')}`
  );
  let next = 0;
  const call = (method, payload = {}) => {
    const id = `call-${++next}`;
    const reply = new Promise((resolve) => replies.set(id, resolve));
    globalThis.dataRuntime.receive(
      JSON.stringify({ v: 1, gen: 1, kind: 'request', id, method, payload }),
    );
    return reply;
  };
  // Waits end with the test: a missing catalog fails the test, never hangs it.
  const catalog = (match) =>
    catalogs.find(match) ??
    new Promise((resolve, reject) => {
      waiters.push({ match, resolve });
      signal?.addEventListener('abort', () => reject(signal.reason), {
        once: true,
      });
    });
  const pushWorkspaceUpdate = (mutate) => {
    const poller = pollers.get('w1:wf:workspace');
    assert.ok(poller, 'expected active long-poll on w1:wf:workspace');
    pollers.delete('w1:wf:workspace');
    const version = workspace.version();
    mutate(workspace);
    workspace.commit();
    const json = new TextEncoder().encode(
      JSON.stringify(workspace.exportJson(version)),
    );
    const frame = new Uint8Array(4 + json.length);
    new DataView(frame.buffer).setUint32(0, json.length);
    frame.set(json, 4);
    poller.resolve({
      ok: true,
      result: {
        payload: { body: frame },
        nextOffset: String(Number(poller.offset) + 1),
        upToDate: true,
      },
    });
  };
  const waitForPoller = (stream) =>
    pollers.has(stream)
      ? Promise.resolve(pollers.get(stream))
      : new Promise((resolve, reject) => {
          pollerWaiters.set(stream, resolve);
          signal?.addEventListener('abort', () => reject(signal.reason), {
            once: true,
          });
        });
  const waitForEvent = (match) =>
    match(events)
      ? Promise.resolve()
      : new Promise((resolve, reject) => {
          eventWaiters.push({ match, resolve });
          signal?.addEventListener('abort', () => reject(signal.reason), {
            once: true,
          });
        });
  return {
    call,
    catalog,
    appends,
    created,
    bootstraps,
    catalogs,
    events,
    waitForPoller,
    waitForEvent,
    pushWorkspaceUpdate,
    dispose() {
      delete globalThis.webkit;
      delete globalThis.__statusClient;
      delete globalThis.__statusPresence;
      delete globalThis.dataRuntime;
      globalThis.fetch = previousFetch;
      globalThis.BroadcastChannel = previousBroadcastChannel;
    },
  };
}

test(
  'setParentConversation publishes a standalone row immediately after detach',
  { timeout: 30_000 },
  async (t) => {
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      openedBySessionId: 'other',
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      const ready = await runtime.catalog((c) => c.statusView?.sectionsLoaded);
      assert.equal(ready.statusView.parents.recent, 'other');
      const reply = await runtime.call('setParentConversation', {
        workspaceId: 'w1',
        sessionId: 'recent',
        parentConversationId: null,
      });
      assert.equal(reply.kind, 'result');
      const catalog = runtime.catalogs.at(-1);
      assert.equal(
        catalog.sessions.find((s) => s.id === 'recent').parentConversationId,
        null,
      );
      assert.deepEqual(catalog.statusView.parents, {});
      assert.ok(
        catalog.statusView.team.focus.some((row) => row.id === 'recent'),
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'the runtime publishes the Status view on the server clock and applies commands to both Flocks',
  { timeout: 30_000 },
  async (t) => {
    const serverOffset = 10 * DAY;
    const runtime = await runtimeFixture({ signal: t.signal, serverOffset });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      const ready = await runtime.catalog(
        (c) =>
          c.statusView?.sectionsLoaded &&
          c.statusView.team.focus.some(
            (row) => row.id === 'recent' && row.idle,
          ),
      );
      // Eleven quiet days on the server clock mark a row the device sees as
      // recent idle; only an explicit settle moves it to Settled.
      assert.deepEqual(ready.statusView.team.settled, []);
      assert.ok(ready.statusView.nowMs >= Date.now() + serverOffset - 60_000);
      assert.deepEqual(
        ready.pinSections.map((s) => s.id),
        ['s1'],
      );
      assert.deepEqual(
        ready.statusView.team.pinned.map((s) => s.sectionId),
        [null, 's1'],
      );
      assert.deepEqual(
        ready.statusView.mine.focus.map((row) => [
          row.id,
          row.canManage,
          row.idle,
        ]),
        [
          ['other', true, false],
          ['recent', true, true],
        ],
      );
      assert.equal(ready.statusView.team.canManageSections, true);

      const created = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: { type: 'createSection', sectionId: 's2', name: 'Two' },
      });
      assert.deepEqual(created.payload, { writes: 1 });
      assert.deepEqual(
        runtime.appends.map((a) => a.stream),
        ['w1:wf:workspace'],
      );
      await runtime.catalog((c) => c.pinSections.some((s) => s.id === 's2'));

      const moved = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        scope: 'mine',
        command: {
          type: 'move',
          sessionId: 'other',
          to: { area: 'pinned', sectionId: 's2' },
          beforeId: null,
        },
      });
      assert.deepEqual(moved.payload, { writes: 1 });
      assert.equal(runtime.appends.at(-1).stream, 'w1:meta');
      const pinned = await runtime.catalog(
        (c) =>
          c.statusView?.team.pinned.find((s) => s.sectionId === 's2')?.rows[0]
            ?.id === 'other',
      );
      assert.equal(
        pinned.sessions.find((s) => s.id === 'other').pinSectionId,
        's2',
      );

      // A command the planner refuses writes nothing.
      const refused = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: {
          type: 'snooze',
          sessionId: 'other',
          until: 1,
          includeOpened: false,
        },
      });
      assert.deepEqual(refused.payload, { writes: 0 });
      const wrong = await runtime.call('statusViewCommand', {
        workspaceId: 'w2',
        command: { type: 'deleteSection', sectionId: 's2' },
      });
      assert.equal(wrong.kind, 'error');

      const presets = await runtime.call('snoozePresets');
      assert.ok(presets.payload.nowMs >= Date.now() + serverOffset - 60_000);
      assert.equal(
        presets.payload.presets[0].until,
        presets.payload.nowMs + 3_600_000,
      );
      // The settings stream is not a workspace sync failure.
      assert.equal(
        runtime.events.some((e) => e.method === 'syncError'),
        false,
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

// Event-loop turns only, bounded: the runtime's own work settles in microtasks
// and zero-delay checkpoints.
async function until(condition, turns = 2000) {
  for (let turn = 0; turn < turns; turn++) {
    if (condition()) return;
    await new Promise((resolve) => setImmediate(resolve));
  }
  throw new Error('condition not reached');
}

test(
  'the first pin section in a workspace without a settings stream creates that stream',
  { timeout: 30_000 },
  async (t) => {
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      workspaceMissing: true,
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      const empty = await runtime.catalog(
        (c) =>
          c.statusView?.sectionsLoaded && c.statusView.team.canManageSections,
      );
      assert.deepEqual(empty.pinSections, []);
      const first = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: { type: 'createSection', sectionId: 's9', name: 'New' },
      });
      assert.deepEqual(first.payload, { writes: 1 });
      assert.deepEqual(runtime.created, ['w1:wf:workspace']);
      assert.equal(runtime.appends.at(-1).stream, 'w1:wf:workspace');
      await runtime.catalog((c) => c.pinSections.some((s) => s.id === 's9'));
      // The read restarts at once and gets the section back from the stream.
      await until(
        () =>
          runtime.bootstraps.filter((s) => s === 'w1:wf:workspace').length >= 2,
      );
      const second = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: { type: 'createSection', sectionId: 's10', name: 'Next' },
      });
      assert.deepEqual(second.payload, { writes: 1 });
      assert.deepEqual(runtime.created, ['w1:wf:workspace'], 'created once');
      const both = await runtime.catalog((c) => c.pinSections.length === 2);
      assert.deepEqual(
        both.pinSections.map((s) => s.id),
        ['s9', 's10'],
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'a failed append never mutates the live replica or triggers an extra bootstrap',
  { timeout: 30_000 },
  async (t) => {
    let failing = true;
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      failAppend: (stream) => failing && stream === 'w1:meta',
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      await runtime.catalog((c) =>
        c.statusView?.team.focus.some((row) => row.id === 'other'),
      );
      const refused = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: { type: 'settle', sessionId: 'other', includeOpened: false },
      });
      assert.equal(refused.kind, 'error');
      // Writes stage on a temporary Flock before append, so a failed append
      // leaves the live replica untouched and never forces a re-bootstrap.
      assert.equal(runtime.bootstraps.filter((s) => s === 'w1:meta').length, 1);
      failing = false;
      const reply = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        command: { type: 'setPinned', sessionId: 'recent', pinned: true },
      });
      assert.deepEqual(reply.payload, { writes: 1 });
      const after = await runtime.catalog((c) =>
        c.sessions.some((s) => s.id === 'recent' && s.pinned),
      );
      assert.equal(
        after.sessions.find((s) => s.id === 'other').settledAt,
        undefined,
      );
      assert.ok(after.statusView.team.focus.some((row) => row.id === 'other'));
      assert.ok(
        runtime.catalogs.every((c) =>
          c.sessions.every(
            (s) => s.id !== 'other' || s.settledAt === undefined,
          ),
        ),
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'widget freshness needs the current remote tail even after a foreground synced replay',
  { timeout: 30000 },
  async (t) => {
    const tails = new Map([
      ['w1:meta', '1'],
      ['w1:mf:m1', '1'],
    ]);
    let hold;
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      streamHead: (stream) => {
        if (hold) return hold();
        const nextOffset = tails.get(stream);
        if (!nextOffset) throw new Error('network_error');
        return { ok: true, result: { nextOffset, closed: false } };
      },
    });
    const { call, events, waitForEvent } = runtime;
    try {
      await call('hello', { protocol: 1, gen: 1, catalogDeltas: true });
      await call('start', { workspaceId: 'w1', userId: 'u1', active: true });
      await waitForEvent((items) =>
        items.some((e) => e.method === 'synced' && e.payload.streams === 3),
      );
      await runtime.waitForPoller('w1:mf:m1');
      // The very first synced can still contain a pending machine catalog.
      const pending = events.length;
      await call('requestCatalog', {});
      await waitForEvent((items) =>
        items.slice(pending).some((e) => e.method === 'synced'),
      );
      const revision = () =>
        events.findLast((e) => e.method === 'synced').payload.revision;
      const verify = async (
        machineId,
        workspaceId = 'w1',
        rev = revision(),
      ) => {
        const reply = await call('widgetCatalog', {
          workspaceId,
          revision: rev,
          conversations: true,
          machineId,
        });
        assert.equal(reply.kind, 'result');
        return reply.payload.confirmed;
      };
      assert.equal(await verify(), true);
      assert.equal(await verify('m1'), true);
      assert.equal(await verify('foreign'), false);
      assert.equal(await verify(undefined, 'other'), false);
      assert.equal(await verify(undefined, 'w1', revision() + 1), false);

      const now = Date.now();
      const put = (id, type, updatedAt) =>
        globalThis.__statusPresence.set(id, {
          kind: 'session',
          sessionId: id,
          status: { type, requestId: 'private' },
          updatedAt,
        });
      put('recent', 'running', now);
      put('other', 'requestPermission', now - 1000);
      put('unlisted', 'running', now);
      const live = () =>
        events.findLast((e) => e.method === 'widgetPresence').payload.sessions;
      await waitForEvent(() => live().length === 2);
      assert.deepEqual(
        live().sort((a, b) => a.sessionId.localeCompare(b.sessionId)),
        [
          { sessionId: 'other', waiting: true, expiresAt: now + 89000 },
          { sessionId: 'recent', waiting: false, expiresAt: now + 90000 },
        ],
      );
      put('recent', 'running', now - 90000);
      await waitForEvent(() => live().length === 1);
      assert.equal(live()[0].sessionId, 'other');

      const started = Promise.withResolvers();
      const delayed = Promise.withResolvers();
      hold = () => {
        started.resolve();
        return delayed.promise;
      };
      const oldCheck = verify();
      await started.promise;
      hold = undefined;
      await call('setActive', { active: false });
      assert.equal(await verify(), false);
      const previous = events.length;
      tails.clear();
      await call('setActive', { active: true });
      await waitForEvent((items) =>
        items.slice(previous).some((e) => e.method === 'synced'),
      );
      delayed.resolve({ ok: true, result: { nextOffset: '1', closed: false } });
      assert.equal(await oldCheck, false);
      assert.equal(await verify(), false);
      assert.deepEqual(live(), []);
      tails.set('w1:meta', '2');
      assert.equal(await verify(), false);
      tails.set('w1:meta', '00000000000000000001');
      assert.equal(await verify(), true);
      assert.equal(await verify('m1'), false);
      tails.set('w1:mf:m1', '1');
      assert.equal(await verify('m1'), true);
    } finally {
      await call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'a new server-clock calibration republishes the catalog even when nothing else changed',
  { timeout: 30_000 },
  async (t) => {
    let offset = 10 * 60_000;
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: offset,
      serverTime: () => Date.now() + offset,
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      const first = await runtime.catalog(
        (c) =>
          c.statusView?.sectionsLoaded &&
          c.statusView.nowMs - Date.now() > 9 * 60_000,
      );
      assert.ok(first.statusView.nowMs - Date.now() < 11 * 60_000);
      offset = 20 * 60_000;
      // A device clock adjustment invalidates the recent calibration on resume.
      const wallNow = Date.now.bind(Date);
      t.mock.method(Date, 'now', () => wallNow() + 5_000);
      await runtime.call('setActive', { active: true });
      const second = await runtime.catalog(
        (c) => c.statusView && c.statusView.nowMs - Date.now() > 19 * 60_000,
      );
      assert.deepEqual(second.statusView.team, first.statusView.team);
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'workspace stream emits agentRolesChanged only when agentRole rows change and keeps list synced',
  { timeout: 30_000 },
  async (t) => {
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      await runtime.catalog((c) => c.statusView?.sectionsLoaded);
      await runtime.waitForPoller('w1:wf:workspace');
      const roleEvents = () =>
        runtime.events.filter((e) => e.method === 'agentRolesChanged').length;
      const initialCount = roleEvents();
      assert.equal(initialCount, 1);
      // Pin-section-only updates must not emit agentRolesChanged.
      runtime.pushWorkspaceUpdate((flock) => {
        flock.set(['pinSection', 's2'], {
          id: 's2',
          name: 'Two',
          orderKey: '90',
        });
      });
      await runtime.catalog((c) =>
        c.pinSections?.some((section) => section.id === 's2'),
      );
      await runtime.waitForPoller('w1:wf:workspace');
      assert.equal(roleEvents(), initialCount);
      // An agentRole update on the workspace stream emits agentRolesChanged and feeds live agentRoles list.
      runtime.pushWorkspaceUpdate((flock) => {
        flock.set(['agentRole', 'r1'], {
          v: 1,
          id: 'r1',
          ownerUserId: 'u1',
          visibility: 'private',
          name: 'Live Role',
          description: 'Synced live',
          promptPrefix: 'Help.',
          machineId: 'm1',
          agentConfigId: 'a1',
          runConfig: {},
          revision: 1,
          createdAt: 1,
          updatedAt: 1,
        });
      });
      await runtime.waitForEvent(
        (all) =>
          all.filter((e) => e.method === 'agentRolesChanged').length ===
          initialCount + 1,
      );
      assert.equal(roleEvents(), initialCount + 1);
      const beforeBootstraps = runtime.bootstraps.filter(
        (stream) => stream === 'w1:wf:workspace',
      ).length;
      const listed = await runtime.call('agentRoles', {
        workspaceId: 'w1',
        userId: 'u1',
        action: 'list',
      });
      assert.equal(listed.kind, 'result');
      assert.deepEqual(
        listed.payload.roles.map((r) => r.name),
        ['Live Role'],
      );
      assert.equal(
        runtime.bootstraps.filter((stream) => stream === 'w1:wf:workspace')
          .length,
        beforeBootstraps,
        'Synced workspaceReplica serves agentRoles list without re-bootstrapping',
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

function withholdThrottledPublish(t) {
  const frozenNow = Date.now();
  t.mock.method(Date, 'now', () => frozenNow);
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  globalThis.setTimeout = (fn, ms, ...args) => {
    if (typeof ms === 'number' && ms >= 50) return { __held: true };
    return origSetTimeout(fn, ms, ...args);
  };
  globalThis.clearTimeout = (handle) => {
    if (handle && typeof handle === 'object' && handle.__held) return;
    return origClearTimeout(handle);
  };
  t.after(() => {
    globalThis.setTimeout = origSetTimeout;
    globalThis.clearTimeout = origClearTimeout;
  });
}

test(
  'statusViewCommand publishes immediately inside the steady-state throttle window for session and section commands',
  { timeout: 30_000 },
  async (t) => {
    const runtime = await runtimeFixture({ signal: t.signal, serverOffset: 0 });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      await runtime.catalog((c) => c.statusView?.sectionsLoaded);
      await runtime.waitForPoller('w1:mf:m1');
      withholdThrottledPublish(t);

      const sessionRes = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        scope: 'team',
        command: { type: 'settle', sessionId: 'other', includeOpened: false },
      });
      assert.deepEqual(sessionRes.payload, { writes: 1 });
      assert.equal(
        runtime.catalogs
          .at(-1)
          ?.statusView.team.settled.some((r) => r.id === 'other'),
        true,
      );

      const sectionRes = await runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        scope: 'team',
        command: { type: 'createSection', sectionId: 's2', name: 'Two' },
      });
      assert.deepEqual(sectionRes.payload, { writes: 1 });
      assert.equal(
        runtime.catalogs.at(-1)?.pinSections.some((s) => s.id === 's2'),
        true,
      );
    } finally {
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'archiveSession publishes archived catalog immediately before machine Flock append resolves inside throttle window',
  { timeout: 30_000 },
  async (t) => {
    const machineStarted = Promise.withResolvers();
    const machineGate = Promise.withResolvers();
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      beforeAppend: async (stream) => {
        if (stream === 'w1:mf:m1') {
          machineStarted.resolve();
          await machineGate.promise;
        }
      },
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      await runtime.catalog((c) => c.statusView?.sectionsLoaded);
      await runtime.waitForPoller('w1:mf:m1');
      withholdThrottledPublish(t);

      const archiveCall = runtime.call('archiveSession', {
        workspaceId: 'w1',
        sessionId: 'recent',
        archived: true,
      });
      await machineStarted.promise;
      assert.equal(
        runtime.catalogs.at(-1)?.sessions.find((s) => s.id === 'recent')
          ?.archived,
        true,
      );
      machineGate.resolve();
      const reply = await archiveCall;
      assert.equal(reply.kind, 'result');
      assert.equal(
        runtime.appends.some((a) => a.stream === 'w1:mf:m1'),
        true,
      );
    } finally {
      machineGate.resolve();
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);

test(
  'statusViewCommand serializes concurrent commands so rapid pin then settle ends unpinned and settled',
  { timeout: 30_000 },
  async (t) => {
    const firstWriteStarted = Promise.withResolvers();
    const firstWriteGate = Promise.withResolvers();
    let metaAppendCount = 0;
    const runtime = await runtimeFixture({
      signal: t.signal,
      serverOffset: 0,
      beforeAppend: async (stream) => {
        if (stream === 'w1:meta' && ++metaAppendCount === 1) {
          firstWriteStarted.resolve();
          await firstWriteGate.promise;
        }
      },
    });
    try {
      await runtime.call('hello', { protocol: 1, gen: 1 });
      await runtime.call('start', {
        workspaceId: 'w1',
        userId: 'u1',
        active: true,
      });
      await runtime.catalog((c) => c.statusView?.sectionsLoaded);
      await runtime.waitForPoller('w1:mf:m1');

      const pinCall = runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        scope: 'team',
        command: { type: 'setPinned', sessionId: 'other', pinned: true },
      });
      await firstWriteStarted.promise;

      const settleCall = runtime.call('statusViewCommand', {
        workspaceId: 'w1',
        scope: 'team',
        command: { type: 'settle', sessionId: 'other', includeOpened: false },
      });

      firstWriteGate.resolve();
      const [pinReply, settleReply] = await Promise.all([pinCall, settleCall]);
      assert.deepEqual(pinReply.payload, { writes: 1 });
      assert.deepEqual(settleReply.payload, { writes: 1 });

      const finalCatalog = await runtime.catalog((c) =>
        c.statusView?.team.settled.some((r) => r.id === 'other'),
      );
      const other = finalCatalog.sessions.find((s) => s.id === 'other');
      assert.equal(other?.pinned, false);
      assert.equal(
        finalCatalog.statusView.team.pinned.some((g) =>
          g.rows.some((r) => r.id === 'other'),
        ),
        false,
      );
    } finally {
      firstWriteGate.resolve();
      await runtime.call('setActive', { active: false });
      runtime.dispose();
    }
  },
);
