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

type StagingScope = {
  peer: string;
  lastTimestamp: number;
  queue: Promise<void>;
};

const scopesByFlock = new WeakMap<Flock, StagingScope>();
const scopesByKey = new Map<string, StagingScope>();
const flockGenerations = new WeakMap<Flock, number>();
const stageBeforeGenerations = new WeakMap<Flock, number>();

function createStagingScope(): StagingScope {
  return {
    peer: `lody-ios-stage-${crypto.randomUUID()}`,
    lastTimestamp: 0,
    queue: Promise.resolve(),
  };
}

/**
 * Resolves the single staging scope owning `(peer, lastTimestamp, queue)`.
 * Every caller that shares a staging peer ID therefore shares the exact same
 * monotonic HLC clock and serialized write queue, preventing duplicate
 * `(physicalTime, logicalCounter, peerId)` entries across Flock instances.
 */
function stagingScopeFor(flock: Flock, key?: string): StagingScope {
  if (key) {
    let scope = scopesByKey.get(key);
    if (!scope) {
      scope = scopesByFlock.get(flock) ?? createStagingScope();
      scopesByKey.set(key, scope);
    }
    if (!scopesByFlock.has(flock)) {
      scopesByFlock.set(flock, scope);
    }
    return scope;
  }
  let scope = scopesByFlock.get(flock);
  if (!scope) {
    scope = createStagingScope();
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

/**
 * Returns one stable staging peer ID per live Flock instance, guaranteed
 * distinct from the live Flock's own peerId so StreamsCrdt never treats the
 * imported ACK as a local write, while preventing unbounded peer accumulation
 * in inclusiveVersion / serverLowerBoundVersion.
 */
export function stagingPeerFor(flock: Flock, key?: string): string {
  return stagingScopeFor(flock, key).peer;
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
  scope.lastTimestamp = now;
  return now;
}

/** Strictly monotonic physical time strictly ahead of every entry in `flock` and prior writes on its staging peer. */
export function nextStagingTimestamp(flock: Flock, key?: string): number {
  return nextTimestampForScope(stagingScopeFor(flock, key), flock);
}

/** Serializes staged mutations sharing the same staging peer scope so HLC clocks stay strictly monotonic. */
function serializeScopeWrite<T>(
  scope: StagingScope,
  work: () => Promise<T>,
): Promise<T> {
  const prev = scope.queue;
  const next = prev.catch(() => {}).then(work);
  const tail = next.then(
    () => {},
    () => {},
  );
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
  const scope = stagingScopeFor(flock, options?.peerKey);
  return serializeScopeWrite(scope, async () => {
    const now = nextTimestampForScope(scope, flock);
    const staged = new Flock(scope.peer);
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
          staged.set(key, true, now - 1);
        }
        localWrites.set(id, undefined);
        touchedKeys.set(id, key);
        staged.delete(key, now);
      },
    };
    mutate(facade);
    staged.commit();
    const update = buildFlockDelta(staged, [...touchedKeys.values()]);
    if (options?.beforeAppend) await options.beforeAppend();
    const result = await client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(new TextEncoder().encode(JSON.stringify(update))),
      },
    });
    if (!result.ok) throw streamErrorFromResult(result.result);
    const before = recordStagedBeforeGeneration(flock);
    flock.importJson(update);
    finishStagedFlockImport(flock, before);
    return update;
  });
}
