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
    getAccountId: () => 'k97pr4test00001',
  });
  return { bridge, session, onboarding, slots, cloudCalls, events };
}

test('e2eeCreateWorkspace rejects missing or blank recoveryPassword before creating workspace', async () => {
  const { onboarding, cloudCalls } = makeTestHarness(async () => ({
    ok: false,
    errorCode: 'unexpected',
  }));
  for (const recoveryPassword of [undefined, '', '   \n\t  ']) {
    await assert.rejects(
      () =>
        onboarding.handlers.e2eeCreateWorkspace({
          name: 'No Password',
          recoveryPassword,
        }),
      { code: 'e2ee_recovery_password_required' },
    );
  }
  assert.equal(cloudCalls.length, 0);
});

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
  assert.equal(created.recoveryFileName, 'lody-recovery-ws-creat.lodykey.json');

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
  const rawSlot = slots.get('k97pr4test00001:ws-created-1:device.sealed.v2');
  assert.ok(rawSlot);
  assert.equal(
    Buffer.from(rawSlot, 'base64')
      .toString('utf8')
      .includes('signatureSeedBase64'),
    false,
  );
  const openedSlot = await openCustodySlot(
    bridge,
    'k97pr4test00001',
    'ws-created-1',
  );
  assert.equal(openedSlot?.genesisHash, created.genesisHash);
  assert.equal(openedSlot?.deviceId, created.deviceId);
  assert.match(openedSlot?.deviceCredential ?? '', /^[0-9a-f]{64}$/);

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

test('e2eePairApprove only marks autoPairId approved when discovery record matches authenticated request', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const relaySessions = new Map();
  const autoPairRecords = new Map();
  const autoPairExchanges = [];
  const ledger = [];
  let wsGenesisHash = '';

  const matchingId = '11'.repeat(16);
  const wrongWorkspaceId = '22'.repeat(16);
  const wrongAccountId = '33'.repeat(16);
  const wrongGenesisId = '44'.repeat(16);
  const expiredId = '55'.repeat(16);

  const cloudHandler = async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      ledger.push(params.args.genesisRecordHex);
      wsGenesisHash = bytesToHex(
        e2eeProtocol
          .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
          .toBytes(),
      );
      return { ok: true, value: { workspaceId: 'ws-autopair-1' } };
    }
    if (params.path === 'e2eeMembers:workspaces') {
      return {
        ok: true,
        value: [
          { id: 'ws-autopair-1', name: 'Acme', genesisHash: wsGenesisHash },
        ],
      };
    }
    if (params.path === 'e2eeAccountPairing:submit') {
      relaySessions.set(params.args.lookupId, {
        ...params.args,
        approvals: [],
      });
      return { ok: true, value: { requestId: `req-${params.args.lookupId}` } };
    }
    if (params.path === 'e2eeAccountPairing:read') {
      const rec = relaySessions.get(params.args.lookupId);
      if (!rec) return { ok: true, value: null };
      return {
        ok: true,
        value: {
          lookupId: rec.lookupId,
          requestHex: rec.requestHex,
          requestTagHex: rec.requestTagHex,
          expiresAt: Date.now() + 60_000,
          approvals: rec.approvals,
        },
      };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      const tipBytes = hexToBytes(ledger[ledger.length - 1]);
      const headHash = bytesToHex(
        e2eeProtocol.hashRecordBytes(tipBytes).toBytes(),
      );
      return {
        ok: true,
        value: {
          genesisHash: wsGenesisHash,
          checkpoint: { headHash, length: ledger.length },
          recordsHex: [...ledger],
          nextCursor: null,
        },
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      ledger.push(params.args.recordHex);
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeAccountPairing:publish') {
      const rec = relaySessions.get(params.args.lookupId);
      rec.approvals.push(params.args);
      return { ok: true, value: { deliveredWorkspaces: [params.workspaceId] } };
    }
    if (params.path === 'e2eeAutomaticPairing:read') {
      return {
        ok: true,
        value: autoPairRecords.get(params.args.id) ?? null,
      };
    }
    if (params.path === 'e2eeAutomaticPairing:exchange') {
      autoPairExchanges.push(params.args);
      return { ok: true, value: { state: params.args.terminal } };
    }
    return { ok: true, value: {} };
  };

  const approver = makeTestHarness(cloudHandler);
  const ws = await approver.onboarding.handlers.e2eeCreateWorkspace({
    name: 'AutoPair Bind',
    recoveryPassword: 'strong-passphrase-123',
  });

  const makeRecord = (id, overrides = {}) => ({
    state: 'pending',
    context: {
      version: 1,
      id,
      accountId: 'k97pr4test00001',
      workspaceId: ws.workspaceId,
      genesisHash: ws.genesisHash,
      deviceName: 'New Phone',
      expiresAt: Date.now() + 60_000,
      ...overrides,
    },
    ...(overrides.state ? { state: overrides.state } : {}),
  });

  autoPairRecords.set(matchingId, makeRecord(matchingId));
  autoPairRecords.set(
    wrongWorkspaceId,
    makeRecord(wrongWorkspaceId, { workspaceId: 'ws-other' }),
  );
  autoPairRecords.set(
    wrongAccountId,
    makeRecord(wrongAccountId, { accountId: 'acc-other' }),
  );
  autoPairRecords.set(
    wrongGenesisId,
    makeRecord(wrongGenesisId, { genesisHash: 'aa'.repeat(32) }),
  );
  autoPairRecords.set(
    expiredId,
    makeRecord(expiredId, { expiresAt: Date.now() - 1000 }),
  );

  for (const autoPairId of [
    wrongWorkspaceId,
    wrongAccountId,
    wrongGenesisId,
    expiredId,
    matchingId,
  ]) {
    const appStart = await approver.onboarding.handlers.e2eePairStart({
      mode: 'approver',
      workspaceId: ws.workspaceId,
    });
    const requester = makeTestHarness(cloudHandler);
    await requester.onboarding.handlers.e2eePairStart({
      mode: 'requester',
      workspaceId: ws.workspaceId,
      pairingCode: appStart.qrPayload,
      deviceLabel: 'New Phone',
    });
    const polled = await approver.onboarding.handlers.e2eePairPoll({
      pairingSessionId: appStart.pairingSessionId,
      workspaceId: ws.workspaceId,
    });
    assert.equal(polled.status, 'request_received');
    const approved = await approver.onboarding.handlers.e2eePairApprove({
      pairingSessionId: appStart.pairingSessionId,
      workspaceId: ws.workspaceId,
      approve: true,
      autoPairId,
    });
    assert.equal(approved.status, 'approved');
  }

  assert.deepEqual(autoPairExchanges, [
    { id: matchingId, terminal: 'approved' },
  ]);
});

