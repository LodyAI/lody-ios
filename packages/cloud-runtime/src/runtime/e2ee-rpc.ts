import { StreamsClient, type StreamError } from '@loro-dev/streams-client';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
} from './live-read.ts';
import {
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';
import { resolveStreamsBucketId } from './streams-bucket.ts';

export type E2eeRpcGrant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  encrypted?: boolean;
  attachmentToken?: string;
}>;

export type E2eeRpcReply = {
  /** The device that signed the request; sealed exchanges bind it. */
  requesterDevice?: string;
  result?: unknown;
  error?: { code?: string; message?: string; data?: unknown };
};

interface StoredRpcOriginal {
  readonly target: string;
  readonly signer: string;
  readonly frame: Uint8Array;
}

interface E2eeRpcStoreService {
  read(
    direction: 'sent' | 'received',
    key: string,
  ): Effect.Effect<StoredRpcOriginal | undefined, Error>;
  retain(
    direction: 'sent' | 'received',
    key: string,
    record: StoredRpcOriginal,
  ): Effect.Effect<StoredRpcOriginal, Error>;
  replaceSent(
    key: string,
    expectedFrame: Uint8Array,
    record: StoredRpcOriginal,
  ): Effect.Effect<StoredRpcOriginal, Error>;
  readResponse(
    key: string,
    sequence: number,
  ): Effect.Effect<Uint8Array | undefined, Error>;
  retainResponse(
    key: string,
    sequence: number,
    frame: Uint8Array,
  ): Effect.Effect<void, Error>;
  retainResponsePages(
    key: string,
    frames: readonly Uint8Array[],
  ): Effect.Effect<void, Error>;
  close(): Effect.Effect<void, Error>;
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a[i]! ^ b[i]!;
  return diff === 0;
}

/**
 * Scope-isolated in-memory `E2eeRpcStore` for mobile runtime.
 * Wipes all retained ciphertext frames on `close()` (called on workspace/account
 * switch, halt, or dispose).
 */
export function createMemoryE2eeRpcStore(): E2eeRpcStoreService {
  const sent = new Map<string, StoredRpcOriginal>();
  const received = new Map<string, StoredRpcOriginal>();
  const responses = new Map<string, Map<number, Uint8Array>>();

  const cloneOriginal = (record: StoredRpcOriginal): StoredRpcOriginal => ({
    target: record.target,
    signer: record.signer,
    frame: Uint8Array.from(record.frame),
  });

  const bucket = (direction: 'sent' | 'received') =>
    direction === 'sent' ? sent : received;

  return {
    read: (direction, key) =>
      Effect.sync(() => {
        const hit = bucket(direction).get(key);
        return hit ? cloneOriginal(hit) : undefined;
      }),
    retain: (direction, key, record) =>
      Effect.sync(() => {
        const map = bucket(direction);
        const existing = map.get(key);
        if (existing) return cloneOriginal(existing);
        const stored = cloneOriginal(record);
        map.set(key, stored);
        return cloneOriginal(stored);
      }),
    replaceSent: (key, expectedFrame, record) =>
      Effect.try({
        try: () => {
          const existing = sent.get(key);
          if (!existing || !bytesEqual(existing.frame, expectedFrame)) {
            throw new Error('e2ee_rpc_replace_conflict');
          }
          existing.frame.fill(0);
          const stored = cloneOriginal(record);
          sent.set(key, stored);
          return cloneOriginal(stored);
        },
        catch: (error) =>
          error instanceof Error ? error : new Error('e2ee_rpc_replace_failed'),
      }),
    readResponse: (key, sequence) =>
      Effect.sync(() => {
        const frame = responses.get(key)?.get(sequence);
        return frame ? Uint8Array.from(frame) : undefined;
      }),
    retainResponse: (key, sequence, frame) =>
      Effect.sync(() => {
        let map = responses.get(key);
        if (!map) {
          map = new Map();
          responses.set(key, map);
        }
        if (!map.has(sequence)) {
          map.set(sequence, Uint8Array.from(frame));
        }
      }),
    retainResponsePages: (key, frames) =>
      Effect.sync(() => {
        let map = responses.get(key);
        if (!map) {
          map = new Map();
          responses.set(key, map);
        }
        for (let i = 0; i < frames.length; i += 1) {
          if (!map.has(i)) {
            map.set(i, Uint8Array.from(frames[i]!));
          }
        }
      }),
    close: () =>
      Effect.sync(() => {
        for (const item of sent.values()) item.frame.fill(0);
        for (const item of received.values()) item.frame.fill(0);
        for (const pageMap of responses.values()) {
          for (const frame of pageMap.values()) frame.fill(0);
          pageMap.clear();
        }
        sent.clear();
        received.clear();
        responses.clear();
      }),
  };
}

