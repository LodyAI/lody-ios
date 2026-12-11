import assert from 'node:assert/strict';
import test from 'node:test';
import { Effect } from 'effect';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import {
  bytesToHex,
  readFreshEpochKey,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  ACCOUNT,
  WORKSPACE,
  makeKeyServer,
  makeWorkspace,
} from './e2ee-server-fixture.mjs';

const offline = {
  ok: false,
  errorCode: 'e2ee_network_connection_lost',
};
const fail = (path) => (params) => (params.path === path ? offline : undefined);

async function assertHoldsCurrentKey(server, session, number) {
  const material = session.requireUnlocked(WORKSPACE);
  assert.equal(material.epoch, number);
  const key = await Effect.runPromise(
    readFreshEpochKey(server.upstream, material, number),
  );
  const commitment = server.upstream.e2eeProtocol.commitEpochKey(
    server.view.genesis,
    number,
    key,
  ).success;
  assert.equal(
    bytesToHex(commitment.toBytes()),
    bytesToHex(server.view.inspectState().epoch.keyCommitment.toBytes()),
  );
}

test('a phone opens the key a web or desktop rotation staged for it', async () => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  await server.rotateLikeDesktop(desktop, old, key0);
  const session = server.session(phone);
  const state = await server.activate(session);
  assert.equal(state.state, 'unlocked', state.reason);
  await assertHoldsCurrentKey(server, session, 1);
});

test('an unlocked phone follows two desktop rotations and still reads old epochs', async () => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'unlocked');
  const key1 = await server.rotateLikeDesktop(desktop, old, key0);
  await session.refreshWorkspaceLedger(WORKSPACE);
  await assertHoldsCurrentKey(server, session, 1);
  const second = server.identity();
  await server.admit(desktop, second);
  await server.rotateLikeDesktop(desktop, second, key1);
  await session.refreshWorkspaceLedger(WORKSPACE);
  await assertHoldsCurrentKey(server, session, 2);
  const material = session.requireUnlocked(WORKSPACE);
  await Effect.runPromise(readFreshEpochKey(server.upstream, material, 1));
  const relaunched = server.session(phone);
  assert.equal((await server.activate(relaunched)).state, 'unlocked');
  await assertHoldsCurrentKey(server, relaunched, 2);
});

/**
 * `reauthorized` repeats a reported incident: the phone worked, was revoked without
 * a rotation, was paired again and worked, and then the desktop rotated. The control
 * phone was never revoked; another device was.
 */
async function rotateAround({ reauthorized, open }) {
  const server = await makeKeyServer();
  const desktop = server.identity();
  const key0 = await server.found(desktop);
  const steps = [];
  const record = async (step, phone) => {
    const stored = await server.storedIdentity(phone);
    const state = server.view.inspectState();
    steps.push({
      step,
      storedDevice: stored.deviceId.slice(0, 8),
      storedKeysFor: [
        ...Object.keys(stored.epochKeysBase64),
        ...Object.keys(stored.epochEnvelopes ?? {}),
      ].join(),
      active: [...state.devices.keys()].map((id) => id.slice(0, 8)).join(),
      rotationRequired: state.epoch.rotationRequired,
      epoch: state.epoch.number,
      mailbox: (await server.status(stored.deviceId)).status,
      staged: server.stagedFor().includes(stored.deviceId),
    });
  };
  const phone = server.identity();
  let { session, status } = await server.pair(desktop, phone);
  assert.equal(status, 'completed');
  await record('paired', phone);
  const first = phone.id;
  if (reauthorized) {
    await server.revokeOnly(desktop, first, key0);
    const revoked = await server.activate(server.session(phone));
    assert.equal(revoked.state, 'revoked', revoked.reason);
    await record('revoked, not rotated', phone);
    ({ session, status } = await server.pair(desktop, phone));
    assert.equal(status, 'completed');
    assert.notEqual(phone.id, first);
    await record('authorized again', phone);
  } else {
    const other = server.identity();
    await server.admit(desktop, other);
    await server.revokeOnly(desktop, other.id, key0);
    await record('another device revoked', phone);
  }
  await assertHoldsCurrentKey(server, session, 0);
  await server.rotateLikeDesktop(desktop, undefined, key0);
  await record('desktop rotated', phone);
  assert.equal(steps.at(-1).staged, true, 'the desktop staged a key for it');
  assert.equal(server.stagedFor().includes(first), !reauthorized);
  if (process.env.LODY_E2EE_TRACE) console.table(steps);
  if (open) await session.refreshWorkspaceLedger(WORKSPACE);
  else {
    session = server.session(phone);
    const state = await server.activate(session);
    assert.equal(state.state, 'unlocked', state.reason);
  }
  await assertHoldsCurrentKey(server, session, 1);
}

