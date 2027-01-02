import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { requireRotation } from './e2ee-rotation-helper.mjs';
import { pathToFileURL } from 'node:url';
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
  signWorkspaceScheduleDeclaration,
  streamIdToStreamsRoomIdentity,
  wrapProtectedStreamsClient,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import {
  createMemoryE2eeRpcStore,
  resetE2eeRpcState,
  sendE2eeMachineRpc,
  setE2eeRpcSession,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-rpc.ts';
import {
  acquireMobileRoostReplica,
  disposeEncryptedRoostReplicasForWorkspace,
  readMobileRoostSnapshot,
} from '../../../../packages/cloud-runtime/src/runtime/upstream-roost-history.ts';

async function loadBundledModule(entryPoint) {
  const bundle = await build({
    entryPoints: [entryPoint],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    plugins: [
      {
        name: 'loro-base64',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, (args) =>
            b.resolve('loro-crdt/base64', {
              kind: args.kind,
              resolveDir: args.resolveDir,
            }),
          );
        },
      },
    ],
    write: false,
  });
  const tmpFile = path.join(
    os.tmpdir(),
    `lody-interop-${crypto.randomUUID()}.mjs`,
  );
  await fs.writeFile(tmpFile, bundle.outputFiles[0].text, 'utf8');
  try {
    return await import(pathToFileURL(tmpFile).href);
  } finally {
    await fs.unlink(tmpFile).catch(() => {});
  }
}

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
                traceStalledReads = () => {}, resumeSessions = () => {}, stopSessions = () => {},
                stopEncryptedRoostSessionsForWorkspace = () => {};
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
              recordsHex: w.recordsHex.slice(params.args.fromIndex),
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
          // The service keeps a code's lookup id unique across accounts and requests.
          const previous = pairingSessions.get(params.args.lookupId);
          if (
            previous &&
            (previous.status === 'declined' ||
              previous.requestHex !== params.args.requestHex)
          )
            return { ok: false, errorCode: 'e2ee_account_pairing_conflict' };
          if (previous)
            return {
              ok: true,
              value: { requestId: previous.requestId, status: previous.status },
            };
          pairingSessions.set(params.args.lookupId, {
            requestId: `req-${params.args.lookupId.slice(0, 8)}`,
            status: 'pending',
            requestHex: params.args.requestHex,
            requestTagHex: params.args.requestTagHex,
            deviceName: params.args.deviceName,
            approvals: [],
          });
          const { requestId, status } = pairingSessions.get(
            params.args.lookupId,
          );
          return { ok: true, value: { requestId, status } };
        }
        if (params.path === 'e2eeAccountPairing:decline') {
          const row = [...pairingSessions.values()].find(
            (item) => item.requestId === params.args.requestId,
          );
          if (!row)
            return { ok: false, errorCode: 'e2ee_account_pairing_not_found' };
          Object.assign(row, { status: 'declined', approvals: [] });
          return { ok: true, value: { status: 'declined' } };
        }
        if (params.path === 'e2eeAccountPairing:read') {
          const s = pairingSessions.get(params.args.lookupId);
          return s ? { ok: true, value: s } : { ok: true, value: null };
        }
        if (params.path === 'e2eeAccountPairing:publish') {
          const s = pairingSessions.get(params.args.lookupId);
          if (!s) return { ok: false, errorCode: 'not_found' };
          // An exact resend is accepted; the same approval with other contents is not.
          const same = s.approvals.find(
            (item) => item.approvalTagHex === params.args.approvalTagHex,
          );
          if (same)
            return JSON.stringify(same.invitations) ===
              JSON.stringify(params.args.invitations)
              ? { ok: true, value: { deliveredWorkspaces: [] } }
              : { ok: false, errorCode: 'e2ee_account_pairing_conflict' };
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
        if (params.path === 'e2eeEpochStaging:stageGroup') {
          return { ok: true, value: { ok: true, group: params.args.group } };
        }
        // These tests cover mailbox delivery; staged groups have their own.
        if (params.path === 'e2eeEpochStaging:readGroup') {
          return { ok: true, value: null };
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
  await requireRotation(sessionA, bridgeA, created.workspaceId);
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

test('a revoked device rejoins through ordinary pairing as a new device', async () => {
  const accountId = 'k97rejnacc0001';
  const env = makeInMemoryCloudEnv(accountId);
  const device = () => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      session,
      pairing: createE2eeOnboardingController(deps).handlers,
      management: createE2eeManagementController(deps).handlers,
    };
  };
  const owner = device();
  const phone = device();
  const { workspaceId, genesisHash } = await owner.pairing.e2eeCreateWorkspace({
    name: 'Rejoin',
    recoveryPassword: 'test-recovery-password',
  });

  const pair = async () => {
    const request = await phone.pairing.e2eePairStart({
      mode: 'requester',
      workspaceId,
      deviceLabel: 'iPhone',
    });
    const incoming = await owner.pairing.e2eePairStart({
      mode: 'approver',
      workspaceId,
      pairingCode: request.pairingCode,
    });
    const before = await phone.pairing.e2eePairPoll({
      pairingSessionId: request.pairingSessionId,
      workspaceId,
    });
    assert.notEqual(before.status, 'completed', 'approval must be explicit');
    await owner.pairing.e2eePairApprove({
      pairingSessionId: incoming.pairingSessionId,
      workspaceId,
      approve: true,
    });
    const done = await phone.pairing.e2eePairPoll({
      pairingSessionId: request.pairingSessionId,
      workspaceId,
    });
    assert.equal(done.status, 'completed');
    return phone.session.requireUnlocked(workspaceId).deviceId;
  };

  const first = await pair();
  const revoked = await owner.management.e2eeManageAction({
    workspaceId,
    action: 'revoke_device',
    targetId: first,
  });
  assert.equal(revoked.ok, true);
  const halted = await phone.session.activateWorkspace(
    workspaceId,
    accountId,
    genesisHash,
  );
  assert.equal(halted.state, 'revoked');

  const second = await pair();
  assert.notEqual(second, first, 'the revoked identity must not come back');
  const reopened = await phone.session.activateWorkspace(
    workspaceId,
    accountId,
    genesisHash,
  );
  assert.equal(reopened.state, 'unlocked');
  assert.equal(reopened.epoch, revoked.epoch);
});

test('a join keeps waiting when opening the workspace fails in a way that is retried', async () => {
  const accountId = 'k97retryacc001';
  const env = makeInMemoryCloudEnv(accountId);
  const device = () => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const deps = { session, bridge, getAccountId: () => accountId };
    return { session, pairing: createE2eeOnboardingController(deps).handlers };
  };
  const owner = device();
  const phone = device();
  const { workspaceId } = await owner.pairing.e2eeCreateWorkspace({
    name: 'Retry',
    recoveryPassword: 'test-recovery-password',
  });
  const request = await phone.pairing.e2eePairStart({
    mode: 'requester',
    workspaceId,
    deviceLabel: 'iPhone',
  });
  const incoming = await owner.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
    pairingCode: request.pairingCode,
  });
  await phone.pairing.e2eePairPoll({
    pairingSessionId: request.pairingSessionId,
    workspaceId,
  });
  await owner.pairing.e2eePairApprove({
    pairingSessionId: incoming.pairingSessionId,
    workspaceId,
    approve: true,
  });

  // The identity is installed, but opening the workspace fails for now (offline).
  const { activateWorkspace, isRetryable } = phone.session;
  phone.session.activateWorkspace = async () => ({
    state: 'error',
    reason: 'e2ee_network_offline',
  });
  phone.session.isRetryable = () => true;
  const waiting = await phone.pairing.e2eePairPoll({
    pairingSessionId: request.pairingSessionId,
    workspaceId,
  });
  assert.equal(waiting.status, 'awaiting_keys', 'iOS stops polling on error');
  assert.equal(waiting.errorCode, undefined);

  phone.session.activateWorkspace = activateWorkspace;
  phone.session.isRetryable = isRetryable;
  const done = await phone.pairing.e2eePairPoll({
    pairingSessionId: request.pairingSessionId,
    workspaceId,
  });
  assert.equal(done.status, 'completed');
});

