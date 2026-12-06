import type { LoroDoc } from 'loro-crdt/base64';
import type { RpcReply } from './machine-rpc';

export type PreviewTarget = {
  protocol: 'http' | 'https';
  host: string;
  port: number;
  path?: string;
};
type ControlArgs = {
  workspaceId: string;
  machineId: string;
  sessionId: string;
  userId: string;
  rpc: (method: string, params: object, timeoutMs: number) => Promise<RpcReply>;
  mintToken: (intent: object) => Promise<unknown>;
};
type ControlResult = {
  url?: string;
  expiresAt?: number;
  active?: boolean;
  error?: string;
  message?: string;
  status?: number;
};
type Recipient = {
  key: Record<string, unknown>;
  decrypt: (env: Record<string, any>, ctx: string) => Promise<string>;
};

const LOOPBACK = new Set(['localhost', '127.0.0.1', '::1', '[::1]']);
const TUNNEL = /^[a-z0-9]+(?:-[a-z0-9]+)*\.trycloudflare\.com$/;
const ECDH = { name: 'ECDH', namedCurve: 'P-256' } as const;
const nonces = new Map<string, string>();
const inFlight = new Map<string, Promise<string | undefined>>();
let publicOnlyRecipient: Promise<Recipient> | undefined;

export const clearRuntimeNonceCache = () => (nonces.clear(), inFlight.clear());

function target(v: any): PreviewTarget | undefined {
  if (
    !v ||
    (v.protocol !== 'http' && v.protocol !== 'https') ||
    typeof v.host !== 'string' ||
    !LOOPBACK.has(v.host.trim().toLowerCase()) ||
    !Number.isInteger(v.port) ||
    v.port < 1 ||
    v.port > 65535
  )
    return undefined;
  const base = { protocol: v.protocol, host: v.host, port: v.port };
  if (v.path === undefined) return base;
  return typeof v.path === 'string' && v.path.startsWith('/')
    ? { ...base, path: v.path }
    : undefined;
}

export function previewTarget(doc: LoroDoc): PreviewTarget | undefined {
  const s = doc.getMap('preview').toJSON() as Record<string, any>;
  if (['reported', 'validating', 'available'].includes(s.candidate?.status))
    return target(s.candidate.target);
  if (['creating', 'active'].includes(s.connection?.status))
    return target(s.connection.target);
  return undefined;
}

export function previewSummary(doc: LoroDoc) {
  const t = previewTarget(doc);
  if (!t) return undefined;
  const st = (doc.getMap('preview').toJSON() as any).connection?.status;
  return {
    label: `${t.host}:${t.port}`,
    active: st === 'active' || st === 'creating',
  };
}

function parseTunnel(raw: unknown): URL | undefined {
  if (typeof raw !== 'string') return undefined;
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    return undefined;
  }
  if (
    u.protocol !== 'https:' ||
    u.username ||
    u.password ||
    u.port ||
    !TUNNEL.test(u.hostname) ||
    (u.searchParams.has('__lody_preview_token') &&
      !u.searchParams.get('__lody_preview_token'))
  )
    return undefined;
  return u;
}

export function viewerUrl(publicUrl: unknown, path = '/'): string | undefined {
  const gw = parseTunnel(publicUrl);
  if (!gw) return undefined;
  const out = new URL(path, gw.origin);
  if (out.origin !== gw.origin) return undefined;
  gw.searchParams.forEach((v, k) => out.searchParams.set(k, v));
  return out.href;
}

const pos = (v: unknown): v is number =>
  typeof v === 'number' && Number.isFinite(v) && v > 0;
const expiresAt = (r: Record<string, any>) => {
  if (pos(r.expiresAt)) return r.expiresAt;
  const ts = r.connection?.updatedAt;
  return (pos(ts) ? ts : Date.now()) + 3_600_000;
};

const toB64 = (b: Uint8Array) =>
  btoa(String.fromCharCode(...b))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
