import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { RpcReply } from './machine-rpc';
import { sealRpcSecret, withRpcSecretRecipient } from './rpc-secret.ts';
import type { RpcSecretRecipient } from './rpc-secret.ts';

/**
 * Client of a computer's `machine/git-host-control` request (GitLab instances), matching the
 * desktop's sealed exchange in LodyAI/Lody `workspace-machine-rpc-facade.ts`
 * (`executeSealedMachineRpc`): `prepare` returns a one-minute machine key, `execute` carries the
 * operation sealed to it and returns the result sealed to a request-scoped phone key. Both
 * envelopes bind `[method, workspaceId, machineId, requestId, runtimeNonce]`, so a token typed on
 * the phone is readable only by that computer for that one request.
 */
export const GIT_HOST_CONTROL_METHOD = 'machine/git-host-control';
const RESPONSE_TYPE = 'machine/git-host-control_response';

type Obj = Record<string, unknown>;
const object = (value: unknown): Obj =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Obj)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');

export type GitHostPullRequestListState = 'open' | 'merged' | 'closed' | 'all';

export type GitHostPullRequestsUnavailableReason =
  | 'gh_missing'
  | 'gh_not_authenticated'
  | 'gitlab_unconfigured'
  | 'gitlab_unauthenticated'
  | 'permission_denied';

export type GitHostOperation =
  | { action: 'list'; probe?: boolean }
  | { action: 'discover'; probe?: boolean }
  | { action: 'upsert'; input: Obj }
  | { action: 'test'; instanceId: string }
  | { action: 'remove'; instanceId: string }
  | { action: 'list-repos'; perPage?: number }
  | {
      action: 'list-github-prs';
      repoFullName: string;
      states?: GitHostPullRequestListState;
      limit?: number;
    }
  | {
      action: 'list-gitlab-mrs';
      remoteRepo: { provider: 'gitlab'; baseUrl: string; repoPath: string };
      states?: GitHostPullRequestListState;
      limit?: number;
    };

export type GitHostRpc = (
  method: string,
  params: Obj,
  timeoutMs: number,
) => Promise<RpcReply>;

export type GitHostMachine = {
  id: string;
  name: string;
  os: string;
  online: boolean;
  outdated: boolean;
  prListSupported: boolean;
  e2eeRemoteControl: boolean;
};

/** Host control needs `gitHostControl` 1 and sealed v2 requests (`rpcSecretV2`). */
export function supportsGitHostControl(protocol: unknown): boolean {
  const value = object(protocol);
  return Number(value.gitHostControl) >= 1 && Number(value.rpcSecretV2) >= 1;
}

/** GitLab managed repository listing needs `gitHostControl` 2 (and sealed v2 for plaintext). */
export function supportsGitHostRepoList(
  protocol: unknown,
  encrypted = false,
): boolean {
  const value = object(protocol);
  if (!(Number(value.gitHostControl) >= 2)) return false;
  return encrypted
    ? Number(value.e2eeRemoteControl) >= 1
    : Number(value.rpcSecretV2) >= 1;
}

/** PR/MR overview listing needs `gitHostControl` 3 (plus `e2eeRemoteControl` in E2EE or `rpcSecretV2` in plaintext). */
export function supportsGitHostPrList(
  protocol: unknown,
  encrypted = false,
): boolean {
  const value = object(protocol);
  if (!(Number(value.gitHostControl) >= 3)) return false;
  return encrypted
    ? Number(value.e2eeRemoteControl) >= 1
    : Number(value.rpcSecretV2) >= 1;
}

export function supportsE2eeRemoteControl(protocol: unknown): boolean {
  const value = object(protocol);
  return Number(value.e2eeRemoteControl) >= 1;
}

/**
 * The signed-in user's own personal computers, online first. A GitLab token is stored on the
 * computer it is typed for, so the phone offers only computers the user owns; cloud machines
 * stay hidden as on every mobile Settings page.
 */
export function gitHostMachines(
  meta: Flock,
  userId: string,
  onlineMachineIds: readonly string[],
  options?: { encrypted?: boolean },
): GitHostMachine[] {
  const encrypted = options?.encrypted === true;
  const online = new Set(onlineMachineIds);
  const machines: GitHostMachine[] = [];
  for (const row of meta.scan({
    start: { kind: 'inclusive', key: ['e', 'machine-'] },
    end: { kind: 'exclusive', key: ['e', 'machine.'] },
    includeRaw: false,
  })) {
    const room = text(row.key[1]);
    if (row.key[0] !== 'e' || row.key.length !== 2 || row.value !== true)
      continue;
    if (!room.startsWith('machine-')) continue;
    const id = room.slice('machine-'.length);
    if (!id) continue;
    const root = object(meta.get(['m', room]));
    const field = (name: string) => meta.get(['m', room, name]) ?? root[name];
    const owner = text(field('ownerUserId'));
    if (!userId || owner !== userId) continue;
    if (text(field('hostType')) === 'cloud' || owner.startsWith('svc_ws_'))
      continue;
    const caps = field('protocolCapabilities');
    machines.push({
      id,
      name: text(field('name')) || id,
      os: text(field('os')),
      online: online.has(id),
      outdated: !supportsGitHostControl(caps),
      prListSupported: supportsGitHostPrList(caps, encrypted),
      e2eeRemoteControl: supportsE2eeRemoteControl(caps),
    });
  }
  return machines.sort((a, b) =>
    a.online !== b.online ? (a.online ? -1 : 1) : a.name.localeCompare(b.name),
  );
}

