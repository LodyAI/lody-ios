import type { PlainCodeCollab } from './plain-code-collab';
import { clientFor } from './session';
import type { StreamError } from '@loro-dev/streams-client';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
} from './live-read.ts';

type Grant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  encrypted?: boolean;
  attachmentToken?: string;
}>;

export type E2eeMachineRpcHandler = {
  isWorkspaceEncrypted: (workspaceId: string) => boolean;
  supportsMethod?: (method: string) => Promise<boolean> | boolean;
  send: (options: {
    workspaceId: string;
    machineId: string;
    method: string;
    params: unknown;
    getGrant: Grant;
    signal: AbortSignal;
  }) => Promise<RpcReply>;
  reset: () => void;
};

let e2eeRpcHandler: E2eeMachineRpcHandler | undefined;

export function registerE2eeRpcHandler(
  handler: E2eeMachineRpcHandler | undefined,
): void {
  e2eeRpcHandler = handler;
}

/** Whether the active E2EE feature RPC transport actually admits `method`. */
export async function e2eeTransportSupportsMethod(
  method: string,
): Promise<boolean> {
  if (!e2eeRpcHandler?.supportsMethod) return false;
  try {
    return (await e2eeRpcHandler.supportsMethod(method)) === true;
  } catch {
    return false;
  }
}

/** Whether requests to this workspace's machines go through the encrypted feature channel. */
export async function isEncryptedWorkspace(
  workspaceId: string,
  getGrant: Grant,
): Promise<boolean> {
  if (e2eeRpcHandler?.isWorkspaceEncrypted(workspaceId)) return true;
  try {
    return (await getGrant())?.encrypted === true;
  } catch {
    return false;
  }
}

export type RpcReply = {
  /** Encrypted workspaces only: the device that signed the request. */
  requesterDevice?: string;
  result?: unknown;
  error?: { code?: string; message?: string; data?: unknown };
};

export class MachineRpcTransportError extends Error {
  readonly code: 'timeout' | 'network_error';
  constructor(code: 'timeout' | 'network_error') {
    super(code);
    this.code = code;
  }
}

function rpcStreamError({ code }: StreamError): Error {
  return code === 'timeout' || code === 'network_error'
    ? new MachineRpcTransportError(code)
    : new Error(code);
}

export type PreparedRpcReply = {
  replyTo: string;
  response: Awaited<ReturnType<typeof clientFor>>;
};

const SHARED_REPLY_TTL_SECONDS = 24 * 60 * 60;
const MAX_SHARED_REPLY_CHANNELS = 32;
const TRANSIENT_READ_RETRY_MS = [500, 1000, 2000];

type RpcWaiter = {
  method: string;
  grant: Grant;
  onProgress?: (progress: Record<string, unknown>) => void;
  resolve: (reply: RpcReply) => void;
  reject: (error: Error) => void;
  cleanup: () => void;
};

type SharedReplyChannel = {
  key: string;
  workspaceId: string;
  machineId: string;
  replyTo: string;
  response: Awaited<ReturnType<typeof clientFor>>;
  fallbackGrant: Grant;
  offset: string;
  waiters: Map<string, RpcWaiter>;
  readerAbort: AbortController | null;
  readerLoop: Promise<void> | null;
  lastUsedAt: number;
};

type ChannelEntry =
  | { status: 'creating'; promise: Promise<SharedReplyChannel> }
  | { status: 'ready'; channel: SharedReplyChannel };

const channels = new Map<string, ChannelEntry>();

export function resetSharedRpcReplies() {
  e2eeRpcHandler?.reset();
  const err = new Error('workspace_changed');
  for (const entry of channels.values()) {
    if (entry.status !== 'ready') continue;
    const { channel } = entry;
    const pending = [...channel.waiters.values()];
    channel.waiters.clear();
    channel.readerAbort?.abort();
    channel.readerAbort = null;
    for (const waiter of pending) waiter.reject(err);
  }
  channels.clear();
}

