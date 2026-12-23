import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { requireRotation } from './e2ee-rotation-helper.mjs';
import { pathToFileURL } from 'node:url';
import { Effect } from 'effect';
import { decodeClientFrame, encodeServerFrame } from '@loro-dev/streams-client';
import { LoroDoc, LoroMap } from 'loro-crdt/base64';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { xchacha20poly1305 } from '@noble/ciphers/chacha.js';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  E2eeSessionController,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  computePermissionResponseSubject,
  computeTurnExecutionDigest,
  createRoostPayloadProtectionProvider,
  signWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import {
  createSealedIndexedDbStorage,
  deleteEncryptedRoostDatabase,
  deriveRoostStorageKey,
  drainPendingEncryptedRoostDeletions,
  listPendingEncryptedRoostDeletions,
} from '../../../../packages/cloud-runtime/src/runtime/sealed-roost-storage.ts';
import {
  acquireMobileRoostReplica,
  createUpstreamRoostHistory,
  disposeEncryptedRoostReplicasForWorkspace,
  readMobileRoostSnapshot,
  resetMobileRoostDeviceSeedsForTests,
} from '../../../../packages/cloud-runtime/src/runtime/upstream-roost-history.ts';
import {
  E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
  HistoryEntryWriteSchema,
  LORO_STREAMS_BUCKET_ID,
  RoostCloudHistoryRequestError,
  RoostLocalReadOnlyError,
  SESSION_HISTORY_PROTOCOL_VERSION,
  buildPendingUserHistoryEntry,
  createRoostHistoryReplica,
  encryptedRoostReplicaDbName,
  getLoroSessionHistoryStreamId,
  parseHistoryWrite,
  resetRoostDeviceIdentityCacheForTests,
  roostReplicaDbName,
} from '../../../../packages/cloud-runtime/src/runtime/upstream-roost.js';
import { Identity, IndexedDbStorage, Store } from '@loro-dev/roost';
import { LodyHistory, toApplicationJson } from '@loro-dev/roost/lody-history';
import { ExplicitSync, logicalWorkScope } from '@loro-dev/roost/sync';
import {
  backwardHistoryPage,
  createMemoryLocalStorage,
  createRoostFrameProducer,
  decodeRoostStreamItems,
  encodeRoostStreamItems,
  streamOffset,
} from '../helpers.mjs';

const LSCE_UPDATE_BATCH_PREFIX = new Uint8Array([
  0x4c, 0x53, 0x43, 0x45, 2, 1, 0, 1, 0, 0, 3,
]);
const LSCE_AAD_DOMAIN = new TextEncoder().encode(
  'loro-streams-crdt-payload-protection/v2\0',
);
const SEALED_IDB_MAGIC = new Uint8Array([0x4c, 0x52, 0x49, 0x44, 0x42, 0x31]);

// Golden `roost` test vector from Lody `packages/e2ee-core/test/content-v1-vector.json`.
const CONTENT_V1_ROOST_VECTOR = {
  genesis: '1111111111111111111111111111111111111111111111111111111111111111',
  epochKey: '0707070707070707070707070707070707070707070707070707070707070707',
  orgEpoch: 16909060,
  docEpoch: 0,
  ownerDeviceId:
    'fd3131727696bb14b0d1873b4956f33d20afdc335692cc64e1f66cdf38ec5d3f',
  ownerSigningPublicKey:
    '045c1409c424d394be2e7696660bc00c92dcb24aebc103ef2382353412f95a579e761dad82362e6bec678fa93814eee6774146dbdaadb96d5e2739fc9bca621e94b5ac7c649f2f041ed337b30874b838a912f93fcbc1465b2800fa59c687a8d478',
  resource: 'roost:ws_01JTEST:sh:sess-01',
  purposeCode: 10,
  lscePrefix: '4c53434502010001000003',
  additionalData:
    '6c6f726f2d73747265616d732d637264742d7061796c6f61642d70726f74656374696f6e2f7632004c53434502010001000003',
  plaintext:
    '0000000d01726f6f73742d6974656d2d310000000d02726f6f73742d6974656d2d32',
  key: '349d20fb0f95841bcec6586af6e1cbf16057449746ea294c68713e37a51d1a95',
  headerPrefix:
    '01010203040000fd3131727696bb14b0d1873b4956f33d20afdc335692cc64e1f66cdf38ec5d3f',
  aad: '6c6f64792d636f6e74656e742d6161642d626f756e642f7631001111111111111111111111111111111111111111111111111111111111111111010203040000001b726f6f73743a77735f30314a544553543a73683a736573732d30310a00336c6f726f2d73747265616d732d637264742d7061796c6f61642d70726f74656374696f6e2f7632004c5343450201000100000301010203040000fd3131727696bb14b0d1873b4956f33d20afdc335692cc64e1f66cdf38ec5d3f',
  nonce: '414141414141414141414141414141414141414141414141',
  ciphertextAndTag:
    'e7554189bdd994aa41b4c0681390a1c44993f9f30287ea87e1457ea04560c9178aaddf8568e959017f80123a552ea778f101',
  signature:
    'a493e97dca2639f45204f6c52da28d8c1cba27ff5b8d244eecc61e2ccceba9d688c68012654f8cd8a4636cd7b86069627e00b8fc8932b94fa625dbde8ce5f6053bcf2019a1f352973826917d30f1db1608f15eb269c0f2647b6d584d77e1d746',
  frame:
    '01010203040000fd3131727696bb14b0d1873b4956f33d20afdc335692cc64e1f66cdf38ec5d3f414141414141414141414141414141414141414141414141e7554189bdd994aa41b4c0681390a1c44993f9f30287ea87e1457ea04560c9178aaddf8568e959017f80123a552ea778f101a493e97dca2639f45204f6c52da28d8c1cba27ff5b8d244eecc61e2ccceba9d688c68012654f8cd8a4636cd7b86069627e00b8fc8932b94fa625dbde8ce5f6053bcf2019a1f352973826917d30f1db1608f15eb269c0f2647b6d584d77e1d746',
};

function lsceUpdateBatchAad() {
  const aad = new Uint8Array(
    LSCE_AAD_DOMAIN.byteLength + LSCE_UPDATE_BATCH_PREFIX.byteLength,
  );
  aad.set(LSCE_AAD_DOMAIN, 0);
  aad.set(LSCE_UPDATE_BATCH_PREFIX, LSCE_AAD_DOMAIN.byteLength);
  return aad;
}

function withBrowserGlobals(fn) {
  return async () => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const prevLocalStorage = Object.getOwnPropertyDescriptor(
      globalThis,
      'localStorage',
    );
    const idb = new IDBFactory();
    const localStorage = createMemoryLocalStorage();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    Object.defineProperty(globalThis, 'localStorage', {
      configurable: true,
      value: localStorage,
    });
    resetMobileRoostDeviceSeedsForTests();
    resetRoostDeviceIdentityCacheForTests();
    try {
      await fn({ idb, localStorage });
    } finally {
      resetMobileRoostDeviceSeedsForTests();
      resetRoostDeviceIdentityCacheForTests();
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

function makeInMemoryE2eeCloud(accountId) {
  const workspaces = new Map();
  const pairingSessions = new Map();
  const cloudCalls = [];

  function makeDeviceBridge() {
    const kekBase64 = bytesToBase64(crypto.getRandomValues(new Uint8Array(32)));
    const slots = new Map();
    return {
      slots,
      async custody(params) {
        if (params.operation === 'getOrCreateKek') {
          return { ok: true, keyBase64: kekBase64 };
        }
        const key = `${params.accountId}:${params.workspaceId ?? ''}:${params.slot}`;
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
        if (params.operation === 'clearScope') {
          for (const k of [...slots.keys()]) {
            if (
              k.startsWith(`${params.accountId}:${params.workspaceId ?? ''}`)
            ) {
              slots.delete(k);
            }
          }
          return { ok: true };
        }
        return { ok: true };
      },
      async cloud(params) {
        cloudCalls.push(params.path);
        const upstream = await loadUpstreamE2ee();
        if (params.path === 'e2eeWorkspaces:create') {
          const wsId = `ws_e2ee_roost_${workspaces.size + 1}`;
          const genesisBytes = hexToBytes(params.args.genesisRecordHex);
          const genesisHash = bytesToHex(
            upstream.e2eeProtocol.hashRecordBytes(genesisBytes).toBytes(),
          );
          workspaces.set(wsId, {
            id: wsId,
            genesisHash,
            recordsHex: [params.args.genesisRecordHex],
            mailbox: [],
          });
          return { ok: true, value: { workspaceId: wsId } };
        }
        if (params.path === 'e2eeMembers:workspaces') {
          return {
            ok: true,
            value: [...workspaces.values()].map((w) => ({
              id: w.id,
              name: 'Encrypted Roost Vault',
              slug: w.id,
              contentMode: 'e2ee',
              contentModeVersion: 1,
              cryptoOrgId: w.id,
              genesisHash: w.genesisHash,
              role: 'owner',
              members: [],
            })),
          };
        }
        if (params.path === 'e2eeWorkspaces:history') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          const tipBytes = hexToBytes(w.recordsHex[w.recordsHex.length - 1]);
          const headHash = bytesToHex(
            upstream.e2eeProtocol.hashRecordBytes(tipBytes).toBytes(),
          );
          return {
            ok: true,
            value: {
              genesisHash: w.genesisHash,
              checkpoint: { headHash, length: w.recordsHex.length },
              recordsHex: [...w.recordsHex],
              nextCursor: null,
            },
          };
        }
        if (params.path === 'e2eeWorkspaces:appendRecord') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          w.recordsHex.push(params.args.recordHex);
          return { ok: true, value: { ok: true } };
        }
        if (params.path === 'e2eeAccountPairing:submit') {
          pairingSessions.set(params.args.lookupId, {
            requestId: `req-${params.args.lookupId.slice(0, 8)}`,
            status: 'pending',
            requestHex: params.args.requestHex,
            requestTagHex: params.args.requestTagHex,
            deviceName: params.args.deviceName,
            approvals: [],
          });
          return { ok: true, value: { status: 'pending' } };
        }
        if (params.path === 'e2eeAccountPairing:read') {
          const s = pairingSessions.get(params.args.lookupId);
          return { ok: true, value: s ?? null };
        }
        if (params.path === 'e2eeAccountPairing:publish') {
          const s = pairingSessions.get(params.args.lookupId);
          if (!s) return { ok: false, errorCode: 'not_found' };
          s.status = 'approved';
          s.approvals.push({
            approvalHex: params.args.approvalHex,
            approvalTagHex: params.args.approvalTagHex,
            invitations: params.args.invitations,
          });
          return { ok: true, value: { deliveredWorkspaces: [] } };
        }
        if (params.path === 'e2eeAccountPairing:claim') {
          const s = pairingSessions.get(params.args.lookupId);
          return { ok: true, value: s ?? null };
        }
        if (params.path === 'e2eeEpochStaging:stageGroup') {
          return { ok: true, value: { ok: true, group: params.args.group } };
        }
        if (params.path === 'e2eeEpochStaging:readGroup') {
          return { ok: true, value: null };
        }
        if (params.path === 'e2eeMailbox:put') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          const asHex = (v) => {
            if (typeof v === 'string') return v;
            if (v instanceof Uint8Array) return bytesToHex(v);
            if (v && typeof v.toBytes === 'function') {
              return bytesToHex(v.toBytes());
            }
            return '';
          };
          const inspected = upstream.e2eeProtocol.envelopeRouting(
            hexToBytes(params.args.frameHex),
          );
          let sender = '';
          let recipient = '';
          if (inspected._tag === 'Success') {
            sender = asHex(inspected.success.sender);
            recipient = asHex(inspected.success.recipient);
          }
          w.mailbox.push({
            id: params.args.id,
            sender,
            recipient,
            frameHex: params.args.frameHex,
          });
          return { ok: true, value: { ok: true } };
        }
        if (params.path === 'e2eeMailbox:fetch') {
          const w = workspaces.get(params.args.workspaceId);
          if (!w) return { ok: false, errorCode: 'not_found' };
          return {
            ok: true,
            value: {
              items: w.mailbox.map((m) => ({
                id: m.id,
                sender: m.sender,
                frameHex: m.frameHex,
              })),
            },
          };
        }
        if (params.path === 'e2eeWorkspaces:reportDeviceProfile') {
          return { ok: true, value: { ok: true } };
        }
        if (params.path === 'e2eeWorkspaces:reportEpochInstallation') {
          return { ok: true, value: { ok: true } };
        }
        return { ok: false, errorCode: `unhandled_${params.path}` };
      },
      emitState() {},
    };
  }

  return { workspaces, cloudCalls, makeDeviceBridge, accountId };
}

async function createPairedWorkspacePair(accountId = 'k97a1b2c3d4e501') {
  const env = makeInMemoryE2eeCloud(accountId);
  const bridgeA = env.makeDeviceBridge();
  const sessionA = new E2eeSessionController(bridgeA);
  const onboardingA = createE2eeOnboardingController({
    bridge: bridgeA,
    session: sessionA,
    getAccountId: () => accountId,
  });
  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Encrypted Roost Vault',
    recoveryPassword: 'strong-passphrase-123',
  });
  assert.ok(created.workspaceId);
  assert.equal(sessionA.getStatus(created.workspaceId).state, 'unlocked');

  const bridgeB = env.makeDeviceBridge();
  const sessionB = new E2eeSessionController(bridgeB);
  const onboardingB = createE2eeOnboardingController({
    bridge: bridgeB,
    session: sessionB,
    getAccountId: () => accountId,
  });
  const reqStart = await onboardingB.handlers.e2eePairStart({
    mode: 'requester',
    deviceLabel: 'Peer Device B',
  });
  assert.equal(reqStart.status, 'awaiting_approval');
  const appStart = await onboardingA.handlers.e2eePairStart({
    mode: 'approver',
    workspaceId: created.workspaceId,
    pairingCode: reqStart.pairingCode,
  });
  assert.equal(appStart.status, 'request_received');
  const approved = await onboardingA.handlers.e2eePairApprove({
    pairingSessionId: appStart.pairingSessionId,
    workspaceId: created.workspaceId,
    approve: true,
  });
  assert.equal(approved.ok, true);
  const polled = await onboardingB.handlers.e2eePairPoll({
    pairingSessionId: reqStart.pairingSessionId,
    workspaceId: created.workspaceId,
  });
  assert.equal(polled.status, 'completed');
  assert.equal(sessionB.getStatus(created.workspaceId).state, 'unlocked');

  return {
    env,
    accountId,
    workspaceId: created.workspaceId,
    genesisHash: sessionA.pinnedGenesisHash(created.workspaceId),
    bridgeA,
    sessionA,
    bridgeB,
    sessionB,
  };
}

/**
 * Real local `node:http` Loro Streams server supporting scoped buckets, HEAD/PUT/POST,
 * forward + backward (`direction=backward`) GET reads, and SSE live notifications
 * while recording every raw wire frame and requested URL.
 */
