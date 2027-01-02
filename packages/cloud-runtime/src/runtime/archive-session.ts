import type { Flock, Value } from '@loro-dev/flock-wasm/base64';
import {
  normalizeSessionRowId,
  resolveLogicalParentRowId,
} from '../protocol/lody-shared/status-view/index.ts';
import { projectRows } from '../protocol/catalog.ts';
import { planPullRequestUnlink } from '../protocol/pull-request.ts';
import {
  sessionDeletionTargets,
  sessionDeletionBlocked,
} from '../models/sessionDeletion.ts';
import type { StreamsClient } from '@loro-dev/streams-client';
import { stageFlockAppend } from './flock-stage.ts';
import { clientFor } from './session';

type Grant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  attachmentToken?: string;
}>;

function object(value: unknown): { [key: string]: Value } {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as { [key: string]: Value })
    : {};
}

function docFields(flock: Flock, room: string): Record<string, unknown> {
  const fields = object(flock.get(['m', room]));
  for (const row of flock.scan({ prefix: ['m', room], includeRaw: false })) {
    if (row.key.length !== 3 || typeof row.key[2] !== 'string') continue;
    if (row.value === undefined) delete fields[row.key[2]];
    else fields[row.key[2]] = row.value;
  }
  return fields;
}

function sessionPresent(flock: Flock, room: string) {
  if (flock.get(['e', room]) === false) return false;
  if (flock.get(['e', room]) === true) return true;
  if (flock.get(['m', room]) !== undefined) return true;
  return flock
    .scan({ prefix: ['m', room], includeRaw: false })
    .some((row) => row.value !== undefined);
}

function childTab(fields: Record<string, unknown>) {
  return (
    typeof fields.parentSessionId === 'string' && fields.parentSessionId !== ''
  );
}

function sessionIdFromRoom(room: string) {
  if (!room.startsWith('session-') || room.startsWith('session-comment-'))
    return undefined;
  return room.slice('session-'.length);
}

export type LifecycleSessionInfo = {
  id: string;
  parentSessionId?: string;
  parentConversationId?: string | null;
  openedBySessionId?: string;
  openedByRootSessionId?: string;
};

export type ArchiveSessionOptions = {
  beforeArchive?: (roostSessionIds: string[]) => Promise<void>;
  onMetaCommitted?: (sessionIds: readonly string[]) => void;
  sessions?: readonly LifecycleSessionInfo[];
};

function lifecycleSessionIds(
  flock: Flock,
  sessionId: string,
  sessions?: readonly LifecycleSessionInfo[],
) {
  const childrenByOwner = new Map<string, string[]>();
  function addSession(
    id: string,
    fields: Omit<LifecycleSessionInfo, 'id'>,
    exists: (id: string) => boolean,
  ) {
    const tabOwner = normalizeSessionRowId(fields.parentSessionId);
    let owner = tabOwner ?? resolveLogicalParentRowId(fields);
    if (
      !tabOwner &&
      fields.parentConversationId !== null &&
      !normalizeSessionRowId(fields.parentConversationId) &&
      (!owner || !exists(owner))
    ) {
      owner = normalizeSessionRowId(fields.openedByRootSessionId) ?? undefined;
    }
    if (typeof owner !== 'string' || !owner || owner === id) return;
    const list = childrenByOwner.get(owner);
    if (list) list.push(id);
    else childrenByOwner.set(owner, [id]);
  }
  if (sessions) {
    const ids = new Set(sessions.map((session) => session.id));
    const exists = (id: string) => ids.has(id);
    for (const session of sessions) addSession(session.id, session, exists);
  } else {
    const activeRooms = new Set<string>();
    for (const row of flock.scan({
      start: { kind: 'inclusive', key: ['e', 'session-'] },
      end: { kind: 'exclusive', key: ['e', 'session.'] },
      includeRaw: false,
    })) {
      const room = row.key[1];
      if (
        row.key.length !== 2 ||
        row.value !== true ||
        typeof room !== 'string'
      )
        continue;
      if (sessionIdFromRoom(room)) activeRooms.add(room);
    }
    const fieldsByRoom = new Map<string, Record<string, unknown>>();
    for (const row of flock.scan({
      start: { kind: 'inclusive', key: ['m', 'session-'] },
      end: { kind: 'exclusive', key: ['m', 'session.'] },
      includeRaw: false,
    })) {
      const room = row.key[1];
      if (typeof room !== 'string' || !activeRooms.has(room)) continue;
      let fields = fieldsByRoom.get(room);
      if (!fields) {
        fields = Object.create(null) as Record<string, unknown>;
        fieldsByRoom.set(room, fields);
      }
      if (row.key.length === 2) {
        Object.assign(fields, object(row.value));
      } else if (row.key.length === 3 && typeof row.key[2] === 'string') {
        if (row.value === undefined) delete fields[row.key[2]];
        else fields[row.key[2]] = row.value;
      }
    }
    const exists = (id: string) => activeRooms.has(`session-${id}`);
    for (const room of activeRooms) {
      const id = sessionIdFromRoom(room);
      if (!id) continue;
      const fields = fieldsByRoom.get(room);
      if (!fields) continue;
      addSession(id, fields, exists);
    }
  }
  const result: string[] = [];
  const pending = [sessionId];
  const included = new Set<string>();
  for (let i = 0; i < pending.length; i++) {
    const current = pending[i];
    if (!current || included.has(current)) continue;
    included.add(current);
    result.push(current);
    pending.push(...(childrenByOwner.get(current) ?? []));
  }
  return result;
}

