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
  consumedReceipt,
  queueCommands,
  queueIdentifier as id,
  queueScopeId as scope,
  readQueueReply,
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
const commands = queueCommands(bodySchema);
const [dispatch] = commands;
export type DirectCommand = z.input<typeof dispatch>;
export type HostCommand = z.input<(typeof commands)[number]>;

export function allQueueItems(doc: LoroDoc) {
  return [...doc.getMovableList('mq').toJSON(), ...hostQueue(doc)] as Record<
    string,
    any
  >[];
}

export { readQueueReply };

const directSchema = z
  .object({
    workspaceId: scope,
    sessionId: scope,
    machineId: scope,
    userId: scope,
    operationId: id,
    command: dispatch,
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
  const { receipt: r } = readQueueReply(
    {
      type: 'session/queue-operation_response',
      sessionId: request.sessionId,
      receipt: raw,
    },
    request.sessionId,
    request.operationId,
    request.command,
    dispatchFingerprint(request),
  );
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
  if (doc.getMap('inputQueueClaims').get(revisionId) === undefined) {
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
  const receipt = consumedReceipt(doc, destination, revisionId);
  if (
    receipt?.inputId !== source.queueSourceId ||
    !entry ||
    entry.role !== 'user' ||
    entry.userId !== scope.userId ||
    entry.id !== destination ||
    entry.queueRevisionId !== revisionId ||
    hostQueue(doc).some((row) => row.$cid === revisionId)
  )
    return pending;
  // Another consumer may win the same version. Only Steer must name the original target.
  if (
    receipt.action === 'steer'
      ? !target || receipt.expectedTurnId !== target
      : !['automatic', 'send', 'interrupt'].includes(receipt.action)
  )
    return pending;
  return deliveryResult(receipt);
}
