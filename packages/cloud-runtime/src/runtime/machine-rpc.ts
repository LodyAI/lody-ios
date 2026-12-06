import { clientFor } from './session';
import type { StreamError } from '@loro-dev/streams-client';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
} from './live-read.ts';

type Grant = () => Promise<{ token: string; gatewayBaseUrl: string }>;

export type RpcReply = {
  result?: unknown;
  error?: { code?: string; message?: string; data?: unknown };
};

export class MachineRpcTransportError extends Error {
  constructor(readonly code: 'timeout' | 'network_error') {
    super(code);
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

type RpcWaiter = {
  method: string;
  onProgress?: (progress: Record<string, unknown>) => void;
  resolve: (reply: RpcReply) => void;
  reject: (error: Error) => void;
};

type SharedReplyChannel = {
  key: string;
  workspaceId: string;
  machineId: string;
  replyTo: string;
  response: Awaited<ReturnType<typeof clientFor>>;
  latestGrant: Grant;
  offset: string;
  waiters: Map<string, RpcWaiter>;
  readerAbort: AbortController | null;
  readerLoop: Promise<void> | null;
  lastUsedAt: number;
};

const sharedReplyChannels = new Map<string, Promise<SharedReplyChannel>>();
const resolvedReplyChannels = new Map<string, SharedReplyChannel>();

export function resetSharedRpcReplies() {
  for (const channel of resolvedReplyChannels.values()) {
    channel.readerAbort?.abort();
    channel.readerAbort = null;
  }
  resolvedReplyChannels.clear();
  sharedReplyChannels.clear();
}

function evictChannel(channel: SharedReplyChannel) {
  if (resolvedReplyChannels.get(channel.key) === channel) {
    resolvedReplyChannels.delete(channel.key);
    sharedReplyChannels.delete(channel.key);
  }
}

function pruneIdleChannels() {
  if (resolvedReplyChannels.size <= MAX_SHARED_REPLY_CHANNELS) return;
  let oldest: SharedReplyChannel | undefined;
  for (const channel of resolvedReplyChannels.values()) {
    if (channel.waiters.size > 0) continue;
    if (!oldest || channel.lastUsedAt < oldest.lastUsedAt) oldest = channel;
  }
  if (oldest) evictChannel(oldest);
}

function raceSignal<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    promise.catch(() => {});
    return Promise.reject(
      signal.reason instanceof Error
        ? signal.reason
        : new DOMException('This operation was aborted', 'AbortError'),
    );
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      reject(
        signal.reason instanceof Error
          ? signal.reason
          : new DOMException('This operation was aborted', 'AbortError'),
      );
    };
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

async function createSharedReplyChannel(
  key: string,
  workspaceId: string,
  machineId: string,
  grant: Grant,
  timeoutMs: number,
): Promise<SharedReplyChannel> {
  const replyTo = `${workspaceId}:rpc:res:${machineId}:${crypto.randomUUID()}`;
  let latestGrant: Grant = grant;
  const channelGrant: Grant = () => latestGrant();
  const response = await clientFor(replyTo, channelGrant);
  const created = await response.create({
    contentType: 'application/json',
    ttlSeconds: Math.max(
      SHARED_REPLY_TTL_SECONDS,
      Math.ceil(timeoutMs / 1000) + 60,
    ),
  });
  if (!created.ok) throw rpcStreamError(created.result);
  const channel: SharedReplyChannel = {
    key,
    workspaceId,
    machineId,
    replyTo,
    response,
    get latestGrant() {
      return latestGrant;
    },
    set latestGrant(next: Grant) {
      latestGrant = next;
    },
    offset: '-1',
    waiters: new Map(),
    readerAbort: null,
    readerLoop: null,
    lastUsedAt: Date.now(),
  };
  resolvedReplyChannels.set(key, channel);
  pruneIdleChannels();
  return channel;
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
  const existing = resolvedReplyChannels.get(key);
  if (existing) {
    existing.latestGrant = getGrant;
    existing.lastUsedAt = Date.now();
    return existing;
  }
  let inflight = sharedReplyChannels.get(key);
  if (!inflight) {
    const created = createSharedReplyChannel(
      key,
      workspaceId,
      machineId,
      getGrant,
      timeoutMs,
    ).catch((error) => {
      if (sharedReplyChannels.get(key) === created) {
        sharedReplyChannels.delete(key);
      }
      throw error;
    });
    sharedReplyChannels.set(key, created);
    inflight = created;
  }
  const channel = await raceSignal(inflight, signal);
  signal.throwIfAborted();
  channel.latestGrant = getGrant;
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
  const channelGrant: Grant = () => channel.latestGrant();
  let loop: Promise<void> | null = null;
  loop = (async () => {
    let tail: Awaited<ReturnType<typeof replyReader>> | undefined;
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
          if (read.result.code === 'not_found' || read.result.code === 'gone')
            evictChannel(channel);
          throw rpcStreamError(read.result);
        }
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
  const replyTo = `${workspaceId}:rpc:res:${machineId}:${crypto.randomUUID()}`;
  const response = await clientFor(replyTo, grant);
  signal.throwIfAborted();
  const created = await response.create({
    contentType: 'application/json',
    ttlSeconds: Math.max(300, Math.ceil(timeoutMs / 1000) + 60),
  });
  if (!created.ok) throw rpcStreamError(created.result);
  signal.throwIfAborted();
  return { replyTo, response };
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
  } = args;
  const client = await clientFor(`${workspaceId}:rpc:req:${machineId}`, grant);
  signal.throwIfAborted();
  const now = Date.now();
  const sent = await client.append({
    part: {
      contentType: 'application/json',
      body: JSON.stringify({
        jsonrpc: '2.0',
        id,
        rpcVersion: '1',
        workspaceId,
        machineId,
        replyTo,
        sentAt: now,
        expiresAt: now + timeoutMs,
        method,
        params,
      }),
    },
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
): Promise<RpcReply> {
  const grant = scopedGrant(getGrant, signal);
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
      onProgress,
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
    });
  } catch (error) {
    channel.waiters.delete(id);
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
): Promise<unknown> {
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
