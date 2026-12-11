import assert from 'node:assert/strict';
import test from 'node:test';
import { Effect } from 'effect';
import {
  bytesToBase64,
  bytesToHex,
  E2eeSessionController,
  loadUpstreamE2ee,
  sealCustodySlot,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  computeContentDigestHex,
  openDocumentFrame,
  sealDocumentFrame,
  signWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';

function distinctSeeds(base) {
  return {
    signatureSeed: new Uint8Array(32).fill(base),
    encryptionSeed: new Uint8Array(32).fill(base + 1),
    transportSeed: new Uint8Array(32).fill(base + 2),
  };
}

async function makeSignedLedger(seeds, epoch0) {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const ks = e2eeProtocol.deriveDeviceKeySet(seeds);
  const { bundle, deviceId } = ks.success;
  const userId = e2eeProtocol.Bytes.userId(new Uint8Array(32).fill(7)).success;
  const membershipId = e2eeProtocol.Bytes.membershipId(
    new Uint8Array(16).fill(8),
  ).success;
  const { genesis, record, view } = await Effect.runPromise(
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
        return { genesis, record, view };
      }),
    ),
  );
  return {
    genesisHash: bytesToHex(genesis.toBytes()),
    deviceIdHex: bytesToHex(deviceId),
    recordHex: bytesToHex(record),
    verifiedLedger: view,
  };
}

test('plaintext workspace startup never instantiates PQ WASM', async () => {
  const origInstantiate = WebAssembly.instantiate;
  const origStreaming = WebAssembly.instantiateStreaming;
  let wasmCount = 0;
  WebAssembly.instantiate = (...args) => {
    wasmCount += 1;
    return origInstantiate.apply(WebAssembly, args);
  };
  WebAssembly.instantiateStreaming = (...args) => {
    wasmCount += 1;
    return origStreaming.apply(WebAssembly, args);
  };
  try {
    const events = [];
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({ ok: true }),
      emitState: (e) => events.push(e),
    });
    session.onScopeChange('ws-plain', 'user-1', 'plaintext');
    assert.equal(session.getStatus('ws-plain').state, 'plaintext');
    assert.equal(wasmCount, 0);
  } finally {
    WebAssembly.instantiate = origInstantiate;
    WebAssembly.instantiateStreaming = origStreaming;
  }
});

test('no-downgrade invariant blocks encrypted workspace from starting in plaintext and rejects genesis mismatch', () => {
  const session = new E2eeSessionController({
    custody: async () => ({ ok: true }),
    cloud: async () => ({ ok: true }),
    emitState: () => {},
  });
  const genesisA = 'aa'.repeat(32);
  const genesisB = 'bb'.repeat(32);
  session.onScopeChange('ws-sec', 'user-1', 'e2ee', genesisA);

  assert.throws(
    () => session.onScopeChange('ws-sec', 'user-1', 'plaintext'),
    /e2ee_downgrade_refused/,
  );
  assert.throws(
    () => session.onScopeChange('ws-sec', 'user-1', 'e2ee', genesisB),
    /e2ee_genesis_mismatch/,
  );
});