type RpcClientEntry = {
  readonly accountId: string;
  readonly workspaceId: string;
  readonly material: WorkspaceKeyMaterial;
  readonly requesterDevice: string;
  readonly client: any;
  readonly store: E2eeRpcStoreService;
};

type E2eeResponseWaiter = {
  grant: E2eeRpcGrant;
  onEnvelope: (frameHex: string) => Promise<void>;
  reject: (error: Error) => void;
};

type E2eeResponseChannel = {
  key: string;
  workspaceId: string;
  requesterDevice: string;
  streamId: string;
  client: StreamsClient;
  fallbackGrant: E2eeRpcGrant;
  offset: string;
  waiters: Map<string, E2eeResponseWaiter>;
  readerAbort: AbortController | null;
  readerLoop: Promise<void> | null;
};

const E2EE_RPC_STREAM_TTL_SECONDS = 24 * 60 * 60;
const E2EE_V3_MAX_MESSAGE_BYTES = 262_144;
const v3Utf8Encoder = new TextEncoder();

function isCodeCollabV3Method(method: string): boolean {
  return method.startsWith('code-collab/v3-');
}

function e2eeEnvelopeJsonBytes(id: string, frame: string): number {
  return v3Utf8Encoder.encode(JSON.stringify({ id, frame })).byteLength;
}
const RESPONSE_TAIL_TIMEOUT_MS = 5000;
const SLOW_RPC_MS = 1000;
const TRANSIENT_READ_RETRY_MS = [500, 1000, 2000];
const ENVELOPE_ID_PATTERN = /^[0-9a-f]{32}$/;
const ENVELOPE_FRAME_PATTERN = /^(?:[0-9a-f]{2})+$/;

let registeredSession: E2eeSessionController | undefined;
const rpcClients = new Map<string, RpcClientEntry>();
const responseChannels = new Map<string, E2eeResponseChannel>();
const pendingChannels = new Map<string, Promise<E2eeResponseChannel>>();
const ensuredStreams = new Set<string>();
/** Where to continue after a reader failed: a retry may keep its request id, so its reply may already be there. */
const resumeOffsets = new Map<string, string>();

export type E2eeRpcStage = 'prepare' | 'grant' | 'channel' | 'send' | 'reply';

/** Registers the active `E2eeSessionController` for E2EE `machineRpc` routing. */
export function setE2eeRpcSession(
  session: E2eeSessionController | undefined,
): void {
  if (registeredSession !== session) {
    resetE2eeRpcState();
    registeredSession = session;
  }
}

export function getE2eeRpcSession(): E2eeSessionController | undefined {
  return registeredSession;
}

/** Wipes all scope-isolated E2EE RPC stores and stops active response readers. */
export function resetE2eeRpcState(): void {
  const err = new Error('workspace_changed');
  for (const channel of responseChannels.values()) {
    const pending = [...channel.waiters.values()];
    channel.waiters.clear();
    channel.readerAbort?.abort();
    channel.readerAbort = null;
    for (const waiter of pending) waiter.reject(err);
  }
  responseChannels.clear();
  pendingChannels.clear();
  ensuredStreams.clear();
  resumeOffsets.clear();
  for (const entry of rpcClients.values()) {
    try {
      Effect.runSync(entry.store.close());
    } catch {
      // Best-effort wipe
    }
  }
  rpcClients.clear();
}

