import test from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';

const rpcCalls = [];
const appends = [];
const openedStreams = new Map();

const bundle = await build({
  entryPoints: ['packages/cloud-runtime/src/runtime/project-settings.ts'],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'mock-project-settings-deps',
      setup(b) {
        b.onResolve({ filter: /^\.\/local-projects\.ts$/ }, (args) =>
          args.importer.endsWith('/runtime/project-settings.ts')
            ? { path: 'local-projects', namespace: 'mock' }
            : undefined,
        );
        b.onResolve({ filter: /^\.\/settings\.ts$/ }, (args) =>
          args.importer.endsWith('/runtime/project-settings.ts')
            ? { path: 'settings', namespace: 'mock' }
            : undefined,
        );
        b.onResolve({ filter: /^\.\/session\.ts$/ }, (args) =>
          args.importer.endsWith('/runtime/project-settings.ts')
            ? { path: 'session', namespace: 'mock' }
            : undefined,
        );
        b.onLoad({ filter: /^local-projects$/, namespace: 'mock' }, () => ({
          contents: `
            export async function projectControl(workspaceId, machineId, request) {
              return globalThis.__testProjectControl(workspaceId, machineId, request);
            }
          `,
        }));
        b.onLoad({ filter: /^settings$/, namespace: 'mock' }, () => ({
          contents: `
            export async function openSettings(stream) {
              return globalThis.__testOpenSettings(stream);
            }
            export function forgetSettings() {}
          `,
        }));
        b.onLoad({ filter: /^session$/, namespace: 'mock' }, () => ({
          contents: `
            export async function clientFor(stream) {
              return globalThis.__testClientFor(stream);
            }
          `,
        }));
      },
    },
  ],
});

const { runProjectSettings } = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);

globalThis.__testProjectControl = async (workspaceId, machineId, request) => {
  rpcCalls.push({ workspaceId, machineId, request });
  if (request.type === 'local-project/get-worktree-setup') {
    return { scripts: { bash: 'pnpm install', powershell: 'pnpm i' } };
  }
  if (request.type === 'local-project/get-worktree-cleanup') {
    return { scripts: { bash: 'rm -rf tmp' } };
  }
  if (request.type === 'local-project/set-worktree-setup') {
    return request.config;
  }
  if (request.type === 'local-project/import-history') {
    return {
      summary: {
        listed: request.acpSessionIds.length,
        imported: request.acpSessionIds.length,
        refreshed: 0,
        skipped: 0,
        conflicted: 0,
        failed: 0,
        failures: [],
      },
      catalog: {
        lastListedAt: 1700000000000,
        sessions: request.acpSessionIds.map((id) => ({
          acpSessionId: id,
          title: `Session ${id}`,
          status: 'imported',
        })),
      },
    };
  }
  throw new Error(`unexpected rpc ${request.type}`);
};

globalThis.__testClientFor = async (stream) => ({
  create: async () => ({ ok: true }),
  append: async (payload) => {
    appends.push({ stream, payload });
    return { ok: true };
  },
});

globalThis.__testOpenSettings = async (stream) => {
  const flock = openedStreams.get(stream);
  if (!flock) throw new Error('not_found');
  return { flock, client: await globalThis.__testClientFor(stream) };
};

test('getWorktree probes machine shell and decodes setup/cleanup scripts', async () => {
  rpcCalls.length = 0;
  const meta = new Flock('test-meta-wt');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { os: 'win32', ownerUserId: 'u1' });
  meta.commit();

  const res = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u1',
      action: 'getWorktree',
      machineId: 'm1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map(),
      workspaceReplica: () => undefined,
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(res.outcome, 'worktree');
  assert.equal(res.shell, 'powershell');
  assert.equal(res.setup.bash, 'pnpm install');
  assert.equal(res.setup.powershell, 'pnpm i');
  assert.equal(res.cleanup.bash, 'rm -rf tmp');
});

