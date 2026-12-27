import {
  CHANNEL_POLICY,
  metaEphemeralURL,
  watchMetaEphemeral,
  type EphemeralGrant,
} from './ephemeral-channel.ts';
import type { MachinePresence, MachineResources } from '../models/machines.ts';
import type { CreationOptions } from '../models/send.ts';
import {
  parseLiveSessionStatus,
  type LiveSessionStatus,
} from '../models/session.ts';

// Official Lody presence protocol: durable machine metadata is not liveness.
export const machinePresenceTTL = CHANNEL_POLICY.presence.ttlMs;

export type SessionPresenceDetail = 'running' | 'initializing' | 'waiting';
export type SessionPresenceReader = (
  sessionId: string,
) => SessionPresenceDetail | undefined;
export type LiveSessionStatusReader = (
  sessionId: string,
) => LiveSessionStatus | undefined;

export { parseLiveSessionStatus };

export function availableCreationOptions(
  options: CreationOptions,
  presence: MachinePresence,
): CreationOptions {
  const online = new Set(presence.onlineMachineIds);
  let availability: NonNullable<CreationOptions['availability']> = 'online';
  if (presence.state !== 'live') availability = 'unknown';
  else if (
    options.project?.machineId &&
    !options.project.id.startsWith('github:')
  ) {
    if (!online.has(options.project.machineId)) availability = 'offline';
  } else if (!online.size) availability = 'offline';
  return {
    ...options,
    agents: options.agents.filter(
      (agent) => presence.state === 'live' && online.has(agent.machineId),
    ),
    availability,
    onlineMachineIds: presence.state === 'live' ? [...online] : undefined,
  };
}

const nonNegativeInt = (value: unknown): number | undefined =>
  typeof value === 'number' &&
  Number.isFinite(value) &&
  Number.isInteger(value) &&
  value >= 0
    ? value
    : undefined;

const positiveInt = (value: unknown): number | undefined => {
  const parsed = nonNegativeInt(value);
  return parsed !== undefined && parsed >= 1 ? parsed : undefined;
};

function parseMachineResources(raw: unknown): MachineResources | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const r = raw as Record<string, unknown>;
  const cp = nonNegativeInt(r.cp);
  const cc = positiveInt(r.cc);
  const mu = nonNegativeInt(r.mu);
  const mt = positiveInt(r.mt);
  if (
    cp === undefined ||
    cc === undefined ||
    mu === undefined ||
    mt === undefined
  )
    return undefined;
  const hasDf = r.df !== undefined && r.df !== null;
  const hasDt = r.dt !== undefined && r.dt !== null;
  if (hasDf !== hasDt) return undefined;
  if (hasDf) {
    const df = nonNegativeInt(r.df);
    const dt = positiveInt(r.dt);
    if (df === undefined || dt === undefined) return undefined;
    return { cp, cc, mu, mt, df, dt };
  }
  return { cp, cc, mu, mt };
}

export function machineResources(
  states: Record<string, unknown>,
  now: number,
): Record<string, MachineResources> {
  const latest = new Map<
    string,
    { resources: MachineResources; updatedAt: number }
  >();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      state.kind !== 'machine' ||
      typeof state.machineId !== 'string' ||
      !state.machineId ||
      typeof state.instanceId !== 'string' ||
      !state.instanceId ||
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt)
    )
      continue;
    if (now - state.updatedAt >= machinePresenceTTL) continue;
    const resources = parseMachineResources(state.r);
    if (!resources) continue;
    const prev = latest.get(state.machineId);
    if (!prev || state.updatedAt > prev.updatedAt) {
      latest.set(state.machineId, { resources, updatedAt: state.updatedAt });
    }
  }
  const result: Record<string, MachineResources> = {};
  for (const id of [...latest.keys()].sort()) {
    result[id] = latest.get(id)!.resources;
  }
  return result;
}

