import { traceHistory } from './trace-history.ts';
import type {
  PayloadProtectionOpenInput,
  PayloadProtectionProvider,
  PayloadProtectionSealInput,
  PayloadProtectionSealResult,
} from '@loro-dev/streams-crdt';
import {
  createRoostHistoryReplica,
  encryptedRoostReplicaDbName,
  readSessionHistoryMetadata,
  roostReplicaDbName,
  type RoostDirectoryPage,
  type RoostHistoryReplica,
  type RoostHistorySyncState,
  type RoostStreamsTransportAccess,
  type RoostTurn,
  type RoostUserTurnLookupResult,
} from './upstream-roost.js';
import { ContractError } from './channel.ts';
import { streamsRoutes } from './streams-routes.ts';
import type { E2eeSessionController } from './e2ee-session.ts';
import { createRoostPayloadProtectionProvider } from './e2ee-transport.ts';
import {
  streamsWebSocketEnabled,
  workspaceSocketPoolKey,
} from './live-read.ts';
import {
  createSealedIndexedDbStorage,
  deleteEncryptedRoostDatabase,
  drainPendingEncryptedRoostDeletions,
  forgetRememberedEncryptedRoostDatabase,
  listRememberedEncryptedRoostDatabases,
  rememberEncryptedRoostDatabase,
  type RoostStorageKeyHandle,
} from './sealed-roost-storage.ts';
import { resolveStreamsBucketId } from './streams-bucket.ts';

export { drainPendingEncryptedRoostDeletions };

declare const LODY_MOBILE_STORAGE_SUFFIX: string;

const ROOST_DEVICE_SEED_KEY_PREFIX = 'lody:roost-device-identity-v1:';
const HEX_64 = /^[0-9a-f]{64}$/;
const DEFAULT_PAGE_SIZE = 40;
const MAX_RESTORE_ANCHOR_PAGES = 25;
const STREAM_COALESCE_MS = 120;
const MAX_TRACKED_CHANGED_IDS = DEFAULT_PAGE_SIZE;
const MAX_TRACKED_METADATA_IDS = 64;

export type RoostWindow = {
  cursor: string | null;
  hasMore: boolean;
  turns: readonly RoostTurn[];
};

export type MobileRoostGrant = (() => Promise<
  RoostStreamsTransportAccess & { encrypted?: boolean }
>) & {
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
  encrypted?: boolean;
  e2eeSession?: E2eeSessionController;
  workspaceReadOnly?: boolean;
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
  workspaceReadOnly?: boolean;
  onSyncCheckpoint?: (checkpoint: string) => void;
  onForceDispose?: () => void;
  onTerminalError?: (error: ContractError) => void;
};

type SharedReplicaEntry = {
  replica: RoostHistoryReplica;
  holders: Set<ReplicaHolder>;
  suspended: boolean;
  resumeWaiters: Set<() => void>;
  encryptedTracker?: EncryptedReplicaTracker;
  terminalError?: ContractError;
};

const TERMINAL_REPLICA_ERROR_CODES = new Set([
  'e2ee_storage_corrupt',
  'e2ee_storage_delete_pending',
  'e2ee_mode_mismatch',
  'e2ee_downgrade_refused',
  'e2ee_content_bucket_unavailable',
  'e2ee_replica_db_name_required',
  'e2ee_workspace_locked',
  'e2ee_device_revoked',
  'e2ee_member_removed',
  'e2ee_member_revoked',
  'e2ee_credential_revoked',
  'e2ee_upgrade_required',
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

function classifyTerminalReplicaError(
  error: unknown,
): ContractError | undefined {
  if (error instanceof ContractError) {
    return TERMINAL_REPLICA_ERROR_CODES.has(error.code) ? error : undefined;
  }
  if (error && typeof error === 'object' && 'code' in error) {
    const code = String((error as { code?: unknown }).code ?? '');
    if (TERMINAL_REPLICA_ERROR_CODES.has(code)) {
      const detail = error instanceof Error ? error.message : undefined;
      return new ContractError(code, false, detail);
    }
  }
  if (
    error instanceof Error &&
    TERMINAL_REPLICA_ERROR_CODES.has(error.message)
  ) {
    return new ContractError(error.message, false);
  }
  return undefined;
}

function wrapProviderForTerminalErrors(
  provider: PayloadProtectionProvider,
  onTerminalError: (error: ContractError) => void,
): PayloadProtectionProvider {
  return {
    maxSealOverheadBytes: provider.maxSealOverheadBytes,
    seal: async (
      input: PayloadProtectionSealInput,
    ): Promise<PayloadProtectionSealResult> => {
      try {
        return await provider.seal(input);
      } catch (error) {
        const terminal = classifyTerminalReplicaError(error);
        if (terminal) onTerminalError(terminal);
        throw error;
      }
    },
    open: async (input: PayloadProtectionOpenInput): Promise<Uint8Array> => {
      try {
        return await provider.open(input);
      } catch (error) {
        const terminal = classifyTerminalReplicaError(error);
        if (terminal) onTerminalError(terminal);
        throw error;
      }
    },
  };
}

type EncryptedReplicaTracker = {
  readonly workspaceId: string;
  readonly dbName: string;
  readonly replica: RoostHistoryReplica;
  readonly sharedKey?: string;
  readonly sharedEntry?: SharedReplicaEntry;
  readonly holders: Set<ReplicaHolder>;
  revokedOrDisposed: boolean;
  closePromise?: Promise<void>;
  zeroKey: () => void;
};

const sharedReplicas = new Map<string, SharedReplicaEntry>();
const replicaEntries = new WeakMap<RoostHistoryReplica, SharedReplicaEntry>();
const encryptedReplicasByWorkspace = new Map<
  string,
  Set<EncryptedReplicaTracker>
>();
const knownEncryptedDbsByWorkspace = new Map<string, Set<string>>();
const observedE2eeSessions = new WeakSet<E2eeSessionController>();

function lockedErrorCodeFor(
  session: E2eeSessionController,
  workspaceId: string,
): string {
  const status = session.getStatus(workspaceId).state;
  if (status === 'revoked') return 'e2ee_device_revoked';
  if (status === 'upgrade_required') return 'e2ee_upgrade_required';
  return 'e2ee_workspace_locked';
}

function assertWorkspaceUnlocked(
  session: E2eeSessionController,
  workspaceId: string,
): void {
  if (session.getStatus(workspaceId).state !== 'unlocked') {
    throw new ContractError(lockedErrorCodeFor(session, workspaceId), false);
  }
}

function observeE2eeSessionOnce(session: E2eeSessionController): void {
  if (observedE2eeSessions.has(session)) return;
  observedE2eeSessions.add(session);
  session.onStateChange((event) => {
    if (event.state !== 'unlocked') {
      void disposeEncryptedRoostReplicasForWorkspace(event.workspaceId, {
        deleteDatabase: event.state === 'revoked',
      });
    }
  });
  session.onWorkspaceDeleted((workspaceId) => {
    void disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
      deleteDatabase: true,
    });
  });
  session.onWorkspaceDeactivated((workspaceId) => {
    void disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
      deleteDatabase: false,
    });
  });
}

