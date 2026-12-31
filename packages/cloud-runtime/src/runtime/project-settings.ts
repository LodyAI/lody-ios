import { Flock, type ExportBundle } from '@loro-dev/flock-wasm/base64';
import type { z } from 'zod/v4';
import type {
  ProjectDefaultMcpState as ProjectDefaultMcpStateSchema,
  ProjectHistoryItem as ProjectHistoryItemSchema,
  ProjectHistoryProviderRef as ProjectHistoryProviderRefSchema,
  ProjectHistoryProviderState as ProjectHistoryProviderStateSchema,
  ProjectHistorySyncSummary as ProjectHistorySyncSummarySchema,
  ProjectSettingsParams,
  ProjectSettingsResult,
  WorktreeScriptConfig as WorktreeScriptConfigSchema,
} from '../contract/projects.ts';
import { stageFlockAppend } from './flock-stage.ts';
import { projectControl } from './local-projects.ts';
import { mcpCatalogFromRows, type WorkspaceMcpFallback } from './mcp.ts';
import { clientFor } from './session.ts';
import { forgetSettings, openSettings } from './settings.ts';

type Request = z.infer<typeof ProjectSettingsParams>;
type Result = z.infer<typeof ProjectSettingsResult>;
type WorktreeScriptConfig = z.infer<typeof WorktreeScriptConfigSchema>;
type ProjectDefaultMcpState = z.infer<typeof ProjectDefaultMcpStateSchema>;
type ProjectHistoryItem = z.infer<typeof ProjectHistoryItemSchema>;
type ProjectHistoryProviderRef = z.infer<
  typeof ProjectHistoryProviderRefSchema
>;
type ProjectHistoryProviderState = z.infer<
  typeof ProjectHistoryProviderStateSchema
>;
type ProjectHistorySyncSummary = z.infer<
  typeof ProjectHistorySyncSummarySchema
>;
type Grant = Parameters<typeof openSettings>[1];

const HISTORY_CONTROL_TIMEOUT_MS = 120_000;
const WORKTREE_CONTROL_TIMEOUT_MS = 20_000;
const HISTORY_IMPORT_BATCH_SIZE = 5;

const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
const text = (value: unknown): string =>
  typeof value === 'string' ? value : '';
const number = (value: unknown): number | undefined =>
  typeof value === 'number' && Number.isFinite(value) ? value : undefined;

const builtinLabels: Record<string, string> = {
  claude: 'Claude Code',
  codex: 'Codex',
  kimi: 'Kimi Code',
  grok: 'Grok',
  devin: 'Devin',
  pi: 'Pi',
  deepseek: 'DeepSeek Harness',
  bub: 'Bub',
  dimcode: 'Dimcode',
};

function providerDisplayName(
  cliType: string,
  agentType: string,
  configName?: string,
): string {
  const trimmed = configName?.trim();
  if (trimmed) return trimmed;
  if (builtinLabels[agentType]) return builtinLabels[agentType]!;
  if (agentType) return agentType;
  return cliType;
}

function machineRecord(
  meta: Flock,
  machineId: string,
): Record<string, unknown> {
  const root = object(meta.get(['m', `machine-${machineId}`]));
  const merged: Record<string, unknown> = { ...root };
  const prefix = `machine-${machineId}`;
  for (const row of meta.scan({ prefix: ['m', prefix], includeRaw: false })) {
    if (
      row.key.length === 3 &&
      row.key[0] === 'm' &&
      row.key[1] === prefix &&
      typeof row.key[2] === 'string'
    ) {
      if (row.value === undefined) delete merged[row.key[2]];
      else merged[row.key[2]] = row.value;
    }
  }
  return merged;
}

function machineShell(meta: Flock, machineId: string): 'bash' | 'powershell' {
  const record = machineRecord(meta, machineId);
  return text(record.os) === 'win32' ? 'powershell' : 'bash';
}

function machineOwner(meta: Flock, machineId: string): string {
  const record = machineRecord(meta, machineId);
  return text(record.ownerUserId).trim();
}

function decodeWorktreeConfig(raw: unknown): WorktreeScriptConfig {
  const value = object(raw);
  const scripts = object(value.scripts);
  const bash = text(scripts.bash);
  const powershell = text(scripts.powershell);
  const timeoutMs = number(value.timeoutMs);
  return {
    ...(bash ? { bash } : {}),
    ...(powershell ? { powershell } : {}),
    ...(timeoutMs && timeoutMs > 0 ? { timeoutMs: Math.trunc(timeoutMs) } : {}),
  };
}

function encodeWorktreeConfig(
  config: WorktreeScriptConfig,
): Record<string, unknown> {
  const scripts: Record<string, string> = {};
  if (config.bash && config.bash.trim()) scripts.bash = config.bash;
  if (config.powershell && config.powershell.trim())
    scripts.powershell = config.powershell;
  const payload: Record<string, unknown> = { scripts };
  if (typeof config.timeoutMs === 'number' && config.timeoutMs > 0) {
    payload.timeoutMs = Math.trunc(config.timeoutMs);
  }
  return payload;
}

