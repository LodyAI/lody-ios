import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { Effect, Layer } from 'effect';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  createCloudRecoveryVaultStore,
  createCustodyRecoveryVaultLocalStore,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-recovery-vault.ts';
import {
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  normalizeRecoveryServiceLocator,
  readFreshEpochKey,
  sealEpochEnvelopeForRecipient,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

function sha256Hex(str) {
  return createHash('sha256').update(str, 'utf8').digest('hex');
}

/**
 * In-memory Convex simulator supporting `e2eeWorkspaces:*`, `e2eeMailbox:*`,
 * `e2eeMembers:workspaces`, and the full `e2eeRecoveryVault:*` protocol
 * (immutable entries, CAS index, replacement state, hasAccountVault).
 */
function makeCloudRecoveryEnv(accountId, upstream) {
  const hashRecord = (hexStr) =>
    bytesToHex(
      upstream.e2eeProtocol.hashRecordBytes(hexToBytes(hexStr)).toBytes(),
    );
  const workspaces = new Map();
  const mailboxes = new Map(); // `${wsId}:${credHash}:${epoch}` -> items[]
  const credentialOwners = new Map(); // `${wsId}:${credHash}` -> deviceId
  const vaultEntries = new Map(); // `${vaultId}:${entryId}` -> dto
  const vaultIndexes = new Map(); // vaultId -> { dto, digest, referenced }
  let currentVaultId = null;
  let replacingVaultId = null;
  let wsCounter = 0;

  function digestDto(dto) {
    const decoded = upstream.e2eeHost.decodeRecoveryVaultCiphertext(dto);
    if (decoded._tag !== 'Success') throw new Error('invalid dto');
    return upstream.e2eeProtocol.vaultCiphertextDigest(decoded.success);
  }

  function makeDeviceBridge() {
    const custody = new Map();
    const events = [];
    const bridge = {
      custody,
      events,
      emitState(ev) {
        events.push(ev);
      },
      async custodyCall(params) {
        if (params.operation === 'getOrCreateKek') {
          const k = `kek:${params.accountId}`;
          if (!custody.has(k)) {
            custody.set(
              k,
              bytesToBase64(crypto.getRandomValues(new Uint8Array(32))),
            );
          }
          return { ok: true, keyBase64: custody.get(k) };
        }
        const slotKey = `slot:${params.accountId}:${params.workspaceId ?? 'acct'}:${params.slot}`;
        if (params.operation === 'readSlot') {
          const data = custody.get(slotKey);
          return data ? { ok: true, dataBase64: data } : { ok: false };
        }
        if (params.operation === 'writeSlot') {
          custody.set(slotKey, params.dataBase64);
          return { ok: true };
        }
        if (params.operation === 'deleteSlot') {
          custody.delete(slotKey);
          return { ok: true };
        }
        if (params.operation === 'clearScope') {
          const prefix = `slot:${params.accountId}:${params.workspaceId ? `${params.workspaceId}:` : ''}`;
          for (const k of custody.keys()) {
            if (k.startsWith(prefix)) custody.delete(k);
          }
          return { ok: true };
        }
        return { ok: false };
      },
      async cloud(params) {
        const { path, args } = params;

        // ---- Recovery Vault endpoints ----
        if (path === 'e2eeRecoveryVault:hasAccountVault') {
          return { ok: true, value: { exists: currentVaultId !== null } };
        }
        if (path === 'e2eeRecoveryVault:replacementState') {
          return {
            ok: true,
            value: { current: currentVaultId, replacing: replacingVaultId },
          };
        }
        if (path === 'e2eeRecoveryVault:putImmutable') {
          const key = `${args.vaultId}:${args.entry.entryId}`;
          const existing = vaultEntries.get(key);
          if (existing) {
            if (
              existing.ciphertext !== args.entry.ciphertext ||
              existing.revision !== args.entry.revision
            ) {
              return { ok: false, errorCode: 'e2ee_recovery_conflict' };
            }
            return { ok: true, value: { ok: true } };
          }
          vaultEntries.set(key, { ...args.entry });
          if (currentVaultId === null) {
            currentVaultId = args.vaultId;
          }
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeRecoveryVault:readEntry') {
          const key = `${args.vaultId}:${args.entryId}`;
          return { ok: true, value: vaultEntries.get(key) ?? null };
        }
        if (path === 'e2eeRecoveryVault:readEntries') {
          const rows = (args.entryIds ?? []).map(
            (id) => vaultEntries.get(`${args.vaultId}:${id}`) ?? null,
          );
          return { ok: true, value: rows };
        }
        if (path === 'e2eeRecoveryVault:readIndex') {
          const rec = vaultIndexes.get(args.vaultId);
          return { ok: true, value: rec ? rec.dto : null };
        }
        if (path === 'e2eeRecoveryVault:compareAndSwapIndex') {
          const existing = vaultIndexes.get(args.vaultId) ?? null;
          if (args.expected === null) {
            if (existing !== null) {
              return { ok: true, value: { outcome: 'Conflict' } };
            }
          } else {
            if (
              !existing ||
              existing.dto.revision !== args.expected.revision ||
              existing.digest !== args.expected.digest
            ) {
              return { ok: true, value: { outcome: 'Conflict' } };
            }
          }
          const nextDto = { ...args.next };
          vaultIndexes.set(args.vaultId, {
            dto: nextDto,
            digest: digestDto(nextDto),
            referenced: [...(args.referencedEntryIds ?? [])],
          });
          if (currentVaultId === null) {
            currentVaultId = args.vaultId;
          }
          return { ok: true, value: { outcome: 'Committed' } };
        }
        if (path === 'e2eeRecoveryVault:deleteUnreferenced') {
          const existing = vaultIndexes.get(args.vaultId);
          if (
            existing &&
            existing.dto.revision === args.expectedIndex.revision &&
            existing.digest === args.expectedIndex.digest &&
            !existing.referenced.includes(args.entryId)
          ) {
            vaultEntries.delete(`${args.vaultId}:${args.entryId}`);
          }
          return { ok: true, value: { ok: true } };
        }

        // ---- Workspace & Mailbox endpoints ----
        if (path === 'e2eeMembers:workspaces') {
          const list = [];
          for (const [id, ws] of workspaces.entries()) {
            list.push({
              id,
              workspaceId: id,
              name: ws.name,
              genesisHash: ws.genesisHash,
            });
          }
          return { ok: true, value: list };
        }
        if (path === 'e2eeWorkspaces:create') {
          wsCounter += 1;
          const wsId = `ws_rv_${wsCounter}`;
          const genesisBytes = hexToBytes(args.genesisRecordHex);
          const genesisHash = hashRecord(args.genesisRecordHex);
          workspaces.set(wsId, {
            name: args.name,
            genesisHash,
            recordsHex: [args.genesisRecordHex],
            devices: new Map(),
          });
          const verified = upstream.e2eeProtocol.verifyLedger({
            anchor: upstream.e2eeProtocol.Bytes.genesisHash(
              hexToBytes(genesisHash),
            ).success,
            records: [genesisBytes],
            checkpoint: {
              head: upstream.e2eeProtocol.hashRecordBytes(genesisBytes),
              length: 1,
            },
          });
          const creatorDeviceId =
            verified._tag === 'Success'
              ? [...verified.success.inspectState().devices.keys()][0]
              : undefined;
          const credHash = args.deviceCredentialHash ?? args.credentialHash;
          if (credHash && creatorDeviceId) {
            credentialOwners.set(
              `${wsId}:${credHash}`,
              creatorDeviceId.toLowerCase(),
            );
          }
          return {
            ok: true,
            value: {
              workspaceId: wsId,
              genesisHash,
              checkpoint: { headHash: genesisHash, length: 1 },
            },
          };
        }
        if (path === 'e2eeWorkspaces:history') {
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'e2ee_workspace_not_found' };
          const headHash = hashRecord(ws.recordsHex.at(-1));
          return {
            ok: true,
            value: {
              genesisHash: ws.genesisHash,
              recordsHex: [...ws.recordsHex],
              nextCursor: null,
              checkpoint: { headHash, length: ws.recordsHex.length },
            },
          };
        }
        if (path === 'e2eeWorkspaces:appendRecord') {
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'e2ee_workspace_not_found' };
          ws.recordsHex.push(args.recordHex);
          if (args.credentialHash) {
            credentialOwners.set(
              `${args.workspaceId}:${args.credentialHash}`,
              args.credentialHash,
            );
          }
          const headHash = hashRecord(ws.recordsHex.at(-1));
          return {
            ok: true,
            value: {
              status: 'committed',
              checkpoint: { headHash, length: ws.recordsHex.length },
            },
          };
        }
        if (path === 'e2eeMailbox:put') {
          const wsId = args.workspaceId;
          // Enforce real Convex `e2eeMailbox:put` schema: top-level `id` + `frameHex`, NO `envelopes` array.
          if ('envelopes' in args) {
            return { ok: false, errorCode: 'e2ee_mailbox_put_invalid_schema' };
          }
          if (
            typeof args.id !== 'string' ||
            typeof args.frameHex !== 'string'
          ) {
            return { ok: false, errorCode: 'e2ee_mailbox_put_invalid_schema' };
          }
          const credHash = args.credential
            ? createHash('sha256')
                .update(hexToBytes(args.credential))
                .digest('hex')
            : '';
          const sender = credentialOwners.get(`${wsId}:${credHash}`) ?? '';
          const routingRes = upstream.e2eeProtocol.envelopeRouting(
            hexToBytes(args.frameHex),
          );
          if (routingRes._tag !== 'Success') {
            return { ok: false, errorCode: 'e2ee_mailbox_put_invalid_frame' };
          }
          const recipientHex = routingRes.success.recipient;
          const epoch = routingRes.success.epoch;
          const key = `${wsId}:${recipientHex}:${epoch}`;
          const arr = mailboxes.get(key) ?? [];
          arr.push({
            id: args.id,
            senderDeviceId: sender,
            recipientDeviceId: recipientHex,
            epoch,
            frameHex: args.frameHex,
          });
          mailboxes.set(key, arr);
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeMailbox:fetch') {
          const wsId = args.workspaceId;
          // Return all envelopes for this workspace & epoch (upstream verifies signature + recipient).
          const items = [];
          for (const [k, arr] of mailboxes.entries()) {
            if (k.startsWith(`${wsId}:`) && k.endsWith(`:${args.epoch}`)) {
              items.push(...arr);
            }
          }
          return { ok: true, value: { items, nextCursor: null } };
        }
        if (path === 'e2eeWorkspaces:reportDeviceProfile') {
          return { ok: true, value: { ok: true } };
        }
        return { ok: false, errorCode: `unmocked:${path}` };
      },
    };
    return {
      ...bridge,
      custody: bridge.custodyCall,
      rawCustody: custody,
    };
  }

  return {
    makeDeviceBridge,
    workspaces,
    mailboxes,
    vaultEntries,
    vaultIndexes,
    getCurrentVaultId: () => currentVaultId,
  };
}