test('getDefaultMcp resolves project > machine > workspace inheritance and owner access', async () => {
  const meta = new Flock('test-meta-mcp');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { ownerUserId: 'u1' });
  meta.commit();

  const wf = new Flock('test-wf-mcp');
  wf.set(['mcpServer', 's1'], {
    id: 's1',
    name: 'Linear',
    transport: 'http',
    connection: { transport: 'http', url: 'https://mcp.linear.app' },
    enabledByDefault: true,
  });
  wf.set(['mcpServer', 's2'], {
    id: 's2',
    name: 'Unconfigured',
    transport: 'stdio',
    enabledByDefault: false,
  });
  wf.commit();

  const mf = new Flock('test-mf-mcp');
  mf.set(['mcpDefault'], { ids: ['s2'] });
  mf.commit();

  const inherited = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u1',
      action: 'getDefaultMcp',
      projectKind: 'local',
      machineId: 'm1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['m1', mf]]),
      workspaceReplica: () => ({ flock: wf, synced: true }),
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(inherited.outcome, 'defaultMcp');
  assert.equal(inherited.state.customized, false);
  assert.equal(inherited.state.inheritingMachineDefault, true);
  assert.deepEqual(inherited.state.selectedIds, ['s2']);
  assert.equal(inherited.state.canManage, true);
  assert.equal(
    inherited.state.servers.find((s) => s.id === 's1')?.configured,
    true,
  );
  assert.equal(
    inherited.state.servers.find((s) => s.id === 's2')?.configured,
    false,
  );

  // Non-owner cannot manage local project defaults
  const foreign = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u2',
      action: 'getDefaultMcp',
      projectKind: 'local',
      machineId: 'm1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['m1', mf]]),
      workspaceReplica: () => ({ flock: wf, synced: true }),
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(foreign.state.canManage, false);
  assert.equal(foreign.state.readOnlyReason, 'not_owner');
});

test('getHistory reconciles cached sessions and importHistory batches in chunks of 5', async () => {
  rpcCalls.length = 0;
  const meta = new Flock('test-meta-hist');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], {
    ownerUserId: 'u1',
    supportsLocalProjectHistoryRpc: true,
    protocolCapabilities: { localProjectHistoryProvider: 1 },
  });
  meta.set(['e', 'session-s1'], true);
  meta.set(['m', 'session-s1'], {
    id: 's1',
    machineId: 'm1',
    createdAt: '2026-01-01T00:00:00.000Z',
    cliType: 'builtin',
    agentType: 'claude',
    agentConfigId: 'cfg1',
    project: { kind: 'local', localProjectId: 'p1' },
    externalHistory: {
      sourceAcpSessionId: 'ext-2',
      status: 'sync_conflict',
      provider: {
        cliType: 'builtin',
        agentType: 'claude',
        agentConfigId: 'cfg1',
      },
    },
  });
  meta.commit();

  const mf = new Flock('test-mf-hist');
  mf.set(['agentConfig', 'cfg1'], {
    id: 'cfg1',
    machineId: 'm1',
    name: 'Claude Primary',
    cliType: 'builtin',
    agentType: 'claude',
  });
  mf.set(['localProject', 'p1'], {
    id: 'p1',
    name: 'Demo',
    rootPath: '/tmp/demo',
    history: {
      'builtin:claude:cfg1': {
        lastListedAt: 1700000000000,
        sessions: {
          'ext-1': {
            acpSessionId: 'ext-1',
            title: 'First',
            status: 'available',
          },
          'ext-2': {
            acpSessionId: 'ext-2',
            title: 'Second',
            status: 'available',
          },
        },
      },
    },
  });
  mf.commit();

  const hist = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u1',
      action: 'getHistory',
      machineId: 'm1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['m1', mf]]),
      workspaceReplica: () => undefined,
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(hist.outcome, 'history');
  assert.equal(hist.providers.length, 1);
  assert.equal(hist.providers[0].label, 'Claude Primary');
  const byId = Object.fromEntries(
    hist.providers[0].sessions.map((s) => [s.acpSessionId, s]),
  );
  assert.equal(byId['ext-1'].status, 'available');
  assert.equal(byId['ext-2'].status, 'sync_conflict');
  assert.equal(byId['ext-2'].importedSessionId, 's1');

  const imported = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u1',
      action: 'importHistory',
      machineId: 'm1',
      localProjectId: 'p1',
      provider: {
        cliType: 'builtin',
        agentType: 'claude',
        agentConfigId: 'cfg1',
      },
      acpSessionIds: ['a', 'b', 'c', 'd', 'e', 'f', 'g'],
    },
    {
      meta,
      machineFlocks: new Map([['m1', mf]]),
      workspaceReplica: () => undefined,
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(imported.outcome, 'historyImported');
  assert.equal(imported.summary.imported, 7);
  const importRpcs = rpcCalls.filter(
    (c) => c.request.type === 'local-project/import-history',
  );
  assert.equal(importRpcs.length, 2);
  assert.equal(importRpcs[0].request.acpSessionIds.length, 5);
  assert.equal(importRpcs[1].request.acpSessionIds.length, 2);
});