function trackEncryptedReplica(tracker: EncryptedReplicaTracker): void {
  let trackers = encryptedReplicasByWorkspace.get(tracker.workspaceId);
  if (!trackers) {
    trackers = new Set();
    encryptedReplicasByWorkspace.set(tracker.workspaceId, trackers);
  }
  trackers.add(tracker);

  let dbs = knownEncryptedDbsByWorkspace.get(tracker.workspaceId);
  if (!dbs) {
    dbs = new Set();
    knownEncryptedDbsByWorkspace.set(tracker.workspaceId, dbs);
  }
  dbs.add(tracker.dbName);
  rememberEncryptedRoostDatabase(tracker.workspaceId, tracker.dbName);
}

function untrackEncryptedReplica(tracker: EncryptedReplicaTracker): void {
  const trackers = encryptedReplicasByWorkspace.get(tracker.workspaceId);
  if (!trackers) return;
  trackers.delete(tracker);
  if (trackers.size === 0) {
    encryptedReplicasByWorkspace.delete(tracker.workspaceId);
  }
}

function startTrackedClose(
  tracker: EncryptedReplicaTracker,
  zeroImmediately: boolean,
): Promise<void> {
  tracker.revokedOrDisposed = true;
  if (zeroImmediately) {
    tracker.zeroKey();
  }
  if (!tracker.closePromise) {
    tracker.closePromise = tracker.replica
      .close()
      .catch(() => undefined)
      .finally(() => {
        tracker.zeroKey();
        untrackEncryptedReplica(tracker);
      });
  }
  return tracker.closePromise;
}

export async function disposeEncryptedRoostReplicasForWorkspace(
  workspaceId: string,
  options?: { readonly deleteDatabase?: boolean },
): Promise<void> {
  if (!workspaceId) return;
  const trackers = [...(encryptedReplicasByWorkspace.get(workspaceId) ?? [])];
  const dbNames = new Set<string>(
    knownEncryptedDbsByWorkspace.get(workspaceId) ?? [],
  );
  for (const remembered of listRememberedEncryptedRoostDatabases(workspaceId)) {
    dbNames.add(remembered);
  }

  const closes: Promise<void>[] = [];
  for (const tracker of trackers) {
    dbNames.add(tracker.dbName);
    tracker.zeroKey();
    tracker.revokedOrDisposed = true;
    if (
      tracker.sharedKey &&
      tracker.sharedEntry &&
      sharedReplicas.get(tracker.sharedKey) === tracker.sharedEntry
    ) {
      sharedReplicas.delete(tracker.sharedKey);
    }
    if (tracker.sharedEntry) {
      wakeSharedReplicaEntry(tracker.sharedEntry);
    }
    const activeHolders = [...tracker.holders];
    tracker.holders.clear();
    for (const holder of activeHolders) {
      try {
        holder.onForceDispose?.();
      } catch {
        // Holder cleanup isolation
      }
    }
    closes.push(startTrackedClose(tracker, true));
  }

  await Promise.allSettled(closes);

  if (options?.deleteDatabase) {
    for (const dbName of dbNames) {
      const deleted = await deleteEncryptedRoostDatabase(dbName);
      if (deleted) {
        knownEncryptedDbsByWorkspace.get(workspaceId)?.delete(dbName);
        forgetRememberedEncryptedRoostDatabase(workspaceId, dbName);
      }
    }
    if (knownEncryptedDbsByWorkspace.get(workspaceId)?.size === 0) {
      knownEncryptedDbsByWorkspace.delete(workspaceId);
    }
  }
}

function wakeSharedReplicaEntry(entry: SharedReplicaEntry): void {
  entry.suspended = false;
  for (const resolve of [...entry.resumeWaiters]) {
    entry.resumeWaiters.delete(resolve);
    resolve();
  }
}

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
        if (entry.encryptedTracker) {
          void startTrackedClose(entry.encryptedTracker, false);
        } else {
          entry.replica.dispose();
        }
      }
    },
  };
}

