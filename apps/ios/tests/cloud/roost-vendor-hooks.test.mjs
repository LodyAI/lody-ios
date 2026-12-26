import assert from 'node:assert/strict';
import test from 'node:test';
import { Store } from '@loro-dev/roost';
import { ExplicitSync, logicalWorkScope } from '@loro-dev/roost/sync';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import {
  E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
  IndexedDbStorage,
  LORO_STREAMS_BUCKET_ID,
  ROOST_HISTORY_REPLICA_DB_PREFIX,
  RoostCloudHistoryRequestError,
  RoostLocalReadOnlyError,
  SESSION_HISTORY_PROTOCOL_VERSION,
  createRoostHistoryReplica,
  encryptedRoostReplicaDbName,
  machineSupportsE2eeRoostStreams,
  roostReplicaDbName,
} from '../../../../packages/cloud-runtime/src/runtime/upstream-roost.js';
import {
  createMemoryLocalStorage,
  createMockRoostStreamsServer,
  createRoostFrameProducer,
  encodeRoostStreamItems,
  streamOffset,
} from '../helpers.mjs';

const LSCE_UPDATE_BATCH_PREFIX = new Uint8Array([
  0x4c, 0x53, 0x43, 0x45, 2, 1, 0, 1, 0, 0, 3,
]);
const LSCE_AAD_DOMAIN = new TextEncoder().encode(
  'loro-streams-crdt-payload-protection/v2\0',
);

function lsceUpdateBatchAad() {
  const aad = new Uint8Array(
    LSCE_AAD_DOMAIN.byteLength + LSCE_UPDATE_BATCH_PREFIX.byteLength,
  );
  aad.set(LSCE_AAD_DOMAIN, 0);
  aad.set(LSCE_UPDATE_BATCH_PREFIX, LSCE_AAD_DOMAIN.byteLength);
  return aad;
}

function xorBytes(input, mask) {
  const out = new Uint8Array(input.byteLength);
  for (let i = 0; i < input.byteLength; i += 1) {
    out[i] = input[i] ^ mask;
  }
  return out;
}

function createTestPayloadProtectionProvider(mask = 0x5a) {
  const stats = { sealedCount: 0, openedCount: 0 };
  const provider = {
    maxSealOverheadBytes: 64,
    seal({ plaintext, additionalData }) {
      const header = Uint8Array.of(3);
      const aad = additionalData(header);
      assert.deepEqual(aad, lsceUpdateBatchAad());
      stats.sealedCount += 1;
      return { header, sealed: xorBytes(plaintext, mask) };
    },
    open({ sealed, header, additionalData }) {
      assert.deepEqual(header, Uint8Array.of(3));
      assert.deepEqual(additionalData, lsceUpdateBatchAad());
      stats.openedCount += 1;
      return xorBytes(sealed, mask);
    },
  };
  return { provider, stats };
}

function wrapEncryptedRoostChunk(items, mask = 0x5a) {
  const plaintext = encodeRoostStreamItems(items);
  const sealed = xorBytes(plaintext, mask);
  const envelope = new Uint8Array(
    LSCE_UPDATE_BATCH_PREFIX.byteLength + sealed.byteLength,
  );
  envelope.set(LSCE_UPDATE_BATCH_PREFIX, 0);
  envelope.set(sealed, LSCE_UPDATE_BATCH_PREFIX.byteLength);
  return envelope;
}

function deleteIdbDatabaseUnblocked(idb, dbName) {
  return new Promise((resolve, reject) => {
    let blocked = false;
    const req = idb.deleteDatabase(dbName);
    req.onblocked = () => {
      blocked = true;
    };
    req.onerror = () => reject(req.error);
    req.onsuccess = () => resolve({ blocked });
  });
}

function withTestBrowserGlobals(fn) {
  return async () => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const prevLocalStorage = Object.getOwnPropertyDescriptor(
      globalThis,
      'localStorage',
    );
    const idb = new IDBFactory();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    Object.defineProperty(globalThis, 'localStorage', {
      configurable: true,
      value: createMemoryLocalStorage(),
    });
    try {
      await fn({ idb });
    } finally {
      globalThis.indexedDB = prevIdb;
      globalThis.IDBKeyRange = prevRange;
      if (prevLocalStorage) {
        Object.defineProperty(globalThis, 'localStorage', prevLocalStorage);
      } else {
        delete globalThis.localStorage;
      }
    }
  };
}