for (const reauthorized of [false, true])
  for (const open of [false, true])
    test(`desktop rotation reaches a phone ${
      reauthorized ? 'revoked and authorized again' : 'that was never revoked'
    }, ${open ? 'already open' : 'started afterwards'}`, () =>
      rotateAround({ reauthorized, open }));

test('a failed mailbox read does not hide the staged key', async () => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  await server.rotateLikeDesktop(desktop, old, key0);
  server.before = fail('e2eeMailbox:fetch');
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'unlocked');
  await assertHoldsCurrentKey(server, session, 1);
});

async function withoutStagedGroup() {
  const world = await makeWorkspace();
  world.key1 = await world.server.rotateLikeDesktop(
    world.desktop,
    world.old,
    world.key0,
  );
  world.server.dropGroups();
  return world;
}

for (const path of [
  'e2eeMailbox:fetch',
  'e2eeEpochStaging:readGroup',
  'e2eeWorkspaces:history',
]) {
  test(`a failed ${path} is a connection error, not a missing key`, async () => {
    const { server, phone } = await withoutStagedGroup();
    server.before = fail(path);
    const session = server.session(phone);
    const state = await server.activate(session);
    assert.equal(state.state, 'error');
    assert.equal(state.reason, offline.errorCode);
    assert.equal(session.isRetryable(WORKSPACE), true);
  });
}

test('a mailbox envelope that arrives later unlocks the waiting phone', async () => {
  const { server, desktop, phone, key1 } = await withoutStagedGroup();
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'awaiting_keys');
  await server.deliver(desktop, phone, key1);
  assert.equal((await session.refreshWorkspace(WORKSPACE)).state, 'unlocked');
  await assertHoldsCurrentKey(server, session, 1);
});

/** Changes the device signature, which the server does not check. */
const breakSignature = (frame) => {
  const broken = frame.slice();
  broken[broken.length - 1] ^= 1;
  return broken;
};

test('an unreadable envelope asks for a replacement exactly once', async () => {
  const { server, desktop, phone, key1 } = await withoutStagedGroup();
  await server.deliver(desktop, phone, key1, breakSignature);
  assert.equal((await server.status(phone.id)).status, 'EnvelopeStored');

  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'awaiting_keys');
  assert.equal((await server.status(phone.id)).status, 'NeedsEnvelope');
  assert.equal((await server.activate(session)).state, 'awaiting_keys');
  assert.equal((await server.status(phone.id)).revision, 1);

  await server.deliver(desktop, phone, key1);
  assert.equal((await server.activate(session)).state, 'unlocked');
});

test('a readable envelope is found beside an unreadable one and on a later page', async () => {
  const { server, desktop, phone, key1 } = await withoutStagedGroup();
  await server.deliver(desktop, phone, key1, breakSignature);
  await server.deliver(desktop, phone, key1);
  // One item per page, whichever order the server keeps them in.
  const cloud = phone.bridge.cloud;
  phone.bridge.cloud = (params) =>
    cloud(
      params.path === 'e2eeMailbox:fetch'
        ? { ...params, args: { ...params.args, limit: 1 } }
        : params,
    );
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'unlocked');
  await assertHoldsCurrentKey(server, session, 1);
});

test(
  'a mislabelled envelope is skipped without rejecting it',
  {
    skip:
      Boolean(process.env.LODY_E2EE_BACKEND) && 'the server never does this',
  },
  async () => {
    const { server, desktop, old, phone, key1 } = await withoutStagedGroup();
    await server.deliver(desktop, phone, key1);
    server.envelopes.at(-1).sender = old.id;
    const state = await server.activate(server.session(phone));
    assert.equal(state.state, 'awaiting_keys');
    assert.equal(server.repairs.size, 0);
    assert.equal(server.envelopes.at(-1).rejected, false);
  },
);

test('a key stays usable after the device that sent it is revoked', async () => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  const second = server.identity();
  await server.admit(desktop, second);
  const key1 = await server.rotateLikeDesktop(second, old, key0);
  const before = server.session(phone);
  assert.equal((await server.activate(before)).state, 'unlocked');
  await server.revokeOnly(desktop, second.id, key1);
  await before.refreshWorkspaceLedger(WORKSPACE);
  await assertHoldsCurrentKey(server, before, 1);
  const relaunched = server.session(phone);
  assert.equal((await server.activate(relaunched)).state, 'unlocked');
  await assertHoldsCurrentKey(server, relaunched, 1);

  // A phone that only starts now still opens the group that device staged.
  await server.save(phone, { 0: key0 });
  const late = server.session(phone);
  assert.equal((await server.activate(late)).state, 'unlocked');
  await assertHoldsCurrentKey(server, late, 1);
});

