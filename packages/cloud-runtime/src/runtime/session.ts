import type { SessionUsage } from '../protocol/session-usage.ts';
import type { LiveSessionStatus } from '../models/session.ts';
import type { MessageReference } from '../protocol/message-references.ts';
import {
  appendMessageQuotes,
  messageQuotes,
  splitMessageQuotes,
  type MessageQuoteSpan,
} from '../protocol/message-quotes.ts';
import {
  LoroDoc,
  LoroMap,
  LoroList,
  LoroText,
  type VersionVector,
} from 'loro-crdt/base64';
import { StreamsClient } from '@loro-dev/streams-client';
import { decompress } from 'fzstd';
import { decodeFrames, encodeFrame } from '../frames';
import {
  disposeProjection,
  identityAt,
  itemRev,
  projectSession,
  retainProjectedWindow,
  type Envelope,
} from './project';
import {
  getHistoryIndex,
  isLoroList,
  isLoroMap,
  readField,
  readString,
} from './loro-history.ts';
import {
  resolveSessionComposerState,
  type SessionComposerSendBaseline,
} from '../protocol/session-composer.ts';
import { applyReasoningEffortOption } from '../protocol/config-options.ts';
import {
  canonicalJson,
  queueRevision,
  queueSourceFor,
  findQueueSource,
  type QueueRecovery,
  type QueueSource,
} from './queue-transfer.ts';
import {
  allQueueItems,
  hasHostOffer,
  enqueueRevision,
  inputEvidence,
  hostQueue,
  hostRevision,
  inspectHostHandoff,
  prepareDispatch,
  readDispatch,
  inspectDispatch,
  checkDispatch,
  readQueueReply,
  queueFingerprint,
  type HostCommand,
  type QueueHost,
} from './queue-operations.ts';
import type { SteerReceipt } from './execution';
import { machineRpc, prepareRpcReply, type RpcReply } from './machine-rpc';
import { getE2eeRpcSession } from './e2ee-rpc.ts';
import { ContractError } from './channel.ts';
import {
  acquireMobileRoostReplica,
  createUpstreamRoostHistory,
  type MobileRoostGrant,
  type RoostWindow,
} from './upstream-roost-history';
import {
  buildPendingUserHistoryEntry,
  HistoryEntryWriteSchema,
  parseHistoryWrite,
  RoostCloudHistoryRequestError,
  RoostLocalReadOnlyError,
  type RoostHistorySyncState,
  type RoostTurn,
} from './upstream-roost.js';
import { retrySessionRead, wakeSessionReads } from './session-read';
import {
  resolveTurnRole,
  type TurnRole,
  type WorkspaceFlockReplica,
} from './agent-roles';
import type { WorkspaceRepoSession } from './workspace-repo.ts';
import {
  attachDiagnosticError,
  extractDiagnosticErrorFields,
  isNonRetryableRepoInternalError,
  isSessionLimitError,
  isWorkspaceRepoStorageError,
  mergeDiagnosticErrorFields,
  SessionLimitError,
  WorkspaceRepoStorageError,
  type DiagnosticErrorFields,
} from './workspace-repo-errors.ts';
import { record, roleRunConfigApplied } from '../protocol/agent-roles';
import type {
  CheckTurnQuotaResult,
  ControlTurnResult,
  ManageMessageQueueResult,
  EditSessionResult,
  SendTurnResult,
  RetryPendingInputResult,
  SessionRuntimeEvent,
  SessionTrace,
} from '../contract/methods.ts';
import { serverClock } from './server-clock';
import {
  editableUserTurn,
  editAttachments,
  replacementInput,
} from './edit-session';
import {
  billableTurnCount,
  quotaReason,
  type BillingEntitlement,
} from './billing';
import {
  parseQuestionMeta,
  questionOutcome,
  samePermissionOutcome,
} from '../protocol/permissionQuestions.ts';
export { projectSession } from './project';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
  streamsWebSocketFor,
} from './live-read.ts';

import { resolveStreamsBucketId } from './streams-bucket.ts';

type Grant = {
  token: string;
  gatewayBaseUrl: string;
  shardHostSuffix?: string;
  bucketId?: string;
  attachmentToken?: string;
  encrypted?: boolean;
};
export type SessionTarget =
  | { backend: 'loro' }
  | {
      backend: 'roost';
      accountId?: string | null;
      machineId: string;
      protocolSupported?: boolean;
      e2eeRoostSupported?: boolean;
      encrypted?: boolean;
      workspaceReadOnly?: boolean;
      latestUserMsgId?: string;
      isArchived?: boolean;
      isCurrent?: () => boolean;
    };
type ResolveSessionTarget = (() => SessionTarget | undefined) & {
  isCurrent?: () => boolean;
  legacyFallbackAllowed?: () => boolean;
};
export const MAX_BACKGROUND_SESSION_SYNCS = 3;
const RPC_DELIVERED_TURN_LIMIT = 200;
const ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS = 5_000;
const DISPATCH_RPC_TIMEOUT_MS = 8_000;
const RECOVER_SYNC_TIMEOUT_MS = 40_000;
const RECOVER_RPC_TIMEOUT_MS = 10_000;
export type MarkDispatch = (
  sessionId: string,
  turnId: string,
  queued?: boolean,
  repair?: { machineId: string; eligible: (latest?: string) => boolean },
) => Promise<void>;
export type PendingInputRecoveryTarget = {
  queueHost?: QueueHost;
  userId: string;
  machineId: string;
  latestUserMsgId?: string;
  missingHistory?: boolean;
  steerTurnStatuses?: Record<string, unknown>;
  steerOperationLedger?: Record<string, unknown>;
  historyBackend?: 'loro' | 'roost';
};
type RecoveryMode = 'inspect' | 'repair' | 'retry';
type PendingRoostDispatch = {
  turnId: string;
  waitForUploadAck: (
    timeoutMs?: number,
    signal?: AbortSignal,
  ) => Promise<boolean>;
  dispatchRpc?: {
    machineId: string;
    userId: string;
    timestamp: string;
    inputConfig: Record<string, unknown>;
    e2eeIntent?: string;
  };
};
type SessionState = {
  queueLeases?: Map<string, string>;
  id: string;
  workspace: string;
  doc: LoroDoc;
  target?: SessionTarget;
  resolveTarget?: ResolveSessionTarget;
  scopeIsCurrent?: () => boolean;
  historyReady?: boolean;
  historyReadable?: boolean;
  historySync?: RoostHistorySyncState;
  streamReady?: boolean;
  roostReader?: ReturnType<typeof createUpstreamRoostHistory>;
  roostWindow?: RoostWindow;
  roostMetadata?: Record<string, unknown>[];
  roostTail?: Promise<void>;
  roostLoading?: boolean;
  /**
   * Loro transcript window: the id of its first user entry, `null` for the
   * whole history, unset until the first ready projection fixes it.
   */
  historyAnchor?: string | null;
  resumeHistoryStart?: number;
  resumeHistoryAnchorId?: string;
  /** The last projection dropped window turns to fit the host envelope budget. */
  historyClipped?: boolean;
  client: StreamsClient;
  controller: AbortController;
  ready: boolean;
  sending: boolean;
  working?: boolean;
  sendingId?: string;
  /** Input ids whose append started and ended with an ambiguous outcome; cleared once reconciled. */
  uncertainIds: Set<string>;
  /** Last server-confirmed stream position for incremental recovery reads. */
  syncedOffset?: string;
  syncedCursor?: string;
  /** Set if a non-staged local mutation failed to upload, forcing fresh bootstrap on recovery. */
  docDirty?: boolean;
  recovery?: {
    inputId: string;
    mode: RecoveryMode;
    controller: AbortController;
    steerTarget?: string;
    queueKey?: string;
    promise: Promise<RetryPendingInputResult>;
  };
  steerReceipts?: Map<string, SteerReceipt>;
  /** Transient interrupt-and-send steers awaiting cancellation + CLI queue drain. */
  interruptSteers?: Map<
    string,
    { targetId: string; inFlight: boolean; settledAt?: number }
  >;
  interruptSteerTimer?: ReturnType<typeof setTimeout>;
  /** Bounded set of turn IDs ACKed by machine RPC before durable CRDT status syncs back. */
  rpcDeliveredTurns?: Set<string>;
  rpcDeliveredSeq?: number;
  backgroundWork?: { id: string; turnId: string; guide?: boolean };
  status: string;
  reason?: string;
  pending?: ReturnType<typeof setTimeout>;
  firstQueuedAt: number;
  lastSignal: string;
  lastUsage?: string;
  lastLiveStatus?: string;
  unsent: Map<
    string,
    {
      update: Uint8Array;
      outcome: Record<string, unknown>;
    }
  >;
  inFlightPermissions?: Map<
    string,
    {
      outcome: Record<string, unknown>;
      promise: Promise<{ state: 'accepted' | 'conflict' | 'stale' }>;
    }
  >;
  inFlightNotices?: Map<string, Promise<void>>;
  roostUnsentPermissions?: Map<string, Record<string, unknown>>;
  roostUnsentNotices?: Map<string, Record<string, unknown>>;
  pendingRoostDispatches?: Map<string, PendingRoostDispatch>;
  drainingRoostDispatches?: boolean;
  drainRoostDispatchesAgain?: boolean;
  roostDispatchRetryTimer?: ReturnType<typeof setTimeout>;
  reconcilingRoostUnsent?: boolean;
  /** WorkspaceRepoSession owning `doc` when opened via LoroRepo (never call `doc.free()` directly). */
  repo?: WorkspaceRepoSession;
  getGrant: () => Promise<Grant>;
  markDispatch: MarkDispatch;
  emit: (event: SessionRuntimeEvent) => void;
  controlWaiters?: Array<(error?: Error) => void>;
  read?: { stage: ReadStage; startedAt: number; stalled?: boolean };
  readFailures: number;
  docHolders: number;
  docRetire?: boolean;
  docFreed?: boolean;
};
type ReadStage = 'bootstrap' | 'catchup' | 'poll';
const readLimit: Record<ReadStage, number> = {
  bootstrap: 15_000,
  catchup: 15_000,
  poll: 35_000,
};
const stallGrace = 15_000;
let active: SessionState | undefined;
// Working sessions use visit order; idle visits never enter the background LRU.
const sessions = new Map<string, SessionState>();
const reserved = new Set<string>();
const pendingUnloads = new WeakMap<
  WorkspaceRepoSession,
  Map<string, Promise<void>>
>();

function repoPendingUnloads(repo: WorkspaceRepoSession) {
  let map = pendingUnloads.get(repo);
  if (!map) {
    map = new Map();
    pendingUnloads.set(repo, map);
  }
  return map;
}
type SessionWorkspaceRepoResolver = (
  workspaceId: string,
  signal: AbortSignal,
) =>
  Promise<WorkspaceRepoSession | undefined> | WorkspaceRepoSession | undefined;
let sessionWorkspaceRepoResolver: SessionWorkspaceRepoResolver | undefined;

export function isSessionTracked(sessionId: string): boolean {
  return sessions.has(sessionId) || reserved.has(sessionId);
}
export function hasSyncingForegroundSession(): boolean {
  return Boolean(active && !active.ready && active.status === 'syncing');
}
export function setSessionWorkspaceRepo(
  resolver: SessionWorkspaceRepoResolver | undefined,
) {
  sessionWorkspaceRepoResolver = resolver;
}

function persistSessionDocIfManaged(state: SessionState) {
  if (state.repo && !state.repo.destroyed()) {
    void state.repo.persistSessionDoc(state.id, state.doc).catch(() => {});
  }
}

function markRpcDelivered(state: SessionState, turnId: string) {
  if (!turnId) return;
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  state.rpcDeliveredTurns ??= new Set();
  if (state.rpcDeliveredTurns.has(turnId)) return;
  state.rpcDeliveredTurns.add(turnId);
  while (state.rpcDeliveredTurns.size > RPC_DELIVERED_TURN_LIMIT) {
    const oldest = state.rpcDeliveredTurns.values().next().value;
    if (oldest === undefined) break;
    state.rpcDeliveredTurns.delete(oldest);
  }
  state.rpcDeliveredSeq = (state.rpcDeliveredSeq ?? 0) + 1;
  scheduleEmit(state, state.status);
}

function isDeterministicNonExecutionCode(code: string): boolean {
  return [
    'rate_limited',
    'forbidden',
    'unauthorized',
    'not_found',
    'bad_request',
    'payload_too_large',
  ].includes(code);
}

const BOOTSTRAP_INTERNAL_ERROR_LIMIT = 2;

class SessionBootstrapTerminalError extends Error {
  readonly code: string;
  constructor(code: string, cause?: unknown) {
    super(code, cause !== undefined ? { cause } : undefined);
    this.name = 'SessionBootstrapTerminalError';
    this.code = code;
  }
}

function streamErrorFrom(result: {
  code: string;
  retryAfterMs?: number;
  status?: number;
  message?: string;
  context?: unknown;
  diagnostic?: DiagnosticErrorFields;
}) {
  const error = new Error(result.code) as Error & { retryAfterMs?: number };
  if (typeof result.retryAfterMs === 'number' && result.retryAfterMs > 0) {
    error.retryAfterMs = result.retryAfterMs;
  }
  const extracted = extractDiagnosticErrorFields(result, {
    code: result.code,
  });
  const merged = mergeDiagnosticErrorFields(result.diagnostic, extracted);
  if (Object.keys(merged).length > 0) {
    attachDiagnosticError(error, merged);
  }
  return error;
}

function noticeStateSuffix(
  itemId: string,
  patch: Record<string, unknown>,
): string {
  const keys = Object.keys(patch).sort();
  const payload = JSON.stringify([itemId, keys.map((k) => [k, patch[k]])]);
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < payload.length; i += 1) {
    const ch = payload.charCodeAt(i);
    h1 = Math.imul(h1 ^ ch, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ ch, 0x85ebca6b) >>> 0;
  }
  return `notice-${h1.toString(16).padStart(8, '0')}${h2.toString(16).padStart(8, '0')}`;
}

const TERMINAL_ROOST_E2EE_CODES = new Set([
  'e2ee_upgrade_required',
  'e2ee_device_revoked',
  'e2ee_member_removed',
  'e2ee_member_revoked',
  'e2ee_credential_revoked',
  'e2ee_workspace_locked',
  'e2ee_content_bucket_unavailable',
  'e2ee_mode_mismatch',
  'e2ee_downgrade_refused',
  'e2ee_replica_db_name_required',
  'e2ee_storage_corrupt',
  'e2ee_storage_delete_pending',
  'invalid_roost_session_id',
  'wrong_payload_kind',
  'plaintext_forbidden',
  'invalid_envelope',
  'unsupported-content-version',
  'unsupported-document-epoch',
  'unsupported-streams-context',
  'unsupported-streams-header',
  'invalid-streams-aad',
  'invalid-content-frame',
  'invalid-content-resource',
  'invalid-content-purpose',
  'content-too-large',
  'invalid-streams-model',
  'bad-content-signature',
  'content-authentication-failed',
  'commitment-mismatch',
  'content-context-mismatch',
  'content-scope-mismatch',
  'content-signer-mismatch',
  'invalid-signer-device',
  'invalid-content-additional-data',
  'invalid-content-nonce',
  'invalid-content-ciphertext',
  'invalid-snapshot-offset',
]);

function extractRoostErrorCode(error: unknown): string | undefined {
  if (error instanceof ContractError) {
    return error.code;
  }
  if (error instanceof Error && TERMINAL_ROOST_E2EE_CODES.has(error.message)) {
    return error.message;
  }
  if (
    error &&
    typeof error === 'object' &&
    'code' in error &&
    typeof (error as { code?: unknown }).code === 'string'
  ) {
    const code = (error as { code: string }).code;
    if (code.length > 0) return code;
  }
  return undefined;
}

function isRoostTerminalError(error: unknown): boolean {
  const code = extractRoostErrorCode(error);
  return code !== undefined && TERMINAL_ROOST_E2EE_CODES.has(code);
}

function isRoostReadOnlyError(error: unknown): boolean {
  if (error instanceof RoostLocalReadOnlyError) return true;
  return error instanceof RoostCloudHistoryRequestError && error.status === 403;
}

function isLocallyReadOnlyRoost(state: SessionState): boolean {
  const roostTarget = currentRoostTarget(state);
  if (roostTarget?.workspaceReadOnly === true) return true;
  const e2eeSession = getE2eeRpcSession();
  const isEncrypted = Boolean(
    roostTarget?.encrypted ||
    e2eeSession?.isWorkspaceEncrypted(state.workspace),
  );
  if (isEncrypted && e2eeSession) {
    return !e2eeSession.canWriteWorkspace(state.workspace);
  }
  return false;
}

function isControlReceiptReadOnlyError(error: unknown): boolean {
  if (error instanceof Error && error.message === 'forbidden') return true;
  if (error && typeof error === 'object') {
    const tagged = error as { _tag?: unknown; name?: unknown; code?: unknown };
    if (
      (tagged._tag === 'ContentError' || tagged.name === 'ContentError') &&
      tagged.code === 'unauthorized'
    ) {
      return true;
    }
  }
  return false;
}

function e2eeHaltCodeForWorkspace(workspaceId: string): string | undefined {
  const e2eeSession = getE2eeRpcSession();
  if (!e2eeSession || !e2eeSession.isWorkspaceEncrypted(workspaceId)) {
    return undefined;
  }
  const status = e2eeSession.getStatus(workspaceId).state;
  if (status === 'unlocked') return undefined;
  if (status === 'revoked') return 'e2ee_device_revoked';
  if (status === 'upgrade_required') return 'e2ee_upgrade_required';
  return 'e2ee_workspace_locked';
}

function roostRequestFailureReason(
  error: RoostCloudHistoryRequestError,
): string {
  if (error.status === 507) return 'storage_quota_exceeded';
  if (error.status === 403) return 'workspace_read_only';
  if (error.status === 401) return 'unauthorized';
  return 'history_refused';
}

function currentRoostTarget(state: SessionState) {
  if (state.resolveTarget) {
    try {
      const fresh = state.resolveTarget();
      if (fresh?.backend === 'roost') {
        state.target = fresh;
        return fresh;
      }
    } catch {}
  }
  return state.target?.backend === 'roost' ? state.target : undefined;
}

const INTERRUPT_STEER_SETTLE_GRACE_MS = 5000;

function clearInterruptSteers(state: SessionState) {
  if (state.interruptSteerTimer !== undefined) {
    clearTimeout(state.interruptSteerTimer);
    state.interruptSteerTimer = undefined;
  }
  state.interruptSteers?.clear();
}

function activeInterruptSteerIds(state: SessionState): Set<string> | undefined {
  const steers = state.interruptSteers;
  if (!steers?.size) return undefined;
  const historyMeta = historyMetadataRows(state);
  const landedUserIds = new Set(
    historyMeta
      .filter((entry) => entry.role === 'user' && typeof entry.id === 'string')
      .map((entry) => entry.id as string),
  );
  const rawMq = allQueueItems(state.doc);
  const mqById = new Map<string, any>();
  for (const item of rawMq) {
    if (typeof item?.userTurnId === 'string' && item.userTurnId.trim()) {
      mqById.set(item.userTurnId.trim(), item);
    }
  }
  const assistants = historyMeta.filter((entry) => entry.role === 'assistant');
  const now = Date.now();
  let nextTimeoutMs: number | undefined;
  for (const [id, info] of steers) {
    const queued = mqById.get(id);
    if (!queued || landedUserIds.has(id)) {
      steers.delete(id);
      continue;
    }
    if (info.inFlight) continue;
    if (queued.paused === true) {
      steers.delete(id);
      continue;
    }
    const targetIndex = assistants.findIndex(
      (entry) => entry.id === info.targetId,
    );
    const hasNewerAssistant =
      targetIndex >= 0
        ? targetIndex < assistants.length - 1
        : assistants.length > 0;
    if (hasNewerAssistant) {
      steers.delete(id);
      continue;
    }
    // An acknowledgement does not guarantee a later history event. Release
    // the action even if the interrupted assistant never reports completion.
    info.settledAt ??= now;
    const remaining = INTERRUPT_STEER_SETTLE_GRACE_MS - (now - info.settledAt);
    if (remaining <= 0 || remaining > INTERRUPT_STEER_SETTLE_GRACE_MS) {
      steers.delete(id);
      continue;
    }
    nextTimeoutMs = Math.min(nextTimeoutMs ?? remaining, remaining);
  }
  if (state.interruptSteerTimer !== undefined) {
    clearTimeout(state.interruptSteerTimer);
    state.interruptSteerTimer = undefined;
  }
  if (nextTimeoutMs !== undefined && !state.controller.signal.aborted) {
    state.interruptSteerTimer = setTimeout(() => {
      state.interruptSteerTimer = undefined;
      if (
        !state.controller.signal.aborted &&
        sessions.get(state.id) === state &&
        state.interruptSteers?.size
      ) {
        scheduleEmit(state, state.status);
      }
    }, nextTimeoutMs);
  }
  return steers.size ? new Set(steers.keys()) : undefined;
}

function clearPendingRoostDispatches(state: SessionState) {
  if (state.roostDispatchRetryTimer !== undefined) {
    clearTimeout(state.roostDispatchRetryTimer);
    state.roostDispatchRetryTimer = undefined;
  }
  state.pendingRoostDispatches?.clear();
}

function scheduleRoostDispatchRetry(state: SessionState) {
  if (
    state.roostDispatchRetryTimer !== undefined ||
    state.controller.signal.aborted ||
    !state.pendingRoostDispatches?.size
  )
    return;
  state.roostDispatchRetryTimer = setTimeout(() => {
    state.roostDispatchRetryTimer = undefined;
    if (
      !state.controller.signal.aborted &&
      sessions.get(state.id) === state &&
      state.pendingRoostDispatches?.size
    ) {
      void drainPendingRoostDispatches(state);
    }
  }, 2_000);
}

function enqueuePendingRoostDispatch(
  state: SessionState,
  pending: PendingRoostDispatch,
) {
  state.pendingRoostDispatches ??= new Map();
  state.pendingRoostDispatches.set(pending.turnId, pending);
  void drainPendingRoostDispatches(state);
}

async function reconcileRoostUnsentWrites(state: SessionState) {
  if (
    state.reconcilingRoostUnsent ||
    state.controller.signal.aborted ||
    sessions.get(state.id) !== state ||
    !targetIsCurrent(state) ||
    !state.roostReader
  ) {
    return;
  }
  if (!(state.roostUnsentPermissions?.size || state.roostUnsentNotices?.size)) {
    return;
  }
  state.reconcilingRoostUnsent = true;
  try {
    const acked = await state.roostReader
      .waitForUploadAck(undefined, state.controller.signal)
      .catch(() => false);
    if (
      !acked ||
      state.controller.signal.aborted ||
      sessions.get(state.id) !== state ||
      !targetIsCurrent(state)
    ) {
      return;
    }
    let cleared = false;
    if (state.roostUnsentPermissions?.size) {
      for (const key of [...state.roostUnsentPermissions.keys()]) {
        if (state.inFlightPermissions?.has(key)) continue;
        state.roostUnsentPermissions.delete(key);
        cleared = true;
      }
    }
    if (state.roostUnsentNotices?.size) {
      for (const noticeKey of [...state.roostUnsentNotices.keys()]) {
        const entryId = noticeKey.slice(0, noticeKey.indexOf('/'));
        if (entryId && state.inFlightNotices?.has(`roost:${entryId}`)) continue;
        state.roostUnsentNotices.delete(noticeKey);
        cleared = true;
      }
    }
    if (cleared) {
      scheduleEmit(state, state.ready ? 'live' : state.status);
    }
  } finally {
    state.reconcilingRoostUnsent = false;
  }
}

async function drainPendingRoostDispatches(state: SessionState) {
  if (!state.pendingRoostDispatches?.size) return;
  if (state.roostDispatchRetryTimer !== undefined) {
    clearTimeout(state.roostDispatchRetryTimer);
    state.roostDispatchRetryTimer = undefined;
  }
  if (state.drainingRoostDispatches) {
    state.drainRoostDispatchesAgain = true;
    return;
  }
  state.drainingRoostDispatches = true;
  try {
    do {
      state.drainRoostDispatchesAgain = false;
      if (
        state.controller.signal.aborted ||
        sessions.get(state.id) !== state ||
        !targetIsCurrent(state)
      ) {
        return;
      }
      const sync = state.historySync;
      if (sync?.phase === 'refused') {
        clearPendingRoostDispatches(state);
        return;
      }
      if (sync?.phase === 'retrying' || sync?.writeBlocked) {
        return;
      }
      const snapshot = [...(state.pendingRoostDispatches?.values() ?? [])];
      for (const pending of snapshot) {
        if (
          state.controller.signal.aborted ||
          sessions.get(state.id) !== state ||
          !targetIsCurrent(state)
        ) {
          return;
        }
        if (!state.pendingRoostDispatches?.has(pending.turnId)) continue;
        let acked = false;
        try {
          acked = await pending.waitForUploadAck(
            undefined,
            state.controller.signal,
          );
        } catch (error) {
          if (
            error instanceof RoostCloudHistoryRequestError &&
            state.historySync?.phase === 'refused'
          ) {
            clearPendingRoostDispatches(state);
          }
          break;
        }
        if (
          !acked ||
          state.controller.signal.aborted ||
          sessions.get(state.id) !== state ||
          !targetIsCurrent(state)
        ) {
          break;
        }
        const ownsDispatch = () =>
          state.pendingRoostDispatches?.get(pending.turnId) === pending &&
          sessions.get(state.id) === state &&
          !state.controller.signal.aborted &&
          targetIsCurrent(state);
        if (!ownsDispatch()) continue;
        const target = currentRoostTarget(state);
        if (
          !target ||
          (pending.dispatchRpc &&
            pending.dispatchRpc.machineId !== target.machineId)
        )
          return;
        const latest = target.latestUserMsgId;
        if (
          latest !== pending.turnId &&
          !(await isNewerRoostPointer(state, latest, pending.turnId))
        ) {
          if (!ownsDispatch()) continue;
          try {
            await state.markDispatch(state.id, pending.turnId, false, {
              machineId: target.machineId,
              eligible: (pointer) =>
                ownsDispatch() &&
                pointer === latest &&
                canRepairHandoff(state, target.machineId),
            });
          } catch {
            scheduleRoostDispatchRetry(state);
            break;
          }
          if (pending.dispatchRpc && ownsDispatch()) {
            const rpc = pending.dispatchRpc;
            void machineRpc(
              state.workspace,
              rpc.machineId,
              'session/dispatch-turn',
              {
                sessionId: state.id,
                userTurnId: pending.turnId,
                userId: rpc.userId,
                timestamp: rpc.timestamp,
                inputConfig: rpc.inputConfig,
                ...(rpc.e2eeIntent ? { e2eeIntent: rpc.e2eeIntent } : {}),
              },
              () => sessionGrant(state),
              AbortSignal.any([
                state.controller.signal,
                AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
              ]),
            )
              .then((reply) => {
                const rpcResult = reply.result as
                  { accepted?: boolean } | undefined;
                if (rpcResult?.accepted) {
                  markRpcDelivered(state, pending.turnId);
                }
              })
              .catch(() => {});
          }
        }
        if (ownsDispatch()) {
          state.pendingRoostDispatches?.delete(pending.turnId);
          state.uncertainIds.delete(pending.turnId);
        }
      }
    } while (
      state.drainRoostDispatchesAgain &&
      (state.pendingRoostDispatches?.size ?? 0) > 0
    );
  } finally {
    state.drainingRoostDispatches = false;
    if (
      state !== active &&
      sessions.get(state.id) === state &&
      !state.pendingRoostDispatches?.size
    ) {
      trimSessions();
    }
  }
}

async function persistRoostControlReceipt(
  state: SessionState,
  turnId: string,
  userId: string,
  steerTargetId?: string,
): Promise<void> {
  const trimmed = userId.trim();
  if (!trimmed) throw new Error('invalid_message');
  const existingReceipt = state.doc.getMap('humanInputReceipts').get(turnId) as
    { userId?: string } | undefined;
  const existingLink = steerTargetId
    ? (state.doc.getMap('lodySteerLinks').get(turnId) as
        { targetId?: string; mode?: string } | undefined)
    : undefined;
  if (
    existingReceipt?.userId === trimmed &&
    (!steerTargetId ||
      (existingLink?.targetId === steerTargetId &&
        existingLink?.mode === 'native'))
  ) {
    return;
  }
  await stageSessionDocWrite(
    state.doc,
    async ({ staged, before, markAppending, markCommitted }) => {
      staged.getMap('humanInputReceipts').set(turnId, { userId: trimmed });
      if (steerTargetId) {
        staged
          .getMap('lodySteerLinks')
          .set(turnId, { targetId: steerTargetId, mode: 'native' });
      }
      staged.commit();
      const update = staged.export({ mode: 'update', from: before });
      markAppending();
      const saved = await state.client.append({
        part: {
          contentType: 'application/octet-stream',
          body: encodeFrame(update),
        },
      });
      if (!saved.ok) throw new Error(saved.result.code);
      state.doc.import(update);
      markCommitted();
    },
  );
  persistSessionDocIfManaged(state);
}

async function isNewerRoostPointer(
  state: SessionState,
  latestUserMsgId: string | undefined,
  turnId: string,
): Promise<boolean> {
  if (!latestUserMsgId || latestUserMsgId === turnId) return false;
  if (state.roostReader) {
    const order = await state.roostReader
      .compareTurnOrder(latestUserMsgId, turnId)
      .catch(() => null);
    if (order !== null) return order > 0;
  }
  const orderedTurns = (state.roostMetadata ??
    state.roostWindow?.turns ??
    []) as Record<string, any>[];
  const userTurns = orderedTurns.filter((item) => item.role === 'user');
  const turnIndex = userTurns.findIndex((item) => item.id === turnId);
  const latestIndex = userTurns.findIndex(
    (item) => item.id === latestUserMsgId,
  );
  return latestIndex >= 0 && (turnIndex < 0 || latestIndex >= turnIndex);
}

export function resumeSessions() {
  wakeSessionReads();
  for (const state of sessions.values()) {
    state.roostReader?.wake();
    if (state.pendingRoostDispatches?.size) {
      void drainPendingRoostDispatches(state);
    }
  }
}
export const retainedSessionIds = () => [...sessions.keys()];
export const reservedSessionIds = () => [...reserved];
const historyList = (state: SessionState) => {
  if (!state.roostWindow) return state.doc.getList('history');
  const turns = state.roostWindow.turns;
  return {
    length: turns.length,
    get: (index: number) => turns[index],
    toJSON: () => turns,
  };
};
const targetIsCurrent = (state: SessionState) =>
  (state.scopeIsCurrent?.() ?? true) &&
  (state.target?.backend !== 'roost' ||
    !state.target.isCurrent ||
    state.target.isCurrent());
const sessionControlsReady = (state: SessionState) =>
  !state.controller.signal.aborted &&
  state.status !== 'offline' &&
  (state.target?.backend === 'roost'
    ? state.streamReady === true && state.historyReadable === true
    : state.ready);
const sessionSendReady = (state: SessionState) =>
  sessionControlsReady(state) &&
  (state.target?.backend !== 'roost' ||
    (state.roostMetadata !== undefined &&
      state.historySync?.phase !== 'retrying' &&
      state.historySync?.phase !== 'refused'));
const sessionGrant = async (state: SessionState) => {
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const grant = await state.getGrant();
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  return grant;
};
async function queueOperation(
  state: SessionState,
  host: QueueHost | undefined,
  command: HostCommand,
  operationId: string,
  signal?: AbortSignal,
) {
  const valid = () =>
    targetIsCurrent(state) &&
    host?.current() &&
    (command.action !== 'dispatch' ||
      (host.ownsInput?.() &&
        (state.target?.backend ?? 'loro') === command.historyBackend)) &&
    !state.controller.signal.aborted &&
    (sessions.get(state.id) === state ||
      ((command.action === 'resolveEnqueue' ||
        (command.action === 'dispatch' &&
          probes.get(state.id)?.state === state)) &&
        !sessions.has(state.id)));
  if (!host || !valid()) throw new Error('queue_owner_unavailable');
  const operation = {
    sessionId: state.id,
    userId: host.userId,
    machineId: host.machineId,
    operationId,
    command,
  };
  const fingerprint = queueFingerprint(
    state.workspace,
    state.target?.backend ?? 'loro',
    operation,
  );
  const reply = await machineRpc(
    state.workspace,
    host.machineId,
    'session/queue-operation',
    operation,
    async () => {
      const grant = await sessionGrant(state);
      if (!valid() || grant.encrypted) throw new Error('workspace_changed');
      return grant;
    },
    AbortSignal.any([
      state.controller.signal,
      signal ?? AbortSignal.timeout(35000),
    ]),
  );
  if (!valid() || reply.error) throw new Error('queue_unconfirmed');
  return readQueueReply(
    reply.result,
    state.id,
    operationId,
    command,
    fingerprint,
  );
}

type StagedSessionDocState = {
  peerId: bigint;
  staged: LoroDoc | undefined;
  queue: Promise<void>;
  active: boolean;
  disposed: boolean;
};

const stagedSessionDocs = new WeakMap<LoroDoc, StagedSessionDocState>();

function randomSessionStagingPeerId(excludePeerId: string): bigint {
  const words = new Uint32Array(2);
  for (;;) {
    crypto.getRandomValues(words);
    const id = (BigInt(words[0]!) << 32n) | BigInt(words[1]!);
    if (id !== 0n && id.toString() !== excludePeerId) return id;
  }
}

function buildFreshStagedSessionDoc(live: LoroDoc, peerId: bigint): LoroDoc {
  const frontiers = live.oplogFrontiers();
  const staged =
    frontiers.length === 0
      ? new LoroDoc()
      : LoroDoc.fromSnapshot(
          live.export({ mode: 'shallow-snapshot', frontiers }),
        );
  staged.setPeerId(peerId);
  return staged;
}

function getStagedSessionDocState(live: LoroDoc): StagedSessionDocState {
  let entry = stagedSessionDocs.get(live);
  if (!entry || entry.disposed) {
    entry = {
      peerId: randomSessionStagingPeerId(live.peerIdStr),
      staged: undefined,
      queue: Promise.resolve(),
      active: false,
      disposed: false,
    };
    stagedSessionDocs.set(live, entry);
  }
  return entry;
}

function syncStagedSessionDoc(
  live: LoroDoc,
  entry: StagedSessionDocState,
): LoroDoc {
  if (!entry.staged) {
    entry.staged = buildFreshStagedSessionDoc(live, entry.peerId);
    return entry.staged;
  }
  try {
    const delta = live.export({
      mode: 'update',
      from: entry.staged.version(),
    });
    if (delta.length > 0) {
      const status = entry.staged.import(delta);
      if (status.pending && status.pending.size > 0) {
        throw new Error('staged_pending');
      }
    }
    return entry.staged;
  } catch {
    entry.staged.free();
    entry.staged = buildFreshStagedSessionDoc(live, entry.peerId);
    return entry.staged;
  }
}

function invalidateStagedSessionDoc(
  live: LoroDoc,
  entry: StagedSessionDocState,
  rotatePeer: boolean,
): void {
  if (entry.staged) {
    entry.staged.free();
    entry.staged = undefined;
  }
  if (rotatePeer) {
    entry.peerId = randomSessionStagingPeerId(live.peerIdStr);
  }
}

export function disposeStagedSessionDoc(live: LoroDoc): void {
  const entry = stagedSessionDocs.get(live);
  if (!entry) return;
  entry.disposed = true;
  stagedSessionDocs.delete(live);
  if (!entry.active && entry.staged) {
    entry.staged.free();
    entry.staged = undefined;
  }
}

/**
 * Stages a LoroDoc mutation on a reusable per-doc shallow replica with one
 * stable staging peer ID. Steady-state writes sync only O(delta) from `live`
 * instead of cloning the full document on every send/edit/queue op, and never
 * dirty `live` before server ACK. If an append fails or throws ambiguously,
 * the staged replica is discarded and its staging peer ID is rotated so a lost
 * ACK can never collide with a subsequent write.
 */
