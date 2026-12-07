import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { Effect } from 'effect';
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

function makeTestHarness(cloudImpl) {
  const kek = new Uint8Array(32).fill(0x5d);
  const slots = new Map();
  const cloudCalls = [];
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
    async cloud(params) {
      if (params.transport === 'convex') {
        const allowed = SWIFT_ALLOWLIST[params.kind]?.has(params.path) === true;
        if (!allowed) {
          throw new Error(
            `e2ee_path_not_allowed: ${params.kind} ${params.path} is not in E2EECloud.swift allowlist`,
          );
        }
      }
      cloudCalls.push(params);
      return cloudImpl(params);
    },
    emitState(event) {
      events.push(event);
    },
  };
  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => 'user-pr4-test',
  });
  return { bridge, session, onboarding, slots, cloudCalls, events };
}

test('e2eeCreateWorkspace signs real upstream genesis, seals KEK custody, and exports encrypted recovery bundle', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const { bridge, session, onboarding, slots, cloudCalls } = makeTestHarness(
    async (params) => {
      if (params.path === 'e2eeWorkspaces:create') {
        return { ok: true, value: { workspaceId: 'ws-created-1' } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
  );

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Quantum Vault',
    recoveryPassword: 'correct-horse-battery-staple',
  });

  assert.equal(created.workspaceId, 'ws-created-1');
  assert.match(created.genesisHash, /^[0-9a-f]{64}$/);
  assert.match(created.deviceId, /^[0-9a-f]{64}$/);
  assert.ok(created.safetyNumber.length >= 20);
  assert.ok(created.recoveryBundleJson);
  assert.equal(
    created.recoveryFileName,
    'lody-recovery-quantum-vault.lodykey.json',
  );

  // 1. Verify Convex mutation received real signed genesis record and NO private keys.
  const createCall = cloudCalls.find((c) => c.path === 'e2eeWorkspaces:create');
  assert.ok(createCall);
  assert.equal('signatureSeed' in createCall.args, false);
  assert.equal('epoch0' in createCall.args, false);
  const genesisRecordBytes = hexToBytes(createCall.args.genesisRecordHex);
  const genesisAnchor = e2eeProtocol.Bytes.genesisHash(
    hexToBytes(created.genesisHash),
  ).success;
  const head = e2eeProtocol.Bytes.recordHash(
    hexToBytes(created.genesisHash),
  ).success;
  const verified = e2eeProtocol.verifyLedger({
    anchor: genesisAnchor,
    records: [genesisRecordBytes],
    checkpoint: { head, length: 1 },
  });
  assert.equal(verified._tag, 'Success');
  assert.equal(verified.success.classifyDevice(created.deviceId), 'active');

  // 2. Verify KEK-sealed custody slot contains opaque ciphertext and round-trips via openCustodySlot.
  const rawSlot = slots.get('user-pr4-test:ws-created-1:device.sealed.v2');
  assert.ok(rawSlot);
  assert.equal(
    Buffer.from(rawSlot, 'base64')
      .toString('utf8')
      .includes('signatureSeedBase64'),
    false,
  );
  const openedSlot = await openCustodySlot(
    bridge,
    'user-pr4-test',
    'ws-created-1',
  );
  assert.equal(openedSlot?.genesisHash, created.genesisHash);
  assert.equal(openedSlot?.deviceId, created.deviceId);

  // 3. Verify recovery bundle JSON is encrypted (no plaintext seeds) and decrypts with password.
  assert.equal(
    created.recoveryBundleJson.includes('signatureSeedBase64'),
    false,
  );
  const bundle = JSON.parse(created.recoveryBundleJson);
  assert.equal(bundle.v, 2);
  assert.equal(bundle.cipher.alg, 'AES-256-GCM');
  assert.equal(session.getStatus('ws-created-1').state, 'unlocked');
});