function evictChannel(channel: SharedReplyChannel) {
  const entry = channels.get(channel.key);
  if (entry?.status === 'ready' && entry.channel === channel) {
    channels.delete(channel.key);
  }
}

function pruneIdleChannels() {
  if (channels.size <= MAX_SHARED_REPLY_CHANNELS) return;
  let oldest: SharedReplyChannel | undefined;
  for (const entry of channels.values()) {
    if (entry.status !== 'ready' || entry.channel.waiters.size > 0) continue;
    if (!oldest || entry.channel.lastUsedAt < oldest.lastUsedAt)
      oldest = entry.channel;
  }
  if (oldest) evictChannel(oldest);
}

function abortError(signal: AbortSignal): Error {
  if (signal.reason instanceof Error) return signal.reason;
  const error = new Error('This operation was aborted');
  error.name = 'AbortError';
  return error;
}

function raceSignal<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    promise.catch(() => {});
    return Promise.reject(abortError(signal));
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(abortError(signal));
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        resolve(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        reject(error);
      },
    );
  });
}

function sleepAbortable(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return Promise.reject(abortError(signal));
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(abortError(signal));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

async function createReplyStream(
  workspaceId: string,
  machineId: string,
  grant: Grant,
  ttlSeconds: number,
): Promise<PreparedRpcReply> {
  const replyTo = `${workspaceId}:rpc:res:${machineId}:${crypto.randomUUID()}`;
  const response = await clientFor(replyTo, grant);
  const created = await response.create({
    contentType: 'application/json',
    ttlSeconds,
  });
  if (!created.ok) throw rpcStreamError(created.result);
  return { replyTo, response };
}

/**
 * Resolves a grant for the shared reader by trying live waiters' grants in
 * reverse insertion order before falling back to the channel's last grant, so
 * one cancelled/closed session's grant cannot poison unrelated concurrent RPCs.
 */
async function resolveChannelGrant(channel: SharedReplyChannel): Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  attachmentToken?: string;
}> {
  const candidates = [...channel.waiters.values()]
    .reverse()
    .map((w) => w.grant);
  if (!candidates.length) candidates.push(channel.fallbackGrant);
  let lastError: unknown;
  for (const candidate of candidates) {
    try {
      return await candidate();
    } catch (error) {
      lastError = error;
    }
  }
  throw lastError instanceof Error ? lastError : new Error('grant_unavailable');
}

async function createSharedReplyChannel(
  key: string,
  workspaceId: string,
  machineId: string,
  grant: Grant,
  timeoutMs: number,
): Promise<SharedReplyChannel> {
  const ttlSeconds = Math.max(
    SHARED_REPLY_TTL_SECONDS,
    Math.ceil(timeoutMs / 1000) + 60,
  );
  const { replyTo, response } = await createReplyStream(
    workspaceId,
    machineId,
    grant,
    ttlSeconds,
  );
  return {
    key,
    workspaceId,
    machineId,
    replyTo,
    response,
    fallbackGrant: grant,
    offset: '-1',
    waiters: new Map(),
    readerAbort: null,
    readerLoop: null,
    lastUsedAt: Date.now(),
  };
}

async function getSharedReplyChannel(
  workspaceId: string,
  machineId: string,
  getGrant: Grant,
  signal: AbortSignal,
  timeoutMs: number,
): Promise<SharedReplyChannel> {
  signal.throwIfAborted();
  const key = `${workspaceId}\0${machineId}`;
  const existing = channels.get(key);
  if (existing?.status === 'ready') {
    existing.channel.fallbackGrant = getGrant;
    existing.channel.lastUsedAt = Date.now();
    return existing.channel;
  }
  let entry: Extract<ChannelEntry, { status: 'creating' }>;
  if (existing?.status === 'creating') {
    entry = existing;
  } else {
    entry = {
      status: 'creating',
      promise: createSharedReplyChannel(
        key,
        workspaceId,
        machineId,
        getGrant,
        timeoutMs,
      ).then(
        (channel) => {
          // Only promote to 'ready' if no resetSharedRpcReplies() superseded this creation.
          if (channels.get(key) === entry) {
            channels.set(key, { status: 'ready', channel });
            pruneIdleChannels();
          }
          return channel;
        },
        (error) => {
          if (channels.get(key) === entry) channels.delete(key);
          throw error;
        },
      ),
    };
    channels.set(key, entry);
  }
  const channel = await raceSignal(entry.promise, signal);
  signal.throwIfAborted();
  channel.fallbackGrant = getGrant;
  channel.lastUsedAt = Date.now();
  return channel;
}

