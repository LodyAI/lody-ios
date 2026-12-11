import { loadUpstreamE2ee } from './e2ee-session';
import { isEncryptedWorkspace, machineRpc } from './machine-rpc';
import type { RpcReply } from './machine-rpc';

/**
 * Client of the machine's `machine/agent-config` request. The machine owns every Agent launch
 * field (command, arguments, environment, base URL, keys); the shared workspace document holds
 * display rows only and this app never writes Agent configuration into it.
 *
 * Wire contract: LodyAI/Lody `specs/machine-owned-agent-config.md`. The ordinary-workspace route
 * names no requesting device, so both sealed envelopes bind an empty one. Encrypted workspaces
 * send the same exchange through the signed feature channel and bind the signing device;
 * `machineRpc` never sends it in plaintext there.
 */
export const MACHINE_AGENT_CONFIG_CAPABILITY = 'machineAgentConfig';
export const AGENT_CONFIG_METHOD = 'machine/agent-config';

type Obj = Record<string, unknown>;
const object = (value: unknown): Obj =>
  value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Obj)
    : {};
const text = (value: unknown) => (typeof value === 'string' ? value : '');

export type AgentConfigView = Obj & {
  id: string;
  machineId: string;
  name: string;
  cliType: string;
  agentType: string;
  revision: number;
  env: Record<string, { set: true; value?: string }>;
};
export type AgentConfigOperation = Obj & { action: string };
export type AgentConfigSender = (
  operation: AgentConfigOperation,
) => Promise<AgentConfigOutcome>;
export type AgentConfigOutcome =
  | {
      ok: true;
      configs?: AgentConfigView[];
      /** Found in the shared document before the machine owned its Agents; cannot run yet. */
      pendingReview?: AgentConfigView[];
      revision?: number;
      id?: string;
    }
  | {
      ok: false;
      code: 'conflict' | 'not-found' | 'invalid' | 'unavailable';
      error: string;
    };

/** Whether a machine advertises the request. Older machines ignore document rows' removal. */
export function machineOwnsAgentConfig(protocol: unknown): boolean {
  return Number(object(protocol)[MACHINE_AGENT_CONFIG_CAPABILITY]) >= 1;
}

const encode = (bytes: Uint8Array) => {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary)
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
};
const decode = (value: string) => {
  const padded = value.replace(/-/g, '+').replace(/_/g, '/');
  const binary = atob(padded + '='.repeat((4 - (padded.length % 4)) % 4));
  return Uint8Array.from(binary, (char) => char.charCodeAt(0));
};

// Browser-only port of the v2 (X-Wing) recipient of loro-streams-rpc/rpc-secret.ts. Keep its
// exact wire and associated data: the independent native graph cannot import the Node barrel.
const INFO = new TextEncoder().encode('lody-machine-rpc-secret/v2\0');
const PUBLIC_KEY_TYPE = 'rpc-secret-public-key-v2';
const ENVELOPE_TYPE = 'rpc-secret-envelope-v2';
const ALGORITHM = 'XWING-HPKE-CHACHA20POLY1305';
const aad = (keyId: string, context: string) =>
  new TextEncoder().encode(`${ENVELOPE_TYPE}\0${keyId}\0${context}`);

type SealedBox = Record<string, (...args: never[]) => unknown>;
type BoxResult<T> = { _tag: string; success?: T };
async function sealedBox(): Promise<SealedBox> {
  const upstream = await loadUpstreamE2ee();
  const box = upstream.e2eeProtocol as unknown as SealedBox;
  if (
    typeof box.generateXWingSealedBoxKey !== 'function' ||
    typeof box.sealXWingSealedBox !== 'function' ||
    typeof box.openXWingSealedBox !== 'function'
  )
    throw new Error('agent_config_channel_unavailable');
  return box;
}
function succeeded<T>(result: unknown): T {
  const value = result as BoxResult<T>;
  if (value?._tag !== 'Success' || value.success === undefined)
    throw new Error('agent_config_channel_unavailable');
  return value.success;
}

