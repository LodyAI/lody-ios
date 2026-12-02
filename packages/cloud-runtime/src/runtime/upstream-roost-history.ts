import {
  createRoostHistoryReplica,
  readSessionHistoryMetadata,
  type RoostDirectoryPage,
  type RoostHistoryReplica,
  type RoostHistorySyncState,
  type RoostStreamsTransportAccess,
  type RoostTurn,
  type RoostUserTurnLookupResult,
} from './upstream-roost.js';
import {
  streamsWebSocketEnabled,
  workspaceSocketPoolKey,
} from './live-read.ts';

declare const LODY_MOBILE_STORAGE_SUFFIX: string;

const ROOST_DEVICE_SEED_KEY_PREFIX = 'lody:roost-device-identity-v1:';
const HEX_64 = /^[0-9a-f]{64}$/;
const DEFAULT_PAGE_SIZE = 40;
const MAX_RESTORE_ANCHOR_PAGES = 25;

export type RoostWindow = {
  cursor: string | null;
  hasMore: boolean;
  turns: readonly RoostTurn[];
};

export type MobileRoostGrant = (() => Promise<RoostStreamsTransportAccess>) & {
  invalidate?: (failedToken?: string) => void;
};

export function roostStorageAccount(accountId: string): string {
  const suffix =
    typeof LODY_MOBILE_STORAGE_SUFFIX === 'undefined'
      ? ''
      : LODY_MOBILE_STORAGE_SUFFIX;
  return suffix ? JSON.stringify([suffix, accountId]) : accountId;
}

const hex = (bytes: Uint8Array): string =>
  Array.from(bytes, (value) => value.toString(16).padStart(2, '0')).join('');

const unhex = (value: string): Uint8Array =>
  Uint8Array.from(value.match(/../g) ?? [], (byte) =>
    Number.parseInt(byte, 16),
  );

const cachedSeeds = new Map<string, Uint8Array>();

export function mobileRoostDeviceSeed(
  accountId: string | null | undefined,
): Uint8Array {
  const scoped = roostStorageAccount(accountId?.trim() || 'local');
  const cached = cachedSeeds.get(scoped);
  if (cached) return cached;
  const key = `${ROOST_DEVICE_SEED_KEY_PREFIX}${scoped}`;
  try {
    const stored = globalThis.localStorage?.getItem(key);
    if (stored && HEX_64.test(stored)) {
      const seed = unhex(stored);
      cachedSeeds.set(scoped, seed);
      return seed;
    }
  } catch {}
  const seed = globalThis.crypto.getRandomValues(new Uint8Array(32));
  try {
    globalThis.localStorage?.setItem(key, hex(seed));
  } catch {}
  cachedSeeds.set(scoped, seed);
  return seed;
}

export function resetMobileRoostDeviceSeedsForTests(): void {
  cachedSeeds.clear();
}

export type MobileRoostReplicaOptions = {
  accountId?: string | null;
  workspaceId: string;
  sessionId: string;
  getGrant: MobileRoostGrant;
  signal: AbortSignal;
  isCurrent?: () => boolean;
  webSocketEnabled?: boolean;
  fetch?: typeof fetch;
  dbName?: string;
  deviceSeed?: Uint8Array;
  onSyncCheckpoint?: (checkpoint: string) => void;
  onHistorySync?: (state: RoostHistorySyncState) => void;
};

type ReplicaHolder = {
  checkAllowed: () => boolean;
  getGrant: MobileRoostGrant;
  onSyncCheckpoint?: (checkpoint: string) => void;
};

type SharedReplicaEntry = {
  replica: RoostHistoryReplica;
  holders: Set<ReplicaHolder>;
};

const sharedReplicas = new Map<string, SharedReplicaEntry>();

function attachSharedHolder(
  key: string,
  entry: SharedReplicaEntry,
  holder: ReplicaHolder,
): { replica: RoostHistoryReplica; release: () => void } {
  entry.holders.add(holder);
  let released = false;
  return {
    replica: entry.replica,
    release: () => {
      if (released) return;
      released = true;
      entry.holders.delete(holder);
      if (entry.holders.size === 0) {
        if (sharedReplicas.get(key) === entry) {
          sharedReplicas.delete(key);
        }
        entry.replica.dispose();
      }
    },
  };
}

function buildTransportResolver(
  getActiveGrant: () => MobileRoostGrant | undefined,
  isAllowed: () => boolean,
) {
  return async (opts?: {
    readonly forceRefresh?: boolean;
    readonly previousToken?: string;
    readonly signal?: AbortSignal;
  }): Promise<RoostStreamsTransportAccess> => {
    opts?.signal?.throwIfAborted();
    if (!isAllowed()) throw new Error('workspace_changed');
    const getGrant = getActiveGrant();
    if (!getGrant) throw new Error('workspace_changed');
    if (opts?.forceRefresh || opts?.previousToken) {
      getGrant.invalidate?.(opts.previousToken);
    }
    const grant = await getGrant();
    opts?.signal?.throwIfAborted();
    if (!isAllowed()) throw new Error('workspace_changed');
    return {
      token: grant.token,
      gatewayBaseUrl: grant.gatewayBaseUrl,
      ...(grant.shardHostSuffix
        ? { shardHostSuffix: grant.shardHostSuffix }
        : {}),
    };
  };
}

