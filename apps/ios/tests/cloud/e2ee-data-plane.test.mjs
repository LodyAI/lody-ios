import assert from 'node:assert/strict';
import test from 'node:test';
import { Effect } from 'effect';
import { build } from 'esbuild';
import { LoroDoc } from 'loro-crdt/base64';
import { editAttachments } from '../../../../packages/cloud-runtime/src/runtime/edit-session.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  E2eeSessionController,
  loadUpstreamE2ee,
  openCustodySlot,
  sealCustodySlot,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  computeContentDigestHex,
  createCiphertextRepoStorageCall,
  createStreamsPayloadProtectionResolver,
  downloadEncryptedAttachmentViaHost,
  encryptedWorkspaceNamespace,
  mapRoomToResource,
  openDocumentFrame,
  openEncryptedRpcResponse,
  readEncryptedSnapshot,
  sealDocumentFrame,
  sealEncryptedRpcRequest,
  signWorkspaceExecutionIntent,
  streamIdToStreamsRoomIdentity,
  stripAttachmentSecrets,
  uploadEncryptedAttachmentViaHost,
  verifyWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';

async function createRealUpstreamWorkspaceFixture() {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const seeds = {
    signatureSeed: new Uint8Array(32).fill(0x11),
    encryptionSeed: new Uint8Array(32).fill(0x22),
    transportSeed: new Uint8Array(32).fill(0x33),
  };
  const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
  assert.equal(keySetRes._tag, 'Success');
  const { bundle, deviceId } = keySetRes.success;
  const deviceIdHex = bytesToHex(deviceId);
  const epoch0 = new Uint8Array(32).fill(0x77);
  const userId = e2eeProtocol.Bytes.userId(
    new Uint8Array(32).fill(0x04),
  ).success;
  const membershipId = e2eeProtocol.Bytes.membershipId(
    new Uint8Array(16).fill(0x05),
  ).success;

  const { genesis, genesisRecord, verifiedLedger } = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        const { genesis, record } = yield* e2eeProtocol.signGenesisRecord({
          userId,
          membershipId,
          initialKey: e2eeProtocol.Bytes.epochKey(epoch0).success,
          signer,
        });
        const head = e2eeProtocol.Bytes.recordHash(genesis.toBytes()).success;
        const view = yield* Effect.fromResult(
          e2eeProtocol.verifyLedger({
            anchor: genesis,
            records: [record],
            checkpoint: { head, length: 1 },
          }),
        );
        return { genesis, genesisRecord: record, verifiedLedger: view };
      }),
    ),
  );

  const genesisHash = bytesToHex(genesis.toBytes());
  return {
    upstream,
    seeds,
    bundle,
    deviceIdHex,
    epoch0,
    genesis,
    genesisHash,
    genesisRecord,
    verifiedLedger,
  };
}

function makeInMemoryCustodyBridge(cloudImpl) {
  const kek = new Uint8Array(32).fill(0xab);
  const slots = new Map();
  const events = [];
  const bridge = {
    async custody(params) {
      if (params.operation === 'getOrCreateKek') {
        return { ok: true, keyBase64: bytesToBase64(kek) };
      }
      if (params.operation === 'writeSlot') {
        slots.set(
          `${params.accountId}:${params.workspaceId}:${params.slot}`,
          params.dataBase64,
        );
        return { ok: true };
      }
      if (params.operation === 'readSlot') {
        const dataBase64 = slots.get(
          `${params.accountId}:${params.workspaceId}:${params.slot}`,
        );
        return dataBase64 ? { ok: true, dataBase64 } : { ok: true };
      }
      return { ok: true };
    },
    cloud: cloudImpl ?? (async () => ({ ok: true })),
    emitState: (e) => events.push(e),
  };
  return { bridge, slots, events };
}

