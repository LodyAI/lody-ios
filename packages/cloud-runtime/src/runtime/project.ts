import { hostQueue, hostRevision, inputEvidence } from './queue-operations.ts';
import { queueRevision } from './queue-transfer.ts';
import {
  jsonBytes,
  SESSION_WINDOW_BYTES,
  textPreview,
} from './session-window.ts';
import {
  proposalOf,
  type ProposalPresentation,
} from '../protocol/proposals.ts';
import {
  operationPresentation,
  type OperationPresentation,
} from './operation-presentation.ts';
import {
  type SessionUsage,
  projectSessionUsage,
} from '../protocol/session-usage.ts';
import {
  readAgentMessageAuthor,
  type AgentMessageAuthorSummary,
} from '../protocol/message-author.ts';
import { presentMessageText } from '../protocol/message-references.ts';
import { splitMessageQuotes } from '../protocol/message-quotes.ts';
import {
  readTurnMetadata,
  type TurnMetadata,
} from '../protocol/turnMetadata.ts';
import { resolveSessionComposerState } from '../protocol/session-composer.ts';
import { executionProjection, type SteerReceipt } from './execution';
import type { E2eeAttachmentManifest } from '../contract/e2ee.ts';

function normalizeAttachmentEncryption(
  raw: unknown,
): E2eeAttachmentManifest | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const obj = raw as Record<string, unknown>;
  if (
    obj.v !== 1 ||
    typeof obj.key !== 'string' ||
    typeof obj.resourceId !== 'string' ||
    (obj.kind !== 'file' && obj.kind !== 'image') ||
    typeof obj.sizeBytes !== 'number' ||
    !Number.isSafeInteger(obj.sizeBytes) ||
    obj.sizeBytes <= 0 ||
    typeof obj.fileName !== 'string' ||
    typeof obj.mimeType !== 'string' ||
    !Array.isArray(obj.parts) ||
    obj.parts.length === 0 ||
    !obj.parts.every((p) => typeof p === 'string' && p.length > 0)
  ) {
    return undefined;
  }
  return {
    v: 1,
    key: obj.key,
    resourceId: obj.resourceId,
    kind: obj.kind,
    sizeBytes: obj.sizeBytes,
    fileName: obj.fileName,
    mimeType: obj.mimeType,
    parts: [...(obj.parts as string[])],
  };
}
import type { LoroDoc, LoroList, LoroMap } from 'loro-crdt/base64';
import {
  disposeHistoryIndex,
  getHistoryIndex,
  hasEntryExecutionBlocker,
  isLoroList,
  isLoroMap,
  isLoroText,
  readContainerValue,
  readField,
  readScalar,
  readShallowInputConfig,
  readString,
  type LoroHistoryIndex,
} from './loro-history.ts';
import {
  parseQuestionMeta,
  samePermissionOutcome,
} from '../protocol/permissionQuestions.ts';
import type {
  LiveSessionStatus,
  QuestionMeta,
  QueuedAttachmentSummary,
  QueuedMessageSummary,
  QueuedRunConfigSummary,
} from '../models/session.ts';
import { billableTurnCount } from './billing';
import type { RoostHistorySyncState } from './upstream-roost.js';
import { previewSummary } from './preview';

export type SessionSettledTargetMeta = {
  sessionId: string;
  title?: string;
  settledAt?: number;
  deferred?: boolean;
};

export type SessionSettledSourceMeta = {
  sessionId: string;
  title?: string;
};

export type SystemNoticeMeta = {
  reason?: string;
  code?: string;
  message?: string;
  /** `agent_warning`: which Lody path raised it (web `AgentWarningNoticeBody`). */
  source?: string;
  /** `session_fork_origin`: the conversation this one was forked from. */
  sourceSessionId?: string;
  sourceTitle?: string;
  /** `resume_from_external_chat_history`: the imported history was cut to fit. */
  truncated?: boolean;
  /** `session_settled`: target conversations marked settled, and optional initiating parent. */
  targets?: SessionSettledTargetMeta[];
  sourceSession?: SessionSettledSourceMeta;
  sourceTurnId?: string;
};

/** Web `WorktreeScriptNoticeView` reads at most this much of a step's output. */
const WORKTREE_OUTPUT_TAIL = 8000;

export type ItemSummary =
  | {
      itemId: string;
      rev: number;
      type:
        | 'operation_progress'
        | 'operation_completion'
        | 'operation_completion_batch';
      operation: OperationPresentation;
    }
  | {
      itemId: string;
      rev: number;
      type: 'system_notice';
      name: string;
      meta?: SystemNoticeMeta;
      /** `agent_role_proposal` / `schedule_proposal` / `schedule_edit_proposal`, when well-formed. */
      proposal?: ProposalPresentation;
    }
  | {
      itemId: string;
      rev: number;
      type: 'worktree_script';
      phase: 'setup' | 'cleanup';
      status: 'in_progress' | 'completed' | 'failed';
      /** Each command with the tail of its output. */
      steps: {
        command: string;
        status: 'in_progress' | 'completed' | 'failed';
        output: string;
      }[];
    }
  | {
      itemId: string;
      rev: number;
      type: 'text';
      text: string;
      copyText?: string;
    }
  | { itemId: string; rev: number; type: 'thought'; text: string }
  | {
      itemId: string;
      rev: number;
      type: 'proposed_plan';
      turnId: string;
      markdown: string;
      status: 'delta' | 'completed' | 'cleared';
      isLatest: boolean;
    }
  | {
      itemId: string;
      rev: number;
      type: 'tool_call';
      kind: string;
      title: string;
      status: string;
      path?: string;
      added?: number;
      removed?: number;
      hasDetail: boolean;
      /** Plan text a `switch_mode` (plan-approval) card carries; see `planExitMarkdown`. */
      plan?: string;
      /** Web `isProcessStatusToolCall`: a one-line status (e.g. context compaction), not a tool card. */
      activityKind?: 'context_compaction' | 'codex_retry';
      permission?: {
        requestId: string;
        pending: boolean;
        options?: { optionId: string; name: string; kind?: string }[];
        kind?: 'permission' | 'ask_user_question';
        questionMeta?: QuestionMeta;
        /** The option a settled request was answered with (history `outcome.optionId`). */
        chosenOptionId?: string;
        /** The request was withdrawn (history outcome `cancelled`), not answered. */
        withdrawn?: boolean;
      };
    }
  | {
      itemId: string;
      rev: number;
      type: 'plan';
      entries: { content: string; status: string; priority?: string }[];
    }
  | {
      itemId: string;
      rev: number;
      type: 'subagent_task';
      taskId: string;
      status: string;
      actor?: string;
      description?: string;
      lastToolName?: string;
      summary?: string;
      progressSummary?: string;
      error?: string;
      isBackgrounded?: boolean;
      skipTranscript?: boolean;
      startedAtEpochSeconds?: number;
      endedAtEpochSeconds?: number;
      modelId?: string;
      reasoningEffort?: string;
      totalTokens?: number;
      toolCallCount?: number;
      group?: 'subagents' | 'tasks';
      run?: { sessionId: string; state: string; items: ItemSummary[] };
    }
  | { itemId: string; rev: number; type: string };

export type EntrySummary = TurnMetadata & {
  id: string;
  rev: number;
  role: string;
  status: string;
  delivered?: boolean;
  finished: boolean;
  userTurnId?: string;
  userId?: string;
  inputRevision?: string;
  inputResult?: string;
  inputTarget?: string;
  author?: AgentMessageAuthorSummary;
  executionId?: string;
  executionFinished?: boolean;
  steerCount?: number;
  delivery?: string;
  holdOpen?: boolean;
  timestamp?: string;
  startedAt?: number;
  endedAt?: number;
  permissionWaitMs?: number;
  modelInfo?: { modelId?: string; name?: string; thoughtLevel?: string };
  items: ItemSummary[];
};

export type Envelope = {
  v: 1;
  status: string;
  reason?: string;
  liveStatus?: LiveSessionStatus;
  revision: number;
  sendReady?: boolean;
  controlReady?: boolean;
  billableTurnCount?: number;
  usage?: SessionUsage;
  historyHasMore?: boolean;
  historyLoading?: boolean;
  historySync?: RoostHistorySyncState;
  awaitingUserSince?: number;
  preview?: { label: string; active: boolean };
  composer?: {
    modelId?: string;
    modeId?: string;
    effort?: string;
    configOptionValues?: Record<string, string | boolean>;
    /** The Role the latest turn ran as; null after an explicit None (web). */
    agentRoleId?: string | null;
    /** The conversation's persisted MCP server selection (including [] when none). */
    mcpServerIds?: string[];
  };
  composerTurnKey?: string;
  queuedMessages?: QueuedMessageSummary[];
  entries: EntrySummary[];
};