test('serviceLocator canonicalization accepts HTTPS and loopback HTTP only and fails closed otherwise', () => {
  assert.equal(
    normalizeRecoveryServiceLocator('https://lody.ai/app'),
    'https://lody.ai',
  );
  assert.equal(
    normalizeRecoveryServiceLocator('https://SelfHost.Example:8443/path'),
    'https://selfhost.example:8443',
  );
  assert.equal(
    normalizeRecoveryServiceLocator('http://localhost:3000/login'),
    'http://localhost:3000',
  );
  assert.equal(
    normalizeRecoveryServiceLocator('http://127.0.0.1:4173'),
    'http://127.0.0.1:4173',
  );
  assert.equal(normalizeRecoveryServiceLocator('http://example.com'), null);
  assert.equal(normalizeRecoveryServiceLocator('capacitor://localhost'), null);
  assert.equal(
    normalizeRecoveryServiceLocator('https://user:pass@lody.ai'),
    null,
  );
  assert.equal(normalizeRecoveryServiceLocator(''), null);
  assert.equal(normalizeRecoveryServiceLocator(undefined), null);
});

test('iOS <-> Web/Desktop Cloud Recovery Vault interop via Recovery Password (Argon2id)', async () => {
  const accountId = 'k97rvpass000001';
  const locator = 'https://lody.ai';
  const password = 'correct horse battery staple 0.21';
  const upstream = await loadUpstreamE2ee();
  const env = makeCloudRecoveryEnv(accountId, upstream);

  // ---- Device A (iOS): create E2EE workspace, check vaultPlan, setup Cloud Vault with password ----
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  sessionA.setServiceLocator(locator);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Vault Password Interop WS',
    recoveryPassword: 'test-recovery-password',
  });
  const workspaceId = created.workspaceId;
  const matA = sessionA.requireUnlocked(workspaceId);
  const genesisObj = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(created.genesisHash),
  ).success;
  const creatorCommitment = upstream.e2eeProtocol.commitEpochKey(
    genesisObj,
    matA.epoch,
    await Effect.runPromise(readFreshEpochKey(upstream, matA, matA.epoch)),
  ).success;

  // Record creator deviceId for mailbox sender resolution
  const planBefore = await managementA.handlers.e2eeRecovery({
    operation: 'vaultPlan',
    workspaceId,
  });
  assert.equal(planBefore.ok, true);
  assert.equal(planBefore.vaultPlan.hasVault, false);

  const setupRes = await managementA.handlers.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId,
    method: 'password',
    password,
  });
  assert.equal(setupRes.ok, true, `vaultSetup failed: ${setupRes.errorCode}`);
  assert.deepEqual(setupRes.backedUpWorkspaceIds, [workspaceId]);

  const planAfter = await managementA.handlers.e2eeRecovery({
    operation: 'vaultPlan',
    workspaceId,
  });
  assert.equal(planAfter.ok, true);
  assert.equal(planAfter.vaultPlan.hasVault, true);
  assert.equal(planAfter.vaultPlan.hasPassword, true);
  assert.equal(
    planAfter.vaultPlan.workspaces.find((w) => w.workspaceId === workspaceId)
      ?.backedUp,
    true,
  );

  // ---- Verify Web/Desktop upstream RecoveryVaults can open iOS-created vault ----
  const webBridge = env.makeDeviceBridge();
  const webStore = createCloudRecoveryVaultStore(webBridge, upstream);
  const webLocal = createCustodyRecoveryVaultLocalStore(webBridge, accountId);
  const webLayer = upstream.e2eeCore.RecoveryVaults.layer.pipe(
    Layer.provideMerge(
      Layer.mergeAll(
        Layer.succeed(upstream.e2eeServices.RecoveryVaultStore, webStore),
        Layer.succeed(upstream.e2eeServices.RecoveryVaultLocalStore, webLocal),
      ),
    ),
  );
  const webRefs = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const vaults = yield* upstream.e2eeCore.RecoveryVaults;
        const vault = yield* vaults.openWithPassword({
          vaultId: env.getCurrentVaultId(),
          locator,
          password,
        });
        return yield* upstream.e2eeRecoveryRestore.listVaultWorkspaces(vault);
      }).pipe(Effect.provide(webLayer)),
    ),
  );
  assert.equal(webRefs.length, 1);
  assert.equal(webRefs[0].genesis, created.genesisHash);

  // ---- Device B (clean iOS device with zero custody): restore from Cloud Vault with password ----
  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  sessionB.setServiceLocator(locator);
  const managementB = createE2eeManagementController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });

  // Negative check: wrong password must fail closed without polluting custody
  const wrongPassRes = await managementB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'password',
    password: 'wrong-password-12345',
  });
  assert.equal(wrongPassRes.ok, false);
  assert.equal(sessionB.getStatus(workspaceId).state, 'plaintext');
  assert.equal(
    bridgeB.rawCustody.has(`slot:${accountId}:${workspaceId}:device_state_v2`),
    false,
  );

  // Real restore with correct password
  const restoreRes = await managementB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'password',
    password,
  });
  assert.equal(
    restoreRes.ok,
    true,
    `vaultRestore failed: ${restoreRes.errorCode}`,
  );
  assert.deepEqual(restoreRes.restoredWorkspaceIds, [workspaceId]);
  assert.equal(sessionB.getStatus(workspaceId).state, 'unlocked');
  const matB = sessionB.requireUnlocked(workspaceId);
  assert.notEqual(
    matB.deviceId,
    matA.deviceId,
    'restored device must mint fresh device identity',
  );
  const restoredCommitment = upstream.e2eeProtocol.commitEpochKey(
    genesisObj,
    matB.epoch,
    await Effect.runPromise(readFreshEpochKey(upstream, matB, matB.epoch)),
  ).success;
  assert.deepEqual(
    restoredCommitment.toBytes(),
    creatorCommitment.toBytes(),
    'recovered epoch key commitment must match creator',
  );
});

