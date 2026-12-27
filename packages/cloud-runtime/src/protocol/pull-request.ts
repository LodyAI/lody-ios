import type {
  PullRequestLink,
  PullRequestReference,
} from '../models/pull-request.ts';

type Fields = Record<string, unknown>;
type LinkRecord = { k: 'l' | 'u'; o: 's' | 'u' | 'a'; t: number };

/** Lody `MAX_SESSION_PULL_REQUEST_LINKS`. */
const MAX_LINKS = 32;
const LINK_PREFIX = 'prLink:';
const CHECK_PREFIX = 'prLinkCheck:';
const STATUSES = ['draft', 'open', 'closed', 'merged'] as const;
const GITHUB_SEGMENT_OWNER = /^[A-Za-z0-9][A-Za-z0-9-]{0,38}$/;
const GITHUB_SEGMENT_REPO = /^[A-Za-z0-9_.-]{1,100}$/;
const GITLAB_SEGMENT = /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/;

export type PullRequestUrlParts = {
  provider: 'github' | 'gitlab';
  baseUrl: string;
  repository: string;
  number: number;
  url: string;
  key: string;
};

function knownGitLabBaseUrls(meta?: Fields): string[] {
  const urls: string[] = [];
  const project =
    meta?.project && typeof meta.project === 'object'
      ? (meta.project as Fields)
      : undefined;
  const remoteRepo =
    project?.remoteRepo && typeof project.remoteRepo === 'object'
      ? (project.remoteRepo as Fields)
      : undefined;
  if (
    remoteRepo?.provider === 'gitlab' &&
    typeof remoteRepo.baseUrl === 'string' &&
    remoteRepo.baseUrl.trim()
  ) {
    urls.push(remoteRepo.baseUrl.trim().replace(/\/+$/, ''));
  }
  return urls;
}

/**
 * Lody `parsePullRequestUrl` (GitHub PRs and GitLab MRs): the case-folded canonical URL is
 * the identity of every link record (`prLink:<key>`).
 */
export function pullRequestUrlParts(
  url: string,
  meta?: Fields,
): PullRequestUrlParts | null {
  const trimmed = url.trim();
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password) return null;
  const host = parsed.hostname.toLowerCase();
  if (parsed.protocol === 'https:' && host === 'github.com') {
    const match = /^\/([^/]+)\/([^/]+)\/pull\/(\d+)(?:\/|$)/.exec(
      parsed.pathname,
    );
    const owner = match?.[1]?.trim();
    const repo = match?.[2]?.trim();
    const number = Number(match?.[3]);
    if (
      !owner ||
      !repo ||
      !GITHUB_SEGMENT_OWNER.test(owner) ||
      !GITHUB_SEGMENT_REPO.test(repo) ||
      repo === '.' ||
      repo === '..' ||
      !Number.isSafeInteger(number) ||
      number <= 0
    )
      return null;
    const canonical = `https://github.com/${owner}/${repo}/pull/${number}`;
    return {
      provider: 'github',
      baseUrl: 'https://github.com',
      repository: `${owner}/${repo}`,
      number,
      url: canonical,
      key: canonical.toLowerCase(),
    };
  }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') return null;
  const mrMatch = /^(\/.+?)\/-\/merge_requests\/([1-9]\d*)(?:\/|$)/.exec(
    parsed.pathname,
  );
  if (!mrMatch) return null;
  const rawFullPath = mrMatch[1]!.replace(/^\/+|\/+$/g, '');
  const number = Number(mrMatch[2]);
  if (!Number.isSafeInteger(number) || number <= 0) return null;
  const origin = `${parsed.protocol}//${parsed.host.toLowerCase()}`;
  let baseUrl = origin;
  let repoPath = rawFullPath;
  for (const known of knownGitLabBaseUrls(meta)) {
    let knownUrl: URL;
    try {
      knownUrl = new URL(known);
    } catch {
      continue;
    }
    if (
      knownUrl.protocol !== parsed.protocol ||
      knownUrl.host.toLowerCase() !== parsed.host.toLowerCase()
    )
      continue;
    const basePath = knownUrl.pathname.replace(/^\/+|\/+$/g, '');
    if (
      basePath &&
      rawFullPath.toLowerCase().startsWith(`${basePath.toLowerCase()}/`)
    ) {
      baseUrl = `${origin}/${basePath}`;
      repoPath = rawFullPath.slice(basePath.length + 1);
      break;
    }
  }
  const segments = repoPath.split('/').filter(Boolean);
  if (
    segments.length < 2 ||
    segments.some(
      (segment) =>
        segment === '.' || segment === '..' || !GITLAB_SEGMENT.test(segment),
    )
  )
    return null;
  const normalizedRepo = segments.join('/');
  const canonical = `${baseUrl}/${normalizedRepo}/-/merge_requests/${number}`;
  return {
    provider: 'gitlab',
    baseUrl,
    repository: normalizedRepo,
    number,
    url: canonical,
    key: canonical.toLowerCase(),
  };
}

