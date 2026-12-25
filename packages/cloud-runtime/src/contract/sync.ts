import { z } from 'zod/v4';

export const MachineResources = z
  .object({
    cp: z.number().int().nonnegative(),
    cc: z.number().int().min(1),
    mu: z.number().int().nonnegative(),
    mt: z.number().int().min(1),
    df: z.number().int().nonnegative().optional(),
    dt: z.number().int().min(1).optional(),
  })
  .meta({ id: 'MachineResources' });

export const MachinePresence = z
  .object({
    state: z.enum(['live', 'unknown']),
    onlineMachineIds: z.array(z.string().min(1)),
    machineResources: z.record(z.string().min(1), MachineResources).optional(),
  })
  .meta({ id: 'MachinePresence' });

export const PROMPT_SUGGESTION_LIMITS = {
  maxIdLength: 256,
  maxTextLength: 16_384,
  maxEntries: 512,
} as const;

export const PromptSuggestionEntry = z
  .object({
    machineId: z.string().min(1).max(PROMPT_SUGGESTION_LIMITS.maxIdLength),
    sessionId: z.string().min(1).max(PROMPT_SUGGESTION_LIMITS.maxIdLength),
    text: z.string().min(1).max(PROMPT_SUGGESTION_LIMITS.maxTextLength),
  })
  .meta({ id: 'PromptSuggestionEntry' });

export type PromptSuggestionEntry = z.infer<typeof PromptSuggestionEntry>;

export const PromptSuggestionsEvent = z
  .object({
    suggestions: z
      .array(PromptSuggestionEntry)
      .max(PROMPT_SUGGESTION_LIMITS.maxEntries),
  })
  .meta({ id: 'PromptSuggestionsEvent' });

export const SyncedEvent = z
  .object({
    revision: z.number().int().nonnegative(),
    streams: z.number().int().nonnegative(),
  })
  .meta({ id: 'SyncedEvent' });

export const SyncErrorEvent = z
  .object({
    reason: z.enum([
      'catalog_limit',
      'stream_closed',
      'stalled_cursor',
      'network_or_auth',
    ]),
    stream: z.string().min(1),
  })
  .meta({ id: 'SyncErrorEvent' });

export const DiagnosticEvent = z
  .object({
    stage: z.string().min(1),
    stream: z.string().min(1),
    code: z.string().min(1).optional(),
    failureKind: z.string().min(1).optional(),
    errorSource: z.string().min(1).optional(),
    errorStage: z.string().min(1).optional(),
    errorOp: z.string().min(1).optional(),
    originalCode: z.string().min(1).optional(),
    httpStatus: z.number().int().min(100).max(599).optional(),
    retryable: z.boolean().optional(),
    errorName: z.string().min(1).optional(),
    errorDetail: z.string().min(1).optional(),
  })
  .meta({ id: 'DiagnosticEvent' });
