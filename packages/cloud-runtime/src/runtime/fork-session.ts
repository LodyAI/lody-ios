type Row = Record<string, any>;
export type ForkDestination = 'shared' | 'new_worktree';
export type ForkRejectReason =
  | 'unsupported_provider'
  | 'archived'
  | 'read_only'
  | 'turn_unavailable'
  | 'not_ready'
  | 'worktree_unavailable'
  | 'worktree_failed';
export type ForkWorktreeAvailability =
  'available' | 'unavailable' | 'probe_local_git';
export type ForkOutcome =
  | { state: 'created' }
  | { state: 'confirmation_required'; reason: 'source_worktree_dirty' }
  | { state: 'rejected'; reason?: ForkRejectReason }
  | { state: 'unknown' };

/** Classify why a turn cannot be natively forked, or `null` when eligible. */
export function forkTurnRejectReason(
  history: Row[] | undefined,
  meta: Row | undefined,
  capability: Row | undefined,
  id: string,
  options?: { readOnly?: boolean; machineReady?: boolean },
): ForkRejectReason | null {
  if (!meta || !history) return 'not_ready';
  if (options?.readOnly) return 'read_only';
  if (meta.isArchived) return 'archived';
  if (!meta.machineId || !meta.agentConfigId) return 'unsupported_provider';
  if (options?.machineReady === false) return 'not_ready';
  if (capability?.provenance !== 'runtime' || capability.sessionFork !== true)
    return 'unsupported_provider';
  const validTurn = history.some(
    (turn) =>
      turn.id === id &&
      turn.role === 'assistant' &&
      turn.finished === true &&
      typeof turn.acpTurnId === 'string' &&
      turn.acpTurnId.length > 0,
  );
  return validTurn ? null : 'turn_unavailable';
}

/**
 * Determine whether a session can fork into a new Git worktree (Web
 * `useSessionForkCapabilities.canForkSessionToWorktree` + `getForkWorktreeAvailability`).
 */
export function forkWorktreeAvailability(
  meta: Row | undefined,
  capability: Row | undefined,
  localProject?: Row | undefined,
): ForkWorktreeAvailability {
  if (
    capability?.provenance !== 'runtime' ||
    capability.sessionForkWorktree !== true
  )
    return 'unavailable';
  const project =
    meta?.project &&
    typeof meta.project === 'object' &&
    !Array.isArray(meta.project)
      ? (meta.project as Row)
      : undefined;
  if (!project) return 'unavailable';
  if (project.kind === 'github' || project.kind === 'gitlab')
    return 'available';
  if (project.kind !== 'local') return 'unavailable';
  if (meta?.isWorktree === true || project.useWorktree === true)
    return 'available';
  if (typeof localProject?.git === 'boolean')
    return localProject.git ? 'available' : 'unavailable';
  return typeof project.localProjectId === 'string' &&
    project.localProjectId.length > 0
    ? 'probe_local_git'
    : 'unavailable';
}

/** Map a CLI `SessionForkErrorCode` to a typed mobile `ForkRejectReason`. */
export function mapForkErrorCode(
  code: unknown,
  destination: ForkDestination = 'shared',
): ForkRejectReason | undefined {
  switch (code) {
    case 'SOURCE_SESSION_ARCHIVED':
      return 'archived';
    case 'SOURCE_TURN_NOT_FORKABLE':
    case 'SOURCE_SESSION_BUSY':
      return 'turn_unavailable';
    case 'SOURCE_PROJECT_NOT_WORKTREE_CAPABLE':
    case 'SOURCE_HEAD_UNAVAILABLE':
      return 'worktree_unavailable';
    case 'WORKTREE_CREATE_FAILED':
    case 'WORKTREE_SETUP_FAILED':
      return 'worktree_failed';
    case 'MACHINE_ACCESS_DENIED':
      return 'read_only';
    default:
      return destination === 'new_worktree' ? 'worktree_failed' : undefined;
  }
}

