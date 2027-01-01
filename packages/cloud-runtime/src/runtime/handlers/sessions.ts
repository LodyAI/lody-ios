import { LoroDoc } from 'loro-crdt/base64';
import { decodeFrames } from '../../frames';
import { referenceSpans } from '../../protocol/message-references.ts';
import type { MentionItem } from '../../models/mentions.ts';
import {
  forkTurnRejectReason,
  forkWorktreeAvailability,
  forkOnce,
  mapForkErrorCode,
  sessionActionMeta,
  settleWorktreeFork,
  type ForkDestination,
  type ForkOutcome,
  type ForkRejectReason,
} from '../fork-session';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
} from '../live-read.ts';
import { runGenerateSessionTitle } from '../generate-session-title';
import { machineRpc } from '../machine-rpc';
import type { Value } from '@loro-dev/flock-wasm/base64';
import { tabOwner } from '../directory-tab';
import { projectRows } from '../../protocol/catalog.ts';
import {
  buildConversationMarkdown,
  conversationCopyRange,
} from '../../protocol/conversation-markdown.ts';
import { buildConversationShareMessages } from '../../protocol/conversation-share-image.ts';
import { resolveSessionWorkspacePath } from '../../protocol/session-workspace-path.ts';
import {
  archiveSession,
  setTabClosed,
  setCollaborationStopped,
  deleteSession,
  markSessionRead,
  markSessionUnread,
  pinSession,
  renameSession,
  setSessionOwner,
  unlinkPullRequest,
} from '../archive-session';
import {
  creationOptions,
  createSession,
  machineMeta,
  type CreateSessionArgs,
} from '../create-session';
import { planCommand } from '../status-view.ts';
import { readWorkspaceProjects } from '../project-groups';
import { projectMcpKeyFromMeta, sessionMcpSelection } from '../mcp';
import { expandMentions } from '../mention-expansion';
import { expandShortcuts, shortcutAccess } from '../prompt-shortcuts';
import {
  checkTurnQuota,
  clientFor,
  controlTurn,
  manageMessageQueue,
  actOnPendingInput,
  editSession,
  sessionDoc,
  readyHistory,
  sessionHistoryMetadata,
  releaseDeletedSessions,
  respondPermission,
  sendTurn,
  type PermissionIntentSigner,
  type TurnIntentSigner,
} from '../session';
import { wakeSessionReads } from '../session-read';
import {
  flushCatalogPublish,
  projectMetaReplica,
  scopedWorkspaceGrant,
  type MetaReplica,
  type RuntimeContext,
} from './context.ts';
import { ContractError } from '../channel.ts';
import {
  computeContentDigestHex,
  computePermissionResponseSubject,
  computeTurnExecutionDigest,
} from '../e2ee-transport.ts';
import type { registerMentions } from './mentions.ts';

const cleared = (value?: { value: string | null }) =>
  value === undefined ? undefined : value.value;

