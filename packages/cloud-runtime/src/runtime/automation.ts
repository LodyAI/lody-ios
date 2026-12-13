import {
  createRpcSecretRecipient,
  type RpcSecretPublicKey,
  type RpcSecretRecipient,
} from './rpc-secret.ts';
import type { RpcReply } from './machine-rpc.ts';
import type { z } from 'zod/v4';
import type {
  AutomationAutoDeliverOptions,
  AutomationCompactWhenIdle,
  AutomationSettings,
  AutomationWait,
  SessionAutomationCommand,
  SessionAutomationResult,
} from '../contract/automation.ts';

type ContractSettings = z.infer<typeof AutomationSettings>;
type ContractAutoDeliver = z.infer<typeof AutomationAutoDeliverOptions>;
type ContractCompact = z.infer<typeof AutomationCompactWhenIdle>;
type ContractWait = z.infer<typeof AutomationWait>;
type ContractCommand = z.infer<typeof SessionAutomationCommand>;
type ContractResult = z.infer<typeof SessionAutomationResult>;

type AutomationControlArgs = {
  workspaceId: string;
  machineId: string;
  sessionId: string;
  userId: string;
  command: ContractCommand;
  rpc: (method: string, params: object, timeoutMs: number) => Promise<RpcReply>;
  sealedRpc: (
    method: string,
    ownerSessionId: string,
    params: object,
    timeoutMs: number,
  ) => Promise<unknown>;
  mintToken: (intent: {
    workspaceId: string;
    machineId: string;
    sessionId: string;
    runtimeNonce: string;
    requestId: string;
    responseKey: RpcSecretPublicKey;
    operation: Record<string, unknown>;
  }) => Promise<unknown>;
  createRecipient?: () => Promise<RpcSecretRecipient>;
};

const DEFAULT_COMPACT_WHEN_IDLE: ContractCompact = {
  contextTokens: 300_000,
  cacheTtlMs: 600_000,
  leadTimeMs: 60_000,
};

const DEFAULT_AUTO_DELIVER: ContractAutoDeliver = {
  fixCi: true,
  resolveConflicts: true,
  merge: true,
  mergeMethod: 'auto',
};

const MERGE_METHODS = new Set(['auto', 'squash', 'merge', 'rebase']);
const MAX_LIST_PAGES = 50;

const nonces = new Map<string, string>();
const inFlight = new Map<string, Promise<string | undefined>>();

export function clearAutomationRuntimeNonceCache() {
  nonces.clear();
  inFlight.clear();
}

function asObject(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return;
  return value as Record<string, unknown>;
}

function asString(value: unknown): string | undefined {
  return typeof value === 'string' && value.length > 0 ? value : undefined;
}

function asFiniteNumber(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value)
    ? value
    : undefined;
}

function getNonce(
  args: AutomationControlArgs,
  force: boolean,
): Promise<{ nonce: string | undefined; fromCache: boolean }> {
  const key = `${args.workspaceId}:${args.machineId}`;
  if (!force) {
    const cached = nonces.get(key);
    if (cached) return Promise.resolve({ nonce: cached, fromCache: true });
    const pending = inFlight.get(key);
    if (pending) return pending.then((nonce) => ({ nonce, fromCache: false }));
  } else {
    nonces.delete(key);
  }
  const task = args
    .rpc('machine/automation-control', {}, 15_000)
    .then((reply) => {
      const result = asObject(reply.result);
      if (result?.success !== true) return undefined;
      const runtimeNonce = asString(result.runtimeNonce);
      if (!runtimeNonce) return undefined;
      nonces.set(key, runtimeNonce);
      return runtimeNonce;
    })
    .catch(() => undefined)
    .finally(() => {
      if (inFlight.get(key) === task) inFlight.delete(key);
    });
  inFlight.set(key, task);
  return task.then((nonce) => ({ nonce, fromCache: false }));
}

function responseContext(
  workspaceId: string,
  machineId: string,
  sessionId: string,
  requestId: string,
): string {
  return JSON.stringify([
    'session/automation-control',
    workspaceId,
    machineId,
    sessionId,
    requestId,
  ]);
}

