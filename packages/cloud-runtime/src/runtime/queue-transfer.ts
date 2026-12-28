import { sha256 } from '@noble/hashes/sha2.js';
import { bytesToHex } from '@noble/hashes/utils.js';
import type { LoroDoc } from 'loro-crdt/base64';
import { isLoroMap } from './loro-history.ts';

export type QueueSource = {
  queueSourceId: string;
  queueSourceCid: string;
  queueSourceRevision?: string;
};

export type QueueRecovery = Partial<QueueSource> & {
  readOnly?: boolean;
  repairDispatch?: boolean;
  steerTarget?: string;
};

// The persisted send ID can differ from both the Loro container and the
// original turn. In particular a paused draft resumes as a separate turn.
export function queueDestination(
  sourceId: string,
  sourceCid: string,
  paused: boolean,
  guide: boolean,
) {
  const original =
    sourceId === sourceCid && !guide ? 'queued-' + sourceCid : sourceId;
  return paused ? 'queue-resend:' + original : original;
}

export function queueSourceFor(
  inputId: string,
  options?: QueueRecovery,
): QueueSource | undefined {
  const { queueSourceId, queueSourceCid, queueSourceRevision, steerTarget } =
    options ?? {};
  if (
    queueSourceId === undefined &&
    queueSourceCid === undefined &&
    queueSourceRevision === undefined
  )
    return;
  if (
    !queueSourceId ||
    !queueSourceCid ||
    ![false, true].some(
      (paused) =>
        queueDestination(
          queueSourceId,
          queueSourceCid,
          paused,
          Boolean(steerTarget),
        ) === inputId,
    )
  )
    throw new Error('invalid_queue_source');
  return { queueSourceId, queueSourceCid, queueSourceRevision };
}

// Take this before projection normalizes the run configuration. Never persist
// raw input blocks, signing material or upload references in a recovery token.
export function queueRevision(item: Record<string, any>) {
  const {
    task,
    userId,
    timestamp,
    userTurnId,
    paused,
    acpSessionConfig,
    e2eeIntent,
  } = item;
  return bytesToHex(
    sha256(
      new TextEncoder().encode(
        canonicalJson({
          task,
          userId,
          timestamp,
          userTurnId,
          paused: paused === true,
          acpSessionConfig,
          e2eeIntent,
        }),
      ),
    ),
  );
}

export function findQueueSource(
  doc: LoroDoc,
  source: QueueSource,
  inputId: string,
  guide: boolean,
) {
  const list = doc.getMovableList('mq');
  let found:
    { index: number; raw: Record<string, any>; revision: string } | undefined;
  for (let index = 0; index < list.length; index++) {
    const item = list.get(index);
    if (!isLoroMap(item)) continue;
    const id = item.get('userTurnId');
    const original = typeof id === 'string' && id.trim() ? id.trim() : item.id;
    if (item.id !== source.queueSourceCid && original !== source.queueSourceId)
      continue;
    if (
      found ||
      item.id !== source.queueSourceCid ||
      original !== source.queueSourceId ||
      queueDestination(
        original,
        item.id,
        item.get('paused') === true,
        guide,
      ) !== inputId
    )
      return 'changed';
    const raw = item.toJSON() as Record<string, any>;
    found = { index, raw, revision: queueRevision(raw) };
  }
  return found;
}

export function canonicalJson(value: unknown): string {
  const normalize = (v: unknown): unknown => {
    if (Array.isArray(v)) return v.map(normalize);
    if (v && typeof v === 'object') {
      const out: Record<string, unknown> = {};
      for (const key of Object.keys(v as Record<string, unknown>).sort()) {
        const child = (v as Record<string, unknown>)[key];
        if (child !== undefined) out[key] = normalize(child);
      }
      return out;
    }
    return v;
  };
  return JSON.stringify(normalize(value));
}
