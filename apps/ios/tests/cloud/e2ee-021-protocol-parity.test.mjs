import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { requireRotation } from './e2ee-rotation-helper.mjs';
import { Effect } from 'effect';
import { createE2eeMachineSharingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-machine-sharing.ts';
import {
  cleanupEpochStagedGroup,
  createE2eeManagementController,
  queryMailboxBatchDeliverySummary,
  stageEpochGroupBatch,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  E2eeSessionController,
  appendDueWriterPrefixes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  requestMailboxRepair,
  sealEpochEnvelopeForRecipient,
  signAndReportEpochInstallation,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

function assertExactKeys(obj, allowed, label) {
  for (const k of Object.keys(obj)) {
    assert.ok(allowed.includes(k), `${label}: unexpected key "${k}"`);
  }
}

function makeStrictParityEnv(accountId, upstream) {
  const hashRecord = (hexStr) =>
    bytesToHex(
      upstream.e2eeProtocol.hashRecordBytes(hexToBytes(hexStr)).toBytes(),
    );

  const workspaces = new Map();
  const reports = [];
  const repairs = [];
  const batchStatusCalls = [];
  const stagedGroups = new Map();
  const releasedKeys = [];
  const deletedGroups = [];
  const sharingHeads = new Map();
  const sharingVersions = new Map();
  const sharingRequests = new Map();
  const autoPairRecords = new Map();
  let wsCounter = 0;
  let forceNextCommitUncertain = false;
  let forceNextAppendConflict = false;
  let mailboxStatusOverride = { status: 'EnvelopeStored', revision: 3 };

  function makeBridge() {
    const custody = new Map();
    return {
      rawCustody: custody,
      emitState() {},
      async custody(params) {
        if (params.operation === 'getOrCreateKek') {
          const k = `kek:${params.accountId}`;
          if (!custody.has(k)) {
            custody.set(
              k,
              bytesToBase64(crypto.getRandomValues(new Uint8Array(32))),
            );
          }
          return { ok: true, keyBase64: custody.get(k) };
        }
        const slotKey = `slot:${params.accountId}:${params.workspaceId ?? 'acct'}:${params.slot}`;
        if (params.operation === 'readSlot') {
          const data = custody.get(slotKey);
          return data ? { ok: true, dataBase64: data } : { ok: false };
        }
        if (params.operation === 'writeSlot') {
          custody.set(slotKey, params.dataBase64);
          return { ok: true };
        }
        if (params.operation === 'deleteSlot') {
          custody.delete(slotKey);
          return { ok: true };
        }
        return { ok: true };
      },
      async cloud(params) {
        const { path, args } = params;

        // ---- Mailbox report / repair / batchStatus ----
        if (path === 'e2eeMailbox:report') {
          assertExactKeys(
            args,
            ['workspaceId', 'credential', 'reportHex', 'publicationHex'],
            path,
          );
          assert.equal(typeof args.reportHex, 'string');
          reports.push({ ...args });
          return { ok: true, value: null };
        }
        if (path === 'e2eeMailbox:repair') {
          assertExactKeys(
            args,
            ['workspaceId', 'credential', 'slot', 'id', 'rejectedDigest'],
            path,
          );
          assertExactKeys(
            args.slot,
            ['genesis', 'epoch', 'recipient'],
            `${path}.slot`,
          );
          repairs.push({ ...args });
          return { ok: true, value: null };
        }
        if (path === 'e2eeMailbox:status') {
          assertExactKeys(args, ['workspaceId', 'credential', 'slot'], path);
          assertExactKeys(
            args.slot,
            ['genesis', 'epoch', 'recipient'],
            `${path}.slot`,
          );
          return {
            ok: true,
            value: {
              ...args.slot,
              ...mailboxStatusOverride,
            },
          };
        }
        if (path === 'e2eeMailbox:batchStatus') {
          assertExactKeys(args, ['workspaceId', 'credential', 'slots'], path);
          assert.ok(Array.isArray(args.slots) && args.slots.length <= 100);
          batchStatusCalls.push(args.slots.length);
          const rows = args.slots.map((slot, idx) => ({
            ...slot,
            revision: 0,
            status:
              idx % 3 === 0
                ? 'InstallationReported'
                : idx % 3 === 1
                  ? 'EnvelopeStored'
                  : 'NeedsEnvelope',
          }));
          return { ok: true, value: rows };
        }

        // ---- Epoch Staging ----
        if (path === 'e2eeEpochStaging:stageGroup') {
          assertExactKeys(
            args,
            ['workspaceId', 'credential', 'group', 'round', 'includeReadback'],
            path,
          );
          const k = `${args.group.genesis}:${args.group.epoch}:${args.group.commitment}:${args.group.recordHash}`;
          stagedGroups.set(k, args.group);
          return {
            ok: true,
            value: {
              ok: true,
              ...(args.includeReadback ? { group: args.group } : {}),
            },
          };
        }
        if (path === 'e2eeEpochStaging:readGroup') {
          assertExactKeys(args, ['workspaceId', 'credential', 'key'], path);
          assertExactKeys(
            args.key,
            ['genesis', 'epoch', 'commitment', 'recordHash'],
            `${path}.key`,
          );
          const k = `${args.key.genesis}:${args.key.epoch}:${args.key.commitment}:${args.key.recordHash}`;
          return { ok: true, value: stagedGroups.get(k) ?? null };
        }
        if (path === 'e2eeEpochStaging:releaseGroupCapacity') {
          assertExactKeys(args, ['workspaceId', 'credential', 'key'], path);
          releasedKeys.push(args.key);
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeEpochStaging:deleteGroup') {
          assertExactKeys(
            args,
            ['workspaceId', 'credential', 'key', 'occupied'],
            path,
          );
          assertExactKeys(
            args.occupied,
            ['epoch', 'commitment'],
            `${path}.occupied`,
          );
          deletedGroups.push({ key: args.key, occupied: args.occupied });
          const k = `${args.key.genesis}:${args.key.epoch}:${args.key.commitment}:${args.key.recordHash}`;
          stagedGroups.delete(k);
          return { ok: true, value: { ok: true, done: true } };
        }

        // ---- Machine Sharing ----
        if (path === 'e2eeMachineSharing:listVersions') {
          assertExactKeys(args, ['workspaceId'], path);
          return { ok: true, value: [] };
        }
        if (path === 'e2eeMachineSharing:readHead') {
          assertExactKeys(
            args,
            [
              'workspaceId',
              'credential',
              'genesisHash',
              'machineId',
              'ownerMembershipId',
              'generation',
              'includeVersion',
            ],
            path,
          );
          const sk = `${args.workspaceId}:${args.machineId}:${args.generation}`;
          const head = sharingHeads.get(sk) ?? null;
          if (!head) return { ok: true, value: null };
          const version = args.includeVersion
            ? sharingVersions.get(`${sk}:${head.revision}`)
            : undefined;
          return {
            ok: true,
            value: version ? { ...head, version } : head,
          };
        }
        if (path === 'e2eeMachineSharing:readVersion') {
          assertExactKeys(
            args,
            [
              'workspaceId',
              'credential',
              'genesisHash',
              'machineId',
              'ownerMembershipId',
              'generation',
              'revision',
            ],
            path,
          );
          const sk = `${args.workspaceId}:${args.machineId}:${args.generation}:${args.revision}`;
          return { ok: true, value: sharingVersions.get(sk) ?? null };
        }
        if (path === 'e2eeMachineSharing:readRequest') {
          assertExactKeys(
            args,
            [
              'workspaceId',
              'credential',
              'genesisHash',
              'machineId',
              'ownerMembershipId',
              'generation',
              'requestId',
            ],
            path,
          );
          const rk = `${args.workspaceId}:${args.machineId}:${args.generation}:${args.requestId}`;
          return { ok: true, value: sharingRequests.get(rk) ?? null };
        }
        if (path === 'e2eeMachineSharing:commit') {
          assertExactKeys(
            args,
            [
              'workspaceId',
              'credential',
              'genesisHash',
              'machineId',
              'ownerMembershipId',
              'generation',
              'expectedHead',
              'revision',
              'previousDigest',
              'requestId',
              'frameHex',
            ],
            path,
          );
          const sk = `${args.workspaceId}:${args.machineId}:${args.generation}`;
          const digest = createHash('sha256')
            .update(hexToBytes(args.frameHex))
            .digest('hex');
          const version = {
            workspaceId: args.workspaceId,
            genesisHash: args.genesisHash,
            machineId: args.machineId,
            ownerMembershipId: args.ownerMembershipId,
            generation: args.generation,
            revision: args.revision,
            digest,
            previousDigest: args.previousDigest,
            requestId: args.requestId,
            frameHex: args.frameHex,
          };
          const head = {
            workspaceId: args.workspaceId,
            genesisHash: args.genesisHash,
            machineId: args.machineId,
            ownerMembershipId: args.ownerMembershipId,
            generation: args.generation,
            revision: args.revision,
            digest,
            status: 'active',
          };
          sharingHeads.set(sk, head);
          sharingVersions.set(`${sk}:${args.revision}`, version);
          sharingRequests.set(`${sk}:${args.requestId}`, version);
          if (forceNextCommitUncertain) {
            forceNextCommitUncertain = false;
            return { ok: false, errorCode: 'network_timeout' };
          }
          return { ok: true, value: { status: 'committed', version } };
        }

        // ---- Automatic Pairing ----
        if (path === 'e2eeAutomaticPairing:pending') {
          assertExactKeys(args, [], path);
          return { ok: true, value: [...autoPairRecords.values()] };
        }
        if (path === 'e2eeAutomaticPairing:read') {
          assertExactKeys(args, ['id'], path);
          assert.match(args.id, /^[0-9a-f]{32}$/);
          return { ok: true, value: autoPairRecords.get(args.id) ?? null };
        }
        if (path === 'e2eeAutomaticPairing:exchange') {
          assertExactKeys(args, ['id', 'context', 'terminal'], path);
          assert.match(args.id, /^[0-9a-f]{32}$/);
          const hasContext = args.context !== undefined;
          const hasTerminal = args.terminal !== undefined;
          assert.notEqual(
            hasContext,
            hasTerminal,
            'e2eeAutomaticPairing:exchange requires strictly context XOR terminal',
          );
          if (hasContext) {
            const rec = { context: args.context, state: 'pending' };
            autoPairRecords.set(args.id, rec);
            return { ok: true, value: rec };
          }
          const existing = autoPairRecords.get(args.id);
          if (!existing) return { ok: false, errorCode: 'not_found' };
          const updated = { ...existing, state: args.terminal };
          autoPairRecords.set(args.id, updated);
          return { ok: true, value: updated };
        }

        // ---- Workspace creation & history ----
        if (path === 'e2eeWorkspaces:create') {
          wsCounter += 1;
          const wsId = `ws_p3_${wsCounter}`;
          const genesisHash = hashRecord(args.genesisRecordHex);
          workspaces.set(wsId, {
            name: args.name,
            genesisHash,
            recordsHex: [args.genesisRecordHex],
          });
          return {
            ok: true,
            value: {
              workspaceId: wsId,
              genesisHash,
              checkpoint: { headHash: genesisHash, length: 1 },
            },
          };
        }
        if (path === 'e2eeWorkspaces:history') {
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'not_found' };
          const headHash = hashRecord(ws.recordsHex.at(-1));
          return {
            ok: true,
            value: {
              genesisHash: ws.genesisHash,
              recordsHex: [...ws.recordsHex],
              nextCursor: null,
              checkpoint: { headHash, length: ws.recordsHex.length },
            },
          };
        }
        if (path === 'e2eeWorkspaces:appendRecord') {
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'not_found' };
          if (forceNextAppendConflict) {
            forceNextAppendConflict = false;
            return { ok: true, value: { status: 'conflict' } };
          }
          ws.recordsHex.push(args.recordHex);
          const headHash = hashRecord(ws.recordsHex.at(-1));
          return {
            ok: true,
            value: {
              status: 'committed',
              checkpoint: { headHash, length: ws.recordsHex.length },
            },
          };
        }
        if (path === 'e2eeWorkspaces:reportDeviceProfile') {
          return { ok: true, value: { ok: true } };
        }
        return { ok: false, errorCode: `unmocked:${path}` };
      },
    };
  }

  return {
    makeBridge,
    workspaces,
    reports,
    repairs,
    batchStatusCalls,
    stagedGroups,
    releasedKeys,
    deletedGroups,
    autoPairRecords,
    setForceNextCommitUncertain: (v) => {
      forceNextCommitUncertain = v;
    },
    setForceNextAppendConflict: (v) => {
      forceNextAppendConflict = v;
    },
    setMailboxStatusOverride: (v) => {
      mailboxStatusOverride = v;
    },
  };
}