async function startLocalStreamsHttpServer() {
  const streams = new Map(); // `${bucketId}\0${streamId}` -> { chunks: Array<{ start, end, body }>, totalBytes, sseRes: Set<http.ServerResponse> }
  const requestedPaths = [];
  const postedWireBodies = [];

  const parseOffset = (raw) => {
    if (!raw || raw === '-1' || raw === '0') return 0;
    const n = Number.parseInt(raw, 10);
    return Number.isFinite(n) && n >= 0 ? n : 0;
  };
  const readBody = (req) =>
    new Promise((resolve, reject) => {
      const parts = [];
      req.on('data', (chunk) => parts.push(chunk));
      req.on('end', () => resolve(new Uint8Array(Buffer.concat(parts))));
      req.on('error', reject);
    });

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url ?? '/', 'http://127.0.0.1');
      requestedPaths.push({ method: req.method, pathname: url.pathname });
      const match = /^\/ds\/([^/]+)\/(.+)$/.exec(url.pathname);
      if (!match) {
        res.writeHead(404);
        res.end();
        return;
      }
      const bucketId = decodeURIComponent(match[1]);
      let rawStreamPath = match[2];
      let isBootstrap = url.searchParams.get('bootstrap') === 'true';
      if (rawStreamPath.endsWith('/bootstrap')) {
        rawStreamPath = rawStreamPath.slice(0, -'/bootstrap'.length);
        isBootstrap = true;
      }
      const streamId = decodeURIComponent(rawStreamPath);
      const key = `${bucketId}\0${streamId}`;
      const existing = streams.get(key);

      if (req.method === 'HEAD') {
        if (!existing) {
          res.writeHead(404);
          res.end();
          return;
        }
        res.writeHead(200, {
          'content-type': 'application/octet-stream',
          'stream-next-offset': streamOffset(existing.totalBytes),
        });
        res.end();
        return;
      }

      if (req.method === 'PUT') {
        if (!existing) {
          streams.set(key, {
            chunks: [],
            totalBytes: 0,
            sseRes: new Set(),
          });
          res.writeHead(201, {
            'stream-next-offset': streamOffset(0),
          });
          res.end();
          return;
        }
        res.writeHead(200, {
          'stream-next-offset': streamOffset(existing.totalBytes),
        });
        res.end();
        return;
      }

      if (req.method === 'POST') {
        const body = await readBody(req);
        let entry = streams.get(key);
        if (!entry) {
          entry = { chunks: [], totalBytes: 0, sseRes: new Set() };
          streams.set(key, entry);
        }
        const start = entry.totalBytes;
        entry.totalBytes += body.byteLength;
        entry.chunks.push({ start, end: entry.totalBytes, body });
        postedWireBodies.push({ bucketId, streamId, body });
        const nextOffset = streamOffset(entry.totalBytes);
        for (const clientRes of [...entry.sseRes]) {
          if (clientRes.writableEnded) {
            entry.sseRes.delete(clientRes);
            continue;
          }
          clientRes.write(
            `event: data\ndata: ${Buffer.from(body).toString('base64')}\n\nevent: control\ndata: ${JSON.stringify({ streamNextOffset: nextOffset, upToDate: true })}\n\n`,
          );
        }
        res.writeHead(204, {
          'stream-prev-offset': streamOffset(start),
          'stream-next-offset': nextOffset,
        });
        res.end();
        return;
      }

      if (req.method === 'GET') {
        if (isBootstrap) {
          const boundary = 'lodytestbootstrap';
          const parts = [];
          parts.push(
            Buffer.from(
              `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n\r\n`,
            ),
          );
          if (existing) {
            for (const chunk of existing.chunks) {
              parts.push(
                Buffer.concat([
                  Buffer.from(
                    `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
                  ),
                  Buffer.from(chunk.body),
                  Buffer.from('\r\n'),
                ]),
              );
            }
          }
          parts.push(Buffer.from(`--${boundary}--\r\n`));
          const total = existing ? existing.totalBytes : 0;
          res.writeHead(200, {
            'content-type': `multipart/mixed; boundary=${boundary}`,
            'stream-snapshot-offset': '-1',
            'stream-next-offset': streamOffset(total),
            'stream-up-to-date': 'true',
          });
          res.end(Buffer.concat(parts));
          return;
        }
        if (!existing) {
          res.writeHead(404);
          res.end();
          return;
        }
        if (url.searchParams.get('direction') === 'backward') {
          const beforeParam = url.searchParams.get('before');
          const before =
            beforeParam !== null
              ? parseOffset(beforeParam)
              : existing.totalBytes;
          let target;
          for (let i = existing.chunks.length - 1; i >= 0; i -= 1) {
            if (existing.chunks[i].end <= before) {
              target = existing.chunks[i];
              break;
            }
          }
          const pageResp = target
            ? backwardHistoryPage([target.body], {
                prevOffset: target.start,
                endOffset: target.end,
                atStart: target.start === 0,
              })
            : backwardHistoryPage([], {
                prevOffset: 0,
                endOffset: 0,
                atStart: true,
              });
          const pageBytes = new Uint8Array(await pageResp.arrayBuffer());
          const headers = {};
          pageResp.headers.forEach((v, k) => {
            headers[k] = v;
          });
          res.writeHead(200, headers);
          res.end(Buffer.from(pageBytes));
          return;
        }

        if (url.searchParams.get('live') === 'sse') {
          const offsetParam = url.searchParams.get('offset');
          const startOffset =
            offsetParam && offsetParam !== 'now' && offsetParam !== '-1'
              ? parseOffset(offsetParam)
              : existing.totalBytes;
          res.writeHead(200, {
            'content-type': 'text/event-stream',
            'stream-sse-data-encoding': 'base64',
            connection: 'close',
          });
          if (offsetParam && offsetParam !== 'now') {
            for (const chunk of existing.chunks) {
              if (chunk.start >= startOffset) {
                res.write(
                  `event: data\ndata: ${Buffer.from(chunk.body).toString('base64')}\n\n`,
                );
              }
            }
          }
          res.write(
            `event: control\ndata: ${JSON.stringify({ streamNextOffset: streamOffset(existing.totalBytes), upToDate: true })}\n\n`,
          );
          existing.sseRes.add(res);
          req.once('close', () => {
            existing.sseRes.delete(res);
          });
          return;
        }

        const offsetParam = url.searchParams.get('offset');
        const startOffset =
          offsetParam === 'now'
            ? existing.totalBytes
            : parseOffset(offsetParam);
        const selected = existing.chunks.filter((c) => c.start >= startOffset);
        const bytes = Buffer.concat(selected.map((c) => Buffer.from(c.body)));
        res.writeHead(200, {
          'content-type': 'application/octet-stream',
          'stream-next-offset': streamOffset(existing.totalBytes),
          'stream-up-to-date': 'true',
        });
        res.end(bytes);
        return;
      }

      res.writeHead(405);
      res.end();
    } catch (error) {
      res.writeHead(500);
      res.end(String(error));
    }
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  const baseUrl = `http://127.0.0.1:${address.port}`;
  const seedRawChunk = (bucketId, streamId, body) => {
    const key = `${bucketId}\0${streamId}`;
    let entry = streams.get(key);
    if (!entry) {
      entry = { chunks: [], totalBytes: 0, sseRes: new Set() };
      streams.set(key, entry);
    }
    const copy = new Uint8Array(body);
    const start = entry.totalBytes;
    entry.totalBytes += copy.byteLength;
    entry.chunks.push({ start, end: entry.totalBytes, body: copy });
    const nextOffset = streamOffset(entry.totalBytes);
    for (const clientRes of [...entry.sseRes]) {
      if (clientRes.writableEnded) {
        entry.sseRes.delete(clientRes);
        continue;
      }
      clientRes.write(
        `event: data\ndata: ${Buffer.from(copy).toString('base64')}\n\nevent: control\ndata: ${JSON.stringify({ streamNextOffset: nextOffset, upToDate: true })}\n\n`,
      );
    }
  };
  return {
    baseUrl,
    requestedPaths,
    postedWireBodies,
    seedRawChunk,
    close: () =>
      new Promise((resolve) => {
        for (const entry of streams.values()) {
          for (const clientRes of [...entry.sseRes]) {
            entry.sseRes.delete(clientRes);
            try {
              clientRes.end();
            } catch {}
          }
        }
        server.closeAllConnections?.();
        server.close(() => resolve());
      }),
  };
}

function readAllRawIdbRows(idb, dbName) {
  return new Promise((resolve, reject) => {
    const req = idb.open(dbName, 2);
    req.onupgradeneeded = () => {
      if (!req.result.objectStoreNames.contains('kv')) {
        req.result.createObjectStore('kv');
      }
    };
    req.onerror = () => reject(req.error);
    req.onsuccess = () => {
      const db = req.result;
      const tx = db.transaction('kv', 'readonly');
      const store = tx.objectStore('kv');
      const rows = [];
      const cursorReq = store.openCursor();
      cursorReq.onerror = () => {
        db.close();
        reject(cursorReq.error);
      };
      cursorReq.onsuccess = () => {
        const cursor = cursorReq.result;
        if (!cursor) {
          db.close();
          resolve(rows);
          return;
        }
        rows.push({
          key: cursor.key,
          value: new Uint8Array(cursor.value),
        });
        cursor.continue();
      };
    };
  });
}

function overwriteRawIdbRow(idb, dbName, key, rawBytes) {
  return new Promise((resolve, reject) => {
    const req = idb.open(dbName, 2);
    req.onerror = () => reject(req.error);
    req.onsuccess = () => {
      const db = req.result;
      const tx = db.transaction('kv', 'readwrite');
      tx.objectStore('kv').put(rawBytes.slice().buffer, key);
      tx.oncomplete = () => {
        db.close();
        resolve();
      };
      tx.onabort = () => {
        db.close();
        reject(tx.error ?? new Error('aborted'));
      };
    };
  });
}

function containsAsciiBytes(haystack, needle) {
  const needleBytes = new TextEncoder().encode(needle);
  if (needleBytes.length === 0 || haystack.length < needleBytes.length) {
    return false;
  }
  outer: for (let i = 0; i <= haystack.length - needleBytes.length; i += 1) {
    for (let j = 0; j < needleBytes.length; j += 1) {
      if (haystack[i + j] !== needleBytes[j]) continue outer;
    }
    return true;
  }
  return false;
}

async function waitUntil(check, timeoutMs = 15_000, describe) {
  const deadline = Date.now() + Math.max(timeoutMs, 15_000);
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() >= deadline) {
      const detail = describe ? `: ${await describe()}` : '';
      throw new Error(`Timed out waiting for expected Roost state${detail}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 15));
  }
}

// ---------------------------------------------------------------------------
// Category 1: Golden `content-v1-vector.json` (`roost`) byte parity & provider
// ---------------------------------------------------------------------------

test('Category 1: content-v1 golden roost vector parity and createRoostPayloadProtectionProvider invariants', async () => {
  const upstream = await loadUpstreamE2ee();

  // 1a. Verify byte-for-byte parity with upstream `content-v1-vector.json` roost vector:
  // header inspection, purpose 10 (`roost-update`), derived 32-byte key, 51-byte envelope_aad,
  // and AEAD decryption.
  const vectorFrame = hexToBytes(CONTENT_V1_ROOST_VECTOR.frame);
  const inspected = upstream.e2eeProtocol.inspectContentFrame(
    vectorFrame,
    'roost-update',
  );
  assert.equal(inspected._tag, 'Success');
  assert.equal(
    Number(inspected.success.epoch),
    CONTENT_V1_ROOST_VECTOR.orgEpoch,
  );
  assert.equal(
    String(inspected.success.signerDeviceId).toLowerCase(),
    CONTENT_V1_ROOST_VECTOR.ownerDeviceId,
  );
  assert.deepEqual(
    hexToBytes(CONTENT_V1_ROOST_VECTOR.additionalData),
    lsceUpdateBatchAad(),
    '51-byte LSCE v2 update_batch AAD must match upstream vector byte-for-byte',
  );

  const epochKeyRes = upstream.e2eeProtocol.Bytes.epochKey(
    hexToBytes(CONTENT_V1_ROOST_VECTOR.epochKey),
  );
  assert.equal(epochKeyRes._tag, 'Success');
  const docKeyRes = upstream.e2eeProtocol.deriveDocumentKey(
    {
      genesis: CONTENT_V1_ROOST_VECTOR.genesis,
      epoch: CONTENT_V1_ROOST_VECTOR.orgEpoch,
      resource: CONTENT_V1_ROOST_VECTOR.resource,
    },
    epochKeyRes.success,
  );
  assert.equal(docKeyRes._tag, 'Success');
  try {
    const expectedKey = hexToBytes(CONTENT_V1_ROOST_VECTOR.key);
    const decrypted = xchacha20poly1305(
      expectedKey,
      hexToBytes(CONTENT_V1_ROOST_VECTOR.nonce),
      hexToBytes(CONTENT_V1_ROOST_VECTOR.aad),
    ).decrypt(hexToBytes(CONTENT_V1_ROOST_VECTOR.ciphertextAndTag));
    assert.equal(
      bytesToHex(decrypted),
      CONTENT_V1_ROOST_VECTOR.plaintext,
      'XChaCha20-Poly1305 decryption of golden roost frame must match exact plaintext',
    );
  } finally {
    upstream.e2eeProtocol.disposeDocumentKey(docKeyRes.success);
  }

  // 1b. Live provider seal/open cross-device interop + strict rejections.
  const { workspaceId, sessionA, sessionB } = await createPairedWorkspacePair();
  const sessionId = 'sess-golden-01';
  const providerA = createRoostPayloadProtectionProvider(
    sessionA,
    workspaceId,
    sessionId,
  );
  const providerB = createRoostPayloadProtectionProvider(
    sessionB,
    workspaceId,
    sessionId,
  );

  const clearBatch = encodeRoostStreamItems([
    new TextEncoder().encode('roost-item-1'),
    new TextEncoder().encode('roost-item-2'),
  ]);
  const updateContext = {
    protocol: 'loro-streams-crdt-payload-protection',
    version: 2,
    kind: 'update_batch',
  };
  const sealed = await providerA.seal({
    plaintext: clearBatch,
    context: updateContext,
    additionalData: (header) => {
      assert.deepEqual(header, Uint8Array.of(3));
      return lsceUpdateBatchAad();
    },
  });
  assert.deepEqual(sealed.header, Uint8Array.of(3));

  const inspectedLive = upstream.e2eeProtocol.inspectContentFrame(
    sealed.sealed,
    'roost-update',
  );
  assert.equal(inspectedLive._tag, 'Success');

  // Opening a roost-update frame with a Loro doc-update binding (purpose 1 vs 10) must fail closed!
  const { createStreamsBindingProvider } =
    await import('../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts');
  const wrongModelProvider = createStreamsBindingProvider(
    sessionB,
    workspaceId,
    {
      resource: `roost:${getLoroSessionHistoryStreamId(workspaceId, sessionId)}`,
      model: 'loro',
    },
  );
  await assert.rejects(() =>
    wrongModelProvider.open({
      sealed: sealed.sealed,
      header: sealed.header,
      context: updateContext,
      additionalData: lsceUpdateBatchAad(),
    }),
  );

  const opened = await providerB.open({
    sealed: sealed.sealed,
    header: sealed.header,
    context: updateContext,
    additionalData: lsceUpdateBatchAad(),
  });
  assert.deepEqual(opened, clearBatch);

  // Reject snapshot context on seal and open, and header [4] on open.
  const snapshotContext = {
    protocol: 'loro-streams-crdt-payload-protection',
    version: 2,
    kind: 'snapshot',
    continuationOffset: '0000000000000000',
  };
  await assert.rejects(
    () =>
      providerA.seal({
        plaintext: clearBatch,
        context: snapshotContext,
        additionalData: () => lsceUpdateBatchAad(),
      }),
    (err) => err?.code === 'wrong_payload_kind',
  );
  await assert.rejects(
    () =>
      providerB.open({
        sealed: sealed.sealed,
        header: Uint8Array.of(4),
        context: snapshotContext,
        additionalData: lsceUpdateBatchAad(),
      }),
    (err) => err?.code === 'wrong_payload_kind',
  );
  await assert.rejects(
    () =>
      providerB.open({
        sealed: sealed.sealed,
        header: Uint8Array.of(4),
        context: updateContext,
        additionalData: lsceUpdateBatchAad(),
      }),
    (err) => err?.code === 'wrong_payload_kind',
  );

  // Reject wrong-resource binding (different sessionId).
  const wrongSessionProvider = createRoostPayloadProtectionProvider(
    sessionB,
    workspaceId,
    'sess-other-02',
  );
  await assert.rejects(() =>
    wrongSessionProvider.open({
      sealed: sealed.sealed,
      header: sealed.header,
      context: updateContext,
      additionalData: lsceUpdateBatchAad(),
    }),
  );

  // Reject tampered 51-byte envelope AAD.
  const tamperedAad = lsceUpdateBatchAad();
  tamperedAad[tamperedAad.length - 1] ^= 0x01;
  await assert.rejects(() =>
    providerB.open({
      sealed: sealed.sealed,
      header: sealed.header,
      context: updateContext,
      additionalData: tamperedAad,
    }),
  );

  // Reject invalid session IDs.
  for (const badId of ['', '  ', ' bad ', 'a:b', '../escape']) {
    assert.throws(
      () => createRoostPayloadProtectionProvider(sessionA, workspaceId, badId),
      (err) => err?.code === 'invalid_roost_session_id',
    );
  }
});

// ---------------------------------------------------------------------------
// Category 2: Real local HTTP Streams bidirectional interop + signed intents
// ---------------------------------------------------------------------------

test(
  'Category 2: bidirectional encrypted Roost interop over local HTTP Streams (turns, steer, permissions, notices, lookupUserTurnById)',
  withBrowserGlobals(async ({ idb }) => {
    const server = await startLocalStreamsHttpServer();
    let workspaceId = '';
    const controllerA = new AbortController();
    let iosHistory;
    let peerReplica;
    try {
      const pair = await createPairedWorkspacePair('k97a1b2c3d4e502');
      workspaceId = pair.workspaceId;
      const { accountId, sessionA, sessionB } = pair;
      const sessionId = 'sess-bidi-01';
      const bucketId = 'lody-ec';
      const machineId = 'machine-peer-1';
      const upstream = await loadUpstreamE2ee();

      const grant = async () => ({
        token: 'jwt-bidi-e2ee',
        gatewayBaseUrl: server.baseUrl,
        bucketId,
        encrypted: true,
      });

      iosHistory = createUpstreamRoostHistory({
        accountId,
        workspaceId,
        sessionId,
        getGrant: grant,
        signal: controllerA.signal,
        encrypted: true,
        e2eeSession: sessionA,
        webSocketEnabled: false,
        deviceSeed: new Uint8Array(32).fill(0x21),
      });

      const peerProvider = createRoostPayloadProtectionProvider(
        sessionB,
        workspaceId,
        sessionId,
      );
      peerReplica = createRoostHistoryReplica({
        accountId: 'peer-cli',
        workspaceId,
        sessionId,
        dbName: encryptedRoostReplicaDbName(`peer:${workspaceId}:${sessionId}`),
        resolveBucketId: () => bucketId,
        resolveStreamsTransport: async () => ({
          token: 'jwt-peer-e2ee',
          gatewayBaseUrl: server.baseUrl,
          bucketId,
        }),
        e2ee: {
          provider: peerProvider,
          readPolicy: 'encrypted-only',
          writePolicy: 'encrypt',
        },
        webSocketEnabled: false,
        deviceSeed: new Uint8Array(32).fill(0x42),
        disableWebLocks: true,
      });
      const turnSecret = 'CANARY_SECRET_TURN_TEXT_98765';
      const steerSecret = 'CANARY_STEER_SECRET_43210';
      const permSecret = 'CANARY_PERM_SECRET_55555';
      const noticeSecret = 'CANARY_NOTICE_SECRET_77777';

      // 1. iOS writes signed kind=1 user turn.
      const userTurnId = crypto.randomUUID();
      const timestamp = new Date().toISOString();
      const inputConfig = {
        prompt: turnSecret,
        inputBlocks: [{ type: 'text', text: turnSecret }],
        cliType: 'codex',
        agentType: 'codex',
      };
      const turnDigest = await computeTurnExecutionDigest({ inputConfig });
      const turnIntent = await signWorkspaceExecutionIntent(sessionA, {
        workspaceId,
        targetMachineId: machineId,
        scope: sessionId,
        messageId: userTurnId,
        contentDigest: turnDigest,
        kind: 1,
      });
      assert.equal(turnIntent.length, 227);
      const prepared = buildPendingUserHistoryEntry({
        userId: accountId,
        inputBlocks: inputConfig.inputBlocks,
        timestamp,
        status: 'pending',
        inputConfig,
      });
      const entry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...prepared,
        id: userTurnId,
        e2eeIntent: turnIntent,
      });
      const accepted = await iosHistory.acceptUserTurn(entry);
      const acked = await accepted.waitForUploadAck(5_000, controllerA.signal);
      assert.equal(acked, true);

      // Verify lookupUserTurnById returns confirmed for uploaded turn and unobserved for unknown.
      const found = await iosHistory.lookupUserTurnById(userTurnId);
      assert.equal(found.status, 'confirmed');
      assert.equal(found.turn.id, userTurnId);
      assert.equal(found.turn.e2eeIntent, turnIntent);
      const missing = await iosHistory.lookupUserTurnById('nonexistent-turn');
      assert.equal(missing.status, 'unobserved');

      // Peer replica syncs and verifies signed kind=1 turn cryptographically!
      peerReplica.refresh();
      const peerTurns1 = await waitUntil(async () => {
        const snap = await peerReplica.readPublishedSnapshot();
        return snap.some((t) => t.id === userTurnId) ? snap : null;
      });
      const peerUserTurn = peerTurns1.find((t) => t.id === userTurnId);
      assert.equal(peerUserTurn.e2eeIntent, turnIntent);
      const decodedTurnIntent =
        upstream.e2eeExecutionIntent.decodeE2eeIntentRecord(turnIntent);
      assert.ok(decodedTurnIntent);
      assert.equal(decodedTurnIntent.kind, 1);
      const matA = sessionA.requireUnlocked(workspaceId);
      const keySetA = upstream.e2eeProtocol.deriveDeviceKeySet({
        signatureSeed: matA.seeds.signatureSeed,
        encryptionSeed: matA.seeds.encryptionSeed,
        transportSeed: matA.seeds.transportSeed,
      });
      assert.equal(keySetA._tag, 'Success');
      const verifiedTurnIntent = upstream.e2eeProtocol.verifyExecutionIntent(
        {
          kind: decodedTurnIntent.kind,
          genesis: upstream.e2eeProtocol.Bytes.genesisHash(
            hexToBytes(matA.genesisHash),
          ).success,
          workspaceId,
          targetMachineId: machineId,
          scope: sessionId,
          messageId: userTurnId,
          contentDigest: hexToBytes(turnDigest),
          ledgerPosition: decodedTurnIntent.ledgerPosition,
          ledgerHead: upstream.e2eeProtocol.Bytes.recordHash(
            decodedTurnIntent.ledgerHead,
          ).success,
        },
        keySetA.success.bundle.signingPublicKey,
        decodedTurnIntent.signature,
      );
      assert.equal(verifiedTurnIntent._tag, 'Success');
      assert.notEqual(verifiedTurnIntent.success, false);

      // 2. Steer / queued promotion turn (status: 'pending_apply', signed kind=1).
      const steerTurnId = crypto.randomUUID();
      const steerConfig = {
        prompt: steerSecret,
        inputBlocks: [{ type: 'text', text: steerSecret }],
        cliType: 'codex',
        agentType: 'codex',
      };
      const steerDigest = await computeTurnExecutionDigest({
        inputConfig: steerConfig,
      });
      const steerIntent = await signWorkspaceExecutionIntent(sessionA, {
        workspaceId,
        targetMachineId: machineId,
        scope: sessionId,
        messageId: steerTurnId,
        contentDigest: steerDigest,
        kind: 1,
      });
      const steerEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: steerConfig.inputBlocks,
          timestamp: new Date().toISOString(),
          status: 'pending_apply',
          inputConfig: steerConfig,
        }),
        id: steerTurnId,
        e2eeIntent: steerIntent,
      });
      const steerAccepted = await iosHistory.acceptUserTurn(steerEntry);
      assert.equal(
        await steerAccepted.waitForUploadAck(5_000, controllerA.signal),
        true,
      );
      peerReplica.refresh();
      const peerSteerRow = await waitUntil(async () => {
        const snap = await peerReplica.readPublishedSnapshot();
        return snap.find((t) => t.id === steerTurnId) ?? null;
      });
      assert.equal(peerSteerRow.status, 'pending_apply');
      assert.equal(peerSteerRow.e2eeIntent, steerIntent);

      // 3. Peer CLI daemon appends an encrypted assistant turn (tool_call + permissionRequest)
      // and a system proposal turn (`agent_role_proposal`) over real HTTP Streams!
      const assistantTurnId = crypto.randomUUID();
      const systemProposalTurnId = crypto.randomUUID();
      const requestId = 'perm-req-01';
      const streamId = getLoroSessionHistoryStreamId(workspaceId, sessionId);
      const cliProducer = await createRoostFrameProducer(
        workspaceId,
        sessionId,
        0x61,
        {
          dbName: encryptedRoostReplicaDbName(
            `cli-prod:${workspaceId}:${sessionId}`,
          ),
        },
      );
      const assistantToolCall = {
        type: 'tool_call',
        toolCallId: 'tc-1',
        title: `Run shell ${permSecret}`,
        permissionRequest: {
          requestId,
          options: [
            {
              optionId: 'allow-once',
              name: 'Allow',
              kind: 'allow_once',
            },
          ],
        },
      };
      try {
        const assistantItems = await cliProducer.acceptTurn({
          id: assistantTurnId,
          role: 'assistant',
          userTurnId,
          timestamp: new Date().toISOString(),
          items: [assistantToolCall],
        });
        const systemItems = await cliProducer.acceptTurn({
          id: systemProposalTurnId,
          role: 'system',
          timestamp: new Date().toISOString(),
          items: [
            {
              type: 'system_notice',
              name: 'agent_role_proposal',
              meta: {
                role: { id: 'role-1', name: noticeSecret },
              },
            },
          ],
        });
        const daemonItems = [...assistantItems, ...systemItems];
        const sealedDaemon = await peerProvider.seal({
          plaintext: encodeRoostStreamItems(daemonItems),
          context: {
            protocol: 'loro-streams-crdt-payload-protection',
            version: 2,
            kind: 'update_batch',
          },
          additionalData: () => lsceUpdateBatchAad(),
        });
        const lsceEnvelope = new Uint8Array(
          LSCE_UPDATE_BATCH_PREFIX.byteLength + sealedDaemon.sealed.byteLength,
        );
        lsceEnvelope.set(LSCE_UPDATE_BATCH_PREFIX, 0);
        lsceEnvelope.set(
          sealedDaemon.sealed,
          LSCE_UPDATE_BATCH_PREFIX.byteLength,
        );
        const postRes = await fetch(
          `${server.baseUrl}/ds/${encodeURIComponent(bucketId)}/${encodeURIComponent(streamId)}`,
          {
            method: 'POST',
            headers: {
              'content-type': 'application/octet-stream',
              authorization: 'Bearer jwt-peer-e2ee',
            },
            body: encodeRoostStreamItems([lsceEnvelope]),
          },
        );
        assert.equal(postRes.status, 204);
      } finally {
        await cliProducer.close();
      }

      // iOS receives both assistant & system turns via live sync.
      iosHistory.wake();
      await waitUntil(async () => {
        const w = await iosHistory.latest();
        return (
          w.turns.some((t) => t.id === assistantTurnId) &&
          w.turns.some((t) => t.id === systemProposalTurnId)
        );
      });

      // 4. iOS sends signed kind=4 permission outcome via respondPermission (unsigned fails closed!).
      const baseOutcome = {
        outcome: 'selected',
        optionId: 'allow-once',
      };
      await assert.rejects(
        () =>
          iosHistory.respondPermission(requestId, baseOutcome, {
            turnId: assistantTurnId,
          }),
        /e2eeIntent/,
      );
      const permSubject = await computePermissionResponseSubject({
        targetMachineId: machineId,
        sessionId,
        requestId,
        outcome: baseOutcome,
        toolCall: assistantToolCall,
      });
      const permIntent = await signWorkspaceExecutionIntent(sessionA, {
        workspaceId,
        targetMachineId: permSubject.targetMachineId,
        scope: permSubject.scope,
        messageId: permSubject.messageId,
        contentDigest: permSubject.contentDigest,
        kind: 4,
      });
      const postedBeforePerm = server.postedWireBodies.length;
      const permAccepted = await iosHistory.respondPermission(
        requestId,
        { ...baseOutcome, e2eeIntent: permIntent },
        { turnId: assistantTurnId },
      );
      assert.equal(permAccepted, true);
      assert.equal(
        await iosHistory.waitForUploadAck(5_000, controllerA.signal),
        true,
      );
      // Confirm iOS projects its own signed optimistic permission outcome immediately.
      const iosPermTurn = (await iosHistory.readTurn(assistantTurnId)).turn;
      assert.equal(
        iosPermTurn.items[0].permissionRequest.outcome.optionId,
        'allow-once',
      );
      assert.equal(
        iosPermTurn.items[0].permissionRequest.outcome.e2eeIntent,
        permIntent,
      );

      // Confirm CLI daemon decrypts POST #4 from the encrypted stream via peerProvider,
      // reads the permission_response from LodyHistory, and cryptographically verifies kind=4 e2eeIntent!
      assert.ok(server.postedWireBodies.length > postedBeforePerm);
      const cliPermStorage = await IndexedDbStorage.open(
        encryptedRoostReplicaDbName(`cli-perm:${workspaceId}:${sessionId}`),
      );
      const cliPermStore = new Store(cliPermStorage, () => true, {
        clock: () => BigInt(Date.now()),
        randomBytes: () => crypto.getRandomValues(new Uint8Array(16)),
      });
      try {
        const cliStream = cliPermStore.stream(streamId);
        const cliSync = new ExplicitSync(cliPermStorage);
        const cliScope = logicalWorkScope(
          new Uint8Array(16).fill(0x62),
          streamId,
        );
        const cliHistory = new LodyHistory(
          cliStream,
          Identity.fromLegacySeed(new Uint8Array(32).fill(0x62)),
        );
        for (const posted of server.postedWireBodies) {
          const outerEnvelopes = decodeRoostStreamItems(posted.body);
          for (const envelope of outerEnvelopes) {
            const openedBatch = await peerProvider.open({
              sealed: envelope.subarray(LSCE_UPDATE_BATCH_PREFIX.byteLength),
              header: Uint8Array.of(3),
              context: {
                protocol: 'loro-streams-crdt-payload-protection',
                version: 2,
                kind: 'update_batch',
              },
              additionalData: lsceUpdateBatchAad(),
            });
            await cliSync.importRemoteBatch(
              cliStream,
              cliScope,
              decodeRoostStreamItems(openedBatch),
            );
          }
        }
        await cliHistory.catchUpIndex();
        const responses = await cliHistory.listPermissionResponses(requestId);
        assert.equal(responses.length, 1);
        const cliRespContent = toApplicationJson(responses[0].content);
        assert.equal(cliRespContent.assistantBusinessId, assistantTurnId);
        assert.equal(cliRespContent.outcome.optionId, 'allow-once');
        assert.equal(cliRespContent.outcome.e2eeIntent, permIntent);
      } finally {
        await cliPermStore.close();
        await cliPermStorage.close();
      }
      const decodedPermIntent =
        upstream.e2eeExecutionIntent.decodeE2eeIntentRecord(permIntent);
      assert.ok(decodedPermIntent);
      assert.equal(decodedPermIntent.kind, 4);
      const verifiedPermIntent = upstream.e2eeProtocol.verifyExecutionIntent(
        {
          kind: decodedPermIntent.kind,
          genesis: upstream.e2eeProtocol.Bytes.genesisHash(
            hexToBytes(matA.genesisHash),
          ).success,
          workspaceId,
          targetMachineId: permSubject.targetMachineId,
          scope: permSubject.scope,
          messageId: permSubject.messageId,
          contentDigest: hexToBytes(permSubject.contentDigest),
          ledgerPosition: decodedPermIntent.ledgerPosition,
          ledgerHead: upstream.e2eeProtocol.Bytes.recordHash(
            decodedPermIntent.ledgerHead,
          ).success,
        },
        keySetA.success.bundle.signingPublicKey,
        decodedPermIntent.signature,
      );
      assert.equal(verifiedPermIntent._tag, 'Success');
      assert.notEqual(verifiedPermIntent.success, false);

      // 5. iOS updates system_notice meta via writeNoticeState; tampering immutable fields fails closed.
      const currentSystem = (await iosHistory.readTurn(systemProposalTurnId))
        .turn;
      await iosHistory.writeNoticeState(
        systemProposalTurnId,
        {
          ...currentSystem,
          items: [
            {
              ...currentSystem.items[0],
              meta: {
                ...currentSystem.items[0].meta,
                outcome: 'saved',
              },
            },
          ],
        },
        'notice-accept-1',
      );
      peerReplica.refresh();
      await waitUntil(async () => {
        const snap = await peerReplica.readPublishedSnapshot();
        const turn = snap.find((t) => t.id === systemProposalTurnId);
        return turn?.items?.[0]?.meta?.outcome === 'saved';
      });

      // Attempt to tamper with immutable userTurn e2eeIntent via writeNoticeState -> must refuse!
      const currentUser = (await iosHistory.readTurn(userTurnId)).turn;
      await assert.rejects(() =>
        iosHistory.writeNoticeState(
          userTurnId,
          { ...currentUser, e2eeIntent: 'tampered-intent' },
          'notice-tamper',
        ),
      );

      // 6. Wire inspection: scoped bucket only, LSCE v2 header [3], zero plaintext leakage!
      const expectedPath = `/ds/${encodeURIComponent(bucketId)}/${encodeURIComponent(getLoroSessionHistoryStreamId(workspaceId, sessionId))}`;
      assert.ok(server.requestedPaths.length > 0);
      for (const req of server.requestedPaths) {
        assert.equal(
          req.pathname.startsWith(`/ds/${LORO_STREAMS_BUCKET_ID}/`),
          false,
          `encrypted Roost must never hit plaintext bucket: ${req.pathname}`,
        );
        assert.equal(req.pathname, expectedPath);
      }
      assert.ok(server.postedWireBodies.length >= 4);
      for (const posted of server.postedWireBodies) {
        assert.equal(posted.bucketId, bucketId);
        assert.deepEqual(
          posted.body.subarray(4, 4 + LSCE_UPDATE_BATCH_PREFIX.byteLength),
          LSCE_UPDATE_BATCH_PREFIX,
          'wire stream body must carry length-prefixed LSCE v2 update_batch header [3]',
        );
        for (const canary of [
          turnSecret,
          steerSecret,
          permSecret,
          noticeSecret,
        ]) {
          assert.equal(
            containsAsciiBytes(posted.body, canary),
            false,
            `wire ciphertext must never contain plaintext canary ${canary}`,
          );
        }
      }

      // 7. At-rest IDB audit of iOS's real encrypted Roost database: every row must be LRIDB1\x01
      // sealed and contain zero plaintext canaries!
      const iosScope = sessionA.getRoostWorkspaceScope(workspaceId);
      assert.ok(iosScope);
      const iosDbName = encryptedRoostReplicaDbName(
        `${accountId}:${workspaceId}:${iosScope.genesisHash}:${iosScope.deviceId.toLowerCase()}`,
      );
      const iosRawIdbRows = await readAllRawIdbRows(idb, iosDbName);
      assert.ok(
        iosRawIdbRows.length > 0,
        'iOS encrypted Roost IndexedDB must contain persisted rows',
      );
      for (const row of iosRawIdbRows) {
        assert.deepEqual(
          row.value.subarray(0, SEALED_IDB_MAGIC.byteLength),
          SEALED_IDB_MAGIC,
          'every real Roost CRDT IDB row must carry LRIDB1 magic',
        );
        assert.equal(row.value[SEALED_IDB_MAGIC.byteLength], 0x01);
        for (const canary of [
          turnSecret,
          steerSecret,
          permSecret,
          noticeSecret,
        ]) {
          assert.equal(
            containsAsciiBytes(row.value, canary),
            false,
            `sealed Roost IDB row must never contain plaintext canary ${canary}`,
          );
        }
      }
    } finally {
      controllerA.abort();
      iosHistory?.dispose();
      await peerReplica?.close();
      if (workspaceId) {
        await disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
          deleteDatabase: true,
        });
      }
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 3: SealedIndexedDbStorage at-rest sealing, tamper, offline reopen
// ---------------------------------------------------------------------------

test(
  'Category 3: SealedIndexedDbStorage seals every IDB row, rejects tamper/plaintext/cross-row-swap, supports offline reopen, and zeros key on lock',
  withBrowserGlobals(async ({ idb }) => {
    const seed = crypto.getRandomValues(new Uint8Array(32));
    const genesisHash = '22'.repeat(32);
    const dbName = encryptedRoostReplicaDbName('acct-sealed:ws-sealed:g:d');
    const key1 = deriveRoostStorageKey(seed, genesisHash, dbName);
    const canaryA = 'CANARY_IDB_PLAIN_SECRET_112233';
    const canaryB = 'CANARY_IDB_SECOND_SECRET_445566';

    let unlocked = true;
    const keyHandle = {
      isUnlocked: () => unlocked,
      getKey: () => key1,
    };

    const storage = await createSealedIndexedDbStorage(dbName, keyHandle);
    await storage.transact(true, function* (tx) {
      yield* tx.put(
        'turns',
        new Uint8Array([0, 1]),
        new TextEncoder().encode(canaryA),
      );
      yield* tx.put(
        'turns',
        new Uint8Array([0, 2]),
        new TextEncoder().encode(canaryB),
      );
    });
    await storage.close();

    // Inspect raw IndexedDB rows directly: every value must carry LRIDB1\x01 and zero plaintext!
    const rawRows = await readAllRawIdbRows(idb, dbName);
    assert.equal(rawRows.length, 2);
    for (const row of rawRows) {
      assert.ok(row.value.byteLength >= 35);
      assert.deepEqual(
        row.value.subarray(0, SEALED_IDB_MAGIC.byteLength),
        SEALED_IDB_MAGIC,
      );
      assert.equal(row.value[SEALED_IDB_MAGIC.byteLength], 0x01);
      assert.equal(containsAsciiBytes(row.value, canaryA), false);
      assert.equal(containsAsciiBytes(row.value, canaryB), false);
    }

    // Offline reopen with the same encryptionSeed decrypts both rows (get + scan + scanReverse).
    const keyReopen = deriveRoostStorageKey(seed, genesisHash, dbName);
    const reopened = await createSealedIndexedDbStorage(dbName, {
      isUnlocked: () => true,
      getKey: () => keyReopen,
    });
    const readBack = await reopened.transact(false, function* (tx) {
      const a = yield* tx.get('turns', new Uint8Array([0, 1]));
      const fwd = yield* tx.scan(
        'turns',
        new Uint8Array([0, 0]),
        undefined,
        10,
      );
      const rev = yield* tx.scanReverse('turns', undefined, 10);
      return { a, fwd, rev };
    });
    assert.equal(new TextDecoder().decode(readBack.a), canaryA);
    assert.equal(readBack.fwd.length, 2);
    assert.equal(new TextDecoder().decode(readBack.fwd[1][1]), canaryB);
    assert.equal(readBack.rev.length, 2);
    assert.equal(new TextDecoder().decode(readBack.rev[0][1]), canaryB);

    // Wrong-key reopen aborts cleanly with e2ee_storage_corrupt.
    const wrongSeed = crypto.getRandomValues(new Uint8Array(32));
    const wrongKey = deriveRoostStorageKey(wrongSeed, genesisHash, dbName);
    const wrongStorage = await createSealedIndexedDbStorage(dbName, {
      isUnlocked: () => true,
      getKey: () => wrongKey,
    });
    await assert.rejects(
      () =>
        wrongStorage.transact(false, function* (tx) {
          return yield* tx.get('turns', new Uint8Array([0, 1]));
        }),
      (err) => err?.code === 'e2ee_storage_corrupt',
    );
    await wrongStorage.close();

    // Cross-row swap attack (moving row 2's valid ciphertext into row 1's key):
    // AAD binds (dbName, space, key) so authentication MUST abort the transaction!
    const origRow0 = rawRows[0].value.slice();
    await overwriteRawIdbRow(idb, dbName, rawRows[0].key, rawRows[1].value);
    await assert.rejects(
      () =>
        reopened.transact(false, function* (tx) {
          return yield* tx.get('turns', new Uint8Array([0, 1]));
        }),
      (err) => err?.code === 'e2ee_storage_corrupt',
    );
    await assert.rejects(
      () =>
        reopened.transact(false, function* (tx) {
          return yield* tx.scan('turns', new Uint8Array([0, 0]), undefined, 10);
        }),
      (err) => err?.code === 'e2ee_storage_corrupt',
    );

    // 1-bit ciphertext tamper -> aborts with e2ee_storage_corrupt!
    const bitFlipped = origRow0.slice();
    bitFlipped[bitFlipped.byteLength - 1] ^= 0x01;
    await overwriteRawIdbRow(idb, dbName, rawRows[0].key, bitFlipped);
    await assert.rejects(
      () =>
        reopened.transact(false, function* (tx) {
          return yield* tx.get('turns', new Uint8Array([0, 1]));
        }),
      (err) => err?.code === 'e2ee_storage_corrupt',
    );

    // Unencrypted plaintext row injection -> aborts with e2ee_storage_corrupt!
    await overwriteRawIdbRow(
      idb,
      dbName,
      rawRows[0].key,
      new TextEncoder().encode('raw-unencrypted-payload-not-lridb1'),
    );
    await assert.rejects(
      () =>
        reopened.transact(false, function* (tx) {
          return yield* tx.get('turns', new Uint8Array([0, 1]));
        }),
      (err) => err?.code === 'e2ee_storage_corrupt',
    );

    // Restore valid row, then verify zeroed/locked key fails immediately with e2ee_workspace_locked.
    await overwriteRawIdbRow(idb, dbName, rawRows[0].key, origRow0);
    keyReopen.fill(0);
    await assert.rejects(
      () =>
        reopened.transact(false, function* (tx) {
          return yield* tx.get('turns', new Uint8Array([0, 1]));
        }),
      (err) => err?.code === 'e2ee_workspace_locked',
    );
    await reopened.close();

    // Also verify unlocked === false refuses opening new storage.
    unlocked = false;
    await assert.rejects(
      () => createSealedIndexedDbStorage(dbName, keyHandle),
      (err) => err?.code === 'e2ee_workspace_locked',
    );
  }),
);

// ---------------------------------------------------------------------------
// Category 4: Fail-closed guards, guest/read-only, upgrade_required, epoch rotation
// ---------------------------------------------------------------------------

test(
  'Category 4: fail-closed bucket/dbName/downgrade, guest/read-only refusal, upgrade_required halt, and live epoch rotation',
  withBrowserGlobals(async () => {
    const server = await startLocalStreamsHttpServer();
    let workspaceId = '';
    try {
      const pair = await createPairedWorkspacePair('k97a1b2c3d4e503');
      workspaceId = pair.workspaceId;
      const { accountId, sessionA, sessionB, bridgeA } = pair;
      // 4a. Downgrade refusal (`encrypted: false` on encrypted workspace).
      assert.throws(
        () =>
          acquireMobileRoostReplica({
            accountId,
            workspaceId,
            sessionId: 'sess-downgrade',
            encrypted: false,
            e2eeSession: sessionA,
            getGrant: async () => ({
              token: 'tok',
              gatewayBaseUrl: server.baseUrl,
              bucketId: 'lody-ec',
              encrypted: true,
            }),
            signal: AbortSignal.timeout(5_000),
            webSocketEnabled: false,
          }),
        (err) => err?.code === 'e2ee_downgrade_refused',
      );

      // 4b. Plaintext dbName collision refusal.
      const plainDb = roostReplicaDbName(accountId, workspaceId);
      assert.throws(
        () =>
          acquireMobileRoostReplica({
            accountId,
            workspaceId,
            sessionId: 'sess-plain-db',
            encrypted: true,
            e2eeSession: sessionA,
            dbName: plainDb,
            getGrant: async () => ({
              token: 'tok',
              gatewayBaseUrl: server.baseUrl,
              bucketId: 'lody-ec',
              encrypted: true,
            }),
            signal: AbortSignal.timeout(5_000),
            webSocketEnabled: false,
          }),
        (err) => err?.code === 'e2ee_replica_db_name_required',
      );

      // 4c. Default 'lody' bucket and encrypted:false grant refusal fail closed before network.
      const beforeReqs = server.requestedPaths.length;
      await assert.rejects(
        () =>
          readMobileRoostSnapshot({
            accountId,
            workspaceId,
            sessionId: 'sess-bad-bucket',
            encrypted: true,
            e2eeSession: sessionA,
            getGrant: async () => ({
              token: 'tok',
              gatewayBaseUrl: server.baseUrl,
              bucketId: LORO_STREAMS_BUCKET_ID,
              encrypted: true,
            }),
            signal: AbortSignal.timeout(5_000),
            webSocketEnabled: false,
          }),
        (err) => err?.code === 'e2ee_content_bucket_unavailable',
      );
      await assert.rejects(
        () =>
          readMobileRoostSnapshot({
            accountId,
            workspaceId,
            sessionId: 'sess-plain-grant',
            encrypted: true,
            e2eeSession: sessionA,
            getGrant: async () => ({
              token: 'tok',
              gatewayBaseUrl: server.baseUrl,
              bucketId: 'lody-ec',
              encrypted: false,
            }),
            signal: AbortSignal.timeout(5_000),
            webSocketEnabled: false,
          }),
        (err) => err?.code === 'e2ee_mode_mismatch',
      );
      assert.equal(server.requestedPaths.length, beforeReqs);

      // 4d. `canWriteWorkspace` + read-only / guest write refusal.
      assert.equal(sessionA.canWriteWorkspace(workspaceId), true);
      const readOnlyController = new AbortController();
      const readOnlyReplica = acquireMobileRoostReplica({
        accountId,
        workspaceId,
        sessionId: 'sess-ro',
        encrypted: true,
        e2eeSession: sessionA,
        workspaceReadOnly: true,
        getGrant: async () => ({
          token: 'tok',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: readOnlyController.signal,
        webSocketEnabled: false,
        dbName: encryptedRoostReplicaDbName(`ro:${workspaceId}`),
      });
      try {
        const roEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
          ...buildPendingUserHistoryEntry({
            userId: accountId,
            inputBlocks: [{ type: 'text', text: 'must-fail-readonly' }],
            timestamp: new Date().toISOString(),
            status: 'pending',
            inputConfig: {
              prompt: 'must-fail-readonly',
              inputBlocks: [{ type: 'text', text: 'must-fail-readonly' }],
              cliType: 'codex',
              agentType: 'codex',
            },
          }),
          id: crypto.randomUUID(),
        });
        await assert.rejects(
          () => readOnlyReplica.replica.acceptUserTurn(roEntry),
          (err) =>
            err instanceof RoostLocalReadOnlyError ||
            (err instanceof RoostCloudHistoryRequestError &&
              err.status === 403),
        );
      } finally {
        readOnlyController.abort();
        readOnlyReplica.release();
      }

      // Guest role & recovery device kind fail closed on `canWriteWorkspace`.
      const syntheticBridge = {
        custody: async () => ({ ok: false }),
        cloud: async () => ({ ok: false }),
        emitState() {},
      };
      const guestSession = new E2eeSessionController(syntheticBridge);
      const guestDeviceId = 'aa'.repeat(32);
      const guestMemberId = 'bb'.repeat(16);
      guestSession.installUnlockedMaterial({
        workspaceId: 'ws-guest',
        accountId: 'u-guest',
        genesisHash: 'cc'.repeat(32),
        epoch: 0,
        deviceId: guestDeviceId,
        seeds: {
          signatureSeed: new Uint8Array(32).fill(1),
          encryptionSeed: new Uint8Array(32).fill(2),
          transportSeed: new Uint8Array(32).fill(3),
        },
        epochKeys: new Map([[0, new Uint8Array(32).fill(4)]]),
        verifiedLedger: {
          classifyDevice: () => 'active',
          inspectState: () => ({
            devices: new Map([
              [
                guestDeviceId,
                { kind: 'personal', membershipId: guestMemberId },
              ],
            ]),
            members: new Map([[guestMemberId, { role: 'guest' }]]),
          }),
        },
      });
      assert.equal(guestSession.canWriteWorkspace('ws-guest'), false);

      const recoverySession = new E2eeSessionController(syntheticBridge);
      recoverySession.installUnlockedMaterial({
        workspaceId: 'ws-recovery',
        accountId: 'u-recovery',
        genesisHash: 'dd'.repeat(32),
        epoch: 0,
        deviceId: guestDeviceId,
        seeds: {
          signatureSeed: new Uint8Array(32).fill(5),
          encryptionSeed: new Uint8Array(32).fill(6),
          transportSeed: new Uint8Array(32).fill(7),
        },
        epochKeys: new Map([[0, new Uint8Array(32).fill(8)]]),
        verifiedLedger: {
          classifyDevice: () => 'active',
          inspectState: () => ({
            devices: new Map([
              [
                guestDeviceId,
                { kind: 'recovery', membershipId: guestMemberId },
              ],
            ]),
            members: new Map([[guestMemberId, { role: 'owner' }]]),
          }),
        },
      });
      assert.equal(recoverySession.canWriteWorkspace('ws-recovery'), false);

      // 4e. Live epoch rotation: A rotates to epoch 1 & seals epoch-1 Roost batch;
      // B (still at epoch 0) opens it automatically via 1 bounded refreshWorkspaceLedger!
      await requireRotation(sessionA, bridgeA, workspaceId);
      const mgmtA = createE2eeManagementController({
        bridge: bridgeA,
        session: sessionA,
        getAccountId: () => accountId,
      });
      const rotated = await mgmtA.handlers.e2eeManageAction({
        workspaceId,
        action: 'rotate_epoch',
      });
      assert.equal(rotated.ok, true);
      assert.equal(sessionA.getStatus(workspaceId).epoch, 1);
      assert.equal(sessionB.getStatus(workspaceId).epoch, 0);

      const rotSessionId = 'sess-rotate-01';
      const provA = createRoostPayloadProtectionProvider(
        sessionA,
        workspaceId,
        rotSessionId,
      );
      const provB = createRoostPayloadProtectionProvider(
        sessionB,
        workspaceId,
        rotSessionId,
      );
      const rotPlain = encodeRoostStreamItems([
        new TextEncoder().encode('epoch-1-roost-turn'),
      ]);
      const rotContext = {
        protocol: 'loro-streams-crdt-payload-protection',
        version: 2,
        kind: 'update_batch',
      };
      const rotSealed = await provA.seal({
        plaintext: rotPlain,
        context: rotContext,
        additionalData: () => lsceUpdateBatchAad(),
      });
      const rotOpened = await provB.open({
        sealed: rotSealed.sealed,
        header: rotSealed.header,
        context: rotContext,
        additionalData: lsceUpdateBatchAad(),
      });
      assert.deepEqual(rotOpened, rotPlain);
      assert.equal(
        sessionB.getStatus(workspaceId).epoch,
        1,
        'opening epoch-1 Roost frame must refresh ledger and hydrate epoch 1',
      );

      // 4f. Future unauthenticated content frame version fails closed without bricking workspace,
      // while a verified ledger `upgrade-required` halt transitions workspace cleanly to `upgrade_required`.
      const futureVersionFrame = rotSealed.sealed.slice();
      futureVersionFrame[0] = 0x7f;
      await assert.rejects(
        () =>
          provB.open({
            sealed: futureVersionFrame,
            header: rotSealed.header,
            context: rotContext,
            additionalData: lsceUpdateBatchAad(),
          }),
        (err) => err?.code === 'unsupported-content-version',
      );
      assert.equal(
        sessionB.getStatus(workspaceId).state,
        'unlocked',
        'unauthenticated bad frame version byte must not DoS workspace into upgrade_required',
      );

      // Verify upgradeHaltOf returns `null` (not `undefined`) when no record hash is attached,
      // and simulate a ledger upgrade_required response during Roost open's bounded refresh!
      const upstreamE2ee = await loadUpstreamE2ee();
      assert.equal(
        upstreamE2ee.e2eeCore.upgradeHaltOf({ code: 'upgrade-required' }),
        null,
      );
      const futureEpochFrame = rotSealed.sealed.slice();
      // Bump frame epoch to 99 so open triggers 1 bounded refreshWorkspaceLedger.
      new DataView(
        futureEpochFrame.buffer,
        futureEpochFrame.byteOffset,
        futureEpochFrame.byteLength,
      ).setUint32(1, 99, false);
      const origCloudB = pair.bridgeB.cloud.bind(pair.bridgeB);
      pair.bridgeB.cloud = async (params) => {
        if (params.path === 'e2eeWorkspaces:history') {
          return { ok: false, errorCode: 'e2ee_upgrade_required' };
        }
        return await origCloudB(params);
      };
      await assert.rejects(
        () =>
          provB.open({
            sealed: futureEpochFrame,
            header: rotSealed.header,
            context: rotContext,
            additionalData: lsceUpdateBatchAad(),
          }),
        (err) => err?.code === 'e2ee_upgrade_required',
      );
      assert.equal(
        sessionB.getStatus(workspaceId).state,
        'upgrade_required',
        'upgrade_required during Roost open must halt workspace cleanly',
      );
    } finally {
      if (workspaceId) {
        await disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
          deleteDatabase: true,
        });
      }
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 5: Revocation & workspace-delete DB wipe + blocked-delete retry
// ---------------------------------------------------------------------------

test(
  'Category 5: revocation & workspace deletion wipe encrypted Roost IDB and blocked deletions drain on restart',
  withBrowserGlobals(async ({ idb }) => {
    const server = await startLocalStreamsHttpServer();
    try {
      const { accountId, workspaceId, genesisHash, sessionA } =
        await createPairedWorkspacePair('k97a1b2c3d4e504');
      const bucketId = 'lody-ec';
      const sessionId = 'sess-wipe-01';
      const scope = sessionA.getRoostWorkspaceScope(workspaceId);
      assert.ok(scope);
      const dbName = encryptedRoostReplicaDbName(
        `${accountId}:${workspaceId}:${genesisHash}:${scope.deviceId.toLowerCase()}`,
      );
      const controller = new AbortController();
      const reader = createUpstreamRoostHistory({
        accountId,
        workspaceId,
        sessionId,
        getGrant: async () => ({
          token: 'tok-wipe',
          gatewayBaseUrl: server.baseUrl,
          bucketId,
          encrypted: true,
        }),
        signal: controller.signal,
        encrypted: true,
        e2eeSession: sessionA,
        webSocketEnabled: false,
      });
      const turnEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'wipe-me-on-revoke' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'wipe-me-on-revoke',
            inputBlocks: [{ type: 'text', text: 'wipe-me-on-revoke' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      const accepted = await reader.acceptUserTurn(turnEntry);
      assert.equal(
        await accepted.waitForUploadAck(5_000, controller.signal),
        true,
      );

      const rowsBeforeWipe = await readAllRawIdbRows(idb, dbName);
      assert.ok(
        rowsBeforeWipe.length > 0,
        'encrypted Roost DB should contain sealed rows before revocation',
      );

      // Trigger revocation -> disposes active replica, zeros key, deletes IDB database!
      sessionA.haltWorkspace(workspaceId, 'revoked', 'device_revoked');
      await disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      const rowsAfterRevoke = await readAllRawIdbRows(idb, dbName);
      assert.equal(
        rowsAfterRevoke.length,
        0,
        'revocation must delete encrypted Roost IDB database',
      );

      // Workspace deletion (`forgetDeletedWorkspace`) also triggers DB wipe.
      const pair2 = await createPairedWorkspacePair('k97a1b2c3d4e505');
      const scope2 = pair2.sessionA.getRoostWorkspaceScope(pair2.workspaceId);
      const dbName2 = encryptedRoostReplicaDbName(
        `${pair2.accountId}:${pair2.workspaceId}:${pair2.genesisHash}:${scope2.deviceId.toLowerCase()}`,
      );
      const ctrl2 = new AbortController();
      const reader2 = createUpstreamRoostHistory({
        accountId: pair2.accountId,
        workspaceId: pair2.workspaceId,
        sessionId: 'sess-del-01',
        getGrant: async () => ({
          token: 'tok-del',
          gatewayBaseUrl: server.baseUrl,
          bucketId,
          encrypted: true,
        }),
        signal: ctrl2.signal,
        encrypted: true,
        e2eeSession: pair2.sessionA,
        webSocketEnabled: false,
      });
      const delEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: pair2.accountId,
          inputBlocks: [{ type: 'text', text: 'wipe-me-on-delete' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'wipe-me-on-delete',
            inputBlocks: [{ type: 'text', text: 'wipe-me-on-delete' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      await (
        await reader2.acceptUserTurn(delEntry)
      ).waitForUploadAck(5_000, ctrl2.signal);
      assert.ok((await readAllRawIdbRows(idb, dbName2)).length > 0);
      pair2.sessionA.forgetDeletedWorkspace(pair2.workspaceId);
      await waitUntil(async () => {
        const rows = await readAllRawIdbRows(idb, dbName2);
        return rows.length === 0;
      });

      // Blocked-delete persistence & drain on startup/reopen.
      const blockedDbName = encryptedRoostReplicaDbName('blocked:ws:g:d');
      const blockedSeed = crypto.getRandomValues(new Uint8Array(32));
      const blockedKey = deriveRoostStorageKey(
        blockedSeed,
        '33'.repeat(32),
        blockedDbName,
      );
      const blockedHandle = {
        isUnlocked: () => true,
        getKey: () => blockedKey,
      };
      const seededStorage = await createSealedIndexedDbStorage(
        blockedDbName,
        blockedHandle,
      );
      await seededStorage.transact(true, function* (tx) {
        yield* tx.put(
          'turns',
          new Uint8Array([1]),
          new TextEncoder().encode('blocked-row'),
        );
      });
      await seededStorage.close();

      // Hold a raw IDB connection open without closing on versionchange so deleteDatabase hits onblocked.
      const blockerDb = await new Promise((resolve, reject) => {
        const req = idb.open(blockedDbName, 2);
        req.onerror = () => reject(req.error);
        req.onsuccess = () => resolve(req.result);
      });
      const deletedWhileBlocked =
        await deleteEncryptedRoostDatabase(blockedDbName);
      assert.equal(deletedWhileBlocked, false);
      assert.ok(listPendingEncryptedRoostDeletions().includes(blockedDbName));

      // Opening while delete is still blocked must fail closed!
      await assert.rejects(
        () => createSealedIndexedDbStorage(blockedDbName, blockedHandle),
        (err) => err?.code === 'e2ee_storage_delete_pending',
      );

      // Once blocker closes, drainPendingEncryptedRoostDeletions wipes the DB and clears the marker.
      blockerDb.close();
      await drainPendingEncryptedRoostDeletions();
      assert.equal(
        listPendingEncryptedRoostDeletions().includes(blockedDbName),
        false,
      );
      assert.equal((await readAllRawIdbRows(idb, blockedDbName)).length, 0);
    } finally {
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 6: Capability gating (`createSession` & `lifecycle.ts` `resolveTarget`)
// ---------------------------------------------------------------------------

function makeMetaReplicaWithMachine(machineId, protocolCapabilities) {
  const flock = new Flock();
  flock.set(['e', `machine-${machineId}`], true);
  flock.set(['m', `machine-${machineId}`], {
    id: machineId,
    name: 'Test Mac',
    ...(protocolCapabilities ? { protocolCapabilities } : {}),
  });
  return {
    flock,
    client: {
      append: async () => ({ ok: true }),
    },
  };
}

async function loadBundledModule(entryPoint) {
  const bundle = await build({
    entryPoints: [entryPoint],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    plugins: [
      {
        name: 'loro-base64',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, (args) =>
            b.resolve('loro-crdt/base64', {
              kind: args.kind,
              resolveDir: args.resolveDir,
            }),
          );
        },
      },
    ],
    write: false,
  });
  const tmpFile = path.join(
    os.tmpdir(),
    `lody-e2ee-roost-${crypto.randomUUID()}.mjs`,
  );
  await fs.writeFile(tmpFile, bundle.outputFiles[0].text, 'utf8');
  try {
    return await import(pathToFileURL(tmpFile).href);
  } finally {
    await fs.unlink(tmpFile).catch(() => {});
  }
}

test('Category 6: createSession and lifecycle resolveTarget gate encrypted Roost on machine e2eeRoostStreams capability', async () => {
  const { createSession } = await loadBundledModule(
    'packages/cloud-runtime/src/runtime/create-session.ts',
  );
  const server = await startLocalStreamsHttpServer();
  try {
    const mkAgent = (machineId) => ({
      id: `agent-${machineId}`,
      machineId,
      cliType: 'codex',
      agentType: 'codex',
      name: 'Codex',
    });
    const grant = async () => ({
      token: 'tok',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
    });

    // 6a. Encrypted workspace + machine with BOTH sessionHistory:5 and e2eeRoostStreams:1 -> 'roost'
    const sidCapable = crypto.randomUUID();
    const replicaCapable = makeMetaReplicaWithMachine('m-cap', {
      sessionHistory: SESSION_HISTORY_PROTOCOL_VERSION,
      e2eeRoostStreams: E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
    });
    const resCapable = await createSession(
      {
        workspaceId: 'ws-cap',
        sessionId: sidCapable,
        machineId: 'm-cap',
        agentConfigId: 'agent-m-cap',
        userId: 'u-1',
        preferRoost: true,
        encrypted: true,
        title: 'Capable E2EE Roost',
      },
      { agents: [mkAgent('m-cap')] },
      replicaCapable,
      grant,
    );
    assert.equal(resCapable.state, 'created');
    assert.equal(
      replicaCapable.flock.get(['m', `session-${sidCapable}`])?.historyBackend,
      'roost',
    );

    // 6b. Encrypted workspace + machine with sessionHistory:5 ONLY (no e2eeRoostStreams) -> falls back to 'loro'
    const sidLegacy = crypto.randomUUID();
    const replicaLegacy = makeMetaReplicaWithMachine('m-legacy', {
      sessionHistory: SESSION_HISTORY_PROTOCOL_VERSION,
    });
    const resLegacy = await createSession(
      {
        workspaceId: 'ws-cap',
        sessionId: sidLegacy,
        machineId: 'm-legacy',
        agentConfigId: 'agent-m-legacy',
        userId: 'u-1',
        preferRoost: true,
        encrypted: true,
        title: 'Legacy E2EE Fallback',
      },
      { agents: [mkAgent('m-legacy')] },
      replicaLegacy,
      grant,
    );
    assert.equal(resLegacy.state, 'created');
    assert.equal(
      replicaLegacy.flock.get(['m', `session-${sidLegacy}`])?.historyBackend,
      'loro',
    );

    // 6c. Encrypted workspace + machine with e2eeRoostStreams:1 ONLY (no sessionHistory) -> falls back to 'loro'
    const sidHalf = crypto.randomUUID();
    const replicaHalf = makeMetaReplicaWithMachine('m-half', {
      e2eeRoostStreams: E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
    });
    const resHalf = await createSession(
      {
        workspaceId: 'ws-cap',
        sessionId: sidHalf,
        machineId: 'm-half',
        agentConfigId: 'agent-m-half',
        userId: 'u-1',
        preferRoost: true,
        encrypted: true,
        title: 'Missing SessionHistory Fallback',
      },
      { agents: [mkAgent('m-half')] },
      replicaHalf,
      grant,
    );
    assert.equal(resHalf.state, 'created');
    assert.equal(
      replicaHalf.flock.get(['m', `session-${sidHalf}`])?.historyBackend,
      'loro',
    );

    // 6d. Lifecycle resolveTarget exposes encrypted, e2eeRoostSupported, workspaceReadOnly,
    // and halts active encrypted Roost sessions on e2ee.onStateChange(revoked).
    const bundle = await build({
      entryPoints: ['packages/cloud-runtime/src/runtime/handlers/lifecycle.ts'],
      bundle: true,
      format: 'esm',
      platform: 'browser',
      write: false,
      plugins: [
        {
          name: 'capture-session-e2ee',
          setup(b) {
            b.onResolve({ filter: /^\.\.\/session$/ }, () => ({
              path: 'capture',
              namespace: 'fixture',
            }));
            b.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({
              contents: `
                export const openSession = (...args) => { globalThis.__e2eeRoostTarget = args[6]; };
                export const stopEncryptedRoostSessionsForWorkspace = (wsId, reason) => {
                  globalThis.__e2eeRoostStopped = { wsId, reason };
                };
                export const ensureSession = () => {}, closeSession = () => {}, loadOlderSession = () => {}, releaseReserve = () => {},
                  traceSessionResume = () => {}, traceStalledReads = () => {},
                  resumeSessions = () => {}, stopSessions = () => {};
              `,
            }));
          },
        },
      ],
    });
    const { registerLifecycle } = await import(
      `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
    );

    const handlers = new Map();
    const stateListeners = new Set();
    const flock = new Flock();
    flock.set(['e', 'machine-m-cap'], true);
    flock.set(['m', 'machine-m-cap'], {
      id: 'm-cap',
      protocolCapabilities: {
        sessionHistory: SESSION_HISTORY_PROTOCOL_VERSION,
        e2eeRoostStreams: E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
      },
    });
    flock.set(['e', 'machine-m-old'], true);
    flock.set(['m', 'machine-m-old'], {
      id: 'm-old',
      protocolCapabilities: {
        sessionHistory: SESSION_HISTORY_PROTOCOL_VERSION,
      },
    });
    flock.set(['e', 'session-s-cap'], true);
    flock.set(['m', 'session-s-cap'], {
      machineId: 'm-cap',
      historyBackend: 'roost',
    });
    flock.set(['e', 'session-s-old'], true);
    flock.set(['m', 'session-s-old'], {
      machineId: 'm-old',
      historyBackend: 'roost',
    });

    registerLifecycle({
      channel: {
        handle: (name, fn) => handlers.set(name, fn),
        emit: () => {},
      },
      state: {
        workspace: 'ws-life',
        userId: 'u-1',
        workspaceMode: 'e2ee',
        workspaceReadOnly: true,
        metaReplica: { flock },
        unhealthy: new Set(),
        catalogs: new Map(),
        machineReplicas: new Map(),
      },
      getGrant: grant,
      emitSession: () => {},
      markDispatch: async () => {},
      watch: () => {},
      refreshWorkspace: () => {},
      startPresence: () => {},
      stopPresence: () => {},
      publish: () => {},
      publishSubscriptions: () => {},
      e2ee: {
        onStateChange: (fn) => {
          stateListeners.add(fn);
          return () => stateListeners.delete(fn);
        },
        onUnlocked: () => () => {},
        isWorkspaceEncrypted: () => true,
        assertModeAllowed: () => {},
        onScopeChange: () => {},
      },
    });

    await handlers.get('openSession')({ sessionId: 's-cap' });
    const targetCap = globalThis.__e2eeRoostTarget();
    assert.equal(targetCap.backend, 'roost');
    assert.equal(targetCap.encrypted, true);
    assert.equal(targetCap.e2eeRoostSupported, true);
    assert.equal(targetCap.workspaceReadOnly, true);

    await handlers.get('openSession')({ sessionId: 's-old' });
    const targetOld = globalThis.__e2eeRoostTarget();
    assert.equal(targetOld.backend, 'roost');
    assert.equal(targetOld.encrypted, true);
    assert.equal(targetOld.e2eeRoostSupported, false);

    for (const fn of stateListeners) {
      fn({ workspaceId: 'ws-life', state: 'revoked', reason: 'revoked' });
    }
    assert.deepEqual(globalThis.__e2eeRoostStopped, {
      wsId: 'ws-life',
      reason: 'e2ee_device_revoked',
    });
  } finally {
    await server.close();
  }
});

// ---------------------------------------------------------------------------
// Category 7: P1-1 material replacement, P1-3 localStorage-disabled & bounded
// blocker delete grace, P1-4 omitted `encrypted` grant fail-closed
// ---------------------------------------------------------------------------

test(
  'Category 7: installUnlockedMaterial replacement wipes prior keys/replicas, delete guard works without localStorage, and omitted encrypted grant fails closed',
  withBrowserGlobals(async ({ idb }) => {
    const accountId = 'k97a1b2c3d4e507';
    const env = makeInMemoryE2eeCloud(accountId);
    const bridge = env.makeDeviceBridge();
    const session = new E2eeSessionController(bridge);
    const onboarding = createE2eeOnboardingController({
      bridge,
      session,
      getAccountId: () => accountId,
    });

    const wsA = await onboarding.handlers.e2eeCreateWorkspace({
      name: 'Vault A',
      recoveryPassword: 'strong-passphrase-ws-a',
    });
    const wsAId = wsA.workspaceId;
    const scopeABefore = session.getRoostWorkspaceScope(wsAId);
    assert.ok(scopeABefore);

    const server = await startLocalStreamsHttpServer();
    try {
      const deactivated = [];
      session.onWorkspaceDeactivated((wsId) => deactivated.push(wsId));

      const ctrlA = new AbortController();
      const acquiredA = acquireMobileRoostReplica({
        accountId,
        workspaceId: wsAId,
        sessionId: 'sess-p1-1-switch',
        encrypted: true,
        e2eeSession: session,
        getGrant: async () => ({
          token: 'tok-a',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: ctrlA.signal,
        webSocketEnabled: false,
      });

      const entryA = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'before-material-switch' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'before-material-switch',
            inputBlocks: [{ type: 'text', text: 'before-material-switch' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      const acceptedA = await acquiredA.replica.acceptUserTurn(entryA);
      assert.equal(await acceptedA.waitForUploadAck(5_000, ctrlA.signal), true);

      // P1-1(a): Create/unlock a SECOND workspace on the SAME controller without calling lock() first.
      const wsB = await onboarding.handlers.e2eeCreateWorkspace({
        name: 'Vault B',
        recoveryPassword: 'strong-passphrase-ws-b',
      });
      assert.ok(wsB.workspaceId && wsB.workspaceId !== wsAId);
      assert.ok(
        deactivated.includes(wsAId),
        'replacing activeMaterial across workspaces must emit workspaceDeactivated for prior workspace',
      );
      // Old replica must be disposed and unable to write or use its zeroed storage key.
      await assert.rejects(() =>
        acquiredA.replica.acceptUserTurn(
          parseHistoryWrite(HistoryEntryWriteSchema, {
            ...buildPendingUserHistoryEntry({
              userId: accountId,
              inputBlocks: [{ type: 'text', text: 'after-switch-must-fail' }],
              timestamp: new Date().toISOString(),
              status: 'pending',
              inputConfig: {
                prompt: 'after-switch-must-fail',
                inputBlocks: [{ type: 'text', text: 'after-switch-must-fail' }],
                cliType: 'codex',
                agentType: 'codex',
              },
            }),
            id: crypto.randomUUID(),
          }),
        ),
      );
      ctrlA.abort();
      acquiredA.release();

      // P1-1(b): Same-workspace replacement with a distinct deviceId also fires workspaceDeactivated & disposes old replica.
      const wsBId = wsB.workspaceId;
      const scopeB = session.getRoostWorkspaceScope(wsBId);
      assert.ok(scopeB);
      const ctrlB = new AbortController();
      const acquiredB = acquireMobileRoostReplica({
        accountId,
        workspaceId: wsBId,
        sessionId: 'sess-p1-1-same-ws',
        encrypted: true,
        e2eeSession: session,
        getGrant: async () => ({
          token: 'tok-b',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: ctrlB.signal,
        webSocketEnabled: false,
      });
      const bEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'before-same-ws-replace' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'before-same-ws-replace',
            inputBlocks: [{ type: 'text', text: 'before-same-ws-replace' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      const accB = await acquiredB.replica.acceptUserTurn(bEntry);
      assert.equal(await accB.waitForUploadAck(5_000, ctrlB.signal), true);

      const deactivatedBeforeSameWs = deactivated.length;
      const replacementDeviceId = 'ee'.repeat(32);
      const replacementMemberId = 'ff'.repeat(16);
      session.installUnlockedMaterial({
        workspaceId: wsBId,
        accountId,
        genesisHash: scopeB.genesisHash,
        epoch: 0,
        deviceId: replacementDeviceId,
        seeds: {
          signatureSeed: new Uint8Array(32).fill(11),
          encryptionSeed: new Uint8Array(32).fill(12),
          transportSeed: new Uint8Array(32).fill(13),
        },
        epochKeys: new Map([[0, new Uint8Array(32).fill(14)]]),
        verifiedLedger: {
          classifyDevice: () => 'active',
          inspectState: () => ({
            devices: new Map([
              [
                replacementDeviceId,
                { kind: 'personal', membershipId: replacementMemberId },
              ],
            ]),
            members: new Map([[replacementMemberId, { role: 'owner' }]]),
          }),
        },
      });
      assert.equal(deactivated.slice(deactivatedBeforeSameWs)[0], wsBId);
      await assert.rejects(() =>
        acquiredB.replica.acceptUserTurn(
          parseHistoryWrite(HistoryEntryWriteSchema, {
            ...buildPendingUserHistoryEntry({
              userId: accountId,
              inputBlocks: [{ type: 'text', text: 'stale-device-must-fail' }],
              timestamp: new Date().toISOString(),
              status: 'pending',
              inputConfig: {
                prompt: 'stale-device-must-fail',
                inputBlocks: [{ type: 'text', text: 'stale-device-must-fail' }],
                cliType: 'codex',
                agentType: 'codex',
              },
            }),
            id: crypto.randomUUID(),
          }),
        ),
      );
      ctrlB.abort();
      acquiredB.release();

      // P1-4: Grant with omitted `encrypted` (`undefined`) must fail closed with `e2ee_mode_mismatch`.
      const omittedCtrl = new AbortController();
      const omittedReplica = acquireMobileRoostReplica({
        accountId,
        workspaceId: wsBId,
        sessionId: 'sess-p1-4-omitted',
        encrypted: true,
        e2eeSession: session,
        getGrant: async () => ({
          token: 'tok-no-flag',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
        }),
        signal: omittedCtrl.signal,
        webSocketEnabled: false,
      });
      try {
        await assert.rejects(
          () =>
            readMobileRoostSnapshot({
              accountId,
              workspaceId: wsBId,
              sessionId: 'sess-p1-4-omitted-snap',
              encrypted: true,
              e2eeSession: session,
              getGrant: async () => ({
                token: 'tok-no-flag',
                gatewayBaseUrl: server.baseUrl,
                bucketId: 'lody-ec',
              }),
              signal: AbortSignal.timeout(5_000),
              webSocketEnabled: false,
            }),
          (err) => err?.code === 'e2ee_mode_mismatch',
        );
      } finally {
        omittedCtrl.abort();
        omittedReplica.release();
      }

      // P1-3(a): With localStorage completely disabled (throwing SecurityError), in-memory
      // pendingDeleteNames still blocks reopening with non-retryable e2ee_storage_delete_pending.
      const prevLsDesc = Object.getOwnPropertyDescriptor(
        globalThis,
        'localStorage',
      );
      const dbNoLs = encryptedRoostReplicaDbName(`p1-3-nols:${wsBId}`);
      const keyNoLs = deriveRoostStorageKey(
        new Uint8Array(32).fill(42),
        'aa'.repeat(32),
        dbNoLs,
      );
      const handleNoLs = { isUnlocked: () => true, getKey: () => keyNoLs };
      const seededNoLs = await createSealedIndexedDbStorage(dbNoLs, handleNoLs);
      await seededNoLs.transact(true, function* (tx) {
        yield* tx.put('s', new Uint8Array([1]), new Uint8Array([9, 8, 7]));
      });
      await seededNoLs.close();

      Object.defineProperty(globalThis, 'localStorage', {
        configurable: true,
        get() {
          throw new Error('SecurityError: localStorage unavailable');
        },
      });
      let blockerNoLs;
      try {
        blockerNoLs = await new Promise((resolve, reject) => {
          const req = idb.open(dbNoLs, 2);
          req.onerror = () => reject(req.error);
          req.onsuccess = () => resolve(req.result);
        });
        const deletedNoLs = await deleteEncryptedRoostDatabase(dbNoLs);
        assert.equal(deletedNoLs, false);
        assert.ok(listPendingEncryptedRoostDeletions().includes(dbNoLs));

        await assert.rejects(
          () => createSealedIndexedDbStorage(dbNoLs, handleNoLs),
          (err) =>
            err?.code === 'e2ee_storage_delete_pending' &&
            err?.retryable === false,
        );

        blockerNoLs.close();
        blockerNoLs = undefined;
        await drainPendingEncryptedRoostDeletions();
        assert.equal(
          listPendingEncryptedRoostDeletions().includes(dbNoLs),
          false,
        );
      } finally {
        blockerNoLs?.close();
        if (prevLsDesc) {
          Object.defineProperty(globalThis, 'localStorage', prevLsDesc);
        }
      }

      // P1-3(b): Bounded blocker grace resolves cleanly when blocker closes asynchronously (~30ms).
      const dbGrace = encryptedRoostReplicaDbName(`p1-3-grace:${wsBId}`);
      const keyGrace = deriveRoostStorageKey(
        new Uint8Array(32).fill(43),
        'bb'.repeat(32),
        dbGrace,
      );
      const handleGrace = { isUnlocked: () => true, getKey: () => keyGrace };
      const seededGrace = await createSealedIndexedDbStorage(
        dbGrace,
        handleGrace,
      );
      await seededGrace.transact(true, function* (tx) {
        yield* tx.put('s', new Uint8Array([2]), new Uint8Array([4, 5, 6]));
      });
      await seededGrace.close();

      const graceBlocker = await new Promise((resolve, reject) => {
        const req = idb.open(dbGrace, 2);
        req.onerror = () => reject(req.error);
        req.onsuccess = () => resolve(req.result);
      });
      setTimeout(() => {
        graceBlocker.close();
      }, 30);
      const deletedWithinGrace = await deleteEncryptedRoostDatabase(dbGrace);
      assert.equal(deletedWithinGrace, true);
      assert.equal(
        listPendingEncryptedRoostDeletions().includes(dbGrace),
        false,
      );
      assert.equal((await readAllRawIdbRows(idb, dbGrace)).length, 0);
    } finally {
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Shared single-instance runtime bundle loader for Categories 8 & 9
// ---------------------------------------------------------------------------

async function loadUnifiedSessionBundle() {
  const bundle = await build({
    stdin: {
      contents: `
        export * from './packages/cloud-runtime/src/runtime/session.ts';
        export * from './packages/cloud-runtime/src/runtime/e2ee-rpc.ts';
        export {
          E2eeSessionController,
          appendDueWriterPrefixes,
          bytesToBase64,
          bytesToHex,
          hexToBytes,
          loadUpstreamE2ee,
        } from './packages/cloud-runtime/src/runtime/e2ee-session.ts';
        export { createE2eeOnboardingController } from './packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
        export {
          createRoostPayloadProtectionProvider,
          signWorkspaceExecutionIntent,
          streamIdToStreamsRoomIdentity,
          wrapProtectedStreamsClient,
        } from './packages/cloud-runtime/src/runtime/e2ee-transport.ts';
        export {
          acquireMobileRoostReplica,
          createUpstreamRoostHistory,
          disposeEncryptedRoostReplicasForWorkspace,
          roostStorageAccount,
        } from './packages/cloud-runtime/src/runtime/upstream-roost-history.ts';
        export {
          createSealedIndexedDbStorage,
          deriveRoostStorageKey,
        } from './packages/cloud-runtime/src/runtime/sealed-roost-storage.ts';
        export { registerLifecycle } from './packages/cloud-runtime/src/runtime/handlers/lifecycle.ts';
        export { registerProposals } from './packages/cloud-runtime/src/runtime/handlers/proposals.ts';
        export { registerSessions } from './packages/cloud-runtime/src/runtime/handlers/sessions.ts';
        export {
          E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
          HistoryEntryWriteSchema,
          SESSION_HISTORY_PROTOCOL_VERSION,
          buildPendingUserHistoryEntry,
          encryptedRoostReplicaDbName,
          getLoroSessionHistoryStreamId,
          parseHistoryWrite,
        } from './packages/cloud-runtime/src/runtime/upstream-roost.js';
        export { encodeFrame } from './packages/cloud-runtime/src/frames.ts';
      `,
      resolveDir: process.cwd(),
      loader: 'ts',
    },
    bundle: true,
    format: 'esm',
    platform: 'browser',
    plugins: [
      {
        name: 'loro-base64',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, (args) =>
            b.resolve('loro-crdt/base64', {
              kind: args.kind,
              resolveDir: args.resolveDir,
            }),
          );
        },
      },
    ],
    write: false,
  });
  const tmpFile = path.join(
    os.tmpdir(),
    `lody-e2ee-roost-session-${crypto.randomUUID()}.mjs`,
  );
  await fs.writeFile(tmpFile, bundle.outputFiles[0].text, 'utf8');
  try {
    return await import(pathToFileURL(tmpFile).href);
  } finally {
    await fs.unlink(tmpFile).catch(() => {});
  }
}

// ---------------------------------------------------------------------------
// Category 8: P1-2 real session.ts terminal E2EE failure propagation
// ---------------------------------------------------------------------------

test(
  'Category 8: real session.ts openSession fails closed to offline without retry storms on plaintext_forbidden, e2ee_storage_corrupt, and future content frame version 0x7f',
  withBrowserGlobals(async ({ idb }) => {
    const rt = await loadUnifiedSessionBundle();
    const accountId = 'k97a1b2c3d4e508';
    const env = makeInMemoryE2eeCloud(accountId);
    const bridge = env.makeDeviceBridge();
    const e2eeSession = new rt.E2eeSessionController(bridge);
    const onboarding = rt.createE2eeOnboardingController({
      bridge,
      session: e2eeSession,
      getAccountId: () => accountId,
    });
    const created = await onboarding.handlers.e2eeCreateWorkspace({
      name: 'Cat8 Vault',
      recoveryPassword: 'strong-passphrase-cat8',
    });
    const workspaceId = created.workspaceId;
    const scope = e2eeSession.getRoostWorkspaceScope(workspaceId);
    assert.ok(scope);
    rt.setE2eeRpcSession(e2eeSession);

    const server = await startLocalStreamsHttpServer();
    const makeGrant = () => async () => ({
      token: 'tok-cat8',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: e2eeSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      // 8a. Plaintext payload served on encrypted Roost :sh: stream -> offline with plaintext_forbidden.
      const sidPlain = 'sess-cat8-plaintext';
      const plainFrame = new TextEncoder().encode(
        '{"id":"t-plain-1","role":"user","text":"unencrypted-should-fail-closed"}',
      );
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidPlain),
        encodeRoostStreamItems([plainFrame]),
      );

      const eventsPlain = [];
      await rt.openSession(
        sidPlain,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            eventsPlain.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      const offlinePlain = await waitUntil(
        () => eventsPlain.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(eventsPlain.map((e) => [e.status, e.reason])),
      );
      assert.equal(offlinePlain.reason, 'plaintext_forbidden');
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 8b. Corrupted sealed IDB row -> offline with e2ee_storage_corrupt.
      const sidCorrupt = 'sess-cat8-corrupt';
      const exactDbName = rt.encryptedRoostReplicaDbName(
        `${rt.roostStorageAccount(accountId)}:${workspaceId}:${scope.genesisHash}:${scope.deviceId.toLowerCase()}`,
      );
      const seedCtrl = new AbortController();
      const seedReplica = rt.acquireMobileRoostReplica({
        accountId,
        workspaceId,
        sessionId: sidCorrupt,
        encrypted: true,
        e2eeSession,
        getGrant: makeGrant(),
        signal: seedCtrl.signal,
        webSocketEnabled: false,
      });
      const seededEntry = rt.parseHistoryWrite(rt.HistoryEntryWriteSchema, {
        ...rt.buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'seed-before-corrupt' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'seed-before-corrupt',
            inputBlocks: [{ type: 'text', text: 'seed-before-corrupt' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      const seedAcc = await seedReplica.replica.acceptUserTurn(seededEntry);
      assert.equal(
        await seedAcc.waitForUploadAck(5_000, seedCtrl.signal),
        true,
      );
      seedCtrl.abort();
      seedReplica.release();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      const rawRows = await readAllRawIdbRows(idb, exactDbName);
      assert.ok(
        rawRows.length > 0,
        'expected sealed IDB rows before tampering',
      );
      for (const row of rawRows) {
        const tampered = new Uint8Array(row.value);
        tampered[tampered.byteLength - 1] ^= 0xff;
        await overwriteRawIdbRow(idb, exactDbName, row.key, tampered);
      }

      const eventsCorrupt = [];
      await rt.openSession(
        sidCorrupt,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            eventsCorrupt.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      const offlineCorrupt = await waitUntil(
        () => eventsCorrupt.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(eventsCorrupt.map((e) => [e.status, e.reason])),
      );
      assert.equal(offlineCorrupt.reason, 'e2ee_storage_corrupt');
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });

      // 8c. Future content frame version 0x7f -> offline cleanly with 0 refreshWorkspaceLedger calls.
      const sidFuture = 'sess-cat8-future-ver';
      const futureFramePayload = new Uint8Array(200);
      futureFramePayload[0] = 0x7f;
      const futureEnvelope = new Uint8Array(
        LSCE_UPDATE_BATCH_PREFIX.byteLength + futureFramePayload.byteLength,
      );
      futureEnvelope.set(LSCE_UPDATE_BATCH_PREFIX, 0);
      futureEnvelope.set(
        futureFramePayload,
        LSCE_UPDATE_BATCH_PREFIX.byteLength,
      );
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidFuture),
        encodeRoostStreamItems([futureEnvelope]),
      );

      const historyCallsBefore = env.cloudCalls.filter(
        (p) => p === 'e2eeWorkspaces:history',
      ).length;
      const eventsFuture = [];
      await rt.openSession(
        sidFuture,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            eventsFuture.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      const offlineFuture = await waitUntil(
        () => eventsFuture.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(eventsFuture.map((e) => [e.status, e.reason])),
      );
      assert.ok(
        offlineFuture.reason === 'e2ee_upgrade_required' ||
          offlineFuture.reason === 'unsupported-content-version',
        `expected upgrade/unsupported-version terminal code, got ${offlineFuture.reason}`,
      );
      const historyCallsAfter = env.cloudCalls.filter(
        (p) => p === 'e2eeWorkspaces:history',
      ).length;
      assert.equal(
        historyCallsAfter - historyCallsBefore,
        0,
        'unsupported future content version must never loop refreshWorkspaceLedger',
      );
      rt.stopSessions();
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 9: P1-5, P2-1, P2-2 real session.ts + proposals + sessions handlers
// ---------------------------------------------------------------------------

test(
  'Category 9: guest/read-only enforcement across all 5 write paths + proposals KNOWN + requireWritableWorkspace, e2eeRoostSupported gating, and synchronous background/foreground stop flush',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const accountId = 'k97a1b2c3d4e509';
    const env = makeInMemoryE2eeCloud(accountId);
    const bridgeA = env.makeDeviceBridge();
    const ownerSession = new rt.E2eeSessionController(bridgeA);
    const onboardingA = rt.createE2eeOnboardingController({
      bridge: bridgeA,
      session: ownerSession,
      getAccountId: () => accountId,
    });
    const created = await onboardingA.handlers.e2eeCreateWorkspace({
      name: 'Cat9 Vault',
      recoveryPassword: 'strong-passphrase-cat9',
    });
    const workspaceId = created.workspaceId;

    // Cryptographically admit a REAL guest member (Tag 1 AdmitMember + Tag 3 SetRole('guest'))
    // onto the verified workspace ledger signed by ownerSession — zero ledger proxies or mocks!
    const upstream = await rt.loadUpstreamE2ee();
    const { e2eeProtocol } = upstream;
    const ownerMaterial = ownerSession.requireUnlocked(workspaceId);
    const ownerKeySet = e2eeProtocol.deriveDeviceKeySet(ownerMaterial.seeds);
    assert.equal(ownerKeySet._tag, 'Success');
    const ownerDeviceIdVal = e2eeProtocol.Bytes.deviceId(
      rt.hexToBytes(ownerMaterial.deviceId),
    );
    assert.equal(ownerDeviceIdVal._tag, 'Success');

    const guestAccountId = 'k97a1b2c3d4e599';
    const guestSeeds = {
      signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
      encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
      transportSeed: crypto.getRandomValues(new Uint8Array(32)),
    };
    const guestKeySet = e2eeProtocol.deriveDeviceKeySet(guestSeeds);
    assert.equal(guestKeySet._tag, 'Success');
    const guestDeviceId = rt.bytesToHex(guestKeySet.success.deviceId);
    const guestMembershipId = e2eeProtocol.Bytes.membershipId(
      crypto.getRandomValues(new Uint8Array(16)),
    );
    const guestRequestId = e2eeProtocol.Bytes.requestId(
      crypto.getRandomValues(new Uint8Array(16)),
    );
    const guestUserId = e2eeProtocol.accountUserId(guestAccountId);
    assert.equal(guestMembershipId._tag, 'Success');
    assert.equal(guestRequestId._tag, 'Success');
    assert.equal(guestUserId._tag, 'Success');
    const guestPossessionDigest = e2eeProtocol.possessionDigestOf(
      crypto.getRandomValues(new Uint8Array(32)),
    );

    const signOwnerLedgerCommand = async (ledger, command) => {
      const prepared = e2eeProtocol.prepareLedgerCommand(
        ledger,
        ownerDeviceIdVal.success,
        command,
      );
      assert.equal(
        prepared._tag,
        'Success',
        `prepareLedgerCommand(${command._tag}) failed: ${JSON.stringify(prepared.failure)}`,
      );
      const recordBytes = await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const signer = yield* e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: ownerMaterial.seeds.signatureSeed,
              encryptionPublicKey:
                ownerKeySet.success.bundle.encryptionPublicKey,
              transportPublicKey: ownerKeySet.success.bundle.transportPublicKey,
            });
            return yield* e2eeProtocol.signLedgerRecord(
              prepared.success,
              signer,
            );
          }),
        ),
      );
      env.workspaces
        .get(workspaceId)
        .recordsHex.push(rt.bytesToHex(recordBytes));
      const nextHead = e2eeProtocol.hashRecordBytes(recordBytes);
      const extended = e2eeProtocol.extendLedger(ledger, [recordBytes], {
        head: nextHead,
        length: Number(ledger.length) + 1,
      });
      assert.equal(
        extended._tag,
        'Success',
        `extendLedger(${command._tag}) failed`,
      );
      return extended.success;
    };

    await rt.appendDueWriterPrefixes(bridgeA, upstream, ownerMaterial);
    let guestVerifiedLedger = await signOwnerLedgerCommand(
      ownerMaterial.verifiedLedger,
      {
        _tag: 'AdmitMember',
        membershipId: guestMembershipId.success,
        request: {
          requestId: guestRequestId.success,
          userId: guestUserId.success,
          keyBundle: guestKeySet.success.bundle,
          expiresAt: null,
          possessionDigest: guestPossessionDigest,
        },
      },
    );
    guestVerifiedLedger = await signOwnerLedgerCommand(guestVerifiedLedger, {
      _tag: 'SetRole',
      membershipId: guestMembershipId.success,
      role: 'guest',
    });
    ownerMaterial.verifiedLedger = guestVerifiedLedger;

    const guestSession = new rt.E2eeSessionController(env.makeDeviceBridge());
    guestSession.installUnlockedMaterial({
      workspaceId: ownerMaterial.workspaceId,
      accountId: guestAccountId,
      genesisHash: ownerMaterial.genesisHash,
      epoch: ownerMaterial.epoch,
      deviceId: guestDeviceId,
      seeds: guestSeeds,
      epochKeys: new Map(
        [...ownerMaterial.epochKeys.entries()].map(([k, v]) => [
          k,
          new Uint8Array(v),
        ]),
      ),
      verifiedLedger: guestVerifiedLedger,
    });
    assert.equal(guestSession.canWriteWorkspace(workspaceId), false);

    const server = await startLocalStreamsHttpServer();
    const makeGrantFor = (ctrlSession) => async () => ({
      token: 'tok-cat9',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ctrlSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      // Seed an encrypted Roost session with an active assistant turn containing
      // BOTH a pending permission request AND a pending system_notice proposal,
      // plus a queued message in :s:<sid>.
      const sessionId = 'sess-cat9-guest';
      const userTurnId = crypto.randomUUID();
      const assistantTurnId = crypto.randomUUID();
      const requestId = 'perm-req-cat9';
      const queuedItemId = 'q-item-cat9';

      // Seed :sh: via real Roost frame producer sealed with ownerSession's Roost provider!
      const ownerProvider = rt.createRoostPayloadProtectionProvider(
        ownerSession,
        workspaceId,
        sessionId,
      );
      const seedProducer = await createRoostFrameProducer(
        workspaceId,
        sessionId,
        0x71,
        {
          dbName: rt.encryptedRoostReplicaDbName(
            `cat9-seed:${workspaceId}:${sessionId}`,
          ),
        },
      );
      try {
        const userItems = await seedProducer.acceptTurn({
          id: userTurnId,
          role: 'user',
          timestamp: '2026-06-01T00:00:00.000Z',
          status: 'processing',
          userId: accountId,
          items: [{ type: 'text', text: 'Run check' }],
        });
        const assistantItems = await seedProducer.acceptTurn({
          id: assistantTurnId,
          role: 'assistant',
          userTurnId,
          timestamp: '2026-06-01T00:00:01.000Z',
          finished: false,
          items: [
            {
              type: 'tool_call',
              toolCallId: 'tc-cat9',
              title: 'Run shell',
              status: 'pending',
              permissionRequest: {
                requestId,
                options: [
                  { optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
                ],
              },
            },
            {
              type: 'system_notice',
              name: 'agent_role_proposal',
              meta: {
                roleId: 'role-cat9',
                requesterUserId: accountId,
                command: {
                  action: 'create',
                  requestId: 'req-role-cat9',
                  name: 'Reviewer',
                  machineId: 'm-1',
                  agentConfigId: 'agent-m-1',
                },
              },
            },
          ],
        });
        const sealedSeed = await ownerProvider.seal({
          plaintext: encodeRoostStreamItems([...userItems, ...assistantItems]),
          context: {
            protocol: 'loro-streams-crdt-payload-protection',
            version: 2,
            kind: 'update_batch',
          },
          additionalData: () => lsceUpdateBatchAad(),
        });
        const lsceSeed = new Uint8Array(
          LSCE_UPDATE_BATCH_PREFIX.byteLength + sealedSeed.sealed.byteLength,
        );
        lsceSeed.set(LSCE_UPDATE_BATCH_PREFIX, 0);
        lsceSeed.set(sealedSeed.sealed, LSCE_UPDATE_BATCH_PREFIX.byteLength);
        server.seedRawChunk(
          'lody-ec',
          rt.getLoroSessionHistoryStreamId(workspaceId, sessionId),
          encodeRoostStreamItems([lsceSeed]),
        );
      } finally {
        await seedProducer.close();
      }

      // Seed :s:<sid> with one queued message in `mq` (encrypted via ownerSession!)
      const controlDoc = new LoroDoc();
      const mqItem = controlDoc
        .getMovableList('mq')
        .pushContainer(new LoroMap());
      mqItem.set('cid', queuedItemId);
      mqItem.set('userTurnId', queuedItemId);
      mqItem.set('task', 'queued-task-cat9');
      mqItem.set('userId', accountId);
      mqItem.set('timestamp', '2026-06-01T00:00:02.000Z');
      const mqCfg = mqItem.setContainer('acpSessionConfig', new LoroMap());
      mqCfg.set('prompt', 'queued-task-cat9');
      mqCfg.set('cliType', 'codex');
      mqCfg.set('agentType', 'codex');
      controlDoc.commit();
      const controlUpdate = controlDoc.export({ mode: 'snapshot' });
      const controlStreamId = `${workspaceId}:s:${sessionId}`;
      const controlClient = rt.wrapProtectedStreamsClient(
        {
          append: async ({ part }) => {
            const res = await fetch(
              `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(controlStreamId)}`,
              {
                method: 'POST',
                headers: { 'content-type': part.contentType },
                body: part.body,
              },
            );
            return { ok: res.ok, result: { code: res.ok ? 'ok' : 'error' } };
          },
          bootstrap: async () => ({ ok: false, result: { code: 'unused' } }),
          readOnce: async () => ({ ok: false, result: { code: 'unused' } }),
          stream: () => {
            throw new Error('unused');
          },
        },
        {
          session: ownerSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, controlStreamId),
        },
      );
      const putControl = await controlClient.append({
        part: {
          contentType: 'application/octet-stream',
          body: rt.encodeFrame(controlUpdate),
        },
      });
      assert.equal(putControl.ok, true);
      controlDoc.free();

      // 9a. Open as GUEST and verify all 5 Roost write paths fail closed with workspace_read_only
      // and ZERO :s:<sid> HTTP POST appends!
      rt.setE2eeRpcSession(guestSession);
      const guestEvents = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrantFor(guestSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            guestEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          guestEvents.some(
            (e) => e.status === 'live' && (e.entries?.length ?? 0) >= 2,
          ),
        6_000,
        () =>
          JSON.stringify(
            guestEvents.map((e) => [e.status, e.reason, e.entries?.length]),
          ),
      );
      assert.equal(guestSession.canWriteWorkspace(workspaceId), false);

      const controlPostsBefore = server.postedWireBodies.filter(
        (p) => p.streamId === controlStreamId,
      ).length;

      // 1) sendTurn (guide: true hits the non-queued Roost path)
      const sendRes = await rt.sendTurn({
        sessionId,
        machineId: 'm-1',
        userId: accountId,
        cliType: 'codex',
        agentType: 'codex',
        text: 'guest-cannot-send',
        guide: true,
      });
      assert.equal(sendRes.state, 'not_sent');
      assert.equal(sendRes.reason, 'workspace_read_only');

      // 2) controlTurn steer
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'steer',
            sessionId,
            machineId: 'm-1',
            turnId: assistantTurnId,
            messageId: queuedItemId,
          }),
        (err) => err?.message === 'workspace_read_only',
      );

      // 3) manageMessageQueue send (promote)
      const promoteRes = await rt.manageMessageQueue({
        action: 'send',
        sessionId,
        machineId: 'm-1',
        itemId: queuedItemId,
        userId: accountId,
      });
      assert.equal(promoteRes.state, 'rejected');
      assert.equal(promoteRes.reason, 'workspace_read_only');

      // 4) respondPermission
      await assert.rejects(
        () =>
          rt.respondPermission({
            sessionId,
            entryId: assistantTurnId,
            itemId: 'tc-cat9',
            requestId,
            optionId: 'allow_once',
          }),
        (err) => err?.message === 'workspace_read_only',
      );

      // 5) writeNoticeMeta + verify roostUnsentNotices is NOT left polluted
      await assert.rejects(
        () =>
          rt.writeNoticeMeta({
            sessionId,
            entryId: assistantTurnId,
            itemId: `idx:${assistantTurnId}:1`,
            name: 'agent_role_proposal',
            patch: { outcome: 'dismissed' },
          }),
        (err) => err?.message === 'workspace_read_only',
      );
      const noticeAfterFail = await rt.noticeAt({
        sessionId,
        entryId: assistantTurnId,
        itemId: `idx:${assistantTurnId}:1`,
      });
      assert.equal(noticeAfterFail?.name, 'agent_role_proposal');
      assert.equal(noticeAfterFail?.meta?.outcome, undefined);

      // Verify ZERO :s:<sid> appends happened during all 5 guest write rejections!
      const controlPostsAfter = server.postedWireBodies.filter(
        (p) => p.streamId === controlStreamId,
      ).length;
      assert.equal(controlPostsAfter, controlPostsBefore);

      // Verify handlers/proposals.ts decideProposal propagates 'workspace_read_only' via KNOWN!
      const proposalHandlers = new Map();
      const proposalFlock = new Flock();
      proposalFlock.set(['e', `session-${sessionId}`], true);
      proposalFlock.set(['m', `session-${sessionId}`], {
        machineId: 'm-1',
        historyBackend: 'roost',
      });
      rt.registerProposals({
        channel: {
          handle: (name, fn) => proposalHandlers.set(name, fn),
          emit: () => {},
        },
        state: {
          workspace: workspaceId,
          userId: accountId,
          workspaceReadOnly: false,
          workspaceMode: 'e2ee',
          metaReplica: { flock: proposalFlock },
          unhealthy: new Set(),
          catalogs: new Map(),
          machineReplicas: new Map(),
        },
        getGrant: makeGrantFor(guestSession),
        e2ee: guestSession,
      });
      await assert.rejects(
        () =>
          proposalHandlers.get('decideProposal')({
            workspaceId,
            sessionId,
            entryId: assistantTurnId,
            itemId: `idx:${assistantTurnId}:1`,
            decision: 'dismiss',
          }),
        (err) => err?.message === 'workspace_read_only',
      );

      // Verify handlers/sessions.ts requireWritableWorkspace rejects guest createSession!
      const sessionHandlers = new Map();
      const sessFlock = new Flock();
      sessFlock.set(['e', 'machine-m-1'], true);
      sessFlock.set(['m', 'machine-m-1'], {
        id: 'm-1',
        name: 'Mac',
        online: true,
        protocolCapabilities: {
          sessionHistory: rt.SESSION_HISTORY_PROTOCOL_VERSION,
          e2eeRoostStreams: rt.E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
        },
      });
      const mFlock = new Flock();
      mFlock.set(['agentConfig', 'agent-m-1'], {
        id: 'agent-m-1',
        machineId: 'm-1',
        cliType: 'builtin',
        agentType: 'codex',
        name: 'Codex',
        enabled: true,
      });
      let metaAppends = 0;
      rt.registerSessions(
        {
          channel: {
            handle: (name, fn) => sessionHandlers.set(name, fn),
            emit: () => {},
          },
          state: {
            workspace: workspaceId,
            userId: accountId,
            workspaceReadOnly: false,
            workspaceMode: 'e2ee',
            metaReplica: {
              flock: sessFlock,
              client: {
                append: async () => {
                  metaAppends += 1;
                  return { ok: true };
                },
              },
            },
            unhealthy: new Set(),
            catalogs: new Map(),
            machineReplicas: new Map([['m-1', mFlock]]),
            presence: { machines: { 'm-1': { online: true } } },
          },
          getGrant: makeGrantFor(guestSession),
          e2ee: guestSession,
          publish: () => {},
          publishSubscriptions: () => {},
          emitSession: () => {},
          markDispatch: async () => {},
        },
        () => ({}),
      );
      const createGuestRes = await sessionHandlers.get('createSession')({
        workspaceId,
        sessionId: crypto.randomUUID(),
        machineId: 'm-1',
        agentConfigId: 'agent-m-1',
        preferRoost: true,
        title: 'Guest Create Must Fail',
      });
      assert.equal(createGuestRes.state, 'rejected');
      assert.equal(
        metaAppends,
        0,
        'requireWritableWorkspace must reject guest createSession before touching metaReplica',
      );
      await assert.rejects(
        () =>
          sessionHandlers.get('respondPermission')({
            sessionId,
            entryId: assistantTurnId,
            itemId: 'tc-cat9',
            requestId,
            optionId: 'allow_once',
          }),
        (err) => err?.message === 'workspace_read_only',
      );

      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 9b (P2-1): Owner session with e2eeRoostSupported === false rejects all write paths with roost_input_unsupported.
      rt.setE2eeRpcSession(ownerSession);
      const unsupportedEvents = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrantFor(ownerSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            unsupportedEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: false,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          unsupportedEvents.some(
            (e) => e.status === 'live' && (e.entries?.length ?? 0) >= 2,
          ),
        6_000,
      );
      const unsupSend = await rt.sendTurn({
        sessionId,
        machineId: 'm-1',
        userId: accountId,
        cliType: 'codex',
        agentType: 'codex',
        text: 'unsup-send',
        guide: true,
      });
      assert.equal(unsupSend.state, 'not_sent');
      assert.equal(unsupSend.reason, 'roost_input_unsupported');
      await assert.rejects(
        () =>
          rt.respondPermission({
            sessionId,
            entryId: assistantTurnId,
            itemId: 'tc-cat9',
            requestId,
            optionId: 'allow_once',
          }),
        (err) => err?.message === 'roost_input_unsupported',
      );
      await assert.rejects(
        () =>
          rt.writeNoticeMeta({
            sessionId,
            entryId: assistantTurnId,
            itemId: `idx:${assistantTurnId}:1`,
            name: 'agent_role_proposal',
            patch: { outcome: 'dismissed' },
          }),
        (err) => err?.message === 'roost_input_unsupported',
      );
      const unsupPromote = await rt.manageMessageQueue({
        action: 'send',
        sessionId,
        machineId: 'm-1',
        itemId: queuedItemId,
        userId: accountId,
      });
      assert.equal(unsupPromote.state, 'rejected');
      assert.equal(unsupPromote.reason, 'roost_input_unsupported');
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 9c (P2-2): stopEncryptedRoostSessionsForWorkspace synchronously emits 'offline'
      // for BOTH foreground and background retained sessions (zero 1s timer leak!).
      const bgEvents = [];
      const fgEvents = [];
      const bgSessionId = 'sess-cat9-bg';
      const fgSessionId = sessionId;
      // Create empty :sh: and :s: streams for bgSessionId so its initial Roost sync reaches live cleanly.
      const bgPutSh = await fetch(
        `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(rt.getLoroSessionHistoryStreamId(workspaceId, bgSessionId))}`,
        { method: 'PUT' },
      );
      assert.ok(bgPutSh.ok);
      const bgPutControl = await fetch(
        `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(`${workspaceId}:s:${bgSessionId}`)}`,
        { method: 'PUT' },
      );
      assert.ok(bgPutControl.ok);
      await rt.ensureSession(
        bgSessionId,
        workspaceId,
        makeGrantFor(ownerSession),
        (evt) => {
          if (
            (evt.type === 'session' || evt.type === 'sessionCache') &&
            evt.session
          ) {
            bgEvents.push({
              eventType: evt.type,
              ...JSON.parse(evt.session),
            });
          }
        },
        async () => {},
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await rt.openSession(
        fgSessionId,
        workspaceId,
        makeGrantFor(ownerSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            fgEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          fgEvents.some((e) => e.status === 'live') &&
          bgEvents.some((e) => e.status === 'live'),
        6_000,
        () =>
          JSON.stringify({
            fg: fgEvents.map((e) => [e.status, e.reason]),
            bg: bgEvents.map((e) => [e.status, e.reason]),
          }),
      );
      const bgCountBefore = bgEvents.length;
      const fgCountBefore = fgEvents.length;
      // Call synchronously — must flush BOTH immediately without awaiting any timer!
      rt.stopEncryptedRoostSessionsForWorkspace(
        workspaceId,
        'e2ee_device_revoked',
      );
      const bgOffline = bgEvents
        .slice(bgCountBefore)
        .find((e) => e.status === 'offline');
      const fgOffline = fgEvents
        .slice(fgCountBefore)
        .find((e) => e.status === 'offline');
      assert.equal(bgOffline?.reason, 'e2ee_device_revoked');
      assert.equal(fgOffline?.reason, 'e2ee_device_revoked');
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 10: WebSocket transport (`webSocketEnabled: true`) & e2ee: pool key
// ---------------------------------------------------------------------------

test(
  'Category 10: encrypted Roost replica with webSocketEnabled:true uses isolated e2ee: wsAuthPoolKey and exchanges encrypted LSCE updates over loro-ds-v1.1 WebSocket',
  withBrowserGlobals(async () => {
    const { accountId, workspaceId, sessionA, sessionB } =
      await createPairedWorkspacePair('k97a1b2c3d4e510');
    const sessionId = 'sess-cat10-ws';
    const streamId = getLoroSessionHistoryStreamId(workspaceId, sessionId);
    const server = await startLocalStreamsHttpServer();

    const prevWs = globalThis.WebSocket;
    const prevFetch = globalThis.fetch;
    const wsConnections = [];
    const wsJoins = [];
    const wsAppends = [];
    const wsAuthTokens = [];

    class SyntheticLoroDsWebSocket {
      constructor(url) {
        this.url = url;
        this.binaryType = '';
        this.protocol = 'loro-ds-v1.1';
        this.onopen = null;
        this.onmessage = null;
        this.onclose = null;
        this.onerror = null;
        this.closed = false;
        this.aliases = new Map();
        wsConnections.push(this);
        queueMicrotask(() => {
          if (!this.closed) this.onopen?.({});
        });
      }
      push(frame) {
        const encoded = encodeServerFrame(frame, true);
        queueMicrotask(() => {
          if (this.closed) return;
          this.onmessage?.({ data: encoded.slice().buffer });
        });
      }
      send(data) {
        const frame = decodeClientFrame(new Uint8Array(data), true);
        if (frame.type === 'auth') {
          wsAuthTokens.push(frame.token);
          this.push({
            type: 'auth_ok',
            reqId: frame.reqId,
            expiresAtUnixSec: BigInt(Math.floor(Date.now() / 1000) + 3600),
          });
        } else if (frame.type === 'ping') {
          this.push({ type: 'pong', seq: frame.seq });
        } else if (frame.type === 'join') {
          this.aliases.set(frame.alias, frame.stream);
          wsJoins.push({
            bucket: frame.bucket,
            stream: frame.stream,
            ws: this,
          });
          this.push({
            type: 'join_ok',
            alias: frame.alias,
            startOffset: frame.offset ?? 0n,
            streamClosed: false,
            contentType: 'application/octet-stream',
          });
        } else if (frame.type === 'append') {
          wsAppends.push(frame);
          // Mirror the appended encrypted LSCE body into our HTTP server AND push to peers!
          const body = new Uint8Array(frame.body);
          server.seedRawChunk(
            frame.bucket ?? 'lody-ec',
            frame.stream ?? streamId,
            body,
          );
          this.push({
            type: 'ack',
            reqId: frame.reqId,
            nextOffset: BigInt(body.byteLength),
            created: false,
            duplicate: false,
          });
        } else if (frame.type === 'leave') {
          this.push({
            type: 'left',
            alias: frame.alias,
            serverInitiated: false,
          });
        }
      }
      close(code = 1000) {
        if (this.closed) return;
        this.closed = true;
        queueMicrotask(() => this.onclose?.({ code }));
      }
    }

    globalThis.WebSocket = SyntheticLoroDsWebSocket;
    globalThis.fetch = async (input, init) => {
      let href;
      if (typeof input === 'string') {
        href = input;
      } else if (input instanceof URL) {
        href = input.href;
      } else {
        href = input.url;
      }
      const url = new URL(href);
      if (url.pathname === '/ds/ws') {
        return new Response(null, {
          status: 426,
          headers: { 'Sec-WebSocket-Protocol': 'loro-ds-v1.1' },
        });
      }
      return prevFetch(input, init);
    };

    const ctrlEnc = new AbortController();
    const ctrlPlain = new AbortController();
    const ctrlPeer = new AbortController();
    const encReplica = acquireMobileRoostReplica({
      accountId,
      workspaceId,
      sessionId,
      encrypted: true,
      e2eeSession: sessionA,
      getGrant: async () => ({
        token: 'tok-ws-e2ee',
        gatewayBaseUrl: server.baseUrl,
        bucketId: 'lody-ec',
        encrypted: true,
      }),
      signal: ctrlEnc.signal,
      webSocketEnabled: true,
    });
    // Plaintext replica on a separate workspace/session sharing the same gateway must NOT
    // share the `e2ee:` WebSocket auth pool with the encrypted replica!
    const plainReplica = acquireMobileRoostReplica({
      accountId,
      workspaceId,
      sessionId: 'sess-cat10-plain',
      encrypted: false,
      getGrant: async () => ({
        token: 'tok-ws-plain',
        gatewayBaseUrl: server.baseUrl,
        bucketId: LORO_STREAMS_BUCKET_ID,
        encrypted: false,
      }),
      signal: ctrlPlain.signal,
      webSocketEnabled: true,
    });

    try {
      const turnId = crypto.randomUUID();
      const wsEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'encrypted-over-ws-canary' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'encrypted-over-ws-canary',
            inputBlocks: [{ type: 'text', text: 'encrypted-over-ws-canary' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: turnId,
      });
      const accepted = await encReplica.replica.acceptUserTurn(wsEntry);
      assert.equal(
        await accepted.waitForUploadAck(5_000, ctrlEnc.signal),
        true,
      );

      // Force plaintext replica to open its own WebSocket auth connection as well.
      const plainEntry = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...buildPendingUserHistoryEntry({
          userId: accountId,
          inputBlocks: [{ type: 'text', text: 'plaintext-ws-pool-check' }],
          timestamp: new Date().toISOString(),
          status: 'pending',
          inputConfig: {
            prompt: 'plaintext-ws-pool-check',
            inputBlocks: [{ type: 'text', text: 'plaintext-ws-pool-check' }],
            cliType: 'codex',
            agentType: 'codex',
          },
        }),
        id: crypto.randomUUID(),
      });
      const plainAccepted =
        await plainReplica.replica.acceptUserTurn(plainEntry);
      assert.equal(
        await plainAccepted.waitForUploadAck(5_000, ctrlPlain.signal),
        true,
      );

      await waitUntil(
        () =>
          wsAuthTokens.includes('tok-ws-e2ee') &&
          wsAuthTokens.includes('tok-ws-plain'),
        5_000,
        () =>
          JSON.stringify({ wsAuthTokens, wsConnections: wsConnections.length }),
      );
      assert.ok(
        wsConnections.length >= 2,
        'encrypted and plaintext replicas must open isolated WebSocket auth pools (e2ee: vs plain)',
      );
      assert.ok(
        wsJoins.some((j) => {
          const decoded = decodeURIComponent(j.stream);
          return decoded.includes('lody-ec') && decoded.includes(streamId);
        }),
        `encrypted Roost replica must join its :sh: stream over WebSocket (got: ${JSON.stringify(wsJoins.map((j) => j.stream))})`,
      );
      // Verify peer device B decrypts the turn written by device A, and wire frames contain zero plaintext!
      const peerReplica = acquireMobileRoostReplica({
        accountId,
        workspaceId,
        sessionId,
        encrypted: true,
        e2eeSession: sessionB,
        getGrant: async () => ({
          token: 'tok-ws-peer',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: ctrlPeer.signal,
        webSocketEnabled: false,
      });
      try {
        const peerTurns = await waitUntil(async () => {
          const turns = await peerReplica.replica.readPublishedSnapshot();
          return turns.some((t) => t.id === turnId) ? turns : null;
        }, 5_000);
        assert.equal(
          peerTurns.find((t) => t.id === turnId)?.items?.[0]?.text,
          'encrypted-over-ws-canary',
        );
        for (const append of wsAppends) {
          assert.equal(
            containsAsciiBytes(
              new Uint8Array(append.body),
              'encrypted-over-ws-canary',
            ),
            false,
          );
        }
      } finally {
        ctrlPeer.abort();
        peerReplica.release();
      }
    } finally {
      ctrlEnc.abort();
      ctrlPlain.abort();
      encReplica.release();
      plainReplica.release();
      globalThis.WebSocket = prevWs;
      globalThis.fetch = prevFetch;
      await disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 11: Round 3 audit verification — P1-1 tampered ciphertext/signature
// (0 ledger refreshes), P1-2 uniform HTTP/SSE/WS terminal protection refusal,
// P2-1 idempotent same-identity installUnlockedMaterial keeps sessions live,
// and P2-2 >40-turn refreshMetadata stops cleanly on terminal E2EE failure
// ---------------------------------------------------------------------------

test(
  'Category 11: tampered LSCE v2 frames fail closed with 0 ledger refreshes; HTTP, SSE, and WebSocket terminate on plaintext/invalid/snapshot; idempotent material re-install keeps sessions alive; >40-turn metadata stops retrying',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const accountId = 'k97a1b2c3d4e511';
    const env = makeInMemoryE2eeCloud(accountId);
    const bridge = env.makeDeviceBridge();
    const e2eeSession = new rt.E2eeSessionController(bridge);
    const onboarding = rt.createE2eeOnboardingController({
      bridge,
      session: e2eeSession,
      getAccountId: () => accountId,
    });
    const created = await onboarding.handlers.e2eeCreateWorkspace({
      name: 'Cat11 Vault',
      recoveryPassword: 'strong-passphrase-cat11',
    });
    const workspaceId = created.workspaceId;
    rt.setE2eeRpcSession(e2eeSession);

    const server = await startLocalStreamsHttpServer();
    const makeGrant = () => async () => ({
      token: 'tok-cat11',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: e2eeSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    const sealValidLsceEnvelope = async (sid, text) => {
      const provider = rt.createRoostPayloadProtectionProvider(
        e2eeSession,
        workspaceId,
        sid,
      );
      const producer = await createRoostFrameProducer(workspaceId, sid, 0x77, {
        dbName: rt.encryptedRoostReplicaDbName(
          `cat11-prod:${workspaceId}:${sid}`,
        ),
      });
      try {
        const items = await producer.acceptTurn({
          id: crypto.randomUUID(),
          role: 'user',
          timestamp: '2026-06-02T00:00:00.000Z',
          status: 'handled',
          userId: accountId,
          items: [{ type: 'text', text }],
        });
        const sealed = await provider.seal({
          plaintext: encodeRoostStreamItems(items),
          context: {
            protocol: 'loro-streams-crdt-payload-protection',
            version: 2,
            kind: 'update_batch',
          },
          additionalData: () => lsceUpdateBatchAad(),
        });
        const envBytes = new Uint8Array(
          LSCE_UPDATE_BATCH_PREFIX.byteLength + sealed.sealed.byteLength,
        );
        envBytes.set(LSCE_UPDATE_BATCH_PREFIX, 0);
        envBytes.set(sealed.sealed, LSCE_UPDATE_BATCH_PREFIX.byteLength);
        return envBytes;
      } finally {
        await producer.close();
      }
    };

    const ensureControlStream = async (sid) => {
      const putRes = await fetch(
        `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(`${workspaceId}:s:${sid}`)}`,
        { method: 'PUT' },
      );
      assert.ok(putRes.ok);
    };

    try {
      // 11a (P1-1): Tampered signature on valid LSCE v2 envelope -> offline 'bad-content-signature' with 0 history RPCs!
      const sidBadSig = 'sess-cat11-badsig';
      await ensureControlStream(sidBadSig);
      const badSigEnv = await sealValidLsceEnvelope(sidBadSig, 'tamper-sig');
      // Last 96 bytes of Content v1 frame are the P-384 signature; flip the final byte.
      badSigEnv[badSigEnv.byteLength - 1] ^= 0xff;
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidBadSig),
        encodeRoostStreamItems([badSigEnv]),
      );

      const historyBeforeSig = env.cloudCalls.filter(
        (p) => p === 'e2eeWorkspaces:history',
      ).length;
      const sigEvents = [];
      await rt.openSession(
        sidBadSig,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            sigEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      const sigOffline = await waitUntil(
        () => sigEvents.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(sigEvents.map((e) => [e.status, e.reason])),
      );
      assert.equal(sigOffline.reason, 'bad-content-signature');
      assert.equal(
        env.cloudCalls.filter((p) => p === 'e2eeWorkspaces:history').length -
          historyBeforeSig,
        0,
        'bad-content-signature must never loop refreshWorkspaceLedger',
      );
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 11b (P1-1): Cross-session replayed LSCE v2 frame (valid signature for sidA, served on sidB)
      // fails AAD/signature check without looping refreshWorkspaceLedger!
      const sidReplay = 'sess-cat11-replay';
      await ensureControlStream(sidReplay);
      const fromOtherSession = await sealValidLsceEnvelope(
        'sess-cat11-origin',
        'replayed-across-sessions',
      );
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidReplay),
        encodeRoostStreamItems([fromOtherSession]),
      );
      const historyBeforeReplay = env.cloudCalls.filter(
        (p) => p === 'e2eeWorkspaces:history',
      ).length;
      const replayEvents = [];
      await rt.openSession(
        sidReplay,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            replayEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      const replayOffline = await waitUntil(
        () => replayEvents.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(replayEvents.map((e) => [e.status, e.reason])),
      );
      assert.ok(
        replayOffline.reason === 'bad-content-signature' ||
          replayOffline.reason === 'content-authentication-failed',
        `expected immutable crypto failure code on cross-session replay, got ${replayOffline.reason}`,
      );
      assert.equal(
        env.cloudCalls.filter((p) => p === 'e2eeWorkspaces:history').length -
          historyBeforeReplay,
        0,
      );
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 11c (P1-2 HTTP): wrong_payload_kind (LSCE snapshot kind=2) and invalid_envelope (LSCE v99)
      for (const [sidCase, badEnv, expectedCode] of [
        [
          'sess-cat11-snap-kind',
          new Uint8Array([
            0x4c, 0x53, 0x43, 0x45, 2, 2, 0, 1, 0, 0, 4, 1, 2, 3,
          ]),
          'wrong_payload_kind',
        ],
        [
          'sess-cat11-bad-ver',
          new Uint8Array([0x4c, 0x53, 0x43, 0x45, 99, 1, 0, 1, 0, 0, 3, 1, 2]),
          'invalid_envelope',
        ],
      ]) {
        await ensureControlStream(sidCase);
        server.seedRawChunk(
          'lody-ec',
          rt.getLoroSessionHistoryStreamId(workspaceId, sidCase),
          encodeRoostStreamItems([badEnv]),
        );
        const caseEvents = [];
        await rt.openSession(
          sidCase,
          workspaceId,
          makeGrant(),
          (evt) => {
            if (evt.type === 'session' && evt.session) {
              caseEvents.push(JSON.parse(evt.session));
            }
          },
          async () => {},
          true,
          () => ({
            backend: 'roost',
            accountId,
            machineId: 'm-1',
            protocolSupported: true,
            encrypted: true,
            e2eeRoostSupported: true,
            isCurrent: () => true,
          }),
        );
        const caseOffline = await waitUntil(
          () => caseEvents.find((e) => e.status === 'offline'),
          5_000,
          () => JSON.stringify(caseEvents.map((e) => [e.status, e.reason])),
        );
        assert.equal(caseOffline.reason, expectedCode);
        rt.stopSessions();
        await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);
      }

      // 11d (P1-2 Live SSE): live text/event-stream plaintext injection terminates immediately!
      const sidSse = 'sess-cat11-sse-plain';
      await ensureControlStream(sidSse);
      const sseValid = await sealValidLsceEnvelope(sidSse, 'initial-valid-sse');
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidSse),
        encodeRoostStreamItems([sseValid]),
      );
      const sseEvents = [];
      await rt.openSession(
        sidSse,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            sseEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(() => sseEvents.some((e) => e.status === 'live'), 5_000);

      // Push plaintext directly over the open live SSE stream!
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidSse),
        encodeRoostStreamItems([
          new TextEncoder().encode('live-sse-plaintext-injection'),
        ]),
      );
      const sseOffline = await waitUntil(
        () => sseEvents.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(sseEvents.map((e) => [e.status, e.reason])),
      );
      assert.equal(sseOffline.reason, 'plaintext_forbidden');
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 11e (P1-2 Live WebSocket): live loro-ds-v1.1 WS plaintext injection terminates immediately!
      const sidWs = 'sess-cat11-ws-plain';
      const wsStreamId = getLoroSessionHistoryStreamId(workspaceId, sidWs);
      const prevWs = globalThis.WebSocket;
      const prevFetch = globalThis.fetch;
      let joinedWs;
      let joinedAlias;
      let wsOpenCount = 0;

      class PlaintextInjectionWs {
        constructor(url) {
          wsOpenCount += 1;
          this.url = url;
          this.binaryType = '';
          this.protocol = 'loro-ds-v1.1';
          this.onopen = null;
          this.onmessage = null;
          this.onclose = null;
          this.onerror = null;
          this.closed = false;
          queueMicrotask(() => {
            if (!this.closed) this.onopen?.({});
          });
        }
        push(frame) {
          const encoded = encodeServerFrame(frame, true);
          queueMicrotask(() => {
            if (this.closed) return;
            this.onmessage?.({ data: encoded.slice().buffer });
          });
        }
        send(data) {
          const frame = decodeClientFrame(new Uint8Array(data), true);
          if (frame.type === 'auth') {
            this.push({
              type: 'auth_ok',
              reqId: frame.reqId,
              expiresAtUnixSec: BigInt(Math.floor(Date.now() / 1000) + 3600),
            });
          } else if (frame.type === 'ping') {
            this.push({ type: 'pong', seq: frame.seq });
          } else if (frame.type === 'join') {
            if (decodeURIComponent(frame.stream).includes(wsStreamId)) {
              joinedWs = this;
              joinedAlias = frame.alias;
            }
            this.push({
              type: 'join_ok',
              alias: frame.alias,
              startOffset: frame.offset ?? 0n,
              streamClosed: false,
              contentType: 'application/octet-stream',
            });
          } else if (frame.type === 'leave') {
            this.push({
              type: 'left',
              alias: frame.alias,
              serverInitiated: false,
            });
          }
        }
        close(code = 1000) {
          if (this.closed) return;
          this.closed = true;
          queueMicrotask(() => this.onclose?.({ code }));
        }
      }

      globalThis.WebSocket = PlaintextInjectionWs;
      globalThis.fetch = async (input, init) => {
        let href;
        if (typeof input === 'string') {
          href = input;
        } else if (input instanceof URL) {
          href = input.href;
        } else {
          href = input.url;
        }
        const url = new URL(href);
        if (url.pathname === '/ds/ws') {
          return new Response(null, {
            status: 426,
            headers: { 'Sec-WebSocket-Protocol': 'loro-ds-v1.1' },
          });
        }
        return prevFetch(input, init);
      };

      const wsCtrl = new AbortController();
      const wsSyncPhases = [];
      // Seed valid initial stream entry so WS joins live cleanly.
      const wsSeed = await sealValidLsceEnvelope(sidWs, 'initial-valid-ws');
      server.seedRawChunk(
        'lody-ec',
        wsStreamId,
        encodeRoostStreamItems([wsSeed]),
      );
      const wsReader = rt.createUpstreamRoostHistory({
        accountId,
        workspaceId,
        sessionId: sidWs,
        encrypted: true,
        e2eeSession,
        getGrant: async () => ({
          token: 'tok-ws-inject',
          gatewayBaseUrl: server.baseUrl,
          bucketId: 'lody-ec',
          encrypted: true,
        }),
        signal: wsCtrl.signal,
        webSocketEnabled: true,
        onHistorySync: (s) => wsSyncPhases.push(s.phase),
      });
      try {
        await wsReader.latest();
        await waitUntil(
          () => joinedWs !== undefined && joinedAlias !== undefined,
          5_000,
        );
        const wsPlainPayload = encodeRoostStreamItems([
          new TextEncoder().encode('live-ws-plaintext-injection'),
        ]);
        joinedWs.push({
          type: 'data',
          alias: joinedAlias,
          nextOffset: BigInt(wsPlainPayload.byteLength + 500),
          upToDate: true,
          streamClosed: false,
          checkpoint: true,
          messages: [wsPlainPayload],
        });
        await waitUntil(
          () => wsReader.getTerminalError()?.code === 'plaintext_forbidden',
          5_000,
          () =>
            JSON.stringify({
              phases: wsSyncPhases,
              terminal: wsReader.getTerminalError()?.code,
            }),
        );
        assert.ok(wsSyncPhases.includes('refused'));
        const wsOpensAtRefusal = wsOpenCount;
        await new Promise((resolve) => setTimeout(resolve, 150));
        assert.equal(
          wsOpenCount,
          wsOpensAtRefusal,
          'refused encrypted WS replica must not reconnect in a loop',
        );
      } finally {
        wsCtrl.abort();
        wsReader.dispose();
        globalThis.WebSocket = prevWs;
        globalThis.fetch = prevFetch;
        await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
          deleteDatabase: true,
        });
      }

      // 11f (P2-1): Idempotent same-identity installUnlockedMaterial (as invoked by
      // scopeChanged === false start -> activateWorkspace) does NOT fire
      // onWorkspaceDeactivated and keeps open encrypted Roost sessions live & writable!
      const sidIdemp = 'sess-cat11-idempotent';
      await ensureControlStream(sidIdemp);
      const idempSeed = await sealValidLsceEnvelope(sidIdemp, 'idemp-initial');
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidIdemp),
        encodeRoostStreamItems([idempSeed]),
      );
      const deactivatedEvents = [];
      e2eeSession.onWorkspaceDeactivated((wsId) =>
        deactivatedEvents.push(wsId),
      );
      const idempEvents = [];
      await rt.openSession(
        sidIdemp,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            idempEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () => idempEvents.some((e) => e.status === 'live'),
        5_000,
      );

      // Re-install a fresh material object with the EXACT same workspace/account/genesis/device/encryptionSeed.
      const currentMat = e2eeSession.requireUnlocked(workspaceId);
      e2eeSession.installUnlockedMaterial({
        workspaceId: currentMat.workspaceId,
        accountId: currentMat.accountId,
        genesisHash: currentMat.genesisHash,
        epoch: currentMat.epoch,
        deviceId: currentMat.deviceId,
        safetyNumber: currentMat.safetyNumber,
        seeds: {
          signatureSeed: new Uint8Array(currentMat.seeds.signatureSeed),
          encryptionSeed: new Uint8Array(currentMat.seeds.encryptionSeed),
          transportSeed: new Uint8Array(currentMat.seeds.transportSeed),
        },
        epochKeys: new Map(
          [...currentMat.epochKeys.entries()].map(([k, v]) => [
            k,
            new Uint8Array(v),
          ]),
        ),
        verifiedLedger: currentMat.verifiedLedger,
      });
      assert.equal(
        deactivatedEvents.length,
        0,
        'idempotent same-identity installUnlockedMaterial must not emit workspaceDeactivated',
      );
      assert.equal(
        idempEvents.some((e) => e.status === 'offline'),
        false,
        'open encrypted Roost session must stay live on idempotent re-install',
      );
      // Confirm session is still live and accepts writes after idempotent material refresh.
      const sendAfterIdemp = await rt.sendTurn({
        sessionId: sidIdemp,
        machineId: 'm-1',
        userId: accountId,
        cliType: 'codex',
        agentType: 'codex',
        text: 'still-writable-after-idempotent-start',
      });
      assert.ok(
        sendAfterIdemp.state === 'accepted' ||
          sendAfterIdemp.state === 'uploaded',
        `expected writable send after idempotent start, got ${JSON.stringify(sendAfterIdemp)}`,
      );
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);

      // 11g (P2-2): >40-turn encrypted Roost session stops refreshMetadata cleanly
      // on terminal E2EE failure (zero background retry loop!).
      const sidMany = 'sess-cat11-gt40';
      await ensureControlStream(sidMany);
      const manyProvider = rt.createRoostPayloadProtectionProvider(
        e2eeSession,
        workspaceId,
        sidMany,
      );
      const manyProducer = await createRoostFrameProducer(
        workspaceId,
        sidMany,
        0x79,
        {
          dbName: rt.encryptedRoostReplicaDbName(
            `cat11-gt40:${workspaceId}:${sidMany}`,
          ),
        },
      );
      try {
        // Seed 45 turns across two chunks so latest() returns 40 turns with hasMore: true
        // and triggers refreshMetadata('full') -> reader.metadata()!
        const olderItems = [];
        for (let i = 0; i < 20; i += 1) {
          const batch = await manyProducer.acceptTurn({
            id: `turn-old-${String(i).padStart(3, '0')}`,
            role: 'user',
            timestamp: `2026-06-02T00:00:${String(i).padStart(2, '0')}.000Z`,
            status: 'handled',
            userId: accountId,
            items: [{ type: 'text', text: `older turn ${i}` }],
          });
          olderItems.push(...batch);
        }
        const newerItems = [];
        for (let i = 20; i < 45; i += 1) {
          const batch = await manyProducer.acceptTurn({
            id: `turn-new-${String(i).padStart(3, '0')}`,
            role: 'user',
            timestamp: `2026-06-02T00:01:${String(i - 20).padStart(2, '0')}.000Z`,
            status: 'handled',
            userId: accountId,
            items: [{ type: 'text', text: `newer turn ${i}` }],
          });
          newerItems.push(...batch);
        }
        const sealChunk = async (items) => {
          const sealed = await manyProvider.seal({
            plaintext: encodeRoostStreamItems(items),
            context: {
              protocol: 'loro-streams-crdt-payload-protection',
              version: 2,
              kind: 'update_batch',
            },
            additionalData: () => lsceUpdateBatchAad(),
          });
          const envBytes = new Uint8Array(
            LSCE_UPDATE_BATCH_PREFIX.byteLength + sealed.sealed.byteLength,
          );
          envBytes.set(LSCE_UPDATE_BATCH_PREFIX, 0);
          envBytes.set(sealed.sealed, LSCE_UPDATE_BATCH_PREFIX.byteLength);
          return encodeRoostStreamItems([envBytes]);
        };
        // Seed the older chunk with a plaintext payload so backward metadata backfill
        // hits plaintext_forbidden while the newer chunk (40+ window) boots cleanly,
        // OR seed both valid chunks then inject plaintext over live SSE!
        const manyStreamId = rt.getLoroSessionHistoryStreamId(
          workspaceId,
          sidMany,
        );
        server.seedRawChunk(
          'lody-ec',
          manyStreamId,
          await sealChunk(olderItems),
        );
        server.seedRawChunk(
          'lody-ec',
          manyStreamId,
          await sealChunk(newerItems),
        );
      } finally {
        await manyProducer.close();
      }

      const manyEvents = [];
      await rt.openSession(
        sidMany,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            manyEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          manyEvents.some(
            (e) => e.status === 'live' && e.historyHasMore === true,
          ),
        20_000,
        () =>
          JSON.stringify(
            manyEvents.map((e) => [e.status, e.reason, e.historyHasMore]),
          ),
      );
      // Inject a terminal plaintext frame over live SSE; verify offline AND zero post-offline metadata/stream retry requests!
      const manyPath = `/ds/lody-ec/${encodeURIComponent(rt.getLoroSessionHistoryStreamId(workspaceId, sidMany))}`;
      server.seedRawChunk(
        'lody-ec',
        rt.getLoroSessionHistoryStreamId(workspaceId, sidMany),
        encodeRoostStreamItems([
          new TextEncoder().encode('gt40-terminal-plaintext'),
        ]),
      );
      const manyOffline = await waitUntil(
        () => manyEvents.find((e) => e.status === 'offline'),
        5_000,
        () => JSON.stringify(manyEvents.map((e) => [e.status, e.reason])),
      );
      assert.equal(manyOffline.reason, 'plaintext_forbidden');
      const reqsAtOffline = server.requestedPaths.filter(
        (r) => r.pathname === manyPath,
      ).length;
      await new Promise((resolve) => setTimeout(resolve, 1_200));
      const reqsAfterWait = server.requestedPaths.filter(
        (r) => r.pathname === manyPath,
      ).length;
      assert.equal(
        reqsAfterWait,
        reqsAtOffline,
        'terminal E2EE failure on >40-turn session must stop refreshMetadata retries cleanly',
      );
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

// ---------------------------------------------------------------------------
// Category 12: Track-2 runtime regressions (guest read-only copy, editSession,
// steerReceipts pre-write safety, onWorkspaceDeleted lifecycle flush, queued
// sendTurn & interrupt steer gating, upfront decideProposal accept refusal)
// ---------------------------------------------------------------------------

async function setupCat12Workspace(rt, label, { withGuest = false } = {}) {
  const ownerAccountId = `k97a1b2c3d4${label}`;
  const guestAccountId = `k97a1b2c3d5${label}`;
  const env = makeInMemoryE2eeCloud(ownerAccountId);
  const bridgeOwner = env.makeDeviceBridge();
  const ownerSession = new rt.E2eeSessionController(bridgeOwner);
  const onboarding = rt.createE2eeOnboardingController({
    bridge: bridgeOwner,
    session: ownerSession,
    getAccountId: () => ownerAccountId,
  });
  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: `Vault ${label}`,
    recoveryPassword: `strong-passphrase-${label}`,
  });
  const workspaceId = created.workspaceId;
  const ownerMaterial = ownerSession.requireUnlocked(workspaceId);
  const upstream = await rt.loadUpstreamE2ee();

  let guestSession;
  if (withGuest) {
    const { e2eeProtocol } = upstream;
    const ownerKeySet = e2eeProtocol.deriveDeviceKeySet(ownerMaterial.seeds);
    assert.equal(ownerKeySet._tag, 'Success');
    const ownerDeviceIdVal = e2eeProtocol.Bytes.deviceId(
      rt.hexToBytes(ownerMaterial.deviceId),
    );
    assert.equal(ownerDeviceIdVal._tag, 'Success');

    const guestSeeds = {
      signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
      encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
      transportSeed: crypto.getRandomValues(new Uint8Array(32)),
    };
    const guestKeySet = e2eeProtocol.deriveDeviceKeySet(guestSeeds);
    assert.equal(guestKeySet._tag, 'Success');
    const guestDeviceId = rt.bytesToHex(guestKeySet.success.deviceId);
    const guestMembershipId = e2eeProtocol.Bytes.membershipId(
      crypto.getRandomValues(new Uint8Array(16)),
    );
    const guestRequestId = e2eeProtocol.Bytes.requestId(
      crypto.getRandomValues(new Uint8Array(16)),
    );
    const guestUserId = e2eeProtocol.accountUserId(guestAccountId);
    assert.equal(guestMembershipId._tag, 'Success');
    assert.equal(guestRequestId._tag, 'Success');
    assert.equal(guestUserId._tag, 'Success');
    const guestPossessionDigest = e2eeProtocol.possessionDigestOf(
      crypto.getRandomValues(new Uint8Array(32)),
    );

    const signOwnerLedgerCommand = async (ledger, command) => {
      const prepared = e2eeProtocol.prepareLedgerCommand(
        ledger,
        ownerDeviceIdVal.success,
        command,
      );
      assert.equal(prepared._tag, 'Success');
      const recordBytes = await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const signer = yield* e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: ownerMaterial.seeds.signatureSeed,
              encryptionPublicKey:
                ownerKeySet.success.bundle.encryptionPublicKey,
              transportPublicKey: ownerKeySet.success.bundle.transportPublicKey,
            });
            return yield* e2eeProtocol.signLedgerRecord(
              prepared.success,
              signer,
            );
          }),
        ),
      );
      env.workspaces
        .get(workspaceId)
        .recordsHex.push(rt.bytesToHex(recordBytes));
      const nextHead = e2eeProtocol.hashRecordBytes(recordBytes);
      const extended = e2eeProtocol.extendLedger(ledger, [recordBytes], {
        head: nextHead,
        length: Number(ledger.length) + 1,
      });
      assert.equal(extended._tag, 'Success');
      return extended.success;
    };

    await rt.appendDueWriterPrefixes(bridgeOwner, upstream, ownerMaterial);
    let guestVerifiedLedger = await signOwnerLedgerCommand(
      ownerMaterial.verifiedLedger,
      {
        _tag: 'AdmitMember',
        membershipId: guestMembershipId.success,
        request: {
          requestId: guestRequestId.success,
          userId: guestUserId.success,
          keyBundle: guestKeySet.success.bundle,
          expiresAt: null,
          possessionDigest: guestPossessionDigest,
        },
      },
    );
    guestVerifiedLedger = await signOwnerLedgerCommand(guestVerifiedLedger, {
      _tag: 'SetRole',
      membershipId: guestMembershipId.success,
      role: 'guest',
    });
    ownerMaterial.verifiedLedger = guestVerifiedLedger;

    guestSession = new rt.E2eeSessionController(env.makeDeviceBridge());
    guestSession.installUnlockedMaterial({
      workspaceId: ownerMaterial.workspaceId,
      accountId: guestAccountId,
      genesisHash: ownerMaterial.genesisHash,
      epoch: ownerMaterial.epoch,
      deviceId: guestDeviceId,
      seeds: guestSeeds,
      epochKeys: new Map(
        [...ownerMaterial.epochKeys.entries()].map(([k, v]) => [
          k,
          new Uint8Array(v),
        ]),
      ),
      verifiedLedger: guestVerifiedLedger,
    });
    assert.equal(guestSession.canWriteWorkspace(workspaceId), false);
  }

  return {
    env,
    workspaceId,
    ownerAccountId,
    guestAccountId,
    ownerSession,
    ownerMaterial,
    guestSession,
  };
}

async function seedEncryptedCat12Session({
  rt,
  server,
  ownerSession,
  workspaceId,
  sessionId,
  seedTag,
  turns,
  queuedItem,
}) {
  const ownerProvider = rt.createRoostPayloadProtectionProvider(
    ownerSession,
    workspaceId,
    sessionId,
  );
  const seedProducer = await createRoostFrameProducer(
    workspaceId,
    sessionId,
    seedTag,
    {
      dbName: rt.encryptedRoostReplicaDbName(
        `cat12-seed:${workspaceId}:${sessionId}`,
      ),
    },
  );
  try {
    const allItems = [];
    for (const turn of turns) {
      const items = await seedProducer.acceptTurn(turn);
      allItems.push(...items);
    }
    const sealedSeed = await ownerProvider.seal({
      plaintext: encodeRoostStreamItems(allItems),
      context: {
        protocol: 'loro-streams-crdt-payload-protection',
        version: 2,
        kind: 'update_batch',
      },
      additionalData: () => lsceUpdateBatchAad(),
    });
    const lsceSeed = new Uint8Array(
      LSCE_UPDATE_BATCH_PREFIX.byteLength + sealedSeed.sealed.byteLength,
    );
    lsceSeed.set(LSCE_UPDATE_BATCH_PREFIX, 0);
    lsceSeed.set(sealedSeed.sealed, LSCE_UPDATE_BATCH_PREFIX.byteLength);
    server.seedRawChunk(
      'lody-ec',
      rt.getLoroSessionHistoryStreamId(workspaceId, sessionId),
      encodeRoostStreamItems([lsceSeed]),
    );
  } finally {
    await seedProducer.close();
  }

  const controlDoc = new LoroDoc();
  if (queuedItem) {
    const mqItem = controlDoc.getMovableList('mq').pushContainer(new LoroMap());
    mqItem.set('cid', queuedItem.id);
    mqItem.set('userTurnId', queuedItem.id);
    mqItem.set('task', queuedItem.task);
    mqItem.set('userId', queuedItem.userId);
    mqItem.set('timestamp', queuedItem.timestamp);
    const mqCfg = mqItem.setContainer('acpSessionConfig', new LoroMap());
    mqCfg.set('prompt', queuedItem.task);
    mqCfg.set('cliType', 'codex');
    mqCfg.set('agentType', 'codex');
  }
  controlDoc.commit();
  const controlUpdate = controlDoc.export({ mode: 'snapshot' });
  const controlStreamId = `${workspaceId}:s:${sessionId}`;
  const controlClient = rt.wrapProtectedStreamsClient(
    {
      append: async ({ part }) => {
        const res = await fetch(
          `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(controlStreamId)}`,
          {
            method: 'POST',
            headers: { 'content-type': part.contentType },
            body: part.body,
          },
        );
        return { ok: res.ok, result: { code: res.ok ? 'ok' : 'error' } };
      },
      bootstrap: async () => ({
        ok: true,
        result: { updates: [], nextOffset: '0', cursor: '', upToDate: true },
      }),
      readOnce: async () => ({
        ok: true,
        result: { updates: [], nextOffset: '0', cursor: '', upToDate: true },
      }),
    },
    {
      session: ownerSession,
      workspaceId,
      room: rt.streamIdToStreamsRoomIdentity(workspaceId, controlStreamId),
    },
  );
  const appended = await controlClient.append({
    part: {
      contentType: 'application/octet-stream',
      body: rt.encodeFrame(controlUpdate),
    },
  });
  assert.equal(appended.ok, true);
  controlDoc.free();
}

test(
  'Category 12a: E2EE guest keeps read-only sessionWorkspacePath/conversationMarkdown/conversationShareMessages working while writes and locked reads fail closed',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId,
      guestAccountId,
      ownerSession,
      guestSession,
    } = await setupCat12Workspace(rt, 'cat12a', { withGuest: true });
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12a-guest-copy';
    const makeGrantFor = (ctrlSession) => async () => ({
      token: 'tok-cat12a',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ctrlSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x81,
        turns: [
          {
            id: 'u-cat12a-1',
            role: 'user',
            userId: ownerAccountId,
            timestamp: '2026-12-11T08:00:00.000Z',
            status: 'completed',
            items: [{ type: 'text', text: 'Guest readable prompt canary 12a' }],
          },
          {
            id: 'a-cat12a-1',
            role: 'assistant',
            userTurnId: 'u-cat12a-1',
            timestamp: '2026-12-11T08:00:01.000Z',
            finished: true,
            items: [{ type: 'text', text: 'Guest readable reply canary 12a' }],
          },
        ],
      });

      rt.setE2eeRpcSession(guestSession);
      const events = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrantFor(guestSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            events.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId: guestAccountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          events.some(
            (e) =>
              e.status === 'live' &&
              e.entries?.some((t) => t.id === 'a-cat12a-1'),
          ),
        5_000,
      );

      const metaFlock = new Flock();
      metaFlock.set(['e', `session-${sessionId}`], true);
      metaFlock.set(['m', `session-${sessionId}`], {
        id: sessionId,
        machineId: 'm-1',
        title: 'Guest Read Session',
        historyBackend: 'roost',
        cliType: 'builtin',
        agentType: 'codex',
        project: { kind: 'local', localProjectId: 'proj-1' },
      });
      const machineFlock = new Flock();
      machineFlock.set(['localProject', 'proj-1'], {
        rootPath: '/Users/dev/lody-guest-repo',
      });
      const handlers = new Map();
      rt.registerSessions(
        {
          channel: {
            handle: (name, fn) => handlers.set(name, fn),
            emit: () => {},
          },
          state: {
            workspace: workspaceId,
            userId: guestAccountId,
            workspaceReadOnly: false,
            workspaceMode: 'e2ee',
            metaReplica: { flock: metaFlock },
            unhealthy: new Set(),
            catalogs: new Map(),
            machineReplicas: new Map([['m-1', machineFlock]]),
          },
          getGrant: makeGrantFor(guestSession),
          broker: async () => ({}),
          publish: () => {},
          publishSubscriptions: () => {},
          emitSession: () => {},
          markDispatch: async () => {},
          statusSources: () => undefined,
          discardReplica: () => {},
          observeMeta: () => () => {},
          refreshWorkspace: () => {},
          watch: () => {},
          startPresence: () => {},
          stopPresence: () => {},
          e2ee: guestSession,
        },
        async () => ({ items: [] }),
      );

      // 1. Read-only copy actions MUST succeed for unlocked E2EE guests
      const wsPath = await handlers.get('sessionWorkspacePath')({
        workspaceId,
        sessionId,
      });
      assert.equal(wsPath.path, '/Users/dev/lody-guest-repo');

      const md = await handlers.get('conversationMarkdown')({
        workspaceId,
        sessionId,
      });
      assert.equal(md.state, 'ready');
      assert.match(md.markdown, /Guest readable prompt canary 12a/);
      assert.match(md.markdown, /Guest readable reply canary 12a/);

      const shareMsgs = await handlers.get('conversationShareMessages')({
        workspaceId,
        sessionId,
      });
      assert.equal(shareMsgs.state, 'ready');
      assert.ok(shareMsgs.messages.length >= 2);

      // 2. Write actions STILL reject with workspace_read_only
      await assert.rejects(
        () =>
          handlers.get('renameSession')({
            workspaceId,
            sessionId,
            title: 'Guest Rename Attempt',
          }),
        (err) => err?.code === 'workspace_read_only',
      );

      // 3. Locking workspace rejects read-only copy actions fail-closed
      guestSession.haltWorkspace(workspaceId, 'locked', 'user_locked');
      assert.throws(
        () =>
          handlers.get('sessionWorkspacePath')({
            workspaceId,
            sessionId,
          }),
        (err) => err?.code === 'e2ee_workspace_locked',
      );
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

test(
  'Category 12b: editSession (read & send) fails closed with not_sent without wedging into unknown or sending RPC',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId,
      guestAccountId,
      ownerSession,
      guestSession,
    } = await setupCat12Workspace(rt, 'cat12b', { withGuest: true });
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12b-edit';
    const makeGrantFor = (ctrlSession) => async () => ({
      token: 'tok-cat12b',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ctrlSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x82,
        turns: [
          {
            id: 'u-edit-1',
            role: 'user',
            userId: ownerAccountId,
            timestamp: '2026-12-11T08:10:00.000Z',
            status: 'completed',
            items: [{ type: 'text', text: 'Original editable turn' }],
          },
          {
            id: 'a-edit-1',
            role: 'assistant',
            userTurnId: 'u-edit-1',
            timestamp: '2026-12-11T08:10:01.000Z',
            finished: true,
            items: [{ type: 'text', text: 'Original reply' }],
          },
        ],
      });

      let e2eeRoostSupported = true;
      let workspaceReadOnly = false;
      const openForSession = async (session, accountId) => {
        rt.stopSessions();
        await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);
        rt.setE2eeRpcSession(session);
        const events = [];
        await rt.openSession(
          sessionId,
          workspaceId,
          makeGrantFor(session),
          (evt) => {
            if (evt.type === 'session' && evt.session) {
              events.push(JSON.parse(evt.session));
            }
          },
          async () => {},
          true,
          () => ({
            backend: 'roost',
            accountId,
            machineId: 'm-1',
            protocolSupported: true,
            encrypted: true,
            e2eeRoostSupported,
            workspaceReadOnly,
            isCurrent: () => true,
          }),
        );
        await waitUntil(
          () =>
            events.some(
              (e) =>
                e.status === 'live' &&
                e.entries?.some((t) => t.id === 'a-edit-1'),
            ),
          5_000,
        );
      };

      const editMeta = {
        id: sessionId,
        machineId: 'm-1',
        cliType: 'builtin',
        agentType: 'claude',
        status: { type: 'idle' },
        historyBackend: 'roost',
      };
      const metaFlock = new Flock();
      metaFlock.set(['e', `session-${sessionId}`], true);
      metaFlock.set(['m', `session-${sessionId}`], editMeta);

      // Case 1: Unlocked E2EE guest via registerSessions handler AND direct editSession
      await openForSession(guestSession, guestAccountId);
      const guestHandlers = new Map();
      rt.registerSessions(
        {
          channel: {
            handle: (name, fn) => guestHandlers.set(name, fn),
            emit: () => {},
          },
          state: {
            workspace: workspaceId,
            userId: guestAccountId,
            workspaceReadOnly: false,
            workspaceMode: 'e2ee',
            metaReplica: { flock: metaFlock },
            unhealthy: new Set(),
            catalogs: new Map(),
            machineReplicas: new Map(),
          },
          getGrant: makeGrantFor(guestSession),
          broker: async () => ({}),
          publish: () => {},
          publishSubscriptions: () => {},
          emitSession: () => {},
          markDispatch: async () => {},
          statusSources: () => undefined,
          discardReplica: () => {},
          observeMeta: () => () => {},
          refreshWorkspace: () => {},
          watch: () => {},
          startPresence: () => {},
          stopPresence: () => {},
          e2ee: guestSession,
        },
        async () => ({ items: [] }),
      );
      const postsBefore = server.postedWireBodies.length;
      assert.deepEqual(
        await guestHandlers.get('editSession')({
          action: 'read',
          sessionId,
          expectedUserTurnId: 'u-edit-1',
          userId: guestAccountId,
        }),
        { state: 'not_sent', reason: 'workspace_read_only' },
      );
      assert.deepEqual(
        await guestHandlers.get('editSession')({
          action: 'send',
          sessionId,
          expectedUserTurnId: 'u-edit-1',
          id: 'u-edit-guest-2',
          text: 'Blocked guest edit',
          retainedIds: [],
          userId: guestAccountId,
        }),
        { state: 'not_sent', reason: 'workspace_read_only' },
      );
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'read',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            userId: guestAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'workspace_read_only' },
      );
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'send',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            id: 'u-edit-guest-3',
            text: 'Blocked direct guest edit',
            retainedIds: [],
            userId: guestAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'workspace_read_only' },
      );
      assert.equal(server.postedWireBodies.length, postsBefore);

      // Case 2: Unlocked E2EE owner with e2eeRoostSupported === false
      e2eeRoostSupported = false;
      await openForSession(ownerSession, ownerAccountId);
      const postsBeforeUnsup = server.postedWireBodies.length;
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'read',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            userId: ownerAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'roost_input_unsupported' },
      );
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'send',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            id: 'u-edit-unsup-2',
            text: 'Blocked unsupported edit',
            retainedIds: [],
            userId: ownerAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'roost_input_unsupported' },
      );
      assert.equal(server.postedWireBodies.length, postsBeforeUnsup);

      // Case 3: Pre-RPC signTurnIntent refusal must return not_sent (NEVER unknown)
      e2eeRoostSupported = true;
      const postsBeforeSignFail = server.postedWireBodies.length;
      const preRpcRefusal = await rt.editSession(
        {
          action: 'send',
          sessionId,
          expectedUserTurnId: 'u-edit-1',
          id: 'u-edit-signfail-2',
          text: 'Pre-RPC signer refusal',
          retainedIds: [],
          userId: ownerAccountId,
        },
        editMeta,
        undefined,
        async () => {
          throw new Error('workspace_read_only');
        },
      );
      assert.deepEqual(preRpcRefusal, {
        state: 'not_sent',
        reason: 'workspace_read_only',
      });
      assert.equal(server.postedWireBodies.length, postsBeforeSignFail);

      // Case 3b: AbortError during signTurnIntent (!rpcStarted) must return not_sent ('cancelled'), NEVER unknown
      const preRpcAbort = await rt.editSession(
        {
          action: 'send',
          sessionId,
          expectedUserTurnId: 'u-edit-1',
          id: 'u-edit-abort-2',
          text: 'Pre-RPC signer abort',
          retainedIds: [],
          userId: ownerAccountId,
        },
        editMeta,
        undefined,
        async () => {
          throw new DOMException('Aborted', 'AbortError');
        },
      );
      assert.deepEqual(preRpcAbort, {
        state: 'not_sent',
        reason: 'cancelled',
      });
      assert.equal(server.postedWireBodies.length, postsBeforeSignFail);

      // Case 4: Locked workspace returns not_sent (e2ee_workspace_locked) on read & send
      ownerSession.haltWorkspace(workspaceId, 'locked', 'lock_test');
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'read',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            userId: ownerAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'e2ee_workspace_locked' },
      );
      assert.deepEqual(
        await rt.editSession(
          {
            action: 'send',
            sessionId,
            expectedUserTurnId: 'u-edit-1',
            id: 'u-edit-locked-2',
            text: 'Blocked locked edit',
            retainedIds: [],
            userId: ownerAccountId,
          },
          editMeta,
        ),
        { state: 'not_sent', reason: 'e2ee_workspace_locked' },
      );
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