export function stageSessionDocWrite<T>(
  live: LoroDoc,
  work: (ctx: {
    staged: LoroDoc;
    before: VersionVector;
    markAppending: () => void;
    markCommitted: () => void;
  }) => Promise<T>,
): Promise<T> {
  const entry = getStagedSessionDocState(live);
  const run = entry.queue
    .catch(() => {})
    .then(async () => {
      entry.active = true;
      let appending = false;
      let committed = false;
      let staged: LoroDoc | undefined;
      let opCountBefore = 0;
      let pendingBefore = 0;
      try {
        staged = syncStagedSessionDoc(live, entry);
        opCountBefore = staged.opCount();
        pendingBefore = staged.getPendingTxnLength();
        const before = live.version();
        return await work({
          staged,
          before,
          markAppending: () => {
            appending = true;
          },
          markCommitted: () => {
            committed = true;
          },
        });
      } finally {
        entry.active = false;
        if (entry.disposed) {
          if (entry.staged) {
            entry.staged.free();
            entry.staged = undefined;
          }
        } else if (!committed && staged) {
          const mutated =
            staged.opCount() !== opCountBefore ||
            staged.getPendingTxnLength() !== pendingBefore;
          if (appending || mutated) {
            invalidateStagedSessionDoc(live, entry, appending);
          }
        }
      }
    });
  const tail = run.then(
    () => {},
    () => {},
  );
  entry.queue = tail;
  return run;
}

function releaseOwnedDoc(state: SessionState): void {
  if (state.docFreed) return;
  state.docFreed = true;
  if (state.repo) {
    // If a newer SessionState has already reopened the same session on the
    // same WorkspaceRepoSession, hand ownership to it: unloading now would
    // detach the successor's live room and swap its LoroDoc instance.
    const current = sessions.get(state.id);
    if (
      current &&
      current !== state &&
      current.workspace === state.workspace &&
      (!current.repo || current.repo === state.repo)
    ) {
      if (current.doc !== state.doc) {
        disposeStagedSessionDoc(state.doc);
        disposeProjection(state.doc);
      }
      return;
    }
    disposeStagedSessionDoc(state.doc);
    disposeProjection(state.doc);
    // Repo owns the LoroDoc instance: never call doc.free(); unload via repo
    // so persisted state flushes cleanly and cached room state drops without UAF.
    const unloads = repoPendingUnloads(state.repo);
    const unload = state.repo.unloadSessionDoc(state.id);
    unloads.set(state.id, unload);
    void unload.finally(() => {
      if (unloads.get(state.id) === unload) unloads.delete(state.id);
    });
  } else {
    disposeStagedSessionDoc(state.doc);
    disposeProjection(state.doc);
    state.doc.free();
  }
}

function holdDoc(state: SessionState): () => void {
  state.docHolders += 1;
  let released = false;
  return () => {
    if (released) return;
    released = true;
    state.docHolders -= 1;
    if (state.docRetire && state.docHolders === 0 && !state.docFreed) {
      releaseOwnedDoc(state);
    }
  };
}

function retireDoc(state: SessionState): void {
  state.docRetire = true;
  if (state.docHolders === 0 && !state.docFreed) {
    releaseOwnedDoc(state);
  }
}

function historyMetadataRows(
  state: SessionState,
): readonly Record<string, any>[] {
  if (state.roostWindow) return state.roostWindow.turns;
  return getHistoryIndex(state.doc).getRows();
}

function historyHasEntryId(state: SessionState, id: string): boolean {
  if (state.roostWindow) {
    return state.roostWindow.turns.some((entry) => entry.id === id);
  }
  return getHistoryIndex(state.doc).entryIds.has(id);
}

function queueHasTurnId(doc: LoroDoc, id: string): boolean {
  if (
    hasHostOffer(doc, id) ||
    hostQueue(doc).some((row) => row.userTurnId === id)
  )
    return true;
  const queue = doc.getMovableList('mq');
  for (let i = 0; i < queue.length; i += 1) {
    if (readString(readField(queue.get(i), 'userTurnId')) === id) return true;
  }
  return false;
}

function materializeEntryAt(
  history: ReturnType<typeof historyList>,
  index: number,
): Record<string, any> | undefined {
  if (index < 0 || index >= history.length) return undefined;
  const entry = history.get(index);
  if (isLoroMap(entry)) return entry.toJSON() as Record<string, any>;
  if (entry && typeof entry === 'object') return entry as Record<string, any>;
  return undefined;
}

function latestGoalStatusInLoroHistory(list: LoroList): string | undefined {
  for (let i = list.length - 1; i >= 0; i -= 1) {
    const items = readField(list.get(i), 'items');
    if (isLoroList(items)) {
      for (let j = items.length - 1; j >= 0; j -= 1) {
        const item = items.get(j);
        if (readString(readField(item, 'type')) === 'goal') {
          return readString(readField(item, 'status'));
        }
      }
    } else if (Array.isArray(items)) {
      for (let j = items.length - 1; j >= 0; j -= 1) {
        const item = items[j];
        if (item?.type === 'goal') {
          return typeof item.status === 'string' ? item.status : undefined;
        }
      }
    }
  }
  return undefined;
}

export const sessionDoc = (id: string) => {
  const state = sessions.get(id);
  return state && targetIsCurrent(state) ? state.doc : undefined;
};
const snapshot = (state: SessionState) => ({
  ...state.doc.toJSON(),
  history: historyList(state).toJSON(),
});
export const sessionHistory = (id: string) => {
  const state = sessions.get(id);
  return state?.ready && targetIsCurrent(state)
    ? historyList(state).toJSON()
    : undefined;
};
export const sessionHistoryMetadata = (id: string) => {
  const state = sessions.get(id);
  if (!state?.ready || !targetIsCurrent(state)) return undefined;
  return historyMetadataRows(state);
};

/** Capture the full history for whole-conversation exports. */
export async function readyHistory(
  id: string,
): Promise<Record<string, unknown>[]> {
  const state = sessions.get(id);
  if (!state?.ready || !targetIsCurrent(state))
    throw new Error('session_not_ready');
  if (state.target?.backend !== 'roost') return historyList(state).toJSON();
  if (!state.roostReader) throw new Error('session_not_ready');
  const history = await state.roostReader.readPublishedSnapshot();
  if (sessions.get(id) !== state || !targetIsCurrent(state))
    throw new Error('workspace_changed');
  return history;
}
function installHistory(state: SessionState, window: RoostWindow) {
  state.roostWindow = window;
}

function mergeRoostWindowIntoMetadata(
  metadata: Record<string, unknown>[],
  windowTurns: readonly RoostTurn[],
): Record<string, unknown>[] | undefined {
  if (windowTurns.length === 0) return undefined;
  const anchorIndex = metadata.findIndex((row) => row.id === windowTurns[0].id);
  if (anchorIndex < 0) return undefined;
  return [
    ...metadata.slice(0, anchorIndex),
    ...windowTurns.map((turn) => ({ ...turn })),
  ];
}

export function canUseLegacyHistory(doc: LoroDoc, allowed: boolean) {
  return (
    allowed &&
    doc.getList('history').length > 0 &&
    doc.getByPath('roostHistoryCursor/cursor') === undefined
  );
}
function queueRoostRead(state: SessionState, work: () => Promise<void>) {
  const next = (state.roostTail ?? Promise.resolve()).then(work);
  state.roostTail = next.catch(() => {});
  return next;
}

function raceWithAbort<T>(
  signal: AbortSignal,
  promise: Promise<T> | T,
  onLateResolve?: (value: T) => void,
): Promise<T> {
  const pending = Promise.resolve(promise);
  if (signal.aborted) {
    if (onLateResolve) void pending.then(onLateResolve, () => {});
    else void pending.catch(() => {});
    return Promise.reject(signal.reason ?? new Error('cancelled'));
  }
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const onAbort = () => {
      settled = true;
      reject(signal.reason ?? new Error('cancelled'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    pending.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        if (settled) {
          onLateResolve?.(value);
          return;
        }
        settled = true;
        resolve(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        if (settled) return;
        settled = true;
        reject(error);
      },
    );
  });
}

function newSessionState(
  id: string,
  workspace: string,
  getGrant: SessionState['getGrant'],
  emit: SessionState['emit'],
  markDispatch: SessionState['markDispatch'],
): SessionState {
  const controller = new AbortController();
  return {
    id,
    workspace,
    doc: new LoroDoc(),
    client: undefined as unknown as StreamsClient,
    controller,
    ready: false,
    sending: false,
    uncertainIds: new Set(),
    status: 'syncing',
    firstQueuedAt: 0,
    lastSignal: '',
    unsent: new Map(),
    getGrant,
    markDispatch,
    emit,
    readFailures: 0,
    docHolders: 0,
  };
}

// Never publish a one-shot read as a live session or let an open join it.
const probes = new Map<string, { state: SessionState; inputId: string }>();
type BackgroundProbe = Pick<
  SessionState,
  'workspace' | 'getGrant' | 'markDispatch'
> & {
  encrypted: boolean;
  workspaceReadOnly: boolean;
};
function cancelProbe(id: string) {
  const probe = probes.get(id);
  probes.delete(id);
  probe?.state.controller.abort();
}
function recoveryCurrent(state: SessionState) {
  return (
    (sessions.get(state.id) === state ||
      probes.get(state.id)?.state === state) &&
    targetIsCurrent(state)
  );
}

async function storeDispatch(
  state: SessionState,
  host: QueueHost | undefined,
  request: ReturnType<typeof readDispatch>,
  signal: AbortSignal,
) {
  if (
    !host?.ownsInput?.() ||
    host.userId !== request.userId ||
    host.machineId !== request.machineId
  )
    throw new Error('queue_owner_unavailable');
  const receipt = checkDispatch(
    request,
    await queueOperation(
      state,
      host,
      request.command,
      request.operationId,
      signal,
    ),
  );
  if (receipt.state === 'rejected') throw new Error('input_rejected');
  return receipt;
}

