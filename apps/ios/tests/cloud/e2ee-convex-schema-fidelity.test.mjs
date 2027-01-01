import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { requireRotation } from './e2ee-rotation-helper.mjs';
import { Effect } from 'effect';
import { createPersonalCloudConnection } from '../../../../packages/cloud-runtime/src/runtime/e2ee-cloud-adapter.ts';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeMemberService } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

/**
 * Exact `@lody/cloud-api` argument key allowlist for every E2EE Convex function
 * invoked by `packages/cloud-runtime/src/runtime/e2ee-*.ts`.
 * Any guessed/unknown key fails immediately.
 */
const CLOUD_API_ARG_SCHEMAS = {
  'action:e2eeWorkspaces:create': {
    required: [
      'accountId',
      'name',
      'slug',
      'requestId',
      'genesisRecordHex',
      'deviceCredentialHash',
      'developerMode',
    ],
    optional: [],
  },
  'action:e2eeWorkspaces:history': {
    required: ['workspaceId'],
    optional: [
      'cliToken',
      'credential',
      'cursor',
      'after',
      'checkpoint',
      'fromIndex',
      'limit',
    ],
  },
  'action:e2eeWorkspaces:appendRecord': {
    required: ['workspaceId', 'requestId', 'recordHex'],
    optional: [
      'evidenceHex',
      'credentialHash',
      'signerCredential',
      'machinePairingSessionId',
      'pairingSessionId',
    ],
  },
  'query:e2eeWorkspaces:memberProfiles': {
    required: ['workspaceId'],
    optional: [],
  },
  'query:e2eeWorkspaces:describe': {
    required: ['workspaceId'],
    optional: [],
  },
  'mutation:e2eeWorkspaces:reportDeviceProfile': {
    required: ['workspaceId', 'profile'],
    optional: ['credential'],
  },
  'action:e2eeWorkspaces:deleteWorkspace': {
    required: ['workspaceId'],
    optional: [],
  },
  'mutation:e2eeEpochStaging:stageGroup': {
    required: ['workspaceId', 'credential', 'group'],
    optional: ['cliToken', 'round', 'includeReadback'],
  },
  'mutation:e2eeEpochStaging:releaseGroupCapacity': {
    required: ['workspaceId', 'credential', 'key'],
    optional: ['cliToken'],
  },
  'action:e2eeContent:contentStreamsToken': {
    required: ['workspaceId', 'credential'],
    optional: ['cliToken', 'rejectedToken', 'rpcOnly'],
  },
  'query:e2eeMailbox:fetch': {
    required: ['workspaceId', 'credential', 'epoch', 'cursor', 'limit'],
    optional: ['cliToken', 'includeSlot'],
  },
  'mutation:e2eeMailbox:put': {
    required: ['workspaceId', 'credential', 'id', 'frameHex'],
    optional: ['cliToken', 'includeReceipt'],
  },
  'mutation:e2eeAccountPairing:submit': {
    required: [
      'lookupId',
      'requestHex',
      'requestTagHex',
      'direction',
      'deviceName',
      'expiresAt',
      'workspaces',
    ],
    optional: [],
  },
  'query:e2eeAccountPairing:read': {
    required: ['lookupId'],
    optional: [],
  },
  'mutation:e2eeAccountPairing:publish': {
    required: ['lookupId', 'approvalHex', 'approvalTagHex', 'invitations'],
    optional: [],
  },
  'query:e2eeAccountPairing:claim': {
    required: ['lookupId'],
    optional: [],
  },
  'mutation:e2eeAccountPairing:decline': {
    required: ['requestId'],
    optional: [],
  },
  'mutation:e2eeMachinePairing:begin': {
    required: ['workspaceId', 'credential', 'offer'],
    optional: ['cliToken'],
  },
  'query:e2eeMachinePairing:inspect': {
    required: ['workspaceId', 'credential', 'pairingSessionId'],
    optional: ['cliToken'],
  },
  'mutation:e2eeMachinePairing:complete': {
    required: ['workspaceId', 'credential', 'pairingSessionId'],
    optional: ['cliToken', 'includeBootstrap'],
  },
  'mutation:e2eeMachinePairing:cancel': {
    required: ['workspaceId', 'credential', 'pairingSessionId'],
    optional: ['cliToken'],
  },
  'mutation:e2eeMembers:createInvitation': {
    required: ['workspaceId', 'credential', 'offer'],
    optional: ['cliToken', 'email'],
  },
  'query:e2eeMembers:workspaces': {
    required: [],
    optional: [],
  },
  'query:e2eeMembers:preview': {
    required: ['token'],
    optional: [],
  },
  'mutation:e2eeMembers:submit': {
    required: ['token', 'keyPackageHex'],
    optional: ['requestMac'],
  },
  'query:e2eeMembers:pending': {
    required: ['workspaceId', 'credential'],
    optional: ['cliToken'],
  },
  'query:e2eeMembers:read': {
    required: ['workspaceId', 'credential', 'requestId'],
    optional: ['cliToken'],
  },
  'mutation:e2eeMembers:reject': {
    required: ['workspaceId', 'credential', 'requestId'],
    optional: ['cliToken'],
  },
  'query:e2eeMembers:claim': {
    required: ['workspaceId', 'requestId'],
    optional: [],
  },
};