export async function deleteSession(
  args: { sessionId: string; sessionIds: string[] },
  meta: { flock: Flock; client: StreamsClient },
  beforeDelete?: (roostSessionIds: string[]) => Promise<void>,
) {
  if (
    typeof args.sessionId !== 'string' ||
    !args.sessionId ||
    !Array.isArray(args.sessionIds) ||
    !args.sessionIds.every((id) => typeof id === 'string')
  )
    throw new Error('invalid_session');
  const resolveTargets = () => {
    const sessionRows = [
      ...meta.flock.scan({
        start: { kind: 'inclusive', key: ['e', 'session-'] },
        end: { kind: 'exclusive', key: ['e', 'session.'] },
        includeRaw: false,
      }),
      ...meta.flock.scan({
        start: { kind: 'inclusive', key: ['m', 'session-'] },
        end: { kind: 'exclusive', key: ['m', 'session.'] },
        includeRaw: false,
      }),
    ];
    const sessions = projectRows(sessionRows, 'meta').sessions;
    if (!sessions.some((session) => session.id === args.sessionId))
      throw new Error('session_not_found');
    const targets = sessionDeletionTargets(sessions, args.sessionId);
    if (sessionDeletionBlocked(targets)) throw new Error('session_busy');
    if (
      targets.length !== args.sessionIds.length ||
      targets.some((session) => !args.sessionIds.includes(session.id))
    )
      throw new Error('session_delete_targets_changed');
    return targets;
  };
  let targets = resolveTargets();
  const roostIds = targets
    .map((session) => session.id)
    .filter(
      (id) => docFields(meta.flock, `session-${id}`).historyBackend === 'roost',
    );
  if (roostIds.length && beforeDelete) {
    await beforeDelete(roostIds);
    targets = resolveTargets();
  }

  // Stage separately: a failed append must not hide sessions in the live replica.
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    for (const session of targets)
      staged.set(['e', `session-${session.id}`], false);
  });
  return targets.map((session) => session.id);
}

export async function renameSession(
  args: { sessionId: string; title: string },
  meta: { flock: Flock; client: StreamsClient },
) {
  if (typeof args.sessionId !== 'string' || typeof args.title !== 'string')
    throw new Error('invalid_session');
  const title = args.title.trim();
  if (!title || title.length > 200) throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, 'title'], title);
    staged.set(['m', room, 'titleSource'], 'user');
  });
}

/** Web `transferSessionOwner`: rewrites only the owner `userId`, never sharing or visibility. */
export async function setSessionOwner(
  args: { sessionId: string; userId: string },
  meta: { flock: Flock; client: StreamsClient },
) {
  if (typeof args.sessionId !== 'string' || typeof args.userId !== 'string')
    throw new Error('invalid_session');
  const userId = args.userId.trim();
  if (!userId) throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, 'userId'], userId);
  });
}