const fromB64 = (s: string) => {
  const b = s.replace(/-/g, '+').replace(/_/g, '/');
  return Uint8Array.from(
    atob(b.padEnd(Math.ceil(b.length / 4) * 4, '=')),
    (c) => c.charCodeAt(0),
  );
};

async function responseRecipient(): Promise<Recipient> {
  const sub = crypto.subtle;
  const pair = await sub.generateKey(ECDH, false, ['deriveKey']);
  const { x, y } = await sub.exportKey('jwk', pair.publicKey);
  const keyId = toB64(crypto.getRandomValues(new Uint8Array(16)));
  const key = {
    type: 'rpc-secret-public-key-v1',
    algorithm: 'ECDH-P256-AES-256-GCM',
    keyId,
    publicKey: { kty: 'EC', crv: 'P-256', x, y },
  };
  const decrypt = async (env: Record<string, any>, ctx: string) => {
    if (env.keyId !== keyId) throw new Error('key_mismatch');
    const epk = { kty: 'EC', crv: 'P-256', ...env.ephemeralPublicKey };
    const pub = await sub.importKey('jwk', epk, ECDH, false, []);
    const aes = await sub.deriveKey(
      { name: 'ECDH', public: pub },
      pair.privateKey,
      { name: 'AES-GCM', length: 256 },
      false,
      ['decrypt'],
    );
    const aad = new TextEncoder().encode(
      `lody-machine-rpc-secret-v1\0${keyId}\0${ctx}`,
    );
    const pt = await sub.decrypt(
      { name: 'AES-GCM', iv: fromB64(env.iv), additionalData: aad },
      aes,
      fromB64(env.ciphertext),
    );
    return new TextDecoder().decode(pt);
  };
  return { key, decrypt };
}

function getNonce(args: ControlArgs, force: boolean) {
  const k = `${args.workspaceId}:${args.machineId}`;
  if (!force) {
    const c = nonces.get(k);
    if (c) return Promise.resolve({ nonce: c, fromCache: true });
    const p = inFlight.get(k);
    if (p) return p.then((nonce) => ({ nonce, fromCache: false }));
  } else nonces.delete(k);
  const task = args
    .rpc('machine/preview-control', {}, 15_000)
    .then((r) => {
      const n = (r.result as Record<string, unknown> | undefined)?.runtimeNonce;
      if (typeof n !== 'string') return undefined;
      nonces.set(k, n);
      return n;
    })
    .catch(() => undefined)
    .finally(() => {
      if (inFlight.get(k) === task) inFlight.delete(k);
    });
  inFlight.set(k, task);
  return task.then((nonce) => ({ nonce, fromCache: false }));
}

async function signedRpc(
  args: ControlArgs,
  method: string,
  operation: object,
  extra: Record<string, unknown>,
  timeoutMs: number,
  nonceHint?: Promise<{ nonce: string | undefined; fromCache: boolean }>,
): Promise<
  { result: Record<string, any>; requestId: string } | { fail: ControlResult }
> {
  const run = async (force: boolean) => {
    const { nonce, fromCache } = await (!force && nonceHint
      ? nonceHint
      : getNonce(args, force));
    if (!nonce) return { fail: { error: 'unsupported' } as ControlResult };
    const requestId = crypto.randomUUID();
    const token = await args.mintToken({
      workspaceId: args.workspaceId,
      machineId: args.machineId,
      sessionId: args.sessionId,
      runtimeNonce: nonce,
      requestId,
      operation,
    });
    if (typeof token !== 'string') {
      const status = (token as { status?: number } | undefined)?.status;
      if (!status) return { fail: { error: 'unauthorized' } as ControlResult };
      return {
        fail: {
          error: status === 400 ? 'backend_rejected' : 'unauthorized',
          status,
        },
      };
    }
    const proof = { runtimeNonce: nonce, requestId, requestToken: token };
    const reply = await args.rpc(
      method,
      {
        sessionId: args.sessionId,
        requestedByUserId: args.userId,
        proof,
        ...extra,
      },
      timeoutMs,
    );
    const r = reply.result as Record<string, any> | undefined;
    if (r?.success === true) return { result: r, requestId };
    if (
      fromCache &&
      r?.success === false &&
      (r.message?.includes('Preview runtime changed') ||
        r.error?.includes('Preview runtime changed'))
    )
      return run(true);
    return {
      fail: {
        error: r?.error ?? reply.error?.code ?? 'failed',
        message: r?.message ?? reply.error?.message,
      },
    };
  };
  return run(false);
}

