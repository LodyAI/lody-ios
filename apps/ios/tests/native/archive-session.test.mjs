import assert from 'node:assert/strict';
import { test } from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';

const root = new URL('../../../../', import.meta.url).pathname;
const bundle = await build({
  absWorkingDir: root,
  stdin: {
    contents: `
      export * from './packages/cloud-runtime/src/runtime/archive-session.ts';
      export { projectRows } from './packages/cloud-runtime/src/protocol/catalog.ts';
      export { registerSessions } from './packages/cloud-runtime/src/runtime/handlers/sessions.ts';
    `,
    resolveDir: root,
    loader: 'ts',
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'streams',
      setup(b) {
        b.onResolve({ filter: /^loro-crdt$/ }, () =>
          b.resolve('loro-crdt/base64', {
            resolveDir: root,
            kind: 'import-statement',
          }),
        );
        b.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
          b.resolve('@loro-dev/flock-wasm/base64', {
            resolveDir: root,
            kind: 'import-statement',
          }),
        );
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export class StreamsClient { constructor(args) { return new globalThis.__archiveClient(args); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const {
  archiveSession,
  setTabClosed,
  deleteSession,
  pinSession,
  markSessionRead,
  renameSession,
  setSessionOwner,
  setCollaborationStopped,
  unlinkPullRequest,
  projectRows,
  registerSessions,
} = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const unframe = (body) =>
  JSON.parse(new TextDecoder().decode(body.subarray(4)));

test('delete commits root and contained tabs only after acknowledgement, preserving independently opened sessions', async () => {
  const flock = new Flock('delete-source'),
    remote = new Flock('delete-remote');
  for (const [id, fields] of Object.entries({
    root: {},
    tab: { parentSessionId: 'root' },
    independent: { openedBySessionId: 'root' },
  })) {
    flock.set(['e', `session-${id}`], true);
    flock.set(['m', `session-${id}`], {
      id,
      status: { type: 'completed' },
      ...fields,
    });
  }
  flock.commit();
  remote.importFile(flock.exportFile());
  let fail = true;
  const meta = {
    flock,
    client: {
      async append({ part }) {
        assert.equal(flock.get(['e', 'session-root']), true);
        if (fail) throw new Error('offline');
        remote.importJson(unframe(part.body));
        return { ok: true };
      },
    },
  };
  const args = { sessionId: 'root', sessionIds: ['root', 'tab'] };
  await assert.rejects(deleteSession(args, meta), /offline/);
  assert.equal(flock.get(['e', 'session-root']), true);
  await assert.rejects(
    deleteSession({ ...args, sessionIds: ['root'] }, meta),
    /targets_changed/,
  );
  flock.set(['m', 'session-tab', 'status'], { type: 'running' });
  await assert.rejects(deleteSession(args, meta), /session_busy/);
  flock.set(['m', 'session-tab', 'status'], { type: 'completed' });
  fail = false;
  assert.deepEqual(await deleteSession(args, meta), ['root', 'tab']);
  for (const replica of [flock, remote]) {
    assert.equal(replica.get(['e', 'session-root']), false);
    assert.equal(replica.get(['e', 'session-tab']), false);
    assert.equal(replica.get(['e', 'session-independent']), true);
  }
});

test('archive writes the machine command after the session meta; restore clears it', async () => {
  const meta = new Flock('meta'),
    machine = new Flock('machine'),
    remoteMeta = new Flock('remote-meta'),
    remoteMachine = new Flock('remote-machine');
  meta.set(['m', 'session-s1'], {
    id: 's1',
    machineId: 'm1',
    status: { type: 'running' },
    isArchived: false,
  });
  remoteMeta.importFile(meta.exportFile());
  const urls = [];
  globalThis.__archiveClient = class {
    constructor({ url }) {
      this.url = decodeURIComponent(url);
    }
    async append({ part }) {
      urls.push(this.url);
      remoteMachine.importJson(unframe(part.body));
      return { ok: true, result: {} };
    }
  };
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        urls.push('meta');
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });
  const machines = new Map([['m1', machine]]);
  await assert.rejects(
    archiveSession(
      { workspaceId: 'w1', sessionId: 'missing', archived: true },
      replica,
      machines,
      grant,
    ),
    /session_not_found/,
  );
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's1', archived: true },
    replica,
    machines,
    grant,
  );
  assert.deepEqual(urls, ['meta', 'https://x/ds/lody/w1:mf:m1']);
  assert.equal(remoteMeta.get(['m', 'session-s1', 'isArchived']), true);
  assert.deepEqual(remoteMeta.get(['m', 'session-s1', 'status']), {
    type: 'idle',
  });
  assert.equal(remoteMeta.get(['m', 'session-s1']).id, 's1');
  assert.equal(remoteMachine.get(['cmd', 'archiveSession', 's1']).v, 1);
  assert.equal(machine.get(['cmd', 'archiveSession', 's1']).v, 1);
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's1', archived: false },
    replica,
    machines,
    grant,
  );
  assert.equal(meta.get(['m', 'session-s1', 'isArchived']), false);
  assert.equal(machine.get(['cmd', 'archiveSession', 's1']), undefined);
  assert.equal(remoteMachine.get(['cmd', 'archiveSession', 's1']), undefined);
  await pinSession({ sessionId: 's1', pinned: true }, replica);
  assert.equal(remoteMeta.get(['m', 'session-s1', 'isPinned']), true);
  await assert.rejects(
    pinSession({ sessionId: 'missing', pinned: true }, replica),
    /session_not_found/,
  );
});

