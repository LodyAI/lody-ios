import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';

const runtimeDir = new URL(
  '../../../../packages/cloud-runtime/src/runtime/',
  import.meta.url,
).pathname;
const bundle = await build({
  entryPoints: [`${runtimeDir}agent-config.ts`],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'seams',
      setup(b) {
        b.onResolve({ filter: /^\.\/(e2ee-session|machine-rpc)$/ }, (args) => ({
          path: args.path,
          namespace: 'seam',
        }));
        b.onLoad({ filter: /.*/, namespace: 'seam' }, (args) => ({
          contents: args.path.includes('session')
            ? `export const loadUpstreamE2ee = () => import(${JSON.stringify(`${runtimeDir}upstream-e2ee.js`)});`
            : 'export const isEncryptedWorkspace = async () => false; export const machineRpc = async () => { throw new Error("unused"); };',
          resolveDir: runtimeDir,
        }));
      },
    },
  ],
});
const { requestAgentConfig, saveOperation, exchangeContext } = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const upstream = await import(`${runtimeDir}upstream-e2ee.js`);
const box = upstream.e2eeProtocol;

// The machine's side, written from the specification and the CLI's exchange handler.
const INFO = new TextEncoder().encode('lody-machine-rpc-secret/v2\0');
const b64 = (bytes) => Buffer.from(bytes).toString('base64url');
const aad = (keyId, context) =>
  new TextEncoder().encode(`rpc-secret-envelope-v2\0${keyId}\0${context}`);
const success = (result) => {
  assert.equal(result._tag, 'Success');
  return result.success;
};
function machine(device = '') {
  const open = new Map();
  const outcomes = new Map();
  const applied = [];
  let dropExecuteAnswer = 0;
  const handle = async (params) => {
    if (params.action === 'prepare') {
      const key = success(box.generateXWingSealedBoxKey());
      const keyId = b64(crypto.getRandomValues(new Uint8Array(16)));
      open.set(params.exchangeId, { seed: key.seed, keyId });
      return {
        type: 'machine/agent-config',
        action: 'prepare',
        exchangeId: params.exchangeId,
        operationKey: {
          type: 'rpc-secret-public-key-v2',
          algorithm: 'XWING-HPKE-CHACHA20POLY1305',
          keyId,
          publicKey: b64(key.publicKey),
        },
      };
    }
    const entry = open.get(params.exchangeId);
    assert.ok(entry, 'execute needs a prepared exchange');
    open.delete(params.exchangeId);
    const scope = {
      workspaceId: 'w1',
      machineId: 'm1',
      exchangeId: params.exchangeId,
      requesterDevice: device,
    };
    const plain = success(
      box.openXWingSealedBox(
        entry.seed,
        INFO,
        aad(entry.keyId, exchangeContext('operation', scope)),
        Buffer.from(params.operationEnvelope.sealed, 'base64url'),
      ),
    );
    const operation = JSON.parse(new TextDecoder().decode(plain));
    if (!outcomes.has(operation.operationId)) {
      applied.push(operation);
      outcomes.set(operation.operationId, {
        ok: true,
        revision: applied.length,
      });
    }
    const sealed = success(
      box.sealXWingSealedBox(
        Buffer.from(params.responseKey.publicKey, 'base64url'),
        INFO,
        aad(params.responseKey.keyId, exchangeContext('outcome', scope)),
        new TextEncoder().encode(
          JSON.stringify(outcomes.get(operation.operationId)),
        ),
      ),
    );
    if (dropExecuteAnswer-- > 0) throw new Error('answer lost');
    return {
      type: 'machine/agent-config',
      action: 'execute',
      exchangeId: params.exchangeId,
      outcomeEnvelope: {
        type: 'rpc-secret-envelope-v2',
        algorithm: 'XWING-HPKE-CHACHA20POLY1305',
        keyId: params.responseKey.keyId,
        sealed: b64(sealed),
      },
    };
  };
  return {
    applied,
    loseNextAnswer: () => {
      dropExecuteAnswer = 1;
    },
    transport: async (params) => ({
      result: await handle(params),
      ...(device ? { requesterDevice: device } : {}),
    }),
  };
}
const scope = { workspaceId: 'w1', machineId: 'm1' };
const signal = new AbortController().signal;
const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x.test' });

test('the sealed Agent request opens on the machine and its outcome opens here', async () => {
  const m = machine();
  const operation = {
    action: 'save',
    operationId: crypto.randomUUID(),
    expectedRevision: null,
    config: { id: 'a1', env: { API_KEY: 'synthetic-private-key' } },
  };
  const outcome = await requestAgentConfig(
    scope,
    operation,
    grant,
    signal,
    m.transport,
  );
  assert.deepEqual(outcome, { ok: true, revision: 1 });
  assert.deepEqual(m.applied, [operation]);
});

test('a lost answer repeats the request once and the machine applies it once', async () => {
  const m = machine();
  m.loseNextAnswer();
  const operation = saveOperation('w1:m1:a1', {
    action: 'save',
    expectedRevision: null,
    config: { id: 'a1', env: {} },
  });
  const outcome = await requestAgentConfig(
    scope,
    operation,
    grant,
    signal,
    m.transport,
  );
  assert.equal(outcome.ok, true);
  assert.equal(m.applied.length, 1);
  // Pressing Save again after a failure reuses the operation instead of conflicting with it.
  assert.equal(
    saveOperation('w1:m1:a1', {
      action: 'save',
      expectedRevision: null,
      config: { id: 'a1', env: {} },
    }).operationId,
    operation.operationId,
  );
});

test('a machine that cannot be reached is reported as offline before anything is sent', async () => {
  await assert.rejects(
    requestAgentConfig(scope, { action: 'list' }, grant, signal, async () => {
      throw new Error('timeout');
    }),
    /machine_unavailable/,
  );
});

test('in an encrypted workspace both envelopes bind the signing device, and a reply without one is refused', async () => {
  const m = machine('device-1');
  const operation = {
    action: 'save',
    operationId: crypto.randomUUID(),
    expectedRevision: null,
    config: { id: 'a1', env: { API_KEY: 'synthetic-private-key' } },
  };
  const outcome = await requestAgentConfig(
    scope,
    operation,
    grant,
    signal,
    m.transport,
    true,
  );
  assert.equal(outcome.ok, true);
  assert.deepEqual(m.applied, [operation]);
  // A machine that opens it for another device fails, so nothing is applied.
  const other = machine('device-2');
  await assert.rejects(
    requestAgentConfig(
      scope,
      { ...operation, operationId: crypto.randomUUID() },
      grant,
      signal,
      async (params) => ({
        ...(await other.transport(params)),
        requesterDevice: 'device-1',
      }),
      true,
    ),
  );
  assert.equal(other.applied.length, 0);
  await assert.rejects(
    requestAgentConfig(
      scope,
      { action: 'list' },
      grant,
      signal,
      async (params) => ({
        result: (await machine('d').transport(params)).result,
      }),
      true,
    ),
    /machine_unavailable/,
  );
});