test('deleteLocalProject enforces owner and stages deleteLocalProject command', async () => {
  appends.length = 0;
  const meta = new Flock('test-meta-del');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { ownerUserId: 'u1' });
  meta.commit();
  const mf = new Flock('test-mf-del');
  mf.commit();

  await assert.rejects(
    runProjectSettings(
      {
        workspaceId: 'ws1',
        userId: 'u2',
        action: 'deleteLocalProject',
        machineId: 'm1',
        localProjectId: 'p1',
      },
      {
        meta,
        machineFlocks: new Map([['m1', mf]]),
        workspaceReplica: () => undefined,
        grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
        checkScope: () => {},
      },
    ),
    /project_delete_forbidden/,
  );

  const ok = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'u1',
      action: 'deleteLocalProject',
      machineId: 'm1',
      localProjectId: 'p1',
      projectName: 'Demo',
      originalRootPath: '/tmp/demo',
    },
    {
      meta,
      machineFlocks: new Map([['m1', mf]]),
      workspaceReplica: () => undefined,
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(ok.outcome, 'deleted');
  assert.equal(appends.length, 1);
  assert.equal(appends[0].stream, 'ws1:mf:m1');
  const cmd = mf.get(['cmd', 'deleteLocalProject', 'p1']);
  assert.equal(cmd.v, 1);
  assert.equal(cmd.requestedBy, 'u1');
  assert.equal(cmd.projectName, 'Demo');
});

test('shared plaintext Cloud Machine allows default MCP and deleteLocalProject while E2EE and cross-workspace fail closed', async () => {
  appends.length = 0;
  const meta = new Flock('test-meta-cloud');
  meta.set(['e', 'machine-cloud1'], true);
  meta.set(['m', 'machine-cloud1'], { ownerUserId: 'svc_ws_ws1' });
  meta.commit();
  const mf = new Flock('test-mf-cloud');
  mf.commit();
  const wf = new Flock('test-wf-cloud');
  wf.set(['mcpServer', 'srv1'], {
    id: 'srv1',
    name: 'GitHub',
    enabledByDefault: true,
  });
  wf.commit();

  const plaintextMcp = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'member-1',
      action: 'getDefaultMcp',
      projectKind: 'local',
      machineId: 'cloud1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['cloud1', mf]]),
      workspaceReplica: () => ({ flock: wf, synced: true }),
      workspaceMode: 'plaintext',
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(plaintextMcp.state.canManage, true);

  const e2eeMcp = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'member-1',
      action: 'getDefaultMcp',
      projectKind: 'local',
      machineId: 'cloud1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['cloud1', mf]]),
      workspaceReplica: () => ({ flock: wf, synced: true }),
      workspaceMode: 'e2ee',
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(e2eeMcp.state.canManage, false);
  assert.equal(e2eeMcp.state.readOnlyReason, 'not_owner');

  await assert.rejects(
    runProjectSettings(
      {
        workspaceId: 'ws1',
        userId: 'member-1',
        action: 'deleteLocalProject',
        machineId: 'cloud1',
        localProjectId: 'p1',
      },
      {
        meta,
        machineFlocks: new Map([['cloud1', mf]]),
        workspaceReplica: () => undefined,
        workspaceMode: 'e2ee',
        grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
        checkScope: () => {},
      },
    ),
    /project_delete_forbidden/,
  );

  const deleted = await runProjectSettings(
    {
      workspaceId: 'ws1',
      userId: 'member-1',
      action: 'deleteLocalProject',
      machineId: 'cloud1',
      localProjectId: 'p1',
    },
    {
      meta,
      machineFlocks: new Map([['cloud1', mf]]),
      workspaceReplica: () => undefined,
      workspaceMode: 'plaintext',
      grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x' }),
      checkScope: () => {},
    },
  );
  assert.equal(deleted.outcome, 'deleted');
});
