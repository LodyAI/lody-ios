import { isSensitiveConfigOptionKey } from './config-options.ts';

// LodyAI/Lody a15cdae: agent-role.ts v1 inline / v2 targets wire shapes.
// Keep both stored shapes readable, including targets written by other clients.
type RecordValue = Record<string, unknown>;
export const record = (value: unknown): value is RecordValue =>
  !!value && typeof value === 'object' && !Array.isArray(value);
const label = (value: unknown): value is string =>
  typeof value === 'string' &&
  !!value.trim() &&
  value.length <= 4096 &&
  !/[\x00-\x1f\x7f]/.test(value);
export const isRoleIdentifier = (value: unknown): value is string =>
  label(value) && !/[\s@]/.test(value);
const runConfig = (value: unknown) => {
  if (value === undefined) return true;
  if (!record(value)) return false;
  const memory = value.memory;
  return (
    memory === undefined ||
    (record(memory) &&
      Object.keys(memory).every((key) =>
        ['providerId', 'memoryId'].includes(key),
      ) &&
      typeof memory.providerId === 'string' &&
      !!memory.providerId.trim() &&
      memory.providerId.length <= 100 &&
      typeof memory.memoryId === 'string' &&
      !!memory.memoryId.trim() &&
      memory.memoryId.length <= 200)
  );
};
export const roleSlug = (value: string) =>
  Array.from(
    value
      .trim()
      .replace(/^@+/u, '')
      .replace(/\p{Cc}/gu, '')
      .replace(/\s+/gu, '-')
      .replace(/-{2,}/gu, '-')
      .replace(/^-+|-+$/gu, ''),
  )
    .slice(0, 40)
    .join('');

/**
 * Extract the raw target records from either v1 (`root` + `additionalTargets`)
 * or v2 (`targets`), deduplicated by first-seen `machineId` to match `readRole`.
 */
export function rawRoleTargets(
  value: RecordValue | undefined,
): Map<string, RecordValue> {
  const byMachine = new Map<string, RecordValue>();
  if (!value) return byMachine;
  const list =
    value.v === 2 && Array.isArray(value.targets)
      ? value.targets
      : [
          value,
          ...(Array.isArray(value.additionalTargets)
            ? value.additionalTargets
            : []),
        ];
  for (const item of list) {
    if (
      record(item) &&
      typeof item.machineId === 'string' &&
      !byMachine.has(item.machineId)
    ) {
      byMachine.set(item.machineId, item);
    }
  }
  return byMachine;
}

export type StoredTarget = {
  machineId: string;
  agentConfigId: string;
  alias?: string;
  runConfig?: RecordValue;
};
export type StoredRole = {
  id: string;
  ownerUserId: string;
  visibility: 'private' | 'workspace';
  name: string;
  description?: string;
  promptPrefix?: string;
  emoji?: string;
  revision: number;
  updatedAt: number;
  targets: StoredTarget[];
};
export function readRole(value: unknown, id: unknown): StoredRole | undefined {
  if (
    !record(value) ||
    !isRoleIdentifier(id) ||
    value.id !== id ||
    !isRoleIdentifier(value.ownerUserId) ||
    !label(value.name) ||
    !roleSlug(value.name) ||
    !['private', 'workspace'].includes(String(value.visibility)) ||
    typeof value.revision !== 'number' ||
    !Number.isFinite(value.revision) ||
    typeof value.createdAt !== 'number' ||
    !Number.isFinite(value.createdAt) ||
    typeof value.updatedAt !== 'number' ||
    !Number.isFinite(value.updatedAt) ||
    (value.emoji !== undefined && typeof value.emoji !== 'string') ||
    (value.description !== undefined &&
      typeof value.description !== 'string') ||
    (value.promptPrefix !== undefined && typeof value.promptPrefix !== 'string')
  )
    return;
  let targets: unknown[];
  if (value.v === 2 && Array.isArray(value.targets)) targets = value.targets;
  else if (
    value.v === 1 &&
    (value.additionalTargets === undefined ||
      Array.isArray(value.additionalTargets))
  )
    targets = [value, ...((value.additionalTargets as unknown[]) ?? [])];
  else return;
  if (
    !targets.length ||
    targets.length > 64 ||
    targets.some(
      (target) =>
        !record(target) ||
        !isRoleIdentifier(target.machineId) ||
        !isRoleIdentifier(target.agentConfigId) ||
        (target.alias !== undefined && typeof target.alias !== 'string') ||
        !runConfig(target.runConfig),
    )
  )
    return;
  const unique = new Map<string, StoredTarget>();
  for (const target of targets as StoredTarget[])
    if (!unique.has(target.machineId)) {
      unique.set(target.machineId, {
        ...target,
        alias: roleAlias(target.alias),
      });
    }
  return {
    id,
    ownerUserId: value.ownerUserId,
    visibility: value.visibility as StoredRole['visibility'],
    name: value.name.trim(),
    description: value.description as string | undefined,
    promptPrefix: (value.promptPrefix as string | undefined)?.trim(),
    emoji: roleEmoji(value.emoji),
    revision: Math.max(1, Math.trunc(value.revision)),
    updatedAt: value.updatedAt,
    targets: [...unique.values()],
  };
}
export const readableRole = (role: StoredRole, userId: string) =>
  !!userId && (role.ownerUserId === userId || role.visibility === 'workspace');