test('one opened backup restores every workspace, and one that fails keeps none of the others closed', async () => {
  const accountId = 'k97rvpass000002';
  const password = 'correct horse battery staple';
  const upstream = await loadUpstreamE2ee();
  const env = makeCloudRecoveryEnv(accountId, upstream);
  const phone = (bridge) => {
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      session,
      recovery: createE2eeManagementController(deps).handlers.e2eeRecovery,
      create: createE2eeOnboardingController(deps).handlers.e2eeCreateWorkspace,
    };
  };
  const old = phone(env.makeDeviceBridge());
  const ids = {};
  for (const name of ['First', 'Second', 'Never backed up']) {
    ids[name] = (await old.create({ name })).workspaceId;
    if (name === 'Never backed up') continue;
    const backedUp = await old.recovery({
      operation: 'vaultSetup',
      workspaceId: ids[name],
      method: 'password',
      password,
    });
    assert.equal(backedUp.ok, true, backedUp.errorCode);
  }
  const restore = (device, name) =>
    device.recovery({
      operation: 'vaultRestore',
      workspaceId: ids[name],
      includeOthers: true,
      method: 'password',
      password,
    });
  const outcomes = (result) =>
    Object.fromEntries(
      result.restoreOutcomes.map(({ name, outcome }) => [name, outcome]),
    );

  // The service refuses this phone's record for the second workspace once.
  const bridge = env.makeDeviceBridge();
  const cloud = bridge.cloud.bind(bridge);
  let refusing = true;
  bridge.cloud = async (params) =>
    refusing &&
    params.path === 'e2eeWorkspaces:appendRecord' &&
    params.args.workspaceId === ids.Second
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  const device = phone(bridge);
  const first = await restore(device, 'First');
  assert.equal(first.ok, true, first.errorCode);
  assert.deepEqual(first.restoredWorkspaceIds, [ids.First]);
  assert.deepEqual(outcomes(first), {
    First: 'restored',
    Second: 'failed',
    'Never backed up': 'notBackedUp',
  });
  assert.equal(device.session.getStatus(ids.First).state, 'unlocked');

  // What opens here already is left alone.
  refusing = false;
  const second = await restore(device, 'Second');
  assert.equal(second.ok, true, second.errorCode);
  assert.deepEqual(outcomes(second), {
    Second: 'restored',
    'Never backed up': 'notBackedUp',
  });

  // The rest comes along without taking the place of the one that was asked for.
  const both = phone(env.makeDeviceBridge());
  assert.deepEqual(outcomes(await restore(both, 'First')), {
    First: 'restored',
    Second: 'restored',
    'Never backed up': 'notBackedUp',
  });
  both.session.requireUnlocked(ids.First);
  await both.session.activateWorkspace(ids.Second, accountId);
  both.session.requireUnlocked(ids.Second);

  // Another phone asks for the one the backup lacks, and still gets the rest.
  const other = phone(env.makeDeviceBridge());
  const missing = await restore(other, 'Never backed up');
  assert.equal(missing.ok, false);
  assert.equal(missing.errorCode, 'e2ee_recovery_workspace_not_backed_up');
  assert.deepEqual(outcomes(missing), {
    'Never backed up': 'notBackedUp',
    First: 'restored',
    Second: 'restored',
  });
});