// The only recoverable write is the same idempotent storage operation. The
// application path is private to the host. A confirmed owner is inspect-only.
async function recoverDispatch(
  state: SessionState,
  inputId: string,
  raw: string,
  revision: string | undefined,
  target: string | undefined,
  resolve: () => PendingInputRecoveryTarget,
  cancelled: AbortSignal,
  mode: RecoveryMode,
): Promise<RetryPendingInputResult> {
  const signal = AbortSignal.any([
    cancelled,
    state.controller.signal,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = () => {
    signal.throwIfAborted();
    if (!recoveryCurrent(state)) throw new Error('workspace_changed');
    const current = resolve();
    const backend = state.target?.backend ?? current.historyBackend;
    if (
      !backend ||
      (current.historyBackend && backend !== current.historyBackend)
    )
      throw new Error('workspace_changed');
    const request = readDispatch(raw, revision, inputId, target, {
      workspaceId: state.workspace,
      sessionId: state.id,
      userId: current.userId,
      machineId: current.machineId,
      historyBackend: backend,
    });
    return { current, request };
  };
  check();
  const release = holdDoc(state);
  try {
    const { doc, owned } = await syncRemoteSessionDoc(state, signal, check);
    try {
      const { current, request } = check();
      const result = inspectDispatch(request, doc);
      if (result) {
        mergeConfirmedRemote(state, doc);
        return result;
      }
      if (
        mode !== 'repair' ||
        current.missingHistory ||
        hasHostOffer(state.doc, inputId)
      )
        return { state: 'pending' };
      await storeDispatch(state, current.queueHost, request, signal);
      check();
      return { state: target ? 'steer_confirming' : 'accepted' };
    } finally {
      if (owned) doc.free();
    }
  } finally {
    release();
  }
}

async function probePendingInput(
  id: string,
  inputId: string,
  resolve: () => PendingInputRecoveryTarget,
  options: BackgroundProbe,
  mode: RecoveryMode,
  steerTarget?: string,
  source?: QueueSource,
  ownedRequest?: string,
  ownedRevision?: string,
) {
  const target = resolve();
  if (target.missingHistory && !ownedRequest)
    return { state: 'terminal' as const };
  if (!target.historyBackend) throw new Error('session_not_ready');
  if (probes.has(id)) throw new Error('send_in_progress');
  const state = newSessionState(
    id,
    options.workspace,
    options.getGrant,
    () => {},
    options.markDispatch,
  );
  const signal = AbortSignal.any([
    state.controller.signal,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = () => {
    signal.throwIfAborted();
    const current = resolve();
    if (
      current.userId !== target.userId ||
      current.machineId !== target.machineId ||
      current.historyBackend !== target.historyBackend
    )
      throw new Error('workspace_changed');
    return current;
  };
  probes.set(id, { state, inputId });
  try {
    state.client = await raceWithAbort(
      signal,
      clientFor(`${options.workspace}:s:${id}`, async () => {
        check();
        const grant = await options.getGrant();
        check();
        return grant;
      }),
    );
    check();
    if (ownedRequest)
      return await recoverDispatch(
        state,
        inputId,
        ownedRequest,
        ownedRevision,
        steerTarget,
        resolve,
        signal,
        mode,
      );
    if (target.historyBackend === 'loro')
      return await recoverLoroInput(
        state,
        inputId,
        check,
        signal,
        mode,
        steerTarget,
        source,
      );
    const e2eeSession = getE2eeRpcSession();
    const { replica, release } = acquireMobileRoostReplica({
      accountId: target.userId,
      workspaceId: options.workspace,
      sessionId: id,
      getGrant: options.getGrant as MobileRoostGrant,
      signal,
      encrypted: options.encrypted,
      ...(options.encrypted && e2eeSession ? { e2eeSession } : {}),
      workspaceReadOnly: options.workspaceReadOnly,
      isCurrent: () => !signal.aborted && probes.get(id)?.state === state,
    });
    try {
      return await recoverRoostInput(
        state,
        inputId,
        check,
        signal,
        mode,
        steerTarget,
        source,
        replica,
      );
    } finally {
      release();
    }
  } finally {
    if (probes.get(id)?.state === state) cancelProbe(id);
    retireDoc(state);
  }
}

// Inspection and metadata repair may outlive the composer action. Yield
// them to an explicit send, while keeping an ordinary manual retry exclusive.
function yieldBackgroundRecovery(state: SessionState) {
  if (state.recovery && state.recovery.mode !== 'retry') {
    state.recovery.controller.abort();
    state.recovery = undefined;
  }
}

export async function actOnPendingInput(
  sessionId: string,
  inputId: string,
  action: 'retry' | 'forget',
  recoveryTarget?: () => PendingInputRecoveryTarget,
  options?: QueueRecovery & { background?: BackgroundProbe },
): Promise<RetryPendingInputResult> {
  const state = sessions.get(sessionId);
  if (action === 'forget') {
    if (probes.get(sessionId)?.inputId === inputId) cancelProbe(sessionId);
    if (state && targetIsCurrent(state)) {
      if (state.recovery?.inputId === inputId) {
        state.recovery.controller.abort();
        state.recovery = undefined;
      }
      state.uncertainIds.delete(inputId);
    }
    // The caller removes its native Outbox record; this never claims to cancel remote work.
    return { state: 'pending' as const };
  }
  const source = queueSourceFor(inputId, options);
  const owned = options?.ownedRequest;
  if (
    (owned !== undefined) !== (options?.ownedRevision !== undefined) ||
    (owned !== undefined && (!owned || source))
  )
    throw new Error('invalid_input_request');
  const queueKey = owned
    ? JSON.stringify([options?.ownedRevision, owned])
    : source && JSON.stringify(source);
  const mode: RecoveryMode =
    options?.readOnly || (options?.steerTarget && !source && !owned)
      ? 'inspect'
      : owned || source || options?.repairDispatch
        ? 'repair'
        : 'retry';
  if (!state && options?.background && recoveryTarget)
    return probePendingInput(
      sessionId,
      inputId,
      recoveryTarget,
      options.background,
      mode,
      options.steerTarget,
      source,
      owned,
      options.ownedRevision,
    );
  if (!state || !targetIsCurrent(state)) throw new Error('workspace_changed');
  const backend = state.target?.backend;
  if (backend !== 'loro' && backend !== 'roost') {
    throw new Error('session_not_ready');
  }
  if (!recoveryTarget) throw new Error('session_not_ready');
  if (state.sending) throw new Error('send_in_progress');
  if (state.recovery) {
    if (
      state.recovery.inputId === inputId &&
      state.recovery.mode === mode &&
      state.recovery.queueKey === queueKey &&
      state.recovery.steerTarget === options?.steerTarget
    ) {
      return state.recovery.promise;
    }
    if (
      mode === 'retry' ||
      (mode === 'repair' && state.recovery.mode === 'inspect')
    )
      yieldBackgroundRecovery(state);
    if (state.recovery) throw new Error('send_in_progress');
  }
  const controller = new AbortController();
  const promise = owned
    ? recoverDispatch(
        state,
        inputId,
        owned,
        options?.ownedRevision,
        options?.steerTarget,
        recoveryTarget,
        controller.signal,
        mode,
      )
    : backend === 'roost'
      ? recoverRoostInput(
          state,
          inputId,
          recoveryTarget,
          controller.signal,
          mode,
          options?.steerTarget,
          source,
          options?.background ? state.roostReader : undefined,
        )
      : recoverLoroInput(
          state,
          inputId,
          recoveryTarget,
          controller.signal,
          mode,
          options?.steerTarget,
          source,
        );
  const recovery = {
    inputId,
    mode,
    steerTarget: options?.steerTarget,
    queueKey,
    controller,
    promise,
  };
  state.recovery = recovery;
  try {
    return await promise;
  } finally {
    if (state.recovery === recovery) state.recovery = undefined;
  }
}

async function syncRemoteSessionDoc(
  state: SessionState,
  signal: AbortSignal,
  check: () => void,
): Promise<{ doc: LoroDoc; owned: boolean }> {
  const slice = createImportSlice(signal);
  // Repo-owned sessions sync the live repo-owned doc in place so we never pass
  // a different LoroDoc instance into the live room (which would tear down the
  // active subscription and fail persistDocNow with StaleReplicaError).
  if (
    state.repo &&
    !state.repo.destroyed() &&
    !state.docDirty &&
    state.unsent.size === 0 &&
    state.ready
  ) {
    check();
    const synced = await state.repo.transport.syncDoc(
      `session-${state.id}`,
      state.doc,
      { signal },
    );
    check();
    if (synced.ok) {
      return { doc: state.doc, owned: false };
    }
    const err = synced.error as
      | { streamsCode?: string; code?: string; retryAfterMs?: number }
      | undefined;
    throw streamErrorFrom({
      code: err?.streamsCode ?? err?.code ?? 'sync_failed',
      retryAfterMs: err?.retryAfterMs,
    });
  }
  const canCatchUp =
    !state.docDirty &&
    state.unsent.size === 0 &&
    state.ready &&
    state.syncedOffset !== undefined;
  if (canCatchUp) {
    let offset = state.syncedOffset!;
    let cursor = state.syncedCursor;
    let upToDate = false;
    let size = 0;
    let fallback = false;
    const bufferedFrames: Uint8Array[] = [];
    for (let pages = 0; !upToDate; pages++) {
      if (pages >= 100) throw new Error('session_limit');
      check();
      const next = await state.client.readOnce({ offset, cursor, signal });
      check();
      if (!next.ok) {
        if (
          [
            'invalid_cursor',
            'offset_out_of_range',
            'not_found',
            'gone',
          ].includes(next.result.code)
        ) {
          fallback = true;
          break;
        }
        throw new Error(next.result.code);
      }
      if (next.result.closed) throw new Error('stream_closed');
      if (next.result.payload) {
        size += next.result.payload.body.length;
        if (size > 32 * 1024 * 1024) throw new Error('session_limit');
        for (const frame of decodeFrames(next.result.payload.body)) {
          bufferedFrames.push(frame);
        }
      }
      if (next.result.nextOffset === offset && !next.result.upToDate) {
        fallback = true;
        break;
      }
      ({ nextOffset: offset, cursor, upToDate } = next.result);
    }
    if (!fallback) {
      for (let i = 0; i < bufferedFrames.length; i += 1) {
        if (i > 0 && slice.shouldYield()) {
          await slice.yieldNow();
          check();
        }
        state.doc.import(bufferedFrames[i]!);
      }
      state.syncedOffset = offset;
      state.syncedCursor = cursor;
      if (bufferedFrames.length > 0) scheduleEmit(state, state.status);
      return { doc: state.doc, owned: false };
    }
  }
  const remote = new LoroDoc();
  try {
    check();
    const initial = await state.client.bootstrap({ signal });
    check();
    if (!initial.ok) throw new Error(initial.result.code);
    slice.reset();
    let size = 0;
    let hasImported = false;
    const consume = async (bytes: Uint8Array, snapshot = false) => {
      size += bytes.length;
      if (size > 32 * 1024 * 1024) throw new Error('session_limit');
      if (snapshot) {
        if (hasImported && slice.shouldYield()) {
          await slice.yieldNow();
          check();
        }
        remote.import(unpack(bytes));
        hasImported = true;
      } else {
        for (const frame of decodeFrames(bytes)) {
          if (hasImported && slice.shouldYield()) {
            await slice.yieldNow();
            check();
          }
          remote.import(frame);
          hasImported = true;
        }
      }
    };
    const data = initial.result;
    if (data.snapshotOffset !== '-1' && data.snapshot) {
      const done = consume(data.snapshot.body, true);
      await done;
    }
    for (const part of data.updates) await consume(part.body);
    let { nextOffset: offset, cursor, upToDate } = data;
    for (let pages = 0; !upToDate; pages++) {
      if (pages >= 100) throw new Error('session_limit');
      const next = await state.client.readOnce({ offset, cursor, signal });
      check();
      if (!next.ok) throw new Error(next.result.code);
      if (next.result.closed) throw new Error('stream_closed');
      if (next.result.payload) await consume(next.result.payload.body);
      if (next.result.nextOffset === offset && !next.result.upToDate)
        throw new Error('stalled_cursor');
      ({ nextOffset: offset, cursor, upToDate } = next.result);
    }
    return { doc: remote, owned: true };
  } catch (error) {
    remote.free();
    throw error;
  }
}

function mergeConfirmedRemote(state: SessionState, remote: LoroDoc) {
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  if (remote === state.doc) return;
  const delta = remote.export({ mode: 'update', from: state.doc.version() });
  if (delta.length) {
    state.doc.import(delta);
    scheduleEmit(state, state.status);
  }
}

/**
 * Terminal user-turn statuses treated as already settled during pending-input recovery.
 * Native transcript handoff (`SessionTranscriptFacts.settledUserStatuses`) additionally
 * includes `'seen'` and `'processing'` once the live stream has acknowledged execution.
 */
const SETTLED_USER_TURN_STATUSES = new Set([
  'handled',
  'failed',
  'canceled',
  'completed',
  'done',
  'delivery_unknown',
]);

/** A pending_apply row proves the intent reached history, not that ACP applied it.
 * Do not use chronology, a later pointer or an unrelated reply to settle a Steer.
 * Execution owns the operation ledger and any ordinary fallback activation. */
function inspectSteer(
  state: SessionState,
  entry: Record<string, any> | undefined,
  inputId: string,
  meta: PendingInputRecoveryTarget,
  requestedTarget: string | undefined,
  controls: LoroDoc = state.doc,
): RetryPendingInputResult | undefined {
  const operationId = 'steer:' + inputId;
  const raw = meta.steerOperationLedger?.[operationId];
  const status = meta.steerTurnStatuses?.[inputId];
  const receipt = state.steerReceipts?.get(inputId);
  const link = controls.getMap('lodySteerLinks').get(inputId);
  const linked =
    readField(link, 'mode') === 'interrupt' ||
    entry?.inputConfig?._lodySteerMode === 'interrupt'
      ? undefined
      : (readString(readField(link, 'targetId')) ??
        entry?.inputConfig?._lodySteerTarget);
  const target = requestedTarget || linked || receipt?.targetId;
  if (entry?.status === 'delivery_unknown') return { state: 'steer_unknown' };
  if (entry && SETTLED_USER_TURN_STATUSES.has(entry.status)) return undefined;
  if (linked && target !== linked) return { state: 'steer_unknown' };
  if (entry && entry.status !== 'pending_apply') {
    if (entry.inputConfig?._lodyDeliveryKind === 'steer') {
      return {
        state:
          entry.status === 'processing' ? 'steer_applied' : 'steer_unknown',
      };
    }
    if ((raw !== undefined || status !== undefined) && !linked && !receipt) {
      // Execution metadata can arrive before a separate control stream.
      // Retain exact Steer ownership until the operation can be classified.
      return { state: 'steer_unknown' };
    }
    if ((linked || receipt) && ['pending', 'seen'].includes(entry.status)) {
      return { state: 'steer_waiting' };
    }
    return undefined;
  }
  // Execution metadata and history replicate independently. Evidence of a
  // submitted operation must not become permission to send the same ID again
  // merely because that history read is empty.
  if (
    !entry &&
    !linked &&
    !receipt &&
    raw === undefined &&
    status === undefined
  )
    return undefined;
  if (raw !== undefined) {
    const operation = raw as Record<string, unknown>;
    if (
      !target ||
      !operation ||
      operation.operationId !== operationId ||
      operation.userTurnId !== inputId ||
      operation.expectedTurnId !== target
    ) {
      return { state: 'steer_unknown' };
    }
    if (operation.phase === 'settled' || operation.phase === 'submitted') {
      if (operation.delivery === 'applied') return { state: 'steer_applied' };
      if (
        operation.delivery === 'not_applied' ||
        (operation.phase === 'settled' &&
          operation.delivery === 'not_submitted')
      ) {
        return {
          state:
            operation.cancellationPolicy === 'promote' &&
            (status === 'pending' || operation.status === 'pending')
              ? 'steer_waiting'
              : 'steer_rejected',
        };
      }
      if (operation.phase === 'settled' && operation.delivery === 'unknown')
        return { state: 'steer_unknown' };
    }
  } else {
    // Older daemons can publish the exact-input status without a ledger.
    if (receipt && receipt.targetId !== target)
      return { state: 'steer_unknown' };
    if (status === 'handled') return { state: 'steer_applied' };
    if (status === 'pending') return { state: 'steer_waiting' };
    if (status === 'delivery_unknown') return { state: 'steer_unknown' };
  }
  if (receipt && receipt.targetId === target) {
    switch (receipt.state) {
      case 'accepted':
        return { state: 'steer_applied' };
      case 'waiting':
        return { state: 'steer_waiting' };
      case 'rejected':
        return { state: 'steer_rejected' };
      case 'confirming':
        return { state: 'steer_confirming' };
      case 'unknown':
        break;
    }
  }
  return { state: 'steer_unknown' };
}

function canRepairHandoff(state: SessionState, machineId: string) {
  if (
    !targetIsCurrent(state) ||
    !sessionControlsReady(state) ||
    e2eeHaltCodeForWorkspace(state.workspace)
  )
    return false;
  if (state.target?.backend === 'roost') {
    const target = currentRoostTarget(state);
    if (
      !target ||
      target.machineId !== machineId ||
      target.isArchived ||
      target.protocolSupported === false ||
      isLocallyReadOnlyRoost(state)
    )
      return false;
    return (
      target.e2eeRoostSupported !== false ||
      !(
        target.encrypted ||
        getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace)
      )
    );
  }
  const session = getE2eeRpcSession();
  return (
    !session?.isWorkspaceEncrypted(state.workspace) ||
    session.canWriteWorkspace(state.workspace)
  );
}

// The metadata writer may run well after an authoritative read. Revalidate
// the scope and queue membership inside the serialized Flock write.
async function recoverQueueMarker(
  state: SessionState,
  inputId: string,
  mode: RecoveryMode,
  check: () => PendingInputRecoveryTarget,
) {
  if (mode === 'inspect') return;
  const { machineId } = check();
  if (mode === 'retry') await state.markDispatch(state.id, inputId, true);
  else {
    const eligible = () =>
      !check().missingHistory &&
      canRepairHandoff(state, machineId) &&
      queueHasTurnId(state.doc, inputId) &&
      !historyHasEntryId(state, inputId);
    if (!eligible()) throw new Error('steer_recovery_superseded');
    await state.markDispatch(state.id, inputId, true, { machineId, eligible });
  }
  check();
  state.uncertainIds.delete(inputId);
}

// Roost stores compacted history items rather than a verbatim copy of mq.
// Recreate the expected persisted shape without writing anything. An edit,
// replacement, mismatched author or different operation never authorizes dequeue.
function queueMatchesHistory(
  item: Record<string, any>,
  turn: Record<string, any>,
  guide: boolean,
) {
  if (
    item.isEditing ||
    !item.acpSessionConfig ||
    !Array.isArray(turn.items) ||
    !turn.inputConfig ||
    turn.role !== 'user'
  )
    return false;
  if (
    (!item.paused || guide) &&
    (item.userId !== turn.userId || item.timestamp !== turn.timestamp)
  )
    return false;
  const config = { ...item.acpSessionConfig };
  delete config._lodyDeliveryKind;
  delete config.e2eeIntent;
  if (!guide) {
    delete config._lodySteerTarget;
    delete config._lodySteerMode;
  }
  const prepared = buildPendingUserHistoryEntry({
    userId: turn.userId,
    timestamp: turn.timestamp,
    inputConfig: config,
    inputBlocks: config.inputBlocks ?? [
      { type: 'text', text: guide ? item.task : (config.prompt ?? item.task) },
    ],
    status: guide ? 'pending_apply' : 'pending',
  });
  if (!prepared) return false;
  const expected = parseHistoryWrite(HistoryEntryWriteSchema, {
    ...prepared,
    id: turn.id,
  }) as Record<string, any>;
  const actual = { ...turn.inputConfig };
  if (guide) delete actual._lodyDeliveryKind;
  return (
    canonicalJson(expected.items) === canonicalJson(turn.items) &&
    canonicalJson(expected.inputConfig) === canonicalJson(actual)
  );
}

// A queue transfer can be interrupted before the receipt, between the two
// Roost writes or after the dequeue. Never use a watermark to decide which.
// Return undefined only when it is safe to classify an existing history row.
async function reconcileQueueSource(
  state: SessionState,
  source: QueueSource,
  inputId: string,
  steerTarget: string | undefined,
  controls: LoroDoc,
  entry: Record<string, any> | undefined,
  readOnly: boolean,
  check: () => PendingInputRecoveryTarget,
): Promise<RetryPendingInputResult | undefined> {
  const guide = Boolean(steerTarget);
  const pending = { state: 'pending' } as const;
  const meta = check();
  if (hostRevision(source.queueSourceCid)) {
    if (meta.missingHistory) return pending;
    mergeConfirmedRemote(state, controls);
    return inspectHostHandoff(controls, source, inputId, steerTarget, entry, {
      userId: meta.userId,
      machineId: meta.machineId,
      workspaceId: state.workspace,
      sessionId: state.id,
    });
  }
  const origin = findQueueSource(controls, source, inputId, guide);
  if (meta.missingHistory || origin === 'changed') return pending;
  if (
    (entry &&
      (entry.id !== inputId ||
        entry.role !== 'user' ||
        entry.userId !== meta.userId)) ||
    (origin && origin.raw.userId !== meta.userId)
  )
    throw new Error('input_owner_changed');
  const linkOf = (doc: LoroDoc) => doc.getMap('lodySteerLinks').get(inputId);
  const matchesControl = (doc: LoroDoc) => {
    const link = linkOf(doc);
    return (
      readField(doc.getMap('humanInputReceipts').get(inputId), 'userId') ===
        meta.userId &&
      (guide
        ? readField(link, 'mode') === 'native' &&
          readField(link, 'targetId') === steerTarget
        : !link)
    );
  };
  const operationId = 'steer:' + inputId;
  const conflictsWithOperation = () => {
    const current = check();
    const operation = current.steerOperationLedger?.[operationId];
    if (!guide || !entry)
      return (
        operation !== undefined ||
        current.steerTurnStatuses?.[inputId] !== undefined
      );
    return (
      operation !== undefined &&
      (readField(operation, 'operationId') !== operationId ||
        readField(operation, 'userTurnId') !== inputId ||
        readField(operation, 'expectedTurnId') !== steerTarget)
    );
  };
  if (conflictsWithOperation()) return pending;
  if (!entry) {
    // A control receipt or target link alone can precede the local Roost
    // history commit. No history, no permission to submit a Steer on reopen.
    if (!origin) return pending;
    const known = state.steerReceipts?.get(inputId);
    if (
      known &&
      (known.state !== 'unknown' || !state.uncertainIds.has(inputId))
    )
      return pending;
    mergeConfirmedRemote(state, controls);
    const live = findQueueSource(state.doc, source, inputId, guide);
    if (!live || live === 'changed' || live.revision !== origin.revision)
      return pending;
    if (!readOnly) {
      state.uncertainIds.delete(inputId);
      state.uncertainIds.delete(source.queueSourceId);
      state.steerReceipts?.delete(inputId);
    }
    return { state: 'queued' };
  }
  if (guide) {
    const link = linkOf(controls);
    if (
      link &&
      (readField(link, 'targetId') !== steerTarget ||
        readField(link, 'mode') !== 'native')
    )
      return pending;
  } else if (
    entry.status === 'pending_apply' ||
    entry.inputConfig?._lodyDeliveryKind === 'steer' ||
    linkOf(controls) ||
    !matchesControl(controls)
  )
    return pending;
  mergeConfirmedRemote(state, controls);
  if (origin) {
    if (
      readOnly ||
      state.target?.backend !== 'roost' ||
      !matchesControl(controls) ||
      // An edit without any history is still the user's queue item. Once a
      // turn exists, only the exact snapshot that produced it may be retired.
      (source.queueSourceRevision
        ? source.queueSourceRevision !== origin.revision
        : origin.raw.task !==
          queueTaskPreview(
            origin.raw.acpSessionConfig?.prompt ?? '',
            origin.raw.acpSessionConfig?.inputBlocks ?? [],
          )) ||
      !queueMatchesHistory(origin.raw, entry, guide)
    )
      return pending;
    const result = await appendStagedQueueUpdate(
      state,
      (staged) => {
        const current = check();
        if (
          current.missingHistory ||
          !matchesControl(staged) ||
          !canRepairHandoff(state, current.machineId) ||
          conflictsWithOperation()
        )
          return { changed: false };
        const live = findQueueSource(staged, source, inputId, guide);
        if (!live) return { changed: false, turnId: '__gone__' };
        if (
          live === 'changed' ||
          live.raw.isEditing ||
          live.revision !== origin.revision
        )
          return { changed: false };
        staged.getMovableList('mq').delete(live.index, 1);
        return { changed: true, turnId: inputId };
      },
      { bumpQueueWatermark: false },
    );
    if (result !== 'ok' && result !== 'gone') return pending;
    if (check().missingHistory || conflictsWithOperation()) return pending;
  }
  if (findQueueSource(state.doc, source, inputId, guide)) return pending;
  if (!readOnly) {
    state.uncertainIds.delete(inputId);
    state.uncertainIds.delete(source.queueSourceId);
  }
  if (guide) {
    // Dequeue is transport repair only. Even an exact history hit is
    // insufficient evidence for re-submitting the original operation.
    const result = inspectSteer(
      state,
      entry,
      inputId,
      check(),
      steerTarget,
      controls,
    );
    if (result) return result;
    return {
      state: SETTLED_USER_TURN_STATUSES.has(entry.status)
        ? 'settled'
        : 'steer_unknown',
    };
  }
}

// Only the original owner can rule out a late enqueue RPC. A marker has no
// executable payload, and ordinary pointer repair cannot consume a host offer.
async function inspectQueueOffer(
  state: SessionState,
  doc: LoroDoc,
  inputId: string,
  meta: PendingInputRecoveryTarget,
  readOnly: boolean,
  signal: AbortSignal,
  history?: Record<string, unknown>,
): Promise<RetryPendingInputResult | undefined> {
  if (
    !history &&
    !hasHostOffer(doc, inputId) &&
    !hasHostOffer(state.doc, inputId)
  )
    return;
  const pending = { state: 'pending' } as const;
  const marker = doc.getMap('inputQueueOffers').get(inputId) as
    Record<string, unknown> | undefined;
  if (
    !marker ||
    marker.userId !== meta.userId ||
    marker.machineId !== meta.machineId ||
    marker.workspaceId !== state.workspace ||
    marker.sessionId !== state.id ||
    marker.backend !== (state.target?.backend ?? meta.historyBackend ?? 'loro')
  )
    return pending;
  const revisionId = enqueueRevision(doc, inputId);
  if (history) {
    if (
      !revisionId ||
      history.queueRevisionId !== revisionId ||
      history.id !== inputId ||
      history.role !== 'user' ||
      history.userId !== meta.userId ||
      inputEvidence(doc, inputId, revisionId)?.inputResult !== 'settled'
    )
      return pending;
    mergeConfirmedRemote(state, doc);
    return { state: 'settled', revisionId };
  }
  const row = hostQueue(doc).find((item) => item.userTurnId === inputId);
  if (row) {
    if (
      !revisionId ||
      row.$cid !== revisionId ||
      row.claim ||
      doc.getMap('inputQueueHeads').get(inputId) !== 'enqueue:' + inputId ||
      row.machineId !== meta.machineId ||
      row.userId !== meta.userId ||
      row.sessionId !== state.id ||
      row.workspaceId !== state.workspace
    )
      return pending;
    mergeConfirmedRemote(state, doc);
    return { state: 'queued', revisionId };
  }
  const host = meta.queueHost;
  if (
    readOnly ||
    !host?.current() ||
    host.machineId !== meta.machineId ||
    host.userId !== meta.userId
  )
    return pending;
  const result = await queueOperation(
    state,
    host,
    { action: 'resolveEnqueue', inputId },
    'resolve:' + inputId,
    signal,
  );
  // The owner has fenced this ID. A user retry must receive a fresh one.
  return result.state === 'accepted' && result.outcome === 'not_saved'
    ? { state: 'terminal' }
    : pending;
}

async function recoverRoostInput(
  state: SessionState,
  inputId: string,
  resolve: () => PendingInputRecoveryTarget,
  cancelled: AbortSignal,
  mode: RecoveryMode,
  steerTarget?: string,
  source?: QueueSource,
  index?: Pick<
    ReturnType<typeof acquireMobileRoostReplica>['replica'],
    'lookupUserTurnById' | 'compareIndexedTurnOrder' | 'waitForUploadAck'
  >,
): Promise<RetryPendingInputResult> {
  const readOnly = mode === 'inspect';
  const target = resolve();
  if (target.missingHistory) {
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  const signal = AbortSignal.any([
    state.controller.signal,
    cancelled,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = () => {
    signal.throwIfAborted();
    if (!recoveryCurrent(state)) throw new Error('workspace_changed');
    const current = resolve();
    if (
      current.machineId !== target.machineId ||
      current.userId !== target.userId ||
      (current.historyBackend !== undefined &&
        current.historyBackend !==
          (state.target?.backend ?? target.historyBackend))
    )
      throw new Error('workspace_changed');
    return current;
  };
  check();
  if (!index && !state.roostReader) throw new Error('session_not_ready');
  const lookupInput = async () => {
    if (!index) return state.roostReader!.lookupUserTurnById(inputId);
    const lookup = await index.lookupUserTurnById(inputId, {
      indexedOnly: true,
    });
    // A restart loses the in-memory uploader, but its durable batch remains.
    // Only resume that batch for an exact local match. Never recreate the turn.
    if (
      lookup.status !== 'pending_upload' ||
      readOnly ||
      state.pendingRoostDispatches?.has(inputId) ||
      check().missingHistory
    )
      return lookup;
    const { turn } = lookup;
    if (
      turn.role !== 'user' ||
      turn.id !== inputId ||
      turn.userId !== target.userId
    )
      throw new Error('input_owner_changed');
    const uploaded = await index.waitForUploadAck(
      ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS,
      signal,
      { resumeWriteBlocked: true },
    );
    if (!uploaded || check().missingHistory) return lookup;
    const updated = await index.lookupUserTurnById(inputId, {
      indexedOnly: true,
    });
    return updated.status === 'confirmed' ? updated : lookup;
  };
  const repairRoostDispatchPointer = async (): Promise<
    'repaired' | 'pending' | 'terminal'
  > => {
    let current = check();
    if (current.missingHistory) return 'terminal';
    if (current.latestUserMsgId === inputId) return 'repaired';
    // A local upload that is still draining owns its dispatch. The native
    // Outbox may inspect it concurrently, but must not publish a second pointer.
    if (state.pendingRoostDispatches?.has(inputId)) {
      if (!state.drainingRoostDispatches)
        void drainPendingRoostDispatches(state);
      return 'pending';
    }
    for (let attempt = 0; attempt < 3; attempt += 1) {
      const observedLatest = current.latestUserMsgId;
      let order: 'newer' | 'older' | 'unknown' = 'older';
      if (observedLatest) {
        let rawOrder = await raceWithAbort(
          signal,
          (index
            ? index.compareIndexedTurnOrder(observedLatest, inputId)
            : state.roostReader!.compareTurnOrder(observedLatest, inputId)
          ).catch(() => null),
        );
        current = check();
        if (current.missingHistory) return 'terminal';
        if (current.latestUserMsgId === inputId) return 'repaired';
        if (current.latestUserMsgId !== observedLatest) continue;
        if (rawOrder === null) {
          // A cold read cannot backfill or infer order from an index miss.
          if (index) return 'pending';
          // :meta can arrive before :sh: syncs another device's newer turn; forward-sync it before deciding.
          const pointerLookup = await raceWithAbort(
            signal,
            state
              .roostReader!.lookupUserTurnById(observedLatest)
              .catch(() => null),
          );
          current = check();
          if (current.missingHistory) return 'terminal';
          if (current.latestUserMsgId === inputId) return 'repaired';
          if (current.latestUserMsgId !== observedLatest) continue;
          if (pointerLookup?.status === 'pending_upload') {
            order = 'newer';
          } else if (pointerLookup?.status === 'confirmed') {
            rawOrder = await raceWithAbort(
              signal,
              state
                .roostReader!.compareTurnOrder(observedLatest, inputId)
                .catch(() => null),
            );
            current = check();
            if (current.missingHistory) return 'terminal';
            if (current.latestUserMsgId === inputId) return 'repaired';
            if (current.latestUserMsgId !== observedLatest) continue;
            if (rawOrder === null) order = 'unknown';
            else order = rawOrder > 0 ? 'newer' : 'older';
          } else if (pointerLookup === null || mode === 'repair') {
            // A pointer can arrive before another device's history upload.
            order = 'unknown';
          } else {
            const localNewer = await raceWithAbort(
              signal,
              isNewerRoostPointer(state, observedLatest, inputId),
            );
            current = check();
            if (current.missingHistory) return 'terminal';
            if (current.latestUserMsgId === inputId) return 'repaired';
            if (current.latestUserMsgId !== observedLatest) continue;
            order = localNewer ? 'newer' : 'older';
          }
        } else {
          order = rawOrder > 0 ? 'newer' : 'older';
        }
      }
      if (order === 'newer') return 'repaired';
      if (order === 'unknown') return 'pending';
      if (mode === 'repair' && !canRepairHandoff(state, target.machineId))
        return 'pending';
      const write =
        mode === 'repair'
          ? state.markDispatch(state.id, inputId, false, {
              machineId: target.machineId,
              eligible: (latest) =>
                !check().missingHistory &&
                latest === observedLatest &&
                canRepairHandoff(state, target.machineId),
            })
          : state.markDispatch(state.id, inputId);
      await raceWithAbort(signal, write);
      check();
      return 'repaired';
    }
    return 'pending';
  };
  const classifyLookup = async (
    lookup: Awaited<ReturnType<typeof lookupInput>>,
  ): Promise<RetryPendingInputResult | undefined> => {
    if (lookup.status === 'pending_upload') {
      return { state: 'pending' };
    }
    if (lookup.status !== 'confirmed') return undefined;
    const turn = lookup.turn as Record<string, any>;
    if (
      (index && (turn.role !== 'user' || turn.id !== inputId)) ||
      (turn.userId && turn.userId !== target.userId)
    )
      throw new Error('input_owner_changed');
    // This is also the last lookup after an empty control read. A host
    // version that arrived in that gap needs a fresh control inspection.
    if (hostRevision(turn.queueRevisionId)) return { state: 'pending' };
    const steer = inspectSteer(state, turn, inputId, check(), steerTarget);
    if (steer) return steer;
    let settled = SETTLED_USER_TURN_STATUSES.has(turn.status);
    if (!settled) {
      const knownHistory = (state.roostWindow?.turns ??
        state.roostMetadata ??
        []) as Record<string, any>[];
      const userIndices = new Map<string, number>();
      for (let i = 0; i < knownHistory.length; i += 1) {
        const item = knownHistory[i];
        if (item?.role === 'user' && typeof item.id === 'string' && item.id) {
          userIndices.set(item.id, i);
        }
      }
      const inputIndex = userIndices.get(inputId);
      let precedingUserId = '';
      let precedingUserIndex = -1;
      const asyncAnchors: string[] = [];
      for (let i = 0; i < knownHistory.length; i += 1) {
        const item = knownHistory[i];
        if (item?.role === 'user') {
          precedingUserId = typeof item.id === 'string' ? item.id : '';
          precedingUserIndex = precedingUserId ? i : -1;
        } else if (item?.role === 'assistant') {
          const explicitTarget =
            typeof item.userTurnId === 'string' && item.userTurnId
              ? item.userTurnId
              : undefined;
          if (explicitTarget) {
            if (explicitTarget === inputId) {
              settled = true;
              break;
            }
            const targetIdx = userIndices.get(explicitTarget);
            if (inputIndex !== undefined) {
              if (targetIdx !== undefined) {
                if (targetIdx > inputIndex) {
                  settled = true;
                  break;
                }
                // Explicit reply to an older turn (e.g. out-of-order A -> B -> reply(A)) never settles B.
                continue;
              }
              asyncAnchors.push(explicitTarget);
            } else {
              asyncAnchors.push(explicitTarget);
            }
          } else {
            if (precedingUserId === inputId) {
              settled = true;
              break;
            }
            if (inputIndex !== undefined) {
              if (precedingUserIndex > inputIndex) {
                settled = true;
                break;
              }
            } else {
              const anchor =
                precedingUserId ||
                (typeof item.id === 'string' && item.id ? item.id : '');
              if (anchor) asyncAnchors.push(anchor);
            }
          }
        }
      }
      if (!index && !settled && asyncAnchors.length > 0 && state.roostReader) {
        const seenAnchors = new Set<string>();
        for (let i = asyncAnchors.length - 1; i >= 0; i -= 1) {
          const anchor = asyncAnchors[i]!;
          if (seenAnchors.has(anchor)) continue;
          seenAnchors.add(anchor);
          const order = await raceWithAbort(
            signal,
            state.roostReader
              .compareTurnOrder(anchor, inputId)
              .catch(() => null),
          );
          const fresh = check();
          if (fresh.missingHistory) {
            state.pendingRoostDispatches?.delete(inputId);
            state.uncertainIds.delete(inputId);
            return { state: 'terminal' };
          }
          if (order !== null && order > 0) {
            settled = true;
            break;
          }
        }
      }
    }
    if (settled) {
      state.pendingRoostDispatches?.delete(inputId);
      state.uncertainIds.delete(inputId);
      return { state: 'settled' };
    }
    if (!readOnly && ['pending', 'seen'].includes(turn.status)) {
      const outcome = await repairRoostDispatchPointer();
      if (outcome === 'terminal') {
        state.pendingRoostDispatches?.delete(inputId);
        state.uncertainIds.delete(inputId);
        return { state: 'terminal' };
      }
      if (outcome === 'pending') {
        return { state: 'pending' };
      }
    }
    if (!readOnly) {
      state.pendingRoostDispatches?.delete(inputId);
      state.uncertainIds.delete(inputId);
    }
    return { state: 'accepted' };
  };
  if (source) {
    const releaseDoc = holdDoc(state);
    try {
      const { doc: remote, owned } = await syncRemoteSessionDoc(
        state,
        signal,
        check,
      );
      try {
        check();
        const lookup = await raceWithAbort(signal, lookupInput());
        check();
        if (
          lookup.status === 'pending_upload' ||
          (index && lookup.status !== 'confirmed')
        )
          return { state: 'pending' };
        const result = await reconcileQueueSource(
          state,
          source,
          inputId,
          steerTarget,
          remote,
          lookup.status === 'confirmed' ? lookup.turn : undefined,
          readOnly,
          check,
        );
        if (result) return result;
        check();
        return (await classifyLookup(lookup)) ?? { state: 'pending' };
      } finally {
        if (owned) remote.free();
      }
    } finally {
      releaseDoc();
    }
  }
  const initialLookup = await raceWithAbort(signal, lookupInput());
  const currentAfterRead = check();
  if (currentAfterRead.missingHistory) {
    state.pendingRoostDispatches?.delete(inputId);
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  // A versioned Roost turn can precede its control stream. Never
  // settle a lost enqueue from that history row or a later reply alone.
  const versioned =
    initialLookup.status === 'confirmed' &&
    hostRevision(initialLookup.turn.queueRevisionId)
      ? initialLookup.turn
      : undefined;
  if (!versioned) {
    const initialOutcome = await classifyLookup(initialLookup);
    if (initialOutcome) return initialOutcome;
  }
  // Check control stream mq for queued Roost sends before declaring not_saved.
  const releaseDoc = holdDoc(state);
  try {
    const { doc: remote, owned } = await syncRemoteSessionDoc(
      state,
      signal,
      () => {
        check();
      },
    );
    try {
      const currentAfterSync = check();
      if (currentAfterSync.missingHistory) {
        state.pendingRoostDispatches?.delete(inputId);
        state.uncertainIds.delete(inputId);
        return { state: 'terminal' };
      }
      const offer = await inspectQueueOffer(
        state,
        remote,
        inputId,
        currentAfterSync,
        readOnly,
        signal,
        versioned,
      );
      check();
      if (offer) return offer;
      const mq = remote.getMovableList('mq').toJSON() as Record<string, any>[];
      const queuedItem = mq.find(
        (item) =>
          item.userTurnId === inputId ||
          item.id === inputId ||
          item.cid === inputId,
      );
      if (queuedItem) {
        if (queuedItem.userId && queuedItem.userId !== target.userId)
          throw new Error('input_owner_changed');
        const steer = inspectSteer(
          state,
          undefined,
          inputId,
          currentAfterSync,
          steerTarget,
          remote,
        );
        if (steer) return steer;
        mergeConfirmedRemote(state, remote);
        if (!readOnly) {
          await raceWithAbort(
            signal,
            recoverQueueMarker(state, inputId, mode, check),
          );
          check();
          state.pendingRoostDispatches?.delete(inputId);
        }
        return { state: 'queued' };
      }
    } finally {
      if (owned) remote.free();
    }
  } finally {
    releaseDoc();
  }
  // Re-check Roost :sh: after seeing mq empty to close any concurrent daemon mq -> :sh: promotion race.
  const finalLookup = await raceWithAbort(signal, lookupInput());
  const currentAfterFinal = check();
  if (currentAfterFinal.missingHistory) {
    state.pendingRoostDispatches?.delete(inputId);
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  const finalOutcome = await classifyLookup(finalLookup);
  if (finalOutcome) return finalOutcome;
  // An index miss is not proof that the upload failed.
  if (index) return { state: 'pending' };
  const steer = inspectSteer(
    state,
    undefined,
    inputId,
    currentAfterFinal,
    steerTarget,
  );
  if (steer) return steer;
  state.pendingRoostDispatches?.delete(inputId);
  state.uncertainIds.delete(inputId);
  return { state: 'not_saved' };
}

/** Reconcile an explicit user request; never replay the original history write. */
async function recoverLoroInput(
  state: SessionState,
  inputId: string,
  resolve: () => PendingInputRecoveryTarget,
  cancelled: AbortSignal,
  mode: RecoveryMode,
  steerTarget?: string,
  source?: QueueSource,
): Promise<RetryPendingInputResult> {
  const readOnly = mode === 'inspect';
  const target = resolve();
  if (target.missingHistory) {
    state.uncertainIds.delete(inputId);
    return { state: 'terminal' };
  }
  const syncSignal = AbortSignal.any([
    state.controller.signal,
    cancelled,
    AbortSignal.timeout(RECOVER_SYNC_TIMEOUT_MS),
  ]);
  const check = (signal: AbortSignal) => {
    signal.throwIfAborted();
    if (!recoveryCurrent(state)) throw new Error('workspace_changed');
    const current = resolve();
    if (
      current.machineId !== target.machineId ||
      current.userId !== target.userId ||
      (current.historyBackend !== undefined &&
        current.historyBackend !==
          (state.target?.backend ?? target.historyBackend))
    )
      throw new Error('workspace_changed');
    return current;
  };
  const releaseDoc = holdDoc(state);
  try {
    const { doc: remote, owned } = await syncRemoteSessionDoc(
      state,
      syncSignal,
      () => {
        check(syncSignal);
      },
    );
    try {
      const latestMeta = check(syncSignal);
      if (latestMeta.missingHistory) {
        state.uncertainIds.delete(inputId);
        return { state: 'terminal' };
      }
      const remoteHistory = remote.getList('history');
      const latest = latestMeta.latestUserMsgId;
      let entryIndex = -1;
      let latestIndex = -1;
      const userIndexById = new Map<string, number>();
      for (let i = 0; i < remoteHistory.length; i += 1) {
        const raw = remoteHistory.get(i);
        if (readString(readField(raw, 'role')) !== 'user') continue;
        const rowId = readString(readField(raw, 'id'));
        if (rowId) userIndexById.set(rowId, i);
        if (rowId === inputId) entryIndex = i;
        if (latest && rowId === latest) latestIndex = i;
      }
      let hasAssistantReply = false;
      for (let i = 0; i < remoteHistory.length; i += 1) {
        const raw = remoteHistory.get(i);
        if (readString(readField(raw, 'role')) !== 'assistant') continue;
        const explicitTarget = readString(readField(raw, 'userTurnId'));
        if (explicitTarget) {
          if (explicitTarget === inputId) {
            hasAssistantReply = true;
            break;
          }
          const targetIdx = userIndexById.get(explicitTarget);
          if (
            entryIndex >= 0 &&
            targetIdx !== undefined &&
            targetIdx > entryIndex
          ) {
            hasAssistantReply = true;
            break;
          }
        } else if (entryIndex >= 0 && i > entryIndex) {
          hasAssistantReply = true;
          break;
        }
      }
      const rawEntry =
        entryIndex >= 0 ? remoteHistory.get(entryIndex) : undefined;
      let entry: Record<string, any> | undefined;
      if (rawEntry instanceof LoroMap) {
        entry = rawEntry.toJSON() as Record<string, any>;
      } else if (rawEntry && typeof rawEntry === 'object') {
        entry = rawEntry as Record<string, any>;
      }
      const mq = remote.getMovableList('mq').toJSON() as Record<string, any>[];
      const queuedItem = mq.find(
        (item) =>
          item.userTurnId === inputId ||
          item.id === inputId ||
          item.cid === inputId,
      );
      if (source) {
        const result = await reconcileQueueSource(
          state,
          source,
          inputId,
          steerTarget,
          remote,
          entry,
          readOnly,
          () => check(syncSignal),
        );
        if (result) return result;
      }
      if (!entry || hostRevision(entry.queueRevisionId)) {
        const offer = await inspectQueueOffer(
          state,
          remote,
          inputId,
          latestMeta,
          readOnly,
          syncSignal,
          entry,
        );
        check(syncSignal);
        if (offer) return offer;
      }
      if (!entry) {
        if (queuedItem?.userId && queuedItem.userId !== target.userId)
          throw new Error('input_owner_changed');
        const steer = inspectSteer(
          state,
          undefined,
          inputId,
          latestMeta,
          steerTarget,
          remote,
        );
        if (steer) return steer;
      }
      if (!entry && !queuedItem) {
        // Authoritative upToDate server read proved the original write never landed.
        state.uncertainIds.delete(inputId);
        return { state: 'not_saved' };
      }
      if (!entry && queuedItem) {
        mergeConfirmedRemote(state, remote);
        await recoverQueueMarker(state, inputId, mode, () => check(syncSignal));
        return { state: 'queued' };
      }
      if (entry!.userId !== target.userId)
        throw new Error('input_owner_changed');
      mergeConfirmedRemote(state, remote);
      const steer = inspectSteer(
        state,
        entry!,
        inputId,
        latestMeta,
        steerTarget,
        remote,
      );
      if (steer) return steer;
      if (SETTLED_USER_TURN_STATUSES.has(entry!.status) || hasAssistantReply) {
        state.uncertainIds.delete(inputId);
        return { state: 'settled' };
      }
      if (entry!.status === 'processing') {
        state.uncertainIds.delete(inputId);
        return { state: 'accepted' };
      }
      if (queuedItem) {
        await recoverQueueMarker(state, inputId, mode, () => check(syncSignal));
        return { state: 'queued' };
      }
      if (readOnly || hostRevision(entry!.queueRevisionId)) {
        // Post-handoff read-only inspection never mutates latestUserMsgId, uncertainIds, or dispatch-turn RPC.
        return { state: 'accepted' };
      }
      if (
        !['pending', 'seen'].includes(entry!.status) ||
        entry!.inputConfig?._lodyDeliveryKind === 'steer'
      )
        throw new Error('input_not_recoverable');
      if (!entry!.inputConfig || typeof entry!.timestamp !== 'string')
        throw new Error('input_not_recoverable');
      // A current or newer durable pointer has already handed this input
      // to execution. Reopening the same bubble must not accelerate it again.
      if (latest === inputId || latestIndex > entryIndex) {
        state.uncertainIds.delete(inputId);
        return { state: 'accepted' };
      }
      if (latest && latestIndex < 0) return { state: 'pending' };
      if (mode === 'repair' && !canRepairHandoff(state, target.machineId))
        return { state: 'pending' };
      let pointerReady = false;
      let markError: unknown;
      try {
        await state.markDispatch(state.id, inputId, false, {
          machineId: target.machineId,
          eligible: (pointer) =>
            !check(syncSignal).missingHistory &&
            pointer === latest &&
            (mode !== 'repair' || canRepairHandoff(state, target.machineId)),
        });
        pointerReady = true;
      } catch (error) {
        if (
          mode === 'repair' ||
          (error instanceof Error &&
            error.message === 'steer_recovery_superseded')
        )
          throw error;
        markError = error;
      }
      if (mode === 'repair' || state.rpcDeliveredTurns?.has(inputId)) {
        check(syncSignal);
        state.uncertainIds.delete(inputId);
        return { state: 'accepted' };
      }
      const rpcSignal = AbortSignal.any([
        state.controller.signal,
        cancelled,
        AbortSignal.timeout(RECOVER_RPC_TIMEOUT_MS),
      ]);
      const currentBeforeRpc = check(rpcSignal);
      if (currentBeforeRpc.missingHistory) {
        state.uncertainIds.delete(inputId);
        return { state: 'terminal' };
      }
      if (
        currentBeforeRpc.latestUserMsgId !== latest &&
        currentBeforeRpc.latestUserMsgId !== inputId
      )
        return { state: 'pending' };
      try {
        const reply = await raceWithAbort(
          rpcSignal,
          machineRpc(
            state.workspace,
            target.machineId,
            'session/dispatch-turn',
            {
              sessionId: state.id,
              userTurnId: inputId,
              userId: target.userId,
              timestamp: entry!.timestamp,
              inputConfig: entry!.inputConfig,
            },
            async () => {
              check(rpcSignal);
              const grant = await sessionGrant(state);
              check(rpcSignal);
              return grant;
            },
            rpcSignal,
            undefined,
            RECOVER_RPC_TIMEOUT_MS,
          ),
        );
        check(rpcSignal);
        const result = reply.result as
          { accepted?: boolean; disposition?: string } | undefined;
        if (result?.accepted) {
          markRpcDelivered(state, inputId);
          state.uncertainIds.delete(inputId);
          return {
            state:
              result.disposition === 'already-terminal'
                ? 'settled'
                : 'accepted',
          };
        }
        if (pointerReady) {
          state.uncertainIds.delete(inputId);
          return { state: 'accepted' };
        }
        throw new Error('dispatch_unconfirmed');
      } catch (error) {
        if (
          cancelled.aborted ||
          state.controller.signal.aborted ||
          (error instanceof Error && error.message === 'workspace_changed')
        )
          throw error;
        if (pointerReady) {
          state.uncertainIds.delete(inputId);
          return { state: 'accepted' };
        }
        throw error ?? markError ?? new Error('dispatch_unconfirmed');
      }
    } finally {
      if (owned) remote.free();
    }
  } finally {
    releaseDoc();
  }
}

/** User turns in a Loro transcript's first window and in each older page. */
const HISTORY_PAGE_TURNS = 6;
/** UTF-8 budget per envelope; the iOS host replaces envelopes above 12 MiB with an overflow marker. */
const ENVELOPE_BUDGET_BYTES = 8 * 1024 * 1024;
const entryField = (entry: unknown, key: string) =>
  entry instanceof LoroMap ? entry.get(key) : (entry as any)?.[key];
/** Index of the `turns`-th user entry before `end`, or 0 when fewer exist. */
function pageStart(history: LoroList, end: number, turns: number) {
  let seen = 0;
  for (let i = end - 1; i > 0; i--)
    if (entryField(history.get(i), 'role') === 'user' && ++seen === turns)
      return i;
  return 0;
}
function userTurnsFrom(history: LoroList, start: number) {
  let count = 0;
  for (let i = start; i < history.length; i++)
    if (entryField(history.get(i), 'role') === 'user') count += 1;
  return count;
}
/**
 * Loro sessions keep the whole document locally, but only a window of the
 * transcript crosses to the host. The window starts at a user entry, follows
 * new entries and grows backwards only on an explicit older-history request.
 */
function loroWindowStart(state: SessionState, history: LoroList) {
  if (state.historyAnchor === null) return 0;
  if (state.historyAnchor !== undefined)
    for (let i = history.length - 1; i >= 0; i--)
      if (entryField(history.get(i), 'id') === state.historyAnchor) return i;
  // The previous anchor can disappear on a history replacement.
  state.historyClipped = false;
  const latest = pageStart(history, history.length, HISTORY_PAGE_TURNS);
  const start =
    state.ready &&
    state.resumeHistoryStart !== undefined &&
    state.resumeHistoryStart < latest
      ? pageStart(history, state.resumeHistoryStart + 1, 1)
      : latest;
  const anchor = entryField(history.get(start), 'id');
  // An empty or still-bootstrapping replica must not fix the window at 0.
  if (state.ready && history.length) {
    state.historyAnchor =
      start === 0 ? null : typeof anchor === 'string' ? anchor : undefined;
    state.resumeHistoryStart = undefined;
  }
  return start;
}

function isRoostHistorySuperseded(error: unknown): boolean {
  return (
    error instanceof Error &&
    (error.message === 'history_observation_superseded' ||
      error.message === 'Roost history observation was superseded' ||
      error.message === 'Roost cached page cursor needs rebasing' ||
      error.message === 'Roost history source changed')
  );
}

export async function loadOlderSession(sessionId: string) {
  const state = sessions.get(sessionId);
  if (!state || !targetIsCurrent(state)) throw new Error('session_not_ready');
  if (state.target?.backend !== 'roost') {
    const history = state.doc.getList('history');
    const start = loroWindowStart(state, history);
    if (start === 0 || state.historyClipped) return;
    const next = pageStart(history, start, HISTORY_PAGE_TURNS);
    const anchor = entryField(history.get(next), 'id');
    state.historyAnchor =
      next === 0 ? null : typeof anchor === 'string' ? anchor : null;
    scheduleEmit(state, state.status);
    return;
  }
  if (!state.roostReader || !state.roostWindow?.cursor || state.roostLoading)
    return;
  state.roostLoading = true;
  scheduleEmit(state, state.status);
  try {
    await queueRoostRead(state, async () => {
      if (!state.roostWindow?.cursor) return;
      const next = await state.roostReader!.older(state.roostWindow);
      if (sessions.get(sessionId) !== state || !targetIsCurrent(state)) return;
      installHistory(state, next);
      if (!next.hasMore)
        state.roostMetadata = next.turns.map((turn) => ({ ...turn }));
    });
  } catch (error) {
    // The active reader will refresh the window after a source change.
    if (!isRoostHistorySuperseded(error)) throw error;
  } finally {
    state.roostLoading = false;
    if (sessions.get(sessionId) === state) scheduleEmit(state, state.status);
  }
}
function traceCode(value: unknown) {
  const pattern = /^[a-z][a-z0-9_]{0,47}$/;
  if (typeof value === 'string') return pattern.test(value) ? value : undefined;
  if (!(value instanceof Error)) return undefined;
  if (pattern.test(value.message)) return value.message;
  return value.name
    .toLowerCase()
    .replace(/[^a-z0-9_]/g, '_')
    .slice(0, 48);
}
/**
 * Sends that never move the dispatch pointer (a guide, an edit and resend)
 * still count as sending a message: the runtime clears Later / Settled then.
 * Dispatches report through `markDispatch` instead.
 */
let sendObserver: (sessionId: string) => void = () => {};
export function setSessionSendObserver(observer: typeof sendObserver) {
  sendObserver = observer;
}
let traceSink: (event: SessionTrace) => void = () => {};
export function setSessionTraceSink(sink: typeof traceSink) {
  traceSink = sink;
}
function trace(
  state: SessionState,
  event: SessionTrace['event'],
  fields: Omit<SessionTrace, 'sessionId' | 'event'> = {},
) {
  traceSink({ sessionId: state.id, event, ...fields });
}
async function readAttempt<T>(
  state: SessionState,
  stage: ReadStage,
  read: () => Promise<T>,
) {
  const attempt = { stage, startedAt: Date.now() };
  state.read = attempt;
  try {
    const result = await read();
    const ageMs = Date.now() - attempt.startedAt;
    if (ageMs > readLimit[stage] + stallGrace)
      trace(state, 'slow', { stage, ageMs, attempts: state.readFailures + 1 });
    state.readFailures = 0;
    return result;
  } catch (error) {
    if (!state.controller.signal.aborted) {
      state.readFailures += 1;
      const code = traceCode(error);
      const details = extractDiagnosticErrorFields(error, { code });
      trace(state, 'retry', {
        stage,
        code,
        ageMs: Date.now() - attempt.startedAt,
        attempts: state.readFailures,
        ...details,
      });
    }
    throw error;
  } finally {
    if (state.read === attempt) state.read = undefined;
  }
}
export function traceStalledReads(now = Date.now()) {
  for (const state of sessions.values()) {
    const read = state.read;
    if (!read || read.stalled) continue;
    const ageMs = now - read.startedAt;
    if (ageMs < readLimit[read.stage] + stallGrace) continue;
    read.stalled = true;
    trace(state, 'stalled', { stage: read.stage, ageMs, status: state.status });
  }
}
export function traceSessionResume() {
  const state = active;
  if (!state) return;
  const read = state.read;
  trace(state, 'resume', {
    status: state.status,
    ...(read ? { stage: read.stage, ageMs: Date.now() - read.startedAt } : {}),
  });
}
function signalOf(state: SessionState, status: string) {
  // This runs before coalescing, including on every streamed text delta.
  const finished = state.roostWindow
    ? state.roostWindow.turns.reduce(
        (count, entry) => count + Number(entry.finished === true),
        0,
      )
    : getHistoryIndex(state.doc).finishedCount;
  const awaiting = state.doc.getMap('session').get('awaitingUserSince') != null;
  const live = JSON.stringify(resolveLiveStatus(state) ?? null);
  const historySync = state.historySync;
  const syncSignal = historySync
    ? `${historySync.phase}:${Number(Boolean(historySync.writeBlocked))}:${historySync.httpStatus ?? ''}`
    : '';
  const roostUnsentCount =
    (state.roostUnsentPermissions?.size ?? 0) +
    (state.roostUnsentNotices?.size ?? 0);
  const rpcDeliveredSeq = state.rpcDeliveredSeq ?? 0;
  return `${status}|${awaiting}|${finished}|${sessionControlsReady(state)}|${sessionSendReady(state)}|${live}|${syncSignal}|${roostUnsentCount}|${rpcDeliveredSeq}`;
}
function backgroundStatus(
  state: SessionState,
  reply: { finished?: boolean } | undefined,
) {
  if (state.status === 'offline') return 'failed';
  if (state.status !== 'live') return 'syncing';
  if (!reply) return 'sent';
  if (reply.finished === true) return 'completed';
  if (state.doc.getMap('session').get('awaitingUserSince') != null)
    return 'waiting';
  return 'receiving';
}
function backgroundProgress(state: SessionState) {
  const work = state.backgroundWork;
  if (!work || work.guide) return undefined;
  const reply = historyMetadataRows(state).findLast(
    (entry) => entry.role === 'assistant' && entry.userTurnId === work.turnId,
  );
  const status = backgroundStatus(state, reply);
  if (['completed', 'waiting', 'failed'].includes(status))
    state.backgroundWork = undefined;
  return { id: work.id, state: status } as const;
}
type QuotaProjection = Pick<
  SessionUsage,
  'context' | 'quota' | 'quotaEligible' | 'modelId' | 'modelLabel'
>;
let readUsage: (
  sessionId: string,
  modelId?: string,
) => QuotaProjection = () => ({
  context: null,
  quota: null,
  quotaEligible: false,
});
// A durable initializing flag survives crashes and is never a heartbeat.
let readLiveStatus:
  ((sessionId: string) => LiveSessionStatus | undefined) | undefined;
export function setSessionLiveStatusReader(read: typeof readLiveStatus) {
  readLiveStatus = read;
}
function resolveLiveStatus(state: SessionState): LiveSessionStatus | undefined {
  return readLiveStatus?.(state.id);
}
export function refreshSessionLiveStatus() {
  for (const state of sessions.values()) {
    const serialized = JSON.stringify(resolveLiveStatus(state) ?? null);
    if (serialized !== state.lastLiveStatus) flush(state);
  }
}
export function setSessionUsageReader(read: typeof readUsage) {
  readUsage = read;
}
/** Catalog updates (quota and context occupancy) reuse retained session owners; no new stream or timer. */
export function refreshSessionUsage() {
  for (const state of sessions.values()) {
    const modelId = resolveSessionComposerState({
      history:
        state.target?.backend === 'roost'
          ? state.roostWindow?.turns
          : getHistoryIndex(state.doc).getRows(),
      historyMetadata: state.roostMetadata,
      messageQueue: allQueueItems(state.doc),
      acpRuntimeConfig: state.doc.getMap('acpRuntimeConfig').toJSON(),
    }).composer?.modelId;
    const usage = JSON.stringify(readUsage(state.id, modelId));
    if (usage !== state.lastUsage) flush(state);
  }
}
function flush(state: SessionState) {
  clearTimeout(state.pending);
  state.pending = undefined;
  state.firstQueuedAt = 0;
  if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
  const loro = state.target?.backend !== 'roost';
  const history = state.doc.getList('history');
  let start = loro ? loroWindowStart(state, history) : 0;
  const pendingOutcomes = new Map<string, Record<string, unknown>>(
    [...state.unsent].map(([key, pending]) => [key, pending.outcome]),
  );
  if (state.roostUnsentPermissions) {
    for (const [key, outcome] of state.roostUnsentPermissions) {
      pendingOutcomes.set(key, outcome);
    }
  }
  if (state.roostUnsentNotices) {
    for (const [key, patch] of state.roostUnsentNotices) {
      pendingOutcomes.set(key, patch);
    }
  }
  const interruptingQueueIds = activeInterruptSteerIds(state);
  const project = () =>
    projectSession(
      state.doc,
      state.status,
      state.reason,
      pendingOutcomes,
      state.steerReceipts,
      state.roostWindow?.turns,
      state.roostMetadata,
      start,
      state.rpcDeliveredTurns,
      interruptingQueueIds,
    );
  let snapshot = project();
  // The composer comes from the whole history, so every window shares this catalog usage.
  const quota = readUsage(state.id, snapshot.composer?.modelId);
  state.lastUsage = JSON.stringify(quota);
  const liveStatus = resolveLiveStatus(state);
  state.lastLiveStatus = JSON.stringify(liveStatus ?? null);
  const finish = (next: typeof snapshot) => {
    if (next.usage) next.usage = { ...next.usage, ...quota };
    if (liveStatus) next.liveStatus = liveStatus;
    else delete next.liveStatus;
    if (loro) next.historyHasMore = start > 0 && !state.historyClipped;
    return next;
  };
  snapshot = finish(snapshot);
  if (state.target?.backend === 'roost') {
    snapshot.controlReady = sessionControlsReady(state);
    snapshot.sendReady = sessionSendReady(state);
    snapshot.historyHasMore = state.roostWindow?.hasMore === true;
    snapshot.historyLoading = state.roostLoading === true;
    snapshot.historySync = state.historySync;
    if (state.roostMetadata)
      snapshot.billableTurnCount = billableTurnCount({
        history: state.roostMetadata,
        mq: state.doc.getMovableList('mq').toJSON(),
      });
    else delete snapshot.billableTurnCount;
  }
  let session = loro ? encodeWindow(snapshot) : JSON.stringify(snapshot);
  // Never build a giant candidate string just to measure it. Persist the
  // accepted boundary so the next token cannot reopen the rejected prefix.
  const oversized = session === undefined;
  while (session === undefined) {
    const turns = userTurnsFrom(history, start);
    if (turns <= 1) {
      session = JSON.stringify(snapshot);
      break;
    }
    start = pageStart(history, history.length, Math.ceil(turns / 2));
    if (state.ready) {
      const anchor = entryField(history.get(start), 'id');
      state.historyAnchor = typeof anchor === 'string' ? anchor : undefined;
      state.historyClipped = true;
    }
    snapshot = finish(project());
    session = encodeWindow(snapshot);
  }
  if (oversized) retainProjectedWindow(state.doc, snapshot.entries);
  const roostAnchorId = state.roostWindow?.turns[0]?.id;
  let resumePosition:
    { historyStart: number } | { historyAnchorId: string } | undefined;
  if (
    active === state &&
    snapshot.entries.length > 0 &&
    (state.status === 'live' || snapshot.controlReady)
  ) {
    if (loro) {
      resumePosition = { historyStart: start };
    } else if (roostAnchorId) {
      resumePosition = { historyAnchorId: roostAnchorId };
    }
  }
  state.emit({
    type: active === state ? 'session' : 'sessionCache',
    sessionId: state.id,
    synced: state.status === 'live',
    ...resumePosition,
    backgroundWork: backgroundProgress(state),
    session,
  });
}
// Item summaries are immutable. A delivery/status change can replace the
// surrounding entry without changing a single byte of its item bodies.
const encodedItems = new WeakMap<object, { json: string; bytes: number }>();
function utf8Size(value: string) {
  let bytes = 0;
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 128) bytes++;
    else if (code < 2048) bytes += 2;
    else if (
      code >= 0xd800 &&
      code <= 0xdbff &&
      (value.charCodeAt(i + 1) & 0xfc00) === 0xdc00
    ) {
      bytes += 4;
      i++;
    } else bytes += 3;
  }
  return bytes;
}
function encodeWindow({ entries, ...header }: Envelope): string | undefined {
  const prefix = JSON.stringify(header).slice(0, -1) + ',"entries":[';
  let size = utf8Size(prefix) + 2;
  const parts = [prefix];
  for (const { items, ...entry } of entries) {
    const head =
      (parts.length > 1 ? ',' : '') +
      JSON.stringify(entry).slice(0, -1) +
      ',"items":[';
    size += utf8Size(head) + 2;
    parts.push(head);
    for (const [position, item] of items.entries()) {
      let encoded = encodedItems.get(item);
      if (!encoded) {
        const json = JSON.stringify(item);
        encoded = { json, bytes: utf8Size(json) };
        encodedItems.set(item, encoded);
      }
      size += encoded.bytes + (position ? 1 : 0);
      if (size > ENVELOPE_BUDGET_BYTES) return;
      if (position) parts.push(',');
      parts.push(encoded.json);
    }
    parts.push(']}');
  }
  if (size > ENVELOPE_BUDGET_BYTES) return;
  parts.push(']}');
  return parts.join('');
}
function isWorking(state: SessionState) {
  if (
    state.doc.getMovableList('mq').length ||
    state.doc.getList('inputQueue').length
  )
    return true;
  // An idle session can reach the beginning of history. Stay in the cached
  // metadata instead of crossing into Loro for every entry and field.
  const history = historyMetadataRows(state);
  let replied = false;
  let latestUser = true;
  for (let i = history.length - 1; i >= 0; i--) {
    const entry = history[i];
    if (entry.role === 'assistant') {
      if (!entry.finished) return true;
      replied = true;
    }
    if (entry.role === 'user' && latestUser) {
      // A submitted turn is working before its first assistant event arrives.
      if (
        !replied &&
        ['pending', 'seen', 'processing', 'pending_apply'].includes(
          entry.status,
        )
      )
        return true;
      latestUser = false;
    }
  }
  return false;
}
function scheduleEmit(
  state: SessionState,
  status: string,
  reason?: string,
  errorDetails?: DiagnosticErrorFields,
) {
  if (status !== state.status && sessions.get(state.id) === state) {
    trace(state, 'status', {
      status,
      code: traceCode(reason),
      ...(errorDetails ?? {}),
    });
  }
  state.status = status;
  state.reason = reason;
  if (sessions.get(state.id) !== state) return;
  if (state.ready) {
    const working = isWorking(state);
    if (working && state.working !== true) {
      sessions.delete(state.id);
      sessions.set(state.id, state);
    }
    state.working = working;
    trimSessions();
    if (sessions.get(state.id) !== state) return;
  }
  clearTimeout(state.pending);
  const now = Date.now();
  const foreground = active === state;
  const signal = foreground ? signalOf(state, status) : '';
  const maxDelay = foreground ? 200 : 1000;
  if (
    (foreground && signal !== state.lastSignal) ||
    (state.firstQueuedAt && now - state.firstQueuedAt >= maxDelay)
  ) {
    state.lastSignal = signal;
    flush(state);
    return;
  }
  if (!state.firstQueuedAt) state.firstQueuedAt = now;
  state.pending = setTimeout(() => flush(state), foreground ? 100 : 1000);
}
function settleControls(state: SessionState, error?: Error) {
  const waiters = state.controlWaiters;
  state.controlWaiters = undefined;
  waiters?.forEach((waiter) => waiter(error));
}
function evict(state: SessionState) {
  settleControls(state, new Error('session_not_ready'));
  // Publish completion before retiring an idle replica's background allowance.
  if (state.ready) flush(state);
  if (state.backgroundWork) {
    state.emit({
      type: 'sessionCache',
      sessionId: state.id,
      backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
    });
    state.backgroundWork = undefined;
  }
  clearTimeout(state.pending);
  clearInterruptSteers(state);
  clearPendingRoostDispatches(state);
  state.controller.abort();
  sessions.delete(state.id);
  retireDoc(state);
}
function trimSessions() {
  const before = sessions.size;
  const notify = (active ?? sessions.values().next().value)?.emit;
  const background: SessionState[] = [];
  for (const state of sessions.values()) {
    if (
      state === active ||
      reserved.has(state.id) ||
      state.pendingRoostDispatches?.size
    )
      continue;
    if (state.working === false) evict(state);
    else if (state.working === true) background.push(state);
  }
  for (const state of background.slice(0, -MAX_BACKGROUND_SESSION_SYNCS))
    evict(state);
  if (sessions.size !== before)
    notify?.({
      type: 'sessionSubscriptions',
      ids: retainedSessionIds(),
      reserved: reservedSessionIds(),
    });
}
export function closeSession() {
  if (
    active?.working === undefined &&
    active &&
    !reserved.has(active.id) &&
    !active.pendingRoostDispatches?.size
  )
    evict(active);
  active = undefined;
  trimSessions();
}
export function releaseDeletedSessions(ids: string[]) {
  for (const id of ids) {
    cancelProbe(id);
    reserved.delete(id);
    const state = sessions.get(id);
    if (active === state) active = undefined;
    if (state) evict(state);
  }
}
export function releaseReserve(id: string) {
  if (!reserved.delete(id)) return;
  const state = sessions.get(id);
  if (
    state &&
    state !== active &&
    state.working === undefined &&
    !state.pendingRoostDispatches?.size
  ) {
    evict(state);
    const afterEvict = sessions.size;
    trimSessions();
    if (sessions.size === afterEvict)
      state.emit({
        type: 'sessionSubscriptions',
        ids: retainedSessionIds(),
        reserved: reservedSessionIds(),
      });
    return;
  }
  if (state) {
    sessions.delete(id);
    sessions.set(id, state);
  }
  trimSessions();
}
export function stopSessions() {
  for (const id of probes.keys()) cancelProbe(id);
  for (const state of sessions.values()) {
    settleControls(state, new Error('session_not_ready'));
    clearTimeout(state.pending);
    clearInterruptSteers(state);
    clearPendingRoostDispatches(state);
    state.controller.abort();
    retireDoc(state);
  }
  sessions.clear();
  reserved.clear();
  active = undefined;
}
export function stopEncryptedRoostSessionsForWorkspace(
  workspaceId: string,
  reason = 'e2ee_workspace_locked',
) {
  if (!workspaceId) return;
  for (const [id, { state }] of probes)
    if (state.workspace === workspaceId) cancelProbe(id);
  const e2eeSession = getE2eeRpcSession();
  const isWorkspaceE2ee =
    e2eeSession?.isWorkspaceEncrypted(workspaceId) ?? false;
  for (const [id, state] of [...sessions]) {
    if (state.workspace !== workspaceId) continue;
    if (state.target?.backend !== 'roost') continue;
    if (!state.target.encrypted && !isWorkspaceE2ee) continue;
    state.historyReady = false;
    state.historyReadable = false;
    state.ready = false;
    settleControls(state, new ContractError(reason, false));
    clearTimeout(state.pending);
    state.pending = undefined;
    clearInterruptSteers(state);
    clearPendingRoostDispatches(state);
    if (state.status !== 'offline') {
      trace(state, 'status', { status: 'offline', code: traceCode(reason) });
    }
    state.status = 'offline';
    state.reason = reason;
    flush(state);
    clearTimeout(state.pending);
    state.pending = undefined;
    state.roostReader?.dispose();
    state.controller.abort();
    retireDoc(state);
    sessions.delete(id);
    reserved.delete(id);
    if (active === state) active = undefined;
  }
}
export function unpack(bytes: Uint8Array) {
  return bytes[0] === 0x28 &&
    bytes[1] === 0xb5 &&
    bytes[2] === 0x2f &&
    bytes[3] === 0xfd
    ? decompress(bytes)
    : bytes;
}
const SESSION_IMPORT_SLICE_MS = 12;

function createImportSlice(
  signal: AbortSignal,
  sliceMs = SESSION_IMPORT_SLICE_MS,
) {
  let started = performance.now();
  return {
    reset() {
      started = performance.now();
    },
    shouldYield() {
      return performance.now() - started >= sliceMs;
    },
    async yieldNow() {
      signal.throwIfAborted();
      await new Promise<void>((resolve) => setTimeout(resolve, 0));
      signal.throwIfAborted();
      started = performance.now();
    },
  };
}

export function importUpdates(doc: LoroDoc, bytes: Uint8Array) {
  for (const frame of decodeFrames(bytes)) doc.import(frame);
}
export async function importUpdatesYielding(
  doc: LoroDoc,
  bytes: Uint8Array,
  signal: AbortSignal,
  sliceMs = SESSION_IMPORT_SLICE_MS,
) {
  const slice = createImportSlice(signal, sliceMs);
  const frames = decodeFrames(bytes);
  for (let i = 0; i < frames.length; i += 1) {
    if (i > 0 && slice.shouldYield()) await slice.yieldNow();
    doc.import(frames[i]);
  }
}
export async function clientFor(
  id: string,
  getGrant: () => Promise<
    Grant & {
      bucketId?: string;
      encrypted?: boolean;
      protectStreamsClient?: (
        streamId: string,
        client: StreamsClient,
      ) => StreamsClient;
    }
  >,
) {
  const grant = await getGrant();
  const bucket = resolveStreamsBucketId(grant, Boolean(grant.encrypted));
  const client = new StreamsClient({
    url: `${grant.gatewayBaseUrl.replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(id)}`,
    auth: async () => (await getGrant()).token,
    ...streamsWebSocketFor(getGrant, grant.gatewayBaseUrl, id),
    retry: { maxAttempts: 1 },
    // Keep writes within the native command budget; SDK 0.12+ defaults uploads to 60s.
    timeout: {
      connectTimeoutMs: 15000,
      uploadTimeoutMs: 15000,
      pollTimeoutMs: 35000,
    },
  });
  return grant.protectStreamsClient
    ? grant.protectStreamsClient(id, client)
    : client;
}
export async function ensureSession(
  id: string,
  workspace: string,
  getGrant: () => Promise<Grant>,
  emit: (event: SessionRuntimeEvent) => void,
  markDispatch: MarkDispatch,
  resolveTarget?: ResolveSessionTarget,
  signal?: AbortSignal,
) {
  if ([...sessions.values()].some((state) => state.workspace !== workspace))
    stopSessions();
  reserved.add(id);
  const result = await openSession(
    id,
    workspace,
    getGrant,
    emit,
    markDispatch,
    false,
    resolveTarget,
  );
  const state = sessions.get(id);
  if (!state) throw new Error('session_not_ready');
  await waitForSessionControls(state, signal);
  return result;
}

async function waitForSessionControls(
  state: SessionState,
  signal?: AbortSignal,
) {
  signal?.throwIfAborted();
  state.controller.signal.throwIfAborted();
  if (sessionControlsReady(state)) return;
  await new Promise<void>((resolve, reject) => {
    const abort = () => done(signal!.reason ?? new Error('cancelled'));
    const done = (error?: Error) => {
      state.controlWaiters = state.controlWaiters?.filter(
        (item) => item !== done,
      );
      signal?.removeEventListener('abort', abort);
      if (error) reject(error);
      else resolve();
    };
    (state.controlWaiters ??= []).push(done);
    signal?.addEventListener('abort', abort, { once: true });
  });
}
export async function openSession(
  id: string,
  workspace: string,
  getGrant: () => Promise<Grant>,
  emit: (event: SessionRuntimeEvent) => void,
  markDispatch: MarkDispatch,
  activate = true,
  resolveTarget?: ResolveSessionTarget,
  resumeHistoryStart?: number,
  resumeHistoryAnchorId?: string,
) {
  if ([...sessions.values()].some((state) => state.workspace !== workspace))
    stopSessions();
  cancelProbe(id);
  const existing = sessions.get(id);
  if (
    activate &&
    active &&
    active !== existing &&
    active.working === undefined &&
    !reserved.has(active.id) &&
    !active.pendingRoostDispatches?.size
  )
    evict(active);
  if (existing && existing.status !== 'offline') {
    existing.emit = emit;
    if (resolveTarget) {
      existing.resolveTarget = resolveTarget;
      existing.scopeIsCurrent = resolveTarget.isCurrent;
    }
    if (activate) {
      if (!existing.ready && !existing.historyReadable) {
        existing.resumeHistoryStart ??= resumeHistoryStart;
        existing.resumeHistoryAnchorId ??= resumeHistoryAnchorId;
      }
      active = existing;
      sessions.delete(id);
      sessions.set(id, existing);
    }
    trimSessions();
    flush(existing);
    return 'watching';
  }
  if (existing) evict(existing);
  const state = newSessionState(id, workspace, getGrant, emit, markDispatch);
  const { controller } = state;
  state.resolveTarget = resolveTarget;
  state.scopeIsCurrent = resolveTarget?.isCurrent;
  state.resumeHistoryStart = resumeHistoryStart;
  state.resumeHistoryAnchorId = resumeHistoryAnchorId;
  if (activate) active = state;
  sessions.set(id, state);
  trimSessions();
  const event = (
    status: string,
    reason?: string,
    errorDetails?: DiagnosticErrorFields,
  ) => {
    // A terminal read failure still needs a reopen even if the other reader
    // keeps receiving data or retrying.
    if (status === 'syncing' && state.status === 'offline') return;
    scheduleEmit(state, status, reason, errorDetails);
  };
  const retrying = (error: unknown) => {
    state.ready = false;
    const reason = error instanceof Error ? error.message : 'sync_failed';
    const details = extractDiagnosticErrorFields(error, {
      code: traceCode(reason),
    });
    event('syncing', reason, details);
  };
  const retryStream = (error: unknown) => {
    if (
      isSessionLimitError(error) ||
      error instanceof SessionBootstrapTerminalError
    )
      throw error;
    if (isWorkspaceRepoStorageError(error)) throw error;
    if (isRoostTerminalError(error)) throw error;
    const haltCode = e2eeHaltCodeForWorkspace(workspace);
    if (haltCode) throw new ContractError(haltCode, false);
    if (
      error instanceof Error &&
      (error.message === 'unauthorized' || error.message === 'forbidden')
    )
      (state.getGrant as { invalidate?: () => void }).invalidate?.();
    state.streamReady = false;
    retrying(error);
  };
  const retryHistory = (error: unknown) => {
    const terminal = state.roostReader?.getTerminalError();
    if (terminal) throw terminal;
    if (error instanceof RoostCloudHistoryRequestError && !error.retryable)
      throw error;
    if (isRoostTerminalError(error)) throw error;
    const haltCode = e2eeHaltCodeForWorkspace(workspace);
    if (haltCode) throw new ContractError(haltCode, false);
    state.historyReadable = false;
    state.historyReady = false;
    retrying(error);
  };
  const updateReadiness = () => {
    state.ready =
      state.status !== 'offline' &&
      state.streamReady === true &&
      (state.target?.backend !== 'roost' ||
        (state.historyReadable === true && state.historyReady === true));
    if (sessionControlsReady(state)) settleControls(state);
  };
  event('syncing');
  let tail: ReturnType<typeof createTailReader> | undefined;
  let repoSubscription:
    | Awaited<
        ReturnType<WorkspaceRepoSession['joinSessionDoc']>
      >['subscription']
    | undefined;
  let unsubRepoDoc: (() => void) | undefined;
  let unsubRepoStatus: (() => void) | undefined;
  let repoErrorGraceTimer: ReturnType<typeof setTimeout> | undefined;
  const clearRepoErrorGrace = () => {
    if (repoErrorGraceTimer !== undefined) {
      clearTimeout(repoErrorGraceTimer);
      repoErrorGraceTimer = undefined;
    }
  };
  const teardownRepoRoom = () => {
    clearRepoErrorGrace();
    unsubRepoDoc?.();
    unsubRepoDoc = undefined;
    unsubRepoStatus?.();
    unsubRepoStatus = undefined;
    repoSubscription?.unsubscribe();
    repoSubscription = undefined;
  };
  const useStandaloneDoc = (repo: WorkspaceRepoSession) => {
    teardownRepoRoom();
    // A failed join may still own the original standalone document.
    if (state.repo) {
      const previous = state.doc;
      state.doc = LoroDoc.fromSnapshot(previous.export({ mode: 'snapshot' }));
      state.repo = undefined;
      disposeStagedSessionDoc(previous);
      disposeProjection(previous);
    }
    void repo.unloadSessionDoc(id);
  };
  let repoSession: WorkspaceRepoSession | undefined;
  const releaseSessionDoc = holdDoc(state);
  void (async () => {
    try {
      const slice = createImportSlice(controller.signal);
      let offset = '';
      let cursor: string | undefined;
      let upToDate = false;
      let size = 0;
      let hasImportedInBatch = false;
      const consumeSyncOrYield = (
        bytes: Uint8Array,
        snapshot = false,
      ): Promise<void> | undefined => {
        size += bytes.length;
        if (size > 32 * 1024 * 1024) throw new Error('session_limit');
        if (snapshot) {
          if (hasImportedInBatch && slice.shouldYield()) {
            return slice.yieldNow().then(() => {
              if (sessions.get(id) !== state) return;
              state.doc.import(unpack(bytes));
              hasImportedInBatch = true;
              state.roostReader?.wake();
            });
          }
          state.doc.import(unpack(bytes));
          hasImportedInBatch = true;
          state.roostReader?.wake();
          return undefined;
        }
        const frames = decodeFrames(bytes);
        for (let i = 0; i < frames.length; i += 1) {
          if (hasImportedInBatch && slice.shouldYield()) {
            return (async () => {
              await slice.yieldNow();
              if (sessions.get(id) !== state) return;
              for (let j = i; j < frames.length; j += 1) {
                if (j > i && slice.shouldYield()) {
                  await slice.yieldNow();
                  if (sessions.get(id) !== state) return;
                }
                state.doc.import(frames[j]);
                hasImportedInBatch = true;
              }
              state.roostReader?.wake();
            })();
          }
          state.doc.import(frames[i]);
          hasImportedInBatch = true;
        }
        state.roostReader?.wake();
        return undefined;
      };
      if (sessionWorkspaceRepoResolver) {
        const resolved = sessionWorkspaceRepoResolver(
          workspace,
          controller.signal,
        );
        const candidate =
          resolved && typeof (resolved as Promise<unknown>).then === 'function'
            ? await resolved
            : (resolved as WorkspaceRepoSession | undefined);
        if (
          candidate &&
          candidate.workspaceId === workspace &&
          !candidate.destroyed()
        ) {
          repoSession = candidate;
        }
        if (sessions.get(id) !== state || controller.signal.aborted) return;
      }
      let repoRoomLost: Promise<never> | undefined;
      let repoRoomLostError: Error | undefined;
      const attachRepoRoom = async (stage: 'bootstrap' | 'poll') => {
        let bootstrapInternalErrors = 0;
        await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, stage, async () => {
              teardownRepoRoom();
              try {
                const joined = await raceWithAbort(
                  controller.signal,
                  repoSession!.joinSessionDoc(id),
                  (late) => late.subscription.unsubscribe(),
                );
                if (sessions.get(id) !== state || controller.signal.aborted) {
                  joined.subscription.unsubscribe();
                  throw new Error('cancelled');
                }
                if (state.doc !== joined.doc) {
                  const previousDoc = state.doc;
                  const previousOwnedByRepo = Boolean(state.repo);
                  state.doc = joined.doc;
                  state.repo = repoSession;
                  if (!previousOwnedByRepo) {
                    disposeProjection(previousDoc);
                    previousDoc.free();
                  }
                } else {
                  state.repo = repoSession;
                }
                repoSubscription = joined.subscription;
                state.client = await clientFor(`${workspace}:s:${id}`, () =>
                  sessionGrant(state),
                );
                controller.signal.throwIfAborted();
                let initialSynced = false;
                let rejectLost: ((error: Error) => void) | undefined;
                repoRoomLostError = undefined;
                repoRoomLost = new Promise<never>((_resolve, reject) => {
                  rejectLost = reject;
                });
                repoRoomLost.catch(() => {});
                const docRoomKey = `doc:session-${id}`;
                unsubRepoStatus = repoSubscription.onStatusChange((status) => {
                  if (controller.signal.aborted || sessions.get(id) !== state)
                    return;
                  if (status === 'joined') {
                    clearRepoErrorGrace();
                    repoSession?.clearRoomFailure?.(docRoomKey);
                    if (initialSynced) {
                      state.streamReady = true;
                      updateReadiness();
                      event(state.ready ? 'live' : 'syncing');
                    }
                  } else if (
                    status === 'reconnecting' ||
                    status === 'disconnected'
                  ) {
                    clearRepoErrorGrace();
                    state.streamReady = false;
                    state.ready = false;
                    event('syncing', status);
                    if (status === 'disconnected') {
                      const failure = repoSession?.getRoomFailure?.(docRoomKey);
                      let err: Error;
                      if (
                        failure?.code === 'session_limit' ||
                        isSessionLimitError(failure?.error)
                      ) {
                        err = new SessionLimitError(
                          'session_limit',
                          failure?.error,
                        );
                      } else if (failure?.kind === 'storage') {
                        err = new WorkspaceRepoStorageError(
                          'repo_room_disconnected',
                          failure.error,
                          failure.code,
                        );
                      } else {
                        err = new Error('repo_room_disconnected');
                      }
                      if (failure?.details) {
                        attachDiagnosticError(err, failure.details);
                      }
                      repoRoomLostError ??= err;
                      rejectLost?.(err);
                    }
                  } else if (status === 'error') {
                    // Allow non-terminal persistence degradation to self-heal
                    // back to 'joined' before tearing down the live session room.
                    if (repoErrorGraceTimer === undefined) {
                      repoErrorGraceTimer = setTimeout(() => {
                        repoErrorGraceTimer = undefined;
                        if (
                          controller.signal.aborted ||
                          sessions.get(id) !== state
                        )
                          return;
                        const failure =
                          repoSession?.getRoomFailure?.(docRoomKey);
                        if (
                          failure?.code === 'session_limit' ||
                          isSessionLimitError(failure?.error)
                        ) {
                          const limitErr = attachDiagnosticError(
                            new SessionLimitError(
                              'session_limit',
                              failure?.error,
                            ),
                            failure?.details,
                          );
                          repoRoomLostError ??= limitErr;
                          rejectLost?.(limitErr);
                          return;
                        }
                        if (failure?.kind === 'storage') {
                          const storageErr = attachDiagnosticError(
                            new WorkspaceRepoStorageError(
                              'repo_room_persistence_error',
                              failure.error,
                              failure.code,
                            ),
                            failure.details,
                          );
                          repoRoomLostError ??= storageErr;
                          rejectLost?.(storageErr);
                          return;
                        }
                        state.streamReady = false;
                        state.ready = false;
                        event('syncing', 'error', failure?.details);
                        (
                          state.getGrant as { invalidate?: () => void }
                        ).invalidate?.();
                        const err =
                          failure?.error instanceof Error
                            ? failure.error
                            : new Error('repo_room_error');
                        if (failure?.details) {
                          attachDiagnosticError(err, failure.details);
                        }
                        repoRoomLostError ??= err;
                        rejectLost?.(err);
                      }, 2_500);
                    }
                  }
                });
                const waited = await Promise.race([
                  repoSubscription.waitFor({
                    phase: 'caught-up',
                    signal: controller.signal,
                  }),
                  repoRoomLost,
                ]);
                if (
                  controller.signal.aborted ||
                  waited.status === 'aborted' ||
                  sessions.get(id) !== state
                ) {
                  throw new Error('cancelled');
                }
                if (waited.status !== 'complete') {
                  const failure = repoSession?.getRoomFailure?.(docRoomKey);
                  const errorDetails = mergeDiagnosticErrorFields(
                    failure?.details,
                    extractDiagnosticErrorFields(waited.error),
                  );
                  if (
                    isSessionLimitError(waited.error) ||
                    isSessionLimitError(failure?.error) ||
                    failure?.code === 'session_limit'
                  ) {
                    throw attachDiagnosticError(
                      new SessionLimitError(
                        'session_limit',
                        waited.error ?? failure?.error,
                      ),
                      errorDetails,
                    );
                  }
                  if (failure?.kind === 'storage') {
                    throw attachDiagnosticError(
                      new WorkspaceRepoStorageError(
                        `repo_sync_${waited.status}`,
                        failure.error,
                        failure.code,
                      ),
                      errorDetails,
                    );
                  }
                  const rawErr = waited.error as
                    | {
                        streamsCode?: string;
                        code?: string;
                        retryable?: boolean;
                        retryAfterMs?: number;
                        message?: string;
                      }
                    | undefined;
                  if (
                    rawErr?.streamsCode === 'payload_too_large' ||
                    rawErr?.code === 'payload_too_large'
                  ) {
                    throw attachDiagnosticError(
                      new SessionLimitError('session_limit', waited.error),
                      errorDetails,
                    );
                  }
                  if (
                    stage === 'bootstrap' &&
                    isNonRetryableRepoInternalError(waited.error)
                  ) {
                    bootstrapInternalErrors += 1;
                    if (
                      bootstrapInternalErrors >= BOOTSTRAP_INTERNAL_ERROR_LIMIT
                    ) {
                      throw attachDiagnosticError(
                        new SessionBootstrapTerminalError(
                          'internal_error',
                          waited.error,
                        ),
                        errorDetails,
                      );
                    }
                  }
                  throw streamErrorFrom({
                    code:
                      rawErr?.streamsCode ??
                      rawErr?.code ??
                      rawErr?.message ??
                      `repo_sync_${waited.status}`,
                    retryAfterMs: rawErr?.retryAfterMs,
                    diagnostic: errorDetails,
                  });
                }
                initialSynced = true;
              } catch (error) {
                teardownRepoRoom();
                throw error;
              }
            }),
          retryStream,
        );
        if (sessions.get(id) !== state || controller.signal.aborted) return;
        unsubRepoDoc = getHistoryIndex(state.doc).subscribeDocument(() => {
          if (controller.signal.aborted || sessions.get(id) !== state) return;
          state.roostReader?.wake();
          if (state.streamReady) event(state.ready ? 'live' : 'syncing');
        });
      };
      if (repoSession) {
        const pendingUnload = pendingUnloads.get(repoSession)?.get(id);
        if (pendingUnload) {
          await raceWithAbort(controller.signal, pendingUnload);
          if (sessions.get(id) !== state || controller.signal.aborted) return;
        }
        try {
          await attachRepoRoom('bootstrap');
        } catch (error) {
          if (!isWorkspaceRepoStorageError(error)) throw error;
          if (controller.signal.aborted || sessions.get(id) !== state) return;
          useStandaloneDoc(repoSession);
          repoSession = undefined;
        }
        if (sessions.get(id) !== state || controller.signal.aborted) return;
      }
      if (!repoSession) {
        const data = await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, 'bootstrap', async () => {
              state.client = await clientFor(`${workspace}:s:${id}`, () =>
                sessionGrant(state),
              );
              controller.signal.throwIfAborted();
              const initial = await state.client.bootstrap({
                signal: controller.signal,
              });
              if (!initial.ok) throw streamErrorFrom(initial.result);
              return initial.result;
            }),
          retryStream,
        );
        if (sessions.get(id) !== state) return;
        slice.reset();
        if (data.snapshotOffset !== '-1' && data.snapshot) {
          const pending = consumeSyncOrYield(data.snapshot.body, true);
          if (pending) await pending;
        }
        for (const part of data.updates) {
          if (sessions.get(id) !== state) return;
          const pending = consumeSyncOrYield(part.body);
          if (pending) await pending;
        }
        if (sessions.get(id) !== state) return;
        offset = data.nextOffset;
        cursor = data.cursor;
        upToDate = data.upToDate;
        let pages = 0;
        while (!upToDate && !controller.signal.aborted) {
          if (++pages > 100) throw new Error('session_limit');
          const next = await retrySessionRead(
            controller.signal,
            () =>
              readAttempt(state, 'catchup', async () => {
                const result = await state.client.readOnce({
                  offset,
                  cursor,
                  signal: controller.signal,
                });
                if (!result.ok) throw streamErrorFrom(result.result);
                return result;
              }),
            retryStream,
          );
          if (sessions.get(id) !== state) return;
          if (next.result.payload) {
            const pending = consumeSyncOrYield(next.result.payload.body);
            if (pending) await pending;
          }
          if (sessions.get(id) !== state) return;
          if (next.result.nextOffset === offset && !next.result.upToDate)
            throw new Error('stalled_cursor');
          offset = next.result.nextOffset;
          cursor = next.result.cursor;
          upToDate = next.result.upToDate;
          if (next.result.closed) throw new Error('stream_closed');
        }
      }
      let target: SessionTarget | undefined = resolveTarget
        ? undefined
        : { backend: 'loro' };
      if (resolveTarget) {
        try {
          target = resolveTarget();
        } catch {
          /* Wait for authoritative metadata. */
        }
        if (
          !target &&
          targetIsCurrent(state) &&
          canUseLegacyHistory(
            state.doc,
            resolveTarget.legacyFallbackAllowed?.() ?? true,
          )
        )
          target = { backend: 'loro' };
        // The catalog watcher owns network retries. This lookup reads local metadata.
        if (!target)
          target = await retrySessionRead(
            controller.signal,
            async () => {
              const value = resolveTarget();
              if (!value) throw new Error('metadata_not_ready');
              return value;
            },
            (error) => {
              const reason =
                error instanceof Error ? error.message : 'sync_failed';
              if (reason !== state.reason) event('syncing', reason);
            },
            { fixedDelayMs: 250 },
          );
      }
      if (!target) throw new Error('metadata_not_ready');
      if (sessions.get(id) !== state) return;
      state.target = target;
      if (target.backend === 'roost') {
        let metadataController: AbortController | undefined;
        let metadataRefreshPending: 'patch' | 'full' | undefined;
        const resetMetadata = () => {
          metadataController?.abort();
          metadataController = undefined;
          metadataRefreshPending = undefined;
          state.roostMetadata = undefined;
        };
        const confirmHistory = () => {
          const phase = reader.syncStatus().phase;
          state.historyReady =
            phase === 'ready' ||
            (phase === 'syncing' && state.historyReadable === true);
          updateReadiness();
          event(state.ready ? 'live' : 'syncing');
        };
        const e2eeSession = getE2eeRpcSession();
        const isEncrypted = Boolean(
          target.encrypted || e2eeSession?.isWorkspaceEncrypted(workspace),
        );
        const reader = createUpstreamRoostHistory({
          accountId: target.accountId,
          workspaceId: workspace,
          sessionId: id,
          getGrant: getGrant as MobileRoostGrant,
          signal: controller.signal,
          encrypted: isEncrypted,
          ...(isEncrypted && e2eeSession ? { e2eeSession } : {}),
          workspaceReadOnly: target.workspaceReadOnly,
          isCurrent: target.isCurrent,
          onHistorySync: (next) => {
            if (
              controller.signal.aborted ||
              sessions.get(id) !== state ||
              !targetIsCurrent(state)
            )
              return;
            state.historySync = next;
            state.historyReady =
              next.phase === 'ready' ||
              (next.phase === 'syncing' && state.historyReadable === true);
            updateReadiness();
            if (next.phase === 'refused') {
              state.historyReadable = false;
              state.ready = false;
              resetMetadata();
              clearPendingRoostDispatches(state);
              const terminalCode = state.roostReader?.getTerminalError()?.code;
              const haltCode = isEncrypted
                ? e2eeHaltCodeForWorkspace(workspace)
                : undefined;
              let refusedReason = 'history_refused';
              if (terminalCode) {
                refusedReason = terminalCode;
              } else if (haltCode) {
                refusedReason = haltCode;
              } else if (next.httpStatus === 401 || next.httpStatus === 403) {
                refusedReason = 'unauthorized';
              }
              settleControls(state, new ContractError(refusedReason, false));
              event('offline', refusedReason);
              return;
            }
            if (next.phase === 'retrying') {
              const terminalCode =
                state.roostReader?.getTerminalError()?.code ??
                (isEncrypted ? e2eeHaltCodeForWorkspace(workspace) : undefined);
              if (terminalCode) {
                state.historyReadable = false;
                state.historyReady = false;
                state.ready = false;
                resetMetadata();
                clearPendingRoostDispatches(state);
                settleControls(state, new ContractError(terminalCode, false));
                event('offline', terminalCode);
                return;
              }
              retrying(new Error('history_sync_retrying'));
              return;
            }
            if (
              !next.writeBlocked &&
              (next.phase === 'ready' || next.phase === 'syncing') &&
              state.pendingRoostDispatches?.size
            ) {
              void drainPendingRoostDispatches(state);
            }
            if (
              !next.writeBlocked &&
              next.phase === 'ready' &&
              (state.roostUnsentPermissions?.size ||
                state.roostUnsentNotices?.size)
            ) {
              void reconcileRoostUnsentWrites(state);
            }
            event(
              state.ready ? 'live' : 'syncing',
              state.ready ? undefined : state.reason,
            );
          },
        });
        state.roostReader = reader;
        let window = await retrySessionRead(
          controller.signal,
          () => reader.latest(),
          retryHistory,
        );
        const anchorId = state.resumeHistoryAnchorId;
        if (anchorId) {
          try {
            window = await reader.restoreToAnchor(window, anchorId);
          } catch {
            controller.signal.throwIfAborted();
          }
        }
        state.resumeHistoryAnchorId = undefined;
        state.resumeHistoryStart = undefined;
        if (sessions.get(id) !== state || !targetIsCurrent(state)) return;
        installHistory(state, window);
        state.historyReadable = true;
        const refreshMetadata = (mode: 'patch' | 'full' = 'full') => {
          if (!state.roostWindow?.hasMore) {
            resetMetadata();
            state.roostMetadata = (state.roostWindow?.turns ?? []).map(
              (turn) => ({ ...turn }),
            );
            return;
          }
          if (mode === 'patch' && state.roostMetadata) {
            const patched = mergeRoostWindowIntoMetadata(
              state.roostMetadata,
              state.roostWindow.turns,
            );
            if (patched) {
              state.roostMetadata = patched;
              return;
            }
          }
          // Keep the current coherent result while catching up.
          // New history requests one follow-up without cancelling the current read.
          if (metadataController) {
            const nextPending =
              mode === 'full' && state.roostMetadata !== undefined
                ? 'full'
                : 'patch';
            metadataRefreshPending =
              metadataRefreshPending === 'full' ? 'full' : nextPending;
            return;
          }
          const request = new AbortController();
          metadataController = request;
          const signal = AbortSignal.any([controller.signal, request.signal]);
          void retrySessionRead(
            signal,
            () => reader.metadata(),
            (error) => {
              const terminal = reader.getTerminalError();
              if (terminal) throw terminal;
              if (isRoostTerminalError(error)) throw error;
              const haltCode = e2eeHaltCodeForWorkspace(workspace);
              if (haltCode) throw new ContractError(haltCode, false);
            },
          )
            .then((metadata) => {
              if (
                sessions.get(id) !== state ||
                signal.aborted ||
                !targetIsCurrent(state) ||
                !state.roostWindow?.hasMore
              )
                return;
              const merged = mergeRoostWindowIntoMetadata(
                metadata,
                state.roostWindow.turns,
              );
              state.roostMetadata = merged ?? metadata;
              scheduleEmit(state, state.status);
            })
            .catch(() => {})
            .finally(() => {
              if (metadataController !== request) return;
              metadataController = undefined;
              if (!metadataRefreshPending || signal.aborted) return;
              const pendingMode = metadataRefreshPending;
              metadataRefreshPending = undefined;
              refreshMetadata(pendingMode);
            });
        };
        refreshMetadata('full');
        reader.consumeMetadataRefresh(
          state.roostMetadata,
          state.roostWindow?.turns,
        );
        confirmHistory();
        void (async () => {
          try {
            while (!controller.signal.aborted) {
              await retrySessionRead(
                controller.signal,
                () => reader.waitForChange(),
                retryHistory,
              );
              if (sessions.get(id) !== state) return;
              await retrySessionRead(
                controller.signal,
                () =>
                  queueRoostRead(state, async () => {
                    const currentAnchor = state.roostWindow?.turns[0]?.id;
                    const previousLength = state.roostWindow?.turns.length ?? 0;
                    let retained = await reader.refreshWindow(
                      state.roostWindow,
                    );
                    if (
                      currentAnchor &&
                      previousLength > retained.turns.length &&
                      retained.cursor
                    ) {
                      retained = await reader.restoreToAnchor(
                        retained,
                        currentAnchor,
                      );
                    }
                    if (sessions.get(id) !== state) return;
                    installHistory(state, retained);
                    window = retained;
                  }),
                retryHistory,
              );
              const metadataMode = reader.consumeMetadataRefresh(
                state.roostMetadata,
                state.roostWindow?.turns,
              );
              if (metadataMode !== 'none') refreshMetadata(metadataMode);
              state.historyReadable = true;
              confirmHistory();
            }
          } catch (error) {
            if (!controller.signal.aborted && sessions.get(id) === state) {
              resetMetadata();
              const terminal = reader.getTerminalError();
              let resolvedError: Error;
              if (terminal) {
                resolvedError = terminal;
              } else if (error instanceof Error) {
                resolvedError = error;
              } else {
                resolvedError = new Error('history_failed');
              }
              state.historyReady = false;
              state.historyReadable = false;
              state.ready = false;
              settleControls(state, resolvedError);
              event('offline', resolvedError.message);
            }
          }
        })();
      }
      if (repoSession) {
        const aborted = new Promise<void>((resolve) => {
          if (controller.signal.aborted) resolve();
          else
            controller.signal.addEventListener('abort', () => resolve(), {
              once: true,
            });
        });
        let degradedToStreams = false;
        while (!controller.signal.aborted && sessions.get(id) === state) {
          let lostError = repoRoomLostError;
          if (!lostError) {
            state.streamReady = true;
            updateReadiness();
            event(state.ready ? 'live' : 'syncing');
            try {
              await (repoRoomLost
                ? Promise.race([aborted, repoRoomLost])
                : aborted);
              return;
            } catch (error) {
              if (controller.signal.aborted || sessions.get(id) !== state)
                return;
              lostError =
                error instanceof Error ? error : new Error('repo_room_error');
            }
          }
          if (isWorkspaceRepoStorageError(lostError)) {
            useStandaloneDoc(repoSession);
            repoSession = undefined;
            const bootstrapData = await retrySessionRead(
              controller.signal,
              () =>
                readAttempt(state, 'bootstrap', async () => {
                  state.client = await clientFor(`${workspace}:s:${id}`, () =>
                    sessionGrant(state),
                  );
                  controller.signal.throwIfAborted();
                  const initial = await state.client.bootstrap({
                    signal: controller.signal,
                  });
                  if (!initial.ok) throw streamErrorFrom(initial.result);
                  return initial.result;
                }),
              retryStream,
            );
            if (sessions.get(id) !== state || controller.signal.aborted) return;
            slice.reset();
            if (
              bootstrapData.snapshotOffset !== '-1' &&
              bootstrapData.snapshot
            ) {
              const pending = consumeSyncOrYield(
                bootstrapData.snapshot.body,
                true,
              );
              if (pending) await pending;
            }
            for (const part of bootstrapData.updates) {
              if (sessions.get(id) !== state || controller.signal.aborted)
                return;
              const pending = consumeSyncOrYield(part.body);
              if (pending) await pending;
            }
            offset = bootstrapData.nextOffset;
            cursor = bootstrapData.cursor;
            upToDate = bootstrapData.upToDate;
            degradedToStreams = true;
            break;
          }
          // Live room transitioned to terminal error/disconnected; tear down and
          // re-join through retrySessionRead so recovery does not stall forever.
          try {
            await attachRepoRoom('poll');
          } catch (error) {
            if (!isWorkspaceRepoStorageError(error)) throw error;
            repoRoomLostError =
              error instanceof Error
                ? error
                : new WorkspaceRepoStorageError('repo_storage_error', error);
          }
        }
        if (!degradedToStreams) return;
      }
      let pages = 0;
      let changed = true;
      // Without the build switch every read stays exactly as before.
      const tailReader = async () =>
        (tail ??= createTailReader(
          state.client,
          streamsWebSocket(
            state.getGrant,
            (await sessionGrant(state)).gatewayBaseUrl,
            workspace,
          ),
        ));
      while (!controller.signal.aborted) {
        if (upToDate) {
          state.syncedOffset = offset;
          state.syncedCursor = cursor;
          state.streamReady = true;
          updateReadiness();
          if (changed || state.status !== 'live')
            event(state.ready ? 'live' : 'syncing');
          changed = false;
          pages = 0;
        } else {
          if (!state.streamReady) event('syncing');
          if (++pages > 100) throw new Error('session_limit');
        }
        let livePoll = false;
        const next = await retrySessionRead(
          controller.signal,
          () =>
            readAttempt(state, upToDate ? 'poll' : 'catchup', async () => {
              livePoll = upToDate && state.streamReady === true;
              const read = { offset, cursor, signal: controller.signal };
              const result =
                livePoll &&
                streamsWebSocketEnabled &&
                !(
                  (await sessionGrant(state)) as Grant & {
                    encrypted?: boolean;
                  }
                ).encrypted
                  ? await (await tailReader()).read(read)
                  : await state.client.readOnce({
                      ...read,
                      ...(livePoll ? { live: 'long-poll' as const } : {}),
                    });
              if (!result.ok) throw streamErrorFrom(result.result);
              return result;
            }),
          retryStream,
        );
        if (sessions.get(id) !== state) return;
        if (next.result.payload) {
          if (livePoll) {
            slice.reset();
            hasImportedInBatch = false;
          }
          const pending = consumeSyncOrYield(next.result.payload.body);
          if (pending) await pending;
          if (sessions.get(id) !== state) return;
          changed = true;
        }
        if (next.result.nextOffset === offset && !next.result.upToDate)
          throw new Error('stalled_cursor');
        offset = next.result.nextOffset;
        cursor = next.result.cursor;
        upToDate = next.result.upToDate;
        if (next.result.closed) throw new Error('stream_closed');
        if (livePoll && !next.result.payload?.body.length && upToDate)
          await new Promise((resolve) => setTimeout(resolve, 1000));
      }
    } catch (error) {
      const terminal = state.roostReader?.getTerminalError();
      let failed: Error;
      if (terminal) {
        failed = terminal;
      } else if (error instanceof Error) {
        failed = error;
      } else {
        failed = new Error('sync_failed');
      }
      settleControls(state, failed);
      if (controller.signal.aborted || sessions.get(id) !== state) return;
      state.streamReady = false;
      state.ready = false;
      if (
        isSessionLimitError(failed) ||
        failed instanceof SessionBootstrapTerminalError
      ) {
        const reason =
          failed instanceof SessionBootstrapTerminalError
            ? failed.code
            : 'session_limit';
        const details = extractDiagnosticErrorFields(failed, { code: reason });
        state.status = 'offline';
        state.reason = reason;
        trace(state, 'status', {
          status: 'offline',
          code: reason,
          ...details,
        });
        state.emit({
          type: active === state ? 'session' : 'sessionCache',
          sessionId: state.id,
          synced: false,
          session: '{"v":1,"overflow":true}',
        });
        return;
      }
      const failedCode = traceCode(failed);
      const failedDetails = extractDiagnosticErrorFields(failed, {
        code: failedCode,
      });
      event('offline', failed.message, failedDetails);
    } finally {
      teardownRepoRoom();
      tail?.close();
      releaseSessionDoc();
    }
  })();
  return 'watching';
}
function activeAssistantTurn<T extends Record<string, any>>(
  entries: readonly T[],
): T | undefined {
  for (let i = entries.length - 1; i >= 0; i--) {
    const entry = entries[i];
    if (!entry || entry.role !== 'assistant') continue;
    if (entry.finished === true || typeof entry.endedAt === 'number')
      return undefined;
    return entry;
  }
  return undefined;
}

export type TurnIntentSigner = (input: {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly sessionId: string;
  readonly userTurnId: string;
  readonly inputConfig: Record<string, unknown>;
  readonly derivedFrom?: { sessionId: string; userTurnId: string };
  readonly scheduleRun?: Record<string, unknown>;
}) => Promise<string | undefined>;

export type PermissionIntentSigner = (input: {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly sessionId: string;
  readonly requestId: string;
  readonly outcome: Record<string, unknown>;
  readonly toolCall: Record<string, unknown>;
}) => Promise<string | undefined>;

export function appendUserTurn(
  doc: LoroDoc,
  id: string,
  text: string,
  userId: string,
  config: Record<string, any>,
  timestamp: string,
  status = 'pending',
  e2eeIntent?: string,
) {
  const history = doc.getList('history');
  const entry = history.pushContainer(new LoroMap());
  for (const [key, value] of Object.entries({
    id,
    role: 'user',
    userId,
    timestamp,
    status,
    read: false,
    finished: true,
    fileDiff: [],
    ...(e2eeIntent ? { e2eeIntent } : {}),
  }))
    entry.set(key, value);
  const items = entry.setContainer('items', new LoroList());
  for (const block of config.inputBlocks ?? [{ type: 'text', text }]) {
    const item = items.pushContainer(new LoroMap());
    for (const [key, value] of Object.entries(block)) {
      if (key === 'text')
        item.setContainer('text', new LoroText()).insert(0, String(value));
      else if (value !== undefined) item.set(key, value);
    }
  }
  const input = entry.setContainer('inputConfig', new LoroMap());
  for (const [key, value] of Object.entries(config))
    if (value !== undefined && key !== 'e2eeIntent') input.set(key, value);
  doc.commit();
}
export function checkTurnQuota(args: {
  sessionId: string;
  billingEntitlement?: BillingEntitlement | null;
}): CheckTurnQuotaResult {
  const state = sessions.get(args.sessionId);
  if (!state || !sessionSendReady(state)) return { state: 'allowed' };
  const reason = quotaReason('turn', args.billingEntitlement, null);
  return reason ? { state: 'not_sent', reason } : { state: 'allowed' };
}

export async function sendTurn(
  args: {
    id?: string;
    backgroundTaskId?: string;
    queueHost?: QueueHost;
    ownedRequest?: string;
    ownedRevision?: string;
    queue?: boolean;
    guide?: boolean;
    steerTarget?: string;
    sessionId: string;
    machineId: string;
    userId?: string;
    text: string;
    attachmentBlocks?: Record<string, any>[];
    /** Composer quote cards, appended after the rewritten text (web message quotes). */
    quotes?: unknown;
    cliType?: string;
    agentType?: string;
    resume?: string;
    signTurnIntent?: TurnIntentSigner;
    modelId?: string | null;
    modeId?: string;
    reasoningEffort?: string | null;
    reasoningEffortConfigId?: string;
    configOptionValues?: Record<string, unknown>;
    /**
     * The Role this turn runs as (resolved here, see `resolveTurnRole`); null is an explicit
     * None that ends the conversation's Role, and undefined inherits it.
     */
    agentRoleId?: string | null;
    /** Validated same-machine target for a fresh provider session. */
    switchAgentConfigId?: string;
    agentConfigId?: string;
    /** Explicit per-turn MCP server selection; [] disables all servers. */
    mcpServerIds?: string[];
    billingEntitlement?: BillingEntitlement | null;
  },
  expand: (
    text: string,
  ) => Promise<string | { text: string; spans: MessageReference[] }> = async (
    text,
  ) => text,
  selectMcp: (persisted: unknown) => Promise<string[]> = async (ids) =>
    Array.isArray(ids) ? ids : [],
  signal?: AbortSignal,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
): Promise<SendTurnResult> {
  const state = sessions.get(args.sessionId);
  if (!state || !sessionSendReady(state))
    return { state: 'not_sent', reason: 'session_not_ready' };
  if (!targetIsCurrent(state))
    return { state: 'not_sent', reason: 'workspace_changed' };
  if (
    args.id !== undefined &&
    (typeof args.id !== 'string' ||
      !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(args.id))
  )
    return { state: 'not_sent', reason: 'invalid_message_id' };
  if (
    args.id &&
    (state.sendingId === args.id ||
      state.uncertainIds.has(args.id) ||
      historyHasEntryId(state, args.id) ||
      queueHasTurnId(state.doc, args.id))
  )
    // The local entry or uncertain id may come from a lost append ACK. Never replay its write.
    return { id: args.id, state: 'unknown', reason: 'turn_already_exists' };
  if (state.sending || state.recovery?.mode === 'retry')
    return { state: 'not_sent', reason: 'session_not_ready' };
  yieldBackgroundRecovery(state);
  const quota = checkTurnQuota(args);
  if (quota.state === 'not_sent') return quota;
  if (typeof args.text !== 'string')
    return { state: 'not_sent', reason: 'invalid_message' };
  const quotes = messageQuotes(args.quotes);
  if (!quotes) return { state: 'not_sent', reason: 'invalid_message' };
  let text = args.text.trim();
  if (
    args.configOptionValues !== undefined &&
    (!args.configOptionValues ||
      typeof args.configOptionValues !== 'object' ||
      Array.isArray(args.configOptionValues) ||
      Object.keys(args.configOptionValues).length > 64 ||
      Object.entries(args.configOptionValues).some(
        ([id, value]) =>
          !id ||
          id.length > 128 ||
          /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i.test(
            id,
          ) ||
          !(
            typeof value === 'boolean' ||
            (typeof value === 'string' &&
              value.length > 0 &&
              value.length <= 512)
          ),
      ))
  )
    return { state: 'not_sent', reason: 'invalid_config_options' };
  if (
    args.mcpServerIds !== undefined &&
    (!Array.isArray(args.mcpServerIds) ||
      args.mcpServerIds.length > 256 ||
      args.mcpServerIds.some(
        (id) => typeof id !== 'string' || !id.trim() || id.length > 256,
      ))
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const attachments = args.attachmentBlocks ?? [];
  if (
    !Array.isArray(attachments) ||
    attachments.length > 16 ||
    attachments.some(
      (block) =>
        !block ||
        !['image', 'file'].includes(block.type) ||
        typeof block[block.type === 'image' ? 'imageId' : 'fileId'] !==
          'string' ||
        !block[block.type === 'image' ? 'imageId' : 'fileId'] ||
        typeof block.mimeType !== 'string' ||
        !Number.isInteger(block.sizeBytes) ||
        block.sizeBytes <= 0 ||
        (block.type === 'file' &&
          (block.transport !== 'r2' ||
            typeof block.sha256 !== 'string' ||
            typeof block.fileName !== 'string' ||
            typeof block.textPreview !== 'boolean' ||
            typeof block.uploadedAt !== 'number')),
    )
  )
    return { state: 'not_sent', reason: '附件信息无效，请重新选择' };
  if (
    (!text && !attachments.length && !quotes.length) ||
    text.length > 32000 ||
    !args.userId ||
    !args.machineId ||
    !args.agentType ||
    !args.cliType ||
    (args.reasoningEffort !== undefined &&
      args.reasoningEffort !== null &&
      (typeof args.reasoningEffort !== 'string' ||
        !args.reasoningEffort ||
        args.reasoningEffort.length > 128)) ||
    (args.reasoningEffortConfigId !== undefined &&
      (typeof args.reasoningEffortConfigId !== 'string' ||
        !args.reasoningEffortConfigId ||
        args.reasoningEffortConfigId.length > 128))
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const id = args.id ?? crypto.randomUUID(),
    timestamp = new Date().toISOString();
  const startedAt = Date.now();
  const sendSignal = signal
    ? AbortSignal.any([state.controller.signal, signal])
    : state.controller.signal;
  reserved.add(state.id);
  state.sending = true;
  state.sendingId = id;
  let holdsSession = true;
  let uploaded = false;
  let writeStarted = false;
  const releaseDoc = holdDoc(state);
  try {
    sendSignal.throwIfAborted();
    if (args.ownedRequest === undefined && args.ownedRevision !== undefined)
      throw new Error('input_owner_changed');
    if (args.ownedRequest !== undefined) {
      // The native sender committed this exact request before returning here.
      // Never re-expand it or downgrade to an earlier writer.
      const request = readDispatch(
        args.ownedRequest,
        args.ownedRevision,
        id,
        args.steerTarget,
        {
          workspaceId: state.workspace,
          sessionId: state.id,
          userId: args.userId,
          machineId: args.machineId,
          historyBackend: state.target?.backend ?? 'loro',
        },
      );
      if (
        !canRepairHandoff(state, args.machineId) ||
        getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace)
      )
        return { state: 'unknown', id, reason: 'input_owner_changed' };
      writeStarted = true;
      await storeDispatch(state, args.queueHost, request, sendSignal);
      state.uncertainIds.delete(id);
      if (args.backgroundTaskId) {
        if (state.backgroundWork)
          state.emit({
            type: 'sessionCache',
            sessionId: state.id,
            backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
          });
        state.backgroundWork = { id: args.backgroundTaskId, turnId: id };
      }
      sendObserver(state.id);
      if (request.command.expectedTurnId)
        return { id, state: 'uploaded', awaitingGuide: true };
      return { id, state: 'accepted', rpcAccepted: true };
    }
    // Older callers omit the target. Capture it before the first await so
    // expansion and provider selection cannot redirect the request.
    const requestedTarget = args.guide
      ? (args.steerTarget ??
        activeAssistantTurn(historyMetadataRows(state))?.id)
      : undefined;
    const expanded = await raceWithAbort(sendSignal, expand(text));
    sendSignal.throwIfAborted();
    text = typeof expanded === 'string' ? expanded : expanded.text;
    let spans: (MessageReference | MessageQuoteSpan)[] | undefined =
      typeof expanded === 'string' ? undefined : expanded.spans;
    if (sessions.get(state.id) !== state || !sessionControlsReady(state))
      throw new Error('session_not_ready');
    if (text.length > 32000) throw new Error('invalid_message');
    if (quotes.length) {
      // Web order: the rewritten main text, then each quote block and its comment.
      ({ text, spans } = appendMessageQuotes(text, spans ?? [], quotes));
    }
    const pendingQueue = allQueueItems(state.doc);
    const composerHistory = historyMetadataRows(state);
    const targetId = args.switchAgentConfigId;
    const inherited = resolveSessionComposerState({
      messageQueue: targetId
        ? pendingQueue.filter((item) => item?.paused !== true)
        : undefined,
      history: composerHistory,
      historyMetadata: state.roostMetadata,
      acpRuntimeConfig: state.doc.getMap('acpRuntimeConfig').toJSON(),
      suppressRuntimeConfig: pendingQueue.length > 0,
    }).sendBaseline;
    const previous = inherited.turnPrevious;
    // Keep conversation MCP selection, but start with the target provider's defaults.
    const composerBaseline: SessionComposerSendBaseline =
      targetId && targetId !== previous.agentConfigId
        ? { turnPrevious: previous, configOptionValues: {}, agentRoleId: null }
        : inherited;
    const configOptionValues: Record<string, unknown> = {
      ...composerBaseline.configOptionValues,
      ...args.configOptionValues,
    };
    applyReasoningEffortOption(
      configOptionValues,
      args.reasoningEffort,
      args.reasoningEffortConfigId,
    );
    // A Role runs a turn only while every value it pins is what will run (web). Any turn
    // may pick one, but its prompt prefix only ever starts the conversation.
    let role: TurnRole | undefined;
    const started = state.roostMetadata
      ? state.roostMetadata.some((entry) => entry.role === 'user')
      : composerHistory.some((entry) => entry.role === 'user');
    const roleAgentId = targetId ?? args.agentConfigId;
    if (args.agentRoleId !== undefined && args.agentRoleId !== null) {
      if (
        typeof args.agentRoleId !== 'string' ||
        !args.agentRoleId ||
        !roleAgentId
      )
        throw new Error('role_unavailable');
      role = await resolveTurnRole(
        {
          workspaceId: state.workspace,
          roleId: args.agentRoleId,
          userId: args.userId!,
          machineId: args.machineId,
          agentConfigId: roleAgentId,
        },
        () => sessionGrant(state),
        AbortSignal.any([sendSignal, AbortSignal.timeout(15000)]),
        undefined,
        workspaceReplica,
      );
      sendSignal.throwIfAborted();
      if (sessions.get(state.id) !== state || !sessionControlsReady(state))
        throw new Error('session_not_ready');
      const applied = roleRunConfigApplied(role.runConfig, {
        modelId:
          args.modelId === null
            ? null
            : (args.modelId ?? composerBaseline.modelId),
        modeId: args.modeId ?? composerBaseline.modeId,
        configOptionValues,
      });
      if (!applied) throw new Error('role_changed');
    }
    let persistedMcp: unknown;
    if (Array.isArray(args.mcpServerIds)) {
      persistedMcp = args.mcpServerIds;
    } else {
      persistedMcp =
        pendingQueue.findLast((item) =>
          Array.isArray(item.acpSessionConfig?.mcpServerIds),
        )?.acpSessionConfig.mcpServerIds ?? previous.mcpServerIds;
      if (!Array.isArray(persistedMcp) && (started || pendingQueue.length > 0))
        persistedMcp = [];
    }
    const mcpServerIds = await raceWithAbort(
      sendSignal,
      selectMcp(persistedMcp),
    );
    sendSignal.throwIfAborted();
    if (sessions.get(state.id) !== state || !sessionControlsReady(state))
      throw new Error('session_not_ready');
    const inputConfig = {
      cliType: args.cliType,
      agentType: args.agentType,
      // Web `buildAgentPrompt`: the Role's instruction, then the task. The visible
      // input stays the user's own text.
      prompt: [started ? '' : (role?.promptPrefix ?? ''), text]
        .filter((part) => part.trim())
        .join('\n\n'),
      inputBlocks: [
        ...(text
          ? [{ type: 'text', text, ...(spans?.length ? { spans } : {}) }]
          : []),
        ...attachments,
      ],
      // An explicit pick wins; otherwise the turn inherits what the session
      // already used (including ACP runtime updates and queued turns), and an
      // unset value leaves the machine on its default.
      modeId: args.modeId ?? composerBaseline.modeId,
      modelId:
        args.modelId === null
          ? undefined
          : (args.modelId ?? composerBaseline.modelId),
      configOptionValues: Object.keys(configOptionValues).length
        ? configOptionValues
        : undefined,
      mcpServerIds,
      taskToolsEnabled: previous.taskToolsEnabled ?? false,
      agentRoleId: role ? role.id : composerBaseline.agentRoleId,
      agentRoleRevision: role
        ? role.revision
        : composerBaseline.agentRoleRevision,
      ...(role?.runConfig.memory ? { memory: role.runConfig.memory } : {}),
      ...(role
        ? {
            agentRoleSnapshot: {
              id: role.id,
              revision: role.revision,
              name: role.name,
              emoji: role.emoji,
            },
          }
        : {}),
      ...(targetId ? { agentConfigId: targetId } : { resume: args.resume }),
    };
    if (args.agentRoleId === null) {
      // An explicit None: the conversation no longer runs as its Role.
      inputConfig.agentRoleId = null;
      inputConfig.agentRoleRevision = undefined;
    } else if (!role && composerBaseline.agentRoleId) {
      const previousOptions = previous.configOptionValues ?? {};
      const isIndependentPlan = (key: string) =>
        key === 'plan_mode' || key === 'collaboration_mode';
      const nonPlanCurrent = Object.entries(configOptionValues).filter(
        ([key]) => !isIndependentPlan(key),
      );
      const nonPlanPrevious = Object.entries(previousOptions).filter(
        ([key]) => !isIndependentPlan(key),
      );
      const changed =
        ['cliType', 'agentType', 'modelId', 'modeId'].some(
          (key) =>
            inputConfig[key as keyof typeof inputConfig] !== previous[key],
        ) ||
        JSON.stringify(inputConfig.mcpServerIds) !==
          JSON.stringify(previous.mcpServerIds ?? []) ||
        nonPlanCurrent.length !== nonPlanPrevious.length ||
        nonPlanCurrent.some(([key, value]) => previousOptions[key] !== value);
      if (changed) {
        // A changed run configuration no longer represents the frozen Role.
        inputConfig.agentRoleId = null;
        inputConfig.agentRoleRevision = undefined;
      }
    }
    const history = historyMetadataRows(state);
    let lastUser = -1;
    for (let i = history.length - 1; i >= 0; i -= 1) {
      if (history[i]?.role === 'user') {
        lastUser = i;
        break;
      }
    }
    let hasReplyAfterLastUser = false;
    if (lastUser >= 0) {
      for (let i = lastUser + 1; i < history.length; i += 1) {
        if (history[i]?.role === 'assistant') {
          hasReplyAfterLastUser = true;
          break;
        }
      }
    }
    // Re-evaluate after attachment upload and mention expansion. A completed
    // target must follow the ordinary dispatch/queue path, never orphan a guide.
    const activeAssistant = activeAssistantTurn(history);
    const guide =
      requestedTarget && !targetId && activeAssistant?.id === requestedTarget
        ? activeAssistant
        : undefined;
    const queued =
      !guide &&
      (args.queue === true ||
        pendingQueue.length > 0 ||
        Boolean(activeAssistant) ||
        (lastUser >= 0 &&
          ['pending', 'seen', 'processing'].includes(
            history[lastUser].status,
          ) &&
          !hasReplyAfterLastUser));
    if (!targetIsCurrent(state))
      return { id, state: 'not_sent', reason: 'workspace_changed' };
    const intentInputConfig = queued
      ? { ...inputConfig, chainDepth: 0 }
      : inputConfig;
    const e2eeIntent = args.signTurnIntent
      ? await raceWithAbort(
          sendSignal,
          args.signTurnIntent({
            workspaceId: state.workspace,
            targetMachineId: args.machineId,
            sessionId: state.id,
            userTurnId: id,
            inputConfig: intentInputConfig,
          }),
        )
      : undefined;
    sendSignal.throwIfAborted();
    if (!targetIsCurrent(state))
      return { id, state: 'not_sent', reason: 'workspace_changed' };
    // A targeted Steer is still a Steer when its target has ended. Only
    // the owner may decide whether to preserve it or run a follow-up.
    const directTarget = !targetId
      ? (args.steerTarget ?? requestedTarget)
      : undefined;
    if (
      (!queued || directTarget) &&
      !e2eeIntent &&
      args.queueHost?.ownsInput?.() &&
      (!args.guide || !!directTarget) &&
      !getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace)
    ) {
      const host = args.queueHost;
      if (
        host.userId !== args.userId ||
        host.machineId !== args.machineId ||
        !host.current() ||
        !canRepairHandoff(state, args.machineId) ||
        (state.target?.backend === 'roost' && state.target.encrypted)
      )
        return { id, state: 'not_sent', reason: 'session_owner_changed' };
      return {
        id,
        state: 'prepared',
        ...prepareDispatch(
          {
            workspaceId: state.workspace,
            sessionId: state.id,
            machineId: args.machineId,
            userId: args.userId,
          },
          {
            action: 'dispatch',
            inputId: id,
            historyBackend: state.target?.backend ?? 'loro',
            body: {
              task: queueTaskPreview(text, attachments),
              acpSessionConfig: inputConfig,
            },
            expectedTurnId: directTarget,
          },
        ),
      };
    }
    if (state.target?.backend === 'roost') {
      const roostTarget = currentRoostTarget(state);
      if (!roostTarget || roostTarget.machineId !== args.machineId)
        return { id, state: 'not_sent', reason: 'session_owner_changed' };
      const isEncryptedRoost = Boolean(
        roostTarget.encrypted ||
        getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
      );
      if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
        return { id, state: 'not_sent', reason: 'roost_input_unsupported' };
      }
      if (isLocallyReadOnlyRoost(state)) {
        return { id, state: 'not_sent', reason: 'workspace_read_only' };
      }
      if (
        !state.roostReader ||
        (!queued && roostTarget.protocolSupported === false)
      )
        return { id, state: 'not_sent', reason: 'roost_input_unsupported' };
      if (!queued) {
        const prepared = buildPendingUserHistoryEntry({
          userId: args.userId,
          inputBlocks: inputConfig.inputBlocks,
          timestamp,
          status: guide ? 'pending_apply' : 'pending',
          inputConfig,
        });
        if (!prepared)
          return { id, state: 'not_sent', reason: 'invalid_message' };
        const entry = parseHistoryWrite(HistoryEntryWriteSchema, {
          ...prepared,
          id,
          ...(e2eeIntent ? { e2eeIntent } : {}),
        });
        sendSignal.throwIfAborted();
        try {
          await persistRoostControlReceipt(state, id, args.userId!, guide?.id);
        } catch (error) {
          if (isControlReceiptReadOnlyError(error)) {
            return { id, state: 'not_sent', reason: 'workspace_read_only' };
          }
          throw error;
        }
        sendSignal.throwIfAborted();
        if (!targetIsCurrent(state))
          return { id, state: 'not_sent', reason: 'workspace_changed' };
        let accepted: Awaited<
          ReturnType<typeof state.roostReader.acceptUserTurn>
        >;
        // Local history can commit before the pending upload marker is pinned.
        // Reconcile unexpected failures by ID even if acceptUserTurn never returns.
        writeStarted = true;
        try {
          accepted = await state.roostReader.acceptUserTurn(entry);
        } catch (error) {
          if (isRoostReadOnlyError(error)) {
            return { id, state: 'not_sent', reason: 'workspace_read_only' };
          }
          if (error instanceof RoostCloudHistoryRequestError) {
            return {
              id,
              state: 'not_sent',
              reason: roostRequestFailureReason(error),
            };
          }
          if (isRoostTerminalError(error)) {
            return {
              id,
              state: 'not_sent',
              reason: extractRoostErrorCode(error) ?? 'upload_failed',
            };
          }
          throw error;
        }
        scheduleEmit(state, state.status);
        if (guide) {
          state.steerReceipts ??= new Map();
          state.steerReceipts.set(id, {
            targetId: guide.id,
            state: 'confirming',
          });
          sendObserver(state.id);
          void steerTurn(state, args.machineId, {
            sessionId: state.id,
            expectedTurnId: guide.id,
            userTurnId: id,
            userId: args.userId,
            timestamp,
            inputConfig,
            ...(e2eeIntent ? { e2eeIntent } : {}),
          })
            .catch(() => ({ state: 'not_applied' }))
            .then((result) => {
              if (args.backgroundTaskId)
                state.emit({
                  type: 'sessionCache',
                  sessionId: state.id,
                  backgroundWork: {
                    id: args.backgroundTaskId,
                    state: result.state === 'applied' ? 'completed' : 'failed',
                  },
                });
            });
          return { id, state: 'uploaded', awaitingGuide: true };
        }
        if (state.backgroundWork) {
          state.emit({
            type: 'sessionCache',
            sessionId: state.id,
            backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
          });
        }
        state.backgroundWork = args.backgroundTaskId
          ? { id: args.backgroundTaskId, turnId: id }
          : undefined;
        let acked = false;
        try {
          acked = await accepted.waitForUploadAck(
            ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS,
            sendSignal,
          );
        } catch (error) {
          if (isRoostReadOnlyError(error)) {
            state.uncertainIds.add(id);
            return { id, state: 'unknown', reason: 'workspace_read_only' };
          }
          if (error instanceof RoostCloudHistoryRequestError) {
            // The turn is already persisted locally in IndexedDB's pending upload queue,
            // so never claim not_sent (which would wedge native Outbox via waitingLanded).
            state.uncertainIds.add(id);
            return {
              id,
              state: 'unknown',
              reason: roostRequestFailureReason(error),
            };
          }
          if (isRoostTerminalError(error)) {
            state.uncertainIds.add(id);
            return {
              id,
              state: 'unknown',
              reason: extractRoostErrorCode(error) ?? 'upload_failed',
            };
          }
          throw error;
        }
        if (!acked) {
          state.uncertainIds.add(id);
          enqueuePendingRoostDispatch(state, {
            turnId: id,
            waitForUploadAck: accepted.waitForUploadAck,
          });
          return { id, state: 'uploaded' };
        }
        state.uncertainIds.delete(id);
        uploaded = true;
        const prepareCancel = new AbortController();
        const prepareSignal = AbortSignal.any([
          sendSignal,
          prepareCancel.signal,
        ]);
        const preparedReply = prepareRpcReply(
          state.workspace,
          args.machineId,
          () => sessionGrant(state),
          prepareSignal,
          DISPATCH_RPC_TIMEOUT_MS,
        );
        preparedReply.catch(() => {});
        try {
          const latest = currentRoostTarget(state)?.latestUserMsgId;
          if (!(await isNewerRoostPointer(state, latest, id))) {
            await state.markDispatch(state.id, id);
          }
          if (sessions.get(state.id) !== state)
            throw new Error('runtime_replaced');
        } catch (error) {
          prepareCancel.abort();
          throw error;
        }
        scheduleEmit(state, state.ready ? 'live' : state.status);
        try {
          const rpcSignal = AbortSignal.any([
            sendSignal,
            AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
          ]);
          const reply = await raceWithAbort(
            rpcSignal,
            machineRpc(
              state.workspace,
              args.machineId,
              'session/dispatch-turn',
              {
                sessionId: state.id,
                userTurnId: id,
                userId: args.userId,
                timestamp,
                inputConfig,
                ...(e2eeIntent ? { e2eeIntent } : {}),
              },
              () => sessionGrant(state),
              rpcSignal,
              undefined,
              DISPATCH_RPC_TIMEOUT_MS,
              undefined,
              preparedReply,
            ),
          );
          const rpcResult = reply.result as { accepted?: boolean } | undefined;
          if (rpcResult?.accepted) {
            markRpcDelivered(state, id);
            return { id, state: 'accepted' };
          }
        } catch {
          prepareCancel.abort();
        }
        return { id, state: 'accepted', rpcAccepted: false };
      }
    }
    if (queued) {
      if (
        !e2eeIntent &&
        args.queueHost &&
        state.doc.getMovableList('mq').length === 0
      ) {
        const host = args.queueHost;
        if (
          host.machineId !== args.machineId ||
          host.userId !== args.userId ||
          !host.current()
        )
          return { id, state: 'not_sent', reason: 'session_owner_changed' };
        // Pin the transport before the RPC, so even a process kill between
        // acceptance and reply cannot route a retry to mq or dispatch-turn.
        // The marker carries no prompt, configuration or file references.
        writeStarted = true;
        const pinned = await appendStagedQueueUpdate(
          state,
          (staged) => {
            sendSignal.throwIfAborted();
            if (
              !host.current() ||
              hasHostOffer(staged, id) ||
              staged.getMovableList('mq').length
            )
              return { changed: false };
            staged.getMap('inputQueueOffers').set(id, {
              machineId: host.machineId,
              userId: host.userId,
              workspaceId: state.workspace,
              sessionId: state.id,
              backend: state.target?.backend ?? 'loro',
            });
            return { changed: true, turnId: id };
          },
          { bumpQueueWatermark: false },
        );
        if (pinned !== 'ok') throw new Error('queue_unconfirmed');
        sendSignal.throwIfAborted();
        const receipt = await queueOperation(
          state,
          host,
          {
            action: 'enqueue',
            inputId: id,
            body: {
              task: queueTaskPreview(text, attachments),
              acpSessionConfig: intentInputConfig,
            },
          },
          'enqueue:' + id,
          sendSignal,
        );
        if (receipt.state !== 'accepted')
          return {
            id,
            state: 'unknown',
            reason: receipt.outcome ?? 'queue_unconfirmed',
          };
        state.uncertainIds.delete(id);
        return { id, state: 'queued', revisionId: receipt.revisionId };
      }
      if (state.doc.getList('inputQueue').length)
        return { id, state: 'not_sent', reason: 'queue_owner_unavailable' };
      const writeQueue = async (): Promise<SendTurnResult> => {
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        sendSignal.throwIfAborted();
        await stageSessionDocWrite(
          state.doc,
          async ({ staged, before, markAppending, markCommitted }) => {
            if (!targetIsCurrent(state)) throw new Error('workspace_changed');
            sendSignal.throwIfAborted();
            staged
              .getMap('humanInputReceipts')
              .set(id, { userId: args.userId!.trim() });
            const item = staged
              .getMovableList('mq')
              .pushContainer(new LoroMap());
            for (const [key, value] of Object.entries({
              task: queueTaskPreview(text, attachments),
              userId: args.userId,
              userTurnId: id,
              timestamp,
              ...(e2eeIntent ? { e2eeIntent } : {}),
            }))
              item.set(key, value);
            const config = item.setContainer('acpSessionConfig', new LoroMap());
            for (const [key, value] of Object.entries({
              ...inputConfig,
              chainDepth: 0,
            }))
              if (value !== undefined) config.set(key, value);
            staged.commit();
            const update = staged.export({ mode: 'update', from: before });
            sendSignal.throwIfAborted();
            writeStarted = true;
            markAppending();
            const result = await state.client.append({
              part: {
                contentType: 'application/octet-stream',
                body: encodeFrame(update),
              },
            });
            if (!result.ok) throw new Error(result.result.code);
            state.doc.import(update);
            markCommitted();
          },
        );
        persistSessionDocIfManaged(state);
        state.uncertainIds.delete(id);
        uploaded = true;
        await state.markDispatch(state.id, id, true);
        scheduleEmit(state, state.status);
        return { id, state: 'queued' };
      };
      return await writeQueue();
    }
    sendSignal.throwIfAborted();
    const senderUserId = args.userId;
    await stageSessionDocWrite(
      state.doc,
      async ({ staged, before, markAppending, markCommitted }) => {
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        sendSignal.throwIfAborted();
        staged
          .getMap('humanInputReceipts')
          .set(id, { userId: senderUserId.trim() });
        if (guide)
          staged
            .getMap('lodySteerLinks')
            .set(id, { targetId: guide.id, mode: 'native' });
        appendUserTurn(
          staged,
          id,
          text,
          senderUserId,
          inputConfig,
          timestamp,
          guide ? 'pending_apply' : 'pending',
          e2eeIntent,
        );
        const update = staged.export({ mode: 'update', from: before });
        sendSignal.throwIfAborted();
        writeStarted = true;
        markAppending();
        const result = await state.client.append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(update),
          },
        });
        if (!result.ok) throw new Error(result.result.code);
        state.doc.import(update);
        markCommitted();
      },
    );
    persistSessionDocIfManaged(state);
    state.uncertainIds.delete(id);
    uploaded = true;
    if (guide) {
      state.steerReceipts ??= new Map();
      state.steerReceipts.set(id, { targetId: guide.id, state: 'confirming' });
      sendObserver(state.id);
      // History is durable; receipt tracking belongs to this message, not the
      // session-wide write lock. A later guide can be persisted while RPC waits.
      void steerTurn(state, args.machineId, {
        sessionId: state.id,
        expectedTurnId: guide.id,
        userTurnId: id,
        userId: args.userId,
        timestamp,
        inputConfig,
        ...(e2eeIntent ? { e2eeIntent } : {}),
      })
        .catch(() => ({ state: 'not_applied' }))
        .then((result) => {
          if (args.backgroundTaskId)
            state.emit({
              type: 'sessionCache',
              sessionId: state.id,
              backgroundWork: {
                id: args.backgroundTaskId,
                state: result.state === 'applied' ? 'completed' : 'failed',
              },
            });
        });
      return { id, state: 'uploaded', awaitingGuide: true };
    }
    if (state.backgroundWork) {
      state.emit({
        type: 'sessionCache',
        sessionId: state.id,
        backgroundWork: { id: state.backgroundWork.id, state: 'failed' },
      });
    }
    state.backgroundWork = args.backgroundTaskId
      ? { id: args.backgroundTaskId, turnId: id }
      : undefined;
    // Overlap RPC reply-stream creation with markDispatch so the extra PUT does not sit on the critical path.
    const prepareCancel = new AbortController();
    const prepareSignal = AbortSignal.any([sendSignal, prepareCancel.signal]);
    const preparedReply = prepareRpcReply(
      state.workspace,
      args.machineId,
      () => sessionGrant(state),
      prepareSignal,
      DISPATCH_RPC_TIMEOUT_MS,
    );
    preparedReply.catch(() => {});
    try {
      await state.markDispatch(state.id, id);
      if (sessions.get(state.id) !== state) throw new Error('runtime_replaced');
    } catch (error) {
      prepareCancel.abort();
      throw error;
    }
    scheduleEmit(state, 'live');
    // Both :s:<id> and :meta.latestUserMsgId are durable. Accelerate via Machine RPC
    // best-effort; offline/sleeping computers or transient RPC errors never block send.
    try {
      const rpcSignal = AbortSignal.any([
        sendSignal,
        AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
      ]);
      const reply = await raceWithAbort(
        rpcSignal,
        machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            sessionId: state.id,
            userTurnId: id,
            userId: args.userId,
            timestamp,
            inputConfig,
            ...(e2eeIntent ? { e2eeIntent } : {}),
          },
          () => sessionGrant(state),
          rpcSignal,
          undefined,
          DISPATCH_RPC_TIMEOUT_MS,
          undefined,
          preparedReply,
        ),
      );
      const rpcResult = reply.result as { accepted?: boolean } | undefined;
      if (rpcResult?.accepted) {
        markRpcDelivered(state, id);
        return { id, state: 'accepted' };
      }
    } catch {
      prepareCancel.abort();
      // Durable dispatch pointer already landed; fall through as accepted without RPC ACK.
    }
    return { id, state: 'accepted', rpcAccepted: false };
  } catch (error) {
    let delivery: 'not_sent' | 'unknown' | 'uploaded' = 'not_sent';
    if (
      writeStarted ||
      (error instanceof Error && error.message === 'input_already_pending')
    ) {
      delivery = 'unknown';
      if (writeStarted && !uploaded) state.uncertainIds.add(id);
    }
    if (uploaded) delivery = 'uploaded';
    let reason = error instanceof Error ? error.message : 'send_failed';
    if (!writeStarted && sendSignal.aborted && !state.controller.signal.aborted)
      reason = 'send_timeout';
    return {
      id,
      state: delivery,
      reason,
    };
  } finally {
    // A released session may already belong to a later control or edit.
    if (holdsSession) state.sending = false;
    if (state.sendingId === id) state.sendingId = undefined;
    releaseDoc();
  }
}

