declare const LODY_MOBILE_STORAGE_SUFFIX: string;

export type PrefetchSessionSnapshot = {
  id: string;
  lastMessageAt?: number;
  lastReadAt?: number;
  status?: string;
  archived?: boolean;
  isTabClosed?: boolean;
  pinned?: boolean;
};

export type SessionPrefetchOutcome =
  'synced' | 'skipped' | 'not_found' | 'failed';

export type SessionPrefetchPolicy = {
  candidateWindow: number;
  initialDelayMs: number;
  burstDebounceMs: number;
  batchCooldownMs: number;
  prefetchTimeoutMs: number;
  failedCooldownMs: number;
  runningRePrefetchCooldownMs: number;
};

export const MOBILE_SESSION_PREFETCH_POLICY: SessionPrefetchPolicy = {
  candidateWindow: 10,
  initialDelayMs: 5_000,
  burstDebounceMs: 2_000,
  batchCooldownMs: 20_000,
  prefetchTimeoutMs: 20_000,
  failedCooldownMs: 60_000,
  runningRePrefetchCooldownMs: 10 * 60_000,
};

export type SessionPrefetchHighWaterStore = {
  get(sessionId: string): number | undefined;
  set(sessionId: string, lastMessageAt: number): void;
  delete?(sessionId: string): void;
};

export type SessionPrefetchCrashGuard = {
  markInFlight(sessionId: string): void;
  clearInFlight(sessionId: string): void;
  isQuarantined(sessionId: string, now: number): boolean;
  clearQuarantined(sessionId: string): void;
};