const joinsEveryApprovedWorkspace = async (t, { stalls }) => {
  const { e2eeProtocol } = await loadUpstreamE2ee();
  const accountId = 'k97scanacc0001';
  const env = makeInMemoryCloudEnv(accountId);
  const device = () => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      session,
      bridge,
      pairing: createE2eeOnboardingController(deps).handlers,
    };
  };
  const computer = device();
  const phone = device();
  const [first, second] = [
    await computer.pairing.e2eeCreateWorkspace({
      name: 'First',
      recoveryPassword: 'test-recovery-password',
    }),
    await computer.pairing.e2eeCreateWorkspace({
      name: 'Second',
      recoveryPassword: 'test-recovery-password',
    }),
  ];
  // A workspace this phone made itself stays open and is not asked for again.
  const own = await phone.pairing.e2eeCreateWorkspace({
    name: 'Own',
    recoveryPassword: 'test-recovery-password',
  });
  // One unreadable workspace must not stop the others.
  env.workspaces.set('ws-broken', { id: 'ws-broken' });
  const { cloud } = phone.bridge;
  phone.bridge.cloud = async (params) =>
    params.path === 'e2eeWorkspaces:history' &&
    params.args.workspaceId === 'ws-broken'
      ? { ok: false, errorCode: 'ledger_unavailable' }
      : cloud(params);

  // The computer shows one code; its approval covers both workspaces, as on desktop.
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId: second.workspaceId,
  });
  const request = await phone.pairing.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
    deviceLabel: 'iPhone',
  });
  assert.equal(request.status, 'awaiting_approval');
  const relayed = env.pairingSessions.get(request.pairingSessionId);
  const asked = e2eeProtocol.decodePairingRequest(
    hexToBytes(relayed.requestHex),
  ).success;
  assert.deepEqual(
    asked.rows.map((row) => bytesToHex(row.genesis)).sort(),
    [first.genesisHash, second.genesisHash].sort(),
  );
  const poll = () =>
    phone.pairing.e2eePairPoll({ pairingSessionId: request.pairingSessionId });
  assert.notEqual((await poll()).status, 'completed');

  for (const { workspaceId, genesisHash } of [second, first]) {
    await computer.session.activateWorkspace(
      workspaceId,
      accountId,
      genesisHash,
    );
    const incoming = await computer.pairing.e2eePairStart({
      mode: 'approver',
      workspaceId,
      pairingCode: shown.pairingCode,
    });
    await computer.pairing.e2eePairApprove({
      pairingSessionId: incoming.pairingSessionId,
      workspaceId,
      approve: true,
    });
  }
  const parts = relayed.approvals.map((item) => ({
    ...e2eeProtocol.decodePairingApproval(hexToBytes(item.approvalHex)).success,
    invitations: item.invitations,
  }));
  parts.sort((a, b) =>
    bytesToHex(a.rows[0].genesis) < bytesToHex(b.rows[0].genesis) ? -1 : 1,
  );
  const publish = (approverDeviceId) => {
    const secret = e2eeProtocol.parsePairingString(shown.pairingCode).success;
    const keys = e2eeProtocol.derivePairingKeys(secret).success;
    const approval = {
      requestDigest: parts[0].requestDigest,
      approverDeviceId,
      rows: parts.flatMap((part) => part.rows),
    };
    relayed.approvals = [
      {
        approvalHex: bytesToHex(
          e2eeProtocol.encodePairingApproval(approval).success,
        ),
        approvalTagHex: bytesToHex(
          e2eeProtocol.pairingApprovalTag(keys, approval).success,
        ),
        invitations: parts.flatMap((part) => part.invitations),
      },
    ];
  };
  const slot = (workspaceId) =>
    phone.bridge.slots.get(`${accountId}:${workspaceId}:device.sealed.v2`);

  publish(parts[1].approverDeviceId);
  const refused = await poll();
  assert.equal(refused.errorCode, 'e2ee_pairing_approver_mismatch');
  assert.equal(slot(first.workspaceId), undefined);
  assert.equal(slot(second.workspaceId), undefined);

  // The second row's ledger is late once: its keys must not be lost.
  publish(parts[0].approverDeviceId);
  const late = [...env.workspaces.values()].find(
    (item) => item.genesisHash === bytesToHex(parts[1].rows[0].genesis),
  );
  const records = late.recordsHex;
  late.recordsHex = records.slice(0, 1);
  for (let attempt = 0; attempt < 6; attempt += 1) {
    const waiting = await poll();
    assert.equal(waiting.status, 'awaiting_keys');
    assert.deepEqual(waiting.unfinishedWorkspaceIds, [late.id]);
  }
  if (stalls) {
    const later = Date.now() + 11 * 60_000;
    t.mock.method(Date, 'now', () => later);
    const partly = await poll();
    assert.equal(partly.status, 'completed');
    assert.deepEqual(partly.unfinishedWorkspaceIds, [late.id]);
    assert.notEqual(partly.completedWorkspaceId, late.id);
    assert.ok(slot(partly.completedWorkspaceId));
    assert.equal(slot(late.id), undefined);
    return;
  }
  late.recordsHex = records;

  const done = await poll();
  assert.equal(done.status, 'completed');
  assert.equal(done.unfinishedWorkspaceIds, undefined);
  assert.ok(
    [first.workspaceId, second.workspaceId].includes(done.completedWorkspaceId),
  );
  assert.equal(phone.session.currentWorkspaceId, own.workspaceId);
  assert.ok(phone.session.requireUnlocked(own.workspaceId));
  for (const { workspaceId, genesisHash } of [first, second]) {
    const opened = await phone.session.activateWorkspace(
      workspaceId,
      accountId,
      genesisHash,
    );
    assert.equal(opened.state, 'unlocked');
  }

  env.workspaces.delete('ws-broken');
  await assert.rejects(
    phone.pairing.e2eePairStart({
      mode: 'requester',
      pairingCode: shown.pairingCode,
    }),
    { code: 'e2ee_pairing_already_joined' },
  );
};

test('one scan joins every approved workspace and leaves the open one alone', (t) =>
  joinsEveryApprovedWorkspace(t, { stalls: false }));

test('a join stops at its expiry and names the workspace that did not finish', (t) =>
  joinsEveryApprovedWorkspace(t, { stalls: true }));

test('a join request ends at its own expiry, even when approved later', async (t) => {
  const accountId = 'k97expracc0001';
  const env = makeInMemoryCloudEnv(accountId);
  const device = () => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    return createE2eeOnboardingController({
      session,
      bridge,
      getAccountId: () => accountId,
    }).handlers;
  };
  const computer = device();
  const phone = device();
  const { workspaceId } = await computer.e2eeCreateWorkspace({
    name: 'Late',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await computer.e2eePairStart({ mode: 'approver', workspaceId });
  const { pairingSessionId } = await phone.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
  });
  await computer.e2eePairPoll({ pairingSessionId: shown.pairingSessionId });
  await computer.e2eePairApprove({
    pairingSessionId: shown.pairingSessionId,
    workspaceId,
    approve: true,
  });
  const later = Date.now() + 11 * 60_000;
  t.mock.method(Date, 'now', () => later);
  assert.equal(
    (await phone.e2eePairPoll({ pairingSessionId })).status,
    'expired',
  );
});

function pairingDevices(accountId, names) {
  const env = makeInMemoryCloudEnv(accountId);
  const devices = names.map(() => {
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const pairing = createE2eeOnboardingController({
      session,
      bridge,
      getAccountId: () => accountId,
    }).handlers;
    return { bridge, session, pairing };
  });
  return { env, devices };
}

test('a used pairing code is refused, and the same phone resumes its own request', async () => {
  const { devices } = pairingDevices('k97sedacc00001', ['pc', 'a', 'b']);
  const [computer, phone, other] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Used',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
  });
  const scan = (device) =>
    device.pairing.e2eePairStart({
      mode: 'requester',
      pairingCode: shown.qrPayload,
    });
  const first = await scan(phone);
  assert.deepEqual(await scan(phone), first);
  await assert.rejects(scan(other), {
    code: 'e2ee_account_pairing_conflict',
    retryable: false,
  });
});

/** Makes calls to `path` fail: before they arrive, or after, with the reply lost. */
function failCalls(bridge, path, kind) {
  const { cloud } = bridge;
  bridge.cloud = async (params) => {
    if (params.path !== path) return cloud(params);
    if (kind === 'reply-lost') await cloud(params);
    return { ok: false, errorCode: 'e2ee_cloud_unavailable' };
  };
  return () => {
    bridge.cloud = cloud;
  };
}

for (const kind of ['not-sent', 'reply-lost']) {
  test(`a join request without an answer is sent again, not waited for (${kind})`, async () => {
    const { env, devices } = pairingDevices(
      kind === 'not-sent' ? 'k97fa1acc00001' : 'k97fa1acc00002',
      ['pc', 'phone'],
    );
    const [computer, phone] = devices;
    const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
      name: 'Unsent',
      recoveryPassword: 'test-recovery-password',
    });
    const shown = await computer.pairing.e2eePairStart({
      mode: 'approver',
      workspaceId,
    });
    const { pairingSessionId } = shown;
    const request = { mode: 'requester', pairingCode: shown.qrPayload };
    const poll = async () =>
      (await phone.pairing.e2eePairPoll({ pairingSessionId })).status;
    const reconnect = failCalls(
      phone.bridge,
      'e2eeAccountPairing:submit',
      kind,
    );
    const started = await phone.pairing.e2eePairStart(request);
    assert.equal(started.status, 'sending');
    assert.equal(await poll(), 'sending');
    const arrived = env.pairingSessions.get(pairingSessionId)?.requestHex;
    assert.equal(arrived !== undefined, kind === 'reply-lost');
    assert.equal(
      (await phone.pairing.e2eePairStart(request)).safetyNumber,
      started.safetyNumber,
      'scanning again keeps the same keys',
    );

    reconnect();
    assert.equal(await poll(), 'awaiting_approval');
    if (arrived)
      assert.equal(
        env.pairingSessions.get(pairingSessionId).requestHex,
        arrived,
      );
    await computer.pairing.e2eePairPoll({ pairingSessionId });
    await computer.pairing.e2eePairApprove({
      pairingSessionId,
      workspaceId,
      approve: true,
    });
    assert.equal(await poll(), 'completed');
  });
}

test('a join request whose reply was lost can still be withdrawn', async () => {
  const { env, devices } = pairingDevices('k97stwdacc0001', ['pc', 'phone']);
  const [computer, phone] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Withdraw',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
  });
  const reconnect = failCalls(
    phone.bridge,
    'e2eeAccountPairing:submit',
    'reply-lost',
  );
  const { pairingSessionId } = await phone.pairing.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
  });
  reconnect();
  await phone.pairing.e2eePairApprove({ pairingSessionId, approve: false });
  assert.equal(env.pairingSessions.get(pairingSessionId).status, 'declined');
});