export async function controlTurn(
  args: {
    action: 'stop' | 'steer';
    sessionId: string;
    machineId: string;
    turnId: string;
    messageId?: string;
    queueSourceCid?: string;
    queueSourceRevision?: string;
    queueOperationId?: string;
    interrupt?: boolean;
  },
  options?: {
    queueHost?: QueueHost;
    supportsOperationInbox?: boolean;
    signTurnIntent?: TurnIntentSigner;
  },
): Promise<ControlTurnResult> {
  const state = active;
  if (
    !state ||
    state.id !== args.sessionId ||
    !sessionControlsReady(state) ||
    state.sending
  )
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  if (
    state.target?.backend === 'roost' &&
    state.target.machineId !== args.machineId
  )
    throw new Error('session_owner_changed');
  if (
    !['stop', 'steer'].includes(args.action) ||
    typeof args.machineId !== 'string' ||
    !args.machineId.trim() ||
    typeof args.turnId !== 'string' ||
    !args.turnId.trim()
  )
    throw new Error('invalid_control');
  const history = historyList(state);
  const historyMeta = historyMetadataRows(state);
  const activeTurn = activeAssistantTurn(historyMeta);
  if (!activeTurn || activeTurn.id !== args.turnId)
    throw new Error('stale_turn');
  const haltReason = e2eeHaltCodeForWorkspace(state.workspace);
  if (haltReason) {
    throw new Error(haltReason);
  }
  if (state.target?.backend === 'roost') {
    if (isLocallyReadOnlyRoost(state)) {
      throw new Error('workspace_read_only');
    }
  } else {
    const e2eeSession = getE2eeRpcSession();
    if (
      e2eeSession?.isWorkspaceEncrypted(state.workspace) &&
      !e2eeSession.canWriteWorkspace(state.workspace)
    ) {
      throw new Error('workspace_read_only');
    }
  }
  yieldBackgroundRecovery(state);
  state.sending = true;
  let trackedSteerId: string | undefined;
  const releaseDoc = holdDoc(state);
  try {
    let params: Record<string, unknown> = {
      sessionId: state.id,
      turnId: args.turnId,
    };
    if (args.action === 'steer') {
      if (typeof args.messageId !== 'string' || !args.messageId.trim())
        throw new Error('invalid_message');
      const owned = hostQueue(state.doc).find(
        (item) => item.userTurnId === args.messageId,
      );
      if (
        hostRevision(args.queueSourceCid) ||
        owned ||
        hasHostOffer(state.doc, args.messageId)
      ) {
        const host = options?.queueHost;
        if (
          !host ||
          !owned ||
          host.machineId !== args.machineId ||
          owned.machineId !== args.machineId ||
          owned.userId !== host.userId ||
          owned.$cid !== args.queueSourceCid ||
          owned.$queueRevision !== args.queueSourceRevision
        )
          return { state: 'not_applied', reason: 'revision_changed' };
        const id = owned.paused
          ? 'queue-resend:' + owned.userTurnId
          : owned.userTurnId;
        const action = args.interrupt ? 'interrupt' : 'steer';
        // Each tap is an independent decision. Recovery inspects inputQueueClaims
        // by source revision and never repeats a move with a new operation ID.
        const receipt = await queueOperation(
          state,
          host,
          { action, revisionId: owned.$cid, expectedTurnId: args.turnId },
          args.queueOperationId ?? crypto.randomUUID(),
        );
        if (receipt.state === 'rejected')
          return { state: 'not_applied', reason: receipt.outcome };
        if (
          receipt.destinationId !== id ||
          receipt.inputId !== owned.userTurnId
        )
          return { state: 'unknown', reason: 'queue_unconfirmed' };
        if (args.interrupt) return { state: 'waiting' };
        if (receipt.state !== 'queue_consumed')
          return { state: 'unknown', reason: 'queue_unconfirmed' };
        const delivery =
          receipt.outcome === 'applied'
            ? 'accepted'
            : ['no-active-turn', 'not-applied', 'unsupported'].includes(
                  receipt.outcome ?? '',
                )
              ? 'waiting'
              : 'unknown';
        state.steerReceipts ??= new Map();
        state.steerReceipts.set(id, { targetId: args.turnId, state: delivery });
        state.emit({
          type: 'sessionCache',
          sessionId: state.id,
          steerReceipt: {
            inputId: id,
            targetId: args.turnId,
            queueOperationId: receipt.operationId,
            delivery,
          },
        });
        if (delivery === 'accepted') return { state: 'applied' };
        if (delivery === 'waiting') return { state: 'waiting' };
        return { state: 'unknown', reason: 'queue_unconfirmed' };
      }
      const queue = state.doc.getMovableList('mq');
      const index = findQueueItemIndex(queue, args.messageId);
      const entryIndex = historyMeta.findIndex(
        (item) => item.id === args.messageId,
      );
      const entry =
        entryIndex >= 0 ? materializeEntryAt(history, entryIndex) : undefined;
      const linked = state.doc.getMap('lodySteerLinks').get(args.messageId);
      if (
        entry &&
        (entry.role !== 'user' ||
          entry.status !== 'pending' ||
          (entry.inputConfig?._lodyDeliveryKind !== 'steer' && !linked) ||
          historyMeta.some(
            (item) =>
              item.role === 'assistant' && item.userTurnId === args.messageId,
          ))
      )
        throw new Error('message_not_queued');
      const item = index >= 0 ? (queue.toJSON() as any[])[index] : undefined;
      const container = index >= 0 ? queue.get(index) : undefined;
      if (
        (args.queueSourceCid &&
          (!(container instanceof LoroMap) ||
            container.id !== args.queueSourceCid)) ||
        (args.queueSourceRevision &&
          (!item || args.queueSourceRevision !== queueRevision(item)))
      )
        throw new Error('message_not_queued');
      const itemTurnId =
        typeof item?.userTurnId === 'string' && item.userTurnId.trim()
          ? item.userTurnId.trim()
          : args.messageId;
      if (
        state.uncertainIds.has(args.messageId) ||
        state.uncertainIds.has(itemTurnId)
      )
        throw new Error('message_not_queued');
      const config = entry?.inputConfig ?? item?.acpSessionConfig;
      const userId = entry?.userId ?? item?.userId;
      const timestamp = entry?.timestamp ?? item?.timestamp;
      if (
        !config ||
        typeof config !== 'object' ||
        Array.isArray(config) ||
        typeof userId !== 'string' ||
        !userId ||
        typeof timestamp !== 'string' ||
        !timestamp
      )
        throw new Error('message_not_queued');
      if (args.interrupt && ((index !== 0 && item?.paused !== true) || entry))
        throw new Error('message_not_first');
      const expectedConfigJson = canonicalJson(config);
      const expectedQueueSnapshot: SteerQueueSnapshot = {
        cid: container instanceof LoroMap ? container.id : undefined,
        revision: item ? queueRevision(item) : undefined,
        messageId: args.messageId,
        itemTurnId,
        paused: item?.paused === true,
        userId,
        timestamp,
        task: item?.task,
        configJson: expectedConfigJson,
      };
      if (args.interrupt) {
        if (state.target?.backend === 'roost') {
          const roostTarget = currentRoostTarget(state);
          if (!roostTarget || !state.roostReader) {
            throw new Error('roost_input_unsupported');
          }
          const isEncryptedRoost = Boolean(
            roostTarget.encrypted ||
            getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
          );
          if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
            throw new Error('roost_input_unsupported');
          }
          if (isLocallyReadOnlyRoost(state)) {
            throw new Error('workspace_read_only');
          }
        }
        // Interrupt-and-send cancels the running turn and lets the CLI drain
        // the FIFO queue as an ordinary next turn. Keep the row only in the
        // queue (`steering: true`) until the CLI promotes it into history.
        const paused = item?.paused === true;
        const steerMessageId = paused
          ? `queue-resend:${itemTurnId}`
          : itemTurnId;
        let interruptKey = itemTurnId;
        trackedSteerId = interruptKey;
        state.interruptSteers ??= new Map();
        state.interruptSteers.set(interruptKey, {
          targetId: args.turnId,
          inFlight: true,
        });
        scheduleEmit(state, state.status);
        const existingReceipt = state.doc
          .getMap('humanInputReceipts')
          .get(steerMessageId) as { userId?: string } | undefined;
        const hasStaleSteerMeta =
          '_lodyDeliveryKind' in config ||
          '_lodySteerTarget' in config ||
          '_lodySteerMode' in config;
        const needsQueuePrep =
          paused ||
          existingReceipt?.userId !== userId.trim() ||
          hasStaleSteerMeta ||
          (Boolean(options?.signTurnIntent) &&
            typeof item?.e2eeIntent !== 'string');
        if (needsQueuePrep) {
          const cleanInterruptConfig = { ...config };
          delete cleanInterruptConfig._lodyDeliveryKind;
          delete cleanInterruptConfig._lodySteerTarget;
          delete cleanInterruptConfig._lodySteerMode;
          delete cleanInterruptConfig.e2eeIntent;
          const interruptIntent = options?.signTurnIntent
            ? await options.signTurnIntent({
                workspaceId: state.workspace,
                targetMachineId: args.machineId,
                sessionId: state.id,
                userTurnId: steerMessageId,
                inputConfig: cleanInterruptConfig,
              })
            : undefined;
          await stageSessionDocWrite(
            state.doc,
            async ({ staged, before, markAppending, markCommitted }) => {
              if (active !== state || !targetIsCurrent(state))
                throw new Error('workspace_changed');
              const stagedQueue = staged.getMovableList('mq');
              const stagedIndex = findQueueItemIndex(
                stagedQueue,
                args.messageId!,
              );
              if (stagedIndex < 0) throw new Error('message_not_queued');
              const stagedHistory = staged.getList('history');
              for (let i = stagedHistory.length - 1; i >= 0; i--) {
                const hist = stagedHistory.get(i);
                if (
                  hist instanceof LoroMap &&
                  (hist.get('id') === args.messageId ||
                    hist.get('id') === steerMessageId)
                ) {
                  throw new Error('message_not_first');
                }
              }
              const rawQueued = stagedQueue.get(stagedIndex);
              if (!(rawQueued instanceof LoroMap))
                throw new Error('invalid_queue');
              const latestPaused = rawQueued.get('paused') === true;
              if (stagedIndex !== 0 && !latestPaused)
                throw new Error('message_not_first');
              if (!queuedItemMatchesSnapshot(rawQueued, expectedQueueSnapshot))
                throw new Error('message_not_queued');
              const rawQueuedConfig = rawQueued.get('acpSessionConfig');
              if (!(rawQueuedConfig instanceof LoroMap))
                throw new Error('invalid_queue');
              if (stagedIndex > 0 && latestPaused)
                stagedQueue.move(stagedIndex, 0);
              const targetIndex =
                stagedIndex > 0 && latestPaused ? 0 : stagedIndex;
              const queued = stagedQueue.get(targetIndex);
              if (!(queued instanceof LoroMap))
                throw new Error('invalid_queue');
              const queuedConfig = queued.get('acpSessionConfig');
              if (!(queuedConfig instanceof LoroMap))
                throw new Error('invalid_queue');
              if (latestPaused) {
                queued.delete('paused');
                queued.set('userTurnId', steerMessageId);
              }
              if (interruptIntent) {
                queued.set('e2eeIntent', interruptIntent);
              }
              staged
                .getMap('humanInputReceipts')
                .set(steerMessageId, { userId: userId.trim() });
              queuedConfig.delete('_lodyDeliveryKind');
              queuedConfig.delete('_lodySteerTarget');
              queuedConfig.delete('_lodySteerMode');
              queuedConfig.delete('e2eeIntent');
              staged.commit();
              const interruptUpdate = staged.export({
                mode: 'update',
                from: before,
              });
              state.uncertainIds.add(itemTurnId);
              markAppending();
              const uploaded = await state.client.append({
                part: {
                  contentType: 'application/octet-stream',
                  body: encodeFrame(interruptUpdate),
                },
              });
              if (!uploaded.ok) {
                if (isDeterministicNonExecutionCode(uploaded.result.code)) {
                  state.uncertainIds.delete(itemTurnId);
                }
                throw new Error('steer_unconfirmed');
              }
              state.uncertainIds.delete(itemTurnId);
              state.doc.import(interruptUpdate);
              markCommitted();
            },
          );
          persistSessionDocIfManaged(state);
          if (steerMessageId !== itemTurnId) {
            state.interruptSteers.delete(interruptKey);
            interruptKey = steerMessageId;
            state.interruptSteers.set(interruptKey, {
              targetId: args.turnId,
              inFlight: true,
            });
            trackedSteerId = interruptKey;
          }
          scheduleEmit(state, state.status);
        }
        const reply = await machineRpc(
          state.workspace,
          args.machineId,
          'session/cancel',
          {
            sessionId: state.id,
            turnId: args.turnId,
            pauseInbox: false,
          },
          () => sessionGrant(state),
          AbortSignal.any([
            state.controller.signal,
            AbortSignal.timeout(35000),
          ]),
        );
        if (
          reply.error ||
          (reply.result as { success?: boolean })?.success !== true
        )
          throw new Error('steer_unconfirmed');
        const activeInterrupt = state.interruptSteers.get(interruptKey);
        if (activeInterrupt) {
          activeInterrupt.inFlight = false;
          activeInterrupt.settledAt = Date.now();
        }
        scheduleEmit(state, state.status);
        return { state: 'applied' };
      }
      if (state.target?.backend === 'roost') {
        const roostTarget = currentRoostTarget(state);
        if (
          !roostTarget ||
          roostTarget.protocolSupported === false ||
          !state.roostReader ||
          entry ||
          index < 0
        )
          throw new Error('message_not_queued');
        const isEncryptedRoost = Boolean(
          roostTarget.encrypted ||
          getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
        );
        if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
          throw new Error('roost_input_unsupported');
        }
        if (isLocallyReadOnlyRoost(state)) {
          throw new Error('workspace_read_only');
        }
        const paused = item?.paused === true;
        const nativeSteerId = paused
          ? `queue-resend:${itemTurnId}`
          : itemTurnId;
        const cleanConfig = { ...config };
        delete cleanConfig._lodyDeliveryKind;
        delete cleanConfig.e2eeIntent;
        let steerIntent: string | undefined;
        if (options?.signTurnIntent) {
          steerIntent = await options.signTurnIntent({
            workspaceId: state.workspace,
            targetMachineId: args.machineId,
            sessionId: state.id,
            userTurnId: nativeSteerId,
            inputConfig: cleanConfig,
          });
        } else if (typeof item?.e2eeIntent === 'string') {
          steerIntent = item.e2eeIntent;
        }
        const prepared = buildPendingUserHistoryEntry({
          userId,
          inputBlocks: cleanConfig.inputBlocks ?? [
            { type: 'text', text: item.task },
          ],
          timestamp,
          status: 'pending_apply',
          inputConfig: cleanConfig,
        });
        if (!prepared) throw new Error('invalid_message');
        const input = parseHistoryWrite(HistoryEntryWriteSchema, {
          ...prepared,
          id: nativeSteerId,
          ...(steerIntent ? { e2eeIntent: steerIntent } : {}),
        });
        const verifyQueue = () => {
          if (active !== state || !targetIsCurrent(state))
            throw new Error('workspace_changed');
          const index = findQueueItemIndex(queue, args.messageId!);
          if (
            index < 0 ||
            !queuedItemMatchesSnapshot(queue.get(index), expectedQueueSnapshot)
          )
            throw new Error('message_not_queued');
        };
        verifyQueue();
        try {
          await persistRoostControlReceipt(
            state,
            nativeSteerId,
            userId,
            args.turnId,
          );
        } catch (error) {
          if (isControlReceiptReadOnlyError(error)) {
            throw new Error('workspace_read_only');
          }
          throw error;
        }
        verifyQueue();
        try {
          const accepted = await state.roostReader.acceptUserTurn(input);
          if (!accepted.active || accepted.turnId !== nativeSteerId)
            throw new Error('steer_unconfirmed');
        } catch (error) {
          if (isRoostReadOnlyError(error)) {
            throw new Error('workspace_read_only');
          }
          if (error instanceof RoostCloudHistoryRequestError) {
            throw new Error(roostRequestFailureReason(error));
          }
          throw error;
        }
        trackedSteerId = nativeSteerId;
        state.steerReceipts ??= new Map();
        state.steerReceipts.set(nativeSteerId, {
          targetId: args.turnId,
          state: 'confirming',
        });
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        const currentIndex = findQueueItemIndex(queue, args.messageId);
        if (currentIndex < 0) throw new Error('message_not_queued');
        await stageSessionDocWrite(
          state.doc,
          async ({ staged, before, markAppending, markCommitted }) => {
            if (active !== state || !targetIsCurrent(state))
              throw new Error('workspace_changed');
            const stagedQueue = staged.getMovableList('mq');
            const stagedIndex = findQueueItemIndex(
              stagedQueue,
              args.messageId!,
            );
            if (
              stagedIndex < 0 ||
              !queuedItemMatchesSnapshot(
                stagedQueue.get(stagedIndex),
                expectedQueueSnapshot,
              )
            ) {
              throw new Error('message_not_queued');
            }
            stagedQueue.delete(stagedIndex, 1);
            staged.commit();
            const removeUpdate = staged.export({
              mode: 'update',
              from: before,
            });
            state.uncertainIds.add(nativeSteerId);
            markAppending();
            const removed = await state.client.append({
              part: {
                contentType: 'application/octet-stream',
                body: encodeFrame(removeUpdate),
              },
            });
            if (!removed.ok) {
              if (isDeterministicNonExecutionCode(removed.result.code)) {
                state.uncertainIds.delete(nativeSteerId);
              }
              throw new Error('steer_unconfirmed');
            }
            state.uncertainIds.delete(nativeSteerId);
            state.doc.import(removeUpdate);
            markCommitted();
          },
        );
        persistSessionDocIfManaged(state);
        scheduleEmit(state, state.status);
        // Both writes have completed. As on Loro, the receipt owns a doc
        // lease, so release the session write lock in finally before it arrives.
        return steerTurn(state, args.machineId, {
          sessionId: state.id,
          expectedTurnId: args.turnId,
          userTurnId: nativeSteerId,
          userId,
          timestamp,
          inputConfig: cleanConfig,
          ...(steerIntent ? { e2eeIntent: steerIntent } : {}),
        });
      }
      const nativeSteerId =
        item?.paused === true ? `queue-resend:${itemTurnId}` : itemTurnId;
      // Move the same id atomically. pending_apply is durable intent, not delivery.
      // A lost append/RPC ACK must never trigger an automatic replay.
      const {
        _lodyDeliveryKind: _ignoredDeliveryKind,
        e2eeIntent: _ignoredConfigIntent,
        ...steerConfig
      } = config;
      let nativeSteerIntent: string | undefined;
      if (options?.signTurnIntent) {
        nativeSteerIntent = await options.signTurnIntent({
          workspaceId: state.workspace,
          targetMachineId: args.machineId,
          sessionId: state.id,
          userTurnId: nativeSteerId,
          inputConfig: steerConfig,
        });
      } else if (typeof item?.e2eeIntent === 'string') {
        nativeSteerIntent = item.e2eeIntent;
      } else if (typeof entry?.e2eeIntent === 'string') {
        nativeSteerIntent = entry.e2eeIntent;
      }
      const previousSteerReceipt = state.steerReceipts?.get(nativeSteerId);
      const restorePreWriteSteerReceipt = () => {
        state.uncertainIds.delete(itemTurnId);
        state.uncertainIds.delete(nativeSteerId);
        if (previousSteerReceipt) {
          state.steerReceipts?.set(nativeSteerId, previousSteerReceipt);
        } else {
          state.steerReceipts?.delete(nativeSteerId);
        }
        trackedSteerId = undefined;
      };
      await stageSessionDocWrite(
        state.doc,
        async ({ staged, before, markAppending, markCommitted }) => {
          if (active !== state || !targetIsCurrent(state))
            throw new Error('workspace_changed');
          const stagedQueue = staged.getMovableList('mq');
          const stagedIndex = findQueueItemIndex(stagedQueue, args.messageId!);
          const stagedHistory = staged.getList('history');
          let stagedEntryIndex = -1;
          let stagedEntry: LoroMap | undefined;
          let hasAssistantForMessage = false;
          for (let i = stagedHistory.length - 1; i >= 0; i--) {
            const candidate = stagedHistory.get(i);
            if (!(candidate instanceof LoroMap)) continue;
            const candidateRole = candidate.get('role');
            if (
              candidateRole === 'assistant' &&
              (candidate.get('userTurnId') === args.messageId ||
                candidate.get('userTurnId') === nativeSteerId)
            ) {
              hasAssistantForMessage = true;
              break;
            }
            if (
              stagedEntryIndex < 0 &&
              candidate.get('id') === args.messageId
            ) {
              stagedEntryIndex = i;
              stagedEntry = candidate;
            }
          }
          if (hasAssistantForMessage) throw new Error('message_not_queued');
          if (!entry) {
            if (stagedEntryIndex >= 0 || stagedIndex < 0)
              throw new Error('message_not_queued');
            const rawQueued = stagedQueue.get(stagedIndex);
            if (!(rawQueued instanceof LoroMap))
              throw new Error('invalid_queue');
            if (!queuedItemMatchesSnapshot(rawQueued, expectedQueueSnapshot))
              throw new Error('message_not_queued');
          } else {
            if (!stagedEntry) throw new Error('message_not_queued');
            const stagedLinked = staged
              .getMap('lodySteerLinks')
              .get(args.messageId!);
            const stagedInput = stagedEntry.get('inputConfig');
            const stagedDeliveryKind =
              stagedInput instanceof LoroMap
                ? stagedInput.get('_lodyDeliveryKind')
                : undefined;
            const latestInputConfig =
              stagedInput instanceof LoroMap
                ? stagedInput.toJSON()
                : stagedInput;
            if (
              stagedEntry.get('role') !== 'user' ||
              stagedEntry.get('status') !== 'pending' ||
              (stagedDeliveryKind !== 'steer' && !stagedLinked) ||
              stagedEntry.get('userId') !== userId ||
              stagedEntry.get('timestamp') !== timestamp ||
              canonicalJson(latestInputConfig) !== expectedConfigJson
            ) {
              throw new Error('message_not_queued');
            }
          }
          staged
            .getMap('humanInputReceipts')
            .set(nativeSteerId, { userId: userId.trim() });
          staged.getMap('lodySteerLinks').set(nativeSteerId, {
            targetId: args.turnId,
            mode: 'native',
          });
          if (!entry) {
            appendUserTurn(
              staged,
              nativeSteerId,
              item.task,
              userId,
              steerConfig,
              timestamp,
              'pending_apply',
              nativeSteerIntent,
            );
          } else {
            stagedEntry!.set('status', 'pending_apply');
            stagedEntry!.set('read', false);
            if (nativeSteerIntent)
              stagedEntry!.set('e2eeIntent', nativeSteerIntent);
          }
          if (stagedIndex >= 0) stagedQueue.delete(stagedIndex, 1);
          staged.commit();
          const nativeUpdate = staged.export({ mode: 'update', from: before });
          trackedSteerId = nativeSteerId;
          state.steerReceipts ??= new Map();
          state.steerReceipts.set(nativeSteerId, {
            targetId: args.turnId,
            state: 'confirming',
          });
          state.uncertainIds.add(itemTurnId);
          state.uncertainIds.add(nativeSteerId);
          markAppending();
          let uploaded: Awaited<ReturnType<typeof state.client.append>>;
          try {
            uploaded = await state.client.append({
              part: {
                contentType: 'application/octet-stream',
                body: encodeFrame(nativeUpdate),
              },
            });
          } catch (error) {
            if (
              isControlReceiptReadOnlyError(error) ||
              isRoostTerminalError(error)
            ) {
              restorePreWriteSteerReceipt();
            }
            throw error;
          }
          if (!uploaded.ok) {
            if (isDeterministicNonExecutionCode(uploaded.result.code)) {
              restorePreWriteSteerReceipt();
            }
            throw new Error('steer_unconfirmed');
          }
          state.uncertainIds.delete(itemTurnId);
          state.uncertainIds.delete(nativeSteerId);
          state.doc.import(nativeUpdate);
          markCommitted();
        },
      );
      persistSessionDocIfManaged(state);
      scheduleEmit(state, state.status);
      params = {
        sessionId: state.id,
        expectedTurnId: args.turnId,
        userTurnId: nativeSteerId,
        userId,
        timestamp,
        inputConfig: steerConfig,
        ...(nativeSteerIntent ? { e2eeIntent: nativeSteerIntent } : {}),
      };
      // Release the write lock in finally while this message awaits its receipt.
      return steerTurn(state, args.machineId, params);
    }
    const reply = await machineRpc(
      state.workspace,
      args.machineId,
      'session/cancel',
      params,
      () => sessionGrant(state),
      AbortSignal.any([state.controller.signal, AbortSignal.timeout(35000)]),
    );
    if (reply.error) throw new Error(reply.error.message ?? 'control_failed');
    const result = reply.result as
      { success?: boolean; error?: string } | undefined;
    if (result?.success !== true)
      throw new Error(result?.error ?? 'stop_failed');
    clearInterruptSteers(state);
    return { state: 'stopped' };
  } catch (error) {
    if (args.action === 'steer' && args.interrupt) {
      if (trackedSteerId) {
        state.interruptSteers?.delete(trackedSteerId);
        if (args.messageId) state.interruptSteers?.delete(args.messageId);
      }
    } else if (
      args.action === 'steer' &&
      trackedSteerId &&
      state.steerReceipts?.has(trackedSteerId)
    ) {
      state.steerReceipts?.set(trackedSteerId, {
        targetId: args.turnId,
        state: 'unknown',
      });
    }
    throw error;
  } finally {
    state.sending = false;
    scheduleEmit(state, state.status);
    releaseDoc();
  }
}

