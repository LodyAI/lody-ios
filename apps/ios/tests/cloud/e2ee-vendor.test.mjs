import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../../..', import.meta.url));
const vendorDir = path.join(
  root,
  'packages/cloud-runtime/vendor/upstream-e2ee',
);

test('vendored E2EE 0.21 files match provenance.json SHA-256 digests', async () => {
  const provenance = JSON.parse(
    await readFile(path.join(vendorDir, 'provenance.json'), 'utf8'),
  );
  assert.equal(provenance.commit, '400bbecb9914329f24fcf75489cab35689e43df1');
  assert.equal(provenance.branch, 'main');
  assert.ok(provenance.files.length > 200);
  for (const entry of provenance.files) {
    const buf = await readFile(path.join(vendorDir, entry.path));
    const digest = crypto.createHash('sha256').update(buf).digest('hex');
    assert.equal(digest, entry.sha256, `SHA-256 mismatch for ${entry.path}`);
  }
});

test('upstream-e2ee.js loads without instantiating PQ WASM eagerly', async () => {
  const originalInstantiate = WebAssembly.instantiate;
  const originalInstantiateStreaming = WebAssembly.instantiateStreaming;
  let wasmInstantiations = 0;
  WebAssembly.instantiate = (...args) => {
    wasmInstantiations += 1;
    return originalInstantiate.apply(WebAssembly, args);
  };
  WebAssembly.instantiateStreaming = (...args) => {
    wasmInstantiations += 1;
    return originalInstantiateStreaming.apply(WebAssembly, args);
  };
  try {
    const mod =
      await import('../../../../packages/cloud-runtime/src/runtime/upstream-e2ee.js');
    assert.equal(
      wasmInstantiations,
      0,
      'PQ WASM must remain lazily initialized on import',
    );
    assert.equal(typeof mod.e2eeCore, 'object');
    assert.equal(typeof mod.e2eeClient, 'object');
    assert.equal(typeof mod.clientE2ee, 'object');
    assert.equal(
      mod.encryptedAttachment.ENCRYPTED_ATTACHMENT_CHUNK_BYTES,
      4 * 1024 * 1024,
    );
    assert.equal(typeof mod.getFunctionName, 'function');
    assert.equal(mod.e2eeExecutionIntent.E2EE_INTENT_KIND.memberInput, 1);
    assert.equal(
      mod.e2eeExecutionIntent.E2EE_INTENT_KIND.permissionResponse,
      4,
    );
    assert.equal(
      typeof mod.e2eeExecutionIntent.turnExecutionDigest,
      'function',
    );
    assert.equal(
      typeof mod.e2eeExecutionIntent.permissionResponseSubject,
      'function',
    );
    assert.equal(
      typeof mod.e2eeExecutionIntent.extractPermissionResponsePrompt,
      'function',
    );
    assert.equal(
      typeof mod.e2eeExecutionIntent.stripPermissionOutcomeE2eeIntent,
      'function',
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-query'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-read'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-diff'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-diff-read'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-save'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('machine/git-host-control'),
      true,
    );
    assert.equal(
      mod.e2eeRpcShared.isE2eeFeatureMethod('code-collab/v3-context'),
      false,
    );
  } finally {
    WebAssembly.instantiate = originalInstantiate;
    WebAssembly.instantiateStreaming = originalInstantiateStreaming;
  }
});