/** One signed device-preview lifecycle call; the viewer URL is decrypted only for this request. */
async function deviceControl(
  args: ControlArgs & { command: { action: string } },
  platform: 'ios-simulator' | 'android-emulator',
) {
  const method = `${platform}/control`;
  const needsSecret =
    args.command.action !== 'list' && args.command.action !== 'stop';
  const recTask = needsSecret
    ? responseRecipient()
    : (publicOnlyRecipient ??= responseRecipient());
  const nonceTask = getNonce(args, false);
  const rec = await recTask;
  const op = { action: platform, command: args.command, responseKey: rec.key };
  const sent = await signedRpc(
    args,
    method,
    op,
    { command: args.command, responseKey: rec.key },
    45_000,
    nonceTask,
  );
  if ('fail' in sent) return sent.fail;
  const r = sent.result;
  if (!r.preview) return r;
  const { viewerUrlEnvelope, ...preview } = r.preview;
  if (!viewerUrlEnvelope) return { ...r, preview };
  const ctx = JSON.stringify([
    method,
    args.workspaceId,
    args.machineId,
    args.sessionId,
    sent.requestId,
  ]);
  const url = parseTunnel(await rec.decrypt(viewerUrlEnvelope, ctx));
  if (!url) throw new Error('invalid_viewer_url');
  return { ...r, preview: { ...preview, viewerUrl: url.href } };
}

export const iosSimulatorControl = (
  args: ControlArgs & { command: { action: string } },
) => deviceControl(args, 'ios-simulator');
export const androidEmulatorControl = (
  args: ControlArgs & { command: { action: string } },
) => deviceControl(args, 'android-emulator');

export async function createPreview(
  args: ControlArgs & { target: PreviewTarget; restart?: boolean },
): Promise<ControlResult> {
  const restart = args.restart === true;
  const approval = {
    source: 'browser_address',
    targetClass: 'loopback',
    target: args.target,
    confirmedByUserId: args.userId,
    confirmedAt: Date.now(),
  };
  const extra = restart
    ? { target: args.target, approval, restart: true }
    : { target: args.target, approval };
  const sent = await signedRpc(
    args,
    'session/preview-create',
    { action: 'create', target: args.target, restart },
    extra,
    290_000,
  );
  if ('fail' in sent) return sent.fail;
  const url = viewerUrl(sent.result.connection?.publicUrl, args.target.path);
  return url
    ? { url, expiresAt: expiresAt(sent.result), active: true }
    : { error: sent.result.error ?? 'failed', message: sent.result.message };
}

export async function statusPreview(
  args: ControlArgs & { target?: PreviewTarget },
): Promise<ControlResult> {
  const sent = await signedRpc(
    args,
    'session/preview-status',
    { action: 'status' },
    {},
    20_000,
  );
  if ('fail' in sent) return sent.fail;
  const conn = sent.result.connection;
  if (conn?.status === 'active') {
    const p = conn.target?.path;
    const fallback = typeof p === 'string' && p.startsWith('/') ? p : '/';
    const url = viewerUrl(conn.publicUrl, args.target?.path ?? fallback);
    if (url) return { url, expiresAt: expiresAt(sent.result), active: true };
  }
  return { active: false };
}

export async function revokePreview(
  args: ControlArgs & { stopProcess?: boolean },
): Promise<ControlResult> {
  const stop = args.stopProcess === true;
  const op = stop
    ? { action: 'revoke', stopProcess: true }
    : { action: 'revoke' };
  const sent = await signedRpc(
    args,
    'session/preview-revoke',
    op,
    stop ? { stopProcess: true } : {},
    35_000,
  );
  return 'fail' in sent ? sent.fail : {};
}
