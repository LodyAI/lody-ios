import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { requireRotation } from './e2ee-rotation-helper.mjs';
import { Effect } from 'effect';
import {
  createE2eeManagementController,
  projectLedgerHistoryRecords,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createRuntimeMemberHandlers } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  bytesToBase64,
  bytesToHex,
  E2eeSessionController,
  hexToBytes,
  loadUpstreamE2ee,
  openCustodySlot,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

function loadSwiftE2eeCloudAllowlist() {
  const swift = readFileSync(
    new URL(
      '../../../../packages/LodyKit/Sources/LodyKit/Cloud/E2EECloud.swift',
      import.meta.url,
    ),
    'utf8',
  );
  const allowlist = {
    query: new Set(),
    mutation: new Set(),
    action: new Set(),
  };
  for (const kind of ['query', 'mutation', 'action']) {
    const rx = new RegExp(`"${kind}":\\s*\\[([\\s\\S]*?)\\]`, 'm');
    const match = swift.match(rx);
    assert.ok(match, `Missing ${kind} allowlist in E2EECloud.swift`);
    for (const item of match[1].matchAll(/"([^"]+)"/g)) {
      allowlist[kind].add(item[1]);
    }
  }
  return allowlist;
}

const SWIFT_ALLOWLIST = loadSwiftE2eeCloudAllowlist();

function makeHarness(cloudImpl) {
  const kek = new Uint8Array(32).fill(0x7a);
  const slots = new Map();
  const cloudCalls = [];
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
    async cloud(params) {
      if (params.transport === 'convex') {
        const allowed = SWIFT_ALLOWLIST[params.kind]?.has(params.path) === true;
        if (!allowed) {
          throw new Error(
            `e2ee_path_not_allowed: ${params.kind} ${params.path} is not in E2EECloud.swift`,
          );
        }
      }
      cloudCalls.push(params);
      return cloudImpl(params);
    },
    emitState() {},
  };
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => 'k97pr6test00001',
  });
  const management = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => 'k97pr6test00001',
  });
  return { bridge, session, onboarding, management, slots, cloudCalls };
}

test('all 14 e2ee* runtimeCalls have real handlers wired (zero e2ee_not_implemented)', () => {
  const { session, bridge, onboarding, management } = makeHarness(async () => ({
    ok: true,
  }));
  const memberHandlers = createRuntimeMemberHandlers({
    channel: { request: async () => ({ ok: true }) },
    state: { userId: 'user-pr6', workspace: 'ws-1' },
    e2ee: session,
  });
  const merged = {
    ...onboarding.handlers,
    ...memberHandlers,
    ...management.handlers,
  };
  const requiredExtensions = [
    'e2eeCreateWorkspace',
    'e2eePairStart',
    'e2eePairPoll',
    'e2eePairApprove',
    'e2eeMachineOffer',
    'e2eeInviteCreate',
    'e2eeInviteJoin',
    'e2eeInviteListPending',
    'e2eeInviteDecide',
    'e2eeManageList',
    'e2eeLedgerHistory',
    'e2eeManageAction',
    'e2eeRecovery',
    'e2eeReplaceCheckpoint',
  ];
  for (const name of requiredExtensions) {
    assert.equal(
      typeof merged[name],
      'function',
      `Missing real handler for ${name}`,
    );
  }
  assert.ok(bridge);
});