export type SessionPrefetchScheduler = {
  setTimeout(handler: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
};

export type SessionPrefetchCoordinatorDeps = {
  canRun: () => boolean;
  isSessionLive: (sessionId: string) => boolean;
  prefetch: (
    sessionId: string,
    lastMessageAt: number,
    signal: AbortSignal,
  ) => Promise<SessionPrefetchOutcome>;
  highWaterStore?: SessionPrefetchHighWaterStore;
  crashGuard?: SessionPrefetchCrashGuard;
  onOutcome?: (sessionId: string, outcome: SessionPrefetchOutcome) => void;
  policy?: Partial<SessionPrefetchPolicy>;
  clock?: { now(): number };
  scheduler?: SessionPrefetchScheduler;
};

export type SessionPrefetchCoordinator = {
  updateSessions(sessions: readonly PrefetchSessionSnapshot[]): void;
  recordSynced(sessionId: string, lastMessageAt: number | undefined): void;
  cancel(sessionId: string): void;
  refresh(): void;
  stop(): void;
  getState(): {
    inFlight: string | null;
    candidates: string[];
  };
};

const HIGH_WATER_KEY_PREFIX = 'lody:session-prefetch-hwm-v1:';
const HIGH_WATER_MAX_ENTRIES = 128;
const CRASH_GUARD_KEY_PREFIX = 'lody:session-prefetch-guard-v1:';
const CRASH_GUARD_MAX_ENTRIES = 64;
const CRASH_GUARD_DEFAULT_QUARANTINE_MS = 24 * 60 * 60 * 1000;

function prefetchStorageSuffix(): string {
  return typeof LODY_MOBILE_STORAGE_SUFFIX === 'undefined'
    ? ''
    : LODY_MOBILE_STORAGE_SUFFIX;
}

export function sessionPrefetchHighWaterKey(
  accountId: string,
  workspaceId: string,
  suffix = prefetchStorageSuffix(),
): string {
  return `${HIGH_WATER_KEY_PREFIX}${suffix}:${accountId}:${workspaceId}`;
}

export function sessionPrefetchCrashGuardKey(
  accountId: string,
  workspaceId: string,
  suffix = prefetchStorageSuffix(),
): string {
  return `${CRASH_GUARD_KEY_PREFIX}${suffix}:${accountId}:${workspaceId}`;
}

/**
 * Bounded localStorage crash guard for background session prefetch.
 * Persists the currently executing sessionId before starting a prefetch and
 * clears it on normal completion or cancellation. If the WebContent process is
 * terminated mid-prefetch, the next runtime instance quarantines that session
 * from automatic background prefetch until it is synced cleanly or expires.
 */
export function createLocalStoragePrefetchCrashGuard(
  accountId: string,
  workspaceId: string,
  options?: {
    storage?: Pick<Storage, 'getItem' | 'setItem'> | null;
    suffix?: string;
    maxEntries?: number;
    quarantineMs?: number;
    clock?: { now(): number };
  },
): SessionPrefetchCrashGuard {
  const key = sessionPrefetchCrashGuardKey(
    accountId,
    workspaceId,
    options?.suffix,
  );
  const maxEntries = Math.max(
    1,
    options?.maxEntries ?? CRASH_GUARD_MAX_ENTRIES,
  );
  const quarantineMs = Math.max(
    1,
    options?.quarantineMs ?? CRASH_GUARD_DEFAULT_QUARANTINE_MS,
  );
  const clock = options?.clock ?? { now: () => Date.now() };
  let storage: Pick<Storage, 'getItem' | 'setItem'> | null | undefined;
  if (options && 'storage' in options) {
    storage = options.storage;
  } else if (typeof globalThis.localStorage !== 'undefined') {
    storage = globalThis.localStorage;
  } else {
    storage = null;
  }

  let inFlight: string | undefined;
  const quarantined = new Map<string, number>();

  const persist = () => {
    if (!storage) return;
    const now = clock.now();
    for (const [id, expiresAt] of [...quarantined.entries()]) {
      if (expiresAt <= now) quarantined.delete(id);
    }
    if (quarantined.size > maxEntries) {
      const newest = [...quarantined.entries()]
        .sort((left, right) => {
          if (right[1] !== left[1]) return right[1] - left[1];
          return left[0].localeCompare(right[0]);
        })
        .slice(0, maxEntries);
      quarantined.clear();
      for (const [id, expiresAt] of newest) {
        quarantined.set(id, expiresAt);
      }
    }
    try {
      storage.setItem(
        key,
        JSON.stringify({
          ...(inFlight ? { inFlight } : {}),
          quarantined: Object.fromEntries(quarantined),
        }),
      );
    } catch {
      // Quota or privacy-mode write failure must never break sync.
    }
  };

  if (storage) {
    try {
      const raw = storage.getItem(key);
      if (raw) {
        const parsed = JSON.parse(raw) as unknown;
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
          const record = parsed as {
            inFlight?: unknown;
            quarantined?: unknown;
          };
          const now = clock.now();
          if (
            record.quarantined &&
            typeof record.quarantined === 'object' &&
            !Array.isArray(record.quarantined)
          ) {
            for (const [id, expiresAt] of Object.entries(record.quarantined)) {
              if (
                typeof expiresAt === 'number' &&
                Number.isFinite(expiresAt) &&
                expiresAt > now
              ) {
                quarantined.set(id, expiresAt);
              }
            }
          }
          if (
            typeof record.inFlight === 'string' &&
            record.inFlight.length > 0
          ) {
            quarantined.set(record.inFlight, now + quarantineMs);
            persist();
          }
        }
      }
    } catch {
      // Ignore corrupt or unavailable localStorage; prefetch stays functional.
    }
  }

  return {
    markInFlight(sessionId) {
      if (!sessionId) return;
      inFlight = sessionId;
      persist();
    },
    clearInFlight(sessionId) {
      if (inFlight !== sessionId) return;
      inFlight = undefined;
      persist();
    },
    isQuarantined(sessionId, now) {
      const expiresAt = quarantined.get(sessionId);
      if (expiresAt === undefined) return false;
      if (expiresAt <= now) {
        quarantined.delete(sessionId);
        persist();
        return false;
      }
      return true;
    },
    clearQuarantined(sessionId) {
      if (!quarantined.delete(sessionId)) return;
      persist();
    },
  };
}

/**
 * Bounded timestamp-only high-water index persisted in localStorage.
 * Fail-open: storage errors degrade to an in-memory map without affecting sync.
 */
