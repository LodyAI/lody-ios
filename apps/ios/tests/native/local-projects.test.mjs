import assert from 'node:assert/strict';
import { test } from 'node:test';
import { build } from 'esbuild';

const runtime = await build({
  stdin: {
    contents: `
      export * from './local-projects.ts';
      export { registerProjects } from './handlers/projects.ts';
      export { createChannel } from './channel.ts';
    `,
    resolveDir: new URL(
      '../../../../packages/cloud-runtime/src/runtime/',
      import.meta.url,
    ).pathname,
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
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export class StreamsClient { constructor(args) { return new globalThis.__projectClient(args); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
}).then(
  (result) =>
    import(
      `data:text/javascript;base64,${Buffer.from(result.outputFiles[0].text).toString('base64')}`
    ),
);

const grant = async () => ({
  token: 'synthetic',
  gatewayBaseUrl: 'https://example.invalid',
});
const signal = () => AbortSignal.timeout(1000);

test('directory RPC targets the chosen machine, correlates responses and propagates structured ContractError', async () => {
  let envelope;
  let replyMode = 'ok';
  globalThis.__projectClient = class {
    async create() {
      return { ok: true };
    }
    async append({ part }) {
      envelope = JSON.parse(part.body);
      return { ok: true };
    }
    async readOnce() {
      const reply =
        replyMode === 'rpcError'
          ? { id: envelope.id, error: { message: 'denied' } }
          : replyMode === 'controlError'
            ? {
                id: envelope.id,
                result: {
                  ok: false,
                  type: 'local-project/create-directory',
                  error: 'already_exists',
                  message: 'Folder exists',
                },
              }
            : {
                id: envelope.id,
                result: {
                  ok: true,
                  type: 'local-project/browse-dir',
                  result: {
                    path: '/home',
                    parentPath: '/',
                    entries: [
                      {
                        name: 'app',
                        absolutePath: '/home/app',
                        hints: { git: true },
                        registeredProjectId: 'local-1',
                      },
                    ],
                    truncated: false,
                  },
                },
              };
      return {
        ok: true,
        result: {
          nextOffset: '1',
          payload: {
            body: new TextEncoder().encode(
              JSON.stringify([{ id: 'other', result: { ok: true } }, reply]),
            ),
          },
        },
      };
    }
  };
  const request = { type: 'local-project/browse-dir' };
  const result = await runtime.projectControl(
    'w',
    'm',
    request,
    grant,
    signal(),
  );
  const dir = runtime.directoryResult(result);
  assert.equal(dir.path, '/home');
  assert.equal(dir.entries[0].isGit, true);
  assert.equal(dir.entries[0].registeredProjectId, 'local-1');
  assert.equal(envelope.params.request.machineId, 'm');
  assert.equal(envelope.params.request.workspaceId, 'w');
  assert.equal(envelope.method, 'local-project/control');

  replyMode = 'rpcError';
  await assert.rejects(
    runtime.projectControl('w', 'm', request, grant, signal()),
    (error) =>
      error.code === 'project_request_failed' && error.detail === 'denied',
  );

  replyMode = 'controlError';
  await assert.rejects(
    runtime.projectControl(
      'w',
      'm-create-err',
      { type: 'local-project/create-directory', parentPath: '/a', name: 'b' },
      grant,
      signal(),
    ),
    (error) =>
      error.code === 'already_exists' && error.detail === 'Folder exists',
  );

  await assert.rejects(
    runtime.projectControl('w', 'm', request, grant, AbortSignal.abort()),
  );
});

test('registration preserves existing names, never replays uncertain appends, and heals when visible', async () => {
  let appends = 0;
  globalThis.__projectClient = class {
    async append() {
      appends++;
      throw new Error('lost ACK');
    }
  };
  const prepared = {
    localProjectId: 'local-project-test',
    name: 'Folder',
    rootPath: '/folder',
  };
  const existing = {
    get: (key) =>
      key[0] === 'localProject'
        ? { name: 'Custom name', rootPath: '/folder' }
        : undefined,
  };
  const already = await runtime.registerProject(
    'w',
    'm',
    prepared,
    existing,
    grant,
    signal(),
  );
  assert.equal(already.name, 'Custom name');
  assert.equal(already.alreadyRegistered, true);
  assert.equal(appends, 0);

  const empty = { get: () => undefined };
  await assert.rejects(
    runtime.registerProject('w', 'm', prepared, empty, grant, signal()),
    (error) => error.code === 'project_write_unknown',
  );
  await assert.rejects(
    runtime.registerProject('w', 'm', prepared, empty, grant, signal()),
    (error) => error.code === 'project_write_unknown',
  );
  assert.equal(appends, 1);

  // Once the synced replica observes the visible row, uncertain state heals.
  const healed = await runtime.registerProject(
    'w',
    'm',
    prepared,
    existing,
    grant,
    signal(),
  );
  assert.equal(healed.alreadyRegistered, true);

  await assert.rejects(
    runtime.registerProject(
      'w',
      'm',
      { ...prepared, alreadyRegistered: true },
      empty,
      grant,
      signal(),
    ),
    (error) => error.code === 'project_sync_pending',
  );
});

test('registration imports acknowledged framed updates and promotes hidden project-group folders', async () => {
  let bytes;
  let appends = 0;
  globalThis.__projectClient = class {
    async append({ part }) {
      appends++;
      bytes = part.body;
      return { ok: true };
    }
  };
  let imported;
  const replica = {
    get: () => undefined,
    importJson: (value) => {
      imported = value;
    },
  };
  const result = await runtime.registerProject(
    'w',
    'm',
    { localProjectId: 'success', name: 'Folder', rootPath: '/folder' },
    replica,
    grant,
    signal(),
  );
  assert.equal(result.id, 'm:local:success');
  assert.equal(result.alreadyRegistered, undefined);
  assert.equal(new DataView(bytes.buffer).getUint32(0), bytes.length - 4);
  assert.deepEqual(
    imported,
    JSON.parse(new TextDecoder().decode(bytes.subarray(4))),
  );

  // Promoting a hidden project-group local folder writes standaloneVisible = true.
  let promotedImported;
  const hiddenReplica = {
    get: (key) =>
      key[0] === 'localProject'
        ? {
            id: 'hidden-1',
            name: 'Hidden',
            rootPath: '/hidden',
            standaloneVisible: false,
          }
        : undefined,
    importJson: (value) => {
      promotedImported = value;
    },
  };
  const promoted = await runtime.registerProject(
    'w',
    'm',
    { localProjectId: 'hidden-1', name: 'Hidden', rootPath: '/hidden' },
    hiddenReplica,
    grant,
    signal(),
  );
  assert.equal(appends, 2);
  assert.equal(promoted.alreadyRegistered, undefined);
  assert.ok(promotedImported);
});

test('localProjects handler scopes readiness, enforces ownership/E2EE policy, and propagates wire errors', async () => {
  const replies = new Map();
  const channel = runtime.createChannel((text) => {
    const reply = JSON.parse(text);
    replies.get(reply.id)?.(reply);
    replies.delete(reply.id);
  });
  const state = {
    workspace: 'ws-1',
    userId: 'user-1',
    workspaceReadOnly: false,
    nativeRepoStorage: false,
    workspaceMode: 'plaintext',
    metaReplica: { flock: { get: () => undefined } },
    presence: { state: 'live', onlineMachineIds: ['m-mine', 'm-svc'] },
    knownProjects: [],
    machineReplicas: new Map([
      ['m-mine', { get: () => undefined, scan: () => [] }],
      ['m-svc', { get: () => undefined, scan: () => [] }],
      ['m-other', { get: () => undefined, scan: () => [] }],
    ]),
    catalogs: new Map([
      [
        'meta',
        {
          projects: [],
          sessions: [],
          machineIds: ['m-mine', 'm-svc', 'm-other', 'm-broken'],
          machineNames: {
            'm-mine': 'My Mac',
            'm-svc': 'Shared Server',
            'm-other': 'Teammate Mac',
            'm-broken': 'Offline Box',
          },
          machineOs: { 'm-mine': 'darwin', 'm-svc': 'linux' },
          machineOwners: {
            'm-mine': 'user-1',
            'm-svc': 'svc_ws_ws-1',
            'm-other': 'user-2',
          },
          machineCapabilities: {
            'm-mine': { localProjectCreateDirectory: 1 },
          },
        },
      ],
    ]),
    // Sibling machine m-broken is unhealthy; operations on m-mine must still work.
    unhealthy: new Set(['m-broken']),
    workspaceReplica: undefined,
    pinSections: { sections: [], loaded: false },
  };
  const ctx = {
    channel,
    state,
    getGrant: grant,
    broker: async () => ({}),
    publish: () => {},
    publishSubscriptions: () => {},
    emitSession: () => {},
    markDispatch: async () => {},
    statusSources: () => undefined,
    discardReplica: () => {},
    observeMeta: () => () => {},
    refreshWorkspace: () => {},
    watch: () => {},
    startPresence: () => {},
    stopPresence: () => {},
  };
  runtime.registerProjects(ctx);

  const call = async (id, payload) => {
    const { promise, resolve } = Promise.withResolvers();
    replies.set(id, resolve);
    channel.receive(
      JSON.stringify({
        v: 1,
        gen: 0,
        kind: 'request',
        id,
        method: 'localProjects',
        payload: {
          workspaceId: 'ws-1',
          browserId: 'b-1',
          userId: 'user-1',
          ...payload,
        },
      }),
    );
    return promise;
  };

  // Plaintext: owner + service machine are addable; teammate machine is read-only.
  const listed = await call('1', { action: 'machines' });
  assert.equal(listed.kind, 'result');
  const byId = Object.fromEntries(
    listed.payload.machines.map((m) => [m.id, m]),
  );
  assert.equal(byId['m-mine'].canAdd, true);
  assert.equal(byId['m-mine'].supportsCreateDirectory, true);
  assert.equal(byId['m-svc'].canAdd, true);
  assert.equal(byId['m-other'].canAdd, false);

  // Unhealthy sibling does not block browsing healthy m-mine, but m-broken is rejected.
  const brokenBrowse = await call('2', {
    action: 'browse',
    machineId: 'm-broken',
  });
  assert.equal(brokenBrowse.kind, 'error');
  assert.equal(brokenBrowse.error.code, 'machine_unavailable');

  // E2EE disables service-owned machine writes (svc_ws_* is plaintext-only).
  state.workspaceMode = 'e2ee';
  const e2eeSvcCreate = await call('3', {
    action: 'createDirectory',
    machineId: 'm-svc',
    path: '/srv',
    name: 'repo',
  });
  assert.equal(e2eeSvcCreate.kind, 'error');
  assert.equal(e2eeSvcCreate.error.code, 'access_denied');

  // Read-only workspace blocks writes even on user's own machine.
  state.workspaceMode = 'plaintext';
  state.workspaceReadOnly = true;
  const roCreate = await call('4', {
    action: 'createDirectory',
    machineId: 'm-mine',
    path: '/Users/dev',
    name: 'repo',
  });
  assert.equal(roCreate.kind, 'error');
  assert.equal(roCreate.error.code, 'workspace_read_only');

  state.workspaceReadOnly = false;
  let lastEnvelope;
  const home = {
    platform: 'darwin',
    pathSeparator: '/',
    homeDir: '/Users/dev',
  };
  let result = { ok: true, type: 'local-project/list-roots', result: home };
  globalThis.__projectClient = class {
    async create() {
      return { ok: true };
    }
    async append({ part }) {
      lastEnvelope = JSON.parse(part.body);
      return { ok: true };
    }
    async readOnce() {
      return {
        ok: true,
        result: {
          nextOffset: '1',
          payload: {
            body: new TextEncoder().encode(
              JSON.stringify([{ id: lastEnvelope.id, result }]),
            ),
          },
        },
      };
    }
  };
  // The daemon strictly validates the inner request and drops it on extra keys.
  const roots = await call('roots', { action: 'roots', machineId: 'm-mine' });
  assert.equal(roots.kind, 'result');
  assert.deepEqual(roots.payload, { outcome: 'roots', ...home });
  assert.equal(lastEnvelope.workspaceId, 'ws-1');
  assert.deepEqual(lastEnvelope.params.request, {
    type: 'local-project/list-roots',
    machineId: 'm-mine',
  });

  // Structured control errors surface with their exact code over the channel.
  result = {
    ok: false,
    type: 'local-project/create-directory',
    error: 'already_exists',
    message: 'Folder exists',
  };
  const existsErr = await call('5', {
    action: 'createDirectory',
    machineId: 'm-mine',
    path: '/Users/dev',
    name: 'existing',
  });
  assert.equal(lastEnvelope.params.request.workspaceId, 'ws-1');
  assert.equal(existsErr.kind, 'error');
  assert.equal(existsErr.error.code, 'already_exists');
  assert.equal(existsErr.error.detail, 'Folder exists');

  // Schema rejects missing machineId/name/path cleanly as invalid_params.
  const invalid = await call('6', {
    action: 'createDirectory',
    machineId: 'm-mine',
    path: '/Users/dev',
  });
  assert.equal(invalid.kind, 'error');
  assert.equal(invalid.error.code, 'invalid_params');

  // Scope-change hook aborts active browser controllers without throwing.
  ctx.cancelLocalProjectBrowsers();
});
