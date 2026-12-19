import type { ExportBundle, Flock } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import type { Catalog, Project } from '../../models/catalog.ts';
import type { MachinePresence } from '../../models/machines.ts';
import type { PinSection } from '../../contract/status-view.ts';
import type { Grant, SessionRuntimeEvent } from '../../contract/methods.ts';
import type { createChannel } from '../channel.ts';
import { plainCodeCollab } from '../plain-code-collab';
import type { E2eeCodeCollabV3Context, FileContext } from '../files';
import type { E2eeSessionController } from '../e2ee-session.ts';
import type { ExecutionIntentInput } from '../e2ee-transport.ts';
import { sessionFileRootMounts } from '../../protocol/session-file-roots.ts';
import { projectRows } from '../../protocol/catalog.ts';

export type RuntimeGrant = Grant & {
  /** Scoped Streams bucket id (`'lody'` for plaintext, `LORO_STREAMS_E2EE_CONTENT_BUCKET_ID` for `.e2ee`). */
  bucketId?: string;
  /** Short-lived attachment-only grant returned by `e2eeContent:contentStreamsToken`. */
  attachmentToken?: string;
  /** True when the workspace is in `.e2ee` mode. */
  encrypted?: boolean;
  /** Wraps a direct `StreamsClient` with fail-closed LSCE v2 payload protection for `.e2ee` workspaces. */
  protectStreamsClient?: (
    streamId: string,
    client: StreamsClient,
  ) => StreamsClient;
};
export type RuntimeChannel = ReturnType<typeof createChannel>;
export type MetaReplica = { flock: Flock; client: StreamsClient };
export type GrantProvider = (() => Promise<RuntimeGrant>) & {
  invalidate?: (failedToken?: string) => void;
};

export type RuntimeState = {
  workspace: string;
  userId: string;
  /** From `start`: the member cannot write the workspace (viewer). */
  workspaceReadOnly: boolean;
  /** From `start`: the host provides native SQLite-backed LoroRepo storage. */
  nativeRepoStorage: boolean;
  /** From `start`: verified workspace content mode (`plaintext` or `e2ee`). */
  workspaceMode?: 'plaintext' | 'e2ee';
  /** Pinned genesis hash when `workspaceMode === 'e2ee'`. */
  genesisHash?: string;
  metaReplica: MetaReplica | undefined;
  presence: MachinePresence;
  getLiveSessionPresence?: (
    sessionId: string,
  ) => 'running' | 'initializing' | 'waiting' | undefined;
  knownProjects: Pick<Project, 'id' | 'repoFullName'>[];
  readonly machineReplicas: Map<string, Flock>;
  readonly catalogs: Map<string, Catalog>;
  readonly unhealthy: Set<string>;
  /** Active error-free stream catch-ups keyed by watcher mode (`meta` or `machineId`). */
  readonly catchingUp?: Map<string, Promise<void>>;
  /** Live `${workspace}:wf:workspace` replica, shared by Status view and Agent Roles. */
  workspaceReplica:
    (MetaReplica & { missing?: boolean; synced?: boolean }) | undefined;
  /** Last read `pinSection` rows; `loaded` is false until the first read. */
  pinSections: { sections: PinSection[]; loaded: boolean };
};

export type MetaObserverBatch = {
  readonly events?: readonly { readonly key: readonly unknown[] }[];
};

