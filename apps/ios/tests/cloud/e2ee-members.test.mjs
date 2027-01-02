import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import { Effect } from 'effect';
import {
  CUSTODY_SLOT_NAME,
  PENDING_MEMBER_JOIN_SLOT_NAME,
  pendingMemberJoinSlotName,
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
  openCustodySlot,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  openDocumentFrame,
  sealDocumentFrame,
  signWorkspaceExecutionIntent,
  verifyWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import { createE2eeMemberService } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import { registerE2ee } from '../../../../packages/cloud-runtime/src/runtime/handlers/e2ee.ts';
import * as upstream from '../../../../packages/cloud-runtime/src/runtime/upstream-e2ee.js';

function inviteAccount(bridge, accountId) {
  const e2ee = new E2eeSessionController(bridge);
  const state = { userId: '', workspace: '' };
  const calls = {};
  registerE2ee({
    e2ee,
    state,
    channel: {
      handle(method, handler) {
        calls[method] = handler;
      },
      request(method, params) {
        if (method === 'e2eeCustody') return bridge.custody(params);
        assert.equal(method, 'e2eeCloud');
        assert.notEqual(params.path, 'e2eeContent:contentStreamsToken');
        return bridge.cloud(params);
      },
      emit: (_, event) => bridge.emitState(event),
    },
  });
  calls.startInviteAccount({ accountId });
  assert.throws(() => calls.startInviteAccount({ accountId: 'different' }), {
    code: 'account_changed',
  });
  assert.deepEqual(state, { userId: accountId, workspace: '' });
  return { calls, e2ee };
}

function makeCustodyStore() {
  const keks = new Map();
  const slots = new Map();
  const deleteCalls = [];
  return {
    slots,
    deleteCalls,
    async handle(params) {
      if (params.operation === 'getOrCreateKek') {
        if (!keks.has(params.accountId)) {
          keks.set(params.accountId, bytesToBase64(crypto.randomBytes(32)));
        }
        return { ok: true, keyBase64: keks.get(params.accountId) };
      }
      const key = `${params.accountId}:${params.workspaceId ?? ''}:${params.slot ?? ''}`;
      if (params.operation === 'readSlot') {
        const dataBase64 = slots.get(key);
        return dataBase64 ? { ok: true, dataBase64 } : { ok: true };
      }
      if (params.operation === 'writeSlot') {
        slots.set(key, params.dataBase64);
        return { ok: true };
      }
      if (params.operation === 'deleteSlot') {
        deleteCalls.push(key);
        slots.delete(key);
        return { ok: true };
      }
      if (params.operation === 'clearScope') {
        const prefix = `${params.accountId}:${params.workspaceId ?? ''}:`;
        for (const k of [...slots.keys()]) {
          if (k.startsWith(prefix)) slots.delete(k);
        }
        return { ok: true };
      }
      return { ok: false };
    },
  };
}

async function createSignedWorkspaceLedgerFixture() {
  const { e2eeProtocol } = upstream;
  const seeds = {
    signatureSeed: new Uint8Array(32).fill(0x21),
    encryptionSeed: new Uint8Array(32).fill(0x32),
    transportSeed: new Uint8Array(32).fill(0x43),
  };
  const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
  assert.equal(keySetRes._tag, 'Success');
  const { bundle, deviceId } = keySetRes.success;
  const deviceIdHex = bytesToHex(deviceId);
  const epoch0 = new Uint8Array(32).fill(0x66);
  const userId = e2eeProtocol.Bytes.userId(
    new Uint8Array(32).fill(0x07),
  ).success;
  const membershipId = e2eeProtocol.Bytes.membershipId(
    new Uint8Array(16).fill(0x08),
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
  const genesisRecordHex = bytesToHex(genesisRecord);
  return {
    seeds,
    bundle,
    deviceIdHex,
    epoch0,
    genesisHash,
    genesisRecordHex,
    verifiedLedger,
  };
}

async function makeEncryptedRecoveryBundle({
  workspaceId,
  genesisHash,
  password,
  epoch,
  epochKeyBytes,
  seeds,
}) {
  const salt = crypto.randomBytes(16);
  const iv = crypto.randomBytes(12);
  const iterations = 100_000;
  const baseKey = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(password),
    'PBKDF2',
    false,
    ['deriveKey'],
  );
  const aesKey = await crypto.subtle.deriveKey(
    { name: 'PBKDF2', salt, iterations, hash: 'SHA-256' },
    baseKey,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt'],
  );
  const aad = new TextEncoder().encode(
    JSON.stringify(['lody-e2ee-recovery-bundle-v1', workspaceId, genesisHash]),
  );
  const payload = {
    workspaceId,
    genesisHash,
    epoch,
    epochKeyBase64: bytesToBase64(epochKeyBytes),
    ...(seeds
      ? {
          seedsBase64: {
            signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
            encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
            transportSeedBase64: bytesToBase64(seeds.transportSeed),
          },
        }
      : {}),
  };
  const ciphertext = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv, additionalData: aad },
      aesKey,
      new TextEncoder().encode(JSON.stringify(payload)),
    ),
  );
  return JSON.stringify({
    v: 1,
    workspaceId,
    genesisHash,
    saltBase64: bytesToBase64(salt),
    ivBase64: bytesToBase64(iv),
    iterations,
    ciphertextBase64: bytesToBase64(ciphertext),
  });
}

function makeUnlockedAdminMaterial(workspaceId, fx) {
  return {
    workspaceId,
    accountId: 'admin_1',
    genesisHash: fx.genesisHash,
    deviceId: fx.deviceIdHex,
    safetyNumber: '11111 22222 33333 44444 55555 66666',
    epoch: 0,
    ledgerPosition: 1,
    ledgerHead: fx.genesisHash,
    seeds: fx.seeds,
    verifiedLedger: fx.verifiedLedger,
    epochKeys: new Map([[0, new Uint8Array(fx.epoch0)]]),
  };
}

