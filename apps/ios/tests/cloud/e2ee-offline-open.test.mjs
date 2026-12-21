import assert from 'node:assert/strict';
import test from 'node:test';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import {
  base64ToBytes,
  bytesToBase64,
  hexToBytes,
  openWithKek,
  sealWithKek,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  openDocumentFrame,
  sealDocumentFrame,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import { ACCOUNT, makeWorkspace, WORKSPACE } from './e2ee-server-fixture.mjs';

const offline = { ok: false, errorCode: 'e2ee_network_offline' };
const disconnect = (server) => (server.before = () => offline);
const reconnect = (server) => (server.before = undefined);
const stateOf = (session) => session.getStatus(WORKSPACE).state;
const until = async (check, what) => {
  for (let i = 0; i < 600; i += 1) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.fail(`timed out waiting for ${what}`);
};

/** A new process opening the workspace, as the host's `start` does. */
async function launch(
  server,
  device,
  { account = ACCOUNT, retry = [5], t } = {},
) {
  const session = server.session(device, retry);
  t?.after(() => session.dispose());
  session.setForeground(true);
  const opened = await session.activateWorkspace(
    WORKSPACE,
    account,
    server.genesisHash,
    { localFirst: true },
  );
  return { session, opened };
}
const DATABASE_KEY = `${ACCOUNT}:${WORKSPACE}:e2ee-ledger.v1`;
const stored = (device) => device.database.get(DATABASE_KEY);
const mark = (device) =>
  device.custody.get(`${WORKSPACE}:ledger.mark.v1`) ?? '';

/** A phone that has been opened once with a connection, then closed. */
async function openedBefore(t) {
  const world = await makeWorkspace();
  const { session, opened } = await launch(world.server, world.phone, { t });
  assert.equal(opened.state, 'unlocked', opened.reason);
  await until(() => stored(world.phone) && mark(world.phone), 'the copy');
  session.dispose();
  return world;
}
const readMark = async (device) => {
  const raw = mark(device);
  if (!raw) return undefined;
  const plain = await openWithKek(
    device.bridge,
    ACCOUNT,
    ['lody-ios-ledger-mark-v1', ACCOUNT, WORKSPACE],
    base64ToBytes(raw),
  );
  return JSON.parse(new TextDecoder().decode(plain));
};
/** Waits until the copy on the phone has changed from `before`. */
const saved = (device, before) =>
  until(() => mark(device) !== before, 'the newer copy');
/** Waits until the decoded mark length grows beyond `beforeLength`. */
const savedLength = (device, beforeLength) =>
  until(
    async () => ((await readMark(device))?.length ?? 0) > beforeLength,
    'the longer ledger copy',
  );

async function assertReadsAndWrites(session) {
  const plaintext = new TextEncoder().encode('written without a connection');
  const frame = await sealDocumentFrame(session, WORKSPACE, {
    resource: `${WORKSPACE}:s:one`,
    purpose: 'doc-update',
    plaintext,
  });
  const opened = await openDocumentFrame(session, WORKSPACE, {
    resource: `${WORKSPACE}:s:one`,
    purpose: 'doc-update',
    frame,
  });
  assert.deepEqual(opened.plaintext, plaintext);
}

test('a workspace opened before opens offline after a relaunch and resumes by itself', async (t) => {
  const { server, phone } = await openedBefore(t);
  disconnect(server);
  const { session, opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'unlocked', opened.reason);
  await assertReadsAndWrites(session);
  await assert.rejects(session.fetchContentStreamsToken(WORKSPACE));
  assert.equal(stateOf(session), 'unlocked');
  assert.equal(session.isRetryable(WORKSPACE), true);
  reconnect(server);
  await until(() => !session.isRetryable(WORKSPACE), 'the server ledger');
  assert.equal(
    (await session.fetchContentStreamsToken(WORKSPACE)).token,
    'content-token',
  );
});

test('opening does not wait for the network', async (t) => {
  const { server, phone } = await openedBefore(t);
  server.before = () => new Promise(() => {});
  const { opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'unlocked');
});

test('a first opening without a connection stays locked', async (t) => {
  const { server, phone } = await makeWorkspace();
  disconnect(server);
  const { opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'error');
  assert.equal(opened.reason, offline.errorCode);
});

test('a relaunch reads only the records added since', async (t) => {
  const { server, desktop, phone } = await openedBefore(t);
  const known = server.recordsHex.length;
  for (let i = 0; i < 20; i += 1)
    await server.admit(desktop, server.identity());
  server.historyPageSize = 8;
  server.calls.length = 0;
  const pages = [];
  server.after = (params, reply) => {
    if (params.path === 'e2eeWorkspaces:history') pages.push(reply.value);
    return reply;
  };
  const before = mark(phone);
  const { session } = await launch(server, phone, { t });
  await until(() => !session.isRetryable(WORKSPACE), 'the new records');
  assert.equal(pages[0].startIndex, known);
  assert.equal(
    pages.reduce((sum, page) => sum + page.recordsHex.length, 0),
    server.recordsHex.length - known,
  );
  const { records } = await session.refreshWorkspaceLedger(WORKSPACE);
  assert.deepEqual(records, server.recordsHex.map(hexToBytes));
  assert.deepEqual(pages.at(-1).recordsHex, []);

  // The longer ledger is what the next launch opens from, verified in several steps.
  await saved(phone, before);
  session.dispose();
  disconnect(server);
  const next = await launch(server, phone, { t });
  assert.equal(next.opened.state, 'unlocked');
  assert.equal(
    next.session.requireUnlocked(WORKSPACE).verifiedLedger.length,
    server.recordsHex.length,
  );
});

test('no content token is handed out before the server ledger is read', async (t) => {
  const { server, desktop, old, phone, key0 } = await openedBefore(t);
  await server.rotateLikeDesktop(desktop, old, key0);
  let release;
  const held = new Promise((resolve) => (release = resolve));
  server.after = async (params, reply) => {
    if (params.path === 'e2eeWorkspaces:history') await held;
    return reply;
  };
  const { session, opened } = await launch(server, phone, { t });
  assert.equal(opened.epoch, 0);
  let token;
  const pending = session
    .fetchContentStreamsToken(WORKSPACE)
    .then((value) => (token = value));
  await until(
    () => server.paths().includes('e2eeContent:contentStreamsToken'),
    'the token request',
  );
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.equal(token, undefined);
  release();
  await pending;
  // By then new content is sealed under the rotated key.
  assert.equal(session.requireUnlocked(WORKSPACE).epoch, 1);
});

test('another account cannot open the copy', async (t) => {
  const { server, desktop, phone } = await openedBefore(t);
  const other = server.identity();
  const account = 'k97other0000001';
  await server.admit(desktop, other);
  disconnect(server);
  // Even with the rows moved into the other account's scope.
  for (const [key, value] of phone.custody) other.custody.set(key, value);
  other.database.set(`${account}:${WORKSPACE}:e2ee-ledger.v1`, stored(phone));
  const { session, opened } = await launch(server, other, { account, t });
  assert.equal(opened.state, 'locked');
  assert.throws(() => session.requireUnlocked(WORKSPACE));

  // The same holds on one phone, where both accounts share the process.
  const shared = await launch(server, phone, { t });
  assert.equal(shared.opened.state, 'unlocked');
  const switched = await shared.session.activateWorkspace(
    WORKSPACE,
    account,
    server.genesisHash,
    { localFirst: true },
  );
  assert.notEqual(switched.state, 'unlocked');
  assert.throws(() => shared.session.requireUnlocked(WORKSPACE));
});

test('the copy is encrypted and useless once sign-out removed the Keychain', async (t) => {
  const { server, phone } = await openedBefore(t);
  const bytes = Buffer.from(base64ToBytes(stored(phone)));
  for (const record of server.recordsHex)
    assert.equal(bytes.includes(Buffer.from(record, 'hex')), false);
  disconnect(server);
  // Simulate lost device custody. The cached rows alone must not be enough.
  phone.custody.clear();
  const { opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'locked');
  assert.equal(opened.reason, 'missing_device_keys');
});

test('a removal seen in the ledger keeps the phone locked offline', async (t) => {
  const { server, desktop, phone, key0 } = await openedBefore(t);
  await server.rotateLikeDesktop(desktop, phone, key0);
  const before = mark(phone);
  const first = await launch(server, phone, { t });
  await until(() => stateOf(first.session) === 'revoked', 'the removal');
  await saved(phone, before);
  first.session.dispose();
  disconnect(server);
  for (let i = 0; i < 2; i += 1) {
    const { session, opened } = await launch(server, phone, { t });
    assert.equal(opened.state, 'revoked');
    assert.equal(session.isRetryable(WORKSPACE), false);
  }
});

for (const code of ['e2ee_device_revoked', 'e2ee_member_removed'])
  test(`${code} from the server alone keeps the phone locked offline`, async (t) => {
    const { server, phone } = await openedBefore(t);
    const first = await launch(server, phone, { t });
    await until(() => !first.session.isRetryable(WORKSPACE), 'the ledger');
    const before = mark(phone);
    // Only the content token is refused; the ledger copy still shows the device active.
    server.before = (params) =>
      params.path === 'e2eeContent:contentStreamsToken'
        ? { ok: false, errorCode: code }
        : undefined;
    await assert.rejects(first.session.fetchContentStreamsToken(WORKSPACE), {
      code,
    });
    assert.equal(stateOf(first.session), 'revoked');
    await saved(phone, before);
    disconnect(server);
    const { opened } = await launch(server, phone, { t });
    assert.equal(opened.state, 'revoked');
    assert.equal(opened.reason, code);

    // A refusal the server's ledger no longer supports ends with a connection.
    reconnect(server);
    const back = await launch(server, phone, { t });
    assert.equal(back.opened.state, 'unlocked');
  });

test('a refusal that cannot be stored removes the copy instead', async (t) => {
  const { server, phone } = await openedBefore(t);
  const { session } = await launch(server, phone, { t });
  await until(() => !session.isRetryable(WORKSPACE), 'the ledger');
  const custody = phone.bridge.custody;
  phone.bridge.custody = async (params) =>
    params.operation === 'writeSlot' ? { ok: false } : custody(params);
  session.haltWorkspace(WORKSPACE, 'revoked', 'e2ee_device_revoked');
  await until(() => !stored(phone), 'the copy to be removed');
  disconnect(server);
  const { opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'error');
});

test('a removal that happened offline takes effect on reconnect and stays', async (t) => {
  const { server, desktop, phone, key0 } = await openedBefore(t);
  disconnect(server);
  const { session, opened } = await launch(server, phone, { t });
  assert.equal(opened.state, 'unlocked');
  await server.rotateLikeDesktop(desktop, phone, key0);
  const before = mark(phone);
  assert.equal(stateOf(session), 'unlocked');
  reconnect(server);
  await until(() => stateOf(session) === 'revoked', 'the removal');
  assert.throws(() => session.requireUnlocked(WORKSPACE));
  await saved(phone, before);
  disconnect(server);
  assert.equal((await launch(server, phone, { t })).opened.state, 'revoked');
});

const snapshot = (server) => ({
  recordsHex: [...server.recordsHex],
  view: server.view,
});
const restore = (server, { recordsHex, view }) => {
  server.recordsHex = [...recordsHex];
  server.view = view;
};

test('an older copy put back on the phone does not unlock it', async (t) => {
  const { server, desktop, phone } = await openedBefore(t);
  const older = stored(phone);
  await server.admit(desktop, server.identity());
  const before = mark(phone);
  const { session } = await launch(server, phone, { t });
  await saved(phone, before);
  session.dispose();
  phone.database.set(DATABASE_KEY, older);
  disconnect(server);
  assert.equal((await launch(server, phone, { t })).opened.state, 'error');
  // With a connection the full ledger is read and the copy repaired.
  reconnect(server);
  assert.equal((await launch(server, phone, { t })).opened.state, 'unlocked');
  await until(() => stored(phone) !== older, 'the repaired copy');
  disconnect(server);
  assert.equal((await launch(server, phone, { t })).opened.state, 'unlocked');
});

for (const [name, reason] of [
  ['shorter', 'e2ee_ledger_rollback'],
  ['forked', 'e2ee_ledger_fork'],
])
  test(
    `a ${name} ledger from the server is an error and replaces nothing`,
    {
      skip: Boolean(process.env.LODY_E2EE_BACKEND) && 'the server refuses this',
    },
    async (t) => {
      const { server, desktop, phone } = await makeWorkspace();
      const past = snapshot(server);
      await server.admit(desktop, server.identity());
      const first = await launch(server, phone, { t });
      assert.equal(first.opened.state, 'unlocked');
      await until(() => stored(phone) && mark(phone), 'the copy');
      const real = snapshot(server);
      const copy = { records: stored(phone), mark: mark(phone) };

      restore(server, past);
      if (name === 'forked') {
        await server.admit(desktop, server.identity());
        await server.admit(desktop, server.identity());
      }
      await assert.rejects(first.session.refreshWorkspaceLedger(WORKSPACE), {
        code: reason,
      });
      assert.equal(stateOf(first.session), 'error', 'an open workspace locks');
      const { session } = await launch(server, phone, { t });
      await until(() => stateOf(session) === 'error', 'the error');
      assert.equal(session.getStatus(WORKSPACE).reason, reason);
      assert.equal(session.isRetryable(WORKSPACE), false);
      assert.deepEqual({ records: stored(phone), mark: mark(phone) }, copy);

      // The same without the records: the newest verified tip alone is enough.
      phone.database.clear();
      const bare = await launch(server, phone, { t });
      assert.equal(bare.opened.state, 'error');
      assert.equal(bare.opened.reason, reason);
      restore(server, real);
      assert.equal(
        (await launch(server, phone, { t })).opened.state,
        'unlocked',
      );
    },
  );

for (const damage of ['missing', 'unreadable', 'forged'])
  test(`${damage} records fall back to the full ledger`, async (t) => {
    const { server, phone } = await openedBefore(t);
    const good = stored(phone);
    if (damage === 'missing') phone.database.clear();
    if (damage === 'unreadable')
      phone.database.set(DATABASE_KEY, `AAAA${good.slice(4)}`);
    if (damage === 'forged') {
      // Sealed with the right key, so only verifying the records can refuse it.
      const aad = ['lody-ios-ledger-v1', ACCOUNT, WORKSPACE];
      const records = await openWithKek(
        phone.bridge,
        ACCOUNT,
        aad,
        base64ToBytes(good),
      );
      records[records.length - 1] ^= 1;
      phone.database.set(
        DATABASE_KEY,
        bytesToBase64(await sealWithKek(phone.bridge, ACCOUNT, aad, records)),
      );
    }
    const damaged = stored(phone);
    disconnect(server);
    assert.equal((await launch(server, phone, { t })).opened.state, 'error');
    reconnect(server);
    server.calls.length = 0;
    assert.equal((await launch(server, phone, { t })).opened.state, 'unlocked');
    assert.equal(
      server.calls.find((call) => call.path === 'e2eeWorkspaces:history').args
        .fromIndex,
      0,
    );
    await until(() => stored(phone) !== damaged, 'the repaired copy');
    disconnect(server);
    assert.equal((await launch(server, phone, { t })).opened.state, 'unlocked');
  });

test('a phone waiting for a key is not unlocked by its copy', async (t) => {
  const { server, desktop, old, phone, key0 } = await openedBefore(t);
  await server.rotateLikeDesktop(desktop, old, key0);
  server.dropGroups();
  const before = mark(phone);
  const { session } = await launch(server, phone, { t });
  await saved(phone, before);
  session.dispose();
  disconnect(server);
  assert.equal((await launch(server, phone, { t })).opened.state, 'error');
  reconnect(server);
  assert.equal(
    (await launch(server, phone, { t })).opened.state,
    'awaiting_keys',
  );
});

test('a reply older than one verified meanwhile is read again, not an error', async (t) => {
  const { server, desktop, phone } = await openedBefore(t);
  const { session } = await launch(server, phone, { retry: [60_000], t });
  await until(() => !session.isRetryable(WORKSPACE), 'the ledger');
  let release;
  server.after = async (params, reply) => {
    if (params.path === 'e2eeWorkspaces:history' && !release)
      await new Promise((resolve) => (release = resolve));
    return reply;
  };
  const late = session.refreshWorkspaceLedger(WORKSPACE);
  await until(() => release, 'the first reply');
  await server.admit(desktop, server.identity());
  const open = (localFirst) =>
    session.activateWorkspace(WORKSPACE, ACCOUNT, server.genesisHash, {
      localFirst,
    });
  assert.equal((await open(false)).state, 'unlocked');
  release();
  // The newer activation replaced this one's keys, so only its side effects matter.
  await late.catch((error) =>
    assert.equal(error.code, 'e2ee_workspace_locked'),
  );
  assert.equal(stateOf(session), 'unlocked');
  disconnect(server);
  assert.equal((await open(true)).state, 'unlocked', 'the copy is still used');
});

test('a device this phone revoked stays revoked after an offline restart', async (t) => {
  const { server, old, phone } = await openedBefore(t);
  const { session } = await launch(server, phone, { t });
  await until(() => !session.isRetryable(WORKSPACE), 'the ledger');
  const beforeLength = (await readMark(phone))?.length ?? 0;
  await createE2eeManagementController({
    session,
    bridge: phone.bridge,
    getAccountId: () => ACCOUNT,
  }).handlers.e2eeManageAction({
    workspaceId: WORKSPACE,
    action: 'revoke_device',
    targetId: old.id,
  });
  await savedLength(phone, beforeLength);
  session.dispose();
  disconnect(server);
  const next = await launch(server, phone, { t });
  assert.equal(next.opened.state, 'unlocked', next.opened.reason);
  const material = next.session.requireUnlocked(WORKSPACE);
  assert.equal(material.epoch, 1);
  assert.equal(
    material.verifiedLedger.inspectState().devices.has(old.id),
    false,
  );
});

test('an update first opened offline unlocks by itself once connected', async (t) => {
  const { server, phone } = await openedBefore(t);
  const outdated = await launch(server, phone, { t });
  await until(() => !outdated.session.isRetryable(WORKSPACE), 'the ledger');
  const before = mark(phone);
  outdated.session.haltWorkspace(WORKSPACE, 'upgrade_required', 'newer_record');
  await saved(phone, before);
  outdated.session.dispose();

  disconnect(server);
  const updated = await launch(server, phone, { t });
  assert.equal(updated.opened.state, 'upgrade_required');
  assert.throws(() => updated.session.requireUnlocked(WORKSPACE));
  reconnect(server);
  await until(() => stateOf(updated.session) === 'unlocked', 'the unlock');
});

test('a queued ledger write survives dispose() and clearMemory(), and unchanged marks skip writes', async (t) => {
  const { server, old, phone } = await openedBefore(t);
  const { session } = await launch(server, phone, { t });
  await until(() => !session.isRetryable(WORKSPACE), 'the ledger');

  // Record writeSlot calls once initial sync settles.
  let markWrites = 0;
  let releaseWrite;
  let writeStarted = false;
  const originalCustody = phone.bridge.custody.bind(phone.bridge);
  phone.bridge.custody = async (params) => {
    if (params.operation === 'writeSlot' && params.slot === 'ledger.mark.v1') {
      markWrites += 1;
      if (!releaseWrite) {
        writeStarted = true;
        await new Promise((resolve) => (releaseWrite = resolve));
      }
    }
    return originalCustody(params);
  };

  // Trigger a revoke without waiting for the write, then dispose while queued.
  const revokePromise = createE2eeManagementController({
    session,
    bridge: phone.bridge,
    getAccountId: () => ACCOUNT,
  }).handlers.e2eeManageAction({
    workspaceId: WORKSPACE,
    action: 'revoke_device',
    targetId: old.id,
  });
  await until(() => writeStarted, 'the queued mark write to start');
  const markWritesDuringRevoke = markWrites;
  session.dispose();
  releaseWrite();
  await revokePromise;

  // Offline restart must still see the revoked device and epoch 1.
  disconnect(server);
  const next = await launch(server, phone, { t });
  assert.equal(next.opened.state, 'unlocked', next.opened.reason);
  const material = next.session.requireUnlocked(WORKSPACE);
  assert.equal(material.epoch, 1);
  assert.equal(
    material.verifiedLedger.inspectState().devices.has(old.id),
    false,
  );
  assert.equal(markWritesDuringRevoke, 1);
});

test('remember() skips writeMark when the decoded mark is unchanged', async (t) => {
  const { server, phone } = await openedBefore(t);
  const { session } = await launch(server, phone, { t });
  await until(() => !session.isRetryable(WORKSPACE), 'the ledger');
  const before = mark(phone);
  let markWrites = 0;
  const originalCustody = phone.bridge.custody.bind(phone.bridge);
  phone.bridge.custody = async (params) => {
    if (params.operation === 'writeSlot' && params.slot === 'ledger.mark.v1') {
      markWrites += 1;
    }
    return originalCustody(params);
  };
  await session.refreshWorkspaceLedger(WORKSPACE);
  await session.ledgers.flush();
  assert.equal(markWrites, 0);
  assert.equal(mark(phone), before);
});