function linkRecord(value: unknown): LinkRecord | null {
  if (!value || typeof value !== 'object') return null;
  const record = value as Partial<LinkRecord>;
  return (record.k === 'l' || record.k === 'u') &&
    (record.o === 's' || record.o === 'u' || record.o === 'a') &&
    typeof record.t === 'number' &&
    Number.isFinite(record.t)
    ? { k: record.k, o: record.o, t: record.t }
    : null;
}

const linkOf = (meta: Fields | undefined, url: string) => {
  const key = pullRequestUrlParts(url, meta)?.key;
  return key ? linkRecord(meta?.[LINK_PREFIX + key]) : null;
};

/**
 * Lody `readPullRequestLifecycle`: the newest provider revision of the machine and webhook
 * registers, the machine's live read winning a tie.
 */
function lifecycleStatus(
  meta: Fields | undefined,
  canonicalUrl: string,
): PullRequestReference['status'] | undefined {
  const url = canonicalUrl.toLowerCase();
  let best: { s: PullRequestReference['status']; u: number } | undefined;
  for (const source of ['machine', 'webhook']) {
    const raw = meta?.[`prLifecycle:${source}:${url}`] as
      { s?: unknown; u?: unknown } | undefined;
    if (
      !raw ||
      typeof raw !== 'object' ||
      !STATUSES.includes(raw.s as PullRequestReference['status']) ||
      typeof raw.u !== 'number' ||
      !Number.isSafeInteger(raw.u) ||
      raw.u <= 0
    )
      continue;
    if (!best || raw.u > best.u)
      best = { s: raw.s as PullRequestReference['status'], u: raw.u };
  }
  return best?.s;
}

/**
 * Lody `resolveSessionPullRequests`: membership and order come only from the association
 * list; a URL whose newest link record is an unlink is hidden before the machine removes
 * it, and the lifecycle registers override a stale association status.
 */
