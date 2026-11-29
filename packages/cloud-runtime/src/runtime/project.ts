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
import { presentMessageText } from '../protocol/message-references.ts';
import { splitMessageQuotes } from '../protocol/message-quotes.ts';
import {
  readTurnMetadata,
  type TurnMetadata,
} from '../protocol/turnMetadata.ts';
import { resolveSessionComposerState } from '../protocol/session-composer.ts';
import { executionProjection, type SteerReceipt } from './execution';
import type { LoroDoc, LoroList, LoroMap } from 'loro-crdt/base64';
import {
  parseQuestionMeta,
  samePermissionOutcome,
} from '../protocol/permissionQuestions.ts';
import type {
  QuestionMeta,
  QueuedAttachmentSummary,
  QueuedMessageSummary,
  QueuedRunConfigSummary,
} from '../models/session.ts';
import { billableTurnCount } from './billing';
import type { RoostHistorySyncState } from './upstream-roost.js';
import { previewSummary } from './preview';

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
  | { itemId: string; rev: number; type: 'text'; text: string }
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
      error?: string;
      isBackgrounded?: boolean;
      skipTranscript?: boolean;
      run?: { sessionId: string; state: string; items: ItemSummary[] };
    }
  | { itemId: string; rev: number; type: string };

export type EntrySummary = TurnMetadata & {
  id: string;
  rev: number;
  role: string;
  status: string;
  finished: boolean;
  userTurnId?: string;
  userId?: string;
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
  revision: number;
  sendReady?: boolean;
  controlReady?: boolean;
  billableTurnCount?: number;
  usage?: SessionUsage;
  historyHasMore?: boolean;
  historyLoading?: boolean;
  historySync?: RoostHistorySyncState;
  /** Locally persisted owner inputs whose delivery is still being reconciled. */
  pendingRoostInputs?: readonly Record<string, unknown>[];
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
type Projection = {
  revs: Map<string, { rev: number; fingerprint: string }>;
  entries: Map<
    string,
    { fingerprint: string; value: EntrySummary & { userTurnId?: string } }
  >;
};
const projections = new WeakMap<LoroDoc, Projection>();
function projectionFor(doc: LoroDoc) {
  let projection = projections.get(doc);
  if (!projection) {
    projection = { revs: new Map(), entries: new Map() };
    projections.set(doc, projection);
  }
  return projection;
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
) {
  const type = String(raw?.type ?? 'unknown');
  const localId =
    type === 'tool_call' && typeof raw.toolCallId === 'string'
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

  if (type === 'text' || type === 'thought') {
    const text = typeof raw.text === 'string' ? raw.text : '';
    return {
      itemId,
      rev: bump(projection, key, text),
      type,
      text,
      ...(raw.references?.length ? { references: raw.references } : {}),
    } as ItemSummary;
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
            options: raw.permissionRequest.options,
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
        (Array.isArray(raw.content) && raw.content.length > 0) ||
        raw.rawInput != null ||
        raw.rawOutput != null,
      ...(plan ? { plan } : {}),
      ...(activityKind ? { activityKind } : {}),
      permission,
    };
    summary.rev = bump(
      projection,
      key,
      JSON.stringify({
        ...summary,
        content: raw.content,
        rawInput: raw.rawInput,
        rawOutput: raw.rawOutput,
      }),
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
    const summary = {
      itemId,
      rev: 0,
      type,
      taskId: String(raw.taskId ?? itemId),
      status: String(raw.status ?? 'pending'),
      actor: raw.actor == null ? undefined : String(raw.actor),
      description:
        raw.description == null ? undefined : String(raw.description),
      lastToolName:
        raw.lastToolName == null ? undefined : String(raw.lastToolName),
      summary: raw.summary == null ? undefined : String(raw.summary),
      error: raw.error == null ? undefined : String(raw.error),
      isBackgrounded:
        raw.isBackgrounded == null ? undefined : Boolean(raw.isBackgrounded),
      skipTranscript:
        raw.skipTranscript == null ? undefined : Boolean(raw.skipTranscript),
      group: taskGroup(raw),
      run: Array.isArray(raw.run?.items)
        ? {
            sessionId: String(raw.run.sessionId ?? raw.taskId ?? itemId),
            state: String(raw.run.snapshot?.state ?? raw.status ?? 'pending'),
            items: raw.run.items.flatMap((item: any, index: number) => {
              if (
                !['text', 'thought', 'tool_call', 'plan'].includes(item?.type)
              )
                return [];
              return [
                summarizeItem(
                  projection,
                  item,
                  entryId,
                  `run:${index}`,
                  itemId,
                ),
              ];
            }),
          }
        : undefined,
    };
    summary.rev = bump(projection, key, JSON.stringify(summary));
    return summary as ItemSummary;
  }

  return { itemId, rev: bump(projection, key, type), type } as ItemSummary;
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
  const fingerprint = JSON.stringify(entry);
  const cached = projection.entries.get(id);
  if (cached && cached.fingerprint === fingerprint) return cached.value;
  const container = history?.get(index) as LoroMap | undefined;
  const items =
    container && typeof (container as any).get === 'function'
      ? ((container as any).get('items') as LoroList | undefined)
      : undefined;
  const list = Array.isArray(entry?.items) ? entry.items : [];
  const summarizedItems: ItemSummary[] = list.map((item: any, i: number) =>
    summarizeItem(
      projection,
      entry.role === 'user' && item?.type === 'text'
        ? { ...item, ...presentMessageText(item.text ?? '', item.spans) }
        : item,
      id,
      items && typeof items.getIdAt === 'function'
        ? identityAt(items, i)
        : fallbackItemId(i),
    ),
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
  const value = {
    ...metadata,
    id,
    rev: bump(
      projection,
      `entry/${id}`,
      summarizedItems.map((i) => `${i.itemId}:${i.rev}`).join(',') +
        `|${entry?.status}|${entry?.finished}|${JSON.stringify(fileDiffs)}|${JSON.stringify(modelInfo)}|${JSON.stringify(metadata)}`,
    ),
    role: String(entry?.role ?? 'assistant'),
    status: entry?.status ?? (entry?.read ? 'seen' : 'pending'),
    finished: entry?.finished === true,
    timestamp: entry?.timestamp,
    startedAt: entry?.startedAt,
    endedAt: entry?.endedAt,
    permissionWaitMs: entry?.permissionWaitMs,
    modelInfo: modelInfo.name || modelInfo.modelId ? modelInfo : undefined,
    userTurnId: entry?.userTurnId,
    // Who sent a user turn, for its avatar and name.
    userId: typeof entry?.userId === 'string' ? entry.userId : undefined,
    items: summarizedItems,
    ...(fileDiffs.length ? { fileDiffs } : {}),
  };
  projection.entries.set(id, { fingerprint, value });
  return value;
}

/** Use the ordinary transcript projection for locally pending upstream inputs. */
export function projectPendingInputs(
  doc: LoroDoc,
  entries: readonly unknown[],
) {
  return entries.map((entry, index) =>
    summarizeEntry(projectionFor(doc), undefined, entry, index),
  );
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
  pendingInputs?: readonly Record<string, unknown>[],
): Envelope {
  const history = historyOverride
    ? undefined
    : (doc.getList('history') as LoroList);
  const links = doc.getMap('lodySteerLinks').toJSON() as Record<string, any>;
  const configFor = (id: string, input: any) => {
    const link = links[id];
    if (
      !link ||
      typeof link.targetId !== 'string' ||
      !['interrupt', 'native'].includes(link.mode)
    )
      return input;
    return {
      ...input,
      _lodyDeliveryKind: 'steer',
      _lodySteerTarget: link.targetId,
      _lodySteerMode: link.mode,
    };
  };
  const raw = ((historyOverride ?? history!.toJSON()) as any[]).map(
    (entry) => ({
      ...entry,
      inputConfig: configFor(entry.id, entry.inputConfig),
    }),
  );
  const start = Math.min(Math.max(0, historyStart), raw.length);
  const summarized = raw
    .slice(start)
    .map((entry, offset) =>
      summarizeEntry(
        projectionFor(doc),
        history,
        entry,
        start + offset,
        pendingOutcomes,
      ),
    );

  // A daemon history-sync timeout can place a concurrent reply before its input.
  // Use its explicit causal link; never sort streamed turns by arrival time.
  const userIds = new Set(
    summarized.filter((e) => e.role === 'user').map((e) => e.id),
  );
  // Inputs before the window are still landed: they must not reappear as queued.
  const landedUserIds = new Set(userIds);
  for (const entry of raw.slice(0, start))
    if (entry?.role === 'user' && typeof entry.id === 'string')
      landedUserIds.add(entry.id);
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
      acpSessionConfig: configFor(item?.userTurnId, item?.acpSessionConfig),
    };
  });
  const composerState = resolveSessionComposerState({
    history: raw,
    historyMetadata,
    messageQueue: queued,
    pendingInputs,
    acpRuntimeConfig: doc.getMap('acpRuntimeConfig').toJSON(),
  });
  const activeQueued = queued.filter((item) => {
    const turnId =
      typeof item.userTurnId === 'string' && item.userTurnId.trim()
        ? item.userTurnId.trim()
        : undefined;
    return !turnId || !landedUserIds.has(turnId);
  });
  const queuedMessages: QueuedMessageSummary[] = activeQueued.map((item) =>
    summarizeQueuedItem(item),
  );
  const execution = executionProjection(
    [
      ...raw,
      ...activeQueued
        .filter((item) => typeof item.userTurnId === 'string')
        .map((item) => ({
          id: item.userTurnId,
          role: 'user',
          status:
            item.acpSessionConfig?._lodySteerMode === 'interrupt'
              ? 'pending_apply'
              : 'queued',
          inputConfig: item.acpSessionConfig,
        })),
    ],
    status === 'live',
    steerReceipts,
  );
  revision += 1;
  const session = doc.getMap('session').toJSON();
  return {
    v: 1,
    status,
    reason,
    revision,
    usage: projectSessionUsage(raw),
    billableTurnCount: billableTurnCount({ history: raw, mq: queued }),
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
      ...ordered.map((entry) => ({ ...entry, ...execution.get(entry.id) })),
      ...activeQueued
        .filter((item) => typeof item.userTurnId === 'string')
        .map((item) => ({
          id: item.userTurnId,
          role: 'user',
          status:
            item.acpSessionConfig?._lodySteerMode === 'interrupt'
              ? 'pending_apply'
              : 'queued',
          ...execution.get(item.userTurnId),
          ...(typeof item.userId === 'string' && item.userId
            ? { userId: item.userId }
            : {}),
          finished: false,
          rev: 0,
          timestamp: item.timestamp,
          items: (
            item.acpSessionConfig?.inputBlocks ?? [
              { type: 'text', text: item.task },
            ]
          ).map((block: any, index: number) =>
            summarizeItem(
              projectionFor(doc),
              block?.type === 'text'
                ? {
                    ...block,
                    ...presentMessageText(block.text ?? '', block.spans),
                  }
                : block,
              item.userTurnId,
              `queue:${index}`,
            ),
          ),
        })),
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

function summarizeQueuedItem(item: Record<string, any>): QueuedMessageSummary {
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
      if (typeof block.path === 'string' && block.path)
        summary.path = block.path;
      if (typeof block.lineNumber === 'number')
        summary.lineNumber = block.lineNumber;
      return summary;
    },
  );
  const steering = config?._lodySteerMode === 'interrupt';
  const isEditing = item.isEditing === true;
  const runConfig = summarizeQueuedRunConfig(config);
  return {
    cid,
    id,
    task,
    displayText: presented.text || task,
    editText: split.text,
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
