import type { z } from 'zod/v4';
import type { RpcReply } from './machine-rpc';
import {
  withRpcSecretRecipient,
  type RpcSecretPublicKey,
  type RpcSecretRecipient,
} from './rpc-secret.ts';
import {
  createRuntimeNonceCache,
  parseMintedRequestToken,
  rpcResponseContext,
} from './machine-control.ts';
import {
  AutomationAutoDeliverOptions,
  AutomationCompactWhenIdle,
  AutomationWait,
  type AutomationSettings,
  type SessionAutomationCommand,
  type SessionAutomationResult,
} from '../contract/automation.ts';

type AutoDeliverOptions = z.output<typeof AutomationAutoDeliverOptions>;
type Settings = z.output<typeof AutomationSettings>;
type Wait = z.output<typeof AutomationWait>;
type Command = z.output<typeof SessionAutomationCommand>;
type Result = z.output<typeof SessionAutomationResult>;

type RemoteAutomationWireOperation =
  | { type: 'list'; after?: string }
  | { type: 'settings' }
  | { type: 'configure'; settings: Record<string, unknown> }
  | { type: 'cancel'; id: string };

type AutomationControlArgs = {
  workspaceId: string;
  machineId: string;
  sessionId: string;
  userId: string;
  command: Command;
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
    operation: RemoteAutomationWireOperation;
  }) => Promise<unknown>;
  createRecipient?: () => Promise<RpcSecretRecipient>;
};

const AUTOMATION_HANDSHAKE_METHOD = 'machine/automation-control';
const AUTOMATION_CONTROL_METHOD = 'session/automation-control';
const AUTOMATION_RESPONSE_TYPE = 'session/automation-control_response';
const AUTOMATION_ENCRYPTED_RESPONSE_TYPE =
  'session/automation-control_encrypted';
const AUTOMATION_RUNTIME_CHANGED_ERROR = 'AUTOMATION_RUNTIME_CHANGED';
const MAX_WAIT_PAGES = 50;

const DEFAULT_COMPACT_WHEN_IDLE = {
  contextTokens: 300_000,
  cacheTtlMs: 600_000,
  leadTimeMs: 60_000,
} as const;

const DEFAULT_AUTO_DELIVER: AutoDeliverOptions = {
  fixCi: true,
  resolveConflicts: true,
  merge: true,
  mergeMethod: 'auto',
};

const automationNonceCache = createRuntimeNonceCache(
  AUTOMATION_HANDSHAKE_METHOD,
  (reply) => {
    const res = asObject(reply.result);
    if (!res || res.success !== true) return undefined;
    const nonce = asString(res.runtimeNonce);
    return nonce && nonce.length > 0 ? nonce : undefined;
  },
);

export const clearAutomationRuntimeNonceCache = () =>
  automationNonceCache.clear();

function asObject(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : undefined;
}

function asString(value: unknown): string | undefined {
  return typeof value === 'string' && value.length > 0 ? value : undefined;
}

function normalizeAutoDeliver(raw: unknown): AutoDeliverOptions | undefined {
  const obj = asObject(raw);
  if (!obj) return undefined;
  const prUrls = Array.isArray(obj.prUrls)
    ? obj.prUrls.filter(
        (u): u is string => typeof u === 'string' && u.length > 0,
      )
    : undefined;
  const candidate = {
    fixCi: obj.fixCi !== false,
    resolveConflicts: obj.resolveConflicts !== false,
    merge: obj.merge !== false,
    ...(obj.mergeMethod === 'squash' ||
    obj.mergeMethod === 'merge' ||
    obj.mergeMethod === 'rebase' ||
    obj.mergeMethod === 'auto'
      ? { mergeMethod: obj.mergeMethod }
      : {}),
    ...(prUrls && prUrls.length > 0 ? { prUrls } : {}),
  };
  const parsed = AutomationAutoDeliverOptions.safeParse(candidate);
  return parsed.success ? parsed.data : undefined;
}

function normalizeCompact(raw: unknown) {
  const parsed = AutomationCompactWhenIdle.safeParse(raw);
  return parsed.success ? parsed.data : undefined;
}