test('mark read writes lastReadAt onto the session meta', async () => {
  const meta = new Flock('meta'),
    remoteMeta = new Flock('remote-meta');
  meta.set(['m', 'session-s1'], {
    id: 's1',
    machineId: 'm1',
    lastMessageAt: 100,
  });
  remoteMeta.importFile(meta.exportFile());
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  assert.deepEqual(
    await markSessionRead({ sessionId: 's1', lastReadAt: 250 }, replica),
    { lastReadAt: 250 },
  );
  assert.equal(remoteMeta.get(['m', 'session-s1', 'lastReadAt']), 250);
  assert.equal(meta.get(['m', 'session-s1', 'lastReadAt']), 250);
  assert.equal(
    await markSessionRead({ sessionId: 's1', lastReadAt: 200 }, replica),
    null,
  );
  assert.equal(meta.get(['m', 'session-s1', 'lastReadAt']), 250);
  assert.deepEqual(
    await markSessionRead(
      { sessionId: 's1', seenFailedUserMsgId: 'turn-2' },
      replica,
    ),
    { lastSeenFailedUserMsgId: 'turn-2' },
  );
  assert.equal(
    remoteMeta.get(['m', 'session-s1', 'lastSeenFailedUserMsgId']),
    'turn-2',
  );
  assert.equal(
    await markSessionRead(
      { sessionId: 's1', seenFailedUserMsgId: 'turn-2' },
      replica,
    ),
    null,
  );
  assert.deepEqual(
    await markSessionRead(
      { sessionId: 's1', lastReadAt: 300, seenFailedUserMsgId: 'turn-3' },
      replica,
    ),
    { lastReadAt: 300, lastSeenFailedUserMsgId: 'turn-3' },
  );
  assert.equal(remoteMeta.get(['m', 'session-s1', 'lastReadAt']), 300);
  assert.equal(
    remoteMeta.get(['m', 'session-s1', 'lastSeenFailedUserMsgId']),
    'turn-3',
  );
  await assert.rejects(
    markSessionRead({ sessionId: 'missing', lastReadAt: 1 }, replica),
    /session_not_found/,
  );
  await assert.rejects(
    markSessionRead({ sessionId: 's1', lastReadAt: Number.NaN }, replica),
    /invalid_session/,
  );
});

test('archive lands on the session even when the machine flock is unavailable', async () => {
  const meta = new Flock('meta'),
    remoteMeta = new Flock('remote-meta');
  meta.set(['m', 'session-s2'], {
    id: 's2',
    machineId: 'gone',
    isArchived: false,
  });
  globalThis.__archiveClient = class {
    async append() {
      throw new Error('offline');
    }
  };
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's2', archived: true },
    replica,
    new Map(),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-s2', 'isArchived']), true);
  const machine = new Flock('machine');
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's2', archived: false },
    replica,
    new Map([['gone', machine]]),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-s2', 'isArchived']), false);
  assert.equal(machine.get(['cmd', 'archiveSession', 's2']), undefined);
});