test('switching workspaces wipes all 3 device seeds + epoch keys and isolates single-workspace halts', async () => {
  const events = [];
  const session = new E2eeSessionController({
    custody: async () => ({ ok: true }),
    cloud: async () => ({ ok: true }),
    emitState: (e) => events.push(e),
  });

  const seedsA = distinctSeeds(0x20);
  const keyA = new Uint8Array(32).fill(0x3c);
  session.installUnlockedMaterial({
    workspaceId: 'ws-a',
    accountId: 'user-1',
    genesisHash: '11'.repeat(32),
    deviceId: '22'.repeat(32),
    safetyNumber: '11111 22222',
    epoch: 1,
    ledgerPosition: 1,
    ledgerHead: '33'.repeat(32),
    seeds: seedsA,
    verifiedLedger: {},
    epochKeys: new Map([[1, keyA]]),
  });

  session.haltWorkspace('ws-a', 'revoked', 'e2ee_device_revoked');
  assert.equal(session.getStatus('ws-a').state, 'revoked');
  assert.equal(
    seedsA.signatureSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    seedsA.encryptionSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    seedsA.transportSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    keyA.every((b) => b === 0),
    true,
  );
  assert.throws(() => session.requireUnlocked('ws-a'), /e2ee_device_revoked/);

  // Healthy plaintext workspace unaffected.
  session.onScopeChange('ws-b', 'user-1', 'plaintext');
  assert.equal(session.getStatus('ws-b').state, 'plaintext');
  assert.equal(session.getStatus('ws-a').state, 'revoked');

  // Healthy encrypted workspace unaffected, then switching away wipes its 3 seeds.
  const seedsC = distinctSeeds(0x40);
  const keyC = new Uint8Array(32).fill(0x88);
  session.installUnlockedMaterial({
    workspaceId: 'ws-c',
    accountId: 'user-1',
    genesisHash: '44'.repeat(32),
    deviceId: '55'.repeat(32),
    safetyNumber: '33333 44444',
    epoch: 2,
    ledgerPosition: 4,
    ledgerHead: '66'.repeat(32),
    seeds: seedsC,
    verifiedLedger: {},
    epochKeys: new Map([[2, keyC]]),
  });
  assert.equal(session.getStatus('ws-c').state, 'unlocked');
  session.onScopeChange('ws-b', 'user-1', 'plaintext');
  assert.equal(
    seedsC.signatureSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    seedsC.encryptionSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    seedsC.transportSeed.every((b) => b === 0),
    true,
  );
  assert.equal(
    keyC.every((b) => b === 0),
    true,
  );
});

test('activateWorkspace verifies signed ledger, detects unapproved/missing keys, and halts on revocation/upgrade', async () => {
  const seeds = distinctSeeds(0x50);
  const epoch0 = new Uint8Array(32).fill(0x66);
  const ledger = await makeSignedLedger(seeds, epoch0);
  const kek = new Uint8Array(32).fill(0xcd);
  const slots = new Map();

  let cloudHandler = async () => ({ ok: true });
  const bridge = {
    async custody(params) {
      if (params.operation === 'getOrCreateKek') {
        return { ok: true, keyBase64: bytesToBase64(kek) };
      }
      if (params.operation === 'writeSlot') {
        slots.set(params.workspaceId, params.dataBase64);
        return { ok: true };
      }
      if (params.operation === 'readSlot') {
        const dataBase64 = slots.get(params.workspaceId);
        return dataBase64 ? { ok: true, dataBase64 } : { ok: true };
      }
      return { ok: true };
    },
    cloud: (params) => cloudHandler(params),
    emitState: () => {},
  };

  // 1. Missing device slot -> locked.
  const session = new E2eeSessionController(bridge);
  const locked = await session.activateWorkspace('ws-1', 'u-1');
  assert.equal(locked.state, 'locked');
  assert.equal(locked.requiresRecovery, true);

  // 2. Valid KEK-sealed slot + valid signed ledger -> unlocked.
  await sealCustodySlot(bridge, 'u-1', 'ws-1', {
    v: 2,
    workspaceId: 'ws-1',
    genesisHash: ledger.genesisHash,
    deviceId: ledger.deviceIdHex,
    safetyNumber: '11111 22222',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: ledger.genesisHash,
    signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
    encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
    transportSeedBase64: bytesToBase64(seeds.transportSeed),
    epochKeysBase64: { 0: bytesToBase64(epoch0) },
  });
  cloudHandler = async (params) => {
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        value: {
          genesisHash: ledger.genesisHash,
          checkpoint: { headHash: ledger.genesisHash, length: 1 },
          recordsHex: [ledger.recordHex],
        },
      };
    }
    if (params.path === 'e2eeMailbox:fetch') {
      return { ok: true, value: { items: [], next: null } };
    }
    return { ok: false };
  };
  const unlocked = await session.activateWorkspace(
    'ws-1',
    'u-1',
    ledger.genesisHash,
  );
  assert.equal(unlocked.state, 'unlocked');
  assert.equal(unlocked.epoch, 0);

  // 3. Missing epoch key + empty mailbox -> awaiting_keys.
  await sealCustodySlot(bridge, 'u-1', 'ws-1', {
    v: 2,
    workspaceId: 'ws-1',
    genesisHash: ledger.genesisHash,
    deviceId: ledger.deviceIdHex,
    safetyNumber: '11111 22222',
    epoch: 0,
    ledgerPosition: 0,
    ledgerHead: ledger.genesisHash,
    signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
    encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
    transportSeedBase64: bytesToBase64(seeds.transportSeed),
    epochKeysBase64: {},
  });
  const awaitingKeys = await session.activateWorkspace(
    'ws-1',
    'u-1',
    ledger.genesisHash,
  );
  assert.equal(awaitingKeys.state, 'awaiting_keys');

  // 4. Server returns e2ee_upgrade_required -> upgrade_required.
  cloudHandler = async () => ({
    ok: false,
    errorCode: 'e2ee_upgrade_required',
  });
  const upgrade = await session.activateWorkspace(
    'ws-1',
    'u-1',
    ledger.genesisHash,
  );
  assert.equal(upgrade.state, 'upgrade_required');

  // 5. Server returns e2ee_device_revoked -> revoked.
  cloudHandler = async () => ({
    ok: false,
    errorCode: 'e2ee_device_revoked',
  });
  const revoked = await session.activateWorkspace(
    'ws-1',
    'u-1',
    ledger.genesisHash,
  );
  assert.equal(revoked.state, 'revoked');
});

