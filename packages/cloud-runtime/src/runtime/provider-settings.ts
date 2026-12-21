import type { z } from 'zod/v4';
import type { Flock } from '@loro-dev/flock-wasm/base64';
import type {
  AgentProvidersParams,
  AgentProvidersResult,
  ProviderItem,
  ProviderSetup,
} from '../contract/settings.ts';
import type { MachinePresence } from '../models/machines.ts';
import { openSettings, settingsRows } from './settings';
import { machineRpc } from './machine-rpc';
import { machineOwnsAgentConfig, type AgentConfigSender } from './agent-config';
import { changeThroughMachine } from './provider-machine-change';
import { registryProviderCatalog } from '../protocol/provider-catalog';
import { ownsOrSharesMachine, presetCatalog } from './provider-detail';
import { isSubscriptionQuotaEligible } from '../protocol/subscription-quota';

type Request = z.infer<typeof AgentProvidersParams>;
type Result = z.infer<typeof AgentProvidersResult>;
type Item = z.infer<typeof ProviderItem>;
type Setup = z.infer<typeof ProviderSetup>;
type Grant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  attachmentToken?: string;
}>;
const object = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');
const strings = (value: unknown): string[] =>
  Array.isArray(value)
    ? value.filter((item): item is string => typeof item === 'string')
    : [];
/** {@link ownsOrSharesMachine} for a machine of the workspace metadata. */
export function managesMachine(
  meta: Flock,
  machineId: string,
  userId: string | undefined,
  workspaceId: string,
) {
  const room = `machine-${machineId}`;
  return ownsOrSharesMachine(
    meta.get(['m', room, 'ownerUserId']) ??
      object(meta.get(['m', room])).ownerUserId,
    userId,
    workspaceId,
  );
}
const builtinNames: Record<string, string> = {
  deepseek: 'DeepSeek Harness',
  sorbet: 'Lody Agent',
  claude: 'Claude Code',
  codex: 'Codex',
  antigravity: 'Antigravity',
  kimi: 'Kimi Code',
  grok: 'Grok',
  devin: 'Devin',
  pi: 'Pi',
  bub: 'Bub',
  dimcode: 'Dimcode',
  minimax: 'MiniMax Code',
};
const catalog = [
  ...Object.entries(builtinNames).map(([agentType, name]) => ({
    id: agentType,
    name,
    cliType: 'builtin',
    agentType,
  })),
  ...registryProviderCatalog,
  ...presetCatalog().map((p) => ({
    id: p.id,
    name: p.name,
    cliType: p.cliType,
    agentType: p.agentType,
    presetId: p.id,
  })),
  {
    id: 'custom',
    name: 'Custom ACP Provider',
    cliType: 'custom',
    agentType: 'custom',
  },
];
const statuses = new Set([
  'queued',
  'preparing-runtime',
  'verifying',
  'awaiting-auth',
  'failed',
]);
const failures = new Set([
  'runtime-unavailable',
  'runtime-install-failed',
  'verification-failed',
]);

/** Which login a provider runs with, as desktop shows it; absent is the machine's own. */
function accountOf(value: Record<string, unknown>): Pick<Item, 'account'> {
  const codex = object(value.codexAuth);
  if (text(value.magpieGatewayUrl)) return { account: 'gateway' };
  if (codex.mode === 'api-key') return { account: 'custom-api' };
  if (value.codexAuth || value.accountProfile)
    return {
      account:
        value.profileSharedAssets === true ? 'isolated-shared' : 'isolated',
    };
  const kind = text(value.accountKind);
  return ['custom-api', 'isolated', 'isolated-shared', 'gateway'].includes(kind)
    ? { account: kind as NonNullable<Item['account']> }
    : {};
}

/** Desktop's "Last read" time and quota refresh, from the capability the machine read for this provider. */
function capabilityFacts(
  flock: Flock,
  id: string,
  config: Record<string, unknown>,
  quotaRequest: boolean,
): Pick<Item, 'capabilitiesReadAt' | 'modelListReadAt' | 'quotaRefreshable'> {
  const capability = object(flock.get(['acpCapability', id]));
  if (
    capability.cliType !== config.cliType ||
    capability.agentType !== config.agentType
  )
    return {};
  const readAt = capability.fetchedAt;
  const read =
    typeof readAt === 'number' && Number.isFinite(readAt) && readAt > 0;
  // Desktop's previousModelListTime: a list with models, or a model selector with choices,
  // and no model selector left empty.
  const modelSelects = (
    Array.isArray(capability.configOptions) ? capability.configOptions : []
  )
    .map(object)
    .filter(
      (option) => option.type === 'select' && option.category === 'model',
    );
  const usable =
    !modelSelects.some(
      (option) => !Array.isArray(option.options) || !option.options.length,
    ) &&
    ((Array.isArray(capability.models) && capability.models.length > 0) ||
      modelSelects.length > 0);
  return {
    ...(read ? { capabilitiesReadAt: readAt } : {}),
    ...(read && usable ? { modelListReadAt: readAt } : {}),
    ...(quotaRequest &&
    object(capability.rateLimits).query === true &&
    isSubscriptionQuotaEligible(config)
      ? { quotaRefreshable: true }
      : {}),
  };
}