function buildTransportResolver(
  getActiveGrant: () => MobileRoostGrant | undefined,
  isAllowed: () => boolean,
  onTerminalError: (error: ContractError) => void,
  encryptedConfig?: {
    readonly workspaceId: string;
    readonly e2eeSession: E2eeSessionController;
    readonly onBucketResolved: (bucketId: string) => void;
  },
) {
  return async (opts?: {
    readonly forceRefresh?: boolean;
    readonly previousToken?: string;
    readonly signal?: AbortSignal;
  }): Promise<RoostStreamsTransportAccess> => {
    try {
      opts?.signal?.throwIfAborted();
      if (!isAllowed()) throw new Error('workspace_changed');
      if (encryptedConfig) {
        assertWorkspaceUnlocked(
          encryptedConfig.e2eeSession,
          encryptedConfig.workspaceId,
        );
      }
      const getGrant = getActiveGrant();
      if (!getGrant) throw new Error('workspace_changed');
      if (opts?.forceRefresh || opts?.previousToken) {
        getGrant.invalidate?.(opts.previousToken);
      }
      const grant = await getGrant();
      opts?.signal?.throwIfAborted();
      if (!isAllowed()) throw new Error('workspace_changed');

      if (encryptedConfig) {
        assertWorkspaceUnlocked(
          encryptedConfig.e2eeSession,
          encryptedConfig.workspaceId,
        );
        if (grant.encrypted !== true) {
          throw new ContractError(
            'e2ee_mode_mismatch',
            false,
            'Encrypted Roost replica received a plaintext stream grant',
          );
        }
        let resolvedBucketId: string;
        try {
          resolvedBucketId = resolveStreamsBucketId(grant, true);
        } catch {
          throw new ContractError(
            'e2ee_content_bucket_unavailable',
            false,
            'Encrypted Roost stream requires a scoped non-default bucket',
          );
        }
        encryptedConfig.onBucketResolved(resolvedBucketId);
        return {
          token: grant.token,
          gatewayBaseUrl: grant.gatewayBaseUrl,
          ...(grant.shardHostSuffix
            ? { shardHostSuffix: grant.shardHostSuffix }
            : {}),
          bucketId: resolvedBucketId,
        };
      }

      if (grant.encrypted) {
        throw new ContractError(
          'e2ee_mode_mismatch',
          false,
          'Plaintext Roost replica received an encrypted stream grant',
        );
      }
      const resolvedBucketId = grant.bucketId;
      return {
        token: grant.token,
        gatewayBaseUrl: grant.gatewayBaseUrl,
        ...(grant.shardHostSuffix
          ? { shardHostSuffix: grant.shardHostSuffix }
          : {}),
        ...(resolvedBucketId ? { bucketId: resolvedBucketId } : {}),
      };
    } catch (error) {
      const terminal = classifyTerminalReplicaError(error);
      if (terminal) {
        onTerminalError(terminal);
        throw terminal;
      }
      throw error;
    }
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

function resolveMode(options: MobileRoostReplicaOptions): boolean {
  const sessionEncrypted =
    options.e2eeSession?.isWorkspaceEncrypted(options.workspaceId) ?? false;
  if (options.encrypted === false && sessionEncrypted) {
    throw new ContractError(
      'e2ee_downgrade_refused',
      false,
      'Encrypted workspace cannot open plaintext Roost replica',
    );
  }
  return Boolean(options.encrypted || sessionEncrypted);
}

function acquireMobileRoostReplicaInternal(
  options: MobileRoostReplicaOptions,
  callbacks?: {
    readonly onForceDispose?: () => void;
    readonly onTerminalError?: (error: ContractError) => void;
  },
): {
  replica: RoostHistoryReplica;
  release: () => void;
  getTerminalError: () => ContractError | undefined;
} {
  traceHistory('acquire', options.sessionId);
  const isEncrypted = resolveMode(options);
  const scopedAccount = options.accountId
    ? roostStorageAccount(options.accountId)
    : options.accountId;
  const checkAllowed = () =>
    !options.signal.aborted && (options.isCurrent?.() ?? true);
  const holder: ReplicaHolder = {
    checkAllowed,
    getGrant: options.getGrant,
    workspaceReadOnly: options.workspaceReadOnly,
    onSyncCheckpoint: options.onSyncCheckpoint,
    onForceDispose: callbacks?.onForceDispose,
    onTerminalError: callbacks?.onTerminalError,
  };
  const shareable = !options.dbName && !options.fetch && !options.deviceSeed;
  const wsEnabled = options.webSocketEnabled ?? streamsWebSocketEnabled;

  if (!isEncrypted) {
    const key = `plain:${scopedAccount ?? 'local'}:${options.workspaceId}:${options.sessionId}`;
    if (shareable) {
      const existing = sharedReplicas.get(key);
      if (existing) {
        if (
          existing.replica.syncStatus().phase === 'refused' ||
          existing.terminalError
        ) {
          sharedReplicas.delete(key);
        } else {
          if (existing.suspended) wakeSharedReplicaEntry(existing);
          return {
            ...attachSharedHolder(key, existing, holder),
            getTerminalError: () => existing.terminalError,
          };
        }
      }
    }

    const holders = new Set<ReplicaHolder>([holder]);
    let terminalError: ContractError | undefined;
    let sharedEntry: SharedReplicaEntry | undefined;
    let replicaRef: RoostHistoryReplica | undefined;
    const latchTerminalError = (error: ContractError) => {
      if (terminalError) return;
      terminalError = error;
      if (sharedEntry) {
        sharedEntry.terminalError = error;
        if (sharedReplicas.get(key) === sharedEntry) {
          sharedReplicas.delete(key);
        }
        wakeSharedReplicaEntry(sharedEntry);
      }
      replicaRef?.dispose();
      for (const activeHolder of [...holders]) {
        try {
          activeHolder.onTerminalError?.(error);
        } catch {
          // Holder callback isolation
        }
      }
    };
    const isAnyAllowed = () =>
      !terminalError && [...holders].some((h) => h.checkAllowed());
    const getActiveGrant = () => {
      const list = [...holders];
      for (let i = list.length - 1; i >= 0; i -= 1) {
        if (list[i].checkAllowed()) return list[i].getGrant;
      }
      return undefined;
    };
    const isAnyReadOnly = () => {
      const active = [...holders].filter((h) => h.checkAllowed());
      if (active.length === 0) return false;
      return active.some((h) => h.workspaceReadOnly === true);
    };
    const replica = createRoostHistoryReplica({
      accountId: scopedAccount,
      workspaceId: options.workspaceId,
      sessionId: options.sessionId,
      resolveStreamsTransport: buildTransportResolver(
        getActiveGrant,
        isAnyAllowed,
        latchTerminalError,
      ),
      canWrite: () => !terminalError && !isAnyReadOnly(),
      isSyncAllowed: isAnyAllowed,
      webSocketEnabled: wsEnabled,
      webSocketFactory: streamsRoutes.webSocketFactory,
      wsAuthPoolKey: wsEnabled
        ? workspaceSocketPoolKey(
            options.workspaceId,
            options.accountId ?? undefined,
          )
        : undefined,
      ...(options.fetch ? { fetch: options.fetch } : {}),
      ...(options.dbName ? { dbName: options.dbName } : {}),
      deviceSeed:
        options.deviceSeed ?? mobileRoostDeviceSeed(options.accountId),
      disableWebLocks: true,
      onSyncState: ({ checkpoint }) => {
        traceHistory('checkpoint', options.sessionId);
        for (const activeHolder of holders) {
          if (!activeHolder.onSyncCheckpoint) continue;
          try {
            activeHolder.onSyncCheckpoint(checkpoint);
          } catch {}
        }
      },
    });
    replicaRef = replica;

    if (!shareable) {
      let released = false;
      return {
        replica,
        release: () => {
          if (released) return;
          released = true;
          holders.delete(holder);
          replica.dispose();
        },
        getTerminalError: () => terminalError,
      };
    }

    sharedEntry = {
      replica,
      holders,
      suspended: false,
      resumeWaiters: new Set(),
      ...(terminalError ? { terminalError } : {}),
    };
    if (!terminalError) {
      sharedReplicas.set(key, sharedEntry);
    }
    replicaEntries.set(replica, sharedEntry);
    return {
      ...attachSharedHolder(key, sharedEntry, holder),
      getTerminalError: () => sharedEntry?.terminalError ?? terminalError,
    };
  }

  const e2eeSession = options.e2eeSession;
  if (!e2eeSession) {
    throw new ContractError(
      'e2ee_workspace_locked',
      false,
      'Encrypted Roost replica requires an unlocked E2EE session',
    );
  }
  observeE2eeSessionOnce(e2eeSession);
  const scope = e2eeSession.getRoostWorkspaceScope(options.workspaceId);
  if (!scope) {
    throw new ContractError(
      lockedErrorCodeFor(e2eeSession, options.workspaceId),
      false,
    );
  }

  const plaintextDbName = roostReplicaDbName(
    scopedAccount,
    options.workspaceId,
  );
  const defaultEncryptedDbName = encryptedRoostReplicaDbName(
    `${scopedAccount ?? 'local'}:${options.workspaceId}:${scope.genesisHash}:${scope.deviceId.toLowerCase()}`,
  );
  const dbName = options.dbName
    ? options.dbName.trim()
    : defaultEncryptedDbName;
  if (dbName.length === 0 || dbName === plaintextDbName) {
    throw new ContractError(
      'e2ee_replica_db_name_required',
      false,
      'Encrypted Roost replica requires an isolated database name distinct from plaintext storage',
    );
  }

  const key = `e2ee:${scopedAccount ?? 'local'}:${options.workspaceId}:${scope.genesisHash}:${scope.deviceId.toLowerCase()}:${options.sessionId}`;
  if (shareable) {
    const existing = sharedReplicas.get(key);
    if (existing) {
      if (
        existing.replica.syncStatus().phase === 'refused' ||
        existing.encryptedTracker?.revokedOrDisposed ||
        existing.terminalError
      ) {
        sharedReplicas.delete(key);
      } else {
        if (existing.suspended) wakeSharedReplicaEntry(existing);
        return {
          ...attachSharedHolder(key, existing, holder),
          getTerminalError: () => existing.terminalError,
        };
      }
    }
  }

  const baseProvider = createRoostPayloadProtectionProvider(
    e2eeSession,
    options.workspaceId,
    options.sessionId,
  );
  const storageKey = scope.deriveStorageKey(dbName);
  let keyZeroed = false;
  const zeroKey = () => {
    keyZeroed = true;
    storageKey.fill(0);
  };
  const keyHandle: RoostStorageKeyHandle = {
    isUnlocked: () => {
      if (keyZeroed) return false;
      const liveScope = e2eeSession.getRoostWorkspaceScope(options.workspaceId);
      return (
        liveScope !== undefined &&
        liveScope.genesisHash === scope.genesisHash &&
        liveScope.deviceId.toLowerCase() === scope.deviceId.toLowerCase()
      );
    },
    getKey: () => (keyZeroed ? undefined : storageKey),
  };

  const holders = new Set<ReplicaHolder>([holder]);
  let terminalError: ContractError | undefined;
  let trackerRef: EncryptedReplicaTracker | undefined;
  let sharedEntry: SharedReplicaEntry | undefined;
  const latchTerminalError = (error: ContractError) => {
    if (terminalError) return;
    terminalError = error;
    zeroKey();
    if (sharedEntry) {
      sharedEntry.terminalError = error;
      if (sharedReplicas.get(key) === sharedEntry) {
        sharedReplicas.delete(key);
      }
      wakeSharedReplicaEntry(sharedEntry);
    }
    if (trackerRef) {
      void startTrackedClose(trackerRef, true);
    }
    for (const activeHolder of [...holders]) {
      try {
        activeHolder.onTerminalError?.(error);
      } catch {
        // Holder callback isolation
      }
    }
  };
  const provider = wrapProviderForTerminalErrors(
    baseProvider,
    latchTerminalError,
  );
  const isAnyAllowed = () =>
    !keyZeroed && !terminalError && [...holders].some((h) => h.checkAllowed());
  const getActiveGrant = () => {
    const list = [...holders];
    for (let i = list.length - 1; i >= 0; i -= 1) {
      if (list[i].checkAllowed()) return list[i].getGrant;
    }
    return undefined;
  };
  const isAnyReadOnly = () => {
    const active = [...holders].filter((h) => h.checkAllowed());
    if (active.length === 0) return true;
    return active.some((h) => h.workspaceReadOnly === true);
  };

  let resolvedEncryptedBucketId: string | undefined;
  let replica: RoostHistoryReplica;
  try {
    replica = createRoostHistoryReplica({
      accountId: scopedAccount,
      workspaceId: options.workspaceId,
      sessionId: options.sessionId,
      dbName,
      resolveBucketId: () => resolvedEncryptedBucketId,
      resolveStreamsTransport: buildTransportResolver(
        getActiveGrant,
        isAnyAllowed,
        latchTerminalError,
        {
          workspaceId: options.workspaceId,
          e2eeSession,
          onBucketResolved: (bucketId) => {
            resolvedEncryptedBucketId = bucketId;
          },
        },
      ),
      e2ee: {
        provider,
        readPolicy: 'encrypted-only',
        writePolicy: 'encrypt',
        onTerminalProtectionError: (reason) => {
          latchTerminalError(new ContractError(reason, false));
        },
      },
      canWrite: () =>
        !keyZeroed &&
        !terminalError &&
        !isAnyReadOnly() &&
        e2eeSession.canWriteWorkspace(options.workspaceId),
      isSyncAllowed: () => isAnyAllowed() && keyHandle.isUnlocked(),
      openStorage: (name) =>
        createSealedIndexedDbStorage(name, keyHandle, {
          onTerminalError: latchTerminalError,
        }),
      webSocketEnabled: wsEnabled,
      webSocketFactory: streamsRoutes.webSocketFactory,
      wsAuthPoolKey: wsEnabled
        ? `e2ee:${workspaceSocketPoolKey(options.workspaceId, options.accountId ?? undefined)}`
        : undefined,
      ...(options.fetch ? { fetch: options.fetch } : {}),
      deviceSeed:
        options.deviceSeed ?? mobileRoostDeviceSeed(options.accountId),
      disableWebLocks: true,
      onSyncState: ({ checkpoint }) => {
        traceHistory('checkpoint', options.sessionId);
        for (const activeHolder of holders) {
          if (!activeHolder.onSyncCheckpoint) continue;
          try {
            activeHolder.onSyncCheckpoint(checkpoint);
          } catch {}
        }
      },
    });
  } catch (error) {
    zeroKey();
    throw error;
  }

  if (shareable) {
    sharedEntry = {
      replica,
      holders,
      suspended: false,
      resumeWaiters: new Set(),
      ...(terminalError ? { terminalError } : {}),
    };
  }
  const tracker: EncryptedReplicaTracker = {
    workspaceId: options.workspaceId,
    dbName,
    replica,
    ...(shareable ? { sharedKey: key, sharedEntry } : {}),
    holders,
    revokedOrDisposed: Boolean(terminalError),
    zeroKey,
  };
  trackerRef = tracker;
  if (sharedEntry) {
    sharedEntry.encryptedTracker = tracker;
  }
  trackEncryptedReplica(tracker);
  if (terminalError) {
    void startTrackedClose(tracker, true);
  }

  if (!sharedEntry) {
    let released = false;
    return {
      replica,
      release: () => {
        if (released) return;
        released = true;
        holders.delete(holder);
        void startTrackedClose(tracker, false);
      },
      getTerminalError: () => terminalError,
    };
  }

  if (!terminalError) {
    sharedReplicas.set(key, sharedEntry);
  }
  replicaEntries.set(replica, sharedEntry);
  return {
    ...attachSharedHolder(key, sharedEntry, holder),
    getTerminalError: () => sharedEntry?.terminalError ?? terminalError,
  };
}

export function acquireMobileRoostReplica(options: MobileRoostReplicaOptions): {
  replica: RoostHistoryReplica;
  release: () => void;
} {
  traceHistory('acquire_prefetch', options.sessionId);
  const { replica, release } = acquireMobileRoostReplicaInternal(options);
  return { replica, release };
}

/** Capture a complete Roost session history snapshot via the shared mobile replica. */
export async function readMobileRoostSnapshot(
  options: MobileRoostReplicaOptions,
): Promise<RoostTurn[]> {
  options.signal.throwIfAborted();
  const isEncrypted = resolveMode(options);
  if (isEncrypted) {
    if (!options.e2eeSession) {
      throw new ContractError(
        'e2ee_workspace_locked',
        false,
        'Encrypted Roost snapshot requires an unlocked E2EE session',
      );
    }
    assertWorkspaceUnlocked(options.e2eeSession, options.workspaceId);
  }
  traceHistory('share', options.sessionId);
  const initialGrant = await options.getGrant();
  options.signal.throwIfAborted();
  if (isEncrypted) {
    if (initialGrant.encrypted !== true) {
      throw new ContractError(
        'e2ee_mode_mismatch',
        false,
        'Encrypted Roost snapshot received a plaintext stream grant',
      );
    }
    try {
      resolveStreamsBucketId(initialGrant, true);
    } catch {
      throw new ContractError(
        'e2ee_content_bucket_unavailable',
        false,
        'Encrypted Roost stream requires a scoped non-default bucket',
      );
    }
  } else if (initialGrant.encrypted) {
    throw new ContractError(
      'e2ee_mode_mismatch',
      false,
      'Plaintext Roost snapshot received an encrypted stream grant',
    );
  }
  const { replica, release, getTerminalError } =
    acquireMobileRoostReplicaInternal(options);
  try {
    options.signal.throwIfAborted();
    return await raceAbort(replica.readPublishedSnapshot(), options.signal);
  } catch (error) {
    const terminal = getTerminalError();
    if (terminal) throw terminal;
    throw error;
  } finally {
    release();
  }
}

export async function suspendAllMobileRoostReplicas(): Promise<void> {
  await Promise.allSettled(
    [...sharedReplicas.values()].map((entry) => {
      entry.suspended = true;
      return entry.replica.suspendSync();
    }),
  );
}

type RoostBatchTurnReader = {
  readTurns?: (
    ids: readonly string[],
  ) => Promise<readonly { readonly state: string; readonly turn?: unknown }[]>;
};

type ChangeTracker = {
  needsStructure: boolean;
  ids: Set<string>;
};

function recordTrackedChange(
  tracker: ChangeTracker,
  change: unknown,
  maxIds: number,
): void {
  if (tracker.needsStructure) return;
  if (!change || typeof change !== 'object') {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  const value = change as { kind?: unknown; ids?: unknown };
  if (
    value.kind !== 'changed' ||
    !Array.isArray(value.ids) ||
    value.ids.length === 0
  ) {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  for (const id of value.ids) {
    if (typeof id !== 'string' || !id) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
    tracker.ids.add(id);
    if (tracker.ids.size > maxIds) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
  }
}

function restoreTrackedChanges(
  tracker: ChangeTracker,
  prevNeedsStructure: boolean,
  prevIds: readonly string[],
  maxIds: number,
): void {
  if (prevNeedsStructure) {
    tracker.needsStructure = true;
    tracker.ids.clear();
    return;
  }
  if (tracker.needsStructure) return;
  for (const id of prevIds) {
    tracker.ids.add(id);
    if (tracker.ids.size > maxIds) {
      tracker.needsStructure = true;
      tracker.ids.clear();
      return;
    }
  }
}

/** Observe a Roost 0.5.0 bidirectional Streams replica in the mobile transcript window format. */
export function createUpstreamRoostHistory(options: MobileRoostReplicaOptions) {
  traceHistory('reader', options.sessionId);
  let forceCleanup: (() => void) | undefined;
  let onTerminal: ((error: ContractError) => void) | undefined;
  const { replica, release, getTerminalError } =
    acquireMobileRoostReplicaInternal(options, {
      onForceDispose: () => {
        forceCleanup?.();
      },
      onTerminalError: (error) => {
        onTerminal?.(error);
      },
    });
  const sharedEntry = replicaEntries.get(replica);
  let generation = 0;
  let consumed = 0;
  const windowChanges: ChangeTracker = {
    needsStructure: false,
    ids: new Set(),
  };
  const metadataChanges: ChangeTracker = {
    needsStructure: false,
    ids: new Set(),
  };
  let lastChangeDeliveredAt = 0;
  let notify: (() => void) | undefined;
  let cancelWait: (() => void) | undefined;
  const resumeWaiterRefs = new Set<() => void>();
  let disposed = false;
  let terminalError: ContractError | undefined = getTerminalError();

  const activeTerminalError = (): ContractError | undefined =>
    terminalError ?? getTerminalError();

  const withTerminalPropagation = async <T>(
    work: () => Promise<T>,
  ): Promise<T> => {
    const existing = activeTerminalError();
    if (existing) throw existing;
    try {
      return await work();
    } catch (error) {
      const latched = activeTerminalError();
      if (latched) throw latched;
      throw error;
    }
  };

  const emitSync = () => {
    if (disposed || options.signal.aborted) return;
    const latched = activeTerminalError();
    if (latched) {
      options.onHistorySync?.({
        source: 'streams',
        phase: 'refused',
      });
      return;
    }
    const sync = replica.syncStatus();
    options.onHistorySync?.({
      source: 'streams',
      phase: sync.phase,
      ...(sync.httpStatus !== undefined ? { httpStatus: sync.httpStatus } : {}),
      ...(sync.writeBlocked ? { writeBlocked: true } : {}),
    });
  };
  onTerminal = (error: ContractError) => {
    if (!terminalError) {
      terminalError = error;
    }
    if (!disposed && !options.signal.aborted) {
      options.onHistorySync?.({
        source: 'streams',
        phase: 'refused',
      });
    }
    notify?.();
    cancelWait?.();
    for (const wakeWaiter of [...resumeWaiterRefs]) {
      wakeWaiter();
    }
  };
  const unwatchStatus = replica.watchSyncStatus(emitSync);
  emitSync();

  const observation = replica.history.observe((change) => {
    recordTrackedChange(windowChanges, change, MAX_TRACKED_CHANGED_IDS);
    recordTrackedChange(metadataChanges, change, MAX_TRACKED_METADATA_IDS);
    generation += 1;
    notify?.();
  });
  void observation.initial.catch(() => {});
  void observation.initialPage?.catch(() => {});
  let initial: Promise<RoostDirectoryPage> | undefined =
    observation.initialPage;

  const waitWhileSuspended = async (): Promise<void> => {
    if (!sharedEntry?.suspended) return;
    options.signal.throwIfAborted();
    if (disposed) throw new Error('Roost history reader disposed');
    await new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        sharedEntry.resumeWaiters.delete(onResume);
        resumeWaiterRefs.delete(onResume);
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const onResume = () => {
        options.signal.removeEventListener('abort', onAbort);
        sharedEntry.resumeWaiters.delete(onResume);
        resumeWaiterRefs.delete(onResume);
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      sharedEntry.resumeWaiters.add(onResume);
      resumeWaiterRefs.add(onResume);
      options.signal.addEventListener('abort', onAbort, { once: true });
    });
    options.signal.throwIfAborted();
  };

  const readTurnsByIds = async (
    turnIds: readonly string[],
  ): Promise<RoostTurn[]> => {
    if (turnIds.length === 0) return [];
    const batchReader = (replica.history as unknown as RoostBatchTurnReader)
      .readTurns;
    const reads = batchReader
      ? await batchReader(turnIds)
      : await Promise.all(turnIds.map((id) => replica.history.readTurn(id)));
    options.signal.throwIfAborted();
    if (reads.length !== turnIds.length) {
      throw new Error('history_turn_unavailable');
    }
    return reads.map((read) => {
      if (
        read.state !== 'ready' ||
        !read.turn ||
        typeof read.turn !== 'object'
      ) {
        throw new Error('history_turn_unavailable');
      }
      return read.turn as RoostTurn;
    });
  };

  const pageWindow = async (page: RoostDirectoryPage): Promise<RoostWindow> => {
    const turnIds = page.rows.map((row) => {
      if (row.state !== 'ready' || !row.turnId) {
        throw new Error('history_turn_unavailable');
      }
      return row.turnId;
    });
    const turns = await readTurnsByIds(turnIds);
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
    cancelWait?.();
    for (const wakeWaiter of [...resumeWaiterRefs]) {
      wakeWaiter();
    }
  };
  forceCleanup = cleanup;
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

  const readLatestWindow = async (): Promise<RoostWindow> => {
    await waitWhileSuspended();
    const pending = initial;
    initial = undefined;
    let page: RoostDirectoryPage;
    let started: number;
    let prevNeedsStructure: boolean;
    let prevIds: string[];
    if (pending) {
      page = await pending;
      // observation.initialPage includes tail-join's initial import; snapshot
      // generation and pending changes after it resolves so its own structure
      // notification does not trigger an immediate duplicate page read.
      started = generation;
      prevNeedsStructure = windowChanges.needsStructure;
      prevIds = [...windowChanges.ids];
      windowChanges.needsStructure = false;
      windowChanges.ids.clear();
    } else {
      started = generation;
      prevNeedsStructure = windowChanges.needsStructure;
      prevIds = [...windowChanges.ids];
      windowChanges.needsStructure = false;
      windowChanges.ids.clear();
      try {
        page = await replica.history.readLatestDirectoryPage(DEFAULT_PAGE_SIZE);
      } catch (error) {
        restoreTrackedChanges(
          windowChanges,
          prevNeedsStructure,
          prevIds,
          MAX_TRACKED_CHANGED_IDS,
        );
        throw error;
      }
    }
    try {
      const window = await pageWindow(page);
      consumed = started;
      return window;
    } catch (error) {
      restoreTrackedChanges(
        windowChanges,
        prevNeedsStructure,
        prevIds,
        MAX_TRACKED_CHANGED_IDS,
      );
      throw error;
    }
  };

  const waitForNextSignal = (): Promise<void> =>
    new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        if (notify === onNotify) notify = undefined;
        if (cancelWait === onNotify) cancelWait = undefined;
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const onNotify = () => {
        options.signal.removeEventListener('abort', onAbort);
        if (notify === onNotify) notify = undefined;
        if (cancelWait === onNotify) cancelWait = undefined;
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      notify = onNotify;
      cancelWait = onNotify;
      options.signal.addEventListener('abort', onAbort, { once: true });
    });

  const waitCoalesceDelay = (delayMs: number): Promise<void> =>
    new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        clearTimeout(timer);
        if (cancelWait === finish) cancelWait = undefined;
        reject(options.signal.reason ?? new Error('aborted'));
      };
      const finish = () => {
        clearTimeout(timer);
        options.signal.removeEventListener('abort', onAbort);
        if (cancelWait === finish) cancelWait = undefined;
        if (options.signal.aborted) {
          reject(options.signal.reason ?? new Error('aborted'));
          return;
        }
        if (disposed) {
          reject(new Error('Roost history reader disposed'));
          return;
        }
        resolve();
      };
      const timer = setTimeout(finish, delayMs);
      cancelWait = finish;
      options.signal.addEventListener('abort', onAbort, { once: true });
    });

  return {
    replica,
    syncStatus: () => replica.syncStatus(),
    wake() {
      traceHistory('wake', options.sessionId);
      if (sharedEntry) wakeSharedReplicaEntry(sharedEntry);
      if (!disposed) replica.refresh();
    },
    reload() {
      lastChangeDeliveredAt = 0;
      windowChanges.needsStructure = true;
      windowChanges.ids.clear();
      metadataChanges.needsStructure = true;
      metadataChanges.ids.clear();
      generation += 1;
      notify?.();
    },
    consumeMetadataRefresh(
      metadata: readonly Record<string, unknown>[] | undefined,
      windowTurns?: readonly RoostTurn[],
    ): 'none' | 'patch' | 'full' {
      const needsStructure = metadataChanges.needsStructure;
      const ids = [...metadataChanges.ids];
      metadataChanges.needsStructure = false;
      metadataChanges.ids.clear();
      if (!metadata) return 'full';
      const windowFirstId = windowTurns?.[0]?.id;
      const canPatchFromWindow =
        windowFirstId !== undefined &&
        metadata.some((row) => row.id === windowFirstId);
      if (needsStructure) {
        return canPatchFromWindow ? 'patch' : 'full';
      }
      if (ids.length === 0) return 'none';
      const roles = new Map(metadata.map((row) => [row.id, row.role]));
      const windowIds = new Set((windowTurns ?? []).map((turn) => turn.id));
      let needsPatch = false;
      for (const id of ids) {
        if (roles.has(id) && roles.get(id) !== 'user') continue;
        if (!windowIds.has(id)) return 'full';
        needsPatch = true;
      }
      if (!needsPatch) return 'none';
      return canPatchFromWindow ? 'patch' : 'full';
    },
    metadataChanged(metadata: readonly Record<string, unknown>[] | undefined) {
      return this.consumeMetadataRefresh(metadata) !== 'none';
    },
    async metadata() {
      traceHistory('metadata', options.sessionId);
      return withTerminalPropagation(async () => {
        await waitWhileSuspended();
        return readSessionHistoryMetadata(replica.history);
      });
    },
    latest: () => withTerminalPropagation(() => readLatestWindow()),
    async refreshWindow(currentWindow?: RoostWindow): Promise<RoostWindow> {
      return withTerminalPropagation(async () => {
        await waitWhileSuspended();
        if (
          !currentWindow ||
          windowChanges.needsStructure ||
          windowChanges.ids.size === 0
        ) {
          return readLatestWindow();
        }
        const indexById = new Map<string, number>();
        for (let i = 0; i < currentWindow.turns.length; i += 1) {
          indexById.set(currentWindow.turns[i].id, i);
        }
        const changedIds = [...windowChanges.ids];
        if (!changedIds.every((id) => indexById.has(id))) {
          return readLatestWindow();
        }
        const started = generation;
        windowChanges.ids.clear();
        try {
          const batchReader = (
            replica.history as unknown as RoostBatchTurnReader
          ).readTurns;
          const reads = batchReader
            ? await batchReader(changedIds)
            : await Promise.all(
                changedIds.map((id) => replica.history.readTurn(id)),
              );
          options.signal.throwIfAborted();
          if (reads.length !== changedIds.length) {
            return readLatestWindow();
          }
          const nextTurns = [...currentWindow.turns];
          for (let i = 0; i < changedIds.length; i += 1) {
            const read = reads[i];
            if (
              read.state !== 'ready' ||
              !read.turn ||
              typeof read.turn !== 'object'
            ) {
              // Fall back to a full page read if a turn was superseded or removed.
              return readLatestWindow();
            }
            const turn = read.turn as RoostTurn;
            const idx = indexById.get(changedIds[i]);
            if (idx === undefined || turn.id !== changedIds[i]) {
              return readLatestWindow();
            }
            nextTurns[idx] = turn;
          }
          consumed = started;
          return {
            cursor: currentWindow.cursor,
            hasMore: currentWindow.hasMore,
            turns: nextTurns,
          };
        } catch (error) {
          restoreTrackedChanges(
            windowChanges,
            false,
            changedIds,
            MAX_TRACKED_CHANGED_IDS,
          );
          throw error;
        }
      });
    },
    older: (window: RoostWindow) =>
      withTerminalPropagation(() => older(window)),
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
        current = await withTerminalPropagation(() => older(current));
        pages += 1;
      }
      return current;
    },
    async waitForChange(): Promise<void> {
      options.signal.throwIfAborted();
      const latched = activeTerminalError();
      if (latched) throw latched;
      if (disposed) throw new Error('Roost history reader disposed');
      if (consumed === generation) {
        await waitForNextSignal();
      }
      const afterWait = activeTerminalError();
      if (afterWait) throw afterWait;
      const remaining =
        lastChangeDeliveredAt > 0
          ? STREAM_COALESCE_MS - (Date.now() - lastChangeDeliveredAt)
          : 0;
      if (remaining > 0) {
        await waitCoalesceDelay(remaining);
      }
      const afterDelay = activeTerminalError();
      if (afterDelay) throw afterDelay;
      lastChangeDeliveredAt = Date.now();
    },
    getTerminalError: activeTerminalError,
    readTurn(turnId: string) {
      return withTerminalPropagation(() => replica.history.readTurn(turnId));
    },
    compareTurnOrder(a: string, b: string) {
      return replica.history.compareTurnOrder
        ? replica.history.compareTurnOrder(a, b)
        : Promise.resolve(null);
    },
    readPublishedSnapshot() {
      return withTerminalPropagation(() => replica.readPublishedSnapshot());
    },
    acceptUserTurn(entry: {
      readonly id: string;
      readonly [key: string]: unknown;
    }) {
      return withTerminalPropagation(() => replica.acceptUserTurn(entry));
    },
    lookupUserTurnById(
      turnId: string,
      options?: { indexedOnly?: boolean },
    ): Promise<RoostUserTurnLookupResult> {
      return withTerminalPropagation(() =>
        replica.lookupUserTurnById(turnId, options),
      );
    },
    respondPermission(
      requestId: string,
      outcome: Record<string, unknown>,
      opts?: { readonly turnId?: string },
    ) {
      return withTerminalPropagation(() =>
        replica.respondPermission(requestId, outcome, opts),
      );
    },
    writeNoticeState(
      turnId: string,
      nextEntry: Record<string, unknown>,
      suffix: string,
    ) {
      return withTerminalPropagation(() =>
        replica.writeNoticeState(turnId, nextEntry, suffix),
      );
    },
    waitForUploadAck(
      timeoutMs?: number,
      signal?: AbortSignal,
      uploadOptions?: { readonly resumeWriteBlocked?: boolean },
    ) {
      return withTerminalPropagation(() =>
        replica.waitForUploadAck(timeoutMs, signal, uploadOptions),
      );
    },
    dispose: cleanup,
  };
}
