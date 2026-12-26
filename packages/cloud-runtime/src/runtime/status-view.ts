import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import type { Catalog, Session } from '../models/catalog.ts';
import type {
  CatalogStatusView,
  PinSection,
  StatusViewCommand as HostStatusViewCommand,
} from '../contract/status-view.ts';
import {
  comparePinSections,
  normalizePinSection,
} from '../protocol/lody-shared/pinned-sections.ts';
import { stageFlockAppend } from './flock-stage.ts';
import {
  buildSnoozePresets,
  buildStatusViewLayout,
  STATUS_VIEW_IDLE_AFTER_MS,
  flattenStatusViewRows,
  normalizeUnreadMessageAt,
  planStatusViewCommand,
  resolveStatusViewParentRowId,
  type StatusViewCommand,
  type StatusViewSession,
  type StatusViewState,
  type StatusViewWrite,
} from '../protocol/lody-shared/status-view/index.ts';

/** Watcher key of the live `${workspace}:wf:workspace` read; never a machine id. */
export const WORKSPACE_STREAM = '@wf:workspace';

type Row = { key: unknown[]; value?: unknown };
type FlockValue = NonNullable<Parameters<Flock['set']>[1]>;

/** Valid `['pinSection', id]` rows in render order (Lody `parseWorkspaceFlockRow`). */
export function pinSectionRows(rows: readonly Row[]): PinSection[] {
  const sections: PinSection[] = [];
  for (const row of rows) {
    if (row.key.length !== 2 || row.key[0] !== 'pinSection') continue;
    const section = normalizePinSection(row.value);
    if (section && section.id === row.key[1]) sections.push(section);
  }
  return sections.sort(comparePinSections);
}

/**
 * Port of the web session-management guard (`isSessionEditableToUser`) with
 * what the runtime knows. The machine's owner may always manage. Another member
 * may manage once the machine stream was readable (a catalog exists for it),
 * except for a local-project conversation on a personal machine (or a Project
 * group with a local member): whether that project is shared with the team is
 * server access state the runtime cannot read, and a machine Flock lists
 * private projects too. Shared plaintext workspace Cloud Machines
 * (`svc_ws_<workspaceId>`) open all local projects to active workspace members
 * by policy, so they admit local-project management once readable. Preferences
 * (pin) additionally admit the session's own author. Read grants on another
 * member's machine are not discoverable here and are refused.
 */
export function sessionPermissions(
  session: Pick<Session, 'machineId' | 'projectId' | 'userId' | 'projectRun'>,
  meta: Pick<Catalog, 'machineOwners'>,
  machineCatalogs: ReadonlyMap<string, unknown>,
  userId: string,
  options?: {
    workspaceId?: string;
    workspaceMode?: 'plaintext' | 'e2ee';
  },
): { canManage: boolean; canPrefer: boolean } {
  const machineId = session.machineId;
  const owner = machineId ? meta.machineOwners?.[machineId] : undefined;
  const owned = !!userId && !!owner && owner === userId;
  const sharedCloud =
    !!userId &&
    options?.workspaceMode !== 'e2ee' &&
    !!options?.workspaceId &&
    owner === `svc_ws_${options.workspaceId}`;
  const local =
    session.projectId.startsWith(`${machineId}:local:`) ||
    !!session.projectRun?.members.some((member) => member.kind === 'local');
  const canManage =
    owned ||
    (!!machineId && machineCatalogs.has(machineId) && (sharedCloud || !local));
  const canPrefer = canManage || (!!userId && session.userId === userId);
  return { canManage, canPrefer };
}

/**
 * The listed conversation a session id stands for: a Tab or side chat
 * (`parentSessionId`) resolves to the conversation it belongs to.
 */
export function conversationOf(
  sessions: readonly Pick<Session, 'id' | 'parentSessionId'>[],
  id: string,
) {
  const indexed = new Map(sessions.map((s) => [s.id, s]));
  let current = id;
  const seen = new Set([id]);
  for (;;) {
    const parent = indexed.get(current)?.parentSessionId;
    if (!parent || seen.has(parent)) return current;
    seen.add(parent);
    current = parent;
  }
}