export function createLocalStorageHighWaterStore(
  accountId: string,
  workspaceId: string,
  options?: {
    storage?: Pick<Storage, 'getItem' | 'setItem'> | null;
    suffix?: string;
    maxEntries?: number;
  },
): SessionPrefetchHighWaterStore {
  const key = sessionPrefetchHighWaterKey(
    accountId,
    workspaceId,
    options?.suffix,
  );
  const maxEntries = Math.max(1, options?.maxEntries ?? HIGH_WATER_MAX_ENTRIES);
  let storage: Pick<Storage, 'getItem' | 'setItem'> | null | undefined;
  if (options && 'storage' in options) {
    storage = options.storage;
  } else if (typeof globalThis.localStorage !== 'undefined') {
    storage = globalThis.localStorage;
  } else {
    storage = null;
  }
  const entries = new Map<string, number>();

  if (storage) {
    try {
      const raw = storage.getItem(key);
      if (raw) {
        const parsed = JSON.parse(raw) as unknown;
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
          for (const [id, value] of Object.entries(parsed)) {
            if (
              typeof value === 'number' &&
              Number.isFinite(value) &&
              value > 0
            ) {
              entries.set(id, value);
            }
          }
        }
      }
    } catch {
      // Ignore corrupt or unavailable localStorage; prefetch stays functional.
    }
  }

  const persist = () => {
    if (!storage) return;
    if (entries.size > maxEntries) {
      const newest = [...entries.entries()]
        .sort((left, right) => {
          if (right[1] !== left[1]) return right[1] - left[1];
          return left[0].localeCompare(right[0]);
        })
        .slice(0, maxEntries);
      entries.clear();
      for (const [id, value] of newest) {
        entries.set(id, value);
      }
    }
    try {
      storage.setItem(key, JSON.stringify(Object.fromEntries(entries)));
    } catch {
      // Quota or privacy-mode write failure must never break sync.
    }
  };

  return {
    get(sessionId) {
      return entries.get(sessionId);
    },
    set(sessionId, lastMessageAt) {
      if (!Number.isFinite(lastMessageAt) || lastMessageAt <= 0) return;
      const previous = entries.get(sessionId) ?? 0;
      if (lastMessageAt <= previous) return;
      entries.set(sessionId, lastMessageAt);
      persist();
    },
    delete(sessionId) {
      if (!entries.delete(sessionId)) return;
      persist();
    },
  };
}

export function isSessionUnreadForPrefetch(
  session: PrefetchSessionSnapshot,
): boolean {
  if (
    typeof session.lastMessageAt !== 'number' ||
    !Number.isFinite(session.lastMessageAt) ||
    session.lastMessageAt <= 0
  ) {
    return false;
  }
  if (
    typeof session.lastReadAt !== 'number' ||
    !Number.isFinite(session.lastReadAt)
  ) {
    return true;
  }
  return session.lastMessageAt > session.lastReadAt;
}

function prefetchPriorityOf(session: PrefetchSessionSnapshot): number {
  const unread = isSessionUnreadForPrefetch(session);
  const running = session.status === 'running';
  const pinnedBoost = session.pinned ? 50 : 0;
  if (unread && !running) {
    return 200 + pinnedBoost;
  }
  if (unread && running) {
    return 120 + pinnedBoost;
  }
  if (running) {
    return 20 + pinnedBoost;
  }
  return pinnedBoost;
}

export function comparePrefetchCandidates(
  left: PrefetchSessionSnapshot,
  right: PrefetchSessionSnapshot,
): number {
  const priorityDelta = prefetchPriorityOf(right) - prefetchPriorityOf(left);
  if (priorityDelta !== 0) return priorityDelta;
  const activityDelta = (right.lastMessageAt ?? 0) - (left.lastMessageAt ?? 0);
  if (activityDelta !== 0) return activityDelta;
  return left.id.localeCompare(right.id);
}

/**
 * Serial, unread-first background session prefetch coordinator for mobile cloud-runtime.
 *
 * Keeps at most one one-shot catch-up in flight, yields immediately to foreground
 * session opens and background suspension, and deduplicates already-covered activity
 * via a timestamp-only high-water index.
 */