test(
  'Category 12c & 12e: native steer pre-write refusals never poison steerReceipts/holdOpen, and queued sendTurn + interrupt steer enforce e2eeRoostSupported & read-only with zero :s: mutations',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId: accountId,
      ownerSession,
    } = await setupCat12Workspace(rt, 'cat12ce');
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12ce-steer-queue';
    const makeGrant = () => async () => ({
      token: 'tok-cat12ce',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ownerSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x83,
        turns: [
          {
            id: 'u-active-12ce',
            role: 'user',
            userId: accountId,
            timestamp: '2026-12-11T08:19:58.000Z',
            status: 'processing',
            items: [{ type: 'text', text: 'Active user turn' }],
          },
          {
            id: 'a-active-12ce',
            role: 'assistant',
            userTurnId: 'u-active-12ce',
            timestamp: '2026-12-11T08:19:59.000Z',
            finished: false,
            items: [{ type: 'text', text: 'Working...' }],
          },
        ],
        queuedItem: {
          id: 'q-cat12ce-1',
          userId: accountId,
          task: 'Queued steer candidate',
          timestamp: '2026-12-11T08:20:00.000Z',
        },
      });

      let e2eeRoostSupported = false;
      let workspaceReadOnly = false;
      const snapshots = [];
      rt.setE2eeRpcSession(ownerSession);
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            snapshots.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported,
          workspaceReadOnly,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          snapshots.some(
            (s) =>
              s.status === 'live' &&
              s.entries?.some((e) => e.id === 'a-active-12ce') &&
              s.queuedMessages?.some((q) => q.id === 'q-cat12ce-1'),
          ),
        5_000,
      );

      const checkSnapshotClean = (snap, label) => {
        assert.ok(snap, `${label}: snapshot must exist`);
        const queuedEntry = snap.entries?.find((e) => e.id === 'q-cat12ce-1');
        assert.equal(
          queuedEntry?.delivery,
          undefined,
          `${label}: pre-write steer refusal must NOT set delivery=unknown on queued item`,
        );
        const activeReply = snap.entries?.find((e) => e.id === 'a-active-12ce');
        assert.notEqual(
          activeReply?.holdOpen,
          true,
          `${label}: pre-write steer refusal must NOT latch holdOpen=true on active reply`,
        );
      };
      const assertNoPoisonedReceipts = async (beforeCount, label) => {
        if (beforeCount !== undefined) {
          await waitUntil(
            () => snapshots.length > beforeCount,
            1_000,
            () =>
              `expected post-controlTurn snapshot flush for ${label} (count=${snapshots.length}, before=${beforeCount})`,
          );
        }
        checkSnapshotClean(snapshots.at(-1), `${label} (emitted)`);
        checkSnapshotClean(rt.docSnapshot(), `${label} (live)`);
      };

      const postsBefore = server.postedWireBodies.length;

      // 1. e2eeRoostSupported === false: native steer, interrupt steer, AND queued sendTurn MUST fail closed with zero writes & clean flushed receipts
      let beforeSnapshots = snapshots.length;
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'steer',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
            messageId: 'q-cat12ce-1',
            interrupt: false,
          }),
        /roost_input_unsupported/,
      );
      await assertNoPoisonedReceipts(
        beforeSnapshots,
        'unsupported native steer',
      );

      beforeSnapshots = snapshots.length;
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'steer',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
            messageId: 'q-cat12ce-1',
            interrupt: true,
          }),
        /roost_input_unsupported/,
      );
      await assertNoPoisonedReceipts(
        beforeSnapshots,
        'unsupported interrupt steer',
      );

      const queuedUnsupId = crypto.randomUUID();
      const queuedUnsup = await rt.sendTurn({
        sessionId,
        machineId: 'm-1',
        id: queuedUnsupId,
        userId: accountId,
        cliType: 'codex',
        agentType: 'codex',
        text: 'Queued turn while unsupported',
        queue: true,
      });
      assert.deepEqual(queuedUnsup, {
        id: queuedUnsupId,
        state: 'not_sent',
        reason: 'roost_input_unsupported',
      });
      assert.equal(
        server.postedWireBodies.length,
        postsBefore,
        'Unsupported e2eeRoostSupported must emit zero :s: or :sh: writes',
      );

      // 2. workspaceReadOnly === true: stop, native steer, interrupt steer, AND queued sendTurn MUST fail closed with workspace_read_only & clean receipts
      e2eeRoostSupported = true;
      workspaceReadOnly = true;
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'stop',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
          }),
        /workspace_read_only/,
      );
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'steer',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
            messageId: 'q-cat12ce-1',
            interrupt: false,
          }),
        /workspace_read_only/,
      );
      await assertNoPoisonedReceipts(undefined, 'read-only native steer');

      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'steer',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
            messageId: 'q-cat12ce-1',
            interrupt: true,
          }),
        /workspace_read_only/,
      );
      await assertNoPoisonedReceipts(undefined, 'read-only interrupt steer');

      const queuedRoId = crypto.randomUUID();
      const queuedRo = await rt.sendTurn({
        sessionId,
        machineId: 'm-1',
        id: queuedRoId,
        userId: accountId,
        cliType: 'codex',
        agentType: 'codex',
        text: 'Queued turn while read-only',
        queue: true,
      });
      assert.deepEqual(queuedRo, {
        id: queuedRoId,
        state: 'not_sent',
        reason: 'workspace_read_only',
      });
      assert.equal(server.postedWireBodies.length, postsBefore);

      // 3. Pre-write signTurnIntent failure on native steer must ALSO flush clean steerReceipts
      workspaceReadOnly = false;
      beforeSnapshots = snapshots.length;
      await assert.rejects(
        () =>
          rt.controlTurn(
            {
              action: 'steer',
              sessionId,
              machineId: 'm-1',
              turnId: 'a-active-12ce',
              messageId: 'q-cat12ce-1',
              interrupt: false,
            },
            {
              signTurnIntent: async () => {
                throw new Error('e2ee_workspace_locked');
              },
            },
          ),
        /e2ee_workspace_locked/,
      );
      await assertNoPoisonedReceipts(
        beforeSnapshots,
        'signTurnIntent refusal native steer',
      );
      assert.equal(server.postedWireBodies.length, postsBefore);

      // 4. Locked E2EE workspace refuses action='stop' with e2ee_workspace_locked and zero RPCs
      ownerSession.haltWorkspace(workspaceId, 'locked', 'lock_stop_test');
      await assert.rejects(
        () =>
          rt.controlTurn({
            action: 'stop',
            sessionId,
            machineId: 'm-1',
            turnId: 'a-active-12ce',
          }),
        /e2ee_workspace_locked/,
      );
      assert.equal(server.postedWireBodies.length, postsBefore);
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

