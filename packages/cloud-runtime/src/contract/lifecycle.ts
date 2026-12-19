import { z } from 'zod/v4';

export const E2eeDeviceProfile = z
  .object({
    client: z.enum(['mobile', 'desktop', 'daemon', 'web']),
    name: z.string().min(1).optional(),
    model: z.string().min(1).optional(),
    os: z.string().min(1).optional(),
    osVersion: z.string().min(1).optional(),
    appVersion: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eeDeviceProfile' });

export const StartParams = z
  .object({
    workspaceId: z.string().min(1),
    userId: z.string(),
    active: z.boolean(),
    knownRepos: z.record(z.string(), z.string()).optional(),
    /** The member lacks workspace write permission: no Status view writes are offered. */
    workspaceReadOnly: z.boolean().optional(),
    /** The host provides native SQLite-backed LoroRepo storage via the `repoStorage` host call. */
    nativeRepoStorage: z.boolean().optional(),
    /** Verified workspace content mode from native mode pins; encrypted workspaces never downgrade. */
    workspaceMode: z.enum(['plaintext', 'e2ee']).optional(),
    /** Pinned genesis hash for an E2EE workspace, when known. */
    genesisHash: z.string().min(1).optional(),
    /** Host device metadata reported best-effort to `e2eeWorkspaces:reportDeviceProfile` on unlock. */
    deviceProfile: E2eeDeviceProfile.optional(),
    /** Canonical product site origin (e.g. https://lody.ai) used as Recovery Vault serviceLocator. */
    serviceLocator: z.string().min(1).optional(),
  })
  .meta({ id: 'StartParams' });

export const RestoreSessionsParams = z
  .object({
    ids: z.array(z.string().min(1)),
    current: z.string().min(1).nullable(),
    reserved: z.array(z.string().min(1)),
    historyStart: z.number().int().nonnegative().optional(),
    historyAnchorId: z.string().min(1).optional(),
  })
  .meta({ id: 'RestoreSessionsParams' });

export const StreamsPathParams = z
  .object({
    revision: z.number().int().positive(),
    foreground: z.boolean(),
    available: z.boolean(),
    constrained: z.boolean(),
    expensive: z.boolean(),
    transport: z.enum(['wifi', 'cellular', 'wired', 'other']),
  })
  .meta({ id: 'StreamsPathParams' });

export const SetActiveParams = z
  .object({ active: z.boolean() })
  .meta({ id: 'SetActiveParams' });

export const OpenSessionParams = z
  .object({
    sessionId: z.string().min(1),
    historyStart: z.number().int().nonnegative().optional(),
    historyAnchorId: z.string().min(1).optional(),
  })
  .meta({ id: 'OpenSessionParams' });

export const ReleaseReserveParams = z
  .object({ sessionId: z.string().min(1) })
  .meta({ id: 'ReleaseReserveParams' });