test('iOS 16.4 WebKit compatibility: works without AbortSignal.any or URL.canParse', async () => {
  const origAbortAny = AbortSignal.any;
  const origCanParse = URL.canParse;
  try {
    // @ts-expect-error simulate Safari 16.4
    AbortSignal.any = undefined;
    // @ts-expect-error simulate Safari 16.4
    URL.canParse = undefined;

    const seeds = distinctSeeds(0x70);
    const epoch0 = new Uint8Array(32).fill(0x99);
    const ledger = await makeSignedLedger(seeds, epoch0);
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({ ok: true }),
      emitState: () => {},
    });
    session.installUnlockedMaterial({
      workspaceId: 'ws-164',
      accountId: 'user-1',
      genesisHash: ledger.genesisHash,
      deviceId: ledger.deviceIdHex,
      safetyNumber: '12345 67890',
      epoch: 0,
      ledgerPosition: 0,
      ledgerHead: ledger.genesisHash,
      seeds,
      verifiedLedger: ledger.verifiedLedger,
      epochKeys: new Map([[0, epoch0]]),
    });

    const msg = new TextEncoder().encode('safari-16.4-compat');
    const sealed = await sealDocumentFrame(session, 'ws-164', {
      resource: 'ws-164:s:s1',
      purpose: 'doc-update',
      plaintext: msg,
    });
    const opened = await openDocumentFrame(session, 'ws-164', {
      resource: 'ws-164:s:s1',
      purpose: 'doc-update',
      frame: sealed,
    });
    assert.deepEqual(opened.plaintext, msg);

    const intent = await signWorkspaceExecutionIntent(session, {
      workspaceId: 'ws-164',
      targetMachineId: 'machine-164',
      scope: 'session:s1',
      messageId: 'm1',
      contentDigest: computeContentDigestHex('safari-16.4'),
    });
    assert.equal(intent.length, 227);
  } finally {
    AbortSignal.any = origAbortAny;
    URL.canParse = origCanParse;
  }
});
