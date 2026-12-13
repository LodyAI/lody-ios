import type { RpcReply } from './machine-rpc';

export type NonceCacheEntry = {
  nonce: string | undefined;
  fromCache: boolean;
};

export type MintedTokenResult =
  | { ok: true; token: string }
  | { ok: false; error: 'backend_rejected' | 'unauthorized'; status?: number };

export type RuntimeNonceCache = {
  get(
    workspaceId: string,
    machineId: string,
    rpc: (
      method: string,
      params: object,
      timeoutMs: number,
    ) => Promise<RpcReply>,
    force: boolean,
  ): Promise<NonceCacheEntry>;
  clear(): void;
};

const activeCaches = new Set<RuntimeNonceCache>();

/**
 * Creates a per-`(workspaceId, machineId)` single-flight runtime-nonce cache backed by a
 * machine handshake RPC (e.g. `machine/preview-control` or `machine/automation-control`).
 * Every registered cache is cleared together by `clearMachineControlNonceCaches()` on
 * workspace/user/mode switch.
 */
export function createRuntimeNonceCache(
  handshakeMethod: string,
  extractNonce: (reply: RpcReply) => string | undefined,
  timeoutMs = 15_000,
): RuntimeNonceCache {
  const nonces = new Map<string, string>();
  const inFlight = new Map<string, Promise<string | undefined>>();

  const cache: RuntimeNonceCache = {
    get(workspaceId, machineId, rpc, force) {
      const key = `${workspaceId}:${machineId}`;
      if (!force) {
        const cached = nonces.get(key);
        if (cached) return Promise.resolve({ nonce: cached, fromCache: true });
        const pending = inFlight.get(key);
        if (pending)
          return pending.then((nonce) => ({ nonce, fromCache: false }));
      } else {
        nonces.delete(key);
      }
      const task = rpc(handshakeMethod, {}, timeoutMs)
        .then((reply) => {
          const nonce = extractNonce(reply);
          if (!nonce) return undefined;
          nonces.set(key, nonce);
          return nonce;
        })
        .catch(() => undefined)
        .finally(() => {
          if (inFlight.get(key) === task) inFlight.delete(key);
        });
      inFlight.set(key, task);
      return task.then((nonce) => ({ nonce, fromCache: false }));
    },
    clear() {
      nonces.clear();
      inFlight.clear();
    },
  };

  activeCaches.add(cache);
  return cache;
}

/** Clears every machine-control runtime nonce cache on account, workspace, or mode switch. */
export function clearMachineControlNonceCaches(): void {
  for (const cache of activeCaches) cache.clear();
}

/** Maps a native broker token reply (`string` or `{ status }` refusal) to a typed result. */
export function parseMintedRequestToken(raw: unknown): MintedTokenResult {
  if (typeof raw === 'string' && raw.length > 0) {
    return { ok: true, token: raw };
  }
  const status = (raw as { status?: number } | undefined)?.status;
  if (typeof status !== 'number') {
    return { ok: false, error: 'unauthorized' };
  }
  return {
    ok: false,
    error: status === 400 ? 'backend_rejected' : 'unauthorized',
    status,
  };
}

/** Builds the canonical AAD context string bound to one machine-control request/response pair. */
export function rpcResponseContext(
  method: string,
  workspaceId: string,
  machineId: string,
  sessionId: string,
  requestId: string,
): string {
  return JSON.stringify([method, workspaceId, machineId, sessionId, requestId]);
}
