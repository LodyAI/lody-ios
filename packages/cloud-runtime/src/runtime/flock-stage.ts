import {
  Flock,
  type EntryClock,
  type ExportBundle,
  type ExportRecord,
  type KeyPart,
  type Value,
} from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import { encodeFrame } from '../frames.ts';
import { resolveStreamsBucketId } from './streams-bucket.ts';

type StagingScope = {
  peer?: string;
  lastTimestamp: number;
  queue?: Promise<void>;
};

const scopesByFlock = new WeakMap<Flock, StagingScope>();
const scopesByKey = new Map<string, StagingScope>();
export type CurrentMetaIdentity = () => {
  userId: string;
  workspace: string;
  workspaceMode?: string;
  genesisHash?: string;
  workspaceReadOnly?: boolean;
};
const metaClients = new WeakMap<
  StreamsClient,
  { key: string; check: () => void }
>();
const flockGenerations = new WeakMap<Flock, number>();
const stageBeforeGenerations = new WeakMap<Flock, number>();
const MAX_IDLE_SCOPES = 64;

type StreamTarget = {
  gatewayBaseUrl: string;
  bucketId?: string;
  encrypted?: boolean;
};

function metaKey(accountId: string, target: StreamTarget, stream: string) {
  return JSON.stringify([
    accountId,
    target.gatewayBaseUrl.replace(/\/+$/, ''),
    resolveStreamsBucketId(target),
    stream,
  ]);
}

/** Capture identity when the client is created, never from mutable state at write time. */
export function bindMetaClient(
  client: StreamsClient,
  accountId: string,
  target: StreamTarget,
  stream: string,
  currentIdentity: CurrentMetaIdentity,
) {
  if (!accountId || !stream.endsWith(':meta')) return;
  const { workspaceMode, genesisHash, workspaceReadOnly } = currentIdentity();
  metaClients.set(client, {
    key: metaKey(accountId, target, stream),
    check() {
      const current = currentIdentity();
      if (
        current.userId !== accountId ||
        `${current.workspace}:meta` !== stream ||
        current.workspaceMode !== workspaceMode ||
        current.genesisHash !== genesisHash ||
        current.workspaceReadOnly !== workspaceReadOnly
      )
        throw new Error('workspace_changed');
    },
  });
}

/** A missing stream can be recreated empty. In-flight ACKs cannot restore this peer. */
export function retireMetaPeer(client: StreamsClient) {
  const key = metaClients.get(client)?.key;
  const scope = key && scopesByKey.get(key);
  if (scope) scope.peer = undefined;
}

function stagingScopeFor(
  flock: Flock,
  client: StreamsClient,
  key?: string,
): StagingScope {
  // A Meta client always selects its bound queue, including callers passing a raw peerKey.
  // A bare :meta name has no account or endpoint. Never pool by that alone.
  const stream =
    metaClients.get(client)?.key ??
    (key && !key.endsWith(':meta') && JSON.stringify([key]));
  if (stream) {
    const scope = scopesByKey.get(stream) ?? { lastTimestamp: 0 };
    scopesByKey.delete(stream);
    scopesByKey.set(stream, scope);
    return scope;
  }
  let scope = scopesByFlock.get(flock);
  if (!scope) {
    scope = { lastTimestamp: 0 };
    scopesByFlock.set(flock, scope);
  }
  return scope;
}

/** O(1) monotonic mutation generation for `flock`, avoiding O(peer) `flock.version()` calls. */
export function flockMutationGeneration(flock: Flock): number {
  return flockGenerations.get(flock) ?? 0;
}

/** Advances `flock`'s O(1) mutation generation counter. */
export function bumpFlockGeneration(flock: Flock): number {
  const next = (flockGenerations.get(flock) ?? 0) + 1;
  flockGenerations.set(flock, next);
  return next;
}

/** Generation of `flock` captured synchronously right before its last staged import. */
export function lastStagedBeforeGeneration(flock: Flock): number | undefined {
  return stageBeforeGenerations.get(flock);
}