test('upstream-roost exposes E2EE db-name, capability, error, and fail-closed guards', () => {
  assert.equal(LORO_STREAMS_BUCKET_ID, 'lody');
  assert.equal(E2EE_ROOST_STREAMS_PROTOCOL_VERSION, 1);
  assert.equal(
    encryptedRoostReplicaDbName('acct:ws:genesis:dev'),
    `${ROOST_HISTORY_REPLICA_DB_PREFIX}acct:ws:genesis:dev`,
  );
  assert.equal(
    roostReplicaDbName('acct-1', 'ws-1'),
    `${ROOST_HISTORY_REPLICA_DB_PREFIX}acct-1:ws-1`,
  );
  assert.equal(machineSupportsE2eeRoostStreams(null), false);
  assert.equal(
    machineSupportsE2eeRoostStreams({
      protocolCapabilities: {
        sessionHistory: SESSION_HISTORY_PROTOCOL_VERSION,
      },
    }),
    false,
  );
  assert.equal(
    machineSupportsE2eeRoostStreams({
      protocolCapabilities: {
        e2eeRoostStreams: E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
      },
    }),
    true,
  );
  assert.ok(new RoostLocalReadOnlyError() instanceof Error);

  const { provider } = createTestPayloadProtectionProvider();
  const baseOptions = {
    accountId: 'acct-1',
    workspaceId: 'ws-1',
    sessionId: 'sess-1',
    resolveStreamsTransport: async () => ({
      token: 'tok',
      gatewayBaseUrl: 'https://streams.example.test',
      bucketId: 'lody-ec',
    }),
    e2ee: { provider },
    disableWebLocks: true,
  };

  assert.throws(
    () => createRoostHistoryReplica(baseOptions),
    /e2ee_replica_db_name_required/,
  );
  assert.throws(
    () =>
      createRoostHistoryReplica({
        ...baseOptions,
        dbName: roostReplicaDbName('acct-1', 'ws-1'),
      }),
    /e2ee_replica_db_name_required/,
  );
});

test(
  'e2ee replica refuses plaintext lody bucket before opening storage',
  withTestBrowserGlobals(async () => {
    const server = createMockRoostStreamsServer();
    const { provider } = createTestPayloadProtectionProvider();
    let openCalls = 0;
    const replica = createRoostHistoryReplica({
      accountId: 'acct-1',
      workspaceId: 'ws-bucket',
      sessionId: 'sess-bucket',
      dbName: encryptedRoostReplicaDbName('acct-1:ws-bucket:gen:dev'),
      bucketId: LORO_STREAMS_BUCKET_ID,
      e2ee: { provider },
      openStorage: async (dbName) => {
        openCalls += 1;
        return IndexedDbStorage.open(dbName);
      },
      resolveStreamsTransport: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'https://streams.example.test',
        bucketId: LORO_STREAMS_BUCKET_ID,
      }),
      fetch: server.fetch,
      disableWebLocks: true,
    });
    try {
      await assert.rejects(
        () => replica.prepareLatestWindow(),
        (err) => err instanceof Error,
      );
      assert.equal(openCalls, 0);
      assert.equal(server.requestedUrls.length, 0);
      await assert.rejects(
        () =>
          replica.acceptUserTurn({
            id: 'blocked-bucket-turn',
            role: 'user',
            timestamp: '2026-12-11T00:00:00.000Z',
            items: [{ type: 'text', text: 'must not open storage' }],
          }),
        /e2ee_content_bucket_unavailable/,
      );
      assert.equal(openCalls, 0);
      assert.equal(server.requestedUrls.length, 0);
    } finally {
      await replica.close();
      server.closeSse();
    }
  }),
);

