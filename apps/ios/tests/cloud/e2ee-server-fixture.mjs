import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import {
  bytesToBase64,
  bytesToHex,
  E2eeSessionController,
  hexToBytes,
  loadUpstreamE2ee,
  openCustodySlot,
  sealCustodySlot,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

/**
 * In-memory model of the production Convex contract for ledger appends, the key
 * mailbox and epoch staging (`e2eeMailbox`, `e2eeEpochStaging`,
 * `e2eeWorkspaces`). Replies carry only the fields the
 * server returns, and writes are refused under the server's own conditions.
 *
 * `LODY_E2EE_BACKEND` may name a module that runs the production handlers and
 * `EpochPublisher` instead (they are not part of this repository); the same tests
 * then check both the app and this model.
 */
export const WORKSPACE = 'ws-key-delivery';
export const ACCOUNT = 'k97keys00000001';

class Refusal extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}
const refuse = (code) => {
  throw new Refusal(code);
};
const ok = (result) =>
  result._tag === 'Success'
    ? result.success
    : (() => {
        throw result.failure;
      })();
const digest = (hex) => bytesToHex(sha256(hexToBytes(hex)));
const random = (length) => crypto.getRandomValues(new Uint8Array(length));

const backendModule = process.env.LODY_E2EE_BACKEND;