/** Records `flock`'s pre-import generation right before importing a staged update. */
export function recordStagedBeforeGeneration(flock: Flock): number {
  const before = flockMutationGeneration(flock);
  stageBeforeGenerations.set(flock, before);
  return before;
}

/** Ensures `flock`'s generation advances past `before` even when no subscriber is attached. */
export function finishStagedFlockImport(flock: Flock, before: number): number {
  const current = flockMutationGeneration(flock);
  if (current === before) return bumpFlockGeneration(flock);
  return current;
}

function compareClocks(a: EntryClock, b: EntryClock): number {
  if (a.physicalTime !== b.physicalTime) return a.physicalTime - b.physicalTime;
  if (a.logicalCounter !== b.logicalCounter)
    return a.logicalCounter - b.logicalCounter;
  if (a.peerId < b.peerId) return -1;
  if (a.peerId > b.peerId) return 1;
  return 0;
}

/**
 * Builds an `ExportBundle` delta for an explicit set of mutated keys in
 * O(changed keys) using `flock.getEntry(key)`, without `flock.version()` or
 * `flock.exportJson()`.
 *
 * Entries are ordered by HLC clock ascending so multi-chunk splits never create
 * non-causal version-vector holes, and `entry.data !== undefined` distinguishes
 * live values (including `null` and `false`) from delete tombstones.
 */
export function buildFlockDelta(
  flock: Pick<Flock, 'getEntry'>,
  keys: readonly KeyPart[][],
): ExportBundle {
  const collected: {
    keyId: string;
    clock: EntryClock;
    record: ExportRecord;
  }[] = [];
  const seen = new Set<string>();
  for (const key of keys) {
    const keyId = JSON.stringify(key);
    if (seen.has(keyId)) continue;
    seen.add(keyId);
    const entry = flock.getEntry(key);
    if (!entry) continue;
    const { clock } = entry;
    const record: ExportRecord = {
      c: `${clock.physicalTime},${clock.logicalCounter},${clock.peerId}`,
      ...(entry.data !== undefined ? { d: entry.data } : {}),
      ...(entry.metadata && Object.keys(entry.metadata).length > 0
        ? { m: entry.metadata }
        : {}),
    };
    collected.push({ keyId, clock, record });
  }
  collected.sort((a, b) => compareClocks(a.clock, b.clock));
  const entries: Record<string, ExportRecord> = {};
  for (const item of collected) {
    entries[item.keyId] = item.record;
  }
  return { version: 0, entries };
}

function nextTimestampForScope(scope: StagingScope, flock: Flock): number {
  const maxLive =
    typeof flock.getMaxPhysicalTime === 'function'
      ? flock.getMaxPhysicalTime()
      : 0;
  const now = Math.max(Date.now(), maxLive + 1, scope.lastTimestamp + 1);
  if (!Number.isSafeInteger(now)) throw new Error('flock_clock_overflow');
  scope.lastTimestamp = now;
  return now;
}

// The queue is the sole lease holder. It never transfers its peer to a replica.
// Pending queues stay reachable until their final append completes, even under eviction.
function serializeScopeWrite<T>(
  scope: StagingScope,
  work: () => Promise<T>,
): Promise<T> {
  const next = (scope.queue ?? Promise.resolve()).then(work);
  const done = () => {
    if (scope.queue !== tail) return;
    scope.queue = undefined;
    if (scopesByKey.size <= MAX_IDLE_SCOPES) return;
    for (const [key, entry] of scopesByKey) {
      if (!entry.queue) scopesByKey.delete(key);
      if (scopesByKey.size <= MAX_IDLE_SCOPES) break;
    }
  };
  const tail = next.then(done, done);
  scope.queue = tail;
  return next;
}

export function streamErrorFromResult(
  result: { code: string; retryAfterMs?: number },
  fallbackMessage?: string,
): Error {
  const error = new Error(fallbackMessage ?? result.code) as Error & {
    retryAfterMs?: number;
  };
  if (typeof result.retryAfterMs === 'number' && result.retryAfterMs > 0) {
    error.retryAfterMs = result.retryAfterMs;
  }
  return error;
}