test(
  'openStorage bypasses shared unsealed cache and closes deterministically on close() and mid-open abort',
  withTestBrowserGlobals(async ({ idb }) => {
    const sharedDbName = encryptedRoostReplicaDbName('custom-storage-iso');
    const plainServer = createMockRoostStreamsServer();
    const customServer = createMockRoostStreamsServer();
    const openedHandles = [];

    // 1. Open a default (unsealed) replica on sharedDbName first.
    const plainReplica = createRoostHistoryReplica({
      accountId: 'acct-iso',
      workspaceId: 'ws-iso',
      sessionId: 'sess-plain',
      dbName: sharedDbName,
      resolveStreamsTransport: async () => ({
        token: 'tok-plain',
        gatewayBaseUrl: 'https://streams.example.test',
      }),
      fetch: plainServer.fetch,
      deviceSeed: new Uint8Array(32).fill(11),
      disableWebLocks: true,
    });
    assert.deepEqual(
      await plainReplica.lookupUserTurnById('absent', { indexedOnly: true }),
      { status: 'unobserved' },
    );
    assert.equal(plainServer.requestedUrls.length, 0);
    await plainReplica.prepareLatestWindow();

    // 2. Open a custom openStorage replica on the SAME dbName: must NOT alias plainReplica's storage.
    const customReplica = createRoostHistoryReplica({
      accountId: 'acct-iso',
      workspaceId: 'ws-iso',
      sessionId: 'sess-custom',
      dbName: sharedDbName,
      openStorage: async (name) => {
        const storage = await IndexedDbStorage.open(name);
        let closedCount = 0;
        const origClose = storage.close.bind(storage);
        const wrapped = {
          get closed() {
            return storage.closed;
          },
          transact: storage.transact.bind(storage),
          async close() {
            closedCount += 1;
            await origClose();
          },
        };
        openedHandles.push({
          storage,
          get closedCount() {
            return closedCount;
          },
        });
        return wrapped;
      },
      resolveStreamsTransport: async () => ({
        token: 'tok-custom',
        gatewayBaseUrl: 'https://streams.example.test',
      }),
      fetch: customServer.fetch,
      deviceSeed: new Uint8Array(32).fill(12),
      disableWebLocks: true,
    });
    await customReplica.prepareLatestWindow();
    assert.equal(
      openedHandles.length,
      1,
      'custom openStorage must not alias default cache',
    );
    assert.equal(openedHandles[0].storage.closed, false);

    // Closing customReplica closes its owned storage without closing plainReplica.
    await customReplica.close();
    assert.equal(openedHandles[0].closedCount, 1);
    assert.equal(openedHandles[0].storage.closed, true);

    // Closing plainReplica releases the last connection so deleteDatabase is unblocked.
    await plainReplica.close();
    const firstDelete = await deleteIdbDatabaseUnblocked(idb, sharedDbName);
    assert.equal(firstDelete.blocked, false);

    // 3. Aborting / closing while openStorage is still pending must still close the late handle before close() resolves.
    const abortDbName = encryptedRoostReplicaDbName('mid-open-abort');
    let markOpenEntered;
    const openEntered = new Promise((resolve) => {
      markOpenEntered = resolve;
    });
    let releaseOpen;
    const openGate = new Promise((resolve) => {
      releaseOpen = resolve;
    });
    let lateHandle;
    let lateCloseCalls = 0;
    const abortServer = createMockRoostStreamsServer();
    const abortReplica = createRoostHistoryReplica({
      accountId: 'acct-iso',
      workspaceId: 'ws-iso',
      sessionId: 'sess-abort',
      dbName: abortDbName,
      openStorage: async (name) => {
        markOpenEntered();
        await openGate;
        lateHandle = await IndexedDbStorage.open(name);
        const origClose = lateHandle.close.bind(lateHandle);
        return {
          get closed() {
            return lateHandle.closed;
          },
          transact: lateHandle.transact.bind(lateHandle),
          async close() {
            lateCloseCalls += 1;
            await origClose();
          },
        };
      },
      resolveStreamsTransport: async () => ({
        token: 'tok-abort',
        gatewayBaseUrl: 'https://streams.example.test',
      }),
      fetch: abortServer.fetch,
      deviceSeed: new Uint8Array(32).fill(13),
      disableWebLocks: true,
    });

    const pendingPrepare = abortReplica.prepareLatestWindow().catch(() => {});
    await openEntered;
    // Trigger dispose() then await close() while openStorage is parked mid-flight.
    abortReplica.dispose();
    let closeResolved = false;
    const closing = abortReplica.close().then(() => {
      closeResolved = true;
    });
    await Promise.resolve();
    assert.equal(
      closeResolved,
      false,
      'close() must wait until in-flight openStorage settles and closes',
    );
    releaseOpen();
    await Promise.all([pendingPrepare, closing]);

    assert.ok(lateHandle, 'deferred openStorage resolved');
    assert.equal(lateCloseCalls, 1, 'late handle must be closed once');
    assert.equal(lateHandle.closed, true);
    const secondDelete = await deleteIdbDatabaseUnblocked(idb, abortDbName);
    assert.equal(secondDelete.blocked, false);

    plainServer.closeSse();
    customServer.closeSse();
    abortServer.closeSse();
  }),
);