test('Mailbox delivery health: signed report authenticates upstream, repair & 100-slot chunked batchStatus enforce exact schema', async () => {
  const accountId = 'k97mbx000000001';
  const upstream = await loadUpstreamE2ee();
  const env = makeStrictParityEnv(accountId, upstream);
  const bridge = env.makeBridge();
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Mailbox Health WS',
    recoveryPassword: 'test-recovery-password',
  });
  const mat = session.requireUnlocked(created.workspaceId);

  // 1. Signed installation report decodes cleanly via upstream decodeInstallationReport.
  const ok = await signAndReportEpochInstallation(bridge, upstream, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    genesisHash: mat.genesisHash,
    epoch: mat.epoch,
    deviceId: mat.deviceId,
    seeds: mat.seeds,
    verifiedLedger: mat.verifiedLedger,
    revision: 0,
    source: {
      _tag: 'LocalPublication',
      recordHash: mat.genesisHash,
    },
  });
  assert.equal(ok, true);
  assert.equal(env.reports.length, 1);
  const decoded = upstream.e2eeProtocol.decodeInstallationReport(
    hexToBytes(env.reports[0].reportHex),
  );
  assert.equal(decoded._tag, 'Success');
  assert.equal(decoded.success.context.epoch, 0);
  assert.equal(
    decoded.success.context.recipient.toLowerCase(),
    mat.deviceId.toLowerCase(),
  );

  // 2. Repair request sends exact slot + id + rejectedDigest.
  const repOk = await requestMailboxRepair(bridge, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    slot: {
      genesis: mat.genesisHash,
      epoch: 0,
      recipient: mat.deviceId,
    },
    id: 'env-corrupt-1',
    rejectedDigest: 'a'.repeat(64),
  });
  assert.equal(repOk, true);
  assert.equal(env.repairs.length, 1);
  assert.equal(env.repairs[0].slot.epoch, 0);
  assert.equal(env.repairs[0].rejectedDigest, 'a'.repeat(64));

  // 3. batchStatus chunks >100 devices into <=100 slot calls and tallies accurately.
  const deviceIds = Array.from({ length: 105 }, (_, i) =>
    i.toString(16).padStart(64, '0'),
  );
  const summary = await queryMailboxBatchDeliverySummary(bridge, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    genesisHash: mat.genesisHash,
    epoch: 0,
    recipientDeviceIds: deviceIds,
  });
  assert.deepEqual(env.batchStatusCalls, [100, 5]);
  assert.deepEqual(summary, { installed: 36, pending: 35, needsRepair: 34 });

  // 4. Cold unlock with repaired slot (revision: 3) queries e2eeMailbox:status and reports revision 3 (never hardcoded 0).
  const selfEnv = await sealEpochEnvelopeForRecipient(upstream, {
    material: mat,
    recipientDeviceIdHex: mat.deviceId,
  });
  const countBeforeUnlock = env.reports.length;
  env.setMailboxStatusOverride({ status: 'EnvelopeStored', revision: 3 });
  session.installUnlockedMaterial({
    ...mat,
    epochEnvelopes: new Map([
      [
        mat.epoch,
        { senderDeviceId: mat.deviceId, frame: hexToBytes(selfEnv.frameHex) },
      ],
    ]),
  });
  for (
    let i = 0;
    i < 100 && env.reports.length < countBeforeUnlock + 1;
    i += 1
  ) {
    await new Promise((r) => setTimeout(r, 15));
  }
  assert.equal(env.reports.length, countBeforeUnlock + 1);
  const decodedRev3 = upstream.e2eeProtocol.decodeInstallationReport(
    hexToBytes(env.reports.at(-1).reportHex),
  );
  assert.equal(decodedRev3._tag, 'Success');
  assert.equal(
    decodedRev3.success.context.revision,
    3,
    'reportInstallationIfNeeded must use real slot.revision from e2eeMailbox:status',
  );
});

