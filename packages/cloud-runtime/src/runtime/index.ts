// First: later modules use Web APIs newer than the oldest supported WebView.
import './platform-fallbacks.ts';
import { withSessionDocTransfers } from './session-doc-transfer.ts';
import { StreamsSyncLog } from './streams-quality.ts';
import { productionRoutes, streamsRoutes } from './streams-routes.ts';
import { sessionQuotaProjection } from '../protocol/session-usage.ts';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { StreamsClient } from '@loro-dev/streams-client';
import { decompress } from 'fzstd';
import type { Project } from '../models/catalog.ts';
import { keepRepos, projectRows } from '../protocol/catalog.ts';
import { mergeAgentQuotas } from '../protocol/agent-usage.ts';
import {
  type MarkDispatch,
  isDelegatedRefusal,
  hasSyncingForegroundSession,
  isSessionTracked,
  reservedSessionIds,
  resumeSessions,
  retainedSessionIds,
  setSessionTraceSink,
  setSessionLiveStatusReader,
  setSessionUsageReader,
  setSessionSendObserver,
  setSessionWorkspaceRepo,
  refreshSessionLiveStatus,
  refreshSessionUsage,
} from './session';
import { sessionActionMeta } from './fork-session';
import {
  acquireMobileRoostReplica,
  disposeEncryptedRoostReplicasForWorkspace,
} from './upstream-roost-history';
import {
  machineSupportsE2eeRoostStreams,
  machineSupportsSessionHistoryProtocol,
} from './upstream-roost.js';
import {
  createLocalStorageHighWaterStore,
  createLocalStoragePrefetchCrashGuard,
  createSessionPrefetchCoordinator,
  MOBILE_SESSION_PREFETCH_POLICY,
  type SessionPrefetchCoordinator,
  type SessionPrefetchOutcome,
} from './session-prefetch.ts';
import {
  attemptProvisionMissingMetaStream,
  resolveStreamsBucketId,
} from './streams-bucket.ts';
import { setSettingsWorkspaceRepo } from './settings';
import {
  isStreamNotFoundError,
  isWorkspaceRepoAvailable,
  isWorkspaceRepoStorageError,
  getLoroStreamsShardUrls,
  openWorkspaceRepo,
  workspaceRepoErrorCode,
  WorkspaceRepoStorageError,
  type WorkspaceRepoSession,
} from './workspace-repo.ts';
import {
  extractDiagnosticErrorFields,
  isNonRetryableRepoInternalError,
  isSessionLimitError,
} from './workspace-repo-errors.ts';
import {
  bindMetaClient,
  bumpFlockGeneration,
  flockMutationGeneration,
  lastStagedBeforeGeneration,
  retireMetaPeer,
  stageFlockAppend,
  streamErrorFromResult,
} from './flock-stage.ts';
import { machineRpc } from './machine-rpc';
import { retrySessionRead } from './session-read';
import { MachineRows } from './machine-rows.ts';
import { providerRows } from './provider-settings';
import { encodeFrame } from '../frames';
import {
  catalogImportCheckpoint,
  confirmCatalogTail,
  noteCatalogOffset,
  importCatalogUpdates,
  readCatalogRefresh,
  catalogBootstrapSlots,
} from './catalog-sync';
import { watchMachinePresence } from './machine-presence';
import { watchPromptSuggestions } from './prompt-suggestions';
import {
  applyStatusViewWrites,
  StatusViewProjection,
  conversationOf,
  pinSectionRows,
  planCommand,
  setSessionPatch,
  type StatusViewDirtyReplica,
  WORKSPACE_STREAM,
  type StatusViewSources,
} from './status-view.ts';
import { serverClock } from './server-clock.ts';
import { unknownPresence } from '../models/machines.ts';
import type {
  Grant,
  SessionRuntimeEvent,
  ShareRequestParams,
} from '../contract/methods.ts';
import {
  CatalogPublication,
  SessionCreationOrder,
} from './catalog-publication.ts';
import { ContractError, createChannel } from './channel.ts';
import type {
  MetaObserverBatch,
  RuntimeContext,
  RuntimeState,
} from './handlers/context.ts';
import { registerContent } from './handlers/content.ts';
import { registerDebug } from './handlers/debug.ts';
import { registerLifecycle } from './handlers/lifecycle.ts';
import { registerMentions } from './handlers/mentions.ts';
import { registerProjects } from './handlers/projects.ts';
import { registerSessions } from './handlers/sessions.ts';
import { registerSettings } from './handlers/settings.ts';
import { registerSchedules } from './handlers/schedules.ts';
import { registerProposals } from './handlers/proposals.ts';
import { registerAutomation } from './handlers/automation.ts';
import { registerSharing } from './handlers/sharing.ts';
import { registerStatusView } from './handlers/status-view.ts';
import { registerToday } from './handlers/today.ts';
import { registerE2ee } from './handlers/e2ee.ts';
import { createE2eeMachineSharingController } from './e2ee-machine-sharing.ts';
import { createDeviceNotes } from './e2ee-device-notes.ts';
import { createE2eeManagementController } from './e2ee-management.ts';
import { createRuntimeMemberHandlers } from './e2ee-members.ts';
import { createE2eeOnboardingController } from './e2ee-onboarding.ts';
import { E2eeSessionController, type E2eeHostBridge } from './e2ee-session.ts';
import {
  setE2eeRpcSession,
  sendE2eeMachineRpc,
  resetE2eeRpcState,
  supportsE2eeFeatureMethod,
} from './e2ee-rpc.ts';
import { registerE2eeRpcHandler } from './machine-rpc';
import {
  createCiphertextRepoStorageCall,
  createStreamsPayloadProtectionResolver,
  encryptedWorkspaceNamespace,
  signWorkspaceExecutionIntent,
  streamIdToStreamsRoomIdentity,
  wrapProtectedStreamsClient,
} from './e2ee-transport.ts';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
  streamsWebSocketFor,
} from './live-read.ts';
import {
  installFetchIngressMeter,
  NetworkIngressMeter,
} from './network-ingress.ts';
const host = (globalThis as any).webkit.messageHandlers.dataRuntime;
const send = (message: object) => host.postMessage(message);
const channel = createChannel(
  (envelope) => send({ type: 'envelope', envelope }),
  {
    onDroppedKeys: (method, paths) =>
      channel.emit('diagnostic', {
        stage: `contract_dropped ${paths.join(' ')}`,
        stream: method,
      }),
  },
);
setSessionTraceSink((event) => channel.emit('sessionTrace', event));
const networkIngress = new NetworkIngressMeter();
const streamsOrigins = new Set<string>();
installFetchIngressMeter(networkIngress, streamsOrigins);
const syncLog = new StreamsSyncLog((stream, code) =>
  channel.emit('diagnostic', { stage: 'streams_quality', stream, code }),
);
streamsRoutes.diagnostic = (route, network, signal, ms) =>
  syncLog.add(route, network, signal, ms);
streamsRoutes.flushDiagnostics = () => syncLog.flush();
try {
  // The last route per network lets a cold start skip the startup race wait.
  streamsRoutes.memory = globalThis.localStorage ?? undefined;
} catch {
  // Storage can be unavailable; the cold start then waits for the race.
}
streamsRoutes.report = (route) =>
  channel.emit('diagnostic', { stage: 'streams_route', stream: route });
channel.handle('streamsPath', (path) => {
  streamsRoutes.networkChanged(path);
  return {};
});
globalThis.addEventListener?.('online', () => streamsRoutes.online());
let networkIngressTimer: ReturnType<typeof setInterval> | undefined;
function flushNetworkIngress(minBytesPerBucket = 64 * 1024) {
  for (const item of networkIngress.drain(minBytesPerBucket)) {
    const kb = Math.max(1, Math.round(item.bytes / 1024));
    channel.emit('diagnostic', {
      stage: 'network_ingress',
      stream: item.bucket,
      code: `kb_${kb}`,
    });
  }
}
function updateNetworkIngressTimer(active: boolean) {
  if (networkIngressTimer !== undefined) {
    clearInterval(networkIngressTimer);
    networkIngressTimer = undefined;
  }
  if (active) {
    networkIngressTimer = setInterval(() => {
      flushNetworkIngress(64 * 1024);
    }, 60_000);
  } else {
    flushNetworkIngress(16 * 1024);
  }
}
function emitSession(event: SessionRuntimeEvent) {
  if (event.type === 'session') {
    const { type, ...payload } = event;
    channel.emit(type, payload);
    if (event.synced) {
      const metaSession = catalogs
        .get('meta')
        ?.sessions.find((session) => session.id === event.sessionId);
      if (metaSession?.lastMessageAt !== undefined) {
        sessionPrefetch?.coordinator.recordSynced(
          event.sessionId,
          metaSession.lastMessageAt,
        );
      }
      sessionPrefetch?.coordinator.refresh();
    }
  } else if (event.type === 'sessionCache') {
    const { type, ...payload } = event;
    channel.emit(type, payload);
  } else {
    const { type, ...payload } = event;
    channel.emit(type, payload);
  }
}
const publishSubscriptions = () =>
  channel.emit('sessionSubscriptions', {
    ids: retainedSessionIds(),
    reserved: reservedSessionIds(),
  });
type RuntimeGrant = Grant & {
  bucketId?: string;
  attachmentToken?: string;
  encrypted?: boolean;
  protectStreamsClient?: (
    streamId: string,
    client: StreamsClient,
  ) => StreamsClient;
};
let grant: RuntimeGrant | undefined,
  expiresAt = 0;
let lastRejectedToken: string | undefined;
let grantPending: Promise<RuntimeGrant> | undefined;
function invalidateGrant(failedToken?: string) {
  if (!failedToken || grant?.token === failedToken) {
    lastRejectedToken = failedToken;
    grant = undefined;
    expiresAt = 0;
    if (!failedToken) {
      streamsRoutes.reset();
      streamsOrigins.clear();
      grantPending = undefined;
    }
  }
}
const getGrant = Object.assign(
  async function getGrant(): Promise<RuntimeGrant> {
    if (grant && Date.now() < expiresAt) return grant;
    const workspaceId = state.workspace;
    const isEncrypted =
      state.workspaceMode === 'e2ee' || e2eeSession.currentMode === 'e2ee';
    if (grantPending) return grantPending;
    const accountId = state.userId;
    const pending: Promise<RuntimeGrant> = (
      isEncrypted
        ? e2eeSession
            .fetchContentStreamsToken(workspaceId, lastRejectedToken)
            .then((value): RuntimeGrant => {
              if (grantPending === pending) lastRejectedToken = undefined;
              const bucketId = resolveStreamsBucketId(value, true);
              return {
                token: value.token,
                gatewayBaseUrl: value.gatewayBaseUrl,
                routeCandidates: value.routeCandidates,
                expiresIn: value.expiresIn,
                bucketId,
                encrypted: true,
                protectStreamsClient: (streamId, client) =>
                  wrapProtectedStreamsClient(client, {
                    session: e2eeSession,
                    workspaceId,
                    room: streamIdToStreamsRoomIdentity(workspaceId, streamId),
                  }),
                ...(value.attachmentToken
                  ? { attachmentToken: value.attachmentToken }
                  : {}),
              };
            })
        : channel.request('grant', {})
    )
      .then(async (value) => {
        const current = () =>
          grantPending === pending &&
          state.userId === accountId &&
          state.workspace === workspaceId;
        if (!current()) throw new Error('workspace_changed');
        const expiry = Date.now() + Math.max(1, value.expiresIn - 30) * 1000;
        streamsOrigins.clear();
        const shards = getLoroStreamsShardUrls(
          value.gatewayBaseUrl,
          value.shardHostSuffix,
        );
        for (const endpoint of [
          value.gatewayBaseUrl,
          ...Object.values(shards ?? {}).flat(),
        ]) {
          if (typeof endpoint !== 'string') continue;
          try {
            streamsOrigins.add(new URL(endpoint).origin);
          } catch {
            /* Invalid targets get no diagnostics. */
          }
        }
        const decision = streamsRoutes.configure(
          value.gatewayBaseUrl,
          productionRoutes ? value.routeCandidates : undefined,
          expiry,
          streamsOrigins,
        );
        if (decision) {
          // A slow or blocked probe must not hold up workspace startup.
          await streamsRoutes.waitForStartup(decision);
          if (!current()) throw new Error('workspace_changed');
        }
        grant = value;
        expiresAt = expiry;
        return value;
      })
      .finally(() => {
        if (grantPending === pending) grantPending = undefined;
      });
    grantPending = pending;
    return pending;
  },
  { invalidate: invalidateGrant },
);
const delay = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    if (signal.aborted) {
      reject(new Error('cancelled'));
      return;
    }
    const abort = () => {
      clearTimeout(timer);
      reject(new Error('cancelled'));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', abort);
      resolve();
    }, ms);
    signal.addEventListener('abort', abort, { once: true });
  });
