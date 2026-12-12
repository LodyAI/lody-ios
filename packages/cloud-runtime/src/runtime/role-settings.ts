import { Flock } from '@loro-dev/flock-wasm/base64';
import type {
  AgentRoleItem,
  AgentRoleRequest,
  AgentRoleSnapshot,
  RoleAgent,
  RoleTarget,
  RoleTargetInput,
} from '../models/agent-roles';
import type { MachinePresence } from '../models/machines';
import type { Capability } from '../models/send';
import {
  DEFAULT_ROLE_EMOJI,
  canonicalRoleRunConfig,
  readRole,
  roleAlias,
  roleEmoji,
  readableRole,
  record,
  roleRunConfig,
  roleSlug,
  sensitiveRoleOption,
} from '../protocol/agent-roles';
import { encodeFrame } from '../frames';
import { forgetSettings, openSettings } from './settings';
import { creationOptions } from './create-session';
import { clientFor } from './session';

type TargetChange = NonNullable<
  Extract<AgentRoleRequest, { action: 'save' }>['targetChanges']
>[number];

const ROOT_ONLY_ROLE_KEYS = new Set([
  'v',
  'id',
  'ownerUserId',
  'visibility',
  'name',
  'description',
  'promptPrefix',
  'emoji',
  'revision',
  'createdAt',
  'updatedAt',
  'machineId',
  'agentConfigId',
  'alias',
  'runConfig',
  'additionalTargets',
  'targets',
]);

function isValidRoleIdentifier(value: unknown): value is string {
  return (
    typeof value === 'string' &&
    !!value &&
    value.length <= 4096 &&
    !/[\s@\x00-\x1f\x7f]/.test(value)
  );
}

function sanitizeCapabilityForRole(capability: Capability): Capability {
  const configOptions = capability.configOptions?.filter(
    (option) => !sensitiveRoleOption(option.id),
  );
  let modelConfigOptions = capability.modelConfigOptions;
  if (modelConfigOptions) {
    modelConfigOptions = Object.fromEntries(
      Object.entries(modelConfigOptions).map(([modelId, options]) => [
        modelId,
        options.filter((option) => !sensitiveRoleOption(option.id)),
      ]),
    );
  }
  let sessionDefaults = capability.sessionDefaults;
  if (sessionDefaults) {
    const filterRecord = (values?: Record<string, string | boolean>) => {
      if (!values) return undefined;
      const entries = Object.entries(values).filter(
        ([key]) => !sensitiveRoleOption(key),
      );
      return entries.length ? Object.fromEntries(entries) : undefined;
    };
    const configOptionValues = filterRecord(sessionDefaults.configOptionValues);
    const modelDefaults = sessionDefaults.modelConfigOptionValues
      ? Object.fromEntries(
          Object.entries(sessionDefaults.modelConfigOptionValues).flatMap(
            ([modelId, values]) => {
              const filtered = filterRecord(values);
              return filtered ? [[modelId, filtered]] : [];
            },
          ),
        )
      : undefined;
    sessionDefaults = {
      ...(sessionDefaults.modelId ? { modelId: sessionDefaults.modelId } : {}),
      ...(sessionDefaults.modeId ? { modeId: sessionDefaults.modeId } : {}),
      ...(configOptionValues ? { configOptionValues } : {}),
      ...(modelDefaults && Object.keys(modelDefaults).length
        ? { modelConfigOptionValues: modelDefaults }
        : {}),
    };
  }
  return {
    ...capability,
    ...(configOptions ? { configOptions } : {}),
    ...(modelConfigOptions ? { modelConfigOptions } : {}),
    ...(sessionDefaults && Object.keys(sessionDefaults).length
      ? { sessionDefaults }
      : {}),
  };
}

function storedTargetsByMachine(
  raw: Record<string, unknown> | undefined,
): Map<string, Record<string, unknown>> {
  const map = new Map<string, Record<string, unknown>>();
  if (!raw) return map;
  const list =
    raw.v === 2 && Array.isArray(raw.targets)
      ? raw.targets
      : [
          raw,
          ...(Array.isArray(raw.additionalTargets)
            ? raw.additionalTargets
            : []),
        ];
  for (const item of list) {
    if (
      record(item) &&
      typeof item.machineId === 'string' &&
      !map.has(item.machineId)
    ) {
      map.set(item.machineId, item);
    }
  }
  return map;
}