test('PR-5 #s= link invite verifies with upstream 0.21 HMAC-SHA256, derives canonical 32-byte deviceId, and unlocks working data plane', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_e2ee_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  const requests = new Map();
  const uploadedConvexArgs = [];
  const emittedStates = [];

  const cloudHandler = async (params) => {
    assert.equal(params.transport, 'convex');
    uploadedConvexArgs.push({ path: params.path, args: params.args });
    if (params.path === 'e2eeMembers:createInvitation') {
      invitations.set(params.args.offer.token, params.args.offer);
      return { ok: true, status: 200, value: { offer: params.args.offer } };
    }
    if (params.path === 'e2eeMembers:preview') {
      const offer = invitations.get(params.args.token);
      if (!offer) {
        return { ok: true, status: 200, value: { status: 'unavailable' } };
      }
      return { ok: true, status: 200, value: { status: 'available', offer } };
    }
    if (params.path === 'e2eeMembers:submit') {
      const offer = invitations.get(params.args.token);
      const req = {
        requestId: 'req_1',
        workspaceId: offer.workspaceId,
        accountId: 'bob_1',
        applicantName: 'Bob',
        applicantEmail: 'bob@example.com',
        keyPackageHex: params.args.keyPackageHex,
        requestMac: params.args.requestMac,
        offer,
        state: 'pending',
        createdAt: 1700000000000,
        expiresAt: offer.expiresAt,
      };
      requests.set(req.requestId, req);
      return { ok: true, status: 200, value: req };
    }
    if (params.path === 'e2eeMembers:pending') {
      return {
        ok: true,
        status: 200,
        value: { items: [...requests.values()] },
      };
    }
    if (params.path === 'e2eeMembers:read') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeMembers:claim') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      if (params.args.evidenceHex) {
        for (const req of requests.values()) {
          req.state = 'committed';
        }
      }
      return {
        ok: true,
        status: 200,
        value: { status: 'committed', recordHash: '0'.repeat(64) },
      };
    }
    if (params.path === 'e2eeMailbox:put') {
      return { ok: true, status: 200, value: null };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        status: 200,
        value: {
          genesisHash: fx.genesisHash,
          checkpoint: { headHash: fx.genesisHash, length: 1 },
          recordsHex: [fx.genesisRecordHex],
          position: 1,
          epoch: 0,
        },
      };
    }
    return { ok: false, status: 404, errorCode: 'unknown_path' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState: (e) => emittedStates.push(e),
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminService = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    cloud: cloudHandler,
    emitState: (e) => emittedStates.push(e),
  };
  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  const inviteeService = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k97b0btest00001',
    loadUpstream: async () => upstream,
  });

  // 1. Admin creates self-issued #s= link invite.
  const created = await adminService.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  assert.ok(created.inviteUrl.includes(`#e2ee=`));
  assert.ok(
    created.inviteUrl.includes(`&s=${encodeURIComponent(created.shareSecret)}`),
  );
  const frag = new URLSearchParams(created.inviteUrl.split('#')[1] ?? '');
  const publicOffer = JSON.parse(frag.get('e2ee') ?? '{}');
  assert.equal(publicOffer.version, 2);
  assert.equal(publicOffer.token, created.invitationId);
  assert.equal('signature' in publicOffer, false);
  assert.equal('genesisRecordHex' in publicOffer, false);
  assert.ok(
    upstream.e2eeMember.parseMemberLinkSecret(created.shareSecret) !== null,
  );
  assert.ok(
    !JSON.stringify(uploadedConvexArgs).includes(created.shareSecret),
    'linkSecret must never be uploaded to Convex',
  );

  // 2. Invitee submits join request using full inviteUrl with #s=.
  const joined = await inviteeService.e2eeInviteJoin({
    inviteToken: created.inviteUrl,
    deviceLabel: 'iPhone 16',
  });
  assert.equal(joined.workspaceId, workspaceId);
  const storedReq = requests.get('req_1');
  assert.match(storedReq.requestMac, /^[0-9a-f]{64}$/);
  // Verify submitted keyPackage decodes via real upstream `decodeMemberKeyPackage`
  // and carries a canonical 32-byte (64-hex) deviceId.
  const decodedPkg = upstream.e2eeMember.decodeMemberKeyPackage(
    storedReq.keyPackageHex,
  );
  assert.equal(decodedPkg.version, 2);
  assert.match(
    bytesToHex(upstream.e2eeProtocol.deviceIdOf(decodedPkg.request.keyBundle)),
    /^[0-9a-f]{64}$/,
  );
  assert.equal(
    upstream.e2eeMember.verifyMemberJoinRequestMac({
      linkSecret: created.shareSecret,
      workspaceId,
      genesisHash: fx.genesisHash,
      token: created.invitationId,
      keyPackageHex: storedReq.keyPackageHex,
      requestMac: storedReq.requestMac,
    }),
    true,
  );

  // 3. Admin lists pending -> macStatus === 'verified', approves, and linkSecret is deleted.
  const pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests.length, 1);
  assert.equal(pending.requests[0].macStatus, 'verified');

  const decision = await adminService.e2eeInviteDecide({
    workspaceId,
    requestId: 'req_1',
    approve: true,
  });
  assert.deepEqual(decision, { ok: true, status: 'approved' });
  assert.ok(
    adminCustody.deleteCalls.some((k) =>
      k.endsWith(':member.invite.secrets.v1'),
    ),
  );

  // 4. Invitee accepts checkpoint join -> canonical 32-byte deviceId, non-null verifiedLedger,
  //    and live sealDocumentFrame / signWorkspaceExecutionIntent succeed immediately!
  const unlocked = await inviteeService.acceptMemberJoinCheckpoint({
    workspaceId,
    requestId: 'req_1',
    checkpointPosition: 0,
    checkpointHash: fx.genesisHash,
    genesisHash: fx.genesisHash,
    epoch: 0,
    epochKeyBytes: fx.epoch0,
    seeds: fx.seeds,
  });
  assert.equal(unlocked.deviceId, fx.deviceIdHex);
  assert.equal(unlocked.deviceId.length, 64);
  assert.ok(unlocked.verifiedLedger, 'verifiedLedger must be populated');

  const frame = await sealDocumentFrame(inviteeE2ee, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    plaintext: new TextEncoder().encode('member-join-interop'),
  });
  const opened = await openDocumentFrame(inviteeE2ee, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    frame,
  });
  assert.equal(
    new TextDecoder().decode(opened.plaintext),
    'member-join-interop',
  );

  const intent = await signWorkspaceExecutionIntent(inviteeE2ee, {
    workspaceId,
    targetMachineId: 'mach_1',
    scope: 'session:sess_join_1',
    messageId: 'msg_join_1',
    contentDigest: '1'.repeat(64),
  });
  const verifiedIntent = await verifyWorkspaceExecutionIntent(intent, {
    genesisHash: fx.genesisHash,
    workspaceId,
    targetMachineId: 'mach_1',
    scope: 'session:sess_join_1',
    messageId: 'msg_join_1',
    contentDigest: '1'.repeat(64),
    signingPublicKey: fx.bundle.signingPublicKey,
  });
  assert.equal(verifiedIntent, true);
});

test('PR-5 tampered requestMac or substituted keyPackageHex triggers tampered status and hard-blocks approval', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_e2ee_tamper';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  const requests = new Map();

  const cloudHandler = async (params) => {
    if (params.path === 'e2eeMembers:createInvitation') {
      invitations.set(params.args.offer.token, params.args.offer);
      return { ok: true, status: 200, value: { offer: params.args.offer } };
    }
    if (params.path === 'e2eeMembers:preview') {
      return {
        ok: true,
        status: 200,
        value: {
          status: 'available',
          offer: invitations.get(params.args.token),
        },
      };
    }
    if (params.path === 'e2eeMembers:submit') {
      const offer = invitations.get(params.args.token);
      const req = {
        requestId: 'req_tamper',
        workspaceId: offer.workspaceId,
        accountId: 'mallory_1',
        keyPackageHex: params.args.keyPackageHex,
        requestMac: params.args.requestMac,
        offer,
        state: 'pending',
        expiresAt: offer.expiresAt,
      };
      requests.set(req.requestId, req);
      return { ok: true, status: 200, value: req };
    }
    if (params.path === 'e2eeMembers:pending') {
      return {
        ok: true,
        status: 200,
        value: { items: [...requests.values()] },
      };
    }
    if (params.path === 'e2eeMembers:read') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeMembers:reject') {
      return { ok: true, status: 200, value: { state: 'rejected' } };
    }
    return { ok: false, status: 500, errorCode: 'unexpected_call' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState: () => {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminService = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    cloud: cloudHandler,
    emitState: () => {},
  };
  const inviteeService = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: new E2eeSessionController(inviteeBridge),
    getAccountId: () => 'k97ma110ry00001',
    loadUpstream: async () => upstream,
  });

  const created = await adminService.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  await inviteeService.e2eeInviteJoin({ inviteToken: created.inviteUrl });

  const req = requests.get('req_tamper');
  const originalMac = req.requestMac;
  const originalKeyPkg = req.keyPackageHex;

  // Case A: Server strips requestMac.
  req.requestMac = undefined;
  let pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests[0].macStatus, 'tampered');
  await assert.rejects(
    () =>
      adminService.e2eeInviteDecide({
        workspaceId,
        requestId: 'req_tamper',
        approve: true,
      }),
    (err) => err.code === 'e2ee_join_request_tampered',
  );

  // Case B: Server modifies requestMac.
  req.requestMac = (originalMac[0] === '0' ? '1' : '0') + originalMac.slice(1);
  pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests[0].macStatus, 'tampered');
  await assert.rejects(
    () =>
      adminService.e2eeInviteDecide({
        workspaceId,
        requestId: 'req_tamper',
        approve: true,
      }),
    (err) => err.code === 'e2ee_join_request_tampered',
  );

  // Case C: Server substitutes keyPackageHex while keeping original requestMac.
  req.requestMac = originalMac;
  req.keyPackageHex = originalKeyPkg + '00';
  pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests[0].macStatus, 'tampered');
  await assert.rejects(
    () =>
      adminService.e2eeInviteDecide({
        workspaceId,
        requestId: 'req_tamper',
        approve: true,
      }),
    (err) => err.code === 'e2ee_join_request_tampered',
  );

  // Rejecting a tampered request succeeds and cleans up local linkSecret.
  const rejected = await adminService.e2eeInviteDecide({
    workspaceId,
    requestId: 'req_tamper',
    approve: false,
  });
  assert.deepEqual(rejected, { ok: true, status: 'rejected' });
});