export function providerRows(
  flock: Flock,
  machineId: string,
  readOnly: boolean,
  rows: ReturnType<Flock['scanValues']> = [
    ...flock.scan({ prefix: ['agentConfig'], includeRaw: false }),
    ...flock.scan({ prefix: ['providerSetup'], includeRaw: false }),
  ],
  /** The machine runs `machine/provider-rate-limits-refresh`. */
  quotaRequest = false,
): { providers: Item[]; setups: Setup[] } {
  const providers: Item[] = [],
    setups: Setup[] = [];
  for (const row of rows) {
    if (row.key.length !== 2) continue;
    const value = object(row.value),
      id = text(row.key[1]);
    if (!id || value.id !== id || value.machineId !== machineId) continue;
    if (row.key[0] === 'agentConfig') {
      const launch = object(value.customAcp);
      providers.push({
        id,
        machineId,
        name: text(value.name),
        prompt: text(value.prompt),
        cliType: text(value.cliType),
        agentType: text(value.agentType),
        command: text(launch.command),
        args: strings(launch.args),
        readOnly,
        ...(value.needsReview === true ? { needsReview: true } : {}),
        ...(text(value.brandId) ? { brandId: text(value.brandId) } : {}),
        ...accountOf(value),
        ...capabilityFacts(flock, id, value, quotaRequest),
      });
    } else if (
      row.key[0] === 'providerSetup' &&
      value.v === 1 &&
      statuses.has(text(value.status)) &&
      Number.isInteger(value.attempt) &&
      Number(value.attempt) >= 1 &&
      !flock.get(['providerSetupCancellation', id])
    ) {
      const config = object(value.config);
      if (config.id !== id || config.machineId !== machineId) continue;
      setups.push({
        id,
        machineId,
        name: text(config.name),
        agentType: text(config.agentType),
        status: value.status as Setup['status'],
        attempt: Number(value.attempt),
        canRetry: !readOnly && value.status === 'failed',
        canDelete: !readOnly,
        ...(failures.has(text(value.failureCode))
          ? { failureCode: text(value.failureCode) }
          : {}),
      });
    }
  }
  providers.sort((a, b) => a.name.localeCompare(b.name));
  return { providers, setups };
}
const editable = [
  'name',
  'prompt',
  'cliType',
  'agentType',
  'command',
  'args',
] as const;
/** A refresh acts on the row the user was looking at, as the shared document shows it. */
function sameProvider(current: Item | undefined, base: Item) {
  if (
    !current ||
    current.id !== base.id ||
    current.machineId !== base.machineId ||
    editable.some(
      (key) => JSON.stringify(current[key]) !== JSON.stringify(base[key]),
    )
  )
    throw new Error('provider_conflict');
}