test('a workspace approved later in the same request is still added', async (t) => {
  const accountId = 'k97twapacc0001';
  const { env, devices } = pairingDevices(accountId, ['pc', 'phone']);
  const [computer, phone] = devices;
  const first = await computer.pairing.e2eeCreateWorkspace({
    name: 'First',
    recoveryPassword: 'test-recovery-password',
  });
  const second = await computer.pairing.e2eeCreateWorkspace({
    name: 'Second',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await phone.pairing.e2eePairStart({ mode: 'requester' });
  const { pairingSessionId } = shown;
  const allow = async ({ workspaceId, genesisHash }) => {
    await computer.session.activateWorkspace(
      workspaceId,
      accountId,
      genesisHash,
    );
    await computer.pairing.e2eePairStart({
      mode: 'approver',
      workspaceId,
      pairingCode: shown.pairingCode,
    });
    await computer.pairing.e2eePairApprove({
      pairingSessionId,
      workspaceId,
      approve: true,
    });
  };
  const slot = ({ workspaceId }) =>
    phone.bridge.slots.get(`${accountId}:${workspaceId}:device.sealed.v2`);
  const { setTimeout: wait } = globalThis;
  t.mock.method(globalThis, 'setTimeout', (work, ms, ...rest) =>
    wait(work, ms >= 10_000 ? 5 : ms, ...rest),
  );

  await allow(first);
  const joined = await phone.pairing.e2eePairPoll({ pairingSessionId });
  assert.equal(joined.status, 'completed');
  assert.equal(joined.completedWorkspaceId, first.workspaceId);
  assert.equal(slot(second), undefined);

  await allow(second);
  assert.equal(env.pairingSessions.get(pairingSessionId).approvals.length, 2);
  for (let turn = 0; turn < 400 && !slot(second); turn += 1) {
    await new Promise((resolve) => wait(resolve, 10));
  }
  assert.ok(slot(second), 'the second workspace was added without the page');
  for (const { workspaceId, genesisHash } of [second, first]) {
    const opened = await phone.session.activateWorkspace(
      workspaceId,
      accountId,
      genesisHash,
    );
    assert.equal(opened.state, 'unlocked');
  }
  await new Promise((resolve) => wait(resolve, 50));
  assert.equal(
    (await phone.pairing.e2eePairPoll({ pairingSessionId })).errorCode,
    'e2ee_pairing_session_missing',
    'the keys are dropped once every workspace is added',
  );
});

test('joining with a code a new device shows says it needs approval here', async () => {
  const { env, devices } = pairingDevices('k97newdacc0001', [
    'phone',
    'laptop',
    'tablet',
  ]);
  const [phone, laptop, tablet] = devices;
  const { workspaceId } = await phone.pairing.e2eeCreateWorkspace({
    name: 'Only',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await laptop.pairing.e2eePairStart({ mode: 'requester' });
  const relayed = env.pairingSessions.get(shown.pairingSessionId);
  const { requestHex } = relayed;

  // Neither a phone that is already in nor another new device can join with this code.
  for (const device of [phone, tablet]) {
    await assert.rejects(
      device.pairing.e2eePairStart({
        mode: 'requester',
        pairingCode: shown.qrPayload,
      }),
      { code: 'e2ee_pairing_shown_by_new_device' },
    );
  }
  assert.equal(relayed.requestHex, requestHex);
  assert.notEqual(
    (
      await laptop.pairing.e2eePairPoll({
        pairingSessionId: shown.pairingSessionId,
      })
    ).status,
    'completed',
    'scanning alone approves nothing',
  );

  // The same code then goes on as an approval, which still needs the person's decision.
  const incoming = await phone.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
    pairingCode: shown.qrPayload,
  });
  assert.equal(incoming.status, 'request_received');
  assert.equal(incoming.safetyNumber, shown.safetyNumber);
  await phone.pairing.e2eePairApprove({
    pairingSessionId: incoming.pairingSessionId,
    workspaceId,
    approve: true,
  });
  const joined = await laptop.pairing.e2eePairPoll({
    pairingSessionId: shown.pairingSessionId,
  });
  assert.equal(joined.status, 'completed');
});

for (const kind of ['not-sent', 'reply-lost']) {
  test(`an approval that could not be published can be tried again (${kind})`, async () => {
    const { env, devices } = pairingDevices(
      kind === 'not-sent' ? 'k97pbxacc00001' : 'k97pbxacc00002',
      ['pc', 'phone'],
    );
    const [computer, phone] = devices;
    const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
      name: 'Publish',
      recoveryPassword: 'test-recovery-password',
    });
    const { pairingSessionId, qrPayload } =
      await computer.pairing.e2eePairStart({ mode: 'approver', workspaceId });
    await phone.pairing.e2eePairStart({
      mode: 'requester',
      pairingCode: qrPayload,
    });
    await computer.pairing.e2eePairPoll({ pairingSessionId });
    const approve = () =>
      computer.pairing.e2eePairApprove({
        pairingSessionId,
        workspaceId,
        approve: true,
      });
    const reconnect = failCalls(
      computer.bridge,
      'e2eeAccountPairing:publish',
      kind,
    );
    await assert.rejects(approve(), { code: 'e2ee_cloud_unavailable' });
    const records = env.workspaces.get(workspaceId).recordsHex.length;
    reconnect();
    assert.equal((await approve()).status, 'approved');
    assert.equal(env.workspaces.get(workspaceId).recordsHex.length, records);
    assert.equal(env.pairingSessions.get(pairingSessionId).approvals.length, 1);
    assert.equal(
      (await phone.pairing.e2eePairPoll({ pairingSessionId })).status,
      'completed',
    );
  });
}

test('cancelling on the phone withdraws its request from the computer', async () => {
  const { env, devices } = pairingDevices('k97cance1acc01', ['pc', 'phone']);
  const [computer, phone] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Cancel',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
  });
  const { pairingSessionId } = await phone.pairing.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
  });
  // A request can be withdrawn by the device that sent it, never approved by it.
  await assert.rejects(
    phone.pairing.e2eePairApprove({
      pairingSessionId,
      workspaceId,
      approve: true,
    }),
    { code: 'e2ee_pairing_session_missing' },
  );
  await phone.pairing.e2eePairApprove({ pairingSessionId, approve: false });
  assert.equal(env.pairingSessions.get(pairingSessionId).status, 'declined');
  assert.equal(
    (await phone.pairing.e2eePairPoll({ pairingSessionId })).status,
    'expired',
  );
});

test('a second phone on the same code cannot withdraw the first one', async () => {
  const { env, devices } = pairingDevices('k97tw0acc00001', ['pc', 'a', 'b']);
  const [computer, phone, other] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Two phones',
    recoveryPassword: 'test-recovery-password',
  });
  const { qrPayload: pairingCode, pairingSessionId } =
    await computer.pairing.e2eePairStart({ mode: 'approver', workspaceId });
  const request = { mode: 'requester', pairingCode };
  await phone.pairing.e2eePairStart(request);
  await assert.rejects(other.pairing.e2eePairStart(request));
  await assert.rejects(
    other.pairing.e2eePairApprove({ pairingSessionId, approve: false }),
    { code: 'e2ee_pairing_session_missing' },
  );
  await other.pairing.e2eePairApprove({ pairingCode, approve: false });
  assert.equal(env.pairingSessions.get(pairingSessionId).status, 'pending');
});

test('withdrawing by pairingCode or attemptId cancels slow or timed-out e2eePairStart', async () => {
  const { env, devices } = pairingDevices('k97tm0tacc0001', [
    'pc',
    'phone',
    'shown',
  ]);
  const [computer, phone, shownPhone] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Timeout Withdraw',
    recoveryPassword: 'test-recovery-password',
  });

  // Case 1: submit is still in flight when the caller times out and closes the page.
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
  });
  let releaseSubmit;
  const submitStarted = new Promise((resolve) => {
    const { cloud } = phone.bridge;
    phone.bridge.cloud = async (params) => {
      if (params.path === 'e2eeAccountPairing:submit') {
        resolve();
        await new Promise((r) => {
          releaseSubmit = r;
        });
        phone.bridge.cloud = cloud;
      }
      return cloud(params);
    };
  });
  const startPromise = phone.pairing.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
    attemptId: 'attempt-slow-submit',
  });
  await submitStarted;
  await phone.pairing.e2eePairApprove({
    pairingCode: shown.qrPayload,
    attemptId: 'attempt-slow-submit',
    approve: false,
  });
  releaseSubmit();
  await assert.rejects(startPromise, { code: 'e2ee_pairing_cancelled' });
  assert.equal(
    env.pairingSessions.get(shown.pairingSessionId).status,
    'declined',
  );

  // Case 2: ledger verification is still in flight when requester-shows is closed.
  let releaseHistory;
  const historyStarted = new Promise((resolve) => {
    const { cloud } = shownPhone.bridge;
    shownPhone.bridge.cloud = async (params) => {
      if (params.path === 'e2eeWorkspaces:history') {
        resolve();
        await new Promise((r) => {
          releaseHistory = r;
        });
        shownPhone.bridge.cloud = cloud;
      }
      return cloud(params);
    };
  });
  const beforeSessions = env.pairingSessions.size;
  const ownCodeStart = shownPhone.pairing.e2eePairStart({
    mode: 'requester',
    attemptId: 'attempt-slow-history',
  });
  await historyStarted;
  await shownPhone.pairing.e2eePairApprove({
    attemptId: 'attempt-slow-history',
    approve: false,
  });
  releaseHistory();
  await assert.rejects(ownCodeStart, { code: 'e2ee_pairing_cancelled' });
  assert.equal(
    env.pairingSessions.size,
    beforeSessions,
    'aborted start must not submit a request afterwards',
  );
});