test('archive and pin accept field-level session metadata', async () => {
  const meta = new Flock('meta'),
    machine = new Flock('machine'),
    remoteMeta = new Flock('remote-meta'),
    remoteMachine = new Flock('remote-machine');
  meta.put(['e', 'session-s3'], true);
  meta.put(['m', 'session-s3', 'id'], 's3');
  meta.put(['m', 'session-s3', 'machineId'], 'm1');
  meta.put(['m', 'session-s3', 'isArchived'], false);
  meta.put(['m', 'session-s3', 'status'], { type: 'running' });
  meta.commit();
  remoteMeta.importFile(meta.exportFile());
  globalThis.__archiveClient = class {
    constructor({ url }) {
      this.url = decodeURIComponent(url);
    }
    async append({ part }) {
      remoteMachine.importJson(unframe(part.body));
      return { ok: true, result: {} };
    }
  };
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });
  await pinSession({ sessionId: 's3', pinned: true }, replica);
  assert.equal(remoteMeta.get(['m', 'session-s3', 'isPinned']), true);
  assert.equal(remoteMeta.get(['m', 'session-s3']), undefined);
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's3', archived: true },
    replica,
    new Map([['m1', machine]]),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-s3', 'isArchived']), true);
  assert.deepEqual(remoteMeta.get(['m', 'session-s3', 'status']), {
    type: 'idle',
  });
  assert.equal(remoteMeta.get(['m', 'session-s3']), undefined);
  assert.equal(remoteMachine.get(['cmd', 'archiveSession', 's3']).v, 1);
  assert.equal(machine.get(['cmd', 'archiveSession', 's3']).v, 1);
});

test('archive cascades to child sessions and only queues the root machine command', async () => {
  const meta = new Flock('meta'),
    machine = new Flock('machine'),
    remoteMeta = new Flock('remote-meta'),
    remoteMachine = new Flock('remote-machine');
  for (const [room, fields] of [
    ['session-root', { id: 'root', machineId: 'm1' }],
    [
      'session-child',
      { id: 'child', machineId: 'm1', parentSessionId: 'root' },
    ],
  ]) {
    meta.put(['e', room], true);
    for (const [key, value] of Object.entries(fields))
      meta.put(['m', room, key], value);
  }
  meta.commit();
  remoteMeta.importFile(meta.exportFile());
  globalThis.__archiveClient = class {
    async append({ part }) {
      remoteMachine.importJson(unframe(part.body));
      return { ok: true, result: {} };
    }
  };
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });
  await archiveSession(
    { workspaceId: 'w1', sessionId: 'root', archived: true },
    replica,
    new Map([['m1', machine]]),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-root', 'isArchived']), true);
  assert.equal(remoteMeta.get(['m', 'session-child', 'isArchived']), true);
  assert.equal(machine.get(['cmd', 'archiveSession', 'root']).v, 1);
  assert.equal(machine.get(['cmd', 'archiveSession', 'child']), undefined);
  await archiveSession(
    { workspaceId: 'w1', sessionId: 'root', archived: false },
    replica,
    new Map([['m1', machine]]),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-root', 'isArchived']), false);
  assert.equal(remoteMeta.get(['m', 'session-child', 'isArchived']), false);
  assert.equal(machine.get(['cmd', 'archiveSession', 'root']), undefined);
});

test('archive stores the flag on the session, never a machine meta queue', async () => {
  const meta = new Flock('meta'),
    remoteMeta = new Flock('remote-meta');
  meta.put(['e', 'session-s4'], true);
  meta.put(['e', 'machine-m1'], true);
  meta.put(['m', 'session-s4', 'id'], 's4');
  meta.put(['m', 'session-s4', 'machineId'], 'm1');
  meta.commit();
  remoteMeta.importFile(meta.exportFile());
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's4', archived: true },
    replica,
    new Map(),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-s4', 'isArchived']), true);
  assert.equal(
    remoteMeta.get(['m', 'machine-m1', 'needToArchiveSessions']),
    undefined,
  );
  await archiveSession(
    { workspaceId: 'w1', sessionId: 's4', archived: false },
    replica,
    new Map(),
    grant,
  );
  assert.equal(remoteMeta.get(['m', 'session-s4', 'isArchived']), false);
  assert.equal(
    remoteMeta.get(['m', 'machine-m1', 'needToArchiveSessions']),
    undefined,
  );
});