test('PR-5 email invite without linkSecret is unverified and requires matching safety number confirmation', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_e2ee_email';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  const requests = new Map();

  const cloudHandler = async (params) => {
    if (params.path === 'e2eeMembers:createInvitation') {
      invitations.set(params.args.offer.token, params.args.offer);
      return { ok: true, status: 200, value: { offer: params.args.offer } };
    }
    if (params.path === 'e2eeMembers:preview') {
      return {
        ok: true,
        status: 200,
        value: {
          status: 'available',
          offer: invitations.get(params.args.token),
        },
      };
    }
    if (params.path === 'e2eeMembers:submit') {
      const offer = invitations.get(params.args.token);
      const req = {
        requestId: 'req_email',
        workspaceId: offer.workspaceId,
        accountId: 'carol_1',
        keyPackageHex: params.args.keyPackageHex,
        offer,
        state: 'pending',
        expiresAt: offer.expiresAt,
      };
      requests.set(req.requestId, req);
      return { ok: true, status: 200, value: req };
    }
    if (params.path === 'e2eeMembers:pending') {
      return {
        ok: true,
        status: 200,
        value: { items: [...requests.values()] },
      };
    }
    if (params.path === 'e2eeMembers:read') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        status: 200,
        value: {
          genesisHash: fx.genesisHash,
          checkpoint: { headHash: fx.genesisHash, length: 1 },
          recordsHex: [fx.genesisRecordHex],
          position: 1,
          epoch: 0,
        },
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      return {
        ok: true,
        status: 200,
        value: { status: 'committed', recordHash: '0'.repeat(64) },
      };
    }
    if (params.path === 'e2eeMailbox:put') {
      return { ok: true, status: 200, value: null };
    }
    return { ok: false, status: 404, errorCode: 'unknown' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState: () => {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminService = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    cloud: cloudHandler,
    emitState: () => {},
  };
  const inviteeService = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: new E2eeSessionController(inviteeBridge),
    getAccountId: () => 'k97car01test001',
    loadUpstream: async () => upstream,
  });

  const created = await adminService.e2eeInviteCreate({
    workspaceId,
    email: 'carol@example.com',
    role: 'member',
  });
  assert.ok(!created.inviteUrl.includes('#s='));
  await inviteeService.e2eeInviteJoin({ inviteToken: created.inviteUrl });

  const pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests[0].macStatus, 'unverified');

  await assert.rejects(
    () =>
      adminService.e2eeInviteDecide({
        workspaceId,
        requestId: 'req_email',
        approve: true,
      }),
    (err) => err.code === 'e2ee_safety_number_confirmation_required',
  );

  const approved = await adminService.e2eeInviteDecide({
    workspaceId,
    requestId: 'req_email',
    approve: true,
    confirmedSafetyNumber: pending.requests[0].safetyNumber,
  });
  assert.deepEqual(approved, { ok: true, status: 'approved' });
});

test('PR-5 e2eeReplaceCheckpoint enforces pairing approval tag + recovery bundle verification, clears device.sealed.v2, and installs verifiedLedger', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_e2ee_replace';
  const custody = makeCustodyStore();
  custody.slots.set(
    `alice_1:${workspaceId}:${CUSTODY_SLOT_NAME}`,
    'old-revoked-slot',
  );
  const historyCalls = [];
  const emittedStates = [];

  const pairingSecret = crypto.randomBytes(16);
  const encodedPairing =
    upstream.e2eeProtocol.encodePairingSecret(pairingSecret);
  assert.equal(encodedPairing._tag, 'Success');
  const pairingCode = encodedPairing.success;
  const pairingKeysRes = upstream.e2eeProtocol.derivePairingKeys(pairingSecret);
  assert.equal(pairingKeysRes._tag, 'Success');
  const pairingKeys = pairingKeysRes.success;

  const validApprovalObj = {
    requestDigest: crypto.randomBytes(32),
    approverDeviceId: Buffer.from(fx.deviceIdHex, 'hex'),
    rows: [
      {
        genesis: Buffer.from(fx.genesisHash, 'hex'),
        admissionRecordHash: crypto.randomBytes(32),
      },
    ],
  };
  const validTagRes = upstream.e2eeProtocol.pairingApprovalTag(
    pairingKeys,
    validApprovalObj,
  );
  assert.equal(validTagRes._tag, 'Success');
  let pairingClaimResponse = { status: 'pending' };

  const bridge = {
    custody: (p) => custody.handle(p),
    cloud: async (params) => {
      if (params.path === 'e2eeWorkspaces:describe') {
        return {
          ok: true,
          status: 200,
          value: {
            genesisHash: fx.genesisHash,
            checkpointPosition: 258,
            checkpointHash: fx.genesisHash,
            epoch: 0,
            epochKeyBase64: bytesToBase64(fx.epoch0),
          },
        };
      }
      if (params.path === 'e2eeAccountPairing:claim') {
        return { ok: true, status: 200, value: pairingClaimResponse };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        historyCalls.push(params.args);
        return {
          ok: true,
          status: 200,
          value: {
            genesisHash: fx.genesisHash,
            checkpoint: { headHash: fx.genesisHash, length: 1 },
            recordsHex: [fx.genesisRecordHex],
            position: 262,
            epoch: 0,
          },
        };
      }
      return { ok: false, status: 404, errorCode: 'unknown' };
    },
    emitState: (e) => emittedStates.push(e),
  };

  const e2ee = new E2eeSessionController(bridge);
  e2ee.haltWorkspace(workspaceId, 'revoked', 'device_revoked');
  const service = createE2eeMemberService({
    bridge,
    e2ee,
    getAccountId: () => 'alice_1',
    loadUpstream: async () => upstream,
  });

  // 1. Unapproved pairing code must be rejected BEFORE clearing custody.
  await assert.rejects(
    () => service.e2eeReplaceCheckpoint({ workspaceId, pairingCode }),
    (err) => err.code === 'e2ee_pairing_approval_required',
  );
  assert.equal(custody.deleteCalls.length, 0);

  // 2. Tampered approval tag must be rejected BEFORE clearing custody.
  const encodedApprovalRes =
    upstream.e2eeProtocol.encodePairingApproval(validApprovalObj);
  assert.equal(encodedApprovalRes._tag, 'Success');
  const encodedApprovalHex = bytesToHex(encodedApprovalRes.success);
  const badTag = new Uint8Array(validTagRes.success);
  badTag[0] ^= 0xff;
  pairingClaimResponse = {
    status: 'approved',
    approvals: [
      {
        approvalHex: encodedApprovalHex,
        approvalTagHex: bytesToHex(badTag),
        invitations: [{ workspaceId, genesisHash: fx.genesisHash }],
        publishedAt: Date.now(),
      },
    ],
  };
  await assert.rejects(
    () => service.e2eeReplaceCheckpoint({ workspaceId, pairingCode }),
    (err) => err.code === 'e2ee_pairing_approval_invalid',
  );
  assert.equal(custody.deleteCalls.length, 0);

  // 3. Forged / wrong-password recovery bundle must be rejected BEFORE clearing custody.
  await assert.rejects(
    () =>
      service.e2eeReplaceCheckpoint({
        workspaceId,
        recoveryBundleJson: '{"v":1,"bad":true}',
        password: 'pw',
      }),
    (err) => err.code === 'e2ee_invalid_recovery_bundle',
  );
  const validBundleJson = await makeEncryptedRecoveryBundle({
    workspaceId,
    genesisHash: fx.genesisHash,
    password: 'correct-horse-battery',
    epoch: 0,
    epochKeyBytes: fx.epoch0,
    seeds: fx.seeds,
  });
  await assert.rejects(
    () =>
      service.e2eeReplaceCheckpoint({
        workspaceId,
        recoveryBundleJson: validBundleJson,
        password: 'wrong-password',
      }),
    (err) => err.code === 'e2ee_recovery_bundle_auth_failed',
  );
  assert.equal(custody.deleteCalls.length, 0);

  // 4. Valid encrypted recovery bundle succeeds, clears 'device.sealed.v2',
  //    starts history from checkpointPosition 258 (not 0), installs canonical 32-byte deviceId
  //    and real verifiedLedger, and unlocks working sealDocumentFrame + signWorkspaceExecutionIntent!
  const replaced = await service.e2eeReplaceCheckpoint({
    workspaceId,
    recoveryBundleJson: validBundleJson,
    password: 'correct-horse-battery',
  });
  assert.deepEqual(replaced, { ok: true, state: 'unlocked', epoch: 0 });
  assert.ok(
    custody.deleteCalls.includes(`alice_1:${workspaceId}:${CUSTODY_SLOT_NAME}`),
    `Must delete ${CUSTODY_SLOT_NAME}, not a wrong slot name`,
  );
  assert.equal(historyCalls[0].fromIndex, 258);

  const unlocked = e2ee.requireUnlocked(workspaceId);
  assert.equal(unlocked.deviceId, fx.deviceIdHex);
  assert.equal(unlocked.deviceId.length, 64);
  assert.ok(unlocked.verifiedLedger, 'verifiedLedger must be populated');

  const sealed = await sealDocumentFrame(e2ee, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    plaintext: new TextEncoder().encode('replaced-checkpoint-ok'),
  });
  const opened = await openDocumentFrame(e2ee, workspaceId, {
    resource: `${workspaceId}:meta`,
    purpose: 'flock-update',
    frame: sealed,
  });
  assert.equal(
    new TextDecoder().decode(opened.plaintext),
    'replaced-checkpoint-ok',
  );

  const intent = await signWorkspaceExecutionIntent(e2ee, {
    workspaceId,
    targetMachineId: 'mach_1',
    scope: 'session:sess_replace_1',
    messageId: 'msg_replace_1',
    contentDigest: '2'.repeat(64),
  });
  const verifiedIntent = await verifyWorkspaceExecutionIntent(intent, {
    genesisHash: fx.genesisHash,
    workspaceId,
    targetMachineId: 'mach_1',
    scope: 'session:sess_replace_1',
    messageId: 'msg_replace_1',
    contentDigest: '2'.repeat(64),
    signingPublicKey: fx.bundle.signingPublicKey,
  });
  assert.equal(verifiedIntent, true);

  // 5. Valid pairing approval tag also succeeds cleanly.
  pairingClaimResponse.approvals[0].approvalTagHex = bytesToHex(
    validTagRes.success,
  );
  const pairingReplaced = await service.e2eeReplaceCheckpoint({
    workspaceId,
    pairingCode,
  });
  assert.deepEqual(pairingReplaced, { ok: true, state: 'unlocked', epoch: 0 });
  assert.equal(e2ee.requireUnlocked(workspaceId).deviceId.length, 64);
  assert.ok(e2ee.requireUnlocked(workspaceId).verifiedLedger);
  upstream.e2eeProtocol.disposePairingKeys(pairingKeys);
});