test('one Allow lets a new device into every chosen workspace', async (t) => {
  const { e2eeProtocol } = await loadUpstreamE2ee();
  const accountId = 'k97manyacc0001';
  const { env, devices } = pairingDevices(accountId, [
    'phone',
    'laptop',
    'other',
  ]);
  const [phone, laptop, other] = devices;
  const create = (device, name) =>
    device.pairing.e2eeCreateWorkspace({
      name,
      recoveryPassword: 'test-recovery-password',
    });
  const acme = await create(phone, 'Acme');
  const studio = await create(phone, 'Studio');
  const lab = await create(phone, 'Lab');
  await create(other, 'Elsewhere');
  const open = await create(phone, 'Open');
  const length = ({ workspaceId }) =>
    env.workspaces.get(workspaceId).recordsHex.length;
  const before = [acme, studio, lab, open].map(length);

  const shown = await laptop.pairing.e2eePairStart({ mode: 'requester' });
  const incoming = await phone.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId: open.workspaceId,
    pairingCode: shown.qrPayload,
  });
  assert.deepEqual(
    incoming.approvableWorkspaceIds.toSorted(),
    [acme, studio, lab, open].map((item) => item.workspaceId).toSorted(),
  );
  assert.equal(incoming.otherWorkspaceCount, 1);
  assert.deepEqual([acme, studio, lab, open].map(length), before);

  const approve = (chosen) =>
    phone.pairing.e2eePairApprove({
      pairingSessionId: incoming.pairingSessionId,
      workspaceId: open.workspaceId,
      workspaceIds: chosen.map((item) => item.workspaceId),
      approve: true,
    });
  await assert.rejects(approve([acme, { workspaceId: 'ws-unasked' }]), {
    code: 'e2ee_pairing_workspace_not_in_request',
  });
  assert.equal(length(acme), before[0]);

  // Studio cannot be reached at first. Acme goes ahead, and Allow again adds only Studio.
  const { cloud } = phone.bridge;
  phone.bridge.cloud = async (params) =>
    params.path === 'e2eeWorkspaces:appendRecord' &&
    params.args.workspaceId === studio.workspaceId
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  const partly = await approve([studio, acme]);
  assert.deepEqual(partly.unapprovedWorkspaceIds, [studio.workspaceId]);
  const admitted = length(acme);
  assert.ok(admitted > before[0]);
  phone.bridge.cloud = cloud;
  const rest = await approve([studio, acme]);
  assert.equal(rest.unapprovedWorkspaceIds, undefined);
  assert.equal(length(acme), admitted, 'Acme is not signed twice');

  // Nothing but the chosen workspaces changed, and the open one is still open.
  assert.equal(length(lab), before[2]);
  assert.equal(length(open), before[3]);
  assert.equal(phone.session.currentWorkspaceId, open.workspaceId);
  const { approvals } = env.pairingSessions.get(shown.pairingSessionId);
  const rows = approvals.map(({ approvalHex }) =>
    e2eeProtocol
      .decodePairingApproval(hexToBytes(approvalHex))
      .success.rows.map((row) => bytesToHex(row.genesis)),
  );
  assert.deepEqual(rows, [[acme.genesisHash], [studio.genesisHash]]);

  // The laptop goes on looking for the workspaces nobody allowed. That must not outlast this.
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const joined = await laptop.pairing.e2eePairPoll({
    pairingSessionId: shown.pairingSessionId,
  });
  assert.equal(joined.status, 'completed');
  for (const { workspaceId, genesisHash } of [acme, studio]) {
    const opened = await laptop.session.activateWorkspace(
      workspaceId,
      accountId,
      genesisHash,
    );
    assert.equal(opened.state, 'unlocked');
  }
});

test('workspaces allowed together arrive in one approval', async () => {
  const { e2eeProtocol } = await loadUpstreamE2ee();
  const { env, devices } = pairingDevices('k97manyacc0002', [
    'phone',
    'laptop',
  ]);
  const [phone, laptop] = devices;
  const made = [];
  for (const name of ['One', 'Two', 'Three']) {
    made.push(
      await phone.pairing.e2eeCreateWorkspace({
        name,
        recoveryPassword: 'test-recovery-password',
      }),
    );
  }
  const shown = await laptop.pairing.e2eePairStart({ mode: 'requester' });
  const incoming = await phone.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId: made[2].workspaceId,
    pairingCode: shown.qrPayload,
  });
  await phone.pairing.e2eePairApprove({
    pairingSessionId: incoming.pairingSessionId,
    workspaceIds: incoming.approvableWorkspaceIds,
    approve: true,
  });
  const { approvals } = env.pairingSessions.get(shown.pairingSessionId);
  assert.equal(approvals.length, 1);
  const { rows } = e2eeProtocol.decodePairingApproval(
    hexToBytes(approvals[0].approvalHex),
  ).success;
  assert.deepEqual(
    rows.map((row) => bytesToHex(row.genesis)),
    made.map((item) => item.genesisHash).toSorted(),
  );
  const joined = await laptop.pairing.e2eePairPoll({
    pairingSessionId: shown.pairingSessionId,
  });
  assert.equal(joined.status, 'completed');
  assert.equal(joined.unfinishedWorkspaceIds, undefined);
});

test('an approval whose reply was lost is finished, never taken back', async () => {
  const { env, devices } = pairingDevices('k97manyacc0003', [
    'phone',
    'laptop',
  ]);
  const [phone, laptop] = devices;
  const made = [];
  for (const name of ['One', 'Two']) {
    made.push(
      await phone.pairing.e2eeCreateWorkspace({
        name,
        recoveryPassword: 'test-recovery-password',
      }),
    );
  }
  const length = ({ workspaceId }) =>
    env.workspaces.get(workspaceId).recordsHex.length;
  const shown = await laptop.pairing.e2eePairStart({ mode: 'requester' });
  const start = () =>
    phone.pairing.e2eePairStart({
      mode: 'approver',
      workspaceId: made[1].workspaceId,
      pairingCode: shown.qrPayload,
    });

  // A list that cannot be read is an error, never "this phone opens none of them".
  const { cloud } = phone.bridge;
  phone.bridge.cloud = async (params) =>
    params.path === 'e2eeMembers:workspaces'
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  await assert.rejects(start(), { code: 'e2ee_cloud_unavailable' });
  phone.bridge.cloud = cloud;

  const { pairingSessionId, approvableWorkspaceIds } = await start();
  const decide = (approve) =>
    phone.pairing.e2eePairApprove({
      pairingSessionId,
      approve,
      ...(approve ? { workspaceIds: approvableWorkspaceIds } : {}),
    });
  let publications = 0;
  phone.bridge.cloud = async (params) => {
    const reply = await cloud(params);
    if (params.path !== 'e2eeAccountPairing:publish') return reply;
    publications += 1;
    if (publications === 1) throw new Error('reply lost');
    return reply;
  };
  await assert.rejects(decide(true), /reply lost/);
  const signed = made.map(length);
  await assert.rejects(decide(false), {
    code: 'e2ee_account_pairing_conflict',
  });

  // Two presses share one approval, and one more after it still gets its result.
  const [first, second] = await Promise.all([decide(true), decide(true)]);
  assert.equal(first.status, 'approved');
  assert.deepEqual(second, first);
  assert.equal(publications, 2);
  assert.deepEqual(await decide(true), { ok: true, status: 'approved' });
  assert.deepEqual(made.map(length), signed);
  const joined = await laptop.pairing.e2eePairPoll({
    pairingSessionId: shown.pairingSessionId,
  });
  assert.equal(joined.status, 'completed');
  assert.equal(joined.unfinishedWorkspaceIds, undefined);
});

test('a request the service no longer lists can still be finished', async () => {
  const { env, devices } = pairingDevices('k97manyacc0004', [
    'phone',
    'laptop',
  ]);
  const [phone, laptop] = devices;
  const create = (name) =>
    phone.pairing.e2eeCreateWorkspace({
      name,
      recoveryPassword: 'test-recovery-password',
    });
  const one = await create('One');
  const two = await create('Two');
  const shown = await laptop.pairing.e2eePairStart({ mode: 'requester' });
  const incoming = await phone.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId: two.workspaceId,
    pairingCode: shown.qrPayload,
  });
  const approve = () =>
    phone.pairing.e2eePairApprove({
      pairingSessionId: incoming.pairingSessionId,
      workspaceIds: [one.workspaceId, two.workspaceId],
      approve: true,
    });
  const { cloud } = phone.bridge;
  phone.bridge.cloud = async (params) =>
    params.path === 'e2eeWorkspaces:appendRecord' &&
    params.args.workspaceId === two.workspaceId
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  assert.deepEqual((await approve()).unapprovedWorkspaceIds, [two.workspaceId]);
  phone.bridge.cloud = async (params) =>
    params.path === 'e2eeAccountPairing:read'
      ? { ok: true, status: 200, value: null }
      : cloud(params);
  assert.equal((await approve()).unapprovedWorkspaceIds, undefined);
  assert.equal(
    env.pairingSessions.get(shown.pairingSessionId).approvals.length,
    2,
  );
});