export async function pinSession(
  args: { sessionId: string; pinned: boolean },
  meta: { flock: Flock; client: StreamsClient },
) {
  if (typeof args.sessionId !== 'string' || typeof args.pinned !== 'boolean')
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, 'isPinned'], args.pinned);
  });
}

export async function markSessionRead(
  args: {
    sessionId: string;
    lastReadAt?: number;
    seenFailedUserMsgId?: string;
  },
  meta: { flock: Flock; client: StreamsClient },
): Promise<{ lastReadAt?: number; lastSeenFailedUserMsgId?: string } | null> {
  const hasReadAt =
    typeof args.lastReadAt === 'number' && Number.isFinite(args.lastReadAt);
  const seenFailedUserMsgId =
    typeof args.seenFailedUserMsgId === 'string' &&
    args.seenFailedUserMsgId.length > 0
      ? args.seenFailedUserMsgId
      : undefined;
  if (
    typeof args.sessionId !== 'string' ||
    !args.sessionId ||
    (!hasReadAt && !seenFailedUserMsgId)
  )
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  const patch: { lastReadAt?: number; lastSeenFailedUserMsgId?: string } = {};
  if (hasReadAt) {
    const current = meta.flock.get(['m', room, 'lastReadAt']);
    if (typeof current !== 'number' || current < args.lastReadAt!) {
      patch.lastReadAt = args.lastReadAt!;
    }
  }
  if (seenFailedUserMsgId) {
    const currentSeen = meta.flock.get(['m', room, 'lastSeenFailedUserMsgId']);
    if (currentSeen !== seenFailedUserMsgId) {
      patch.lastSeenFailedUserMsgId = seenFailedUserMsgId;
    }
  }
  if (
    patch.lastReadAt === undefined &&
    patch.lastSeenFailedUserMsgId === undefined
  )
    return null;
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    if (patch.lastReadAt !== undefined) {
      staged.set(['m', room, 'lastReadAt'], patch.lastReadAt);
    }
    if (patch.lastSeenFailedUserMsgId !== undefined) {
      staged.set(
        ['m', room, 'lastSeenFailedUserMsgId'],
        patch.lastSeenFailedUserMsgId,
      );
    }
  });
  return patch;
}

export async function markSessionUnread(
  args: { sessionId: string },
  meta: { flock: Flock; client: StreamsClient },
) {
  if (typeof args.sessionId !== 'string' || !args.sessionId)
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  const fields = docFields(meta.flock, room);
  const lastMessageAt =
    typeof fields.lastMessageAt === 'number' &&
    Number.isFinite(fields.lastMessageAt)
      ? fields.lastMessageAt
      : undefined;
  const target =
    lastMessageAt !== undefined ? Math.max(0, lastMessageAt - 1) : 0;
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, 'lastReadAt'], target);
  });
}