function isProgressReply(
  method: string,
  reply: RpcReply & { id?: string },
): Record<string, unknown> | undefined {
  const progress = reply.result as Record<string, unknown> | undefined;
  if (
    (progress?.type === 'machine/acp-binary-progress' &&
      [
        'machine/acp-capabilities-refresh',
        'machine/acp-binary-install',
        'machine/acp-binary-status',
      ].includes(method)) ||
    (method === 'machine/acp-authenticate' &&
      progress?.type === 'machine/acp-authentication-progress')
  ) {
    return progress;
  }
  return undefined;
}

function stopChannelReaderIfIdle(channel: SharedReplyChannel) {
  if (channel.waiters.size > 0) return;
  channel.readerAbort?.abort();
  channel.readerAbort = null;
}

function ensureChannelReader(channel: SharedReplyChannel) {
  if (channel.readerLoop || channel.waiters.size === 0) return;
  const abort = new AbortController();
  channel.readerAbort = abort;
  const channelGrant: Grant = () => resolveChannelGrant(channel);
  let loop: Promise<void> | null = null;
  loop = (async () => {
    let tail: Awaited<ReturnType<typeof replyReader>> | undefined;
    let transientErrors = 0;
    try {
      const response = await clientFor(channel.replyTo, channelGrant);
      if (abort.signal.aborted) return;
      channel.response = response;
      tail = streamsWebSocketEnabled
        ? await replyReader(response, channel.workspaceId, channelGrant)
        : undefined;
      while (!abort.signal.aborted && channel.waiters.size > 0) {
        const read = tail
          ? await tail.read({ offset: channel.offset, signal: abort.signal })
          : await response.readOnce({
              offset: channel.offset,
              live: 'long-poll',
              signal: abort.signal,
            });
        if (!read.ok) {
          const { code } = read.result;
          // Transient poll timeouts / network blips must not fail slow or newly-sent
          // concurrent waiters; each waiter enforces its own AbortSignal deadline.
          if (code === 'timeout') {
            transientErrors = 0;
            continue;
          }
          if (code === 'network_error') {
            const delay =
              TRANSIENT_READ_RETRY_MS[
                Math.min(transientErrors++, TRANSIENT_READ_RETRY_MS.length - 1)
              ];
            await sleepAbortable(delay, abort.signal);
            continue;
          }
          if (code === 'not_found' || code === 'gone') evictChannel(channel);
          throw rpcStreamError(read.result);
        }
        transientErrors = 0;
        channel.offset = read.result.nextOffset;
        channel.lastUsedAt = Date.now();
        if (read.result.payload) {
          for (const reply of decodeReplies(read.result.payload.body)) {
            if (!reply.id) continue;
            const waiter = channel.waiters.get(reply.id);
            if (!waiter) continue;
            const progress = isProgressReply(waiter.method, reply);
            if (progress) {
              waiter.onProgress?.(progress);
              continue;
            }
            channel.waiters.delete(reply.id);
            waiter.resolve(reply);
          }
        }
        if (read.result.closed) {
          evictChannel(channel);
          if (channel.waiters.size > 0) throw new Error('closed');
          break;
        }
      }
    } catch (error) {
      if (abort.signal.aborted) return;
      const err = error instanceof Error ? error : new Error(String(error));
      const pending = [...channel.waiters.values()];
      channel.waiters.clear();
      for (const waiter of pending) waiter.reject(err);
    } finally {
      tail?.close();
      if (channel.readerAbort === abort) channel.readerAbort = null;
      if (channel.readerLoop === loop) channel.readerLoop = null;
      if (channel.waiters.size > 0) ensureChannelReader(channel);
    }
  })();
  channel.readerLoop = loop;
}