/** Synced durable status, as the native lists read it (`SessionRows.swift` `SessionState`). */
const LIVE = new Set([
  'running',
  'initializing',
  'processing',
  'in_progress',
  'queued',
]);
const ATTENTION = new Set(['requestPermission', 'waiting']);
const isLive = (session: Session) => LIVE.has(session.status);
const isWaiting = (session: Session) =>
  !isLive(session) &&
  (ATTENTION.has(session.status) || session.awaitingUserSince !== undefined);
const isTab = (session: Session) => !!session.parentSessionId;
/** `unreadMessageAt` for the layout input; absent stays absent (legacy fallback). */
const unreadInput = (value: unknown): { unreadMessageAt?: number | null } => {
  const unreadMessageAt = normalizeUnreadMessageAt(value);
  return unreadMessageAt === undefined ? {} : { unreadMessageAt };
};
/**
 * The listed row a conversation nests under, by the one shared parent rule. Rows
 * are open conversations; Tabs resolve to their owner and archived ancestors are
 * passed over.
 */
export function statusViewParentOf(
  session: Session,
  lookup: (id: string) => Session | undefined,
): string | null {
  return resolveStatusViewParentRowId(
    session,
    lookup,
    (record) => !isTab(record) && !record.archived,
  );
}
const createdMs = (session: Session) => {
  const value = Date.parse(session.createdAt);
  return Number.isFinite(value) ? value : null;
};

export type StatusViewSources = {
  /** The published catalog (sessions, machine owners). */
  catalog: Pick<Catalog, 'sessions' | 'machineOwners'>;
  /** Machine catalogs whose stream was readable. */
  machineCatalogs: ReadonlyMap<string, Pick<Catalog, 'projects'>>;
  userId: string;
  workspaceId?: string;
  workspaceMode?: 'plaintext' | 'e2ee';
  readOnly: boolean;
  sections: PinSection[];
  sectionsLoaded: boolean;
  nowMs: number;
};

function statusInput(
  sources: StatusViewSources,
  session: Session,
  openedById: string | null,
  children: Session[] | undefined,
  childAt: number | undefined,
): StatusViewSession {
  const { catalog, machineCatalogs, readOnly, userId } = sources;
  const working = isLive(session) || !!children?.some(isLive);
  const permissions = readOnly
    ? { canManage: false, canPrefer: false }
    : sessionPermissions(session, catalog, machineCatalogs, userId, {
        workspaceId: sources.workspaceId,
        workspaceMode: sources.workspaceMode,
      });
  return {
    id: session.id,
    title: session.title,
    lastMessageAt: session.lastMessageAt ?? null,
    ...unreadInput(session.unreadMessageAt),
    activityAt: Math.max(
      session.lastMessageAt ?? createdMs(session) ?? 0,
      childAt ?? 0,
    ),
    lastReadAt: session.lastReadAt ?? null,
    isPinned: session.pinned,
    pinSectionId: session.pinSectionId ?? null,
    orderKey: session.orderKey ?? null,
    snoozedUntil: session.snoozedUntil ?? null,
    settledAt: session.settledAt ?? null,
    focusRestoredAt: session.focusRestoredAt ?? null,
    openedById,
    isWorking: working,
    isWaitingPermission:
      !working && (isWaiting(session) || !!children?.some(isWaiting)),
    ...permissions,
  };
}

export type StatusViewScope = 'mine' | 'team';

/**
 * The layout input for one scope, built the way the native lists group today
 * (Sessions/AGENTS.md): Tabs and side chats (`parentSessionId`) never list and
 * lend their running / waiting state to their conversation. A row nests under
 * the shared parent rule (`resolveStatusViewParentRowId`, as desktop):
 * `parentConversationId` (`null` detaches), else `openedBySessionId` (the
 * recorded `openedByRootSessionId` when that opener is unknown), Tabs mapping to
 * their owner and archived ancestors passed over; an archived conversation
 * nests nowhere, so opened-tree actions never reach it. As on desktop, a
 * conversation's activity is the latest of its own and its non-archived Tabs'
 * and side chats' (`getEffectiveLatestMessageAt`), while unread stays its own
 * (`unreadMessageAt` tri-state kept); My tasks lists each conversation the user
 * owns (`isSessionInMyScope`) and counts, by pinned root section, the
 * Pinned-area rows it hid. Archived and scope-hidden rows stay reachable as
 * `related`.
 */