function buildAuthoredTargets(
  inputs: RoleTargetInput[],
  raw: Record<string, unknown> | undefined,
  agents: RoleAgent[],
  machines: Map<string, Flock>,
): Record<string, unknown>[] {
  if (!inputs.length || inputs.length > 64) throw new Error('role_invalid');
  const seenMachines = new Set<string>();
  const existingByMachine = storedTargetsByMachine(raw);
  const firstStoredMemory = [...existingByMachine.values()]
    .map((entry) =>
      record(entry.runConfig) ? entry.runConfig.memory : undefined,
    )
    .find((memory) => memory !== undefined);
  const multi = inputs.length > 1;
  const built: Record<string, unknown>[] = [];
  for (const input of inputs) {
    if (
      !record(input) ||
      !isValidRoleIdentifier(input.machineId) ||
      !isValidRoleIdentifier(input.agentConfigId) ||
      seenMachines.has(input.machineId)
    )
      throw new Error('role_invalid');
    if (
      input.alias !== undefined &&
      (typeof input.alias !== 'string' ||
        Array.from(input.alias).length > 60 ||
        /[\x00-\x1f\x7f]/.test(input.alias))
    )
      throw new Error('role_invalid');
    seenMachines.add(input.machineId);
    const existing = existingByMachine.get(input.machineId);
    const bindingChanged =
      !existing || existing.agentConfigId !== input.agentConfigId;
    if (
      bindingChanged &&
      !agents.some(
        (agent) =>
          agent.machineId === input.machineId &&
          agent.id === input.agentConfigId,
      )
    )
      throw new Error('role_target_unavailable');
    const { memory: _ignoredMemory, ...safeRunConfig } = roleRunConfig(
      input.runConfig,
    );
    const existingMemory =
      existing && record(existing.runConfig)
        ? existing.runConfig.memory
        : undefined;
    let preservedMemory: unknown;
    if (existingMemory !== undefined) {
      preservedMemory = existingMemory;
    } else if (
      !existing &&
      firstStoredMemory !== undefined &&
      hasMachineMemory(machines, input.machineId, firstStoredMemory)
    ) {
      preservedMemory = firstStoredMemory;
    }
    const runConfig: Record<string, unknown> = {
      ...safeRunConfig,
      ...(preservedMemory !== undefined ? { memory: preservedMemory } : {}),
    };
    const preservedExtras: Record<string, unknown> = {};
    if (existing) {
      for (const [key, entry] of Object.entries(existing)) {
        if (!ROOT_ONLY_ROLE_KEYS.has(key)) preservedExtras[key] = entry;
      }
    }
    const normalizedAlias = multi ? roleAlias(input.alias) : undefined;
    built.push({
      ...preservedExtras,
      machineId: input.machineId,
      agentConfigId: input.agentConfigId,
      runConfig,
      ...(normalizedAlias ? { alias: normalizedAlias } : {}),
    });
  }
  return built;
}

function hasMachineMemory(
  machines: Map<string, Flock>,
  machineId: string,
  memory: unknown,
): boolean {
  if (
    !record(memory) ||
    typeof memory.providerId !== 'string' ||
    typeof memory.memoryId !== 'string'
  )
    return false;
  const providerId = memory.providerId.trim();
  const memoryId = memory.memoryId.trim();
  if (!providerId || !memoryId) return false;
  const stored = machines.get(machineId)?.get(['memory', providerId, memoryId]);
  return (
    record(stored) &&
    stored.machineId === machineId &&
    stored.providerId === providerId &&
    stored.memoryId === memoryId &&
    typeof stored.name === 'string' &&
    !!stored.name.trim()
  );
}

function machineNameFor(meta: Flock, machineId: string): string | undefined {
  const direct = meta.get(['m', `machine-${machineId}`, 'name']);
  if (typeof direct === 'string' && direct) return direct;
  const entry = meta.get(['m', `machine-${machineId}`]);
  if (record(entry) && typeof entry.name === 'string' && entry.name)
    return entry.name;
  return undefined;
}

