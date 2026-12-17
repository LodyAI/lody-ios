import { EphemeralStore } from 'loro-crdt/base64';
import {
  EphemeralStoreAdaptor,
  EphemeralStreamCrdt,
} from '@loro-dev/streams-crdt/loro';
import { streamsWebSocket, streamsWebSocketEnabled } from './live-read.ts';
import { resolveStreamsBucketId } from './streams-bucket.ts';

/**
 * Shared read-only transport for `{workspace}:meta?ephemeral=<channel>` streams.
 *
 * Invariants:
 * 1. Read-only by construction: `EphemeralStore` and `EphemeralStreamCrdt` stay
 *    private; callers only receive `store.getAllStates()` snapshots.
 * 2. Plaintext-only channels (`allowEncrypted: false`) are rejected at compile time
 *    via `metaEphemeralURL` overloads and fail closed at runtime on both initial
 *    grant and `auth` token refresh.
 * 3. Teardown closes the transport (preferring `disposeLegacy()` so pooled
 *    WebSocket leases are released) before calling WASM `store.destroy()`, and is
 *    single-shot so reconnect/stop/grant-error paths never double-free.
 * 4. Callbacks are fenced by `(stopped, version === generation)`.
 */
export type MetaEphemeralChannel = 'presence' | 'prompt-suggestions';

export type EphemeralGrant = {
  token: string;
  gatewayBaseUrl: string;
  shardHostSuffix?: string;
  bucketId?: string;
  attachmentToken?: string;
  encrypted?: boolean;
};

export type PlaintextEphemeralGrant = EphemeralGrant & {
  encrypted?: false;
};

export const CHANNEL_POLICY = {
  presence: {
    ttlMs: 90_000,
    allowEncrypted: true,
    refreshIntervalMs: 15_000,
  },
  'prompt-suggestions': {
    ttlMs: 24 * 60 * 60 * 1000,
    allowEncrypted: false,
    refreshIntervalMs: undefined,
  },
} as const satisfies Record<
  MetaEphemeralChannel,
  {
    ttlMs: number;
    allowEncrypted: boolean;
    refreshIntervalMs: number | undefined;
  }
>;

const STALLED_JOIN_TIMEOUT_MS = 25_000;
const WATCHDOG_INTERVAL_MS = 5_000;
const BASE_RETRY_DELAY_MS = 3_000;
const MAX_RETRY_DELAY_MS = 30_000;

export function metaEphemeralURL(
  channel: 'prompt-suggestions',
  grant: PlaintextEphemeralGrant,
  workspace: string,
): string;
export function metaEphemeralURL(
  channel: 'presence',
  grant: EphemeralGrant,
  workspace: string,
): string;
export function metaEphemeralURL(
  channel: MetaEphemeralChannel,
  grant: EphemeralGrant,
  workspace: string,
): string;
export function metaEphemeralURL(
  channel: MetaEphemeralChannel,
  grant: EphemeralGrant,
  workspace: string,
): string {
  if (!CHANNEL_POLICY[channel].allowEncrypted && grant.encrypted) {
    throw new Error(`ephemeral_channel_plaintext_only:${channel}`);
  }
  const base = new URL(grant.gatewayBaseUrl);
  if (grant.shardHostSuffix && /^[a-z0-9.-]+$/i.test(grant.shardHostSuffix)) {
    base.protocol = 'https:';
    base.host = `presence.${grant.shardHostSuffix}`;
    base.port = '';
  }
  const bucket = resolveStreamsBucketId(grant);
  return `${base.toString().replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(`${workspace}:meta`)}?ephemeral=${channel}`;
}