test('Desktop/Web <-> iOS bit-for-bit interop: verified ledger, Streams update binding, sealDocument/openDocument, and Execution Intent v2', async () => {
  const fx = await createRealUpstreamWorkspaceFixture();
  const {
    upstream,
    seeds,
    bundle,
    deviceIdHex,
    epoch0,
    genesis,
    genesisHash,
    genesisRecord,
    verifiedLedger,
  } = fx;
  const { e2eeProtocol, e2eeLoroStreams, e2eeExecutionIntent } = upstream;
  const workspaceId = 'ws-interop';
  const accountId = 'user-interop';

  // 1. Store KEK-sealed device state in Swift Keychain custody mock and activate via signed ledger history.
  const { bridge, slots } = makeInMemoryCustodyBridge(async (params) => {
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        value: {
          genesisHash,
          checkpoint: { headHash: genesisHash, length: 1 },
          recordsHex: [bytesToHex(genesisRecord)],
        },
      };
    }
    return { ok: false, errorCode: 'unexpected_call' };
  });

  await sealCustodySlot(bridge, accountId, workspaceId, {
    v: 2,
    workspaceId,
    genesisHash,
    deviceId: deviceIdHex,
    safetyNumber: '12345 67890',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: genesisHash,
    signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
    encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
    transportSeedBase64: bytesToBase64(seeds.transportSeed),
    epochKeysBase64: { 0: bytesToBase64(epoch0) },
  });

  // Verify stored custody slot is opaque ciphertext (never plaintext JSON or raw seeds).
  const rawStoredSlot = slots.get(
    `${accountId}:${workspaceId}:device.sealed.v2`,
  );
  assert.ok(rawStoredSlot);
  const decodedSlotText = Buffer.from(rawStoredSlot, 'base64').toString('utf8');
  assert.equal(decodedSlotText.includes('signatureSeedBase64'), false);
  assert.equal(decodedSlotText.includes(genesisHash), false);

  const session = new E2eeSessionController(bridge);
  const activated = await session.activateWorkspace(
    workspaceId,
    accountId,
    genesisHash,
  );
  assert.equal(activated.state, 'unlocked');
  assert.equal(activated.epoch, 0);

  // 2. Desktop/Web seals a Loro Streams update frame (header 3) using raw upstream makeStreamsUpdateBinding
  // with canonical LodyAI/Lody namespace (`lody-e2ee:<genesisHash>`) and room resource (`doc:session-<id>`).
  assert.equal(
    encryptedWorkspaceNamespace(genesisHash),
    `lody-e2ee:${genesisHash}`,
  );
  assert.throws(
    () => encryptedWorkspaceNamespace(workspaceId),
    (err) => err?.code === 'e2ee_invalid_genesis',
  );
  assert.deepEqual(mapRoomToResource(workspaceId, { kind: 'meta' }), {
    resource: 'meta',
    model: 'flock',
  });
  assert.deepEqual(
    mapRoomToResource(workspaceId, {
      kind: 'doc',
      docId: 'session-sess-interop',
    }),
    { resource: 'doc:session-sess-interop', model: 'loro' },
  );
  assert.deepEqual(
    mapRoomToResource(workspaceId, {
      kind: 'flock',
      flockDocId: `${workspaceId}:wf:workspace`,
    }),
    { resource: `flock:${workspaceId}:wf:workspace`, model: 'flock' },
  );
  assert.deepEqual(
    streamIdToStreamsRoomIdentity(workspaceId, `${workspaceId}:meta`),
    { kind: 'meta' },
  );
  assert.deepEqual(
    streamIdToStreamsRoomIdentity(workspaceId, `${workspaceId}:s:sess-interop`),
    { kind: 'doc', docId: 'session-sess-interop' },
  );
  assert.deepEqual(
    streamIdToStreamsRoomIdentity(
      workspaceId,
      `${workspaceId}:td:user1:2026-12-07`,
    ),
    { kind: 'doc', docId: 'today-user1-2026-12-07' },
  );
  assert.deepEqual(
    streamIdToStreamsRoomIdentity(workspaceId, `${workspaceId}:schedule:sch-1`),
    { kind: 'doc', docId: 'schedule-sch-1' },
  );
  assert.deepEqual(
    streamIdToStreamsRoomIdentity(workspaceId, `${workspaceId}:wf:workspace`),
    { kind: 'flock', flockDocId: `${workspaceId}:wf:workspace` },
  );
  assert.throws(
    () => streamIdToStreamsRoomIdentity(workspaceId, `${workspaceId}:unknown`),
    (err) => err?.code === 'e2ee_unmapped_stream',
  );

  const resource = 'doc:session-sess-interop';
  const desktopPayload = new TextEncoder().encode(
    'hello-from-desktop-e2ee-0.21',
  );
  const streamAad = new TextEncoder().encode('streams-room-aad');
  const streamsUpdateContext = {
    protocol: 'loro-streams-crdt-payload-protection',
    version: 2,
    kind: 'update_batch',
  };
  const desktopSealedStream = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        const binding = yield* e2eeLoroStreams.makeStreamsUpdateBinding({
          genesis,
          resource,
          model: 'loro',
          writeEpoch: 'current',
          signer,
          ledger: () => Effect.succeed(verifiedLedger),
          readEpochKey: () =>
            Effect.succeed(e2eeProtocol.Bytes.epochKey(epoch0).success),
        });
        return yield* binding.seal({
          context: streamsUpdateContext,
          plaintext: desktopPayload,
          additionalData: () => streamAad,
        });
      }),
    ),
  );
  assert.equal(desktopSealedStream.header[0], 3);
  // Confirm zero custom "LDE2" magic bytes anywhere in the sealed frame.
  assert.notEqual(
    Buffer.from(desktopSealedStream.sealed.subarray(0, 4)).toString('ascii'),
    'LDE2',
  );

  // 3. iOS cloud-runtime decrypts Desktop's Streams update frame via createStreamsPayloadProtectionResolver.
  const resolver = createStreamsPayloadProtectionResolver(session, workspaceId);
  const roomSelection = resolver({
    kind: 'doc',
    docId: 'session-sess-interop',
  });
  assert.equal(roomSelection.mode, 'protected');
  assert.equal(roomSelection.config.readPolicy, 'encrypted-only');
  assert.equal(roomSelection.config.writePolicy, 'encrypt');

  const iosOpenedFromDesktop = await roomSelection.config.provider.open({
    context: streamsUpdateContext,
    header: desktopSealedStream.header,
    sealed: desktopSealedStream.sealed,
    additionalData: streamAad,
  });
  assert.deepEqual(iosOpenedFromDesktop, desktopPayload);

  // 4. iOS cloud-runtime seals a Streams update frame -> Desktop/Web decrypts it with raw upstream makeStreamsUpdateBinding.
  const iosPayload = new TextEncoder().encode('hello-from-ios-e2ee-0.21');
  const iosSealedStream = await roomSelection.config.provider.seal({
    context: streamsUpdateContext,
    plaintext: iosPayload,
    additionalData: () => streamAad,
  });
  assert.equal(iosSealedStream.header[0], 3);

  const desktopOpenedFromIos = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        const binding = yield* e2eeLoroStreams.makeStreamsUpdateBinding({
          genesis,
          resource,
          model: 'loro',
          writeEpoch: 'current',
          signer,
          ledger: () => Effect.succeed(verifiedLedger),
          readEpochKey: () =>
            Effect.succeed(e2eeProtocol.Bytes.epochKey(epoch0).success),
        });
        return yield* binding.open({
          context: streamsUpdateContext,
          header: iosSealedStream.header,
          sealed: iosSealedStream.sealed,
          additionalData: streamAad,
        });
      }),
    ),
  );
  assert.deepEqual(desktopOpenedFromIos, iosPayload);

  // 5. iOS seals a document frame via sealDocumentFrame -> Desktop opens via raw upstream openDocument; tampering fails closed.
  const docBytes = new TextEncoder().encode('secret-document-bytes');
  const sealedDoc = await sealDocumentFrame(session, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    plaintext: docBytes,
  });
  const openedDoc = await openDocumentFrame(session, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    frame: sealedDoc,
  });
  assert.deepEqual(openedDoc.plaintext, docBytes);
  assert.equal(openedDoc.signerDeviceId, deviceIdHex);

  const tampered = new Uint8Array(sealedDoc);
  tampered[tampered.length - 1] ^= 0xff;
  await assert.rejects(() =>
    openDocumentFrame(session, workspaceId, {
      resource: `${workspaceId}:meta`,
      purpose: 'flock-update',
      frame: tampered,
    }),
  );

  // 6. iOS signs Execution Intent v2 -> Desktop/Web verifies via raw upstream e2eeProtocol.verifyExecutionIntent.
  const contentDigest = computeContentDigestHex('run task on machine-1');
  const encodedIntent = await signWorkspaceExecutionIntent(session, {
    workspaceId,
    targetMachineId: 'machine-1',
    scope: 'session:sess-interop',
    messageId: 'msg-1',
    contentDigest,
  });
  assert.match(encodedIntent, e2eeExecutionIntent.E2EE_INTENT_RECORD_PATTERN);
  assert.equal(encodedIntent.length, 227);

  const verifiedByDesktop = await verifyWorkspaceExecutionIntent(
    encodedIntent,
    {
      genesisHash,
      workspaceId,
      targetMachineId: 'machine-1',
      scope: 'session:sess-interop',
      messageId: 'msg-1',
      contentDigest,
      signingPublicKey: bundle.signingPublicKey,
    },
  );
  assert.equal(verifiedByDesktop, true);

  // Wrong target machine fails verification.
  const wrongMachine = await verifyWorkspaceExecutionIntent(encodedIntent, {
    genesisHash,
    workspaceId,
    targetMachineId: 'machine-evil',
    scope: 'session:sess-interop',
    messageId: 'msg-1',
    contentDigest,
    signingPublicKey: bundle.signingPublicKey,
  });
  assert.equal(wrongMachine, false);
});