let revision = 0;
type CachedLoroEntry = {
  generation: number;
  version: number;
  pendingKey: string;
  value: EntrySummary & { userTurnId?: string };
};
type CachedLoroItem = {
  generation: number;
  version: number;
  entryId: string;
  role: string;
  identity: string;
  parentItemId?: string;
  value: ItemSummary;
};
type Projection = {
  revs: Map<string, { rev: number; fingerprint?: string }>;
  entries: Map<
    string,
    { fingerprint: string; value: EntrySummary & { userTurnId?: string } }
  >;
  loroEntries: Map<string, CachedLoroEntry>;
  loroItems: Map<string, CachedLoroItem>;
};
const projections = new WeakMap<LoroDoc, Projection>();
function projectionFor(doc: LoroDoc) {
  let projection = projections.get(doc);
  if (!projection) {
    projection = {
      revs: new Map(),
      entries: new Map(),
      loroEntries: new Map(),
      loroItems: new Map(),
    };
    projections.set(doc, projection);
  }
  return projection;
}
// Clipping is uncommon. Drop rejected bodies and their cached encodings
// together, keeping revision counters monotonic for outstanding detail reads.
export function retainProjectedWindow(doc: LoroDoc, entries: EntrySummary[]) {
  const cached = projections.get(doc);
  if (!cached) return;
  const visible = new Set(entries.map((entry) => entry.id));
  for (const [key, entry] of cached.loroEntries)
    if (!visible.has(entry.value.id)) cached.loroEntries.delete(key);
  for (const [key, item] of cached.loroItems)
    if (!visible.has(item.entryId)) cached.loroItems.delete(key);
  for (const key of cached.entries.keys())
    if (!visible.has(key)) cached.entries.delete(key);
  for (const [key, item] of cached.revs) {
    let end = key.indexOf('/');
    while (end >= 0 && !visible.has(key.slice(0, end)))
      end = key.indexOf('/', end + 1);
    if (end < 0) delete item.fingerprint;
  }
}

export function disposeProjection(doc: LoroDoc) {
  projections.delete(doc);
  disposeHistoryIndex(doc);
}
function bump(projection: Projection, key: string, fingerprint: string) {
  const previous = projection.revs.get(key);
  if (previous && previous.fingerprint === fingerprint) return previous.rev;
  const rev = (previous?.rev ?? 0) + 1;
  projection.revs.set(key, { rev, fingerprint });
  return rev;
}

export function itemRev(doc: LoroDoc, entryId: string, itemId: string) {
  return projectionFor(doc).revs.get(`${entryId}/${itemId}`)?.rev ?? 0;
}

export function identityAt(list: LoroList, index: number) {
  const id = list.getIdAt(index);
  return id ? `${id.peer}:${id.counter}` : `idx:${index}`;
}

function uniqueItemId(
  seen: Set<string>,
  candidate: string,
  fallbackIdentity: string,
  index: number,
): string {
  const base = candidate.length > 0 ? candidate : fallbackIdentity;
  if (!seen.has(base)) {
    seen.add(base);
    return base;
  }
  const withIdentity = `${base}#${fallbackIdentity}`;
  if (!seen.has(withIdentity)) {
    seen.add(withIdentity);
    return withIdentity;
  }
  let seq = index;
  let next = `${base}#${seq}`;
  while (seen.has(next)) {
    seq += 1;
    next = `${base}#${seq}`;
  }
  seen.add(next);
  return next;
}

function deduplicateItemIds(
  items: ItemSummary[],
  identities: readonly string[],
): ItemSummary[] {
  const seen = new Set<string>();
  let changed = false;
  const result = items.map((item, index) => {
    const nextId = uniqueItemId(
      seen,
      item.itemId,
      identities[index] ?? `idx:${index}`,
      index,
    );
    if (nextId === item.itemId) return item;
    changed = true;
    return { ...item, itemId: nextId };
  });
  return changed ? result : items;
}

function finiteNumberOrUndefined(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value)
    ? value
    : undefined;
}

function nonNegativeNumberOrUndefined(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0
    ? value
    : undefined;
}

