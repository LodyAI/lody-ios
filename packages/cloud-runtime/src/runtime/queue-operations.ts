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
const [dispatch, enqueue] = commands;
export type HostCommand = z.input<(typeof commands)[number]>;

export function allQueueItems(doc: LoroDoc) {
  return [...doc.getMovableList('mq').toJSON(), ...hostQueue(doc)] as Record<
    string,
    any
  >[];
}

export { readQueueReply, deliveryResult };

const inputSchema = z
  .object({
    workspaceId: scope,
    sessionId: scope,
    machineId: scope,
    userId: scope,
    operationId: id,
    command: z.discriminatedUnion('action', [dispatch, enqueue]),
  })
  .strict();
type Input = z.output<typeof inputSchema>;
type InputScope = Omit<Input, 'command' | 'operationId'> & {
  historyBackend: 'loro' | 'roost';
};

// Freeze either route before issuing the first owner RPC. The fingerprint
// includes the backend even though an enqueue has no backend on the wire.
export function prepareInput(
  { historyBackend, workspaceId, ...scope }: InputScope,
  command: Input['command'],
) {
  const request = inputSchema.parse({
    ...scope,
    workspaceId,
    operationId: command.action + ':' + command.inputId,
    command,
  });
  return {
    ownedRequest: canonicalJson(request),
    ownedRevision: 'qr1:' + inputFingerprint(request, historyBackend),
  };
}

export function readInput(
  raw: string,
  revision: string | undefined,
  inputId: string,
  target: string | undefined,
  scope: InputScope,
) {
  const value = inputSchema.parse(JSON.parse(raw));
  const { command } = value;
  const fingerprint = inputFingerprint(value, scope.historyBackend);
  if (
    revision !== 'qr1:' + fingerprint ||
    scope.workspaceId !== value.workspaceId ||
    scope.sessionId !== value.sessionId ||
    scope.machineId !== value.machineId ||
    scope.userId !== value.userId ||
    command.inputId !== inputId ||
    value.operationId !== command.action + ':' + inputId ||
    (command.action === 'dispatch'
      ? command.historyBackend !== scope.historyBackend ||
        command.expectedTurnId !== target
      : target !== undefined)
  )
    throw new Error('input_owner_changed');
  return { ...value, fingerprint, historyBackend: scope.historyBackend };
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

function inputFingerprint(
  { workspaceId, ...wire }: Input,
  backend: InputScope['historyBackend'],
) {
  return queueFingerprint(workspaceId, backend, wire);
}

type QueueScope = Omit<InputScope, 'historyBackend'>;

function unclaimed(
  doc: LoroDoc,
  inputId: string,
  revisionId: string,
  scope: QueueScope,
) {
  return hostQueue(doc).some(
    (row) =>
      row.userTurnId === inputId &&
      row.$cid === revisionId &&
      !row.claim &&
      row.machineId === scope.machineId &&
      row.userId === scope.userId &&
      row.sessionId === scope.sessionId &&
      row.workspaceId === scope.workspaceId,
  );
}

// A queue receipt can outlive its row. Only the original live revision or
// its own completed consumption proves where this input landed.
export function inspectEnqueue(
  doc: LoroDoc,
  inputId: string,
  revisionId: string,
  scope: QueueScope,
): RetryPendingInputResult {
  if (
    doc.getMap('inputQueueHeads').get(inputId) === 'enqueue:' + inputId &&
    unclaimed(doc, inputId, revisionId, scope)
  )
    return { state: 'queued', revisionId };
  const receipt = consumedReceipt(doc, inputId, revisionId);
  return receipt?.inputId === inputId && receipt.delivery?.terminal
    ? { state: 'settled', revisionId }
    : { state: 'pending' };
}

export function inspectInput(
  request: ReturnType<typeof readInput>,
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
    request.fingerprint,
  );
  if (r.state === 'rejected') return { state: 'pending' };
  if (request.command.action === 'enqueue')
    return inspectEnqueue(doc, input, r.revisionId!, request);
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
  scope: QueueScope,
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
    return unclaimed(doc, source.queueSourceId, revisionId, scope)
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
  // A losing Send can retire the version only after the winning Steer
  // finishes. Never attribute its application to a different target.
  if (receipt.action === 'steer') {
    if (
      !receipt.expectedTurnId ||
      (target ? receipt.expectedTurnId !== target : !receipt.delivery?.terminal)
    )
      return pending;
  } else if (!['automatic', 'send', 'interrupt'].includes(receipt.action))
    return pending;
  return deliveryResult(receipt);
}