/** Dedicated one-shot reply stream (used by `subscribeMachineHistory`). */
async function prepareDedicatedReply(
  workspaceId: string,
  machineId: string,
  grant: Grant,
  signal: AbortSignal,
  timeoutMs: number,
): Promise<PreparedRpcReply> {
  signal.throwIfAborted();
  const prepared = await createReplyStream(
    workspaceId,
    machineId,
    grant,
    Math.max(300, Math.ceil(timeoutMs / 1000) + 60),
  );
  signal.throwIfAborted();
  return prepared;
}

export async function prepareRpcReply(
  workspaceId: string,
  machineId: string,
  getGrant: Grant,
  signal: AbortSignal,
  timeoutMs = 30000,
): Promise<PreparedRpcReply> {
  const channel = await getSharedReplyChannel(
    workspaceId,
    machineId,
    getGrant,
    signal,
    timeoutMs,
  );
  return { replyTo: channel.replyTo, response: channel.response };
}

function scopedGrant(getGrant: Grant, signal: AbortSignal): Grant {
  return async () => {
    signal.throwIfAborted();
    const value = await getGrant();
    signal.throwIfAborted();
    return value;
  };
}

// Bind the proof after the shared reply stream and exact request expiry are known.
const V3_MAX_MESSAGE_BYTES = 262144;
class PlainRead {
  constructor(
    readonly owner: string,
    readonly params: unknown,
    readonly auth: Awaited<ReturnType<PlainCodeCollab['authorize']>>,
  ) {}
}
async function appendRequest(args: {
  workspaceId: string;
  machineId: string;
  method: string;
  params: unknown;
  replyTo: string;
  id: string;
  timeoutMs: number;
  grant: Grant;
  signal: AbortSignal;
  e2eeIntent?: string;
}) {
  const {
    workspaceId,
    machineId,
    method,
    params,
    replyTo,
    id,
    timeoutMs,
    grant,
    signal,
    e2eeIntent,
  } = args;
  const client = await clientFor(`${workspaceId}:rpc:req:${machineId}`, grant);
  signal.throwIfAborted();
  const now = Date.now();
  const outbound =
    params instanceof PlainRead
      ? await sealPayload(params.owner, {
          params: params.params,
          v3Proof: params.auth.proof(id, replyTo, now + timeoutMs),
        })
      : params;
  if (params instanceof PlainRead) params.auth.check();
  signal.throwIfAborted();
  const body = JSON.stringify({
    jsonrpc: '2.0',
    id,
    rpcVersion: '1',
    workspaceId,
    machineId,
    replyTo,
    sentAt: now,
    expiresAt: now + timeoutMs,
    method,
    params: outbound,
    ...(e2eeIntent ? { e2eeIntent } : {}),
  });
  if (
    params instanceof PlainRead &&
    new TextEncoder().encode(body).byteLength > V3_MAX_MESSAGE_BYTES
  )
    throw new Error('item_too_large');
  const sent = await client.append({
    part: { contentType: 'application/json', body },
  });
  if (!sent.ok) throw rpcStreamError(sent.result);
}

/** With the switch on, replies follow the reply stream over the pooled socket. */
async function replyReader(
  response: Awaited<ReturnType<typeof clientFor>>,
  workspaceId: string,
  grant: Grant,
) {
  const { gatewayBaseUrl } = await grant();
  return createTailReader(
    response,
    streamsWebSocket(grant, gatewayBaseUrl, workspaceId),
  );
}

function decodeReplies(bytes: Uint8Array): (RpcReply & { id?: string })[] {
  const parsed = JSON.parse(new TextDecoder().decode(bytes));
  return Array.isArray(parsed) ? parsed : [parsed];
}

