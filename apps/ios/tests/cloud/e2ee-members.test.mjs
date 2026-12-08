import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import { Effect } from 'effect';
import {
  CUSTODY_SLOT_NAME,
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  openDocumentFrame,
  sealDocumentFrame,
  signWorkspaceExecutionIntent,
  verifyWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import { createE2eeMemberService } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import * as upstream from '../../../../packages/cloud-runtime/src/runtime/upstream-e2ee.js';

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