/** The associated data of both envelopes; they open only for this machine and exchange. */
export const exchangeContext = (
  direction: 'operation' | 'outcome',
  scope: {
    workspaceId: string;
    machineId: string;
    exchangeId: string;
    /** Empty on the ordinary route, which names no device. */
    requesterDevice: string;
  },
) =>
  JSON.stringify([
    `lody-e2ee-agent-config-${direction}-v1`,
    scope.workspaceId,
    scope.machineId,
    scope.requesterDevice,
    scope.exchangeId,
  ]);

export type AgentConfigTransport = (params: Obj) => Promise<RpcReply>;

/** One exchange: prepare (machine key), execute (sealed operation, sealed outcome). */
async function exchange(
  scope: { workspaceId: string; machineId: string },
  operation: AgentConfigOperation,
  send: AgentConfigTransport,
  state: { executing: boolean },
  encrypted: boolean,
): Promise<AgentConfigOutcome> {
  const box = await sealedBox();
  const exchangeId = crypto.randomUUID();
  let device = '';
  const answer = async (params: Obj, action: string) => {
    if (action === 'execute') state.executing = true;
    const reply = await send(params);
    // Both requests of one exchange must come from one device, which both envelopes bind.
    if (encrypted) {
      if (!reply.requesterDevice) throw new Error('agent_config_unanswered');
      if (action === 'prepare') device = reply.requesterDevice;
      else if (reply.requesterDevice !== device)
        throw new Error('agent_config_unanswered');
    }
    const result = object(reply.result);
    if (
      reply.error ||
      result.success === false ||
      result.type !== AGENT_CONFIG_METHOD ||
      result.action !== action ||
      result.exchangeId !== exchangeId
    )
      throw new Error('agent_config_unanswered');
    return result;
  };
  const prepared = await answer({ action: 'prepare', exchangeId }, 'prepare');
  const operationKey = object(prepared.operationKey);
  if (
    operationKey.type !== PUBLIC_KEY_TYPE ||
    operationKey.algorithm !== ALGORITHM ||
    typeof operationKey.keyId !== 'string' ||
    typeof operationKey.publicKey !== 'string'
  )
    throw new Error('agent_config_unanswered');
  const context = (direction: 'operation' | 'outcome') =>
    exchangeContext(direction, {
      ...scope,
      exchangeId,
      requesterDevice: device,
    });
  const generated = succeeded<{ seed: Uint8Array; publicKey: Uint8Array }>(
    (box.generateXWingSealedBoxKey as () => unknown)(),
  );
  const responseKey = {
    type: PUBLIC_KEY_TYPE,
    algorithm: ALGORITHM,
    keyId: encode(crypto.getRandomValues(new Uint8Array(16))),
    publicKey: encode(generated.publicKey),
  };
  try {
    const plaintext = new TextEncoder().encode(JSON.stringify(operation));
    const sealed = succeeded<Uint8Array>(
      (box.sealXWingSealedBox as (...args: Uint8Array[]) => unknown)(
        decode(operationKey.publicKey),
        INFO,
        aad(operationKey.keyId, context('operation')),
        plaintext,
      ),
    );
    plaintext.fill(0);
    const executed = await answer(
      {
        action: 'execute',
        exchangeId,
        operationEnvelope: {
          type: ENVELOPE_TYPE,
          algorithm: ALGORITHM,
          keyId: operationKey.keyId,
          sealed: encode(sealed),
        },
        responseKey,
      },
      'execute',
    );
    const envelope = object(executed.outcomeEnvelope);
    if (
      envelope.type !== ENVELOPE_TYPE ||
      envelope.keyId !== responseKey.keyId ||
      typeof envelope.sealed !== 'string'
    )
      throw new Error('agent_config_unanswered');
    const opened = succeeded<Uint8Array>(
      (box.openXWingSealedBox as (...args: Uint8Array[]) => unknown)(
        generated.seed,
        INFO,
        aad(responseKey.keyId, context('outcome')),
        decode(envelope.sealed),
      ),
    );
    try {
      return parseOutcome(
        JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(opened)),
      );
    } finally {
      opened.fill(0);
    }
  } finally {
    generated.seed.fill(0);
  }
}