test('KEK-sealed custody fails closed on tampered slot and distinct 3-seed triad rejects reused seeds', async () => {
  const { bridge, slots } = makeInMemoryCustodyBridge();
  const s1 = new Uint8Array(32).fill(1);
  const s2 = new Uint8Array(32).fill(2);
  const s3 = new Uint8Array(32).fill(3);

  assert.throws(
    () =>
      assertDistinctDeviceSeeds({
        signatureSeed: s1,
        encryptionSeed: s1,
        transportSeed: s3,
      }),
    /e2ee_reused_device_seed/,
  );

  await sealCustodySlot(bridge, 'u1', 'ws-1', {
    v: 2,
    workspaceId: 'ws-1',
    genesisHash: 'aa'.repeat(32),
    deviceId: 'bb'.repeat(32),
    safetyNumber: '00000 00000',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: 'aa'.repeat(32),
    signatureSeedBase64: bytesToBase64(s1),
    encryptionSeedBase64: bytesToBase64(s2),
    transportSeedBase64: bytesToBase64(s3),
    epochKeysBase64: {},
  });

  const roundTrip = await openCustodySlot(bridge, 'u1', 'ws-1');
  assert.equal(roundTrip?.workspaceId, 'ws-1');

  // Tamper stored ciphertext -> fails closed.
  const key = 'u1:ws-1:device.sealed.v2';
  const bytes = base64ToBytes(slots.get(key));
  bytes[bytes.length - 1] ^= 0x01;
  slots.set(key, bytesToBase64(bytes));
  await assert.rejects(() => openCustodySlot(bridge, 'u1', 'ws-1'));
});