function buildStatusViewShared(
  sources: StatusViewSources,
  includeArchived = true,
) {
  const { catalog, userId } = sources;
  const indexed = new Map<string, Session>();
  const listed = new Map<string, Session>();
  for (const session of catalog.sessions) {
    indexed.set(session.id, session);
    if (!isTab(session)) listed.set(session.id, session);
  }
  const conversation = (id: string) => {
    let current = id;
    const seen = new Set([id]);
    for (;;) {
      const parent = indexed.get(current)?.parentSessionId;
      if (!parent || seen.has(parent)) return current;
      seen.add(parent);
      current = parent;
    }
  };
  const openerOf = (session: Session) =>
    session.archived
      ? null
      : statusViewParentOf(session, (id) => indexed.get(id));
  // Internal Tabs on the same machine contribute their status (not side chats).
  const tabs = new Map<string, Session[]>();
  const childActivity = new Map<string, number>();
  for (const session of catalog.sessions) {
    if (!isTab(session) || session.archived) continue;
    const at = session.lastMessageAt ?? createdMs(session) ?? 0;
    const parent = session.parentSessionId!;
    childActivity.set(parent, Math.max(childActivity.get(parent) ?? 0, at));
    if (session.childSessionPlacement === 'side-panel') continue;
    const owner = listed.get(conversation(session.id));
    if (!owner || owner.machineId !== session.machineId) continue;
    const list = tabs.get(owner.id) ?? [];
    list.push(session);
    tabs.set(owner.id, list);
  }
  // Commands need archived relatives. Catalog layouts only need active rows,
  // but still resolve their openers through the complete index.
  const active: StatusViewSession[] = [];
  const all: StatusViewSession[] = [];
  const positions = new Map<string, number>();
  let allMine = true;
  for (const session of listed.values()) {
    if (session.archived && !includeArchived) continue;
    const input = statusInput(
      sources,
      session,
      openerOf(session),
      tabs.get(session.id),
      childActivity.get(session.id),
    );
    if (!session.archived) {
      if (!includeArchived) positions.set(session.id, active.length);
      active.push(input);
      if (!userId || session.userId !== userId) allMine = false;
    }
    if (includeArchived) all.push(input);
  }
  return {
    listed,
    all,
    active,
    allMine,
    tabs,
    childActivity,
    positions,
    unique: indexed.size === catalog.sessions.length,
  };
}

type Shared = ReturnType<typeof buildStatusViewShared>;

// Sparse edits replace session objects. Reuse the family index only while
// membership, ownership and every edge used by parent resolution are stable.
// Changes to Tabs can affect both an immediate parent and its root.
function patchStatusInputs(
  previous: Shared,
  old: StatusViewSources,
  sources: StatusViewSources,
): Shared | undefined {
  const before = old.catalog.sessions;
  const rows = sources.catalog.sessions;
  if (rows === before) return previous;
  if (!previous.unique || rows.length !== before.length) return;
  let active: StatusViewSession[] | undefined;
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]!;
    const prior = before[i]!;
    if (row === prior) continue;
    if (
      row.id !== prior.id ||
      row.archived !== prior.archived ||
      row.machineId !== prior.machineId ||
      row.userId !== prior.userId ||
      row.parentSessionId !== prior.parentSessionId ||
      isTab(row) ||
      row.parentConversationId !== prior.parentConversationId ||
      row.openedBySessionId !== prior.openedBySessionId ||
      row.openedByRootSessionId !== prior.openedByRootSessionId
    )
      return;
    if (row.archived) continue;
    const pos = previous.positions.get(row.id);
    if (pos === undefined) return;
    const last = previous.active[pos]!;
    const input = statusInput(
      sources,
      row,
      last.openedById,
      previous.tabs.get(row.id),
      previous.childActivity.get(row.id),
    );
    // All layout inputs are scalar, including the absent/null unread tri-state.
    if (
      (Object.keys(input) as (keyof StatusViewSession)[]).every(
        (key) => input[key] === last[key],
      ) &&
      input.unreadMessageAt === last.unreadMessageAt
    )
      continue;
    active ??= previous.active.slice();
    active[pos] = input;
  }
  return active ? { ...previous, active } : previous;
}