async function promoteUndeliveredSteer(
  state: SessionState,
  machineId: string,
  params: Record<string, unknown>,
) {
  const current = () =>
    sessions.get(state.id) === state &&
    targetIsCurrent(state) &&
    !state.controller.signal.aborted;
  if (!current()) return false;
  const promoted = await stageSessionDocWrite(
    state.doc,
    async ({ staged, before, markAppending, markCommitted }) => {
      if (!current()) return false;
      const history = staged.getList('history');
      const copies: LoroMap[] = [];
      let found = false;
      for (let i = history.length - 1; i >= 0; i--) {
        const entry = history.get(i);
        if (readField(entry, 'id') !== params.userTurnId) continue;
        // One applied or terminal copy vetoes legacy dispatch repair.
        const status = readField(entry, 'status');
        if (
          readField(entry, 'role') !== 'user' ||
          readField(entry, 'userId') !== params.userId ||
          readField(readField(entry, 'inputConfig'), '_lodyDeliveryKind') ===
            'steer'
        )
          return false;
        found = true;
        if (status === 'pending' || status === 'seen') continue;
        if (!(entry instanceof LoroMap) || status !== 'pending_apply')
          return false;
        copies.push(entry);
      }
      if (!copies.length) return found;
      for (const entry of copies) {
        entry.set('status', 'pending');
        entry.set('read', false);
      }
      staged.commit();
      const update = staged.export({ mode: 'update', from: before });
      markAppending();
      const uploaded = await state.client
        .append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(update),
          },
        })
        .catch(() => null);
      if (
        !uploaded?.ok ||
        sessions.get(state.id) !== state ||
        !targetIsCurrent(state)
      )
        return false;
      state.doc.import(update);
      markCommitted();
      return true;
    },
  );
  if (!promoted || !current()) return false;
  persistSessionDocIfManaged(state);
  scheduleEmit(state, state.status);
  // A newer producer can publish metadata while the history append or
  // the serialized metadata write is waiting. Check both at activation.
  const eligible = (latest?: string) => {
    if (!current()) return false;
    const rows = historyMetadataRows(state);
    const index = rows.findIndex((row) => row.id === params.userTurnId);
    if (index < 0 || !['pending', 'seen'].includes(rows[index]!.status))
      return false;
    if (
      latest &&
      latest !== params.userTurnId &&
      !rows
        .slice(0, index)
        .some((row) => row.role === 'user' && row.id === latest)
    )
      return false;
    return !rows
      .slice(index + 1)
      .some((row) => row.role === 'user' && row.status !== 'pending_apply');
  };
  if (!eligible()) return false;
  await state.markDispatch(state.id, String(params.userTurnId), false, {
    machineId,
    eligible,
  });
  if (!eligible()) return true;
  const reply = await machineRpc(
    state.workspace,
    machineId,
    'session/dispatch-turn',
    {
      sessionId: state.id,
      userTurnId: params.userTurnId,
      userId: params.userId,
      timestamp: params.timestamp,
      inputConfig: params.inputConfig,
      ...(params.e2eeIntent ? { e2eeIntent: params.e2eeIntent } : {}),
    },
    () => sessionGrant(state),
    AbortSignal.any([state.controller.signal, AbortSignal.timeout(15000)]),
  ).catch(() => null);
  const rpcResult = reply?.result as { accepted?: boolean } | undefined;
  if (rpcResult?.accepted && current()) {
    markRpcDelivered(state, String(params.userTurnId));
  }
  return true;
}

