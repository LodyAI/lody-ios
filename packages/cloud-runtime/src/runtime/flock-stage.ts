import { Flock } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import { encodeFrame } from '../frames.ts';

const stagingPeers = new WeakMap<Flock, string>();
const writeQueues = new WeakMap<Flock, Promise<void>>();
const stageBeforeVersions = new WeakMap<Flock, string>();

/** Serialized version of `flock` captured synchronously right before its last staged import. */
export function lastStagedBeforeVersion(flock: Flock): string | undefined {
  return stageBeforeVersions.get(flock);
}

/**
 * Returns one stable staging peer ID per live Flock instance, guaranteed
 * distinct from the live Flock's own peerId so StreamsCrdt never treats the
 * imported ACK as a local write, while preventing unbounded peer accumulation
 * in inclusiveVersion / serverLowerBoundVersion.
 */
function stagingPeerFor(flock: Flock): string {
  let peer = stagingPeers.get(flock);
  if (!peer) {
    peer = `lody-ios-stage-${crypto.randomUUID()}`;
    stagingPeers.set(flock, peer);
  }
  return peer;
}

/** Serializes staged mutations targeting the same live Flock so HLC clocks stay monotonic per staging peer. */
function serializeFlockWrite<T>(
  flock: Flock,
  work: () => Promise<T>,
): Promise<T> {
  const prev = writeQueues.get(flock) ?? Promise.resolve();
  const next = prev.catch(() => {}).then(work);
  const tail = next.then(
    () => {},
    () => {},
  );
  writeQueues.set(flock, tail);
  void tail.finally(() => {
    if (writeQueues.get(flock) === tail) writeQueues.delete(flock);
  });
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

/**
 * Stages a Flock mutation on a temporary cloned Flock using a stable staging
 * peer, appends the resulting JSON update via StreamsClient, and imports the
 * update into the live Flock (`import_json`) ONLY after server ACK.
 *
 * Returns the exported JSON update so callers can inspect/project as needed.
 */
export function stageFlockAppend(
  flock: Flock,
  client: StreamsClient,
  mutate: (staged: Flock) => void,
) {
  return serializeFlockWrite(flock, async () => {
    const staged = new Flock(stagingPeerFor(flock));
    staged.importFile(flock.exportFile());
    const version = staged.version();
    mutate(staged);
    staged.commit();
    const update = staged.exportJson(version);
    const result = await client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(new TextEncoder().encode(JSON.stringify(update))),
      },
    });
    if (!result.ok) throw streamErrorFromResult(result.result);
    if (typeof flock.version === 'function') {
      stageBeforeVersions.set(flock, JSON.stringify(flock.version()));
    } else {
      stageBeforeVersions.delete(flock);
    }
    flock.importJson(update);
    return update;
  });
}