/** Publish uncertainty before transport starts. A lost response must never cause a replay. */
export async function forkOnce(
  attempts: Map<string, ForkOutcome>,
  key: string,
  request: {
    sourceSessionId: string;
    targetSessionId: string;
    targetContext?: {
      kind: 'shared' | 'new-worktree';
      acknowledgeDirtySource?: true;
    };
  },
  send: () => Promise<{ result?: unknown }>,
  options?: {
    destination?: ForkDestination;
    awaitAccepted?: () => Promise<ForkOutcome>;
    awaitCompleted?: () => Promise<void>;
  },
): Promise<ForkOutcome> {
  const previous = attempts.get(key);
  if (previous) return previous;
  attempts.set(key, { state: 'unknown' });
  const destination: ForkDestination =
    options?.destination ??
    (request.targetContext?.kind === 'new-worktree'
      ? 'new_worktree'
      : 'shared');
  try {
    const reply = await send();
    const result = reply.result as Row | undefined;
    if (
      result?.sourceSessionId !== request.sourceSessionId ||
      result?.targetSessionId !== request.targetSessionId
    ) {
      return { state: 'unknown' };
    }
    if (
      result.disposition === 'confirmation-required' &&
      (result.reason === 'SOURCE_WORKTREE_DIRTY' ||
        result.error?.code === 'SOURCE_WORKTREE_DIRTY')
    ) {
      if (request.targetContext?.acknowledgeDirtySource === true) {
        const failed: ForkOutcome = {
          state: 'rejected',
          reason: 'worktree_failed',
        };
        attempts.set(key, failed);
        return failed;
      }
      // CLI created no target doc or recovery marker; allow explicit dirty confirmation.
      attempts.delete(key);
      return {
        state: 'confirmation_required',
        reason: 'source_worktree_dirty',
      };
    }
    if (result.success === true) {
      if (result.disposition === 'accepted' && options?.awaitAccepted) {
        const settled = await options.awaitAccepted();
        attempts.set(key, settled);
        return settled;
      }
      if (options?.awaitCompleted) {
        await options.awaitCompleted();
      }
      const created: ForkOutcome = { state: 'created' };
      attempts.set(key, created);
      return created;
    }
    if (result.success === false) {
      const reason = mapForkErrorCode(result.error?.code, destination);
      const rejected: ForkOutcome = reason
        ? { state: 'rejected', reason }
        : { state: 'rejected' };
      attempts.set(key, rejected);
      return rejected;
    }
    return { state: 'unknown' };
  } catch {
    return { state: 'unknown' };
  }
}

/**
 * Race target-session publication in `:meta` (authoritative success) against a
 * terminal `forkOperation.state === 'failed'` receipt on `:s:<target>` and a
 * bounded deadline. Cancels every watcher as soon as one outcome settles.
 */
export async function settleWorktreeFork(options: {
  hasTargetMeta: () => boolean;
  observeMeta: (onChange: () => void) => () => void;
  watchFailure?: (signal: AbortSignal) => Promise<ForkRejectReason | undefined>;
  onTargetReady?: () => void;
  signal: AbortSignal;
}): Promise<ForkOutcome> {
  if (options.hasTargetMeta()) {
    options.onTargetReady?.();
    return { state: 'created' };
  }
  if (options.signal.aborted) return { state: 'unknown' };
  const watcher = new AbortController();
  return new Promise<ForkOutcome>((resolve) => {
    let settled = false;
    let unobserve: (() => void) | undefined;
    const finish = (outcome: ForkOutcome) => {
      if (settled) return;
      settled = true;
      if (!watcher.signal.aborted) watcher.abort();
      unobserve?.();
      options.signal.removeEventListener('abort', onAbort);
      resolve(outcome);
    };
    const onAbort = () => finish({ state: 'unknown' });
    const checkMeta = () => {
      if (options.signal.aborted) {
        finish({ state: 'unknown' });
        return;
      }
      if (options.hasTargetMeta()) {
        options.onTargetReady?.();
        finish({ state: 'created' });
      }
    };
    options.signal.addEventListener('abort', onAbort, { once: true });
    unobserve = options.observeMeta(checkMeta);
    checkMeta();
    if (settled || !options.watchFailure) return;
    void options.watchFailure(watcher.signal).then(
      (reason) => {
        if (reason) finish({ state: 'rejected', reason });
      },
      () => {},
    );
  });
}

/** Metadata may be one legacy object or newer per-field Flock rows. */
export function sessionActionMeta(
  base: unknown,
  rows: { key: readonly unknown[]; value?: unknown }[],
  exists: unknown,
): Row | undefined {
  if (exists === false || (!base && !rows.length)) return undefined;
  const value: Row =
    base && typeof base === 'object' && !Array.isArray(base) ? { ...base } : {};
  for (const row of rows)
    if (row.key.length === 3 && typeof row.key[2] === 'string')
      value[row.key[2]] = row.value;
  return value;
}