async function steerTurn(
  state: SessionState,
  machineId: string,
  params: Record<string, unknown>,
): Promise<ControlTurnResult> {
  const releaseDoc = holdDoc(state);
  try {
    state.steerReceipts ??= new Map();
    const record = (delivery: SteerReceipt['state']) => {
      if (sessions.get(state.id) !== state || !targetIsCurrent(state)) return;
      const inputId = String(params.userTurnId),
        targetId = String(params.expectedTurnId);
      state.steerReceipts!.set(inputId, { targetId, state: delivery });
      // Send the receipt independently of history windows and cache debounce.
      state.emit({
        type: 'sessionCache',
        sessionId: state.id,
        steerReceipt: { inputId, targetId, delivery },
      });
      scheduleEmit(state, state.status);
    };
    record('confirming');
    const { e2eeIntent: steerIntent, ...steerParams } = params;
    const reply = await machineRpc(
      state.workspace,
      machineId,
      'session/steer',
      steerParams,
      () => sessionGrant(state),
      AbortSignal.timeout(35000),
      undefined,
      35000,
      crypto.randomUUID(),
      undefined,
      typeof steerIntent === 'string' ? steerIntent : undefined,
    ).catch((error: unknown): RpcReply => ({
      error: {
        message: error instanceof Error ? error.message : 'control_failed',
      },
    }));
    const unknown = (reason = 'delivery-unknown'): ControlTurnResult => {
      record('unknown');
      return { state: 'unknown', reason };
    };
    if (reply.error) return unknown(reply.error.message);
    const result = reply.result as
      | {
          applied?: boolean;
          disposition?: string;
          recoveryOwned?: boolean;
          userTurnId?: string;
          sessionId?: string;
        }
      | undefined;
    if (
      !result ||
      (result.sessionId !== undefined && result.sessionId !== state.id) ||
      (result.userTurnId !== undefined &&
        result.userTurnId !== params.userTurnId)
    )
      return unknown();
    if (
      result.applied === true &&
      result.disposition !== undefined &&
      result.disposition !== 'applied'
    )
      return unknown();
    if (result.applied !== true) {
      if (result.applied !== false) return unknown();
      const reason = result.disposition;
      if (
        reason === 'promotion-failed' ||
        (!result.recoveryOwned &&
          (reason === 'unsupported' || reason === 'no-active-turn'))
      ) {
        // A legacy host can delegate only proven non-delivery to this caller.
        // Never repair a daemon-owned activation or a retired session.
        const activated =
          state.target?.backend !== 'roost' &&
          result.recoveryOwned !== true &&
          (await promoteUndeliveredSteer(state, machineId, params).catch(
            () => false,
          ));
        record(activated ? 'waiting' : 'rejected');
        return activated
          ? { state: 'waiting' }
          : { state: 'not_applied', reason };
      }
      if (
        !['no-active-turn', 'stale-turn', 'unsupported', 'busy'].includes(
          reason ?? '',
        )
      )
        return unknown(reason);
      // Cancellation may preserve a stale turn instead of promoting it.
      // Only the operation ledger or history can distinguish those outcomes.
      if (result.recoveryOwned === true && reason === 'stale-turn')
        return unknown(reason);
      if (result.recoveryOwned === true) {
        record('waiting');
        return { state: 'waiting' };
      }
      record('rejected');
      return { state: 'not_applied', reason };
    }
    // Only execution projects durable processing/terminal status. A delayed
    // application ACK must never mutate or resurrect history.
    record('accepted');
    return { state: 'applied' };
  } finally {
    releaseDoc();
  }
}