export type GitHostControlOutcome =
  { ok: true; result: Obj } | { ok: false; error: string };

/** Direct E2EE feature RPC exchange (encrypted channel already authenticates and encrypts payload). */
export async function gitHostControlDirect(
  operation: GitHostOperation,
  rpc: GitHostRpc,
): Promise<GitHostControlOutcome> {
  const reply = await rpc(
    GIT_HOST_CONTROL_METHOD,
    operation as unknown as Obj,
    35_000,
  );
  if (reply.error) {
    throw new Error(
      reply.error.message || reply.error.code || 'git_host_unanswered',
    );
  }
  const result = object(reply.result);
  if (result.type !== GIT_HOST_CONTROL_METHOD) {
    throw new Error('git_host_unanswered');
  }
  if (result.ok !== true) {
    return { ok: false, error: text(result.error) || 'git_host_failed' };
  }
  return { ok: true, result };
}

/** One sealed exchange. Transport failures throw; the computer's own refusal is returned. */
export async function gitHostControl(
  scope: { workspaceId: string; machineId: string },
  operation: GitHostOperation,
  rpc: GitHostRpc,
  createRecipient?: () => Promise<RpcSecretRecipient>,
): Promise<GitHostControlOutcome> {
  const requestId = crypto.randomUUID();
  const answer = async (params: Obj, action: string) => {
    const reply = await rpc(GIT_HOST_CONTROL_METHOD, params, 35_000);
    if (reply.error)
      throw new Error(
        reply.error.message || reply.error.code || 'git_host_unanswered',
      );
    const result = object(reply.result);
    if (
      result.type !== RESPONSE_TYPE ||
      result.success !== true ||
      result.action !== action ||
      result.machineId !== scope.machineId ||
      result.requestId !== requestId
    )
      throw new Error('git_host_unanswered');
    return result;
  };
  const prepared = await answer(
    { action: 'prepare', requestId, rpcSecretVersion: 2 },
    'prepare',
  );
  const runtimeNonce = text(prepared.runtimeNonce);
  if (!runtimeNonce) throw new Error('git_host_unanswered');
  const context = JSON.stringify([
    GIT_HOST_CONTROL_METHOD,
    scope.workspaceId,
    scope.machineId,
    requestId,
    runtimeNonce,
  ]);
  const operationEnvelope = await sealRpcSecret(
    prepared.operationPublicKey,
    JSON.stringify(operation),
    context,
  );
  return await withRpcSecretRecipient(async (recipient) => {
    const executed = await answer(
      {
        action: 'execute',
        requestId,
        runtimeNonce,
        operationEnvelope,
        responseKey: recipient.key,
      },
      'execute',
    );
    const opened = object(
      JSON.parse(
        await recipient.decrypt(object(executed.resultEnvelope), context),
      ),
    );
    const result = object(opened.result);
    if (result.type !== GIT_HOST_CONTROL_METHOD)
      throw new Error('git_host_unanswered');
    if (result.ok !== true)
      return { ok: false, error: text(result.error) || 'git_host_failed' };
    return { ok: true, result };
  }, createRecipient);
}

const AUTH_MODES = new Set(['auto', 'pat', 'env', 'cli']);
const optionalText = (value: unknown) => {
  const next = text(value);
  return next ? next : undefined;
};
const strings = (value: unknown) =>
  Array.isArray(value) ? value.filter((item) => typeof item === 'string') : [];