export type RuntimeContext = {
  channel: RuntimeChannel;
  state: RuntimeState;
  getGrant: GrantProvider;
  broker: (operation: string, args: object) => Promise<unknown>;
  publish: () => void;
  /** Emits the current catalog synchronously, cancelling any pending publish debounce. */
  flushPublish?: () => void;
  /** Re-projects `meta` after a local mutation and dedupes any pending Flock subscriber scan. */
  projectMeta?: (flock: Flock) => void;
  /** Incrementally re-projects specific `session-*` rooms in `meta`, falling back to full scan if needed. */
  projectMetaRooms?: (flock: Flock, rooms: readonly string[]) => void;
  /** Patches a single session in the cached `meta` catalog without a full Flock scan when no concurrent update landed. */
  patchMetaSession?: (
    flock: Flock,
    sessionId: string,
    patch: Partial<Catalog['sessions'][number]>,
  ) => boolean;
  publishSubscriptions: () => void;
  emitSession: (event: SessionRuntimeEvent) => void;
  markDispatch: (
    sessionId: string,
    turnId: string,
    queued?: boolean,
  ) => Promise<void>;
  /** Status view inputs from the current replicas; undefined before metadata. */
  statusSources: () =>
    import('../status-view.ts').StatusViewSources | undefined;
  /** One server-clock calibration sample; resolves whether it was accepted. */
  syncClock?: () => Promise<boolean>;
  /** The host is active; time-based Status view republishing runs only then. */
  setForeground?: (active: boolean) => void;
  /** Drops a replica holding a commit its append never landed, and re-bootstraps it. */
  discardReplica: (
    replica: import('../status-view.ts').StatusViewDirtyReplica,
    flock: Flock,
  ) => void;
  /** Observes the current meta replica, following it across reconnects. */
  observeMeta: (
    wake: (batch?: MetaObserverBatch) => void,
    filter?: (batch: MetaObserverBatch) => boolean,
  ) => () => void;
  /** Restarts the live workspace settings read, keeping the current replica. */
  refreshWorkspace: () => void;
  /** Reinitializes the workspace LoroRepo when account or workspace changes. */
  resetWorkspaceRepo?: () => Promise<void>;
  /** Reconnects LoroRepo rooms after foreground resume. */
  reconnectWorkspaceRepo?: () => void;
  watch: (mode: string) => void;
  startPresence: () => void;
  stopPresence: () => void;
  disposeProviderOperations?: () => Promise<{ unconfirmedFlowIds: string[] }>;
  closeTodayPages?: () => void;
  /** Aborts and clears active local-project directory browser controllers on scope change. */
  cancelLocalProjectBrowsers?: () => void;
  /** Starts syncing a newly created session stream while its metadata write completes. */
  warmSession?: (sessionId: string) => void;
  /** Cancels any queued or in-flight background prefetch for a session entering foreground. */
  cancelSessionPrefetch?: (sessionId: string) => void;
  /** Re-evaluates background prefetch eligibility after foreground or session transitions. */
  refreshSessionPrefetch?: () => void;
  /** Stops and clears the workspace background prefetch coordinator on scope change. */
  stopSessionPrefetch?: () => void;
  /** Per-runtime E2EE 0.21 session state machine and key custody controller. */
  /** Device notes of the open encrypted workspace. */
  deviceNotes?: import('../e2ee-device-notes.ts').DeviceNotes;
  e2ee?: E2eeSessionController;
  /** Signs an execution intent v2 on unlocked E2EE workspaces; returns undefined on plaintext. */
  signIntent?: (input: ExecutionIntentInput) => Promise<string | undefined>;
};

export function scopedWorkspaceGrant(
  { state, getGrant }: RuntimeContext,
  workspaceId: string,
  userId: string,
): GrantProvider {
  const check = () => {
    if (state.workspace !== workspaceId || state.userId !== userId)
      throw new Error('workspace_changed');
  };
  return Object.assign(
    async () => {
      check();
      const value = await getGrant();
      check();
      return value;
    },
    {
      invalidate: (failedToken?: string) => {
        if (state.workspace === workspaceId && state.userId === userId)
          getGrant.invalidate?.(failedToken);
      },
    },
  );
}

