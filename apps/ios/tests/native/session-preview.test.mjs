import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
import { build } from 'esbuild';
import { LoroDoc } from 'loro-crdt/base64';

const bundle = await build({
  stdin: {
    contents: "export * from './preview';",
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
  external: ['loro-crdt/base64'],
});
const runtime = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
beforeEach(() => runtime.clearRuntimeNonceCache());

const tunnel =
  'https://calm-river-demo.trycloudflare.com/?__lody_preview_token=abc';
const docWith = (preview) => {
  const doc = new LoroDoc();
  for (const [key, value] of Object.entries(preview))
    doc.getMap('preview').set(key, value);
  return doc;
};

function machine(handler) {
  const calls = [];
  return {
    calls,
    rpc: async (method, params) => {
      calls.push({ method, params });
      return handler({ method, params });
    },
  };
}

test('preview target only accepts a loopback candidate or live connection', () => {
  const local = { protocol: 'http', host: 'localhost', port: 5173, path: '/a' };
  assert.deepEqual(
    runtime.previewTarget(
      docWith({ candidate: { status: 'available', target: local } }),
    ),
    local,
  );
  assert.equal(
    runtime.previewTarget(
      docWith({
        candidate: {
          status: 'available',
          target: { ...local, host: '192.168.1.2' },
        },
      }),
    ),
    undefined,
  );
  assert.equal(
    runtime.previewTarget(
      docWith({ candidate: { status: 'invalid', target: local } }),
    ),
    undefined,
  );
  assert.deepEqual(
    runtime.previewTarget(
      docWith({ connection: { status: 'active', target: local } }),
    ),
    local,
  );
});

test('viewer url accepts tokenless and tokenized quick tunnels and refuses foreign origins or empty token', () => {
  assert.equal(
    runtime.viewerUrl(tunnel, '/docs?x=1'),
    'https://calm-river-demo.trycloudflare.com/docs?x=1&__lody_preview_token=abc',
  );
  assert.equal(
    runtime.viewerUrl(
      'https://calm-river-demo.trycloudflare.com/',
      '/docs?x=1',
    ),
    'https://calm-river-demo.trycloudflare.com/docs?x=1',
  );
  assert.equal(
    runtime.viewerUrl('https://calm-river-demo.trycloudflare.com/'),
    'https://calm-river-demo.trycloudflare.com/',
  );
  assert.equal(
    runtime.viewerUrl(
      'https://calm-river-demo.trycloudflare.com/?__lody_preview_token=',
    ),
    undefined,
  );
  assert.equal(runtime.viewerUrl(tunnel, '//evil.example/'), undefined);
  assert.equal(
    runtime.viewerUrl('https://evil.example/?__lody_preview_token=abc'),
    undefined,
  );
});

const args = (overrides = {}) => ({
  workspaceId: 'w',
  machineId: 'm',
  sessionId: 's',
  userId: 'u',
  target: { protocol: 'http', host: 'localhost', port: 5173, path: '/app' },
  mintToken: async () => 'signed',
  ...overrides,
});
const nonce = '4b9f2d1e-8c3a-4f5b-9d6e-1a2b3c4d5e6f';

test('create proves the exact intent and opens the tunnel path', async () => {
  const intents = [];
  const expiresAt = 1_800_000_060_000;
  const { calls, rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: true,
            expiresAt,
            connection: { status: 'active', publicUrl: tunnel },
          },
        },
  );
  const reply = await runtime.createPreview(
    args({
      rpc,
      mintToken: async (intent) => {
        intents.push(intent);
        return 'signed';
      },
    }),
  );
  assert.deepEqual(reply, {
    url: 'https://calm-river-demo.trycloudflare.com/app?__lody_preview_token=abc',
    expiresAt,
    active: true,
  });
  assert.deepEqual(
    calls.map((call) => call.method),
    ['machine/preview-control', 'session/preview-create'],
  );
  const create = calls[1].params;
  assert.deepEqual(Object.keys(create).sort(), [
    'approval',
    'proof',
    'requestedByUserId',
    'sessionId',
    'target',
  ]);
  assert.deepEqual(create.proof, {
    runtimeNonce: nonce,
    requestId: intents[0].requestId,
    requestToken: 'signed',
  });
  assert.equal(create.approval.targetClass, 'loopback');
  assert.equal(create.approval.confirmedByUserId, 'u');
  assert.deepEqual(intents[0].operation, {
    action: 'create',
    target: args().target,
    restart: false,
  });
  assert.equal('requesterUserId' in intents[0], false);

  const tokenless = 'https://calm-river-demo.trycloudflare.com/';
  const v2 = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: true,
            expiresAt,
            connection: { status: 'active', publicUrl: tokenless },
          },
        },
  );
  assert.deepEqual(await runtime.createPreview(args({ rpc: v2.rpc })), {
    url: 'https://calm-river-demo.trycloudflare.com/app',
    expiresAt,
    active: true,
  });
  assert.deepEqual(await runtime.statusPreview(args({ rpc: v2.rpc })), {
    url: 'https://calm-river-demo.trycloudflare.com/app',
    expiresAt,
    active: true,
  });
});