function raceAbort<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    promise.catch(() => {});
    return Promise.reject(signal.reason ?? new Error('aborted'));
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      promise.catch(() => {});
      reject(signal.reason ?? new Error('aborted'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        resolve(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        reject(error);
      },
    );
  });
}

export function acquireMobileRoostReplica(options: MobileRoostReplicaOptions): {
  replica: RoostHistoryReplica;
  release: () => void;
} {
  const scopedAccount = options.accountId
    ? roostStorageAccount(options.accountId)
    : options.accountId;
  const checkAllowed = () =>
    !options.signal.aborted && (options.isCurrent?.() ?? true);
  const holder: ReplicaHolder = {
    checkAllowed,
    getGrant: options.getGrant,
    onSyncCheckpoint: options.onSyncCheckpoint,
  };
  const shareable = !options.dbName && !options.fetch && !options.deviceSeed;
  const key = `${scopedAccount ?? 'local'}:${options.workspaceId}:${options.sessionId}`;

  if (shareable) {
    const existing = sharedReplicas.get(key);
    if (existing) {
      if (existing.replica.syncStatus().phase === 'refused') {
        sharedReplicas.delete(key);
      } else {
        return attachSharedHolder(key, existing, holder);
      }
    }
  }

  const holders = new Set<ReplicaHolder>([holder]);
  const isAnyAllowed = () => [...holders].some((h) => h.checkAllowed());
  const getActiveGrant = () => {
    const list = [...holders];
    for (let i = list.length - 1; i >= 0; i -= 1) {
      if (list[i].checkAllowed()) return list[i].getGrant;
    }
    return undefined;
  };
  const wsEnabled = options.webSocketEnabled ?? streamsWebSocketEnabled;
  const replica = createRoostHistoryReplica({
    accountId: scopedAccount,
    workspaceId: options.workspaceId,
    sessionId: options.sessionId,
    resolveStreamsTransport: buildTransportResolver(
      getActiveGrant,
      isAnyAllowed,
    ),
    isSyncAllowed: isAnyAllowed,
    webSocketEnabled: wsEnabled,
    wsAuthPoolKey: wsEnabled
      ? workspaceSocketPoolKey(
          options.workspaceId,
          options.accountId ?? undefined,
        )
      : undefined,
    ...(options.fetch ? { fetch: options.fetch } : {}),
    ...(options.dbName ? { dbName: options.dbName } : {}),
    deviceSeed: options.deviceSeed ?? mobileRoostDeviceSeed(options.accountId),
    disableWebLocks: true,
    onSyncState: ({ checkpoint }) => {
      for (const activeHolder of holders) {
        if (!activeHolder.onSyncCheckpoint) continue;
        try {
          activeHolder.onSyncCheckpoint(checkpoint);
        } catch {}
      }
    },
  });

  if (!shareable) {
    let released = false;
    return {
      replica,
      release: () => {
        if (released) return;
        released = true;
        replica.dispose();
      },
    };
  }

  const entry: SharedReplicaEntry = {
    replica,
    holders,
  };
  sharedReplicas.set(key, entry);
  return attachSharedHolder(key, entry, holder);
}

/** Capture a complete Roost session history snapshot via the shared mobile replica. */
export async function readMobileRoostSnapshot(
  options: MobileRoostReplicaOptions,
): Promise<RoostTurn[]> {
  const { replica, release } = acquireMobileRoostReplica(options);
  try {
    options.signal.throwIfAborted();
    return await raceAbort(replica.readPublishedSnapshot(), options.signal);
  } finally {
    release();
  }
}

export async function suspendAllMobileRoostReplicas(): Promise<void> {
  await Promise.allSettled(
    [...sharedReplicas.values()].map((entry) => entry.replica.suspendSync()),
  );
}