test(
  'Category 12d: lifecycle onWorkspaceDeleted resets catalog scope, stops prefetch, synchronously closes encrypted Roost sessions, and wipes encrypted IDB',
  withBrowserGlobals(async ({ idb }) => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId: accountId,
      ownerSession,
      ownerMaterial: material,
    } = await setupCat12Workspace(rt, 'cat12d');
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12d-deleted';
    const makeGrant = () => async () => ({
      token: 'tok-cat12d',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ownerSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x84,
        turns: [
          {
            id: 'u-cat12d-1',
            role: 'user',
            userId: accountId,
            timestamp: '2026-12-11T08:30:00.000Z',
            status: 'completed',
            items: [{ type: 'text', text: 'Delete wipe canary 12d' }],
          },
        ],
      });

      let stopPrefetchCalls = 0;
      let watchMetaCalls = 0;
      const lifecycleHandlers = new Map();
      const runtimeState = {
        workspace: workspaceId,
        userId: accountId,
        workspaceMode: 'e2ee',
        workspaceReadOnly: false,
        nativeRepoStorage: false,
        metaReplica: undefined,
        workspaceReplica: undefined,
        machineReplicas: new Map(),
        catalogs: new Map(),
        unhealthy: new Set(),
        pinSections: { sections: [], loaded: false },
      };
      rt.registerLifecycle({
        channel: {
          handle: (name, fn) => lifecycleHandlers.set(name, fn),
          emit: () => {},
        },
        state: runtimeState,
        getGrant: makeGrant(),
        broker: async () => ({}),
        publish: () => {},
        publishSubscriptions: () => {},
        emitSession: () => {},
        markDispatch: async () => {},
        statusSources: () => undefined,
        discardReplica: () => {},
        observeMeta: () => () => {},
        refreshWorkspace: () => {},
        watch: (mode) => {
          if (mode === 'meta') watchMetaCalls += 1;
        },
        startPresence: () => {},
        stopPresence: () => {},
        stopSessionPrefetch: () => {
          stopPrefetchCalls += 1;
        },
        e2ee: ownerSession,
      });

      rt.setE2eeRpcSession(ownerSession);
      const events = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrant(),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            events.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          events.some(
            (e) =>
              e.status === 'live' &&
              e.entries?.some((t) => t.id === 'u-cat12d-1'),
          ),
        5_000,
      );

      const expectedDbName = rt.encryptedRoostReplicaDbName(
        `${rt.roostStorageAccount(accountId)}:${workspaceId}:${material.genesisHash}:${material.deviceId.toLowerCase()}`,
      );
      assert.ok((await readAllRawIdbRows(idb, expectedDbName)).length > 0);

      // Copy material BEFORE forgetDeletedWorkspace wipes it so we can verify catalog re-start on re-unlock
      const materialClone = {
        ...material,
        seeds: {
          signatureSeed: new Uint8Array(material.seeds.signatureSeed),
          encryptionSeed: new Uint8Array(material.seeds.encryptionSeed),
          transportSeed: new Uint8Array(material.seeds.transportSeed),
        },
        epochKeys: new Map(
          [...material.epochKeys.entries()].map(([k, v]) => [
            k,
            new Uint8Array(v),
          ]),
        ),
        epochEnvelopes: new Map(),
      };

      // Prime catalogStartedForScope via onUnlocked, then trigger forgetDeletedWorkspace
      ownerSession.installUnlockedMaterial(material);
      const watchCallsBeforeDelete = watchMetaCalls;
      assert.ok(watchCallsBeforeDelete >= 1);

      const stopPrefetchBefore = stopPrefetchCalls;
      ownerSession.forgetDeletedWorkspace(workspaceId);

      // Synchronously: prefetch stopped and encrypted Roost session flushed offline with e2ee_device_revoked!
      assert.ok(stopPrefetchCalls > stopPrefetchBefore);
      const offline = events.find((e) => e.status === 'offline');
      assert.equal(offline?.reason, 'e2ee_device_revoked');

      // Async DB wipe completes cleanly (0 rows left)
      await waitUntil(
        async () => (await readAllRawIdbRows(idb, expectedDbName)).length === 0,
        5_000,
      );

      // Re-unlocking workspace re-starts catalog watch (proving catalogStartedForScope was cleared)
      ownerSession.installUnlockedMaterial(materialClone);
      assert.ok(watchMetaCalls > watchCallsBeforeDelete);
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

