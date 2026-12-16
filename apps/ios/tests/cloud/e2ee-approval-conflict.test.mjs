import assert from 'node:assert/strict';
import test from 'node:test';
import { Effect } from 'effect';
import { generateDeviceCredential } from '../../../../packages/cloud-runtime/src/runtime/e2ee-cloud-adapter.ts';
import { createE2eeMemberService } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  bytesToHex,
  hexToBytes,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import { ACCOUNT, WORKSPACE, makeWorkspace } from './e2ee-server-fixture.mjs';

const APPEND = 'e2eeWorkspaces:appendRecord';
const onboarding = (device, session) =>
  createE2eeOnboardingController({
    session,
    bridge: device.bridge,
    getAccountId: () => ACCOUNT,
  }).handlers;

/** Each returns `approve()` for a request that is ready to be approved by `session`. */
const approvals = {
  async device({ server, desktop, session }) {
    const phone = server.identity();
    const requester = server.session(phone);
    const started = await onboarding(phone, requester).e2eePairStart({
      mode: 'requester',
      workspaceId: WORKSPACE,
      deviceLabel: 'iPhone',
    });
    const approver = onboarding(desktop, session);
    const { pairingSessionId } = await approver.e2eePairStart({
      mode: 'approver',
      workspaceId: WORKSPACE,
      pairingCode: started.pairingCode,
    });
    return () =>
      approver.e2eePairApprove({
        pairingSessionId,
        approve: true,
        workspaceId: WORKSPACE,
      });
  },

  async machine({ server, desktop, session }) {
    const { e2eeProtocol, e2eeRemotePairing, e2eeDeviceSignature } =
      server.upstream;
    const handlers = onboarding(desktop, session);
    const created = await handlers.e2eeMachineOffer({
      operation: 'create',
      workspaceId: WORKSPACE,
      label: 'Mac',
      deploymentUrl: 'https://convex.example.test/',
      ingressUrl: 'https://worker.example.test/',
    });
    const pairing = server.machineSession(created.offerId);
    const { seeds } = server.identity();
    const keys = e2eeProtocol.deriveDeviceKeySet(seeds).success;
    const { credentialHash } = generateDeviceCredential();
    const material = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: seeds.signatureSeed,
            encryptionPublicKey: keys.bundle.encryptionPublicKey,
            transportPublicKey: keys.bundle.transportPublicKey,
          });
          const admission = yield* e2eeProtocol.prepareDeviceAdmission({
            genesis: server.view.genesis,
            membershipId: e2eeProtocol.Bytes.membershipId(
              hexToBytes(pairing.offer.membershipId),
            ).success,
            kind: 'machine',
            machineId: 'machine-1',
            signer,
          });
          return {
            version: 2,
            pairingSessionId: created.offerId,
            machineId: 'machine-1',
            deviceId: bytesToHex(keys.deviceId),
            credentialHash,
            possessionEvidenceHex: bytesToHex(admission.evidence),
            bindingSignature: bytesToHex(
              yield* e2eeDeviceSignature.signDeviceCredentialBindingV2(
                {
                  genesis: hexToBytes(server.genesisHash),
                  pairingSessionId: hexToBytes(created.offerId),
                  deviceId: keys.deviceId,
                  credentialHash: hexToBytes(credentialHash),
                },
                signer,
              ),
            ),
          };
        }),
      ),
    );
    Object.assign(pairing, {
      status: 'claimed',
      material,
      claimMac: await e2eeRemotePairing.remoteMachineClaimMacV1({
        claimSecret: created.claimSecret,
        pairingSessionId: created.offerId,
        genesisHash: server.genesisHash,
        material,
      }),
    });
    const claim = await handlers.e2eeMachineOffer({
      operation: 'poll',
      workspaceId: WORKSPACE,
      offerId: created.offerId,
    });
    const approve = () =>
      handlers.e2eeMachineOffer({
        operation: 'approve',
        machineId: claim.machineId,
        confirmationSummary: claim.confirmationSummary,
        workspaceId: WORKSPACE,
        offerId: created.offerId,
      });
    approve.pairing = pairing;
    return approve;
  },

  async member({ server, desktop, session, extra }) {
    let request;
    extra['e2eeMembers:createInvitation'] = () => null;
    extra['e2eeMembers:preview'] = (args) => ({
      workspaceId: WORKSPACE,
      genesisHash: server.genesisHash,
      token: args.token,
    });
    extra['e2eeMembers:submit'] = (args) => {
      request = {
        ...args,
        workspaceId: WORKSPACE,
        offer: { token: args.token },
      };
      return { id: 'request-1', requestId: 'request-1', status: 'pending' };
    };
    extra['e2eeMembers:read'] = () => request;
    const service = (device, e2ee, account) =>
      createE2eeMemberService({
        bridge: device.bridge,
        e2ee,
        getAccountId: () => account,
      });
    const admin = service(desktop, session, ACCOUNT);
    const invite = await admin.e2eeInviteCreate({
      workspaceId: WORKSPACE,
      role: 'member',
    });
    const guest = server.identity();
    await service(
      guest,
      server.session(guest),
      'k97b0btest00001',
    ).e2eeInviteJoin({ inviteToken: invite.inviteUrl, deviceLabel: 'iPhone' });
    return () =>
      admin.e2eeInviteDecide({
        workspaceId: WORKSPACE,
        requestId: 'request-1',
        approve: true,
      });
  },
};

