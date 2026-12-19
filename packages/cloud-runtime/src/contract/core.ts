import { z } from 'zod/v4';

export const Empty = z.object({}).meta({ id: 'Empty' });

export const HelloParams = z
  .object({
    protocol: z.number().int(),
    gen: z.number().int().positive(),
    catalogDeltas: z.boolean().optional(),
  })
  .meta({ id: 'HelloParams' });

export const HelloResult = z
  .object({
    protocol: z.number().int(),
    methods: z.array(z.string()),
  })
  .meta({ id: 'HelloResult' });

export const EnsureSessionParams = z
  .object({ sessionId: z.string().min(1) })
  .meta({ id: 'EnsureSessionParams' });

export const Grant = z
  .object({
    token: z.string().min(1),
    gatewayBaseUrl: z.string().min(1),
    expiresIn: z.number().positive(),
    shardHostSuffix: z.string().optional(),
    routeCandidates: z.array(z.string()).optional(),
  })
  .meta({ id: 'Grant' });
export type Grant = z.infer<typeof Grant>;

export const CatalogEvent = z
  .object({
    catalog: z.string(),
    revision: z.number().int().nonnegative(),
  })
  .meta({ id: 'CatalogEvent' });

export const CatalogRun = z
  .discriminatedUnion('type', [
    z.strictObject({
      type: z.literal('copy'),
      source: z.number().int().nonnegative(),
      count: z.number().int().positive(),
    }),
    z.strictObject({
      type: z.literal('insert'),
      rows: z.array(z.string()).min(1),
    }),
  ])
  .meta({ id: 'CatalogRun' });

export const CatalogDeltaEvent = z
  .object({
    revision: z.number().int().positive(),
    baseRevision: z.number().int().nonnegative(),
    nowMs: z.number().optional(),
    index: z.number().int().nonnegative(),
    total: z.number().int().positive(),
    table: z.enum(['sessions', 'projects', 'metadata']),
    runs: z.array(CatalogRun),
  })
  .meta({ id: 'CatalogDeltaEvent' });