export function registerSessions(
  ctx: RuntimeContext,
  getMentions: ReturnType<typeof registerMentions>,
) {
  const { channel, state, getGrant } = ctx;
  let creating = false;
  function queueHost(sessionId: string) {
    const workspace = state.workspace,
      userId = state.userId;
    const owner = (direct = false) => {
      const flock = state.metaReplica?.flock;
      if (
        !flock ||
        !workspace ||
        state.workspace !== workspace ||
        !userId ||
        state.userId !== userId ||
        state.workspaceReadOnly ||
        state.workspaceMode === 'e2ee' ||
        ctx.e2ee?.isWorkspaceEncrypted(workspace)
      )
        return;
      const meta = metaOf(flock, 'session-' + sessionId);
      const machineId = meta?.machineId;
      if (
        !meta ||
        meta.isArchived ||
        meta.userId !== userId ||
        typeof machineId !== 'string' ||
        !machineId
      )
        return;
      const caps = machineMeta(flock, machineId).protocolCapabilities as
        Record<string, unknown> | undefined;
      if (
        direct &&
        !(
          typeof caps?.sessionInputOwnership === 'number' &&
          Number.isSafeInteger(caps.sessionInputOwnership) &&
          caps.sessionInputOwnership >= 1
        )
      )
        return;
      return typeof caps?.sessionQueueOperations === 'number' &&
        Number.isSafeInteger(caps.sessionQueueOperations) &&
        caps.sessionQueueOperations >= 1
        ? machineId
        : undefined;
    };
    const machineId = owner();
    if (machineId && userId)
      return {
        machineId,
        userId,
        current: () => owner() === machineId,
        ownsInput: () => owner(true) === machineId,
      };
  }
  function requireWritableWorkspace(workspaceId: string) {
    if (state.workspaceMode === 'e2ee') {
      ctx.e2ee?.requireUnlocked(workspaceId);
      if (
        typeof ctx.e2ee?.canWriteWorkspace === 'function' &&
        !ctx.e2ee.canWriteWorkspace(workspaceId)
      ) {
        throw new ContractError('workspace_read_only', false);
      }
    }
  }
  async function signE2eeIntent(input: {
    workspaceId: string;
    targetMachineId: string;
    scope: string;
    messageId: string;
    payload: unknown;
    kind?: 1 | 2 | 3 | 4;
  }): Promise<string | undefined> {
    if (state.workspaceMode !== 'e2ee') return undefined;
    requireWritableWorkspace(input.workspaceId);
    if (!ctx.signIntent) {
      throw new Error('e2ee_intent_signer_unavailable');
    }
    return ctx.signIntent({
      workspaceId: input.workspaceId,
      targetMachineId: input.targetMachineId,
      scope: input.scope,
      messageId: input.messageId,
      contentDigest: computeContentDigestHex(
        typeof input.payload === 'string'
          ? input.payload
          : JSON.stringify(input.payload),
      ),
      kind: input.kind,
    });
  }
  const signTurnIntent: TurnIntentSigner = async (input) => {
    if (state.workspaceMode !== 'e2ee') return undefined;
    requireWritableWorkspace(input.workspaceId);
    if (!ctx.signIntent) {
      throw new Error('e2ee_intent_signer_unavailable');
    }
    const targetMachineId = input.targetMachineId.trim();
    if (!targetMachineId) {
      throw new Error('e2ee_intent_machine_missing');
    }
    const contentDigest = await computeTurnExecutionDigest({
      inputConfig: input.inputConfig,
      derivedFrom: input.derivedFrom,
      scheduleRun: input.scheduleRun,
    });
    const signed = await ctx.signIntent({
      workspaceId: input.workspaceId,
      targetMachineId,
      scope: input.sessionId,
      messageId: input.userTurnId,
      contentDigest,
      kind: 1,
    });
    if (!signed) {
      throw new Error('e2ee_intent_sign_failed');
    }
    return signed;
  };
  const signPermissionIntent: PermissionIntentSigner = async (input) => {
    if (state.workspaceMode !== 'e2ee') return undefined;
    requireWritableWorkspace(input.workspaceId);
    if (!ctx.signIntent) {
      throw new Error('e2ee_intent_signer_unavailable');
    }
    const targetMachineId = input.targetMachineId.trim();
    if (!targetMachineId) {
      throw new Error('e2ee_intent_machine_missing');
    }
    const subject = await computePermissionResponseSubject({
      targetMachineId,
      sessionId: input.sessionId,
      requestId: input.requestId,
      outcome: input.outcome,
      toolCall: input.toolCall,
    });
    const signed = await ctx.signIntent({
      workspaceId: input.workspaceId,
      targetMachineId: subject.targetMachineId,
      scope: subject.scope,
      messageId: subject.messageId,
      contentDigest: subject.contentDigest,
      kind: subject.kind,
    });
    if (!signed) {
      throw new Error('e2ee_intent_sign_failed');
    }
    return signed;
  };
  function metaRead(args: { workspaceId: string }, healthy = false) {
    if (state.workspaceMode === 'e2ee') {
      ctx.e2ee?.requireUnlocked(args.workspaceId);
    }
    if (
      args.workspaceId !== state.workspace ||
      !state.metaReplica ||
      (healthy && state.unhealthy.size)
    )
      throw new Error('metadata_not_ready');
    return state.metaReplica;
  }
  function metaWrite(args: { workspaceId: string }, healthy = false) {
    requireWritableWorkspace(args.workspaceId);
    return metaRead(args, healthy);
  }
  function freshMetaSessions(replica: MetaReplica) {
    if (!ctx.projectMetaRooms || state.metaReplica !== replica)
      return undefined;
    const before = state.catalogs.get('meta');
    ctx.projectMetaRooms(replica.flock, []);
    const after = state.catalogs.get('meta');
    if (after !== before) ctx.publish();
    return after?.sessions;
  }
  const forkAttempts = new Map<string, ForkOutcome>();
  const delaySignal = (ms: number, signal: AbortSignal) =>
    new Promise<void>((resolve) => {
      if (signal.aborted) {
        resolve();
        return;
      }
      const timer = setTimeout(() => {
        signal.removeEventListener('abort', onAbort);
        resolve();
      }, ms);
      const onAbort = () => {
        clearTimeout(timer);
        resolve();
      };
      signal.addEventListener('abort', onAbort, { once: true });
    });
  async function watchWorktreeForkFailure(
    workspaceId: string,
    targetSessionId: string,
    signal: AbortSignal,
  ): Promise<ForkRejectReason | undefined> {
    const doc = new LoroDoc();
    const streamId = `${workspaceId}:s:${targetSessionId}`;
    const inspect = (): ForkRejectReason | undefined => {
      const raw = doc.getMap('forkOperation').toJSON() as
        { state?: unknown; error?: { code?: unknown } } | undefined;
      if (raw?.state !== 'failed') return undefined;
      return (
        mapForkErrorCode(raw.error?.code, 'new_worktree') ?? 'worktree_failed'
      );
    };
    const importBytes = (bytes: Uint8Array) => {
      for (const frame of decodeFrames(bytes)) doc.import(frame);
    };
    try {
      let failures = 0;
      while (!signal.aborted && state.workspace === workspaceId) {
        let tail: ReturnType<typeof createTailReader> | undefined;
        try {
          const grant = await getGrant();
          if (signal.aborted || state.workspace !== workspaceId)
            return undefined;
          const client = await clientFor(streamId, getGrant);
          const reader = (tail =
            streamsWebSocketEnabled && !grant.encrypted
              ? createTailReader(
                  client,
                  streamsWebSocket(getGrant, grant.gatewayBaseUrl, workspaceId),
                )
              : undefined);
          const initial = await client.bootstrap({ signal });
          if (signal.aborted || state.workspace !== workspaceId)
            return undefined;
          if (!initial.ok) {
            if (initial.result.code === 'not_found') {
              await delaySignal(1000, signal);
              continue;
            }
            throw new Error(initial.result.code);
          }
          const data = initial.result;
          if (data.snapshotOffset !== '-1' && data.snapshot?.body.length)
            importBytes(data.snapshot.body);
          for (const part of data.updates)
            if (part.body.length) importBytes(part.body);
          const failedNow = inspect();
          if (failedNow) return failedNow;
          let offset = data.nextOffset;
          let cursor = data.cursor;
          let upToDate = data.upToDate;
          while (!signal.aborted && state.workspace === workspaceId) {
            const read = { offset, cursor, signal };
            const response =
              upToDate && reader
                ? await reader.read(read)
                : await client.readOnce({
                    ...read,
                    ...(upToDate ? { live: 'long-poll' as const } : {}),
                  });
            if (signal.aborted || state.workspace !== workspaceId)
              return undefined;
            if (!response.ok) throw new Error(response.result.code);
            const next = response.result;
            if (next.payload?.body.length) {
              importBytes(next.payload.body);
              const failed = inspect();
              if (failed) return failed;
            }
            offset = next.nextOffset;
            cursor = next.cursor;
            upToDate = next.upToDate;
            if (upToDate) failures = 0;
          }
        } catch {
          if (signal.aborted || state.workspace !== workspaceId)
            return undefined;
          failures += 1;
          await delaySignal(
            Math.min(5000, 500 * 2 ** Math.min(failures - 1, 3)),
            signal,
          );
        } finally {
          tail?.close();
        }
      }
      return undefined;
    } finally {
      doc.free();
    }
  }
  function publishForkTargetRoom(workspaceId: string, targetSessionId: string) {
    if (state.workspace !== workspaceId || !state.metaReplica) return;
    projectMetaReplica(ctx, state.metaReplica, [`session-${targetSessionId}`]);
    flushCatalogPublish(ctx);
  }
  async function waitForForkSettlement(
    workspaceId: string,
    targetSessionId: string,
    timeoutMs: number,
    watchDocFailure: boolean,
  ): Promise<ForkOutcome> {
    const targetRoom = `session-${targetSessionId}`;
    const hasTargetMeta = () =>
      state.workspace === workspaceId &&
      Boolean(state.metaReplica && metaOf(state.metaReplica.flock, targetRoom));
    return settleWorktreeFork({
      hasTargetMeta,
      observeMeta: (onChange) => ctx.observeMeta(() => onChange()),
      watchFailure: watchDocFailure
        ? (signal) =>
            watchWorktreeForkFailure(workspaceId, targetSessionId, signal)
        : undefined,
      onTargetReady: () => publishForkTargetRoom(workspaceId, targetSessionId),
      signal: AbortSignal.timeout(timeoutMs),
    });
  }
  const titleGenerations = new Map<
    string,
    { workspaceId: string; controller: AbortController }
  >();
  const abortForeignTitleGenerations = (activeWorkspaceId: string) => {
    for (const [key, entry] of titleGenerations) {
      if (entry.workspaceId !== activeWorkspaceId) {
        titleGenerations.delete(key);
        entry.controller.abort('cancelled');
      }
    }
  };
  channel.handle('forgetPendingInput', async ({ sessionId, inputId }) => {
    if (!state.workspace || !state.userId) throw new Error('workspace_changed');
    await actOnPendingInput(sessionId, inputId, 'forget');
    return {};
  });
  channel.handle(
    'retryPendingInput',
    async ({
      sessionId,
      inputId,
      ownedRequest,
      ownedRevision,
      readOnly,
      background,
      repairDispatch,
      steerTarget,
      queueSourceId,
      queueSourceCid,
      queueSourceRevision,
      queueOperationId,
    }) => {
      if (!state.workspace || !state.userId)
        throw new Error('workspace_changed');
      const workspace = state.workspace,
        userId = state.userId;
      return actOnPendingInput(
        sessionId,
        inputId,
        'retry',
        () => {
          if (state.workspace !== workspace || state.userId !== userId)
            throw new Error('workspace_changed');
          const replica = state.metaReplica;
          if (!replica || (background && state.unhealthy?.has('meta')))
            throw new Error('metadata_not_ready');
          const room = `session-${sessionId}`;
          const meta = sessionActionMeta(
            replica.flock.get(['m', room]),
            replica.flock.scan({ prefix: ['m', room], includeRaw: false }),
            replica.flock.get(['e', room]),
          );
          if (
            !meta ||
            meta.isArchived ||
            !meta.machineId ||
            (meta.historyBackend &&
              meta.historyBackend !== 'loro' &&
              meta.historyBackend !== 'roost')
          )
            throw new Error('session_not_ready');
          return {
            userId,
            machineId: meta.machineId,
            queueHost: queueHost(sessionId),
            latestUserMsgId:
              typeof meta.latestUserMsgId === 'string'
                ? meta.latestUserMsgId
                : undefined,
            steerTurnStatuses: meta.steerTurnStatuses,
            steerOperationLedger: meta.steerOperationLedger,
            missingHistory:
              meta.lastMissingHistoryUserMsgId === inputId ||
              meta.missingHistoryUserMsgIds?.[inputId] === true,
            historyBackend:
              meta.historyBackend === 'roost'
                ? ('roost' as const)
                : ('loro' as const),
          };
        },
        {
          readOnly,
          ownedRequest,
          ownedRevision,
          background: background
            ? {
                workspace,
                getGrant,
                markDispatch: ctx.markDispatch,
                encrypted:
                  state.workspaceMode === 'e2ee' ||
                  (ctx.e2ee?.isWorkspaceEncrypted(workspace) ?? false),
                workspaceReadOnly: state.workspaceReadOnly === true,
              }
            : undefined,
          repairDispatch,
          steerTarget,
          queueSourceId,
          queueSourceCid,
          queueSourceRevision,
          queueOperationId,
        },
      );
    },
  );
  channel.handle('forkSession', async (args) => {
    const first = await readyMeta(args.workspaceId, {
      wait: args.action === 'read',
      requireUser: true,
    });
    if (!first.ok) return { state: 'rejected', reason: 'not_ready' as const };
    let replica = first.replica;
    const room = `session-${args.sourceSessionId}`;
    if (args.action === 'read') {
      const targetMachineId = text(metaOf(replica.flock, room)?.machineId);
      if (targetMachineId) {
        await waitCatchUp([targetMachineId]);
        const rechecked = await readyMeta(args.workspaceId, {
          requireUser: true,
        });
        if (!rechecked.ok)
          return { state: 'rejected', reason: 'not_ready' as const };
        replica = rechecked.replica;
      }
    }
    const meta = metaOf(replica.flock, room);
    const machineId = text(meta?.machineId);
    const machineReady = isMachineReady(replica, machineId);
    const capability =
      meta && machineId
        ? (state.machineReplicas
            .get(machineId)
            ?.get(['acpCapability', meta.agentConfigId]) as
            Record<string, any> | undefined)
        : undefined;
    const history = sessionHistoryMetadata(args.sourceSessionId) as
      Record<string, any>[] | undefined;
    if (state.workspaceMode === 'e2ee') {
      try {
        requireWritableWorkspace(args.workspaceId);
      } catch (error) {
        const code = error instanceof ContractError ? error.code : '';
        const forkReason =
          code === 'workspace_read_only'
            ? ('read_only' as const)
            : ('not_ready' as const);
        return { state: 'rejected' as const, reason: forkReason };
      }
    }
    const reason = forkTurnRejectReason(
      history,
      meta,
      capability,
      args.sourceTurnId,
      { readOnly: state.workspaceReadOnly, machineReady },
    );
    if (reason) return { state: 'rejected', reason };
    const localProjectId =
      meta?.project &&
      typeof meta.project === 'object' &&
      !Array.isArray(meta.project) &&
      meta.project.kind === 'local'
        ? text(meta.project.localProjectId)
        : '';
    const localProject =
      localProjectId && machineId
        ? (state.machineReplicas
            .get(machineId)
            ?.get(['localProject', localProjectId]) as
            Record<string, any> | undefined)
        : undefined;
    const worktreeStatus = forkWorktreeAvailability(
      meta,
      capability,
      localProject,
    );
    if (args.action === 'read') {
      let worktreeAvailable = worktreeStatus === 'available';
      if (worktreeStatus === 'probe_local_git' && localProjectId && machineId) {
        try {
          const gitReply = await machineRpc(
            state.workspace,
            machineId,
            'local-project/git-state',
            { localProjectId, requestedByUserId: state.userId },
            getGrant,
            AbortSignal.timeout(8_000),
          );
          if (state.workspace !== args.workspaceId)
            return { state: 'rejected', reason: 'not_ready' as const };
          const gitResult = gitReply.result as
            { success?: boolean; state?: { git?: boolean } } | undefined;
          worktreeAvailable =
            gitResult?.success === true && gitResult.state?.git === true;
        } catch {
          if (state.workspace !== args.workspaceId)
            return { state: 'rejected', reason: 'not_ready' as const };
          worktreeAvailable = false;
        }
      }
      return { state: 'ready', worktreeAvailable };
    }
    const destination: ForkDestination = args.destination ?? 'shared';
    if (destination === 'new_worktree' && worktreeStatus === 'unavailable') {
      return { state: 'rejected', reason: 'worktree_unavailable' as const };
    }
    const target = args.targetSessionId;
    if (!target || target === args.sourceSessionId)
      return { state: 'rejected', reason: 'turn_unavailable' as const };
    const key = `${state.workspace}:${target}`;
    const targetContext =
      destination === 'new_worktree'
        ? {
            kind: 'new-worktree' as const,
            ...(args.acknowledgeDirtySource === true
              ? { acknowledgeDirtySource: true as const }
              : {}),
          }
        : undefined;
    // The computer rejects a Side Chat in a new worktree, so the placement belongs to shared forks.
    const targetPlacement =
      destination === 'shared' ? args.targetPlacement : undefined;
    const e2eeIntent = await signE2eeIntent({
      workspaceId: state.workspace,
      targetMachineId: meta!.machineId,
      scope: target,
      messageId: args.sourceTurnId,
      payload: {
        sourceSessionId: args.sourceSessionId,
        sourceTurnId: args.sourceTurnId,
        targetSessionId: target,
        ...(targetContext ? { targetContext } : {}),
        ...(targetPlacement ? { targetPlacement } : {}),
      },
    });
    const request = {
      sourceSessionId: args.sourceSessionId,
      sourceTurnId: args.sourceTurnId,
      targetSessionId: target,
      requestedByUserId: state.userId,
      ...(targetContext ? { targetContext } : {}),
      ...(targetPlacement ? { targetPlacement } : {}),
      ...(e2eeIntent ? { e2eeIntent } : {}),
    };
    const workspaceId = state.workspace;
    return forkOnce(
      forkAttempts,
      key,
      request,
      () =>
        machineRpc(
          workspaceId,
          meta!.machineId,
          'session/fork',
          request,
          getGrant,
          AbortSignal.timeout(
            destination === 'new_worktree' ? 25_000 : 115_000,
          ),
        ),
      {
        destination,
        awaitAccepted:
          destination === 'new_worktree'
            ? () => waitForForkSettlement(workspaceId, target, 95_000, true)
            : undefined,
        awaitCompleted: async () => {
          await waitForForkSettlement(workspaceId, target, 5_000, false);
        },
      },
    );
  });
  function readTabContext(replica: MetaReplica, parentSessionId: string) {
    const owner = tabOwner(parentSessionId, (id) => {
      const room = `session-${id}`;
      if (replica.flock.get(['e', room]) === false) return undefined;
      const base = replica.flock.get(['m', room]);
      const rows = replica.flock.scan({
        prefix: ['m', room],
        includeRaw: false,
      });
      if (!base && !rows.length) return undefined;
      const value = {
        ...(base && typeof base === 'object' && !Array.isArray(base)
          ? base
          : {}),
      } as Record<string, Value | undefined>;
      for (const row of rows)
        if (row.key.length === 3 && typeof row.key[2] === 'string')
          value[row.key[2]] = row.value;
      return value;
    });
    const ownerRoom = `session-${owner.id}`;
    const session =
      state.catalogs.get('meta')?.sessions.find((s) => s.id === owner.id) ??
      (replica.flock.get(['e', ownerRoom]) === true
        ? projectRows(
            [
              { key: ['e', ownerRoom], value: true },
              ...replica.flock.scan({
                prefix: ['m', ownerRoom],
                includeRaw: false,
              }),
            ],
            'meta',
          ).sessions.find((s) => s.id === owner.id)
        : undefined);
    if (!session) return undefined;
    return {
      owner,
      session,
      tabContext: {
        parentSessionId: owner.id,
        projectId: session.projectId,
        project: owner.value.project as Value | undefined,
        repoFullName: owner.value.repoFullName as Value | undefined,
        baseBranch: owner.value.baseBranch as Value | undefined,
        projectRun: owner.value.projectRun as Value | undefined,
      },
    };
  }
  async function waitCatchUp(modes: readonly string[]) {
    const pending = modes.flatMap((mode) => {
      const waiting =
        mode === 'meta'
          ? state.unhealthy.has('meta') || !state.metaReplica
          : state.unhealthy.has(mode) || !state.machineReplicas.has(mode);
      const wait = waiting ? state.catchingUp?.get(mode) : undefined;
      return wait ? [wait] : [];
    });
    if (!pending.length) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([
      Promise.all(pending),
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, 3000);
      }),
    ]);
    if (timer !== undefined) clearTimeout(timer);
  }
  function isMachineReady(replica: MetaReplica, machineId: string): boolean {
    if (!machineId) return true;
    return (
      !state.unhealthy.has(machineId) &&
      (state.machineReplicas.has(machineId) ||
        replica.flock.get(['e', `machine-${machineId}`]) !== true)
    );
  }
  async function readyMeta(
    workspaceId: string,
    options: {
      wait?: boolean;
      requireUser?: boolean;
      checkCreating?: boolean;
    } = {},
  ): Promise<
    | { ok: true; replica: MetaReplica }
    | { ok: false; reason: 'connection_switched' | 'metadata_not_ready' }
  > {
    if (workspaceId !== state.workspace)
      return { ok: false, reason: 'connection_switched' };
    if (
      (options.checkCreating && creating) ||
      (options.requireUser && !state.userId)
    )
      return { ok: false, reason: 'metadata_not_ready' };
    if (options.wait) await waitCatchUp(['meta']);
    if (workspaceId !== state.workspace)
      return { ok: false, reason: 'connection_switched' };
    if (
      (options.checkCreating && creating) ||
      (options.requireUser && !state.userId) ||
      !state.metaReplica ||
      state.unhealthy.has('meta')
    )
      return { ok: false, reason: 'metadata_not_ready' };
    return { ok: true, replica: state.metaReplica };
  }
  const transientCreateError = (error: unknown) =>
    error instanceof Error &&
    ['network_error', 'timeout', 'rate_limited'].includes(error.message);
  const mapCreateError = (error: unknown) => {
    if (error instanceof Error) {
      if (error.message === 'session_already_exists')
        return { state: 'unknown' as const };
      if (error.message === 'project_unavailable')
        return {
          state: 'rejected' as const,
          reason: 'project_unavailable' as const,
        };
      if (
        error.message === 'project_machine_mismatch' ||
        error.message === 'multi_repo_unsupported'
      )
        return {
          state: 'rejected' as const,
          reason: 'project_group_unavailable' as const,
        };
    }
    if (transientCreateError(error))
      return {
        state: 'rejected' as const,
        reason: 'metadata_not_ready' as const,
      };
    return { state: 'rejected' as const };
  };
  channel.handle('createTab', async (args) => {
    const first = await readyMeta(args.workspaceId, {
      wait: true,
      requireUser: true,
      checkCreating: true,
    });
    if (!first.ok) return { state: 'rejected', reason: first.reason };
    const initialResolved = readTabContext(first.replica, args.parentSessionId);
    if (!initialResolved) return { state: 'rejected' };
    await waitCatchUp([initialResolved.session.machineId]);
    const rechecked = await readyMeta(args.workspaceId, {
      requireUser: true,
      checkCreating: true,
    });
    if (!rechecked.ok) return { state: 'rejected', reason: rechecked.reason };
    const replica = rechecked.replica;
    const resolved = readTabContext(replica, args.parentSessionId);
    if (!resolved) return { state: 'rejected' };
    if (!isMachineReady(replica, resolved.session.machineId))
      return { state: 'rejected', reason: 'machine_not_ready' };
    creating = true;
    try {
      const { owner, session, tabContext } = resolved;
      const options = creationOptions(
        undefined,
        replica.flock,
        state.machineReplicas,
      );
      const agent = options.agents.find(
        (a) =>
          a.machineId === session.machineId &&
          (owner.value.agentConfigId
            ? a.id === owner.value.agentConfigId
            : a.cliType === session.cliType &&
              a.agentType === session.agentType),
      );
      if (!agent) return { state: 'rejected' };
      requireWritableWorkspace(args.workspaceId);
      const result = await createSession(
        {
          workspaceId: args.workspaceId,
          sessionId: args.sessionId,
          machineId: agent.machineId,
          agentConfigId: agent.id,
          userId: state.userId,
          preferRoost: args.preferRoost,
          encrypted: state.workspaceMode === 'e2ee',
          title: args.title,
          billingEntitlement: args.billingEntitlement,
          tabContext,
        },
        options,
        replica,
        getGrant,
        undefined,
        undefined,
        () => ctx.warmSession?.(args.sessionId),
      );
      if (result.state === 'created') {
        projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
        ctx.publish();
        wakeSessionReads();
      }
      return result;
    } catch (error) {
      return mapCreateError(error);
    } finally {
      creating = false;
    }
  });
  channel.handle('createSession', async (args) => {
    const first = await readyMeta(args.workspaceId, {
      wait: true,
      checkCreating: true,
    });
    if (!first.ok) return { state: 'rejected', reason: first.reason };
    await waitCatchUp([args.machineId]);
    const rechecked = await readyMeta(args.workspaceId, {
      checkCreating: true,
    });
    if (!rechecked.ok) return { state: 'rejected', reason: rechecked.reason };
    const replica = rechecked.replica;
    if (!isMachineReady(replica, args.machineId))
      return { state: 'rejected', reason: 'machine_not_ready' };
    if (replica.flock.get(['e', `machine-${args.machineId}`]) !== true)
      return { state: 'rejected', reason: 'machine_unavailable' };
    creating = true;
    try {
      const resolvedTab = args.parentSessionId
        ? readTabContext(replica, args.parentSessionId)
        : undefined;
      if (
        args.parentSessionId &&
        (!resolvedTab || resolvedTab.session.machineId !== args.machineId)
      )
        return { state: 'rejected' };
      const tabContext = resolvedTab?.tabContext;
      // A multi-repository project: read the group fresh; its run picks the machine's agents.
      const workspace = state.workspace;
      const group =
        !tabContext && args.projectGroupId
          ? (
              await readWorkspaceProjects(
                workspace,
                getGrant,
                AbortSignal.timeout(30000),
                () =>
                  state.workspace === workspace
                    ? state.workspaceReplica
                    : undefined,
              )
            ).find((project) => project.id === args.projectGroupId)
          : undefined;
      if (!tabContext && args.projectGroupId && state.workspace !== workspace)
        return { state: 'rejected', reason: 'connection_switched' };
      if (!tabContext && args.projectGroupId && !group)
        return { state: 'rejected', reason: 'project_group_unavailable' };
      const options = creationOptions(
        tabContext || group ? undefined : args.projectId,
        replica.flock,
        state.machineReplicas,
      );
      if (
        !options.agents.some(
          (a) => a.id === args.agentConfigId && a.machineId === args.machineId,
        )
      )
        return { state: 'rejected', reason: 'agent_unavailable' };
      if (
        !tabContext &&
        !group &&
        options.project?.id.startsWith('github:') === true &&
        (typeof args.branch !== 'string' ||
          !args.branch.trim() ||
          args.branch.length > 255)
      )
        return { state: 'rejected', reason: 'branch_required' };
      const sources = tabContext ? undefined : ctx.statusSources?.();
      const [order] = sources
        ? planCommand(sources, {
            type: 'newSessionOrder',
            sessionId: args.sessionId,
          })
        : [];
      requireWritableWorkspace(args.workspaceId);
      const encrypted = state.workspaceMode === 'e2ee';
      let createArgs: CreateSessionArgs;
      if (tabContext) {
        createArgs = {
          ...args,
          encrypted,
          projectId: undefined,
          branch: undefined,
          tabContext,
        };
      } else if (group) {
        createArgs = {
          ...args,
          encrypted,
          projectId: undefined,
        };
      } else {
        createArgs = {
          ...args,
          encrypted,
        };
      }
      const result = await createSession(
        createArgs,
        options,
        replica,
        getGrant,
        group,
        order?.type === 'session' ? order.patch.orderKey : undefined,
        () => ctx.warmSession?.(args.sessionId),
      );
      if (result.state === 'created') {
        projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
        ctx.publish();
        wakeSessionReads();
      }
      return result;
    } catch (error) {
      return mapCreateError(error);
    } finally {
      creating = false;
    }
  });
  channel.handle('deleteSession', async (args) => {
    const replica = metaWrite(args, true);
    const sessionIds = await deleteSession(args, replica);
    if (state.metaReplica === replica) releaseDeletedSessions(sessionIds);
    projectMetaReplica(
      ctx,
      replica,
      sessionIds.map((id) => `session-${id}`),
    );
    flushCatalogPublish(ctx);
    return { sessionIds };
  });
  channel.handle('archiveSession', async (args) => {
    const replica = metaWrite(args);
    await archiveSession(args, replica, state.machineReplicas, getGrant, {
      sessions: freshMetaSessions(replica),
      onMetaCommitted: (ids) => {
        projectMetaReplica(
          ctx,
          replica,
          ids.map((id) => `session-${id}`),
        );
        flushCatalogPublish(ctx);
      },
    });
    return {};
  });
  channel.handle('setTabClosed', async (args) => {
    const replica = metaWrite(args);
    await setTabClosed(args, replica);
    const room = `session-${args.sessionId}`;
    projectMetaReplica(ctx, replica, [room]);
    flushCatalogPublish(ctx);
    const meta = metaOf(replica.flock, room);
    const machineId = text(meta?.machineId);
    if (
      !args.closed ||
      meta?.childSessionPlacement !== 'side-panel' ||
      !machineId
    )
      return {};
    // The close is already saved and visible; only the stop can still fail (Web `closeSideChatSession`).
    try {
      const reply = await machineRpc(
        args.workspaceId,
        machineId,
        'session/terminate',
        { sessionId: args.sessionId },
        getGrant,
        AbortSignal.timeout(30_000),
      );
      const result = reply.result as { success?: boolean } | undefined;
      return { agentStopped: !reply.error && result?.success === true };
    } catch {
      return { agentStopped: false };
    }
  });
  channel.handle('setCollaborationStopped', async (args) => {
    const replica = metaWrite(args);
    const sessionIds = await setCollaborationStopped(
      args,
      replica,
      freshMetaSessions(replica),
    );
    projectMetaReplica(
      ctx,
      replica,
      sessionIds.map((id) => `session-${id}`),
    );
    flushCatalogPublish(ctx);
    return {};
  });
  channel.handle('unlinkPullRequest', async (args) => {
    const replica = metaWrite(args);
    await unlinkPullRequest(args, replica);
    projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
    flushCatalogPublish(ctx);
    return {};
  });
  channel.handle('pinSession', async (args) => {
    const replica = metaWrite(args);
    await pinSession(args, replica);
    projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
    flushCatalogPublish(ctx);
    return {};
  });
  channel.handle('markSessionRead', async (args) => {
    const replica = metaWrite(args);
    const patch = await markSessionRead(args, replica);
    if (patch) {
      if (
        state.metaReplica === replica &&
        ctx.patchMetaSession?.(replica.flock, args.sessionId, patch)
      ) {
        flushCatalogPublish(ctx);
      } else {
        projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
        flushCatalogPublish(ctx);
      }
    }
    return {};
  });
  channel.handle('markSessionUnread', async (args) => {
    const replica = metaWrite(args);
    await markSessionUnread(args, replica);
    projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
    flushCatalogPublish(ctx);
    return {};
  });
  channel.handle('renameSession', async (args) => {
    const replica = metaWrite(args);
    await renameSession(args, replica);
    projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
    flushCatalogPublish(ctx);
    return {};
  });
  channel.handle('generateSessionTitle', async (args) => {
    if (args.action === 'cancel') {
      const active = titleGenerations.get(args.requestId);
      if (active) {
        titleGenerations.delete(args.requestId);
        active.controller.abort('cancelled');
      }
      return { state: 'failed' as const, code: 'cancelled' as const };
    }
    abortForeignTitleGenerations(args.workspaceId);
    const replica = metaWrite(args);
    const meta = metaOf(replica.flock, `session-${args.sessionId}`);
    if (!meta) {
      return { state: 'failed' as const, code: 'session_not_found' as const };
    }
    const machineId = text(meta.machineId) || undefined;
    const capabilities = machineId
      ? (machineMeta(replica.flock, machineId).protocolCapabilities as
          Record<string, unknown> | undefined)
      : undefined;
    const workspaceId = args.workspaceId;
    const userId = state.userId;
    const controller = new AbortController();
    const requestKey = args.requestId;
    if (requestKey) {
      titleGenerations.get(requestKey)?.controller.abort('cancelled');
      titleGenerations.set(requestKey, { workspaceId, controller });
    }
    try {
      const outcome = await runGenerateSessionTitle({
        sessionId: args.sessionId,
        machineId,
        archived: meta.isArchived === true,
        requestedByUserId: userId,
        capabilities,
        signal: controller.signal,
        callRpc: (targetMachineId, params, signal, timeoutMs) =>
          machineRpc(
            workspaceId,
            targetMachineId,
            'session/generate-title',
            params,
            scopedWorkspaceGrant(ctx, workspaceId, userId),
            signal,
            undefined,
            timeoutMs,
          ),
      });
      if (state.workspace !== workspaceId) {
        return { state: 'failed' as const, code: 'cancelled' as const };
      }
      return outcome;
    } finally {
      if (
        requestKey &&
        titleGenerations.get(requestKey)?.controller === controller
      ) {
        titleGenerations.delete(requestKey);
      }
    }
  });
  channel.handle('setSessionOwner', async (args) => {
    const replica = metaWrite(args);
    await setSessionOwner(args, replica);
    projectMetaReplica(ctx, replica, [`session-${args.sessionId}`]);
    flushCatalogPublish(ctx);
    return {};
  });
  /** Metadata may be one legacy object or per-field rows; see `sessionActionMeta`. */
  function metaOf(flock: MetaReplica['flock'], room: string) {
    return sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room], includeRaw: false }),
      flock.get(['e', room]),
    );
  }
  const text = (value: unknown) =>
    typeof value === 'string' ? value.trim() : '';
  channel.handle('sessionWorkspacePath', (args) => {
    const { flock } = metaRead(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const machineId = text(meta.machineId);
    const project = (meta.project ?? {}) as Record<string, unknown>;
    const machine = machineId
      ? state.machineReplicas.get(machineId)
      : undefined;
    const localId =
      project.kind === 'local' ? text(project.localProjectId) : '';
    const local = localId ? machine?.get(['localProject', localId]) : undefined;
    const legacy = machineId
      ? metaOf(flock, `machine-${machineId}`)?.workspacePaths
      : undefined;
    return {
      path: resolveSessionWorkspacePath({
        sessionId: args.sessionId,
        ownerSessionId: text(meta.parentSessionId) || undefined,
        isWorktree: meta.isWorktree === true,
        dotlodyPath: text(machine?.get(['dotlodyPath'])) || null,
        localProjectRootPath:
          local && typeof local === 'object' && !Array.isArray(local)
            ? text((local as Record<string, unknown>).rootPath) || null
            : null,
        repoFullName:
          (project.kind === 'github'
            ? text(project.repoFullName)
            : text(project.githubRepoFullName)) ||
          text(meta.repoFullName) ||
          null,
        legacyWorkspacePath:
          legacy && typeof legacy === 'object'
            ? text((legacy as Record<string, unknown>)[args.sessionId]) || null
            : null,
      }),
    };
  });
  channel.handle('conversationMarkdown', async (args) => {
    const { flock } = metaRead(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const fullHistory = await readyHistory(args.sessionId);
    const history = conversationCopyRange(fullHistory, args.throughMessageId);
    if (!history.length) return { state: 'empty' as const };
    const project = (meta.project ?? {}) as Record<string, unknown>;
    // Web `conversationCopySource`: `owner/repo · branch` provenance for the header.
    const repo =
      (project.kind === 'github'
        ? text(project.repoFullName)
        : text(project.githubRepoFullName)) || text(meta.repoFullName);
    const last = history.at(-1);
    const { markdown, stats } = buildConversationMarkdown({
      workspaceId: args.workspaceId,
      history,
      title: text(meta.title) || undefined,
      source:
        [repo, text(meta.branchName)].filter(Boolean).join(' \u00b7 ') ||
        undefined,
      participants: args.participants,
      incompleteFinalResponse:
        last?.role === 'assistant' && !last.finished
          ? args.incompleteNotice
          : undefined,
    });
    return {
      state: 'ready' as const,
      markdown,
      estimatedTokens: stats.estimatedTokens,
      overBudget: stats.overBudget,
      toolCallsCollapsed: stats.toolCallsCollapsed,
      thinkingTruncated: stats.thinkingTruncated,
      terminalTrimmed:
        stats.terminalOutputOmitted || stats.terminalOutputTruncated,
      toolResultsTruncated: stats.toolResultsTruncated,
    };
  });
  channel.handle('conversationShareMessages', async (args) => {
    const { flock } = metaRead(args);
    const meta = metaOf(flock, `session-${args.sessionId}`);
    if (!meta) throw new Error('session_not_found');
    const history = await readyHistory(args.sessionId);
    const messages = buildConversationShareMessages(history);
    if (!messages.length) return { state: 'empty' as const };
    const cliType = text(meta.cliType) || undefined;
    const agentType = text(meta.agentType) || undefined;
    const machineId = text(meta.machineId);
    const agentConfigId = text(meta.agentConfigId);
    let agentName: string | undefined;
    if (cliType === 'custom' && agentConfigId) {
      const fromMachine = machineId
        ? state.machineReplicas
            .get(machineId)
            ?.get(['agentConfig', agentConfigId])
        : undefined;
      const fromMeta = metaOf(flock, `agent-${agentConfigId}`);
      const candidate =
        fromMachine &&
        typeof fromMachine === 'object' &&
        !Array.isArray(fromMachine)
          ? (fromMachine as Record<string, unknown>)
          : fromMeta;
      agentName = text(candidate?.name) || undefined;
    }
    return {
      state: 'ready' as const,
      ...(text(meta.title) ? { title: text(meta.title) } : {}),
      ...(text(meta.createdAt) ? { createdAt: text(meta.createdAt) } : {}),
      ...(cliType ? { cliType } : {}),
      ...(agentType ? { agentType } : {}),
      ...(agentName ? { agentName } : {}),
      messages,
    };
  });
  channel.handle('respondPermission', async (args) => {
    requireWritableWorkspace(state.workspace);
    const meta = state.metaReplica
      ? metaOf(state.metaReplica.flock, `session-${args.sessionId}`)
      : undefined;
    return respondPermission(args, {
      targetMachineId: text(meta?.machineId) || undefined,
      signPermissionIntent,
    });
  });
  channel.handle('controlTurn', async (args) => {
    requireWritableWorkspace(state.workspace);
    const flock = state.metaReplica?.flock;
    const capabilities = flock
      ? machineMeta(flock, args.machineId).protocolCapabilities
      : undefined;
    const supportsOperationInbox =
      !!capabilities &&
      typeof capabilities === 'object' &&
      Number((capabilities as Record<string, unknown>).operationInbox) >= 1;
    return controlTurn(args, {
      queueHost: queueHost(args.sessionId),
      supportsOperationInbox,
      signTurnIntent,
    });
  });
  channel.handle('manageMessageQueue', (wire) => {
    try {
      requireWritableWorkspace(state.workspace);
    } catch (error) {
      const reason =
        error instanceof ContractError ? error.code : 'workspace_read_only';
      return { state: 'rejected' as const, reason };
    }
    if (wire.action !== 'save') {
      return manageMessageQueue(
        wire,
        undefined,
        undefined,
        undefined,
        wire.action === 'send' ? signTurnIntent : undefined,
        queueHost(wire.sessionId),
      );
    }
    if (!state.metaReplica) {
      return { state: 'rejected' as const, reason: 'metadata_not_ready' };
    }
    const room = `session-${wire.sessionId}`;
    const flock = state.metaReplica.flock;
    const meta = sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room], includeRaw: false }),
      flock.get(['e', room]),
    );
    if (!meta) {
      return { state: 'rejected' as const, reason: 'session_not_ready' };
    }
    const sourceWorkspace = state.workspace;
    const source = {
      workspaceId: sourceWorkspace,
      sessionId: wire.sessionId,
      userId: wire.userId,
      cliType: typeof meta.cliType === 'string' ? meta.cliType : undefined,
      agentType:
        typeof meta.agentType === 'string' ? meta.agentType : undefined,
    };
    const expands =
      wire.text.includes('$') ||
      wire.text.includes('@session:') ||
      wire.text.includes('@role:') ||
      wire.text.includes('/shortcut:');
    const saveSignal = AbortSignal.timeout(expands ? 75_000 : 45_000);
    const access = shortcutAccess(
      sourceWorkspace,
      state.userId,
      scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
      AbortSignal.any([saveSignal, AbortSignal.timeout(30000)]),
    );
    return manageMessageQueue(
      {
        ...wire,
        modelId: cleared(wire.modelId),
        reasoningEffort: cleared(wire.reasoningEffort),
        agentRoleId: cleared(wire.agentRoleId),
        machineId:
          typeof meta.machineId === 'string' ? meta.machineId : undefined,
        agentConfigId:
          typeof meta.agentConfigId === 'string'
            ? meta.agentConfigId
            : undefined,
      },
      async (inputText) => {
        const items: MentionItem[] = [];
        const expanded = await expandShortcuts(
          inputText,
          access.list,
          access.read,
          (part) =>
            expandMentions(part, async (category) => {
              const catalog = await getMentions({ ...source, category });
              items.push(...catalog.items);
              return catalog;
            }),
        );
        return { text: expanded, spans: referenceSpans(expanded, items) };
      },
      saveSignal,
      () =>
        state.workspace === sourceWorkspace
          ? state.workspaceReplica
          : undefined,
      signTurnIntent,
      queueHost(wire.sessionId),
    );
  });
  channel.handle('checkTurnQuota', checkTurnQuota);
  channel.handle('editSession', (args) => {
    try {
      requireWritableWorkspace(state.workspace);
    } catch (error) {
      const reason =
        error instanceof ContractError ? error.code : 'workspace_read_only';
      return { state: 'not_sent' as const, reason };
    }
    if (!state.metaReplica || state.unhealthy.size)
      return { state: 'not_sent', reason: 'metadata_not_ready' };
    const room = `session-${args.sessionId}`;
    const flock = state.metaReplica.flock;
    const meta = sessionActionMeta(
      flock.get(['m', room]),
      flock.scan({ prefix: ['m', room], includeRaw: false }),
      flock.get(['e', room]),
    );
    if (!meta) return { state: 'not_sent', reason: 'session_not_ready' };
    const capability = state.machineReplicas
      .get(meta.machineId)
      ?.get(['acpCapability', meta.agentConfigId]) as
      Record<string, any> | undefined;
    return editSession(args, meta, capability, signTurnIntent);
  });
  channel.handle('sendTurn', async (wire) => {
    try {
      requireWritableWorkspace(state.workspace);
    } catch (error) {
      const reason =
        error instanceof ContractError ? error.code : 'workspace_read_only';
      return {
        ...(wire.id ? { id: wire.id } : {}),
        state: 'not_sent' as const,
        reason,
      };
    }
    if (!state.metaReplica)
      return { state: 'not_sent', reason: 'metadata_not_ready' };
    // Resolve a staged target from this machine before binding a Role.
    const flock = state.metaReplica.flock;
    const meta = metaOf(flock, `session-${wire.sessionId}`);
    if (!meta) return { state: 'not_sent', reason: 'session_not_ready' };
    if (wire.switchAgentConfigId) {
      const capabilities = machineMeta(flock, wire.machineId)
        .protocolCapabilities as Record<string, number> | undefined;
      if (
        meta.machineId !== wire.machineId ||
        meta.isArchived === true ||
        !((capabilities?.sessionAgentSwitch ?? 0) >= 1) ||
        !creationOptions(undefined, flock, state.machineReplicas).agents.some(
          (agent) =>
            agent.machineId === wire.machineId &&
            agent.id === wire.switchAgentConfigId &&
            agent.cliType === wire.cliType &&
            agent.agentType === wire.agentType,
        )
      )
        return { state: 'not_sent', reason: 'session_not_ready' };
    }
    const args = {
      ...wire,
      modelId: cleared(wire.modelId),
      reasoningEffort: cleared(wire.reasoningEffort),
      agentRoleId: cleared(wire.agentRoleId),
      agentConfigId: text(meta.agentConfigId) || undefined,
      queueHost: queueHost(wire.sessionId),
      signTurnIntent,
    };
    const sourceWorkspace = state.workspace;
    const source = {
      workspaceId: sourceWorkspace,
      sessionId: args.sessionId,
      userId: args.userId ?? '',
      cliType: args.cliType,
      agentType: args.agentType,
    };
    const wireText = typeof wire.text === 'string' ? wire.text : '';
    const expands =
      wireText.includes('$') ||
      wireText.includes('@session:') ||
      wireText.includes('@role:') ||
      wireText.includes('/shortcut:');
    // Keep internal JS send budget strictly below the host Bridge timeout (90s / 120s).
    const sendSignal = AbortSignal.timeout(expands ? 105_000 : 75_000);
    const access = shortcutAccess(
      sourceWorkspace,
      state.userId,
      scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
      AbortSignal.any([sendSignal, AbortSignal.timeout(30000)]),
    );
    const scoped = () => {
      if (state.workspace !== sourceWorkspace || state.userId !== args.userId)
        throw new Error('workspace_changed');
    };
    return sendTurn(
      args,
      async (text) => {
        const items: MentionItem[] = [];
        const expanded = await expandShortcuts(
          text,
          access.list,
          access.read,
          (part) =>
            expandMentions(part, async (category) => {
              const catalog = await getMentions({ ...source, category });
              items.push(...catalog.items);
              return catalog;
            }),
        );
        return { text: expanded, spans: referenceSpans(expanded, items) };
      },
      async (persisted) => {
        scoped();
        const projectKey = projectMcpKeyFromMeta(meta.project, meta.machineId);
        const ids = await sessionMcpSelection(
          sourceWorkspace,
          scopedWorkspaceGrant(ctx, sourceWorkspace, state.userId),
          persisted,
          AbortSignal.any([
            sendSignal,
            AbortSignal.timeout(state.workspaceReplica ? 8000 : 15000),
          ]),
          () =>
            state.workspace === sourceWorkspace
              ? state.workspaceReplica
              : undefined,
          projectKey,
        );
        scoped();
        return ids;
      },
      sendSignal,
      () =>
        state.workspace === sourceWorkspace
          ? state.workspaceReplica
          : undefined,
    );
  });
}