test('e2eeManageList, Tag 7 manual rotation, and Tag 12 atomic device revocation + rotation pass upstream ledger verification', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const recordsHex = [];
  let genesisHash = '';

  const { session, onboarding, management, bridge } = makeHarness(
    async (params) => {
      if (params.path === 'e2eeWorkspaces:create') {
        genesisHash = bytesToHex(
          e2eeProtocol
            .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
            .toBytes(),
        );
        recordsHex.push(params.args.genesisRecordHex);
        return { ok: true, value: { workspaceId: 'ws-mgmt-1' } };
      }
      if (params.path === 'e2eeWorkspaces:memberProfiles') {
        return {
          ok: true,
          value: {
            workspaceId: 'ws-mgmt-1',
            profiles: [
              {
                cryptoUserId: bytesToHex(
                  e2eeProtocol
                    .accountUserId('k97pr6test00001')
                    .success.toBytes(),
                ),
                name: 'Alice Owner',
                image: null,
              },
            ],
          },
        };
      }
      if (params.path === 'e2eeEpochStaging:stageGroup') {
        return { ok: true, value: { ok: true, group: params.args.group } };
      }
      if (params.path === 'e2eeWorkspaces:appendRecord') {
        recordsHex.push(params.args.recordHex);
        return {
          ok: true,
          value: { status: 'committed', recordHash: '0'.repeat(64) },
        };
      }
      return { ok: true, value: {} };
    },
  );

  // 1. Create workspace (epoch 0).
  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Mgmt Vault',
    recoveryPassword: 'strong-passphrase-123',
  });
  const wsId = created.workspaceId;

  const listed0 = await management.handlers.e2eeManageList({
    workspaceId: wsId,
  });
  assert.equal(listed0.epoch, 0);
  assert.equal(listed0.ownDeviceId, created.deviceId);
  assert.equal(listed0.devices.length, 1);
  assert.equal(listed0.devices[0].isCurrent, true);
  assert.equal(listed0.devices[0].revoked, false);

  // 2. Manual epoch rotation (Tag 7): epoch 0 -> 1.
  await requireRotation(session, bridge, wsId);
  const rotated = await management.handlers.e2eeManageAction({
    workspaceId: wsId,
    action: 'rotate_epoch',
  });
  assert.equal(rotated.ok, true);
  assert.equal(rotated.epoch, 1);
  assert.equal(rotated.status, 'epoch_rotated');
  // genesis + capabilities prefix + admit and revoke + Tag 7 publishEpoch
  assert.equal(recordsHex.length, 5);

  // Decode the appended record with upstream `decodeRecord` and verify it's Tag 7 `publishEpoch`.
  const decodedRot = e2eeProtocol.decodeRecord(
    hexToBytes(recordsHex[recordsHex.length - 1]),
  );
  assert.equal(decodedRot._tag, 'Success');
  assert.equal(decodedRot.success.body.operation.type, 'publishEpoch');

  // Verify custody slot now holds both epoch 0 and epoch 1 keys.
  const slot = await openCustodySlot(bridge, 'k97pr6test00001', wsId);
  assert.equal(slot?.epoch, 1);
  assert.ok(slot?.epochKeysBase64['0']);
  assert.ok(slot?.epochKeysBase64['1']);

  // 3. Admit a second device into the verified ledger, then atomically revoke + rotate via Tag 12!
  const material = session.requireUnlocked(wsId);
  const dev2Seeds = {
    signatureSeed: new Uint8Array(32).fill(0x91),
    encryptionSeed: new Uint8Array(32).fill(0x92),
    transportSeed: new Uint8Array(32).fill(0x93),
  };
  const dev2KeySet = e2eeProtocol.deriveDeviceKeySet(dev2Seeds).success;
  const dev2IdHex = bytesToHex(dev2KeySet.deviceId);
  const ownKeySet = e2eeProtocol.deriveDeviceKeySet(material.seeds).success;

  const admitPrepared = e2eeProtocol.prepareLedgerCommand(
    material.verifiedLedger,
    e2eeProtocol.Bytes.deviceId(ownKeySet.deviceId).success,
    {
      _tag: 'AdmitDevice',
      kind: 'personal',
      keyBundle: dev2KeySet.bundle,
      possessionDigest: e2eeProtocol.Bytes.possessionDigest(
        new Uint8Array(32).fill(0x42),
      ).success,
    },
  );
  assert.equal(admitPrepared._tag, 'Success');
  const { admitRecord, afterAdmitLedger, afterAdmitHead } =
    await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: material.seeds.signatureSeed,
            encryptionPublicKey: ownKeySet.bundle.encryptionPublicKey,
            transportPublicKey: ownKeySet.bundle.transportPublicKey,
          });
          const rec = yield* e2eeProtocol.signLedgerRecord(
            admitPrepared.success,
            signer,
          );
          const hash = e2eeProtocol.hashRecordBytes(rec);
          const view = yield* Effect.fromResult(
            e2eeProtocol.extendLedger(material.verifiedLedger, [rec], {
              head: hash,
              length: material.ledgerPosition + 2,
            }),
          );
          return {
            admitRecord: rec,
            afterAdmitLedger: view,
            afterAdmitHead: bytesToHex(hash.toBytes()),
          };
        }),
      ),
    );
  recordsHex.push(bytesToHex(admitRecord));
  material.verifiedLedger = afterAdmitLedger;
  material.ledgerPosition += 1;
  material.ledgerHead = afterAdmitHead;

  // Execute Tag 12 atomic revoke_device + epoch rotation (epoch 1 -> 2).
  const revoked = await management.handlers.e2eeManageAction({
    workspaceId: wsId,
    action: 'revoke_device',
    targetId: dev2IdHex,
  });
  assert.equal(revoked.ok, true);
  assert.equal(revoked.epoch, 2);
  assert.equal(revoked.status, 'device_revoked_and_rotated');

  const decodedTag12 = e2eeProtocol.decodeRecord(
    hexToBytes(recordsHex[recordsHex.length - 1]),
  );
  assert.equal(decodedTag12._tag, 'Success');
  assert.equal(
    decodedTag12.success.body.operation.type,
    'revokeDeviceAndPublishEpoch',
  );
  assert.equal(material.verifiedLedger.classifyDevice(dev2IdHex), 'revoked');
  assert.equal(
    material.verifiedLedger.classifyDevice(created.deviceId),
    'active',
  );
  assert.ok(genesisHash);
});