export function machineFor(
  { state, getGrant, broker }: RuntimeContext,
  sessionId: string,
  path: string,
): FileContext & { localProjectId?: string } {
  if (!state.metaReplica || state.unhealthy.has('meta'))
    throw new Error('metadata_not_ready');
  if (typeof path !== 'string' || path.length > 32768 || path.includes('\0'))
    throw new Error('invalid_path');
  const sessions = state.catalogs.get('meta')?.sessions;
  const session = sessions?.find((item) => item.id === sessionId);
  if (!session || !session.machineId) throw new Error('machine_unavailable');
  const localPrefix = `${session.machineId}:local:`;
  // File roots belong to the owner: a child Tab reads its parent's Project group.
  const owner = session.parentSessionId
    ? sessions?.find((item) => item.id === session.parentSessionId)
    : session;
  const capabilities = machineCapabilities(state, session.machineId);
  const e2eeV3Context =
    state.workspaceMode === 'e2ee'
      ? machineE2eeCodeCollabV3Context(state, session.machineId, capabilities)
      : undefined;
  return {
    workspaceId: state.workspace,
    machineId: session.machineId,
    // Code Collab ownership lives in workspace Meta Flock, not the session doc.
    ownerSessionId: session.parentSessionId ?? session.id,
    userId: state.userId,
    mounts: sessionFileRootMounts((owner ?? session).projectRun),
    localProjectId: session.projectId.startsWith(localPrefix)
      ? session.projectId.slice(localPrefix.length)
      : undefined,
    capabilities,
    workspaceMode: state.workspaceMode,
    e2eeV3Context,
    plainV3:
      state.workspaceMode === 'plaintext' && state.userId && broker
        ? plainCodeCollab(state, broker, session.machineId)
        : undefined,
    getGrant,
    signal: AbortSignal.timeout(35000),
  };
}

const E2EE_V3_HOST_INSTANCE_RE = /^[0-9a-f]{32}$/u;
const E2EE_V3_READ_CAP_KEYS = [
  'codeCollabV3E2eeBrowse',
  'codeCollabV3E2eeDiffList',
  'codeCollabV3E2eeFiles',
  'codeCollabV3E2eeDiff',
] as const;

function resolveReadE2eeV3Caps(
  raw: Record<string, unknown> | undefined,
): Record<string, number> {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {};
  const files = raw.codeCollabV3E2eeFiles === 1;
  const browse = files || raw.codeCollabV3E2eeBrowse === 1;
  const diff = raw.codeCollabV3E2eeDiff === 1;
  const diffList = diff || raw.codeCollabV3E2eeDiffList === 1;
  const out: Record<string, number> = {};
  if (browse) out.codeCollabV3E2eeBrowse = 1;
  if (diffList) out.codeCollabV3E2eeDiffList = 1;
  if (files) out.codeCollabV3E2eeFiles = 1;
  if (diff) out.codeCollabV3E2eeDiff = 1;
  return out;
}

/**
 * Extracts a trusted read-only E2EE Code Collab v3 context snapshot from encrypted
 * workspace machine metadata, intersecting `codeCollabV3E2eeContext` with
 * `protocolCapabilities` for exact v1 keys and stripping write/save keys.
 */