export async function agentProviders(
  request: Request,
  grant: Grant,
  signal: AbortSignal,
  presence: MachinePresence,
  check: () => void,
  live?: { meta: Flock; machines: Map<string, Flock> },
  send?: AgentConfigSender,
): Promise<Result> {
  check();
  const listing = request.action === 'list' && !!live;
  const meta = listing
    ? { flock: live!.meta }
    : await openSettings(`${request.workspaceId}:meta`, grant, signal, {
        cached: true,
      });
  check();
  const quotaRequests = new Set<string>();
  const machines = settingsRows('machine', meta.flock).map((item) => {
    const room = `machine-${item.id}`,
      root = object(meta.flock.get(['m', room]));
    const field = (name: string) =>
      meta.flock.get(['m', room, name]) ?? root[name];
    const manages = managesMachine(
      meta.flock,
      item.id,
      request.userId,
      request.workspaceId,
    );
    const protocol = object(field('protocolCapabilities'));
    if (Number(protocol.providerRateLimitsRefresh) >= 1)
      quotaRequests.add(item.id);
    // Why this device cannot add, change or sign in to the machine's Agents; display only,
    // the machine checks again. Same order as the other apps.
    let agentBlock: 'not-owner' | 'outdated' | undefined;
    if (!manages) agentBlock = 'not-owner';
    else if (!machineOwnsAgentConfig(protocol)) agentBlock = 'outdated';
    return {
      id: item.id,
      name: item.name,
      os: text(field('os')),
      readOnly: !manages,
      ...(agentBlock ? { agentBlock } : {}),
      online:
        presence.state === 'live' &&
        presence.onlineMachineIds.includes(item.id),
      supportsSetup: Number(protocol.providerSetup) >= 1,
      supportsCodexProfiles: Number(protocol.codexAuthProfiles) >= 1,
      supportsAgentProfiles: Number(protocol.agentAccountProfiles) >= 1,
      supportsAuthentication: Number(protocol.acpProtocolAuthentication) >= 2,
      supportsPiExtensions: Number(protocol.piExtensions) >= 1,
    };
  });
  // Online computers lead, then by name, as desktop orders its machine tabs.
  machines.sort(
    (a, b) =>
      Number(b.online) - Number(a.online) || a.name.localeCompare(b.name),
  );
  const result: Result = {
    machines,
    providers: [],
    setups: [],
    catalog,
    presets: presetCatalog(),
  };
  let selected: string | undefined;
  if (request.action === 'list' || request.action === 'save')
    selected = request.machineId;
  else if (request.action === 'delete' || request.action === 'refresh')
    selected = request.base.machineId;
  else if (request.action === 'review' || request.action === 'reviewRead')
    selected = request.machineId;
  else selected = request.setup.machineId;
  if (selected && !machines.some((item) => item.id === selected))
    throw new Error('machine_unavailable');
  if (listing) {
    const pending: typeof machines = [];
    for (const machine of machines.filter(
      (item) => !selected || item.id === selected,
    )) {
      const flock = live!.machines.get(machine.id);
      if (flock) {
        const rows = providerRows(
          flock,
          machine.id,
          machine.readOnly,
          undefined,
          quotaRequests.has(machine.id),
        );
        result.providers.push(...rows.providers);
        result.setups.push(...rows.setups);
      } else pending.push(machine);
    }
    // Computers whose replica is not synced yet are read in parallel.
    const fetched = await Promise.all(
      pending.map((machine) =>
        openSettings(`${request.workspaceId}:mf:${machine.id}`, grant, signal, {
          cached: true,
        })
          .then(({ flock }) =>
            providerRows(
              flock,
              machine.id,
              machine.readOnly,
              undefined,
              quotaRequests.has(machine.id),
            ),
          )
          .catch((error) => {
            if (error instanceof Error && error.message === 'not_found')
              return { providers: [], setups: [] };
            throw error;
          }),
      ),
    );
    check();
    for (const rows of fetched) {
      result.providers.push(...rows.providers);
      result.setups.push(...rows.setups);
    }
    return result;
  }
  for (const machine of machines.filter(
    (item) => !selected || item.id === selected,
  )) {
    const target = request.action !== 'list' && machine.id === selected;
    if (target && machine.readOnly) throw new Error('setting_read_only');
    let replica;
    try {
      replica = await openSettings(
        `${request.workspaceId}:mf:${machine.id}`,
        grant,
        signal,
        { cached: true },
      );
    } catch (error) {
      if (!target && error instanceof Error && error.message === 'not_found')
        continue;
      throw error;
    }
    check();
    const { flock } = replica;
    if (target && request.action === 'refresh') {
      if (!machine.online) throw new Error('machine_unavailable');
      sameProvider(
        providerRows(flock, machine.id, false).providers.find(
          (item) => item.id === request.base.id,
        ),
        request.base,
      );
      let reply;
      try {
        reply = await machineRpc(
          request.workspaceId,
          machine.id,
          'machine/acp-capabilities-refresh',
          { configId: request.base.id, force: true },
          grant,
          signal,
          undefined,
          120000,
        );
      } catch {
        throw new Error('provider_refresh_unknown');
      }
      check();
      const value = object(reply.result);
      if (
        reply.error ||
        value.machineId !== machine.id ||
        value.configId !== request.base.id ||
        value.cliType !== request.base.cliType ||
        value.agentType !== request.base.agentType
      )
        throw new Error('provider_refresh_failed');
      result.authRequired = value.authRequired === true;
      if (value.success !== true && !result.authRequired)
        throw new Error('provider_refresh_failed');
    } else if (target && request.action !== 'refresh') {
      // Agent launch fields live on the machine and change only through its request; this
      // page never writes Agent rows to the shared document.
      // Refreshing writes no configuration and stays allowed; changing it does not.
      if (machine.agentBlock === 'outdated')
        throw new Error('machine_outdated');
      const displayed = providerRows(flock, machine.id, false);
      const change = await changeThroughMachine({
        request,
        machine,
        rows: displayed,
        titleManaged:
          request.action === 'save' &&
          object(flock.get(['acpCapability', request.id])).sessionTitle ===
            true,
        protocol: object(
          meta.flock.get([
            'm',
            `machine-${machine.id}`,
            'protocolCapabilities',
          ]) ??
            object(meta.flock.get(['m', `machine-${machine.id}`]))
              .protocolCapabilities,
        ),
        grant,
        signal,
        check,
        send,
      });
      const rows = displayed;
      if (change.review) result.review = change.review;
      const removed = new Set(
        [change.removeProvider, change.provider?.id].filter(Boolean),
      );
      result.providers.push(
        ...rows.providers
          .filter((item) => !removed.has(item.id))
          .map((item) => {
            if (item.id !== change.kept) return item;
            const { needsReview: _review, ...kept } = item;
            return kept;
          }),
        ...(change.provider ? [change.provider] : []),
      );
      result.setups.push(
        ...rows.setups.filter(
          (item) =>
            item.id !== change.removeSetup && item.id !== change.setup?.id,
        ),
        ...(change.setup ? [change.setup] : []),
      );
      continue;
    }
    const rows = providerRows(
      flock,
      machine.id,
      machine.readOnly,
      undefined,
      quotaRequests.has(machine.id),
    );
    result.providers.push(...rows.providers);
    result.setups.push(...rows.setups);
  }
  check();
  return result;
}
