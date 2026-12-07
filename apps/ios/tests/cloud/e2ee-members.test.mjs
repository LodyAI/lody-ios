import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';
import {
  E2eeSessionController,
  bytesToBase64,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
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

function makeUnlockedAdminMaterial(workspaceId, genesisHash) {
  return {
    workspaceId,
    accountId: 'admin_1',
    genesisHash,
    deviceId: 'dev_admin_01',
    safetyNumber: '11111 22222 33333 44444 55555 66666',
    epoch: 2,
    ledgerPosition: 129,
    ledgerHead: 'b'.repeat(64),
    seeds: {
      signatureSeed: crypto.randomBytes(32),
      encryptionSeed: crypto.randomBytes(32),
      transportSeed: crypto.randomBytes(32),
    },
    verifiedLedger: undefined,
    epochKeys: new Map([[2, crypto.randomBytes(32)]]),
  };
}

test('PR-5 #s= link invite verifies with upstream 0.21 HMAC-SHA256, never uploads secret, and deletes secret after approval', async () => {
  const workspaceId = 'ws_e2ee_1';
  const genesisHash = 'a'.repeat(64);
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
      if (!offer)
        return { ok: true, status: 200, value: { status: 'unavailable' } };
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
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      const req = requests.get(params.args.requestId);
      if (req) req.state = 'committed';
      return { ok: true, status: 200, value: { ok: true } };
    }
    return { ok: false, status: 404, errorCode: 'unknown_path' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState: (e) => emittedStates.push(e),
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(
    makeUnlockedAdminMaterial(workspaceId, genesisHash),
  );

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
    getAccountId: () => 'bob_1',
    loadUpstream: async () => upstream,
  });

  // 1. Admin creates self-issued #s= link invite.
  const created = await adminService.e2eeInviteCreate({
    workspaceId,
    role: 'member',
  });
  assert.ok(created.inviteUrl.includes(`#s=${created.shareSecret}`));
  assert.ok(
    upstream.e2eeMember.parseMemberLinkSecret(created.shareSecret) !== null,
  );
  // Zero-leak: shareSecret must NEVER be uploaded to Convex.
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
  assert.equal(joined.requestId, 'req_1');
  assert.ok(joined.safetyNumber && joined.safetyNumber.length > 0);
  const storedReq = requests.get('req_1');
  assert.match(storedReq.requestMac, /^[0-9a-f]{64}$/);
  // Bit-level interop check directly against upstream verifyMemberJoinRequestMac.
  assert.equal(
    upstream.e2eeMember.verifyMemberJoinRequestMac({
      linkSecret: created.shareSecret,
      workspaceId,
      genesisHash,
      token: created.invitationId,
      keyPackageHex: storedReq.keyPackageHex,
      requestMac: storedReq.requestMac,
    }),
    true,
  );

  // 3. Admin lists pending -> macStatus === 'verified'.
  const pending = await adminService.e2eeInviteListPending({ workspaceId });
  assert.equal(pending.requests.length, 1);
  assert.equal(pending.requests[0].macStatus, 'verified');

  // 4. Admin approves -> succeeds and deletes local linkSecret.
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
    'Consumed linkSecret slot must be deleted after approval',
  );
});

test('PR-5 tampered requestMac or substituted keyPackageHex triggers tampered status and hard-blocks approval', async () => {
  const workspaceId = 'ws_e2ee_tamper';
  const genesisHash = 'c'.repeat(64);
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
  adminE2ee.installUnlockedMaterial(
    makeUnlockedAdminMaterial(workspaceId, genesisHash),
  );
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
    getAccountId: () => 'mallory_1',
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
  const workspaceId = 'ws_e2ee_email';
  const genesisHash = 'd'.repeat(64);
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
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      return { ok: true, status: 200, value: { ok: true } };
    }
    return { ok: false, status: 404, errorCode: 'unknown' };
  };

  const adminBridge = {
    custody: (p) => adminCustody.handle(p),
    cloud: cloudHandler,
    emitState: () => {},
  };
  const adminE2ee = new E2eeSessionController(adminBridge);
  adminE2ee.installUnlockedMaterial(
    makeUnlockedAdminMaterial(workspaceId, genesisHash),
  );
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
    getAccountId: () => 'carol_1',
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

  // Approving without safety number fails closed.
  await assert.rejects(
    () =>
      adminService.e2eeInviteDecide({
        workspaceId,
        requestId: 'req_email',
        approve: true,
      }),
    (err) => err.code === 'e2ee_safety_number_confirmation_required',
  );

  // Approving with matching safety number succeeds.
  const approved = await adminService.e2eeInviteDecide({
    workspaceId,
    requestId: 'req_email',
    approve: true,
    confirmedSafetyNumber: pending.requests[0].safetyNumber,
  });
  assert.deepEqual(approved, { ok: true, status: 'approved' });
});

test('PR-5 revoked device performs in-place checkpoint replacement without position-0 full replay', async () => {
  const workspaceId = 'ws_e2ee_replace';
  const genesisHash = 'e'.repeat(64);
  const checkpointHash = 'f'.repeat(64);
  const custody = makeCustodyStore();
  custody.slots.set(
    'alice_1:ws_e2ee_replace:device.state.v2',
    'old-revoked-slot',
  );
  const historyCalls = [];
  const emittedStates = [];

  const bridge = {
    custody: (p) => custody.handle(p),
    cloud: async (params) => {
      if (params.path === 'e2eeWorkspaces:describe') {
        return {
          ok: true,
          status: 200,
          value: {
            genesisHash,
            checkpointPosition: 258,
            checkpointHash,
            epoch: 4,
            epochKeyBase64: bytesToBase64(crypto.randomBytes(32)),
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        historyCalls.push(params.args);
        return {
          ok: true,
          status: 200,
          value: {
            position: 262,
            headHash: '9'.repeat(64),
            epoch: 4,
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

  // Invalid pairing code fails closed before touching custody.
  await assert.rejects(
    () =>
      service.e2eeReplaceCheckpoint({
        workspaceId,
        pairingCode: 'INVALID-CODE',
      }),
    (err) => err.code === 'e2ee_invalid_pairing_code',
  );

  // Valid upstream Crockford base32 pairing string succeeds in-place.
  const encoded = upstream.e2eeProtocol.encodePairingSecret(
    crypto.randomBytes(16),
  );
  assert.equal(encoded._tag, 'Success');
  const result = await service.e2eeReplaceCheckpoint({
    workspaceId,
    pairingCode: encoded.success,
  });
  assert.deepEqual(result, { ok: true, state: 'unlocked', epoch: 4 });
  assert.ok(
    custody.deleteCalls.includes('alice_1:ws_e2ee_replace:device.state.v2'),
  );
  assert.equal(historyCalls.length, 1);
  assert.equal(
    historyCalls[0].fromPosition,
    258,
    'Checkpoint replacement must start at checkpointPosition, not position 0',
  );
  const unlocked = e2ee.requireUnlocked(workspaceId);
  assert.equal(unlocked.epoch, 4);
  assert.equal(unlocked.ledgerPosition, 262);
  assert.equal(emittedStates.at(-1)?.state, 'unlocked');
});