function rawProjectMcpKey(args: {
  projectKind: 'local' | 'github';
  machineId?: string;
  localProjectId?: string;
  repoFullName?: string;
}): { rawKey: string; mobileKey: string } | undefined {
  if (args.projectKind === 'github') {
    const repo = text(args.repoFullName).trim().toLowerCase();
    if (!repo) return undefined;
    return {
      rawKey: JSON.stringify(['v1', 'github', repo]),
      mobileKey: `github:${repo}`,
    };
  }
  const machine = text(args.machineId).trim();
  const localId = text(args.localProjectId).trim();
  if (!machine || !localId) return undefined;
  return {
    rawKey: JSON.stringify(['v1', 'local', machine, localId]),
    mobileKey: `${machine}:local:${localId}`,
  };
}

function normalizeServerIdList(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const seen = new Set<string>();
  const ids: string[] = [];
  for (const item of value) {
    if (typeof item !== 'string') return undefined;
    const trimmed = item.trim();
    if (!trimmed) return undefined;
    if (!seen.has(trimmed)) {
      seen.add(trimmed);
      ids.push(trimmed);
    }
  }
  return ids;
}

function readMachineMcpDefault(
  machineFlock: Flock | undefined,
): string[] | undefined {
  if (!machineFlock) return undefined;
  const row = object(machineFlock.get(['mcpDefault']));
  return normalizeServerIdList(row.ids);
}

const PROJECT_NAME_MAX_LENGTH = 100;

/** One line, as desktop, Web and the CLI store it; empty or over-long names are refused. */
function projectDisplayName(value: string): string | undefined {
  const name = value.replace(/[\s\p{Cc}]+/gu, ' ').trim();
  return name && name.length <= PROJECT_NAME_MAX_LENGTH ? name : undefined;
}

function canManageLocalProjectMachine(options: {
  userId: string;
  machineOwnerUserId: string;
  workspaceId?: string;
  workspaceMode?: 'plaintext' | 'e2ee';
}): boolean {
  if (!options.userId || !options.machineOwnerUserId) return false;
  if (options.machineOwnerUserId === options.userId) return true;
  return (
    options.workspaceMode !== 'e2ee' &&
    Boolean(options.workspaceId) &&
    options.machineOwnerUserId === `svc_ws_${options.workspaceId}`
  );
}

function resolveDefaultMcpState(options: {
  workspaceRows: Iterable<{ key: unknown[]; value?: unknown }>;
  machineDefaultIds: string[] | undefined;
  projectKind: 'local' | 'github';
  mobileKey: string | undefined;
  userId: string;
  machineOwnerUserId: string;
  workspaceId?: string;
  workspaceMode?: 'plaintext' | 'e2ee';
}): ProjectDefaultMcpState {
  const parsed = mcpCatalogFromRows(options.workspaceRows);
  const validIds = new Set(parsed.servers.map((server) => server.id));
  const hasProjectOverride = Boolean(
    options.mobileKey &&
    Object.prototype.hasOwnProperty.call(
      parsed.projectDefaults,
      options.mobileKey,
    ),
  );
  const projectIds = hasProjectOverride
    ? parsed.projectDefaults[options.mobileKey!]
    : undefined;
  const machineIds =
    !hasProjectOverride && options.projectKind === 'local'
      ? options.machineDefaultIds
      : undefined;

  let rawSelected: string[];
  if (projectIds !== undefined) {
    rawSelected = projectIds;
  } else if (machineIds !== undefined) {
    rawSelected = machineIds;
  } else {
    rawSelected = parsed.servers
      .filter((server) => server.enabledByDefault)
      .map((server) => server.id);
  }
  const selectedIds = rawSelected.filter((id) => validIds.has(id));

  let canManage = false;
  let readOnlyReason: ProjectDefaultMcpState['readOnlyReason'];
  if (!options.mobileKey) {
    readOnlyReason = 'no_project';
  } else if (!options.userId) {
    readOnlyReason = 'signed_out';
  } else if (options.projectKind === 'local') {
    if (
      canManageLocalProjectMachine({
        userId: options.userId,
        machineOwnerUserId: options.machineOwnerUserId,
        workspaceId: options.workspaceId,
        workspaceMode: options.workspaceMode,
      })
    ) {
      canManage = true;
    } else {
      readOnlyReason = 'not_owner';
    }
  } else {
    canManage = true;
  }

  return {
    servers: parsed.servers,
    selectedIds,
    customized: hasProjectOverride,
    inheritingMachineDefault: !hasProjectOverride && machineIds !== undefined,
    canManage,
    ...(readOnlyReason ? { readOnlyReason } : {}),
  };
}

function historyProviderFamilyKey(provider: ProjectHistoryProviderRef): string {
  return `${provider.cliType}:${provider.agentType}`;
}

function historyCatalogKey(provider: ProjectHistoryProviderRef): string {
  const family = historyProviderFamilyKey(provider);
  return provider.agentConfigId
    ? `${family}:${provider.agentConfigId}`
    : family;
}