test('rename writes a user-directed title onto the session meta', async () => {
  const meta = new Flock('meta'),
    remoteMeta = new Flock('remote-meta');
  meta.set(['m', 'session-s1'], {
    id: 's1',
    machineId: 'm1',
    title: 'Old',
    titleSource: 'draft',
  });
  remoteMeta.importFile(meta.exportFile());
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  await renameSession({ sessionId: 's1', title: '  New title  ' }, replica);
  assert.equal(remoteMeta.get(['m', 'session-s1', 'title']), 'New title');
  assert.equal(remoteMeta.get(['m', 'session-s1', 'titleSource']), 'user');
  assert.equal(meta.get(['m', 'session-s1']).id, 's1');
  await assert.rejects(
    renameSession({ sessionId: 'missing', title: 'X' }, replica),
    /session_not_found/,
  );
  await assert.rejects(
    renameSession({ sessionId: 's1', title: '   ' }, replica),
    /invalid_session/,
  );
  await assert.rejects(
    renameSession({ sessionId: 's1', title: 'x'.repeat(201) }, replica),
    /invalid_session/,
  );
});

test('changing the owner rewrites only SessionMeta.userId, never sharing', async () => {
  const meta = new Flock('owner'),
    remoteMeta = new Flock('owner-remote');
  meta.set(['m', 'session-s1'], {
    id: 's1',
    userId: 'alice',
    visibility: 'private',
  });
  meta.commit();
  remoteMeta.importFile(meta.exportFile());
  let fail = true;
  const replica = {
    flock: meta,
    client: {
      async append({ part }) {
        if (fail) throw new Error('offline');
        remoteMeta.importJson(unframe(part.body));
        return { ok: true, result: {} };
      },
    },
  };
  await assert.rejects(
    setSessionOwner({ sessionId: 's1', userId: 'bob' }, replica),
    /offline/,
  );
  fail = false;
  await setSessionOwner({ sessionId: 's1', userId: ' carol ' }, replica);
  assert.equal(remoteMeta.get(['m', 'session-s1', 'userId']), 'carol');
  assert.equal(remoteMeta.get(['m', 'session-s1']).visibility, 'private');
  await assert.rejects(
    setSessionOwner({ sessionId: 'missing', userId: 'bob' }, replica),
    /session_not_found/,
  );
  await assert.rejects(
    setSessionOwner({ sessionId: 's1', userId: '  ' }, replica),
    /invalid_session/,
  );
});

test('closing and reopening a Tab changes only that shared flag after acknowledgement', async () => {
  assert.equal(typeof setTabClosed, 'function');
  const flock = new Flock('tabs'),
    remote = new Flock('tabs-remote');
  for (const id of ['root', 'child']) {
    flock.set(['e', `session-${id}`], true);
    flock.set(['m', `session-${id}`], {
      id,
      isArchived: false,
      status: { type: 'running' },
      ...(id === 'child' ? { parentSessionId: 'root' } : {}),
    });
  }
  flock.commit();
  remote.importFile(flock.exportFile());
  let fail = true;
  const meta = {
    flock,
    client: {
      async append({ part }) {
        if (fail) throw Error('offline');
        remote.importJson(unframe(part.body));
        return { ok: true };
      },
    },
  };
  await assert.rejects(
    setTabClosed({ sessionId: 'root', closed: true }, meta),
    /offline/,
  );
  assert.equal(flock.get(['m', 'session-root', 'isTabClosed']), undefined);
  fail = false;
  await setTabClosed({ sessionId: 'root', closed: true }, meta);
  assert.equal(remote.get(['m', 'session-root', 'isTabClosed']), true);
  assert.equal(flock.get(['m', 'session-child', 'isTabClosed']), undefined);
  assert.equal(flock.get(['e', 'session-root']), true);
  assert.equal(flock.get(['m', 'session-root']).isArchived, false);
  assert.deepEqual(flock.get(['m', 'session-root']).status, {
    type: 'running',
  });
  await setTabClosed({ sessionId: 'root', closed: false }, meta);
  assert.equal(remote.get(['m', 'session-root', 'isTabClosed']), false);
  await assert.rejects(
    setTabClosed({ sessionId: 'missing', closed: true }, meta),
    /session_not_found/,
  );
});