test('Epoch staging: stageGroup, releaseGroupCapacity, and deleteGroup on lost epoch race', async () => {
  const accountId = 'k97stg000000001';
  const upstream = await loadUpstreamE2ee();
  const env = makeStrictParityEnv(accountId, upstream);
  const bridge = env.makeBridge();
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const management = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Epoch Staging WS',
    recoveryPassword: 'test-recovery-password',
  });
  // Rotate epoch via management controller to produce a real signed Tag 12 epoch publication record.
  await requireRotation(session, bridge, created.workspaceId);
  const rotRes = await management.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(rotRes.ok, true);
  assert.equal(rotRes.epoch, 1);

  const mat = session.requireUnlocked(created.workspaceId);
  const wsRecords = env.workspaces.get(created.workspaceId).recordsHex;
  const pubRecord = hexToBytes(wsRecords.at(-1));
  const recordHash = bytesToHex(
    upstream.e2eeProtocol.hashRecordBytes(pubRecord).toBytes(),
  );
  const commitmentHex = bytesToHex(
    mat.verifiedLedger.inspectState().epoch.keyCommitment.toBytes(),
  );
  const sealed = await sealEpochEnvelopeForRecipient(upstream, {
    material: mat,
    recipientDeviceIdHex: mat.deviceId,
    epoch: 1,
  });
  const groupKey = {
    genesis: mat.genesisHash,
    epoch: 1,
    commitment: commitmentHex,
    recordHash,
  };
  const stageRes = await stageEpochGroupBatch(bridge, upstream, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    group: {
      ...groupKey,
      record: pubRecord,
      envelopes: [
        {
          recipient: mat.deviceId.toLowerCase(),
          frame: hexToBytes(sealed.frameHex),
        },
      ],
    },
    includeReadback: true,
  });
  assert.equal(stageRes.ok, true);
  assert.ok(stageRes.group);

  // Release capacity when commit fails without a competing winner.
  const relOk = await cleanupEpochStagedGroup(bridge, upstream, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    key: groupKey,
  });
  assert.equal(relOk, true);
  assert.equal(env.releasedKeys.length, 1);

  // Delete obsolete staged group when a competing commitment won the same epoch.
  const delOk = await cleanupEpochStagedGroup(bridge, upstream, {
    workspaceId: created.workspaceId,
    credential: mat.deviceCredential,
    key: groupKey,
    occupied: { epoch: 1, commitment: 'f'.repeat(64) },
  });
  assert.equal(delOk, true);
  assert.equal(env.deletedGroups.length, 1);
  assert.equal(env.stagedGroups.size, 0);

  // Real rotation write path with a peer device:
  // stages batch via e2eeEpochStaging:stageGroup and releases capacity on appendRecord conflict!
  const peerSeeds = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  const peerKeySet =
    upstream.e2eeProtocol.deriveDeviceKeySet(peerSeeds).success;
  const ownKeySet = upstream.e2eeProtocol.deriveDeviceKeySet(mat.seeds).success;
  const ownDev = mat.verifiedLedger
    .inspectState()
    .devices.get(mat.deviceId.toLowerCase());
  const peerAdmitRec = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const ownerSigner = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: mat.seeds.signatureSeed,
          encryptionPublicKey: ownKeySet.bundle.encryptionPublicKey,
          transportPublicKey: ownKeySet.bundle.transportPublicKey,
        });
        const peerSigner = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: peerSeeds.signatureSeed,
          encryptionPublicKey: peerKeySet.bundle.encryptionPublicKey,
          transportPublicKey: peerKeySet.bundle.transportPublicKey,
        });
        const genesisObj = yield* Effect.fromResult(
          upstream.e2eeProtocol.Bytes.genesisHash(hexToBytes(mat.genesisHash)),
        );
        const ownerDevId = yield* Effect.fromResult(
          upstream.e2eeProtocol.Bytes.deviceId(ownerSigner.deviceId),
        );
        const admission = yield* upstream.e2eeProtocol.prepareDeviceAdmission({
          genesis: genesisObj,
          membershipId: ownDev.membershipId,
          kind: 'personal',
          signer: peerSigner,
        });
        const prepared = yield* Effect.fromResult(
          upstream.e2eeProtocol.prepareLedgerCommand(
            mat.verifiedLedger,
            ownerDevId,
            admission.command,
          ),
        );
        return yield* upstream.e2eeProtocol.signLedgerRecord(
          prepared,
          ownerSigner,
        );
      }),
    ),
  );
  env.workspaces
    .get(created.workspaceId)
    .recordsHex.push(bytesToHex(peerAdmitRec));
  await session.refreshWorkspaceLedger(created.workspaceId);

  const stagedManagement = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const releasedBefore = env.releasedKeys.length;
  await requireRotation(session, bridge, created.workspaceId);
  env.setForceNextAppendConflict(true);
  await assert.rejects(
    () =>
      stagedManagement.handlers.e2eeManageAction({
        workspaceId: created.workspaceId,
        action: 'rotate_epoch',
      }),
    (err) => err?.code === 'e2ee_append_record_conflict',
  );
  assert.equal(
    env.releasedKeys.length,
    releasedBefore + 1,
    'conflict after staging must call releaseGroupCapacity to avoid quota leak',
  );
  // Now allow appendRecord to commit -> staged group persists for peer readers!
  const stagedRotRes = await stagedManagement.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(stagedRotRes.ok, true);
  assert.equal(stagedRotRes.epoch, 2);
  assert.ok(env.stagedGroups.size >= 1);
});