test('P1-1: workspace creation persists pending intent before RPC and reconciles idempotently after lost response', async () => {
  const accountId = 'k97create000001';
  const custody = makeCustodyStore();
  const createCalls = [];
  let committedByRequestId = null;

  const bridge = {
    custody: (p) => custody.handle(p),
    async cloud(params) {
      assert.equal(params.transport, 'convex');
      assert.equal(params.path, 'e2eeWorkspaces:create');
      createCalls.push(params.args);
      if (!committedByRequestId) {
        // Server commits the workspace on attempt 1, then network drops the response.
        committedByRequestId = {
          workspaceId: 'ws_created_idempotent_1',
          requestId: params.args.requestId,
          slug: params.args.slug,
          genesisRecordHex: params.args.genesisRecordHex,
          deviceCredentialHash: params.args.deviceCredentialHash,
        };
        return { ok: false, status: 503, errorCode: 'network_lost' };
      }
      // Server idempotency check: must match exact requestId, genesisRecordHex, and credentialHash.
      assert.equal(params.args.requestId, committedByRequestId.requestId);
      assert.equal(params.args.slug, committedByRequestId.slug);
      assert.equal(
        params.args.genesisRecordHex,
        committedByRequestId.genesisRecordHex,
      );
      assert.equal(
        params.args.deviceCredentialHash,
        committedByRequestId.deviceCredentialHash,
      );
      return {
        ok: true,
        status: 200,
        value: { workspaceId: committedByRequestId.workspaceId },
      };
    },
    emitState() {},
  };

  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  // Attempt 1: server commits, response is lost.
  await assert.rejects(
    () =>
      onboarding.handlers.e2eeCreateWorkspace({
        name: 'Acme Encrypted',
      }),
    /network_lost/,
  );

  // Pending creation intent must remain sealed in custody; workspace slot not yet created.
  const pendingKeys = [...custody.slots.keys()].filter((k) =>
    k.startsWith(`${accountId}::workspace.create.pending.v1.`),
  );
  assert.equal(
    pendingKeys.length,
    1,
    'Pending creation intent must be persisted before RPC',
  );
  const pendingKey = pendingKeys[0];

  assert.equal(
    pendingKey,
    `${accountId}::workspace.create.pending.v1.7658f1f2e24c347d748944891d712aff`,
  );

  // A full-quota retry without its original intent cannot create a new one.
  await assert.rejects(
    () =>
      onboarding.handlers.e2eeCreateWorkspace({
        name: 'Different Workspace',
        resumeOnly: true,
      }),
    /free_workspace_limit_reached/,
  );
  assert.equal(createCalls.length, 1);

  // Attempt 2: retry with same workspace name reuses exact requestId & device keys and unlocks.
  const result = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Acme Encrypted',
    resumeOnly: true,
  });
  assert.equal(createCalls.length, 2);
  assert.equal(result.workspaceId, 'ws_created_idempotent_1');
  // Without a password there is no file to save: the account's backup comes next.
  assert.equal(result.recoveryBundleJson, undefined);

  // Pending intent must be cleared once finalized, and workspace custody slot must be sealed & unlocked.
  assert.equal(
    custody.slots.has(pendingKey),
    false,
    'Pending creation intent must be deleted after finalization',
  );
  const savedDevice = await openCustodySlot(
    bridge,
    accountId,
    result.workspaceId,
  );
  assert.equal(savedDevice?.deviceId, result.deviceId);
  assert.equal(savedDevice?.genesisHash, result.genesisHash);
  const unlocked = session.requireUnlocked(result.workspaceId);
  assert.equal(unlocked.deviceId, result.deviceId);
  assert.equal(unlocked.genesisHash, result.genesisHash);
});

test('a workspace whose handle the service refuses leaves no saved request behind', async () => {
  const custody = makeCustodyStore();
  const slugs = [];
  let errorCode = 'workspace_slug_taken';
  const bridge = {
    custody: (p) => custody.handle(p),
    async cloud({ args }) {
      slugs.push(args.slug);
      return { ok: false, status: 409, errorCode };
    },
    emitState() {},
  };
  const { handlers } = createE2eeOnboardingController({
    session: new E2eeSessionController(bridge),
    bridge,
    getAccountId: () => 'k97create000002',
  });
  const saved = () =>
    [...custody.slots.keys()].filter((key) => key.includes('create.pending'));
  const create = () =>
    handlers.e2eeCreateWorkspace({ name: 'Acme', slug: 'acme' });
  await assert.rejects(create, /workspace_slug_taken/);
  assert.deepEqual(saved(), []);
  // Any other failure may hide a workspace that was made.
  errorCode = 'e2ee_cloud_failed';
  await assert.rejects(create, /e2ee_cloud_failed/);
  assert.equal(saved().length, 1);
  assert.deepEqual(slugs, ['acme', 'acme']);
});