function trimmedStringOrUndefined(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function subagentTaskMetadata(fields: {
  actor: unknown;
  subagentType: unknown;
  workflowName: unknown;
  taskType: unknown;
  modelId: unknown;
  startedAtEpochSeconds: unknown;
  endedAtEpochSeconds: unknown;
  lastToolName: unknown;
  usage: unknown;
  run: unknown;
}) {
  const snapshot = readField(fields.run, 'snapshot');
  const progress = readField(fields.run, 'progress');
  const rawActor = trimmedStringOrUndefined(readScalar(fields.actor));
  const rawTaskType = trimmedStringOrUndefined(readScalar(fields.taskType));
  const actor =
    rawActor === 'local_bash' || rawTaskType === 'local_bash'
      ? 'Bash'
      : (rawActor ??
        trimmedStringOrUndefined(readScalar(fields.subagentType)) ??
        trimmedStringOrUndefined(readScalar(fields.workflowName)));
  const modelId =
    snapshot != null
      ? trimmedStringOrUndefined(readScalar(readField(snapshot, 'modelId')))
      : trimmedStringOrUndefined(readScalar(fields.modelId));
  const reasoningEffort =
    snapshot != null
      ? trimmedStringOrUndefined(
          readScalar(readField(snapshot, 'reasoningEffort')),
        )
      : undefined;
  const startedAtEpochSeconds =
    nonNegativeNumberOrUndefined(readScalar(fields.startedAtEpochSeconds)) ??
    nonNegativeNumberOrUndefined(
      readScalar(readField(snapshot, 'startedAtEpochSeconds')),
    );
  const endedAtEpochSeconds =
    nonNegativeNumberOrUndefined(readScalar(fields.endedAtEpochSeconds)) ??
    nonNegativeNumberOrUndefined(
      readScalar(readField(snapshot, 'endedAtEpochSeconds')),
    );
  const progressSummary = trimmedStringOrUndefined(
    readScalar(readField(progress, 'summary')),
  );
  const lastToolName =
    trimmedStringOrUndefined(readScalar(readField(progress, 'lastToolName'))) ??
    trimmedStringOrUndefined(readScalar(fields.lastToolName));
  const totalTokens =
    nonNegativeNumberOrUndefined(
      readScalar(readField(progress, 'totalTokens')),
    ) ??
    nonNegativeNumberOrUndefined(
      readScalar(readField(fields.usage, 'totalTokens')),
    );
  const toolCallCount =
    nonNegativeNumberOrUndefined(
      readScalar(readField(progress, 'toolCallCount')),
    ) ??
    nonNegativeNumberOrUndefined(
      readScalar(readField(fields.usage, 'toolUses')),
    );
  return {
    actor,
    lastToolName,
    progressSummary,
    startedAtEpochSeconds,
    endedAtEpochSeconds,
    modelId,
    reasoningEffort,
    totalTokens,
    toolCallCount,
  };
}

/**
 * Plan text carried by a plan-approval (`switch_mode`) card — web
 * `resolvePlanExitMarkdown` (`packages/components/.../plan-surface.ts`).
 * Claude puts it in `rawInput.plan` (its `content` can later be replaced by a
 * status message), Kimi in the first `content` text block; Codex carries none
 * here and renders a separate `proposed_plan` item instead.
 */
function planExitMarkdown(raw: any): string | undefined {
  const rawPlan = raw.rawInput?.plan;
  if (typeof rawPlan === 'string' && rawPlan.trim()) return rawPlan.trim();
  const block = (Array.isArray(raw.content) ? raw.content : []).find(
    (block: any) =>
      block?.type === 'content' &&
      block.content?.type === 'text' &&
      typeof block.content.text === 'string' &&
      block.content.text.trim(),
  );
  return block ? String(block.content.text).trim() : undefined;
}
function countDiff(content: unknown) {
  if (!Array.isArray(content)) return undefined;
  let added = 0,
    removed = 0,
    path: string | undefined;
  for (const block of content) {
    if (!block || block.type !== 'diff') continue;
    path ??= typeof block.path === 'string' ? block.path : undefined;
    const before = String(block.oldText ?? '').split('\n');
    const after = String(block.newText ?? '').split('\n');
    const shared = new Set(before);
    for (const line of after) if (!shared.has(line)) added += 1;
    const target = new Set(after);
    for (const line of before) if (!target.has(line)) removed += 1;
  }
  return path === undefined && added === 0 && removed === 0
    ? undefined
    : { path, added, removed };
}

function summarizeItem(
  projection: Projection,
  raw: any,
  entryId: string,
  identity: string,
  parentItemId?: string,
  detailVersion?: string,
) {
  const type = String(raw?.type ?? 'unknown');
  const localId =
    type === 'tool_call' &&
    typeof raw.toolCallId === 'string' &&
    raw.toolCallId.length > 0
      ? raw.toolCallId
      : identity;
  const itemId = parentItemId
    ? JSON.stringify([parentItemId, localId])
    : localId;
  const key = `${entryId}/${itemId}`;

  if (
    [
      'operation_progress',
      'operation_completion',
      'operation_completion_batch',
    ].includes(type)
  ) {
    const operation = operationPresentation(raw);
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(operation)),
      type,
      operation,
    } as ItemSummary;
  }

  if (type === 'system_notice') {
    const name = typeof raw.name === 'string' ? raw.name : '';
    const string = (key: string) =>
      typeof raw.meta?.[key] === 'string'
        ? (raw.meta[key] as string)
        : undefined;
    const meta: SystemNoticeMeta = {
      reason: string('reason'),
      code: string('code'),
      message: string('message'),
    };
    for (const key of ['source', 'sourceSessionId', 'sourceTitle'] as const) {
      const value = string(key);
      if (value !== undefined) meta[key] = value;
    }
    if (raw.meta?.truncated === true) meta.truncated = true;
    if (
      name === 'session_settled' &&
      raw.meta &&
      typeof raw.meta === 'object'
    ) {
      if (Array.isArray(raw.meta.targets)) {
        const targets: SessionSettledTargetMeta[] = [];
        for (const entry of raw.meta.targets) {
          if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
            continue;
          }
          const rawId =
            typeof entry.sessionId === 'string' ? entry.sessionId.trim() : '';
          if (!rawId) continue;
          const target: SessionSettledTargetMeta = { sessionId: rawId };
          if (typeof entry.title === 'string') {
            const trimmedTitle = entry.title.trim();
            if (trimmedTitle) target.title = trimmedTitle;
          }
          if (
            typeof entry.settledAt === 'number' &&
            Number.isFinite(entry.settledAt)
          ) {
            target.settledAt = entry.settledAt;
          }
          if (typeof entry.deferred === 'boolean') {
            target.deferred = entry.deferred;
          }
          targets.push(target);
        }
        if (targets.length > 0) meta.targets = targets;
      }
      const rawSource = raw.meta.sourceSession;
      if (
        rawSource &&
        typeof rawSource === 'object' &&
        !Array.isArray(rawSource)
      ) {
        const sourceId =
          typeof rawSource.sessionId === 'string'
            ? rawSource.sessionId.trim()
            : '';
        if (sourceId) {
          const sourceSession: SessionSettledSourceMeta = {
            sessionId: sourceId,
          };
          if (typeof rawSource.title === 'string') {
            const trimmedTitle = rawSource.title.trim();
            if (trimmedTitle) sourceSession.title = trimmedTitle;
          }
          meta.sourceSession = sourceSession;
        }
      }
      const sourceTurnId = string('sourceTurnId')?.trim();
      if (sourceTurnId) meta.sourceTurnId = sourceTurnId;
    }
    const proposal = proposalOf(name, raw.meta);
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify({ name, meta, proposal })),
      type,
      name,
      meta,
      ...(proposal ? { proposal } : {}),
    };
  }

  if (
    type === 'worktree_script' &&
    (raw.phase === 'setup' || raw.phase === 'cleanup') &&
    ['in_progress', 'completed', 'failed'].includes(raw.status)
  ) {
    const status = (value: unknown) =>
      value === 'in_progress' || value === 'completed' || value === 'failed'
        ? value
        : undefined;
    const steps = (Array.isArray(raw.steps) ? raw.steps : []).flatMap(
      (step: any) => {
        const state = status(step?.status);
        if (typeof step?.command !== 'string' || !state) return [];
        const output = typeof step.output === 'string' ? step.output : '';
        return [
          {
            command: step.command,
            status: state,
            output: output.slice(-WORKTREE_OUTPUT_TAIL),
          },
        ];
      },
    );
    const script = {
      phase: raw.phase,
      status: raw.status,
      steps,
    };
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(script)),
      type,
      ...script,
    } as ItemSummary;
  }

  if (type === 'text') {
    const text = typeof raw.text === 'string' ? raw.text : '';
    const copyText =
      typeof raw.copyText === 'string' && raw.copyText !== text
        ? raw.copyText
        : undefined;
    return {
      itemId,
      rev: bump(projection, key, copyText ? `${text}\0${copyText}` : text),
      type: 'text',
      text,
      ...(copyText ? { copyText } : {}),
      ...(raw.references?.length ? { references: raw.references } : {}),
    } as ItemSummary;
  }

  if (type === 'thought') {
    const text = typeof raw.text === 'string' ? raw.text : '';
    return {
      itemId,
      rev: bump(projection, key, text),
      type: 'thought',
      text,
    };
  }

  if (type === 'proposed_plan') {
    const plan = {
      turnId: typeof raw.turnId === 'string' ? raw.turnId : '',
      markdown: typeof raw.markdown === 'string' ? raw.markdown : '',
      status:
        raw.status === 'delta' || raw.status === 'completed'
          ? raw.status
          : 'cleared',
      isLatest: raw.isLatest === true,
    };
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(plan)),
      type,
      ...plan,
    } as ItemSummary;
  }

  if (type === 'image' || type === 'image_group') {
    const sources = type === 'image' ? [raw] : raw.images;
    const images = (Array.isArray(sources) ? sources : [])
      .filter(
        (image: any) =>
          typeof image?.imageId === 'string' && image.imageId.length > 0,
      )
      .map((raw: any) => ({
        id: String(raw.imageId ?? ''),
        fileName: String(raw.fileName ?? '图片'),
        storageSessionId:
          typeof raw.storageSessionId === 'string'
            ? raw.storageSessionId
            : undefined,
        width:
          typeof raw.width === 'number' && raw.width > 0
            ? raw.width
            : undefined,
        height:
          typeof raw.height === 'number' && raw.height > 0
            ? raw.height
            : undefined,
        ...(normalizeAttachmentEncryption(raw.encryption)
          ? { encryption: normalizeAttachmentEncryption(raw.encryption) }
          : {}),
      }));
    const media = type === 'image' ? { image: images[0] } : { images };
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(media)),
      type,
      ...media,
    } as ItemSummary;
  }
  if (type === 'file') {
    const file = {
      id: String(raw.fileId ?? ''),
      fileName: String(raw.fileName ?? '附件'),
      mimeType:
        typeof raw.mimeType === 'string' && raw.mimeType.length <= 255
          ? raw.mimeType
          : undefined,
      transport: typeof raw.transport === 'string' ? raw.transport : undefined,
      sizeBytes: Number.isSafeInteger(raw.sizeBytes)
        ? raw.sizeBytes
        : undefined,
      storageSessionId:
        typeof raw.storageSessionId === 'string'
          ? raw.storageSessionId
          : undefined,
      ...(normalizeAttachmentEncryption(raw.encryption)
        ? { encryption: normalizeAttachmentEncryption(raw.encryption) }
        : {}),
    };
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(file)),
      type,
      file,
    } as ItemSummary;
  }

  if (type === 'tool_call') {
    const diff = countDiff(raw.content);
    const plan = raw.kind === 'switch_mode' ? planExitMarkdown(raw) : undefined;
    const activityKind =
      raw.activityKind === 'context_compaction' ||
      raw.activityKind === 'codex_retry'
        ? (raw.activityKind as 'context_compaction' | 'codex_retry')
        : undefined;
    const questionMeta = parseQuestionMeta(raw.permissionRequest?._meta);
    const isQuestion =
      !!questionMeta ||
      raw.permissionRequest?.kind === 'ask_user_question' ||
      raw.kind === 'ask_user_question';
    // Only the decision itself: question answers (possibly secret) stay in `itemDetail`.
    const outcome = raw.permissionRequest?.outcome;
    const permission =
      !parentItemId && raw.permissionRequest
        ? {
            requestId: String(raw.permissionRequest.requestId ?? ''),
            pending: outcome == null,
            options: Array.isArray(raw.permissionRequest.options)
              ? raw.permissionRequest.options.filter(
                  (option: unknown) =>
                    Boolean(option) &&
                    typeof option === 'object' &&
                    !Array.isArray(option),
                )
              : undefined,
            kind: isQuestion
              ? ('ask_user_question' as const)
              : ('permission' as const),
            questionMeta,
            ...(outcome?.outcome === 'selected' &&
            typeof outcome.optionId === 'string'
              ? { chosenOptionId: outcome.optionId }
              : {}),
            ...(outcome?.outcome === 'cancelled' ? { withdrawn: true } : {}),
          }
        : undefined;
    const summary = {
      itemId,
      rev: 0,
      type,
      kind: String(raw.kind ?? 'other'),
      title: String(raw.title ?? raw.toolName ?? ''),
      status: String(raw.status ?? 'pending'),
      path: diff?.path,
      added: diff?.added,
      removed: diff?.removed,
      hasDetail:
        detailVersion !== undefined
          ? raw.hasDetail
          : (Array.isArray(raw.content) && raw.content.length > 0) ||
            raw.rawInput != null ||
            raw.rawOutput != null,
      ...(plan ? { plan } : {}),
      ...(activityKind ? { activityKind } : {}),
      permission,
    };
    summary.rev = bump(
      projection,
      key,
      detailVersion === undefined
        ? JSON.stringify({
            ...summary,
            content: raw.content,
            rawInput: raw.rawInput,
            rawOutput: raw.rawOutput,
          })
        : JSON.stringify([detailVersion, summary]),
    );
    return summary as ItemSummary;
  }

  if (type === 'plan') {
    const entries = (Array.isArray(raw.entries) ? raw.entries : []).map(
      (e: any) => ({
        content: String(e?.content ?? ''),
        status: String(e?.status ?? 'pending'),
        priority: e?.priority == null ? undefined : String(e.priority),
      }),
    );
    return {
      itemId,
      rev: bump(projection, key, JSON.stringify(entries)),
      type,
      entries,
    } as ItemSummary;
  }

  if (type === 'subagent_task') {
    const meta = subagentTaskMetadata({
      actor: raw.actor,
      subagentType: raw.subagentType,
      workflowName: raw.workflowName,
      taskType: raw.taskType,
      modelId: raw.modelId,
      startedAtEpochSeconds: raw.startedAtEpochSeconds,
      endedAtEpochSeconds: raw.endedAtEpochSeconds,
      lastToolName: raw.lastToolName,
      usage: raw.usage,
      run: raw.run,
    });
    const summary = {
      itemId,
      rev: 0,
      type,
      taskId: String(raw.taskId ?? itemId),
      status: String(raw.status ?? 'pending'),
      actor: meta.actor,
      description:
        raw.description == null ? undefined : String(raw.description),
      lastToolName: meta.lastToolName,
      summary: raw.summary == null ? undefined : String(raw.summary),
      progressSummary: meta.progressSummary,
      error: raw.error == null ? undefined : String(raw.error),
      isBackgrounded:
        raw.isBackgrounded == null ? undefined : Boolean(raw.isBackgrounded),
      skipTranscript:
        raw.skipTranscript == null ? undefined : Boolean(raw.skipTranscript),
      startedAtEpochSeconds: meta.startedAtEpochSeconds,
      endedAtEpochSeconds: meta.endedAtEpochSeconds,
      modelId: meta.modelId,
      reasoningEffort: meta.reasoningEffort,
      totalTokens: meta.totalTokens,
      toolCallCount: meta.toolCallCount,
      group: taskGroup(raw),
      run: Array.isArray(raw.run?.items)
        ? (() => {
            const runIdentities: string[] = [];
            const runItems: ItemSummary[] = [];
            for (let index = 0; index < raw.run.items.length; index += 1) {
              const item = raw.run.items[index];
              if (
                !['text', 'thought', 'tool_call', 'plan'].includes(item?.type)
              )
                continue;
              const childIdentity = `run:${index}`;
              runIdentities.push(childIdentity);
              runItems.push(
                summarizeItem(projection, item, entryId, childIdentity, itemId),
              );
            }
            return {
              sessionId: String(raw.run.sessionId ?? raw.taskId ?? itemId),
              state: String(raw.run.snapshot?.state ?? raw.status ?? 'pending'),
              items: deduplicateItemIds(runItems, runIdentities),
            };
          })()
        : undefined,
    };
    summary.rev = bump(projection, key, JSON.stringify(summary));
    return summary as ItemSummary;
  }

  return { itemId, rev: bump(projection, key, type), type } as ItemSummary;
}

