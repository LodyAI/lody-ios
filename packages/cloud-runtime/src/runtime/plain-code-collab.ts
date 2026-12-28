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
const capabilitiesSchema = z
  .object({
    codeCollabV3StreamsBrowse: z.literal(1).optional(),
    codeCollabV3StreamsFiles: z.literal(1).optional(),
    codeCollabV3StreamsDiffList: z.literal(1).optional(),
    codeCollabV3StreamsDiff: z.literal(1).optional(),
  })
  .transform((caps): Record<string, number> => {
    const files = caps.codeCollabV3StreamsFiles === 1;
    const diff = caps.codeCollabV3StreamsDiff === 1;
    const browse = files || caps.codeCollabV3StreamsBrowse === 1;
    const diffList = diff || caps.codeCollabV3StreamsDiffList === 1;
    const resolved: Record<string, number> = {};
    if (browse) resolved.codeCollabV3StreamsBrowse = 1;
    if (diffList) resolved.codeCollabV3StreamsDiffList = 1;
    if (files) resolved.codeCollabV3StreamsFiles = 1;
    if (diff) resolved.codeCollabV3StreamsDiff = 1;
    return resolved;
  })
  .refine((caps) => Object.keys(caps).length > 0);
const contextSchema = z.object({
  hostInstance: z.string().regex(/^[0-9a-f]{32}$/),
  capabilityGeneration: z.number().int().positive(),
  capabilities: capabilitiesSchema,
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
function denied(): never {
  throw Object.assign(new Error('permission_denied'), {
    code: 'permission_denied',
  });
}
function parse(value: unknown, max = 8192): unknown {
  if (
    value &&
    typeof value === 'object' &&
    'status' in value &&
    (value.status === 401 || value.status === 403)
  )
    denied();
  if (typeof value !== 'string' || value.length > max) invalid();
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
  workspaceId: string;
  userId: string;
  admittedV3: Set<string>;
  directory?: {
    until: number;
    value: Promise<Map<string, Snapshot | undefined>>;
  };
};
const directorySchema = z.object({
  machines: z.array(
    z.object({
      machineId: z.string().min(1),
      context: contextSchema.nullish(),
    }),
  ),
});
async function directory(
  broker: RuntimeContext['broker'],
  workspaceId: string,
) {
  const input = await broker('rpcContext', { intent: { workspaceId } });
  const result = directorySchema.safeParse(parse(input, 262_144));
  if (!result.success) invalid();
  const machines = new Map<string, Snapshot | undefined>();
  for (const item of result.data.machines) {
    if (machines.has(item.machineId)) invalid();
    machines.set(item.machineId, item.context ?? undefined);
  }
  return machines;
}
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
  const current = scopes.get(state);
  const scope: Scope =
    current?.workspaceId === workspaceId && current.userId === userId
      ? current
      : { workspaceId, userId, admittedV3: new Set() };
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
    let cached = scope.directory;
    if (!cached || cached.until <= Date.now()) {
      const value = directory(broker, workspaceId).catch((error: unknown) => {
        if (scope.directory === cached) scope.directory = undefined;
        if (error instanceof Error && error.message === 'permission_denied')
          throw error;
        return invalid();
      });
      cached = { until: Date.now() + 120_000, value };
      scope.directory = cached;
    }
    const machines = await cached.value;
    check();
    // Reject machines absent from the authenticated workspace directory, and
    // never silently downgrade a machine previously admitted to v3 reads.
    if (!machines.has(machineId)) denied();
    const snapshot = machines.get(machineId);
    if (snapshot) {
      scope.admittedV3.add(machineId);
      return snapshot;
    }
    if (scope.admittedV3.has(machineId)) denied();
    return undefined;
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
    const signedDirectory = scope.directory;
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
        if (
          value?.status === 'error' &&
          value.code === 'context_mismatch' &&
          scope.directory === signedDirectory
        )
          scope.directory = undefined;
        return value;
      },
    };
  }
  return { context, authorize };
}
export type PlainCodeCollab = ReturnType<typeof plainCodeCollab>;