function matchesHistoryProviderBinding(
  agentConfigId: string | undefined,
  provider: ProjectHistoryProviderRef,
): boolean {
  if (!provider.agentConfigId || !agentConfigId) return true;
  return agentConfigId === provider.agentConfigId;
}

function externalHistoryImportKey(options: {
  machineId: string;
  localProjectId: string;
  provider: ProjectHistoryProviderRef;
  sourceAcpSessionId: string;
}): string {
  return [
    options.machineId,
    options.localProjectId,
    historyProviderFamilyKey(options.provider),
    options.sourceAcpSessionId,
  ].join(':');
}

type MetaSessionForHistory = {
  id: string;
  machineId: string;
  createdAt: string;
  cliType: string;
  agentType: string;
  agentConfigId?: string;
  localProjectId?: string;
  externalHistory?: {
    sourceAcpSessionId: string;
    status?: string;
    provider: ProjectHistoryProviderRef;
  };
};

function scanMetaSessionsForHistory(meta: Flock): MetaSessionForHistory[] {
  const active = new Set<string>();
  const fieldsById = new Map<string, Record<string, unknown>>();
  for (const row of meta.scan({
    start: { kind: 'inclusive', key: ['e', 'session-'] },
    end: { kind: 'exclusive', key: ['e', 'session.'] },
    includeRaw: false,
  })) {
    const id = text(row.key[1]);
    if (row.key[0] === 'e' && row.value === true && id.startsWith('session-')) {
      active.add(id);
    }
  }
  for (const row of meta.scan({
    start: { kind: 'inclusive', key: ['m', 'session-'] },
    end: { kind: 'exclusive', key: ['m', 'session.'] },
    includeRaw: false,
  })) {
    const id = text(row.key[1]);
    if (
      row.key[0] !== 'm' ||
      !id.startsWith('session-') ||
      id.startsWith('session-comment-')
    )
      continue;
    let fields = fieldsById.get(id);
    if (!fields) {
      fields = Object.create(null) as Record<string, unknown>;
      fieldsById.set(id, fields);
    }
    if (row.key.length === 2) {
      Object.assign(fields, object(row.value));
    } else if (typeof row.key[2] === 'string') {
      if (row.value === undefined) delete fields[row.key[2]];
      else fields[row.key[2]] = row.value;
    }
  }
  const sessions: MetaSessionForHistory[] = [];
  for (const [keyId, value] of fieldsById) {
    if (!active.has(keyId)) continue;
    const ext = object(value.externalHistory);
    const sourceAcpSessionId = text(ext.sourceAcpSessionId);
    const extProvider = object(ext.provider);
    const extCliType = text(extProvider.cliType);
    const extAgentType = text(extProvider.agentType);
    if (!sourceAcpSessionId || !extCliType || !extAgentType) continue;
    const project = object(value.project);
    if (project.kind !== 'local') continue;
    const localProjectId = text(project.localProjectId);
    if (!localProjectId) continue;
    const extConfigId = text(extProvider.agentConfigId) || undefined;
    sessions.push({
      id: text(value.id) || keyId.slice(8),
      machineId: text(value.machineId),
      createdAt: text(value.createdAt),
      cliType: text(value.cliType),
      agentType: text(value.agentType),
      agentConfigId: text(value.agentConfigId) || undefined,
      localProjectId,
      externalHistory: {
        sourceAcpSessionId,
        status: text(ext.status) || undefined,
        provider: {
          cliType: extCliType,
          agentType: extAgentType,
          ...(extConfigId ? { agentConfigId: extConfigId } : {}),
        },
      },
    });
  }
  return sessions;
}

function sortHistoryItems(items: ProjectHistoryItem[]): ProjectHistoryItem[] {
  return [...items].sort((left, right) => {
    const leftAt = left.updatedAt ? Date.parse(left.updatedAt) : 0;
    const rightAt = right.updatedAt ? Date.parse(right.updatedAt) : 0;
    const leftValid = Number.isFinite(leftAt) ? leftAt : 0;
    const rightValid = Number.isFinite(rightAt) ? rightAt : 0;
    if (leftValid !== rightValid) return rightValid - leftValid;
    return left.title.localeCompare(right.title);
  });
}

function decodeHistoryItems(rawSessions: unknown): ProjectHistoryItem[] {
  const list = Array.isArray(rawSessions)
    ? rawSessions
    : Object.values(object(rawSessions));
  const items: ProjectHistoryItem[] = [];
  for (const entry of list) {
    const value = object(entry);
    const acpSessionId = text(value.acpSessionId);
    if (!acpSessionId) continue;
    const rawStatus = text(value.status);
    let status: ProjectHistoryItem['status'] = 'available';
    if (rawStatus === 'imported' || rawStatus === 'sync_conflict') {
      status = rawStatus;
    }
    const updatedAt = text(value.updatedAt) || undefined;
    const importedSessionId = text(value.importedSessionId) || undefined;
    items.push({
      acpSessionId,
      title: text(value.title) || acpSessionId,
      ...(updatedAt ? { updatedAt } : {}),
      ...(importedSessionId ? { importedSessionId } : {}),
      status,
    });
  }
  return sortHistoryItems(items);
}