export function onlineMachines(
  states: Record<string, unknown>,
  now: number,
): string[] {
  const ids = new Set<string>();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      state.kind !== 'machine' ||
      typeof state.machineId !== 'string' ||
      !state.machineId ||
      typeof state.instanceId !== 'string' ||
      !state.instanceId ||
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt)
    )
      continue;
    if (now - state.updatedAt < machinePresenceTTL) ids.add(state.machineId);
  }
  return [...ids].sort();
}

function sessionPresenceDetail(
  status: LiveSessionStatus,
): SessionPresenceDetail {
  if (status.type === 'requestPermission') return 'waiting';
  return status.type;
}

function activeLiveSessionEntries(
  states: Record<string, unknown>,
  now: number,
): Map<string, { status: LiveSessionStatus; expiresAt: number }> {
  const latest = new Map<
    string,
    { status: LiveSessionStatus; updatedAt: number }
  >();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      state.kind !== 'session' ||
      typeof state.sessionId !== 'string' ||
      !state.sessionId ||
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt)
    )
      continue;
    if (Math.abs(now - state.updatedAt) >= machinePresenceTTL) continue;
    const status = parseLiveSessionStatus(state.status);
    if (!status) continue;
    const prev = latest.get(state.sessionId);
    if (!prev || state.updatedAt >= prev.updatedAt)
      latest.set(state.sessionId, { status, updatedAt: state.updatedAt });
  }
  const result = new Map<
    string,
    { status: LiveSessionStatus; expiresAt: number }
  >();
  for (const [sessionId, entry] of latest) {
    result.set(sessionId, {
      status: entry.status,
      expiresAt: entry.updatedAt + machinePresenceTTL,
    });
  }
  return result;
}

export function activeLiveSessionStatuses(
  states: Record<string, unknown>,
  now: number,
): Map<string, LiveSessionStatus> {
  const result = new Map<string, LiveSessionStatus>();
  for (const [sessionId, entry] of activeLiveSessionEntries(states, now)) {
    result.set(sessionId, entry.status);
  }
  return result;
}

export function activeSessionStatuses(
  states: Record<string, unknown>,
  now: number,
): Map<string, SessionPresenceDetail> {
  const result = new Map<string, SessionPresenceDetail>();
  for (const [sessionId, status] of activeLiveSessionStatuses(states, now)) {
    result.set(sessionId, sessionPresenceDetail(status));
  }
  return result;
}

export function presenceURL(grant: EphemeralGrant, workspace: string) {
  return metaEphemeralURL('presence', grant, workspace);
}

function projectPresenceSnapshot(
  states: Record<string, unknown>,
  now: number,
): {
  onlineMachineIds: string[];
  resources: Record<string, MachineResources>;
  sessionEntries: Map<string, { status: LiveSessionStatus; expiresAt: number }>;
  sessionStatuses: Map<string, LiveSessionStatus>;
} {
  const onlineIds = new Set<string>();
  const latestResources = new Map<
    string,
    { resources: MachineResources; updatedAt: number }
  >();
  const latestSessions = new Map<
    string,
    { status: LiveSessionStatus; updatedAt: number }
  >();
  for (const value of Object.values(states)) {
    if (!value || typeof value !== 'object') continue;
    const state = value as Record<string, unknown>;
    if (
      typeof state.updatedAt !== 'number' ||
      !Number.isFinite(state.updatedAt) ||
      now - state.updatedAt >= machinePresenceTTL
    )
      continue;
    if (state.kind === 'machine') {
      if (
        typeof state.machineId !== 'string' ||
        !state.machineId ||
        typeof state.instanceId !== 'string' ||
        !state.instanceId
      )
        continue;
      onlineIds.add(state.machineId);
      const parsedResources = parseMachineResources(state.r);
      if (parsedResources) {
        const prev = latestResources.get(state.machineId);
        if (!prev || state.updatedAt > prev.updatedAt) {
          latestResources.set(state.machineId, {
            resources: parsedResources,
            updatedAt: state.updatedAt,
          });
        }
      }
    } else if (state.kind === 'session') {
      if (state.updatedAt - now >= machinePresenceTTL) continue;
      if (typeof state.sessionId !== 'string' || !state.sessionId) continue;
      const status = parseLiveSessionStatus(state.status);
      if (!status) continue;
      const prev = latestSessions.get(state.sessionId);
      if (!prev || state.updatedAt >= prev.updatedAt) {
        latestSessions.set(state.sessionId, {
          status,
          updatedAt: state.updatedAt,
        });
      }
    }
  }
  const resources: Record<string, MachineResources> = {};
  for (const id of [...latestResources.keys()].sort()) {
    resources[id] = latestResources.get(id)!.resources;
  }
  const sessionEntries = new Map<
    string,
    { status: LiveSessionStatus; expiresAt: number }
  >();
  const sessionStatuses = new Map<string, LiveSessionStatus>();
  for (const [sessionId, entry] of latestSessions) {
    sessionEntries.set(sessionId, {
      status: entry.status,
      expiresAt: entry.updatedAt + machinePresenceTTL,
    });
    sessionStatuses.set(sessionId, entry.status);
  }
  return {
    onlineMachineIds: [...onlineIds].sort(),
    resources,
    sessionEntries,
    sessionStatuses,
  };
}