const CODES = new Set(['conflict', 'not-found', 'invalid', 'unavailable']);
export function parseOutcome(value: unknown): AgentConfigOutcome {
  const outcome = object(value);
  if (outcome.ok === true) {
    const views = (value: unknown) => {
      if (!Array.isArray(value)) return undefined;
      const list = value.map(object) as AgentConfigView[];
      if (
        list.some(
          (item) =>
            !text(item.id) ||
            !text(item.machineId) ||
            typeof item.revision !== 'number' ||
            !object(item.env),
        )
      )
        throw new Error('agent_config_unanswered');
      return list;
    };
    const configs = views(outcome.configs);
    const pendingReview = views(outcome.pendingReview);
    return {
      ok: true,
      ...(configs ? { configs } : {}),
      ...(pendingReview ? { pendingReview } : {}),
      ...(typeof outcome.revision === 'number'
        ? { revision: outcome.revision }
        : {}),
      ...(typeof outcome.id === 'string' ? { id: outcome.id } : {}),
    };
  }
  if (outcome.ok === false && CODES.has(text(outcome.code)))
    return {
      ok: false,
      code: outcome.code as
        'conflict' | 'not-found' | 'invalid' | 'unavailable',
      error: text(outcome.error),
    };
  throw new Error('agent_config_unanswered');
}

type Grant = Parameters<typeof machineRpc>[4];

/**
 * Sends one operation. When the machine may have applied it but its answer was lost, the whole
 * exchange is repeated once: the operation's `operationId` makes the machine return its first
 * outcome instead of changing anything again. Transport failures surface as
 * `machine_unavailable` before anything was sent and `setting_write_unknown` afterwards.
 */
export async function requestAgentConfig(
  scope: { workspaceId: string; machineId: string },
  operation: AgentConfigOperation,
  grant: Grant,
  signal: AbortSignal,
  transport?: AgentConfigTransport,
  /** Tests name it; otherwise the workspace decides. */
  encryptedOverride?: boolean,
): Promise<AgentConfigOutcome> {
  const encrypted =
    encryptedOverride ?? (await isEncryptedWorkspace(scope.workspaceId, grant));
  const send: AgentConfigTransport =
    transport ??
    ((params) =>
      machineRpc(
        scope.workspaceId,
        scope.machineId,
        AGENT_CONFIG_METHOD,
        params,
        grant,
        signal,
        undefined,
        30_000,
      ));
  const state = { executing: false };
  try {
    return await exchange(scope, operation, send, state, encrypted);
  } catch (error) {
    if (
      error instanceof Error &&
      error.message === 'agent_config_channel_unavailable'
    )
      throw error;
    signal.throwIfAborted();
    if (!state.executing) throw new Error('machine_unavailable');
  }
  try {
    return await exchange(scope, operation, send, state, encrypted);
  } catch (error) {
    if (
      error instanceof Error &&
      error.message === 'agent_config_channel_unavailable'
    )
      throw error;
    signal.throwIfAborted();
    throw new Error('setting_write_unknown');
  }
}

/** Errors of an outcome as the codes the app already maps. */
export function outcomeError(
  outcome: Extract<AgentConfigOutcome, { ok: false }>,
): Error {
  const codes = {
    conflict: 'provider_conflict',
    'not-found': 'provider_not_found',
    invalid: 'invalid_provider',
    unavailable: 'machine_unavailable',
  } as const;
  return new Error(codes[outcome.code]);
}

/** A save whose answer was lost keeps its operation, so pressing Save again cannot conflict with it. */
const unansweredSaves = new Map<string, AgentConfigOperation>();
export function saveOperation(
  scopeKey: string,
  content: AgentConfigOperation,
): AgentConfigOperation {
  const earlier = unansweredSaves.get(scopeKey);
  if (
    earlier &&
    JSON.stringify({ ...content, operationId: earlier.operationId }) ===
      JSON.stringify(earlier)
  )
    return earlier;
  const next = { ...content, operationId: crypto.randomUUID() };
  unansweredSaves.set(scopeKey, next);
  return next;
}
export function saveAnswered(scopeKey: string, keep: boolean) {
  if (!keep) unansweredSaves.delete(scopeKey);
}
export function resetUnansweredSaves() {
  unansweredSaves.clear();
}
