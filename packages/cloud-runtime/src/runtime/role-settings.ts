/**
 * Workspace Agent Role listing and authoring over `${workspaceId}:wf:workspace`.
 *
 * Invariants that types cannot enforce:
 * - Capabilities projected for Role authoring pass `sensitiveRoleOption` into
 *   `creationOptions` so secret-shaped keys are stripped at projection time and
 *   never leak across the runtime↔host bridge.
 * - `runConfig.memory` is preserved for unchanged machines (and across machines
 *   only when the destination holds the identical memory association) but never
 *   exposed in `AgentRoleSnapshot` or written from client input.
 * - Single-target Roles serialize as v1 inline rows with no `alias`; 2+ targets
 *   serialize as v2 `targets[]` rows with unique slugs across all Roles/aliases.
 * - Writes compare `base` against the fresh server row (including target order
 *   and canonical runConfig) and throw `role_conflict` on any divergence.
 */
import { Flock, type ExportBundle } from '@loro-dev/flock-wasm/base64';
import type {
  AgentRoleItem,
  AgentRoleRequest,
  AgentRoleSnapshot,
  RoleAgent,
  RoleTargetInput,
} from '../models/agent-roles';
import type { MachinePresence } from '../models/machines';
import {
  DEFAULT_ROLE_EMOJI,
  isRoleIdentifier,
  publicRoleRunConfig,
  rawRoleTargets,
  readRole,
  readableRole,
  record,
  roleAlias,
  roleEmoji,
  roleSlug,
  roleTargetsSignature,
  sensitiveRoleOption,
} from '../protocol/agent-roles';
import { stageFlockAppend } from './flock-stage.ts';
import type { WorkspaceFlockReplica } from './agent-roles';
import { creationOptions, machineNameFor } from './create-session';
import { clientFor } from './session';
import { forgetSettings, openSettings } from './settings';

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

function buildAuthoredTargets(
  inputs: RoleTargetInput[],
  raw: Record<string, unknown> | undefined,
  agents: RoleAgent[],
  machines: Map<string, Flock>,
): Record<string, unknown>[] {
  if (!inputs.length || inputs.length > 64) throw new Error('role_invalid');
  const seenMachines = new Set<string>();
  const existingByMachine = rawRoleTargets(raw);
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
      !isRoleIdentifier(input.machineId) ||
      !isRoleIdentifier(input.agentConfigId) ||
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
    const safeRunConfig = publicRoleRunConfig(input.runConfig);
    const existingMemory =
      existing && record(existing.runConfig)
        ? existing.runConfig.memory
        : undefined;
    // Memory associations belong to a machine: preserve on the same machine,
    // and across machines only when the destination has the same association.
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

export type RoleWorkspaceOptions = {
  /** Live, caught-up `${workspaceId}:wf:workspace` replica owned by the runtime watcher. */
  workspaceReplica?: () => WorkspaceFlockReplica | undefined;
  /** Current workspace presence, surfaced as onlineMachineIds when live. */
  presence?: MachinePresence;
  /** Called after a write lands on the server with the updated Flock, whether it created the stream, and the confirmed delta. */
  onWritten?: (flock: Flock, created: boolean, delta?: ExportBundle) => void;
  /** Called when a list read finds a stream the watcher still marks as missing. */
  onStreamDiscovered?: () => void;
};

export function roleSnapshot(
  flock: Pick<Flock, 'scan'>,
  userId: string,
  meta: Flock,
  machines: Map<string, Flock>,
  presence?: MachinePresence,
): AgentRoleSnapshot {
  const created = creationOptions(
    undefined,
    meta,
    machines,
    [],
    sensitiveRoleOption,
  );
  const agents: RoleAgent[] = created.agents;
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
          (entry) =>
            entry.machineId === target.machineId &&
            entry.id === target.agentConfigId,
        );
        let state: AgentRoleItem['targets'][number]['state'] = 'configured';
        if (!machines.has(target.machineId)) state = 'machineUnavailable';
        else if (!agent) state = 'agentUnavailable';
        // Memory stays out of the listing; the runtime applies it when the Role runs.
        const pinned = publicRoleRunConfig(target.runConfig);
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
    capabilities: created.capabilities,
    ...(presence?.state === 'live'
      ? { onlineMachineIds: [...presence.onlineMachineIds] }
      : {}),
  };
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
): Promise<AgentRoleSnapshot> {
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
      flock: new Flock('lody-ios-roles-reader'),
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
  if (!isRoleIdentifier(id)) throw new Error('role_invalid');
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
      roleTargetsSignature(current.targets) !==
        roleTargetsSignature(base.targets)
    )
      throw new Error('role_conflict');
  } else if (raw !== undefined) throw new Error('role_conflict');
  let nextRoleValue: Record<string, unknown> | undefined;
  if (request.action === 'delete') {
    if (!base) throw new Error('role_invalid');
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
      if (!Array.isArray(request.targets)) throw new Error('role_invalid');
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
        roleTargetsSignature(current.targets) !==
          roleTargetsSignature(nextTargets);
    } else if (current && record(raw)) {
      // Metadata-only edit (e.g. Role proposal acceptance) keeps existing targets intact.
      if (
        current.targets.some(
          (target) => !!target.alias && roleSlug(target.alias) === slug,
        )
      )
        throw new Error('role_duplicate');
      value = { ...raw };
    } else {
      throw new Error('role_invalid');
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
    nextRoleValue = value;
  }
  signal.throwIfAborted();
  checkScope();
  let delta: ExportBundle;
  try {
    delta = await stageFlockAppend(
      flock,
      client,
      (staged) => {
        if (request.action === 'delete') staged.delete(key);
        else staged.set(key, nextRoleValue as Parameters<Flock['set']>[1]);
      },
      {
        peerKey: stream,
        beforeAppend: async () => {
          signal.throwIfAborted();
          checkScope();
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
        },
      },
    );
  } catch (error) {
    if (error instanceof Error && error.message === 'role_forbidden')
      throw error;
    if (error instanceof Error && error.message === 'forbidden')
      throw new Error('role_forbidden');
    throw new Error('role_write_unknown');
  }
  checkScope();
  forgetSettings(stream);
  options?.onWritten?.(flock, missing, delta);
  return snapshot();
}