test('only the request that was shown can be approved', async () => {
  const { env, devices } = pairingDevices('k97shwnacc0001', ['pc', 'a', 'b']);
  const [approver, shownPhone, otherPhone] = devices;
  const { workspaceId } = await approver.pairing.e2eeCreateWorkspace({
    name: 'Shown',
    recoveryPassword: 'test-recovery-password',
  });
  const recordCount = () => env.workspaces.get(workspaceId).recordsHex.length;
  const before = recordCount();
  for (const change of ['poll', 'approve', 'withdraw']) {
    const { qrPayload: pairingCode, pairingSessionId } =
      await approver.pairing.e2eePairStart({ mode: 'approver', workspaceId });
    const request = { mode: 'requester', pairingCode };
    await shownPhone.pairing.e2eePairStart(request);
    const poll = () => approver.pairing.e2eePairPoll({ pairingSessionId });
    assert.equal((await poll()).status, 'request_received');
    assert.equal((await poll()).status, 'request_received');

    // Another holder of the code gets its own valid request in under the same request id.
    const relayed = env.pairingSessions.get(pairingSessionId);
    const { requestId } = relayed;
    env.pairingSessions.delete(pairingSessionId);
    if (change !== 'withdraw') {
      await otherPhone.pairing.e2eePairStart(request);
      env.pairingSessions.get(pairingSessionId).requestId = requestId;
    }
    if (change === 'poll') {
      assert.equal((await poll()).errorCode, 'e2ee_pairing_tampered');
    }
    const code = {
      poll: 'e2ee_pairing_session_missing',
      approve: 'e2ee_pairing_tampered',
      withdraw: 'e2ee_pairing_expired',
    }[change];
    await assert.rejects(
      approver.pairing.e2eePairApprove({
        pairingSessionId,
        workspaceId,
        approve: true,
      }),
      { code },
    );
    assert.equal(recordCount(), before, 'No device may be admitted');
  }
});

test('a cancel during the install never stores a wiped identity', async () => {
  const accountId = 'k97raceacc0001';
  const { devices } = pairingDevices(accountId, ['pc', 'phone']);
  const [computer, phone] = devices;
  const { workspaceId } = await computer.pairing.e2eeCreateWorkspace({
    name: 'Race',
    recoveryPassword: 'test-recovery-password',
  });
  const shown = await computer.pairing.e2eePairStart({
    mode: 'approver',
    workspaceId,
  });
  const { pairingSessionId } = await phone.pairing.e2eePairStart({
    mode: 'requester',
    pairingCode: shown.qrPayload,
  });
  await computer.pairing.e2eePairPoll({ pairingSessionId });
  await computer.pairing.e2eePairApprove({
    pairingSessionId,
    workspaceId,
    approve: true,
  });
  const { cloud } = phone.bridge;
  phone.bridge.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:history') {
      phone.bridge.cloud = cloud;
      await phone.pairing.e2eePairApprove({ pairingSessionId, approve: false });
    }
    return cloud(params);
  };
  assert.equal(
    (await phone.pairing.e2eePairPoll({ pairingSessionId })).status,
    'cancelled',
  );
  assert.equal(
    phone.bridge.slots.get(`${accountId}:${workspaceId}:device.sealed.v2`),
    undefined,
  );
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
    recoveryPassword: 'test-recovery-password',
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
  const polledClaim = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: created.workspaceId,
    offerId: offerRes.offerId,
  });
  assert.equal(polledClaim.status, 'claimed');
  assert.equal(polledClaim.autoApproved, false);
  const pollRes = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'approve',
    machineId: polledClaim.machineId,
    confirmationSummary: polledClaim.confirmationSummary,
    workspaceId: created.workspaceId,
    offerId: offerRes.offerId,
  });
  assert.equal(pollRes.status, 'approved');
  assert.equal(pollRes.autoApproved, false);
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
    recoveryPassword: 'test-recovery-password',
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

  await requireRotation(sessionA, bridgeA, created.workspaceId);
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

