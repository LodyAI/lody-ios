import { z } from 'zod/v4';

/**
 * Settings › Git integrations › GitLab. GitLab instances live on each computer
 * (`machine/git-host-control`, LodyAI/Lody `packages/shared/src/git-host.ts`); tokens are
 * write-only and never come back. Fields here are the subset the phone shows or sends.
 */
const scope = {
  workspaceId: z.string().min(1),
  userId: z.string(),
};

export const GitHostAuthMode = z
  .enum(['auto', 'pat', 'env', 'cli'])
  .meta({ id: 'GitHostAuthMode' });

export const GitHostMachine = z
  .object({
    id: z.string().min(1),
    name: z.string(),
    os: z.string(),
    online: z.boolean(),
    /** The computer's Lody predates Git host control or sealed requests. */
    outdated: z.boolean(),
  })
  .meta({ id: 'GitHostMachine' });

export const GitHostSummary = z
  .object({
    id: z.string().min(1),
    baseUrl: z.string().min(1),
    displayName: z.string().optional(),
    sshHosts: z.array(z.string()).optional(),
    authMode: GitHostAuthMode,
    envVar: z.string().optional(),
    /** `manual` hosts were added by someone; the rest were found on the computer. */
    source: z.string(),
    hasToken: z.boolean(),
    status: z.string(),
    account: z.string().optional(),
    serverVersion: z.string().optional(),
    lastError: z.string().optional(),
    checkedAtMs: z.number().int().min(0).optional(),
  })
  .meta({ id: 'GitHostSummary' });

export const GitHostCandidate = z
  .object({
    id: z.string().min(1),
    baseUrl: z.string().min(1),
    displayName: z.string().optional(),
    sshHosts: z.array(z.string()),
    sources: z.array(z.string()),
    projectNames: z.array(z.string()),
    hasCredential: z.boolean(),
    probeStatus: z.string(),
    account: z.string().optional(),
    alreadyConfigured: z.boolean(),
  })
  .meta({ id: 'GitHostCandidate' });

export const GitHostInput = z
  .object({
    baseUrl: z.string().trim().min(1).max(1024),
    displayName: z.string().trim().min(1).max(256).optional(),
    sshHosts: z.array(z.string().trim().min(1).max(256)).max(32).optional(),
    authMode: GitHostAuthMode,
    envVar: z.string().trim().min(1).max(128).optional(),
    /** Write-only: absent keeps the stored token. */
    token: z.string().min(1).max(4096).optional(),
    /** Removes the stored token (sent to the computer as `token: null`). */
    clearToken: z.boolean().optional(),
  })
  .meta({ id: 'GitHostInput' });

export const GitHostTestResult = z
  .object({
    ok: z.boolean(),
    status: z.string(),
    account: z.string().optional(),
    serverVersion: z.string().optional(),
    error: z.string().optional(),
  })
  .meta({ id: 'GitHostTestResult' });

export const GitHostsParams = z
  .discriminatedUnion('action', [
    z.object({ ...scope, action: z.literal('machines') }),
    z.object({
      ...scope,
      action: z.literal('list'),
      machineId: z.string().min(1),
    }),
    z.object({
      ...scope,
      action: z.literal('upsert'),
      machineId: z.string().min(1),
      input: GitHostInput,
    }),
    z.object({
      ...scope,
      action: z.literal('test'),
      machineId: z.string().min(1),
      instanceId: z.string().min(1).max(256),
    }),
    z.object({
      ...scope,
      action: z.literal('remove'),
      machineId: z.string().min(1),
      instanceId: z.string().min(1).max(256),
    }),
  ])
  .meta({ id: 'GitHostsParams' });

export const GitHostsResult = z
  .object({
    machines: z.array(GitHostMachine).optional(),
    hosts: z.array(GitHostSummary).optional(),
    discovered: z.array(GitHostCandidate).optional(),
    host: GitHostSummary.optional(),
    testResult: GitHostTestResult.optional(),
    /** The computer's own refusal (bad URL, unreachable host), shown as written. */
    error: z.string().optional(),
  })
  .meta({ id: 'GitHostsResult' });