test(
  'Category 12f: decideProposal({ decision: accept }) fails closed upfront with zero role/schedule mutations on e2eeRoostSupported=false or E2EE guest',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId,
      guestAccountId,
      ownerSession,
      guestSession,
    } = await setupCat12Workspace(rt, 'cat12f', { withGuest: true });
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12f-proposal';
    const makeGrantFor = (ctrlSession) => async () => ({
      token: 'tok-cat12f',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ctrlSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      const assistantTurnId = 'a-cat12f-prop';
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x85,
        turns: [
          {
            id: assistantTurnId,
            role: 'assistant',
            timestamp: '2026-12-11T08:40:00.000Z',
            finished: true,
            items: [
              { type: 'text', text: 'Proposed role' },
              {
                type: 'system_notice',
                name: 'agent_role_proposal',
                meta: {
                  roleId: 'role-12f',
                  requesterUserId: ownerAccountId,
                  command: {
                    action: 'create',
                    requestId: 'req-role-12f',
                    name: 'No-Side-Effect Role',
                    machineId: 'm-1',
                    agentConfigId: 'agent-1',
                  },
                },
              },
            ],
          },
        ],
      });

      // 1. Unlocked E2EE owner on e2eeRoostSupported === false: accept MUST fail upfront with roost_input_unsupported and ZERO :wf:workspace requests!
      rt.setE2eeRpcSession(ownerSession);
      const events = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrantFor(ownerSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            events.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId: ownerAccountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: false,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          events.some(
            (e) =>
              e.status === 'live' &&
              e.entries?.some((t) => t.id === assistantTurnId),
          ),
        5_000,
      );

      const metaFlock = new Flock();
      metaFlock.set(['e', `session-${sessionId}`], true);
      metaFlock.set(['m', `session-${sessionId}`], {
        machineId: 'm-1',
        historyBackend: 'roost',
      });
      const machineFlock = new Flock();
      machineFlock.set(['agentConfig', 'agent-1'], {
        id: 'agent-1',
        name: 'Codex',
        machineId: 'm-1',
        cliType: 'builtin',
        agentType: 'codex',
      });
      let grantCalls = 0;
      const ownerProposalHandlers = new Map();
      rt.registerProposals({
        channel: {
          handle: (name, fn) => ownerProposalHandlers.set(name, fn),
          emit: () => {},
        },
        state: {
          workspace: workspaceId,
          userId: ownerAccountId,
          workspaceReadOnly: false,
          workspaceMode: 'e2ee',
          metaReplica: { flock: metaFlock },
          unhealthy: new Set(),
          catalogs: new Map(),
          machineReplicas: new Map([['m-1', machineFlock]]),
        },
        getGrant: async () => {
          grantCalls += 1;
          return makeGrantFor(ownerSession)();
        },
        e2ee: ownerSession,
      });

      const reqsBeforeUnsup = server.requestedPaths.length;
      await assert.rejects(
        () =>
          ownerProposalHandlers.get('decideProposal')({
            workspaceId,
            sessionId,
            entryId: assistantTurnId,
            itemId: `idx:${assistantTurnId}:1`,
            decision: 'accept',
          }),
        (err) => err?.message === 'roost_input_unsupported',
      );
      assert.equal(
        grantCalls,
        0,
        'decideProposal accept must fail closed BEFORE requesting grant for saveRole',
      );
      assert.equal(
        server.requestedPaths.filter((r) =>
          r.pathname.includes('wf%3Aworkspace'),
        ).length,
        0,
      );
      assert.equal(server.requestedPaths.length, reqsBeforeUnsup);
      const noticeAfterUnsup = await rt.noticeAt({
        sessionId,
        entryId: assistantTurnId,
        itemId: `idx:${assistantTurnId}:1`,
      });
      assert.equal(noticeAfterUnsup?.meta?.outcome, undefined);

      // 2. Unlocked E2EE guest: accept MUST fail upfront with workspace_read_only (never proposal_write_unknown) and ZERO saveRole requests!
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);
      rt.setE2eeRpcSession(guestSession);
      const guestEvents = [];
      await rt.openSession(
        sessionId,
        workspaceId,
        makeGrantFor(guestSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            guestEvents.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'roost',
          accountId: guestAccountId,
          machineId: 'm-1',
          protocolSupported: true,
          encrypted: true,
          e2eeRoostSupported: true,
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          guestEvents.some(
            (e) =>
              e.status === 'live' &&
              e.entries?.some((t) => t.id === assistantTurnId),
          ),
        5_000,
      );

      let guestGrantCalls = 0;
      const guestProposalHandlers = new Map();
      rt.registerProposals({
        channel: {
          handle: (name, fn) => guestProposalHandlers.set(name, fn),
          emit: () => {},
        },
        state: {
          workspace: workspaceId,
          userId: ownerAccountId,
          workspaceReadOnly: false,
          workspaceMode: 'e2ee',
          metaReplica: { flock: metaFlock },
          unhealthy: new Set(),
          catalogs: new Map(),
          machineReplicas: new Map([['m-1', machineFlock]]),
        },
        getGrant: async () => {
          guestGrantCalls += 1;
          return makeGrantFor(guestSession)();
        },
        e2ee: guestSession,
      });

      await assert.rejects(
        () =>
          guestProposalHandlers.get('decideProposal')({
            workspaceId,
            sessionId,
            entryId: assistantTurnId,
            itemId: `idx:${assistantTurnId}:1`,
            decision: 'accept',
          }),
        (err) => err?.message === 'workspace_read_only',
      );
      assert.equal(
        guestGrantCalls,
        0,
        'decideProposal accept as E2EE guest must fail closed upfront before saveRole',
      );
      const noticeAfterGuest = await rt.noticeAt({
        sessionId,
        entryId: assistantTurnId,
        itemId: `idx:${assistantTurnId}:1`,
      });
      assert.equal(noticeAfterGuest?.meta?.outcome, undefined);
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);