function normalizeAutoDeliver(raw: unknown): ContractAutoDeliver | undefined {
  const obj = asObject(raw);
  if (!obj) return undefined;
  const methodRaw = asString(obj.mergeMethod);
  const mergeMethod =
    methodRaw && MERGE_METHODS.has(methodRaw)
      ? (methodRaw as ContractAutoDeliver['mergeMethod'])
      : undefined;
  const prUrls = Array.isArray(obj.prUrls)
    ? obj.prUrls.filter(
        (entry): entry is string =>
          typeof entry === 'string' && entry.length > 0,
      )
    : undefined;
  return {
    fixCi: obj.fixCi !== false,
    resolveConflicts: obj.resolveConflicts !== false,
    merge: obj.merge !== false,
    ...(mergeMethod ? { mergeMethod } : {}),
    ...(prUrls && prUrls.length > 0 ? { prUrls } : {}),
  };
}

function normalizeCompact(raw: unknown): ContractCompact | undefined {
  const obj = asObject(raw);
  if (!obj) return undefined;
  const contextTokens = asFiniteNumber(obj.contextTokens);
  const cacheTtlMs = asFiniteNumber(obj.cacheTtlMs);
  const leadTimeMs = asFiniteNumber(obj.leadTimeMs);
  if (
    contextTokens === undefined ||
    cacheTtlMs === undefined ||
    leadTimeMs === undefined
  )
    return undefined;
  return {
    contextTokens: Math.trunc(contextTokens),
    cacheTtlMs: Math.trunc(cacheTtlMs),
    leadTimeMs: Math.trunc(leadTimeMs),
  };
}

export function normalizeAutomationSettings(raw: unknown): ContractSettings {
  const obj = asObject(raw) ?? {};
  const compactWhenIdle = normalizeCompact(obj.compactWhenIdle);
  const autoDeliver = normalizeAutoDeliver(obj.autoDeliver);
  return {
    recoverCapacity: obj.recoverCapacity === true,
    archiveAfterMerge: obj.archiveAfterMerge === true,
    compactWhenIdleEnabled: compactWhenIdle !== undefined,
    ...(compactWhenIdle ? { compactWhenIdle } : {}),
    autoDeliverEnabled: autoDeliver !== undefined,
    ...(autoDeliver ? { autoDeliver } : {}),
  };
}

export function toWireAutomationSettings(
  settings: ContractSettings,
): Record<string, unknown> {
  const wire: Record<string, unknown> = {};
  if (settings.recoverCapacity !== undefined) {
    wire.recoverCapacity = settings.recoverCapacity;
  }
  if (settings.archiveAfterMerge !== undefined) {
    wire.archiveAfterMerge = settings.archiveAfterMerge;
  }
  if (settings.compactWhenIdleEnabled === false) {
    wire.compactWhenIdle = false;
  } else if (
    settings.compactWhenIdleEnabled === true ||
    settings.compactWhenIdle !== undefined
  ) {
    wire.compactWhenIdle =
      settings.compactWhenIdle ?? DEFAULT_COMPACT_WHEN_IDLE;
  }
  if (settings.autoDeliverEnabled === false) {
    wire.autoDeliver = false;
  } else if (
    settings.autoDeliverEnabled === true ||
    settings.autoDeliver !== undefined
  ) {
    wire.autoDeliver = settings.autoDeliver ?? DEFAULT_AUTO_DELIVER;
  }
  return wire;
}

function normalizeWait(raw: unknown): ContractWait | undefined {
  const obj = asObject(raw);
  if (!obj) return undefined;
  const id = asString(obj.id);
  const sessionId = asString(obj.sessionId);
  const state = asString(obj.state);
  const nextCheckAt = asFiniteNumber(obj.nextCheckAt);
  if (!id || !sessionId || !state || nextCheckAt === undefined)
    return undefined;
  const continuationRaw = asObject(obj.continuation);
  const continuationState = asString(continuationRaw?.state);
  const continuationReason = asString(continuationRaw?.reason);
  const expiresAt = asFiniteNumber(obj.expiresAt);
  const reason = typeof obj.reason === 'string' ? obj.reason : undefined;
  const lastError =
    typeof obj.lastError === 'string' ? obj.lastError : undefined;
  return {
    id,
    sessionId,
    ...(reason !== undefined ? { reason } : {}),
    state,
    nextCheckAt,
    ...(expiresAt !== undefined ? { expiresAt } : {}),
    ...(lastError !== undefined ? { lastError } : {}),
    ...(continuationState
      ? {
          continuation: {
            state: continuationState,
            ...(continuationReason ? { reason: continuationReason } : {}),
          },
        }
      : {}),
  };
}

async function sendOperation(
  args: AutomationControlArgs,
  operation: Record<string, unknown>,
): Promise<
  | { ok: true; result: Record<string, unknown> }
  | { ok: false; error: string; status?: number }