const until = async (check, what) => {
  for (let i = 0; i < 400; i += 1) {
    if (check()) return;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.fail(`timed out waiting for ${what}`);
};
const stateOf = (session) => session.getStatus(WORKSPACE).state;

test('a waiting phone retries by itself, only in the foreground', async (t) => {
  const { server, desktop, phone, key1 } = await withoutStagedGroup();
  const session = server.session(phone, [5]);
  t.after(() => session.dispose());
  assert.equal((await server.activate(session)).state, 'awaiting_keys');
  const reads = () =>
    server.paths().filter((path) => path === 'e2eeMailbox:fetch').length;
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(reads(), 1, 'no polling in the background');
  session.setForeground(true);
  await until(() => reads() >= 3, 'two automatic attempts');
  server.before = fail('e2eeWorkspaces:history');
  await until(() => stateOf(session) === 'error', 'the connection error');
  server.before = undefined;
  await server.deliver(desktop, phone, key1);
  await until(() => stateOf(session) === 'unlocked', 'the key');
  await assertHoldsCurrentKey(server, session, 1);
});

test('returning to the foreground retries at once', async (t) => {
  const { server, desktop, phone, key1 } = await withoutStagedGroup();
  const session = server.session(phone, [60_000]);
  t.after(() => session.dispose());
  session.setForeground(true);
  await server.activate(session);
  session.setForeground(false);
  await server.deliver(desktop, phone, key1);
  session.setForeground(true);
  await until(() => stateOf(session) === 'unlocked', 'the key');
});

test('an open phone that misses a new key keeps trying', async (t) => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  const session = server.session(phone, [5]);
  t.after(() => session.dispose());
  session.setForeground(true);
  await server.activate(session);
  const key1 = await server.rotateLikeDesktop(desktop, old, key0);
  server.dropGroups();
  await session.refreshWorkspaceLedger(WORKSPACE);
  assert.equal(stateOf(session), 'unlocked');
  assert.equal(session.isRetryable(WORKSPACE), true);
  await server.deliver(desktop, phone, key1);
  await until(() => !session.isRetryable(WORKSPACE), 'the new key');
  await assertHoldsCurrentKey(server, session, 1);
});

test('a revoked phone stays revoked, is never retried and gets no key', async (t) => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  await server.rotateLikeDesktop(desktop, phone, key0);
  assert.equal(server.stagedFor().includes(phone.id), false);
  const session = server.session(phone, [5]);
  t.after(() => session.dispose());
  session.setForeground(true);
  assert.equal((await server.activate(session)).state, 'revoked');
  const calls = server.calls.length;
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(server.calls.length, calls);
  server.before = fail('e2eeWorkspaces:history');
  assert.equal((await server.activate(session)).state, 'revoked');
  assert.equal(session.isRetryable(WORKSPACE), false);
});

test('an open phone locks as soon as the server says its member was removed', async (t) => {
  const { server, phone } = await makeWorkspace();
  const session = server.session(phone, [5]);
  t.after(() => session.dispose());
  session.setForeground(true);
  assert.equal((await server.activate(session)).state, 'unlocked');
  // The content token is the first thing an open workspace asks for again.
  server.before = () => ({ ok: false, errorCode: 'e2ee_member_removed' });
  await assert.rejects(session.fetchContentStreamsToken(WORKSPACE), {
    code: 'e2ee_member_removed',
  });
  assert.equal(stateOf(session), 'revoked');
  assert.throws(() => session.requireUnlocked(WORKSPACE));
  assert.equal(session.isRetryable(WORKSPACE), false);
});

test('an attempt overtaken by a revocation cannot unlock', async () => {
  const { server, phone } = await makeWorkspace();
  const session = server.session(phone);
  let release;
  const held = new Promise((resolve) => (release = resolve));
  server.after = async (params, reply) => {
    if (params.path === 'e2eeWorkspaces:history') await held;
    return reply;
  };
  const attempt = server.activate(session);
  await until(() => server.paths().includes('e2eeWorkspaces:history'), 'it');
  session.haltWorkspace(WORKSPACE, 'revoked', 'e2ee_device_revoked');
  release();
  assert.equal((await attempt).state, 'revoked');
  assert.equal(stateOf(session), 'revoked');
});