function presentUserTextItem(item: any) {
  if (item?.type !== 'text') return item;
  const { copyText: _ignored, ...rest } = item;
  return { ...rest, ...presentMessageText(item.text ?? '', item.spans) };
}

// Keep the question, answer boundaries and controls. The authoritative history,
// user input and queue must never be replaced by a display preview.
function assistantPreview(type: unknown, text: unknown) {
  if (type !== 'text' && type !== 'thought') return;
  if (typeof text !== 'string' && !isLoroText(text)) return;
  // JSON escapes a UTF-16 unit to at most six bytes. For long streaming text
  // check the WASM byte length before asking it to materialize a JS string.
  const length = text.length;
  if (length * 6 + 2 <= SESSION_WINDOW_BYTES) return;
  const minBytes =
    typeof text === 'string'
      ? length
      : text.convertPos(length, 'utf16', 'utf8');
  if (
    minBytes <= SESSION_WINDOW_BYTES &&
    jsonBytes(text.toString(), SESSION_WINDOW_BYTES) <= SESSION_WINDOW_BYTES
  )
    return;
  return { type, text: textPreview(text) };
}

function summarizeEntry(
  projection: Projection,
  history: LoroList | undefined,
  entry: any,
  index: number,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
) {
  const id = String(
    entry?.id ?? (history ? identityAt(history, index) : `idx:${index}`),
  );
  const fallbackItemId = (itemIndex: number) => {
    if (history) return `idx:${index}:${itemIndex}`;
    return `idx:${id}:${itemIndex}`;
  };
  if (pendingOutcomes?.size && Array.isArray(entry?.items)) {
    const container = history?.get(index) as LoroMap | undefined;
    const items =
      container && typeof container.get === 'function'
        ? (container.get('items') as LoroList)
        : undefined;
    entry = {
      ...entry,
      items: entry.items.map((item: any, i: number) => {
        const request = item?.permissionRequest;
        let itemId = fallbackItemId(i);
        if (items && typeof items.getIdAt === 'function')
          itemId = identityAt(items, i);
        if (item?.type === 'tool_call' && typeof item.toolCallId === 'string')
          itemId = item.toolCallId;
        // A proposal decision whose upload is unconfirmed stays undecided, so it can be retried.
        if (
          item?.type === 'system_notice' &&
          pendingOutcomes.has(`${id}/${itemId}/notice`)
        ) {
          const { outcome: _outcome, ...meta } = item.meta ?? {};
          return { ...item, meta };
        }
        const key = `${id}/${itemId}/${request?.requestId}`;
        if (
          !pendingOutcomes.has(key) ||
          !samePermissionOutcome(request?.outcome, pendingOutcomes.get(key))
        )
          return item;
        return { ...item, permissionRequest: { ...request, outcome: null } };
      }),
    };
  }
  // A raw Roost turn can carry large outputs absent from its UI summary.
  // Avoid retaining another copy just to compare it on the next projection.
  const fingerprint =
    jsonBytes(entry, 64 * 1024) <= 64 * 1024
      ? JSON.stringify(entry)
      : undefined;
  const cached = projection.entries.get(id);
  if (cached && cached.fingerprint === fingerprint) return cached.value;
  const container = history?.get(index) as LoroMap | undefined;
  const items =
    container && typeof (container as any).get === 'function'
      ? ((container as any).get('items') as LoroList | undefined)
      : undefined;
  const list = Array.isArray(entry?.items) ? entry.items : [];
  const itemIdentities: string[] = [];
  const summarizedItems: ItemSummary[] = deduplicateItemIds(
    list.map((item: any, i: number) => {
      const identity =
        items && typeof items.getIdAt === 'function'
          ? identityAt(items, i)
          : fallbackItemId(i);
      itemIdentities.push(identity);
      if (entry.role === 'assistant')
        item = assistantPreview(item?.type, item?.text) ?? item;
      return summarizeItem(
        projection,
        entry.role === 'user' ? presentUserTextItem(item) : item,
        id,
        identity,
      );
    }),
    itemIdentities,
  );
  const fileDiffs = (Array.isArray(entry?.fileDiff) ? entry.fileDiff : [])
    .filter((diff: any) => diff && typeof diff.filePath === 'string')
    .map((diff: any) => ({
      path: String(diff.filePath),
      add: Number(diff.add) || 0,
      del: Number(diff.del) || 0,
    }));
  const model = entry?.modelInfo;
  const modelInfo = {
    modelId:
      typeof model?.modelId === 'string' ? model.modelId.trim() : undefined,
    name: typeof model?.name === 'string' ? model.name.trim() : undefined,
    thoughtLevel:
      typeof model?._meta?.lodyThoughtLevel === 'string'
        ? model._meta.lodyThoughtLevel.trim()
        : undefined,
  };
  const metadata = readTurnMetadata(entry);
  const author = readAgentMessageAuthor(entry?.author);
  const value = {
    ...metadata,
    id,
    rev: bump(
      projection,
      `entry/${id}`,
      summarizedItems.map((i) => `${i.itemId}:${i.rev}`).join(',') +
        `|${entry?.queueRevisionId}|${entry?.status}|${entry?.finished}|${JSON.stringify(fileDiffs)}|${JSON.stringify(modelInfo)}|${JSON.stringify(metadata)}|${JSON.stringify(author)}`,
    ),
    role: String(entry?.role ?? 'assistant'),
    status: String(entry?.status ?? (entry?.read ? 'seen' : 'pending')),
    finished: entry?.finished === true,
    timestamp:
      typeof entry?.timestamp === 'string' ? entry.timestamp : undefined,
    startedAt: finiteNumberOrUndefined(entry?.startedAt),
    endedAt: finiteNumberOrUndefined(entry?.endedAt),
    permissionWaitMs: finiteNumberOrUndefined(entry?.permissionWaitMs),
    modelInfo: modelInfo.name || modelInfo.modelId ? modelInfo : undefined,
    userTurnId:
      typeof entry?.userTurnId === 'string' && entry.userTurnId.length > 0
        ? entry.userTurnId
        : undefined,
    ...(entry?.role === 'user' && hostRevision(entry.queueRevisionId)
      ? { inputRevision: entry.queueRevisionId }
      : {}),
    // Who sent a user turn, for its avatar and name.
    userId: typeof entry?.userId === 'string' ? entry.userId : undefined,
    ...(author ? { author } : {}),
    items: summarizedItems,
    ...(fileDiffs.length ? { fileDiffs } : {}),
  };
  if (fingerprint !== undefined)
    projection.entries.set(id, { fingerprint, value });
  else projection.entries.delete(id);
  return value;
}

function entryPendingKey(
  entryId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): string {
  if (!pendingOutcomes?.size) return '';
  const prefix = `${entryId}/`;
  const parts: string[] = [];
  for (const [key, value] of pendingOutcomes) {
    if (!key.startsWith(prefix)) continue;
    parts.push(`${key}=${JSON.stringify(value)}`);
  }
  return parts.join('\u0000');
}