async function makeSqliteSession() {
  const fx = await createRealUpstreamWorkspaceFixture();
  const { bridge } = makeInMemoryCustodyBridge();
  const session = new E2eeSessionController(bridge);
  session.installUnlockedMaterial({
    workspaceId: 'ws-sql',
    accountId: 'user-1',
    genesisHash: fx.genesisHash,
    deviceId: fx.deviceIdHex,
    safetyNumber: '11111 22222',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: fx.genesisHash,
    seeds: {
      signatureSeed: new Uint8Array(fx.seeds.signatureSeed),
      encryptionSeed: new Uint8Array(fx.seeds.encryptionSeed),
      transportSeed: new Uint8Array(fx.seeds.transportSeed),
    },
    verifiedLedger: fx.verifiedLedger,
    epochKeys: new Map([[0, new Uint8Array(fx.epoch0)]]),
  });
  return session;
}

test('opening a stream frame never reads the signing seed, sealing still signs', async () => {
  const session = await makeSqliteSession();
  const { seeds } = session.requireUnlocked('ws-sql');
  const signatureSeed = seeds.signatureSeed;
  let reads = 0;
  Object.defineProperty(seeds, 'signatureSeed', {
    get: () => {
      reads += 1;
      return signatureSeed;
    },
  });
  const { provider } = createStreamsPayloadProtectionResolver(
    session,
    'ws-sql',
  )({ kind: 'meta' }).config;
  const additionalData = new TextEncoder().encode('aad');
  for (const context of [
    { kind: 'update_batch' },
    { kind: 'snapshot', continuationOffset: '7' },
  ].map((kind) => ({
    protocol: 'loro-streams-crdt-payload-protection',
    version: 2,
    ...kind,
  }))) {
    reads = 0;
    const frame = await provider.seal({
      context,
      plaintext: new TextEncoder().encode('catalog row'),
      additionalData: () => additionalData,
    });
    assert.ok(reads > 0, 'sealing signs with the device key');

    // Deriving the signer costs far more than opening; a replay opens thousands of frames.
    reads = 0;
    const opened = await provider.open({ context, ...frame, additionalData });
    assert.equal(new TextDecoder().decode(opened), 'catalog row');
    assert.equal(reads, 0);

    const tampered = new Uint8Array(frame.sealed);
    tampered[tampered.length - 1] ^= 1;
    await assert.rejects(
      provider.open({ context, ...frame, sealed: tampered, additionalData }),
      { code: 'bad-content-signature' },
    );
  }
});

