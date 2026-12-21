import type { Flock } from '@loro-dev/flock-wasm/base64';
import type { StreamsClient } from '@loro-dev/streams-client';
import { stageFlockAppend } from './flock-stage.ts';

type RpcReply = {
  result?: unknown;
  error?: { code?: string; message?: string; data?: unknown };
};

export type MachinePingRpc = (
  workspaceId: string,
  machineId: string,
  method: string,
  params: unknown,
  getGrant: Grant,
  signal: AbortSignal,
  onProgress?: (progress: Record<string, unknown>) => void,
  timeoutMs?: number,
) => Promise<RpcReply>;

type Grant = (() => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
}>) & {
  invalidate?: (failedToken?: string) => void;
};

export type MachineSettingsProject = {
  id: string;
  localProjectId: string;
  name: string;
  rootPath: string;
};

export type MachineSettingsAgent = {
  id: string;
  name: string;
  cliType?: string;
  agentType?: string;
};

export type MachineSettingsItem = {
  id: string;
  name: string;
  os: string;
  cliVersion: string;
  ownerUserId: string;
  hostType: 'personal' | 'cloud';
  online: boolean;
  projects: MachineSettingsProject[];
  agents: MachineSettingsAgent[];
};

export type MachinePresenceSnapshot = {
  state: 'live' | 'unknown';
  onlineMachineIds: readonly string[];
};

const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');

function machineResources(
  machineId: string,
  machineFlock: Flock | undefined,
): { projects: MachineSettingsProject[]; agents: MachineSettingsAgent[] } {
  const projects: MachineSettingsProject[] = [];
  const agents: MachineSettingsAgent[] = [];
  if (!machineFlock) return { projects, agents };
  for (const row of [
    ...machineFlock.scan({ prefix: ['localProject'], includeRaw: false }),
    ...machineFlock.scan({ prefix: ['agentConfig'], includeRaw: false }),
  ]) {
    if (row.key.length !== 2 || row.value === undefined) continue;
    const keyKind = row.key[0];
    const entryId = text(row.key[1]);
    if (!entryId) continue;
    const value = object(row.value);
    if (keyKind === 'localProject') {
      const rootPath = text(value.rootPath);
      if (!rootPath) continue;
      projects.push({
        id: `${machineId}:local:${entryId}`,
        localProjectId: entryId,
        name: text(value.name) || entryId,
        rootPath,
      });
    } else if (keyKind === 'agentConfig' && value.id === entryId) {
      const cliType = text(value.cliType) || undefined;
      const agentType = text(value.agentType) || undefined;
      agents.push({
        id: entryId,
        name: text(value.name) || entryId,
        ...(cliType ? { cliType } : {}),
        ...(agentType ? { agentType } : {}),
      });
    }
  }
  projects.sort((a, b) => a.name.localeCompare(b.name));
  agents.sort((a, b) => a.name.localeCompare(b.name));
  return { projects, agents };
}

export function listMachinesFromMeta(
  metaFlock: Flock,
  machineFlocks: ReadonlyMap<string, Flock>,
  presence: MachinePresenceSnapshot,
): MachineSettingsItem[] {
  const active = new Set<string>();
  const metadata = new Map<string, Record<string, unknown>>();
  for (const row of metaFlock.scan({
    start: { kind: 'inclusive', key: ['e', 'machine-'] },
    end: { kind: 'exclusive', key: ['e', 'machine.'] },
    includeRaw: false,
  })) {
    const id = text(row.key[1]);
    if (row.key[0] === 'e' && row.value === true && id.startsWith('machine-'))
      active.add(id);
  }
  for (const row of metaFlock.scan({
    start: { kind: 'inclusive', key: ['m', 'machine-'] },
    end: { kind: 'exclusive', key: ['m', 'machine.'] },
    includeRaw: false,
  })) {
    const id = text(row.key[1]);
    if (row.key[0] !== 'm' || !id.startsWith('machine-')) continue;
    const fields =
      metadata.get(id) ?? (Object.create(null) as Record<string, unknown>);
    if (row.key.length === 2) Object.assign(fields, object(row.value));
    else if (typeof row.key[2] === 'string') {
      if (row.value === undefined) delete fields[row.key[2]];
      else fields[row.key[2]] = row.value;
    }
    metadata.set(id, fields);
  }
  const onlineSet =
    presence.state === 'live'
      ? new Set(presence.onlineMachineIds)
      : new Set<string>();
  const items: MachineSettingsItem[] = [];
  for (const roomId of active) {
    const machineId = roomId.slice('machine-'.length);
    if (!machineId) continue;
    const fields = metadata.get(roomId) ?? {};
    const ownerUserId = text(fields.ownerUserId);
    const hostType =
      text(fields.hostType) === 'cloud' || ownerUserId.startsWith('svc_ws_')
        ? 'cloud'
        : 'personal';
    const { projects, agents } = machineResources(
      machineId,
      machineFlocks.get(machineId),
    );
    items.push({
      id: machineId,
      name: text(fields.name) || machineId,
      os: text(fields.os),
      cliVersion: text(fields.cliVersion),
      ownerUserId,
      hostType,
      online: onlineSet.has(machineId),
      projects,
      agents,
    });
  }
  return items.sort((a, b) => {
    if (a.online !== b.online) return a.online ? -1 : 1;
    return a.name.localeCompare(b.name);
  });
}