test('e2eeRecovery export, verify, wrong-password/tamper fail-closed, and full ledger-verified restore', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  let storedGenesisHash = '';
  const recordsHex = [];

  const { session, onboarding, management } = makeHarness(async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      storedGenesisHash = bytesToHex(
        e2eeProtocol
          .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
          .toBytes(),
      );
      recordsHex.push(params.args.genesisRecordHex);
      return { ok: true, value: { workspaceId: 'ws-rec-1' } };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        value: {
          genesisHash: storedGenesisHash,
          checkpoint: {
            headHash: storedGenesisHash,
            length: recordsHex.length,
          },
          recordsHex,
        },
      };
    }
    return { ok: true, value: {} };
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Recovery Vault',
    recoveryPassword: 'test-recovery-password',
  });

  // 1. Export encrypted recovery file.
  const exported = await management.handlers.e2eeRecovery({
    operation: 'export',
    workspaceId: created.workspaceId,
    password: 'my-secret-recovery-pass',
  });
  assert.equal(exported.ok, true);
  assert.ok(exported.bundleJson);
  assert.equal(exported.bundleJson.includes('signatureSeedBase64'), false);

  // 2. Wrong password fails closed.
  const wrongPass = await management.handlers.e2eeRecovery({
    operation: 'verify',
    bundleJson: exported.bundleJson,
    password: 'wrong-password',
  });
  assert.equal(wrongPass.ok, false);
  assert.equal(wrongPass.errorCode, 'e2ee_recovery_decrypt_failed');

  // 3. Tampered ciphertext fails closed.
  const parsed = JSON.parse(exported.bundleJson);
  const ctBytes = Buffer.from(parsed.cipher.ciphertextBase64, 'base64');
  ctBytes[ctBytes.length - 1] ^= 0x01;
  parsed.cipher.ciphertextBase64 = ctBytes.toString('base64');
  const tampered = await management.handlers.e2eeRecovery({
    operation: 'verify',
    bundleJson: JSON.stringify(parsed),
    password: 'my-secret-recovery-pass',
  });
  assert.equal(tampered.ok, false);
  assert.equal(tampered.errorCode, 'e2ee_recovery_decrypt_failed');

  // 4. Valid verify succeeds.
  const verified = await management.handlers.e2eeRecovery({
    operation: 'verify',
    bundleJson: exported.bundleJson,
    password: 'my-secret-recovery-pass',
  });
  assert.equal(verified.ok, true);
  assert.equal(verified.workspaceId, created.workspaceId);

  // 5. Wipe live session -> restore from encrypted bundle + signed ledger history -> unlocked!
  session.haltWorkspace(created.workspaceId, 'locked', 'simulated_wipe');
  assert.equal(session.getStatus(created.workspaceId).state, 'locked');

  const restored = await management.handlers.e2eeRecovery({
    operation: 'restore',
    workspaceId: created.workspaceId,
    bundleJson: exported.bundleJson,
    password: 'my-secret-recovery-pass',
  });
  assert.equal(restored.ok, true);
  assert.equal(session.getStatus(created.workspaceId).state, 'unlocked');
  assert.equal(
    session.requireUnlocked(created.workspaceId).deviceId,
    created.deviceId,
  );
});

