import type { LoroDoc } from 'loro-crdt/base64';
import { z } from 'zod/v4';
import { sha256 } from '@noble/hashes/sha2.js';
import { bytesToHex } from '@noble/hashes/utils.js';
import { canonicalJson } from './queue-transfer.ts';
import type { QueueSource } from './queue-transfer.ts';
import type { RetryPendingInputResult } from '../contract/sessions.ts';

import {
  SessionQueueReceiptSchema as receiptSchema,
  queueFingerprintPayload,
  deliveryResult,
  hostQueue,
  hasHostOffer,
} from '../protocol/lody-shared/session-input-delivery.ts';
export {
  hostQueue,
  hostRevision,
  inputEvidence,
  enqueueRevision,
  hasHostOffer,
} from '../protocol/lody-shared/session-input-delivery.ts';

const id = z.string().regex(/^[A-Za-z0-9._:-]{1,256}$/);
const scope = z.string().trim().min(1);
const bodySchema = z
  .object({
    task: z.string(),
    userName: z.string().optional(),
    acpSessionConfig: z.record(z.string(), z.unknown()),
  })
  .strict();

export type QueueHost = {
  machineId: string;
  userId: string;
  current: () => boolean;
  ownsInput?: () => boolean;
};
export type DirectCommand = {
  action: 'dispatch';
  inputId: string;
  historyBackend: 'loro' | 'roost';
  body: z.input<typeof bodySchema>;
  expectedTurnId?: string;
};
export type HostCommand =
  | DirectCommand
  | { action: 'resolveEnqueue'; inputId: string }
  | {
      action: 'enqueue';
      inputId: string;
      body: z.input<typeof bodySchema>;
    }
  | {
      action: 'save';
      revisionId: string;
      leaseId: string;
      body: z.input<typeof bodySchema>;
    }
  | { action: 'lock' | 'unlock'; revisionId: string; leaseId: string }
  | { action: 'remove'; revisionId: string; leaseId?: string }
  | { action: 'reorder'; expected: string[]; ordered: string[] }
  | { action: 'send'; revisionId: string }
  | {
      action: 'steer' | 'interrupt';
      revisionId: string;
      expectedTurnId: string;
    };

export function allQueueItems(doc: LoroDoc) {
  return [...doc.getMovableList('mq').toJSON(), ...hostQueue(doc)] as Record<
    string,
    any
  >[];
}

export { readQueueReply } from '../protocol/lody-shared/session-input-delivery.ts';

const directSchema = z
  .object({
    workspaceId: scope,
    sessionId: scope,
    machineId: scope,
    userId: scope,
    operationId: id,
    command: z
      .object({
        action: z.literal('dispatch'),
        inputId: id,
        historyBackend: z.enum(['loro', 'roost']),
        expectedTurnId: id.optional(),
        body: bodySchema,
      })
      .strict(),
  })
  .strict();

type DirectRequest = z.output<typeof directSchema>;

// This string lives in the native encrypted Outbox. It is never reconstructed
// from the current composer, synchronized content or a later assistant.
export function prepareDispatch(
  scope: {
    workspaceId: string;
    sessionId: string;
    machineId: string;
    userId: string;
  },
  command: DirectCommand,
) {
  const request = directSchema.parse({
    ...scope,
    operationId: 'dispatch:' + command.inputId,
    command,
  });
  return {
    ownedRequest: canonicalJson(request),
    ownedRevision: 'qr1:' + dispatchFingerprint(request),
  };
}

export function readDispatch(
  raw: string,
  revision: string | undefined,
  inputId: string,
  target: string | undefined,
  scope: {
    workspaceId: string;
    sessionId: string;
    machineId: string;
    userId: string;
    historyBackend: 'loro' | 'roost';
  },
): DirectRequest {
  const value = directSchema.parse(JSON.parse(raw));
  if (
    revision !== 'qr1:' + dispatchFingerprint(value) ||
    scope.workspaceId !== value.workspaceId ||
    scope.sessionId !== value.sessionId ||
    scope.machineId !== value.machineId ||
    scope.userId !== value.userId ||
    scope.historyBackend !== value.command.historyBackend ||
    value.command.inputId !== inputId ||
    value.operationId !== 'dispatch:' + inputId ||
    value.command.expectedTurnId !== target
  )
    throw new Error('input_owner_changed');
  return value;
}

export function queueFingerprint(
  workspaceId: string,
  backend: 'loro' | 'roost',
  operation: { command: HostCommand },
) {
  return bytesToHex(
    sha256(
      new TextEncoder().encode(
        queueFingerprintPayload(workspaceId, backend, operation),
      ),
    ),
  );
}

export function dispatchFingerprint(request: DirectRequest) {
  const { workspaceId, ...wire } = request;
  return queueFingerprint(workspaceId, wire.command.historyBackend, wire);
}

