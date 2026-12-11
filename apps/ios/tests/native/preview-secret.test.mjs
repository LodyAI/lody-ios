import assert from 'node:assert/strict';
import { test } from 'node:test';
import { build } from 'esbuild';

const { outputFiles } = await build({
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/preview.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
});
const { iosSimulatorControl } = await import(
  `data:text/javascript;base64,${Buffer.from(outputFiles[0].text).toString('base64')}`
);
const { e2eeProtocol: xwing } =
  await import('../../../../packages/cloud-runtime/src/runtime/upstream-e2ee.js');

test('device preview asks for and opens an X-Wing viewer URL envelope', async () => {
  const seen = [];
  const url = 'https://quiet-river.trycloudflare.com/';
  const result = await iosSimulatorControl({
    workspaceId: 'workspace',
    machineId: 'machine-preview-v2',
    sessionId: 'session',
    userId: 'user',
    command: { action: 'start' },
    mintToken: async (intent) => {
      seen.push(intent.operation.responseKey);
      return 'token';
    },
    rpc: async (method, params) => {
      if (method === 'machine/preview-control')
        return { result: { runtimeNonce: crypto.randomUUID() } };
      const key = params.responseKey;
      assert.equal(key.type, 'rpc-secret-public-key-v2');
      assert.equal(key.algorithm, 'XWING-HPKE-CHACHA20POLY1305');
      assert.equal(key.publicKey.length, 1622);
      const ctx = JSON.stringify([
        method,
        'workspace',
        'machine-preview-v2',
        'session',
        params.proof.requestId,
      ]);
      const sealed = xwing.sealXWingSealedBox(
        Buffer.from(key.publicKey, 'base64url'),
        new TextEncoder().encode('lody-machine-rpc-secret/v2\0'),
        new TextEncoder().encode(
          `rpc-secret-envelope-v2\0${key.keyId}\0${ctx}`,
        ),
        new TextEncoder().encode(url),
      );
      assert.equal(sealed._tag, 'Success');
      return {
        result: {
          success: true,
          preview: {
            phase: 'ready',
            viewerUrlEnvelope: {
              type: 'rpc-secret-envelope-v2',
              algorithm: key.algorithm,
              keyId: key.keyId,
              sealed: Buffer.from(sealed.success).toString('base64url'),
            },
          },
        },
      };
    },
  });
  assert.equal(result.preview.viewerUrl, url);
  assert.equal(JSON.stringify(seen).includes('P-256'), false);
});