export async function makeKeyServer() {
  const real = backendModule
    ? (await import(backendModule)).createBackend({
        workspaceId: WORKSPACE,
        accountId: ACCOUNT,
      })
    : undefined;
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol: protocol, e2eeHost: host } = upstream;
  const credentials = new Map();
  const requests = new Map();
  const envelopes = [];
  const slots = new Map();
  const repairs = new Map();
  const groups = new Map();
  const pairings = new Map();
  /** `e2eeMachinePairingSessions`, by pairing session id. */
  const machineSessions = new Map();
  const calls = [];
  const server = {
    upstream,
    real,
    calls,
    envelopes,
    groups,
    repairs,
    recordsHex: [],
    genesisHash: '',
    view: undefined,
    /** `(params) => reply | undefined`; runs before the server handles the call. */
    before: undefined,
    /** `(params, reply) => reply`; runs after the write landed, so it can lose the reply. */
    after: undefined,
    paths: () => calls.map((call) => call.path),
  };
  const state = () => server.view.inspectState();
  const epoch = () => state().epoch.number;
  const deviceOf = (args) => {
    const id = credentials.get(digest(args.credential));
    if (!id) refuse('e2ee_device_unauthorized');
    const device = state().devices.get(id);
    if (!device) refuse('e2ee_device_revoked');
    return { id, device };
  };
  const slotOf = (number, recipient) => {
    const key = `${number}:${recipient}`;
    if (!slots.has(key)) slots.set(key, { revision: 0 });
    return slots.get(key);
  };
  const stored = (number, recipient) =>
    envelopes
      .filter(
        (row) =>
          row.epoch === number && row.recipient === recipient && !row.rejected,
      )
      .sort((a, b) => a.orderKey.localeCompare(b.orderKey));
  const status = (target) => {
    const base = {
      genesis: target.genesis,
      epoch: target.epoch,
      recipient: target.recipient,
    };
    if (
      target.genesis !== server.genesisHash ||
      !state().devices.has(target.recipient)
    )
      return { ...base, status: 'Ineligible', revision: 0 };
    if (target.epoch !== epoch())
      return { ...base, status: 'Obsolete', revision: 0 };
    const row = slots.get(`${target.epoch}:${target.recipient}`);
    const revision = row?.revision ?? 0;
    if (row?.reportedRevision === revision)
      return { ...base, status: 'InstallationReported', revision };
    return {
      ...base,
      status: stored(target.epoch, target.recipient).length
        ? 'EnvelopeStored'
        : 'NeedsEnvelope',
      revision,
    };
  };
  const groupKey = (key) =>
    [key.genesis, key.epoch, key.commitment, key.recordHash].join(':');
  const published = (number) => {
    const found = protocol.getCommittedEpochStagingKey(server.view, number);
    return found._tag === 'Success' ? found.success : undefined;
  };
  /** Where a device left the ledger; it may read up to and including that record. */
  const cutoffs = new Map();
  /** `readHistory` in `e2eeWorkspaces.ts`, in its `fromIndex` / `c2:` cursor mode. */
  const history = (args) => {
    let cutoff;
    if (args.credential) {
      const id = credentials.get(digest(args.credential));
      if (!id) refuse('e2ee_device_unauthorized');
      if (!state().devices.has(id)) cutoff = cutoffs.get(id);
    }
    const checkpoint = cutoff ?? {
      headHash: bytesToHex(server.view.head.toBytes()),
      length: server.recordsHex.length,
    };
    const [, , , at] = args.cursor?.split(':') ?? [];
    const start = args.cursor ? Number(at) : args.fromIndex;
    if (!Number.isSafeInteger(start) || start < 0 || start > checkpoint.length)
      refuse('e2ee_invalid_cursor');
    const end = Math.min(
      start + Math.min(args.limit, server.historyPageSize ?? 129),
      checkpoint.length,
    );
    return {
      genesisHash: server.genesisHash,
      checkpoint,
      startIndex: start,
      recordsHex: server.recordsHex.slice(start, end),
      nextCursor:
        end === checkpoint.length ? null : `c2:${WORKSPACE}:head:${end}`,
    };
  };
  const handlers = {
    'e2eeMembers:workspaces': () => [
      { id: WORKSPACE, name: 'Workspace', genesisHash: server.genesisHash },
    ],
    'e2eeWorkspaces:history': history,
    'e2eeContent:contentStreamsToken': (args) => {
      deviceOf(args);
      return {
        token: 'content-token',
        bucketId: 'content-bucket',
        gatewayBaseUrl: 'https://streams.invalid',
        expiresIn: 300,
      };
    },
    'e2eeAccountPairing:submit': (args) => {
      pairings.set(args.lookupId, {
        ...args,
        status: 'pending',
        approvals: [],
      });
      return { requestId: args.lookupId, status: 'pending' };
    },
    'e2eeAccountPairing:read': (args) => {
      const row = pairings.get(args.lookupId);
      return row ? { ...row, requestId: args.lookupId } : null;
    },
    'e2eeAccountPairing:claim': (args) => {
      const row = pairings.get(args.lookupId);
      return row ? { status: row.status, approvals: row.approvals } : null;
    },
    'e2eeAccountPairing:publish': (args) => {
      const deliveredWorkspaces = [];
      for (const { delivery, ...access } of args.invitations) {
        if (!delivery) continue;
        try {
          handlers['e2eeMailbox:put']({ ...access, ...delivery });
          deliveredWorkspaces.push(access.workspaceId);
        } catch (error) {
          if (error.code !== 'e2ee_mailbox_ledger_stale') throw error;
        }
      }
      const row = pairings.get(args.lookupId);
      row.status = 'approved';
      row.approvals.push({
        approvalHex: args.approvalHex,
        approvalTagHex: args.approvalTagHex,
        invitations: args.invitations.map(
          ({ workspaceId, genesisHash, admissionRecordHex }) => ({
            workspaceId,
            genesisHash,
            admissionRecordHex,
          }),
        ),
      });
      return { status: 'published', deliveredWorkspaces };
    },
    'e2eeMachinePairing:begin': (args) => {
      const row = { offer: args.offer, status: 'pending', material: null };
      machineSessions.set(args.offer.pairingSessionId, row);
      return { ...row };
    },
    'e2eeMachinePairing:inspect': (args) => {
      deviceOf(args);
      return { ...machineSessions.get(args.pairingSessionId) };
    },
    'e2eeMachinePairing:authorizeExisting': (args) => {
      deviceOf(args);
      const row = machineSessions.get(args.pairingSessionId);
      if (row.status !== 'admitted' && row.status !== 'ready') {
        if (
          row.status !== 'claimed' ||
          !state().devices.has(row.material.deviceId)
        )
          refuse('e2ee_machine_pairing_unauthorized');
        row.status = 'admitted';
      }
      return { ...row };
    },
    'e2eeWorkspaces:appendRecord': async (args) => {
      if (!/^[a-zA-Z0-9_-]{16,128}$/.test(args.requestId))
        refuse('e2ee_invalid_record');
      const prior = requests.get(args.requestId);
      if (prior) {
        if (prior.recordHex !== args.recordHex) refuse('e2ee_request_conflict');
        return { status: prior.status, recordHash: prior.recordHash };
      }
      // `reserveMachineAdmission`: one admission per session, only while it is claimed.
      const machine = machineSessions.get(args.machinePairingSessionId);
      if (args.machinePairingSessionId && machine?.status !== 'claimed')
        refuse('e2ee_machine_pairing_conflict');
      const record = hexToBytes(args.recordHex);
      const recordHash = bytesToHex(protocol.hashRecordBytes(record).toBytes());
      const extended = protocol.extendLedger(server.view, [record], {
        head: protocol.hashRecordBytes(record),
        length: server.recordsHex.length + 1,
      });
      const reply = {
        recordHash,
        status: extended._tag === 'Success' ? 'committed' : 'conflict',
      };
      if (extended._tag === 'Success') {
        const before = [...state().devices.keys()];
        server.view = extended.success;
        server.recordsHex.push(args.recordHex);
        for (const id of before)
          if (!state().devices.has(id))
            cutoffs.set(id, {
              headHash: recordHash,
              length: server.recordsHex.length,
            });
        const { operation } = ok(protocol.decodeRecord(record)).body;
        if (args.credentialHash && operation.type === 'admitDevice') {
          credentials.set(
            args.credentialHash,
            bytesToHex(protocol.deviceIdOf(operation.keyBundle)),
          );
          await real?.bindCredential(
            args.credentialHash,
            bytesToHex(operation.keyBundle.transportPublicKey),
          );
        }
        await real?.sync(server.genesisHash, server.recordsHex);
      }
      // `settleMachineAdmission`: a lost race ends the session for good.
      if (machine)
        machine.status = reply.status === 'committed' ? 'admitted' : 'conflict';
      requests.set(args.requestId, { ...reply, recordHex: args.recordHex });
      return reply;
    },
    'e2eeWorkspaces:reportDeviceProfile': () => null,
    'e2eeMailbox:put': (args) => {
      const { id } = deviceOf(args);
      if (!/^[0-9a-f]{32}$/.test(args.id)) refuse('e2ee_mailbox_unauthorized');
      const route = ok(host.envelopeRouting(hexToBytes(args.frameHex)));
      if (route.sender !== id || route.genesis !== server.genesisHash)
        refuse('e2ee_mailbox_unauthorized');
      if (route.epoch !== epoch() || !state().devices.has(route.recipient))
        refuse('e2ee_mailbox_ledger_stale');
      server.store(route.sender, route.recipient, route.epoch, args.frameHex);
      return null;
    },
    'e2eeMailbox:fetch': (args) => {
      const { id } = deviceOf(args);
      if (args.epoch > epoch() || args.limit < 1 || args.limit > 100)
        refuse('e2ee_mailbox_unauthorized');
      const limit = Math.min(args.limit, server.pageSize ?? 100);
      const all = stored(args.epoch, id).filter(
        (row) => args.cursor === null || row.orderKey > args.cursor,
      );
      const page = all.slice(0, limit);
      return {
        // The server returns only these two fields per item.
        items: page.map((row) => ({
          sender: row.sender,
          frameHex: row.frameHex,
        })),
        next: all.length > page.length ? page.at(-1).orderKey : null,
        ...(args.includeSlot
          ? {
              slot: status({
                genesis: server.genesisHash,
                epoch: args.epoch,
                recipient: id,
              }),
            }
          : {}),
      };
    },
    'e2eeMailbox:status': (args) => {
      deviceOf(args);
      return status(args.slot);
    },
    'e2eeMailbox:batchStatus': (args) => {
      deviceOf(args);
      return args.slots.map(status);
    },
    'e2eeMailbox:report': (args) => {
      const { id } = deviceOf(args);
      const report = ok(
        host.decodeInstallationReport(hexToBytes(args.reportHex)),
      ).context;
      const row = slotOf(report.epoch, report.recipient);
      const source = envelopes.find(
        (item) =>
          item.recipient === id &&
          item.digest === report.source.frameDigest &&
          !item.rejected,
      );
      if (
        report.recipient !== id ||
        row.revision !== report.revision ||
        !source
      )
        refuse('e2ee_mailbox_unauthorized');
      row.reportedRevision = row.revision;
      return null;
    },
    'e2eeMailbox:repair': (args) => {
      const { id } = deviceOf(args);
      if (
        args.slot.genesis !== server.genesisHash ||
        args.slot.epoch !== epoch() ||
        args.slot.recipient !== id ||
        args.id.length < 1 ||
        args.id.length > 256
      )
        refuse('e2ee_mailbox_unauthorized');
      if (repairs.has(args.id)) {
        if (repairs.get(args.id) !== args.rejectedDigest)
          refuse('e2ee_mailbox_conflict');
        return null;
      }
      if (args.rejectedDigest) {
        const row = envelopes.find(
          (item) =>
            item.recipient === id && item.digest === args.rejectedDigest,
        );
        if (!row) refuse('e2ee_mailbox_unauthorized');
        row.rejected = true;
      }
      repairs.set(args.id, args.rejectedDigest);
      const row = slotOf(args.slot.epoch, id);
      row.revision += 1;
      delete row.reportedRevision;
      return null;
    },
    'e2eeEpochStaging:stageGroup': (args) => {
      const { id, device } = deviceOf(args);
      const group = ok(host.decodeEpochStagedGroup(args.group));
      const record = ok(protocol.decodeRecord(group.record));
      const operation = record.body.operation;
      const prior = groups.get(groupKey(group));
      if (prior) {
        if (JSON.stringify(prior) !== JSON.stringify(args.group))
          refuse('e2ee_staging_conflict');
      } else {
        if (
          device.kind !== 'personal' ||
          bytesToHex(record.body.signer.toBytes()) !== id ||
          group.epoch !== epoch() + 1 ||
          bytesToHex(record.body.previousHash.toBytes()) !==
            bytesToHex(server.view.head.toBytes()) ||
          (operation.type === 'publishEpoch' && !state().epoch.rotationRequired)
        )
          refuse('e2ee_staging_unauthorized');
        // `writableSlot`: exactly the devices active after the record, publisher included.
        const revoked =
          operation.target && bytesToHex(operation.target.toBytes());
        const removed =
          operation.membershipId &&
          bytesToHex(operation.membershipId.toBytes());
        const recipients = [...state().devices]
          .filter(
            ([key, row]) =>
              key !== revoked &&
              bytesToHex(row.membershipId.toBytes()) !== removed,
          )
          .map(([key]) => key)
          .sort();
        if (
          recipients.join() !==
          group.envelopes.map((row) => row.recipient).join()
        )
          refuse('e2ee_staging_unauthorized');
        groups.set(groupKey(group), args.group);
      }
      return {
        ok: true,
        ...(args.includeReadback ? { group: args.group } : {}),
      };
    },
    'e2eeEpochStaging:readGroup': (args) => {
      const { id } = deviceOf(args);
      const group = groups.get(groupKey(args.key));
      if (!group) return null;
      if (
        published(args.key.epoch)?.recordHash !== args.key.recordHash ||
        !group.envelopes.some((row) => row.recipient === id)
      )
        refuse('e2ee_staging_unauthorized');
      return group;
    },
    'e2eeEpochStaging:releaseGroupCapacity': (args) => {
      deviceOf(args);
      return { ok: true };
    },
    'e2eeEpochStaging:deleteGroup': (args) => {
      deviceOf(args);
      const winner = published(args.key.epoch);
      if (!winner || winner.commitment === args.key.commitment)
        refuse('e2ee_staging_conflict');
      groups.delete(groupKey(args.key));
      return { ok: true, done: true };
    },
  };
  const dispatch = async (path, args) => {
    if (!real?.handles(path)) return handlers[path](args);
    try {
      return await real.call(path, args);
    } catch (error) {
      if (error?.data?.code) refuse(error.data.code);
      throw error;
    }
  };
  /** The slot as the founding device sees it. */
  server.status = (id, number = epoch()) =>
    dispatch('e2eeMailbox:status', {
      workspaceId: WORKSPACE,
      credential: server.founder.credential,
      slot: { genesis: server.genesisHash, epoch: number, recipient: id },
    });
  server.machineSession = (id) => machineSessions.get(id);
  server.dropGroups = () => {
    groups.clear();
    real?.dropGroups();
  };
  server.stagedFor = (number = epoch()) => {
    if (real)
      return real
        .rows('e2eeEpochStagedGroups')
        .filter((row) => row.epoch === number)
        .flatMap((row) =>
          real
            .rows('e2eeEpochStagedChunks')
            .filter((chunk) => chunk.groupId === row._id)
            .flatMap((chunk) => chunk.envelopes.map((item) => item.recipient)),
        );
    return [...groups.values()]
      .filter((group) => group.epoch === number)
      .flatMap((group) => group.envelopes.map((item) => item.recipient));
  };
  server.store = (sender, recipient, number, frameHex) => {
    const frameDigest = digest(frameHex);
    envelopes.push({
      sender,
      recipient,
      epoch: number,
      digest: frameDigest,
      orderKey: `${sender}:${frameDigest}`,
      frameHex,
      rejected: false,
    });
    slotOf(number, recipient);
  };
  server.cloud = async (params) => {
    calls.push(params);
    const early = await server.before?.(params);
    if (early) return early;
    if (!handlers[params.path] && !real?.handles(params.path))
      throw new Error(`fixture has no ${params.path}`);
    let reply;
    try {
      reply = { ok: true, value: await dispatch(params.path, params.args) };
    } catch (error) {
      if (!(error instanceof Refusal)) throw error;
      reply = { ok: false, status: 200, errorCode: error.code };
    }
    return (await server.after?.(params, reply)) ?? reply;
  };
  const signer = (seeds) => {
    const keys = ok(protocol.deriveDeviceKeySet(seeds));
    return protocol.makeDeviceKeySigner({
      signatureSeed: seeds.signatureSeed,
      encryptionPublicKey: keys.bundle.encryptionPublicKey,
      transportPublicKey: keys.bundle.transportPublicKey,
    });
  };
  const run = (body) => Effect.runPromise(Effect.scoped(Effect.gen(body)));

  /** A device identity with its own custody, admitted or founding. */
  server.identity = () => {
    const seeds = {
      signatureSeed: random(32),
      encryptionSeed: random(32),
      transportSeed: random(32),
    };
    const credential = bytesToHex(random(32));
    const id = bytesToHex(ok(protocol.deriveDeviceKeySet(seeds)).deviceId);
    credentials.set(digest(credential), id);
    const custody = new Map();
    /** The native repo database, keyed like its rows. */
    const database = new Map();
    const kek = random(32);
    const events = [];
    const row = (params) =>
      [params.accountId, params.workspaceId, params.docId].join(':');
    const bridge = {
      async repoStorage(params) {
        if (params.operation === 'loadDoc')
          return { snapshot: database.get(row(params)) };
        if (params.operation === 'saveDocSnapshot')
          database.set(row(params), params.snapshot);
        else if (params.operation === 'deleteDoc') database.delete(row(params));
        else throw new Error(`fixture has no ${params.operation}`);
        return {};
      },
      async custody(params) {
        const key = `${params.workspaceId}:${params.slot}`;
        if (params.operation === 'getOrCreateKek')
          return { ok: true, keyBase64: bytesToBase64(kek) };
        if (params.operation === 'readSlot')
          return { ok: true, dataBase64: custody.get(key) };
        if (params.operation === 'writeSlot')
          custody.set(key, params.dataBase64);
        if (params.operation === 'deleteSlot') custody.delete(key);
        return { ok: true };
      },
      cloud: (params) => server.cloud(params),
      emitState: (event) => events.push(event),
    };
    return { id, seeds, credential, custody, database, bridge, events };
  };
  server.session = (device, retryDelays) =>
    new E2eeSessionController(device.bridge, retryDelays);
  server.activate = (session) =>
    session.activateWorkspace(WORKSPACE, ACCOUNT, server.genesisHash);
  server.save = (device, epochKeys = {}) =>
    sealCustodySlot(device.bridge, ACCOUNT, WORKSPACE, {
      v: 2,
      workspaceId: WORKSPACE,
      genesisHash: server.genesisHash,
      deviceId: device.id,
      safetyNumber: '00000',
      deviceCredential: device.credential,
      epoch: 0,
      ledgerPosition: 0,
      ledgerHead: server.genesisHash,
      signatureSeedBase64: bytesToBase64(device.seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(device.seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(device.seeds.transportSeed),
      epochKeysBase64: Object.fromEntries(
        Object.entries(epochKeys).map(([key, value]) => [
          key,
          bytesToBase64(value),
        ]),
      ),
    });
  /** Appends an already signed record, as another client would. */
  const commit = async (record, extra) => {
    const reply = await handlers['e2eeWorkspaces:appendRecord']({
      ...extra,
      requestId: bytesToHex(random(16)),
      recordHex: bytesToHex(record),
    });
    if (reply.status !== 'committed') throw new Error('fixture append refused');
  };
  const prefix = (by) =>
    run(function* () {
      const device = yield* signer(by.seeds);
      while (protocol.isWriterPrefixDue(server.view)) {
        const record = yield* protocol.signWriterPrefix(server.view, device);
        yield* Effect.promise(() => commit(record));
      }
    });
  server.admit = async (by, device) => {
    await prefix(by);
    await commit(
      await run(function* () {
        const own = state().devices.get(by.id);
        const admission = yield* protocol.prepareDeviceAdmission({
          genesis: server.view.genesis,
          membershipId: own.membershipId,
          kind: 'personal',
          signer: yield* signer(device.seeds),
        });
        const prepared = ok(
          protocol.prepareLedgerCommand(
            server.view,
            ok(protocol.Bytes.deviceId(hexToBytes(by.id))),
            admission.command,
          ),
        );
        return yield* protocol.signLedgerRecord(
          prepared,
          yield* signer(by.seeds),
        );
      }),
      { credentialHash: digest(device.credential) },
    );
  };
  const transportKeyOf = (id) =>
    bytesToHex(state().devices.get(id).keyBundle.transportPublicKey);
  const desktopCommand = (by, key, command) =>
    real.desktop(
      by,
      epoch(),
      key,
      (recordHex) => commit(hexToBytes(recordHex)),
      command,
    );
  const sign = async (by, command) => {
    await prefix(by);
    await commit(
      await run(function* () {
        const prepared = ok(
          protocol.prepareLedgerCommand(
            server.view,
            ok(protocol.Bytes.deviceId(hexToBytes(by.id))),
            command,
          ),
        );
        return yield* protocol.signLedgerRecord(
          prepared,
          yield* signer(by.seeds),
        );
      }),
    );
  };
  /** Web and desktop can revoke without rotating; the ledger then requires a rotation. */
  server.revokeOnly = async (by, id, key) => {
    if (real) {
      await desktopCommand(by, key, {
        type: 'revoke',
        target: transportKeyOf(id),
      });
      return;
    }
    await sign(by, {
      _tag: 'RevokeDevice',
      target: ok(protocol.Bytes.deviceId(hexToBytes(id))),
    });
  };
  /** Removes a member without rotating. */
  server.removeMember = (by, membershipId) =>
    sign(by, {
      _tag: 'RemoveMember',
      membershipId: ok(protocol.Bytes.membershipId(hexToBytes(membershipId))),
    });
  const seal = (by, recipient, number, key, ledger) =>
    run(function* () {
      return yield* protocol.prepareEpochEnvelope({
        context: {
          genesis: server.view.genesis,
          epoch: number,
          sender: ok(protocol.Bytes.deviceId(hexToBytes(by.id))),
          recipient: ok(protocol.Bytes.deviceId(hexToBytes(recipient))),
        },
        key: ok(protocol.Bytes.epochKey(key)),
        signer: yield* signer(by.seeds),
        ledger: () => Effect.succeed(ledger),
      });
    });
  /** Sends the current key through the mailbox, as another online device does. */
  server.deliver = async (by, device, key, change = (frame) => frame) =>
    dispatch('e2eeMailbox:put', {
      workspaceId: WORKSPACE,
      credential: by.credential,
      id: bytesToHex(random(16)),
      frameHex: bytesToHex(
        change(await seal(by, device.id, epoch(), key, server.view)),
      ),
    });
  /**
   * What the shared `EpochPublisher` does on web and desktop: revoke `target`
   * (or only rotate, when the ledger requires it), stage an envelope for every remaining device, then commit the record. It
   * leaves the mailbox empty.
   */
  server.rotateLikeDesktop = async (by, target, previousKey) => {
    if (real)
      return (
        await desktopCommand(by, previousKey, {
          type: target ? 'revokeAndRotate' : 'rotate',
          ...(target ? { target: transportKeyOf(target.id) } : {}),
        })
      ).key;
    await prefix(by);
    const next = epoch() + 1;
    const nextKey = random(32);
    const commitment = ok(
      protocol.commitEpochKey(
        server.view.genesis,
        next,
        ok(protocol.Bytes.epochKey(nextKey)),
      ),
    );
    const packet = ok(
      protocol.sealHistoryPacket({
        genesis: server.view.genesis,
        epoch: next,
        currentKey: ok(protocol.Bytes.epochKey(nextKey)),
        previousKey: ok(protocol.Bytes.epochKey(previousKey)),
      }),
    );
    const body = ok(
      protocol.encodeCbor([
        server.view.head.toBytes(),
        hexToBytes(by.id),
        [
          ...(target ? [12, hexToBytes(target.id)] : [7]),
          next,
          commitment.toBytes(),
          packet,
        ],
      ]),
    );
    const record = await run(function* () {
      return yield* protocol.signLedgerRecord(
        ok(protocol.prepareLedgerRecord(server.view, body)),
        yield* signer(by.seeds),
      );
    });
    const recordHash = protocol.hashRecordBytes(record);
    const proposed = ok(
      protocol.extendLedger(server.view, [record], {
        head: recordHash,
        length: server.recordsHex.length + 1,
      }),
    );
    const rows = [];
    for (const recipient of [...proposed.inspectState().devices.keys()].sort())
      rows.push({
        recipient,
        frame: await seal(by, recipient, next, nextKey, proposed),
      });
    const group = ok(
      host.ownEpochStagedGroup({
        genesis: server.genesisHash,
        epoch: next,
        commitment: bytesToHex(commitment.toBytes()),
        recordHash: bytesToHex(recordHash.toBytes()),
        record,
        envelopes: rows,
      }),
    );
    // The check the shared publisher runs before staging.
    ok(protocol.authenticateEpochStagedGroup(proposed, group, true));
    handlers['e2eeEpochStaging:stageGroup']({
      credential: by.credential,
      group: host.encodeEpochStagedGroup(group),
    });
    await commit(record);
    return nextKey;
  };
  /** The device identity the phone currently keeps in its Keychain slot. */
  server.storedIdentity = (device) =>
    openCustodySlot(device.bridge, ACCOUNT, WORKSPACE);
  /** Pairs `phone` with the app's own requester and approver flows. */
  server.pair = async (approver, phone) => {
    const { createE2eeOnboardingController } =
      await import('../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts');
    const controller = (device, session) =>
      createE2eeOnboardingController({
        session,
        bridge: device.bridge,
        getAccountId: () => ACCOUNT,
      }).handlers;
    const approving = server.session(approver);
    const unlocked = await server.activate(approving);
    if (unlocked.state !== 'unlocked') throw new Error(unlocked.reason);
    const session = server.session(phone);
    const requester = controller(phone, session);
    const started = await requester.e2eePairStart({
      mode: 'requester',
      workspaceId: WORKSPACE,
      deviceLabel: 'iPhone',
    });
    const approverSide = controller(approver, approving);
    const seen = await approverSide.e2eePairStart({
      mode: 'approver',
      workspaceId: WORKSPACE,
      pairingCode: started.pairingCode,
    });
    await approverSide.e2eePairApprove({
      pairingSessionId: seen.pairingSessionId,
      approve: true,
      workspaceId: WORKSPACE,
    });
    const result = await requester.e2eePairPoll({
      pairingSessionId: started.pairingSessionId,
    });
    phone.id = (await server.storedIdentity(phone)).deviceId;
    return { session, status: result.status };
  };
  server.found = async (founder) => {
    const epochKey = random(32);
    const { createE2eeOnboardingController } =
      await import('../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts');
    // Real genesis from the app's own creation flow; the founder keeps its keys.
    let genesis;
    const bridge = {
      ...founder.bridge,
      async cloud(params) {
        if (params.path === 'e2eeWorkspaces:create') {
          genesis = params.args.genesisRecordHex;
          return { ok: true, value: { workspaceId: WORKSPACE } };
        }
        return { ok: true, value: null };
      },
    };
    const session = new E2eeSessionController(bridge);
    const onboarding = createE2eeOnboardingController({
      session,
      bridge,
      getAccountId: () => ACCOUNT,
    });
    await onboarding.handlers.e2eeCreateWorkspace({
      name: 'Keys',
      recoveryPassword: 'test-recovery-password',
    });
    const material = session.requireUnlocked(WORKSPACE);
    const record = hexToBytes(genesis);
    const head = protocol.hashRecordBytes(record);
    server.genesisHash = bytesToHex(head.toBytes());
    server.recordsHex.push(genesis);
    server.view = ok(
      protocol.verifyLedger({
        anchor: ok(protocol.Bytes.genesisHash(head.toBytes())),
        records: [record],
        checkpoint: { head, length: 1 },
      }),
    );
    server.founder = founder;
    founder.id = material.deviceId.toLowerCase();
    founder.credential = material.deviceCredential;
    founder.seeds = {
      signatureSeed: material.seeds.signatureSeed.slice(),
      encryptionSeed: material.seeds.encryptionSeed.slice(),
      transportSeed: material.seeds.transportSeed.slice(),
    };
    credentials.set(digest(founder.credential), founder.id);
    if (real) {
      const keys = ok(protocol.deriveDeviceKeySet(founder.seeds));
      await real.bindCredential(
        digest(founder.credential),
        bytesToHex(keys.bundle.transportPublicKey),
      );
      await real.sync(server.genesisHash, server.recordsHex);
    }
    epochKey.set(material.epochKeys.get(0));
    return epochKey;
  };
  return server;
}

/** Owner desktop, an old device to revoke, and a phone holding epoch 0. */
export async function makeWorkspace() {
  const server = await makeKeyServer();
  const desktop = server.identity();
  const key0 = await server.found(desktop);
  const old = server.identity();
  const phone = server.identity();
  await server.admit(desktop, old);
  await server.admit(desktop, phone);
  await server.save(phone, { 0: key0 });
  return { server, desktop, old, phone, key0 };
}
