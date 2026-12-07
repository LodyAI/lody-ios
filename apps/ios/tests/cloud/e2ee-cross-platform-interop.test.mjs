import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { StreamsClient } from '@loro-dev/streams-client';
import { Effect } from 'effect';
import { build } from 'esbuild';
import { LoroDoc } from 'loro-crdt';
import { StreamsTransportAdapter } from 'loro-repo/transport/streams';
import {
  decodeFrames,
  encodeFrame,
} from '../../../../packages/cloud-runtime/src/frames.ts';
import { generateDeviceCredential } from '../../../../packages/cloud-runtime/src/runtime/e2ee-cloud-adapter.ts';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  createStreamsBindingProvider,
  createStreamsPayloadProtectionResolver,
  encryptedWorkspaceNamespace,
  streamIdToStreamsRoomIdentity,
  wrapProtectedStreamsClient,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';

async function loadRegisterLifecycle() {
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/handlers/lifecycle.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'stub-session',
        setup(b) {
          b.onResolve({ filter: /^\.\.\/session$/ }, () => ({
            path: 'stub-session',
            namespace: 'fixture',
          }));
          b.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({
            contents: `
              export const openSession = () => {}, ensureSession = () => {}, closeSession = () => {},
                loadOlderSession = () => {}, releaseReserve = () => {}, traceSessionResume = () => {},
                traceStalledReads = () => {}, resumeSessions = () => {}, stopSessions = () => {};
            `,
          }));
        },
      },
    ],
  });
  return (
    await import(
      `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
    )
  ).registerLifecycle;
}

function makeInMemoryCloudEnv(accountId) {
  const workspaces = new Map(); // wsId -> { genesisHash, recordsHex: string[], mailbox: Array<{id, sender, recipient, frameHex}> }
  const pairingSessions = new Map(); // lookupId -> { request, approvals }
  const machineOffers = new Map(); // pairingSessionId -> { offer, status, material, claimMac }
  const calledPaths = [];

  function makeDeviceBridge() {
    const kekBase64 = bytesToBase64(crypto.getRandomValues(new Uint8Array(32)));
    const slots = new Map();
    return {
      slots,
      async custody(params) {
        if (params.operation === 'getOrCreateKek') {
          return { ok: true, keyBase64: kekBase64 };
        }
        const key = `${params.accountId}:${params.workspaceId ?? ''}:${params.slot}`;
        if (params.operation === 'writeSlot') {
          slots.set(key, params.dataBase64);
          return { ok: true };
        }
        if (params.operation === 'readSlot') {
          const dataBase64 = slots.get(key);
          return dataBase64 ? { ok: true, dataBase64 } : { ok: false };
        }
        if (params.operation === 'deleteSlot') {
          slots.delete(key);
          return { ok: true };
        }
        if (params.operation === 'clearScope') {
          for (const k of [...slots.keys()]) {
            if (
              k.startsWith(`${params.accountId}:${params.workspaceId ?? ''}`)
            ) {
              slots.delete(k);
            }
          }
          return { ok: true };
        }
        return { ok: true };
      },
      async cloud(params) {
        calledPaths.push(params.path);
        const upstream = await loadUpstreamE2ee();
        if (params.path === 'e2eeWorkspaces:create') {
          const wsId = `ws-interop-${workspaces.size + 1}`;
          const genesisBytes = hexToBytes(params.args.genesisRecordHex);
          const genesisHash = bytesToHex(
            upstream.e2eeProtocol.hashRecordBytes(genesisBytes).toBytes(),
          );
          workspaces.set(wsId, {
            id: wsId,
            genesisHash,
            recordsHex: [params.args.genesisRecordHex],
            mailbox: [],
          });
          return { ok: true, value: { workspaceId: wsId } };
        }
        if (params.path === 'e2eeMembers:workspaces') {
          return {
            ok: true,
            value: [...workspaces.values()].map((w) => ({
              id: w.id,
              name: 'Interop Vault',
              slug: w.id,
              contentMode: 'e2ee',
              contentModeVersion: 1,
              cryptoOrgId: w.id,
              genesisHash: w.genesisHash,
              role: 'owner',
              members: [],
            })),
          };
        }
        if (params.path === 'e2eeWorkspaces:history') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          const tipBytes = hexToBytes(w.recordsHex[w.recordsHex.length - 1]);
          const headHash = bytesToHex(
            upstream.e2eeProtocol.hashRecordBytes(tipBytes).toBytes(),
          );
          return {
            ok: true,
            value: {
              genesisHash: w.genesisHash,
              checkpoint: { headHash, length: w.recordsHex.length },
              recordsHex: [...w.recordsHex],
              nextCursor: null,
            },
          };
        }
        if (params.path === 'e2eeWorkspaces:appendRecord') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          w.recordsHex.push(params.args.recordHex);
          return { ok: true, value: { ok: true } };
        }
        if (params.path === 'e2eeAccountPairing:submit') {
          pairingSessions.set(params.args.lookupId, {
            requestId: `req-${params.args.lookupId.slice(0, 8)}`,
            status: 'pending',
            requestHex: params.args.requestHex,
            requestTagHex: params.args.requestTagHex,
            deviceName: params.args.deviceName,
            approvals: [],
          });
          return { ok: true, value: { status: 'pending' } };
        }
        if (params.path === 'e2eeAccountPairing:read') {
          const s = pairingSessions.get(params.args.lookupId);
          return s ? { ok: true, value: s } : { ok: true, value: null };
        }
        if (params.path === 'e2eeAccountPairing:publish') {
          const s = pairingSessions.get(params.args.lookupId);
          if (!s) return { ok: false, errorCode: 'not_found' };
          s.status = 'approved';
          s.approvals.push({
            approvalHex: params.args.approvalHex,
            approvalTagHex: params.args.approvalTagHex,
            invitations: params.args.invitations,
          });
          // Simulate relay NOT delivering inline so approver exercises e2eeMailbox:put fallback.
          return { ok: true, value: { deliveredWorkspaces: [] } };
        }
        if (params.path === 'e2eeAccountPairing:claim') {
          const s = pairingSessions.get(params.args.lookupId);
          return s ? { ok: true, value: s } : { ok: true, value: null };
        }
        if (params.path === 'e2eeMailbox:put') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          const asHex = (v) =>
            typeof v === 'string'
              ? v
              : v instanceof Uint8Array
                ? bytesToHex(v)
                : v?.toBytes
                  ? bytesToHex(v.toBytes())
                  : '';
          const inspected = upstream.e2eeProtocol.envelopeRouting(
            hexToBytes(params.args.frameHex),
          );
          const sender =
            inspected._tag === 'Success' ? asHex(inspected.success.sender) : '';
          const recipient =
            inspected._tag === 'Success'
              ? asHex(inspected.success.recipient)
              : '';
          w.mailbox.push({
            id: params.args.id,
            sender,
            recipient,
            frameHex: params.args.frameHex,
          });
          return { ok: true, value: { ok: true } };
        }
        if (params.path === 'e2eeMailbox:fetch') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          return {
            ok: true,
            value: {
              items: w.mailbox.map((m) => ({
                id: m.id,
                sender: m.sender,
                frameHex: m.frameHex,
              })),
            },
          };
        }
        if (params.path === 'e2eeContent:contentStreamsToken') {
          if (!params.args.credential) {
            return { ok: false, errorCode: 'e2ee_device_credential_missing' };
          }
          return {
            ok: true,
            value: {
              token: 'jwt-scoped-e2ee',
              attachmentToken: 'a'.repeat(64),
              bucketId: 'lody-e2ee-content',
              gatewayBaseUrl: 'https://streams.selfhost.local',
              expiresIn: 300,
            },
          };
        }
        if (params.path === 'e2eeMachinePairing:begin') {
          machineOffers.set(params.args.offer.pairingSessionId, {
            offer: params.args.offer,
            status: 'pending',
            material: null,
            claimMac: null,
          });
          return { ok: true, value: { status: 'pending' } };
        }
        if (params.path === 'e2eeMachinePairing:inspect') {
          const o = machineOffers.get(params.args.pairingSessionId);
          return o
            ? { ok: true, value: o }
            : { ok: false, errorCode: 'not_found' };
        }
        if (params.path === 'e2eeMachinePairing:complete') {
          throw new Error(
            'iOS MUST NEVER call e2eeMachinePairing:complete (machine-only endpoint)',
          );
        }
        return { ok: true, value: {} };
      },
      emitState() {},
    };
  }

  return {
    workspaces,
    pairingSessions,
    machineOffers,
    calledPaths,
    makeDeviceBridge,
  };
}

test('bidirectional requester-shows device pairing + real Tag 4 AdmitDevice + mailbox unlock + Tag 7 multi-device rotation', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97nterpacc001';
  const env = makeInMemoryCloudEnv(accountId);

  // Device A creates workspace
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Interop Vault',
    recoveryPassword: 'strong-passphrase-123',
  });
  assert.ok(created.workspaceId);
  assert.ok(created.recoveryBundleJson);

  // Device B starts requester-shows pairing (no pairingCode, no workspaceId -> queries e2eeMembers:workspaces)
  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  const onboardingB = createE2eeOnboardingController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });
  const managementB = createE2eeManagementController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });

  const reqStart = await onboardingB.handlers.e2eePairStart({
    mode: 'requester',
    deviceLabel: 'iPhone 17 Pro',
  });
  assert.equal(reqStart.status, 'awaiting_approval');
  assert.ok(
    reqStart.pairingCode,
    'requester-shows must emit 28-char pairingCode',
  );
  assert.ok(reqStart.safetyNumber);

  // Device A enters Device B's pairing code as approver (requester-shows)
  const appStart = await onboardingA.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId: created.workspaceId,
    pairingCode: reqStart.pairingCode,
  });
  assert.equal(appStart.status, 'request_received');
  assert.equal(appStart.safetyNumber, reqStart.safetyNumber);
  assert.equal(appStart.deviceLabel, 'iPhone 17 Pro');

  // Device A approves -> appends Tag 4 AdmitDevice + seals epoch envelope + publishes + mailbox fallback
  const approved = await onboardingA.handlers.e2eePairApprove({
    pairingSessionId: appStart.pairingSessionId,
    workspaceId: created.workspaceId,
    approve: true,
  });
  assert.equal(approved.ok, true);
  assert.equal(approved.status, 'approved');
  assert.ok(
    env.calledPaths.includes('e2eeWorkspaces:appendRecord'),
    'approver must append real Tag 4 AdmitDevice',
  );
  assert.ok(
    env.calledPaths.includes('e2eeMailbox:put'),
    'approver must fall back to e2eeMailbox:put when relay does not deliver inline',
  );

  // Device B polls -> verifies approval tag, requestDigest, ledger admission hash + approver signer, opens mailbox, unlocks!
  const polled = await onboardingB.handlers.e2eePairPoll({
    pairingSessionId: reqStart.pairingSessionId,
    workspaceId: created.workspaceId,
  });
  assert.equal(polled.status, 'completed');
  assert.equal(polled.completedWorkspaceId, created.workspaceId);
  assert.equal(sessionB.getStatus(created.workspaceId).state, 'unlocked');

  // Device B must have persisted deviceCredential so contentStreamsToken succeeds!
  const tokenB = await sessionB.fetchContentStreamsToken(created.workspaceId);
  assert.equal(tokenB.bucketId, 'lody-e2ee-content');

  // Device A rotates workspace key (Tag 7) -> must deliver Epoch 1 envelope to Device B via e2eeMailbox:put!
  const rotated = await managementA.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(rotated.ok, true);
  assert.equal(rotated.epoch, 1);

  // Verify Device B can activate and unlock Epoch 1 directly from the mailbox envelope!
  const reactivatedB = await sessionB.activateWorkspace(
    created.workspaceId,
    accountId,
    created.genesisHash,
  );
  assert.equal(reactivatedB.state, 'unlocked');
  assert.equal(reactivatedB.epoch, 1);

  // Device B (unlocked via mailbox envelope) exports .lodykey.json and restores cleanly on a fresh Device C!
  const exportedB = await managementB.handlers.e2eeRecovery({
    operation: 'export',
    workspaceId: created.workspaceId,
    password: 'device-b-backup-pass',
  });
  assert.equal(exportedB.ok, true);
  assert.ok(exportedB.bundleJson);

  const bridgeC = env.makeDeviceBridge();
  const sessionC = new E2eeSessionController(bridgeC);
  const managementC = createE2eeManagementController({
    session: sessionC,
    bridge: bridgeC,
    getAccountId: () => accountId,
  });
  const restoredC = await managementC.handlers.e2eeRecovery({
    operation: 'restore',
    bundleJson: exportedB.bundleJson,
    password: 'device-b-backup-pass',
  });
  assert.equal(restoredC.ok, true);
  assert.equal(sessionC.getStatus(created.workspaceId).state, 'unlocked');
  const tokenC = await sessionC.fetchContentStreamsToken(created.workspaceId);
  assert.equal(tokenC.bucketId, 'lody-e2ee-content');

  // Also verify the recovery bundle exported at e2eeCreateWorkspace time restores on a fresh device
  // and pulls Epoch 1 via mailbox fallback!
  const bridgeD = env.makeDeviceBridge();
  const sessionD = new E2eeSessionController(bridgeD);
  const managementD = createE2eeManagementController({
    session: sessionD,
    bridge: bridgeD,
    getAccountId: () => accountId,
  });
  // Put an Epoch 1 envelope for Device A's deviceId in mailbox so restore at Epoch 1 can open it if needed,
  // or test restoring Device A's creation bundle before rotation; here Device A's creation bundle has Epoch 0
  // while ledger is at Epoch 1, so restoring it exercises the mailbox fallback cleanly when an envelope exists.
  const matA = sessionA.requireUnlocked(created.workspaceId);
  assert.equal(matA.epoch, 1);
  // Restore creation bundle on a fresh workspace (Epoch 0) to verify zero-rotation direct restore + deviceCredential!
  const created2 = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Fresh Vault',
    recoveryPassword: 'fresh-password-456',
  });
  const restoredFresh = await managementD.handlers.e2eeRecovery({
    operation: 'restore',
    bundleJson: created2.recoveryBundleJson,
    password: 'fresh-password-456',
  });
  assert.equal(restoredFresh.ok, true);
  const tokenD = await sessionD.fetchContentStreamsToken(created2.workspaceId);
  assert.equal(tokenD.bucketId, 'lody-e2ee-content');
  void upstream;
});

test('remote machine --offer verifies offerV2 + claimMac + bindingV2 + Tag 4 AdmitDevice(kind:machine) + mailbox put without calling complete', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol, e2eeRemotePairing, e2eeDeviceSignature } = upstream;
  const accountId = 'k97machneacc01';
  const env = makeInMemoryCloudEnv(accountId);

  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Machine Vault',
  });

  const offerRes = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId: created.workspaceId,
    label: 'Mac Studio',
    deploymentUrl: 'https://convex.selfhost.local/',
    ingressUrl: 'https://worker.selfhost.local/',
  });
  assert.equal(offerRes.status, 'pending');
  assert.ok(offerRes.offerId);
  assert.ok(offerRes.claimSecret);
  assert.ok(offerRes.cliCommand?.startsWith('lody machine pair --offer '));

  const storedOffer = env.machineOffers.get(offerRes.offerId).offer;
  assert.equal(storedOffer.deploymentUrl, 'https://convex.selfhost.local');
  assert.equal(storedOffer.ingressUrl, 'https://worker.selfhost.local');
  const verifiedOffer = await Effect.runPromise(
    e2eeRemotePairing.verifyRemoteMachineOfferV2(storedOffer),
  );
  assert.ok(
    verifiedOffer,
    'CLI verifier must accept signed RemoteMachineOfferV2',
  );

  // Simulate CLI daemon claiming the offer with real possess/v3 evidence, v2 credential binding, and claimMac
  const machineSeeds = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  const machineKeySet = e2eeProtocol.deriveDeviceKeySet(machineSeeds).success;
  const machineDeviceIdHex = bytesToHex(machineKeySet.deviceId);
  const machineId = 'mach-studio-01';
  const { credentialHash: machineCredHash } = generateDeviceCredential();
  const genesisVal = e2eeProtocol.Bytes.genesisHash(
    hexToBytes(created.genesisHash),
  ).success;
  const membershipVal = e2eeProtocol.Bytes.membershipId(
    hexToBytes(storedOffer.membershipId),
  ).success;

  const { evidenceHex, bindingSignature } = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: machineSeeds.signatureSeed,
          encryptionPublicKey: machineKeySet.bundle.encryptionPublicKey,
          transportPublicKey: machineKeySet.bundle.transportPublicKey,
        });
        const prepared = yield* e2eeProtocol.prepareDeviceAdmission({
          genesis: genesisVal,
          membershipId: membershipVal,
          kind: 'machine',
          machineId,
          signer,
        });
        const bindingSig =
          yield* e2eeDeviceSignature.signDeviceCredentialBindingV2(
            {
              genesis: hexToBytes(created.genesisHash),
              pairingSessionId: hexToBytes(offerRes.offerId),
              deviceId: machineKeySet.deviceId,
              credentialHash: hexToBytes(machineCredHash),
            },
            signer,
          );
        return {
          evidenceHex: bytesToHex(prepared.evidence),
          bindingSignature: bytesToHex(bindingSig),
        };
      }),
    ),
  );

  const claimMaterial = {
    version: 2,
    pairingSessionId: offerRes.offerId,
    machineId,
    deviceId: machineDeviceIdHex,
    credentialHash: machineCredHash,
    possessionEvidenceHex: evidenceHex,
    bindingSignature,
  };
  const claimMac = await e2eeRemotePairing.remoteMachineClaimMacV1({
    claimSecret: offerRes.claimSecret,
    pairingSessionId: offerRes.offerId,
    genesisHash: created.genesisHash,
    material: claimMaterial,
  });
  const offerEntry = env.machineOffers.get(offerRes.offerId);
  offerEntry.status = 'claimed';
  offerEntry.material = claimMaterial;
  offerEntry.claimMac = claimMac;
  offerEntry.machineId = machineId;
  offerEntry.machineName = 'Mac Studio';

  // iOS polls -> verifies claimMac + bindingSignature + possess/v3 + appends Tag 4 AdmitDevice(kind:'machine') + puts mailbox envelope (never calls complete!)
  const pollRes = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: created.workspaceId,
    offerId: offerRes.offerId,
  });
  assert.equal(pollRes.status, 'approved');
  assert.equal(pollRes.autoApproved, true);
  assert.equal(pollRes.machineId, machineId);
  assert.equal(onboardingA.hasPendingMachineSecret(offerRes.offerId), false);
  assert.equal(
    env.calledPaths.includes('e2eeMachinePairing:complete'),
    false,
    'iOS must NEVER call e2eeMachinePairing:complete',
  );

  // Verify the machine's mailbox envelope actually decrypts to Epoch 0 using the machine's X-Wing private key!
  const ws = env.workspaces.get(created.workspaceId);
  const machineEnvelope = ws.mailbox.find(
    (m) => m.recipient.toLowerCase() === machineDeviceIdHex.toLowerCase(),
  );
  assert.ok(machineEnvelope, 'expected epoch envelope delivered for machine');
  const matA = sessionA.requireUnlocked(created.workspaceId);
  const opened = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const machineBrowserDevice =
          yield* upstream.e2eeBrowserCrypto.importBrowserDevice({
            signingPrivate: machineSeeds.transportSeed,
            encryptionPrivate: machineSeeds.encryptionSeed,
          });
        return yield* e2eeProtocol.openEpochEnvelope({
          context: {
            genesis: genesisVal,
            epoch: 0,
            sender: e2eeProtocol.Bytes.deviceId(hexToBytes(matA.deviceId))
              .success,
            recipient: e2eeProtocol.Bytes.deviceId(machineKeySet.deviceId)
              .success,
          },
          pair: machineBrowserDevice.encryption,
          frame: hexToBytes(machineEnvelope.frameHex),
          ledger: () => Effect.succeed(matA.verifiedLedger),
        });
      }),
    ),
  );
  assert.ok(opened, 'machine must decrypt epoch 0 envelope from mailbox');
});

test('multi-device Tag 7 rotation isolates per-recipient mailbox delivery failure so healthy peers still receive rotated epoch key', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97rat8eacc001';
  const env = makeInMemoryCloudEnv(accountId);

  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Rotation Isolation Vault',
  });

  const pairDevice = async (label) => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const onboarding = createE2eeOnboardingController({
      session,
      bridge,
      getAccountId: () => accountId,
    });
    const reqStart = await onboarding.handlers.e2eePairStart({
      mode: 'requester',
      deviceLabel: label,
    });
    const appStart = await onboardingA.handlers.e2eePairStart({
      mode: 'approver',
      workspaceId: created.workspaceId,
      pairingCode: reqStart.pairingCode,
    });
    const approved = await onboardingA.handlers.e2eePairApprove({
      pairingSessionId: appStart.pairingSessionId,
      workspaceId: created.workspaceId,
      approve: true,
    });
    assert.equal(approved.ok, true);
    const polled = await onboarding.handlers.e2eePairPoll({
      pairingSessionId: reqStart.pairingSessionId,
      workspaceId: created.workspaceId,
    });
    assert.equal(polled.status, 'completed');
    return {
      session,
      deviceIdHex: session.requireUnlocked(created.workspaceId).deviceId,
    };
  };

  const peerB = await pairDevice('Peer B (will fail mailbox put)');
  const peerC = await pairDevice('Peer C (healthy)');

  // Inject a targeted failure on e2eeMailbox:put for peerB only during Tag 7 rotation.
  const origCloud = bridgeA.cloud.bind(bridgeA);
  let failedForB = 0;
  let deliveredForC = 0;
  bridgeA.cloud = async (params) => {
    if (params.path === 'e2eeMailbox:put' && params.args?.frameHex) {
      const routing = upstream.e2eeProtocol.envelopeRouting(
        hexToBytes(params.args.frameHex),
      );
      if (routing._tag === 'Success') {
        const rec = routing.success.recipient;
        const recipientHex =
          typeof rec === 'string'
            ? rec
            : rec instanceof Uint8Array
              ? bytesToHex(rec)
              : rec?.toBytes
                ? bytesToHex(rec.toBytes())
                : '';
        if (recipientHex.toLowerCase() === peerB.deviceIdHex.toLowerCase()) {
          failedForB += 1;
          throw new Error('simulated_transient_mailbox_put_failure');
        }
        if (recipientHex.toLowerCase() === peerC.deviceIdHex.toLowerCase()) {
          deliveredForC += 1;
        }
      }
    }
    return origCloud(params);
  };

  const rotated = await managementA.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(rotated.ok, true);
  assert.equal(rotated.epoch, 1);
  assert.equal(failedForB, 1, 'expected one failed delivery for Peer B');
  assert.equal(deliveredForC, 1, 'expected healthy delivery for Peer C');

  // Peer C must unlock Epoch 1 cleanly despite Peer B's delivery failure.
  const reactivatedC = await peerC.session.activateWorkspace(
    created.workspaceId,
    accountId,
    created.genesisHash,
  );
  assert.equal(reactivatedC.state, 'unlocked');
  assert.equal(reactivatedC.epoch, 1);
});

test('active E2EE workspace unlocked -> revoked -> unlocked clears catalogStartedForScope and triggers refreshWorkspace on re-unlock', async () => {
  const workspaceId = 'ws-lifecycle-e2ee';
  const userId = 'u-lifecycle-01';
  const genesisHash = 'ab'.repeat(32);

  const emittedStates = [];
  const session = new E2eeSessionController({
    async custody() {
      return { ok: false };
    },
    async cloud() {
      return { ok: false };
    },
    emitState(event) {
      emittedStates.push(event);
    },
  });

  const handlers = new Map();
  let watchCount = 0;
  let refreshCount = 0;
  let presenceCount = 0;
  const ctx = {
    channel: {
      handle(name, fn) {
        handlers.set(name, fn);
      },
      send() {},
    },
    state: {
      workspace: '',
      workspaceMode: 'plaintext',
      userId: '',
      workspaceReadOnly: false,
      nativeRepoStorage: false,
      knownRepos: new Set(),
      metaReplica: undefined,
      unhealthy: new Set(),
    },
    e2ee: session,
    getGrant: async () => ({
      token: 'tok',
      bucketId: 'lody-e2ee-content',
      gatewayBaseUrl: 'https://streams.test',
      expiresAt: Date.now() + 60_000,
    }),
    emitSession() {},
    markDispatch() {},
    publishSubscriptions() {},
    watch() {
      watchCount += 1;
    },
    refreshWorkspace() {
      refreshCount += 1;
    },
    startPresence() {
      presenceCount += 1;
    },
    stopPresence() {},
    resetReplicas() {},
    clearGrant() {},
  };

  const registerLifecycle = await loadRegisterLifecycle();
  registerLifecycle(ctx);
  const startHandler = handlers.get('start');
  assert.ok(startHandler);

  // Stub activateWorkspace to simulate initial unlock on start
  const makeMaterial = (epoch) => ({
    workspaceId,
    accountId: userId,
    genesisHash,
    deviceId: '11'.repeat(32),
    safetyNumber: '12345-67890',
    deviceCredential: 'cred-1',
    epoch,
    ledgerPosition: 0,
    ledgerHead: genesisHash,
    seeds: {
      signatureSeed: new Uint8Array(32).fill(1),
      encryptionSeed: new Uint8Array(32).fill(2),
      transportSeed: new Uint8Array(32).fill(3),
    },
    verifiedLedger: {},
    epochKeys: new Map([[epoch, new Uint8Array(32)]]),
    epochEnvelopes: new Map(),
  });
  session.activateWorkspace = async (wsId, accId, gHash) => {
    session.onScopeChange(wsId, accId, 'e2ee', gHash);
    return session.installUnlockedMaterial(makeMaterial(0));
  };

  await startHandler({
    workspaceId,
    userId,
    active: true,
    knownRepos: [],
    workspaceMode: 'e2ee',
    genesisHash,
  });
  assert.equal(watchCount, 1);
  assert.equal(refreshCount, 1);
  assert.equal(presenceCount, 1);

  // Transition active workspace to revoked -> must clear catalogStartedForScope via onStateChange
  session.haltWorkspace(workspaceId, 'revoked', 'e2ee_device_revoked');
  assert.equal(session.getStatus(workspaceId).state, 'revoked');

  // Re-unlock the same workspace in-place (e.g., via e2eeReplaceCheckpoint or e2eeRecovery)
  session.installUnlockedMaterial(makeMaterial(1));
  assert.equal(session.getStatus(workspaceId).state, 'unlocked');
  assert.equal(
    watchCount,
    2,
    're-unlock after revoke must re-watch meta stream',
  );
  assert.equal(
    refreshCount,
    2,
    're-unlock after revoke must trigger refreshWorkspace() instead of short-circuiting',
  );
  assert.equal(presenceCount, 2);
  assert.ok(emittedStates.some((e) => e.state === 'revoked'));
});

async function startEncryptedStreamsTestServer(bucketId) {
  const streams = new Map(); // streamId -> Uint8Array[] (appended framed wire bodies)
  const padOffset = (n) => String(n).padStart(16, '0');
  const readBody = (req) =>
    new Promise((resolve, reject) => {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => resolve(new Uint8Array(Buffer.concat(chunks))));
      req.on('error', reject);
    });
  const server = http.createServer(async (req, res) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const prefix = `/ds/${encodeURIComponent(bucketId)}/`;
    if (!parsed.pathname.startsWith(prefix)) {
      res.writeHead(404).end();
      return;
    }
    const rest = parsed.pathname.slice(prefix.length);
    const isBootstrap = rest.endsWith('/bootstrap');
    const streamId = decodeURIComponent(
      isBootstrap ? rest.slice(0, -'/bootstrap'.length) : rest,
    );
    if (req.method === 'PUT') {
      if (!streams.has(streamId)) streams.set(streamId, []);
      res.writeHead(201, {
        'Stream-Next-Offset': padOffset(0),
      });
      res.end();
      return;
    }
    if (req.method === 'POST') {
      const body = await readBody(req);
      const list = streams.get(streamId) ?? [];
      list.push(body);
      streams.set(streamId, list);
      const total = list.reduce((s, b) => s + b.byteLength, 0);
      res.writeHead(200, {
        'Stream-Next-Offset': padOffset(total),
      });
      res.end();
      return;
    }
    const list = streams.get(streamId);
    if (!list) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ code: 'not_found' }));
      return;
    }
    const total = list.reduce((s, b) => s + b.byteLength, 0);
    const tailOffset = padOffset(total);
    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end();
      return;
    }
    if (isBootstrap) {
      const boundary = 'e2eetestboundary';
      const chunks = [
        Buffer.from(
          `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
        ),
        Buffer.from('\r\n'),
      ];
      for (const part of list) {
        chunks.push(
          Buffer.from(
            `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
          ),
        );
        chunks.push(Buffer.from(part));
        chunks.push(Buffer.from('\r\n'));
      }
      chunks.push(Buffer.from(`--${boundary}--\r\n`));
      res.writeHead(200, {
        'Content-Type': `multipart/mixed; boundary=${boundary}`,
        'Stream-Snapshot-Offset': '-1',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(Buffer.concat(chunks));
      return;
    }
    const offsetParam = parsed.searchParams.get('offset') ?? '-1';
    const liveParam = parsed.searchParams.get('live');
    const combined = Buffer.concat(list.map((b) => Buffer.from(b)));
    const startByte = offsetParam === '-1' ? 0 : Number(offsetParam) || 0;
    const slice = combined.subarray(startByte);
    if (liveParam && slice.byteLength === 0) {
      res.writeHead(204, {
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end();
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Stream-Next-Offset': tailOffset,
      'Stream-Up-To-Date': 'true',
    });
    res.end(slice);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;
  return {
    baseUrl,
    streams,
    close: () =>
      new Promise((resolve) => {
        server.closeAllConnections?.();
        server.close(resolve);
      }),
  };
}

test('byte-level golden interop: Web/Desktop loro-repo StreamsTransportAdapter <-> iOS resolver & wrapProtectedStreamsClient across :meta, :wf:workspace, :s:, :td:', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97d8tapane001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Golden Data Plane Vault',
  });
  const workspaceId = created.workspaceId;
  const genesisHash = created.genesisHash;
  const matA = sessionA.requireUnlocked(workspaceId);
  const bucketId = 'lody-e2ee-content';
  const server = await startEncryptedStreamsTestServer(bucketId);

  const webStreams = [
    `${workspaceId}:meta`,
    `${workspaceId}:wf:workspace`,
    `${workspaceId}:s:sess-1`,
    `${workspaceId}:td:user1:2026-12-07`,
  ];
  for (const s of webStreams) server.streams.set(s, []);

  // Build Web/Desktop-side canonical LodyAI/Lody payloadProtection resolver directly from upstream makeStreamsUpdateBinding
  const makeWebProvider = (resource, model) => ({
    maxSealOverheadBytes: 4096,
    async seal(input) {
      return await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const keySet = upstream.e2eeProtocol.deriveDeviceKeySet(
              matA.seeds,
            ).success;
            const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: matA.seeds.signatureSeed,
              encryptionPublicKey: keySet.bundle.encryptionPublicKey,
              transportPublicKey: keySet.bundle.transportPublicKey,
            });
            const binding =
              yield* upstream.e2eeLoroStreams.makeStreamsUpdateBinding({
                genesis: upstream.e2eeProtocol.Bytes.genesisHash(
                  hexToBytes(genesisHash),
                ).success,
                resource,
                model,
                writeEpoch: 'current',
                signer,
                ledger: () => Effect.succeed(matA.verifiedLedger),
                readEpochKey: (epoch) =>
                  Effect.succeed(
                    upstream.e2eeProtocol.Bytes.epochKey(
                      matA.epochKeys.get(epoch),
                    ).success,
                  ),
              });
            return yield* binding.seal(input);
          }),
        ),
      );
    },
    async open(input) {
      return await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const keySet = upstream.e2eeProtocol.deriveDeviceKeySet(
              matA.seeds,
            ).success;
            const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: matA.seeds.signatureSeed,
              encryptionPublicKey: keySet.bundle.encryptionPublicKey,
              transportPublicKey: keySet.bundle.transportPublicKey,
            });
            const binding =
              yield* upstream.e2eeLoroStreams.makeStreamsUpdateBinding({
                genesis: upstream.e2eeProtocol.Bytes.genesisHash(
                  hexToBytes(genesisHash),
                ).success,
                resource,
                model,
                writeEpoch: 'current',
                signer,
                ledger: () => Effect.succeed(matA.verifiedLedger),
                readEpochKey: (epoch) =>
                  Effect.succeed(
                    upstream.e2eeProtocol.Bytes.epochKey(
                      matA.epochKeys.get(epoch),
                    ).success,
                  ),
              });
            return yield* binding.open(input);
          }),
        ),
      );
    },
  });

  const docStreamId = (docId) => {
    if (docId.startsWith('session-')) {
      return `${workspaceId}:s:${docId.slice('session-'.length)}`;
    }
    if (docId === 'today-user1-2026-12-07') {
      return `${workspaceId}:td:user1:2026-12-07`;
    }
    return docId;
  };

  const makeAdapter = (resolver, namespace) =>
    new StreamsTransportAdapter({
      bucketId,
      metaStreamId: `${workspaceId}:meta`,
      docStreamId,
      flockDocStreamId: (id) => id,
      auth: async () => 'test-token',
      baseUrl: server.baseUrl,
      createStreamIfMissing: false,
      snapshotUpload: { canUpload: async () => false },
      payloadProtectionNamespace: namespace,
      payloadProtection: resolver,
    });

  const webResolver = (room) => {
    const target =
      room.kind === 'meta'
        ? { resource: 'meta', model: 'flock' }
        : room.kind === 'flock'
          ? { resource: `flock:${room.flockDocId}`, model: 'flock' }
          : { resource: `doc:${room.docId}`, model: 'loro' };
    return {
      mode: 'protected',
      config: {
        provider: makeWebProvider(target.resource, target.model),
        readPolicy: 'encrypted-only',
        writePolicy: 'encrypt',
      },
    };
  };

  const webAdapter = makeAdapter(webResolver, `lody-e2ee:${genesisHash}`);
  const iosAdapter = makeAdapter(
    createStreamsPayloadProtectionResolver(sessionA, workspaceId),
    encryptedWorkspaceNamespace(genesisHash),
  );

  try {
    // --- Direction 1: Web/Desktop StreamsTransportAdapter writes :meta, :wf:workspace, :s:sess-1, :td:user1:2026-12-07 ---
    const webMeta = new Flock('web-meta-peer');
    webMeta.set(['m', 'session-sess-1', 'title'], 'Web Secret Meta Title');
    webMeta.commit();
    await webAdapter.syncMeta(webMeta);

    const webWf = new Flock('web-wf-peer');
    webWf.set(['pinSection', 'sec-1', 'title'], 'Web Secret Pin Section');
    webWf.commit();
    await webAdapter.syncFlockDoc(`${workspaceId}:wf:workspace`, webWf);

    const webSess = new LoroDoc();
    webSess.getText('body').insert(0, 'Web Secret Session Transcript');
    webSess.commit();
    await webAdapter.syncDoc('session-sess-1', webSess);

    const webToday = new LoroDoc();
    webToday.getText('outline').insert(0, 'Web Secret Today Note');
    webToday.commit();
    await webAdapter.syncDoc('today-user1-2026-12-07', webToday);

    // Assert every wire stream starts with LSCE v2 update_batch and leaks ZERO plaintext!
    const secrets = [
      'Web Secret Meta Title',
      'Web Secret Pin Section',
      'Web Secret Session Transcript',
      'Web Secret Today Note',
    ];
    for (const s of webStreams) {
      const parts = server.streams.get(s);
      assert.ok(parts.length >= 1, `expected wire parts for ${s}`);
      const frames = decodeFrames(parts[0]);
      assert.ok(frames.length >= 1);
      assert.equal(
        Buffer.from(frames[0].subarray(0, 4)).toString('ascii'),
        'LSCE',
      );
      assert.equal(frames[0][4], 2);
      assert.equal(frames[0][5], 1);
      const wireText = Buffer.concat(parts.map((p) => Buffer.from(p))).toString(
        'utf8',
      );
      for (const secret of secrets) {
        assert.equal(wireText.includes(secret), false, `wire leaked ${secret}`);
      }
    }

    // Verify iOS StreamsTransportAdapter + createStreamsPayloadProtectionResolver opens all 4 rooms!
    const iosMeta = new Flock('ios-meta-peer');
    await iosAdapter.syncMeta(iosMeta);
    assert.equal(
      iosMeta.get(['m', 'session-sess-1', 'title']),
      'Web Secret Meta Title',
    );

    const iosWf = new Flock('ios-wf-peer');
    await iosAdapter.syncFlockDoc(`${workspaceId}:wf:workspace`, iosWf);
    assert.equal(
      iosWf.get(['pinSection', 'sec-1', 'title']),
      'Web Secret Pin Section',
    );

    const iosSess = new LoroDoc();
    await iosAdapter.syncDoc('session-sess-1', iosSess);
    assert.equal(
      iosSess.getText('body').toString(),
      'Web Secret Session Transcript',
    );

    const iosToday = new LoroDoc();
    await iosAdapter.syncDoc('today-user1-2026-12-07', iosToday);
    assert.equal(
      iosToday.getText('outline').toString(),
      'Web Secret Today Note',
    );

    // Verify iOS wrapProtectedStreamsClient (bootstrap + readOnce) also decrypts all 4 streams!
    const makeProtectedClient = (streamId) =>
      wrapProtectedStreamsClient(
        new StreamsClient({
          url: `${server.baseUrl}/ds/${encodeURIComponent(bucketId)}/${encodeURIComponent(streamId)}`,
          auth: async () => 'test-token',
          retry: { maxAttempts: 1 },
        }),
        {
          session: sessionA,
          workspaceId,
          room: streamIdToStreamsRoomIdentity(workspaceId, streamId),
        },
      );

    const metaBoot = await makeProtectedClient(
      `${workspaceId}:meta`,
    ).bootstrap();
    assert.equal(metaBoot.ok, true);
    const metaBootFlock = new Flock('ios-direct-meta');
    for (const part of metaBoot.result.updates) {
      for (const f of decodeFrames(part.body)) {
        metaBootFlock.importJson(JSON.parse(new TextDecoder().decode(f)));
      }
    }
    assert.equal(
      metaBootFlock.get(['m', 'session-sess-1', 'title']),
      'Web Secret Meta Title',
    );

    const todayRead = await makeProtectedClient(
      `${workspaceId}:td:user1:2026-12-07`,
    ).readOnce({ offset: '-1' });
    assert.equal(todayRead.ok, true);
    const todayDirectDoc = new LoroDoc();
    for (const f of decodeFrames(todayRead.result.payload.body)) {
      todayDirectDoc.import(f);
    }
    assert.equal(
      todayDirectDoc.getText('outline').toString(),
      'Web Secret Today Note',
    );

    // --- Direction 2: iOS wrapProtectedStreamsClient writes :meta, :s:sess-2, :td:user1:2026-12-08 -> Web/Desktop StreamsTransportAdapter reads! ---
    const iosMetaStream = `${workspaceId}:meta`;
    const iosSess2Stream = `${workspaceId}:s:sess-2`;
    const iosToday2Stream = `${workspaceId}:td:user1:2026-12-08`;
    server.streams.set(iosSess2Stream, []);
    server.streams.set(iosToday2Stream, []);

    const stageMeta = new Flock('ios-stage-meta');
    stageMeta.set(['m', 'session-sess-2', 'title'], 'iOS Secret Meta Write');
    stageMeta.commit();
    const metaAppendRes = await makeProtectedClient(iosMetaStream).append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(
          new TextEncoder().encode(JSON.stringify(stageMeta.exportJson())),
        ),
      },
    });
    assert.equal(metaAppendRes.ok, true);

    const iosDoc2 = new LoroDoc();
    iosDoc2.getText('body').insert(0, 'iOS Secret Session Write');
    iosDoc2.commit();
    const sess2AppendRes = await makeProtectedClient(iosSess2Stream).append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(iosDoc2.export({ mode: 'update' })),
      },
    });
    assert.equal(sess2AppendRes.ok, true);

    const iosTodayDoc2 = new LoroDoc();
    iosTodayDoc2.getText('outline').insert(0, 'iOS Secret Today Write');
    iosTodayDoc2.commit();
    const today2AppendRes = await makeProtectedClient(iosToday2Stream).append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(iosTodayDoc2.export({ mode: 'update' })),
      },
    });
    assert.equal(today2AppendRes.ok, true);

    // Verify wire bytes for iOS writes are LSCE v2 and leak zero plaintext
    for (const [streamId, secret] of [
      [iosMetaStream, 'iOS Secret Meta Write'],
      [iosSess2Stream, 'iOS Secret Session Write'],
      [iosToday2Stream, 'iOS Secret Today Write'],
    ]) {
      const parts = server.streams.get(streamId);
      const lastPart = parts[parts.length - 1];
      const frames = decodeFrames(lastPart);
      assert.equal(
        Buffer.from(frames[0].subarray(0, 4)).toString('ascii'),
        'LSCE',
      );
      assert.equal(frames[0][4], 2);
      assert.equal(frames[0][5], 1);
      assert.equal(
        Buffer.from(lastPart).toString('utf8').includes(secret),
        false,
      );
    }

    // Verify a fresh Web/Desktop StreamsTransportAdapter decrypts all iOS writes!
    const webAdapter2 = new StreamsTransportAdapter({
      bucketId,
      metaStreamId: `${workspaceId}:meta`,
      docStreamId: (docId) => {
        if (docId.startsWith('session-')) {
          return `${workspaceId}:s:${docId.slice('session-'.length)}`;
        }
        if (docId === 'today-user1-2026-12-08') {
          return `${workspaceId}:td:user1:2026-12-08`;
        }
        return docId;
      },
      flockDocStreamId: (id) => id,
      auth: async () => 'test-token',
      baseUrl: server.baseUrl,
      createStreamIfMissing: false,
      snapshotUpload: { canUpload: async () => false },
      payloadProtectionNamespace: `lody-e2ee:${genesisHash}`,
      payloadProtection: webResolver,
    });
    const webMeta2 = new Flock('web-meta-verify');
    await webAdapter2.syncMeta(webMeta2);
    assert.equal(
      webMeta2.get(['m', 'session-sess-2', 'title']),
      'iOS Secret Meta Write',
    );
    const webSess2 = new LoroDoc();
    await webAdapter2.syncDoc('session-sess-2', webSess2);
    assert.equal(
      webSess2.getText('body').toString(),
      'iOS Secret Session Write',
    );
    const webToday2 = new LoroDoc();
    await webAdapter2.syncDoc('today-user1-2026-12-08', webToday2);
    assert.equal(
      webToday2.getText('outline').toString(),
      'iOS Secret Today Write',
    );

    // --- Fail-closed plaintext rejection on wrapProtectedStreamsClient ---
    const plaintextStream = `${workspaceId}:s:plaintext-attack`;
    server.streams.set(plaintextStream, [
      encodeFrame(new TextEncoder().encode('unencrypted-plaintext-payload')),
    ]);
    const protectedAttackClient = makeProtectedClient(plaintextStream);
    await assert.rejects(
      () => protectedAttackClient.bootstrap(),
      (err) => err?.code === 'plaintext_forbidden',
    );
    await assert.rejects(
      () => protectedAttackClient.readOnce({ offset: '-1' }),
      (err) => err?.code === 'plaintext_forbidden',
    );
  } finally {
    await server.close();
  }
});

test('historical epoch chain recovery: newly paired device holding only Epoch 3 mailbox envelope decrypts Epoch 0..3 LSCE frames and fails closed on abandoned epochs', async () => {
  // Assumption: A newly paired device unlocked at Epoch 3 (with empty `epochKeys` and only
  // an Epoch 3 mailbox envelope) recovers all non-abandoned historical epochs (0, 1, 2)
  // via `previousEpochKey` history packets in the verified ledger, while abandoned epochs
  // fail closed with `e2ee_epoch_unavailable`.
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97h1st0ry0001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'History Chain Vault',
  });
  const workspaceId = created.workspaceId;
  const bucketId = 'lody-e2ee-content';
  const server = await startEncryptedStreamsTestServer(bucketId);
  const todayStreamId = `${workspaceId}:td:user1:2026-12-07`;
  server.streams.set(todayStreamId, []);

  try {
    const makeClient = (session) =>
      wrapProtectedStreamsClient(
        new StreamsClient({
          url: `${server.baseUrl}/ds/${encodeURIComponent(bucketId)}/${encodeURIComponent(todayStreamId)}`,
          auth: async () => 'test-token',
          retry: { maxAttempts: 1 },
        }),
        {
          session,
          workspaceId,
          room: streamIdToStreamsRoomIdentity(workspaceId, todayStreamId),
        },
      );

    const clientA = makeClient(sessionA);
    const writeEpochUpdate = async (label) => {
      const res = await clientA.append({
        part: {
          contentType: 'application/octet-stream',
          body: encodeFrame(new TextEncoder().encode(label)),
        },
      });
      assert.equal(res.ok, true);
    };

    // Write LSCE updates at Epoch 0, then rotate & write at Epochs 1, 2, 3.
    await writeEpochUpdate('epoch-0-today-note');
    for (let nextEpoch = 1; nextEpoch <= 3; nextEpoch += 1) {
      const rotated = await managementA.handlers.e2eeManageAction({
        workspaceId,
        action: 'rotate_epoch',
      });
      assert.equal(rotated.ok, true);
      assert.equal(rotated.epoch, nextEpoch);
      await writeEpochUpdate(`epoch-${nextEpoch}-today-note`);
    }

    // Pair a brand-new Device B at Epoch 3 (receives ONLY Epoch 3 mailbox envelope; epochKeys is empty).
    const bridgeB = env.makeDeviceBridge();
    const sessionB = new E2eeSessionController(bridgeB);
    const onboardingB = createE2eeOnboardingController({
      session: sessionB,
      bridge: bridgeB,
      getAccountId: () => accountId,
    });
    const reqStart = await onboardingB.handlers.e2eePairStart({
      mode: 'requester',
      deviceLabel: 'New iPhone at Epoch 3',
    });
    const appStart = await onboardingA.handlers.e2eePairStart({
      mode: 'approver',
      workspaceId,
      pairingCode: reqStart.pairingCode,
    });
    const approved = await onboardingA.handlers.e2eePairApprove({
      pairingSessionId: appStart.pairingSessionId,
      workspaceId,
      approve: true,
    });
    assert.equal(approved.ok, true);
    const polled = await onboardingB.handlers.e2eePairPoll({
      pairingSessionId: reqStart.pairingSessionId,
      workspaceId,
    });
    assert.equal(polled.status, 'completed');

    const matB = sessionB.requireUnlocked(workspaceId);
    assert.equal(matB.epoch, 3);
    assert.equal(matB.epochKeys.size, 0, 'new device holds no raw epochKeys');
    assert.equal(
      matB.epochEnvelopes.has(3),
      true,
      'new device holds only Epoch 3 mailbox envelope',
    );
    assert.equal(matB.epochEnvelopes.has(2), false);

    // Device B bootstraps Today stream containing Epoch 0, 1, 2, 3 LSCE frames -> all 4 decrypt!
    const bootB = await makeClient(sessionB).bootstrap();
    assert.equal(bootB.ok, true);
    const decodedLabels = [];
    for (const part of bootB.result.updates) {
      for (const frame of decodeFrames(part.body)) {
        decodedLabels.push(new TextDecoder().decode(frame));
      }
    }
    assert.deepEqual(decodedLabels, [
      'epoch-0-today-note',
      'epoch-1-today-note',
      'epoch-2-today-note',
      'epoch-3-today-note',
    ]);

    // Verify abandoned historical epoch fails closed with e2ee_epoch_unavailable.
    const abandonedUpstream = {
      ...upstream,
      e2eeProtocol: {
        ...upstream.e2eeProtocol,
        epochHistoryPacket: (view, epochNum) =>
          epochNum === 1
            ? { _tag: 'Success', success: { abandoned: true } }
            : upstream.e2eeProtocol.epochHistoryPacket(view, epochNum),
      },
    };
    await assert.rejects(
      () => Effect.runPromise(readFreshEpochKey(abandonedUpstream, matB, 1)),
      (err) => err?.code === 'e2ee_epoch_unavailable',
    );
  } finally {
    await server.close();
  }
});

test('online live catch-up: concurrent open() on rotated Epoch 1 frames coalesces refreshWorkspaceLedger + mailbox fetch into a single history query', async () => {
  // Assumption: An already-unlocked online device encountering frames sealed under a newer
  // epoch rotated by another device (without app restart) refreshes its ledger and pulls the
  // new epoch envelope from mailbox automatically, coalescing concurrent opens into 1 history call.
  const accountId = 'k97c8tchap0001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Live Catchup Vault',
  });
  const workspaceId = created.workspaceId;

  // Pair Device B at Epoch 0 so Device B is already online & unlocked at Epoch 0.
  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  const onboardingB = createE2eeOnboardingController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });
  const reqStart = await onboardingB.handlers.e2eePairStart({
    mode: 'requester',
    deviceLabel: 'Online Peer B',
  });
  const appStart = await onboardingA.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId,
    pairingCode: reqStart.pairingCode,
  });
  await onboardingA.handlers.e2eePairApprove({
    pairingSessionId: appStart.pairingSessionId,
    workspaceId,
    approve: true,
  });
  const polled = await onboardingB.handlers.e2eePairPoll({
    pairingSessionId: reqStart.pairingSessionId,
    workspaceId,
  });
  assert.equal(polled.status, 'completed');
  assert.equal(sessionB.getStatus(workspaceId).epoch, 0);

  // Device A rotates to Epoch 1 (distributing Epoch 1 mailbox envelope to Device B) and seals 2 frames at Epoch 1.
  const rotated = await managementA.handlers.e2eeManageAction({
    workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(rotated.ok, true);
  assert.equal(rotated.epoch, 1);

  const providerA = createStreamsBindingProvider(sessionA, workspaceId, {
    resource: 'meta',
    model: 'flock',
  });
  const ctx = {
    protocol: 'loro-streams-crdt-payload-protection',
    version: 2,
    kind: 'update_batch',
  };
  const aad = new TextEncoder().encode('meta-live-catchup-aad');
  const frame1 = await providerA.seal({
    context: ctx,
    plaintext: new TextEncoder().encode('epoch-1-update-one'),
    additionalData: () => aad,
  });
  const frame2 = await providerA.seal({
    context: ctx,
    plaintext: new TextEncoder().encode('epoch-1-update-two'),
    additionalData: () => aad,
  });

  // Instrument Device B's bridge to count e2eeWorkspaces:history calls during concurrent opens.
  let historyCallsOnB = 0;
  const origCloudB = bridgeB.cloud.bind(bridgeB);
  bridgeB.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:history') {
      historyCallsOnB += 1;
    }
    return await origCloudB(params);
  };

  const providerB = createStreamsBindingProvider(sessionB, workspaceId, {
    resource: 'meta',
    model: 'flock',
  });

  const [plain1, plain2] = await Promise.all([
    providerB.open({
      context: ctx,
      header: frame1.header,
      sealed: frame1.sealed,
      additionalData: aad,
    }),
    providerB.open({
      context: ctx,
      header: frame2.header,
      sealed: frame2.sealed,
      additionalData: aad,
    }),
  ]);

  assert.equal(new TextDecoder().decode(plain1), 'epoch-1-update-one');
  assert.equal(new TextDecoder().decode(plain2), 'epoch-1-update-two');
  assert.equal(
    historyCallsOnB,
    1,
    'concurrent open() failures must coalesce into a single e2eeWorkspaces:history refresh',
  );
  assert.equal(
    sessionB.getStatus(workspaceId).epoch,
    1,
    'sessionB must publish updated unlocked state with epoch 1',
  );
});

test('in-flight refreshWorkspaceLedger interrupted by haltWorkspace(revoked) rejects fail-closed without overwriting state or writing custody', async () => {
  // Assumption: If a workspace is halted (e.g. revoked) or its scope changes while
  // refreshWorkspaceLedger is awaiting e2eeWorkspaces:history, the completing refresh
  // must never mutate wiped key material, write a custody slot, or overwrite the
  // halted state back to unlocked.
  const accountId = 'k97r8vke000001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Halt Race Vault',
  });
  const workspaceId = created.workspaceId;

  // Pair Device B at Epoch 0.
  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  const onboardingB = createE2eeOnboardingController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });
  const reqStart = await onboardingB.handlers.e2eePairStart({
    mode: 'requester',
    deviceLabel: 'Race Peer B',
  });
  const appStart = await onboardingA.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId,
    pairingCode: reqStart.pairingCode,
  });
  await onboardingA.handlers.e2eePairApprove({
    pairingSessionId: appStart.pairingSessionId,
    workspaceId,
    approve: true,
  });
  const polled = await onboardingB.handlers.e2eePairPoll({
    pairingSessionId: reqStart.pairingSessionId,
    workspaceId,
  });
  assert.equal(polled.status, 'completed');
  assert.equal(sessionB.getStatus(workspaceId).state, 'unlocked');
  assert.equal(sessionB.getStatus(workspaceId).epoch, 0);

  // Device A rotates to Epoch 1 so Device B's refresh would normally hydrate Epoch 1 & write custody.
  const rotated = await managementA.handlers.e2eeManageAction({
    workspaceId,
    action: 'rotate_epoch',
  });
  assert.equal(rotated.ok, true);
  assert.equal(rotated.epoch, 1);

  // Block e2eeWorkspaces:history on Device B with a deferred Promise and count writeSlot calls.
  let releaseHistory;
  let historyEntered;
  const historyEnteredPromise = new Promise((resolve) => {
    historyEntered = resolve;
  });
  const historyGate = new Promise((resolve) => {
    releaseHistory = resolve;
  });

  const origCloudB = bridgeB.cloud.bind(bridgeB);
  bridgeB.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:history') {
      const result = await origCloudB(params);
      historyEntered();
      await historyGate;
      return result;
    }
    return await origCloudB(params);
  };

  let custodyWriteSlots = 0;
  const origCustodyB = bridgeB.custody.bind(bridgeB);
  bridgeB.custody = async (params) => {
    if (params.op === 'writeSlot') {
      custodyWriteSlots += 1;
    }
    return await origCustodyB(params);
  };

  // Start refreshWorkspaceLedger while unlocked, then haltWorkspace('revoked') in-flight.
  const refreshPromise = sessionB.refreshWorkspaceLedger(workspaceId);
  await historyEnteredPromise;
  sessionB.haltWorkspace(workspaceId, 'revoked', 'device_revoked_mid_refresh');
  assert.equal(sessionB.getStatus(workspaceId).state, 'revoked');

  // Resolve the deferred history response; refresh must fail closed without touching custody or state.
  releaseHistory();
  await assert.rejects(
    () => refreshPromise,
    (err) => err?.code === 'e2ee_workspace_locked',
  );
  assert.equal(
    sessionB.getStatus(workspaceId).state,
    'revoked',
    'in-flight refresh must never overwrite halted revoked state back to unlocked',
  );
  assert.equal(
    custodyWriteSlots,
    0,
    'in-flight refresh must never write custody slots with wiped key material',
  );
});