test(
  'encrypted writeNoticeState enforces proposal-outcome & immutable-user invariants and canWrite',
  withTestBrowserGlobals(async ({ idb }) => {
    const workspaceId = 'ws-enc';
    const sessionId = 'sess-enc';
    const dbName = encryptedRoostReplicaDbName('acct-enc:ws-enc:gen1:dev1');
    const server = createMockRoostStreamsServer();
    const { provider, stats } = createTestPayloadProtectionProvider(0x5a);

    // Seed a foreign-owned sealed system proposal notice AND a foreign-owned sealed user turn on the encrypted stream.
    const machineProducer = await createRoostFrameProducer(
      workspaceId,
      sessionId,
      21,
      { dbName: 'machine-producer-enc' },
    );
    const proposalTurn = {
      id: 'sys-proposal-1',
      role: 'system',
      timestamp: '2026-12-11T00:00:00.000Z',
      items: [
        {
          type: 'system_notice',
          name: 'agent_role_proposal',
          meta: {
            role: { id: 'role-1', name: 'Reviewer' },
            outcome: 'pending',
          },
        },
      ],
    };
    const validIntent = 'A'.repeat(227);
    const foreignUserTurn = {
      id: 'user-turn-foreign',
      role: 'user',
      timestamp: '2026-12-11T00:00:01.000Z',
      e2eeIntent: validIntent,
      items: [{ type: 'text', text: 'Original signed prompt' }],
    };
    const propItems = await machineProducer.acceptTurn(proposalTurn);
    const userItems = await machineProducer.acceptTurn(foreignUserTurn);
    await machineProducer.close();

    server.appendItems([wrapEncryptedRoostChunk(propItems)], {
      broadcast: false,
    });
    server.appendItems([wrapEncryptedRoostChunk(userItems)], {
      broadcast: false,
    });

    let writable = false;
    const openedStorages = [];
    const replica = createRoostHistoryReplica({
      accountId: 'acct-enc',
      workspaceId,
      sessionId,
      dbName,
      bucketId: 'lody-ec',
      e2ee: { provider },
      canWrite: () => writable,
      openStorage: async (name) => {
        const storage = await IndexedDbStorage.open(name);
        openedStorages.push(storage);
        return storage;
      },
      resolveStreamsTransport: async () => ({
        token: 'tok-enc',
        gatewayBaseUrl: 'https://streams.example.test',
        bucketId: 'lody-ec',
      }),
      fetch: server.fetch,
      deviceSeed: new Uint8Array(32).fill(22),
      disableWebLocks: true,
    });

    try {
      await replica.prepareLatestWindow();
      assert.ok(stats.openedCount >= 2, 'sealed stream chunks were opened');
      assert.equal(openedStorages.length, 1);

      const readProposal = await replica.history.readTurn('sys-proposal-1');
      assert.equal(readProposal.state, 'ready');

      // 1. Read-only (canWrite === false) rejects writeNoticeState and acceptUserTurn with 403.
      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'sys-proposal-1',
            {
              ...readProposal.turn,
              items: [
                {
                  type: 'system_notice',
                  name: 'agent_role_proposal',
                  meta: {
                    role: { id: 'role-1', name: 'Reviewer' },
                    outcome: 'saved',
                  },
                },
              ],
            },
            'notice-ro',
          ),
        (err) =>
          err instanceof RoostCloudHistoryRequestError && err.status === 403,
      );
      await assert.rejects(
        () =>
          replica.acceptUserTurn({
            id: 'user-turn-ro',
            role: 'user',
            timestamp: '2026-12-11T00:00:02.000Z',
            items: [{ type: 'text', text: 'blocked' }],
          }),
        (err) =>
          err instanceof RoostCloudHistoryRequestError && err.status === 403,
      );

      // Enable writes.
      writable = true;

      // 2. Reject attempts to strip e2eeIntent or mutate a user turn via writeNoticeState.
      const readForeignUser =
        await replica.history.readTurn('user-turn-foreign');
      assert.equal(readForeignUser.state, 'ready');
      assert.equal(readForeignUser.turn.e2eeIntent, validIntent);

      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'user-turn-foreign',
            {
              id: 'user-turn-foreign',
              role: 'user',
              timestamp: '2026-12-11T00:00:01.000Z',
              items: [{ type: 'text', text: 'Original signed prompt' }],
            },
            'strip-intent',
          ),
        /immutable encrypted user fields/,
      );

      // Even if e2eeIntent is kept, writeNoticeState refuses user turns (not a system proposal outcome).
      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'user-turn-foreign',
            {
              ...readForeignUser.turn,
              status: 'handled',
            },
            'mutate-user',
          ),
        /immutable encrypted system fields/,
      );

      // 3. Reject unsafe prototype / __proto__ payload.
      const unsafePayload = Object.create(
        Object.assign(Object.create(null), { polluted: true }),
      );
      Object.assign(unsafePayload, readProposal.turn);
      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'sys-proposal-1',
            unsafePayload,
            'unsafe-proto',
          ),
        /Invalid Roost notice state replacement/,
      );

      // 4. Reject mutating immutable fields of a system proposal notice (e.g. role metadata or invalid outcome).
      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'sys-proposal-1',
            {
              ...readProposal.turn,
              items: [
                {
                  type: 'system_notice',
                  name: 'agent_role_proposal',
                  meta: {
                    role: { id: 'role-1', name: 'Hijacked' },
                    outcome: 'saved',
                  },
                },
              ],
            },
            'tampered-meta',
          ),
        /immutable encrypted system fields/,
      );
      await assert.rejects(
        () =>
          replica.writeNoticeState(
            'sys-proposal-1',
            {
              ...readProposal.turn,
              items: [
                {
                  type: 'system_notice',
                  name: 'agent_role_proposal',
                  meta: {
                    role: { id: 'role-1', name: 'Reviewer' },
                    outcome: 'bogus_outcome',
                  },
                },
              ],
            },
            'bad-outcome',
          ),
        /immutable encrypted system fields/,
      );

      // 5. Valid encrypted proposal outcome update succeeds and uploads sealed!
      const sealedBefore = stats.sealedCount;
      await replica.writeNoticeState(
        'sys-proposal-1',
        {
          ...readProposal.turn,
          items: [
            {
              type: 'system_notice',
              name: 'agent_role_proposal',
              meta: {
                role: { id: 'role-1', name: 'Reviewer' },
                outcome: 'saved',
              },
            },
          ],
        },
        'saved-ok',
      );
      assert.ok(
        stats.sealedCount > sealedBefore,
        'notice state write uploaded sealed',
      );
      const updatedProposal = await replica.history.readTurn('sys-proposal-1');
      assert.equal(updatedProposal.state, 'ready');
      assert.equal(updatedProposal.turn.items[0].meta.outcome, 'saved');

      // Verify foreign user turn e2eeIntent is completely intact.
      const userAfter = await replica.history.readTurn('user-turn-foreign');
      assert.equal(userAfter.state, 'ready');
      assert.equal(userAfter.turn.e2eeIntent, validIntent);

      // 6. Mobile direct write + waitForUploadAck + lookupUserTurnById works end-to-end on encrypted replica.
      const accepted = await replica.acceptUserTurn({
        id: 'user-turn-local',
        role: 'user',
        timestamp: '2026-12-11T00:00:05.000Z',
        e2eeIntent: validIntent,
        items: [{ type: 'text', text: 'Encrypted local turn' }],
      });
      const acked = await replica.waitForUploadAck(5_000);
      assert.equal(acked, true);
      assert.equal(accepted.turnId, 'user-turn-local');
      const lookedUp = await replica.lookupUserTurnById('user-turn-local');
      assert.equal(lookedUp.status, 'confirmed');
      assert.equal(lookedUp.turn.id, 'user-turn-local');
      assert.equal(lookedUp.turn.e2eeIntent, validIntent);
      assert.deepEqual(
        await replica.lookupUserTurnById('user-turn-local', {
          indexedOnly: true,
        }),
        lookedUp,
      );
    } finally {
      await replica.close();
      server.closeSse();
    }

    // Confirm owned storage closed deterministically so DB deletion is unblocked.
    assert.equal(openedStorages[0].closed, true);
    const del = await deleteIdbDatabaseUnblocked(idb, dbName);
    assert.equal(del.blocked, false);
  }),
);