export function watchMachinePresence(
  workspace: string,
  getGrant: () => Promise<EphemeralGrant>,
  publish: (value: MachinePresence) => void,
  onSessionReader?: (reader: SessionPresenceReader | undefined) => void,
  onLiveSessionStatuses?: (reader: LiveSessionStatusReader | undefined) => void,
  onEntries?: (
    entries: ReadonlyMap<
      string,
      { status: LiveSessionStatus; expiresAt: number }
    >,
  ) => void,
) {
  let last = '';
  let lastSessionStatuses = '';
  let hasLiveReader = false;
  let live = false;
  let cachedLiveEntries = new Map<
    string,
    { status: LiveSessionStatus; expiresAt: number }
  >();
  const emit = (value: MachinePresence) => {
    const next = JSON.stringify(value);
    if (last === next) return;
    last = next;
    publish(value);
  };
  const emitSessionStatuses = (
    statuses: Map<string, LiveSessionStatus>,
    reader: LiveSessionStatusReader,
  ) => {
    const next = JSON.stringify(
      [...statuses.entries()].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)),
    );
    if (hasLiveReader && lastSessionStatuses === next) return;
    hasLiveReader = true;
    lastSessionStatuses = next;
    onLiveSessionStatuses?.(reader);
  };
  const readLiveSessionStatus: LiveSessionStatusReader = (sessionId) => {
    if (!live) return undefined;
    const entry = cachedLiveEntries.get(sessionId);
    if (!entry) return undefined;
    if (Date.now() >= entry.expiresAt) {
      cachedLiveEntries.delete(sessionId);
      return undefined;
    }
    return entry.status;
  };
  const readSessionStatus: SessionPresenceReader = (sessionId) => {
    const status = readLiveSessionStatus(sessionId);
    return status ? sessionPresenceDetail(status) : undefined;
  };
  const unknown = () => {
    live = false;
    cachedLiveEntries.clear();
    onEntries?.(cachedLiveEntries);
    onSessionReader?.(undefined);
    if (hasLiveReader) {
      hasLiveReader = false;
      lastSessionStatuses = '';
      onLiveSessionStatuses?.(undefined);
    }
    emit({ state: 'unknown', onlineMachineIds: [] });
  };
  return watchMetaEphemeral({
    channel: 'presence',
    workspace,
    getGrant,
    onDisconnect: unknown,
    onSnapshot: (allStates, now) => {
      const wasLive = live;
      live = true;
      const { onlineMachineIds, resources, sessionEntries, sessionStatuses } =
        projectPresenceSnapshot(allStates, now);
      cachedLiveEntries = sessionEntries;
      if (!wasLive) onSessionReader?.(readSessionStatus);
      emit({
        state: 'live',
        onlineMachineIds,
        ...(Object.keys(resources).length > 0
          ? { machineResources: resources }
          : {}),
      });
      emitSessionStatuses(sessionStatuses, readLiveSessionStatus);
      onEntries?.(sessionEntries);
    },
  });
}