export function docSnapshot() {
  return active && targetIsCurrent(active) ? snapshot(active) : undefined;
}

export async function editSession(
  args: {
    action: 'read' | 'send';
    sessionId: string;
    expectedUserTurnId: string;
    backgroundTaskId?: string;
    id?: string;
    text?: string;
    retainedIds?: string[];
    attachmentBlocks?: Record<string, any>[];
    quotes?: unknown;
    userId: string;
    billingEntitlement?: BillingEntitlement | null;
  },
  meta: Record<string, any>,
  capability?: Record<string, any>,
  signTurnIntent?: TurnIntentSigner,
): Promise<EditSessionResult> {
  const state = sessions.get(args.sessionId);
  if (!state?.ready || state.sending)
    return { state: 'not_sent', reason: 'session_not_ready' };
  if (!targetIsCurrent(state))
    return { state: 'not_sent', reason: 'workspace_changed' };
  const haltReason = e2eeHaltCodeForWorkspace(state.workspace);
  if (haltReason) {
    return { state: 'not_sent', reason: haltReason };
  }
  if (state.target?.backend === 'roost') {
    const roostTarget = currentRoostTarget(state);
    if (!roostTarget || roostTarget.machineId !== meta.machineId) {
      return { state: 'not_sent', reason: 'session_owner_changed' };
    }
    const isEncryptedRoost = Boolean(
      roostTarget.encrypted ||
      getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
    );
    if (
      !state.roostReader ||
      roostTarget.protocolSupported === false ||
      (isEncryptedRoost && roostTarget.e2eeRoostSupported === false)
    ) {
      return { state: 'not_sent', reason: 'roost_input_unsupported' };
    }
    if (isLocallyReadOnlyRoost(state)) {
      return { state: 'not_sent', reason: 'workspace_read_only' };
    }
  } else {
    const e2eeSession = getE2eeRpcSession();
    if (
      e2eeSession?.isWorkspaceEncrypted(state.workspace) &&
      !e2eeSession.canWriteWorkspace(state.workspace)
    ) {
      return { state: 'not_sent', reason: 'workspace_read_only' };
    }
  }
  if (args.id && historyHasEntryId(state, args.id))
    return { state: 'accepted', id: args.id };
  let turn: Record<string, any> | undefined;
  if (state.roostWindow) {
    turn = editableUserTurn(
      [...state.roostWindow.turns] as Record<string, any>[],
      meta,
      capability,
    );
  } else {
    const loroHistory = state.doc.getList('history');
    const historyGoalStatus = latestGoalStatusInLoroHistory(loroHistory);
    const effectiveMeta =
      historyGoalStatus !== undefined
        ? { ...meta, latestGoal: { status: historyGoalStatus } }
        : meta;
    const rows = getHistoryIndex(state.doc).getRows();
    let lastUserIndex = -1;
    for (let i = rows.length - 1; i >= 0; i -= 1) {
      if (rows[i]?.role === 'user') {
        lastUserIndex = i;
        break;
      }
    }
    if (lastUserIndex >= 0) {
      const slice: Record<string, any>[] = [];
      for (let prev = lastUserIndex - 1; prev >= 0; prev -= 1) {
        const row = rows[prev];
        if (row?.role === 'user' || row?.role === 'assistant') {
          slice.push(row);
          break;
        }
      }
      const materialized = materializeEntryAt(loroHistory, lastUserIndex);
      if (materialized) {
        slice.push(materialized);
        turn = editableUserTurn(slice, effectiveMeta, capability);
      }
    }
  }
  if (!turn || turn.id !== args.expectedUserTurnId)
    return { state: 'not_sent', reason: 'message_no_longer_editable' };
  if (args.action === 'read') {
    // Quote spans restore into composer cards; the rest is the main text.
    let joined = '';
    const spans: Record<string, any>[] = [];
    for (const item of (turn.items ?? []) as any[]) {
      if (item.type !== 'text') continue;
      if (joined) joined += '\n\n';
      const offset = joined.length;
      for (const span of Array.isArray(item.spans) ? item.spans : [])
        if (span && typeof span === 'object')
          spans.push({
            ...span,
            start: span.start + offset,
            end: span.end + offset,
          });
      joined += item.text ?? '';
    }
    const restored = splitMessageQuotes(joined, spans);
    return {
      state: 'ready',
      id: turn.id,
      text: restored.text,
      ...(restored.quotes.length ? { quotes: restored.quotes } : {}),
      attachments: editAttachments(turn),
    };
  }
  if (
    !args.id ||
    args.id === turn.id ||
    !args.userId ||
    typeof args.text !== 'string'
  )
    return { state: 'not_sent', reason: 'invalid_message' };
  const quota = checkTurnQuota(args);
  if (quota.state === 'not_sent') return quota;
  const quotes = messageQuotes(args.quotes);
  if (!quotes) return { state: 'not_sent', reason: 'invalid_message' };
  let inputConfig;
  try {
    inputConfig = replacementInput(
      turn,
      args.text,
      args.retainedIds ?? [],
      args.attachmentBlocks ?? [],
      quotes,
    );
  } catch {
    return { state: 'not_sent', reason: 'invalid_message' };
  }
  state.sending = true;
  const releaseDoc = holdDoc(state);
  let rpcStarted = false;
  const editSignal = AbortSignal.any([
    state.controller.signal,
    AbortSignal.timeout(120000),
  ]);
  try {
    const e2eeIntent = signTurnIntent
      ? await raceWithAbort(
          editSignal,
          signTurnIntent({
            workspaceId: state.workspace,
            targetMachineId: meta.machineId,
            sessionId: args.sessionId,
            userTurnId: args.id,
            inputConfig,
          }),
        )
      : undefined;
    if (!targetIsCurrent(state)) {
      return { state: 'not_sent', reason: 'workspace_changed' };
    }
    rpcStarted = true;
    const response = await machineRpc(
      state.workspace,
      meta.machineId,
      'session/edit-and-resend',
      {
        sessionId: args.sessionId,
        expectedUserTurnId: turn.id,
        replacementUserTurnId: args.id,
        requestedByUserId: args.userId,
        timestamp: new Date().toISOString(),
        inputConfig,
      },
      () => sessionGrant(state),
      editSignal,
      undefined,
      120000,
      crypto.randomUUID(),
      undefined,
      e2eeIntent,
    );
    if (response.error)
      return { state: 'unknown', reason: response.error.message };
    const result = response.result as
      { success?: boolean; error?: { message?: string } } | undefined;
    if (result?.success === true) {
      markRpcDelivered(state, args.id);
      if (args.backgroundTaskId)
        state.backgroundWork = { id: args.backgroundTaskId, turnId: args.id };
      sendObserver(state.id);
      return { state: 'accepted', id: args.id };
    }
    if (result?.success === false)
      return {
        state: 'not_sent',
        reason: result.error?.message ?? 'edit_failed',
      };
    return { state: 'unknown' };
  } catch (error) {
    if (!rpcStarted) {
      if (error instanceof ContractError) {
        return { state: 'not_sent', reason: error.code };
      }
      if (
        editSignal.aborted ||
        (error instanceof Error && error.name === 'AbortError')
      ) {
        return { state: 'not_sent', reason: 'cancelled' };
      }
      const code = extractRoostErrorCode(error);
      if (code) {
        return { state: 'not_sent', reason: code };
      }
      const reason =
        error instanceof Error && error.message ? error.message : 'edit_failed';
      return { state: 'not_sent', reason };
    }
    return { state: 'unknown' };
  } finally {
    state.sending = false;
    scheduleEmit(state, state.status);
    releaseDoc();
  }
}
function scalar(value: unknown) {
  return value instanceof LoroText ? value.toString() : value;
}
function locateDocItem(
  doc: LoroDoc,
  entryId: string,
  itemId: string,
): LoroMap | undefined {
  const history = doc.getList('history');
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    if (!(entry instanceof LoroMap) || entry.get('id') !== entryId) continue;
    const items = entry.get('items');
    if (!(items instanceof LoroList)) return undefined;
    for (let j = 0; j < items.length; j++) {
      const item = items.get(j);
      if (!(item instanceof LoroMap)) continue;
      const callId = scalar(item.get('toolCallId'));
      const id =
        scalar(item.get('type')) === 'tool_call' &&
        typeof callId === 'string' &&
        callId.length > 0
          ? callId
          : identityAt(items, j);
      if (id === itemId) return item;
    }
    return undefined;
  }
  return undefined;
}
function locateItem(entryId: string, itemId: string) {
  const state = active;
  if (!state) return undefined;
  const history = historyList(state);
  for (let i = 0; i < history.length; i++) {
    const entry = history.get(i);
    if (!(entry instanceof LoroMap) && entry && typeof entry === 'object') {
      const raw = entry as Record<string, any>;
      if (raw.id !== entryId || !Array.isArray(raw.items)) continue;
      for (let j = 0; j < raw.items.length; j++) {
        const item = raw.items[j];
        if (!item || typeof item !== 'object') continue;
        let id = state.roostWindow ? `idx:${entryId}:${j}` : `idx:${i}:${j}`;
        if (
          item.type === 'tool_call' &&
          typeof item.toolCallId === 'string' &&
          item.toolCallId.length > 0
        )
          id = item.toolCallId;
        if (id === itemId)
          return {
            get: (key: string) => item[key],
            toJSON: () => item,
            set: () => {
              throw new Error('readonly_history');
            },
          };
      }
      return undefined;
    }
    if (!(entry instanceof LoroMap) || entry.get('id') !== entryId) continue;
    const items = entry.get('items');
    if (!(items instanceof LoroList)) return undefined;
    for (let j = 0; j < items.length; j++) {
      const item = items.get(j);
      if (!(item instanceof LoroMap)) continue;
      // Desktop writes toolCallId as LoroText; the projection reads it via toJSON.
      const callId = scalar(item.get('toolCallId'));
      const id =
        scalar(item.get('type')) === 'tool_call' &&
        typeof callId === 'string' &&
        callId.length > 0
          ? callId
          : identityAt(items, j);
      if (id === itemId) return item;
    }
    return undefined;
  }
  return undefined;
}
const DETAIL_LIMIT = 512 * 1024;
function locateRunItem(entryId: string, itemId: string) {
  let rawPath = itemId;
  let explicitIndex: number | undefined;
  const deduped = itemId.match(/^(.+)#run:(\d+)$/);
  if (deduped) {
    rawPath = deduped[1]!;
    explicitIndex = Number(deduped[2]);
  }
  let path: unknown;
  try {
    path = JSON.parse(rawPath);
  } catch {
    return;
  }
  if (
    !Array.isArray(path) ||
    path.length !== 2 ||
    !path.every((id) => typeof id === 'string')
  )
    return;
  const parent: any = locateItem(entryId, path[0])?.toJSON();
  if (parent?.type !== 'subagent_task' || !Array.isArray(parent.run?.items))
    return;
  if (explicitIndex !== undefined) {
    return parent.run.items[explicitIndex];
  }
  return parent.run.items.find((item: any, index: number) => {
    const id =
      item?.type === 'tool_call' &&
      typeof item.toolCallId === 'string' &&
      item.toolCallId.length > 0
        ? item.toolCallId
        : `run:${index}`;
    return id === path[1];
  });
}
export async function itemDetail(args: {
  sessionId: string;
  entryId: string;
  itemId: string;
  cursor?: string;
}) {
  if (!active || active.id !== args.sessionId || !active.ready)
    throw new Error('session_not_ready');
  if (!targetIsCurrent(active)) throw new Error('workspace_changed');
  const raw: any =
    locateItem(args.entryId, args.itemId)?.toJSON() ??
    locateRunItem(args.entryId, args.itemId);
  if (!raw) throw new Error('item_not_found');
  const content: unknown[] = Array.isArray(raw.content) ? raw.content : [];
  const start = Math.max(0, Number(args.cursor ?? 0) || 0);
  const blocks: unknown[] = [];
  let size = 0;
  let next = content.length;
  for (let i = start; i < content.length; i++) {
    const bytes = JSON.stringify(content[i]).length;
    if (blocks.length && size + bytes > DETAIL_LIMIT) {
      next = i;
      break;
    }
    blocks.push(content[i]);
    size += bytes;
  }
  const truncated = next < content.length;
  return {
    itemId: args.itemId,
    rev: itemRev(active.doc, args.entryId, args.itemId),
    blocks,
    rawInput: raw.rawInput,
    rawOutput: raw.rawOutput,
    options: raw.permissionRequest?.options,
    outcome: raw.permissionRequest?.outcome,
    truncated,
    nextCursor: truncated ? String(next) : undefined,
  };
}
export async function respondPermission(
  args: {
    sessionId: string;
    entryId: string;
    itemId: string;
    requestId: string;
    optionId: string;
    answers?: unknown;
  },
  opts?: {
    targetMachineId?: string;
    signPermissionIntent?: PermissionIntentSigner;
  },
) {
  const state = active;
  if (!state || state.id !== args.sessionId || !sessionControlsReady(state))
    throw new Error('session_not_ready');
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const item = locateItem(args.entryId, args.itemId);
  const request = item?.get('permissionRequest');
  const current: any =
    request instanceof LoroMap ? request.toJSON() : (request ?? undefined);
  if (!item || !current || current.requestId !== args.requestId)
    return { state: 'stale' as const };
  const options: any[] = Array.isArray(current.options) ? current.options : [];
  if (!options.some((o) => o?.optionId === args.optionId))
    throw new Error('invalid_option');
  const key = `${args.entryId}/${args.itemId}/${args.requestId}`;
  const meta = parseQuestionMeta(current._meta);
  const selected = options.find((o) => o?.optionId === args.optionId);
  const isReject = selected?.kind?.startsWith('reject');
  if (
    !meta &&
    (current.kind === 'ask_user_question' ||
      item.get('kind') === 'ask_user_question') &&
    !isReject
  )
    throw new Error('invalid_answers');
  let outcome: Record<string, unknown> = {
    outcome: 'selected',
    optionId: args.optionId,
  };
  if (meta && !isReject)
    outcome = questionOutcome(args.optionId, meta, args.answers);
  const isRoost = state.target?.backend === 'roost';
  const roostUnsentOutcome = isRoost
    ? state.roostUnsentPermissions?.get(key)
    : undefined;
  if (current.outcome != null) {
    if (!samePermissionOutcome(current.outcome, outcome))
      return { state: 'conflict' as const };
    if (isRoost ? !roostUnsentOutcome : !state.unsent.has(key))
      return { state: 'accepted' as const };
  }
  state.inFlightPermissions ??= new Map();
  const inFlight = state.inFlightPermissions.get(key);
  if (inFlight) {
    if (!samePermissionOutcome(inFlight.outcome, outcome)) {
      return { state: 'conflict' as const };
    }
    return inFlight.promise;
  }
  const signOutcomeIfNeeded = async (): Promise<Record<string, unknown>> => {
    if (!opts?.signPermissionIntent) return outcome;
    const targetMachineId =
      opts.targetMachineId?.trim() ||
      (state.target?.backend === 'roost' ? state.target.machineId : '');
    const toolCall =
      typeof item.toJSON === 'function'
        ? (item.toJSON() as Record<string, unknown>)
        : { permissionRequest: current };
    const e2eeIntent = await opts.signPermissionIntent({
      workspaceId: state.workspace,
      targetMachineId,
      sessionId: args.sessionId,
      requestId: args.requestId,
      outcome,
      toolCall,
    });
    return e2eeIntent ? { ...outcome, e2eeIntent } : outcome;
  };
  if (isRoost) {
    if (
      roostUnsentOutcome &&
      !samePermissionOutcome(roostUnsentOutcome, outcome)
    ) {
      return { state: 'conflict' as const };
    }
    const reader = state.roostReader;
    if (!reader) throw new Error('session_not_ready');
    const roostTarget = currentRoostTarget(state);
    const isEncryptedRoost = Boolean(
      roostTarget?.encrypted ||
      getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
    );
    if (
      !roostTarget ||
      roostTarget.protocolSupported === false ||
      (isEncryptedRoost && roostTarget.e2eeRoostSupported === false)
    ) {
      throw new Error('roost_input_unsupported');
    }
    if (isLocallyReadOnlyRoost(state)) {
      throw new Error('workspace_read_only');
    }
    const runRoost = (async (): Promise<{
      state: 'accepted' | 'conflict' | 'stale';
    }> => {
      try {
        state.roostUnsentPermissions ??= new Map();
        const alreadyWritten = state.roostUnsentPermissions.has(key);
        if (!alreadyWritten) {
          const signedOutcome = await signOutcomeIfNeeded();
          state.roostUnsentPermissions.set(key, signedOutcome);
          let accepted = false;
          try {
            accepted = await reader.respondPermission(
              args.requestId,
              signedOutcome,
              {
                turnId: args.entryId,
              },
            );
          } catch (error) {
            state.roostUnsentPermissions.delete(key);
            if (isRoostReadOnlyError(error)) {
              throw new Error('workspace_read_only');
            }
            throw error;
          }
          if (!accepted) {
            state.roostUnsentPermissions.delete(key);
            return { state: 'stale' as const };
          }
        } else {
          reader.wake();
        }
        const uploaded = await reader.waitForUploadAck(
          15_000,
          state.controller.signal,
          { resumeWriteBlocked: true },
        );
        if (!uploaded) throw new Error('upload_failed');
        state.roostUnsentPermissions.delete(key);
        scheduleEmit(state, state.ready ? 'live' : state.status);
        return { state: 'accepted' as const };
      } catch (error) {
        if (
          error instanceof RoostLocalReadOnlyError ||
          (error instanceof RoostCloudHistoryRequestError &&
            error.status === 403 &&
            isLocallyReadOnlyRoost(state))
        ) {
          throw new Error('workspace_read_only');
        }
        if (isRoostTerminalError(error)) {
          throw error;
        }
        if (error instanceof RoostCloudHistoryRequestError) {
          throw new Error('upload_failed');
        }
        throw error;
      }
    })();
    state.inFlightPermissions.set(key, { outcome, promise: runRoost });
    try {
      return await runRoost;
    } finally {
      if (state.inFlightPermissions.get(key)?.promise === runRoost) {
        state.inFlightPermissions.delete(key);
      }
    }
  }
  const existingUnsent = state.unsent.get(key);
  if (
    existingUnsent &&
    !samePermissionOutcome(existingUnsent.outcome, outcome)
  ) {
    return { state: 'conflict' as const };
  }
  const run = (async (): Promise<{
    state: 'accepted' | 'conflict' | 'stale';
  }> => {
    const releaseDoc = holdDoc(state);
    try {
      const cachedUnsent = state.unsent.get(key);
      if (
        cachedUnsent &&
        samePermissionOutcome(cachedUnsent.outcome, outcome)
      ) {
        const update = cachedUnsent.update;
        const storedOutcome = cachedUnsent.outcome as Record<string, unknown>;
        state.unsent.set(key, { update, outcome: storedOutcome });
        const result = await state.client.append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(update),
          },
        });
        if (!result.ok) {
          state.unsent.set(key, { update, outcome: storedOutcome });
          throw new Error('upload_failed');
        }
        state.doc.import(update);
        persistSessionDocIfManaged(state);
        state.unsent.delete(key);
        if (active === state) scheduleEmit(state, 'live');
        return { state: 'accepted' as const };
      }
      const storedOutcome = await signOutcomeIfNeeded();
      const outcomeStatus = await stageSessionDocWrite(
        state.doc,
        async ({ staged, before, markAppending, markCommitted }) => {
          if (!targetIsCurrent(state)) throw new Error('workspace_changed');
          if (active !== state || !sessionControlsReady(state))
            throw new Error('session_not_ready');
          const stagedItem = locateDocItem(staged, args.entryId, args.itemId);
          if (!stagedItem) return 'stale' as const;
          const stagedRequest = stagedItem.get('permissionRequest');
          const latest: any =
            stagedRequest instanceof LoroMap
              ? stagedRequest.toJSON()
              : (stagedRequest ?? undefined);
          if (!latest || latest.requestId !== args.requestId)
            return 'stale' as const;
          const latestOptions: any[] = Array.isArray(latest.options)
            ? latest.options
            : [];
          if (!latestOptions.some((o) => o?.optionId === args.optionId))
            return 'stale' as const;
          if (latest.outcome != null) {
            if (!samePermissionOutcome(latest.outcome, outcome))
              return 'conflict' as const;
            if (!state.unsent.has(key)) return 'already_accepted' as const;
          }
          if (stagedRequest instanceof LoroMap)
            stagedRequest.set('outcome', storedOutcome);
          else
            stagedItem.set('permissionRequest', {
              ...latest,
              outcome: storedOutcome,
            });
          staged.commit();
          const update = staged.export({ mode: 'update', from: before });
          // Register before awaiting: a thrown transport error also needs explicit retry.
          state.unsent.set(key, { update, outcome: storedOutcome });
          markAppending();
          const result = await state.client.append({
            part: {
              contentType: 'application/octet-stream',
              body: encodeFrame(update),
            },
          });
          if (!result.ok) {
            // A user-initiated retry re-sends the staged update; nothing replays on its own.
            state.unsent.set(key, { update, outcome: storedOutcome });
            throw new Error('upload_failed');
          }
          state.doc.import(update);
          markCommitted();
          return 'accepted' as const;
        },
      );
      if (outcomeStatus === 'stale') return { state: 'stale' as const };
      if (outcomeStatus === 'conflict') return { state: 'conflict' as const };
      if (outcomeStatus === 'already_accepted')
        return { state: 'accepted' as const };
      persistSessionDocIfManaged(state);
      state.unsent.delete(key);
      if (active === state) scheduleEmit(state, 'live');
      return { state: 'accepted' as const };
    } finally {
      releaseDoc();
    }
  })();
  state.inFlightPermissions.set(key, { outcome, promise: run });
  try {
    return await run;
  } finally {
    if (state.inFlightPermissions.get(key)?.promise === run) {
      state.inFlightPermissions.delete(key);
    }
  }
}

type NoticeTarget = {
  sessionId: string;
  entryId: string;
  itemId: string;
};

async function readRoostNotice(state: SessionState, args: NoticeTarget) {
  const reader = state.roostReader;
  if (!reader || !targetIsCurrent(state)) throw new Error('session_not_ready');
  const read = await reader.readTurn(args.entryId);
  if (active !== state || !targetIsCurrent(state))
    throw new Error('session_not_ready');
  const turn = read.turn;
  if (
    read.state !== 'ready' ||
    !record(turn) ||
    turn.id !== args.entryId ||
    !Array.isArray(turn.items)
  )
    return undefined;
  const index = turn.items.findIndex(
    (_, index) => args.itemId === `idx:${args.entryId}:${index}`,
  );
  const item: unknown = turn.items[index];
  if (
    !record(item) ||
    item.type !== 'system_notice' ||
    typeof item.name !== 'string'
  )
    return undefined;
  return { reader, turn, items: turn.items, index, item, name: item.name };
}

/** A `system_notice` in the open session, read for an action on it. */
export async function noticeAt(args: NoticeTarget) {
  const state = active;
  if (!state || state.id !== args.sessionId || !state.ready)
    throw new Error('session_not_ready');
  if (state.target?.backend === 'roost') {
    const notice = await readRoostNotice(state, args);
    if (!notice) return undefined;
    const noticeKey = `${args.entryId}/${args.itemId}/notice`;
    if (state.roostUnsentNotices?.has(noticeKey) && record(notice.item.meta)) {
      const { outcome: _outcome, ...meta } = notice.item.meta;
      return { name: notice.name, meta };
    }
    return { name: notice.name, meta: notice.item.meta };
  }
  const item = locateItem(args.entryId, args.itemId);
  if (!item) return undefined;
  const raw: any = item.toJSON();
  if (raw?.type !== 'system_notice' || typeof raw.name !== 'string')
    return undefined;
  return { name: raw.name, meta: raw.meta };
}

/**
 * Record a decision in a notice's meta (web writes the whole turn back with the
 * changed item). Only the fields given change; the upload is never replayed: a
 * failed append keeps the local version so an explicit retry re-exports it.
 */
export function assertNoticeWritable(sessionId: string): void {
  const state = active;
  if (!state || state.id !== sessionId || !state.ready) {
    throw new Error('session_not_ready');
  }
  if (!targetIsCurrent(state)) {
    throw new Error('workspace_changed');
  }
  const haltReason = e2eeHaltCodeForWorkspace(state.workspace);
  if (haltReason) {
    throw new Error(haltReason);
  }
  if (state.target?.backend === 'roost') {
    const roostTarget = currentRoostTarget(state);
    const isEncryptedRoost = Boolean(
      roostTarget?.encrypted ||
      getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
    );
    if (
      !roostTarget ||
      roostTarget.protocolSupported === false ||
      (isEncryptedRoost && roostTarget.e2eeRoostSupported === false)
    ) {
      throw new Error('roost_input_unsupported');
    }
    if (isLocallyReadOnlyRoost(state)) {
      throw new Error('workspace_read_only');
    }
    return;
  }
  const e2eeSession = getE2eeRpcSession();
  if (
    e2eeSession?.isWorkspaceEncrypted(state.workspace) &&
    !e2eeSession.canWriteWorkspace(state.workspace)
  ) {
    throw new Error('workspace_read_only');
  }
}

export async function writeNoticeMeta(
  args: NoticeTarget & {
    name: string;
    patch: Record<string, unknown>;
  },
) {
  assertNoticeWritable(args.sessionId);
  const state = active!;
  if (state.target?.backend === 'roost') {
    const turnLockKey = `roost:${args.entryId}`;
    const noticeKey = `${args.entryId}/${args.itemId}/notice`;
    state.inFlightNotices ??= new Map();
    const prevNotice =
      state.inFlightNotices.get(turnLockKey) ?? Promise.resolve();
    const runNotice = prevNotice
      .catch(() => {})
      .then(async () => {
        if (active !== state || !targetIsCurrent(state)) {
          throw new Error('session_not_ready');
        }
        if (isLocallyReadOnlyRoost(state)) {
          throw new Error('workspace_read_only');
        }
        const notice = await readRoostNotice(state, args);
        if (!notice || notice.name !== args.name)
          throw new Error('proposal_unavailable');
        const current = record(notice.item.meta) ? notice.item.meta : {};
        const applied = Object.entries(args.patch).every(
          ([key, value]) => current[key] === value,
        );
        state.roostUnsentNotices ??= new Map();
        if (applied) {
          if (!state.roostUnsentNotices.has(noticeKey)) return;
          notice.reader.wake();
          let acked = false;
          try {
            acked = await notice.reader.waitForUploadAck(
              15_000,
              state.controller.signal,
              { resumeWriteBlocked: true },
            );
          } catch (error) {
            if (isRoostReadOnlyError(error)) {
              throw new Error('workspace_read_only');
            }
            if (isRoostTerminalError(error)) {
              throw error;
            }
            throw error;
          }
          if (!acked) throw new Error('proposal_write_unknown');
          state.roostUnsentNotices.delete(noticeKey);
          scheduleEmit(state, state.ready ? 'live' : state.status);
          return;
        }
        const items = [...notice.items];
        items[notice.index] = {
          ...notice.item,
          meta: { ...current, ...args.patch },
        };
        state.roostUnsentNotices.set(noticeKey, args.patch);
        try {
          await notice.reader.writeNoticeState(
            args.entryId,
            {
              ...notice.turn,
              id: args.entryId,
              items,
            },
            noticeStateSuffix(args.itemId, args.patch),
          );
          state.roostUnsentNotices.delete(noticeKey);
          scheduleEmit(state, state.ready ? 'live' : state.status);
        } catch (error) {
          if (error instanceof RoostLocalReadOnlyError) {
            state.roostUnsentNotices.delete(noticeKey);
            throw new Error('workspace_read_only');
          }
          if (
            error instanceof RoostCloudHistoryRequestError &&
            error.status === 403
          ) {
            let landedLocally = false;
            try {
              const latest = await readRoostNotice(state, args);
              const latestMeta = latest?.item.meta;
              if (record(latestMeta)) {
                landedLocally = Object.entries(args.patch).every(
                  ([key, value]) => latestMeta[key] === value,
                );
              }
            } catch {
              landedLocally = false;
            }
            if (!landedLocally) {
              state.roostUnsentNotices.delete(noticeKey);
            }
            throw new Error('workspace_read_only');
          }
          if (
            error instanceof Error &&
            error.message === 'proposal_unavailable'
          ) {
            state.roostUnsentNotices.delete(noticeKey);
          }
          throw error;
        }
      });
    state.inFlightNotices.set(turnLockKey, runNotice);
    try {
      await runNotice;
    } finally {
      if (state.inFlightNotices.get(turnLockKey) === runNotice) {
        state.inFlightNotices.delete(turnLockKey);
      }
    }
    return;
  }
  const item = locateItem(args.entryId, args.itemId);
  if (!item || scalar(item.get('type')) !== 'system_notice')
    throw new Error('proposal_unavailable');
  if (scalar(item.get('name')) !== args.name)
    throw new Error('proposal_unavailable');
  const key = `${args.entryId}/${args.itemId}/notice`;
  const meta = item.get('meta');
  let current: Record<string, unknown> = {};
  if (meta instanceof LoroMap) {
    current = meta.toJSON() as Record<string, unknown>;
  } else if (meta && typeof meta === 'object') {
    current = meta as Record<string, unknown>;
  }
  const applied = Object.entries(args.patch).every(
    ([field, value]) => current[field] === value,
  );
  if (applied && !state.unsent.has(key)) return;
  state.inFlightNotices ??= new Map();
  const prevNotice = state.inFlightNotices.get(key) ?? Promise.resolve();
  const runNotice = prevNotice
    .catch(() => {})
    .then(async () => {
      if (sessions.get(state.id) !== state || !targetIsCurrent(state)) {
        throw new Error('session_not_ready');
      }
      const releaseDoc = holdDoc(state);
      try {
        const cachedUnsent = state.unsent.get(key);
        if (
          cachedUnsent &&
          JSON.stringify(cachedUnsent.outcome) === JSON.stringify(args.patch)
        ) {
          const update = cachedUnsent.update;
          state.unsent.set(key, { update, outcome: args.patch });
          const result = await state.client.append({
            part: {
              contentType: 'application/octet-stream',
              body: encodeFrame(update),
            },
          });
          if (!result.ok) throw new Error('upload_failed');
          state.doc.import(update);
          persistSessionDocIfManaged(state);
          if (state.unsent.get(key)?.update === update) {
            state.unsent.delete(key);
          }
          if (active === state) scheduleEmit(state, 'live');
        } else {
          let committedUpdate: Uint8Array | undefined;
          await stageSessionDocWrite(
            state.doc,
            async ({ staged, before, markAppending, markCommitted }) => {
              const stagedItem = locateDocItem(
                staged,
                args.entryId,
                args.itemId,
              );
              if (!stagedItem) throw new Error('proposal_unavailable');
              const stagedMeta = stagedItem.get('meta');
              let stagedCurrent: Record<string, unknown> = {};
              if (stagedMeta instanceof LoroMap) {
                stagedCurrent = stagedMeta.toJSON() as Record<string, unknown>;
              } else if (stagedMeta && typeof stagedMeta === 'object') {
                stagedCurrent = stagedMeta as Record<string, unknown>;
              }
              if (stagedMeta instanceof LoroMap)
                for (const [field, value] of Object.entries(args.patch))
                  stagedMeta.set(field, value);
              else stagedItem.set('meta', { ...stagedCurrent, ...args.patch });
              staged.commit();
              const update = staged.export({ mode: 'update', from: before });
              committedUpdate = update;
              state.unsent.set(key, { update, outcome: args.patch });
              markAppending();
              const result = await state.client.append({
                part: {
                  contentType: 'application/octet-stream',
                  body: encodeFrame(update),
                },
              });
              if (!result.ok) throw new Error('upload_failed');
              state.doc.import(update);
              markCommitted();
            },
          );
          persistSessionDocIfManaged(state);
          if (
            committedUpdate &&
            state.unsent.get(key)?.update === committedUpdate
          ) {
            state.unsent.delete(key);
          }
          if (active === state) scheduleEmit(state, 'live');
        }
      } finally {
        releaseDoc();
      }
    });
  state.inFlightNotices.set(key, runNotice);
  try {
    await runNotice;
  } finally {
    if (state.inFlightNotices.get(key) === runNotice) {
      state.inFlightNotices.delete(key);
    }
  }
}