test('P1-2: join request persists pending identity before submit and reuses exact keys & requestId on retry after lost response', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_join_retry_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  let acceptedSubmit = null;
  const submitCalls = [];

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:createInvitation') {
        invitations.set(params.args.offer.token, params.args.offer);
        return { ok: true, status: 200, value: { offer: params.args.offer } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });
  const invite = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:preview') {
        const offer = invitations.get(params.args.token);
        return { ok: true, status: 200, value: { status: 'available', offer } };
      }
      if (params.path === 'e2eeMembers:submit') {
        submitCalls.push(params.args);
        if (!acceptedSubmit) {
          // Server accepts on attempt 1, then response is lost.
          acceptedSubmit = {
            requestId: 'req_idempotent_1',
            workspaceId,
            accountId: 'k97b0bretry0001',
            keyPackageHex: params.args.keyPackageHex,
            requestMac: params.args.requestMac,
            offer: invitations.get(params.args.token),
            state: 'pending',
            expiresAt: invite.expiresAt,
          };
          return { ok: false, status: 503, errorCode: 'network_lost' };
        }
        // Server rejects if retry sends different keys/keyPackageHex!
        if (params.args.keyPackageHex !== acceptedSubmit.keyPackageHex) {
          return {
            ok: false,
            status: 409,
            errorCode: 'e2ee_member_request_key_mismatch',
          };
        }
        assert.equal(params.args.requestMac, acceptedSubmit.requestMac);
        return { ok: true, status: 200, value: acceptedSubmit };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  const inviteeMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k97b0bretry0001',
    loadUpstream: async () => upstream,
  });

  // Attempt 1: server accepts, response lost.
  await assert.rejects(
    () =>
      inviteeMembers.e2eeInviteJoin({
        inviteToken: invite.inviteUrl,
      }),
    /network_lost/,
  );
  const pendingJoinKeys = [...inviteeCustody.slots.keys()].filter((k) =>
    k.startsWith(
      `k97b0bretry0001:${workspaceId}:${PENDING_MEMBER_JOIN_SLOT_NAME}.`,
    ),
  );
  assert.equal(
    pendingJoinKeys.length,
    1,
    'Pending join identity must be sealed before submit RPC',
  );

  // Attempt 2: retry reuses exact keyPackageHex & requestMac and succeeds!
  const joined = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite.inviteUrl,
  });
  assert.equal(submitCalls.length, 2);
  assert.equal(submitCalls[0].keyPackageHex, submitCalls[1].keyPackageHex);
  assert.equal(submitCalls[0].requestMac, submitCalls[1].requestMac);
  assert.equal(joined.requestId, 'req_idempotent_1');
  assert.equal(joined.workspaceId, workspaceId);

  const sealedDevice = await openCustodySlot(
    inviteeBridge,
    'k97b0bretry0001',
    workspaceId,
  );
  assert.equal(sealedDevice?.pendingState, 'awaiting_approval');
  assert.equal(sealedDevice?.pendingJoinRequestId, 'req_idempotent_1');
});

test('P1-3: refresh queries e2eeMembers:claim and clears stale pending custody when admin rejects or request expires', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_join_reject_1';
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  let claimState = { state: 'pending', expiresAt: Date.now() + 60_000 };
  const claimCalls = [];

  const adminBridge = {
    custody: (p) => makeCustodyStore().handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:createInvitation') {
        invitations.set(params.args.offer.token, params.args.offer);
        return { ok: true, status: 200, value: { offer: params.args.offer } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });
  const invite = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:submit') {
        return {
          ok: true,
          status: 200,
          value: {
            requestId: 'req_reject_1',
            workspaceId,
            accountId: 'k97b0brej000001',
            keyPackageHex: params.args.keyPackageHex,
            offer: invitations.get(params.args.token),
            state: 'pending',
            expiresAt: invite.expiresAt,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        return { ok: false, status: 403, errorCode: 'e2ee_not_member' };
      }
      if (params.path === 'e2eeMembers:claim') {
        claimCalls.push(params.args);
        return {
          ok: true,
          status: 200,
          value: {
            requestId: params.args.requestId,
            workspaceId,
            ...claimState,
          },
        };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const { calls: inviteeMembers } = inviteAccount(
    inviteeBridge,
    'k97b0brej000001',
  );

  await inviteeMembers.e2eeInviteJoin({ inviteToken: invite.inviteUrl });

  // Returning to a fresh invitation view must resume the sealed request without resubmitting it.
  const { calls } = inviteAccount(inviteeBridge, 'k97b0brej000001');
  const stillPending = await calls.e2eeRefresh({ workspaceId });
  assert.equal(stillPending.state, 'awaiting_approval');
  assert.equal(claimCalls.length, 1);
  assert.deepEqual(claimCalls[0], { workspaceId, requestId: 'req_reject_1' });

  // Once admin rejects, refresh reports revoked with reason 'member_join_rejected' and clears custody!
  claimState = { state: 'rejected', expiresAt: Date.now() + 60_000 };
  const rejected = await calls.e2eeRefresh({ workspaceId });
  assert.equal(rejected.state, 'revoked');
  assert.equal(rejected.reason, 'member_join_rejected');
  assert.equal(
    inviteeCustody.slots.has(
      `k97b0brej000001:${workspaceId}:${CUSTODY_SLOT_NAME}`,
    ),
    false,
    'Stale pending device custody must be cleared after rejection',
  );
  assert.equal(
    [...inviteeCustody.slots.keys()].some((k) =>
      k.startsWith(
        `k97b0brej000001:${workspaceId}:${PENDING_MEMBER_JOIN_SLOT_NAME}`,
      ),
    ),
    false,
    'Stale pending join slot must be cleared after rejection',
  );

  // Expired join request reports revoked with reason 'member_join_expired'.
  await calls.e2eeInviteJoin({ inviteToken: invite.inviteUrl });
  claimState = { state: 'pending', expiresAt: Date.now() - 10_000 };
  const expired = await calls.e2eeRefresh({ workspaceId });
  assert.equal(expired.state, 'revoked');
  assert.equal(expired.reason, 'member_join_expired');
});

test('P1-4: e2eeInviteListPending surfaces optional seatPreview when present and omits it when absent', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_seat_preview_1';
  let serverSeatPreview = {
    status: 'billed',
    interval: 'month',
    unitAmount: 1500,
    proratedAmount: 750,
    seatCount: 3,
    nextSeatCount: 4,
    currency: 'usd',
  };

  const adminBridge = {
    custody: (p) => makeCustodyStore().handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:pending') {
        return {
          ok: true,
          status: 200,
          value: {
            items: [],
            ...(serverSeatPreview ? { seatPreview: serverSeatPreview } : {}),
          },
        };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const withPreview = await adminMembers.e2eeInviteListPending({ workspaceId });
  assert.deepEqual(withPreview.seatPreview, {
    status: 'billed',
    interval: 'month',
    unitAmount: 1500,
    proratedAmount: 750,
    seatCount: 3,
    nextSeatCount: 4,
    currency: 'usd',
  });

  serverSeatPreview = undefined;
  const withoutPreview = await adminMembers.e2eeInviteListPending({
    workspaceId,
  });
  assert.equal('seatPreview' in withoutPreview, false);
});

test('BLOCKER 1: creating A (lost response) -> trying B (offline) -> retrying A preserves A keys and keeps B pending', async () => {
  const accountId = 'k97cr8a00000001';
  const custody = makeCustodyStore();
  const committedByName = new Map();
  const createCalls = [];

  const bridge = {
    custody: (p) => custody.handle(p),
    async cloud(params) {
      assert.equal(params.path, 'e2eeWorkspaces:create');
      createCalls.push(params.args);
      if (params.args.name === 'Workspace B') {
        return { ok: false, status: 503, errorCode: 'offline' };
      }
      const existing = committedByName.get(params.args.name);
      if (!existing) {
        committedByName.set(params.args.name, {
          workspaceId: 'ws_A_committed',
          requestId: params.args.requestId,
          slug: params.args.slug,
          genesisRecordHex: params.args.genesisRecordHex,
          deviceCredentialHash: params.args.deviceCredentialHash,
        });
        return { ok: false, status: 503, errorCode: 'network_lost' };
      }
      assert.equal(params.args.requestId, existing.requestId);
      assert.equal(params.args.slug, existing.slug);
      assert.equal(params.args.genesisRecordHex, existing.genesisRecordHex);
      assert.equal(
        params.args.deviceCredentialHash,
        existing.deviceCredentialHash,
      );
      return {
        ok: true,
        status: 200,
        value: { workspaceId: existing.workspaceId },
      };
    },
    emitState() {},
  };

  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  // 1. Create A: server commits, response lost.
  await assert.rejects(
    () =>
      onboarding.handlers.e2eeCreateWorkspace({
        name: 'Workspace A',
        recoveryPassword: 'pw-a',
      }),
    /network_lost/,
  );
  // 2. Try to create B while offline: must NOT overwrite A's pending slot.
  await assert.rejects(
    () =>
      onboarding.handlers.e2eeCreateWorkspace({
        name: 'Workspace B',
        recoveryPassword: 'pw-b',
      }),
    /offline/,
  );
  const pendingSlotsBeforeRetry = [...custody.slots.keys()].filter((k) =>
    k.startsWith(`${accountId}::workspace.create.pending.v1.`),
  );
  assert.equal(pendingSlotsBeforeRetry.length, 2);

  // 3. Retry A: reuses A's exact original keys & requestId, succeeds, and deletes ONLY A's slot.
  const createdA = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Workspace A',
    recoveryPassword: 'pw-a',
  });
  assert.equal(createdA.workspaceId, 'ws_A_committed');
  const pendingSlotsAfterRetry = [...custody.slots.keys()].filter((k) =>
    k.startsWith(`${accountId}::workspace.create.pending.v1.`),
  );
  assert.equal(
    pendingSlotsAfterRetry.length,
    1,
    'Completing A must leave B pending slot intact',
  );
});