export async function archiveSession(
  args: { workspaceId: string; sessionId: string; archived: boolean },
  meta: { flock: Flock; client: StreamsClient },
  machines: Map<string, Flock>,
  getGrant: Grant,
  options?: ArchiveSessionOptions,
): Promise<string[]> {
  if (typeof args.sessionId !== 'string' || typeof args.archived !== 'boolean')
    throw new Error('invalid_session');
  const { beforeArchive, onMetaCommitted, sessions } = options ?? {};
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  const ids = lifecycleSessionIds(meta.flock, args.sessionId, sessions);
  if (args.archived && beforeArchive) {
    const roostIds = ids.filter(
      (id) => docFields(meta.flock, `session-${id}`).historyBackend === 'roost',
    );
    if (roostIds.length) {
      await beforeArchive(roostIds);
      const current = lifecycleSessionIds(meta.flock, args.sessionId);
      if (
        !sessionPresent(meta.flock, room) ||
        current.length !== ids.length ||
        current.some((id) => !ids.includes(id))
      )
        throw new Error('session_archive_targets_changed');
    }
  }
  const roots: { id: string; machineId: string }[] = [];
  for (const id of ids) {
    const sessionRoom = `session-${id}`;
    const fields = docFields(meta.flock, sessionRoom);
    if (childTab(fields)) continue;
    const machineId = String(fields.machineId ?? '');
    roots.push({ id, machineId });
  }
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    for (const id of ids) {
      const sessionRoom = `session-${id}`;
      staged.set(['m', sessionRoom, 'isArchived'], args.archived);
      if (args.archived)
        staged.set(['m', sessionRoom, 'status'], { type: 'idle' });
    }
  });
  onMetaCommitted?.(ids);
  // Mirrors desktop: the session flag is the archive; the machine cleanup
  // command is best effort so an offline or unsynced machine cannot block it.
  const queued = new Map<string, string[]>();
  for (const root of roots) {
    if (!root.machineId || !machines.has(root.machineId)) continue;
    const list = queued.get(root.machineId);
    if (list) list.push(root.id);
    else queued.set(root.machineId, [root.id]);
  }
  for (const [machineId, sessionIds] of queued) {
    const machine = machines.get(machineId);
    if (!machine) continue;
    try {
      const client = await clientFor(
        `${args.workspaceId}:mf:${machineId}`,
        getGrant,
      );
      await stageFlockAppend(machine, client, (staged) => {
        for (const id of sessionIds) {
          const key = ['cmd', 'archiveSession', id];
          if (args.archived) staged.set(key, { v: 1, requestedAt: Date.now() });
          else staged.delete(key);
        }
      });
    } catch {
      // Best-effort machine notification; the archived flag in meta is already committed.
    }
  }
  return ids;
}

/**
 * The user's unlink record for one PR (web `unlinkSessionPullRequestFromUi`). It is global
 * for the conversation, hides the PR from every reader at once, and a later link wins.
 */
export async function unlinkPullRequest(
  args: { sessionId: string; url: string },
  meta: { flock: Flock; client: StreamsClient },
  now: () => number = Date.now,
) {
  if (!args.sessionId || typeof args.url !== 'string')
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  const plan = planPullRequestUnlink(
    docFields(meta.flock, room),
    args.url,
    now(),
  );
  if (!plan) throw new Error('pull_request_unlink_unavailable');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, plan.field], plan.value);
  });
}

/** Tab visibility is independent of archive, worktree and agent lifecycle. */
export async function setTabClosed(
  args: { sessionId: string; closed: boolean },
  meta: { flock: Flock; client: StreamsClient },
) {
  if (!args.sessionId || typeof args.closed !== 'boolean')
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', room, 'isTabClosed'], args.closed);
  });
}

/**
 * Stops or resumes collaboration across a conversation tree (Web `setTreeCollaborationStopped`).
 * Fails closed (`collaboration_control_unsupported`) if any target lacks a `machineId` or
 * its machine does not advertise `sessionCollaborationControl >= 1`.
 */
export async function setCollaborationStopped(
  args: { sessionId: string; stopped: boolean },
  meta: { flock: Flock; client: StreamsClient },
  sessions?: readonly LifecycleSessionInfo[],
): Promise<string[]> {
  if (!args.sessionId || typeof args.stopped !== 'boolean')
    throw new Error('invalid_session');
  const room = `session-${args.sessionId}`;
  if (!sessionPresent(meta.flock, room)) throw new Error('session_not_found');
  const ids = lifecycleSessionIds(meta.flock, args.sessionId, sessions);
  const machines = new Set<string>();
  for (const id of ids) {
    const machineId = String(
      docFields(meta.flock, `session-${id}`).machineId ?? '',
    ).trim();
    if (!machineId) throw new Error('collaboration_control_unsupported');
    machines.add(machineId);
  }
  for (const machineId of machines) {
    const machineFields = docFields(meta.flock, `machine-${machineId}`);
    const caps = object(machineFields.protocolCapabilities);
    const version = Number(caps.sessionCollaborationControl ?? 0);
    if (!Number.isFinite(version) || version < 1) {
      throw new Error('collaboration_control_unsupported');
    }
  }
  // Single atomic Flock append commits the entire conversation tree together.
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    for (const id of ids) {
      staged.set(['m', `session-${id}`, 'collaborationStopped'], args.stopped);
    }
  });
  return ids;
}