function reconcileHistoryItems(options: {
  items: ProjectHistoryItem[];
  machineId: string;
  localProjectId: string;
  provider: ProjectHistoryProviderRef;
  sessions: MetaSessionForHistory[];
}): ProjectHistoryItem[] {
  const providerFamily = historyProviderFamilyKey(options.provider);
  const sortedSessions = [...options.sessions].sort((left, right) => {
    const leftAt = Date.parse(left.createdAt);
    const rightAt = Date.parse(right.createdAt);
    const diff =
      (Number.isFinite(leftAt) ? leftAt : 0) -
      (Number.isFinite(rightAt) ? rightAt : 0);
    if (diff !== 0) return diff;
    return left.id.localeCompare(right.id);
  });
  const activeImports = new Map<string, MetaSessionForHistory>();
  for (const session of sortedSessions) {
    if (session.machineId !== options.machineId) continue;
    if (!matchesHistoryProviderBinding(session.agentConfigId, options.provider))
      continue;
    if (session.cliType !== options.provider.cliType) continue;
    if (session.agentType !== options.provider.agentType) continue;
    if (session.localProjectId !== options.localProjectId) continue;
    if (!session.externalHistory) continue;
    if (
      historyProviderFamilyKey(session.externalHistory.provider) !==
      providerFamily
    )
      continue;
    const key = externalHistoryImportKey({
      machineId: options.machineId,
      localProjectId: options.localProjectId,
      provider: options.provider,
      sourceAcpSessionId: session.externalHistory.sourceAcpSessionId,
    });
    if (!activeImports.has(key)) activeImports.set(key, session);
  }

  return sortHistoryItems(
    options.items.map((item) => {
      const key = externalHistoryImportKey({
        machineId: options.machineId,
        localProjectId: options.localProjectId,
        provider: options.provider,
        sourceAcpSessionId: item.acpSessionId,
      });
      const imported = activeImports.get(key);
      if (imported) {
        const extStatus = imported.externalHistory?.status;
        let status: ProjectHistoryItem['status'] = 'imported';
        if (extStatus === 'metadata_only') status = 'available';
        else if (extStatus === 'sync_conflict') status = 'sync_conflict';
        return {
          ...item,
          importedSessionId: imported.id,
          status,
        };
      }
      if (
        item.status === 'imported' ||
        item.status === 'sync_conflict' ||
        item.importedSessionId !== undefined
      ) {
        return {
          acpSessionId: item.acpSessionId,
          title: item.title,
          ...(item.updatedAt ? { updatedAt: item.updatedAt } : {}),
          status: 'available',
        };
      }
      return item;
    }),
  );
}

function listMachineHistoryProviders(
  meta: Flock,
  machineFlock: Flock | undefined,
  machineId: string,
): {
  provider: ProjectHistoryProviderRef;
  providerKey: string;
  label: string;
  canSync: boolean;
}[] {
  const machine = machineRecord(meta, machineId);
  const caps = object(machine.protocolCapabilities);
  const supportsProviderSelection =
    Number(caps.localProjectHistoryProvider) >= 1;
  const canSync = machine.supportsLocalProjectHistoryRpc === true;

  const configs: {
    id: string;
    name: string;
    cliType: string;
    agentType: string;
  }[] = [];
  const seenConfigIds = new Set<string>();
  if (machineFlock) {
    for (const row of machineFlock.scan({
      prefix: ['agentConfig'],
      includeRaw: false,
    })) {
      if (row.key.length !== 2 || row.key[0] !== 'agentConfig') continue;
      const value = object(row.value);
      const id = text(row.key[1]);
      const cliType = text(value.cliType);
      const agentType = text(value.agentType);
      if (!id || !cliType || !agentType || value.machineId !== machineId)
        continue;
      seenConfigIds.add(id);
      configs.push({ id, name: text(value.name), cliType, agentType });
    }
  }
  for (const row of meta.scan({
    start: { kind: 'inclusive', key: ['m', 'agent-'] },
    end: { kind: 'exclusive', key: ['m', 'agent.'] },
    includeRaw: false,
  })) {
    const keyId = text(row.key[1]);
    if (
      row.key.length !== 2 ||
      row.key[0] !== 'm' ||
      !keyId.startsWith('agent-')
    )
      continue;
    if (meta.get(['e', keyId]) !== true) continue;
    const value = object(row.value);
    if (text(value.machineId) !== machineId) continue;
    const id = text(value.id) || keyId.slice(6);
    const cliType = text(value.cliType);
    const agentType = text(value.agentType);
    if (!id || !cliType || !agentType || seenConfigIds.has(id)) continue;
    seenConfigIds.add(id);
    configs.push({ id, name: text(value.name), cliType, agentType });
  }

  const byKey = new Map<
    string,
    {
      provider: ProjectHistoryProviderRef;
      providerKey: string;
      label: string;
      canSync: boolean;
    }
  >();
  for (const config of configs) {
    const provider: ProjectHistoryProviderRef = {
      cliType: config.cliType,
      agentType: config.agentType,
      ...(supportsProviderSelection ? { agentConfigId: config.id } : {}),
    };
    const key = historyCatalogKey(provider);
    if (!byKey.has(key)) {
      byKey.set(key, {
        provider,
        providerKey: key,
        label: providerDisplayName(
          config.cliType,
          config.agentType,
          supportsProviderSelection ? config.name : undefined,
        ),
        canSync,
      });
    }
  }
  return [...byKey.values()];
}