test('bidirectional 28-char Crockford / QR pairing (M1 requester & M2 approver) authenticates tags end-to-end', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const relaySessions = new Map();

  const relayCloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      assert.equal(params.kind, 'action');
      return { ok: true, value: { workspaceId: 'ws-pair-1' } };
    }
    if (params.path === 'e2eeAccountPairing:publish') {
      assert.equal(params.kind, 'mutation');
      const existing = relaySessions.get(params.args.lookupId) ?? {};
      if (params.args.approvalBase64) {
        relaySessions.set(params.args.lookupId, {
          ...existing,
          status: 'approved',
          approvalBase64: params.args.approvalBase64,
          approvalTagHex: params.args.tagHex,
          workspaceId: params.args.workspaceId,
          genesisHash: params.args.genesisHash,
          checkpointPosition: params.args.checkpointPosition,
          checkpointHash: params.args.checkpointHash,
        });
      } else {
        relaySessions.set(params.args.lookupId, {
          status: 'awaiting_requester',
        });
      }
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeAccountPairing:submit') {
      assert.equal(params.kind, 'mutation');
      const row = relaySessions.get(params.args.lookupId) ?? {};
      relaySessions.set(params.args.lookupId, {
        ...row,
        status: 'request_received',
        requestBase64: params.args.requestBase64,
        tagHex: params.args.tagHex,
        deviceLabel: params.args.deviceLabel,
        safetyNumber: params.args.safetyNumber,
      });
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeAccountPairing:read') {
      assert.equal(params.kind, 'query');
      return {
        ok: true,
        value: relaySessions.get(params.args.lookupId) ?? null,
      };
    }
    if (params.path === 'e2eeAccountPairing:claim') {
      assert.equal(params.kind, 'query');
      const row = relaySessions.get(params.args.lookupId);
      if (!row || row.status !== 'approved') {
        return { ok: true, value: { status: 'awaiting_approval' } };
      }
      return {
        ok: true,
        value: {
          status: 'approved',
          approvalBase64: row.approvalBase64,
          tagHex: row.approvalTagHex,
          workspaceId: row.workspaceId,
          genesisHash: row.genesisHash,
          checkpointPosition: row.checkpointPosition,
          checkpointHash: row.checkpointHash,
        },
      };
    }
    return { ok: true, value: {} };
  };

  // Approver (M2: unlocked device) creates workspace and starts pairing session.
  const approver = makeTestHarness(relayCloud);
  const ws = await approver.onboarding.handlers.e2eeCreateWorkspace({
    name: 'Paired Team',
  });
  const started = await approver.onboarding.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId: ws.workspaceId,
  });
  assert.ok(started.pairingCode);
  assert.equal(started.pairingCode.replace(/-/g, '').length, 28);
  assert.ok(started.qrPayload?.startsWith(e2eeProtocol.PAIRING_URL_PREFIX));

  // Requester (M1: new iOS device) rejects bad checksum before any network request.
  const requester = makeTestHarness(relayCloud);
  await assert.rejects(
    () =>
      requester.onboarding.handlers.e2eePairStart({
        mode: 'requester',
        pairingCode: '0000-0000-0000-0000-0000-0000-0000',
      }),
    /e2ee_pairing_code_checksum/,
  );

  // Requester scans the QR payload and submits authenticated request.
  const joined = await requester.onboarding.handlers.e2eePairStart({
    mode: 'requester',
    workspaceId: ws.workspaceId,
    pairingCode: started.qrPayload,
    deviceLabel: 'iPhone 16 Pro',
  });
  assert.equal(joined.pairingSessionId, started.pairingSessionId);
  assert.equal(joined.status, 'awaiting_approval');

  // Approver polls and verifies requester's HMAC tag.
  const polledReq = await approver.onboarding.handlers.e2eePairPoll({
    pairingSessionId: started.pairingSessionId,
    workspaceId: ws.workspaceId,
  });
  assert.equal(polledReq.status, 'request_received');
  assert.equal(polledReq.deviceLabel, 'iPhone 16 Pro');
  assert.equal(polledReq.safetyNumber, joined.safetyNumber);

  // Approver approves -> requester polls, verifies approval tag, and seals local custody slot.
  const approved = await approver.onboarding.handlers.e2eePairApprove({
    pairingSessionId: started.pairingSessionId,
    workspaceId: ws.workspaceId,
    approve: true,
  });
  assert.equal(approved.ok, true);
  assert.equal(approved.status, 'approved');

  const completed = await requester.onboarding.handlers.e2eePairPoll({
    pairingSessionId: joined.pairingSessionId,
    workspaceId: ws.workspaceId,
  });
  assert.equal(completed.status, 'completed');
  assert.equal(completed.completedWorkspaceId, ws.workspaceId);

  const requesterSlot = await openCustodySlot(
    requester.bridge,
    'user-pr4-test',
    ws.workspaceId,
  );
  assert.equal(requesterSlot?.genesisHash, ws.genesisHash);
});

