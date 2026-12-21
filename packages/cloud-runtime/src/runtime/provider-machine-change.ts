import type { z } from 'zod/v4';
import type {
  AgentProvidersParams,
  ProviderItem,
  ProviderReview,
  ProviderSetup,
} from '../contract/settings.ts';
import { registryProviderCatalog } from '../protocol/provider-catalog';
import {
  outcomeError,
  requestAgentConfig,
  saveAnswered,
  saveOperation,
  type AgentConfigOperation,
  type AgentConfigSender,
  type AgentConfigOutcome,
  type AgentConfigView,
} from './agent-config';
import { applyProviderAdvanced } from './provider-detail';

type Request = z.infer<typeof AgentProvidersParams>;
type Item = z.infer<typeof ProviderItem>;
type Review = z.infer<typeof ProviderReview>;
type Setup = z.infer<typeof ProviderSetup>;
type Obj = Record<string, unknown>;
const object = (value: unknown): Obj =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Obj)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');
const builtinTypes = new Set([
  'deepseek',
  'sorbet',
  'claude',
  'codex',
  'kimi',
  'grok',
  'devin',
  'pi',
  'bub',
  'dimcode',
  'antigravity',
  'minimax',
]);

/**
 * An edit or removal whose answer was lost keeps its operation. The machine may already have
 * applied it, so pressing Save or Delete again repeats the same operation (the machine answers
 * with its first outcome) instead of checking the Agent against the user's older view, which the
 * applied change would now contradict.
 */
const unansweredChanges = new Map<
  string,
  { fingerprint: string; operation: AgentConfigOperation; change: AgentChange }
>();
export function resetUnansweredChanges() {
  unansweredChanges.clear();
}

/** What the shared document will show once the machine republishes; applied to the reply now. */
export type AgentChange = {
  provider?: Item;
  setup?: Setup;
  removeProvider?: string;
  removeSetup?: string;
  /** The Agent was kept after review: it no longer waits for it. */
  kept?: string;
  review?: Review;
};

type Args = {
  request: Exclude<Request, { action: 'list' | 'refresh' }>;
  machine: { id: string; online: boolean; supportsSetup: boolean };
  /** Display rows of the shared document, used only to tell what the user was looking at. */
  rows: { providers: Item[]; setups: Setup[] };
  /** Whether the machine's published capability entry reports a managed session title. */
  titleManaged: boolean;
  protocol: Obj;
  grant: Parameters<typeof requestAgentConfig>[2];
  signal: AbortSignal;
  check: () => void;
  /** Replaces the sealed exchange; for tests. */
  send?: AgentConfigSender;
};

/**
 * Add, edit and remove Agents through `machine/agent-config`. Nothing here writes the workspace
 * document: launch fields live only on the machine, and keys are write-only (an unchanged value
 * is sent as `null`, which keeps the stored one).
 */