function cachedHistoryCatalog(
  meta: Flock,
  machineFlock: Flock | undefined,
  machineId: string,
  localProjectId: string,
  provider: ProjectHistoryProviderRef,
): { lastListedAt?: number; sessions: ProjectHistoryItem[] } | null {
  const fromMachine = object(
    machineFlock?.get(['localProject', localProjectId]),
  );
  const machineRecordData = machineRecord(meta, machineId);
  const fromMeta = object(
    object(machineRecordData.localProjects)[localProjectId],
  );
  const historyMap =
    Object.keys(object(fromMachine.history)).length > 0
      ? object(fromMachine.history)
      : object(fromMeta.history);
  const catalog = object(historyMap[historyCatalogKey(provider)]);
  if (!Object.keys(catalog).length) return null;
  const lastListedAt = number(catalog.lastListedAt);
  return {
    ...(lastListedAt !== undefined ? { lastListedAt } : {}),
    sessions: decodeHistoryItems(catalog.sessions),
  };
}

function decodeSyncSummary(raw: unknown): ProjectHistorySyncSummary {
  const value = object(raw);
  const failuresRaw = Array.isArray(value.failures) ? value.failures : [];
  const failures = failuresRaw
    .map((entry) => {
      const item = object(entry);
      const acpSessionId = text(item.acpSessionId);
      const message = text(item.message);
      return acpSessionId || message ? { acpSessionId, message } : undefined;
    })
    .filter(
      (entry): entry is { acpSessionId: string; message: string } =>
        entry !== undefined,
    );
  return {
    listed: Math.trunc(number(value.listed) ?? 0),
    imported: Math.trunc(number(value.imported) ?? 0),
    refreshed: Math.trunc(number(value.refreshed) ?? 0),
    skipped: Math.trunc(number(value.skipped) ?? 0),
    conflicted: Math.trunc(number(value.conflicted) ?? 0),
    failed: Math.trunc(number(value.failed) ?? 0),
    failures,
  };
}

function mergeSyncSummaries(
  base: ProjectHistorySyncSummary | null,
  next: ProjectHistorySyncSummary,
): ProjectHistorySyncSummary {
  if (!base) return next;
  return {
    listed: base.listed + next.listed,
    imported: base.imported + next.imported,
    refreshed: base.refreshed + next.refreshed,
    skipped: base.skipped + next.skipped,
    conflicted: base.conflicted + next.conflicted,
    failed: base.failed + next.failed,
    failures: [...base.failures, ...next.failures],
  };
}

function providerLabelFor(
  meta: Flock,
  machineFlock: Flock | undefined,
  machineId: string,
  provider: ProjectHistoryProviderRef,
): string {
  const providers = listMachineHistoryProviders(meta, machineFlock, machineId);
  const match = providers.find(
    (entry) => entry.providerKey === historyCatalogKey(provider),
  );
  if (match) return match.label;
  return providerDisplayName(provider.cliType, provider.agentType);
}