/** The phone's copy of a host: no TLS paths or GraphQL internals. */
export function hostSummary(value: unknown) {
  const host = object(value);
  const id = text(host.id);
  const baseUrl = text(host.baseUrl);
  if (!id || !baseUrl) return undefined;
  const authMode = text(host.authMode);
  const checkedAtMs = Number(host.checkedAtMs);
  const sshHosts = strings(host.sshHosts);
  return {
    id,
    baseUrl,
    ...(optionalText(host.displayName)
      ? { displayName: text(host.displayName) }
      : {}),
    ...(sshHosts.length ? { sshHosts } : {}),
    authMode: (AUTH_MODES.has(authMode) ? authMode : 'auto') as
      'auto' | 'pat' | 'env' | 'cli',
    ...(optionalText(host.envVar) ? { envVar: text(host.envVar) } : {}),
    source: text(host.source) || 'manual',
    hasToken: host.hasToken === true,
    status: text(host.status) || 'unchecked',
    ...(optionalText(host.account) ? { account: text(host.account) } : {}),
    ...(optionalText(host.serverVersion)
      ? { serverVersion: text(host.serverVersion) }
      : {}),
    ...(optionalText(host.lastError)
      ? { lastError: text(host.lastError) }
      : {}),
    ...(Number.isInteger(checkedAtMs) && checkedAtMs >= 0
      ? { checkedAtMs }
      : {}),
  };
}

export function candidateSummary(value: unknown) {
  const item = object(value);
  const id = text(item.id);
  const baseUrl = text(item.baseUrl);
  if (!id || !baseUrl) return undefined;
  return {
    id,
    baseUrl,
    ...(optionalText(item.displayName)
      ? { displayName: text(item.displayName) }
      : {}),
    sshHosts: strings(item.sshHosts),
    sources: strings(item.sources),
    projectNames: strings(item.projectNames),
    hasCredential: item.hasCredential === true,
    probeStatus: text(item.probeStatus) || 'unprobed',
    ...(optionalText(item.account) ? { account: text(item.account) } : {}),
    alreadyConfigured: item.alreadyConfigured === true,
  };
}

export function testSummary(value: unknown) {
  const item = object(value);
  if (typeof item.ok !== 'boolean') return undefined;
  return {
    ok: item.ok,
    status: text(item.status) || 'unchecked',
    ...(optionalText(item.account) ? { account: text(item.account) } : {}),
    ...(optionalText(item.serverVersion)
      ? { serverVersion: text(item.serverVersion) }
      : {}),
    ...(optionalText(item.error) ? { error: text(item.error) } : {}),
  };
}

export const hostList = (value: unknown) =>
  (Array.isArray(value) ? value : [])
    .map(hostSummary)
    .filter((item) => item !== undefined);
export const candidateList = (value: unknown) =>
  (Array.isArray(value) ? value : [])
    .map(candidateSummary)
    .filter((item) => item !== undefined);

const PR_STATUSES = new Set(['open', 'draft', 'merged', 'closed']);
const PR_CI_CODES = new Set(['s', 'f', 'p', 'e', 'x']);
const PR_MERGE_CODES = new Set(['c', 'b', 'd', 'h', 'u', 'q']);
const PR_REVIEW_DECISIONS = new Set([
  'APPROVED',
  'CHANGES_REQUESTED',
  'REVIEW_REQUIRED',
]);
const PR_UNAVAILABLE_REASONS = new Set<GitHostPullRequestsUnavailableReason>([
  'gh_missing',
  'gh_not_authenticated',
  'gitlab_unconfigured',
  'gitlab_unauthenticated',
  'permission_denied',
]);

function safeHttpUrl(value: unknown): string | undefined {
  const raw = text(value).trim();
  if (!raw || raw.startsWith('//') || raw.length > 1024) return undefined;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    return undefined;
  }
  if (
    (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') ||
    !parsed.hostname ||
    parsed.username ||
    parsed.password
  )
    return undefined;
  return parsed.toString();
}