test(
  'fills the hole Roost 0.4.0 left in a cached stream, and does so once',
  withTestBrowserGlobals(async () => {
    const workspaceId = 'ws-progress';
    const sessionId = 'sess-progress';
    const streamId = `${workspaceId}:sh:${sessionId}`;
    const dbName = 'progress-upgrade';
    const server = createMockRoostStreamsServer();
    const producer = await createRoostFrameProducer(workspaceId, sessionId, 41);
    const expected = [];
    const batches = [];
    for (const size of [5, 40, 3, 1]) {
      const items = [];
      for (let k = 0; k < size; k += 1) {
        const n = String(expected.length).padStart(2, '0');
        expected.push(`turn-${n}`);
        items.push(
          ...(await producer.acceptTurn({
            id: `turn-${n}`,
            role: 'user',
            timestamp: `2026-12-11T00:00:${n}.000Z`,
            items: [{ type: 'text', text: n }],
          })),
        );
      }
      batches.push(items);
      server.appendItems(items, { broadcast: false });
    }
    await producer.close();

    const open = () =>
      createRoostHistoryReplica({
        accountId: 'acct-progress',
        workspaceId,
        sessionId,
        dbName,
        resolveStreamsTransport: async () => ({
          token: 'tok',
          gatewayBaseUrl: 'https://streams.example.test',
        }),
        fetch: server.fetch,
        deviceSeed: new Uint8Array(32).fill(42),
        disableWebLocks: true,
      });
    const readAll = async () => {
      const replica = open();
      try {
        await replica.prepareLatestWindow();
        const page = await replica.history.readLatestDirectoryPage(40);
        const turns = await replica.readPublishedSnapshot();
        return {
          window: page.rows.map((row) => row.turnId).toSorted(),
          all: turns.map((turn) => turn.id).toSorted(),
        };
      } finally {
        await replica.close();
      }
    };

    // 0.4.0 cached the window from batch 1, skipped batch 2, applied batch 3 and moved its
    // cursor to the end of the stream.
    const remoteId = new Uint8Array(
      await crypto.subtle.digest(
        'SHA-256',
        new TextEncoder().encode(
          `lody-streams-explicit-v1\0${LORO_STREAMS_BUCKET_ID}\0${streamId}`,
        ),
      ),
      0,
      16,
    );
    const streamUrl = `https://streams.example.test/ds/${LORO_STREAMS_BUCKET_ID}/${encodeURIComponent(streamId)}`;
    const storage = await IndexedDbStorage.open(dbName);
    const store = new Store(storage, () => true, {
      clock: () => BigInt(Date.now()),
      randomBytes: () => crypto.getRandomValues(new Uint8Array(16)),
    });
    const stream = store.stream(streamId);
    const sync = new ExplicitSync(storage);
    const scope = logicalWorkScope(remoteId, streamId);
    for (const index of [1, 3]) {
      await sync.importRemoteBatch(stream, scope, batches[index], true);
    }
    const saved = Object.entries({
      lody_streams_explicit_cursor_v1: {
        version: 1,
        streamUrl,
        nextOffset: streamOffset(server.chunks[3].endOffset),
        updatedAtMs: 1,
      },
      lody_roost_replica_backward_v1: {
        version: 1,
        streamUrl,
        initialized: true,
        reachedStart: false,
        beforeOffset: streamOffset(server.chunks[1].startOffset),
      },
    }).map(([table, row]) => ({
      table,
      key: remoteId,
      value: new TextEncoder().encode(JSON.stringify(row)),
    }));
    const absent = saved.map((row) => ({ ...row, value: null }));
    assert.equal(await stream.compareAndWriteIndex(absent, saved), true);
    await store.close();
    await storage.close();

    const readsFromStart = () =>
      server.requestedUrls.filter(
        ({ method, url }) =>
          method === 'GET' && new URL(url).searchParams.get('offset') === '-1',
      ).length;
    const complete = { window: expected.slice(-40), all: expected };
    assert.deepEqual(await readAll(), complete);
    assert.equal(readsFromStart(), 1);
    assert.deepEqual(await readAll(), complete);
    assert.equal(readsFromStart(), 1, 'a finished recovery is not repeated');
    server.closeSse();
  }),
);