test("unlinking a PR writes only the user's case-folded link record after acknowledgement", async () => {
  const flock = new Flock('pr-links'),
    remote = new Flock('pr-links-remote');
  const url = 'https://github.com/Acme/Web/pull/7';
  const field = 'prLink:https://github.com/acme/web/pull/7';
  flock.set(['e', 'session-s1'], true);
  flock.set(['m', 'session-s1'], {
    id: 's1',
    pullRequests: [{ url, status: 'open' }],
  });
  // A skewed clock elsewhere wrote a newer link; the unlink must still win.
  flock.set(['m', 'session-s1', field], { k: 'l', o: 'a', t: 2000 });
  flock.commit();
  remote.importFile(flock.exportFile());
  let fail = true;
  const meta = {
    flock,
    client: {
      async append({ part }) {
        if (fail) throw new Error('offline');
        remote.importJson(unframe(part.body));
        return { ok: true };
      },
    },
  };
  const args = { sessionId: 's1', url: `${url}/files` };
  await assert.rejects(
    unlinkPullRequest(args, meta, () => 1000),
    /offline/,
  );
  assert.deepEqual(flock.get(['m', 'session-s1', field]), {
    k: 'l',
    o: 'a',
    t: 2000,
  });
  fail = false;
  await unlinkPullRequest(args, meta, () => 1000);
  for (const replica of [flock, remote])
    assert.deepEqual(replica.get(['m', 'session-s1', field]), {
      k: 'u',
      o: 'u',
      t: 2001,
    });
  assert.deepEqual(remote.get(['m', 'session-s1']).pullRequests, [
    { url, status: 'open' },
  ]);
  // GitLab MRs are supported and unlinkable with canonicalized lowercase URL keys.
  const glUrl = 'https://gitlab.com/Org/App/-/merge_requests/1';
  const glField = 'prLink:https://gitlab.com/org/app/-/merge_requests/1';
  await unlinkPullRequest(
    { sessionId: 's1', url: `${glUrl}/diffs` },
    meta,
    () => 1000,
  );
  assert.deepEqual(remote.get(['m', 'session-s1', glField]), {
    k: 'u',
    o: 'u',
    t: 1000,
  });
  await assert.rejects(
    unlinkPullRequest(
      { sessionId: 's1', url: 'https://bitbucket.org/a/b/pull-requests/1' },
      meta,
    ),
    /pull_request_unlink_unavailable/,
  );
  await assert.rejects(
    unlinkPullRequest({ sessionId: 'missing', url }, meta),
    /session_not_found/,
  );
});

test('setCollaborationStopped atomically updates a session tree and fails closed on missing machine or capability', async () => {
  const flock = new Flock('collab'),
    remote = new Flock('collab-remote');
  flock.set(['m', 'machine-m1'], {
    id: 'm1',
    protocolCapabilities: { sessionCollaborationControl: 1 },
  });
  flock.set(['m', 'machine-m2'], { id: 'm2', protocolCapabilities: {} });
  for (const [id, fields] of [
    ['root', { id: 'root', machineId: 'm1' }],
    ['child', { id: 'child', machineId: 'm1', parentSessionId: 'root' }],
    ['orphan-machine', { id: 'orphan-machine' }],
    ['old-machine', { id: 'old-machine', machineId: 'm2' }],
  ]) {
    flock.set(['e', `session-${id}`], true);
    flock.set(['m', `session-${id}`], fields);
  }
  flock.commit();
  remote.importFile(flock.exportFile());
  let appends = 0;
  const meta = {
    flock,
    client: {
      async append({ part }) {
        appends += 1;
        remote.importJson(unframe(part.body));
        return { ok: true };
      },
    },
  };

  await setCollaborationStopped({ sessionId: 'root', stopped: false }, meta);
  assert.equal(appends, 1);
  assert.equal(
    remote.get(['m', 'session-root', 'collaborationStopped']),
    false,
  );
  assert.equal(
    remote.get(['m', 'session-child', 'collaborationStopped']),
    false,
  );

  // Missing machineId or missing sessionCollaborationControl fails closed with zero appends.
  await assert.rejects(
    setCollaborationStopped(
      { sessionId: 'orphan-machine', stopped: false },
      meta,
    ),
    /collaboration_control_unsupported/,
  );
  await assert.rejects(
    setCollaborationStopped({ sessionId: 'old-machine', stopped: false }, meta),
    /collaboration_control_unsupported/,
  );
  assert.equal(appends, 1);
});

