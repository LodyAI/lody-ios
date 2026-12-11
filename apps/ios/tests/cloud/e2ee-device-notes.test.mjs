import assert from 'node:assert/strict';
import test from 'node:test';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { createDeviceNotes } from '../../../../packages/cloud-runtime/src/runtime/e2ee-device-notes.ts';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import { ACCOUNT, WORKSPACE, makeWorkspace } from './e2ee-server-fixture.mjs';

const PHONE_LABEL = 'iPhone 16 Pro · iOS 26.1';

/** The phone's own workspace repo, with one in-memory notes document and no network. */
function repoSession(flock = new Flock('notes-test'), outcome = { ok: true }) {
  return {
    workspaceId: WORKSPACE,
    destroyed: () => false,
    syncFlockOnce: async () => ({ flock, result: outcome }),
    persistFlock: async () => {},
    flock,
  };
}

const noteOf = (flock, family, deviceId) => flock.get([family, deviceId]);

async function setup(t, { repo = repoSession(), profile } = {}) {
  const world = await makeWorkspace();
  const { server, desktop } = world;
  const session = server.session(desktop);
  t.after(() => session.dispose());
  assert.equal((await server.activate(session)).state, 'unlocked');
  session.setDeviceProfile(
    profile ?? {
      client: 'mobile',
      model: 'iPhone 16 Pro',
      os: 'iOS',
      osVersion: '26.1',
    },
  );
  const notes = createDeviceNotes({
    bridge: desktop.bridge,
    session,
    getAccountId: () => ACCOUNT,
    getRepo: () => repo,
  });
  t.after(() => notes.dispose());
  return { ...world, session, notes, repo };
}

test('a note waits until the verified ledger holds the device, then keeps the first approval time', async (t) => {
  const { server, desktop, session, notes, repo } = await setup(t);
  const newcomer = server.identity();
  const approvedAt = Date.now() - 60_000;
  notes.remember(WORKSPACE, {
    deviceId: newcomer.id,
    label: PHONE_LABEL,
    at: approvedAt,
  });
  // The approval retried: it is not a new approval, so the first time stays.
  notes.remember(WORKSPACE, {
    deviceId: newcomer.id,
    label: 'Another label',
    at: approvedAt + 30_000,
  });
  assert.equal(
    await notes.flush(WORKSPACE),
    false,
    'device is not in the ledger yet',
  );
  assert.equal(noteOf(repo.flock, 'approved', newcomer.id), undefined);

  await server.admit(desktop, newcomer);
  await session.refreshWorkspaceLedger(WORKSPACE);
  assert.equal(await notes.flush(WORKSPACE), true);
  assert.deepEqual(noteOf(repo.flock, 'approved', newcomer.id), {
    v: 1,
    label: PHONE_LABEL,
    at: approvedAt,
  });
});

test("this phone names itself once, and never over an approver's label", async (t) => {
  const { desktop, session, notes, repo } = await setup(t);
  const own = desktop.id;
  assert.equal(await notes.flush(WORKSPACE), true);
  assert.deepEqual(noteOf(repo.flock, 'self', own), {
    v: 1,
    label: PHONE_LABEL,
  });
  assert.equal(
    noteOf(repo.flock, 'approved', own),
    undefined,
    'no time is invented',
  );

  // An approver's label for this device wins, and nothing is written twice.
  repo.flock.put(['approved', own], { v: 1, label: 'Set by approver', at: 5 });
  await notes.flush(WORKSPACE);
  assert.deepEqual(noteOf(repo.flock, 'self', own), {
    v: 1,
    label: PHONE_LABEL,
  });
  assert.equal(session.getStatus(WORKSPACE).state, 'unlocked');
});

test('an unreachable notes document is retried and never blocks anything', async (t) => {
  const { server, desktop, session, notes, repo } = await setup(t, {
    repo: repoSession(new Flock('offline'), {
      ok: false,
      error: new Error('offline'),
    }),
  });
  const newcomer = server.identity();
  await server.admit(desktop, newcomer);
  await session.refreshWorkspaceLedger(WORKSPACE);
  notes.remember(WORKSPACE, {
    deviceId: newcomer.id,
    label: PHONE_LABEL,
    at: Date.now(),
  });
  assert.equal(await notes.flush(WORKSPACE), false);
  assert.equal(noteOf(repo.flock, 'approved', newcomer.id), undefined);
});