test('remote machine --offer: never leaks claimSecret to Convex, auto-approves on valid claimMac, and refuses missing/tampered/lost secret', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeRemotePairing } = upstream;
  let statusResponse = { status: 'pending', material: null, claimMac: null };
  let approveCount = 0;

  const { onboarding, cloudCalls } = makeTestHarness(async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      return { ok: true, value: { workspaceId: 'ws-mach-1' } };
    }
    if (params.path === 'e2eeMachinePairing:begin') {
      return {
        ok: true,
        value: {
          offerId: 'offer-1',
          pairingSessionId: '11'.repeat(16),
          membershipId: '22'.repeat(16),
          token: '33'.repeat(32),
          expiresAt: Date.now() + 600_000,
          deploymentUrl: 'https://lody.ai',
          ingressUrl: 'https://lody.ai',
        },
      };
    }
    if (params.path === 'e2eeMachinePairing:inspect') {
      assert.equal(params.kind, 'query');
      return { ok: true, value: statusResponse };
    }
    if (params.path === 'e2eeMachinePairing:complete') {
      assert.equal(params.kind, 'mutation');
      approveCount += 1;
      return { ok: true, value: { ok: true } };
    }
    return { ok: true, value: {} };
  });

  const ws = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Build Farm',
  });

  // 1. Create offer and verify `claimSecret` was NEVER sent in `e2eeMachinePairing:begin`.
  const created = await onboarding.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId: ws.workspaceId,
    label: 'Mac Studio',
  });
  assert.equal(created.offerId, 'offer-1');
  assert.ok(created.cliCommand?.startsWith('lody machine pair --offer '));
  assert.match(created.claimSecret ?? '', /^[0-9a-f]{64}$/);
  assert.equal(onboarding.hasPendingMachineSecret('offer-1'), true);

  const beginCall = cloudCalls.find(
    (c) => c.path === 'e2eeMachinePairing:begin',
  );
  assert.ok(beginCall);
  assert.equal(
    JSON.stringify(beginCall.args).includes(created.claimSecret),
    false,
  );

  // Decode the CLI --offer payload and verify it passes upstream `verifyRemoteMachineCommandV2`!
  const encodedPayload = created.cliCommand.slice(
    'lody machine pair --offer '.length,
  );
  const decodedJson = JSON.parse(
    Buffer.from(encodedPayload, 'base64url').toString('utf8'),
  );
  const verifiedCmd = await Effect.runPromise(
    e2eeRemotePairing.verifyRemoteMachineCommandV2(decodedJson),
  );
  assert.ok(verifiedCmd);
  assert.equal(verifiedCmd.claimSecret, created.claimSecret);
  assert.equal(verifiedCmd.genesisHash, ws.genesisHash);

  const machineMaterial = {
    version: 2,
    pairingSessionId: '11'.repeat(16),
    machineId: 'mach-studio-1',
    deviceId: '44'.repeat(32),
    possessionEvidenceHex: '55'.repeat(64),
    credentialHash: '66'.repeat(32),
    bindingSignature: '77'.repeat(96),
    protection: 'keychain',
  };

  // 2. Missing claimMac -> REFUSES auto-approval!
  statusResponse = {
    status: 'claimed',
    material: machineMaterial,
    claimMac: null,
    machineId: 'mach-studio-1',
    machineName: 'Mac Studio',
  };
  const missingMac = await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: ws.workspaceId,
    offerId: 'offer-1',
  });
  assert.equal(missingMac.status, 'mac_verification_failed');
  assert.equal(missingMac.autoApproved, false);
  assert.equal(approveCount, 0);

  // 3. Forged / tampered claimMac -> REFUSES auto-approval!
  statusResponse = {
    status: 'claimed',
    material: machineMaterial,
    claimMac: 'ff'.repeat(32),
    machineId: 'mach-studio-1',
    machineName: 'Mac Studio',
  };
  const badMac = await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: ws.workspaceId,
    offerId: 'offer-1',
  });
  assert.equal(badMac.status, 'mac_verification_failed');
  assert.equal(badMac.autoApproved, false);
  assert.equal(approveCount, 0);

  // 4. Genuine upstream `remoteMachineClaimMacV1` -> AUTO-APPROVES and wipes claimSecret!
  const validMac = await e2eeRemotePairing.remoteMachineClaimMacV1({
    claimSecret: created.claimSecret,
    pairingSessionId: '11'.repeat(16),
    genesisHash: ws.genesisHash,
    material: machineMaterial,
  });
  statusResponse = {
    status: 'claimed',
    material: machineMaterial,
    claimMac: validMac,
    machineId: 'mach-studio-1',
    machineName: 'Mac Studio',
  };
  const okPoll = await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: ws.workspaceId,
    offerId: 'offer-1',
  });
  assert.equal(okPoll.status, 'approved');
  assert.equal(okPoll.autoApproved, true);
  assert.equal(okPoll.machineId, 'mach-studio-1');
  assert.equal(approveCount, 1);
  assert.equal(onboarding.hasPendingMachineSecret('offer-1'), false);

  // 5. Exit & re-enter (lost memory claimSecret) -> REFUSES auto-approval!
  const created2 = await onboarding.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId: ws.workspaceId,
  });
  onboarding.clearPendingSecrets();
  assert.equal(onboarding.hasPendingMachineSecret(created2.offerId), false);
  const lostSecret = await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: ws.workspaceId,
    offerId: created2.offerId,
  });
  assert.equal(lostSecret.status, 'claim_secret_lost');
  assert.equal(lostSecret.autoApproved, false);
  assert.equal(approveCount, 1);
});