function safeBaseUrl(value: unknown): string | undefined {
  const raw = text(value).trim();
  if (!raw || raw.startsWith('//') || raw.length > 512) return undefined;
  let parsed: URL;
  try {
    parsed = new URL(raw);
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
  return pathname && pathname !== '/' ? `${origin}${pathname}` : origin;
}

function safeRepoPath(
  value: unknown,
  provider: 'github' | 'gitlab',
): string | undefined {
  const cleaned = text(value)
    .trim()
    .replace(/^\/+|\/+$/g, '')
    .replace(/\.git$/i, '');
  if (!cleaned || cleaned.length > 1024) return undefined;
  const segments = cleaned.split('/').filter(Boolean);
  if (segments.length < 2) return undefined;
  if (provider === 'github' && segments.length !== 2) return undefined;
  if (
    segments.some(
      (s) =>
        s === '.' || s === '..' || !/^[A-Za-z0-9_][A-Za-z0-9_.-]*$/.test(s),
    )
  )
    return undefined;
  return segments.join('/');
}

export function pullRequestSummary(value: unknown) {
  const item = object(value);
  const provider: 'github' | 'gitlab' | undefined =
    item.provider === 'github'
      ? 'github'
      : item.provider === 'gitlab'
        ? 'gitlab'
        : undefined;
  if (!provider) return undefined;
  const baseUrl = safeBaseUrl(item.baseUrl);
  const repoFullName = safeRepoPath(item.repoFullName, provider);
  const number = Number(item.number);
  const status = text(item.status);
  if (
    !baseUrl ||
    !repoFullName ||
    !Number.isSafeInteger(number) ||
    number <= 0 ||
    !PR_STATUSES.has(status)
  )
    return undefined;
  const canonicalUrl =
    provider === 'gitlab'
      ? `${baseUrl}/${repoFullName}/-/merge_requests/${number}`
      : `https://github.com/${repoFullName}/pull/${number}`;
  const terminal = status === 'merged' || status === 'closed';
  const rawCi =
    typeof item.ci === 'string' && PR_CI_CODES.has(item.ci) ? item.ci : null;
  const rawMerge =
    !terminal &&
    typeof item.merge === 'string' &&
    PR_MERGE_CODES.has(item.merge)
      ? item.merge === 'q' && status !== 'open'
        ? null
        : item.merge
      : null;
  const displayStatus =
    status === 'open' && rawMerge === 'q' ? 'queued' : status;
  const reviewDecision =
    typeof item.reviewDecision === 'string' &&
    PR_REVIEW_DECISIONS.has(item.reviewDecision)
      ? (item.reviewDecision as
          'APPROVED' | 'CHANGES_REQUESTED' | 'REVIEW_REQUIRED')
      : null;
  const updatedAtMs = Number(item.updatedAtMs);
  const createdAtMs = Number(item.createdAtMs);
  const commentCount = Number(item.commentCount);
  const additions = Number(item.additions);
  const deletions = Number(item.deletions);
  const authorAvatarUrl = safeHttpUrl(item.authorAvatarUrl);
  return {
    key: canonicalUrl.toLowerCase(),
    provider,
    baseUrl,
    repoFullName,
    repoKey: `${provider}|${baseUrl.toLowerCase()}|${repoFullName.toLowerCase()}`,
    number,
    url: canonicalUrl,
    title: text(item.title).slice(0, 1024),
    status: status as 'open' | 'draft' | 'merged' | 'closed',
    displayStatus: displayStatus as
      'open' | 'draft' | 'queued' | 'merged' | 'closed',
    ...(optionalText(item.authorLogin)
      ? { authorLogin: text(item.authorLogin).slice(0, 256) }
      : {}),
    ...(authorAvatarUrl ? { authorAvatarUrl } : {}),
    ...(optionalText(item.headRefName)
      ? { headRefName: text(item.headRefName).slice(0, 512) }
      : {}),
    ...(optionalText(item.baseRefName)
      ? { baseRefName: text(item.baseRefName).slice(0, 512) }
      : {}),
    updatedAtMs:
      Number.isFinite(updatedAtMs) && updatedAtMs >= 0 ? updatedAtMs : 0,
    ...(Number.isFinite(createdAtMs) && createdAtMs >= 0
      ? { createdAtMs }
      : {}),
    ...(rawCi ? { ci: rawCi as 's' | 'f' | 'p' | 'e' | 'x' } : {}),
    ...(rawMerge
      ? { merge: rawMerge as 'c' | 'b' | 'd' | 'h' | 'u' | 'q' }
      : {}),
    ...(reviewDecision ? { reviewDecision } : {}),
    ...(Number.isInteger(commentCount) && commentCount >= 0
      ? { commentCount }
      : {}),
    ...(Number.isInteger(additions) && additions >= 0 ? { additions } : {}),
    ...(Number.isInteger(deletions) && deletions >= 0 ? { deletions } : {}),
  };
}

export const pullRequestList = (value: unknown) =>
  (Array.isArray(value) ? value : [])
    .map(pullRequestSummary)
    .filter((item) => item !== undefined);

export function pullRequestUnavailableReason(
  value: unknown,
): GitHostPullRequestsUnavailableReason | undefined {
  const reason = text(value) as GitHostPullRequestsUnavailableReason;
  return PR_UNAVAILABLE_REASONS.has(reason) ? reason : undefined;
}

export function repoSummary(value: unknown) {
  const item = object(value);
  const instanceId = text(item.instanceId).trim();
  const remote = object(item.remoteRepo);
  const baseUrl = safeBaseUrl(remote.baseUrl);
  const repoPath = safeRepoPath(remote.repoPath, 'gitlab');
  const name = text(item.name).trim() || repoPath?.split('/').at(-1) || '';
  if (!instanceId || !baseUrl || !repoPath || !name) return undefined;
  const defaultBranch = optionalText(item.defaultBranch);
  return {
    instanceId,
    baseUrl,
    repoPath,
    name,
    ...(defaultBranch ? { defaultBranch } : {}),
  };
}

export const repoList = (value: unknown) =>
  (Array.isArray(value) ? value : [])
    .map(repoSummary)
    .filter((item) => item !== undefined);
