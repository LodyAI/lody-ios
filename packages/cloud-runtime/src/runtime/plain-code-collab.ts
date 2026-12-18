import { ed25519 } from '@noble/curves/ed25519.js';
import { sha256 } from '@noble/hashes/sha2.js';
import { bytesToHex } from '@noble/hashes/utils.js';
import { z } from 'zod/v4';
import type { RuntimeContext, RuntimeState } from './handlers/context.ts';

const encode = (input: string) => new TextEncoder().encode(input);
const base64 = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes))
    .replaceAll('+', '-')
    .replaceAll('/', '_')
    .replace(/=+$/, '');
const contextSchema = z.object({
  hostInstance: z.string().regex(/^[0-9a-f]{32}$/),
  capabilityGeneration: z.number().int().positive(),
  capabilities: z.object({
    codeCollabV3StreamsBrowse: z.literal(1),
    codeCollabV3StreamsFiles: z.literal(1),
    codeCollabV3StreamsDiffList: z.literal(1),
    codeCollabV3StreamsDiff: z.literal(1),
  }),
});
const identitySchema = z.object({
  grantToken: z
    .string()
    .max(8192)
    .regex(/^rpc-identity-v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$/),
  replyRootKey: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  callerDeviceId: z.string(),
  authGeneration: z.uuid(),
  expiresAt: z.number().int().positive(),
});
function invalid(): never {
  throw new Error('rpc_identity_unavailable');
}
function parse(value: unknown): unknown {
  if (typeof value !== 'string' || value.length > 8192) invalid();
  try {
    return JSON.parse(value);
  } catch {
    invalid();
  }
}
function canonical(value: unknown): string {
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  if (Array.isArray(value)) return '[' + value.map(canonical).join(',') + ']';
  const obj = value as Record<string, unknown>;
  return (
    '{' +
    Object.keys(obj)
      .filter((k) => obj[k] !== undefined)
      .sort()
      .map((k) => JSON.stringify(k) + ':' + canonical(obj[k]))
      .join(',') +
    '}'
  );
}

