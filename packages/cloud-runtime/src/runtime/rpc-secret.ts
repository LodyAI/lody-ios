import { Result } from 'effect';

export type RpcSecretPublicKey = {
  type: 'rpc-secret-public-key-v2';
  algorithm: 'XWING-HPKE-CHACHA20POLY1305';
  keyId: string;
  publicKey: string;
};
export type RpcSecretEnvelope = {
  type: 'rpc-secret-envelope-v2';
  algorithm: 'XWING-HPKE-CHACHA20POLY1305';
  keyId: string;
  sealed: string;
};
export type RpcSecretRecipient = {
  key: RpcSecretPublicKey;
  decrypt: (env: Record<string, any>, ctx: string) => Promise<string>;
  dispose: () => void;
};

const ALGORITHM = 'XWING-HPKE-CHACHA20POLY1305';
const INFO = new TextEncoder().encode('lody-machine-rpc-secret/v2\0');
const aad = (keyId: string, ctx: string) =>
  new TextEncoder().encode(`rpc-secret-envelope-v2\0${keyId}\0${ctx}`);

const toB64 = (b: Uint8Array) => {
  let s = '';
  for (let i = 0; i < b.length; i += 0x8000)
    s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};
const fromB64 = (s: string) => {
  const b = s.replace(/-/g, '+').replace(/_/g, '/');
  return Uint8Array.from(
    atob(b.padEnd(Math.ceil(b.length / 4) * 4, '=')),
    (c) => c.charCodeAt(0),
  );
};

// The X-Wing WebAssembly lives in the lazily imported vendored E2EE bundle, so
// callers load it only when a secret is actually sealed or opened.
type Box = Awaited<typeof import('./upstream-e2ee.js')>['e2eeProtocol'];
let boxModule: Promise<Box> | undefined;
const loadBox = () =>
  (boxModule ??= import('./upstream-e2ee.js')
    .then((m) => m.e2eeProtocol)
    .catch((error: unknown) => {
      boxModule = undefined;
      throw error;
    }));

/** Request-scoped recipient: X-Wing public key for the machine, seed kept in memory only. */
export async function createRpcSecretRecipient(): Promise<RpcSecretRecipient> {
  const box = await loadBox();
  const generated = box.generateXWingSealedBoxKey();
  if (Result.isFailure(generated)) throw new Error('rpc_secret_unavailable');
  const seed = generated.success.seed;
  let disposed = false;
  const key: RpcSecretPublicKey = {
    type: 'rpc-secret-public-key-v2',
    algorithm: ALGORITHM,
    keyId: toB64(crypto.getRandomValues(new Uint8Array(16))),
    publicKey: toB64(generated.success.publicKey),
  };
  return {
    key,
    async decrypt(env, ctx) {
      if (disposed) throw new Error('rpc_secret_disposed');
      if (
        env.type !== 'rpc-secret-envelope-v2' ||
        env.algorithm !== ALGORITHM ||
        env.keyId !== key.keyId ||
        typeof env.sealed !== 'string'
      )
        throw new Error('key_mismatch');
      const opened = box.openXWingSealedBox(
        seed,
        INFO,
        aad(key.keyId, ctx),
        fromB64(env.sealed),
      );
      if (Result.isFailure(opened)) throw new Error('rpc_secret_open_failed');
      try {
        return new TextDecoder('utf-8', { fatal: true }).decode(opened.success);
      } finally {
        opened.success.fill(0);
      }
    },
    dispose() {
      disposed = true;
      seed.fill(0);
    },
  };
}

/** Runs `work` with an ephemeral request-scoped X-Wing recipient and always zeroes its seed on exit. */
export async function withRpcSecretRecipient<T>(
  work: (recipient: RpcSecretRecipient) => Promise<T>,
  create: () => Promise<RpcSecretRecipient> = createRpcSecretRecipient,
): Promise<T> {
  const recipient = await create();
  try {
    return await work(recipient);
  } finally {
    recipient.dispose();
  }
}

/** Seals to a machine-issued v2 key; any other key shape is refused. */
export async function sealRpcSecret(
  keyValue: unknown,
  plaintext: string,
  ctx: string,
): Promise<RpcSecretEnvelope> {
  const k = (keyValue ?? {}) as Record<string, unknown>;
  if (
    k.type !== 'rpc-secret-public-key-v2' ||
    k.algorithm !== ALGORITHM ||
    typeof k.keyId !== 'string' ||
    !/^[A-Za-z0-9_-]{1,128}$/.test(k.keyId) ||
    typeof k.publicKey !== 'string' ||
    k.publicKey.length !== 1622 ||
    !/^[A-Za-z0-9_-]+$/.test(k.publicKey)
  )
    throw new Error('provider_auth_key_missing');
  const box = await loadBox();
  const bytes = new TextEncoder().encode(plaintext);
  const sealed = box.sealXWingSealedBox(
    fromB64(k.publicKey),
    INFO,
    aad(k.keyId, ctx),
    bytes,
  );
  bytes.fill(0);
  if (Result.isFailure(sealed)) throw new Error('rpc_secret_seal_failed');
  return {
    type: 'rpc-secret-envelope-v2',
    algorithm: ALGORITHM,
    keyId: k.keyId,
    sealed: toB64(sealed.success),
  };
}