function rawE2eeStreamsClient(
  streamId: string,
  grant: {
    token: string;
    gatewayBaseUrl: string;
    bucketId?: string;
    encrypted?: boolean;
  },
  getGrant: E2eeRpcGrant,
): StreamsClient {
  const bucket = resolveStreamsBucketId(grant, true);
  return new StreamsClient({
    url: `${grant.gatewayBaseUrl.replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(streamId)}`,
    auth: async () => (await getGrant()).token,
    retry: { maxAttempts: 1 },
    timeout: {
      connectTimeoutMs: 15000,
      uploadTimeoutMs: 15000,
      pollTimeoutMs: 35000,
    },
  });
}

function isTerminalE2eeError(
  error: unknown,
  session: E2eeSessionController,
  workspaceId: string,
): boolean {
  const state = session.getStatus(workspaceId).state;
  if (
    state === 'revoked' ||
    state === 'upgrade_required' ||
    state === 'locked'
  ) {
    return true;
  }
  if (error instanceof ContractError) {
    return (
      error.code === 'e2ee_workspace_locked' ||
      error.code === 'e2ee_device_revoked' ||
      error.code === 'e2ee_member_removed' ||
      error.code === 'e2ee_upgrade_required' ||
      error.code === 'e2ee_rpc_method_not_allowed'
    );
  }
  return false;
}

function getOrCreateRpcClient(
  session: E2eeSessionController,
  workspaceId: string,
  upstream: UpstreamE2eeModule,
): RpcClientEntry {
  const material = session.requireUnlocked(workspaceId);
  const scopeKey = `${material.accountId}:${workspaceId}`;
  const existing = rpcClients.get(scopeKey);
  if (existing && existing.material === material) {
    return existing;
  }
  if (existing) {
    try {
      Effect.runSync(existing.store.close());
    } catch {
      // Best-effort cleanup
    }
    rpcClients.delete(scopeKey);
  }

  const derived = upstream.e2eeProtocol.deriveDeviceKeySet(material.seeds) as {
    _tag: string;
    success?: {
      bundle: {
        encryptionPublicKey: Uint8Array;
        transportPublicKey: Uint8Array;
      };
    };
  };
  if (derived._tag !== 'Success' || !derived.success) {
    throw new ContractError('e2ee_invalid_device_seeds', false);
  }
  const bundle = derived.success.bundle;
  const requesterDevice = bytesToHex(bundle.transportPublicKey);
  const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(material.genesisHash),
  );
  if (genesisRes._tag !== 'Success') {
    throw new ContractError('e2ee_invalid_genesis', false);
  }
  const store = createMemoryE2eeRpcStore();
  const ledgerEffect = () =>
    Effect.try({
      try: () => {
        const current = session.requireUnlocked(workspaceId);
        if (current !== material) {
          throw new ContractError('e2ee_workspace_locked', false);
        }
        return current.verifiedLedger;
      },
      catch: (err) =>
        err instanceof Error
          ? err
          : new ContractError('e2ee_workspace_locked', false),
    });

  const client = upstream.e2eeRpcClient.makeE2eeRpcClient({
    workspaceId,
    requesterDevice,
    originals: store,
    ledger: ledgerEffect,
    signIntent: (request: {
      kind: number;
      workspaceId: string;
      targetMachineId: string;
      scope: string;
      messageId: string;
      contentDigest: Uint8Array;
    }) =>
      Effect.scoped(
        Effect.gen(function* () {
          const current = session.requireUnlocked(workspaceId);
          if (current !== material) {
            return yield* Effect.fail(
              new ContractError('e2ee_workspace_locked', false),
            );
          }
          const view = current.verifiedLedger as {
            length: number;
            head: { toBytes: () => Uint8Array };
          };
          const ledgerPosition = view.length - 1;
          const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: current.seeds.signatureSeed,
            encryptionPublicKey: bundle.encryptionPublicKey,
            transportPublicKey: bundle.transportPublicKey,
          });
          const signature = yield* upstream.e2eeProtocol.signExecutionIntent({
            ...request,
            genesis: genesisRes.success,
            ledgerPosition,
            ledgerHead: view.head,
            signer,
          });
          return {
            signerDeviceId: signer.deviceId,
            ledgerPosition,
            ledgerHead: view.head.toBytes(),
            signature,
          };
        }),
      ),
    binding: (resource: string) =>
      Effect.gen(function* () {
        const current = session.requireUnlocked(workspaceId);
        if (current !== material) {
          return yield* Effect.fail(
            new ContractError('e2ee_workspace_locked', false),
          );
        }
        const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: current.seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        return yield* upstream.e2eeLoroStreams.makeRealtimeContentBinding({
          genesis: genesisRes.success,
          resource,
          signer,
          ledger: ledgerEffect,
          readEpochKey: (epoch: number) =>
            readFreshEpochKey(upstream, current, epoch),
        });
      }),
  });

  const entry: RpcClientEntry = {
    accountId: material.accountId,
    workspaceId,
    material,
    requesterDevice,
    client,
    store,
  };
  rpcClients.set(scopeKey, entry);
  return entry;
}

