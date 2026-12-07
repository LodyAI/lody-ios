import assert from 'node:assert/strict';
import test from 'node:test';
import {
  bytesToBase64,
  bytesToHex,
  E2eeSessionController,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  createCiphertextRepoStorageCall,
  downloadEncryptedAttachmentViaHost,
  openEncryptedFrame,
  readEncryptedSnapshot,
  sealEncryptedFrame,
  signWorkspaceExecutionIntent,
  stripAttachmentSecrets,
  uploadEncryptedAttachmentViaHost,
  verifyWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';

function makeUnlockedSession(workspaceId = 'ws-e2ee-1', epoch = 2) {
  const events = [];
  const session = new E2eeSessionController({
    custody: async () => ({ ok: true }),
    cloud: async () => ({ ok: true }),
    emitState: (event) => events.push(event),
  });
  const signingSeed = new Uint8Array(32).fill(0x42);
  const epochKey = new Uint8Array(32).fill(0x77);
  const genesisHash = '11'.repeat(32);
  const ledgerHead = '22'.repeat(32);
  const deviceId = '33'.repeat(32);
  const material = {
    workspaceId,
    accountId: 'user-1',
    genesisHash,
    deviceId,
    safetyNumber: '12345 67890',
    epoch,
    ledgerPosition: 7,
    ledgerHead,
    signingSeed,
    epochKeys: new Map([[epoch, epochKey]]),
  };
  session.installUnlockedMaterial(material);
  return { session, material, events };
}

test('sealEncryptedFrame and openEncryptedFrame protect all 5 stream kinds and enforce epoch/version/AAD', () => {
  const { session, events } = makeUnlockedSession('ws-1', 3);
  const streams = [
    ['meta', 'ws-1:meta'],
    ['workspace', 'ws-1:wf:workspace'],
    ['machine', 'ws-1:mf:machine-1'],
    ['session', 'ws-1:s:session-1'],
    ['roost', 'ws-1:sh:session-1'],
  ];
  const plaintext = new TextEncoder().encode('confidential-crdt-update');

  for (const [kind, streamId] of streams) {
    const sealed = sealEncryptedFrame(
      session,
      'ws-1',
      kind,
      streamId,
      plaintext,
    );
    // Plaintext must not appear in ciphertext frame.
    assert.equal(
      new TextDecoder().decode(sealed).includes('confidential'),
      false,
    );
    const opened = openEncryptedFrame(session, 'ws-1', kind, streamId, sealed);
    assert.equal(opened.epoch, 3);
    assert.deepEqual(opened.plaintext, plaintext);

    // Wrong stream ID or kind fails closed.
    assert.throws(
      () =>
        openEncryptedFrame(session, 'ws-1', kind, `${streamId}:other`, sealed),
      /e2ee_decrypt_failed/,
    );

    // Tampered ciphertext fails closed.
    const tampered = new Uint8Array(sealed);
    tampered[tampered.length - 1] ^= 0xff;
    assert.throws(
      () => openEncryptedFrame(session, 'ws-1', kind, streamId, tampered),
      /e2ee_decrypt_failed/,
    );
  }

  // Unknown epoch fails closed (never falls back to plaintext).
  const frame = sealEncryptedFrame(
    session,
    'ws-1',
    'meta',
    'ws-1:meta',
    plaintext,
  );
  const futureEpoch = new Uint8Array(frame);
  new DataView(futureEpoch.buffer).setUint32(5, 99, false);
  assert.throws(
    () => openEncryptedFrame(session, 'ws-1', 'meta', 'ws-1:meta', futureEpoch),
    /e2ee_epoch_unavailable/,
  );

  // Newer protocol frame version halts workspace as upgrade_required.
  const newerVersion = new Uint8Array(frame);
  newerVersion[4] = 2;
  assert.throws(
    () =>
      openEncryptedFrame(session, 'ws-1', 'meta', 'ws-1:meta', newerVersion),
    /e2ee_upgrade_required/,
  );
  assert.equal(session.getStatus('ws-1').state, 'upgrade_required');
  assert.equal(events.at(-1)?.state, 'upgrade_required');
});

test('createCiphertextRepoStorageCall persists only ciphertext in RepoSqliteStore and decrypts on load', async () => {
  const { session } = makeUnlockedSession('ws-1', 1);
  const stored = new Map();
  const fakeSqlite = async (params) => {
    if (params.operation === 'saveDocSnapshot') {
      stored.set(params.docId, params.snapshot);
      return {};
    }
    if (params.operation === 'loadDoc') {
      return { snapshot: stored.get(params.docId), updates: [] };
    }
    return {};
  };

  const wrapped = createCiphertextRepoStorageCall(session, 'ws-1', fakeSqlite);
  const plainB64 = bytesToBase64(
    new TextEncoder().encode('secret-session-transcript'),
  );

  await wrapped({
    operation: 'saveDocSnapshot',
    workspaceId: 'ws-1',
    accountId: 'user-1',
    docId: 'ws-1:s:sess-1',
    snapshot: plainB64,
  });

  const persisted = stored.get('ws-1:s:sess-1');
  assert.ok(persisted);
  assert.notEqual(persisted, plainB64);
  assert.equal(
    Buffer.from(persisted, 'base64')
      .toString('utf8')
      .includes('secret-session'),
    false,
  );

  const loaded = await wrapped({
    operation: 'loadDoc',
    workspaceId: 'ws-1',
    accountId: 'user-1',
    docId: 'ws-1:s:sess-1',
  });
  assert.equal(loaded.snapshot, plainB64);
});

test('signWorkspaceExecutionIntent produces verifiable 227-char canonical v2 intent records', async () => {
  const { session, material } = makeUnlockedSession('ws-1', 1);
  const upstream = await loadUpstreamE2ee();
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.signingSeed,
    encryptionSeed: material.signingSeed,
    transportSeed: material.signingSeed,
  });
  assert.equal(keySet._tag, 'Success');

  const contentDigest = 'aa'.repeat(32);
  const encoded = await signWorkspaceExecutionIntent(session, {
    workspaceId: 'ws-1',
    targetMachineId: 'machine-1',
    scope: 'session-1',
    messageId: 'msg-1',
    contentDigest,
  });
  assert.match(
    encoded,
    upstream.e2eeExecutionIntent.E2EE_INTENT_RECORD_PATTERN,
  );

  const valid = await verifyWorkspaceExecutionIntent(encoded, {
    genesisHash: material.genesisHash,
    workspaceId: 'ws-1',
    targetMachineId: 'machine-1',
    scope: 'session-1',
    messageId: 'msg-1',
    contentDigest,
    signingPublicKey: keySet.success.bundle.signingPublicKey,
  });
  assert.equal(valid, true);

  // Tampered targetMachineId or contentDigest fails verification.
  const wrongMachine = await verifyWorkspaceExecutionIntent(encoded, {
    genesisHash: material.genesisHash,
    workspaceId: 'ws-1',
    targetMachineId: 'machine-evil',
    scope: 'session-1',
    messageId: 'msg-1',
    contentDigest,
    signingPublicKey: keySet.success.bundle.signingPublicKey,
  });
  assert.equal(wrongMachine, false);
});

