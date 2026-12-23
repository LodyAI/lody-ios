import { projectAgentUsage, legacyAgentQuotas } from './agent-usage.ts';
import { pullRequestLinks, pullRequestReferences } from './pull-request.ts';
import { projectRunOf } from './project-run.ts';
import type {
  Catalog,
  Project,
  Session,
  SessionAutoDelivery,
} from '../models/catalog.ts';

export type {
  Catalog,
  Project,
  Session,
  SessionAutoDelivery,
} from '../models/catalog.ts';

/** A connected repository can host its first session without a catalog entry. */
export function githubProject(repo: string): Project | undefined {
  if (
    repo.trim() !== repo ||
    !/^[A-Za-z0-9][A-Za-z0-9-]{0,38}\/[A-Za-z0-9_.-]{1,100}$/.test(repo) ||
    ['.', '..'].includes(repo.split('/')[1]!)
  )
    return undefined;
  return {
    id: `github:${repo}`,
    name: repo,
    machineId: '',
    rootPath: '',
    repoFullName: repo,
  };
}

export function keepRepos(
  next: Catalog,
  previous: { projects: readonly Pick<Project, 'id' | 'repoFullName'>[] },
): Catalog {
  const known = new Map(
    previous.projects.flatMap((p) =>
      p.repoFullName ? [[p.id, p.repoFullName] as const] : [],
    ),
  );
  return {
    ...next,
    projects: next.projects.map((p) => {
      const repo = known.get(p.id);
      return p.repoFullName || !repo ? p : { ...p, repoFullName: repo };
    }),
  };
}

type Row = { key: unknown[]; value?: unknown };
const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
const text = (value: unknown): string =>
  typeof value === 'string' ? value : '';
/** A `projectRun`'s GitHub member repositories, in member order. */
const runRepositories = (value: unknown): string[] => {
  const members = Object.values(object(value))
    .map(object)
    .sort((a, b) => (stamp(a.o) ?? 0) - (stamp(b.o) ?? 0));
  const repos = members.flatMap((member) => {
    const src = object(member.src);
    const repo = text(src.repoFullName).trim();
    return src.kind === 'github' && repo ? [repo] : [];
  });
  return [...new Set(repos)];
};
const stamp = (value: unknown): number | undefined =>
  typeof value === 'number' && Number.isFinite(value) ? value : undefined;
/**
 * A tri-state metadata field: an explicit `null` is kept (it carries meaning), an
 * invalid or missing value leaves the key out so the host sees it as absent.
 */