function decodeEnvelopes(
  bytes: Uint8Array,
): Array<{ id: string; frame: string }> {
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return [];
  }
  const list = Array.isArray(parsed) ? parsed : [parsed];
  const out: Array<{ id: string; frame: string }> = [];
  for (const item of list) {
    if (!item || typeof item !== 'object') continue;
    const id = (item as Record<string, unknown>).id;
    const frame = (item as Record<string, unknown>).frame;
    if (
      typeof id === 'string' &&
      ENVELOPE_ID_PATTERN.test(id) &&
      typeof frame === 'string' &&
      frame.length >= 286 &&
      ENVELOPE_FRAME_PATTERN.test(frame)
    ) {
      out.push({ id, frame });
    }
  }
  return out;
}

function sleepAbortable(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return Promise.reject(new Error('cancelled'));
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(new Error('cancelled'));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

function stopResponseReaderIfIdle(channel: E2eeResponseChannel): void {
  if (channel.waiters.size > 0) return;
  channel.readerAbort?.abort();
  channel.readerAbort = null;
}

function ensureResponseReader(channel: E2eeResponseChannel): void {
  if (channel.readerLoop || channel.waiters.size === 0) return;
  const abort = new AbortController();
  channel.readerAbort = abort;

  const dispatchBody = async (body: Uint8Array) => {
    for (const envelope of decodeEnvelopes(body)) {
      const waiter = channel.waiters.get(envelope.id);
      if (!waiter) continue;
      await waiter.onEnvelope(envelope.frame);
    }
  };

  const loop = (async () => {
    let transientFailures = 0;
    try {
      while (!abort.signal.aborted && channel.waiters.size > 0) {
        const useWs = streamsWebSocketEnabled;
        if (useWs) {
          const activeGrant =
            [...channel.waiters.values()].at(-1)?.grant ??
            channel.fallbackGrant;
          const resolved = await activeGrant();
          const tail = createTailReader(
            channel.client,
            streamsWebSocket(
              activeGrant,
              resolved.gatewayBaseUrl,
              channel.workspaceId,
            ),
          );
          try {
            while (!abort.signal.aborted && channel.waiters.size > 0) {
              const read = await tail.read({
                offset: channel.offset,
                signal: abort.signal,
              });
              if (!read.ok) {
                const err = read.result as StreamError;
                if (
                  (err.code === 'timeout' || err.code === 'network_error') &&
                  transientFailures < TRANSIENT_READ_RETRY_MS.length
                ) {
                  await sleepAbortable(
                    TRANSIENT_READ_RETRY_MS[transientFailures++]!,
                    abort.signal,
                  );
                  break;
                }
                throw new Error(err.code);
              }
              transientFailures = 0;
              channel.offset = read.result.nextOffset;
              if (read.result.payload) {
                await dispatchBody(read.result.payload.body);
              }
              if (read.result.closed) {
                responseChannels.delete(channel.key);
                throw new Error('e2ee_rpc_response_closed');
              }
            }
          } finally {
            tail.close();
          }
        } else {
          for await (const event of channel.client.live({
            offset: channel.offset,
            mode: 'long-poll',
            signal: abort.signal,
          })) {
            if (abort.signal.aborted || channel.waiters.size === 0) break;
            if (event.type === 'error' || event.type === 'reconnecting') {
              const code = event.error.code;
              if (
                (code === 'timeout' || code === 'network_error') &&
                transientFailures < TRANSIENT_READ_RETRY_MS.length
              ) {
                await sleepAbortable(
                  TRANSIENT_READ_RETRY_MS[transientFailures++]!,
                  abort.signal,
                );
                break;
              }
              throw new Error(code);
            }
            if (event.type !== 'data') continue;
            transientFailures = 0;
            channel.offset = event.nextOffset;
            await dispatchBody(event.payload.body);
          }
        }
      }
    } catch (error) {
      if (!abort.signal.aborted) {
        const failure =
          error instanceof Error ? error : new Error('e2ee_rpc_read_failed');
        responseChannels.delete(channel.key);
        // Any other failure may come from the position itself.
        const usable =
          failure.message === 'timeout' || failure.message === 'network_error';
        resumeOffsets.set(channel.key, usable ? channel.offset : '-1');
        const pending = [...channel.waiters.values()];
        channel.waiters.clear();
        for (const waiter of pending) waiter.reject(failure);
      }
    } finally {
      channel.readerLoop = null;
      if (channel.readerAbort === abort) channel.readerAbort = null;
      if (
        channel.waiters.size > 0 &&
        responseChannels.get(channel.key) === channel
      ) {
        ensureResponseReader(channel);
      }
    }
  })();
  channel.readerLoop = loop;
}

const responseChannelKey = (
  accountId: string,
  workspaceId: string,
  requesterDevice: string,
) => `${accountId}:${workspaceId}:${requesterDevice}`;

/**
 * The reply stream keeps a day of replies, and none of them can answer a request that
 * has not been sent. Callers await this before sending. Without a known end it reads
 * everything, which is slow but cannot miss the reply.
 */
async function responseStartOffset(
  client: Pick<StreamsClient, 'head'>,
  key: string,
  createdNow: boolean,
): Promise<string> {
  if (createdNow) return '-1';
  const resume = resumeOffsets.get(key);
  if (resume !== undefined) return resume;
  const head = await client
    .head({ signal: AbortSignal.timeout(RESPONSE_TAIL_TIMEOUT_MS) })
    .catch(() => undefined);
  return head?.ok ? head.result.nextOffset : '-1';
}

async function getOrCreateResponseChannel(
  accountId: string,
  workspaceId: string,
  requesterDevice: string,
  streamId: string,
  getGrant: E2eeRpcGrant,
  signal: AbortSignal,
): Promise<E2eeResponseChannel> {
  signal.throwIfAborted();
  const key = responseChannelKey(accountId, workspaceId, requesterDevice);
  const existing = responseChannels.get(key);
  if (existing) {
    existing.fallbackGrant = getGrant;
    return existing;
  }
  const inFlight = pendingChannels.get(key);
  if (inFlight) {
    const channel = await inFlight;
    signal.throwIfAborted();
    channel.fallbackGrant = getGrant;
    return channel;
  }
  let creation!: Promise<E2eeResponseChannel>;
  creation = (async (): Promise<E2eeResponseChannel> => {
    const grant = await getGrant();
    const client = rawE2eeStreamsClient(streamId, grant, getGrant);
    const created = await client.create({
      contentType: 'application/json',
      ttlSeconds: E2EE_RPC_STREAM_TTL_SECONDS,
    });
    if (!created.ok && created.result.code !== 'conflict') {
      throw new Error(created.result.code);
    }
    const offset = await responseStartOffset(
      client,
      key,
      created.ok && created.result.created,
    );
    const channel: E2eeResponseChannel = {
      key,
      workspaceId,
      requesterDevice,
      streamId,
      client,
      fallbackGrant: getGrant,
      offset,
      waiters: new Map(),
      readerAbort: null,
      readerLoop: null,
    };
    if (pendingChannels.get(key) === creation) {
      ensuredStreams.add(`${key}:${streamId}`);
      responseChannels.set(key, channel);
      resumeOffsets.delete(key);
    }
    return channel;
  })();
  pendingChannels.set(key, creation);
  try {
    const channel = await creation;
    signal.throwIfAborted();
    return channel;
  } finally {
    if (pendingChannels.get(key) === creation) {
      pendingChannels.delete(key);
    }
  }
}

async function appendEncryptedEnvelope(
  streamId: string,
  envelope: { id: string; frame: string },
  getGrant: E2eeRpcGrant,
  signal: AbortSignal,
): Promise<void> {
  signal.throwIfAborted();
  const grant = await getGrant();
  signal.throwIfAborted();
  const client = rawE2eeStreamsClient(streamId, grant, getGrant);
  const body = new TextEncoder().encode(JSON.stringify(envelope));
  if (!ensuredStreams.has(streamId)) {
    const created = await client.create({
      contentType: 'application/json',
      ttlSeconds: E2EE_RPC_STREAM_TTL_SECONDS,
    });
    if (created.ok || created.result.code === 'conflict') {
      ensuredStreams.add(streamId);
    }
  }
  const first = await client.append({
    part: { contentType: 'application/json', body },
  });
  if (first.ok) return;
  if (first.result.code === 'not_found') {
    ensuredStreams.delete(streamId);
    const created = await client.create({
      contentType: 'application/json',
      ttlSeconds: E2EE_RPC_STREAM_TTL_SECONDS,
    });
    if (!created.ok && created.result.code !== 'conflict') {
      throw new Error(created.result.code);
    }
    ensuredStreams.add(streamId);
    const retry = await client.append({
      part: { contentType: 'application/json', body },
    });
    if (retry.ok) return;
    throw new Error(retry.result.code);
  }
  throw new Error(first.result.code);
}

function sanitizeFeatureParams(method: string, params: unknown): unknown {
  if (
    (method === 'session/steer' || method === 'session/edit-and-resend') &&
    params &&
    typeof params === 'object' &&
    !Array.isArray(params) &&
    Object.hasOwn(params, 'e2eeIntent')
  ) {
    const { e2eeIntent: _stripped, ...rest } = params as Record<
      string,
      unknown
    >;
    return rest;
  }
  return params;
}

export async function supportsE2eeFeatureMethod(
  method: string,
): Promise<boolean> {
  const upstream = await loadUpstreamE2ee();
  return Boolean(upstream.e2eeRpcShared?.isE2eeFeatureMethod?.(method));
}

/**
 * Sends a `machineRpc` call over the upstream-compatible E2EE RPC protocol
 * (`e2ee-rpc:req:<base64url(machineId)>` / `e2ee-rpc:res:<requesterDevice>`).
 * Fails closed on any method outside `'session/dispatch-turn'` and
 * `E2EE_RPC_POLICIES` — never falls back to plaintext `:rpc:req:`.
 */
export async function sendE2eeMachineRpc(options: {
  session: E2eeSessionController;
  workspaceId: string;
  machineId: string;
  method: string;
  params: unknown;
  getGrant: E2eeRpcGrant;
  signal: AbortSignal;
  onTiming?: (stage: E2eeRpcStage, ms: number) => void;
}): Promise<E2eeRpcReply> {
  const marks: Array<{ stage: E2eeRpcStage; at: number }> = [];
  const start = performance.now();
  let firstOnChannel = false;
  try {
    return await runE2eeMachineRpc(options, (stage, opensChannel) => {
      marks.push({ stage, at: performance.now() });
      firstOnChannel ||= opensChannel === true;
    });
  } finally {
    const end = performance.now();
    if (options.onTiming && (firstOnChannel || end - start >= SLOW_RPC_MS)) {
      marks.forEach(({ stage, at }, index) =>
        options.onTiming?.(
          stage,
          Math.round((marks[index + 1]?.at ?? end) - at),
        ),
      );
    }
  }
}

async function runE2eeMachineRpc(
  options: Omit<Parameters<typeof sendE2eeMachineRpc>[0], 'onTiming'>,
  enter: (stage: E2eeRpcStage, opensChannel?: boolean) => void,
): Promise<E2eeRpcReply> {
  const { session, workspaceId, machineId, method, params, getGrant, signal } =
    options;
  signal.throwIfAborted();
  enter('prepare');
  const upstream = await loadUpstreamE2ee();
  const isDispatch = method === 'session/dispatch-turn';
  const isFeature =
    !isDispatch && upstream.e2eeRpcShared.isE2eeFeatureMethod(method);
  if (!isDispatch && !isFeature) {
    throw new ContractError(
      'e2ee_rpc_method_not_allowed',
      false,
      `Method ${method} is not allowed in E2EE workspaces`,
    );
  }

  let entry = getOrCreateRpcClient(session, workspaceId, upstream);
  const requestStream = upstream.e2eeRpcResource.e2eeRpcRequestStream(
    workspaceId,
    machineId,
  );
  const requesterDevice = entry.requesterDevice;
  const responseStream = upstream.e2eeRpcResource.e2eeRpcResponseStream(
    workspaceId,
    entry.requesterDevice,
  );

  const runWithLedgerRefreshRetry = async <T>(
    work: (current: RpcClientEntry) => Promise<T>,
  ): Promise<T> => {
    try {
      return await work(entry);
    } catch (firstError) {
      if (isTerminalE2eeError(firstError, session, workspaceId)) {
        throw firstError;
      }
      if (upstream.e2eeCore.upgradeHaltOf(firstError)) {
        session.haltWorkspace(
          workspaceId,
          'upgrade_required',
          'e2ee_rpc_upgrade_required',
        );
        throw new ContractError('e2ee_upgrade_required', false);
      }
      await session.refreshWorkspaceLedger(workspaceId);
      entry = getOrCreateRpcClient(session, workspaceId, upstream);
      return await work(entry);
    }
  };

  let requestId: string;
  let frames: string[];
  let acceptFrame: (frameHex: string) => Promise<E2eeRpcReply | null>;

  if (isDispatch) {
    const raw = (params ?? {}) as Record<string, unknown>;
    const dispatchInput = {
      sessionId: String(raw.sessionId ?? ''),
      userTurnId: String(raw.userTurnId ?? ''),
      userId: String(raw.userId ?? ''),
      timestamp: String(raw.timestamp ?? ''),
      inputConfig: raw.inputConfig,
    };
    const prepared = (await runWithLedgerRefreshRetry((current) =>
      Effect.runPromise(
        current.client.prepareDispatch(machineId, dispatchInput),
      ),
    )) as { requestId: string; frameHex: string; frames?: string[] };
    requestId = prepared.requestId;
    frames = prepared.frames ?? [prepared.frameHex];
    acceptFrame = async (frameHex: string) => {
      const ack = await runWithLedgerRefreshRetry((current) =>
        Effect.runPromise(
          current.client.acceptResponse(machineId, dispatchInput, frameHex),
        ),
      );
      return { result: ack };
    };
  } else {
    const featureRequestId = bytesToHex(
      crypto.getRandomValues(new Uint8Array(16)),
    );
    const featureInput = {
      requestId: featureRequestId,
      request: {
        method,
        workspaceId,
        machineId,
        params: sanitizeFeatureParams(method, params),
      },
    };
    const prepared = (await runWithLedgerRefreshRetry((current) =>
      Effect.runPromise(current.client.prepareFeature(featureInput)),
    )) as { requestId: string; frameHex: string; frames?: string[] };
    requestId = prepared.requestId;
    frames = prepared.frames ?? [prepared.frameHex];
    if (isCodeCollabV3Method(method)) {
      if (frames.length !== 1) {
        throw new ContractError(
          'budget_too_small',
          false,
          'Code Collab v3 E2EE request must fit in a single frame',
        );
      }
      if (
        e2eeEnvelopeJsonBytes(requestId, frames[0]!) > E2EE_V3_MAX_MESSAGE_BYTES
      ) {
        throw new ContractError(
          'budget_too_small',
          false,
          'Code Collab v3 E2EE request exceeds 262,144-byte limit',
        );
      }
    }
    acceptFrame = async (frameHex: string) => {
      if (
        isCodeCollabV3Method(method) &&
        e2eeEnvelopeJsonBytes(requestId, frameHex) > E2EE_V3_MAX_MESSAGE_BYTES
      ) {
        throw new ContractError(
          'too_large',
          false,
          'Code Collab v3 E2EE response exceeds 262,144-byte limit',
        );
      }
      const outcome = (await runWithLedgerRefreshRetry((current) =>
        Effect.runPromise(
          current.client.acceptFeatureResponse(featureInput, frameHex),
        ),
      )) as
        | {
            ok: boolean;
            result?: unknown;
            code?: string;
            error?: string;
            data?: unknown;
          }
        | null
        | undefined;
      if (outcome === null || outcome === undefined) {
        if (isCodeCollabV3Method(method)) {
          throw new ContractError(
            'invalid_rpc_response',
            false,
            'Code Collab v3 E2EE response must be a single final frame',
          );
        }
        return null;
      }
      if (outcome.ok) {
        return { result: outcome.result };
      }
      return {
        error: {
          code: outcome.code,
          message: outcome.error,
          data: outcome.data,
        },
      };
    };
  }

  enter('grant');
  await getGrant();
  enter(
    'channel',
    !responseChannels.has(
      responseChannelKey(entry.accountId, workspaceId, entry.requesterDevice),
    ),
  );
  const channel = await getOrCreateResponseChannel(
    entry.accountId,
    workspaceId,
    entry.requesterDevice,
    responseStream,
    getGrant,
    signal,
  );
  signal.throwIfAborted();

  const replyPromise = new Promise<E2eeRpcReply>((resolve, reject) => {
    let settled = false;
    const cleanup = () => {
      signal.removeEventListener('abort', onAbort);
      channel.waiters.delete(requestId);
      stopResponseReaderIfIdle(channel);
    };
    const onAbort = () => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(new Error('cancelled'));
    };
    channel.waiters.set(requestId, {
      grant: getGrant,
      onEnvelope: async (frameHex) => {
        if (settled) return;
        try {
          const reply = await acceptFrame(frameHex);
          if (reply !== null && !settled) {
            settled = true;
            cleanup();
            resolve(reply);
          }
        } catch (error) {
          if (isTerminalE2eeError(error, session, workspaceId) && !settled) {
            settled = true;
            cleanup();
            reject(
              error instanceof Error
                ? error
                : new Error('e2ee_rpc_response_invalid'),
            );
          }
          // Non-terminal invalid/spoofed envelopes are ignored while waiting for the authentic reply.
        }
      },
      reject: (error) => {
        if (settled) return;
        settled = true;
        cleanup();
        reject(error);
      },
    });
    signal.addEventListener('abort', onAbort, { once: true });
  });

  enter('send');
  try {
    for (const frame of frames) {
      await appendEncryptedEnvelope(
        requestStream,
        { id: requestId, frame },
        getGrant,
        signal,
      );
    }
  } catch (error) {
    channel.waiters.delete(requestId);
    stopResponseReaderIfIdle(channel);
    replyPromise.catch(() => {});
    throw error;
  }

  enter('reply');
  ensureResponseReader(channel);
  return replyPromise.then((reply) => ({ ...reply, requesterDevice }));
}