function readMachineRecord(metaFlock: Flock, machineId: string) {
  const roomId = `machine-${machineId}`;
  if (metaFlock.get(['e', roomId]) !== true) return undefined;
  const fields: Record<string, unknown> = {
    ...object(metaFlock.get(['m', roomId])),
  };
  for (const field of ['name', 'os', 'cliVersion', 'ownerUserId', 'hostType']) {
    const value = metaFlock.get(['m', roomId, field]);
    if (value !== undefined) fields[field] = value;
  }
  return { roomId, fields };
}

export async function renameMachineMeta(
  args: {
    machineId: string;
    expectedName: string;
    name: string;
    userId: string;
  },
  meta: { flock: Flock; client: StreamsClient },
) {
  const trimmed = args.name.trim();
  if (!trimmed || trimmed.length > 200 || trimmed.includes('\0'))
    throw new Error('machine_invalid');
  const existing = readMachineRecord(meta.flock, args.machineId);
  if (!existing) throw new Error('machine_not_found');
  const owner = text(existing.fields.ownerUserId);
  if (!args.userId || owner !== args.userId)
    throw new Error('machine_read_only');
  const currentName = text(existing.fields.name) || args.machineId;
  if (args.expectedName && currentName !== args.expectedName)
    throw new Error('machine_conflict');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['m', existing.roomId, 'name'], trimmed);
  });
}

export async function removeMachineMeta(
  args: {
    machineId: string;
    userId: string;
    allowAdmin: boolean;
    presence: MachinePresenceSnapshot;
  },
  meta: { flock: Flock; client: StreamsClient },
) {
  const existing = readMachineRecord(meta.flock, args.machineId);
  if (!existing) return;
  if (
    args.presence.state === 'live' &&
    args.presence.onlineMachineIds.includes(args.machineId)
  )
    throw new Error('machine_online');
  const owner = text(existing.fields.ownerUserId);
  const isOwner = Boolean(args.userId && owner === args.userId);
  if (!isOwner && !args.allowAdmin) throw new Error('machine_read_only');
  await stageFlockAppend(meta.flock, meta.client, (staged) => {
    staged.set(['e', existing.roomId], false);
  });
}

/** The ping's own deadline or the RPC wait ran out. */
export function isPingTimeout(error: unknown, signal?: AbortSignal) {
  const reason = signal?.aborted ? signal.reason : undefined;
  const named = (value: unknown) =>
    !!value &&
    typeof value === 'object' &&
    ((value as { name?: unknown }).name === 'TimeoutError' ||
      (value as { code?: unknown }).code === 'timeout');
  return named(error) || named(reason);
}

export async function pingWorkspaceMachine(
  args: { workspaceId: string; machineId: string },
  grant: Grant,
  signal: AbortSignal,
  presence: MachinePresenceSnapshot,
  rpc: MachinePingRpc,
  check?: () => void,
): Promise<number> {
  if (
    presence.state !== 'live' ||
    !presence.onlineMachineIds.includes(args.machineId)
  )
    throw new Error('machine_unavailable');
  const startedAt = Date.now();
  let reply;
  try {
    reply = await rpc(
      args.workspaceId,
      args.machineId,
      'machine/ping',
      { requestId: crypto.randomUUID() },
      grant,
      signal,
      undefined,
      25_000,
    );
  } catch (error) {
    // No answer in time is its own outcome ("Ping timed out"), not a failed write.
    if (isPingTimeout(error, signal)) throw new Error('machine_ping_timeout');
    throw error;
  }
  check?.();
  if (reply.error) {
    throw new Error(
      reply.error.message || reply.error.code || 'machine_ping_failed',
    );
  }
  const record = object(reply.result);
  const ok =
    record.pong === true ||
    record.message === 'pong' ||
    (record.success === true && record.message === 'pong');
  if (!ok) {
    throw new Error(
      typeof record.error === 'string' && record.error
        ? record.error
        : 'machine_ping_failed',
    );
  }
  return Math.max(0, Math.round(Date.now() - startedAt));
}