// Web `DEFAULT_AGENT_ROLE_EMOJI` / `normalizeAgentRoleEmoji`: one short glyph, no
// whitespace or control characters; a Role without one reads as the default.
export const DEFAULT_ROLE_EMOJI = '🪼';
export function roleEmoji(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const glyph = Array.from(value.replace(/\p{Cc}/gu, '').replace(/\s+/gu, ''))
    .slice(0, 8)
    .join('');
  return glyph || undefined;
}

// Web `isSensitiveAgentRoleConfigOptionKey`, applied on read as well as on write:
// a Role is a replicated row, so secret-shaped option keys never reach a turn.
const SENSITIVE_ROLE_OPTION = /(?:\bkey\b|cookie|session[_-]?id|private)/i;
export const sensitiveRoleOption = (key: string) =>
  isSensitiveConfigOptionKey(key) || SENSITIVE_ROLE_OPTION.test(key);

/** Public, secret-filtered run config surfaced over the host bridge (no `memory`). */
export type RoleRunConfig = {
  modelId?: string;
  modeId?: string;
  configOptionValues?: Record<string, string | boolean>;
};

/** Stored target run config, which may also carry a machine-bound `memory` binding. */
export type StoredRoleRunConfig = RoleRunConfig & {
  memory?: { providerId: string; memoryId: string };
};

/** Web `normalizeAgentRoleAlias`: trim, cap at 60 scalars, drop if slug is empty. */
export function roleAlias(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = Array.from(value.trim()).slice(0, 60).join('').trim();
  return trimmed && roleSlug(trimmed) ? trimmed : undefined;
}

function canonicalRoleRunConfig(value: unknown): string {
  const normalized = publicRoleRunConfig(value);
  const options = Object.entries(normalized.configOptionValues ?? {}).sort(
    ([left], [right]) => (left < right ? -1 : left > right ? 1 : 0),
  );
  return JSON.stringify([
    normalized.modeId ?? '',
    normalized.modelId ?? '',
    options,
  ]);
}

/**
 * Stable serialization of a target list's public fields (excluding `memory`) so
 * option key order differences never trigger false conflicts or no-op revisions.
 */
export function roleTargetsSignature(
  targets: readonly {
    machineId: string;
    agentConfigId: string;
    alias?: string;
    runConfig?: unknown;
  }[],
): string {
  return JSON.stringify(
    targets.map((target) => [
      target.machineId,
      target.agentConfigId,
      target.alias ?? '',
      canonicalRoleRunConfig(target.runConfig),
    ]),
  );
}

/** Public run config without machine-bound `memory` or secret-shaped option keys. */
export function publicRoleRunConfig(value: unknown): RoleRunConfig {
  const { memory: _memory, ...safe } = roleRunConfig(value);
  return safe;
}

/** Web `normalizeAgentRoleRunConfig`: what one target pins, trimmed and filtered. */
export function roleRunConfig(value: unknown): StoredRoleRunConfig {
  if (!record(value)) return {};
  const modelId = typeof value.modelId === 'string' ? value.modelId.trim() : '';
  const modeId = typeof value.modeId === 'string' ? value.modeId.trim() : '';
  const options: Record<string, string | boolean> = {};
  if (record(value.configOptionValues))
    for (const [raw, entry] of Object.entries(value.configOptionValues)) {
      const key = raw.trim();
      if (!key || sensitiveRoleOption(key)) continue;
      if (typeof entry === 'string' || typeof entry === 'boolean')
        options[key] = entry;
    }
  const memory = record(value.memory) ? value.memory : undefined;
  return {
    ...(modelId ? { modelId } : {}),
    ...(modeId ? { modeId } : {}),
    ...(Object.keys(options).length ? { configOptionValues: options } : {}),
    ...(memory &&
    typeof memory.providerId === 'string' &&
    typeof memory.memoryId === 'string'
      ? {
          memory: { providerId: memory.providerId, memoryId: memory.memoryId },
        }
      : {}),
  };
}

/**
 * Web `isAgentRoleRunConfigApplied`: every value the Role PINS is what will run.
 * Unpinned values are the agent's own; independent Plan toggles (`plan_mode`, a
 * plan/default `collaboration_mode`) are per-turn overrides that keep the Role.
 */
export function roleRunConfigApplied(
  pinned: RoleRunConfig,
  selection: {
    modelId?: string | null;
    modeId?: string | null;
    configOptionValues?: Record<string, unknown>;
  },
): boolean {
  if (pinned.modeId && selection.modeId !== pinned.modeId) return false;
  if (pinned.modelId && selection.modelId !== pinned.modelId) return false;
  const plan = (value: unknown) => value === 'plan' || value === 'default';
  for (const [key, value] of Object.entries(pinned.configOptionValues ?? {})) {
    const selected = selection.configOptionValues?.[key];
    if (
      key === 'plan_mode' &&
      typeof value === 'boolean' &&
      typeof selected === 'boolean'
    )
      continue;
    if (key === 'collaboration_mode' && plan(value) && plan(selected)) continue;
    if (selected !== value) return false;
  }
  return true;
}