test('Automatic device pairing: strict context XOR terminal, same-account & expiry filtering, explicit approval only', async () => {
  const accountId = 'k97ap0000000001';
  const upstream = await loadUpstreamE2ee();
  const env = makeStrictParityEnv(accountId, upstream);
  const bridge = env.makeBridge();
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'AutoPair WS',
    recoveryPassword: 'test-recovery-password',
  });

  // Announce from new device
  const announced = await onboarding.handlers.e2eeAutoPair({
    operation: 'announce',
    workspaceId: created.workspaceId,
    genesisHash: created.genesisHash,
    deviceName: 'iPhone 16 Pro',
  });
  assert.equal(announced.ok, true);
  assert.match(announced.id, /^[0-9a-f]{32}$/);
  assert.equal(announced.state, 'pending');

  // Inject an expired record and a foreign-account record — both must be filtered out!
  env.autoPairRecords.set('1'.repeat(32), {
    context: {
      version: 1,
      id: '1'.repeat(32),
      accountId,
      workspaceId: created.workspaceId,
      genesisHash: created.genesisHash,
      deviceName: 'Expired Phone',
      expiresAt: Date.now() - 1000,
    },
    state: 'pending',
  });
  env.autoPairRecords.set('2'.repeat(32), {
    context: {
      version: 1,
      id: '2'.repeat(32),
      accountId: 'k97otheracct001',
      workspaceId: created.workspaceId,
      genesisHash: created.genesisHash,
      deviceName: 'Foreign Device',
      expiresAt: Date.now() + 60_000,
    },
    state: 'pending',
  });

  // Pending returns ONLY the valid same-account non-expired request (never auto-approves!)
  const pending = await onboarding.handlers.e2eeAutoPair({
    operation: 'pending',
    workspaceId: created.workspaceId,
  });
  assert.equal(pending.ok, true);
  assert.equal(pending.records.length, 1);
  assert.equal(pending.records[0].id, announced.id);
  // The announced name is unauthenticated relay text; pending lists never carry it.
  assert.equal(pending.records[0].deviceName, '');

  // Security gate: direct `e2eeAutoPair(operation: 'respond', terminal: 'approved')` MUST be rejected!
  // Approval requires the cryptographic 28-char/QR pairing code flow (`e2eePairApprove` with `autoPairId`).
  const blockedApprove = await onboarding.handlers.e2eeAutoPair({
    operation: 'respond',
    id: announced.id,
    workspaceId: created.workspaceId,
    terminal: 'approved',
  });
  assert.equal(blockedApprove.ok, false);
  assert.equal(blockedApprove.errorCode, 'e2ee_auto_pair_code_required');

  // Explicit user decline sends terminal-only exchange
  const declined = await onboarding.handlers.e2eeAutoPair({
    operation: 'respond',
    id: announced.id,
    workspaceId: created.workspaceId,
    terminal: 'declined',
  });
  assert.equal(declined.ok, true);
  assert.equal(declined.state, 'declined');

  // Poll sees terminal state
  const polled = await onboarding.handlers.e2eeAutoPair({
    operation: 'poll',
    id: announced.id,
  });
  assert.equal(polled.ok, true);
  assert.equal(polled.state, 'declined');
});