function applyPendingOverrideToItem(
  raw: any,
  entryId: string,
  effectiveItemId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): { value: any; overridden: boolean } {
  if (!pendingOutcomes?.size) return { value: raw, overridden: false };
  if (
    raw?.type === 'system_notice' &&
    pendingOutcomes.has(`${entryId}/${effectiveItemId}/notice`)
  ) {
    const { outcome: _outcome, ...meta } = raw.meta ?? {};
    return { value: { ...raw, meta }, overridden: true };
  }
  const request = raw?.permissionRequest;
  const key = `${entryId}/${effectiveItemId}/${request?.requestId}`;
  if (
    !pendingOutcomes.has(key) ||
    !samePermissionOutcome(request?.outcome, pendingOutcomes.get(key))
  ) {
    return { value: raw, overridden: false };
  }
  return {
    value: { ...raw, permissionRequest: { ...request, outcome: null } },
    overridden: true,
  };
}

function itemHasPendingOverride(
  item: LoroMap,
  type: string,
  entryId: string,
  effectiveItemId: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): boolean {
  if (!pendingOutcomes?.size) return false;
  if (type === 'system_notice') {
    return pendingOutcomes.has(`${entryId}/${effectiveItemId}/notice`);
  }
  const request = item.get('permissionRequest');
  if (request == null) return false;
  const requestId = readString(readField(request, 'requestId'));
  const key = `${entryId}/${effectiveItemId}/${requestId}`;
  return pendingOutcomes.has(key);
}

function summarizeLoroSubagentTask(
  projection: Projection,
  index: LoroHistoryIndex,
  item: LoroMap,
  entryId: string,
  role: string,
  identity: string,
  parentItemId?: string,
): ItemSummary {
  const itemId = parentItemId
    ? JSON.stringify([parentItemId, identity])
    : identity;
  const key = `${entryId}/${itemId}`;
  const rawTaskId = readScalar(item.get('taskId'));
  const rawStatus = readScalar(item.get('status'));
  const rawActor = readScalar(item.get('actor'));
  const rawDescription = readScalar(item.get('description'));
  const rawLastToolName = readScalar(item.get('lastToolName'));
  const rawSummary = readScalar(item.get('summary'));
  const rawError = readScalar(item.get('error'));
  const rawIsBackgrounded = item.get('isBackgrounded');
  const rawSkipTranscript = item.get('skipTranscript');
  const rawTaskKind = readScalar(item.get('taskKind'));
  const rawSubagentType = readScalar(item.get('subagentType'));
  const rawWorkflowName = readScalar(item.get('workflowName'));
  const rawTaskType = readScalar(item.get('taskType'));
  const rawModelId = readScalar(item.get('modelId'));
  const rawStartedAtEpochSeconds = readScalar(
    item.get('startedAtEpochSeconds'),
  );
  const rawEndedAtEpochSeconds = readScalar(item.get('endedAtEpochSeconds'));
  const rawUsage = item.get('usage');
  const run = item.get('run');
  const runItems = readField(run, 'items');
  const meta = subagentTaskMetadata({
    actor: rawActor,
    subagentType: rawSubagentType,
    workflowName: rawWorkflowName,
    taskType: rawTaskType,
    modelId: rawModelId,
    startedAtEpochSeconds: rawStartedAtEpochSeconds,
    endedAtEpochSeconds: rawEndedAtEpochSeconds,
    lastToolName: rawLastToolName,
    usage: rawUsage,
    run,
  });

  let projectedRun:
    { sessionId: string; state: string; items: ItemSummary[] } | undefined;
  if (isLoroList(runItems)) {
    const childSummaries: ItemSummary[] = [];
    const childIdentities: string[] = [];
    for (let childIndex = 0; childIndex < runItems.length; childIndex += 1) {
      const child = runItems.get(childIndex);
      const childType = readString(readField(child, 'type'));
      if (
        !childType ||
        !['text', 'thought', 'tool_call', 'plan'].includes(childType)
      ) {
        continue;
      }
      const childIdentity = `run:${childIndex}`;
      childIdentities.push(childIdentity);
      childSummaries.push(
        summarizeLoroItem(
          projection,
          index,
          child,
          entryId,
          role,
          childIdentity,
          undefined,
          itemId,
        ),
      );
    }
    const runSessionId = readScalar(readField(run, 'sessionId'));
    const runSnapshotState = readScalar(
      readField(readField(run, 'snapshot'), 'state'),
    );
    projectedRun = {
      sessionId: String(runSessionId ?? rawTaskId ?? itemId),
      state: String(runSnapshotState ?? rawStatus ?? 'pending'),
      items: deduplicateItemIds(childSummaries, childIdentities),
    };
  } else if (Array.isArray(runItems)) {
    const childSummaries: ItemSummary[] = [];
    const childIdentities: string[] = [];
    for (let childIndex = 0; childIndex < runItems.length; childIndex += 1) {
      const child = runItems[childIndex];
      if (!['text', 'thought', 'tool_call', 'plan'].includes(child?.type)) {
        continue;
      }
      const childIdentity = `run:${childIndex}`;
      childIdentities.push(childIdentity);
      childSummaries.push(
        summarizeItem(projection, child, entryId, childIdentity, itemId),
      );
    }
    const runSessionId = readScalar(readField(run, 'sessionId'));
    const runSnapshotState = readScalar(
      readField(readField(run, 'snapshot'), 'state'),
    );
    projectedRun = {
      sessionId: String(runSessionId ?? rawTaskId ?? itemId),
      state: String(runSnapshotState ?? rawStatus ?? 'pending'),
      items: deduplicateItemIds(childSummaries, childIdentities),
    };
  }

  const summary = {
    itemId,
    rev: 0,
    type: 'subagent_task' as const,
    taskId: String(rawTaskId ?? itemId),
    status: String(rawStatus ?? 'pending'),
    actor: meta.actor,
    description: rawDescription == null ? undefined : String(rawDescription),
    lastToolName: meta.lastToolName,
    summary: rawSummary == null ? undefined : String(rawSummary),
    progressSummary: meta.progressSummary,
    error: rawError == null ? undefined : String(rawError),
    isBackgrounded:
      rawIsBackgrounded == null ? undefined : Boolean(rawIsBackgrounded),
    skipTranscript:
      rawSkipTranscript == null ? undefined : Boolean(rawSkipTranscript),
    startedAtEpochSeconds: meta.startedAtEpochSeconds,
    endedAtEpochSeconds: meta.endedAtEpochSeconds,
    modelId: meta.modelId,
    reasoningEffort: meta.reasoningEffort,
    totalTokens: meta.totalTokens,
    toolCallCount: meta.toolCallCount,
    group: taskGroup({
      taskKind: rawTaskKind,
      subagentType: rawSubagentType,
      run,
      taskType: rawTaskType,
      actor: rawActor,
    }),
    run: projectedRun,
  };
  summary.rev = bump(projection, key, JSON.stringify(summary));
  return summary as ItemSummary;
}

// A tool card needs diff statistics, plan text and permission state. The
// original output stays in Loro for itemDetail. The index invalidates the
// owning item even when only a nested output changes.
function readToolCard(item: LoroMap) {
  const kind = readString(item.get('kind'));
  const blocks = item.get('content');
  const content: unknown[] = Array.isArray(blocks) ? blocks : [];
  if (isLoroList(blocks)) {
    for (let i = 0; i < blocks.length; i++) {
      const block = blocks.get(i);
      const type = readString(readField(block, 'type'));
      if (type === 'diff' || (kind === 'switch_mode' && type === 'content')) {
        content.push(readContainerValue(block));
      }
    }
  }
  const plan =
    kind === 'switch_mode'
      ? readString(readField(item.get('rawInput'), 'plan'))
      : undefined;
  return {
    type: 'tool_call',
    kind,
    toolCallId: readString(item.get('toolCallId')),
    title: readScalar(item.get('title')),
    toolName: readScalar(item.get('toolName')),
    status: readScalar(item.get('status')),
    activityKind: readScalar(item.get('activityKind')),
    permissionRequest: readContainerValue(item.get('permissionRequest')),
    content,
    rawInput: plan !== undefined ? { plan } : undefined,
    // get('rawOutput') can copy a large scalar out of WASM too.
    hasDetail:
      ((isLoroList(blocks) || Array.isArray(blocks)) && blocks.length > 0) ||
      item.keys().some((key) => key === 'rawInput' || key === 'rawOutput'),
  };
}