test('BLOCKER 2: invite A (lost response) -> invite B (offline) -> retry invite A keeps exact requestId, keyPackageHex, and requestMac', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_multi_invite_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  let acceptedA = null;
  const submitCalls = [];

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:createInvitation') {
        invitations.set(params.args.offer.token, params.args.offer);
        return { ok: true, status: 200, value: { offer: params.args.offer } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });
  const inviteA = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const inviteB = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:submit') {
        submitCalls.push(params.args);
        if (params.args.token === inviteB.invitationId) {
          return { ok: false, status: 503, errorCode: 'offline' };
        }
        if (!acceptedA) {
          acceptedA = {
            requestId: 'req_invite_A',
            workspaceId,
            accountId: 'k97j0na00000001',
            keyPackageHex: params.args.keyPackageHex,
            requestMac: params.args.requestMac,
            offer: invitations.get(params.args.token),
            state: 'pending',
            expiresAt: inviteA.expiresAt,
          };
          return { ok: false, status: 503, errorCode: 'network_lost' };
        }
        if (params.args.keyPackageHex !== acceptedA.keyPackageHex) {
          return { ok: false, status: 409, errorCode: 'e2ee_member_conflict' };
        }
        assert.equal(params.args.requestMac, acceptedA.requestMac);
        return { ok: true, status: 200, value: acceptedA };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  const inviteeMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k97j0na00000001',
    loadUpstream: async () => upstream,
  });

  // 1. Invite A accepted on server, response lost.
  await assert.rejects(
    () => inviteeMembers.e2eeInviteJoin({ inviteToken: inviteA.inviteUrl }),
    /network_lost/,
  );
  // 2. Invite B tried offline: must not overwrite Invite A's pending join slot.
  await assert.rejects(
    () => inviteeMembers.e2eeInviteJoin({ inviteToken: inviteB.inviteUrl }),
    /offline/,
  );
  // 3. Retry Invite A: exact same keyPackageHex & requestMac succeed cleanly!
  const joinedA = await inviteeMembers.e2eeInviteJoin({
    inviteToken: inviteA.inviteUrl,
  });
  assert.equal(joinedA.requestId, 'req_invite_A');
  assert.equal(submitCalls[0].keyPackageHex, submitCalls[2].keyPackageHex);
  assert.equal(submitCalls[0].requestMac, submitCalls[2].requestMac);
});

test('BLOCKER 3: mailbox key installation clears pending join slot and re-opening invite preserves unlocked epoch keys', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_mailbox_protect_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  const requests = new Map();
  const mailboxEnvelopes = [];
  const ledgerRecordsHex = [fx.genesisRecordHex];
  let ledgerHead = fx.genesisHash;

  const cloudHandler = async (params) => {
    if (params.path === 'e2eeMembers:createInvitation') {
      invitations.set(params.args.offer.token, params.args.offer);
      return { ok: true, status: 200, value: { offer: params.args.offer } };
    }
    if (params.path === 'e2eeMembers:submit') {
      const offer = invitations.get(params.args.token);
      const existing = [...requests.values()].find(
        (r) => r.offer.token === params.args.token,
      );
      if (existing) {
        return { ok: true, status: 200, value: existing };
      }
      const req = {
        requestId: 'req_mailbox_1',
        workspaceId,
        accountId: 'k97mbx000000001',
        applicantName: 'Bob',
        applicantEmail: 'bob@example.com',
        keyPackageHex: params.args.keyPackageHex,
        requestMac: params.args.requestMac,
        offer,
        state: 'pending',
        createdAt: 1700000000000,
        expiresAt: offer.expiresAt,
      };
      requests.set(req.requestId, req);
      return { ok: true, status: 200, value: req };
    }
    if (params.path === 'e2eeMembers:read') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      const recHex = params.args.recordHex;
      ledgerRecordsHex.push(recHex);
      const recHash = upstream.e2eeProtocol.hashRecordBytes(
        Buffer.from(recHex, 'hex'),
      );
      ledgerHead = bytesToHex(recHash.toBytes());
      for (const req of requests.values()) {
        req.state = 'committed';
      }
      return {
        ok: true,
        status: 200,
        value: { status: 'committed', recordHash: ledgerHead },
      };
    }
    if (params.path === 'e2eeMailbox:put') {
      mailboxEnvelopes.push({
        sender: fx.deviceIdHex,
        frameHex: params.args.frameHex ?? params.args.envelopeHex,
      });
      return { ok: true, status: 200, value: null };
    }
    if (params.path === 'e2eeEpochStaging:readGroup') {
      return { ok: true, status: 200, value: null };
    }
    if (params.path === 'e2eeMailbox:fetch') {
      return {
        ok: true,
        status: 200,
        value: { items: mailboxEnvelopes, next: null },
      };
    }
    if (params.path === 'e2eeMailbox:report') {
      return { ok: true, status: 200, value: { ok: true } };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      return {
        ok: true,
        status: 200,
        value: {
          workspaceId,
          genesisHash: fx.genesisHash,
          checkpoint: { headHash: ledgerHead, length: ledgerRecordsHex.length },
          startIndex: 0,
          recordsHex: ledgerRecordsHex,
          position: String(ledgerRecordsHex.length),
          nextCursor: null,
        },
      };
    }
    return { ok: false, status: 404, errorCode: 'unknown_path' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const emitted = [];
  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    cloud: cloudHandler,
    emitState: (ev) => emitted.push(ev),
  };
  const { calls: inviteeMembers, e2ee: inviteeE2ee } = inviteAccount(
    inviteeBridge,
    'k97mbx000000001',
  );

  const invite = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const joined = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite.inviteUrl,
  });
  assert.equal(inviteeE2ee.currentWorkspaceId, '');
  assert.equal(inviteeE2ee.isPinnedEncrypted(workspaceId), false);
  await adminMembers.e2eeInviteDecide({
    workspaceId,
    requestId: joined.requestId,
    approve: true,
  });

  // Invitee refreshes and installs epoch 0 key via mailbox.
  const unlockedEvent = await inviteeMembers.e2eeRefresh({ workspaceId });
  assert.equal(unlockedEvent.state, 'unlocked');
  assert.equal(inviteeE2ee.currentWorkspaceId, '');
  assert.throws(() => inviteeE2ee.requireUnlocked(workspaceId));

  // Pending join slot must be cleared on mailbox installation.
  assert.equal(
    [...inviteeCustody.slots.keys()].some((k) =>
      k.startsWith(
        `k97mbx000000001:${workspaceId}:${PENDING_MEMBER_JOIN_SLOT_NAME}`,
      ),
    ),
    false,
    'Mailbox key installation must clear pending join slot',
  );
  const installedBeforeReopen = await openCustodySlot(
    inviteeBridge,
    'k97mbx000000001',
    workspaceId,
  );
  assert.equal(installedBeforeReopen?.pendingState, undefined);
  assert.ok(
    Object.keys(installedBeforeReopen?.epochEnvelopes ?? {}).length > 0,
    'Installed device must hold epoch envelope from mailbox',
  );

  // Re-opening the original invite link must NOT overwrite installed keys with awaiting_approval!
  const beforeEventCount = emitted.length;
  const reopened = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite.inviteUrl,
  });
  assert.equal(reopened.status, 'committed');
  const installedAfterReopen = await openCustodySlot(
    inviteeBridge,
    'k97mbx000000001',
    workspaceId,
  );
  assert.equal(installedAfterReopen?.pendingState, undefined);
  assert.deepEqual(
    installedAfterReopen?.epochEnvelopes,
    installedBeforeReopen?.epochEnvelopes,
  );
  assert.equal(
    emitted
      .slice(beforeEventCount)
      .some((e) => e.state === 'awaiting_approval'),
    false,
    'Re-opening an already-unlocked invite must never emit awaiting_approval',
  );
});