function statusViewStateFromShared(
  sources: StatusViewSources,
  shared: ReturnType<typeof buildStatusViewShared>,
  scope: StatusViewScope,
  teamLayout?: ReturnType<typeof buildStatusViewLayout>,
): StatusViewState {
  const { userId, readOnly, nowMs } = sources;
  const { listed, all, active } = shared;
  const visible =
    scope === 'mine'
      ? active.filter((s) => !!userId && listed.get(s.id)!.userId === userId)
      : active;
  const shown = new Set(visible.map((s) => s.id));
  const scopeHiddenCounts: Record<string, number> = {};
  if (scope === 'mine') {
    // A row sits in the section of the conversation it follows, not its own.
    const { pinned } =
      teamLayout ??
      buildStatusViewLayout({
        sessions: active,
        sections: sources.sections,
        sectionsLoaded: sources.sectionsLoaded,
        canManageSections: false,
        nowMs,
      });
    for (const section of pinned) {
      const hidden = flattenStatusViewRows(section.rows).filter(
        (row) => !shown.has(row.id),
      ).length;
      if (hidden) scopeHiddenCounts[section.sectionId ?? ''] = hidden;
    }
  }
  return {
    sessions: visible,
    related: all.filter((s) => !shown.has(s.id)),
    sections: sources.sections,
    sectionsLoaded: sources.sectionsLoaded,
    // Section management waits for the rows it would order against.
    canManageSections: !readOnly && sources.sectionsLoaded,
    scopeHiddenCounts,
    nowMs,
  };
}

export function statusViewState(
  sources: StatusViewSources,
  scope: StatusViewScope,
): StatusViewState {
  return statusViewStateFromShared(
    sources,
    buildStatusViewShared(sources),
    scope,
  );
}

/** Catalog `statusView` for both scopes at one instant. */
export function catalogStatusView(
  sources: StatusViewSources,
): CatalogStatusView {
  return layoutFromInputs(sources, buildStatusViewShared(sources, false));
}

function layoutFromInputs(
  sources: StatusViewSources,
  shared: Shared,
): CatalogStatusView {
  const team = buildStatusViewLayout({
    sessions: shared.active,
    sections: sources.sections,
    sectionsLoaded: sources.sectionsLoaded,
    canManageSections: !sources.readOnly && sources.sectionsLoaded,
    nowMs: sources.nowMs,
  });
  // The team layout already has the pinned rows used to count hidden items.
  const mine = shared.allMine
    ? team
    : buildStatusViewLayout(
        statusViewStateFromShared(sources, shared, 'mine', team),
      );
  // Every open conversation's parent row, so hosts follow the same tree outside
  // the layout (time and project groupings, the opened sub-conversation question).
  const parents: Record<string, string> = {};
  for (const session of shared.active)
    if (session.openedById) parents[session.id] = session.openedById;
  return {
    mine,
    team,
    nowMs: sources.nowMs,
    sectionsLoaded: sources.sectionsLoaded,
    parents,
  };
}

/** Earliest future `nextChangeAt` of a catalog Status view. */
export const statusViewNextChangeAt = (view: CatalogStatusView) => {
  const times = [view.mine.nextChangeAt, view.team.nextChangeAt].filter(
    (at): at is number => at !== null,
  );
  return times.length ? Math.min(...times) : null;
};

// Machine updates can publish without touching a single session. The meta
// projector replaces the catalog on edits, and pin changes replace sections.
// Permissions also depend on which machine streams are readable.
export class StatusViewProjection {
  private last?: {
    sources: StatusViewSources;
    view: CatalogStatusView;
    shared: Shared;
    until: number;
  };