export async function machineRpc(
  workspaceId: string,
  machineId: string,
  method: string,
  params: unknown,
  getGrant: Grant,
  signal: AbortSignal,
  onProgress?: (progress: Record<string, unknown>) => void,
  timeoutMs = 30000,
  id: string = crypto.randomUUID(),
  preparedReply?: Promise<PreparedRpcReply>,
  e2eeIntent?: string,
): Promise<RpcReply> {
  const grant = scopedGrant(getGrant, signal);
  if (e2eeRpcHandler?.isWorkspaceEncrypted(workspaceId)) {
    if (params instanceof PlainRead) throw new Error('workspace_changed');
    return await e2eeRpcHandler.send({
      workspaceId,
      machineId,
      method,
      params,
      getGrant: grant,
      signal,
    });
  }
  const initialGrant = await grant();
  if (initialGrant?.encrypted) {
    if (params instanceof PlainRead) throw new Error('workspace_changed');
    if (!e2eeRpcHandler) {
      const error = new Error('e2ee_workspace_locked') as Error & {
        code?: string;
      };
      error.code = 'e2ee_workspace_locked';
      throw error;
    }
    return await e2eeRpcHandler.send({
      workspaceId,
      machineId,
      method,
      params,
      getGrant: grant,
      signal,
    });
  }
  if (preparedReply) {
    await preparedReply;
    signal.throwIfAborted();
  }
  const channel = await getSharedReplyChannel(
    workspaceId,
    machineId,
    getGrant,
    signal,
    timeoutMs,
  );
  signal.throwIfAborted();
  const replyPromise = new Promise<RpcReply>((resolve, reject) => {
    let settled = false;
    const onAbort = () => {
      if (settled) return;
      settled = true;
      channel.waiters.delete(id);
      stopChannelReaderIfIdle(channel);
      reject(new Error('cancelled'));
    };
    const cleanup = () => {
      signal.removeEventListener('abort', onAbort);
    };
    channel.waiters.set(id, {
      method,
      grant: getGrant,
      onProgress,
      cleanup,
      resolve: (reply) => {
        if (settled) return;
        settled = true;
        cleanup();
        stopChannelReaderIfIdle(channel);
        resolve(reply);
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
  try {
    await appendRequest({
      workspaceId,
      machineId,
      method,
      params,
      replyTo: channel.replyTo,
      id,
      timeoutMs,
      grant,
      signal,
      ...(e2eeIntent ? { e2eeIntent } : {}),
    });
  } catch (error) {
    const waiter = channel.waiters.get(id);
    channel.waiters.delete(id);
    waiter?.cleanup();
    stopChannelReaderIfIdle(channel);
    replyPromise.catch(() => {});
    throw error;
  }
  ensureChannelReader(channel);
  return replyPromise;
}

export async function subscribeMachineHistory(options: {
  workspaceId: string;
  machineId: string;
  params: ContentEnvelope;
  closeParams: () => Promise<ContentEnvelope>;
  getGrant: Grant;
  signal: AbortSignal;
  timeoutMs: number;
  onReply: (reply: RpcReply) => Promise<boolean>;
}): Promise<void> {
  const { workspaceId, machineId, getGrant, signal, timeoutMs, params } =
    options;
  const grant = scopedGrant(getGrant, signal);
  const failEncrypted = (): never => {
    const error = new Error('e2ee_rpc_unsupported') as Error & {
      code?: string;
      retryable?: boolean;
    };
    error.code = 'e2ee_rpc_unsupported';
    error.retryable = false;
    throw error;
  };
  if (e2eeRpcHandler?.isWorkspaceEncrypted(workspaceId)) {
    failEncrypted();
  }
  const initialGrant = await grant();
  if (initialGrant?.encrypted) {
    failEncrypted();
  }
  const { replyTo, response } = await prepareDedicatedReply(
    workspaceId,
    machineId,
    grant,
    signal,
    timeoutMs,
  );
  const id = crypto.randomUUID();
  let closed = false;
  try {
    await appendRequest({
      workspaceId,
      machineId,
      method: 'session/history-subscribe',
      params,
      replyTo,
      id,
      timeoutMs,
      grant,
      signal,
    });
    const tail = streamsWebSocketEnabled
      ? await replyReader(response, workspaceId, grant)
      : undefined;
    if (tail) {
      // Same contract as the long-poll subscription below: a failed read
      // throws, and the caller reopens from an owner-confirmed checkpoint.
      try {
        let offset = '-1';
        for (;;) {
          signal.throwIfAborted();
          const read = await tail.read({ offset, signal });
          if (!read.ok) throw new Error(read.result.code);
          offset = read.result.nextOffset;
          for (const reply of read.result.payload
            ? decodeReplies(read.result.payload.body)
            : []) {
            if (reply.id === id && (await options.onReply(reply))) {
              closed = true;
              return;
            }
          }
          if (read.result.closed) break;
        }
      } finally {
        tail.close();
      }
    } else
      for await (const event of response.live({
        offset: '-1',
        mode: 'long-poll',
        signal,
      })) {
        signal.throwIfAborted();
        // Reopen from an owner-confirmed checkpoint after a broken reply stream.
        if (event.type === 'error' || event.type === 'reconnecting')
          throw new Error(event.error.code);
        if (event.type !== 'data') continue;
        for (const reply of decodeReplies(event.payload.body)) {
          if (reply.id === id && (await options.onReply(reply))) {
            closed = true;
            return;
          }
        }
      }
    signal.throwIfAborted();
    throw new Error('history_subscription_closed');
  } finally {
    if (!closed) {
      // The open append may have reached the computer even if the upload failed.
      // Close is separately bounded and retains the original reply stream and proof.
      const closeSignal = AbortSignal.timeout(10_000);
      void options
        .closeParams()
        .then((closeParams) =>
          appendRequest({
            workspaceId,
            machineId,
            method: 'session/history-unsubscribe',
            params: closeParams,
            replyTo,
            id: crypto.randomUUID(),
            timeoutMs: 10_000,
            grant: scopedGrant(getGrant, closeSignal),
            signal: closeSignal,
          }),
        )
        .catch(() => {});
    }
  }
}

// Code Collab and file/preview payloads travel inside an AES-GCM envelope whose
// key is derived from the owning session id, matching the machine's
// `deriveCodeCollabV2ContentKeyBytes`.
const KEY_LABEL = 'lody-code-collab-v2-bootstrap-content-key-v1';
const KEY_ID_LABEL = 'lody-code-collab-v2-bootstrap-content-key-id-v1';
const SALT = 'lody-code-collab-v2-bootstrap-salt-v1';
const AAD_LABEL = 'lody-code-collab-v2-machine-rpc-payload-v1';
export const ENVELOPE_TYPE = 'code-collab-v2-content-envelope';

export type ContentEnvelope = {
  type: typeof ENVELOPE_TYPE;
  keyVersion: 1;
  algorithm: 'AES-256-GCM';
  ownerSessionId: string;
  keyId: string;
  iv: string;
  ciphertext: string;
};

const sha256 = async (value: string) =>
  new Uint8Array(
    await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value)),
  );
const hex = (bytes: Uint8Array) =>
  [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
const toBase64Url = (bytes: Uint8Array) => {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary)
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
};
const fromBase64Url = (value: string) => {
  const base64 = value.replace(/-/g, '+').replace(/_/g, '/');
  const binary = atob(
    base64.padEnd(base64.length + ((4 - (base64.length % 4)) % 4), '='),
  );
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
};

export const contentKeyId = async (ownerSessionId: string) =>
  `ccv2:${hex(await sha256(`${KEY_ID_LABEL}\0${SALT}\0${ownerSessionId}`)).slice(0, 24)}`;

async function contentKey(ownerSessionId: string) {
  return crypto.subtle.importKey(
    'raw',
    await sha256(`${KEY_LABEL}\0${SALT}\0${ownerSessionId}`),
    { name: 'AES-GCM' },
    false,
    ['encrypt', 'decrypt'],
  );
}
const aad = (ownerSessionId: string, keyId: string, keyVersion: number) =>
  new TextEncoder().encode(
    `${AAD_LABEL}\0${ownerSessionId}\0${keyId}\0${keyVersion}`,
  );

export async function sealPayload(
  ownerSessionId: string,
  payload: unknown,
): Promise<ContentEnvelope> {
  const keyId = await contentKeyId(ownerSessionId);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv, additionalData: aad(ownerSessionId, keyId, 1) },
      await contentKey(ownerSessionId),
      new TextEncoder().encode(JSON.stringify(payload)),
    ),
  );
  return {
    type: ENVELOPE_TYPE,
    keyVersion: 1,
    algorithm: 'AES-256-GCM',
    ownerSessionId,
    keyId,
    iv: toBase64Url(iv),
    ciphertext: toBase64Url(ciphertext),
  };
}