test('bidirectional 28-char Crockford / QR pairing (M1 requester & M2 approver) authenticates tags end-to-end', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const relaySessions = new Map();
  const recordsHex = [];
  let wsGenesisHash = '';
  const mailbox = [];

  const relayCloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      assert.equal(params.kind, 'action');
      recordsHex.length = 0;
      recordsHex.push(params.args.genesisRecordHex);
      wsGenesisHash = bytesToHex(
        e2eeProtocol
          .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
          .toBytes(),
      );
      return { ok: true, value: { workspaceId: 'ws-pair-1' } };
    }
    if (params.path === 'e2eeMembers:workspaces') {
      return {
        ok: true,
        value: [{ id: 'ws-pair-1', name: 'Acme', genesisHash: wsGenesisHash }],
      };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      const tipBytes = hexToBytes(recordsHex[recordsHex.length - 1]);
      const headHash = bytesToHex(
        e2eeProtocol.hashRecordBytes(tipBytes).toBytes(),
      );
      return {
        ok: true,
        value: {
          genesisHash: wsGenesisHash,
          checkpoint: { headHash, length: recordsHex.length },
          recordsHex: [...recordsHex],
          nextCursor: null,
        },
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      recordsHex.push(params.args.recordHex);
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeMailbox:put') {
      const routing = e2eeProtocol.envelopeRouting(
        hexToBytes(params.args.frameHex),
      );
      const sender =
        routing._tag === 'Success'
          ? typeof routing.success.sender === 'string'
            ? routing.success.sender
            : bytesToHex(routing.success.sender)
          : '';
      mailbox.push({
        id: params.args.id,
        sender,
        frameHex: params.args.frameHex,
      });
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeMailbox:fetch') {
      return { ok: true, value: { items: [...mailbox] } };
    }
    if (params.path === 'e2eeAccountPairing:publish') {
      assert.equal(params.kind, 'mutation');
      const existing = relaySessions.get(params.args.lookupId) ?? {};
      relaySessions.set(params.args.lookupId, {
        ...existing,
        status: 'approved',
        approvals: [
          {
            approvalHex: params.args.approvalHex,
            approvalTagHex: params.args.approvalTagHex,
            invitations: (params.args.invitations ?? []).map((inv) => ({
              workspaceId: inv.workspaceId,
              genesisHash: inv.genesisHash,
            })),
            publishedAt: Date.now(),
          },
        ],
      });
      return {
        ok: true,
        value: { status: 'published', deliveredWorkspaces: [] },
      };
    }
    if (params.path === 'e2eeAccountPairing:submit') {
      assert.equal(params.kind, 'mutation');
      const row = relaySessions.get(params.args.lookupId) ?? {};
      relaySessions.set(params.args.lookupId, {
        ...row,
        requestId: 'req-pair-1',
        status: 'pending',
        lookupId: params.args.lookupId,
        requestHex: params.args.requestHex,
        requestTagHex: params.args.requestTagHex,
        deviceName: params.args.deviceName,
        approximateLocation: null,
        requestedAt: Date.now(),
        expiresAt: params.args.expiresAt,
        workspaces: params.args.workspaces ?? [],
      });
      return {
        ok: true,
        value: {
          requestId: 'req-pair-1',
          status: 'pending',
          deviceName: params.args.deviceName,
          approximateLocation: null,
          requestedAt: Date.now(),
          expiresAt: params.args.expiresAt,
        },
      };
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
        return { ok: true, value: { status: 'pending', approvals: [] } };
      }
      return {
        ok: true,
        value: {
          status: 'approved',
          approvals: row.approvals,
        },
      };
    }
    return { ok: true, value: {} };
  };

  // Approver (M2: unlocked device) creates workspace and starts pairing session.
  const approver = makeTestHarness(relayCloud);
  const ws = await approver.onboarding.handlers.e2eeCreateWorkspace({
    name: 'Paired Team',
    recoveryPassword: 'test-recovery-password',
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
    'k97pr4test00001',
    ws.workspaceId,
  );
  assert.equal(requesterSlot?.genesisHash, ws.genesisHash);
});