export function checkDispatch(request: DirectRequest, raw: unknown) {
  const r = receiptSchema.parse(raw);
  if (
    r.action !== 'dispatch' ||
    r.operationId !== request.operationId ||
    r.fingerprint !== dispatchFingerprint(request) ||
    (r.state !== 'rejected' &&
      r.expectedTurnId !== request.command.expectedTurnId)
  )
    throw new Error('input_receipt_mismatch');
  return r;
}

export function inspectDispatch(
  request: DirectRequest,
  doc: LoroDoc,
): RetryPendingInputResult | undefined {
  const input = request.command.inputId;
  const raw = doc.getMap('inputQueueReceipts').get(request.operationId);
  if (raw === undefined) {
    // Only absence of both records allows an identical storage request.
    if (hasHostOffer(doc, input)) return { state: 'pending' };
    return;
  }
  const r = checkDispatch(request, raw);
  if (r.state === 'rejected') return { state: 'pending' };
  if (
    doc.getMap('inputQueueHeads').get(input) !== request.operationId ||
    doc.getMap('inputQueueClaims').get(r.revisionId!) !== request.operationId
  )
    return { state: 'pending' };
  return deliveryResult(r);
}

export function inspectHostHandoff(
  doc: LoroDoc,
  source: QueueSource,
  destination: string,
  target: string | undefined,
  entry: Record<string, unknown> | undefined,
  scope: {
    userId: string;
    machineId: string;
    sessionId: string;
    workspaceId: string;
  },
): RetryPendingInputResult {
  const pending = { state: 'pending' } as const;
  const revisionId = source.queueSourceCid;
  if (source.queueSourceRevision !== revisionId.slice(4)) return pending;
  const op = doc.getMap('inputQueueClaims').get(revisionId);
  if (typeof op !== 'string') {
    // A lost response is not a rejection. Only restore a queued snapshot
    // when the owner declined this tap and still holds the matching draft.
    if (entry || !source.queueOperationId) return pending;
    const stored = doc.getMap('inputQueueReceipts');
    const refused = receiptSchema.safeParse(
      stored.get(source.queueOperationId),
    );
    if (!refused.success) return pending;
    const r = refused.data;
    if (
      r.operationId !== source.queueOperationId ||
      r.revisionId !== revisionId ||
      r.state !== 'rejected' ||
      r.action !== (target ? 'steer' : 'send') ||
      r.expectedTurnId !== target ||
      (r.inputId !== undefined && r.inputId !== source.queueSourceId) ||
      !['locked', 'busy', 'revision_changed'].includes(r.outcome ?? '')
    )
      return pending;
    const head = doc.getMap('inputQueueHeads').get(source.queueSourceId);
    if (typeof head !== 'string') return pending;
    const proof = receiptSchema.safeParse(stored.get(head));
    if (!proof.success) return pending;
    const current = proof.data;
    if (
      current.state !== 'accepted' ||
      current.operationId !== head ||
      current.inputId !== source.queueSourceId ||
      !['enqueue', 'save', 'pause'].includes(current.action) ||
      current.revisionId !== revisionId
    )
      return pending;
    const row = hostQueue(doc).find((item) => item.$cid === current.revisionId);
    return row &&
      !row.claim &&
      row.userTurnId === source.queueSourceId &&
      row.userId === scope.userId &&
      row.machineId === scope.machineId &&
      row.sessionId === scope.sessionId &&
      row.workspaceId === scope.workspaceId
      ? { state: 'queued' }
      : pending;
  }
  const parsed = receiptSchema.safeParse(
    doc.getMap('inputQueueReceipts').get(op),
  );
  if (!parsed.success) return pending;
  const r = parsed.data;
  if (
    r.state !== 'queue_consumed' ||
    r.operationId !== op ||
    r.inputId !== source.queueSourceId ||
    r.revisionId !== revisionId ||
    r.destinationId !== destination ||
    !entry ||
    entry.role !== 'user' ||
    entry.userId !== scope.userId ||
    entry.id !== destination ||
    hostQueue(doc).some((row) => row.$cid === revisionId)
  )
    return pending;
  if (entry.queueRevisionId !== revisionId) return pending;
  if (r.action === 'steer') {
    if (!target || r.expectedTurnId !== target) return pending;
    if (r.delivery) return deliveryResult(r);
    if (r.outcome === 'preserved') return { state: 'steer_rejected' };
    if (r.outcome === 'applied') return { state: 'steer_applied' };
    if (r.outcome === 'delivery-unknown' || r.outcome === 'submitting')
      return { state: 'steer_unknown' };
    if (
      ['not-applied', 'unsupported', 'no-active-turn'].includes(r.outcome ?? '')
    )
      return { state: 'steer_waiting' };
    return pending;
  }
  if (
    r.action !== 'send' &&
    r.action !== 'automatic' &&
    r.action !== 'interrupt'
  )
    return pending;
  if (r.delivery) return deliveryResult(r);
  // An automatic or manual claim can beat the phone's Steer. The destination
  // is authoritative, but it proves no application to the requested turn.
  return {
    state: ['handled', 'canceled', 'failed'].includes(String(entry.status))
      ? 'settled'
      : 'accepted',
  };
}