test('an attempt for a replaced identity cannot overwrite the new one', async () => {
  const { server, desktop, old, phone, key0 } = await makeWorkspace();
  await server.rotateLikeDesktop(desktop, old, key0);
  const session = server.session(phone);
  const replacement = server.identity();
  server.after = async (params, reply) => {
    if (params.path === 'e2eeEpochStaging:readGroup')
      await server.save({ ...replacement, bridge: phone.bridge });
    return reply;
  };
  assert.notEqual((await server.activate(session)).state, 'unlocked');
  assert.equal((await server.storedIdentity(phone)).deviceId, replacement.id);
});

test('a refusal of the old identity does not stick to the new one', async () => {
  const { server, desktop, phone, key0 } = await makeWorkspace();
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'unlocked');
  // As the content transport reports it, without naming the device.
  session.haltWorkspace(WORKSPACE, 'revoked', 'e2ee_device_revoked');
  server.before = fail('e2eeWorkspaces:history');
  assert.equal((await server.activate(session)).state, 'revoked');
  const replacement = server.identity();
  await server.admit(desktop, replacement);
  await server.save({ ...replacement, bridge: phone.bridge }, { 0: key0 });
  assert.equal((await server.activate(session)).state, 'error');
  assert.equal(session.isRetryable(WORKSPACE), true);
  server.before = undefined;
  assert.equal((await session.refreshWorkspace(WORKSPACE)).state, 'unlocked');
});

/** An unlocked iPhone that rotates, with another phone and a device to revoke. */
async function rotatingPhone() {
  const world = await makeWorkspace();
  const { server, desktop, phone, key0 } = world;
  const other = server.identity();
  await server.admit(desktop, other);
  await server.save(other, { 0: key0 });
  const session = server.session(phone);
  assert.equal((await server.activate(session)).state, 'unlocked');
  const manage = (action, targetId) =>
    createE2eeManagementController({
      session,
      bridge: phone.bridge,
      getAccountId: () => ACCOUNT,
    }).handlers.e2eeManageAction({ workspaceId: WORKSPACE, action, targetId });
  return { ...world, other, session, manage };
}
async function assertReceives(server, device, epoch) {
  const session = server.session(device);
  const state = await server.activate(session);
  assert.equal(state.state, 'unlocked', state.reason);
  await assertHoldsCurrentKey(server, session, epoch);
}

test('a rotation on iOS stages a key for every remaining device before it commits', async () => {
  const { server, old, desktop, other, phone, session, manage } =
    await rotatingPhone();
  // No mailbox copy arrives: the staged group alone has to be enough.
  server.before = fail('e2eeMailbox:put');
  const result = await manage('revoke_device', old.id);
  assert.equal(result.epoch, 1);
  assert.deepEqual(
    server.stagedFor().sort(),
    [desktop.id, other.id, phone.id].sort(),
  );
  const paths = server.paths();
  assert.ok(
    paths.lastIndexOf('e2eeEpochStaging:stageGroup') <
      paths.lastIndexOf('e2eeWorkspaces:appendRecord'),
  );
  await assertHoldsCurrentKey(server, session, 1);
  await assertReceives(server, other, 1);
  await assertReceives(server, phone, 1);
});

test('a rotation whose keys cannot be stored changes nothing', async () => {
  const { server, old, other, session, manage } = await rotatingPhone();
  server.before = fail('e2eeEpochStaging:stageGroup');
  await assert.rejects(manage('revoke_device', old.id), {
    code: offline.errorCode,
  });
  assert.equal(server.view.inspectState().epoch.number, 0);
  assert.ok(server.view.inspectState().devices.has(old.id));
  await assertHoldsCurrentKey(server, session, 0);
  server.before = undefined;
  assert.equal((await manage('revoke_device', old.id)).epoch, 1);
  await assertReceives(server, other, 1);
});

const loseRotationReply = (server) => {
  server.after = (params, reply) =>
    params.path === 'e2eeWorkspaces:appendRecord' &&
    server.view.inspectState().epoch.number === 1
      ? offline
      : reply;
};

test('a rotation that committed but lost its reply still succeeds', async () => {
  const { server, old, other, session, manage } = await rotatingPhone();
  loseRotationReply(server);
  assert.equal((await manage('revoke_device', old.id)).epoch, 1);
  await assertHoldsCurrentKey(server, session, 1);
  await assertReceives(server, other, 1);
});