test('createCiphertextRepoStorageCall persists real upstream 0.21 ciphertext frames to RepoSqliteStore', async () => {
  const session = await makeSqliteSession();
  const persisted = new Map();
  const wrapped = createCiphertextRepoStorageCall(
    session,
    'ws-sql',
    async (params) => {
      if (params.operation === 'saveDocSnapshot') {
        persisted.set(params.docId, params.snapshot);
        return { ok: true };
      }
      if (params.operation === 'loadDoc') {
        return { ok: true, snapshot: persisted.get(params.docId), updates: [] };
      }
      return { ok: true };
    },
  );

  const secretPlaintext = 'top-secret-transcript-content';
  const plaintextB64 = bytesToBase64(new TextEncoder().encode(secretPlaintext));
  await wrapped({
    operation: 'saveDocSnapshot',
    accountId: 'user-1',
    workspaceId: 'ws-sql',
    docId: 'session-s1',
    snapshot: plaintextB64,
  });

  const storedB64 = persisted.get('session-s1');
  assert.ok(storedB64);
  assert.notEqual(storedB64, plaintextB64);
  const storedRaw = base64ToBytes(storedB64);
  assert.equal(
    Buffer.from(storedRaw).toString('utf8').includes(secretPlaintext),
    false,
  );
  // Real upstream 0.21 content frame, never custom "LDE2".
  assert.notEqual(
    Buffer.from(storedRaw.subarray(0, 4)).toString('ascii'),
    'LDE2',
  );

  const loaded = await wrapped({
    operation: 'loadDoc',
    accountId: 'user-1',
    workspaceId: 'ws-sql',
    docId: 'session-s1',
  });
  assert.equal(loaded.snapshot, plaintextB64);
});