async function prepare(t, kind) {
  const { server, desktop } = await makeWorkspace();
  const session = server.session(desktop);
  t.after(() => session.dispose());
  assert.equal((await server.activate(session)).state, 'unlocked');
  const extra = {};
  const race = { left: 0, statuses: [] };
  server.before = async (params) => {
    if (extra[params.path])
      return { ok: true, value: extra[params.path](params.args) };
    // Another device's record arrives just before this one.
    if (params.path === APPEND && params.args.evidenceHex && race.left > 0) {
      race.left -= 1;
      await server.admit(desktop, server.identity());
    }
  };
  server.after = (params, reply) => {
    if (params.path === APPEND) race.statuses.push(reply.value?.status);
    return reply;
  };
  const approve = await approvals[kind]({ server, desktop, session, extra });
  const size = () => server.view.inspectState().devices.size;
  return { server, desktop, session, approve, race, size };
}

async function assertStillOpen(server, session) {
  const { records } = await session.refreshWorkspaceLedger(WORKSPACE);
  assert.equal(records.length, server.recordsHex.length);
  assert.equal(session.getStatus(WORKSPACE).state, 'unlocked');
}

// A machine's pairing session ends with the lost race, so it has its own test.
for (const kind of ['device', 'member']) {
  test(`${kind} approval that loses a race is signed again`, async (t) => {
    const { server, session, approve, race, size } = await prepare(t, kind);
    const before = size();
    race.left = 1;
    assert.equal((await approve()).status, 'approved');
    assert.deepEqual(
      race.statuses.filter((status) => status === 'conflict'),
      ['conflict'],
    );
    assert.equal(size(), before + 2, 'the other device and the approved one');
    await assertStillOpen(server, session);
  });

  test(`${kind} approval that keeps losing is not reported as approved`, async (t) => {
    const { server, session, approve, race, size } = await prepare(t, kind);
    const before = size();
    race.left = 3;
    const sent = server.paths().length;
    await assert.rejects(approve(), { code: 'e2ee_append_record_conflict' });
    assert.equal(size(), before + 3, 'only the other devices');
    assert.equal(
      server
        .paths()
        .slice(sent)
        .some((path) => /:(put|publish)$/.test(path)),
      false,
      'no key is sent',
    );
    await assertStillOpen(server, session);
    // Trying again works.
    assert.equal((await approve()).status, 'approved');
    assert.equal(size(), before + 4);
  });
}

test('a machine approval that loses a race asks for a new command', async (t) => {
  const { server, session, approve, race, size } = await prepare(t, 'machine');
  const before = size();
  race.left = 1;
  const result = await approve();
  assert.equal(result.status, 'conflict');
  assert.equal(result.autoApproved, false);
  assert.equal(size(), before + 1, 'only the other device');
  assert.equal(server.paths().includes('e2eeMailbox:put'), false);
  await assertStillOpen(server, session);
});

for (const kind of Object.keys(approvals)) {
  for (const lost of kind === 'device' ? ['append'] : ['append', 'delivery']) {
    test(`${kind} approval whose ${lost} reply is lost still delivers the key`, async (t) => {
      const { server, session, approve, size } = await prepare(t, kind);
      const before = size();
      const existing = new Set(server.view.inspectState().devices.keys());
      let left = 1;
      const { after } = server;
      server.after = (params, reply) => {
        const hit =
          lost === 'append' &&
          params.path === APPEND &&
          params.args.evidenceHex;
        if (hit && left > 0) {
          left -= 1;
          return { ok: false, status: 0, errorCode: 'network_error' };
        }
        return after(params, reply);
      };
      const send = server.before;
      server.before = async (params) => {
        if (
          lost === 'delivery' &&
          left > 0 &&
          params.path === 'e2eeMailbox:put'
        ) {
          left -= 1;
          return { ok: false, status: 0, errorCode: 'network_error' };
        }
        return send(params);
      };
      const result = await approve().catch(() => approve());
      assert.equal(result.status, 'approved');
      assert.equal(left, 0);
      assert.equal(size(), before + 1, 'admitted once');
      const [added] = [...server.view.inspectState().devices.keys()].filter(
        (id) => !existing.has(id),
      );
      assert.equal((await server.status(added)).status, 'EnvelopeStored');
      await assertStillOpen(server, session);
    });
  }
}

test('a removed member never receives a key through a repeated approval', async (t) => {
  const { server, desktop, approve } = await prepare(t, 'member');
  // Admitted, but the key was not delivered, so the approval can still be repeated.
  const { before } = server;
  server.before = (params) =>
    params.path === 'e2eeMailbox:put'
      ? { ok: false, status: 0, errorCode: 'network_error' }
      : before(params);
  await assert.rejects(approve());
  server.before = before;
  const { members, devices } = server.view.inspectState();
  const own = bytesToHex(devices.get(desktop.id).membershipId.toBytes());
  const membership = [...members.keys()].find((id) => id !== own);
  await server.removeMember(desktop, membership);
  const sent = server.paths().length;
  await assert.rejects(approve(), /replay/);
  assert.equal(server.paths().slice(sent).includes('e2eeMailbox:put'), false);
});

for (const status of ['admitted', 'ready']) {
  test(`a machine already ${status} elsewhere is approved without material`, async (t) => {
    const { server, approve, size } = await prepare(t, 'machine');
    const before = size();
    Object.assign(approve.pairing, {
      status,
      material: null,
      machineId: 'machine-1',
      machineName: 'Mac',
    });
    const sent = server.paths().length;
    const result = await approve();
    assert.equal(result.status, 'approved');
    assert.equal(result.autoApproved, false);
    assert.equal(result.machineId, 'machine-1');
    assert.equal(result.machineName, 'Mac');
    const paths = server.paths().slice(sent);
    assert.equal(paths.includes(APPEND), false);
    assert.equal(paths.includes('e2eeMailbox:put'), false);
    assert.equal(size(), before);
    // The offer is done, so its secret is gone.
    assert.equal((await approve()).status, 'claim_secret_lost');
  });
}