  project(sources: StatusViewSources): CatalogStatusView {
    const prev = this.last;
    const old = prev?.sources;
    let shared: Shared | undefined;
    if (
      prev &&
      old &&
      old.catalog.machineOwners === sources.catalog.machineOwners &&
      old.sections === sources.sections &&
      old.sectionsLoaded === sources.sectionsLoaded &&
      old.workspaceMode === sources.workspaceMode &&
      old.workspaceId === sources.workspaceId &&
      old.userId === sources.userId &&
      old.readOnly === sources.readOnly &&
      old.machineCatalogs.size === sources.machineCatalogs.size &&
      [...old.machineCatalogs.keys()].every((id) =>
        sources.machineCatalogs.has(id),
      ) &&
      sources.nowMs >= old.nowMs &&
      sources.nowMs < prev.until
    ) {
      shared = patchStatusInputs(prev.shared, old, sources);
      if (shared === prev.shared) {
        prev.sources = { ...sources };
        return { ...prev.view, nowMs: sources.nowMs };
      }
    }
    shared ??= buildStatusViewShared(sources, false);
    const view = layoutFromInputs(sources, shared);
    let until = statusViewNextChangeAt(view) ?? Infinity;
    // The shared tier timer excludes pinned rows. A pin can still turn idle
    // after seven days. Include child activity and later focus restoration.
    if (view.team.pinned.some((section) => section.rows.length)) {
      for (const session of shared.active) {
        for (const t of [
          session.activityAt,
          session.snoozedUntil,
          session.focusRestoredAt,
        ]) {
          if (!t) continue;
          const idleAt = t + STATUS_VIEW_IDLE_AFTER_MS;
          if (idleAt > sources.nowMs && idleAt < until) until = idleAt;
        }
      }
    }
    this.last = { sources: { ...sources }, shared, view, until };
    return view;
  }
}

export const randomByte = () => crypto.getRandomValues(new Uint8Array(1))[0]!;

/** Plans a host or runtime command against the current replica state. */
export function planCommand(
  sources: StatusViewSources,
  command: StatusViewCommand | HostStatusViewCommand,
  scope: StatusViewScope = 'team',
  byte: () => number = randomByte,
): StatusViewWrite[] {
  return planStatusViewCommand(statusViewState(sources, scope), command, {
    nowMs: sources.nowMs,
    randomByte: byte,
  });
}

export function snoozePresets(nowMs: number) {
  return {
    nowMs,
    presets: buildSnoozePresets(nowMs).map(({ id, timestamp, countdown }) => ({
      id,
      until: timestamp,
      countdown,
    })),
  };
}

type Replica = { flock: Flock; client: StreamsClient };

/** Stages one planned session patch on the meta Flock; `null` deletes a field. */
export function setSessionPatch(
  flock: Pick<Flock, 'set' | 'delete'>,
  write: Extract<StatusViewWrite, { type: 'session' }>,
) {
  for (const [field, value] of Object.entries(write.patch)) {
    if (value === undefined) continue;
    const key = ['m', `session-${write.sessionId}`, field];
    if (value === null) flock.delete(key);
    else flock.set(key, value);
  }
}

/** A replica that has a local commit the server never accepted. */
export type StatusViewDirtyReplica = 'meta' | 'workspace';

/**
 * Applies planned writes: session patches to the meta Flock (`null` deletes a
 * field, as loro-repo does), sections to the workspace Flock, each staged on a
 * temporary Flock with a stable per-replica staging peer, appended once, and
 * imported into the live replica only after server confirmation. A workspace
 * stream that does not exist yet (`missing`) is created first, as Agent Role
 * saves do.
 */
export async function applyStatusViewWrites(
  writes: readonly StatusViewWrite[],
  meta: Replica,
  workspace: (Replica & { missing?: boolean }) | undefined,
  _dirty: (replica: StatusViewDirtyReplica) => void = () => {},
) {
  const sessionWrites = writes.filter((w) => w.type === 'session');
  const sectionWrites = writes.filter((w) => w.type !== 'session');
  if (sectionWrites.length && !workspace)
    throw new Error('workspace_not_ready');
  if (workspace && sectionWrites.length) {
    if (workspace.missing) {
      const created = await workspace.client.create({
        contentType: 'application/octet-stream',
      });
      if (!created.ok) throw new Error(created.result.code);
      workspace.missing = false;
    }
    await stageFlockAppend(workspace.flock, workspace.client, (staged) => {
      for (const write of sectionWrites) {
        if (write.type === 'deleteSection')
          staged.delete(['pinSection', write.sectionId]);
        else
          staged.set(
            ['pinSection', write.section.id],
            write.section as FlockValue,
          );
      }
    });
  }
  if (sessionWrites.length) {
    await stageFlockAppend(meta.flock, meta.client, (staged) => {
      for (const write of sessionWrites) setSessionPatch(staged, write);
    });
  }
  return writes.length;
}