test('large encrypted history crosses native pages as ciphertext and opens only complete frames', async () => {
  const { withSessionDocTransfers } =
    await import('../../../../packages/cloud-runtime/src/runtime/session-doc-transfer.ts');
  const session = await makeSqliteSession();
  const scope = { workspaceId: 'ws-sql', accountId: 'user-1' };
  const docId = 'session-long';
  const marker = 'private-history-marker';
  const plaintext = Buffer.from(marker.repeat(52000)).toString('base64');
  const chunks = [];
  const call = createCiphertextRepoStorageCall(
    session,
    scope.workspaceId,
    withSessionDocTransfers(async (request) => {
      switch (request.operation) {
        case 'stageDocChunk':
          assert.equal(
            Buffer.from(request.data, 'base64').includes(marker),
            false,
          );
          chunks.push(request);
          return {};
        case 'saveMany':
          assert.equal(chunks.length, 2);
          assert.ok(
            chunks.every(
              (c) => c.transferId === request.payloads[0].transferId,
            ),
          );
          assert.equal(request.payloads[0].data, '');
          return {};
        case 'loadDoc':
          return request.page
            ? { updates: [{ id: 1, data: chunks[1].data }] }
            : {
                updates: [{ id: 1, data: chunks[0].data }],
                nextPage: {
                  firstId: 1,
                  lastId: 1,
                  rowId: 1,
                  offset: 768 * 1024,
                },
              };
        default:
          assert.fail(request.operation);
      }
    }),
  );
  await call({
    ...scope,
    operation: 'saveMany',
    payloads: [{ type: 'doc-update', docId, data: plaintext }],
  });
  const read = () => call({ ...scope, docId, operation: 'loadDoc' });
  assert.deepEqual((await read()).updates, [{ id: 1, data: plaintext }]);
  await assert.rejects(call({ ...chunks[0], data: plaintext }));
  assert.equal(chunks.length, 2);
});

test('encrypted Machine RPC request/response round-trips with upstream primitives', async () => {
  const fx = await createRealUpstreamWorkspaceFixture();
  const { bridge } = makeInMemoryCustodyBridge();
  const session = new E2eeSessionController(bridge);
  session.installUnlockedMaterial({
    workspaceId: 'ws-rpc',
    accountId: 'user-1',
    genesisHash: fx.genesisHash,
    deviceId: fx.deviceIdHex,
    safetyNumber: '11111 22222',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: fx.genesisHash,
    seeds: {
      signatureSeed: new Uint8Array(fx.seeds.signatureSeed),
      encryptionSeed: new Uint8Array(fx.seeds.encryptionSeed),
      transportSeed: new Uint8Array(fx.seeds.transportSeed),
    },
    verifiedLedger: fx.verifiedLedger,
    epochKeys: new Map([[0, new Uint8Array(fx.epoch0)]]),
  });

  const rpcResource = 'ws-rpc:rpc:machine-1';
  const reqBytes = new TextEncoder().encode(
    JSON.stringify({ method: 'session/fork', id: '1' }),
  );
  const sealedReq = await sealEncryptedRpcRequest(session, 'ws-rpc', {
    resource: rpcResource,
    plaintext: reqBytes,
  });

  // Upstream machine opens request and seals response.
  const openedReq = await Effect.runPromise(
    fx.upstream.e2eeProtocol.openRpcRequestContent({
      scope: { genesis: fx.genesisHash, epoch: 0, resource: rpcResource },
      epochKey: fx.upstream.e2eeProtocol.Bytes.epochKey(fx.epoch0).success,
      expectedSigner: {
        deviceId: fx.deviceIdHex,
        signingPublicKey: fx.bundle.signingPublicKey,
      },
      frame: sealedReq,
    }),
  );
  assert.deepEqual(openedReq, reqBytes);

  const respBytes = new TextEncoder().encode(JSON.stringify({ ok: true }));
  const sealedResp = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* fx.upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: fx.seeds.signatureSeed,
          encryptionPublicKey: fx.bundle.encryptionPublicKey,
          transportPublicKey: fx.bundle.transportPublicKey,
        });
        return yield* fx.upstream.e2eeProtocol.sealRpcResponseContent({
          scope: { genesis: fx.genesisHash, epoch: 0, resource: rpcResource },
          epochKey: fx.upstream.e2eeProtocol.Bytes.epochKey(fx.epoch0).success,
          signer,
          plaintext: respBytes,
        });
      }),
    ),
  );

  const openedResp = await openEncryptedRpcResponse(session, 'ws-rpc', {
    resource: rpcResource,
    expectedSigner: {
      deviceId: fx.deviceIdHex,
      signingPublicKey: fx.bundle.signingPublicKey,
    },
    frame: sealedResp,
  });
  assert.deepEqual(openedResp, respBytes);
});