function summarizeLoroItem(
  projection: Projection,
  index: LoroHistoryIndex,
  rawItem: unknown,
  entryId: string,
  role: string,
  identity: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  parentItemId?: string,
): ItemSummary {
  if (isLoroMap(rawItem)) {
    const type = readString(rawItem.get('type')) ?? 'unknown';
    const rawToolCallId =
      type === 'tool_call' ? readString(rawItem.get('toolCallId')) : undefined;
    const toolCallId =
      rawToolCallId && rawToolCallId.length > 0 ? rawToolCallId : undefined;
    const effectiveItemId = toolCallId ?? identity;
    const mayHavePending =
      !parentItemId &&
      itemHasPendingOverride(
        rawItem,
        type,
        entryId,
        effectiveItemId,
        pendingOutcomes,
      );
    const generation = index.generation;
    const version = index.containerVersionOf(rawItem.id);
    if (!mayHavePending) {
      const cached = projection.loroItems.get(rawItem.id);
      if (
        cached &&
        cached.generation === generation &&
        cached.version === version &&
        cached.entryId === entryId &&
        cached.role === role &&
        cached.identity === identity &&
        cached.parentItemId === parentItemId
      ) {
        return cached.value;
      }
    }

    let value: ItemSummary;
    if (type === 'subagent_task' && !mayHavePending) {
      value = summarizeLoroSubagentTask(
        projection,
        index,
        rawItem,
        entryId,
        role,
        identity,
        parentItemId,
      );
    } else {
      // Slice long LoroText in WASM before materializing the item.
      const preview =
        role === 'assistant' && (type === 'text' || type === 'thought')
          ? assistantPreview(type, rawItem.get('text'))
          : undefined;
      const materialized =
        type === 'tool_call'
          ? readToolCard(rawItem)
          : (preview ?? rawItem.toJSON());
      const adjusted = parentItemId
        ? { value: materialized, overridden: false }
        : applyPendingOverrideToItem(
            materialized,
            entryId,
            effectiveItemId,
            pendingOutcomes,
          );
      const input =
        role === 'user' ? presentUserTextItem(adjusted.value) : adjusted.value;
      value = summarizeItem(
        projection,
        input,
        entryId,
        identity,
        parentItemId,
        type === 'tool_call'
          ? [rawItem.id, generation, version].join('/')
          : undefined,
      );
      if (adjusted.overridden) return value;
    }

    if (!mayHavePending) {
      projection.loroItems.set(rawItem.id, {
        generation,
        version,
        entryId,
        role,
        identity,
        parentItemId,
        value,
      });
    }
    return value;
  }

  let effectiveItemId = identity;
  let plain = rawItem as any;
  if (role === 'assistant')
    plain = assistantPreview(plain?.type, plain?.text) ?? plain;
  if (
    plain?.type === 'tool_call' &&
    typeof plain.toolCallId === 'string' &&
    plain.toolCallId.length > 0
  ) {
    effectiveItemId = plain.toolCallId;
  }
  const adjusted = parentItemId
    ? { value: plain, overridden: false }
    : applyPendingOverrideToItem(
        plain,
        entryId,
        effectiveItemId,
        pendingOutcomes,
      );
  const input =
    role === 'user' && adjusted.value?.type === 'text'
      ? {
          ...adjusted.value,
          ...presentMessageText(
            adjusted.value.text ?? '',
            adjusted.value.spans,
          ),
        }
      : adjusted.value;
  return summarizeItem(projection, input, entryId, identity, parentItemId);
}

function summarizeLoroEntry(
  projection: Projection,
  index: LoroHistoryIndex,
  history: LoroList,
  entryIndex: number,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
): EntrySummary & { userTurnId?: string } {
  const container = history.get(entryIndex);
  if (!isLoroMap(container)) {
    return summarizeEntry(
      projection,
      history,
      container,
      entryIndex,
      pendingOutcomes,
    );
  }

  const rawId = readScalar(container.get('id'));
  const id = String(rawId ?? identityAt(history, entryIndex));
  const generation = index.generation;
  const version = index.containerVersionOf(container.id);
  const pendingKey = entryPendingKey(id, pendingOutcomes);
  const cached = projection.loroEntries.get(container.id);
  if (
    cached &&
    cached.generation === generation &&
    cached.version === version &&
    cached.pendingKey === pendingKey &&
    cached.value.id === id
  ) {
    return cached.value;
  }

  const rawRole = readScalar(container.get('role'));
  const role = String(rawRole ?? 'assistant');
  const rawStatus = readScalar(container.get('status'));
  const readFlag = container.get('read');
  let status: string;
  if (rawStatus !== undefined && rawStatus !== null) {
    status = String(rawStatus);
  } else if (readFlag) {
    status = 'seen';
  } else {
    status = 'pending';
  }
  const finished = container.get('finished') === true;
  const rawTimestamp = readScalar(container.get('timestamp'));
  const timestamp = typeof rawTimestamp === 'string' ? rawTimestamp : undefined;
  const startedAt = finiteNumberOrUndefined(
    readScalar(container.get('startedAt')),
  );
  const endedAt = finiteNumberOrUndefined(readScalar(container.get('endedAt')));
  const permissionWaitMs = finiteNumberOrUndefined(
    readScalar(container.get('permissionWaitMs')),
  );
  const rawUserTurnId = readString(container.get('userTurnId'));
  const userTurnId =
    rawUserTurnId && rawUserTurnId.length > 0 ? rawUserTurnId : undefined;
  const userId = readString(container.get('userId'));

  const itemsContainer = container.get('items');
  const rawSummarizedItems: ItemSummary[] = [];
  const itemIdentities: string[] = [];
  if (isLoroList(itemsContainer)) {
    for (let i = 0; i < itemsContainer.length; i += 1) {
      const identity = identityAt(itemsContainer, i);
      itemIdentities.push(identity);
      rawSummarizedItems.push(
        summarizeLoroItem(
          projection,
          index,
          itemsContainer.get(i),
          id,
          role,
          identity,
          pendingOutcomes,
        ),
      );
    }
  } else if (Array.isArray(itemsContainer)) {
    for (let i = 0; i < itemsContainer.length; i += 1) {
      const identity = `idx:${entryIndex}:${i}`;
      itemIdentities.push(identity);
      rawSummarizedItems.push(
        summarizeLoroItem(
          projection,
          index,
          itemsContainer[i],
          id,
          role,
          identity,
          pendingOutcomes,
        ),
      );
    }
  }
  const summarizedItems = deduplicateItemIds(
    rawSummarizedItems,
    itemIdentities,
  );

  const rawFileDiff = container.get('fileDiff');
  let rawFileDiffArray: any[] = [];
  if (isLoroList(rawFileDiff)) {
    if (rawFileDiff.length > 0) {
      rawFileDiffArray = rawFileDiff.toJSON() as any[];
    }
  } else if (Array.isArray(rawFileDiff)) {
    rawFileDiffArray = rawFileDiff;
  }
  const fileDiffs = rawFileDiffArray
    .filter((diff: any) => diff && typeof diff.filePath === 'string')
    .map((diff: any) => ({
      path: String(diff.filePath),
      add: Number(diff.add) || 0,
      del: Number(diff.del) || 0,
    }));

  const rawModel = readContainerValue(container.get('modelInfo')) as
    Record<string, any> | undefined;
  const modelInfo = {
    modelId:
      typeof rawModel?.modelId === 'string'
        ? rawModel.modelId.trim()
        : undefined,
    name: typeof rawModel?.name === 'string' ? rawModel.name.trim() : undefined,
    thoughtLevel:
      typeof rawModel?._meta?.lodyThoughtLevel === 'string'
        ? rawModel._meta.lodyThoughtLevel.trim()
        : undefined,
  };

  const tokenUsage = readContainerValue(container.get('tokenUsage'));
  const shallowInput = readShallowInputConfig(container);
  const metadata = readTurnMetadata({
    tokenUsage,
    inputConfig: shallowInput,
  });
  const rawAuthor = container.get('author');
  const author =
    rawAuthor === undefined
      ? undefined
      : readAgentMessageAuthor(readContainerValue(rawAuthor));

  const inputRevision =
    role === 'user' ? container.get('queueRevisionId') : undefined;
  const value: EntrySummary & { userTurnId?: string } = {
    ...metadata,
    ...(hostRevision(inputRevision) ? { inputRevision } : {}),
    id,
    rev: bump(
      projection,
      `entry/${id}`,
      summarizedItems.map((i) => `${i.itemId}:${i.rev}`).join(',') +
        `|${inputRevision}|${rawStatus}|${finished}|${JSON.stringify(fileDiffs)}|${JSON.stringify(modelInfo)}|${JSON.stringify(metadata)}|${JSON.stringify(author)}`,
    ),
    role,
    status,
    finished,
    timestamp,
    startedAt,
    endedAt,
    permissionWaitMs,
    modelInfo: modelInfo.name || modelInfo.modelId ? modelInfo : undefined,
    userTurnId,
    userId,
    ...(author ? { author } : {}),
    items: summarizedItems,
    ...(fileDiffs.length ? { fileDiffs } : {}),
  };
  projection.loroEntries.set(container.id, {
    generation,
    version,
    pendingKey,
    value,
  });
  return value;
}