const nullableField = <K extends string, T>(
  key: K,
  value: unknown,
  read: (value: unknown) => T | undefined,
): { [P in K]?: T | null } => {
  if (value === null) return { [key]: null } as { [P in K]?: T | null };
  const parsed = read(value);
  return (parsed === undefined ? {} : { [key]: parsed }) as {
    [P in K]?: T | null;
  };
};
const modelOf = (value: unknown): Session['lastModel'] => {
  if (value === null) return null;
  if (!value || typeof value !== 'object' || Array.isArray(value)) return;
  const model = object(value);
  return {
    modelId: text(model.modelId).trim() || undefined,
    name: text(model.name).trim() || undefined,
  };
};
const contextWindowOf = (value: unknown): Session['contextWindowUsage'] => {
  const usage = object(value);
  const size = stamp(usage.size);
  if (size === undefined || size <= 0) return;
  return { size, used: Math.max(0, stamp(usage.used) ?? 0) };
};
const remoteRepoOf = (value: unknown): Project['remoteRepo'] => {
  const raw = object(value);
  const provider = raw.provider;
  if (provider !== 'github' && provider !== 'gitlab') return undefined;
  const rawBase = text(raw.baseUrl).trim();
  const rawPath = text(raw.repoPath)
    .trim()
    .replace(/^\/+|\/+$/g, '')
    .replace(/\.git$/i, '');
  if (!rawBase || !rawPath) return undefined;
  let parsed: URL;
  try {
    parsed = new URL(rawBase);
  } catch {
    return undefined;
  }
  if (
    (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') ||
    !parsed.hostname ||
    parsed.username ||
    parsed.password ||
    parsed.search ||
    parsed.hash
  )
    return undefined;
  const pathname = parsed.pathname.replace(/\/+$/g, '');
  const origin = `${parsed.protocol}//${parsed.host.toLowerCase()}`;
  const baseUrl =
    pathname && pathname !== '/' ? `${origin}${pathname}` : origin;
  const segments = rawPath.split('/').filter(Boolean);
  if (
    segments.length < 2 ||
    (provider === 'github' && segments.length !== 2) ||
    segments.some(
      (s) =>
        s === '.' || s === '..' || !/^[A-Za-z0-9_][A-Za-z0-9_.-]*$/.test(s),
    )
  )
    return undefined;
  return { provider, baseUrl, repoPath: segments.join('/') };
};
const diffOf = (value: unknown) => {
  const change = object(object(value).allChange);
  const add = stamp(change.add) ?? 0,
    del = stamp(change.del) ?? 0;
  const files = stamp(change.files);
  return files !== undefined || add || del
    ? { add, del, ...(files === undefined ? {} : { files }) }
    : undefined;
};
const AUTO_DELIVERY_STATES = new Set<SessionAutoDelivery['state']>([
  'pr',
  'ci',
  'fix',
  'conflict',
  'merge',
  'ready',
  'merged',
  'stalled',
]);
const positiveInt = (value: unknown): number | undefined =>
  typeof value === 'number' && Number.isInteger(value) && value > 0
    ? value
    : undefined;
const autoDeliveryOf = (value: unknown): SessionAutoDelivery | undefined => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return;
  const raw = object(value);
  const state = text(raw.state).trim() as SessionAutoDelivery['state'];
  if (!AUTO_DELIVERY_STATES.has(state)) return;
  const updatedAt = stamp(raw.updatedAt);
  const attempt = positiveInt(raw.attempt);
  const reason = text(raw.reason).trim() || undefined;
  const blockReason = text(raw.blockReason).trim() || undefined;
  const prUrl = text(raw.prUrl).trim() || undefined;
  const prIndex = positiveInt(raw.prIndex);
  const prTotal = positiveInt(raw.prTotal);
  return {
    state,
    ...(attempt !== undefined ? { attempt } : {}),
    ...(reason !== undefined ? { reason } : {}),
    ...(blockReason !== undefined ? { blockReason } : {}),
    ...(prUrl !== undefined ? { prUrl } : {}),
    ...(prIndex !== undefined ? { prIndex } : {}),
    ...(prTotal !== undefined ? { prTotal } : {}),
    updatedAt: updatedAt !== undefined && updatedAt >= 0 ? updatedAt : 0,
  };
};
export function projectRows(
  rows: Row[],
  mode: string,
  labels = {
    untitled: 'Untitled session',
    unknown: 'Unknown',
    local: 'Local project',
  },
): Catalog {
  const agentUsage: NonNullable<Catalog['agentUsage']> = {};
  const projects: Project[] = [],
    sessions: Session[] = [],
    machineIds = new Set<string>(),
    machineNames: Record<string, string> = {},
    machineOs: Record<string, string> = {},
    machineSimulators: NonNullable<Catalog['machineSimulators']> = {},
    machineEmulators: NonNullable<Catalog['machineEmulators']> = {},
    machineCapabilities: NonNullable<Catalog['machineCapabilities']> = {},
    machineOwners: NonNullable<Catalog['machineOwners']> = {};
  if (mode !== 'meta') {
    const deleted = new Set<string>();
    for (const row of rows) {
      if (
        row.key[0] === 'cmd' &&
        row.key[1] === 'deleteLocalProject' &&
        row.value !== undefined
      ) {
        const id = text(row.key[2]);
        if (id) deleted.add(id);
      }
    }
    for (const row of rows) {
      if (row.key[0] !== 'localProject' || row.value === undefined) continue;
      const value = object(row.value),
        id = text(row.key[1]);
      if (!id || deleted.has(id) || value.standaloneVisible === false) continue;
      const remoteRepo = remoteRepoOf(value.remoteRepo);
      const githubRepo = text(value.githubRepoFullName).trim();
      projects.push({
        id: `${mode}:local:${id}`,
        machineId: mode,
        name: text(value.name) || id,
        rootPath: text(value.rootPath),
        ...(remoteRepo
          ? { remoteRepo }
          : githubRepo
            ? {
                remoteRepo: {
                  provider: 'github',
                  baseUrl: 'https://github.com',
                  repoPath: githubRepo,
                },
              }
            : {}),
      });
    }
    return {
      projects,
      sessions,
      machineIds: [],
      machineNames,
      agentUsage: { [mode]: projectAgentUsage(rows, mode) },
    };
  }
  const active = new Set<string>();
  const metadata = new Map<string, Record<string, unknown>>();
  for (const row of rows) {
    const id = text(row.key[1]);
    if (row.key[0] === 'e' && row.value === true) active.add(id);
    if (row.key[0] !== 'm' || !id) continue;
    const fields =
      metadata.get(id) ?? (Object.create(null) as Record<string, unknown>);
    if (row.key.length === 2) Object.assign(fields, object(row.value));
    else if (typeof row.key[2] === 'string') {
      if (row.value === undefined) delete fields[row.key[2]];
      else fields[row.key[2]] = row.value;
    }
    metadata.set(id, fields);
  }
  for (const [id, value] of metadata) {
    if (!active.has(id)) continue;
    if (id.startsWith('machine-')) {
      const machineId = id.slice(8);
      agentUsage[machineId] = {
        configs: [],
        quotas: legacyAgentQuotas(value.raceLimits),
      };
      machineIds.add(machineId);
      const name = text(value.name);
      if (name) machineNames[machineId] = name;
      const os = text(value.os);
      if (os) machineOs[machineId] = os;
      const owner = text(value.ownerUserId);
      if (owner) machineOwners[machineId] = owner;
      const caps = object(value.protocolCapabilities);
      const numericCaps: Record<string, number> = {};
      for (const [capKey, capValue] of Object.entries(caps)) {
        if (typeof capValue === 'number' && Number.isFinite(capValue)) {
          numericCaps[capKey] = capValue;
        }
      }
      if (Object.keys(numericCaps).length > 0) {
        machineCapabilities[machineId] = numericCaps;
      }
      if (value.os === 'darwin')
        machineSimulators[machineId] =
          Number(caps.iosSimulator) >= 1 ? 'available' : 'upgrade-required';
      // Android preview has no OS gate; an old CLI simply does not offer it.
      if (Number(caps.androidEmulator) >= 1)
        machineEmulators[machineId] = 'available';
      // Match the CLI's legacy metadata + machine Flock project merge.
      for (const [localId, item] of Object.entries(
        object(value.localProjects),
      )) {
        const project = object(item);
        if (project.standaloneVisible === false) continue;
        const remoteRepo = remoteRepoOf(project.remoteRepo);
        const githubRepo = text(project.githubRepoFullName).trim();
        projects.push({
          id: `${machineId}:local:${localId}`,
          machineId,
          name: text(project.name) || localId,
          rootPath: text(project.rootPath),
          ...(remoteRepo
            ? { remoteRepo }
            : githubRepo
              ? {
                  remoteRepo: {
                    provider: 'github',
                    baseUrl: 'https://github.com',
                    repoPath: githubRepo,
                  },
                }
              : {}),
        });
      }
    }
    if (!id.startsWith('session-') || id.startsWith('session-comment-'))
      continue;
    const machineId = text(value.machineId),
      project = object(value.project);
    const localId = text(project.localProjectId),
      repo = text(project.repoFullName) || text(value.repoFullName);
    // A multi-repository project's session lists under its group (web `projectRun.id`),
    // ahead of the legacy `project` that names only its first member.
    const run = object(value.projectRun),
      runId = text(run.id);
    const projectId = runId
      ? `group:${runId}`
      : project.kind === 'local' && localId
        ? `${machineId}:local:${localId}`
        : repo
          ? `github:${repo}`
          : `${machineId}:unassigned`;
    const pullRequests = pullRequestReferences(
      value.pullRequests,
      value.pullRequestState,
      value,
    );
    const links = pullRequestLinks(value, pullRequests);
    const projectRun = runId ? projectRunOf(run, pullRequests) : undefined;
    const autoDelivery = autoDeliveryOf(value.autoDelivery);
    sessions.push({
      lastModel: modelOf(value.lastModel),
      contextWindowUsage: contextWindowOf(value.contextWindowUsage),
      cliType: text(value.cliType),
      agentType: text(value.agentType),
      resume: text(value.acpSessionId),
      id: text(value.id) || id.slice(8),
      openedBySessionId: text(value.openedBySessionId).trim() || undefined,
      openedByRootSessionId:
        text(value.openedByRootSessionId).trim() || undefined,
      ...nullableField(
        'parentConversationId',
        value.parentConversationId,
        (v) => text(v).trim() || undefined,
      ),
      parentSessionId: text(value.parentSessionId).trim() || undefined,
      childSessionPlacement:
        text(value.childSessionPlacement).trim() || undefined,
      machineId,
      title: text(value.title) || labels.untitled,
      status:
        text(value.status) || text(object(value.status).type) || labels.unknown,
      archived: value.isArchived === true,
      isTabClosed: value.isTabClosed === true,
      pinned: value.isPinned === true,
      pinSectionId: text(value.pinSectionId).trim() || undefined,
      orderKey: text(value.orderKey) || undefined,
      snoozedUntil: stamp(value.snoozedUntil),
      settledAt: stamp(value.settledAt),
      focusRestoredAt: stamp(value.focusRestoredAt),
      userId: text(value.userId) || undefined,
      agentConfigId: text(value.agentConfigId) || undefined,
      agentRoleId: text(value.agentRoleId).trim() || undefined,
      projectId,
      createdAt: text(value.createdAt),
      latestUserMsgId: text(value.latestUserMsgId) || undefined,
      lastMessageAt: stamp(value.lastMessageAt),
      ...nullableField('unreadMessageAt', value.unreadMessageAt, stamp),
      lastReadAt: stamp(value.lastReadAt),
      lastRunningSeen: stamp(value.lastRunningSeen),
      awaitingUserSince: stamp(value.awaitingUserSince),
      lastHandledUserMsgId: text(value.lastHandledUserMsgId) || undefined,
      lastFailedUserMsgId: text(value.lastFailedUserMsgId) || undefined,
      lastSeenFailedUserMsgId: text(value.lastSeenFailedUserMsgId) || undefined,
      branchName: text(value.branchName) || undefined,
      baseBranch:
        text(value.baseBranch).trim() ||
        text(project.branch).trim() ||
        undefined,
      iosSimulatorPreviewRequestId:
        text(value.iosSimulatorPreviewRequestId) || undefined,
      androidEmulatorPreviewRequestId:
        text(value.androidEmulatorPreviewRequestId) || undefined,
      pullRequests,
      ...(links.length ? { pullRequestLinks: links } : {}),
      diff: diffOf(value.diffStats),
      workspaceDirty: value.workspaceDirty === true || undefined,
      workspaceUnpushed: value.workspaceUnpushed === true || undefined,
      ...(autoDelivery ? { autoDelivery } : {}),
      ...(projectRun ? { projectRun } : {}),
    });
    if (runId) {
      const repositories = runRepositories(run.members);
      projects.push({
        id: projectId,
        machineId,
        name: text(run.name) || labels.local,
        rootPath: '',
        ...(repositories.length ? { repositories } : {}),
      });
    } else if (localId || repo) {
      const githubRepo = repo || text(project.githubRepoFullName);
      const remoteRepo = remoteRepoOf(project.remoteRepo);
      projects.push({
        id: projectId,
        machineId,
        name: repo || labels.local,
        rootPath: '',
        ...(githubRepo ? { repoFullName: githubRepo } : {}),
        ...(remoteRepo ? { remoteRepo } : {}),
      });
    }
  }
  const unique = new Map<string, Project>();
  for (const p of projects) {
    const first = unique.get(p.id);
    if (!first) unique.set(p.id, p);
    else {
      // Group sessions may freeze different member sets; the project knows them all.
      const repositories = [
        ...new Set([...(first.repositories ?? []), ...(p.repositories ?? [])]),
      ];
      unique.set(p.id, {
        ...first,
        ...(!first.repoFullName && p.repoFullName
          ? { repoFullName: p.repoFullName }
          : {}),
        ...(!first.remoteRepo && p.remoteRepo
          ? { remoteRepo: p.remoteRepo }
          : {}),
        ...(repositories.length ? { repositories } : {}),
      });
    }
  }
  return {
    projects: [...unique.values()],
    sessions,
    machineIds: [...machineIds],
    machineNames,
    machineOs,
    machineSimulators,
    machineEmulators,
    machineCapabilities,
    machineOwners,
    agentUsage,
  };
}