export function createSessionPrefetchCoordinator(
  deps: SessionPrefetchCoordinatorDeps,
): SessionPrefetchCoordinator {
  const policy: SessionPrefetchPolicy = {
    ...MOBILE_SESSION_PREFETCH_POLICY,
    ...deps.policy,
  };
  const clock = deps.clock ?? { now: () => Date.now() };
  const scheduler: SessionPrefetchScheduler = deps.scheduler ?? {
    setTimeout: (handler, ms) => setTimeout(handler, ms),
    clearTimeout: (handle) =>
      clearTimeout(handle as ReturnType<typeof setTimeout>),
  };

  let stopped = false;
  let seeded = false;
  let paused = false;
  let previousRows: readonly PrefetchSessionSnapshot[] = [];
  let latestSessions = new Map<string, PrefetchSessionSnapshot>();
  let ranked: PrefetchSessionSnapshot[] | undefined;
  const syncedThrough = new Map<string, number>();
  const lastSyncedAt = new Map<string, number>();
  const startedAt = clock.now();
  const notFoundActivity = new Map<string, number>();
  const skippedActivity = new Map<string, number>();
  const retryAfter = new Map<string, number>();
  let nextBatchAllowedAt = 0;
  let drainTimer: unknown | undefined;
  let drainTimerDueAt = 0;

  let activeRun:
    | {
        sessionId: string;
        lastMessageAt: number;
        controller: AbortController;
        timeoutHandle: unknown | undefined;
        cancelled: boolean;
        timedOut: boolean;
      }
    | undefined;

  const getSyncedThrough = (sessionId: string): number | undefined => {
    const inMemory = syncedThrough.get(sessionId);
    let persisted: number | undefined;
    try {
      persisted = deps.highWaterStore?.get(sessionId);
    } catch {
      persisted = undefined;
    }
    if (inMemory === undefined) return persisted;
    if (persisted === undefined) return inMemory;
    return Math.max(inMemory, persisted);
  };

  const clearDrainTimer = () => {
    if (drainTimer !== undefined) {
      scheduler.clearTimeout(drainTimer);
      drainTimer = undefined;
      drainTimerDueAt = 0;
    }
  };

  const abortActiveRun = () => {
    if (!activeRun) return;
    activeRun.cancelled = true;
    try {
      deps.crashGuard?.clearInFlight(activeRun.sessionId);
    } catch {
      // Crash guard persistence is best-effort.
    }
    if (activeRun.timeoutHandle !== undefined) {
      scheduler.clearTimeout(activeRun.timeoutHandle);
      activeRun.timeoutHandle = undefined;
    }
    activeRun.controller.abort('cancelled');
  };

  const computeWindowCandidates = (): PrefetchSessionSnapshot[] => {
    if (ranked) return ranked;
    const eligible: PrefetchSessionSnapshot[] = [];
    const limit = policy.candidateWindow;
    if (limit <= 0) return [];
    for (const session of latestSessions.values()) {
      if (session.archived || session.isTabClosed) continue;
      if (
        typeof session.lastMessageAt !== 'number' ||
        !Number.isFinite(session.lastMessageAt) ||
        session.lastMessageAt <= 0
      ) {
        continue;
      }
      // Keep the stable top window, not a sorted copy of the entire catalog.
      if (
        eligible.length === limit &&
        comparePrefetchCandidates(session, eligible[limit - 1]!) >= 0
      )
        continue;
      let i = eligible.length;
      while (i && comparePrefetchCandidates(session, eligible[i - 1]!) < 0) i--;
      eligible.splice(i, 0, session);
      if (eligible.length > limit) eligible.pop();
    }
    ranked = eligible;
    return eligible;
  };

  const selectNextCandidate = (
    now: number,
  ): {
    candidate?: PrefetchSessionSnapshot;
    earliestRetryAt?: number;
  } => {
    const windowCandidates = computeWindowCandidates();
    let earliestRetryAt: number | undefined;
    for (const session of windowCandidates) {
      const activity = session.lastMessageAt!;
      if (deps.isSessionLive(session.id)) continue;
      if (activeRun?.sessionId === session.id) continue;
      if (deps.crashGuard?.isQuarantined(session.id, now)) continue;
      const covered = getSyncedThrough(session.id);
      if (covered !== undefined && covered >= activity) continue;
      if (
        session.status === 'running' &&
        covered !== undefined &&
        policy.runningRePrefetchCooldownMs > 0
      ) {
        const baseline = lastSyncedAt.get(session.id) ?? startedAt;
        const cooldownUntil = baseline + policy.runningRePrefetchCooldownMs;
        if (cooldownUntil > now) {
          if (
            earliestRetryAt === undefined ||
            cooldownUntil < earliestRetryAt
          ) {
            earliestRetryAt = cooldownUntil;
          }
          continue;
        }
      }
      if (notFoundActivity.get(session.id) === activity) continue;
      if (skippedActivity.get(session.id) === activity) continue;
      const retryAt = retryAfter.get(session.id);
      if (retryAt !== undefined && retryAt > now) {
        if (earliestRetryAt === undefined || retryAt < earliestRetryAt) {
          earliestRetryAt = retryAt;
        }
        continue;
      }
      return { candidate: session };
    }
    return { earliestRetryAt };
  };

  const scheduleDrain = (delayMs: number) => {
    if (stopped || activeRun || !deps.canRun()) return;
    const boundedDelay = Math.max(0, delayMs);
    const dueAt = clock.now() + boundedDelay;
    if (drainTimer !== undefined) {
      if (drainTimerDueAt <= dueAt) return;
      clearDrainTimer();
    }
    drainTimerDueAt = dueAt;
    drainTimer = scheduler.setTimeout(() => {
      drainTimer = undefined;
      drainTimerDueAt = 0;
      drain();
    }, boundedDelay);
  };

  const drain = () => {
    if (stopped || activeRun) return;
    if (!deps.canRun()) {
      clearDrainTimer();
      return;
    }
    const now = clock.now();
    if (nextBatchAllowedAt > now) {
      scheduleDrain(nextBatchAllowedAt - now);
      return;
    }
    const { candidate, earliestRetryAt } = selectNextCandidate(now);
    if (!candidate) {
      if (earliestRetryAt !== undefined && earliestRetryAt > now) {
        scheduleDrain(earliestRetryAt - now);
      }
      return;
    }

    const sessionId = candidate.id;
    const lastMessageAt = candidate.lastMessageAt!;
    const controller = new AbortController();
    const run = {
      sessionId,
      lastMessageAt,
      controller,
      timeoutHandle: undefined as unknown | undefined,
      cancelled: false,
      timedOut: false,
    };
    activeRun = run;

    if (policy.prefetchTimeoutMs > 0) {
      run.timeoutHandle = scheduler.setTimeout(() => {
        run.timeoutHandle = undefined;
        if (activeRun !== run || run.cancelled) return;
        run.timedOut = true;
        controller.abort('timeout');
      }, policy.prefetchTimeoutMs);
    }

    try {
      deps.crashGuard?.markInFlight(sessionId);
    } catch {
      // Crash guard persistence is best-effort.
    }

    void Promise.resolve()
      .then(() => deps.prefetch(sessionId, lastMessageAt, controller.signal))
      .catch((): SessionPrefetchOutcome => 'failed')
      .then((rawOutcome) => {
        try {
          deps.crashGuard?.clearInFlight(sessionId);
        } catch {
          // Crash guard persistence is best-effort.
        }
        if (run.timeoutHandle !== undefined) {
          scheduler.clearTimeout(run.timeoutHandle);
          run.timeoutHandle = undefined;
        }
        if (activeRun === run) {
          activeRun = undefined;
        }
        if (stopped) return;

        const outcome: SessionPrefetchOutcome = run.timedOut
          ? 'failed'
          : rawOutcome;

        if (run.cancelled && !run.timedOut) {
          if (deps.canRun()) {
            scheduleDrain(0);
          }
          return;
        }

        const finishedAt = clock.now();
        if (outcome === 'synced') {
          const previous = getSyncedThrough(sessionId) ?? 0;
          const next = Math.max(previous, lastMessageAt);
          syncedThrough.set(sessionId, next);
          lastSyncedAt.set(sessionId, finishedAt);
          notFoundActivity.delete(sessionId);
          retryAfter.delete(sessionId);
          try {
            deps.highWaterStore?.set(sessionId, next);
          } catch {
            // High-water persistence is best-effort.
          }
          nextBatchAllowedAt = finishedAt + policy.batchCooldownMs;
          deps.onOutcome?.(sessionId, outcome);
        } else if (outcome === 'not_found') {
          notFoundActivity.set(sessionId, lastMessageAt);
          retryAfter.delete(sessionId);
          nextBatchAllowedAt = finishedAt + policy.batchCooldownMs;
          deps.onOutcome?.(sessionId, outcome);
        } else if (outcome === 'failed') {
          retryAfter.set(sessionId, finishedAt + policy.failedCooldownMs);
          nextBatchAllowedAt = finishedAt + policy.batchCooldownMs;
          deps.onOutcome?.(sessionId, outcome);
        } else {
          skippedActivity.set(sessionId, lastMessageAt);
          deps.onOutcome?.(sessionId, outcome);
        }

        if (deps.canRun()) {
          const waitMs =
            outcome === 'skipped'
              ? 0
              : Math.max(0, nextBatchAllowedAt - clock.now());
          scheduleDrain(waitMs);
        }
      });
  };

  return {
    updateSessions(sessions) {
      if (stopped) return;
      // Catalog rows are immutable. Keep map order for tied candidates, and
      // rebuild on membership changes or duplicate ids (last row wins).
      if (previousRows !== sessions) {
        let rebuild =
          previousRows.length !== sessions.length ||
          latestSessions.size !== sessions.length;
        if (!rebuild) {
          for (let i = 0; i < sessions.length; i++) {
            const old = previousRows[i]!;
            const row = sessions[i]!;
            if (old === row) continue;
            if (old.id !== row.id) {
              rebuild = true;
              break;
            }
            latestSessions.set(row.id, row);
            if (
              old.lastMessageAt !== row.lastMessageAt ||
              old.lastReadAt !== row.lastReadAt ||
              old.status !== row.status ||
              old.archived !== row.archived ||
              old.isTabClosed !== row.isTabClosed ||
              old.pinned !== row.pinned
            ) {
              ranked = undefined;
            }
          }
        }
        if (rebuild) {
          latestSessions = new Map();
          for (const row of sessions) latestSessions.set(row.id, row);
          ranked = undefined;
        }
        previousRows = sessions;
      }
      // These sets are usually empty. Check only recorded failures, including
      // completions that raced a removal or a newer activity timestamp.
      for (const recorded of [notFoundActivity, skippedActivity]) {
        for (const [id, at] of recorded) {
          const row = latestSessions.get(id);
          if (
            !row ||
            (row.lastMessageAt !== undefined && row.lastMessageAt > at)
          )
            recorded.delete(id);
        }
      }
      for (const id of retryAfter.keys()) {
        if (!latestSessions.has(id)) retryAfter.delete(id);
      }
      if (!deps.canRun()) {
        paused = true;
        clearDrainTimer();
        abortActiveRun();
        return;
      }
      paused = false;
      const delay = seeded ? policy.burstDebounceMs : policy.initialDelayMs;
      seeded = true;
      scheduleDrain(delay);
    },
    recordSynced(sessionId, lastMessageAt) {
      if (
        stopped ||
        typeof lastMessageAt !== 'number' ||
        !Number.isFinite(lastMessageAt) ||
        lastMessageAt <= 0
      ) {
        return;
      }
      const previous = getSyncedThrough(sessionId) ?? 0;
      const next = Math.max(previous, lastMessageAt);
      syncedThrough.set(sessionId, next);
      lastSyncedAt.set(sessionId, clock.now());
      notFoundActivity.delete(sessionId);
      skippedActivity.delete(sessionId);
      retryAfter.delete(sessionId);
      try {
        deps.highWaterStore?.set(sessionId, next);
        deps.crashGuard?.clearQuarantined(sessionId);
      } catch {
        // High-water persistence is best-effort.
      }
    },
    cancel(sessionId) {
      if (stopped) return;
      if (activeRun?.sessionId === sessionId) {
        abortActiveRun();
      }
    },
    refresh() {
      if (stopped) return;
      if (!deps.canRun()) {
        paused = true;
        clearDrainTimer();
        abortActiveRun();
        return;
      }
      const wasPaused = paused;
      paused = false;
      const remainingCooldown = Math.max(0, nextBatchAllowedAt - clock.now());
      let delayMs = policy.initialDelayMs;
      if (seeded) {
        delayMs = wasPaused
          ? Math.max(remainingCooldown, policy.burstDebounceMs)
          : remainingCooldown;
      }
      scheduleDrain(delayMs);
    },
    stop() {
      if (stopped) return;
      stopped = true;
      clearDrainTimer();
      abortActiveRun();
      previousRows = [];
      latestSessions.clear();
      ranked = undefined;
    },
    getState() {
      const now = clock.now();
      const candidates = computeWindowCandidates()
        .filter((session) => {
          const activity = session.lastMessageAt!;
          if (deps.isSessionLive(session.id)) return false;
          if (deps.crashGuard?.isQuarantined(session.id, now)) return false;
          const covered = getSyncedThrough(session.id);
          if (covered !== undefined && covered >= activity) return false;
          if (
            session.status === 'running' &&
            covered !== undefined &&
            policy.runningRePrefetchCooldownMs > 0
          ) {
            const baseline = lastSyncedAt.get(session.id) ?? startedAt;
            if (baseline + policy.runningRePrefetchCooldownMs > now)
              return false;
          }
          if (notFoundActivity.get(session.id) === activity) return false;
          if (skippedActivity.get(session.id) === activity) return false;
          const retryAt = retryAfter.get(session.id);
          if (retryAt !== undefined && retryAt > now) return false;
          return true;
        })
        .map((session) => session.id);
      return {
        inFlight: activeRun?.sessionId ?? null,
        candidates,
      };
    },
  };
}