test('recovery bundle handles decomposed Unicode (NFD) password round-trip and legacy raw-trim fallback', async () => {
  const nfdPassword = 'Cafe\u0301-password-123';
  const nfcPassword = nfdPassword.normalize('NFC');
  assert.notEqual(nfdPassword, nfcPassword);

  const recordsHex = [];
  let storedGenesisHash = '';
  const { onboarding, management, session } = makeHarness(async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      const upstream = await loadUpstreamE2ee();
      recordsHex.push(params.args.genesisRecordHex);
      storedGenesisHash = bytesToHex(
        upstream.e2eeProtocol
          .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
          .toBytes(),
      );
      return { ok: true, value: { workspaceId: 'ws-unicode-1' } };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        value: {
          genesisHash: storedGenesisHash,
          checkpoint: {
            headHash: storedGenesisHash,
            length: recordsHex.length,
          },
          recordsHex,
        },
      };
    }
    return { ok: true, value: {} };
  });

  // 1. Create workspace with NFD password; verify & restore work with both NFD and NFC.
  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Unicode Vault',
    recoveryPassword: nfdPassword,
  });
  for (const pwd of [nfdPassword, nfcPassword]) {
    const verified = await management.handlers.e2eeRecovery({
      operation: 'verify',
      bundleJson: created.recoveryBundleJson,
      password: pwd,
    });
    assert.equal(verified.ok, true);
    assert.equal(verified.workspaceId, created.workspaceId);
  }
  session.haltWorkspace(created.workspaceId, 'locked', 'simulated_wipe');
  const restored = await management.handlers.e2eeRecovery({
    operation: 'restore',
    workspaceId: created.workspaceId,
    bundleJson: created.recoveryBundleJson,
    password: nfdPassword,
  });
  assert.equal(restored.ok, true);
  assert.equal(session.getStatus(created.workspaceId).state, 'unlocked');

  // 2. Export with NFD password; verify works with both NFD and NFC.
  const exported = await management.handlers.e2eeRecovery({
    operation: 'export',
    workspaceId: created.workspaceId,
    password: nfdPassword,
  });
  assert.equal(exported.ok, true);
  for (const pwd of [nfdPassword, nfcPassword]) {
    const verified = await management.handlers.e2eeRecovery({
      operation: 'verify',
      bundleJson: exported.bundleJson,
      password: pwd,
    });
    assert.equal(verified.ok, true);
  }

  // 3. Legacy bundle encrypted with raw NFD bytes (pre-NFC normalization) still verifies.
  const legacyEnv = JSON.parse(created.recoveryBundleJson);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const iterations = 210_000;
  const legacyKeyMaterial = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(nfdPassword),
    'PBKDF2',
    false,
    ['deriveKey'],
  );
  const legacyWrapKey = await crypto.subtle.deriveKey(
    { name: 'PBKDF2', salt, iterations, hash: 'SHA-256' },
    legacyKeyMaterial,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt'],
  );
  const aad = new TextEncoder().encode(
    JSON.stringify([
      'lody-e2ee-recovery-file/v2',
      legacyEnv.workspaceId,
      legacyEnv.genesisHash,
      legacyEnv.deviceId,
    ]),
  );
  const legacyPlaintext = new TextEncoder().encode(
    JSON.stringify({
      workspaceId: legacyEnv.workspaceId,
      genesisHash: legacyEnv.genesisHash,
      deviceId: legacyEnv.deviceId,
    }),
  );
  const legacyCt = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv, additionalData: aad },
      legacyWrapKey,
      legacyPlaintext,
    ),
  );
  const legacyBundleJson = JSON.stringify({
    ...legacyEnv,
    kdf: {
      alg: 'PBKDF2-SHA256',
      iterations,
      saltBase64: Buffer.from(salt).toString('base64'),
    },
    cipher: {
      alg: 'AES-256-GCM',
      ivBase64: Buffer.from(iv).toString('base64'),
      ciphertextBase64: Buffer.from(legacyCt).toString('base64'),
    },
  });
  const legacyVerified = await management.handlers.e2eeRecovery({
    operation: 'verify',
    bundleJson: legacyBundleJson,
    password: nfdPassword,
  });
  assert.equal(legacyVerified.ok, true);
  assert.equal(legacyVerified.workspaceId, created.workspaceId);
});