test('an app stopped right after the commit recovers its own new key', async () => {
  const { server, old, other, phone, manage } = await rotatingPhone();
  loseRotationReply(server);
  server.before = (params) =>
    params.path === 'e2eeWorkspaces:history' &&
    server.view.inspectState().epoch.number === 1
      ? offline
      : undefined;
  await assert.rejects(manage('revoke_device', old.id));
  assert.equal(server.view.inspectState().epoch.number, 1);
  server.before = undefined;
  server.after = undefined;
  await assertReceives(server, phone, 1);
  await assertReceives(server, other, 1);
});

test('rotating on iOS without need commits nothing', async () => {
  const { server, manage } = await rotatingPhone();
  const records = server.recordsHex.length;
  assert.equal((await manage('rotate_epoch')).status, 'rotation_not_required');
  assert.equal(server.recordsHex.length, records);
});

test('iOS rotates after a phone was revoked and authorized again', async () => {
  const { server, desktop, phone, other, manage, session, key0 } =
    await rotatingPhone();
  const paired = server.identity();
  await server.pair(desktop, paired);
  const first = paired.id;
  await server.revokeOnly(desktop, first, key0);
  await server.pair(desktop, paired);
  assert.notEqual(paired.id, first);
  assert.equal((await manage('rotate_epoch')).status, 'epoch_rotated');
  assert.equal(server.stagedFor().includes(paired.id), true);
  assert.equal(server.stagedFor().includes(first), false);
  await assertHoldsCurrentKey(server, session, 1);
  for (const device of [paired, other, phone])
    await assertReceives(server, device, 1);
});

test('mailbox copies of a new key stay within the native call limit', async () => {
  const { server, desktop, old, phone, manage } = await rotatingPhone();
  for (let i = 0; i < 24; i += 1)
    await server.admit(desktop, server.identity());
  // `DataRuntime.e2eeCloud` refuses a call while 16 others are running.
  const cloud = phone.bridge.cloud;
  let running = 0;
  let most = 0;
  phone.bridge.cloud = async (params) => {
    if (running >= 16) return { ok: false, errorCode: 'e2ee_cloud_busy' };
    running += 1;
    most = Math.max(most, running);
    try {
      await new Promise((resolve) => setTimeout(resolve, 1));
      return await cloud(params);
    } finally {
      running -= 1;
    }
  };
  await manage('revoke_device', old.id);
  const peers = [...server.view.inspectState().devices.keys()].filter(
    (id) => id !== phone.id,
  );
  assert.equal(peers.length, 26);
  for (const id of peers)
    assert.equal((await server.status(id)).status, 'EnvelopeStored');
  assert.ok(most <= 8, `${most} calls at once`);
});

test('a ledger reply older than a rotation on this phone cannot undo it', async () => {
  const { server, old, session, manage } = await rotatingPhone();
  let release;
  let late;
  let answered = false;
  server.before = async (params) => {
    if (params.path === 'e2eeWorkspaces:appendRecord' && !late) {
      late = session.refreshWorkspaceLedger(WORKSPACE);
      await until(() => answered, 'the reply from before the rotation');
    }
    return undefined;
  };
  server.after = async (params, reply) => {
    if (params.path === 'e2eeWorkspaces:history' && late && !answered) {
      answered = true;
      await new Promise((resolve) => (release = resolve));
    }
    return reply;
  };
  await manage('revoke_device', old.id);
  const rotated = session.requireUnlocked(WORKSPACE).ledgerPosition;
  release();
  const { material, records } = await late;
  assert.equal(material.epoch, 1);
  assert.equal(material.ledgerPosition, rotated);
  assert.equal(records.length, server.recordsHex.length);
  assert.equal(
    material.verifiedLedger.inspectState().devices.has(old.id),
    false,
  );
  await assertHoldsCurrentKey(server, session, 1);
});

for (const [kind, code] of [
  ['shorter', 'e2ee_ledger_rollback'],
  ['different', 'e2ee_ledger_fork'],
])
  test(
    `a ${kind} ledger from the server locks an open phone`,
    {
      skip: Boolean(process.env.LODY_E2EE_BACKEND) && 'the server refuses this',
    },
    async () => {
      const { server, desktop, phone } = await makeWorkspace();
      const records = [...server.recordsHex];
      const view = server.view;
      await server.admit(desktop, server.identity());
      const session = server.session(phone);
      assert.equal((await server.activate(session)).state, 'unlocked');
      server.recordsHex.splice(0, Infinity, ...records);
      server.view = view;
      if (kind === 'different') await server.admit(desktop, server.identity());
      await assert.rejects(session.refreshWorkspaceLedger(WORKSPACE), { code });
      assert.equal(stateOf(session), 'error');
      assert.throws(() => session.requireUnlocked(WORKSPACE));
    },
  );