function changeRoleTargets(
  value: Record<string, unknown>,
  targets: RoleTarget[],
  changes: TargetChange[],
  agents: RoleAgent[],
  machines: Map<string, Flock>,
) {
  const changesByMachine = new Map<string, TargetChange>();
  const sources = new Set<string>();
  for (const change of changes) {
    const original = targets.find(
      (target) => target.machineId === change.fromMachineId,
    );
    if (!original || sources.has(change.fromMachineId))
      throw new Error('role_invalid');
    sources.add(change.fromMachineId);
    if (
      original.machineId === change.machineId &&
      original.agentConfigId === change.agentConfigId
    )
      continue;
    if (
      !agents.some(
        (agent) =>
          agent.machineId === change.machineId &&
          agent.id === change.agentConfigId,
      )
    )
      throw new Error('role_target_unavailable');
    changesByMachine.set(change.fromMachineId, change);
  }
  if (!changesByMachine.size) return false;

  const expected = new Map(
    targets.map((target) => {
      const destination = changesByMachine.get(target.machineId) ?? target;
      return [destination.machineId, destination.agentConfigId];
    }),
  );
  if (expected.size !== targets.length) throw new Error('role_invalid');

  const seenSources = new Set<string>();
  const rewrite = (target: unknown) => {
    if (!record(target) || typeof target.machineId !== 'string') return target;
    const machineId = target.machineId;
    seenSources.add(machineId);
    const change = changesByMachine.get(machineId);
    if (!change) return target;
    const rawMemory = record(target.runConfig)
      ? target.runConfig.memory
      : undefined;
    // Memory associations belong to a machine: preserve on the same machine,
    // and across machines only when the destination has the same association.
    const keepMemory =
      rawMemory !== undefined &&
      (change.machineId === machineId ||
        hasMachineMemory(machines, change.machineId, rawMemory));
    return {
      ...target,
      machineId: change.machineId,
      agentConfigId: change.agentConfigId,
      runConfig: keepMemory ? { memory: rawMemory } : {},
    };
  };

  if (value.v === 2 && Array.isArray(value.targets)) {
    const next: unknown[] = [];
    for (const target of value.targets) {
      if (
        record(target) &&
        typeof target.machineId === 'string' &&
        seenSources.has(target.machineId)
      )
        continue;
      next.push(rewrite(target));
    }
    value.targets = next;
  } else {
    Object.assign(value, rewrite(value));
    if (Array.isArray(value.additionalTargets)) {
      const next: unknown[] = [];
      for (const target of value.additionalTargets) {
        if (
          record(target) &&
          typeof target.machineId === 'string' &&
          seenSources.has(target.machineId)
        )
          continue;
        next.push(rewrite(target));
      }
      if (next.length) value.additionalTargets = next;
      else delete value.additionalTargets;
    }
  }
  const updated = readRole(value, value.id)?.targets;
  if (
    updated?.length !== expected.size ||
    updated.some(
      (target) => expected.get(target.machineId) !== target.agentConfigId,
    )
  )
    throw new Error('role_invalid');
  return true;
}

export type RoleWorkspaceOptions = {
  /** Live, caught-up `${workspaceId}:wf:workspace` replica owned by the runtime watcher. */
  workspaceReplica?: () =>
    { flock: Flock; missing?: boolean; synced?: boolean } | undefined;
  /** Current workspace presence, surfaced as onlineMachineIds when live. */
  presence?: MachinePresence;
  /** Called after a write lands on the server with the updated Flock and whether it created the stream. */
  onWritten?: (flock: Flock, created: boolean) => void;
  /** Called when a list read finds a stream the watcher still marks as missing. */
  onStreamDiscovered?: () => void;
};

export function roleSnapshot(
  flock: Flock,
  userId: string,
  meta: Flock,
  machines: Map<string, Flock>,
  presence?: MachinePresence,
): AgentRoleSnapshot {
  const created = creationOptions(undefined, meta, machines);
  const agents: RoleAgent[] = created.agents;
  const capabilities = created.capabilities.map(sanitizeCapabilityForRole);
  const roles: AgentRoleItem[] = [];
  for (const row of flock.scan({ prefix: ['agentRole'], includeRaw: false })) {
    if (row.key.length !== 2 || row.key[0] !== 'agentRole') continue;
    const role = readRole(row.value, row.key[1]);
    if (!role || !readableRole(role, userId)) continue;
    roles.push({
      id: role.id,
      ownerUserId: role.ownerUserId,
      visibility: role.visibility,
      name: role.name,
      description: role.description ?? '',
      promptPrefix: role.promptPrefix ?? '',
      emoji: role.emoji ?? DEFAULT_ROLE_EMOJI,
      revision: role.revision,
      updatedAt: role.updatedAt,
      targets: role.targets.map((target) => {
        const agent = agents.find(
          (agent) =>
            agent.machineId === target.machineId &&
            agent.id === target.agentConfigId,
        );
        let state: AgentRoleItem['targets'][number]['state'] = 'configured';
        if (!machines.has(target.machineId)) state = 'machineUnavailable';
        else if (!agent) state = 'agentUnavailable';
        // Memory stays out of the listing; the runtime applies it when the Role runs.
        const { memory: _memory, ...pinned } = roleRunConfig(target.runConfig);
        return {
          machineId: target.machineId,
          agentConfigId: target.agentConfigId,
          ...(target.alias ? { alias: target.alias } : {}),
          ...(Object.keys(pinned).length ? { runConfig: pinned } : {}),
          machineName:
            agent?.machineName ??
            machineNameFor(meta, target.machineId) ??
            target.machineId,
          agentName: agent?.name ?? target.agentConfigId,
          state,
        };
      }),
    });
  }
  return {
    roles: roles.sort(
      (a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id),
    ),
    agents,
    capabilities,
    ...(presence?.state === 'live'
      ? { onlineMachineIds: [...presence.onlineMachineIds] }
      : {}),
  };
}