export function projectSession(
  doc: LoroDoc,
  status: string,
  reason?: string,
  pendingOutcomes?: ReadonlyMap<string, unknown>,
  steerReceipts?: ReadonlyMap<string, SteerReceipt>,
  historyOverride?: readonly unknown[],
  historyMetadata?: readonly Record<string, unknown>[],
  /**
   * First history index sent to the host. Earlier entries still feed usage,
   * billing, execution and the composer; only the transcript is windowed.
   */
  historyStart = 0,
  /**
   * Transient client-side RPC fast-path / steer delivery overlay (web
   * `rpcDeliveredTurnsAtom`). Never mutates durable CRDT `status`.
   */
  rpcDeliveredTurns?: ReadonlySet<string>,
  /**
   * Transient queued message IDs currently waiting for an interrupt-and-send
   * cancellation to drain `mq`. Kept in `queuedMessages` (`steering: true`)
   * without projecting a duplicate transcript bubble.
   */
  interruptingQueueIds?: ReadonlySet<string>,
): Envelope {
  const history = historyOverride
    ? undefined
    : (doc.getList('history') as LoroList);
  const links = doc.getMap('lodySteerLinks').toJSON() as Record<string, any>;
  const configFor = (id: string | undefined, input: any) => {
    const link = typeof id === 'string' ? links[id] : undefined;
    if (!link || typeof link.targetId !== 'string' || link.mode !== 'native')
      return input;
    return {
      ...input,
      _lodyDeliveryKind: 'steer',
      _lodySteerTarget: link.targetId,
      _lodySteerMode: link.mode,
    };
  };

  const projection = projectionFor(doc);
  let rawForMetadata: any[];
  let summarized: (EntrySummary & { userTurnId?: string })[];
  let landedUserIds: Set<string>;
  let usage: SessionUsage;
  let billableHistoryCount: number | undefined;
  let hasSegmentBlocker: ((entry: any) => boolean) | undefined;

  if (historyOverride) {
    rawForMetadata = (historyOverride as any[]).map((entry) => ({
      ...entry,
      inputConfig: configFor(entry?.id, entry?.inputConfig),
    }));
    const start = Math.min(Math.max(0, historyStart), rawForMetadata.length);
    summarized = rawForMetadata
      .slice(start)
      .map((entry, offset) =>
        summarizeEntry(
          projection,
          undefined,
          entry,
          start + offset,
          pendingOutcomes,
        ),
      );
    landedUserIds = new Set(
      summarized.filter((e) => e.role === 'user').map((e) => e.id),
    );
    for (const entry of rawForMetadata.slice(0, start)) {
      if (entry?.role === 'user' && typeof entry.id === 'string') {
        landedUserIds.add(entry.id);
      }
    }
    usage = projectSessionUsage(rawForMetadata);
  } else {
    const index = getHistoryIndex(doc);
    const metaRows = index.getRows();
    rawForMetadata = metaRows.map((row) => {
      const linked = configFor(row.id, row.inputConfig);
      if (linked === row.inputConfig) return row;
      return { ...row, inputConfig: linked };
    });
    const start = Math.min(Math.max(0, historyStart), metaRows.length);
    summarized = [];
    for (let position = start; position < history!.length; position += 1) {
      summarized.push(
        summarizeLoroEntry(
          projection,
          index,
          history!,
          position,
          pendingOutcomes,
        ),
      );
    }
    landedUserIds = new Set(index.landedUserIds);
    for (const entry of summarized) {
      if (entry.role === 'user') landedUserIds.add(entry.id);
    }
    usage = index.readSessionUsage();
    billableHistoryCount = index.userTurnCount;
    hasSegmentBlocker = (entry: any) =>
      typeof entry?.index === 'number' &&
      hasEntryExecutionBlocker(history!, entry.index);
  }

  // Guarantee unique entry IDs so peer/legacy duplicates never duplicate
  // causally attached replies or trip strict native transcript decoders.
  const seenEntryIds = new Set<string>();
  summarized = summarized.map((entry, index) => {
    const baseId = entry.id.length > 0 ? entry.id : `idx:${index}`;
    if (!seenEntryIds.has(baseId)) {
      seenEntryIds.add(baseId);
      return baseId === entry.id ? entry : { ...entry, id: baseId };
    }
    let seq = index;
    let nextId = `${baseId}#${seq}`;
    while (seenEntryIds.has(nextId)) {
      seq += 1;
      nextId = `${baseId}#${seq}`;
    }
    seenEntryIds.add(nextId);
    return { ...entry, id: nextId };
  });

  // A daemon history-sync timeout can place a concurrent reply before its input.
  // Use its explicit causal link; never sort streamed turns by arrival time.
  const userIds = new Set(
    summarized.filter((e) => e.role === 'user').map((e) => e.id),
  );
  const replies = new Map<string, typeof summarized>();
  for (const entry of summarized)
    if (entry.role === 'assistant' && userIds.has(entry.userTurnId!)) {
      const group = replies.get(entry.userTurnId!) ?? [];
      group.push(entry);
      replies.set(entry.userTurnId!, group);
    }
  const ordered = summarized.flatMap((entry) =>
    entry.role === 'assistant' && userIds.has(entry.userTurnId!)
      ? []
      : [
          entry,
          ...(entry.role === 'user' ? (replies.get(entry.id) ?? []) : []),
        ],
  );
  const explicitRepliedUserIds = new Set<string>(replies.keys());
  for (const entry of rawForMetadata) {
    if (
      entry?.role === 'assistant' &&
      typeof entry.userTurnId === 'string' &&
      entry.userTurnId
    ) {
      explicitRepliedUserIds.add(entry.userTurnId);
    }
  }
  const repliedUserIds = new Set<string>(explicitRepliedUserIds);
  let precedingUserId: string | undefined;
  for (const entry of ordered) {
    if (entry.role === 'user') {
      precedingUserId = entry.id;
    } else if (entry.role === 'assistant') {
      const target = entry.userTurnId || precedingUserId;
      if (target) repliedUserIds.add(target);
    }
  }

  const mqList = doc.getMovableList('mq');
  const rawMq = mqList.toJSON() as any[];
  const queued = rawMq.map((item, index) => {
    const container = mqList.get(index) as { id?: unknown } | undefined;
    let cid = `idx:${index}`;
    if (
      container &&
      typeof container === 'object' &&
      typeof container.id === 'string' &&
      container.id
    ) {
      cid = container.id;
    } else if (typeof item?.userTurnId === 'string' && item.userTurnId) {
      cid = item.userTurnId;
    }
    return {
      ...item,
      $cid: cid,
      $queueRevision: item ? queueRevision(item) : undefined,
      acpSessionConfig: configFor(item?.userTurnId, item?.acpSessionConfig),
    };
  });
  queued.push(...hostQueue(doc));
  const composerState = resolveSessionComposerState({
    history: rawForMetadata,
    historyMetadata,
    messageQueue: queued,
    acpRuntimeConfig: doc.getMap('acpRuntimeConfig').toJSON(),
  });
  // Native merges complete copies using the visible page and the local
  // revision. Keep every queue body, even if an older page mentions its ID.
  // Only the synthetic timeline placeholder yields to a real history entry.
  const activeQueued = queued.filter(
    (item) => !landedUserIds.has(item.userTurnId?.trim?.()),
  );
  const queuedMessages: QueuedMessageSummary[] = queued.map((item) =>
    summarizeQueuedItem(item, interruptingQueueIds),
  );
  const execution = executionProjection(
    [
      ...rawForMetadata,
      ...activeQueued
        .filter((item) => typeof item.userTurnId === 'string')
        .map((item) => ({
          id: item.userTurnId,
          role: 'user',
          status: 'queued',
          inputConfig: item.acpSessionConfig,
        })),
    ],
    status === 'live',
    steerReceipts,
    hasSegmentBlocker,
  );
  const emittedEntryIds = new Set(ordered.map((entry) => entry.id));
  const queuedEntries = activeQueued.flatMap((item) => {
    const queuedId =
      typeof item.userTurnId === 'string' ? item.userTurnId.trim() : '';
    if (!queuedId || emittedEntryIds.has(queuedId)) return [];
    emittedEntryIds.add(queuedId);
    const blocks = item.acpSessionConfig?.inputBlocks ?? [
      { type: 'text', text: item.task },
    ];
    const blockIdentities: string[] = [];
    const queuedItems = deduplicateItemIds(
      blocks.map((block: any, index: number) => {
        const identity = `queue:${index}`;
        blockIdentities.push(identity);
        return summarizeItem(
          projectionFor(doc),
          presentUserTextItem(block),
          queuedId,
          identity,
        );
      }),
      blockIdentities,
    );
    return [
      {
        id: queuedId,
        role: 'user',
        status: 'queued',
        ...execution.get(queuedId),
        ...(typeof item.userId === 'string' && item.userId
          ? { userId: item.userId }
          : {}),
        finished: false,
        rev: 0,
        timestamp:
          typeof item.timestamp === 'string' ? item.timestamp : undefined,
        items: queuedItems,
      },
    ];
  });
  revision += 1;
  const session = doc.getMap('session').toJSON();
  return {
    v: 1,
    status,
    reason,
    revision,
    usage,
    billableTurnCount:
      billableHistoryCount !== undefined
        ? billableHistoryCount + queued.length
        : billableTurnCount({ history: rawForMetadata, mq: queued }),
    awaitingUserSince:
      typeof session?.awaitingUserSince === 'number'
        ? session.awaitingUserSince
        : undefined,
    preview: previewSummary(doc),
    ...(composerState.composer ? { composer: composerState.composer } : {}),
    ...(composerState.composerTurnKey
      ? { composerTurnKey: composerState.composerTurnKey }
      : {}),
    ...(queuedMessages.length ? { queuedMessages } : {}),
    entries: [
      ...ordered.map((entry) => {
        const exec = execution.get(entry.id);
        let delivered = false;
        if (entry.role === 'user') {
          const revision = entry.inputRevision;
          const proof = revision && inputEvidence(doc, entry.id, revision);
          if (proof) return { ...entry, ...exec, ...proof };
          // A reply can precede the claim or belong to a different run.
          // Only the receipt chain above can speak for a host revision.
          if (revision)
            return { ...entry, ...exec, delivered: false, delivery: undefined };
          if (entry.status === 'pending') {
            delivered =
              rpcDeliveredTurns?.has(entry.id) === true ||
              repliedUserIds.has(entry.id);
          } else if (entry.status === 'pending_apply') {
            delivered =
              rpcDeliveredTurns?.has(entry.id) === true ||
              exec?.delivery === 'accepted' ||
              explicitRepliedUserIds.has(entry.id);
          }
        }
        if (exec && delivered) return { ...entry, ...exec, delivered: true };
        if (exec) return { ...entry, ...exec };
        if (delivered) return { ...entry, delivered: true };
        return entry;
      }),
      ...queuedEntries,
    ],
  };
}