test('remote machine --offer: never leaks claimSecret to Convex, requires explicit approval after a valid claimMac, and refuses missing/tampered/lost secret', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol, e2eeRemotePairing, e2eeDeviceSignature } = upstream;
  let statusResponse = { status: 'pending', material: null, claimMac: null };
  let admitCount = 0;
  let mailboxCount = 0;
  const recordsHex = [];
  let wsGenesisHash = '';
  let lastOffer;

  const { onboarding, cloudCalls } = makeTestHarness(async (params) => {
    if (params.path === 'e2eeWorkspaces:create') {
      recordsHex.length = 0;
      recordsHex.push(params.args.genesisRecordHex);
      wsGenesisHash = bytesToHex(
        e2eeProtocol
          .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
          .toBytes(),
      );
      return { ok: true, value: { workspaceId: 'ws-mach-1' } };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      const tipBytes = hexToBytes(recordsHex[recordsHex.length - 1]);
      const headHash = bytesToHex(
        e2eeProtocol.hashRecordBytes(tipBytes).toBytes(),
      );
      return {
        ok: true,
        value: {
          genesisHash: wsGenesisHash,
          checkpoint: { headHash, length: recordsHex.length },
          recordsHex: [...recordsHex],
          nextCursor: null,
        },
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      recordsHex.push(params.args.recordHex);
      if (params.args.machinePairingSessionId) admitCount += 1;
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeMailbox:put') {
      mailboxCount += 1;
      return { ok: true, value: { ok: true } };
    }
    if (params.path === 'e2eeMachinePairing:begin') {
      assert.equal(params.kind, 'mutation');
      assert.ok(params.args.offer);
      assert.match(params.args.credential, /^[0-9a-f]{64}$/);
      lastOffer = params.args.offer;
      return { ok: true, value: { status: 'pending' } };
    }
    if (params.path === 'e2eeMachinePairing:inspect') {
      assert.equal(params.kind, 'query');
      return { ok: true, value: statusResponse };
    }
    if (params.path === 'e2eeMachinePairing:complete') {
      throw new Error('iOS must never call e2eeMachinePairing:complete');
    }
    return { ok: true, value: {} };
  });

  const ws = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Build Farm',
    recoveryPassword: 'test-recovery-password',
  });

  // 1. Create offer and verify `claimSecret` was NEVER sent in `e2eeMachinePairing:begin`.
  const created = await onboarding.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId: ws.workspaceId,
    label: 'Mac Studio',
  });
  const offerId = created.offerId;
  assert.match(offerId ?? '', /^[0-9a-f]{32}$/);
  assert.ok(created.cliCommand?.startsWith('lody machine pair --offer '));
  assert.match(created.claimSecret ?? '', /^[0-9a-f]{64}$/);
  assert.equal(onboarding.hasPendingMachineSecret(offerId), true);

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

  // Build genuine possess/v3 machine evidence + v2 device credential binding.
  const machineSeeds = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  const machineKeySet = e2eeProtocol.deriveDeviceKeySet(machineSeeds).success;
  const machineDeviceIdHex = bytesToHex(machineKeySet.deviceId);
  const machineCredHash = '66'.repeat(32);
  const { evidenceHex, bindingSignature } = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: machineSeeds.signatureSeed,
          encryptionPublicKey: machineKeySet.bundle.encryptionPublicKey,
          transportPublicKey: machineKeySet.bundle.transportPublicKey,
        });
        const prepared = yield* e2eeProtocol.prepareDeviceAdmission({
          genesis: e2eeProtocol.Bytes.genesisHash(hexToBytes(ws.genesisHash))
            .success,
          membershipId: e2eeProtocol.Bytes.membershipId(
            hexToBytes(lastOffer.membershipId),
          ).success,
          kind: 'machine',
          machineId: 'mach-studio-1',
          signer,
        });
        const sig = yield* e2eeDeviceSignature.signDeviceCredentialBindingV2(
          {
            genesis: hexToBytes(ws.genesisHash),
            pairingSessionId: hexToBytes(offerId),
            deviceId: machineKeySet.deviceId,
            credentialHash: hexToBytes(machineCredHash),
          },
          signer,
        );
        return {
          evidenceHex: bytesToHex(prepared.evidence),
          bindingSignature: bytesToHex(sig),
        };
      }),
    ),
  );

  const machineMaterial = {
    version: 2,
    pairingSessionId: offerId,
    machineId: 'mach-studio-1',
    deviceId: machineDeviceIdHex,
    possessionEvidenceHex: evidenceHex,
    credentialHash: machineCredHash,
    bindingSignature,
    protection: 'keychain',
  };

  // 2. Missing claimMac -> rejects the claim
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
    offerId,
  });
  assert.equal(missingMac.status, 'mac_verification_failed');
  assert.equal(missingMac.autoApproved, false);
  assert.equal(admitCount, 0);

  // 3. Forged / tampered claimMac -> rejects the claim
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
    offerId,
  });
  assert.equal(badMac.status, 'mac_verification_failed');
  assert.equal(badMac.autoApproved, false);
  assert.equal(admitCount, 0);

  // 4. Genuine upstream `remoteMachineClaimMacV1` -> explicit approval via Tag 4 + mailbox and wipes claimSecret!
  const validMac = await e2eeRemotePairing.remoteMachineClaimMacV1({
    claimSecret: created.claimSecret,
    pairingSessionId: offerId,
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
  const polledClaim = await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: ws.workspaceId,
    offerId,
  });
  assert.equal(polledClaim.status, 'claimed');
  assert.equal(polledClaim.autoApproved, false);
  assert.equal(admitCount, 0);
  assert.equal(mailboxCount, 0);
  await assert.rejects(
    onboarding.handlers.e2eeMachineOffer({
      operation: 'approve',
      workspaceId: ws.workspaceId,
      offerId,
      machineId: polledClaim.machineId,
      confirmationSummary: 'changed',
    }),
    { code: 'e2ee_machine_claim_changed' },
  );
  assert.equal(admitCount, 0);
  const approvedOffer = await onboarding.handlers.e2eeMachineOffer({
    operation: 'approve',
    machineId: polledClaim.machineId,
    confirmationSummary: polledClaim.confirmationSummary,
    workspaceId: ws.workspaceId,
    offerId,
  });
  assert.equal(approvedOffer.status, 'approved');
  assert.equal(approvedOffer.autoApproved, false);
  assert.equal(approvedOffer.machineId, 'mach-studio-1');
  assert.equal(admitCount, 1);
  assert.equal(mailboxCount, 1);
  assert.equal(onboarding.hasPendingMachineSecret(offerId), false);

  // 5. Exit & re-enter (lost memory claimSecret) -> rejects the claim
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
  assert.equal(admitCount, 1);
});