export function pullRequestReferences(
  value: unknown,
  states?: unknown,
  meta?: Fields,
): PullRequestReference[] {
  if (!Array.isArray(value)) return [];
  const seen = new Set<string>();
  return value.flatMap((raw): PullRequestReference[] => {
    if (
      !raw ||
      typeof raw.url !== 'string' ||
      !['open', 'closed', 'merged', 'draft'].includes(raw.status)
    )
      return [];
    const trimmed = raw.url.trim();
    let parsed: URL;
    try {
      parsed = new URL(trimmed);
    } catch {
      return [];
    }
    if (parsed.search || parsed.hash) return [];
    const parts = pullRequestUrlParts(trimmed, meta);
    if (!parts) return [];
    // Associated URLs must be canonical PR/MR paths without trailing subpaths.
    const cleanRawPath = parsed.pathname.replace(/\/+$/, '');
    const expectedPath = new URL(parts.url).pathname;
    if (cleanRawPath.toLowerCase() !== expectedPath.toLowerCase()) return [];
    if (seen.has(parts.key)) return [];
    seen.add(parts.key);
    if (linkOf(meta, parts.url)?.k === 'u') return [];
    const stateRecord =
      states && typeof states === 'object'
        ? ((states as Record<string, { s?: unknown; m?: unknown }>)[raw.url] ??
          (states as Record<string, { s?: unknown; m?: unknown }>)[parts.url])
        : undefined;
    const state = stateRecord?.s;
    const mergeState = stateRecord?.m;
    const status = lifecycleStatus(meta, parts.url) ?? raw.status;
    // Lody `resolveSessionPullRequestDisplayStatus`: the merge queue mark describes only an open
    // PR; a merged, closed or draft status wins over a stale `q`.
    const merge =
      typeof mergeState === 'string' &&
      (['c', 'b', 'd', 'h', 'u'].includes(mergeState) ||
        (mergeState === 'q' && status === 'open'))
        ? (mergeState as PullRequestReference['merge'])
        : undefined;
    const ci =
      typeof state === 'string' && ['s', 'f', 'p', 'e', 'x'].includes(state)
        ? (state as PullRequestReference['ci'])
        : undefined;
    return [
      {
        url: parts.url,
        repository: parts.repository,
        number: parts.number,
        status,
        ...(parts.provider === 'gitlab'
          ? { provider: 'gitlab' as const, baseUrl: parts.baseUrl }
          : {}),
        ci,
        merge,
      },
    ];
  });
}

/**
 * Lody `resolveSessionPullRequestLinkList`'s pending tail: links the machine has not turned
 * into associations yet, oldest first, each with why it is not listed as a PR.
 */
export function pullRequestLinks(
  meta: Fields | undefined,
  associated: readonly PullRequestReference[],
): PullRequestLink[] {
  const known = new Set(associated.map((pr) => pr.url.toLowerCase()));
  const records: (PullRequestLink & { at: number; key: string })[] = [];
  for (const [field, value] of Object.entries(meta ?? {})) {
    if (!field.startsWith(LINK_PREFIX)) continue;
    const key = field.slice(LINK_PREFIX.length);
    const link = linkRecord(value);
    if (!key || link?.k !== 'l' || known.has(key)) continue;
    const parts = pullRequestUrlParts(key, meta);
    const check = meta?.[CHECK_PREFIX + key] as
      { r?: unknown; t?: unknown } | undefined;
    const unreadable =
      !!check &&
      check.r === 'u' &&
      typeof check.t === 'number' &&
      check.t >= link.t;
    records.push({
      url: parts?.url ?? key,
      ...(parts ? { repository: parts.repository, number: parts.number } : {}),
      reason: !parts ? 'unsupported' : unreadable ? 'unreadable' : 'checking',
      at: link.t,
      key,
    });
  }
  return records
    .sort((a, b) => a.at - b.at || a.key.localeCompare(b.key))
    .map(({ at: _at, key: _key, ...link }) => link);
}

/**
 * Lody `planSessionPullRequestUnlink`: the user's own unlink record. Native never writes
 * `pullRequests`; the machine's reconciler drops the association once it reads this.
 */
export function planPullRequestUnlink(
  meta: Fields | undefined,
  url: string,
  nowMs: number,
): { field: string; value: LinkRecord } | null {
  const parts = pullRequestUrlParts(url, meta);
  if (!parts) return null;
  const field = LINK_PREFIX + parts.key;
  const existing = Object.entries(meta ?? {}).filter(
    ([name, value]) => name.startsWith(LINK_PREFIX) && linkRecord(value),
  );
  if (
    !existing.some(([name]) => name === field) &&
    existing.length >= MAX_LINKS
  )
    return null;
  const previous = linkRecord(meta?.[field]);
  // Clock skew between writers must not let a new intent lose to an older record.
  const t = Math.max(Math.floor(nowMs), (previous?.t ?? 0) + 1);
  return { field, value: { k: 'u', o: 'u', t } };
}