type SteerQueueSnapshot = {
  cid?: string;
  revision?: string;
  messageId: string;
  itemTurnId: string;
  paused: boolean;
  userId: string;
  timestamp: string;
  task: unknown;
  configJson: string;
};

function queuedItemMatchesSnapshot(
  rawQueued: unknown,
  expected: SteerQueueSnapshot,
): boolean {
  if (
    !(rawQueued instanceof LoroMap) ||
    (expected.cid && rawQueued.id !== expected.cid) ||
    (expected.revision &&
      queueRevision(rawQueued.toJSON()) !== expected.revision)
  )
    return false;
  const latestPaused = rawQueued.get('paused') === true;
  const latestTurnIdRaw = rawQueued.get('userTurnId');
  const latestTurnId =
    typeof latestTurnIdRaw === 'string' && latestTurnIdRaw.trim()
      ? latestTurnIdRaw.trim()
      : expected.messageId;
  if (
    latestPaused !== expected.paused ||
    latestTurnId !== expected.itemTurnId ||
    rawQueued.get('userId') !== expected.userId ||
    rawQueued.get('timestamp') !== expected.timestamp ||
    rawQueued.get('task') !== expected.task
  ) {
    return false;
  }
  const rawConfig = rawQueued.get('acpSessionConfig');
  const latestConfig =
    rawConfig instanceof LoroMap ? rawConfig.toJSON() : rawConfig;
  return canonicalJson(latestConfig) === expected.configJson;
}

function findQueueItemIndex(
  list: ReturnType<LoroDoc['getMovableList']>,
  itemId: string,
): number {
  const json = list.toJSON() as any[];
  for (let i = 0; i < list.length; i++) {
    const elem = list.get(i);
    if (elem instanceof LoroMap && elem.id === itemId) return i;
    const raw = json[i];
    if (raw && typeof raw.userTurnId === 'string' && raw.userTurnId === itemId)
      return i;
  }
  return -1;
}

function queueTaskPreview(text: string, blocks: readonly any[]): string {
  const trimmed = text.trim();
  if (trimmed) return trimmed;
  const files: string[] = [];
  for (const block of blocks) {
    if (!block || typeof block !== 'object') continue;
    if (
      (block.type === 'file' ||
        (block.type === 'local_attachment' && block.kind === 'file')) &&
      typeof block.fileName === 'string' &&
      block.fileName.trim()
    ) {
      files.push(block.fileName.trim());
    }
  }
  if (files.length > 0) return files.join(', ');
  const imagesOnly =
    blocks.length > 0 &&
    blocks.every(
      (block) =>
        block?.type === 'image' ||
        (block?.type === 'local_attachment' && block?.kind === 'image'),
    );
  return imagesOnly ? '[Image message]' : '[Attachment]';
}

function isValidQueueAttachmentBlock(block: any): boolean {
  if (!block || typeof block !== 'object') return false;
  if (block.type !== 'image' && block.type !== 'file') return false;
  const idKey = block.type === 'image' ? 'imageId' : 'fileId';
  if (typeof block[idKey] !== 'string' || !block[idKey]) return false;
  if (typeof block.mimeType !== 'string') return false;
  if (!Number.isInteger(block.sizeBytes) || block.sizeBytes <= 0) return false;
  if (block.type === 'file') {
    if (
      block.transport !== 'r2' ||
      typeof block.sha256 !== 'string' ||
      typeof block.fileName !== 'string' ||
      typeof block.textPreview !== 'boolean' ||
      typeof block.uploadedAt !== 'number'
    )
      return false;
  }
  return true;
}

function isValidQueueConfigOptions(
  options: Record<string, unknown> | undefined,
): boolean {
  if (options === undefined) return true;
  if (!options || typeof options !== 'object' || Array.isArray(options))
    return false;
  if (Object.keys(options).length > 64) return false;
  return !Object.entries(options).some(
    ([id, value]) =>
      !id ||
      id.length > 128 ||
      /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i.test(
        id,
      ) ||
      !(
        typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512)
      ),
  );
}

async function appendStagedQueueUpdate(
  state: SessionState,
  mutate: (staged: LoroDoc) => { changed: boolean; turnId?: string },
  options?: { bumpQueueWatermark?: boolean },
): Promise<'ok' | 'noop' | 'gone' | 'failed'> {
  if (!targetIsCurrent(state)) throw new Error('workspace_changed');
  const releaseDoc = holdDoc(state);
  try {
    const stagedResult = await stageSessionDocWrite(
      state.doc,
      async ({ staged, before, markAppending, markCommitted }) => {
        if (!targetIsCurrent(state)) throw new Error('workspace_changed');
        const outcome = mutate(staged);
        if (!outcome.changed) {
          return {
            status:
              outcome.turnId === '__gone__'
                ? ('gone' as const)
                : ('noop' as const),
          };
        }
        staged.commit();
        const update = staged.export({ mode: 'update', from: before });
        markAppending();
        const result = await state.client.append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(update),
          },
        });
        if (!result.ok) return { status: 'failed' as const };
        state.doc.import(update);
        markCommitted();
        return { status: 'ok' as const, turnId: outcome.turnId };
      },
    );
    if (stagedResult.status !== 'ok') return stagedResult.status;
    persistSessionDocIfManaged(state);
    if (options?.bumpQueueWatermark !== false) {
      await state
        .markDispatch(state.id, stagedResult.turnId ?? state.id, true)
        .catch(() => undefined);
    }
    scheduleEmit(state, state.status);
    return 'ok';
  } finally {
    releaseDoc();
  }
}

export type ManageMessageQueueArgs =
  | { action: 'remove'; sessionId: string; itemId: string }
  | {
      action: 'reorder';
      sessionId: string;
      expectedIds?: string[];
      orderedIds: string[];
    }
  | { action: 'lock'; sessionId: string; itemId: string }
  | { action: 'unlock'; sessionId: string; itemId: string }
  | {
      action: 'save';
      sessionId: string;
      queueOperationId?: string;
      itemId: string;
      userId: string;
      userName?: string;
      text: string;
      quotes?: { id: string; text: string; comment?: string }[];
      retainedIds?: string[];
      attachmentBlocks?: any[];
      configChanged?: boolean;
      modelId?: string | null;
      modeId?: string;
      reasoningEffort?: string | null;
      reasoningEffortConfigId?: string;
      configOptionValues?: Record<string, unknown>;
      agentRoleId?: string | null;
      machineId?: string;
      agentConfigId?: string;
    }
  | {
      action: 'send';
      sessionId: string;
      machineId: string;
      queueSourceCid?: string;
      queueSourceRevision?: string;
      queueOperationId?: string;
      itemId: string;
      userId: string;
      userName?: string;
    };

function queueDecision(
  receipt: ReturnType<typeof readQueueReply>,
): ManageMessageQueueResult {
  if (receipt.state !== 'rejected') return { state: 'ok' };
  return ['revision_changed', 'claimed', 'lease_changed'].includes(
    receipt.outcome ?? '',
  )
    ? { state: 'gone', reason: receipt.outcome }
    : { state: 'rejected', reason: receipt.outcome };
}

async function manageHostQueue(
  state: SessionState,
  host: QueueHost | undefined,
  args: Exclude<ManageMessageQueueArgs, { action: 'save' }>,
  signal?: AbortSignal,
): Promise<ManageMessageQueueResult> {
  if (args.action === 'reorder') {
    // A peer can reorder the same revisions while the tap waits for an
    // earlier removal. Only the order the user acted on is a valid base.
    if (!args.expectedIds?.length)
      return { state: 'rejected', reason: 'order_changed' };
    if (
      !args.orderedIds.every(hostRevision) ||
      !args.expectedIds.every(hostRevision)
    )
      return { state: 'rejected', reason: 'mixed_queue' };
    const receipt = await queueOperation(
      state,
      host,
      {
        action: 'reorder',
        expected: args.expectedIds,
        ordered: args.orderedIds,
      },
      crypto.randomUUID(),
      signal,
    );
    return queueDecision(receipt);
  }
  const revisionId = args.itemId;
  const row = hostQueue(state.doc).find((item) => item.$cid === revisionId);
  if (!row) return { state: 'gone' };
  if (!host || row.machineId !== host.machineId || row.userId !== host.userId)
    return { state: 'rejected', reason: 'session_owner_changed' };
  if (args.action === 'send') {
    if (
      args.queueSourceCid !== revisionId ||
      args.queueSourceRevision !== row.$queueRevision ||
      args.machineId !== host.machineId ||
      args.userId !== host.userId
    )
      return { state: 'rejected', reason: 'revision_changed' };
    const r = await queueOperation(
      state,
      host,
      { action: 'send', revisionId },
      args.queueOperationId ?? crypto.randomUUID(),
      signal,
    );
    if (
      r.state !== 'rejected' &&
      (r.inputId !== row.userTurnId ||
        r.destinationId !==
          (row.paused ? 'queue-resend:' + row.userTurnId : row.userTurnId))
    )
      return { state: 'unknown', reason: 'queue_unconfirmed' };
    return queueDecision(r);
  }
  state.queueLeases ??= new Map();
  let leaseId = state.queueLeases.get(revisionId);
  if (args.action === 'lock' && !leaseId) {
    leaseId = crypto.randomUUID();
    state.queueLeases.set(revisionId, leaseId);
  }
  if (args.action === 'remove') {
    const r = await queueOperation(
      state,
      host,
      { action: 'remove', revisionId, leaseId },
      crypto.randomUUID(),
      signal,
    );
    if (r.state === 'accepted') state.queueLeases.delete(revisionId);
    return queueDecision(r);
  }
  if (!leaseId) return { state: 'rejected', reason: 'lease_changed' };
  const r = await queueOperation(
    state,
    host,
    { action: args.action, revisionId, leaseId },
    crypto.randomUUID(),
    signal,
  );
  if (args.action === 'unlock' || r.state === 'rejected')
    state.queueLeases.delete(revisionId);
  return queueDecision(r);
}

export async function manageMessageQueue(
  args: ManageMessageQueueArgs,
  expand: (
    text: string,
  ) => Promise<string | { text: string; spans?: MessageReference[] }> = async (
    text,
  ) => text,
  signal?: AbortSignal,
  workspaceReplica?: () => WorkspaceFlockReplica | undefined,
  signTurnIntent?: TurnIntentSigner,
  host?: QueueHost,
): Promise<ManageMessageQueueResult> {
  const state = active;
  if (!state || state.id !== args.sessionId) {
    return { state: 'rejected', reason: 'session_not_ready' };
  }
  if (!targetIsCurrent(state)) {
    return { state: 'rejected', reason: 'workspace_changed' };
  }
  const haltReason = e2eeHaltCodeForWorkspace(state.workspace);
  if (haltReason) {
    return { state: 'rejected', reason: haltReason };
  }
  if (!sessionControlsReady(state)) {
    return { state: 'rejected', reason: 'session_not_ready' };
  }
  if (state.target?.backend === 'roost') {
    const roostTarget = currentRoostTarget(state);
    if (!roostTarget || !state.roostReader) {
      return { state: 'rejected', reason: 'roost_input_unsupported' };
    }
    const isEncryptedRoost = Boolean(
      roostTarget.encrypted ||
      getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
    );
    if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
      return { state: 'rejected', reason: 'roost_input_unsupported' };
    }
    if (isLocallyReadOnlyRoost(state)) {
      return { state: 'rejected', reason: 'workspace_read_only' };
    }
  } else {
    const e2eeSession = getE2eeRpcSession();
    if (
      e2eeSession?.isWorkspaceEncrypted(state.workspace) &&
      !e2eeSession.canWriteWorkspace(state.workspace)
    ) {
      return { state: 'rejected', reason: 'workspace_read_only' };
    }
  }

  yieldBackgroundRecovery(state);
  const owned =
    args.action === 'reorder'
      ? args.orderedIds.some(hostRevision) ||
        !!args.expectedIds?.some(hostRevision)
      : hostRevision(args.itemId);
  if (owned && !host)
    return { state: 'rejected', reason: 'queue_owner_unavailable' };
  if (owned && args.action !== 'save') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      return await manageHostQueue(state, host, args, signal);
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_unconfirmed',
      };
    } finally {
      state.sending = false;
    }
  }
  if (args.action === 'remove') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        list.delete(index, 1);
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'reorder') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    if (!Array.isArray(args.orderedIds) || args.orderedIds.length === 0) {
      return { state: 'rejected', reason: 'invalid_order' };
    }
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        let targetPos = 0;
        let moved = false;
        const seen = new Set<string>();
        for (const wantedId of args.orderedIds) {
          if (seen.has(wantedId)) continue;
          seen.add(wantedId);
          const currentIndex = findQueueItemIndex(list, wantedId);
          if (currentIndex < 0) continue;
          if (currentIndex !== targetPos) {
            list.move(currentIndex, targetPos);
            moved = true;
          }
          targetPos += 1;
        }
        return { changed: moved, turnId: args.orderedIds[0] };
      });
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'lock') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const startedAt = serverClock.now();
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        map.set('isEditing', true);
        map.set('editingStartedAt', startedAt);
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'unlock') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    state.sending = true;
    try {
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        if (map.get('isEditing') !== true) return { changed: false };
        map.set('isEditing', false);
        map.delete('editingStartedAt');
        return { changed: true, turnId: args.itemId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  if (args.action === 'save') {
    if (state.sending)
      return { state: 'rejected', reason: 'session_not_ready' };
    const quotes = messageQuotes(args.quotes);
    if (!quotes) return { state: 'rejected', reason: 'invalid_message' };
    if (typeof args.text !== 'string' || args.text.length > 32000) {
      return { state: 'rejected', reason: 'invalid_message' };
    }
    if (!isValidQueueConfigOptions(args.configOptionValues)) {
      return { state: 'rejected', reason: 'invalid_config_options' };
    }
    const added = args.attachmentBlocks ?? [];
    if (
      !Array.isArray(added) ||
      added.length > 16 ||
      added.some((block) => !isValidQueueAttachmentBlock(block))
    ) {
      return { state: 'rejected', reason: 'invalid_attachment' };
    }
    const saveSignal = signal
      ? AbortSignal.any([state.controller.signal, signal])
      : state.controller.signal;
    state.sending = true;
    try {
      saveSignal.throwIfAborted();
      let composedText = args.text.trim();
      let composedSpans: (MessageReference | MessageQuoteSpan)[] | undefined;
      if (composedText) {
        const expanded = await raceWithAbort(saveSignal, expand(composedText));
        saveSignal.throwIfAborted();
        composedText = typeof expanded === 'string' ? expanded : expanded.text;
        composedSpans =
          typeof expanded === 'string' ? undefined : expanded.spans;
      }
      if (composedText.length > 32000) {
        return { state: 'rejected', reason: 'invalid_message' };
      }
      if (quotes.length > 0) {
        ({ text: composedText, spans: composedSpans } = appendMessageQuotes(
          composedText,
          composedSpans ?? [],
          quotes,
        ));
      }
      if (sessions.get(state.id) !== state || !sessionControlsReady(state)) {
        return { state: 'rejected', reason: 'session_not_ready' };
      }
      const liveList = state.doc.getMovableList('mq');
      const orig: Record<string, any> | undefined = owned
        ? hostQueue(state.doc).find((row) => row.$cid === args.itemId)
        : (liveList.toJSON() as any[])[
            findQueueItemIndex(liveList, args.itemId)
          ];
      if (!orig) return { state: 'gone' };
      const origConfig =
        orig?.acpSessionConfig && typeof orig.acpSessionConfig === 'object'
          ? (orig.acpSessionConfig as Record<string, any>)
          : {};
      const origNonText = (
        Array.isArray(origConfig.inputBlocks) ? origConfig.inputBlocks : []
      ).filter(
        (block: any) =>
          block && typeof block === 'object' && block.type !== 'text',
      );
      let keptNonText: any[];
      if (args.retainedIds !== undefined) {
        const retained = new Set(args.retainedIds);
        const byId = new Map<string, unknown>(
          origNonText.map((block: unknown, index: number) => [
            `kept:${index}`,
            block,
          ]),
        );
        if (
          retained.size !== args.retainedIds.length ||
          args.retainedIds.some((id) => !byId.has(id))
        ) {
          return { state: 'rejected', reason: 'missing_attachment' };
        }
        keptNonText = args.retainedIds.map((id) => byId.get(id));
      } else {
        keptNonText = origNonText;
      }
      const combinedAttachments = [...keptNonText, ...added];
      const imageCount = combinedAttachments.filter(
        (block) => block.type === 'image',
      ).length;
      const fileCount = combinedAttachments.filter(
        (block) => block.type === 'file',
      ).length;
      if (imageCount > 8 || fileCount > 8 || combinedAttachments.length > 16) {
        return { state: 'rejected', reason: 'attachment_limit' };
      }
      const inputBlocks: any[] = [
        ...combinedAttachments,
        ...(composedText
          ? [
              {
                type: 'text',
                text: composedText,
                ...(composedSpans?.length ? { spans: composedSpans } : {}),
              },
            ]
          : []),
      ];
      if (inputBlocks.length === 0) {
        return { state: 'rejected', reason: 'empty_message' };
      }
      const task = queueTaskPreview(composedText, inputBlocks);
      let nextConfig: Record<string, any>;
      if (!args.configChanged) {
        nextConfig = {
          ...origConfig,
          prompt: composedText,
          inputBlocks,
        };
      } else {
        const baseOptions =
          origConfig.configOptionValues &&
          typeof origConfig.configOptionValues === 'object' &&
          !Array.isArray(origConfig.configOptionValues)
            ? { ...(origConfig.configOptionValues as Record<string, unknown>) }
            : {};
        const nextOptions: Record<string, unknown> = {
          ...baseOptions,
          ...args.configOptionValues,
        };
        applyReasoningEffortOption(
          nextOptions,
          args.reasoningEffort,
          args.reasoningEffortConfigId,
        );
        const nextModeId = args.modeId ?? origConfig.modeId;
        const nextModelId =
          args.modelId === null
            ? undefined
            : (args.modelId ?? origConfig.modelId);
        let role: TurnRole | undefined;
        if (
          args.agentRoleId !== undefined &&
          args.agentRoleId !== null &&
          args.agentRoleId.trim()
        ) {
          if (!args.machineId || !args.agentConfigId) {
            return { state: 'rejected', reason: 'role_unavailable' };
          }
          try {
            role = await resolveTurnRole(
              {
                workspaceId: state.workspace,
                roleId: args.agentRoleId,
                userId: args.userId,
                machineId: args.machineId,
                agentConfigId: args.agentConfigId,
              },
              () => sessionGrant(state),
              AbortSignal.any([saveSignal, AbortSignal.timeout(15000)]),
              undefined,
              workspaceReplica,
            );
          } catch (error) {
            return {
              state: 'rejected',
              reason:
                error instanceof Error ? error.message : 'role_unavailable',
            };
          }
          saveSignal.throwIfAborted();
          if (
            sessions.get(state.id) !== state ||
            !sessionControlsReady(state)
          ) {
            return { state: 'rejected', reason: 'session_not_ready' };
          }
          const applied = roleRunConfigApplied(role.runConfig, {
            modelId: nextModelId ?? null,
            modeId: nextModeId,
            configOptionValues: nextOptions,
          });
          if (!applied) return { state: 'rejected', reason: 'role_changed' };
        }
        nextConfig = {
          ...origConfig,
          prompt: composedText,
          inputBlocks,
          modeId: nextModeId,
          modelId: nextModelId,
          configOptionValues:
            Object.keys(nextOptions).length > 0 ? nextOptions : undefined,
        };
        if (args.agentRoleId === null) {
          nextConfig.agentRoleId = null;
          delete nextConfig.agentRoleRevision;
          delete nextConfig.agentRoleSnapshot;
          delete nextConfig.memory;
        } else if (role) {
          nextConfig.agentRoleId = role.id;
          nextConfig.agentRoleRevision = role.revision;
          nextConfig.agentRoleSnapshot = {
            id: role.id,
            revision: role.revision,
            name: role.name,
            emoji: role.emoji,
          };
          if (role.runConfig.memory) {
            nextConfig.memory = role.runConfig.memory;
          } else {
            delete nextConfig.memory;
          }
        } else if (origConfig.agentRoleId) {
          const isIndependentPlan = (key: string) =>
            key === 'plan_mode' || key === 'collaboration_mode';
          const prevNonPlan = Object.entries(baseOptions).filter(
            ([key]) => !isIndependentPlan(key),
          );
          const nextNonPlan = Object.entries(nextOptions).filter(
            ([key]) => !isIndependentPlan(key),
          );
          const drifted =
            nextModelId !== origConfig.modelId ||
            nextModeId !== origConfig.modeId ||
            prevNonPlan.length !== nextNonPlan.length ||
            nextNonPlan.some(([key, value]) => baseOptions[key] !== value);
          if (drifted) {
            nextConfig.agentRoleId = null;
            delete nextConfig.agentRoleRevision;
            delete nextConfig.agentRoleSnapshot;
            delete nextConfig.memory;
          }
        }
      }
      const userTurnId =
        typeof orig.userTurnId === 'string' && orig.userTurnId.trim()
          ? orig.userTurnId.trim()
          : args.itemId;
      delete nextConfig.e2eeIntent;
      if (owned) {
        const leaseId = state.queueLeases?.get(args.itemId);
        if (
          !leaseId ||
          !host ||
          args.userId !== host.userId ||
          args.machineId !== host.machineId
        )
          return { state: 'rejected', reason: 'lease_changed' };
        const receipt = await queueOperation(
          state,
          host,
          {
            action: 'save',
            leaseId,
            revisionId: args.itemId,
            body: {
              task,
              acpSessionConfig: nextConfig,
              userName: args.userName,
            },
          },
          args.queueOperationId ?? 'save:' + leaseId,
          saveSignal,
        );
        if (receipt.state === 'accepted') {
          if (receipt.inputId !== userTurnId)
            return { state: 'unknown', reason: 'queue_unconfirmed' };
          state.queueLeases?.delete(args.itemId);
          return { state: 'ok', revisionId: receipt.revisionId };
        }
        return queueDecision(receipt);
      }
      const savedIntent = signTurnIntent
        ? await raceWithAbort(
            saveSignal,
            signTurnIntent({
              workspaceId: state.workspace,
              targetMachineId: args.machineId ?? '',
              sessionId: state.id,
              userTurnId,
              inputConfig: nextConfig,
            }),
          )
        : undefined;
      saveSignal.throwIfAborted();
      const outcome = await appendStagedQueueUpdate(state, (staged) => {
        const list = staged.getMovableList('mq');
        const index = findQueueItemIndex(list, args.itemId);
        if (index < 0) return { changed: false, turnId: '__gone__' };
        const map = list.get(index);
        if (!(map instanceof LoroMap)) throw new Error('invalid_queue');
        staged
          .getMap('humanInputReceipts')
          .set(userTurnId, { userId: args.userId.trim() });
        map.set('task', task);
        map.set('userId', args.userId);
        if (typeof args.userName === 'string' && args.userName.trim()) {
          map.set('userName', args.userName.trim());
        }
        if (savedIntent) {
          map.set('e2eeIntent', savedIntent);
        }
        map.set('isEditing', false);
        map.delete('editingStartedAt');
        const configMap = map.setContainer('acpSessionConfig', new LoroMap());
        for (const [key, value] of Object.entries(nextConfig)) {
          if (value !== undefined && key !== 'e2eeIntent')
            configMap.set(key, value);
        }
        return { changed: true, turnId: userTurnId };
      });
      if (outcome === 'gone') return { state: 'gone' };
      if (outcome === 'failed')
        return { state: 'unknown', reason: 'upload_failed' };
      return { state: 'ok' };
    } catch (error) {
      return {
        state: 'unknown',
        reason: error instanceof Error ? error.message : 'queue_write_failed',
      };
    } finally {
      state.sending = false;
    }
  }

  // action === 'send': explicitly promote & dispatch a queued/paused row while idle
  if (state.sending) return { state: 'rejected', reason: 'session_not_ready' };
  if (
    state.target?.backend === 'roost' &&
    state.target.machineId !== args.machineId
  ) {
    return { state: 'rejected', reason: 'session_owner_changed' };
  }
  state.sending = true;
  const releaseDoc = holdDoc(state);
  try {
    const liveList = state.doc.getMovableList('mq');
    const liveIndex = findQueueItemIndex(liveList, args.itemId);
    if (liveIndex < 0) return { state: 'gone' };
    const elem = liveList.get(liveIndex);
    const cid = elem instanceof LoroMap ? elem.id : args.itemId;
    const item = (liveList.toJSON() as any[])[liveIndex] as Record<string, any>;
    const revision = queueRevision(item);
    if (
      (args.queueSourceCid && args.queueSourceCid !== cid) ||
      (args.queueSourceRevision && args.queueSourceRevision !== revision)
    )
      return { state: 'rejected', reason: 'message_not_queued' };
    const matchesSource = (value: unknown) =>
      value instanceof LoroMap &&
      value.id === cid &&
      queueRevision(value.toJSON()) === revision;
    const rawConfig = item?.acpSessionConfig;
    if (
      !rawConfig ||
      typeof rawConfig !== 'object' ||
      Array.isArray(rawConfig)
    ) {
      return { state: 'rejected', reason: 'invalid_queue' };
    }
    const {
      _lodyDeliveryKind: _d,
      _lodySteerMode: _m,
      _lodySteerTarget: _t,
      e2eeIntent: _ignoredQueuedIntent,
      ...inputConfig
    } = rawConfig as Record<string, any>;
    const paused = item.paused === true;
    const originalTurnId =
      typeof item.userTurnId === 'string' && item.userTurnId.trim()
        ? item.userTurnId.trim()
        : `queued-${cid}`;
    if (hasHostOffer(state.doc, originalTurnId))
      return { state: 'rejected', reason: 'revision_changed' };
    const userTurnId = paused
      ? `queue-resend:${originalTurnId}`
      : originalTurnId;
    if (state.target?.backend === 'roost') {
      const roostTarget = currentRoostTarget(state);
      if (
        !roostTarget ||
        roostTarget.protocolSupported === false ||
        !state.roostReader
      ) {
        return { state: 'rejected', reason: 'session_not_ready' };
      }
      const isEncryptedRoost = Boolean(
        roostTarget.encrypted ||
        getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
      );
      if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
        return { state: 'rejected', reason: 'roost_input_unsupported' };
      }
      if (isLocallyReadOnlyRoost(state)) {
        return { state: 'rejected', reason: 'workspace_read_only' };
      }
    }
    let promotedIntent: string | undefined;
    if (signTurnIntent) {
      promotedIntent = await signTurnIntent({
        workspaceId: state.workspace,
        targetMachineId: args.machineId,
        sessionId: state.id,
        userTurnId,
        inputConfig,
      });
    } else if (typeof item.e2eeIntent === 'string') {
      promotedIntent = item.e2eeIntent;
    }
    let promotedUserId = args.userId;
    if (!paused && typeof item.userId === 'string' && item.userId) {
      promotedUserId = item.userId;
    }
    let promotedTimestamp = new Date().toISOString();
    if (!paused && typeof item.timestamp === 'string' && item.timestamp) {
      promotedTimestamp = item.timestamp;
    }
    let taskText = '';
    if (typeof inputConfig.prompt === 'string') {
      taskText = inputConfig.prompt;
    } else if (typeof item.task === 'string') {
      taskText = item.task;
    }
    if (state.target?.backend === 'roost') {
      const roostTarget = currentRoostTarget(state);
      if (
        !roostTarget ||
        roostTarget.protocolSupported === false ||
        !state.roostReader
      ) {
        return { state: 'rejected', reason: 'session_not_ready' };
      }
      const isEncryptedRoost = Boolean(
        roostTarget.encrypted ||
        getE2eeRpcSession()?.isWorkspaceEncrypted(state.workspace),
      );
      if (isEncryptedRoost && roostTarget.e2eeRoostSupported === false) {
        return { state: 'rejected', reason: 'roost_input_unsupported' };
      }
      if (isLocallyReadOnlyRoost(state)) {
        return { state: 'rejected', reason: 'workspace_read_only' };
      }
      const prepared = buildPendingUserHistoryEntry({
        userId: promotedUserId,
        inputBlocks: inputConfig.inputBlocks ?? [
          { type: 'text', text: taskText },
        ],
        timestamp: promotedTimestamp,
        status: 'pending',
        inputConfig,
      });
      if (!prepared) return { state: 'rejected', reason: 'invalid_message' };
      const input = parseHistoryWrite(HistoryEntryWriteSchema, {
        ...prepared,
        id: userTurnId,
        ...(promotedIntent ? { e2eeIntent: promotedIntent } : {}),
      });
      const canPromote = () => {
        const index = findQueueItemIndex(liveList, args.itemId);
        return (
          index >= 0 &&
          !signal?.aborted &&
          active === state &&
          targetIsCurrent(state) &&
          matchesSource(liveList.get(index))
        );
      };
      if (!canPromote())
        return { state: 'unknown', reason: 'message_not_queued' };
      try {
        await persistRoostControlReceipt(state, userTurnId, promotedUserId);
      } catch (error) {
        if (isControlReceiptReadOnlyError(error)) {
          return { state: 'rejected', reason: 'workspace_read_only' };
        }
        return { state: 'rejected', reason: 'upload_failed' };
      }
      let accepted: Awaited<
        ReturnType<typeof state.roostReader.acceptUserTurn>
      >;
      try {
        if (!canPromote())
          return { state: 'unknown', reason: 'message_not_queued' };
        accepted = await state.roostReader.acceptUserTurn(input);
        if (!accepted.active || accepted.turnId !== userTurnId)
          return { state: 'unknown', reason: 'message_not_queued' };
      } catch (error) {
        if (isRoostReadOnlyError(error)) {
          return { state: 'rejected', reason: 'workspace_read_only' };
        }
        if (error instanceof RoostCloudHistoryRequestError) {
          return {
            state: 'rejected',
            reason: roostRequestFailureReason(error),
          };
        }
        if (isRoostTerminalError(error)) {
          return {
            state: 'rejected',
            reason: extractRoostErrorCode(error) ?? 'upload_failed',
          };
        }
        return { state: 'rejected', reason: 'upload_failed' };
      }
      const outcome = await appendStagedQueueUpdate(
        state,
        (staged) => {
          const list = staged.getMovableList('mq');
          const idx = findQueueItemIndex(list, args.itemId);
          if (idx < 0) return { changed: false, turnId: '__gone__' };
          if (
            signal?.aborted ||
            active !== state ||
            !matchesSource(list.get(idx))
          )
            return { changed: false };
          list.delete(idx, 1);
          return { changed: true, turnId: userTurnId };
        },
        { bumpQueueWatermark: false },
      );
      if (outcome !== 'ok')
        return { state: 'unknown', reason: 'upload_failed' };
      let acked = false;
      try {
        acked = await accepted.waitForUploadAck(
          ROOST_DISPATCH_UPLOAD_ACK_TIMEOUT_MS,
          state.controller.signal,
        );
      } catch (error) {
        if (isRoostReadOnlyError(error)) {
          return { state: 'unknown', reason: 'workspace_read_only' };
        }
        if (error instanceof RoostCloudHistoryRequestError) {
          return {
            state: 'unknown',
            reason: roostRequestFailureReason(error),
          };
        }
        if (isRoostTerminalError(error)) {
          return {
            state: 'unknown',
            reason: extractRoostErrorCode(error) ?? 'upload_failed',
          };
        }
        acked = false;
      }
      const dispatchRpc = {
        machineId: args.machineId,
        userId: promotedUserId,
        timestamp: promotedTimestamp,
        inputConfig,
        ...(promotedIntent ? { e2eeIntent: promotedIntent } : {}),
      };
      if (!acked) {
        enqueuePendingRoostDispatch(state, {
          turnId: userTurnId,
          waitForUploadAck: accepted.waitForUploadAck,
          dispatchRpc,
        });
        return { state: 'ok' };
      }
      const latest = currentRoostTarget(state)?.latestUserMsgId;
      if (!(await isNewerRoostPointer(state, latest, userTurnId))) {
        try {
          await state.markDispatch(state.id, userTurnId);
        } catch {
          enqueuePendingRoostDispatch(state, {
            turnId: userTurnId,
            waitForUploadAck: accepted.waitForUploadAck,
            dispatchRpc,
          });
          return { state: 'ok' };
        }
        void machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            sessionId: state.id,
            userTurnId,
            userId: promotedUserId,
            timestamp: promotedTimestamp,
            inputConfig,
            ...(promotedIntent ? { e2eeIntent: promotedIntent } : {}),
          },
          () => sessionGrant(state),
          AbortSignal.any([
            state.controller.signal,
            AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
          ]),
        )
          .then((reply) => {
            const rpcResult = reply.result as
              { accepted?: boolean } | undefined;
            if (rpcResult?.accepted) {
              markRpcDelivered(state, userTurnId);
            }
          })
          .catch(() => {});
      }
      return { state: 'ok' };
    }
    const outcome = await appendStagedQueueUpdate(
      state,
      (staged) => {
        const list = staged.getMovableList('mq');
        const idx = findQueueItemIndex(list, args.itemId);
        if (idx < 0) return { changed: false, turnId: '__gone__' };
        if (
          signal?.aborted ||
          active !== state ||
          !matchesSource(list.get(idx))
        )
          return { changed: false };
        staged
          .getMap('humanInputReceipts')
          .set(userTurnId, { userId: promotedUserId.trim() });
        appendUserTurn(
          staged,
          userTurnId,
          taskText,
          promotedUserId,
          inputConfig,
          promotedTimestamp,
          'pending',
          promotedIntent,
        );
        list.delete(idx, 1);
        return { changed: true, turnId: userTurnId };
      },
      { bumpQueueWatermark: false },
    );
    if (outcome === 'gone') return { state: 'gone' };
    if (outcome !== 'ok') return { state: 'unknown', reason: 'upload_failed' };
    const prepareCancel = new AbortController();
    const prepareSignal = AbortSignal.any([
      state.controller.signal,
      prepareCancel.signal,
    ]);
    const preparedReply = prepareRpcReply(
      state.workspace,
      args.machineId,
      () => sessionGrant(state),
      prepareSignal,
      DISPATCH_RPC_TIMEOUT_MS,
    );
    preparedReply.catch(() => {});
    try {
      await state.markDispatch(state.id, userTurnId);
    } catch (error) {
      prepareCancel.abort();
      throw error;
    }
    scheduleEmit(state, 'live');
    try {
      const rpcSignal = AbortSignal.any([
        state.controller.signal,
        AbortSignal.timeout(DISPATCH_RPC_TIMEOUT_MS),
      ]);
      const reply = await raceWithAbort(
        rpcSignal,
        machineRpc(
          state.workspace,
          args.machineId,
          'session/dispatch-turn',
          {
            sessionId: state.id,
            userTurnId,
            userId: promotedUserId,
            timestamp: promotedTimestamp,
            inputConfig,
            ...(promotedIntent ? { e2eeIntent: promotedIntent } : {}),
          },
          () => sessionGrant(state),
          rpcSignal,
          undefined,
          DISPATCH_RPC_TIMEOUT_MS,
          undefined,
          preparedReply,
        ),
      );
      const rpcResult = reply.result as { accepted?: boolean } | undefined;
      if (rpcResult?.accepted) {
        markRpcDelivered(state, userTurnId);
      }
    } catch {
      prepareCancel.abort();
      // Durable dispatch pointer already landed.
    }
    return { state: 'ok' };
  } catch (error) {
    return {
      state: 'unknown',
      reason: error instanceof Error ? error.message : 'queue_write_failed',
    };
  } finally {
    state.sending = false;
    releaseDoc();
  }
}