async function startEncryptedStreamsTestServer(bucketId, hooks = {}) {
  const streams = new Map(); // streamId -> Uint8Array[] (appended framed wire bodies)
  const contentTypes = new Map(); // streamId -> string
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
      const existed = streams.has(streamId);
      if (!existed) streams.set(streamId, []);
      if (req.headers['content-type']) {
        contentTypes.set(streamId, String(req.headers['content-type']));
      }
      res.writeHead(existed ? 200 : 201, {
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
      if (req.headers['content-type'] && !contentTypes.has(streamId)) {
        contentTypes.set(streamId, String(req.headers['content-type']));
      }
      const isJson = contentTypes.get(streamId)?.includes('application/json');
      const total = isJson
        ? list.length
        : list.reduce((s, b) => s + b.byteLength, 0);
      res.writeHead(200, {
        'Stream-Next-Offset': padOffset(total),
      });
      res.end();
      if (hooks.onAppend) {
        Promise.resolve(
          hooks.onAppend(streamId, body, { streams, contentTypes }),
        ).catch(() => {});
      }
      return;
    }
    const list = streams.get(streamId);
    if (!list) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ code: 'not_found' }));
      return;
    }
    const isJson = contentTypes.get(streamId)?.includes('application/json');
    const total = isJson
      ? list.length
      : list.reduce((s, b) => s + b.byteLength, 0);
    const tailOffset = padOffset(total);
    if (hooks.onRead?.(streamId, req.method, parsed.searchParams) === false) {
      res.destroy();
      return;
    }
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
    if (isJson) {
      const startIndex = offsetParam === '-1' ? 0 : Number(offsetParam) || 0;
      const items = list
        .slice(startIndex)
        .map((b) => JSON.parse(new TextDecoder().decode(b)));
      if (liveParam && items.length === 0) {
        res.writeHead(204, {
          'Stream-Next-Offset': tailOffset,
          'Stream-Up-To-Date': 'true',
        });
        res.end();
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'application/json',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(JSON.stringify(items));
      return;
    }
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
    recoveryPassword: 'test-recovery-password',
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
    recoveryPassword: 'test-recovery-password',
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
      await requireRotation(sessionA, bridgeA, workspaceId);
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
    recoveryPassword: 'test-recovery-password',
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
  await requireRotation(sessionA, bridgeA, workspaceId);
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
    recoveryPassword: 'test-recovery-password',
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
  await requireRotation(sessionA, bridgeA, workspaceId);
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
    if (params.operation === 'writeSlot') {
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

test('E2EE machineRpc routes admitted feature RPCs (including session/edit-and-resend) over encrypted e2ee-rpc streams and fails closed on disallowed methods', async () => {
  // Assumption: On E2EE workspaces, machineRpc uses upstream makeE2eeRpcClient over
  // e2ee-rpc:req / e2ee-rpc:res with byte-level upstream compatibility, never touches
  // plaintext :rpc:req:, and rejects non-allowlisted methods fail-closed.
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97rpc00000001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Encrypted RPC Vault',
    recoveryPassword: 'test-recovery-password',
  });
  const workspaceId = created.workspaceId;
  const machineId = 'machine-e2ee-rpc-1';

  // Admit a machine device into the workspace ledger via e2eeMachineOffer
  // (Tag 4 AdmitDevice kind:machine) so upstream makeE2eeRpcClient recognizes it.
  const offerRes = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId,
    label: 'Test RPC Machine',
    deploymentUrl: 'https://convex.selfhost.local/',
    ingressUrl: 'https://worker.selfhost.local/',
  });
  assert.equal(offerRes.status, 'pending');
  const storedOffer = env.machineOffers.get(offerRes.offerId).offer;
  const machineSeeds = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  const machineKeySet =
    upstream.e2eeProtocol.deriveDeviceKeySet(machineSeeds).success;
  const machineBundle = machineKeySet.bundle;
  const machineDeviceIdHex = bytesToHex(machineKeySet.deviceId);
  const machineTransportHex = bytesToHex(machineBundle.transportPublicKey);
  const matA = sessionA.requireUnlocked(workspaceId);
  const derivedA = upstream.e2eeProtocol.deriveDeviceKeySet(matA.seeds);
  assert.equal(derivedA._tag, 'Success');
  const bundleA = derivedA.success.bundle;
  const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(matA.genesisHash),
  );
  const membershipVal = upstream.e2eeProtocol.Bytes.membershipId(
    hexToBytes(storedOffer.membershipId),
  ).success;
  const { credentialHash: machineCredHash } = generateDeviceCredential();
  const { evidenceHex, bindingSignature } = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const machineSigner = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: machineSeeds.signatureSeed,
          encryptionPublicKey: machineBundle.encryptionPublicKey,
          transportPublicKey: machineBundle.transportPublicKey,
        });
        const prepared = yield* upstream.e2eeProtocol.prepareDeviceAdmission({
          genesis: genesisRes.success,
          membershipId: membershipVal,
          kind: 'machine',
          machineId,
          signer: machineSigner,
        });
        const bindingSig =
          yield* upstream.e2eeDeviceSignature.signDeviceCredentialBindingV2(
            {
              genesis: hexToBytes(created.genesisHash),
              pairingSessionId: hexToBytes(offerRes.offerId),
              deviceId: machineKeySet.deviceId,
              credentialHash: hexToBytes(machineCredHash),
            },
            machineSigner,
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
  const claimMac = await upstream.e2eeRemotePairing.remoteMachineClaimMacV1({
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
  offerEntry.machineName = 'Test RPC Machine';
  const polledClaim = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId,
    offerId: offerRes.offerId,
  });
  assert.equal(polledClaim.status, 'claimed');
  assert.equal(polledClaim.autoApproved, false);
  const pollRes = await onboardingA.handlers.e2eeMachineOffer({
    operation: 'approve',
    machineId: polledClaim.machineId,
    confirmationSummary: polledClaim.confirmationSummary,
    workspaceId,
    offerId: offerRes.offerId,
  });
  assert.equal(pollRes.status, 'approved');
  await sessionA.refreshWorkspaceLedger(workspaceId);

  // Build an upstream machine-side E2eeRpcClient to verify byte-level compatibility.
  const freshMatA = sessionA.requireUnlocked(workspaceId);
  const epoch0Key = Uint8Array.from(freshMatA.epochKeys.get(0));
  const machineRpcClient = upstream.e2eeRpcClient.makeE2eeRpcClient({
    workspaceId,
    requesterDevice: machineTransportHex,
    originals: createMemoryE2eeRpcStore(),
    ledger: () => Effect.succeed(freshMatA.verifiedLedger),
    signIntent: () => Effect.fail(new Error('not_used')),
    binding: (resource) =>
      Effect.gen(function* () {
        const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: machineSeeds.signatureSeed,
          encryptionPublicKey: machineBundle.encryptionPublicKey,
          transportPublicKey: machineBundle.transportPublicKey,
        });
        return yield* upstream.e2eeLoroStreams.makeRealtimeContentBinding({
          genesis: genesisRes.success,
          resource,
          signer,
          ledger: () => Effect.succeed(freshMatA.verifiedLedger),
          readEpochKey: () =>
            Effect.fromResult(
              upstream.e2eeProtocol.Bytes.epochKey(Uint8Array.from(epoch0Key)),
            ),
        });
      }),
  });

  const bucketId = 'lody-e2ee-content';
  const expectedReqStream = upstream.e2eeRpcResource.e2eeRpcRequestStream(
    workspaceId,
    machineId,
  );
  const expectedResStream = upstream.e2eeRpcResource.e2eeRpcResponseStream(
    workspaceId,
    bytesToHex(bundleA.transportPublicKey),
  );
  const openedMethods = [];
  const replyReads = [];
  let failReplyReads = '';

  const server = await startEncryptedStreamsTestServer(bucketId, {
    onRead: (streamId, httpMethod, query) => {
      if (streamId !== expectedResStream) return true;
      if (httpMethod === 'GET') replyReads.push(query.get('offset'));
      return httpMethod !== failReplyReads;
    },
    onAppend: async (streamId, body, { streams, contentTypes }) => {
      if (streamId !== expectedReqStream) return;
      const envJson = JSON.parse(new TextDecoder().decode(body));
      const opened = await Effect.runPromise(
        Effect.scoped(machineRpcClient.openFeature(machineId, envJson.frame)),
      );
      if (!opened) return;
      openedMethods.push(opened.input.request.method);
      const outcome =
        opened.input.request.method === 'session/edit-and-resend'
          ? {
              ok: true,
              result: {
                type: 'session/edit-and-resend_response',
                sessionId: opened.input.request.params.sessionId,
                replacementUserTurnId:
                  opened.input.request.params.replacementUserTurnId,
                success: true,
              },
            }
          : {
              ok: true,
              result: { status: 'ok', echoed: opened.input.request.method },
            };
      const responseFrames = await Effect.runPromise(
        machineRpcClient.sealFeatureResult(machineId, opened, outcome),
      );
      const resList = streams.get(expectedResStream) ?? [];
      contentTypes.set(expectedResStream, 'application/json');
      for (const frame of responseFrames) {
        resList.push(
          new TextEncoder().encode(
            JSON.stringify({ id: opened.requestId, frame: bytesToHex(frame) }),
          ),
        );
      }
      streams.set(expectedResStream, resList);
    },
  });

  setE2eeRpcSession(sessionA);
  try {
    const grant = async () => ({
      token: 'e2ee-streams-token',
      gatewayBaseUrl: server.baseUrl,
      bucketId,
      encrypted: true,
    });

    // 1. Admitted feature RPC: session/edit-and-resend (strict schema + encrypted channel).
    const editReply = await sendE2eeMachineRpc({
      session: sessionA,
      workspaceId,
      machineId,
      method: 'session/edit-and-resend',
      params: {
        sessionId: 'sess-e2ee-1',
        expectedUserTurnId: 'turn-old-1',
        replacementUserTurnId: 'turn-new-2',
        requestedByUserId: accountId,
        timestamp: new Date().toISOString(),
        inputConfig: {
          prompt: 'edited prompt',
          inputBlocks: [{ type: 'text', text: 'edited prompt' }],
        },
      },
      getGrant: grant,
      signal: AbortSignal.timeout(10_000),
    });
    assert.equal(editReply.error, undefined);
    assert.equal(editReply.result?.success, true);
    assert.equal(editReply.result?.replacementUserTurnId, 'turn-new-2');
    assert.deepEqual(openedMethods, ['session/edit-and-resend']);

    // Verify no plaintext :rpc:req: or :rpc:res: stream was ever touched!
    for (const streamId of server.streams.keys()) {
      assert.equal(
        streamId.includes(':rpc:'),
        false,
        `must never touch plaintext :rpc: stream, saw ${streamId}`,
      );
    }
    assert.equal(server.streams.has(expectedReqStream), true);
    assert.equal(server.streams.has(expectedResStream), true);

    // 2. Non-allowlisted method fails closed without hitting any stream.
    await assert.rejects(
      () =>
        sendE2eeMachineRpc({
          session: sessionA,
          workspaceId,
          machineId,
          method: 'mcp/list-tools',
          params: { sessionId: 'sess-e2ee-1' },
          getGrant: grant,
          signal: AbortSignal.timeout(5_000),
        }),
      (err) => err?.code === 'e2ee_rpc_method_not_allowed',
    );
    assert.equal(machineDeviceIdHex.length, 64);

    // 3. A fresh launch must not download the day of replies the stream still holds.
    const replies = server.streams.get(expectedResStream);
    const call = (onTiming) =>
      sendE2eeMachineRpc({
        session: sessionA,
        workspaceId,
        machineId,
        method: 'session/edit-and-resend',
        params: {
          sessionId: 'sess-e2ee-1',
          expectedUserTurnId: 'turn-old-1',
          replacementUserTurnId: 'turn-new-2',
          requestedByUserId: accountId,
          timestamp: new Date().toISOString(),
          inputConfig: {
            prompt: 'edited prompt',
            inputBlocks: [{ type: 'text', text: 'edited prompt' }],
          },
        },
        getGrant: grant,
        signal: AbortSignal.timeout(15_000),
        onTiming,
      });
    const relaunch = () => {
      resetE2eeRpcState();
      replyReads.length = 0;
      return replies.length;
    };
    const old = { id: 'ab'.repeat(16), frame: 'cd'.repeat(200) };
    for (let i = 0; i < 50; i++) {
      replies.push(new TextEncoder().encode(JSON.stringify(old)));
    }
    let end = relaunch();
    const stages = [];
    const first = await call((stage, ms) => stages.push([stage, ms]));
    assert.equal(first.result?.success, true);
    assert.equal(Number(replyReads[0]), end);
    assert.deepEqual(
      stages.map(([stage]) => stage),
      ['prepare', 'grant', 'channel', 'send', 'reply'],
    );
    assert.ok(stages.every(([, ms]) => Number.isInteger(ms) && ms >= 0));

    // 4. When the end is unknown, read everything rather than miss the reply.
    relaunch();
    failReplyReads = 'HEAD';
    assert.equal((await call()).result?.success, true);
    assert.equal(replyReads[0], '-1');

    // 5. After a failed read, continue where it stopped: the reply may already be there.
    end = relaunch();
    failReplyReads = 'GET';
    await assert.rejects(() => call());
    assert.ok(replies.length > end, 'the unread reply is in the stream');
    failReplyReads = '';
    replyReads.length = 0;
    assert.equal((await call()).result?.success, true);
    assert.equal(Number(replyReads[0]), end);
  } finally {
    setE2eeRpcSession(undefined);
    resetE2eeRpcState();
    await server.close();
  }
});