export const isEnvelope = (value: unknown): value is ContentEnvelope =>
  !!value &&
  typeof value === 'object' &&
  (value as ContentEnvelope).type === ENVELOPE_TYPE;

export async function openPayload(envelope: ContentEnvelope): Promise<unknown> {
  const { ownerSessionId, keyId, keyVersion } = envelope;
  if (keyId !== (await contentKeyId(ownerSessionId)))
    throw new Error('envelope_key_mismatch');
  const plaintext = await crypto.subtle.decrypt(
    {
      name: 'AES-GCM',
      iv: fromBase64Url(envelope.iv),
      additionalData: aad(ownerSessionId, keyId, keyVersion),
    },
    await contentKey(ownerSessionId),
    fromBase64Url(envelope.ciphertext),
  );
  return JSON.parse(new TextDecoder().decode(plaintext));
}

export async function sealedRpc(
  workspaceId: string,
  machineId: string,
  method: string,
  ownerSessionId: string,
  params: unknown,
  getGrant: Grant,
  signal: AbortSignal,
  plainV3?: PlainCodeCollab,
): Promise<unknown> {
  if (await isEncryptedWorkspace(workspaceId, getGrant)) {
    if (plainV3) throw new Error('workspace_changed');
    const reply = await machineRpc(
      workspaceId,
      machineId,
      method,
      params,
      getGrant,
      signal,
    );
    if (reply.error) {
      const error = new Error(
        reply.error.message ?? reply.error.code ?? 'rpc_failed',
      );
      Object.assign(error, { code: reply.error.code, data: reply.error.data });
      throw error;
    }
    return reply.result;
  }
  if (method.startsWith('code-collab/v3-')) {
    if (!plainV3) throw new Error('rpc_identity_unavailable');
    const auth = await plainV3.authorize(method, ownerSessionId, params);
    const reply = await machineRpc(
      workspaceId,
      machineId,
      method,
      new PlainRead(ownerSessionId, params, auth),
      getGrant,
      signal,
    );
    const envelope = reply.result;
    if (
      reply.error ||
      new TextEncoder().encode(JSON.stringify(reply)).byteLength >
        V3_MAX_MESSAGE_BYTES ||
      !isEnvelope(envelope) ||
      envelope.algorithm !== 'AES-256-GCM' ||
      envelope.keyVersion !== 1 ||
      envelope.ownerSessionId !== ownerSessionId ||
      envelope.keyId !== (await contentKeyId(ownerSessionId))
    )
      throw new Error('invalid_rpc_response');
    const iv = fromBase64Url(envelope.iv),
      ciphertext = fromBase64Url(envelope.ciphertext);
    if (
      toBase64Url(iv) !== envelope.iv ||
      toBase64Url(ciphertext) !== envelope.ciphertext
    )
      throw new Error('invalid_rpc_response');
    return auth.open(iv, ciphertext);
  }
  const reply = await machineRpc(
    workspaceId,
    machineId,
    method,
    await sealPayload(ownerSessionId, params),
    getGrant,
    signal,
  );
  if (reply.error) {
    const data = isEnvelope(reply.error.data)
      ? await openPayload(reply.error.data)
      : reply.error.data;
    const error = new Error(
      reply.error.message ?? reply.error.code ?? 'rpc_failed',
    );
    Object.assign(error, { code: reply.error.code, data });
    throw error;
  }
  if (!isEnvelope(reply.result)) throw new Error('invalid_rpc_response');
  return openPayload(reply.result);
}