test('a workspace counts as not backed up only when its identity is known and the backup lacks it', async () => {
  const accountId = 'k97rvpass000003';
  const upstream = await loadUpstreamE2ee();
  const unavailable = 'e2ee_cloud_unavailable';
  const notBackedUp = 'e2ee_recovery_workspace_not_backed_up';

  /** Backs up the named workspaces with one file, beside one that has no backup. */
  const makeAccount = async (...names) => {
    const env = makeCloudRecoveryEnv(accountId, upstream);
    const phone = (bridge) => {
      const session = new E2eeSessionController(bridge);
      session.setServiceLocator('https://lody.ai');
      const deps = { session, bridge, getAccountId: () => accountId };
      return {
        recovery: createE2eeManagementController(deps).handlers.e2eeRecovery,
        create:
          createE2eeOnboardingController(deps).handlers.e2eeCreateWorkspace,
      };
    };
    const bridge = env.makeDeviceBridge();
    let fileBase64;
    bridge.saveFile = async (file) => {
      fileBase64 = file.dataBase64;
      return { ok: true };
    };
    const old = phone(bridge);
    const ids = {};
    for (const name of [...names, 'Lacking']) {
      ids[name] = (await old.create({ name })).workspaceId;
      if (name === 'Lacking') continue;
      const backedUp = await old.recovery({
        operation: 'vaultSetup',
        workspaceId: ids[name],
        method: 'file',
        ...(fileBase64 ? { fileBase64 } : {}),
      });
      assert.equal(backedUp.ok, true, backedUp.errorCode);
    }

    /** A new phone. The directory gives no genesis for `unlisted`, and the ledgers of
     * `unreadable` cannot be read. Both can change between attempts. */
    return ({ unlisted = [], unreadable = [] }) => {
      const fresh = env.makeDeviceBridge();
      const cloud = fresh.cloud.bind(fresh);
      const conditions = { unlisted, unreadable };
      const among = (list, id) => list.some((name) => ids[name] === id);
      fresh.cloud = async (params) => {
        if (
          params.path === 'e2eeWorkspaces:history' &&
          among(conditions.unreadable, params.args.workspaceId)
        ) {
          return { ok: false, errorCode: unavailable };
        }
        const reply = await cloud(params);
        if (params.path !== 'e2eeMembers:workspaces') return reply;
        return {
          ok: true,
          value: reply.value.map(({ genesisHash, ...row }) =>
            among(conditions.unlisted, row.id) ? row : { ...row, genesisHash },
          ),
        };
      };
      const { recovery } = phone(fresh);
      const restore = async (name, includeOthers = true) => {
        const result = await recovery({
          operation: 'vaultRestore',
          workspaceId: ids[name],
          method: 'file',
          fileBase64,
          ...(includeOthers ? { includeOthers } : {}),
        });
        return {
          errorCode: result.errorCode,
          outcomes: Object.fromEntries(
            (result.restoreOutcomes ?? []).map((row) => [
              row.name,
              row.outcome,
            ]),
          ),
        };
      };
      return { conditions, restore };
    };
  };

  const two = await makeAccount('First', 'Second');

  // The backup has the workspace, but nothing says which entry is its own.
  const interrupted = two({ unlisted: ['First'], unreadable: ['First'] });
  assert.deepEqual(await interrupted.restore('First'), {
    errorCode: unavailable,
    outcomes: { First: 'failed', Second: 'restored', Lacking: 'notBackedUp' },
  });
  // The same phone finishes once the ledger can be read.
  interrupted.conditions.unreadable = [];
  assert.deepEqual(await interrupted.restore('First'), {
    errorCode: undefined,
    outcomes: { First: 'restored', Lacking: 'notBackedUp' },
  });

  const alone = two({ unlisted: ['First'], unreadable: ['First'] });
  assert.equal((await alone.restore('First', false)).errorCode, unavailable);

  // The workspaces that come along are told apart in the same way.
  const along = two({
    unlisted: ['Second', 'Lacking'],
    unreadable: ['Lacking'],
  });
  assert.deepEqual(await along.restore('First'), {
    errorCode: undefined,
    outcomes: { First: 'restored', Second: 'restored', Lacking: 'failed' },
  });

  // Once the genesis is known, from the directory or the ledger, its absence is certain.
  for (const conditions of [
    { unreadable: ['Lacking'] },
    { unlisted: ['Lacking'] },
  ]) {
    assert.deepEqual(await two(conditions).restore('Lacking'), {
      errorCode: notBackedUp,
      outcomes: {
        Lacking: 'notBackedUp',
        First: 'restored',
        Second: 'restored',
      },
    });
  }

  // The only entry of a backup is not taken for the workspace that was asked for.
  const one = await makeAccount('First');
  assert.deepEqual(
    await one({ unlisted: ['First', 'Lacking'] }).restore('Lacking'),
    {
      errorCode: notBackedUp,
      outcomes: { Lacking: 'notBackedUp', First: 'restored' },
    },
  );
  assert.deepEqual(
    await one({ unlisted: ['First', 'Lacking'] }).restore('First', false),
    { errorCode: undefined, outcomes: { First: 'restored' } },
  );
});