export type StagedFlock = Pick<Flock, 'get' | 'set' | 'delete'>;

export type StageFlockAppendOptions = {
  /** Stable stream key for sharing a staging peer across fresh replicas of the same stream. */
  peerKey?: string;
  signal?: AbortSignal;
  /** Synchronous submission marker after all checks and frame encoding. */
  onSubmit?: () => void;
  /** Runs after local staging succeeds and immediately before `client.append(...)`. */
  beforeAppend?: () => void | Promise<void>;
};

/**
 * Stages a Flock mutation on a lightweight empty Flock using a stable staging
 * peer and an HLC timestamp strictly ahead of `flock`, builds the causal delta
 * in O(changed keys) via `getEntry`, appends via StreamsClient, and imports the
 * update into the live Flock (`importJson`) ONLY after server ACK. Avoids
 * `flock.version()`, `flock.exportJson()`, and cloning multi-MB Flocks via
 * `exportFile`/`importFile` on every write.
 */
export function stageFlockAppend(
  flock: Flock,
  client: StreamsClient,
  mutate: (staged: StagedFlock) => void,
  options?: StageFlockAppendOptions,
): Promise<ExportBundle> {
  const scope = stagingScopeFor(flock, client, options?.peerKey);
  const binding = metaClients.get(client);
  const check = () => {
    options?.signal?.throwIfAborted();
    binding?.check();
  };
  return serializeScopeWrite(scope, async () => {
    check();
    const now = nextTimestampForScope(scope, flock);
    scope.peer ??= `lody-ios-stage-${crypto.randomUUID()}`;
    const peer = scope.peer;
    const staged = new Flock(peer);
    const localWrites = new Map<string, Value | undefined>();
    const touchedKeys = new Map<string, KeyPart[]>();
    const facade: StagedFlock = {
      get(key: KeyPart[]) {
        const id = JSON.stringify(key);
        if (localWrites.has(id)) return localWrites.get(id);
        return flock.get(key);
      },
      set(key: KeyPart[], value: Value | undefined) {
        const id = JSON.stringify(key);
        localWrites.set(id, value);
        touchedKeys.set(id, key);
        staged.set(key, value, now);
      },
      delete(key: KeyPart[]) {
        const id = JSON.stringify(key);
        const present = localWrites.has(id)
          ? localWrites.get(id) !== undefined
          : flock.get(key) !== undefined;
        if (!present) return;
        if (staged.get(key) === undefined) {
          // Use a logical tick for the tombstone. Even the temporary value
          // must not repeat the previous batch's physical clock.
          staged.set(key, true, now);
        }
        localWrites.set(id, undefined);
        touchedKeys.set(id, key);
        staged.delete(key, now);
      },
    };
    mutate(facade);
    staged.commit();
    const high = staged.getMaxPhysicalTime();
    if (!Number.isSafeInteger(high)) throw new Error('flock_clock_overflow');
    scope.lastTimestamp = Math.max(scope.lastTimestamp, high);
    const update = buildFlockDelta(staged, [...touchedKeys.values()]);
    const ready = options?.beforeAppend?.();
    if (ready) await ready;
    if (scope.peer !== peer) throw new Error('flock_peer_retired');
    const body = encodeFrame(new TextEncoder().encode(JSON.stringify(update)));
    check();
    options?.onSubmit?.();
    try {
      const result = await client.append({
        part: { contentType: 'application/octet-stream', body },
      });
      if (!result.ok) throw streamErrorFromResult(result.result);
      const before = recordStagedBeforeGeneration(flock);
      flock.importJson(update);
      finishStagedFlockImport(flock, before);
    } catch (error) {
      // A late append can land after its successor. Never hide it behind that
      // successor's higher version on the same peer. Retain the time floor.
      scope.peer = undefined;
      throw error;
    }
    return update;
  });
}