function targetSignature(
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

export async function roleSettings(
  request: AgentRoleRequest,
  userId: string,
  meta: Flock,
  machines: Map<string, Flock>,
  grant: Parameters<typeof openSettings>[1],
  signal: AbortSignal,
  checkScope: () => void = () => {},
  options?: RoleWorkspaceOptions,
) {
  if (!userId || !['list', 'save', 'delete'].includes(request.action))
    throw new Error('role_invalid');
  checkScope();
  const synced =
    request.action === 'list' ? options?.workspaceReplica?.() : undefined;
  if (synced?.synced && !synced.missing)
    return roleSnapshot(
      synced.flock,
      userId,
      meta,
      machines,
      options?.presence,
    );
  const stream = `${request.workspaceId}:wf:workspace`;
  let replica;
  let missing = false;
  try {
    replica = await openSettings(stream, grant, signal, {
      cached: true,
    });
    if (request.action === 'list' && synced?.missing)
      options?.onStreamDiscovered?.();
  } catch (error) {
    if (error instanceof Error && error.message === 'forbidden')
      throw new Error('role_forbidden');
    if (!(error instanceof Error) || error.message !== 'not_found') throw error;
    if (
      request.action !== 'list' &&
      (request.action !== 'save' || request.base !== null)
    )
      throw new Error('role_conflict');
    replica = {
      flock: new Flock(`lody-ios-roles-${crypto.randomUUID()}`),
      client: await clientFor(stream, grant),
    };
    missing = true;
  }
  const { flock, client } = replica;
  checkScope();
  const snapshot = () =>
    roleSnapshot(flock, userId, meta, machines, options?.presence);
  const before = snapshot();
  if (request.action === 'list') return before;
  const base = request.base;
  const id = request.action === 'save' ? request.id : base?.id;
  if (!isValidRoleIdentifier(id)) throw new Error('role_invalid');
  const key = ['agentRole', id];
  const raw = flock.get(key);
  const current = before.roles.find((role) => role.id === id);
  if (base) {
    if (!current || current.ownerUserId !== userId || base.id !== id)
      throw new Error('role_read_only');
    const fields = [
      'name',
      'description',
      'promptPrefix',
      'visibility',
      'ownerUserId',
      'revision',
      'updatedAt',
    ] as const;
    if (
      !Array.isArray(base.targets) ||
      !base.targets.every(record) ||
      fields.some((field) => current[field] !== base[field]) ||
      targetSignature(current.targets) !== targetSignature(base.targets)
    )
      throw new Error('role_conflict');
  } else if (raw !== undefined) throw new Error('role_conflict');
  const version = flock.version();
  if (request.action === 'delete') {
    if (!base) throw new Error('role_invalid');
    flock.delete(key);
  } else {
    const fields = request.fields;
    if (
      !record(fields) ||
      typeof fields.name !== 'string' ||
      !roleSlug(fields.name) ||
      Array.from(fields.name.trim()).length > 60 ||
      /[\x00-\x1f\x7f]/.test(fields.name) ||
      typeof fields.description !== 'string' ||
      Array.from(fields.description).length > 140 ||
      typeof fields.promptPrefix !== 'string' ||
      fields.promptPrefix.length > 32000 ||
      fields.promptPrefix.includes('\0') ||
      !['private', 'workspace'].includes(fields.visibility) ||
      (fields.emoji !== undefined &&
        (typeof fields.emoji !== 'string' ||
          !roleEmoji(fields.emoji) ||
          Array.from(fields.emoji).length > 8))
    )
      throw new Error('role_invalid');
    const slug = roleSlug(fields.name);
    const otherSlugs = new Set<string>();
    for (const role of before.roles) {
      if (role.id === id) continue;
      otherSlugs.add(roleSlug(role.name));
      for (const target of role.targets) {
        if (target.alias) otherSlugs.add(roleSlug(target.alias));
      }
    }
    if (otherSlugs.has(slug)) throw new Error('role_duplicate');
    let value: Record<string, unknown>;
    let switched = false;
    if (request.targets !== undefined) {
      if (request.targetChanges?.length || !Array.isArray(request.targets))
        throw new Error('role_invalid');
      const built = buildAuthoredTargets(
        request.targets,
        record(raw) ? raw : undefined,
        before.agents,
        machines,
      );
      if (built.length > 1) {
        const ownSlugs = new Set([slug]);
        for (const entry of built) {
          const aliasSlug =
            typeof entry.alias === 'string' ? roleSlug(entry.alias) : '';
          if (!aliasSlug) continue;
          if (otherSlugs.has(aliasSlug) || ownSlugs.has(aliasSlug))
            throw new Error('role_duplicate');
          ownSlugs.add(aliasSlug);
        }
      }
      value =
        current && record(raw)
          ? { ...raw }
          : {
              v: 1,
              id,
              ownerUserId: userId,
              createdAt: Date.now(),
            };
      if (built.length === 1) {
        const [first] = built;
        delete value.targets;
        delete value.additionalTargets;
        delete value.alias;
        Object.assign(value, first, { v: 1 });
      } else {
        delete value.machineId;
        delete value.agentConfigId;
        delete value.runConfig;
        delete value.alias;
        delete value.additionalTargets;
        value.v = 2;
        value.targets = built;
      }
      const nextTargets = built.map((entry) => ({
        machineId: String(entry.machineId),
        agentConfigId: String(entry.agentConfigId),
        alias: typeof entry.alias === 'string' ? entry.alias : undefined,
        runConfig: entry.runConfig,
      }));
      switched =
        !current ||
        targetSignature(current.targets) !== targetSignature(nextTargets);
    } else {
      if (
        current?.targets.some(
          (target) => !!target.alias && roleSlug(target.alias) === slug,
        )
      )
        throw new Error('role_duplicate');
      if (current && record(raw)) {
        value = { ...raw };
        switched = changeRoleTargets(
          value,
          current.targets,
          request.targetChanges ?? [],
          before.agents,
          machines,
        );
      } else {
        if (request.targetChanges?.length) throw new Error('role_invalid');
        const agent = before.agents.find(
          (agent) =>
            agent.id === request.target?.agentConfigId &&
            agent.machineId === request.target?.machineId,
        );
        if (!agent) throw new Error('role_target_unavailable');
        const { memory: _ignoredMemory, ...safeRunConfig } = roleRunConfig(
          request.target?.runConfig,
        );
        value = {
          v: 1,
          id,
          ownerUserId: userId,
          createdAt: Date.now(),
          machineId: agent.machineId,
          agentConfigId: agent.id,
          runConfig: safeRunConfig,
        };
      }
    }
    const name = fields.name.trim(),
      description = fields.description,
      promptPrefix = fields.promptPrefix.trim(),
      emoji = fields.emoji === undefined ? undefined : roleEmoji(fields.emoji);
    if (
      current &&
      !switched &&
      current.name === name &&
      current.description === description &&
      current.promptPrefix === promptPrefix &&
      current.visibility === fields.visibility &&
      (emoji === undefined || current.emoji === emoji)
    )
      return snapshot();
    Object.assign(value, {
      name,
      description,
      promptPrefix,
      visibility: fields.visibility,
      ...(emoji ? { emoji } : {}),
      revision: (current?.revision ?? 0) + 1,
      updatedAt: Date.now(),
    });
    flock.set(key, value as Parameters<Flock['set']>[1]);
  }
  flock.commit();
  signal.throwIfAborted();
  checkScope();
  let saved;
  try {
    if (missing) {
      const created = await client.create({
        contentType: 'application/octet-stream',
      });
      if (!created.ok)
        throw new Error(
          created.result.code === 'forbidden'
            ? 'role_forbidden'
            : 'role_write_unknown',
        );
      signal.throwIfAborted();
      checkScope();
    }
    saved = await client.append({
      part: {
        contentType: 'application/octet-stream',
        body: encodeFrame(
          new TextEncoder().encode(JSON.stringify(flock.exportJson(version))),
        ),
      },
    });
  } catch (error) {
    if (error instanceof Error && error.message === 'role_forbidden')
      throw error;
    throw new Error('role_write_unknown');
  }
  if (!saved.ok)
    throw new Error(
      saved.result.code === 'forbidden'
        ? 'role_forbidden'
        : 'role_write_unknown',
    );
  checkScope();
  forgetSettings(stream);
  options?.onWritten?.(flock, missing);
  return snapshot();
}