test('BLOCKER 4: stale claim rejection for old request A does not delete newer request B or emit revoked', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_stale_claim_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  let resolveOldClaim;
  const oldClaimStarted = new Promise((r) => {
    resolveOldClaim = r;
  });
  let finishOldClaim;
  const oldClaimGate = new Promise((r) => {
    finishOldClaim = r;
  });

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:createInvitation') {
        invitations.set(params.args.offer.token, params.args.offer);
        return { ok: true, status: 200, value: { offer: params.args.offer } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });
  const inviteA = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const inviteB = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });

  const emitted = [];
  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:submit') {
        const isA = params.args.token === inviteA.invitationId;
        return {
          ok: true,
          status: 200,
          value: {
            requestId: isA ? 'req_old_A' : 'req_new_B',
            workspaceId,
            accountId: 'k97st9e00000001',
            keyPackageHex: params.args.keyPackageHex,
            offer: invitations.get(params.args.token),
            state: 'pending',
            expiresAt: inviteA.expiresAt,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        return { ok: false, status: 403, errorCode: 'e2ee_not_member' };
      }
      if (params.path === 'e2eeMembers:claim') {
        if (params.args.requestId === 'req_old_A') {
          resolveOldClaim();
          await oldClaimGate;
          return {
            ok: true,
            status: 200,
            value: {
              requestId: 'req_old_A',
              workspaceId,
              state: 'rejected',
              expiresAt: Date.now() + 60_000,
            },
          };
        }
        return {
          ok: true,
          status: 200,
          value: {
            requestId: params.args.requestId,
            workspaceId,
            state: 'pending',
            expiresAt: Date.now() + 60_000,
          },
        };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState: (ev) => emitted.push(ev),
  };

  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  inviteeE2ee.onScopeChange('ws_plain_other', 'k97st9e00000001', 'plaintext');
  const inviteeMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k97st9e00000001',
    loadUpstream: async () => upstream,
  });

  // 1. Submit request A and start refresh (pauses inside claim for req_old_A).
  await inviteeMembers.e2eeInviteJoin({ inviteToken: inviteA.inviteUrl });
  const staleRefreshPromise = inviteeE2ee.refreshWorkspace(workspaceId);
  await oldClaimStarted;

  // 2. While claim(req_old_A) is in flight, submit new request B.
  await inviteeMembers.e2eeInviteJoin({ inviteToken: inviteB.inviteUrl });
  const savedB = await openCustodySlot(
    inviteeBridge,
    'k97st9e00000001',
    workspaceId,
  );
  assert.equal(savedB?.pendingJoinRequestId, 'req_new_B');

  // 3. Stale claim(req_old_A) returns rejected: must be ignored completely!
  const beforeEvents = emitted.length;
  finishOldClaim();
  await staleRefreshPromise;

  const afterStale = await openCustodySlot(
    inviteeBridge,
    'k97st9e00000001',
    workspaceId,
  );
  assert.equal(
    afterStale?.pendingJoinRequestId,
    'req_new_B',
    'Stale claim rejection for A must NOT delete B device custody',
  );
  assert.equal(afterStale?.deviceId, savedB?.deviceId);
  assert.ok(
    inviteeCustody.slots.has(
      `k97st9e00000001:${workspaceId}:${savedB.pendingJoinSlot}`,
    ),
    'Stale claim rejection for A must NOT delete B pending join slot',
  );
  assert.equal(
    emitted.slice(beforeEvents).some((e) => e.state === 'revoked'),
    false,
    'Stale claim rejection for A must NOT emit revoked',
  );
});