export function machineE2eeCodeCollabV3Context(
  state: RuntimeState,
  machineId: string,
  metaCapabilities?: Readonly<Record<string, number>>,
): E2eeCodeCollabV3Context | undefined {
  if (state.workspaceMode !== 'e2ee') return undefined;
  const flock = state.metaReplica?.flock;
  if (!flock || !machineId) return undefined;
  const caps = metaCapabilities ?? machineCapabilities(state, machineId);
  if (!caps) return undefined;
  const room = `machine-${machineId}`;
  const rawContext =
    flock.get(['m', room, 'codeCollabV3E2eeContext']) ??
    (flock.get(['m', room]) as Record<string, unknown> | undefined)
      ?.codeCollabV3E2eeContext;
  if (
    !rawContext ||
    typeof rawContext !== 'object' ||
    Array.isArray(rawContext)
  )
    return undefined;
  const record = rawContext as Record<string, unknown>;
  const hostInstance = record.hostInstance;
  const capabilityGeneration = record.capabilityGeneration;
  const snapshotCaps = record.capabilities;
  if (
    typeof hostInstance !== 'string' ||
    !E2EE_V3_HOST_INSTANCE_RE.test(hostInstance)
  )
    return undefined;
  if (
    typeof capabilityGeneration !== 'number' ||
    !Number.isInteger(capabilityGeneration) ||
    capabilityGeneration < 1 ||
    !Number.isSafeInteger(capabilityGeneration)
  )
    return undefined;
  if (
    !snapshotCaps ||
    typeof snapshotCaps !== 'object' ||
    Array.isArray(snapshotCaps)
  )
    return undefined;
  const fromSnapshot = resolveReadE2eeV3Caps(
    snapshotCaps as Record<string, unknown>,
  );
  const fromMeta = resolveReadE2eeV3Caps(caps as Record<string, unknown>);
  const intersected: Record<string, number> = {};
  for (const key of E2EE_V3_READ_CAP_KEYS) {
    if (fromSnapshot[key] === 1 && fromMeta[key] === 1) {
      intersected[key] = 1;
    }
  }
  if (Object.keys(intersected).length === 0) return undefined;
  return {
    hostInstance,
    capabilityGeneration,
    capabilities: intersected,
  };
}

export function machineCapabilities(
  state: RuntimeState,
  machineId: string,
): Record<string, number> | undefined {
  const flock = state.metaReplica?.flock;
  if (!flock || !machineId) return undefined;
  const room = `machine-${machineId}`;
  const raw =
    flock.get(['m', room, 'protocolCapabilities']) ??
    (flock.get(['m', room]) as Record<string, unknown> | undefined)
      ?.protocolCapabilities;
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  return raw as Record<string, number>;
}

export function machineCapabilityVersion(
  state: RuntimeState,
  machineId: string,
  capability: string,
): number {
  const value = Number(
    machineCapabilities(state, machineId)?.[capability] ?? 0,
  );
  return Number.isFinite(value) ? value : 0;
}

export async function waitCatchUp(
  state: RuntimeState,
  modes: readonly string[],
): Promise<void> {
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

export async function waitForMetaAndMachines(
  state: RuntimeState,
  workspaceId: string,
): Promise<void> {
  if (workspaceId !== state.workspace) return;
  await waitCatchUp(state, ['meta']);
  if (workspaceId !== state.workspace) return;
  const machineModes = new Set<string>([
    ...state.machineReplicas.keys(),
    ...(state.catalogs.get('meta')?.machineIds ?? []),
    ...(state.catchingUp?.keys() ?? []),
  ]);
  machineModes.delete('meta');
  await waitCatchUp(state, [...machineModes]);
}

/**
 * Merges a freshly landed workspace settings Flock into the live watcher
 * replica (or restarts the watcher when the stream was just created).
 */
export function syncWorkspaceReplica(
  ctx: RuntimeContext,
  written: Flock,
  created: boolean,
  delta?: ExportBundle,
): void {
  const live = ctx.state.workspaceReplica;
  if (created || live?.missing) {
    ctx.refreshWorkspace();
    return;
  }
  if (live && live.synced && !live.missing && live.flock !== written) {
    if (delta) live.flock.importJson(delta);
    else live.flock.merge(written);
  }
}

export function flushCatalogPublish(ctx: RuntimeContext): void {
  (ctx.flushPublish ?? ctx.publish)();
}

export function projectMetaReplica(
  ctx: RuntimeContext,
  replica: MetaReplica,
  rooms?: readonly string[],
): void {
  if (ctx.state.metaReplica !== replica) return;
  if (rooms?.length && ctx.projectMetaRooms) {
    ctx.projectMetaRooms(replica.flock, rooms);
  } else if (ctx.projectMeta) {
    ctx.projectMeta(replica.flock);
  } else {
    ctx.state.catalogs.set(
      'meta',
      projectRows(replica.flock.scan({ includeRaw: false }), 'meta'),
    );
  }
}