> {
  const makeRecipient = args.createRecipient ?? createRpcSecretRecipient;

  const attempt = async (
    forceNonce: boolean,
  ): Promise<
    | { ok: true; result: Record<string, unknown> }
    | { ok: false; error: string; status?: number }
  > => {
    const { nonce, fromCache } = await getNonce(args, forceNonce);
    if (!nonce) return { ok: false, error: 'unsupported' };
    const recipient = await makeRecipient();
    try {
      const requestId = crypto.randomUUID();
      const token = await args.mintToken({
        workspaceId: args.workspaceId,
        machineId: args.machineId,
        sessionId: args.sessionId,
        runtimeNonce: nonce,
        requestId,
        responseKey: recipient.key,
        operation,
      });
      if (typeof token !== 'string' || !token) {
        const status = asObject(token)?.status;
        if (typeof status === 'number' && Number.isInteger(status)) {
          return {
            ok: false,
            error: status === 400 ? 'backend_rejected' : 'unauthorized',
            status,
          };
        }
        return { ok: false, error: 'unauthorized' };
      }
      const rawReply = await args.sealedRpc(
        'session/automation-control',
        args.sessionId,
        {
          sessionId: args.sessionId,
          requesterUserId: args.userId,
          operation,
          proof: { runtimeNonce: nonce, requestId, requestToken: token },
          responseKey: recipient.key,
        },
        30_000,
      );
      let decoded = asObject(rawReply);
      if (decoded?.type === 'session/automation-control_encrypted') {
        const payload = asObject(decoded.payload);
        if (!payload) return { ok: false, error: 'invalid_response' };
        const plaintext = await recipient.decrypt(
          payload,
          responseContext(
            args.workspaceId,
            args.machineId,
            args.sessionId,
            requestId,
          ),
        );
        decoded = asObject(JSON.parse(plaintext));
      }
      if (decoded?.type !== 'session/automation-control_response') {
        if (fromCache) return attempt(true);
        return { ok: false, error: 'invalid_response' };
      }
      if (decoded.success !== true) {
        if (fromCache) return attempt(true);
        return { ok: false, error: asString(decoded.error) ?? 'failed' };
      }
      const result = asObject(decoded.result);
      if (!result) return { ok: false, error: 'invalid_response' };
      return { ok: true, result };
    } catch (error) {
      if (fromCache) return attempt(true);
      const message =
        error instanceof Error && error.message ? error.message : 'failed';
      return { ok: false, error: message };
    } finally {
      recipient.dispose();
    }
  };

  return attempt(false);
}

export async function sessionAutomationControl(
  args: AutomationControlArgs,
): Promise<ContractResult> {
  switch (args.command.action) {
    case 'list': {
      const waits: ContractWait[] = [];
      const seenCursors = new Set<string>();
      let after: string | undefined;
      for (let page = 0; page < MAX_LIST_PAGES; page += 1) {
        const operation = after ? { type: 'list', after } : { type: 'list' };
        const reply = await sendOperation(args, operation);
        if (!reply.ok) return reply;
        if (reply.result.type !== 'list' || !Array.isArray(reply.result.waits))
          return { ok: false, error: 'invalid_response' };
        for (const item of reply.result.waits) {
          const wait = normalizeWait(item);
          if (wait) waits.push(wait);
        }
        const next = asString(reply.result.next);
        if (!next || seenCursors.has(next)) break;
        seenCursors.add(next);
        after = next;
      }
      return { ok: true, waits };
    }
    case 'settings': {
      const reply = await sendOperation(args, { type: 'settings' });
      if (!reply.ok) return reply;
      if (reply.result.type !== 'settings')
        return { ok: false, error: 'invalid_response' };
      return {
        ok: true,
        settings: normalizeAutomationSettings(reply.result.settings),
      };
    }
    case 'configure': {
      const wireSettings = toWireAutomationSettings(args.command.settings);
      const reply = await sendOperation(args, {
        type: 'configure',
        settings: wireSettings,
      });
      if (!reply.ok) return reply;
      if (reply.result.type !== 'settings')
        return { ok: false, error: 'invalid_response' };
      return {
        ok: true,
        settings: normalizeAutomationSettings(reply.result.settings),
      };
    }
    case 'cancel': {
      const reply = await sendOperation(args, {
        type: 'cancel',
        id: args.command.id,
      });
      if (!reply.ok) return reply;
      if (reply.result.type !== 'cancel')
        return { ok: false, error: 'invalid_response' };
      return { ok: true };
    }
  }
}