const e2eeBridge: E2eeHostBridge = {
  custody: (params) => channel.request('e2eeCustody', params),
  cloud: (params) => channel.request('e2eeCloud', params),
  passkey: (params) => channel.request('e2eePasskey', params),
  repoStorage: (params) => channel.request('repoStorage', params),
  trace: (stage, milliseconds) =>
    channel.emit('diagnostic', {
      stage: 'e2ee_open',
      stream: stage,
      code: `ms_${Math.round(milliseconds)}`,
    }),
  saveFile: (params) => channel.request('e2eeSaveFile', params),
  emitState: (event) => {
    invalidateGrant();
    channel.emit('e2eeStateChanged', event);
  },
};
const e2eeSession = new E2eeSessionController(e2eeBridge);
e2eeSession.onWorkspaceDeleted((workspaceId) => {
  void disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
    deleteDatabase: true,
  });
});
e2eeSession.onWorkspaceDeactivated((workspaceId) => {
  void disposeEncryptedRoostReplicasForWorkspace(workspaceId);
});
setE2eeRpcSession(e2eeSession);
registerE2eeRpcHandler({
  isWorkspaceEncrypted: (workspaceId) =>
    e2eeSession.isWorkspaceEncrypted(workspaceId),
  supportsMethod: (method) => supportsE2eeFeatureMethod(method),
  send: (options) =>
    sendE2eeMachineRpc({
      session: e2eeSession,
      ...options,
      onTiming: (stage, ms) =>
        channel.emit('diagnostic', {
          stage: `e2ee_rpc_${stage}`,
          stream: 'machine',
          code: `ms_${ms}`,
        }),
    }),
  reset: () => resetE2eeRpcState(),
});
const state: RuntimeState = {
  workspace: '',
  userId: '',
  workspaceReadOnly: false,
  nativeRepoStorage: false,
  workspaceMode: 'plaintext',
  genesisHash: undefined,
  metaReplica: undefined,
  presence: unknownPresence,
  knownProjects: [],
  machineReplicas: new Map(),
  catalogs: new Map(),
  unhealthy: new Set(),
  catchingUp: new Map(),
  workspaceReplica: undefined,
  pinSections: { sections: [], loaded: false },
};
const { machineReplicas, catalogs, unhealthy } = state;
const WORKSPACE_REPO_STORAGE_COOLDOWN_MS = 60_000;
const REPO_ERROR_GRACE_MS = 3_000;
let workspaceRepo: WorkspaceRepoSession | undefined;
let workspaceRepoPending:
  | { key: string; gen: number; promise: Promise<WorkspaceRepoSession> }
  | undefined;
let workspaceRepoGen = 0;
let workspaceRepoCooldownUntil = 0;

function currentWorkspaceRepo(): WorkspaceRepoSession | undefined {
  if (
    workspaceRepo &&
    workspaceRepo.workspaceId === state.workspace &&
    workspaceRepo.accountId === state.userId &&
    !workspaceRepo.destroyed()
  ) {
    return workspaceRepo;
  }
  return undefined;
}

function canUseWorkspaceRepo(): boolean {
  return (
    Date.now() >= workspaceRepoCooldownUntil &&
    isWorkspaceRepoAvailable(state.nativeRepoStorage)
  );
}

function enterWorkspaceRepoCooldown() {
  workspaceRepoCooldownUntil = Date.now() + WORKSPACE_REPO_STORAGE_COOLDOWN_MS;
}

setSettingsWorkspaceRepo(currentWorkspaceRepo, () => state);
setSessionWorkspaceRepo(async (workspaceId, signal) => {
  if (!canUseWorkspaceRepo() || state.workspace !== workspaceId) {
    return undefined;
  }
  const existing = currentWorkspaceRepo();
  if (existing) return existing;
  try {
    const repo = await ensureWorkspaceRepo(
      AbortSignal.any([signal, AbortSignal.timeout(8_000)]),
    );
    return repo.workspaceId === workspaceId && !repo.destroyed()
      ? repo
      : undefined;
  } catch (error) {
    if (isWorkspaceRepoStorageError(error)) {
      enterWorkspaceRepoCooldown();
    }
    return undefined;
  }
});

async function resetWorkspaceRepo() {
  invalidateGrant();
  stopSessionPrefetch();
  workspaceRepoGen += 1;
  workspaceRepoCooldownUntil = 0;
  lastCreationOptionsSignature = '';
  lastMetaProjectedFlock = undefined;
  lastMetaProjectedGeneration = -1;
  metaSessionIndexById.clear();
  machineCatalogVersions.clear();
  pendingMachineApplies.clear();
  creationOrder = new SessionCreationOrder();
  statusProjection = new StatusViewProjection();
  publication.reset();
  lastPublishedAt = 0;
  const existing = workspaceRepo;
  workspaceRepo = undefined;
  workspaceRepoPending = undefined;
  if (existing) await existing.destroy();
}

function reconnectWorkspaceRepo() {
  void currentWorkspaceRepo()?.reconnect();
}