test('create with restart signs restart: true and forwards restart param', async () => {
  const intents = [];
  const expiresAt = 1_800_000_120_000;
  const { calls, rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: true,
            expiresAt,
            connection: { status: 'active', publicUrl: tunnel },
          },
        },
  );
  const reply = await runtime.createPreview(
    args({
      rpc,
      restart: true,
      mintToken: async (intent) => {
        intents.push(intent);
        return 'signed';
      },
    }),
  );
  assert.equal(reply.active, true);
  assert.equal(reply.expiresAt, expiresAt);
  assert.equal(calls[1].params.restart, true);
  assert.deepEqual(intents[0].operation, {
    action: 'create',
    target: args().target,
    restart: true,
  });
});

test('status checks preview availability and distinguishes inactive from error', async () => {
  const intents = [];
  const expiresAt = 1_800_000_180_000;
  let { calls, rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: true,
            expiresAt,
            connection: { status: 'active', publicUrl: tunnel },
          },
        },
  );
  const active = await runtime.statusPreview(
    args({
      rpc,
      mintToken: async (intent) => {
        intents.push(intent);
        return 'signed';
      },
    }),
  );
  assert.deepEqual(active, {
    url: 'https://calm-river-demo.trycloudflare.com/app?__lody_preview_token=abc',
    expiresAt,
    active: true,
  });
  assert.deepEqual(intents[0].operation, { action: 'status' });
  assert.equal(calls[1].method, 'session/preview-status');

  ({ rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: true,
            connection: { status: 'closed', closedReason: 'idle_timeout' },
          },
        },
  ));
  assert.deepEqual(await runtime.statusPreview(args({ rpc })), {
    active: false,
  });

  ({ rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : { error: { code: 'timeout', message: 'Timed out' } },
  ));
  assert.deepEqual(await runtime.statusPreview(args({ rpc })), {
    error: 'timeout',
    message: 'Timed out',
  });
});

test('machine failures surface its code and message', async () => {
  let { rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : {
          result: {
            success: false,
            error: 'grant_denied',
            message: 'Only the session initiator can approve.',
          },
        },
  );
  assert.deepEqual(await runtime.createPreview(args({ rpc })), {
    error: 'grant_denied',
    message: 'Only the session initiator can approve.',
  });
  ({ rpc } = machine(() => ({
    result: { success: true, runtimeNonce: nonce },
  })));
  assert.deepEqual(
    await runtime.createPreview(
      args({ rpc, mintToken: async () => undefined }),
    ),
    { error: 'unauthorized' },
  );
  ({ rpc } = machine(async () => {
    throw new Error('cancelled');
  }));
  runtime.clearRuntimeNonceCache();
  assert.deepEqual(await runtime.createPreview(args({ rpc })), {
    error: 'unsupported',
  });
});

test('revoke signs a revoke intent and reports success', async () => {
  const intents = [];
  const { calls, rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : { result: { success: true } },
  );
  const reply = await runtime.revokePreview(
    args({
      rpc,
      mintToken: async (intent) => {
        intents.push(intent);
        return 'signed';
      },
    }),
  );
  assert.deepEqual(reply, {});
  assert.deepEqual(intents[0].operation, { action: 'revoke' });
  assert.deepEqual(Object.keys(calls[1].params).sort(), [
    'proof',
    'requestedByUserId',
    'sessionId',
  ]);
});

test('revoke with stopProcess signs stopProcess: true and forwards stopProcess param', async () => {
  const intents = [];
  const { calls, rpc } = machine(({ method }) =>
    method === 'machine/preview-control'
      ? { result: { success: true, runtimeNonce: nonce } }
      : { result: { success: true } },
  );
  const reply = await runtime.revokePreview(
    args({
      rpc,
      stopProcess: true,
      mintToken: async (intent) => {
        intents.push(intent);
        return 'signed';
      },
    }),
  );
  assert.deepEqual(reply, {});
  assert.deepEqual(intents[0].operation, {
    action: 'revoke',
    stopProcess: true,
  });
  assert.equal(calls[1].params.stopProcess, true);
});

test('summary labels the target and tracks a live connection', () => {
  const local = { protocol: 'http', host: '127.0.0.1', port: 8421 };
  assert.deepEqual(
    runtime.previewSummary(
      docWith({
        candidate: { status: 'available', target: local },
        connection: { status: 'active', target: local },
      }),
    ),
    { label: '127.0.0.1:8421', active: true },
  );
  assert.equal(runtime.previewSummary(docWith({})), undefined);
});