test('E2EE Schedules write signed scheduleAuthorizations (kind=3) on create, edit, and manual run, and fail closed without signer', async () => {
  // Assumption: Every non-pause Schedule write and manual run on an E2EE workspace
  // appends a verifiable E2EE_INTENT_KIND.scheduleDeclaration (kind=3) record into
  // doc.getList('scheduleAuthorizations') in the same commit; missing signer fails closed.
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97sched000001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Encrypted Schedules Vault',
    recoveryPassword: 'test-recovery-password',
  });
  const workspaceId = created.workspaceId;
  const bucketId = 'lody-e2ee-content';
  const server = await startEncryptedStreamsTestServer(bucketId);

  try {
    const getGrant = async () => ({
      token: 'e2ee-sched-token',
      gatewayBaseUrl: server.baseUrl,
      bucketId,
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        wrapProtectedStreamsClient(client, {
          session: sessionA,
          workspaceId,
          room: streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    const { scheduleRepository, scheduleStreams } = await loadBundledModule(
      'packages/cloud-runtime/src/runtime/schedules.ts',
    );
    const signal = AbortSignal.timeout(15_000);
    // Missing signer on protectedContent must fail closed before writing anything.
    const unsignedStreams = scheduleStreams(workspaceId, getGrant, signal, {
      protectedContent: true,
    });
    const unsignedRepo = scheduleRepository(unsignedStreams);
    const baseDraft = {
      title: 'Daily E2EE Digest',
      prompt: 'Summarize encrypted updates',
      machineId: 'machine-sched-1',
      agent: { agentConfigId: 'cfg-1' },
      destination: { kind: 'own_session', epoch: 1 },
      trigger: { kind: 'manual' },
    };
    await assert.rejects(
      () =>
        unsignedRepo.save({
          scheduleId: 'sched_e2ee_fail',
          draft: baseDraft,
          actorId: accountId,
          now: 1_700_000_000_000,
          activationId: 'act_fail_1',
          activityId: 'ev_fail_1',
          create: true,
        }),
      (err) => err?.code === 'e2ee_schedule_signing_unavailable',
    );
    assert.equal(
      server.streams.size,
      0,
      'failed unsigned write must not touch Streams',
    );

    // Signed E2EE schedules: create -> edit -> manual run.
    const signedStreams = scheduleStreams(workspaceId, getGrant, signal, {
      protectedContent: true,
      signScheduleDeclaration: (document, manualRunKey) =>
        signWorkspaceScheduleDeclaration(
          sessionA,
          workspaceId,
          document,
          manualRunKey,
        ),
    });
    const repo = scheduleRepository(signedStreams);
    const createdDoc = await repo.save({
      scheduleId: 'sched_e2ee_1',
      draft: baseDraft,
      actorId: accountId,
      now: 1_700_000_000_000,
      activationId: 'act_1',
      activityId: 'ev_1',
      create: true,
    });
    const editedDoc = await repo.save({
      scheduleId: 'sched_e2ee_1',
      draft: { ...baseDraft, prompt: 'Summarize encrypted updates v2' },
      actorId: accountId,
      now: 1_700_000_010_000,
      activationId: 'act_2',
      activityId: 'ev_2',
      create: false,
    });
    await repo.requestRun({
      scheduleId: 'sched_e2ee_1',
      actorId: accountId,
      manualRunId: 'manual_run_1',
      now: 1_700_000_020_000,
    });

    // Bootstrap the encrypted schedule stream via protected client and verify scheduleAuthorizations!
    const schedStreamId = `${workspaceId}:schedule:sched_e2ee_1`;
    const rawClient = new StreamsClient({
      url: `${server.baseUrl}/ds/${encodeURIComponent(bucketId)}/${encodeURIComponent(schedStreamId)}`,
      auth: async () => 'e2ee-sched-token',
    });
    const protectedClient = wrapProtectedStreamsClient(rawClient, {
      session: sessionA,
      workspaceId,
      room: streamIdToStreamsRoomIdentity(workspaceId, schedStreamId),
    });
    const boot = await protectedClient.bootstrap();
    assert.equal(boot.ok, true);
    const doc = new LoroDoc();
    for (const part of boot.result.updates) {
      for (const frame of decodeFrames(part.body)) doc.import(frame);
    }
    const auths = doc.getList('scheduleAuthorizations').toJSON();
    assert.equal(
      auths.length,
      3,
      'create + edit + manual run must append 3 signed authorizations',
    );
    assert.equal(auths[0].kind, 'definition');
    assert.equal(auths[1].kind, 'definition');
    assert.equal(auths[2].kind, 'manual');
    const expectedManualKey = upstream.scheduleRegistry.manualScheduleRunKey(
      'sched_e2ee_1',
      'manual_run_1',
    );
    assert.equal(auths[2].manualRunKey, expectedManualKey);

    // Cryptographically verify both latest definition intent and manual run intent against upstream ledger!
    const matA = sessionA.requireUnlocked(workspaceId);
    const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
      hexToBytes(matA.genesisHash),
    );
    const signerPublicKey = upstream.e2eeProtocol.deriveDeviceKeySet(matA.seeds)
      .success.bundle.signingPublicKey;
    for (const [docSnap, authRec, manualKey] of [
      [createdDoc, auths[0], undefined],
      [editedDoc, auths[1], undefined],
      [editedDoc, auths[2], expectedManualKey],
    ]) {
      const decoded = upstream.e2eeExecutionIntent.decodeE2eeIntentRecord(
        authRec.e2eeIntent,
      );
      assert.ok(decoded, 'e2eeIntent must decode cleanly');
      assert.equal(
        decoded.kind,
        upstream.e2eeExecutionIntent.E2EE_INTENT_KIND.scheduleDeclaration,
      );
      const subject = upstream.e2eeExecutionIntent.scheduleDeclarationSubject(
        docSnap,
        manualKey,
      );
      assert.equal(authRec.definitionFingerprint, subject.contentDigest);
      const headRes = upstream.e2eeProtocol.Bytes.recordHash(
        decoded.ledgerHead,
      );
      assert.equal(headRes._tag, 'Success');
      const verified = upstream.e2eeProtocol.verifyExecutionIntent(
        {
          kind: subject.kind,
          genesis: genesisRes.success,
          workspaceId,
          targetMachineId: subject.targetMachineId,
          scope: subject.scope,
          messageId: subject.messageId,
          contentDigest: hexToBytes(subject.contentDigest),
          ledgerPosition: decoded.ledgerPosition,
          ledgerHead: headRes.success,
        },
        signerPublicKey,
        decoded.signature,
      );
      assert.equal(verified._tag, 'Success');
    }
  } finally {
    await server.close();
  }
});

test('E2EE security boundaries: sessionSharing rejects non-plaintext mode and Roost fails closed on missing/locked/revoked/mismatched/default-bucket access', async () => {
  // Assumption: (1) sessionSharing handler refuses any non-plaintext workspaceMode in
  // the runtime itself; (2) Roost history replicas enforce fail-closed mode, lock,
  // revocation, and non-'lody' bucket guards before making any network request.
  const handlers = new Map();
  const mockCtx = {
    channel: {
      handle: (name, fn) => handlers.set(name, fn),
      emit: () => {},
    },
    state: {
      workspace: 'ws-e2ee-guard',
      userId: 'user-1',
      workspaceMode: 'e2ee',
      metaReplica: undefined,
      unhealthy: new Set(),
      catalogs: new Map(),
      machineReplicas: new Map(),
    },
    getGrant: async () => ({
      token: 'tok',
      gatewayBaseUrl: 'http://127.0.0.1:1',
      encrypted: true,
    }),
    broker: async () => {
      throw new Error('broker must never be called for E2EE sessionSharing');
    },
  };
  const { registerSharing } = await loadBundledModule(
    'packages/cloud-runtime/src/runtime/handlers/sharing.ts',
  );
  registerSharing(mockCtx);
  const shareHandler = handlers.get('sessionSharing');
  assert.ok(shareHandler);
  await assert.rejects(
    () =>
      shareHandler({
        workspaceId: 'ws-e2ee-guard',
        action: 'create',
        sessionId: 's-1',
      }),
    /e2ee_sharing_disabled/,
  );

  // Roost fail-closed without E2EE session, on plaintext/encrypted mode mismatch,
  // and on locked/revoked workspaces before making any network request.
  let fetchCalls = 0;
  const countingFetch = async () => {
    fetchCalls += 1;
    throw new Error('must never fetch');
  };
  assert.throws(
    () =>
      acquireMobileRoostReplica({
        accountId: 'user-1',
        workspaceId: 'ws-e2ee-guard',
        sessionId: 'roost-sess-1',
        encrypted: true,
        getGrant: async () => ({
          token: 'tok',
          gatewayBaseUrl: 'http://127.0.0.1:1',
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: AbortSignal.timeout(5_000),
        webSocketEnabled: false,
        fetch: countingFetch,
      }),
    (err) => err?.code === 'e2ee_workspace_locked',
  );
  await assert.rejects(
    () =>
      readMobileRoostSnapshot({
        accountId: 'user-1',
        workspaceId: 'ws-e2ee-guard',
        sessionId: 'roost-sess-2',
        getGrant: async () => ({
          token: 'tok',
          gatewayBaseUrl: 'http://127.0.0.1:1',
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: AbortSignal.timeout(5_000),
        webSocketEnabled: false,
        fetch: countingFetch,
      }),
    (err) => err?.code === 'e2ee_mode_mismatch',
  );

  const env = makeInMemoryCloudEnv('user-1');
  const controller = new E2eeSessionController(env.makeDeviceBridge());
  controller.onScopeChange('ws-e2ee-guard', 'user-1', 'e2ee');
  assert.throws(
    () =>
      acquireMobileRoostReplica({
        accountId: 'user-1',
        workspaceId: 'ws-e2ee-guard',
        sessionId: 'roost-sess-3',
        encrypted: true,
        e2eeSession: controller,
        getGrant: async () => ({
          token: 'tok',
          gatewayBaseUrl: 'http://127.0.0.1:1',
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: AbortSignal.timeout(5_000),
        webSocketEnabled: false,
        fetch: countingFetch,
      }),
    (err) => err?.code === 'e2ee_workspace_locked',
  );
  controller.haltWorkspace('ws-e2ee-guard', 'revoked', 'revoked');
  assert.throws(
    () =>
      acquireMobileRoostReplica({
        accountId: 'user-1',
        workspaceId: 'ws-e2ee-guard',
        sessionId: 'roost-sess-4',
        encrypted: true,
        e2eeSession: controller,
        getGrant: async () => ({
          token: 'tok',
          gatewayBaseUrl: 'http://127.0.0.1:1',
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: AbortSignal.timeout(5_000),
        webSocketEnabled: false,
        fetch: countingFetch,
      }),
    (err) => err?.code === 'e2ee_device_revoked',
  );
  await disposeEncryptedRoostReplicasForWorkspace('ws-e2ee-guard', {
    deleteDatabase: true,
  });
  assert.equal(
    fetchCalls,
    0,
    'encrypted Roost refusal must never touch network',
  );
});

test('E2EE guest role preservation, best-effort reportDeviceProfile dedup, and owner-only deleteWorkspace', async () => {
  // Assumption: (1) e2eeManageList preserves 'guest' role instead of folding to 'member';
  // (2) unlock reports device profile once per (workspaceId, deviceId) with exact Convex schema
  //     and failure never blocks unlock;
  // (3) delete_workspace refuses non-owners, preserves local state on workspace_deletion_in_progress,
  //     and wipes local custody + in-memory material while retaining pinnedEncrypted after { deleted: true }.
  const accountId = 'k97g8est000001';
  const env = makeInMemoryCloudEnv(accountId);
  const bridge = env.makeDeviceBridge();
  const profileCalls = [];
  let deleteMode = 'in_progress';
  let deleteWorkspaceCalls = 0;
  let custodyDeletes = 0;

  const origCloud = bridge.cloud.bind(bridge);
  bridge.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:reportDeviceProfile') {
      profileCalls.push(params.args);
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeWorkspaces:deleteWorkspace') {
      deleteWorkspaceCalls += 1;
      if (deleteMode === 'in_progress') {
        return { ok: false, errorCode: 'workspace_deletion_in_progress' };
      }
      return {
        ok: true,
        value: { workspaceId: params.args.workspaceId, deleted: true },
      };
    }
    return await origCloud(params);
  };
  const origCustody = bridge.custody.bind(bridge);
  bridge.custody = async (params) => {
    if (
      params.operation === 'clearScope' ||
      params.operation === 'deleteSlot'
    ) {
      custodyDeletes += 1;
    }
    return await origCustody(params);
  };

  const session = new E2eeSessionController(bridge);
  session.setDeviceProfile({
    client: 'mobile',
    name: 'iPhone 16 Pro',
    model: 'iPhone',
    os: 'iOS',
    osVersion: '18.4',
    appVersion: '0.111.0',
  });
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
    name: 'Guest & Delete Vault',
    recoveryPassword: 'test-recovery-password',
  });
  const workspaceId = created.workspaceId;
  // Creation cleans up its pending intent slot once workspace custody is finalized;
  // reset counter so the deletion assertions below track only delete_workspace deletes.
  custodyDeletes = 0;

  // Flush microtasks for non-blocking reportDeviceProfile.
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(
    profileCalls.length,
    1,
    'unlock must report device profile once',
  );
  assert.equal(profileCalls[0].workspaceId, workspaceId);
  assert.ok(
    typeof profileCalls[0].credential === 'string' &&
      profileCalls[0].credential.length > 0,
  );
  assert.deepEqual(profileCalls[0].profile, {
    client: 'mobile',
    name: 'iPhone 16 Pro',
    model: 'iPhone',
    os: 'iOS',
    osVersion: '18.4',
    appVersion: '0.111.0',
  });

  // Re-activating same workspace + device deduplicates reportDeviceProfile.
  await session.activateWorkspace(workspaceId, accountId, created.genesisHash);
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(
    profileCalls.length,
    1,
    'same (workspaceId, deviceId) must dedup profile report',
  );

  // 1. Guest role preservation: inject a guest member in the inspected ledger view.
  const mat = session.requireUnlocked(workspaceId);
  const realLedger = mat.verifiedLedger;
  const realInspect = realLedger.inspectState.bind(realLedger);
  const origRefresh = session.refreshWorkspaceLedger.bind(session);
  session.refreshWorkspaceLedger = async () => ({
    material: mat,
    records: [],
    recordsHex: [],
  });
  mat.verifiedLedger = {
    ...realLedger,
    inspectState: () => {
      const base = realInspect();
      const members = new Map(base.members);
      members.set('guest_membership_hex', {
        accountId: 'k97guestacc001',
        role: 'guest',
        revoked: false,
      });
      return { ...base, members };
    },
  };
  const listed = await management.handlers.e2eeManageList({ workspaceId });
  const guestMember = listed.members.find(
    (m) => m.accountId === 'guest_membership_hex',
  );
  assert.ok(guestMember, 'guest member must appear in e2eeManageList');
  assert.equal(
    guestMember.role,
    'guest',
    'guest role must not be folded to member',
  );

  // 2. Non-owner cannot delete workspace.
  const ownDevice = realInspect().devices.get(mat.deviceId.toLowerCase());
  const ownMemHex = bytesToHex(ownDevice.membershipId.toBytes());
  mat.verifiedLedger = {
    ...realLedger,
    inspectState: () => {
      const base = realInspect();
      const members = new Map(base.members);
      const own = members.get(ownMemHex);
      members.set(ownMemHex, { ...own, role: 'admin' });
      return { ...base, members };
    },
  };
  await assert.rejects(
    () =>
      management.handlers.e2eeManageAction({
        workspaceId,
        action: 'delete_workspace',
      }),
    (err) => err?.code === 'e2ee_delete_owner_only',
  );
  assert.equal(deleteWorkspaceCalls, 0);
  assert.equal(custodyDeletes, 0);

  // Restore real owner ledger & refresh.
  mat.verifiedLedger = realLedger;
  session.refreshWorkspaceLedger = origRefresh;

  // 3. workspace_deletion_in_progress is retryable and MUST NOT delete local custody or state.
  deleteMode = 'in_progress';
  await assert.rejects(
    () =>
      management.handlers.e2eeManageAction({
        workspaceId,
        action: 'delete_workspace',
      }),
    (err) =>
      err?.code === 'workspace_deletion_in_progress' && err?.retryable === true,
  );
  assert.equal(deleteWorkspaceCalls, 1);
  assert.equal(
    custodyDeletes,
    0,
    'in-progress deletion must not wipe local custody',
  );
  assert.equal(session.getStatus(workspaceId).state, 'unlocked');

  // 4. Confirmed { deleted: true } wipes custody and transient state, while retaining
  // pinnedEncrypted so an unsigned server delete response can never downgrade the workspace ID.
  deleteMode = 'deleted';
  const deletedRes = await management.handlers.e2eeManageAction({
    workspaceId,
    action: 'delete_workspace',
  });
  assert.equal(deletedRes.ok, true);
  assert.equal(deletedRes.status, 'deleted');
  assert.equal(
    custodyDeletes,
    1,
    'confirmed delete must remove local custody slot',
  );
  assert.equal(
    session.isPinnedEncrypted(workspaceId),
    true,
    'pinnedEncrypted must be preserved after workspace deletion to prevent downgrade',
  );
  assert.equal(session.getStatus(workspaceId).state, 'locked');
  assert.throws(
    () => session.assertModeAllowed(workspaceId, 'plaintext'),
    (err) => err?.code === 'e2ee_downgrade_refused',
  );

  // 5. Device profile truncation (>128 chars) and skipping reportDeviceProfile without deviceCredential.
  session.setDeviceProfile({
    client: 'mobile',
    name: 'x'.repeat(200),
  });
  const freshSeeds = () => ({
    signatureSeed: new Uint8Array(32).fill(1),
    encryptionSeed: new Uint8Array(32).fill(2),
    transportSeed: new Uint8Array(32).fill(3),
  });
  const countBeforeEmptyCred = profileCalls.length;
  session.installUnlockedMaterial({
    ...mat,
    seeds: freshSeeds(),
    workspaceId: 'ws-no-cred',
    deviceCredential: '',
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(
    profileCalls.length,
    countBeforeEmptyCred,
    'must skip reportDeviceProfile when deviceCredential is empty',
  );
  session.installUnlockedMaterial({
    ...mat,
    seeds: freshSeeds(),
    workspaceId: 'ws-long-name',
    deviceCredential: 'cred-long-name',
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(profileCalls.length, countBeforeEmptyCred + 1);
  assert.equal(profileCalls.at(-1).profile.name.length, 128);
});

test('subscribeMachineHistory fails closed with e2ee_rpc_unsupported on E2EE workspaces without touching plaintext Streams', async () => {
  // Assumption: subscribeMachineHistory must never create plaintext :rpc:req:/:rpc:res: streams
  // for an E2EE workspace or an encrypted grant.
  const { registerE2eeRpcHandler, subscribeMachineHistory } =
    await loadBundledModule(
      'packages/cloud-runtime/src/runtime/machine-rpc.ts',
    );
  let fetchCalls = 0;
  const prevFetch = globalThis.fetch;
  globalThis.fetch = async () => {
    fetchCalls += 1;
    throw new Error('must never make plaintext Streams requests');
  };
  try {
    // Case 1: encrypted grant without handler.
    registerE2eeRpcHandler(undefined);
    await assert.rejects(
      () =>
        subscribeMachineHistory({
          workspaceId: 'ws-e2ee-sub',
          machineId: 'm-1',
          params: {},
          closeParams: async () => ({}),
          getGrant: async () => ({
            token: 'tok',
            gatewayBaseUrl: 'http://127.0.0.1:1',
            encrypted: true,
          }),
          signal: AbortSignal.timeout(5_000),
          timeoutMs: 5_000,
          onReply: async () => true,
        }),
      (err) => err?.code === 'e2ee_rpc_unsupported' && err?.retryable === false,
    );

    // Case 2: registered E2EE handler reports workspace encrypted (even before grant resolves).
    registerE2eeRpcHandler({
      isWorkspaceEncrypted: (ws) => ws === 'ws-e2ee-sub',
      send: async () => ({}),
      reset: () => {},
    });
    let grantCalls = 0;
    await assert.rejects(
      () =>
        subscribeMachineHistory({
          workspaceId: 'ws-e2ee-sub',
          machineId: 'm-1',
          params: {},
          closeParams: async () => ({}),
          getGrant: async () => {
            grantCalls += 1;
            return { token: 'tok', gatewayBaseUrl: 'http://127.0.0.1:1' };
          },
          signal: AbortSignal.timeout(5_000),
          timeoutMs: 5_000,
          onReply: async () => true,
        }),
      (err) => err?.code === 'e2ee_rpc_unsupported' && err?.retryable === false,
    );
    assert.equal(
      grantCalls,
      0,
      'handler check must short-circuit before fetching grant',
    );
    assert.equal(fetchCalls, 0, 'must emit zero plaintext Streams requests');
  } finally {
    registerE2eeRpcHandler(undefined);
    globalThis.fetch = prevFetch;
  }
});