const QUEUED_SENSITIVE_KEY =
  /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i;

function summarizeQueuedRunConfig(
  rawConfig: unknown,
): QueuedRunConfigSummary | undefined {
  if (!rawConfig || typeof rawConfig !== 'object' || Array.isArray(rawConfig))
    return undefined;
  const config = rawConfig as Record<string, unknown>;
  const modelId =
    typeof config.modelId === 'string' && config.modelId.trim()
      ? config.modelId.trim()
      : undefined;
  const modeId =
    typeof config.modeId === 'string' && config.modeId.trim()
      ? config.modeId.trim()
      : undefined;
  const rawOptions =
    config.configOptionValues &&
    typeof config.configOptionValues === 'object' &&
    !Array.isArray(config.configOptionValues)
      ? (config.configOptionValues as Record<string, unknown>)
      : {};
  const cleanOptions: Record<string, string | boolean> = {};
  for (const [key, value] of Object.entries(rawOptions)) {
    if (
      key.length > 0 &&
      key.length <= 128 &&
      !QUEUED_SENSITIVE_KEY.test(key) &&
      (typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512))
    ) {
      cleanOptions[key] = value;
    }
  }
  const effort = [cleanOptions.reasoning_effort, cleanOptions.effort].find(
    (value): value is string => typeof value === 'string' && value.length > 0,
  );
  const configOptionValues = Object.fromEntries(
    Object.entries(cleanOptions).filter(
      ([key]) => key !== 'effort' && key !== 'reasoning_effort',
    ),
  );
  let agentRoleId: string | null | undefined;
  if (typeof config.agentRoleId === 'string' && config.agentRoleId.trim()) {
    agentRoleId = config.agentRoleId.trim();
  } else if (config.agentRoleId === null) {
    agentRoleId = null;
  }
  const snapshot =
    config.agentRoleSnapshot &&
    typeof config.agentRoleSnapshot === 'object' &&
    !Array.isArray(config.agentRoleSnapshot)
      ? (config.agentRoleSnapshot as Record<string, unknown>)
      : undefined;
  const agentRoleName =
    typeof snapshot?.name === 'string' && snapshot.name.trim()
      ? snapshot.name.trim()
      : undefined;
  const resolvedModelId =
    modelId ??
    (typeof cleanOptions.model === 'string' && cleanOptions.model.trim()
      ? cleanOptions.model.trim()
      : undefined);
  if (
    !resolvedModelId &&
    !modeId &&
    !effort &&
    Object.keys(configOptionValues).length === 0 &&
    agentRoleId === undefined
  ) {
    return undefined;
  }
  return {
    ...(resolvedModelId ? { modelId: resolvedModelId } : {}),
    ...(modeId ? { modeId } : {}),
    ...(effort ? { effort } : {}),
    ...(Object.keys(configOptionValues).length ? { configOptionValues } : {}),
    ...(agentRoleId !== undefined ? { agentRoleId } : {}),
    ...(agentRoleName ? { agentRoleName } : {}),
  };
}

function summarizeQueuedItem(
  item: Record<string, any>,
  interruptingQueueIds?: ReadonlySet<string>,
): QueuedMessageSummary {
  const cid = String(item.$cid);
  const id =
    typeof item.userTurnId === 'string' && item.userTurnId.trim()
      ? item.userTurnId.trim()
      : cid;
  const config =
    item.acpSessionConfig && typeof item.acpSessionConfig === 'object'
      ? (item.acpSessionConfig as Record<string, any>)
      : undefined;
  const rawBlocks: any[] = Array.isArray(config?.inputBlocks)
    ? config.inputBlocks
    : [];
  const textBlocks = rawBlocks.filter(
    (block) =>
      block &&
      typeof block === 'object' &&
      block.type === 'text' &&
      typeof block.text === 'string',
  );
  let rawText = '';
  let textSpans: unknown;
  if (textBlocks.length === 1) {
    rawText = textBlocks[0].text;
    textSpans = textBlocks[0].spans;
  } else if (textBlocks.length > 1) {
    rawText = textBlocks
      .map((block) => block.text.trim())
      .filter(Boolean)
      .join('\n\n');
  } else if (typeof config?.prompt === 'string' && config.prompt.trim()) {
    rawText = config.prompt;
  } else if (!config && typeof item.task === 'string') {
    rawText = item.task;
  }
  const split = splitMessageQuotes(rawText, textSpans);
  const presented = presentMessageText(rawText, textSpans);
  const task =
    typeof item.task === 'string' && item.task.trim()
      ? item.task.trim()
      : presented.text.trim();
  const nonText = rawBlocks.filter(
    (block) => block && typeof block === 'object' && block.type !== 'text',
  );
  const attachments: QueuedAttachmentSummary[] = nonText.map(
    (block, index): QueuedAttachmentSummary => {
      const type = block.type;
      const summary: QueuedAttachmentSummary = {
        editId: `kept:${index}`,
        type:
          type === 'image' ||
          type === 'file' ||
          type === 'comment_reference' ||
          type === 'visual_annotation_reference' ||
          type === 'local_attachment'
            ? type
            : 'file',
      };
      if (typeof block.fileName === 'string' && block.fileName)
        summary.fileName = block.fileName;
      if (typeof block.imageId === 'string' && block.imageId)
        summary.imageId = block.imageId;
      if (typeof block.fileId === 'string' && block.fileId)
        summary.fileId = block.fileId;
      if (typeof block.mimeType === 'string' && block.mimeType)
        summary.mimeType = block.mimeType;
      if (typeof block.sizeBytes === 'number')
        summary.sizeBytes = block.sizeBytes;
      if (typeof block.width === 'number') summary.width = block.width;
      if (typeof block.height === 'number') summary.height = block.height;
      if (typeof block.storageSessionId === 'string' && block.storageSessionId)
        summary.storageSessionId = block.storageSessionId;
      if (typeof block.transport === 'string')
        summary.transport = block.transport;
      if (typeof block.sha256 === 'string') summary.sha256 = block.sha256;
      if (typeof block.textPreview === 'boolean')
        summary.textPreview = block.textPreview;
      if (typeof block.uploadedAt === 'number')
        summary.uploadedAt = block.uploadedAt;
      if (typeof block.sourcePath === 'string')
        summary.sourcePath = block.sourcePath;
      if (typeof block.path === 'string' && block.path)
        summary.path = block.path;
      if (typeof block.lineNumber === 'number')
        summary.lineNumber = block.lineNumber;
      const encryption = normalizeAttachmentEncryption(block.encryption);
      if (encryption) summary.encryption = encryption;
      return summary;
    },
  );
  const steering =
    (hostRevision(cid) && typeof item.claim === 'string') ||
    interruptingQueueIds?.has(id) === true ||
    interruptingQueueIds?.has(cid) === true;
  const isEditing = item.isEditing === true;
  const runConfig = summarizeQueuedRunConfig(config);
  return {
    cid,
    id,
    revision: item.$queueRevision,
    task,
    displayText: presented.text || task,
    editText: split.text,
    ...(presented.references.length
      ? { references: presented.references }
      : {}),
    ...(split.quotes.length
      ? {
          quotes: split.quotes.map((quote) => ({
            id: quote.id,
            text: quote.text,
            ...(quote.comment ? { comment: quote.comment } : {}),
          })),
        }
      : {}),
    attachments,
    ...(typeof item.userId === 'string' && item.userId
      ? { userId: item.userId }
      : {}),
    ...(typeof item.userName === 'string' && item.userName
      ? { userName: item.userName }
      : {}),
    ...(typeof item.timestamp === 'string' && item.timestamp
      ? { timestamp: item.timestamp }
      : {}),
    ...(item.paused === true ? { paused: true } : {}),
    ...(isEditing ? { isEditing: true } : {}),
    ...(typeof item.editingStartedAt === 'number' &&
    Number.isFinite(item.editingStartedAt)
      ? { editingStartedAt: item.editingStartedAt }
      : {}),
    ...(steering ? { steering: true } : {}),
    canSteer: !steering && !isEditing,
    ...(runConfig ? { runConfig } : {}),
  };
}

/**
 * Web `groupOf` (`subagent-task-state.tsx`): a scheduled wakeup is a task; anything with a
 * subagent type or a run is a subagent; else a shell command, MCP task or monitor is a task and
 * an unrecognised type stays with the subagents.
 */
const NON_AGENT_TASK_TYPES = new Set(['local_bash', 'mcp_task', 'monitor_mcp']);
function taskGroup(raw: any): 'subagents' | 'tasks' {
  if (raw?.taskKind === 'scheduled') return 'tasks';
  if (raw?.subagentType || raw?.run) return 'subagents';
  const type = raw?.taskType ?? raw?.actor;
  return typeof type === 'string' && NON_AGENT_TASK_TYPES.has(type)
    ? 'tasks'
    : 'subagents';
}