export async function changeThroughMachine(args: Args): Promise<AgentChange> {
  const { request, machine, signal, check } = args;
  if (!machine.online) throw new Error('machine_unavailable');
  const scope = {
    workspaceId: request.workspaceId,
    machineId: machine.id,
  };
  const call = async (operation: AgentConfigOperation) => {
    const outcome = await (
      args.send ?? ((op) => requestAgentConfig(scope, op, args.grant, signal))
    )(operation);
    check();
    return outcome;
  };
  const accept = (
    outcome: AgentConfigOutcome,
  ): Extract<AgentConfigOutcome, { ok: true }> => {
    if (!outcome.ok) throw outcomeError(outcome);
    return outcome;
  };
  const operationId = () => crypto.randomUUID();
  const pending = (key: string, fingerprint: string) => {
    const earlier = unansweredChanges.get(key);
    return earlier?.fingerprint === fingerprint ? earlier : undefined;
  };
  const settle = async (
    key: string,
    operation: AgentConfigOperation,
  ): Promise<void> => {
    // A transport failure leaves the entry for the next press; any machine answer ends it.
    const outcome = await call(operation);
    if (outcome.ok || outcome.code !== 'unavailable')
      unansweredChanges.delete(key);
    accept(outcome);
  };
  const find = async (id: string): Promise<AgentConfigView> => {
    const listed = accept(await call({ action: 'list' }));
    const view = listed.configs?.find((item) => item.id === id);
    // Gone from the machine, or changed since the user looked: either way nothing is overwritten.
    if (!view) throw new Error('provider_conflict');
    return view;
  };

  if (request.action === 'reviewRead') {
    const listed = accept(await call({ action: 'list' }));
    const view = listed.pendingReview?.find((item) => item.id === request.id);
    // Decided on another device meanwhile.
    if (!view) throw new Error('provider_conflict');
    return { review: reviewOf(view) };
  }
  if (request.action === 'review') {
    const key = `review:${request.workspaceId}:${machine.id}:${request.id}`;
    const fingerprint = JSON.stringify([request.revision, request.decision]);
    // A lost answer keeps this operation: pressing the button again repeats it.
    const again = pending(key, fingerprint) ?? {
      fingerprint,
      change:
        request.decision === 'keep'
          ? { kept: request.id }
          : { removeProvider: request.id },
      operation: {
        action: 'review' as const,
        operationId: operationId(),
        id: request.id,
        expectedRevision: request.revision,
        decision: request.decision,
      },
    };
    unansweredChanges.set(key, again);
    await settle(key, again.operation);
    return again.change;
  }
  if (request.action === 'retrySetup' || request.action === 'deleteSetup') {
    if (!machine.supportsSetup) throw new Error('provider_setup_unsupported');
    const { setup } = request;
    const retry = request.action === 'retrySetup';
    const key = `${retry ? 'setup-retry' : 'setup-cancel'}:${request.workspaceId}:${machine.id}:${setup.id}`;
    const fingerprint = JSON.stringify(setup);
    let again = pending(key, fingerprint);
    if (!again) {
      let change: AgentChange = {
        removeSetup: setup.id,
        removeProvider: setup.id,
      };
      if (retry) {
        const current = args.rows.setups.find((item) => item.id === setup.id);
        if (
          !current ||
          !current.canRetry ||
          current.attempt !== setup.attempt ||
          current.status !== setup.status
        )
          throw new Error('provider_conflict');
        const { failureCode: _failure, ...kept } = current;
        change = {
          setup: {
            ...kept,
            status: 'queued',
            attempt: current.attempt + 1,
            canRetry: false,
          },
        };
      }
      // A lost answer keeps this operation: pressing the button again repeats it.
      again = {
        fingerprint,
        change,
        operation: {
          action: retry ? 'setup-retry' : 'setup-cancel',
          operationId: operationId(),
          id: setup.id,
        },
      };
      unansweredChanges.set(key, again);
    }
    await settle(key, again.operation);
    return again.change;
  }

  if (request.action === 'delete') {
    const key = `delete:${request.workspaceId}:${machine.id}:${request.base.id}`;
    const fingerprint = JSON.stringify(request.base);
    const change: AgentChange = { removeProvider: request.base.id };
    let again = pending(key, fingerprint);
    if (!again) {
      const view = await find(request.base.id);
      sameProvider(view, request.base);
      again = {
        fingerprint,
        change,
        operation: {
          action: 'delete',
          operationId: operationId(),
          id: view.id,
          expectedRevision: view.revision,
        },
      };
      unansweredChanges.set(key, again);
    }
    await settle(key, again.operation);
    return change;
  }

  const { fields, id, base } = request;
  if (
    Object.values(fields).some(
      (value) => typeof value === 'string' && value.includes('\0'),
    ) ||
    fields.args.some((value) => value.includes('\0')) ||
    !fields.name.trim()
  )
    throw new Error('invalid_provider');
  let view: AgentConfigView | undefined;
  let config: Obj;
  const hidden = new Set<string>();
  if (base) {
    if (base.machineId !== machine.id || base.id !== id)
      throw new Error('provider_conflict');
    const earlier = pending(
      `edit:${request.workspaceId}:${machine.id}:${id}`,
      JSON.stringify({ base, fields }),
    );
    if (earlier) {
      await settle(
        `edit:${request.workspaceId}:${machine.id}:${id}`,
        earlier.operation,
      );
      return earlier.change;
    }
    view = await find(id);
    sameProvider(view, base);
    if (fields.cliType !== base.cliType || fields.agentType !== base.agentType)
      throw new Error('provider_identity_immutable');
    const { revision: _revision, env, ...rest } = view;
    const readable: Record<string, string> = {};
    for (const [name, entry] of Object.entries(env)) {
      if (typeof entry.value === 'string') readable[name] = entry.value;
      else hidden.add(name);
    }
    config = { ...rest, env: readable };
  } else {
    if (
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
        id,
      )
    )
      throw new Error('invalid_provider');
    if (!['builtin', 'registry', 'custom'].includes(fields.cliType))
      throw new Error('provider_not_supported');
    if (
      fields.cliType === 'registry' &&
      !registryProviderCatalog.some(
        (item) => item.agentType === fields.agentType,
      )
    )
      throw new Error('provider_not_supported');
    if (fields.cliType === 'builtin' && !builtinTypes.has(fields.agentType))
      throw new Error('provider_setup_unsupported');
    config = {
      id,
      machineId: machine.id,
      cliType: fields.cliType,
      agentType:
        fields.cliType === 'custom' ? `custom-${id}` : fields.agentType,
      env: {},
    };
  }
  if (
    fields.titleGeneration?.action === 'set' &&
    args.titleManaged &&
    !(config.cliType === 'builtin' && config.agentType === 'codex')
  )
    throw new Error('provider_title_managed');
  applyProviderAdvanced(
    config,
    fields,
    !!base,
    String(view?.revision ?? ''),
    args.protocol,
  );
  config.name = fields.name.trim();
  config.prompt = fields.prompt;
  if (fields.cliType === 'custom') {
    const command = fields.command.trim();
    if (command)
      config.customAcp = {
        ...object(config.customAcp),
        command,
        args: fields.args,
      };
    // The machine does not publish a launch command; leaving it blank keeps the stored one.
    else if (!base || !text(object(config.customAcp).command))
      throw new Error('invalid_provider_command');
  } else if (fields.command || fields.args.length)
    throw new Error('invalid_provider_command');

  const patch = object(fields.envPatch);
  const env: Record<string, string | null> = {};
  for (const [name, value] of Object.entries(object(config.env)))
    env[name] = text(value);
  for (const name of hidden)
    if (!Object.hasOwn(env, name) && patch[name] !== null) env[name] = null;
  const draft = JSON.parse(JSON.stringify({ ...config, env })) as Obj;

  const hasOverride = Object.values(object(config.runtimeOverrides)).some(
    (value) => (Array.isArray(value) ? value.length : !!value),
  );
  const setup =
    !base &&
    fields.cliType === 'builtin' &&
    machine.supportsSetup &&
    fields.agentType !== 'deepseek' &&
    (!hasOverride || !!config.codexAuth);
  const detailRevision = Number(fields.detailRevision);
  const expectedRevision = base
    ? Number.isInteger(detailRevision) && detailRevision > 0
      ? detailRevision
      : view!.revision
    : null;
  const key = `${request.workspaceId}:${machine.id}:${id}`;
  const content: AgentConfigOperation = {
    action: 'save',
    expectedRevision,
    config: draft,
    ...(setup ? { setup: true } : {}),
  };
  const launch = object(config.customAcp);
  const provider: Item = {
    id,
    machineId: machine.id,
    name: text(config.name),
    prompt: text(config.prompt),
    cliType: fields.cliType,
    agentType: text(config.agentType),
    command: text(launch.command),
    args: Array.isArray(launch.args)
      ? launch.args.filter((item): item is string => typeof item === 'string')
      : [],
    readOnly: false,
  };
  const change: AgentChange = setup
    ? {
        setup: {
          id,
          machineId: machine.id,
          name: provider.name,
          agentType: provider.agentType,
          status: 'queued',
          attempt: 1,
          canRetry: false,
          canDelete: true,
        },
      }
    : { provider };
  if (base) {
    // The edit's base (and so the conflict check) is fixed now; a lost answer repeats this operation.
    const editKey = `edit:${key}`;
    const operation = { ...content, operationId: operationId() };
    unansweredChanges.set(editKey, {
      fingerprint: JSON.stringify({ base, fields }),
      operation,
      change,
    });
    await settle(editKey, operation);
    return change;
  }
  // A lost answer keeps `operation`: pressing Save again repeats it instead of conflicting.
  const operation = saveOperation(key, content);
  const outcome = await call(operation);
  saveAnswered(key, !outcome.ok && outcome.code === 'unavailable');
  accept(outcome);
  return change;
}

