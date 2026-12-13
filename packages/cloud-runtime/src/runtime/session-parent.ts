import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import type { Session } from '../models/catalog.ts';
import { resolveLogicalParentRowId } from '../protocol/lody-shared/status-view/index.ts';
import { stageFlockAppend } from './flock-stage.ts';
import { sessionPermissions, type StatusViewSources } from './status-view.ts';

/**
 * Changing a conversation's logical parent (`parentConversationId`), with the
 * validation desktop runs before writing it: a port of Lody
 * `packages/shared/src/session-relations.ts` (`validateSetParentConversation`,
 * `filterValidParentConversationCandidates`) over catalog sessions, which name
 * `isArchived` `archived`. That module cannot be vendored: it imports
 * `SessionMeta` from `../schema`. Its parent rule is the vendored
 * `resolveLogicalParentRowId`.
 */

type Relation = Pick<
  Session,
  | 'id'
  | 'archived'
  | 'parentSessionId'
  | 'parentConversationId'
  | 'openedBySessionId'
>;

export type SetParentConversationErrorCode =
  | 'session_not_found'
  | 'session_archived'
  | 'child_tab_unsupported'
  | 'parent_not_found'
  | 'parent_archived'
  | 'self_parent'
  | 'cycle';

export type SetParentConversationValidation =
  | { ok: true; resolvedParentId: string | null }
  | { ok: false; error: { code: SetParentConversationErrorCode } };

const id = (value: string | null | undefined) => {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
};

/** The conversation owning `sessionId` (itself, or a Tab's owner); undefined if missing or cyclic. */
function rootConversation<T extends Relation>(
  sessionId: string,
  byId: ReadonlyMap<string, T>,
): T | undefined {
  let current: string | undefined = sessionId;
  const seen = new Set<string>();
  while (current && !seen.has(current)) {
    seen.add(current);
    const session = byId.get(current);
    if (!session) return undefined;
    const owner = id(session.parentSessionId);
    if (!owner) return session;
    current = owner;
  }
  return undefined;
}

const failure = (
  code: SetParentConversationErrorCode,
): SetParentConversationValidation => ({ ok: false, error: { code } });

export function validateSetParentConversation(args: {
  sessionId: string;
  parentConversationId: string | null;
  sessions: readonly Relation[];
}): SetParentConversationValidation {
  const byId = new Map(args.sessions.map((s) => [s.id, s]));
  const session = byId.get(args.sessionId);
  if (!session) return failure('session_not_found');
  if (session.archived) return failure('session_archived');
  if (id(session.parentSessionId)) return failure('child_tab_unsupported');
  if (args.parentConversationId === null)
    return { ok: true, resolvedParentId: null };
  const target = id(args.parentConversationId);
  if (!target) return failure('parent_not_found');
  const parent = rootConversation(target, byId);
  if (!parent) return failure('parent_not_found');
  if (parent.archived) return failure('parent_archived');
  if (parent.id === args.sessionId) return failure('self_parent');
  const visited = new Set([parent.id]);
  let cursor = resolveLogicalParentRowId(parent);
  while (cursor) {
    const root = rootConversation(cursor, byId)?.id ?? cursor;
    if (root === args.sessionId) return failure('cycle');
    if (visited.has(root)) break;
    visited.add(root);
    const next = byId.get(root);
    cursor = next ? resolveLogicalParentRowId(next) : undefined;
  }
  return { ok: true, resolvedParentId: parent.id };
}

/** Open root conversations that can become `sessionId`'s parent without a self-reference or cycle. */
export function parentConversationCandidates<T extends Relation>(
  sessionId: string,
  sessions: readonly T[],
): T[] {
  const byId = new Map(sessions.map((s) => [s.id, s]));
  const target = byId.get(sessionId);
  if (!target || target.archived || id(target.parentSessionId)) return [];
  const childrenByRoot = new Map<string, string[]>();
  for (const session of sessions) {
    const parent = resolveLogicalParentRowId(session);
    if (!parent) continue;
    const parentRoot = rootConversation(parent, byId)?.id ?? parent;
    const childRoot = rootConversation(session.id, byId)?.id ?? session.id;
    const siblings = childrenByRoot.get(parentRoot);
    if (siblings) siblings.push(childRoot);
    else childrenByRoot.set(parentRoot, [childRoot]);
  }
  const excluded = new Set([sessionId]);
  for (const root of excluded)
    for (const child of childrenByRoot.get(root) ?? []) excluded.add(child);
  return sessions.filter(
    (s) => !s.archived && !id(s.parentSessionId) && !excluded.has(s.id),
  );
}

/**
 * Validates and writes `parentConversationId` (`null` detaches) as one meta field
 * row, as desktop's `upsertDocMeta` does. Both conversations need the
 * session-management guard; a read-only member is refused. Returns the rows
 * written.
 */
export async function applyParentConversation(
  sources: StatusViewSources,
  meta: { flock: Flock; client: StreamsClient },
  sessionId: string,
  parentConversationId: string | null,
): Promise<number> {
  const sessions = sources.catalog.sessions;
  const validation = validateSetParentConversation({
    sessionId,
    parentConversationId,
    sessions,
  });
  if (!validation.ok) throw new Error(validation.error.code);
  const parent = validation.resolvedParentId;
  const manages = (target: string) => {
    const session = sessions.find((s) => s.id === target);
    return (
      !!session &&
      sessionPermissions(
        session,
        sources.catalog,
        sources.machineCatalogs,
        sources.userId,
      ).canManage
    );
  };
  if (
    sources.readOnly ||
    !manages(sessionId) ||
    (parent !== null && !manages(parent))
  )
    throw new Error('forbidden');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', `session-${sessionId}`, 'parentConversationId'], parent);
  });
  return 1;
}