test('runtimeNonce is cached per machine and retries once on runtime change', async () => {
  let current = nonce;
  const { calls, rpc } = machine(({ method, params }) => {
    if (method === 'machine/preview-control')
      return { result: { success: true, runtimeNonce: current } };
    if (params.proof.runtimeNonce !== current)
      return {
        result: { success: false, message: 'Preview runtime changed. Retry.' },
      };
    return { result: { success: true, connection: { status: 'closed' } } };
  });
  assert.deepEqual(await runtime.statusPreview(args({ rpc })), {
    active: false,
  });
  assert.deepEqual(await runtime.statusPreview(args({ rpc })), {
    active: false,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    [
      'machine/preview-control',
      'session/preview-status',
      'session/preview-status',
    ],
  );
  // CLI restart rotates runtimeNonce; cached call invalidates and retries once transparently.
  current = '99999999-8c3a-4f5b-9d6e-1a2b3c4d5e6f';
  assert.deepEqual(await runtime.statusPreview(args({ rpc })), {
    active: false,
  });
  assert.deepEqual(
    calls.slice(3).map((c) => c.method),
    [
      'session/preview-status',
      'machine/preview-control',
      'session/preview-status',
    ],
  );
});

test('device control reuses key for secretless list/stop and mints fresh keys for start/status', async () => {
  const keys = [];
  const { rpc } = machine(({ method, params }) => {
    if (method === 'machine/preview-control')
      return { result: { success: true, runtimeNonce: nonce } };
    keys.push(params.responseKey.keyId);
    return { result: { success: true, devices: [] } };
  });
  await runtime.iosSimulatorControl(args({ rpc, command: { action: 'list' } }));
  await runtime.iosSimulatorControl(
    args({ rpc, command: { action: 'stop', operationId: 'op1' } }),
  );
  await runtime.iosSimulatorControl(
    args({ rpc, command: { action: 'status' } }),
  );
  await runtime.iosSimulatorControl(
    args({ rpc, command: { action: 'status' } }),
  );
  assert.equal(keys[0], keys[1]);
  assert.notEqual(keys[2], keys[0]);
  assert.notEqual(keys[2], keys[3]);
});

const sharingBundle = await build({
  stdin: {
    contents:
      "export { registerSharing } from './handlers/sharing.ts'; export { setSessionDoc } from './session'; export { setRpcHandler } from './machine-rpc';",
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
      name: 'sharing-handler-stubs',
      setup(b) {
        b.onResolve({ filter: /^\.\.?\/machine-rpc$/ }, () => ({
          path: 'machine-rpc',
          namespace: 'stub',
        }));
        b.onLoad({ filter: /^machine-rpc$/, namespace: 'stub' }, () => ({
          contents: `
            export let rpcHandler = async () => ({ result: { success: true } });
            export function setRpcHandler(fn) { rpcHandler = fn; }
            export async function machineRpc(workspaceId, machineId, method, params, grant, signal, progress, timeoutMs) {
              return rpcHandler({ workspaceId, machineId, method, params, timeoutMs });
            }
          `,
        }));
        b.onResolve({ filter: /^\.\.?\/session$/ }, () => ({
          path: 'session',
          namespace: 'stub',
        }));
        b.onLoad({ filter: /^session$/, namespace: 'stub' }, () => ({
          contents: `
            let docs = new Map();
            export function setSessionDoc(id, doc) { docs.set(id, doc); }
            export function sessionDoc(id) { return docs.get(id); }
          `,
        }));
        b.onResolve(
          { filter: /^\.\.\/(sharing\/history\.ts|upstream-roost-history)$/ },
          (args) => ({
            path: args.path,
            namespace: 'stub',
          }),
        );
        b.onLoad(
          {
            filter: /^\.\.\/(sharing\/history\.ts|upstream-roost-history)$/,
            namespace: 'stub',
          },
          () => ({
            contents: `
              export async function readShareHistory() { return []; }
              export async function readMobileRoostSnapshot() { return []; }
            `,
          }),
        );
      },
    },
  ],
});
const { registerSharing, setSessionDoc, setRpcHandler } = await import(
  `data:text/javascript;base64,${Buffer.from(sharingBundle.outputFiles[0].text).toString('base64')}`
);