/** The user's edit started from `base`; a field the machine now holds differently is a conflict. */
function sameProvider(view: AgentConfigView, base: Item) {
  const launch = object(view.customAcp);
  if (
    view.id !== base.id ||
    view.machineId !== base.machineId ||
    text(view.name) !== base.name ||
    text(view.prompt) !== base.prompt ||
    view.cliType !== base.cliType ||
    view.agentType !== base.agentType ||
    // Published rows carry no launch command; only a base that shows one can be compared.
    (base.command !== '' &&
      (text(launch.command) !== base.command ||
        JSON.stringify(launch.args ?? []) !== JSON.stringify(base.args)))
  )
    throw new Error('provider_conflict');
}

/** What the Agent would run, for the owner's decision. Values of environment variables stay hidden. */
function reviewOf(view: AgentConfigView): Review {
  const launch = object(view.customAcp);
  const codex = object(view.codexAuth);
  const runtime = Object.entries(object(view.runtimeOverrides)).map(
    ([name, value]) =>
      typeof value === 'string'
        ? `${name}: ${value}`
        : `${name}: ${JSON.stringify(value)}`,
  );
  return {
    id: view.id,
    name: view.name,
    revision: view.revision,
    cliType: view.cliType,
    agentType: view.agentType,
    ...(text(launch.command)
      ? {
          command: [
            text(launch.command),
            ...(Array.isArray(launch.args)
              ? launch.args.filter((item) => typeof item === 'string')
              : []),
          ].join(' '),
        }
      : {}),
    runtime,
    ...(codex.mode === 'api-key' && text(codex.baseUrl)
      ? { endpoint: text(codex.baseUrl) }
      : {}),
    ...(text(view.magpieGatewayUrl)
      ? { gateway: text(view.magpieGatewayUrl) }
      : {}),
    env: Object.entries(view.env).map(([name, entry]) => ({
      name,
      ...(typeof entry.value === 'string' ? { value: entry.value } : {}),
    })),
    ...(text(view.prompt) ? { prompt: text(view.prompt) } : {}),
  };
}