function assertExactCloudApiArgs(kind, path, args) {
  const key = `${kind}:${path}`;
  const schema = CLOUD_API_ARG_SCHEMAS[key];
  assert.ok(schema, `Missing schema definition for ${key}`);
  assert.ok(
    args && typeof args === 'object' && !Array.isArray(args),
    `${key} args must be an object`,
  );
  const actualKeys = Object.keys(args);
  const allowed = new Set([...schema.required, ...schema.optional]);
  for (const req of schema.required) {
    assert.ok(
      req in args,
      `${key} missing required @lody/cloud-api arg "${req}" (got: ${actualKeys.join(', ')})`,
    );
  }
  for (const k of actualKeys) {
    assert.ok(
      allowed.has(k),
      `${key} contains unexpected/guessed arg "${k}" (allowed: ${[...allowed].join(', ')})`,
    );
  }
}

test('strict @lody/cloud-api schema fidelity across all E2EE Convex endpoints & PersonalCloudConnection adapter', async () => {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol } = upstream;
  const accountId = 'k97schematest01';
  const kek = crypto.getRandomValues(new Uint8Array(32));
  const kekBase64 = bytesToBase64(kek);
  const slots = new Map();
  const observedEndpoints = new Set();
  const pairingRelay = new Map();
  const storedRecordsHex = [];
  let storedGenesisHash = '';
  let storedHeadHash = '';
  let lastInviteOffer;
  let lastMemberRequest;
  let admittedRecordHex = '';
  let lastMailboxPutFrameHex = '';

  const bridge = {
    async custody(params) {
      if (params.operation === 'getOrCreateKek') {
        return { ok: true, keyBase64: kekBase64 };
      }
      const key = `${params.accountId}:${params.workspaceId}:${params.slot}`;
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
      return { ok: true };
    },
    async cloud(params) {
      assert.equal(params.transport, 'convex');
      assertExactCloudApiArgs(params.kind, params.path, params.args);
      observedEndpoints.add(`${params.kind}:${params.path}`);

      if (params.path === 'e2eeEpochStaging:stageGroup') {
        return { ok: true, value: { ok: true, group: params.args.group } };
      }
      if (params.path === 'e2eeWorkspaces:create') {
        assert.equal(params.args.accountId, accountId);
        assert.equal(params.args.developerMode, true);
        assert.match(params.args.requestId, /^[0-9a-f]{32}$/);
        assert.match(params.args.deviceCredentialHash, /^[0-9a-f]{64}$/);
        assert.ok(params.args.slug.length >= 2);
        // Verify genesis record embeds canonical `accountUserId(accountId)`, NOT sha256(accountId)!
        storedRecordsHex.length = 0;
        storedRecordsHex.push(params.args.genesisRecordHex);
        const decoded = e2eeProtocol.decodeRecord(
          hexToBytes(params.args.genesisRecordHex),
        );
        assert.equal(decoded._tag, 'Success');
        const expectedUserIdHex = bytesToHex(
          e2eeProtocol.accountUserId(accountId).success.toBytes(),
        );
        assert.equal(
          bytesToHex(decoded.success.body.userId.toBytes()),
          expectedUserIdHex,
        );
        storedGenesisHash = bytesToHex(
          e2eeProtocol
            .hashRecordBytes(hexToBytes(params.args.genesisRecordHex))
            .toBytes(),
        );
        storedHeadHash = storedGenesisHash;
        return {
          ok: true,
          value: {
            workspaceId: 'ws-schema-1',
            contentMode: 'e2ee',
            contentModeVersion: 1,
            cryptoOrgId: storedGenesisHash,
            genesisHash: storedGenesisHash,
            activation: 'control-only',
            name: params.args.name,
            slug: params.args.slug,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:history') {
        return {
          ok: true,
          value: {
            workspaceId: params.args.workspaceId,
            genesisHash: storedGenesisHash,
            checkpoint: {
              headHash: storedHeadHash,
              length: storedRecordsHex.length,
            },
            startIndex: 0,
            recordsHex: [...storedRecordsHex],
            position: `pos-${storedRecordsHex.length}`,
            nextCursor: null,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:appendRecord') {
        storedRecordsHex.push(params.args.recordHex);
        storedHeadHash = bytesToHex(
          e2eeProtocol
            .hashRecordBytes(hexToBytes(params.args.recordHex))
            .toBytes(),
        );
        if (params.args.evidenceHex) {
          admittedRecordHex = params.args.recordHex;
        }
        return {
          ok: true,
          value: { status: 'committed', recordHash: storedHeadHash },
        };
      }
      if (params.path === 'e2eeMembers:workspaces') {
        return {
          ok: true,
          value: [
            {
              id: 'ws-schema-1',
              name: 'Workspace',
              genesisHash: storedGenesisHash,
            },
          ],
        };
      }
      if (params.path === 'e2eeWorkspaces:memberProfiles') {
        return {
          ok: true,
          value: { workspaceId: params.args.workspaceId, profiles: [] },
        };
      }
      if (params.path === 'e2eeContent:contentStreamsToken') {
        return {
          ok: true,
          value: {
            token: 'streams-tok-e2ee-1',
            attachmentToken: 'a'.repeat(64),
            bucketId: 'bucket-1',
            gatewayBaseUrl: 'https://streams.lody.ai',
            expiresIn: 300,
            expiresAt: Date.now() + 300_000,
          },
        };
      }
      if (params.path === 'e2eeMailbox:fetch') {
        return { ok: true, value: { items: [], next: null } };
      }
      if (params.path === 'e2eeMailbox:put') {
        lastMailboxPutFrameHex = params.args.frameHex;
        return { ok: true, value: null };
      }
      if (params.path === 'e2eeAccountPairing:submit') {
        pairingRelay.set(params.args.lookupId, {
          requestId: 'req-schema-1',
          status: 'pending',
          lookupId: params.args.lookupId,
          requestHex: params.args.requestHex,
          requestTagHex: params.args.requestTagHex,
          deviceName: params.args.deviceName,
          approximateLocation: null,
          requestedAt: Date.now(),
          expiresAt: params.args.expiresAt,
          workspaces: params.args.workspaces,
        });
        return {
          ok: true,
          value: {
            requestId: 'req-schema-1',
            status: 'pending',
            deviceName: params.args.deviceName,
            approximateLocation: null,
            requestedAt: Date.now(),
            expiresAt: params.args.expiresAt,
          },
        };
      }
      if (params.path === 'e2eeAccountPairing:read') {
        return {
          ok: true,
          value: pairingRelay.get(params.args.lookupId) ?? null,
        };
      }
      if (params.path === 'e2eeAccountPairing:publish') {
        return { ok: true, value: { status: 'published' } };
      }
      if (params.path === 'e2eeAccountPairing:claim') {
        return { ok: true, value: { status: 'pending', approvals: [] } };
      }
      if (params.path === 'e2eeAccountPairing:decline') {
        return { ok: true, value: { status: 'declined' } };
      }
      if (params.path === 'e2eeMachinePairing:begin') {
        return { ok: true, value: { status: 'pending' } };
      }
      if (params.path === 'e2eeMachinePairing:inspect') {
        return { ok: true, value: { status: 'pending' } };
      }
      if (params.path === 'e2eeMachinePairing:cancel') {
        return { ok: true, value: { status: 'cancelled' } };
      }
      if (params.path === 'e2eeMembers:createInvitation') {
        assert.match(params.args.offer.token, /^[0-9a-f]{64}$/);
        assert.equal(params.args.offer.version, 2);
        assert.match(params.args.offer.signature, /^[0-9a-f]{6810}$/);
        assert.ok(
          params.args.offer.expiresAt <= Date.now() + 48 * 60 * 60 * 1000,
          'member offer expiresAt must stay within 48h MEMBER_INVITATION_LIFETIME',
        );
        lastInviteOffer = params.args.offer;
        return { ok: true, value: { offer: params.args.offer } };
      }
      if (params.path === 'e2eeMembers:preview') {
        return {
          ok: true,
          value: {
            status: 'available',
            workspaceName: 'Schema Vault',
            workspaceSlug: 'schema-vault',
            offer: lastInviteOffer,
            recipientEmailMasked: null,
            matchesRecipient: null,
          },
        };
      }
      if (params.path === 'e2eeMembers:submit') {
        const decodedPkg = upstream.e2eeMember.decodeMemberKeyPackage(
          params.args.keyPackageHex,
        );
        assert.equal(decodedPkg.version, 2);
        assert.match(decodedPkg.credentialHash, /^[0-9a-f]{64}$/);
        assert.match(decodedPkg.bindingSignature, /^[0-9a-f]{192}$/);
        lastMemberRequest = {
          id: 'req-mem-1',
          requestId: 'a'.repeat(32),
          workspaceId: lastInviteOffer.workspaceId,
          accountId: 'k97j01ner000001',
          keyPackageHex: params.args.keyPackageHex,
          signingPublicKey: 'b'.repeat(64),
          source: 'link',
          state: 'pending',
          expiresAt: Date.now() + 3600_000,
          offer: lastInviteOffer,
          ...(params.args.requestMac
            ? { requestMac: params.args.requestMac }
            : {}),
        };
        return { ok: true, value: lastMemberRequest };
      }
      if (params.path === 'e2eeMembers:pending') {
        return {
          ok: true,
          value: {
            items: lastMemberRequest ? [lastMemberRequest] : [],
            invitations: [],
            hasMore: false,
          },
        };
      }
      if (params.path === 'e2eeMembers:read') {
        return { ok: true, value: lastMemberRequest };
      }
      return { ok: true, value: {} };
    },
    emitState() {},
  };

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
  const members = createE2eeMemberService({
    bridge,
    e2ee: session,
    getAccountId: () => accountId,
  });

  // 1. Workspace creation + encrypted Streams token acquisition.
  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Schema Vault',
    recoveryPassword: 'test-recovery-password',
  });
  const token = await session.fetchContentStreamsToken(created.workspaceId);
  assert.equal(token.token, 'streams-tok-e2ee-1');

  // 2. PersonalCloudConnection adapter routes through bridge & ConvexError cleanly.
  const conn = createPersonalCloudConnection(upstream, bridge, () => accountId);
  assert.equal(await Effect.runPromise(conn.currentAccount()), accountId);
  const profiles = await conn.client.query('e2eeWorkspaces:memberProfiles', {
    workspaceId: created.workspaceId,
  });
  assert.equal(profiles.workspaceId, created.workspaceId);

  // 3. Management list + manual Tag 7 rotation (exact appendRecord schema).
  await management.handlers.e2eeManageList({
    workspaceId: created.workspaceId,
  });
  await requireRotation(session, bridge, created.workspaceId);
  await management.handlers.e2eeManageAction({
    workspaceId: created.workspaceId,
    action: 'rotate_epoch',
  });

  // 4. Account pairing submit / read / publish / claim / decline (two devices).
  const requesterOnboarding = createE2eeOnboardingController({
    session: new E2eeSessionController(bridge),
    bridge,
    getAccountId: () => accountId,
  });
  const started = await onboarding.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId: created.workspaceId,
  });
  const req = await requesterOnboarding.handlers.e2eePairStart({
    mode: 'requester',
    workspaceId: created.workspaceId,
    pairingCode: started.pairingCode,
  });
  await onboarding.handlers.e2eePairPoll({
    pairingSessionId: started.pairingSessionId,
    workspaceId: created.workspaceId,
  });
  await requesterOnboarding.handlers.e2eePairPoll({
    pairingSessionId: req.pairingSessionId,
    workspaceId: created.workspaceId,
  });
  await onboarding.handlers.e2eePairApprove({
    pairingSessionId: started.pairingSessionId,
    workspaceId: created.workspaceId,
    approve: true,
  });

  // 5. Machine offer begin / inspect / cancel.
  const offer = await onboarding.handlers.e2eeMachineOffer({
    operation: 'create',
    workspaceId: created.workspaceId,
  });
  await onboarding.handlers.e2eeMachineOffer({
    operation: 'poll',
    workspaceId: created.workspaceId,
    offerId: offer.offerId,
  });
  await onboarding.handlers.e2eeMachineOffer({
    operation: 'cancel',
    workspaceId: created.workspaceId,
    offerId: offer.offerId,
  });

  // 6. Re-activate workspace (exercises exact history schema).
  await session.activateWorkspace(
    created.workspaceId,
    accountId,
    created.genesisHash,
  );

  // 7. Member invite create (64-hex token + 6810-hex signature + canonical #e2ee=...&s=... URL)
  //    -> join (real v2 keyPackageHex) -> approve (real Tag 1 AdmitMember + mailbox:put).
  const inv = await members.e2eeInviteCreate({
    workspaceId: created.workspaceId,
    role: 'member',
  });
  const invHash = inv.inviteUrl.split('#')[1] ?? '';
  const invFrag = new URLSearchParams(invHash);
  assert.equal(invFrag.get('s'), inv.shareSecret);
  const embeddedOffer = JSON.parse(invFrag.get('e2ee') ?? '{}');
  assert.equal(embeddedOffer.version, 2);
  assert.equal(embeddedOffer.workspaceId, created.workspaceId);
  assert.equal(embeddedOffer.genesisHash, created.genesisHash);
  assert.equal(embeddedOffer.token, inv.invitationId);
  assert.equal('signature' in embeddedOffer, false);
  assert.equal('genesisRecordHex' in embeddedOffer, false);

  const joinerMembers = createE2eeMemberService({
    bridge,
    e2ee: new E2eeSessionController(bridge),
    getAccountId: () => 'k97j01ner000001',
  });
  // Exercise both `e2eeMembers:preview` (bare token + shareSecret) and full inviteUrl parsing.
  const joinRes = await joinerMembers.e2eeInviteJoin({
    inviteToken: inv.invitationId,
    shareSecret: inv.shareSecret,
  });
  await members.e2eeInviteListPending({ workspaceId: created.workspaceId });
  await members.e2eeInviteDecide({
    workspaceId: created.workspaceId,
    requestId: joinRes.requestId,
    approve: true,
  });
  // Verify admitted record decodes as real Tag 1 `admitMember` and epoch envelope was uploaded!
  const decodedAdmit = e2eeProtocol.decodeRecord(hexToBytes(admittedRecordHex));
  assert.equal(decodedAdmit._tag, 'Success');
  assert.equal(decodedAdmit.success.body.operation.type, 'admitMember');
  assert.ok(lastMailboxPutFrameHex.length > 0);

  for (const expected of [
    'action:e2eeWorkspaces:create',
    'action:e2eeWorkspaces:history',
    'action:e2eeWorkspaces:appendRecord',
    'query:e2eeWorkspaces:memberProfiles',
    'mutation:e2eeWorkspaces:reportDeviceProfile',
    'action:e2eeContent:contentStreamsToken',
    'mutation:e2eeMailbox:put',
    'mutation:e2eeAccountPairing:submit',
    'query:e2eeAccountPairing:read',
    'mutation:e2eeAccountPairing:publish',
    'query:e2eeAccountPairing:claim',
    'mutation:e2eeMachinePairing:begin',
    'query:e2eeMachinePairing:inspect',
    'mutation:e2eeMachinePairing:cancel',
    'mutation:e2eeMembers:createInvitation',
    'query:e2eeMembers:preview',
    'mutation:e2eeMembers:submit',
    'query:e2eeMembers:pending',
    'query:e2eeMembers:read',
  ]) {
    assert.ok(
      observedEndpoints.has(expected),
      `Expected schema-validated call to ${expected}`,
    );
  }
});

test('E2EECloud.swift allowlist covers e2eeEpochStaging:releaseGroupCapacity, reportDeviceProfile, and deleteWorkspace', () => {
  // Assumption: Swift E2EECloud.allowedConvexPaths must mirror all public backend e2ee* endpoints
  // so no valid 0.21 call is rejected by the native bridge allowlist.
  const swiftSource = fs.readFileSync(
    'packages/LodyKit/Sources/LodyKit/Cloud/E2EECloud.swift',
    'utf8',
  );
  assert.ok(
    swiftSource.includes('"e2eeEpochStaging:releaseGroupCapacity"'),
    'E2EECloud.swift must allow mutation e2eeEpochStaging:releaseGroupCapacity',
  );
  assert.ok(
    swiftSource.includes('"e2eeWorkspaces:reportDeviceProfile"'),
    'E2EECloud.swift must allow mutation e2eeWorkspaces:reportDeviceProfile',
  );
  assert.ok(
    swiftSource.includes('"e2eeWorkspaces:deleteWorkspace"'),
    'E2EECloud.swift must allow action e2eeWorkspaces:deleteWorkspace',
  );
});