export function watchMetaEphemeral(options: {
  channel: MetaEphemeralChannel;
  workspace: string;
  getGrant: () => Promise<EphemeralGrant>;
  onSnapshot: (states: Record<string, unknown>, now: number) => void;
  onDisconnect: () => void;
}): () => void {
  const { channel, workspace, getGrant, onSnapshot, onDisconnect } = options;
  const policy = CHANNEL_POLICY[channel];
  let stopped = false;
  let generation = 0;
  let closeCurrentRoom: (() => void) | undefined;
  let retry: ReturnType<typeof setTimeout> | undefined;
  let retryAttempt = 0;

  const closeRoom = () => {
    const fn = closeCurrentRoom;
    closeCurrentRoom = undefined;
    fn?.();
  };

  const start = async () => {
    const version = ++generation;
    closeRoom();
    onDisconnect();
    try {
      const grant = await getGrant();
      if (stopped || version !== generation) return;
      if (!policy.allowEncrypted && grant.encrypted) return;
      const store = new EphemeralStore(policy.ttlMs);
      const room = new EphemeralStreamCrdt({
        streamUrl: metaEphemeralURL(channel, grant, workspace),
        auth: async () => {
          const nextGrant = await getGrant();
          if (!policy.allowEncrypted && nextGrant.encrypted) {
            if (!stopped && version === generation) {
              ++generation;
              closeRoom();
              onDisconnect();
            }
            throw new Error(`ephemeral_channel_plaintext_only:${channel}`);
          }
          return nextGrant.token;
        },
        // A shard URL still joins over the grant gateway's pooled socket.
        ...(streamsWebSocketEnabled
          ? {
              webSocket: streamsWebSocket(
                getGrant,
                grant.gatewayBaseUrl,
                workspace,
              ),
            }
          : {}),
        adaptor: EphemeralStoreAdaptor(store),
      });
      let joined = false;
      let disconnectedAt = Date.now();
      let lastEmitAt = 0;
      let mirror: Record<string, unknown> = Object.create(null);
      let mirrorInitialized = false;
      const supportsIncrementalGet = typeof store.get === 'function';
      const syncFullMirror = () => {
        mirror = Object.assign(Object.create(null), store.getAllStates());
        mirrorInitialized = true;
      };
      const emitSnapshot = (forceFull = false) => {
        if (stopped || version !== generation || !joined) return;
        const now = Date.now();
        lastEmitAt = now;
        if (forceFull || !mirrorInitialized || !supportsIncrementalGet) {
          syncFullMirror();
        }
        onSnapshot(mirror, now);
      };
      const detach = store.subscribe(
        (event?: {
          added?: readonly string[];
          updated?: readonly string[];
          removed?: readonly string[];
        }) => {
          if (stopped || version !== generation) return;
          const hasDiff =
            supportsIncrementalGet &&
            mirrorInitialized &&
            event !== undefined &&
            (Array.isArray(event.added) ||
              Array.isArray(event.updated) ||
              Array.isArray(event.removed));
          if (hasDiff) {
            for (const key of event.added ?? []) {
              const value = store.get(key);
              if (value === undefined) delete mirror[key];
              else mirror[key] = value;
            }
            for (const key of event.updated ?? []) {
              const value = store.get(key);
              if (value === undefined) delete mirror[key];
              else mirror[key] = value;
            }
            for (const key of event.removed ?? []) {
              delete mirror[key];
            }
            emitSnapshot(false);
          } else {
            emitSnapshot(true);
          }
        },
      );
      const tick = setInterval(() => {
        if (stopped || version !== generation) return;
        if (!joined) {
          if (Date.now() - disconnectedAt >= STALLED_JOIN_TIMEOUT_MS) {
            reconnect();
          }
          return;
        }
        if (
          policy.refreshIntervalMs !== undefined &&
          Date.now() - lastEmitAt >= policy.refreshIntervalMs
        ) {
          emitSnapshot(false);
        }
      }, WATCHDOG_INTERVAL_MS);
      (tick as { unref?: () => void }).unref?.();
      closeCurrentRoom = () => {
        clearInterval(tick);
        detach();
        // Close transport before destroying its WASM store. Only disposeLegacy
        // releases the pooled WebSocket lease; `close` alone keeps it open.
        const release =
          streamsWebSocketEnabled && typeof room.disposeLegacy === 'function'
            ? room.disposeLegacy()
            : room.close();
        void release.catch(() => {}).finally(() => store.destroy());
      };
      const result = await room.join({
        onStatusChange: (status) => {
          if (stopped || version !== generation) return;
          if (joined && status !== 'joined') disconnectedAt = Date.now();
          joined = status === 'joined';
          if (joined) {
            retryAttempt = 0;
            emitSnapshot(true);
          } else {
            mirrorInitialized = false;
            onDisconnect();
            if (status === 'error' || status === 'disconnected') reconnect();
          }
        },
      });
      if (!result.ok && version === generation) reconnect();
    } catch {
      if (version === generation) reconnect();
    }
  };

  function reconnect() {
    if (stopped || retry) return;
    ++generation;
    closeRoom();
    onDisconnect();
    const delayMs = Math.min(
      MAX_RETRY_DELAY_MS,
      BASE_RETRY_DELAY_MS * 2 ** Math.min(retryAttempt++, 4),
    );
    retry = setTimeout(() => {
      retry = undefined;
      void start();
    }, delayMs);
    (retry as { unref?: () => void }).unref?.();
  }

  void start();

  return () => {
    stopped = true;
    ++generation;
    clearTimeout(retry);
    retry = undefined;
    closeRoom();
    onDisconnect();
  };
}