test('readEncryptedSnapshot enforces identity encoding, length, and manifest CBOR validation', async () => {
  const { bridge } = makeInMemoryCustodyBridge();
  const session = new E2eeSessionController(bridge);
  const chunkBytes = new Uint8Array([1, 2, 3, 4]);

  const okChunk = await readEncryptedSnapshot(
    session,
    async () => ({
      ok: true,
      bodyBase64: bytesToBase64(chunkBytes),
      contentLength: 4,
      contentEncoding: 'identity',
    }),
    {
      workspaceId: 'ws-snap',
      stateDigest: 'aa'.repeat(32),
      target: 'chunk',
      chunkIndex: 0,
    },
  );
  assert.deepEqual(okChunk, chunkBytes);

  await assert.rejects(
    () =>
      readEncryptedSnapshot(
        session,
        async () => ({
          ok: true,
          bodyBase64: bytesToBase64(chunkBytes),
          contentLength: 4,
          contentEncoding: 'gzip',
        }),
        {
          workspaceId: 'ws-snap',
          stateDigest: 'aa'.repeat(32),
          target: 'chunk',
          chunkIndex: 0,
        },
      ),
    /e2ee_snapshot_encoded/,
  );

  // Invalid manifest CBOR fails closed.
  await assert.rejects(
    () =>
      readEncryptedSnapshot(
        session,
        async () => ({
          ok: true,
          bodyBase64: bytesToBase64(new Uint8Array([0xff, 0x00])),
          contentLength: 2,
          contentEncoding: 'identity',
        }),
        {
          workspaceId: 'ws-snap',
          stateDigest: 'aa'.repeat(32),
          target: 'manifest',
        },
      ),
    /e2ee_snapshot_manifest_invalid/,
  );
});

test('encrypted attachment host delegation validates manifest and strips secrets', async () => {
  const fx = await createRealUpstreamWorkspaceFixture();
  const { bridge } = makeInMemoryCustodyBridge();
  const session = new E2eeSessionController(bridge);
  session.installUnlockedMaterial({
    workspaceId: 'ws-att',
    accountId: 'user-1',
    genesisHash: fx.genesisHash,
    deviceId: fx.deviceIdHex,
    safetyNumber: '11111 22222',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: fx.genesisHash,
    seeds: {
      signatureSeed: new Uint8Array(fx.seeds.signatureSeed),
      encryptionSeed: new Uint8Array(fx.seeds.encryptionSeed),
      transportSeed: new Uint8Array(fx.seeds.transportSeed),
    },
    verifiedLedger: fx.verifiedLedger,
    epochKeys: new Map([[0, new Uint8Array(fx.epoch0)]]),
  });

  const validManifest = {
    v: 1,
    key: 'aa'.repeat(32),
    resourceId: 'bb'.repeat(16),
    kind: 'image',
    sizeBytes: 128,
    fileName: 'photo.png',
    mimeType: 'image/png',
    parts: ['obj_123456'],
  };

  const uploaded = await uploadEncryptedAttachmentViaHost(
    session,
    async () => ({
      manifest: validManifest,
      sha256: 'cc'.repeat(32),
    }),
    {
      workspaceId: 'ws-att',
      sessionId: 'sess-1',
      localUri: 'file:///tmp/photo.png',
      kind: 'image',
      fileName: 'photo.png',
      mimeType: 'image/png',
    },
  );
  assert.deepEqual(uploaded.manifest, validManifest);

  const downloaded = await downloadEncryptedAttachmentViaHost(
    session,
    async () => ({ localUri: 'file:///tmp/decrypted.png' }),
    {
      workspaceId: 'ws-att',
      sessionId: 'sess-1',
      kind: 'image',
      objectId: 'obj_123456',
      manifest: validManifest,
    },
  );
  assert.equal(downloaded.localUri, 'file:///tmp/decrypted.png');

  const copy = {
    type: 'image',
    imageId: 'obj_123456',
    encryption: validManifest,
  };
  await stripAttachmentSecrets(copy);
  assert.equal('encryption' in copy, false);
});