test('readEncryptedSnapshot verifies payload integrity and halts on revocation', async () => {
  const { session } = makeUnlockedSession('ws-1', 1);
  const payload = new Uint8Array([1, 2, 3, 4]);
  const bytes = await readEncryptedSnapshot(
    session,
    async () => ({
      ok: true,
      status: 200,
      bodyBase64: bytesToBase64(payload),
      contentLength: 4,
      contentEncoding: 'identity',
    }),
    { workspaceId: 'ws-1', stateDigest: 'ab'.repeat(32), target: 'manifest' },
  );
  assert.deepEqual(bytes, payload);

  await assert.rejects(
    readEncryptedSnapshot(
      session,
      async () => ({
        ok: true,
        status: 200,
        bodyBase64: bytesToBase64(payload),
        contentEncoding: 'gzip',
      }),
      { workspaceId: 'ws-1', stateDigest: 'ab'.repeat(32), target: 'manifest' },
    ),
    /e2ee_snapshot_encoded/,
  );

  await assert.rejects(
    readEncryptedSnapshot(
      session,
      async () => ({
        ok: false,
        status: 403,
        errorCode: 'e2ee_device_revoked',
      }),
      { workspaceId: 'ws-1', stateDigest: 'ab'.repeat(32), target: 'manifest' },
    ),
    /e2ee_device_revoked/,
  );
  assert.equal(session.getStatus('ws-1').state, 'revoked');
});

test('encrypted attachment host transfer validates manifest and strips detached secrets', async () => {
  const { session } = makeUnlockedSession('ws-1', 1);
  const manifest = {
    v: 1,
    key: bytesToHex(new Uint8Array(32).fill(5)),
    resourceId: bytesToHex(new Uint8Array(16).fill(6)),
    kind: 'image',
    sizeBytes: 2048,
    fileName: 'shot.png',
    mimeType: 'image/png',
    parts: ['part_0'],
  };

  const uploaded = await uploadEncryptedAttachmentViaHost(
    session,
    async () => ({ manifest, sha256: 'cc'.repeat(32) }),
    {
      workspaceId: 'ws-1',
      sessionId: 'sess-1',
      localUri: 'file:///tmp/shot.png',
      kind: 'image',
      fileName: 'shot.png',
      mimeType: 'image/png',
    },
  );
  assert.deepEqual(uploaded.manifest, manifest);

  const downloaded = await downloadEncryptedAttachmentViaHost(
    session,
    async () => ({ localUri: 'file:///tmp/decrypted.png' }),
    {
      workspaceId: 'ws-1',
      sessionId: 'sess-1',
      kind: 'image',
      objectId: 'part_0',
      manifest,
    },
  );
  assert.equal(downloaded.localUri, 'file:///tmp/decrypted.png');

  const detached = { content: [{ type: 'image', encryption: manifest }] };
  await stripAttachmentSecrets(detached);
  assert.equal('encryption' in detached.content[0], false);
});