test('v2 browser opens with one direct request and keeps signed stop-process control', async () => {
  const handlers = new Map();
  const capabilities = { previewControl: 2, previewStopProcess: 1 };
  const state = {
    workspace: 'w',
    userId: 'u',
    unhealthy: new Set(),
    metaReplica: { flock: { get: () => capabilities } },
    catalogs: new Map([
      ['meta', { sessions: [{ id: 's', machineId: 'm', projectId: 'p' }] }],
    ]),
  };
  setSessionDoc(
    's',
    docWith({ candidate: { status: 'available', target: args().target } }),
  );
  registerSharing({
    state,
    channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
    getGrant: async () => 'grant',
    broker: async (name, { intent }) => {
      assert.equal(name, 'previewToken');
      assert.equal(intent.operation.stopProcess, true);
      return 'signed';
    },
  });
  const request = (action, extra = {}) =>
    handlers.get('sessionPreview')({
      sessionId: 's',
      userId: 'u',
      action,
      ...extra,
    });
  const connection = {
    status: 'active',
    publicUrl: 'https://preview-demo.trycloudflare.com/',
  };
  setRpcHandler(({ method, params, timeoutMs }) => {
    assert.equal(method, 'session/preview-create');
    assert.equal(timeoutMs, 290000);
    assert.equal(params.proof, undefined);
    assert.deepEqual(params.approval.target, args().target);
    return { result: { success: true, connection } };
  });
  assert.equal((await request('create')).url, connection.publicUrl + 'app');
  setRpcHandler(({ method, params, timeoutMs }) => {
    assert.equal(method, 'session/preview-status');
    assert.equal(timeoutMs, 20000);
    assert.equal(params.proof, undefined);
    return { result: { success: true, connection } };
  });
  assert.equal((await request('status')).active, true);
  setRpcHandler(({ method, params }) => {
    assert.equal(method, 'session/preview-revoke');
    assert.equal(params.proof, undefined);
    return { error: { code: 'denied', message: 'Not available' } };
  });
  assert.deepEqual(await request('revoke'), {
    error: 'denied',
    message: 'Not available',
  });
  setRpcHandler(({ method, params, timeoutMs }) => {
    if (method === 'machine/preview-control')
      return { result: { runtimeNonce: nonce } };
    assert.equal(method, 'session/preview-revoke');
    assert.equal(timeoutMs, 35000);
    assert.equal(params.proof.requestToken, 'signed');
    assert.equal(params.stopProcess, true);
    return { result: { success: true } };
  });
  assert.deepEqual(await request('revoke', { stopProcess: true }), {});
});

test('sessionPreview and simulator control wait for active meta catch-up and fail fast when unhealthy without catch-up', async () => {
  const handlers = new Map();
  const metaFlock = {
    get(key) {
      if (
        key[0] === 'm' &&
        key[1] === 'machine-m1' &&
        key[2] === 'protocolCapabilities'
      )
        return { iosSimulator: 0 };
      return undefined;
    },
    scan() {
      return [];
    },
  };
  const state = {
    workspace: 'w1',
    userId: 'u1',
    metaReplica: undefined,
    unhealthy: new Set(['meta']),
    catchingUp: new Map(),
    catalogs: new Map([
      ['meta', { sessions: [{ id: 's1', machineId: 'm1', projectId: 'p1' }] }],
    ]),
  };
  registerSharing({
    state,
    channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
    getGrant: async () => 'grant',
    broker: async () => 'signed',
  });

  // Unhealthy meta without an active catch-up fails immediately with metadata_not_ready.
  await assert.rejects(
    () =>
      handlers.get('sessionPreview')({
        action: 'status',
        sessionId: 's1',
        userId: 'u1',
      }),
    /metadata_not_ready/,
  );

  // Active meta catch-up resolves before previewControl throws metadata_not_ready.
  let finishCatchUp;
  state.catchingUp.set(
    'meta',
    new Promise((resolve) => {
      finishCatchUp = () => {
        state.metaReplica = { flock: metaFlock };
        state.unhealthy.delete('meta');
        state.catchingUp.delete('meta');
        resolve();
      };
    }),
  );
  const simPending = handlers.get('iosSimulatorControl')({
    workspaceId: 'w1',
    sessionId: 's1',
    userId: 'u1',
    command: { action: 'list' },
  });
  queueMicrotask(finishCatchUp);
  assert.deepEqual(await simPending, {
    error: 'unsupported',
    capabilities: { iosSimulator: 0 },
  });

  // Switching workspace mid catch-up rejects with workspace_changed instead of crossing scopes.
  state.metaReplica = undefined;
  state.unhealthy.add('meta');
  let finishSwitch;
  state.catchingUp.set(
    'meta',
    new Promise((resolve) => {
      finishSwitch = () => {
        state.workspace = 'w2';
        state.metaReplica = { flock: metaFlock };
        state.unhealthy.delete('meta');
        state.catchingUp.delete('meta');
        resolve();
      };
    }),
  );
  const switched = handlers.get('sessionPreview')({
    action: 'status',
    sessionId: 's1',
    userId: 'u1',
  });
  queueMicrotask(finishSwitch);
  await assert.rejects(() => switched, /workspace_changed/);
});