test('e2eeLedgerHistory returns local records and verifies full audit from genesis without mutating local custody', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  let workspaceId = '';
  let genesisHash = '';
  let storedRecordsHex = [];
  let conflictMode = false;

  const { session, onboarding, management, slots } = makeHarness(
    async (params) => {
      if (params.path === 'e2eeWorkspaces:create') {
        workspaceId = 'ws-ledger-history-1';
        genesisHash = bytesToHex(
          e2eeProtocol
            .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
            .toBytes(),
        );
        storedRecordsHex = [params.args.genesisRecordHex];
        return { ok: true, value: { workspaceId, genesisHash } };
      }
      if (params.path === 'e2eeWorkspaces:memberProfiles') {
        return { ok: true, value: { workspaceId, profiles: [] } };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        const headHash = bytesToHex(
          e2eeProtocol
            .hashRecordBytes(hexToBytes(storedRecordsHex.at(-1)))
            .toBytes(),
        );
        return {
          ok: true,
          value: {
            workspaceId,
            genesisHash,
            checkpoint: {
              length: conflictMode
                ? storedRecordsHex.length + 1
                : storedRecordsHex.length,
              headHash,
            },
            recordsHex: storedRecordsHex,
            nextCursor: null,
          },
        };
      }
      return { ok: true, value: {} };
    },
  );

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Audit Test Workspace',
    recoveryPassword: 'audit-test-recovery-passphrase-2026',
  });
  assert.equal(created.workspaceId, workspaceId);

  const slotsBefore = new Map(slots);

  // Local mode reads without calling e2eeWorkspaces:history
  const local = await management.handlers.e2eeLedgerHistory({
    workspaceId,
    mode: 'local',
  });
  assert.equal(local.workspaceId, workspaceId);
  assert.equal(local.genesisHash, genesisHash);
  assert.equal(local.totalLength, 1);

  // Audit mode replays from genesis, verifies state digest, and leaves custody untouched
  const audited = await management.handlers.e2eeLedgerHistory({
    workspaceId,
    mode: 'audit',
  });
  assert.equal(audited.workspaceId, workspaceId);
  assert.equal(audited.totalLength, 1);
  assert.equal(audited.auditedFullHistory, true);
  assert.equal(audited.records.length, 1);
  assert.equal(audited.records[0].index, 0);
  assert.equal(audited.records[0].operationType, 'genesis');
  assert.equal(audited.records[0].hash, genesisHash);
  assert.deepEqual([...slots.entries()], [...slotsBefore.entries()]);

  // Server returning a conflicting checkpoint is rejected fail-closed
  conflictMode = true;
  await assert.rejects(
    () => management.handlers.e2eeLedgerHistory({ workspaceId, mode: 'audit' }),
    /e2ee_audit_endpoint_conflict/,
  );

  // Sparse recordPositions are preserved verbatim on projected records
  const material = session.requireUnlocked(workspaceId);
  const sparseProjected = projectLedgerHistoryRecords(upstream, {
    view: material.verifiedLedger,
    records: [hexToBytes(storedRecordsHex[0])],
    recordsHex: [storedRecordsHex[0]],
    recordPositions: [13],
    profiles: new Map(),
    notes: new Map(),
  });
  assert.equal(sparseProjected.length, 1);
  assert.equal(sparseProjected[0].index, 13);
});