async function mint(broker: RuntimeContext['broker'], workspaceId: string) {
  const callerDeviceId = crypto.randomUUID();
  const { secretKey, publicKey } = ed25519.keygen();
  const input = await broker('rpcIdentity', {
    intent: { workspaceId, callerDeviceId, popPublicKey: base64(publicKey) },
  });
  const result = identitySchema.safeParse(parse(input));
  if (!result.success || result.data.callerDeviceId !== callerDeviceId)
    invalid();
  const { grantToken, authGeneration, expiresAt, replyRootKey } = result.data;
  const bytes = Uint8Array.from(
    atob(replyRootKey.replaceAll('-', '+').replaceAll('_', '/') + '='),
    (c) => c.charCodeAt(0),
  );
  if (base64(bytes) !== replyRootKey) invalid();
  const root = await crypto.subtle.importKey(
    'raw',
    bytes,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  bytes.fill(0);
  return {
    callerDeviceId,
    secretKey,
    grantToken,
    authGeneration,
    expiresAt,
    root,
  };
}

type Snapshot = z.infer<typeof contextSchema>;
type Lease = Awaited<ReturnType<typeof mint>>;
type Scope = {
  lease?: Lease;
  pending?: Promise<Lease>;
  machines: Map<
    string,
    { until: number; value: Promise<Snapshot | undefined> }
  >;
};
const scopes = new WeakMap<RuntimeState, Scope>();
export const resetPlainCodeCollab = (state: RuntimeState) =>
  scopes.delete(state);

// Only the verified native account can project machines:listSessionAccess or mint a lease.
// Keep the key pair and reply root in memory for this runtime scope only.
export function plainCodeCollab(
  state: RuntimeState,
  broker: RuntimeContext['broker'],
  machineId: string,
) {
  const { workspace: workspaceId, userId } = state;
  const scope: Scope = scopes.get(state) ?? { machines: new Map() };
  scopes.set(state, scope);
  const check = () => {
    if (
      scopes.get(state) !== scope ||
      state.workspace !== workspaceId ||
      state.userId !== userId ||
      state.workspaceMode !== 'plaintext' ||
      !userId
    )
      invalid();
  };
  async function context() {
    check();
    let cached = scope.machines.get(machineId);
    if (!cached || cached.until <= Date.now()) {
      const value = broker('rpcContext', { intent: { workspaceId, machineId } })
        .then((input) => {
          // Only an authenticated owner row with no advertisement may use legacy reads.
          if (input === 'null') return undefined;
          const result = contextSchema.safeParse(parse(input));
          if (!result.success) invalid();
          return result.data;
        })
        .catch(() => {
          if (scope.machines.get(machineId) === cached)
            scope.machines.delete(machineId);
          return invalid();
        });
      cached = { until: Date.now() + 30_000, value };
      scope.machines.set(machineId, cached);
    }
    const snapshot = await cached.value;
    check();
    return snapshot;
  }
  async function authorize(
    method: string,
    ownerSessionId: string,
    params: unknown,
  ) {
    check();
    if (
      ![
        'code-collab/v3-query',
        'code-collab/v3-read',
        'code-collab/v3-diff',
        'code-collab/v3-diff-read',
      ].includes(method)
    )
      invalid();
    const input = params as Record<string, unknown>;
    const snapshot = await context();
    if (
      !snapshot ||
      input.hostInstance !== snapshot.hostInstance ||
      input.capabilityGeneration !== snapshot.capabilityGeneration ||
      typeof input.sessionId !== 'string'
    )
      invalid();
    const sessionId = input.sessionId;
    if (!scope.lease || scope.lease.expiresAt <= Date.now() + 35_000) {
      scope.pending ??= mint(broker, workspaceId).finally(() => {
        scope.pending = undefined;
      });
      scope.lease = await scope.pending;
    }
    check();
    const {
      secretKey,
      authGeneration,
      grantToken,
      callerDeviceId,
      root,
      expiresAt: expiry,
    } = scope.lease;
    if (expiry <= Date.now()) invalid();
    const raw = await crypto.subtle.sign(
      'HMAC',
      root,
      encode('lody.rpc.machine.v1\0' + machineId),
    );
    const replyKey = await crypto.subtle.importKey(
      'raw',
      raw,
      'AES-GCM',
      false,
      ['decrypt'],
    );
    const intentDigest =
      'sha256:' +
      bytesToHex(
        sha256(encode('lody.code-collab-v3.intent.v1\0' + canonical(params))),
      );
    let popSignature: string | undefined;
    return {
      check,
      proof(requestId: string, replyTo: string, expiresAt: number) {
        check();
        if (expiry <= Date.now() || popSignature) invalid();
        const kind = 'session-read-pop-v1';
        const message = [
          'lody.code-collab-v3.pop.v1',
          kind,
          callerDeviceId,
          workspaceId,
          machineId,
          sessionId,
          ownerSessionId,
          authGeneration,
          requestId,
          method,
          replyTo,
          expiresAt,
          intentDigest,
        ];
        if (message.some((x) => String(x).includes('\0'))) invalid();
        popSignature = base64(
          ed25519.sign(encode(message.join('\0')), secretKey),
        );
        return {
          version: 1,
          kind,
          callerDeviceId,
          authGeneration,
          requestId,
          replyTo,
          expiresAt,
          intentDigest,
          grantToken,
          popSignature,
        };
      },
      async open(
        iv: Uint8Array<ArrayBuffer>,
        ciphertext: Uint8Array<ArrayBuffer>,
      ) {
        check();
        if (!popSignature || iv.length !== 12) invalid();
        const bytes = await crypto.subtle.decrypt(
          {
            name: 'AES-GCM',
            iv,
            additionalData: encode('lody.rpc.reply.v1\0' + popSignature),
          },
          replyKey,
          ciphertext,
        );
        check();
        const value = JSON.parse(
          new TextDecoder('utf-8', { fatal: true }).decode(bytes),
        );
        if (value?.status === 'error' && value.code === 'context_mismatch')
          scope.machines.delete(machineId);
        return value;
      },
    };
  }
  return { context, authorize };
}
export type PlainCodeCollab = ReturnType<typeof plainCodeCollab>;