function raceSignal<T>(
  promise: Promise<T>,
  signal: AbortSignal,
  onLateResolve?: (value: T) => void,
): Promise<T> {
  if (signal.aborted) {
    if (onLateResolve) {
      void promise.then(onLateResolve, () => {});
    } else {
      void promise.catch(() => {});
    }
    return Promise.reject(new Error('cancelled'));
  }
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const onAbort = () => {
      settled = true;
      reject(new Error('cancelled'));
    };
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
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

async function ensureWorkspaceRepo(
  signal: AbortSignal,
): Promise<WorkspaceRepoSession> {
  const existing = currentWorkspaceRepo();
  if (existing) return existing;
  const accountId = state.userId;
  const workspaceId = state.workspace;
  const key = `${accountId}:${workspaceId}`;
  const gen = workspaceRepoGen;
  if (
    !workspaceRepoPending ||
    workspaceRepoPending.key !== key ||
    workspaceRepoPending.gen !== gen
  ) {
    const stale = workspaceRepo;
    workspaceRepo = undefined;
    const scopedGrant: typeof getGrant = Object.assign(
      async () => {
        if (
          workspaceRepoGen !== gen ||
          state.workspace !== workspaceId ||
          state.userId !== accountId
        ) {
          throw new Error('workspace_changed');
        }
        return getGrant();
      },
      { invalidate: getGrant.invalidate },
    );
    const promise = (async () => {
      if (stale) await stale.destroy();
      const useNativeStorage = state.nativeRepoStorage;
      const storageBridge = withSessionDocTransfers((params) => {
        if (
          workspaceRepoGen !== gen ||
          state.workspace !== workspaceId ||
          state.userId !== accountId
        ) {
          throw new Error('workspace_changed');
        }
        return channel.request('repoStorage', params);
      });
      let created: WorkspaceRepoSession;
      try {
        created = await openWorkspaceRepo({
          accountId,
          workspaceId,
          getGrant: scopedGrant,
          ...(state.workspaceMode === 'e2ee'
            ? {
                payloadProtectionNamespace: encryptedWorkspaceNamespace(
                  e2eeSession.requireUnlocked(workspaceId).genesisHash,
                ),
                payloadProtection: createStreamsPayloadProtectionResolver(
                  e2eeSession,
                  workspaceId,
                ),
              }
            : {}),
          ...(useNativeStorage
            ? {
                nativeStorage:
                  state.workspaceMode === 'e2ee'
                    ? createCiphertextRepoStorageCall(
                        e2eeSession,
                        workspaceId,
                        storageBridge,
                      )
                    : storageBridge,
              }
            : {}),
        });
      } catch (error) {
        if (isWorkspaceRepoStorageError(error)) {
          const code = workspaceRepoErrorCode(error);
          channel.emit('diagnostic', {
            stage: 'repo_open_failed',
            stream: 'repo',
            code,
            ...extractDiagnosticErrorFields(error, { code }),
          });
        }
        throw error;
      }
      if (
        workspaceRepoGen !== gen ||
        state.workspace !== workspaceId ||
        state.userId !== accountId
      ) {
        await created.destroy();
        throw new Error('workspace_changed');
      }
      workspaceRepo = created;
      channel.emit('diagnostic', {
        stage: 'repo_storage_backend',
        stream: 'repo',
        code: created.storageBackend,
      });
      return created;
    })();
    workspaceRepoPending = { key, gen, promise };
    void promise.finally(() => {
      if (workspaceRepoPending?.promise === promise) {
        workspaceRepoPending = undefined;
      }
    });
  }
  return raceSignal(workspaceRepoPending.promise, signal);
}

function retryAfterOf(error: unknown): number {
  if (!error || typeof error !== 'object') return 0;
  const record = error as { retryAfterMs?: unknown; cause?: unknown };
  if (
    typeof record.retryAfterMs === 'number' &&
    Number.isFinite(record.retryAfterMs) &&
    record.retryAfterMs > 0
  ) {
    return record.retryAfterMs;
  }
  return record.cause ? retryAfterOf(record.cause) : 0;
}

const streamErrorFrom = streamErrorFromResult;

let widgetForeground: AbortController | undefined;
let widgetConversations = false;
let widgetEntries: ReadonlyMap<
  string,
  { status: { type: string }; expiresAt: number }
> = new Map();
let lastWidgetPresence = '';
function publishWidgetPresence() {
  if (
    !foreground ||
    !widgetConversations ||
    state.workspaceMode !== 'plaintext'
  )
    return;
  const sessions = [];
  const rows = catalogs.get('meta')?.sessions;
  const now = Date.now();
  for (const [sessionId, entry] of widgetEntries) {
    const i = metaSessionIndexById.get(sessionId);
    const row = i === undefined ? undefined : rows?.[i];
    if (
      !row ||
      row.id !== sessionId ||
      row.userId !== state.userId ||
      row.archived ||
      sessionId.length > 512 ||
      entry.expiresAt <= now
    )
      continue;
    sessions.push({
      sessionId,
      waiting: entry.status.type === 'requestPermission',
      expiresAt: entry.expiresAt,
    });
    if (sessions.length === 256) break;
  }
  const key = JSON.stringify(sessions);
  if (key === lastWidgetPresence) return;
  lastWidgetPresence = key;
  channel.emit('widgetPresence', { sessions });
}

let stopPresenceWatch: (() => void) | undefined;
let stopPromptSuggestionsWatch: (() => void) | undefined;
function stopPresence() {
  widgetForeground?.abort();
  widgetForeground = undefined;
  widgetConversations = false;
  widgetEntries = new Map();
  lastWidgetPresence = '';
  stopPresenceWatch?.();
  stopPresenceWatch = undefined;
  stopPromptSuggestionsWatch?.();
  stopPromptSuggestionsWatch = undefined;
  state.getLiveSessionPresence = undefined;
  setSessionLiveStatusReader(undefined);
}
function startPresence() {
  stopPresence();
  widgetForeground = new AbortController();
  stopPresenceWatch = watchMachinePresence(
    state.workspace,
    getGrant,
    (value) => {
      state.presence = value;
      channel.emit('machinePresence', value);
    },
    (reader) => {
      state.getLiveSessionPresence = reader;
    },
    (liveReader) => {
      setSessionLiveStatusReader(liveReader);
      refreshSessionLiveStatus();
    },
    (entries) => {
      widgetEntries = entries;
      publishWidgetPresence();
    },
  );
  if (!state.workspace || state.workspaceMode === 'e2ee') {
    channel.emit('promptSuggestions', { suggestions: [] });
    return;
  }
  stopPromptSuggestionsWatch = watchPromptSuggestions(
    state.workspace,
    getGrant,
    (suggestions) => {
      channel.emit('promptSuggestions', { suggestions });
    },
  );
}

/** What the Status view layout and planner read, at the server clock's now. */
function statusSources(): StatusViewSources | undefined {
  const meta = catalogs.get('meta');
  if (!meta) return undefined;
  const machineCatalogs = new Map(
    meta.machineIds.flatMap((id) => {
      const catalog = catalogs.get(id);
      return catalog ? [[id, catalog] as const] : [];
    }),
  );
  return {
    catalog: meta,
    machineCatalogs,
    userId: state.userId,
    workspaceId: state.workspace,
    workspaceMode: state.workspaceMode,
    readOnly: state.workspaceReadOnly,
    sections: state.pinSections.sections,
    sectionsLoaded: state.pinSections.loaded,
    nowMs: serverClock.now(),
  };
}

/**
 * A failed append left a local commit the server never accepted. Drop that
 * replica and bootstrap it again so the commit is neither shown nor replayed.
 * A newer replica (the stream already reconnected) is left alone.
 */
function discardReplica(replica: StatusViewDirtyReplica, flock: Flock) {
  const current =
    replica === 'meta' ? state.metaReplica : state.workspaceReplica;
  if (current?.flock !== flock) return;
  const mode = replica === 'meta' ? 'meta' : WORKSPACE_STREAM;
  watchers.get(mode)?.abort();
  watchers.delete(mode);
  if (replica === 'meta') state.metaReplica = undefined;
  else state.workspaceReplica = undefined;
  channel.emit('diagnostic', { stage: 'replica_discarded', stream: mode });
  watch(mode);
}

/** The Status view plans for the conversation a Tab or side chat belongs to. */
function touchWrites(sessionId: string) {
  const sources = statusSources();
  return sources
    ? planCommand(sources, {
        type: 'touchOnSend',
        sessionId: conversationOf(sources.catalog.sessions, sessionId),
      })
    : [];
}

/** A send outside the dispatch pointer (guide, edit and resend): `touchOnSend` alone. */
async function touchOnSend(sessionId: string) {
  const meta = state.metaReplica;
  if (!meta || state.unhealthy.has('meta')) return;
  const writes = touchWrites(sessionId);
  if (!writes.length) return;
  await applyStatusViewWrites(writes, meta, undefined, (replica) =>
    discardReplica(replica, meta.flock),
  );
  void currentWorkspaceRepo()
    ?.persistMeta()
    .catch(() => {});
  if (state.metaReplica === meta) {
    projectMetaRooms(meta.flock, [`session-${sessionId}`]);
    publish();
  }
}
setSessionSendObserver((sessionId) => {
  void touchOnSend(sessionId).catch(() =>
    channel.emit('diagnostic', {
      stage: 'touch_on_send_failed',
      stream: 'meta',
    }),
  );
});

const markDispatch: MarkDispatch = async (
  sessionId,
  turnId,
  queued = false,
  repair,
) => {
  if (!state.metaReplica) throw new Error('metadata_not_ready');
  const { flock, client } = state.metaReplica;
  await stageFlockAppend(flock, client, (staged) => {
    if (repair) {
      const room = 'session-' + sessionId;
      const meta = sessionActionMeta(
        flock.get(['m', room]),
        flock.scan({ prefix: ['m', room], includeRaw: false }),
        flock.get(['e', room]),
      );
      const operation = meta?.steerOperationLedger?.['steer:' + turnId];
      if (
        state.metaReplica?.flock !== flock ||
        !meta ||
        meta.machineId !== repair.machineId ||
        meta.isArchived ||
        meta.lastMissingHistoryUserMsgId === turnId ||
        meta.missingHistoryUserMsgIds?.[turnId] ||
        (operation !== undefined &&
          !isDelegatedRefusal(operation, turnId, repair.promotionTarget)) ||
        meta.steerTurnStatuses?.[turnId] !== undefined ||
        !repair.eligible(meta.latestUserMsgId)
      )
        throw new Error('steer_recovery_superseded');
    }
    // A sent message brings a Later or Settled conversation back (`touchOnSend`),
    // in the same append as the dispatch pointer.
    for (const write of touchWrites(sessionId))
      if (write.type === 'session') setSessionPatch(staged, write);
    if (queued) {
      const key = ['m', `session-${sessionId}`, 'messageQueueUpdatedAt'];
      const previous = staged.get(key);
      staged.set(
        key,
        Math.max(
          Date.now(),
          typeof previous === 'number' && Number.isFinite(previous)
            ? previous + 1
            : 0,
        ),
      );
    } else {
      staged.set(['m', `session-${sessionId}`, 'latestUserMsgId'], turnId);
      if (!repair)
        staged.set(
          ['m', `session-${sessionId}`, 'lastMissingHistoryUserMsgId'],
          undefined,
        );
    }
  });
  void currentWorkspaceRepo()
    ?.persistMeta()
    .catch(() => {});
  if (state.metaReplica?.flock === flock) {
    projectMetaRooms(flock, [`session-${sessionId}`]);
    publish();
  }
};
const watchers = new Map<string, AbortController>();
const broker = async (operation: string, args: object) => {
  try {
    const { value } = await channel.request('shareRequest', {
      workspaceId: state.workspace,
      operation,
      args,
    } as ShareRequestParams);
    return value;
  } catch (error) {
    throw new Error(
      error instanceof ContractError && error.code === 'timeout'
        ? 'share_request_timeout'
        : 'share_request_failed',
    );
  }
};
const gitRepos = new Map<string, string>();
const gitStateAsked = new Set<string>();
let gitStateQueue = Promise.resolve();
// ponytail: one ask per project per runtime; an offline machine keeps its last repo through the saved catalog until restart.
function askGitState(project: Project) {
  const localProjectId = project.id.split(':local:')[1];
  if (
    project.repoFullName ||
    !localProjectId ||
    !state.userId ||
    gitStateAsked.has(project.id)
  )
    return;
  gitStateAsked.add(project.id);
  gitStateQueue = gitStateQueue.then(() =>
    machineRpc(
      state.workspace,
      project.machineId,
      'local-project/git-state',
      { localProjectId, requestedByUserId: state.userId },
      getGrant,
      AbortSignal.timeout(20000),
    ).then(
      (reply) => {
        const result = reply.result as
          | {
              success?: boolean;
              state?: { git?: boolean; githubRepoFullName?: unknown };
            }
          | undefined;
        const repo =
          result?.success && result.state?.git
            ? String(result.state.githubRepoFullName ?? '').trim()
            : '';
        if (!repo) return;
        gitRepos.set(project.id, repo);
        publish();
      },
      () => {},
    ),
  );
}
setSessionUsageReader((sessionId, modelId) => {
  const meta = catalogs.get('meta');
  const session = meta?.sessions.find((s) => s.id === sessionId);
  const machine =
    session && catalogs.get(session.machineId)?.agentUsage?.[session.machineId];
  return sessionQuotaProjection(
    session,
    session
      ? {
          configs: machine?.configs ?? [],
          quotas: mergeAgentQuotas(
            meta?.agentUsage?.[session.machineId]?.quotas ?? [],
            machine?.quotas ?? [],
          ),
        }
      : undefined,
    modelId,
  );
});
const acquireCatalogBootstrap = catalogBootstrapSlots(2);
const publication = new CatalogPublication();
let creationOrder = new SessionCreationOrder();
let statusProjection = new StatusViewProjection();
e2eeSession.onStateChange((event) => {
  if (event.workspaceId === state.workspace && event.state !== 'unlocked') {
    creationOrder = new SessionCreationOrder();
    statusProjection = new StatusViewProjection();
    publication.reset();
  }
});
channel.handle('requestCatalog', () => {
  statusProjection = new StatusViewProjection();
  publication.reset();
  publish();
  return {};
});
// Ask WebKit to bypass its cache. An author-supplied Cache-Control header
// would also require the Streams gateway to allow it in its CORS preflight.
const catalogFetch: typeof fetch = (input, init) =>
  fetch(input, init?.method === 'HEAD' ? { ...init, cache: 'no-store' } : init);
const catalogClients = new WeakMap<Flock, StreamsClient>();
const unprojected = new WeakSet<Flock>();
let unpublished = new WeakSet<Flock>();
channel.handle(
  'widgetCatalog',
  async ({ workspaceId, revision, machineId, conversations }) => {
    const active = widgetForeground?.signal;
    const mode = machineId ?? 'meta';
    const watcher = watchers.get(mode);
    const current = () =>
      machineId === undefined
        ? state.metaReplica?.flock
        : machineReplicas.get(machineId);
    const flock = current();
    const client = flock && catalogClients.get(flock);
    const allowed = () =>
      foreground &&
      active !== undefined &&
      !active.aborted &&
      workspaceId === state.workspace &&
      state.workspaceMode === 'plaintext' &&
      !unhealthy.has(mode) &&
      !state.catchingUp?.has(mode) &&
      watchers.get(mode) === watcher &&
      (machineId === undefined ||
        catalogs.get('meta')?.machineOwners?.[machineId] === state.userId);
    if (!active || !watcher || !flock || !client || !allowed())
      return { confirmed: false };
    if (machineId === undefined) {
      widgetConversations = conversations;
      lastWidgetPresence = '';
      publishWidgetPresence();
    }
    // A persistence checkpoint can advance before the projection is sent to
    // Swift. Never verify that newer cursor against the previous UI revision.
    if (
      unprojected.has(flock) ||
      unpublished.has(flock) ||
      !publication.matches(revision)
    )
      return { confirmed: false };
    const confirmed = await confirmCatalogTail(
      client,
      flock,
      AbortSignal.any([active, watcher.signal]),
    );
    return {
      confirmed:
        confirmed &&
        allowed() &&
        current() === flock &&
        catalogClients.get(flock) === client,
    };
  },
);
let lastPublishedAt = 0;
let lastCreationOptionsSignature = '';
let lastMetaProjectedFlock: Flock | undefined;
let lastMetaProjectedGeneration = -1;
let metaSessionIndexById = new Map<string, number>();
let metaDirty: {
  flock: Flock | undefined;
  full: boolean;
  rooms: Set<string>;
} = { flock: undefined, full: true, rooms: new Set() };
const machineCatalogVersions = new Map<string, number>();
// A machine can have a pending 600 ms projection when a faster meta change
// publishes. Include it in that same revision instead of sending a second one.
const pendingMachineApplies = new Set<() => void>();
let publishTimer: ReturnType<typeof setTimeout> | undefined;
let statusTimer: ReturnType<typeof setTimeout> | undefined;
let foreground = false;
let onCatalogSessionsPublished:
  | ((sessions: readonly import('../models/catalog.ts').Session[]) => void)
  | undefined;

function recordMetaKey(flock: Flock, key: unknown) {
  if (metaDirty.flock !== flock) {
    metaDirty = { flock, full: true, rooms: new Set() };
    return;
  }
  if (!Array.isArray(key) || key.length < 2) return;
  const prefix = key[0];
  const room = key[1];
  if ((prefix !== 'e' && prefix !== 'm') || typeof room !== 'string') return;
  if (room.startsWith('session-') && !room.startsWith('session-comment-')) {
    metaDirty.rooms.add(room);
  } else if (room.startsWith('machine-')) {
    metaDirty.full = true;
  }
}

function recordMetaBatch(
  flock: Flock,
  batch?: { events?: readonly { key: unknown[] }[] },
) {
  bumpFlockGeneration(flock);
  if (metaDirty.flock !== flock) {
    metaDirty = { flock, full: true, rooms: new Set() };
    return;
  }
  if (!batch || !Array.isArray(batch.events)) {
    metaDirty.full = true;
    return;
  }
  for (const ev of batch.events) {
    recordMetaKey(flock, ev?.key);
  }
}

function recordMetaBundle(
  flock: Flock,
  bundle: { entries?: Record<string, unknown> },
) {
  if (metaDirty.flock !== flock) {
    metaDirty = { flock, full: true, rooms: new Set() };
    return;
  }
  const entries = bundle?.entries;
  if (!entries || typeof entries !== 'object') {
    metaDirty.full = true;
    return;
  }
  for (const rawKey of Object.keys(entries)) {
    try {
      recordMetaKey(flock, JSON.parse(rawKey));
    } catch {
      metaDirty.full = true;
      return;
    }
  }
}

function mergeMetaProjects(
  existing: Project[],
  incoming: Project[],
): Project[] {
  if (!incoming.length) return existing;
  const unique = new Map(existing.map((p) => [p.id, p]));
  let changed = false;
  for (const p of incoming) {
    const first = unique.get(p.id);
    if (!first) {
      unique.set(p.id, p);
      changed = true;
      continue;
    }
    const repositories = [
      ...new Set([...(first.repositories ?? []), ...(p.repositories ?? [])]),
    ];
    const nextRepo =
      !first.repoFullName && p.repoFullName
        ? p.repoFullName
        : first.repoFullName;
    const sameRepos =
      repositories.length === (first.repositories?.length ?? 0) &&
      repositories.every((r, i) => r === first.repositories?.[i]);
    if (nextRepo === first.repoFullName && sameRepos) continue;
    unique.set(p.id, {
      ...first,
      ...(nextRepo ? { repoFullName: nextRepo } : {}),
      ...(repositories.length ? { repositories } : {}),
    });
    changed = true;
  }
  return changed ? [...unique.values()] : existing;
}

function rebuildMetaSessionIndex(
  sessions: readonly import('../models/catalog.ts').Session[],
) {
  const index = new Map<string, number>();
  for (let i = 0; i < sessions.length; i += 1) {
    index.set(sessions[i]!.id, i);
  }
  metaSessionIndexById = index;
}

function projectMeta(flock: Flock, force = false): boolean {
  const gen = flockMutationGeneration(flock);
  if (
    !force &&
    flock === lastMetaProjectedFlock &&
    gen === lastMetaProjectedGeneration &&
    catalogs.has('meta')
  ) {
    metaDirty = { flock, full: false, rooms: new Set() };
    return false;
  }
  const projected = projectRows(flock.scan({ includeRaw: false }), 'meta');
  catalogs.set('meta', projected);
  rebuildMetaSessionIndex(projected.sessions);
  lastMetaProjectedFlock = flock;
  lastMetaProjectedGeneration = gen;
  metaDirty = { flock, full: false, rooms: new Set() };
  return true;
}

function projectMetaRooms(
  flock: Flock,
  extraRooms: readonly string[] = [],
): boolean {
  const gen = flockMutationGeneration(flock);
  if (
    flock === lastMetaProjectedFlock &&
    gen === lastMetaProjectedGeneration &&
    extraRooms.length === 0 &&
    metaDirty.rooms.size === 0 &&
    !metaDirty.full &&
    catalogs.has('meta')
  ) {
    metaDirty = { flock, full: false, rooms: new Set() };
    return false;
  }
  const current = catalogs.get('meta');
  if (
    !current ||
    flock !== lastMetaProjectedFlock ||
    metaDirty.flock !== flock ||
    metaDirty.full
  ) {
    return projectMeta(flock);
  }
  const rooms = new Set<string>(metaDirty.rooms);
  for (const room of extraRooms) {
    if (room.startsWith('session-') && !room.startsWith('session-comment-'))
      rooms.add(room);
  }
  metaDirty.rooms.clear();
  if (!rooms.size) {
    lastMetaProjectedGeneration = gen;
    return false;
  }
  let nextSessions = [...current.sessions];
  if (metaSessionIndexById.size !== nextSessions.length) {
    rebuildMetaSessionIndex(nextSessions);
  }
  const addedProjects: Project[] = [];
  const removedIds = new Set<string>();
  let changed = false;
  for (const room of rooms) {
    const id = room.slice(8);
    const active = flock.get(['e', room]) === true;
    const existingIndex = metaSessionIndexById.get(id) ?? -1;
    if (!active) {
      if (existingIndex >= 0) {
        removedIds.add(id);
        changed = true;
      }
      continue;
    }
    const rows = flock.scan({ prefix: ['m', room], includeRaw: false });
    const projected = projectRows(
      [{ key: ['e', room], value: true }, ...rows],
      'meta',
    );
    const nextSession = projected.sessions[0];
    if (!nextSession) {
      if (existingIndex >= 0) {
        removedIds.add(id);
        changed = true;
      }
      continue;
    }
    if (existingIndex >= 0) {
      if (nextSessions[existingIndex]!.projectId !== nextSession.projectId)
        return projectMeta(flock);
      nextSessions[existingIndex] = nextSession;
    } else {
      metaSessionIndexById.set(nextSession.id, nextSessions.length);
      nextSessions.push(nextSession);
    }
    if (projected.projects.length) addedProjects.push(...projected.projects);
    changed = true;
  }
  if (removedIds.size > 0) {
    nextSessions = nextSessions.filter((s) => !removedIds.has(s.id));
    rebuildMetaSessionIndex(nextSessions);
  }
  const nextProjects = mergeMetaProjects(current.projects, addedProjects);
  if (changed || nextProjects !== current.projects) {
    catalogs.set('meta', {
      ...current,
      sessions: nextSessions,
      projects: nextProjects,
    });
  }
  lastMetaProjectedFlock = flock;
  lastMetaProjectedGeneration = gen;
  return changed || nextProjects !== current.projects;
}

function patchMetaSession(
  flock: Flock,
  sessionId: string,
  patch: Partial<import('../models/catalog.ts').Session>,
): boolean {
  const current = catalogs.get('meta');
  if (!current || state.metaReplica?.flock !== flock) return false;
  if (metaSessionIndexById.size !== current.sessions.length) {
    rebuildMetaSessionIndex(current.sessions);
  }
  const index = metaSessionIndexById.get(sessionId) ?? -1;
  if (index < 0) return false;
  const nextSessions = [...current.sessions];
  nextSessions[index] = { ...nextSessions[index]!, ...patch };
  catalogs.set('meta', { ...current, sessions: nextSessions });
  const before = lastStagedBeforeGeneration(flock);
  if (
    before !== undefined &&
    flock === lastMetaProjectedFlock &&
    before === lastMetaProjectedGeneration
  ) {
    metaDirty.rooms.delete(`session-${sessionId}`);
    lastMetaProjectedGeneration = flockMutationGeneration(flock);
  }
  return true;
}
/**
 * Republishes when the Status view changes by time alone (wake-up, auto-settle).
 * Only in the foreground: becoming active republishes anyway.
 */
function scheduleStatusRefresh(at: number | null) {
  if (statusTimer !== undefined) clearTimeout(statusTimer);
  statusTimer = undefined;
  if (at === null || !foreground) return;
  const delay = Math.min(2 ** 31 - 1, Math.max(0, at - serverClock.now()) + 50);
  statusTimer = setTimeout(() => {
    statusTimer = undefined;
    publish();
  }, delay);
}
/**
 * Metadata observers follow the current meta replica. A reconnect replaces
 * that replica, so callers never subscribe to a Flock captured earlier.
 */
const metaObservers = new Set<{
  wake: (batch?: MetaObserverBatch) => void;
  filter?: (batch: MetaObserverBatch) => boolean;
}>();
let metaObserved: { flock: Flock; unsubscribe: () => void } | undefined;
function notifyMetaObservers(batch?: MetaObserverBatch) {
  for (const observer of [...metaObservers]) {
    if (!batch || !observer.filter || observer.filter(batch)) {
      observer.wake(batch);
    }
  }
}
function followMetaReplica(notify: boolean) {
  const flock = metaObservers.size ? state.metaReplica?.flock : undefined;
  if (metaObserved?.flock === flock) return;
  metaObserved?.unsubscribe();
  metaObserved = flock && {
    flock,
    unsubscribe: flock.subscribe((batch) => notifyMetaObservers(batch)),
  };
  if (flock && notify) notifyMetaObservers();
}
function observeMeta(
  wake: (batch?: MetaObserverBatch) => void,
  filter?: (batch: MetaObserverBatch) => boolean,
) {
  const entry = { wake, filter };
  metaObservers.add(entry);
  followMetaReplica(false);
  return () => {
    metaObservers.delete(entry);
    followMetaReplica(false);
  };
}
function publish() {
  // Every installed or caught-up catalog publishes; follow a replaced replica.
  followMetaReplica(true);
  if (publishTimer !== undefined) return;
  // Keep initial startup crisp (16ms) and isolated updates responsive (50ms),
  // while spacing bursty steady-state updates to >=500ms so multi-MB catalog
  // serialization and native bridge decoding do not thrash under live traffic.
  let delayMs = 16;
  if (lastPublishedAt) {
    const elapsed = Date.now() - lastPublishedAt;
    delayMs = elapsed >= 500 ? 50 : Math.max(50, 500 - elapsed);
  }
  publishTimer = setTimeout(() => {
    publishTimer = undefined;
    publishNow();
  }, delayMs);
}
function flushPublish() {
  if (publishTimer !== undefined) {
    clearTimeout(publishTimer);
    publishTimer = undefined;
  }
  publishNow();
}
function publishNow() {
  const meta = catalogs.get('meta');
  if (!meta) return;
  const expected = new Set(['meta', WORKSPACE_STREAM, ...meta.machineIds]);
  for (const [id, controller] of watchers)
    if (!expected.has(id)) {
      controller.abort();
      watchers.delete(id);
      catalogs.delete(id);
      machineReplicas.delete(id);
      machineCatalogVersions.delete(id);
      unhealthy.delete(id);
    }
  const onlineSet =
    state.presence.state === 'live'
      ? new Set(state.presence.onlineMachineIds)
      : undefined;
  const orderedMachines = onlineSet
    ? [
        ...meta.machineIds.filter((id) => onlineSet.has(id)),
        ...meta.machineIds.filter((id) => !onlineSet.has(id)),
      ]
    : meta.machineIds;
  for (const machine of orderedMachines)
    if (!watchers.has(machine)) watch(machine);
  if (!watchers.has(WORKSPACE_STREAM)) watch(WORKSPACE_STREAM);
  for (const apply of pendingMachineApplies) apply();
  refreshSessionUsage();
  const nextCreationOptionsSignature = JSON.stringify({
    workspace: state.workspace,
    metaUnhealthy: unhealthy.has('meta'),
    machineIds: meta.machineIds,
    machineNames: meta.machineNames,
    unhealthy: [...unhealthy].sort(),
    machines: meta.machineIds.map((id) => [
      id,
      machineCatalogVersions.get(id) ?? 0,
    ]),
  });
  if (nextCreationOptionsSignature !== lastCreationOptionsSignature) {
    lastCreationOptionsSignature = nextCreationOptionsSignature;
    channel.emit('creationOptionsChanged', {});
  }
  if (unhealthy.has('meta')) return;
  if (
    state.workspaceMode === 'e2ee' &&
    e2eeSession.getStatus(state.workspace).state !== 'unlocked'
  )
    return;
  const projects = new Map(meta.projects.map((p) => [p.id, p]));
  for (const id of meta.machineIds)
    for (const p of catalogs.get(id)?.projects ?? [])
      projects.set(p.id, { ...projects.get(p.id), ...p });
  for (const [id, p] of projects) {
    const repo = gitRepos.get(id);
    if (repo && !p.repoFullName) projects.set(id, { ...p, repoFullName: repo });
    else askGitState(p);
  }
  const merged = keepRepos(
    {
      ...meta,
      agentUsage: Object.fromEntries(
        meta.machineIds.map((id) => {
          const usage = catalogs.get(id)?.agentUsage?.[id];
          return [
            id,
            {
              configs: usage?.configs ?? [],
              quotas: mergeAgentQuotas(
                meta.agentUsage?.[id]?.quotas ?? [],
                usage?.quotas ?? [],
              ),
            },
          ];
        }),
      ),
      projects: [...projects.values()].sort((a, b) =>
        a.name.localeCompare(b.name),
      ),
      sessions: creationOrder.sorted(meta.sessions),
    },
    { projects: state.knownProjects },
  );
  state.knownProjects = merged.projects;
  const sources = statusSources();
  const statusView = sources && statusProjection.project(sources);
  scheduleStatusRefresh(statusView ? statusProjection.nextChangeAt : null);
  const catalogChanged = publication.publish(
    channel,
    {
      ...merged,
      // A history row without a path cannot establish deletion before :mf: loads.
      // A confirmed missing stream has an empty entry in catalogs and is ready.
      pendingMachineCatalogs: meta.machineIds.filter((id) => !catalogs.has(id)),
      pinSections: state.pinSections.sections,
      statusView: statusView ?? undefined,
    },
    serverClock.offset(),
    watchers.size,
  );
  unpublished = new WeakSet();
  if (catalogChanged) {
    publishWidgetPresence();
    lastPublishedAt = Date.now();
    onCatalogSessionsPublished?.(merged.sessions);
  }
}
function watch(mode: string) {
  // The workspace settings stream only feeds pin sections: its health never
  // gates machines, files or the catalog (`unhealthy`), and it keeps the last
  // sections through failures.
  const workspaceStream = mode === WORKSPACE_STREAM;
  const markUnhealthy = () => {
    if (workspaceStream) {
      if (state.workspaceReplica) state.workspaceReplica.synced = false;
      return;
    }
    unhealthy.add(mode);
  };
  let finishCatchUp: (() => void) | undefined;
  const trackCatchUp = () => {
    if (finishCatchUp || !state.catchingUp) return;
    let pending!: Promise<void>;
    pending = new Promise<void>((resolve) => {
      finishCatchUp = () => {
        finishCatchUp = undefined;
        if (state.catchingUp?.get(mode) === pending)
          state.catchingUp.delete(mode);
        resolve();
      };
    });
    state.catchingUp.set(mode, pending);
  };
  const startCatchUp = () => {
    if (workspaceStream) {
      if (state.workspaceReplica) state.workspaceReplica.synced = false;
      return;
    }
    unhealthy.add(mode);
    trackCatchUp();
  };
  const endCatchUp = () => finishCatchUp?.();
  watchers.get(mode)?.abort();
  const controller = new AbortController();
  watchers.set(mode, controller);
  const { signal } = controller;
  signal.addEventListener('abort', endCatchUp, { once: true });
  // Track initial error-free meta and machine stream bootstraps without marking
  // unhealthy so read-only creation options and Role listings can wait briefly
  // instead of failing or reporting missing machines right after Home syncs.
  if (!workspaceStream) trackCatchUp();
  const reportError = (
    reason:
      'catalog_limit' | 'stream_closed' | 'stalled_cursor' | 'network_or_auth',
  ) => {
    // Native hosts interpret syncError as workspace unavailability. A machine
    // failure only removes that machine's readiness, not the meta directory.
    if (mode === 'meta') channel.emit('syncError', { reason, stream: mode });
    else
      channel.emit('diagnostic', {
        stage: `sync_error:${reason}`,
        stream: mode,
      });
  };
  void (async () => {
    let failures = 0;
    let metaProvisionAttempted = false;
    let providerSignature = '';
    let roleSignature = '';
    let mcpSignature = '';
    let preparedBootstrap: Awaited<ReturnType<typeof readCatalogRefresh>>;
    const streamNameFor = () => {
      if (mode === 'meta') return `${state.workspace}:meta`;
      if (workspaceStream) return `${state.workspace}:wf:workspace`;
      return `${state.workspace}:mf:${mode}`;
    };
    const publishWorkspaceFlock = (flock: Flock, client: StreamsClient) => {
      if (state.workspaceReplica?.flock !== flock)
        state.workspaceReplica = { flock, client, synced: true };
      else {
        state.workspaceReplica.missing = false;
        state.workspaceReplica.synced = true;
      }
      state.pinSections = {
        sections: pinSectionRows(
          flock.scan({ prefix: ['pinSection'], includeRaw: false }),
        ),
        loaded: true,
      };
      const nextRoleSignature = JSON.stringify(
        flock
          .scan({ prefix: ['agentRole'], includeRaw: false })
          .filter((row) => row.key.length === 2 && row.key[0] === 'agentRole')
          .map((row) => [String(row.key[1]), row.value] as const)
          .sort(([a], [b]) => a.localeCompare(b)),
      );
      if (nextRoleSignature !== roleSignature) {
        roleSignature = nextRoleSignature;
        channel.emit('agentRolesChanged', {});
      }
      const nextMcpSignature = JSON.stringify([
        flock
          .scan({ prefix: ['mcpServer'], includeRaw: false })
          .filter((row) => row.key.length === 2 && row.key[0] === 'mcpServer')
          .map((row) => [String(row.key[1]), row.value] as const)
          .sort(([a], [b]) => a.localeCompare(b)),
        flock
          .scan({ prefix: ['projectMcpDefault'], includeRaw: false })
          .filter(
            (row) => row.key.length === 2 && row.key[0] === 'projectMcpDefault',
          )
          .map((row) => [String(row.key[1]), row.value] as const)
          .sort(([a], [b]) => a.localeCompare(b)),
      ]);
      if (nextMcpSignature !== mcpSignature) {
        mcpSignature = nextMcpSignature;
        channel.emit('mcpCatalogChanged', {});
      }
      publish();
    };
    type Projection = 'initial' | 'refresh' | 'incremental' | 'fold';
    let machineRows: MachineRows | undefined;
    const releaseMachineRows = () => {
      machineRows?.dispose();
      machineRows = undefined;
    };
    signal.addEventListener('abort', releaseMachineRows, { once: true });
    const publishCatalogFlock = (
      flock: Flock,
      client: StreamsClient,
      projection: Projection,
    ) => {
      catalogClients.set(flock, client);
      unprojected.delete(flock);
      const baseline = projection === 'initial' || projection === 'refresh';
      if (mode === 'meta') {
        const first = !state.metaReplica;
        const replaced = state.metaReplica?.flock !== flock;
        const wasUnhealthy = unhealthy.has(mode);
        const changed =
          baseline || first || replaced || wasUnhealthy
            ? projectMeta(flock, projection === 'refresh')
            : projectMetaRooms(flock);
        // Keep the replica's identity across polls: in-flight calls
        // compare it to detect a reconnect, not a routine update.
        if (replaced) state.metaReplica = { flock, client };
        unhealthy.delete(mode);
        endCatchUp();
        if (first || replaced || wasUnhealthy || failures > 0) resumeSessions();
        if (!changed && !first && !replaced && !wasUnhealthy) return;
      } else {
        if (baseline || machineRows?.flock !== flock || unhealthy.has(mode)) {
          releaseMachineRows();
          machineRows = new MachineRows(flock, mode);
        }
        const {
          catalog,
          providerRows: rows,
          optionsChanged,
        } = machineRows.takeChanges();
        const publishMachine = optionsChanged || catalogs.get(mode) !== catalog;
        catalogs.set(mode, catalog);
        if (optionsChanged) {
          machineCatalogVersions.set(
            mode,
            (machineCatalogVersions.get(mode) ?? 0) + 1,
          );
        }
        machineReplicas.set(mode, flock);
        unhealthy.delete(mode);
        endCatchUp();
        if (rows) {
          const nextSignature = JSON.stringify(
            providerRows(flock, mode, false, rows),
          );
          if (nextSignature !== providerSignature) {
            providerSignature = nextSignature;
            channel.emit('agentProvidersChanged', { machineId: mode });
          }
        }
        // Commands and provider-only changes can leave the cached catalog
        // intact. Provider notifications above are independent of the list.
        if (!publishMachine) return;
      }
      unpublished.add(flock);
      if (projection !== 'fold') publish();
    };

    const handleMissingWorkspace = (
      createClient: () => StreamsClient | undefined,
    ) => {
      let changed = false;
      if (!state.workspaceReplica) {
        const missingClient = createClient();
        if (missingClient) {
          state.workspaceReplica = {
            flock: new Flock('lody-ios-workspace-reader'),
            client: missingClient,
            missing: true,
            synced: false,
          };
          state.pinSections = { sections: [], loaded: true };
          changed = true;
        }
      } else if (
        state.workspaceReplica.missing &&
        (state.workspaceReplica.synced || !state.pinSections.loaded)
      ) {
        state.workspaceReplica.synced = false;
        state.pinSections = { sections: [], loaded: true };
        changed = true;
      }
      if (roleSignature !== '[]') {
        roleSignature = '[]';
        channel.emit('agentRolesChanged', {});
        changed = true;
      }
      if (mcpSignature !== '[]') {
        mcpSignature = '[]';
        channel.emit('mcpCatalogChanged', {});
        changed = true;
      }
      if (changed) publish();
    };
    const handleMissingMachine = () => {
      const existing = catalogs.get(mode);
      const hadEmpty =
        existing !== undefined &&
        existing.projects.length === 0 &&
        existing.sessions.length === 0 &&
        existing.machineIds.length === 0 &&
        !existing.agentUsage;
      const wasUnhealthy = unhealthy.delete(mode);
      endCatchUp();
      if (!hadEmpty) {
        catalogs.set(mode, { projects: [], sessions: [], machineIds: [] });
        publish();
      } else if (wasUnhealthy) {
        publish();
      }
    };
    if (canUseWorkspaceRepo()) {
      let degradedToHttp = false;
      while (!signal.aborted && !degradedToHttp) {
        let subscription:
          | Awaited<
              ReturnType<WorkspaceRepoSession['joinMeta']>
            >['subscription']
          | undefined;
        let unsubFlock: (() => void) | undefined;
        let unsubStatus: (() => void) | undefined;
        let activeRepoSession: WorkspaceRepoSession | undefined;
        let metaClient: StreamsClient | undefined;
        let errorGraceTimer: ReturnType<typeof setTimeout> | undefined;
        let cancelApply: (() => void) | undefined;
        const clearErrorGrace = () => {
          if (errorGraceTimer !== undefined) {
            clearTimeout(errorGraceTimer);
            errorGraceTimer = undefined;
          }
        };
        let releaseBootstrap = () => {};
        const cleanupRoom = () => {
          releaseMachineRows();
          clearErrorGrace();
          cancelApply?.();
          unsubFlock?.();
          unsubFlock = undefined;
          unsubStatus?.();
          unsubStatus = undefined;
          subscription?.unsubscribe();
          subscription = undefined;
          releaseBootstrap();
          releaseBootstrap = () => {};
          endCatchUp();
        };
        try {
          const repoSession = await ensureWorkspaceRepo(signal);
          activeRepoSession = repoSession;
          if (signal.aborted) return;
          if (mode !== 'meta' && !workspaceStream)
            releaseBootstrap = await acquireCatalogBootstrap(
              signal,
              () =>
                state.presence.state === 'live' &&
                state.presence.onlineMachineIds.includes(mode),
            );
          const stream = streamNameFor();
          const roomKey = mode === 'meta' ? 'meta' : `flock:${stream}`;
          const rawClient = new StreamsClient({
            fetch: catalogFetch,
            url: `${repoSession.gatewayBaseUrl}/ds/${encodeURIComponent(repoSession.bucketId)}/${encodeURIComponent(stream)}`,
            auth: async () => (await getGrant()).token,
            ...streamsWebSocketFor(
              getGrant,
              repoSession.gatewayBaseUrl,
              stream,
            ),
            retry: { maxAttempts: 1 },
            timeout: {
              connectTimeoutMs: 15000,
              uploadTimeoutMs: 15000,
              pollTimeoutMs: 35000,
            },
          });
          const client =
            state.workspaceMode === 'e2ee'
              ? wrapProtectedStreamsClient(rawClient, {
                  session: e2eeSession,
                  workspaceId: state.workspace,
                  room: streamIdToStreamsRoomIdentity(state.workspace, stream),
                })
              : rawClient;
          if (mode === 'meta') {
            metaClient = client;
            bindMetaClient(
              client,
              repoSession.accountId,
              repoSession,
              stream,
              () => state,
            );
          }
          channel.emit('diagnostic', { stage: 'repo_join', stream: mode });
          const joinPromise =
            mode === 'meta'
              ? repoSession.joinMeta()
              : repoSession.joinFlock(stream);
          const joined = await raceSignal(joinPromise, signal, (late) =>
            late.subscription.unsubscribe(),
          );
          const { flock } = joined;
          subscription = joined.subscription;
          if (signal.aborted) {
            subscription.unsubscribe();
            return;
          }
          let syncedOnce = false;
          let wasDown = false;
          let rejectTerminalLoss: ((error: Error) => void) | undefined;
          let terminalLossError: Error | undefined;
          const terminalLoss = new Promise<never>((_resolve, reject) => {
            rejectTerminalLoss = reject;
          });
          // Avoid unhandled rejections if a terminal status arrives before we await terminalLoss.
          terminalLoss.catch(() => {});
          const applyCurrent = (projection: Projection) => {
            cancelApply?.();
            if (signal.aborted) return;
            if (workspaceStream) {
              if (stream !== `${state.workspace}:wf:workspace`) return;
              publishWorkspaceFlock(flock, client);
            } else {
              publishCatalogFlock(flock, client, projection);
            }
          };
          // Each room owns one queued update. A publish can consume a machine
          // update before its timer. Reconnect and disposal discard both paths.
          const machine = mode !== 'meta' && !workspaceStream;
          const fold = () => applyCurrent('fold');
          const scheduleApply = () => {
            if (cancelApply || !syncedOnce || wasDown || signal.aborted) return;
            const timer = setTimeout(
              () => applyCurrent('incremental'),
              machine ? 600 : 100,
            );
            if (machine) pendingMachineApplies.add(fold);
            cancelApply = () => {
              clearTimeout(timer);
              pendingMachineApplies.delete(fold);
              cancelApply = undefined;
            };
          };
          // Subscribe before catch-up so remote imports arriving during or right
          // after waitFor() advance the Flock generation without any gap.
          unsubFlock = flock.subscribe((batch) => {
            if (signal.aborted) return;
            unprojected.add(flock);
            if (mode === 'meta') recordMetaBatch(flock, batch);
            scheduleApply();
          });
          unsubStatus = subscription.onStatusChange((status) => {
            if (signal.aborted) return;
            if (status === 'joined') {
              clearErrorGrace();
              repoSession.clearRoomFailure?.(roomKey);
              if (syncedOnce && wasDown) {
                wasDown = false;
                failures = 0;
                channel.emit('diagnostic', {
                  stage: 'repo_room_recovered',
                  stream: mode,
                });
                applyCurrent('refresh');
                if (mode === 'meta') resumeSessions();
              }
            } else if (status === 'reconnecting' || status === 'disconnected') {
              clearErrorGrace();
              wasDown = true;
              cancelApply?.();
              if (workspaceStream && state.workspaceReplica) {
                state.workspaceReplica.synced = false;
              }
              if (status === 'reconnecting') {
                startCatchUp();
              } else {
                markUnhealthy();
                endCatchUp();
              }
              channel.emit('creationOptionsChanged', {});
              if (status === 'disconnected') {
                const failure = repoSession.getRoomFailure?.(roomKey);
                channel.emit('diagnostic', {
                  stage: 'repo_room_disconnected',
                  stream: mode,
                  ...(failure ? { code: failure.code } : {}),
                  ...(failure?.details ?? {}),
                });
                const err =
                  failure?.kind === 'storage'
                    ? new WorkspaceRepoStorageError(
                        'repo_room_disconnected',
                        failure.error,
                        failure.code,
                      )
                    : new Error('repo_room_disconnected');
                terminalLossError ??= err;
                rejectTerminalLoss?.(err);
              }
            } else if (status === 'error') {
              if (wasDown) endCatchUp();
              // StreamsCrdt emits non-terminal 'error' during transient cursor
              // persistence degradation while reads keep running and self-heal
              // back to 'joined'. Allow a short grace window before tearing down
              // the live room, and distinguish local persistence failures from
              // network/auth failures so local storage issues degrade cleanly
              // without flashing "offline / reconnecting".
              const initialFailure = repoSession.getRoomFailure?.(roomKey);
              channel.emit('diagnostic', {
                stage:
                  initialFailure?.kind === 'storage'
                    ? 'repo_room_persistence_error'
                    : 'repo_room_error',
                stream: mode,
                ...(initialFailure ? { code: initialFailure.code } : {}),
                ...(initialFailure?.details ?? {}),
              });
              if (errorGraceTimer === undefined) {
                errorGraceTimer = setTimeout(() => {
                  errorGraceTimer = undefined;
                  if (signal.aborted) return;
                  const failure = repoSession.getRoomFailure?.(roomKey);
                  if (failure?.kind === 'storage') {
                    const storageErr = new WorkspaceRepoStorageError(
                      'repo_room_persistence_error',
                      failure.error,
                      failure.code,
                    );
                    terminalLossError ??= storageErr;
                    rejectTerminalLoss?.(storageErr);
                    return;
                  }
                  wasDown = true;
                  cancelApply?.();
                  if (workspaceStream && state.workspaceReplica) {
                    state.workspaceReplica.synced = false;
                  }
                  markUnhealthy();
                  endCatchUp();
                  channel.emit('creationOptionsChanged', {});
                  reportError('network_or_auth');
                  grant = undefined;
                  const err =
                    failure?.error instanceof Error
                      ? failure.error
                      : new Error('repo_room_error');
                  terminalLossError ??= err;
                  rejectTerminalLoss?.(err);
                }, REPO_ERROR_GRACE_MS);
              }
            }
          });
          const waited = await Promise.race([
            subscription.waitFor({
              phase: 'caught-up',
              signal,
            }),
            terminalLoss,
          ]);
          releaseBootstrap();
          releaseBootstrap = () => {};
          if (signal.aborted || waited.status === 'aborted') return;
          if (waited.status !== 'complete') {
            const failure = repoSession.getRoomFailure?.(roomKey);
            if (failure?.kind === 'storage') {
              throw new WorkspaceRepoStorageError(
                `repo_sync_${waited.status}`,
                failure.error,
                failure.code,
              );
            }
            throw waited.error ?? new Error(`repo_sync_${waited.status}`);
          }
          channel.emit('diagnostic', { stage: 'repo_synced', stream: mode });
          syncedOnce = true;
          wasDown = false;
          metaProvisionAttempted = false;
          // Force a complete baseline projection after every catch-up so updates
          // imported into a reused Flock while disconnected are never skipped.
          if (mode === 'meta') bumpFlockGeneration(flock);
          applyCurrent('refresh');
          if (
            subscription.status === 'joined' &&
            errorGraceTimer === undefined &&
            !terminalLossError
          ) {
            failures = 0;
          }
          if (terminalLossError) throw terminalLossError;
          const aborted = new Promise<void>((resolve) => {
            if (signal.aborted) resolve();
            else
              signal.addEventListener('abort', () => resolve(), { once: true });
          });
          await Promise.race([aborted, terminalLoss]);
          return;
        } catch (error) {
          cleanupRoom();
          if (signal.aborted) return;
          if (isWorkspaceRepoStorageError(error)) {
            enterWorkspaceRepoCooldown();
            degradedToHttp = true;
            const code = workspaceRepoErrorCode(error);
            channel.emit('diagnostic', {
              stage: 'repo_storage_fallback',
              stream: mode,
              code,
              ...extractDiagnosticErrorFields(error, { code }),
            });
            break;
          }
          if (isStreamNotFoundError(error) && workspaceStream) {
            const authorization = await getGrant().catch(() => undefined);
            if (signal.aborted) return;
            const stream = `${state.workspace}:wf:workspace`;
            handleMissingWorkspace(() => {
              if (!authorization) return undefined;
              const bucket = resolveStreamsBucketId(
                authorization,
                state.workspaceMode === 'e2ee',
              );
              const rawClient = new StreamsClient({
                url: `${authorization.gatewayBaseUrl.replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(stream)}`,
                auth: async () => (await getGrant()).token,
                ...streamsWebSocketFor(
                  getGrant,
                  authorization.gatewayBaseUrl,
                  stream,
                ),
                retry: { maxAttempts: 1 },
                timeout: {
                  connectTimeoutMs: 15000,
                  uploadTimeoutMs: 15000,
                  pollTimeoutMs: 35000,
                },
              });
              return state.workspaceMode === 'e2ee'
                ? wrapProtectedStreamsClient(rawClient, {
                    session: e2eeSession,
                    workspaceId: state.workspace,
                    room: streamIdToStreamsRoomIdentity(
                      state.workspace,
                      stream,
                    ),
                  })
                : rawClient;
            });
            try {
              await delay(30000, signal);
            } catch {
              return;
            }
            continue;
          }
          if (isStreamNotFoundError(error) && mode !== 'meta') {
            handleMissingMachine();
            try {
              await delay(30000, signal);
            } catch {
              return;
            }
            continue;
          }
          if (
            isStreamNotFoundError(error) &&
            mode === 'meta' &&
            activeRepoSession
          ) {
            const targetRepoSession = activeRepoSession;
            if (metaClient) retireMetaPeer(metaClient);
            const provisionOutcome = await attemptProvisionMissingMetaStream({
              mode,
              readOnly: state.workspaceReadOnly,
              alreadyAttempted: metaProvisionAttempted,
              provision: () => targetRepoSession.provisionMetaStream(),
            });
            metaProvisionAttempted = provisionOutcome.attempted;
            if (signal.aborted) return;
            if (provisionOutcome.recovered) {
              channel.emit('diagnostic', {
                stage: 'meta_stream_provisioned',
                stream: mode,
              });
              continue;
            }
          }
          markUnhealthy();
          endCatchUp();
          channel.emit('creationOptionsChanged', {});
          reportError('network_or_auth');
          const retryDelay = Math.max(
            Math.min(30000, 2000 * 2 ** Math.min(failures++, 4)),
            retryAfterOf(error),
          );
          try {
            await delay(retryDelay, signal);
          } catch {
            return;
          }
        } finally {
          cleanupRoom();
        }
      }
      if (!degradedToHttp) return;
    }

    while (!signal.aborted) {
      let caughtUp = false;
      let releaseBootstrap = () => {};
      let tail: ReturnType<typeof createTailReader> | undefined;
      try {
        const authorization = await getGrant();
        if (signal.aborted) return;
        const stream = streamNameFor();
        const bucket = resolveStreamsBucketId(
          authorization,
          state.workspaceMode === 'e2ee',
        );
        const rawClient = new StreamsClient({
          fetch: catalogFetch,
          url: `${authorization.gatewayBaseUrl.replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(stream)}`,
          auth: async () => (await getGrant()).token,
          ...streamsWebSocketFor(
            getGrant,
            authorization.gatewayBaseUrl,
            stream,
          ),
          retry: { maxAttempts: 1 },
          // Keep writes within the native command budget; SDK 0.12+ defaults uploads to 60s.
          timeout: {
            connectTimeoutMs: 15000,
            uploadTimeoutMs: 15000,
            pollTimeoutMs: 35000,
          },
        });
        const client =
          state.workspaceMode === 'e2ee'
            ? wrapProtectedStreamsClient(rawClient, {
                session: e2eeSession,
                workspaceId: state.workspace,
                room: streamIdToStreamsRoomIdentity(state.workspace, stream),
              })
            : rawClient;
        if (mode === 'meta')
          bindMetaClient(
            client,
            state.userId,
            authorization,
            stream,
            () => state,
          );
        // Without the build switch every read stays exactly as before.
        // Encrypted streams bypass raw WS tailReader so reads pass through protected client.readOnce.
        const reader = (tail =
          streamsWebSocketEnabled && state.workspaceMode !== 'e2ee'
            ? createTailReader(
                client,
                streamsWebSocket(
                  getGrant,
                  authorization.gatewayBaseUrl,
                  state.workspace,
                ),
              )
            : undefined);
        if (mode !== 'meta' && !workspaceStream)
          releaseBootstrap = await acquireCatalogBootstrap(
            signal,
            () =>
              state.presence.state === 'live' &&
              state.presence.onlineMachineIds.includes(mode),
          );
        const checkpoint = catalogImportCheckpoint(signal, () => {
          if (caughtUp) startCatchUp();
        });
        channel.emit('diagnostic', { stage: 'bootstrap', stream: mode });
        const initial = preparedBootstrap
          ? { ok: true as const, result: preparedBootstrap }
          : await client.bootstrap({ signal });
        preparedBootstrap = undefined;
        channel.emit('diagnostic', {
          stage: initial.ok ? 'bootstrap_ok' : initial.result.code,
          stream: mode,
        });
        if (!initial.ok) {
          if (initial.result.code === 'not_found' && workspaceStream) {
            // No settings stream yet: sections are known to be empty, and the
            // first section write creates the stream (`missing`). A replica
            // that has just created it keeps its rows until a read returns them.
            handleMissingWorkspace(() => client);
            await delay(30000, signal);
            continue;
          }
          if (initial.result.code === 'not_found' && mode !== 'meta') {
            handleMissingMachine();
            releaseBootstrap();
            await delay(30000, signal);
            continue;
          }
          if (initial.result.code === 'not_found' && mode === 'meta') {
            retireMetaPeer(client);
            const provisionOutcome = await attemptProvisionMissingMetaStream({
              mode,
              readOnly: state.workspaceReadOnly,
              alreadyAttempted: metaProvisionAttempted,
              provision: async () => {
                const created = await client.create({
                  contentType: 'application/octet-stream',
                });
                return created.ok || created.result.code === 'conflict';
              },
            });
            metaProvisionAttempted = provisionOutcome.attempted;
            if (signal.aborted) return;
            if (provisionOutcome.recovered) {
              channel.emit('diagnostic', {
                stage: 'meta_stream_provisioned',
                stream: mode,
              });
              continue;
            }
          }
          throw streamErrorFrom(initial.result);
        }
        metaProvisionAttempted = false;
        const flock = new Flock('lody-ios-reader');
        const data = initial.result;
        const snapshotBytes = data.snapshot?.body.length ?? 0;
        let size = 0;
        if (data.snapshotOffset !== '-1' && data.snapshot) {
          const bytes = data.snapshot.body;
          size += bytes.length;
          if (size > 16 * 1024 * 1024) throw new Error('catalog_limit');
          await checkpoint(true);
          flock.importFile(
            bytes[0] === 0x28 &&
              bytes[1] === 0xb5 &&
              bytes[2] === 0x2f &&
              bytes[3] === 0xfd
              ? decompress(bytes)
              : bytes,
          );
          bumpFlockGeneration(flock);
        }
        await checkpoint();
        for (const part of data.updates) {
          size += part.body.length;
          if (size > 16 * 1024 * 1024) throw new Error('catalog_limit');
          await importCatalogUpdates(flock, part.body, checkpoint);
        }
        let offset = data.nextOffset,
          cursor = data.cursor,
          upToDate = data.upToDate;
        let pages = 0;
        let checkedWindow = false;
        let publishedOnce = false;
        while (!signal.aborted) {
          if (upToDate && workspaceStream) {
            // A scope change mid-loop must not publish another workspace's sections.
            if (stream !== `${state.workspace}:wf:workspace`)
              throw new Error('workspace_changed');
            caughtUp = true;
            await checkpoint();
            publishWorkspaceFlock(flock, client);
            publishedOnce = true;
            checkedWindow = false;
            failures = 0;
            pages = 0;
            size = 0;
          } else if (upToDate) {
            await checkpoint();
            caughtUp = true;
            noteCatalogOffset(flock, offset);
            publishCatalogFlock(
              flock,
              client,
              publishedOnce ? 'incremental' : 'initial',
            );
            publishedOnce = true;
            releaseBootstrap();
            checkedWindow = false;
            failures = 0;
            pages = 0;
            // Bootstrap includes its snapshot. Each later live/catch-up window
            // gets a fresh budget, retained across transient read retries.
            size = 0;
          }
          // A failed read has not imported bytes or advanced the cursor. Keep
          // that verified replica through transport loss and host suspension.
          // Protocol/cursor failures still leave this loop for a fresh bootstrap.
          let livePoll = upToDate;
          const response = await retrySessionRead(
            signal,
            async () => {
              const read = { offset, cursor, signal };
              const result =
                livePoll && reader
                  ? await reader.read(read)
                  : await client.readOnce({
                      ...read,
                      ...(livePoll ? { live: 'long-poll' as const } : {}),
                    });
              if (!result.ok) {
                const error = result.result;
                const aborted =
                  error.code === 'unknown' &&
                  (error.cause instanceof Error ||
                    error.cause instanceof DOMException) &&
                  error.cause.name === 'AbortError';
                const suspended =
                  aborted && error.cause.message === 'runtime_suspended';
                if (
                  [
                    'network_error',
                    'timeout',
                    'unauthorized',
                    'forbidden',
                    'rate_limited',
                  ].includes(error.code) ||
                  aborted ||
                  (error.code === 'unknown' && (error.status ?? 0) >= 500)
                )
                  throw streamErrorFrom(
                    error,
                    suspended ? 'runtime_suspended' : error.code,
                  );
              }
              return result;
            },
            (error) => {
              livePoll = false;
              markUnhealthy();
              endCatchUp();
              channel.emit('creationOptionsChanged', {});
              reportError('network_or_auth');
              if (!(
                error instanceof Error &&
                (error.message === 'runtime_suspended' ||
                  error.message === 'rate_limited')
              ))
                grant = undefined;
            },
          );
          if (!response.ok) {
            if (mode === 'meta' && response.result.code === 'not_found')
              retireMetaPeer(client);
            throw streamErrorFrom(response.result);
          }
          const next = response.result;
          if (signal.aborted) return;
          if (
            caughtUp &&
            !checkedWindow &&
            (!next.upToDate || (next.payload?.body.length ?? 0) >= 256 * 1024)
          ) {
            checkedWindow = true;
            const refreshed = await readCatalogRefresh(
              client,
              offset,
              snapshotBytes,
              16 * 1024 * 1024,
              signal,
            );
            if (refreshed) {
              preparedBootstrap = refreshed;
              throw new Error('catalog_rebootstrap');
            }
          }
          if (!next.upToDate) startCatchUp();
          if (next.payload) {
            size += next.payload.body.length;
            if (size > 16 * 1024 * 1024) throw new Error('catalog_limit');
            checkpoint.reset?.();
            await importCatalogUpdates(
              flock,
              next.payload.body,
              checkpoint,
              (bundle) => {
                if (mode === 'meta') recordMetaBundle(flock, bundle);
              },
            );
          }
          if (next.nextOffset === offset && !next.upToDate)
            throw new Error('stalled_cursor');
          if (++pages > 100 && !next.upToDate) throw new Error('catalog_limit');
          offset = next.nextOffset;
          cursor = next.cursor;
          upToDate = next.upToDate;
          if (next.closed) throw new Error('stream_closed');
          // Empty responses may arrive immediately; avoid a hot polling loop.
          if (!next.payload?.body.length && upToDate) await delay(1000, signal);
        }
      } catch (error) {
        releaseBootstrap();
        if (signal.aborted) return;
        const reason = error instanceof Error ? error.message : 'sync_failed';
        if (mode === 'meta') state.metaReplica = undefined;
        else if (workspaceStream && reason !== 'rate_limited')
          state.workspaceReplica = undefined;
        else if (!workspaceStream) machineReplicas.delete(mode);
        markUnhealthy();
        endCatchUp();
        channel.emit('creationOptionsChanged', {});
        if (
          reason === 'catalog_rebootstrap' ||
          (reason === 'catalog_limit' && caughtUp)
        ) {
          // An old replica can have an arbitrarily long backlog. Discard it
          // and try the server's compacted snapshot before declaring a limit.
          channel.emit('diagnostic', {
            stage: 'catalog_rebootstrap',
            stream: mode,
          });
          continue;
        }
        reportError(
          (['catalog_limit', 'stream_closed', 'stalled_cursor'] as const).find(
            (known) => known === reason,
          ) ?? 'network_or_auth',
        );
        if (reason !== 'rate_limited') grant = undefined;
        if (reason === 'catalog_limit') return;
        try {
          const retryDelay = Math.max(
            Math.min(30000, 2000 * 2 ** Math.min(failures++, 4)),
            retryAfterOf(error),
          );
          await delay(retryDelay, signal);
        } catch {
          return;
        }
      } finally {
        releaseMachineRows();
        tail?.close();
        releaseBootstrap();
        endCatchUp();
      }
    }
  })();
}
let sessionPrefetch:
  { key: string; coordinator: SessionPrefetchCoordinator } | undefined;

function stopSessionPrefetch() {
  if (!sessionPrefetch) return;
  sessionPrefetch.coordinator.stop();
  sessionPrefetch = undefined;
}

async function prefetchSessionOnce(
  accountId: string,
  workspaceId: string,
  sessionId: string,
  signal: AbortSignal,
): Promise<SessionPrefetchOutcome> {
  const isCurrent = () =>
    state.workspace === workspaceId && state.userId === accountId;
  if (signal.aborted || !isCurrent() || isSessionTracked(sessionId)) {
    return 'skipped';
  }
  const replica = state.metaReplica;
  if (!replica || unhealthy.has('meta')) return 'skipped';
  const room = `session-${sessionId}`;
  const exists = replica.flock.get(['e', room]);
  if (exists === false) return 'not_found';
  const meta = sessionActionMeta(
    replica.flock.get(['m', room]),
    replica.flock.scan({ prefix: ['m', room], includeRaw: false }),
    exists,
  );
  if (!meta || meta.isArchived === true) return 'skipped';
  if (
    meta.historyBackend !== undefined &&
    meta.historyBackend !== 'loro' &&
    meta.historyBackend !== 'roost'
  ) {
    return 'skipped';
  }

  if (meta.historyBackend === 'roost') {
    if (typeof indexedDB === 'undefined') return 'skipped';
    if (typeof meta.machineId !== 'string' || !meta.machineId) {
      return 'skipped';
    }
    const isEncryptedWorkspace =
      state.workspaceMode === 'e2ee' ||
      e2eeSession.isWorkspaceEncrypted(workspaceId);
    if (
      isEncryptedWorkspace &&
      e2eeSession.getStatus(workspaceId).state !== 'unlocked'
    ) {
      return 'skipped';
    }
    const machineRoom = `machine-${meta.machineId}`;
    const machine = sessionActionMeta(
      replica.flock.get(['m', machineRoom]),
      replica.flock.scan({ prefix: ['m', machineRoom], includeRaw: false }),
      replica.flock.get(['e', machineRoom]),
    ) as { protocolCapabilities?: Record<string, unknown> } | undefined;
    if (
      machine !== undefined &&
      !machineSupportsSessionHistoryProtocol(machine)
    ) {
      return 'skipped';
    }
    if (
      isEncryptedWorkspace &&
      (!machine || !machineSupportsE2eeRoostStreams(machine))
    ) {
      return 'skipped';
    }
    // Roost transcript history lives in the Roost stream (`:sh:<id>`). Only warm the
    // Loro control doc (`:s:<id>`) during prefetch while the session is actively running
    // or requesting permission; idle unread Roost sessions join `:s:<id>` on demand.
    const statusType =
      meta.status && typeof meta.status === 'object'
        ? (meta.status as { type?: unknown }).type
        : undefined;
    const isActiveRoost =
      statusType === 'running' || statusType === 'requestPermission';
    const repo =
      isActiveRoost && canUseWorkspaceRepo()
        ? currentWorkspaceRepo()
        : undefined;
    if (repo && repo.workspaceId === workspaceId && !repo.destroyed()) {
      await repo
        .syncSessionDocOnce(sessionId, {
          signal,
          timeoutMs: MOBILE_SESSION_PREFETCH_POLICY.prefetchTimeoutMs,
          shouldUnload: () => !isSessionTracked(sessionId),
        })
        .catch(() => {});
      if (signal.aborted || !isCurrent() || isSessionTracked(sessionId)) {
        return 'skipped';
      }
    }
    const scopedGrant: typeof getGrant = Object.assign(
      async () => {
        if (!isCurrent()) throw new Error('workspace_changed');
        const value = await getGrant();
        if (!isCurrent()) throw new Error('workspace_changed');
        return value;
      },
      {
        invalidate: (failedToken?: string) => {
          if (isCurrent()) getGrant.invalidate?.(failedToken);
        },
      },
    );
    const { replica: roostReplica, release } = acquireMobileRoostReplica({
      accountId,
      workspaceId,
      sessionId,
      getGrant: scopedGrant,
      signal,
      isCurrent,
      ...(isEncryptedWorkspace
        ? {
            encrypted: true,
            e2eeSession,
            workspaceReadOnly: state.workspaceReadOnly === true,
          }
        : {}),
    });
    try {
      await raceSignal(roostReplica.prepareLatestWindow(), signal);
      return signal.aborted ? 'skipped' : 'synced';
    } catch (error) {
      if (signal.aborted || !isCurrent()) return 'skipped';
      if (isStreamNotFoundError(error)) return 'not_found';
      return 'failed';
    } finally {
      release();
    }
  }

  if (!canUseWorkspaceRepo()) return 'skipped';
  const repo = currentWorkspaceRepo();
  if (!repo || repo.workspaceId !== workspaceId || repo.destroyed()) {
    return 'skipped';
  }
  try {
    const result = await repo.syncSessionDocOnce(sessionId, {
      signal,
      timeoutMs: MOBILE_SESSION_PREFETCH_POLICY.prefetchTimeoutMs,
      shouldUnload: () => !isSessionTracked(sessionId),
    });
    if (signal.aborted || !isCurrent()) return 'skipped';
    if (result.ok) return 'synced';
    if (
      isSessionLimitError(result.error) ||
      isNonRetryableRepoInternalError(result.error)
    ) {
      return 'skipped';
    }
    if (isStreamNotFoundError(result.error)) return 'not_found';
    if (isWorkspaceRepoStorageError(result.error)) {
      enterWorkspaceRepoCooldown();
    }
    return 'failed';
  } catch (error) {
    if (signal.aborted || !isCurrent()) return 'skipped';
    if (isSessionLimitError(error) || isNonRetryableRepoInternalError(error)) {
      return 'skipped';
    }
    if (isStreamNotFoundError(error)) return 'not_found';
    if (isWorkspaceRepoStorageError(error)) {
      enterWorkspaceRepoCooldown();
    }
    return 'failed';
  }
}

function ensureSessionPrefetch(): SessionPrefetchCoordinator | undefined {
  const accountId = state.userId;
  const workspaceId = state.workspace;
  if (!accountId || !workspaceId) return undefined;
  const key = `${accountId}:${workspaceId}`;
  if (sessionPrefetch?.key === key) return sessionPrefetch.coordinator;
  stopSessionPrefetch();
  const coordinator = createSessionPrefetchCoordinator({
    canRun: () =>
      foreground &&
      state.workspace === workspaceId &&
      state.userId === accountId &&
      Boolean(state.metaReplica) &&
      !unhealthy.has('meta') &&
      !hasSyncingForegroundSession(),
    isSessionLive: (sessionId) => isSessionTracked(sessionId),
    prefetch: (sessionId, _lastMessageAt, signal) =>
      prefetchSessionOnce(accountId, workspaceId, sessionId, signal),
    highWaterStore: createLocalStorageHighWaterStore(accountId, workspaceId),
    crashGuard: createLocalStoragePrefetchCrashGuard(accountId, workspaceId),
    onOutcome: (_sessionId, outcome) => {
      if (outcome === 'skipped') return;
      channel.emit('diagnostic', {
        stage: 'session_prefetch',
        stream: 'session',
        code: outcome,
      });
    },
  });
  sessionPrefetch = { key, coordinator };
  return coordinator;
}

onCatalogSessionsPublished = (sessions) => {
  ensureSessionPrefetch()?.updateSessions(sessions);
};

const deviceNotes = createDeviceNotes({
  bridge: e2eeBridge,
  session: e2eeSession,
  getAccountId: () => state.userId,
  getRepo: currentWorkspaceRepo,
});
const ctx: RuntimeContext = {
  deviceNotes,
  channel,
  state,
  getGrant,
  broker,
  publish,
  flushPublish,
  projectMeta(flock) {
    projectMeta(flock);
  },
  projectMetaRooms(flock, rooms) {
    projectMetaRooms(flock, rooms);
  },
  patchMetaSession(flock, sessionId, patch) {
    return patchMetaSession(flock, sessionId, patch);
  },
  publishSubscriptions,
  emitSession,
  markDispatch,
  statusSources,
  discardReplica,
  observeMeta,
  resetWorkspaceRepo,
  reconnectWorkspaceRepo,
  refreshWorkspace() {
    watchers.get(WORKSPACE_STREAM)?.abort();
    watchers.delete(WORKSPACE_STREAM);
    watch(WORKSPACE_STREAM);
  },
  syncClock: () => serverClock.sync(undefined, 60_000),
  setForeground(active) {
    foreground = active;
    void streamsRoutes.setForeground(active);
    if (!active) scheduleStatusRefresh(null);
    updateNetworkIngressTimer(active);
    sessionPrefetch?.coordinator.refresh();
  },
  cancelSessionPrefetch(sessionId) {
    sessionPrefetch?.coordinator.cancel(sessionId);
  },
  refreshSessionPrefetch() {
    sessionPrefetch?.coordinator.refresh();
  },
  stopSessionPrefetch,
  watch,
  startPresence,
  stopPresence,
  e2ee: e2eeSession,
  signIntent: async (input) => {
    if (state.workspaceMode !== 'e2ee') return undefined;
    return signWorkspaceExecutionIntent(e2eeSession, input);
  },
};
registerLifecycle(ctx);
registerSettings(ctx);
const getMentions = registerMentions(ctx);
registerProjects(ctx);
registerSchedules(ctx);
registerProposals(ctx);
registerAutomation(ctx);
registerSharing(ctx);
registerStatusView(ctx);
const today = registerToday(ctx);
const e2eeOnboarding = createE2eeOnboardingController({
  session: e2eeSession,
  bridge: e2eeBridge,
  getAccountId: () => state.userId,
  notes: deviceNotes,
});
const e2eeManagement = createE2eeManagementController({
  session: e2eeSession,
  bridge: e2eeBridge,
  getAccountId: () => state.userId,
  notes: deviceNotes,
});
const e2eeMachineSharing = createE2eeMachineSharingController({
  session: e2eeSession,
  bridge: e2eeBridge,
  getAccountId: () => state.userId,
});
registerE2ee(ctx, {
  ...e2eeOnboarding.handlers,
  ...createRuntimeMemberHandlers(ctx),
  ...e2eeManagement.handlers,
  e2eeMachineSharingList: e2eeMachineSharing.e2eeMachineSharingList,
  e2eeMachineSharingUpdate: e2eeMachineSharing.e2eeMachineSharingUpdate,
});
ctx.closeTodayPages = () => today.closeAll();
registerContent(ctx);
registerSessions(ctx, getMentions);
registerDebug(ctx);
Object.assign(globalThis, {
  dataRuntime: {
    receive(envelope: string) {
      channel.receive(envelope);
    },
  },
});
send({ type: 'ready' });