test('iOS <-> Web/Desktop Cloud Recovery Vault interop via binary vault-v1 Recovery File & locator/tamper security checks', async () => {
  const accountId = 'k97g8est000002';
  const locator = 'https://selfhost.lody.example';
  const upstream = await loadUpstreamE2ee();
  const env = makeCloudRecoveryEnv(accountId, upstream);

  // ---- Device A (iOS): create workspace & setup Cloud Vault with binary Recovery File ----
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  sessionA.setServiceLocator(locator);
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const managementA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Vault File Interop WS',
    recoveryPassword: 'test-recovery-password',
  });
  const workspaceId = created.workspaceId;
  const matA = sessionA.requireUnlocked(workspaceId);
  const genesisObj = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(created.genesisHash),
  ).success;
  const creatorCommitment = upstream.e2eeProtocol.commitEpochKey(
    genesisObj,
    matA.epoch,
    await Effect.runPromise(readFreshEpochKey(upstream, matA, matA.epoch)),
  ).success;

  let saved;
  bridgeA.saveFile = async (file) => {
    saved = file;
    return { ok: true };
  };
  const setupRes = await managementA.handlers.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId,
    method: 'file',
  });
  assert.equal(
    setupRes.ok,
    true,
    `file vaultSetup failed: ${setupRes.errorCode}`,
  );
  assert.equal(setupRes.fileBase64, undefined, 'the host already has the file');
  assert.ok(saved.fileName.endsWith('.lodyrecovery'));

  // ---- Security check 1: missing serviceLocator fails closed with e2ee_recovery_disabled ----
  const bridgeNoLoc = env.makeDeviceBridge();
  const sessionNoLoc = new E2eeSessionController(bridgeNoLoc);
  const managementNoLoc = createE2eeManagementController({
    session: sessionNoLoc,
    bridge: bridgeNoLoc,
    getAccountId: () => accountId,
  });
  await assert.rejects(
    () =>
      managementNoLoc.handlers.e2eeRecovery({
        operation: 'vaultPlan',
        workspaceId,
      }),
    (err) => err?.code === 'e2ee_recovery_disabled',
  );

  // ---- Security check 2: wrong serviceLocator rejects binary Recovery File ----
  const bridgeWrongLoc = env.makeDeviceBridge();
  const sessionWrongLoc = new E2eeSessionController(bridgeWrongLoc);
  sessionWrongLoc.setServiceLocator('https://evil.example');
  const managementWrongLoc = createE2eeManagementController({
    session: sessionWrongLoc,
    bridge: bridgeWrongLoc,
    getAccountId: () => accountId,
  });
  const wrongLocRes = await managementWrongLoc.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'file',
    fileBase64: saved.dataBase64,
  });
  assert.equal(wrongLocRes.ok, false);
  assert.equal(wrongLocRes.errorCode, 'e2ee_recovery_authentication');
  assert.equal(
    bridgeWrongLoc.rawCustody.has(
      `slot:${accountId}:${workspaceId}:device_state_v2`,
    ),
    false,
  );

  // ---- Device B (clean iOS device): restore with binary vault-v1 Recovery File ----
  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  sessionB.setServiceLocator(locator);
  const managementB = createE2eeManagementController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });
  const restoreRes = await managementB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'file',
    fileBase64: saved.dataBase64,
  });
  assert.equal(
    restoreRes.ok,
    true,
    `file vaultRestore failed: ${restoreRes.errorCode}`,
  );
  assert.equal(sessionB.getStatus(workspaceId).state, 'unlocked');
  const matB = sessionB.requireUnlocked(workspaceId);
  const restoredCommitment = upstream.e2eeProtocol.commitEpochKey(
    genesisObj,
    matB.epoch,
    await Effect.runPromise(readFreshEpochKey(upstream, matB, matB.epoch)),
  ).success;
  assert.deepEqual(restoredCommitment.toBytes(), creatorCommitment.toBytes());

  // ---- Security check 3: tampered cloud vault index fails closed without polluting custody ----
  const vid = env.getCurrentVaultId();
  const origIdx = env.vaultIndexes.get(vid);
  const tamperedHex =
    (origIdx.dto.ciphertext.startsWith('ff') ? '00' : 'ff') +
    origIdx.dto.ciphertext.slice(2);
  env.vaultIndexes.set(vid, {
    ...origIdx,
    dto: { ...origIdx.dto, ciphertext: tamperedHex },
  });
  const bridgeTamper = env.makeDeviceBridge();
  const sessionTamper = new E2eeSessionController(bridgeTamper);
  sessionTamper.setServiceLocator(locator);
  const managementTamper = createE2eeManagementController({
    session: sessionTamper,
    bridge: bridgeTamper,
    getAccountId: () => accountId,
  });
  const tamperRes = await managementTamper.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'file',
    fileBase64: saved.dataBase64,
  });
  assert.equal(tamperRes.ok, false);
  assert.equal(
    bridgeTamper.rawCustody.has(
      `slot:${accountId}:${workspaceId}:device_state_v2`,
    ),
    false,
  );
  // Restore index
  env.vaultIndexes.set(vid, origIdx);

  // ---- Backward compatibility: legacy iOS v2 .lodykey.json auto-detected via vaultRestore(fileBase64) ----
  const legacyExport = await managementA.handlers.e2eeRecovery({
    operation: 'export',
    workspaceId,
    password: 'legacy-bundle-password-123',
  });
  assert.equal(legacyExport.ok, true);
  assert.ok(legacyExport.bundleJson);
  const bridgeLegacy = env.makeDeviceBridge();
  const sessionLegacy = new E2eeSessionController(bridgeLegacy);
  sessionLegacy.setServiceLocator(locator);
  const managementLegacy = createE2eeManagementController({
    session: sessionLegacy,
    bridge: bridgeLegacy,
    getAccountId: () => accountId,
  });
  const legacyRestore = await managementLegacy.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'file',
    fileBase64: bytesToBase64(
      new TextEncoder().encode(legacyExport.bundleJson),
    ),
    password: 'legacy-bundle-password-123',
  });
  assert.equal(
    legacyRestore.ok,
    true,
    `legacy .lodykey.json restore via vaultRestore failed: ${legacyRestore.errorCode}`,
  );
  assert.equal(sessionLegacy.getStatus(workspaceId).state, 'unlocked');
});