test(
  'Category 12g: handlers/sessions sendTurn/manageMessageQueue/forkSession return typed refusals (never throw), all 5 queue edit actions enforce Roost capability & read-only, and Loro steer sealing refusal cleans receipts/uncertainIds',
  withBrowserGlobals(async () => {
    const rt = await loadUnifiedSessionBundle();
    const {
      workspaceId,
      ownerAccountId,
      guestAccountId,
      ownerSession,
      ownerMaterial,
      guestSession,
    } = await setupCat12Workspace(rt, 'cat12g', { withGuest: true });
    const server = await startLocalStreamsHttpServer();
    const sessionId = 'sess-cat12g-queue';
    const makeGrantFor = (ctrlSession) => async () => ({
      token: 'tok-cat12g',
      gatewayBaseUrl: server.baseUrl,
      bucketId: 'lody-ec',
      encrypted: true,
      protectStreamsClient: (streamId, client) =>
        rt.wrapProtectedStreamsClient(client, {
          session: ctrlSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, streamId),
        }),
    });

    try {
      await seedEncryptedCat12Session({
        rt,
        server,
        ownerSession,
        workspaceId,
        sessionId,
        seedTag: 0x86,
        turns: [
          {
            id: 'u-cat12g-1',
            role: 'user',
            userId: ownerAccountId,
            timestamp: '2026-12-11T08:50:00.000Z',
            status: 'processing',
            items: [{ type: 'text', text: 'Active user turn 12g' }],
          },
          {
            id: 'a-cat12g-1',
            role: 'assistant',
            userTurnId: 'u-cat12g-1',
            timestamp: '2026-12-11T08:50:01.000Z',
            finished: false,
            items: [{ type: 'text', text: 'Working 12g...' }],
          },
        ],
        queuedItem: {
          id: 'q-cat12g-1',
          userId: ownerAccountId,
          task: 'Queued item 12g',
          timestamp: '2026-12-11T08:50:02.000Z',
        },
      });

      let e2eeRoostSupported = false;
      let workspaceReadOnly = false;
      let markDispatchCalls = 0;
      const openRoost = async (session, accountId) => {
        rt.stopSessions();
        await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);
        rt.setE2eeRpcSession(session);
        const events = [];
        await rt.openSession(
          sessionId,
          workspaceId,
          makeGrantFor(session),
          (evt) => {
            if (evt.type === 'session' && evt.session) {
              events.push(JSON.parse(evt.session));
            }
          },
          async () => {
            markDispatchCalls += 1;
          },
          true,
          () => ({
            backend: 'roost',
            accountId,
            machineId: 'm-1',
            protocolSupported: true,
            encrypted: true,
            e2eeRoostSupported,
            workspaceReadOnly,
            isCurrent: () => true,
          }),
        );
        await waitUntil(
          () =>
            events.some(
              (e) =>
                e.status === 'live' &&
                e.queuedMessages?.some((q) => q.id === 'q-cat12g-1'),
            ),
          5_000,
        );
      };

      const assertAllFiveQueueActionsRejected = async (
        expectedReason,
        userId,
      ) => {
        const postsBefore = server.postedWireBodies.length;
        const dispatchBefore = markDispatchCalls;
        const actions = [
          { action: 'remove', sessionId, itemId: 'q-cat12g-1' },
          { action: 'reorder', sessionId, orderedIds: ['q-cat12g-1'] },
          { action: 'lock', sessionId, itemId: 'q-cat12g-1' },
          { action: 'unlock', sessionId, itemId: 'q-cat12g-1' },
          {
            action: 'save',
            sessionId,
            itemId: 'q-cat12g-1',
            userId,
            text: 'Mutated queued text',
            machineId: 'm-1',
          },
        ];
        for (const payload of actions) {
          const result = await rt.manageMessageQueue(payload);
          assert.deepEqual(
            result,
            { state: 'rejected', reason: expectedReason },
            `manageMessageQueue(${payload.action}) must return rejected/${expectedReason}`,
          );
        }
        assert.equal(
          server.postedWireBodies.length,
          postsBefore,
          `manageMessageQueue(${expectedReason}) must emit 0 :s: appends`,
        );
        assert.equal(
          markDispatchCalls,
          dispatchBefore,
          `manageMessageQueue(${expectedReason}) must emit 0 markDispatch bumps`,
        );
      };

      // 1. Unlocked E2EE owner with e2eeRoostSupported === false -> all 5 queue actions rejected with roost_input_unsupported
      await openRoost(ownerSession, ownerAccountId);
      await assertAllFiveQueueActionsRejected(
        'roost_input_unsupported',
        ownerAccountId,
      );

      // 2. Read-only Roost -> all 5 queue actions rejected with workspace_read_only
      e2eeRoostSupported = true;
      workspaceReadOnly = true;
      await assertAllFiveQueueActionsRejected(
        'workspace_read_only',
        ownerAccountId,
      );

      // 3. Unlocked E2EE guest: direct manageMessageQueue AND handlers/sessions sendTurn / manageMessageQueue / forkSession resolve cleanly (never throw!)
      workspaceReadOnly = false;
      await openRoost(guestSession, guestAccountId);
      await assertAllFiveQueueActionsRejected(
        'workspace_read_only',
        guestAccountId,
      );

      const metaFlock = new Flock();
      metaFlock.set(['e', `session-${sessionId}`], true);
      metaFlock.set(['m', `session-${sessionId}`], {
        id: sessionId,
        machineId: 'm-1',
        cliType: 'builtin',
        agentType: 'codex',
        historyBackend: 'roost',
      });
      const guestHandlers = new Map();
      rt.registerSessions(
        {
          channel: {
            handle: (name, fn) => guestHandlers.set(name, fn),
            emit: () => {},
          },
          state: {
            workspace: workspaceId,
            userId: guestAccountId,
            workspaceReadOnly: false,
            workspaceMode: 'e2ee',
            metaReplica: { flock: metaFlock },
            unhealthy: new Set(),
            catalogs: new Map(),
            machineReplicas: new Map(),
          },
          getGrant: makeGrantFor(guestSession),
          broker: async () => ({}),
          publish: () => {},
          publishSubscriptions: () => {},
          emitSession: () => {},
          markDispatch: async () => {},
          statusSources: () => undefined,
          discardReplica: () => {},
          observeMeta: () => () => {},
          refreshWorkspace: () => {},
          watch: () => {},
          startPresence: () => {},
          stopPresence: () => {},
          e2ee: guestSession,
        },
        async () => ({ items: [] }),
      );

      const guestSendId = crypto.randomUUID();
      assert.deepEqual(
        await guestHandlers.get('sendTurn')({
          sessionId,
          machineId: 'm-1',
          id: guestSendId,
          userId: guestAccountId,
          text: 'Guest send must return not_sent not throw',
          billingEntitlement: null,
        }),
        {
          id: guestSendId,
          state: 'not_sent',
          reason: 'workspace_read_only',
        },
      );
      assert.deepEqual(
        await guestHandlers.get('manageMessageQueue')({
          action: 'remove',
          sessionId,
          itemId: 'q-cat12g-1',
        }),
        { state: 'rejected', reason: 'workspace_read_only' },
      );
      assert.deepEqual(
        await guestHandlers.get('forkSession')({
          workspaceId,
          sourceSessionId: sessionId,
          sourceTurnId: 'u-cat12g-1',
          action: 'read',
        }),
        { state: 'rejected', reason: 'read_only' },
      );

      // 4. Locked E2EE workspace -> handlers/sessions sendTurn/manageMessageQueue AND direct manageMessageQueue return typed refusals
      guestSession.haltWorkspace(workspaceId, 'locked', 'lock_12g');
      await assertAllFiveQueueActionsRejected(
        'e2ee_workspace_locked',
        guestAccountId,
      );
      const lockedSendId = crypto.randomUUID();
      assert.deepEqual(
        await guestHandlers.get('sendTurn')({
          sessionId,
          machineId: 'm-1',
          id: lockedSendId,
          userId: guestAccountId,
          text: 'Locked send must return not_sent not throw',
          billingEntitlement: null,
        }),
        {
          id: lockedSendId,
          state: 'not_sent',
          reason: 'e2ee_workspace_locked',
        },
      );
      assert.deepEqual(
        await guestHandlers.get('manageMessageQueue')({
          action: 'remove',
          sessionId,
          itemId: 'q-cat12g-1',
        }),
        { state: 'rejected', reason: 'e2ee_workspace_locked' },
      );

      // 5. E2EE Loro native steer: pre-network sealing refusal on state.client.append cleans up steerReceipts & uncertainIds
      rt.stopSessions();
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId);
      const loroSessionId = 'sess-cat12g-loro-steer';
      const loroStreamId = `${workspaceId}:s:${loroSessionId}`;
      const loroDoc = new LoroDoc();
      const hist = loroDoc.getList('history');
      const uMap = hist.pushContainer(new LoroMap());
      uMap.set('id', 'u-loro-12g');
      uMap.set('role', 'user');
      uMap.set('status', 'processing');
      uMap.set('timestamp', '2026-12-11T08:55:00.000Z');
      const aMap = hist.pushContainer(new LoroMap());
      aMap.set('id', 'a-loro-12g');
      aMap.set('role', 'assistant');
      aMap.set('userTurnId', 'u-loro-12g');
      aMap.set('finished', false);
      aMap.set('timestamp', '2026-12-11T08:55:01.000Z');
      const mqItem = loroDoc.getMovableList('mq').pushContainer(new LoroMap());
      mqItem.set('cid', 'q-loro-12g');
      mqItem.set('userTurnId', 'q-loro-12g');
      mqItem.set('task', 'Loro queued steer');
      mqItem.set('userId', ownerAccountId);
      mqItem.set('timestamp', '2026-12-11T08:55:02.000Z');
      const mqCfg = mqItem.setContainer('acpSessionConfig', new LoroMap());
      mqCfg.set('prompt', 'Loro queued steer');
      mqCfg.set('cliType', 'codex');
      mqCfg.set('agentType', 'codex');
      loroDoc.commit();
      const loroSeedUpdate = loroDoc.export({ mode: 'snapshot' });
      loroDoc.free();

      const loroSeedClient = rt.wrapProtectedStreamsClient(
        {
          append: async ({ part }) => {
            const res = await fetch(
              `${server.baseUrl}/ds/lody-ec/${encodeURIComponent(loroStreamId)}`,
              {
                method: 'POST',
                headers: { 'content-type': part.contentType },
                body: part.body,
              },
            );
            return { ok: res.ok, result: { code: res.ok ? 'ok' : 'error' } };
          },
          bootstrap: async () => ({
            ok: true,
            result: {
              updates: [],
              nextOffset: '0',
              cursor: '',
              upToDate: true,
            },
          }),
          readOnce: async () => ({
            ok: true,
            result: {
              updates: [],
              nextOffset: '0',
              cursor: '',
              upToDate: true,
            },
          }),
        },
        {
          session: ownerSession,
          workspaceId,
          room: rt.streamIdToStreamsRoomIdentity(workspaceId, loroStreamId),
        },
      );
      const seededLoro = await loroSeedClient.append({
        part: {
          contentType: 'application/octet-stream',
          body: rt.encodeFrame(loroSeedUpdate),
        },
      });
      assert.equal(seededLoro.ok, true);

      // Copy material BEFORE halting mid-steer so we can unlock again to verify uncertainIds wasn't stuck
      const ownerMaterialClone = {
        ...ownerMaterial,
        seeds: {
          signatureSeed: new Uint8Array(ownerMaterial.seeds.signatureSeed),
          encryptionSeed: new Uint8Array(ownerMaterial.seeds.encryptionSeed),
          transportSeed: new Uint8Array(ownerMaterial.seeds.transportSeed),
        },
        epochKeys: new Map(
          [...ownerMaterial.epochKeys.entries()].map(([k, v]) => [
            k,
            new Uint8Array(v),
          ]),
        ),
        epochEnvelopes: new Map(),
      };

      rt.setE2eeRpcSession(ownerSession);
      const loroSnapshots = [];
      await rt.openSession(
        loroSessionId,
        workspaceId,
        makeGrantFor(ownerSession),
        (evt) => {
          if (evt.type === 'session' && evt.session) {
            loroSnapshots.push(JSON.parse(evt.session));
          }
        },
        async () => {},
        true,
        () => ({
          backend: 'loro',
          isCurrent: () => true,
        }),
      );
      await waitUntil(
        () =>
          loroSnapshots.some(
            (s) =>
              s.status === 'live' &&
              s.entries?.some((e) => e.id === 'a-loro-12g') &&
              s.queuedMessages?.some((q) => q.id === 'q-loro-12g'),
          ),
        5_000,
      );

      // Lock workspace right after signTurnIntent returns so wrapProtectedStreamsClient.append throws pre-network e2ee_workspace_locked!
      const beforeLoroFlushes = loroSnapshots.length;
      await assert.rejects(
        () =>
          rt.controlTurn(
            {
              action: 'steer',
              sessionId: loroSessionId,
              machineId: 'm-1',
              turnId: 'a-loro-12g',
              messageId: 'q-loro-12g',
              interrupt: false,
            },
            {
              signTurnIntent: async () => {
                ownerSession.haltWorkspace(
                  workspaceId,
                  'locked',
                  'mid_steer_lock',
                );
                return 'signed-intent-before-lock';
              },
            },
          ),
        (err) =>
          err?.code === 'e2ee_workspace_locked' ||
          err?.message === 'e2ee_workspace_locked',
      );
      await waitUntil(() => loroSnapshots.length > beforeLoroFlushes, 1_000);
      const flushedLoro = loroSnapshots.at(-1);
      assert.equal(
        flushedLoro?.entries?.find((e) => e.id === 'q-loro-12g')?.delivery,
        undefined,
        'Pre-network sealing throw on Loro steer must not poison steerReceipts with unknown',
      );
      assert.notEqual(
        flushedLoro?.entries?.find((e) => e.id === 'a-loro-12g')?.holdOpen,
        true,
        'Pre-network sealing throw on Loro steer must not latch holdOpen',
      );

      // Re-unlock and confirm uncertainIds was cleared (a subsequent steer with failing signTurnIntent hits the signer error, NOT message_not_queued!)
      ownerSession.installUnlockedMaterial(ownerMaterialClone);
      await assert.rejects(
        () =>
          rt.controlTurn(
            {
              action: 'steer',
              sessionId: loroSessionId,
              machineId: 'm-1',
              turnId: 'a-loro-12g',
              messageId: 'q-loro-12g',
              interrupt: false,
            },
            {
              signTurnIntent: async () => {
                throw new Error('probe_reached_signer_not_uncertain');
              },
            },
          ),
        /probe_reached_signer_not_uncertain/,
      );
    } finally {
      rt.stopSessions();
      rt.setE2eeRpcSession(undefined);
      await rt.disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
        deleteDatabase: true,
      });
      await server.close();
    }
  }),
);