export async function runProjectSettings(
  request: Request,
  options: {
    meta: Flock;
    machineFlocks: Map<string, Flock>;
    workspaceReplica: () => WorkspaceMcpFallback | undefined;
    workspaceMode?: 'plaintext' | 'e2ee';
    grant: Grant;
    checkScope: () => void;
    onWorkspaceWritten?: (
      flock: Flock,
      created: boolean,
      delta?: ExportBundle,
    ) => void;
    onStreamDiscovered?: () => void;
    onMachineWritten?: (machineId: string, flock: Flock) => void;
  },
): Promise<Result> {
  const { meta, machineFlocks, grant, checkScope } = options;

  if (request.action === 'getWorktree') {
    const signal = AbortSignal.timeout(WORKTREE_CONTROL_TIMEOUT_MS);
    const [setupRaw, cleanupRaw] = await Promise.all([
      projectControl(
        request.workspaceId,
        request.machineId,
        {
          type: 'local-project/get-worktree-setup',
          localProjectId: request.localProjectId,
          ...(request.userId ? { requestedByUserId: request.userId } : {}),
        },
        grant,
        signal,
      ),
      projectControl(
        request.workspaceId,
        request.machineId,
        {
          type: 'local-project/get-worktree-cleanup',
          localProjectId: request.localProjectId,
          ...(request.userId ? { requestedByUserId: request.userId } : {}),
        },
        grant,
        signal,
      ),
    ]);
    checkScope();
    return {
      outcome: 'worktree',
      shell: machineShell(meta, request.machineId),
      setup: decodeWorktreeConfig(setupRaw),
      cleanup: decodeWorktreeConfig(cleanupRaw),
    };
  }

  if (request.action === 'setWorktree') {
    const rpcType =
      request.phase === 'cleanup'
        ? 'local-project/set-worktree-cleanup'
        : 'local-project/set-worktree-setup';
    const raw = await projectControl(
      request.workspaceId,
      request.machineId,
      {
        type: rpcType,
        localProjectId: request.localProjectId,
        config: encodeWorktreeConfig(request.config),
        ...(request.userId ? { requestedByUserId: request.userId } : {}),
      },
      grant,
      AbortSignal.timeout(WORKTREE_CONTROL_TIMEOUT_MS),
    );
    checkScope();
    return {
      outcome: 'worktreeSaved',
      phase: request.phase,
      config: decodeWorktreeConfig(raw),
    };
  }

  if (request.action === 'getDefaultMcp') {
    const keyInfo = rawProjectMcpKey(request);
    const signal = AbortSignal.timeout(35_000);
    let workspaceRows: Iterable<{ key: unknown[]; value?: unknown }> = [];
    const liveWorkspace = options.workspaceReplica();
    if (liveWorkspace?.synced && !liveWorkspace.missing) {
      workspaceRows = [
        ...liveWorkspace.flock.scan({
          prefix: ['mcpServer'],
          includeRaw: false,
        }),
        ...liveWorkspace.flock.scan({
          prefix: ['projectMcpDefault'],
          includeRaw: false,
        }),
      ];
    } else {
      try {
        const replica = await openSettings(
          `${request.workspaceId}:wf:workspace`,
          grant,
          signal,
          { cached: true },
        );
        if (liveWorkspace?.missing) options.onStreamDiscovered?.();
        workspaceRows = [
          ...replica.flock.scan({ prefix: ['mcpServer'], includeRaw: false }),
          ...replica.flock.scan({
            prefix: ['projectMcpDefault'],
            includeRaw: false,
          }),
        ];
      } catch (error) {
        if (!(error instanceof Error && error.message === 'not_found')) {
          throw error;
        }
      }
    }
    checkScope();
    let machineDefaultIds: string[] | undefined;
    if (request.projectKind === 'local' && request.machineId) {
      const liveMachine = machineFlocks.get(request.machineId);
      if (liveMachine) {
        machineDefaultIds = readMachineMcpDefault(liveMachine);
      } else {
        try {
          const machineReplica = await openSettings(
            `${request.workspaceId}:mf:${request.machineId}`,
            grant,
            signal,
            { cached: true },
          );
          machineDefaultIds = readMachineMcpDefault(machineReplica.flock);
        } catch {
          machineDefaultIds = undefined;
        }
      }
    }
    checkScope();
    const ownerId =
      request.projectKind === 'local' && request.machineId
        ? machineOwner(meta, request.machineId)
        : '';
    return {
      outcome: 'defaultMcp',
      state: resolveDefaultMcpState({
        workspaceRows,
        machineDefaultIds,
        projectKind: request.projectKind,
        mobileKey: keyInfo?.mobileKey,
        userId: request.userId,
        machineOwnerUserId: ownerId,
        workspaceId: request.workspaceId,
        workspaceMode: options.workspaceMode,
      }),
    };
  }

  if (request.action === 'setDefaultMcp') {
    const keyInfo = rawProjectMcpKey(request);
    if (!keyInfo) throw new Error('project_mcp_invalid');
    if (!request.userId) throw new Error('project_mcp_forbidden');
    if (request.projectKind === 'local') {
      const ownerId = request.machineId
        ? machineOwner(meta, request.machineId)
        : '';
      if (
        !canManageLocalProjectMachine({
          userId: request.userId,
          machineOwnerUserId: ownerId,
          workspaceId: request.workspaceId,
          workspaceMode: options.workspaceMode,
        })
      ) {
        throw new Error('project_mcp_forbidden');
      }
    }
    const normalizedIds = normalizeServerIdList(request.serverIds);
    if (!normalizedIds) throw new Error('project_mcp_invalid');

    const stream = `${request.workspaceId}:wf:workspace`;
    const signal = AbortSignal.timeout(35_000);
    let flock: Flock;
    let client: Awaited<ReturnType<typeof clientFor>>;
    let missing = false;
    try {
      const opened = await openSettings(stream, grant, signal, {
        cached: true,
      });
      flock = opened.flock;
      client = opened.client;
    } catch (error) {
      if (error instanceof Error && error.message === 'not_found') {
        missing = true;
        flock = new Flock('lody-mobile-mcp-reader');
        client = await clientFor(stream, grant);
      } else {
        throw error;
      }
    }
    checkScope();
    let delta: ExportBundle;
    try {
      delta = await stageFlockAppend(
        flock,
        client,
        (staged) => {
          staged.set(['projectMcpDefault', keyInfo.rawKey], {
            ids: normalizedIds,
          });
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
              if (!created.ok) {
                throw new Error(
                  created.result.code === 'forbidden'
                    ? 'project_mcp_forbidden'
                    : 'project_mcp_write_unknown',
                );
              }
              signal.throwIfAborted();
              checkScope();
            }
          },
        },
      );
    } catch (error) {
      if (
        error instanceof Error &&
        (error.message === 'project_mcp_forbidden' ||
          error.message === 'project_mcp_write_unknown')
      ) {
        throw error;
      }
      if (error instanceof Error && error.message === 'forbidden') {
        throw new Error('project_mcp_forbidden');
      }
      throw new Error('project_mcp_write_unknown');
    }
    checkScope();
    forgetSettings(stream);
    options.onWorkspaceWritten?.(flock, missing, delta);
    const ownerId =
      request.projectKind === 'local' && request.machineId
        ? machineOwner(meta, request.machineId)
        : '';
    return {
      outcome: 'defaultMcp',
      state: resolveDefaultMcpState({
        workspaceRows: [
          ...flock.scan({ prefix: ['mcpServer'], includeRaw: false }),
          ...flock.scan({ prefix: ['projectMcpDefault'], includeRaw: false }),
        ],
        machineDefaultIds:
          request.projectKind === 'local' && request.machineId
            ? readMachineMcpDefault(machineFlocks.get(request.machineId))
            : undefined,
        projectKind: request.projectKind,
        mobileKey: keyInfo.mobileKey,
        userId: request.userId,
        machineOwnerUserId: ownerId,
        workspaceId: request.workspaceId,
        workspaceMode: options.workspaceMode,
      }),
    };
  }

  if (request.action === 'getHistory') {
    const machineFlock = machineFlocks.get(request.machineId);
    const providers = listMachineHistoryProviders(
      meta,
      machineFlock,
      request.machineId,
    );
    const sessions = scanMetaSessionsForHistory(meta);
    const states: ProjectHistoryProviderState[] = [];
    for (const entry of providers) {
      const cached = cachedHistoryCatalog(
        meta,
        machineFlock,
        request.machineId,
        request.localProjectId,
        entry.provider,
      );
      if (!entry.canSync && !cached) continue;
      const reconciled = cached
        ? reconcileHistoryItems({
            items: cached.sessions,
            machineId: request.machineId,
            localProjectId: request.localProjectId,
            provider: entry.provider,
            sessions,
          })
        : [];
      states.push({
        providerKey: entry.providerKey,
        provider: entry.provider,
        label: entry.label,
        canSync: entry.canSync,
        ...(cached?.lastListedAt !== undefined
          ? { lastListedAt: cached.lastListedAt }
          : {}),
        sessions: reconciled,
      });
    }
    return { outcome: 'history', providers: states };
  }

  if (request.action === 'syncHistory') {
    const raw = await projectControl(
      request.workspaceId,
      request.machineId,
      {
        type: 'local-project/sync-history',
        localProjectId: request.localProjectId,
        provider: request.provider,
        ...(request.userId ? { requestedByUserId: request.userId } : {}),
      },
      grant,
      AbortSignal.timeout(HISTORY_CONTROL_TIMEOUT_MS),
    );
    checkScope();
    const machineFlock = machineFlocks.get(request.machineId);
    const sessions = scanMetaSessionsForHistory(meta);
    const lastListedAt = number(raw.lastListedAt);
    const reconciled = reconcileHistoryItems({
      items: decodeHistoryItems(raw.sessions),
      machineId: request.machineId,
      localProjectId: request.localProjectId,
      provider: request.provider,
      sessions,
    });
    return {
      outcome: 'historySynced',
      provider: {
        providerKey: historyCatalogKey(request.provider),
        provider: request.provider,
        label: providerLabelFor(
          meta,
          machineFlock,
          request.machineId,
          request.provider,
        ),
        canSync: true,
        ...(lastListedAt !== undefined ? { lastListedAt } : {}),
        sessions: reconciled,
      },
    };
  }

  if (request.action === 'importHistory') {
    const uniqueIds = [...new Set(request.acpSessionIds)];
    const batches: string[][] = [];
    for (let i = 0; i < uniqueIds.length; i += HISTORY_IMPORT_BATCH_SIZE) {
      batches.push(uniqueIds.slice(i, i + HISTORY_IMPORT_BATCH_SIZE));
    }
    if (!batches.length) batches.push([]);

    let summary: ProjectHistorySyncSummary | null = null;
    let latestCatalogRaw: Record<string, unknown> = {};
    for (const batch of batches) {
      const raw = await projectControl(
        request.workspaceId,
        request.machineId,
        {
          type: 'local-project/import-history',
          localProjectId: request.localProjectId,
          provider: request.provider,
          acpSessionIds: batch,
          ...(request.userId ? { requestedByUserId: request.userId } : {}),
        },
        grant,
        AbortSignal.timeout(HISTORY_CONTROL_TIMEOUT_MS),
      );
      checkScope();
      summary = mergeSyncSummaries(summary, decodeSyncSummary(raw.summary));
      latestCatalogRaw = object(raw.catalog);
    }
    const machineFlock = machineFlocks.get(request.machineId);
    const sessions = scanMetaSessionsForHistory(meta);
    const lastListedAt = number(latestCatalogRaw.lastListedAt);
    const reconciled = reconcileHistoryItems({
      items: decodeHistoryItems(latestCatalogRaw.sessions),
      machineId: request.machineId,
      localProjectId: request.localProjectId,
      provider: request.provider,
      sessions,
    });
    return {
      outcome: 'historyImported',
      provider: {
        providerKey: historyCatalogKey(request.provider),
        provider: request.provider,
        label: providerLabelFor(
          meta,
          machineFlock,
          request.machineId,
          request.provider,
        ),
        canSync: true,
        ...(lastListedAt !== undefined ? { lastListedAt } : {}),
        sessions: reconciled,
      },
      summary: summary ?? {
        listed: 0,
        imported: 0,
        refreshed: 0,
        skipped: 0,
        conflicted: 0,
        failed: 0,
        failures: [],
      },
    };
  }

  if (request.action === 'resolveHistoryConflict') {
    const raw = await projectControl(
      request.workspaceId,
      request.machineId,
      {
        type: 'local-project/resolve-history-conflict',
        localProjectId: request.localProjectId,
        provider: request.provider,
        sessionId: request.sessionId,
        acpSessionId: request.acpSessionId,
        ...(request.userId ? { requestedByUserId: request.userId } : {}),
      },
      grant,
      AbortSignal.timeout(HISTORY_CONTROL_TIMEOUT_MS),
    );
    checkScope();
    const machineFlock = machineFlocks.get(request.machineId);
    const sessions = scanMetaSessionsForHistory(meta);
    const catalogRaw = object(raw.catalog);
    const lastListedAt = number(catalogRaw.lastListedAt);
    const reconciled = reconcileHistoryItems({
      items: decodeHistoryItems(catalogRaw.sessions),
      machineId: request.machineId,
      localProjectId: request.localProjectId,
      provider: request.provider,
      sessions,
    }).map((item) =>
      item.acpSessionId === request.acpSessionId
        ? { ...item, status: 'imported' as const }
        : item,
    );
    return {
      outcome: 'historyConflictResolved',
      provider: {
        providerKey: historyCatalogKey(request.provider),
        provider: request.provider,
        label: providerLabelFor(
          meta,
          machineFlock,
          request.machineId,
          request.provider,
        ),
        canSync: true,
        ...(lastListedAt !== undefined ? { lastListedAt } : {}),
        sessions: reconciled,
      },
    };
  }

  if (request.action === 'renameLocalProject') {
    const name = projectDisplayName(request.name);
    if (!name) throw new Error('invalid_request');
    if (
      !canManageLocalProjectMachine({
        userId: request.userId,
        machineOwnerUserId: machineOwner(meta, request.machineId),
        workspaceId: request.workspaceId,
        workspaceMode: options.workspaceMode,
      })
    ) {
      throw new Error('project_rename_forbidden');
    }
    const { machineId, localProjectId } = request;
    const machineFlock = machineFlocks.get(machineId);
    if (!machineFlock) throw new Error('machine_unavailable');
    if (
      machineFlock.get(['cmd', 'deleteLocalProject', localProjectId]) !==
      undefined
    )
      throw new Error('project_removal_pending');
    const key = ['localProject', localProjectId];
    const current = machineFlock.get(key);
    if (current === undefined) throw new Error('project_unavailable');
    if (object(current).name === name) return { outcome: 'renamed', name };
    const client = await clientFor(
      `${request.workspaceId}:mf:${machineId}`,
      grant,
    );
    checkScope();
    try {
      await stageFlockAppend(machineFlock, client, (staged) => {
        // The row may have changed while this write waited its turn.
        const row = staged.get(key);
        if (row === undefined) throw new Error('project_unavailable');
        staged.set(key, { ...object(row), name } as Parameters<
          Flock['set']
        >[1]);
      });
    } catch (error) {
      if (error instanceof Error) {
        if (error.message === 'forbidden')
          throw new Error('project_rename_forbidden');
        if (error.message === 'project_unavailable') throw error;
      }
      throw new Error('project_rename_unknown');
    }
    options.onMachineWritten?.(machineId, machineFlock);
    return { outcome: 'renamed', name };
  }

  // action === 'deleteLocalProject'
  const ownerId = machineOwner(meta, request.machineId);
  if (
    !canManageLocalProjectMachine({
      userId: request.userId,
      machineOwnerUserId: ownerId,
      workspaceId: request.workspaceId,
      workspaceMode: options.workspaceMode,
    })
  ) {
    throw new Error('project_delete_forbidden');
  }
  const machineFlock = machineFlocks.get(request.machineId);
  if (!machineFlock) throw new Error('machine_unavailable');
  const stream = `${request.workspaceId}:mf:${request.machineId}`;
  const client = await clientFor(stream, grant);
  checkScope();
  try {
    await stageFlockAppend(machineFlock, client, (staged) => {
      staged.set(['cmd', 'deleteLocalProject', request.localProjectId], {
        v: 1,
        requestedAt: Date.now(),
        requestedBy: request.userId,
        ...(request.projectName ? { projectName: request.projectName } : {}),
        ...(request.originalRootPath
          ? { originalRootPath: request.originalRootPath }
          : {}),
      });
    });
  } catch (error) {
    if (error instanceof Error && error.message === 'forbidden') {
      throw new Error('project_delete_forbidden');
    }
    throw new Error('project_delete_unknown');
  }
  return { outcome: 'deleted' };
}