test('Remaining BLOCKER 1: active non-current member re-opening invite refreshes to unlocked, while removed member with historical epoch keys can re-join with a NEW invite', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_rejoin_revoked_1';
  const adminCustody = makeCustodyStore();
  const inviteeCustody = makeCustodyStore();
  const invitations = new Map();
  const requests = new Map();
  const mailboxEnvelopes = [];
  const ledgerRecordsHex = [fx.genesisRecordHex];
  let ledgerHead = fx.genesisHash;
  const submitTokens = [];
  let simulateRevoked = false;

  const cloudHandler = async (params) => {
    if (params.path === 'e2eeMembers:createInvitation') {
      invitations.set(params.args.offer.token, params.args.offer);
      return { ok: true, status: 200, value: { offer: params.args.offer } };
    }
    if (params.path === 'e2eeMembers:submit') {
      submitTokens.push(params.args.token);
      const offer = invitations.get(params.args.token);
      const existing = [...requests.values()].find(
        (r) => r.offer.token === params.args.token,
      );
      if (existing) {
        if (
          params.args.keyPackageHex !== existing.keyPackageHex ||
          params.args.requestMac !== existing.requestMac
        ) {
          return {
            ok: false,
            status: 409,
            errorCode: 'e2ee_member_conflict',
          };
        }
        return { ok: true, status: 200, value: existing };
      }
      const req = {
        requestId: `req_${submitTokens.length}`,
        workspaceId,
        accountId: 'k97rejn00000001',
        applicantName: 'Bob',
        applicantEmail: 'bob@example.com',
        keyPackageHex: params.args.keyPackageHex,
        requestMac: params.args.requestMac,
        offer,
        state: 'pending',
        createdAt: 1700000000000,
        expiresAt: offer.expiresAt,
      };
      requests.set(req.requestId, req);
      return { ok: true, status: 200, value: req };
    }
    if (params.path === 'e2eeMembers:read') {
      return {
        ok: true,
        status: 200,
        value: requests.get(params.args.requestId),
      };
    }
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      const recHex = params.args.recordHex;
      ledgerRecordsHex.push(recHex);
      const recHash = upstream.e2eeProtocol.hashRecordBytes(
        Buffer.from(recHex, 'hex'),
      );
      ledgerHead = bytesToHex(recHash.toBytes());
      for (const req of requests.values()) {
        req.state = 'committed';
      }
      return {
        ok: true,
        status: 200,
        value: { status: 'committed', recordHash: ledgerHead },
      };
    }
    if (params.path === 'e2eeMailbox:put') {
      mailboxEnvelopes.push({
        sender: fx.deviceIdHex,
        frameHex: params.args.frameHex ?? params.args.envelopeHex,
      });
      return { ok: true, status: 200, value: null };
    }
    if (params.path === 'e2eeEpochStaging:readGroup') {
      return { ok: true, status: 200, value: null };
    }
    if (params.path === 'e2eeMailbox:fetch') {
      return {
        ok: true,
        status: 200,
        value: { items: mailboxEnvelopes, next: null },
      };
    }
    if (params.path === 'e2eeMailbox:report') {
      return { ok: true, status: 200, value: { ok: true } };
    }
    if (params.path === 'e2eeWorkspaces:history') {
      if (simulateRevoked) {
        return { ok: false, status: 403, errorCode: 'e2ee_device_revoked' };
      }
      return {
        ok: true,
        status: 200,
        value: {
          workspaceId,
          genesisHash: fx.genesisHash,
          checkpoint: { headHash: ledgerHead, length: ledgerRecordsHex.length },
          startIndex: 0,
          recordsHex: ledgerRecordsHex,
          position: String(ledgerRecordsHex.length),
          nextCursor: null,
        },
      };
    }
    return { ok: false, status: 404, errorCode: 'unknown_path' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });

  const inviteeBridge = {
    custody: (p) => inviteeCustody.handle(p),
    cloud: cloudHandler,
    emitState() {},
  };
  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  inviteeE2ee.onScopeChange('ws_other_plain', 'k97rejn00000001', 'plaintext');
  const inviteeMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k97rejn00000001',
    loadUpstream: async () => upstream,
  });

  // 1. Join, approve, and unlock via mailbox (non-current workspace).
  const invite1 = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const joined1 = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite1.inviteUrl,
  });
  await adminMembers.e2eeInviteDecide({
    workspaceId,
    requestId: joined1.requestId,
    approve: true,
  });
  assert.equal(
    (await inviteeE2ee.refreshWorkspace(workspaceId)).state,
    'unlocked',
  );
  const installed1 = await openCustodySlot(
    inviteeBridge,
    'k97rejn00000001',
    workspaceId,
  );
  assert.ok(Object.keys(installed1?.epochEnvelopes ?? {}).length > 0);

  // 2. Re-opening original invite on a non-current workspace verifies membership
  // and returns `committed` WITHOUT submitting conflicting new keys (0 new submits).
  const submitsBeforeReopen = submitTokens.length;
  const reopened1 = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite1.inviteUrl,
  });
  assert.equal(reopened1.status, 'committed');
  assert.equal(
    submitTokens.length,
    submitsBeforeReopen,
    'Active member re-opening original invite must not re-submit conflicting keys',
  );
  const afterReopen = await openCustodySlot(
    inviteeBridge,
    'k97rejn00000001',
    workspaceId,
  );
  assert.deepEqual(afterReopen?.epochEnvelopes, installed1?.epochEnvelopes);
  assert.equal(
    (await inviteeE2ee.refreshWorkspace(workspaceId)).state,
    'unlocked',
  );

  // 2b. Same after a cold restart (fresh E2eeSessionController with no onScopeChange yet).
  const coldE2ee = new E2eeSessionController(inviteeBridge);
  const coldMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: coldE2ee,
    getAccountId: () => 'k97rejn00000001',
    loadUpstream: async () => upstream,
  });
  const reopenedCold = await coldMembers.e2eeInviteJoin({
    inviteToken: invite1.inviteUrl,
  });
  assert.equal(reopenedCold.status, 'committed');
  assert.equal(
    submitTokens.length,
    submitsBeforeReopen,
    'Cold-restarted active member re-opening original invite must not hit e2ee_member_conflict',
  );

  // 3. Simulate member being removed/revoked while still holding historical epoch envelopes on disk:
  // Opening a NEW invite MUST submit to the server (never short-circuit to fake `committed`)!
  simulateRevoked = true;
  const invite2 = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const submitsBeforeRejoin = submitTokens.length;
  const rejoined = await inviteeMembers.e2eeInviteJoin({
    inviteToken: invite2.inviteUrl,
  });
  assert.equal(
    submitTokens.length,
    submitsBeforeRejoin + 1,
    'Removed member with historical epoch keys MUST submit new invite to server',
  );
  assert.equal(rejoined.status, 'pending');
  const afterRejoin = await openCustodySlot(
    inviteeBridge,
    'k97rejn00000001',
    workspaceId,
  );
  assert.equal(afterRejoin?.pendingState, 'awaiting_approval');
  assert.equal(afterRejoin?.pendingJoinToken, invite2.invitationId);
});

test('Remaining BLOCKER 2: per-workspace custody lock prevents stale cleanup of A from deleting concurrent new invite B', async () => {
  const fx = await createSignedWorkspaceLedgerFixture();
  const workspaceId = 'ws_lock_race_1';
  const adminCustody = makeCustodyStore();
  const rawInviteeCustody = makeCustodyStore();
  const invitations = new Map();

  let releaseDeletePause;
  const deletePauseGate = new Promise((r) => {
    releaseDeletePause = r;
  });
  let notifyDeletePaused;
  const deletePaused = new Promise((r) => {
    notifyDeletePaused = r;
  });
  let pausedOnce = false;

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    async cloud(params) {
      if (params.path === 'e2eeMembers:createInvitation') {
        invitations.set(params.args.offer.token, params.args.offer);
        return { ok: true, status: 200, value: { offer: params.args.offer } };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState() {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(makeUnlockedAdminMaterial(workspaceId, fx));
  const adminMembers = createE2eeMemberService({
    bridge: adminBridge,
    e2ee: adminE2ee,
    getAccountId: () => 'admin_1',
    loadUpstream: async () => upstream,
  });
  const inviteA = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  const inviteB = await adminMembers.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });

  const emitted = [];
  const inviteeBridge = {
    async custody(params) {
      // Pause right after isPendingJoinStillCurrent passes, during A's deleteSlot(pendingSlot),
      // BEFORE A calls deleteSlot(device.sealed.v2)!
      if (
        !pausedOnce &&
        params.operation === 'deleteSlot' &&
        params.slot?.startsWith(`${PENDING_MEMBER_JOIN_SLOT_NAME}.`)
      ) {
        pausedOnce = true;
        notifyDeletePaused();
        await deletePauseGate;
      }
      return rawInviteeCustody.handle(params);
    },
    async cloud(params) {
      if (params.path === 'e2eeMembers:submit') {
        const isA = params.args.token === inviteA.invitationId;
        return {
          ok: true,
          status: 200,
          value: {
            requestId: isA ? 'req_lock_A' : 'req_lock_B',
            workspaceId,
            accountId: 'k9710ck00000001',
            keyPackageHex: params.args.keyPackageHex,
            offer: invitations.get(params.args.token),
            state: 'pending',
            expiresAt: inviteA.expiresAt,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        return { ok: false, status: 403, errorCode: 'e2ee_not_member' };
      }
      if (params.path === 'e2eeMembers:claim') {
        return {
          ok: true,
          status: 200,
          value: {
            requestId: params.args.requestId,
            workspaceId,
            state: 'rejected',
            expiresAt: Date.now() + 60_000,
          },
        };
      }
      return { ok: false, errorCode: 'unexpected' };
    },
    emitState: (ev) => emitted.push(ev),
  };

  const inviteeE2ee = new E2eeSessionController(inviteeBridge);
  inviteeE2ee.onScopeChange('ws_plain_other', 'k9710ck00000001', 'plaintext');
  const inviteeMembers = createE2eeMemberService({
    bridge: inviteeBridge,
    e2ee: inviteeE2ee,
    getAccountId: () => 'k9710ck00000001',
    loadUpstream: async () => upstream,
  });

  // 1. Submit A, then start refresh which sees rejected and pauses mid-cleanup of A.
  await inviteeMembers.e2eeInviteJoin({ inviteToken: inviteA.inviteUrl });
  const cleanupA = inviteeE2ee.refreshWorkspace(workspaceId);
  await deletePaused;

  // 2. While A is paused mid-cleanup, submit new invite B concurrently!
  const submitB = inviteeMembers.e2eeInviteJoin({
    inviteToken: inviteB.inviteUrl,
  });

  // Give B's submit RPC time to finish and queue behind the per-workspace custody lock.
  await new Promise((r) => setTimeout(r, 30));
  releaseDeletePause();
  await Promise.all([cleanupA, submitB]);

  // 3. B's device.sealed.v2 MUST be intact and the final emitted state MUST be B's awaiting_approval!
  const finalDevice = await openCustodySlot(
    inviteeBridge,
    'k9710ck00000001',
    workspaceId,
  );
  assert.equal(
    finalDevice?.pendingJoinRequestId,
    'req_lock_B',
    'A cleanup must NEVER delete concurrent new invite B device.sealed.v2',
  );
  assert.equal(finalDevice?.pendingState, 'awaiting_approval');
  assert.equal(
    emitted[emitted.length - 1]?.state,
    'awaiting_approval',
    'Final workspace state must reflect B awaiting_approval, not stale A revoked',
  );
});