test('project.ts and edit-session.ts preserve encryption manifest on image, image_group, file, queued, and edit attachments', async () => {
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/project.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
  });
  const { projectSession } = await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );

  const fileManifest = {
    v: 1,
    key: 'aa'.repeat(32),
    resourceId: 'bb'.repeat(16),
    kind: 'file',
    sizeBytes: 2048,
    fileName: 'secret.pdf',
    mimeType: 'application/pdf',
    parts: ['part_file_0'],
  };
  const imageManifest = {
    v: 1,
    key: 'cc'.repeat(32),
    resourceId: 'dd'.repeat(16),
    kind: 'image',
    sizeBytes: 4096,
    fileName: 'secret.png',
    mimeType: 'image/png',
    parts: ['part_img_0'],
  };

  const doc = new LoroDoc();
  const entries = doc.getList('history');
  entries.push({
    id: 'turn-user-1',
    role: 'user',
    status: 'completed',
    items: [
      {
        id: 'item-file-1',
        type: 'file',
        fileId: 'part_file_0',
        fileName: 'secret.pdf',
        mimeType: 'application/pdf',
        sizeBytes: 2048,
        transport: 'r2',
        encryption: fileManifest,
      },
      {
        id: 'item-img-1',
        type: 'image',
        imageId: 'part_img_0',
        fileName: 'secret.png',
        mimeType: 'image/png',
        sizeBytes: 4096,
        width: 800,
        height: 600,
        transport: 'r2',
        encryption: imageManifest,
      },
      {
        id: 'item-group-1',
        type: 'image_group',
        images: [
          {
            imageId: 'part_img_0',
            fileName: 'secret.png',
            width: 800,
            height: 600,
            encryption: imageManifest,
          },
        ],
      },
    ],
  });
  const queue = doc.getMovableList('mq');
  queue.push({
    id: 'q-1',
    userTurnId: 'q-1',
    task: 'follow up',
    acpSessionConfig: {
      inputBlocks: [
        { type: 'text', text: 'follow up' },
        {
          type: 'file',
          fileId: 'part_file_0',
          fileName: 'secret.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 2048,
          transport: 'r2',
          encryption: fileManifest,
        },
        {
          type: 'image',
          imageId: 'part_img_0',
          fileName: 'secret.png',
          mimeType: 'image/png',
          sizeBytes: 4096,
          width: 800,
          height: 600,
          encryption: imageManifest,
        },
      ],
    },
  });
  doc.commit();

  const projected = projectSession(doc, 'sess-enc-1', 'live');
  const entry = projected.entries.find((e) => e.id === 'turn-user-1');
  assert.ok(entry);
  const fileItem = entry.items.find((i) => i.type === 'file');
  assert.deepEqual(fileItem.file.encryption, fileManifest);
  const imgItem = entry.items.find((i) => i.type === 'image');
  assert.deepEqual(imgItem.image.encryption, imageManifest);
  const grpItem = entry.items.find((i) => i.type === 'image_group');
  assert.deepEqual(grpItem.images[0].encryption, imageManifest);

  const queued = projected.queuedMessages?.find((q) => q.id === 'q-1');
  assert.ok(queued);
  assert.equal(queued.attachments.length, 2);
  assert.deepEqual(queued.attachments[0].encryption, fileManifest);
  assert.deepEqual(queued.attachments[1].encryption, imageManifest);

  const editable = editAttachments({
    id: 'turn-user-1',
    role: 'user',
    items: [
      {
        type: 'file',
        fileId: 'part_file_0',
        fileName: 'secret.pdf',
        mimeType: 'application/pdf',
        sizeBytes: 2048,
        transport: 'r2',
        sha256: 'ee'.repeat(32),
        textPreview: false,
        uploadedAt: 1700000000000,
        encryption: fileManifest,
      },
      {
        type: 'image',
        imageId: 'part_img_0',
        fileName: 'secret.png',
        mimeType: 'image/png',
        sizeBytes: 4096,
        width: 800,
        height: 600,
        transport: 'r2',
        encryption: imageManifest,
      },
    ],
  });
  assert.equal(editable.length, 2);
  assert.deepEqual(editable[0].encryption, fileManifest);
  assert.deepEqual(editable[1].encryption, imageManifest);
});