/** Observe a Roost 0.4.0 bidirectional Streams replica in the mobile transcript window format. */
export function createUpstreamRoostHistory(options: MobileRoostReplicaOptions) {
  const { replica, release } = acquireMobileRoostReplica(options);
  let generation = 0;
  let consumed = 0;
  const changes: unknown[] = [];
  let notify: (() => void) | undefined;
  let disposed = false;

  const emitSync = () => {
    if (disposed || options.signal.aborted) return;
    const sync = replica.syncStatus();
    options.onHistorySync?.({
      source: 'streams',
      phase: sync.phase,
      ...(sync.httpStatus !== undefined ? { httpStatus: sync.httpStatus } : {}),
      ...(sync.writeBlocked ? { writeBlocked: true } : {}),
    });
  };
  const unwatchStatus = replica.watchSyncStatus(emitSync);
  emitSync();

  const observation = replica.history.observe((change) => {
    changes.push(change);
    generation += 1;
    notify?.();
  });
  void observation.initial.catch(() => {});
  let initial: Promise<RoostDirectoryPage> | undefined =
    observation.initialPage;

  const pageWindow = async (page: RoostDirectoryPage): Promise<RoostWindow> => {
    const turns = await Promise.all(
      page.rows.map(async (row) => {
        if (row.state !== 'ready' || !row.turnId) {
          throw new Error('history_turn_unavailable');
        }
        const read = await replica.history.readTurn(row.turnId);
        if (
          read.state !== 'ready' ||
          !read.turn ||
          typeof read.turn !== 'object'
        ) {
          throw new Error('history_turn_unavailable');
        }
        return read.turn as RoostTurn;
      }),
    );
    options.signal.throwIfAborted();
    return {
      cursor: page.cursor,
      hasMore: page.hasMoreOlder,
      turns,
    };
  };

  const cleanup = () => {
    if (disposed) return;
    disposed = true;
    unwatchStatus();
    observation.unsubscribe();
    release();
    notify?.();
  };
  if (options.signal.aborted) {
    cleanup();
  } else {
    options.signal.addEventListener('abort', cleanup, { once: true });
  }

  const older = async (window: RoostWindow): Promise<RoostWindow> => {
    if (!window.cursor) return window;
    const page = await pageWindow(
      await replica.history.readOlderDirectoryPage(
        window.cursor,
        DEFAULT_PAGE_SIZE,
      ),
    );
    const existingIds = new Set(window.turns.map((turn) => turn.id));
    const prepended = page.turns.filter((turn) => !existingIds.has(turn.id));
    return {
      cursor: page.cursor,
      hasMore: page.hasMore,
      turns: [...prepended, ...window.turns],
    };
  };

  return {
    replica,
    syncStatus: () => replica.syncStatus(),
    wake() {
      if (!disposed) replica.refresh();
    },
    reload() {
      generation += 1;
      notify?.();
    },
    metadataChanged(metadata: readonly Record<string, unknown>[] | undefined) {
      const seen = changes.splice(0);
      if (!metadata) return true;
      const roles = new Map(metadata.map((row) => [row.id, row.role]));
      return seen.some((change) => {
        if (!change || typeof change !== 'object') return true;
        const value = change as { kind?: unknown; ids?: unknown };
        return (
          value.kind !== 'changed' ||
          !Array.isArray(value.ids) ||
          value.ids.some((id) => !roles.has(id) || roles.get(id) === 'user')
        );
      });
    },
    async metadata() {
      return readSessionHistoryMetadata(replica.history);
    },
    async latest(): Promise<RoostWindow> {
      const started = generation;
      const pending = initial;
      initial = undefined;
      const page = pending
        ? await pending
        : await replica.history.readLatestDirectoryPage(DEFAULT_PAGE_SIZE);
      const window = await pageWindow(page);
      consumed = started;
      return window;
    },
    older,
    async restoreToAnchor(
      window: RoostWindow,
      anchorTurnId: string,
      maxPages = MAX_RESTORE_ANCHOR_PAGES,
    ): Promise<RoostWindow> {
      let current = window;
      let pages = 0;
      while (
        current.cursor &&
        pages < maxPages &&
        !current.turns.some((turn) => turn.id === anchorTurnId)
      ) {
        current = await older(current);
        pages += 1;
      }
      return current;
    },
    async waitForChange(): Promise<RoostWindow> {
      if (consumed === generation) {
        await new Promise<void>((resolve) => {
          notify = resolve;
        });
      }
      notify = undefined;
      options.signal.throwIfAborted();
      const started = generation;
      const window = await pageWindow(
        await replica.history.readLatestDirectoryPage(DEFAULT_PAGE_SIZE),
      );
      consumed = started;
      return window;
    },
    readTurn(turnId: string) {
      return replica.history.readTurn(turnId);
    },
    compareTurnOrder(a: string, b: string) {
      return replica.history.compareTurnOrder
        ? replica.history.compareTurnOrder(a, b)
        : Promise.resolve(null);
    },
    readPublishedSnapshot() {
      return replica.readPublishedSnapshot();
    },
    acceptUserTurn(entry: {
      readonly id: string;
      readonly [key: string]: unknown;
    }) {
      return replica.acceptUserTurn(entry);
    },
    lookupUserTurnById(turnId: string): Promise<RoostUserTurnLookupResult> {
      return replica.lookupUserTurnById(turnId);
    },
    respondPermission(
      requestId: string,
      outcome: Record<string, unknown>,
      opts?: { readonly turnId?: string },
    ) {
      return replica.respondPermission(requestId, outcome, opts);
    },
    writeNoticeState(
      turnId: string,
      nextEntry: Record<string, unknown>,
      suffix: string,
    ) {
      return replica.writeNoticeState(turnId, nextEntry, suffix);
    },
    waitForUploadAck(
      timeoutMs?: number,
      signal?: AbortSignal,
      uploadOptions?: { readonly resumeWriteBlocked?: boolean },
    ) {
      return replica.waitForUploadAck(timeoutMs, signal, uploadOptions);
    },
    dispose: cleanup,
  };
}