test('archiveSession invokes onMetaCommitted immediately after meta commit before machine Flock RTT and preserves traversal across archived nodes', async () => {
  const meta = new Flock('archive-immediate-meta');
  const machine = new Flock('archive-immediate-machine');
  for (const [id, fields] of [
    ['root', { id: 'root', machineId: 'm1', isArchived: false }],
    [
      'archivedMid',
      {
        id: 'archivedMid',
        machineId: 'm1',
        openedBySessionId: 'root',
        isArchived: true,
      },
    ],
    [
      'openGrandchild',
      {
        id: 'openGrandchild',
        machineId: 'm1',
        openedBySessionId: 'archivedMid',
        isArchived: false,
      },
    ],
    ['unrelated', { id: 'unrelated', machineId: 'm1', isArchived: false }],
  ]) {
    meta.set(['e', `session-${id}`], true);
    meta.set(['m', `session-${id}`], fields);
  }
  meta.commit();

  const machineStarted = Promise.withResolvers();
  const machineGate = Promise.withResolvers();
  let started = false;
  let committedIds = null;
  globalThis.__archiveClient = class {
    async append() {
      started = true;
      machineStarted.resolve();
      await machineGate.promise;
      return { ok: true, result: {} };
    }
  };
  const replica = {
    flock: meta,
    client: {
      async append() {
        return { ok: true, result: {} };
      },
    },
  };
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x' });

  const catalogSessions = projectRows(
    meta.scan({ includeRaw: false }),
    'meta',
  ).sessions;

  const pending = archiveSession(
    { workspaceId: 'w1', sessionId: 'root', archived: true },
    replica,
    new Map([['m1', machine]]),
    grant,
    {
      sessions: catalogSessions,
      onMetaCommitted: (ids) => {
        assert.equal(started, false);
        committedIds = [...ids];
      },
    },
  );
  await machineStarted.promise;
  assert.deepEqual(committedIds, ['root', 'archivedMid', 'openGrandchild']);
  assert.equal(meta.get(['m', 'session-root', 'isArchived']), true);
  assert.equal(meta.get(['m', 'session-archivedMid', 'isArchived']), true);
  assert.equal(meta.get(['m', 'session-openGrandchild', 'isArchived']), true);
  assert.equal(meta.get(['m', 'session-unrelated']).isArchived, false);
  assert.equal(meta.get(['m', 'session-unrelated', 'isArchived']), undefined);

  machineGate.resolve();
  const returned = await pending;
  assert.deepEqual(returned, ['root', 'archivedMid', 'openGrandchild']);
});

test('archiveSession scan-based traversal matches across archived intermediates and rechecks targets after beforeArchive', async () => {
  const meta = new Flock('archive-before-recheck');
  meta.set(['e', 'session-root'], true);
  meta.set(['m', 'session-root'], {
    id: 'root',
    machineId: 'm1',
    historyBackend: 'roost',
  });
  meta.set(['e', 'session-mid'], true);
  meta.set(['m', 'session-mid'], {
    id: 'mid',
    machineId: 'm1',
    openedBySessionId: 'root',
    isArchived: true,
  });
  meta.set(['e', 'session-leaf'], true);
  meta.set(['m', 'session-leaf'], {
    id: 'leaf',
    machineId: 'm1',
    openedBySessionId: 'mid',
    isArchived: false,
  });
  meta.commit();

  const replica = {
    flock: meta,
    client: {
      async append() {
        return { ok: true, result: {} };
      },
    },
  };
  await assert.rejects(
    archiveSession(
      { workspaceId: 'w1', sessionId: 'root', archived: true },
      replica,
      new Map(),
      async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      {
        beforeArchive: async (roostIds) => {
          assert.deepEqual(roostIds, ['root']);
          meta.set(['e', 'session-late'], true);
          meta.set(['m', 'session-late'], {
            id: 'late',
            machineId: 'm1',
            openedBySessionId: 'root',
          });
          meta.commit();
        },
      },
    ),
    /session_archive_targets_changed/,
  );
  assert.equal(meta.get(['m', 'session-leaf', 'isArchived']), undefined);
});

