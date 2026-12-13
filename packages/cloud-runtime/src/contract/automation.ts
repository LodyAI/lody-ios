import { z } from 'zod/v4';

const id = z.string().min(1);

export const AutomationCompactWhenIdle = z
  .object({
    contextTokens: z.number().int().positive(),
    cacheTtlMs: z
      .number()
      .int()
      .min(60_000)
      .max(24 * 60 * 60_000),
    leadTimeMs: z.number().int().min(1000),
  })
  .meta({ id: 'AutomationCompactWhenIdle' });

export const AutomationAutoDeliverOptions = z
  .object({
    fixCi: z.boolean(),
    resolveConflicts: z.boolean(),
    merge: z.boolean(),
    mergeMethod: z.enum(['auto', 'squash', 'merge', 'rebase']).optional(),
    prUrls: z.array(id).optional(),
  })
  .meta({ id: 'AutomationAutoDeliverOptions' });

export const AutomationSettings = z
  .object({
    recoverCapacity: z.boolean().optional(),
    archiveAfterMerge: z.boolean().optional(),
    compactWhenIdleEnabled: z.boolean().optional(),
    compactWhenIdle: AutomationCompactWhenIdle.optional(),
    autoDeliverEnabled: z.boolean().optional(),
    autoDeliver: AutomationAutoDeliverOptions.optional(),
  })
  .meta({ id: 'AutomationSettings' });

export const AutomationWaitContinuation = z
  .object({
    state: id,
    reason: z.string().optional(),
  })
  .meta({ id: 'AutomationWaitContinuation' });

export const AutomationWait = z
  .object({
    id,
    sessionId: id,
    reason: z.string().optional(),
    state: id,
    nextCheckAt: z.number(),
    expiresAt: z.number().optional(),
    lastError: z.string().optional(),
    continuation: AutomationWaitContinuation.optional(),
  })
  .meta({ id: 'AutomationWait' });

export const SessionAutomationCommand = z
  .discriminatedUnion('action', [
    z.object({ action: z.literal('list') }),
    z.object({ action: z.literal('settings') }),
    z.object({
      action: z.literal('configure'),
      settings: AutomationSettings,
    }),
    z.object({ action: z.literal('cancel'), id }),
  ])
  .meta({ id: 'SessionAutomationCommand' });

export const SessionAutomationParams = z
  .object({
    workspaceId: id,
    sessionId: id,
    userId: z.string(),
    command: SessionAutomationCommand,
  })
  .meta({ id: 'SessionAutomationParams' });

export const SessionAutomationResult = z
  .object({
    ok: z.boolean(),
    waits: z.array(AutomationWait).optional(),
    settings: AutomationSettings.optional(),
    error: z.string().optional(),
    status: z.number().int().optional(),
  })
  .meta({ id: 'SessionAutomationResult' });