test('an encrypted workspace never shows a server-supplied device name', async (t) => {
  const { server, desktop, old, session, notes, repo } = await setup(t);
  // The server stores a label for every device and returns it with profile lookups.
  server.before = async (params) => {
    if (/profile|Profile/.test(params.path))
      return {
        ok: true,
        value: {
          profiles: [],
          devices: [{ deviceId: old.id, name: 'Trusted Admin iPhone' }],
        },
      };
    return undefined;
  };
  const management = createE2eeManagementController({
    session,
    bridge: desktop.bridge,
    getAccountId: () => ACCOUNT,
    notes,
  }).handlers;

  const bare = await management.e2eeManageList({ workspaceId: WORKSPACE });
  for (const device of bare.devices) {
    assert.ok(!/Trusted Admin/.test(device.label), device.label);
    assert.equal(device.labelFromNote, undefined);
  }
  assert.equal(
    bare.devices.find((device) => device.deviceId === old.id).label,
    `Device ${old.id.slice(0, 8)}`,
  );

  // A note names the device, and is marked as a note with the approval time.
  repo.flock.put(['approved', old.id], {
    v: 1,
    label: 'MacBook-Pro · macOS 26.1',
    at: 1_765_000_000_000,
  });
  const named = await management.e2eeManageList({ workspaceId: WORKSPACE });
  const row = named.devices.find((device) => device.deviceId === old.id);
  assert.equal(row.label, 'MacBook-Pro · macOS 26.1');
  assert.equal(row.labelFromNote, true);
  assert.equal(row.approvedAt, 1_765_000_000_000);
  // This phone's own facts are not a note and carry no marker.
  const own = named.devices.find((device) => device.isCurrent);
  assert.equal(own.label, PHONE_LABEL);
  assert.equal(own.labelFromNote, undefined);
});

test("the approval page shows the label inside the signed request, not the relay's", async (t) => {
  const { server, desktop, session } = await setup(t);
  const phone = server.identity();
  const onboarding = (device, deviceSession) =>
    createE2eeOnboardingController({
      session: deviceSession,
      bridge: device.bridge,
      getAccountId: () => ACCOUNT,
    }).handlers;
  const started = await onboarding(phone, server.session(phone)).e2eePairStart({
    mode: 'requester',
    workspaceId: WORKSPACE,
    deviceLabel: PHONE_LABEL,
  });
  // The relay swaps in a name of its own beside the signed request.
  server.after = (params, reply) =>
    params.path === 'e2eeAccountPairing:read' && reply.value
      ? { ...reply, value: { ...reply.value, deviceName: 'Your bank' } }
      : reply;
  const approver = await onboarding(desktop, session).e2eePairStart({
    mode: 'approver',
    workspaceId: WORKSPACE,
    pairingCode: started.pairingCode,
  });
  assert.equal(approver.status, 'request_received');
  assert.equal(approver.deviceLabel, PHONE_LABEL);
});

test('approving a device records what the page showed, once the person approves', async (t) => {
  const { server, desktop, session } = await setup(t);
  const phone = server.identity();
  const remembered = [];
  const onboarding = (device, deviceSession, notes) =>
    createE2eeOnboardingController({
      session: deviceSession,
      bridge: device.bridge,
      getAccountId: () => ACCOUNT,
      ...(notes ? { notes } : {}),
    }).handlers;
  const started = await onboarding(phone, server.session(phone)).e2eePairStart({
    mode: 'requester',
    workspaceId: WORKSPACE,
    deviceLabel: PHONE_LABEL,
  });
  const approver = onboarding(desktop, session, {
    remember: (...args) => remembered.push(args),
    requestLabel: async () => undefined,
  });
  const { pairingSessionId } = await approver.e2eePairStart({
    mode: 'approver',
    workspaceId: WORKSPACE,
    pairingCode: started.pairingCode,
  });
  assert.deepEqual(remembered, [], 'nothing is recorded before Approve');
  const before = Date.now();
  await approver.e2eePairApprove({
    pairingSessionId,
    approve: true,
    workspaceId: WORKSPACE,
  });
  assert.equal(remembered.length, 1);
  const [workspaceId, note] = remembered[0];
  assert.equal(workspaceId, WORKSPACE);
  assert.equal(note.label, PHONE_LABEL);
  assert.match(note.deviceId, /^[0-9a-f]{64}$/);
  assert.ok(note.at >= before && note.at <= Date.now());
  assert.ok(server.view.inspectState().devices.has(note.deviceId));
});

test('pending request lists never carry a name the relay supplied', async (t) => {
  const { server, desktop, session } = await setup(t);
  server.before = async (params) => {
    if (params.path === 'e2eeAccountPairing:pending')
      return {
        ok: true,
        value: [
          {
            requestId: 'r1',
            status: 'pending',
            deviceName: 'Your bank',
            requestedAt: 1,
            expiresAt: 2,
          },
        ],
      };
    return undefined;
  };
  const onboarding = createE2eeOnboardingController({
    session,
    bridge: desktop.bridge,
    getAccountId: () => ACCOUNT,
  }).handlers;
  const { requests } = await onboarding.e2eePairListPending();
  assert.equal(requests.length, 1);
  assert.equal(requests[0].deviceName, '');
});