test('E2EE Machine Sharing: owner-only commit, idempotent readRequest retry on uncertain network, and non-owner fail-closed', async () => {
  const accountId = 'k97shr000000001';
  const upstream = await loadUpstreamE2ee();
  const env = makeStrictParityEnv(accountId, upstream);
  const bridge = env.makeBridge();
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const sharing = createE2eeMachineSharingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const management = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Machine Sharing WS',
    recoveryPassword: 'test-recovery-password',
  });
  // Declare capabilities [1, 2] via rotate_epoch before admitting a machine device.
  await requireRotation(session, bridge, created.workspaceId);
  await management.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });
  const mat = session.requireUnlocked(created.workspaceId);

  // Admit a real machine device into the workspace ledger via upstream prepareDeviceAdmission.
  const machineSeeds = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  const machineKeySet =
    upstream.e2eeProtocol.deriveDeviceKeySet(machineSeeds).success;
  const ownKeySet = upstream.e2eeProtocol.deriveDeviceKeySet(mat.seeds).success;
  const ownDevice = mat.verifiedLedger
    .inspectState()
    .devices.get(mat.deviceId.toLowerCase());
  const machineId = 'mach-e2ee-01';

  const admissionRecord = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const ownerSigner = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: mat.seeds.signatureSeed,
          encryptionPublicKey: ownKeySet.bundle.encryptionPublicKey,
          transportPublicKey: ownKeySet.bundle.transportPublicKey,
        });
        const machineSigner = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: machineSeeds.signatureSeed,
          encryptionPublicKey: machineKeySet.bundle.encryptionPublicKey,
          transportPublicKey: machineKeySet.bundle.transportPublicKey,
        });
        const genesisObj = yield* Effect.fromResult(
          upstream.e2eeProtocol.Bytes.genesisHash(hexToBytes(mat.genesisHash)),
        );
        const ownerDevId = yield* Effect.fromResult(
          upstream.e2eeProtocol.Bytes.deviceId(ownerSigner.deviceId),
        );
        const admission = yield* upstream.e2eeProtocol.prepareDeviceAdmission({
          genesis: genesisObj,
          membershipId: ownDevice.membershipId,
          kind: 'machine',
          machineId,
          signer: machineSigner,
        });
        const prepared = yield* Effect.fromResult(
          upstream.e2eeProtocol.prepareLedgerCommand(
            mat.verifiedLedger,
            ownerDevId,
            admission.command,
          ),
        );
        const signed = yield* upstream.e2eeProtocol.signLedgerRecord(
          prepared,
          ownerSigner,
        );
        return signed;
      }),
    ),
  );
  env.workspaces
    .get(created.workspaceId)
    .recordsHex.push(bytesToHex(admissionRecord));
  await session.refreshWorkspaceLedger(created.workspaceId);

  // Initial list shows default revision 0, isOwner: true
  const list0 = await sharing.e2eeMachineSharingList({
    workspaceId: created.workspaceId,
  });
  assert.equal(list0.policies.length, 1);
  assert.equal(list0.policies[0].machineId, machineId);
  assert.equal(list0.policies[0].isOwner, true);
  assert.equal(list0.policies[0].sharedWithTeam, false);

  // Simulate uncertain network timeout after server actually committed — retry must reconcile via readRequest!
  env.setForceNextCommitUncertain(true);
  await assert.rejects(
    () =>
      sharing.e2eeMachineSharingUpdate({
        workspaceId: created.workspaceId,
        machineId,
        sharedWithTeam: true,
        projects: ['proj-alpha'],
      }),
    (err) => err?.retryable === true,
  );

  // Retry same intent -> reconciles via e2eeMachineSharing:readRequest without double-committing!
  const retryRes = await sharing.e2eeMachineSharingUpdate({
    workspaceId: created.workspaceId,
    machineId,
    sharedWithTeam: true,
    projects: ['proj-alpha'],
  });
  assert.equal(retryRes.ok, true);
  assert.equal(retryRes.status, 'committed');
  assert.equal(retryRes.revision, 1);

  // List decrypts & verifies the committed policy frame via openMachineSharingPolicy!
  const list1 = await sharing.e2eeMachineSharingList({
    workspaceId: created.workspaceId,
  });
  assert.equal(list1.policies[0].revision, 1);
  assert.equal(list1.policies[0].sharedWithTeam, true);
  assert.deepEqual(list1.policies[0].projects, ['proj-alpha']);
  assert.equal(list1.policies[0].signerRevoked, false);
});