export function normalizeAutomationSettings(raw: unknown): Settings {
  const obj = asObject(raw);
  if (!obj) {
    return { compactWhenIdleEnabled: false, autoDeliverEnabled: false };
  }
  const compact = normalizeCompact(obj.compactWhenIdle);
  const autoDeliver = normalizeAutoDeliver(obj.autoDeliver);
  return {
    ...(typeof obj.recoverCapacity === 'boolean'
      ? { recoverCapacity: obj.recoverCapacity }
      : {}),
    ...(typeof obj.archiveAfterMerge === 'boolean'
      ? { archiveAfterMerge: obj.archiveAfterMerge }
      : {}),
    compactWhenIdleEnabled: Boolean(compact),
    ...(compact ? { compactWhenIdle: compact } : {}),
    autoDeliverEnabled: Boolean(autoDeliver),
    ...(autoDeliver ? { autoDeliver } : {}),
  };
}

export function toWireAutomationSettings(
  settings: Settings,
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
    settings.compactWhenIdle
  ) {
    wire.compactWhenIdle =
      settings.compactWhenIdle ?? DEFAULT_COMPACT_WHEN_IDLE;
  }
  if (settings.autoDeliverEnabled === false) {
    wire.autoDeliver = false;
  } else if (settings.autoDeliverEnabled === true || settings.autoDeliver) {
    wire.autoDeliver = settings.autoDeliver ?? DEFAULT_AUTO_DELIVER;
  }
  return wire;
}

function normalizeWaits(raw: unknown): Wait[] {
  if (!Array.isArray(raw)) return [];
  const out: Wait[] = [];
  for (const item of raw) {
    const obj = asObject(item);
    if (!obj) continue;
    // Strip empty-string optional metadata from older hosts before strict Zod validation.
    const continuation = asObject(obj.continuation);
    const candidate = {
      id: obj.id,
      sessionId: obj.sessionId,
      state: obj.state,
      nextCheckAt: obj.nextCheckAt,
      ...(typeof obj.reason === 'string' && obj.reason.length > 0
        ? { reason: obj.reason }
        : {}),
      ...(typeof obj.expiresAt === 'number' && Number.isFinite(obj.expiresAt)
        ? { expiresAt: obj.expiresAt }
        : {}),
      ...(typeof obj.lastError === 'string' && obj.lastError.length > 0
        ? { lastError: obj.lastError }
        : {}),
      ...(continuation &&
      typeof continuation.state === 'string' &&
      continuation.state.length > 0
        ? {
            continuation: {
              state: continuation.state,
              ...(typeof continuation.reason === 'string' &&
              continuation.reason.length > 0
                ? { reason: continuation.reason }
                : {}),
            },
          }
        : {}),
    };
    const parsed = AutomationWait.safeParse(candidate);
    if (parsed.success) out.push(parsed.data);
  }
  return out;
}

/**
 * Executes one authenticated, X-Wing-encrypted remote automation control operation.
 *
 * Invariants:
 * - Never auto-replays on network/timeout errors or deterministic host rejections.
 * - Retries at most once strictly when a cached runtime nonce is rejected with
 *   `AUTOMATION_RUNTIME_CHANGED` (before the host consumes or executes the request).
 * - Requires X-Wing encrypted `session/automation-control_encrypted` envelopes for
 *   `success: true` replies (rejects plaintext downgrade) and verifies
 *   `decoded.sessionId === args.sessionId`.
 */
async function sendOperation(
  args: AutomationControlArgs,
  operation: RemoteAutomationWireOperation,
): Promise<
  | { ok: true; result: Record<string, unknown> }
  | { ok: false; error: string; status?: number }