test('freshMetaSessions publishes consumed catalog updates even when archiveSession fails', async () => {
  const meta = new Flock('fresh-meta-publish');
  meta.set(['e', 'session-target'], true);
  meta.set(['m', 'session-target'], {
    id: 'target',
    machineId: 'm1',
    userId: 'u1',
  });
  meta.set(['e', 'session-other'], true);
  meta.set(['m', 'session-other'], {
    id: 'other',
    machineId: 'm1',
    userId: 'u1',
    lastReadAt: 100,
  });
  meta.commit();

  const initialCatalog = projectRows(meta.scan({ includeRaw: false }), 'meta');
  const handlers = new Map();
  let publishCount = 0;
  const state = {
    workspace: 'w1',
    userId: 'u1',
    workspaceReadOnly: false,
    nativeRepoStorage: false,
    metaReplica: {
      flock: meta,
      client: {
        async append() {
          throw new Error('offline');
        },
      },
    },
    presence: { byMachine: new Map(), online: new Set() },
    knownProjects: [],
    machineReplicas: new Map(),
    catalogs: new Map([['meta', initialCatalog]]),
    unhealthy: new Set(),
    workspaceReplica: undefined,
    pinSections: { sections: [], loaded: false },
  };
  registerSessions({
    channel: {
      handle(name, fn) {
        handlers.set(name, fn);
      },
      emit() {},
    },
    state,
    getGrant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
    broker: async () => ({}),
    publish() {
      publishCount += 1;
    },
    projectMetaRooms(flock) {
      // Simulate consuming pending dirty rooms on `other` into a new catalog.
      flock.set(['m', 'session-other', 'lastReadAt'], 250);
      state.catalogs.set(
        'meta',
        projectRows(flock.scan({ includeRaw: false }), 'meta'),
      );
    },
    publishSubscriptions() {},
    emitSession() {},
    markDispatch: async () => {},
    statusSources: () => undefined,
    discardReplica() {},
    observeMeta: () => () => {},
    refreshWorkspace() {},
    watch() {},
    startPresence() {},
    stopPresence() {},
  });

  await assert.rejects(
    handlers.get('archiveSession')({
      workspaceId: 'w1',
      sessionId: 'target',
      archived: true,
    }),
    /offline/,
  );
  assert.equal(publishCount, 1);
  assert.equal(
    state.catalogs.get('meta').sessions.find((s) => s.id === 'other')
      ?.lastReadAt,
    250,
  );
});

test('archive follows logical parents and Tabs in both catalog and scan traversal', async () => {
  for (const projected of [true, false]) {
    const flock = new Flock('archive');
    const opened = { openedBySessionId: 'old', openedByRootSessionId: 'old' };
    for (const [id, fields] of Object.entries({
      old: {},
      next: {},
      alone: opened,
      moved: { ...opened, parentConversationId: 'next' },
      tab: { parentSessionId: 'moved' },
      legacy: opened,
      blank: {
        parentSessionId: '  ',
        parentConversationId: '',
        openedByRootSessionId: ' old ',
      },
      padded: { parentSessionId: ' old ' },
      whitespace: { parentConversationId: '  ', openedByRootSessionId: 'old' },
      lost: { openedBySessionId: 'missing', openedByRootSessionId: 'old' },
      nested: { openedBySessionId: 'alone', openedByRootSessionId: 'old' },
    })) {
      flock.set(['e', 'session-' + id], true);
      flock.set(['m', 'session-' + id], { id, machineId: 'm1', ...fields });
    }
    flock.set(['m', 'session-alone', 'parentConversationId'], null);
    flock.commit();
    const archive = (sessionId) =>
      archiveSession(
        { workspaceId: 'w1', sessionId, archived: true },
        {
          flock,
          client: {
            async append() {
              return { ok: true };
            },
          },
        },
        new Map(),
        async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
        {
          sessions: projected
            ? projectRows(flock.scan(), 'meta').sessions
            : undefined,
        },
      );
    assert.deepEqual((await archive('old')).sort(), [
      'blank',
      'legacy',
      'lost',
      'old',
      'padded',
      'whitespace',
    ]);
    assert.equal(flock.get(['m', 'session-alone', 'isArchived']), undefined);
    assert.deepEqual((await archive('next')).sort(), ['moved', 'next', 'tab']);
  }
});