> {
  const attempt = async (
    forceNonce: boolean,
  ): Promise<
    | { ok: true; result: Record<string, unknown> }
    | { ok: false; error: string; status?: number }
  > => {
    const { nonce, fromCache } = await automationNonceCache.get(
      args.workspaceId,
      args.machineId,
      args.rpc,
      forceNonce,
    );
    if (!nonce) return { ok: false, error: 'unsupported' };

    return withRpcSecretRecipient(async (recipient) => {
      const requestId = crypto.randomUUID();
      const minted = parseMintedRequestToken(
        await args.mintToken({
          workspaceId: args.workspaceId,
          machineId: args.machineId,
          sessionId: args.sessionId,
          runtimeNonce: nonce,
          requestId,
          responseKey: recipient.key,
          operation,
        }),
      );
      if (!minted.ok) {
        return {
          ok: false,
          error: minted.error,
          ...(minted.status !== undefined ? { status: minted.status } : {}),
        };
      }

      let rawReply: unknown;
      try {
        rawReply = await args.sealedRpc(
          AUTOMATION_CONTROL_METHOD,
          args.sessionId,
          {
            sessionId: args.sessionId,
            requesterUserId: args.userId,
            operation,
            proof: {
              runtimeNonce: nonce,
              requestId,
              requestToken: minted.token,
            },
            responseKey: recipient.key,
          },
          30_000,
        );
      } catch (error) {
        const message =
          error instanceof Error && error.message ? error.message : 'failed';
        return { ok: false, error: message };
      }

      const raw = asObject(rawReply);
      if (!raw) return { ok: false, error: 'invalid_response' };

      let decoded: Record<string, unknown> | undefined;
      let encrypted = false;
      if (raw.type === AUTOMATION_ENCRYPTED_RESPONSE_TYPE) {
        const payload = asObject(raw.payload);
        if (!payload) return { ok: false, error: 'invalid_response' };
        try {
          const plaintext = await recipient.decrypt(
            payload,
            rpcResponseContext(
              AUTOMATION_CONTROL_METHOD,
              args.workspaceId,
              args.machineId,
              args.sessionId,
              requestId,
            ),
          );
          decoded = asObject(JSON.parse(plaintext));
          encrypted = true;
        } catch {
          return { ok: false, error: 'invalid_response' };
        }
      } else if (
        raw.type === AUTOMATION_RESPONSE_TYPE &&
        raw.success === false
      ) {
        // Plaintext `session/automation-control_response` is only valid for error replies;
        // never accept an unencrypted `success: true` downgrade.
        decoded = raw;
      } else {
        return { ok: false, error: 'invalid_response' };
      }

      if (
        !decoded ||
        decoded.type !== AUTOMATION_RESPONSE_TYPE ||
        decoded.sessionId !== args.sessionId
      ) {
        return { ok: false, error: 'invalid_response' };
      }

      if (decoded.success === true) {
        if (!encrypted) return { ok: false, error: 'invalid_response' };
        const result = asObject(decoded.result);
        if (!result) return { ok: false, error: 'invalid_response' };
        return { ok: true, result };
      }

      if (
        fromCache &&
        decoded.success === false &&
        decoded.error === AUTOMATION_RUNTIME_CHANGED_ERROR
      ) {
        return attempt(true);
      }

      return { ok: false, error: asString(decoded.error) ?? 'failed' };
    }, args.createRecipient);
  };

  return attempt(false);
}

/** Executes a remote `session/automation-control` command (list, settings, configure, cancel). */
export async function sessionAutomationControl(
  args: AutomationControlArgs,
): Promise<Result> {
  switch (args.command.action) {
    case 'list': {
      const waits: Wait[] = [];
      const seenCursors = new Set<string>();
      let after: string | undefined;
      for (let page = 0; page < MAX_WAIT_PAGES; page += 1) {
        const op: RemoteAutomationWireOperation = after
          ? { type: 'list', after }
          : { type: 'list' };
        const reply = await sendOperation(args, op);
        if (!reply.ok) return reply;
        if (
          reply.result.type !== 'list' ||
          !Array.isArray(reply.result.waits)
        ) {
          return { ok: false, error: 'invalid_response' };
        }
        waits.push(...normalizeWaits(reply.result.waits));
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
      if (reply.result.type !== 'settings') {
        return { ok: false, error: 'invalid_response' };
      }
      return {
        ok: true,
        settings: normalizeAutomationSettings(reply.result.settings),
      };
    }
    case 'configure': {
      const reply = await sendOperation(args, {
        type: 'configure',
        settings: toWireAutomationSettings(args.command.settings),
      });
      if (!reply.ok) return reply;
      if (reply.result.type !== 'settings') {
        return { ok: false, error: 'invalid_response' };
      }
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
      if (reply.result.type !== 'cancel') {
        return { ok: false, error: 'invalid_response' };
      }
      return { ok: true };
    }
  }
}
