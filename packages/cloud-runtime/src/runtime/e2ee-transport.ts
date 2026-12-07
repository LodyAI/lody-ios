import { xchacha20poly1305 } from '@noble/ciphers/chacha.js';
import { expand, extract } from '@noble/hashes/hkdf.js';
import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import type {
  E2eeAttachmentBlobParams,
  E2eeAttachmentBlobResult,
  E2eeAttachmentManifest,
  E2eeCloudParams,
  E2eeCloudResult,
} from '../contract/e2ee.ts';
import type {
  RepoStorageParams,
  RepoStorageResult,
} from '../contract/repo-storage.ts';
import { ContractError } from './channel.ts';
import {
  base64ToBytes,
  bytesToBase64,
  hexToBytes,
  loadUpstreamE2ee,
  type E2eeSessionController,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';
import type { NativeRepoStorageCall } from './native-sqlite-repo-store.ts';

export type E2eeStreamKind =
  'meta' | 'workspace' | 'machine' | 'session' | 'roost';

const FRAME_MAGIC = new Uint8Array([0x4c, 0x44, 0x45, 0x32]); // "LDE2"
const FRAME_VERSION = 1;
const FRAME_HEADER_BYTES = 4 + 1 + 4 + 24; // magic + version + epoch(u32be) + nonce(24)
const FRAME_HKDF_SALT = new TextEncoder().encode('lody-e2ee-ios-frame-v1');

function deriveStreamKey(
  epochKey: Uint8Array,
  genesisHash: string,
  workspaceId: string,
  epoch: number,
  streamKind: E2eeStreamKind,
  streamId: string,
): Uint8Array {
  if (epochKey.byteLength !== 32) {
    throw new ContractError('e2ee_invalid_epoch_key', false);
  }
  const info = new TextEncoder().encode(
    JSON.stringify([
      'lody-e2ee-stream-v1',
      genesisHash,
      workspaceId,
      epoch,
      streamKind,
      streamId,
    ]),
  );
  const prk = extract(sha256, epochKey, FRAME_HKDF_SALT);
  try {
    return expand(sha256, prk, info, 32);
  } finally {
    prk.fill(0);
  }
}

function buildFrameAad(
  version: number,
  genesisHash: string,
  workspaceId: string,
  epoch: number,
  streamKind: E2eeStreamKind,
  streamId: string,
): Uint8Array {
  return new TextEncoder().encode(
    JSON.stringify([
      'lody-e2ee-frame-aad-v1',
      version,
      genesisHash,
      workspaceId,
      epoch,
      streamKind,
      streamId,
    ]),
  );
}

/**
 * Seals one stream/storage payload with XChaCha20-Poly1305 under the active
 * workspace epoch key and authenticated AAD binding genesis, workspace, epoch,
 * stream kind, and stream ID.
 */
export function sealEncryptedFrame(
  session: E2eeSessionController,
  workspaceId: string,
  streamKind: E2eeStreamKind,
  streamId: string,
  plaintext: Uint8Array,
): Uint8Array {
  const material = session.requireUnlocked(workspaceId);
  const epoch = material.epoch;
  const epochKey = material.epochKeys.get(epoch);
  if (!epochKey) {
    session.haltWorkspace(
      workspaceId,
      'awaiting_keys',
      'missing_active_epoch_key',
    );
    throw new ContractError('e2ee_epoch_unavailable', false);
  }
  const subkey = deriveStreamKey(
    epochKey,
    material.genesisHash,
    workspaceId,
    epoch,
    streamKind,
    streamId,
  );
  try {
    const nonce = crypto.getRandomValues(new Uint8Array(24));
    const aad = buildFrameAad(
      FRAME_VERSION,
      material.genesisHash,
      workspaceId,
      epoch,
      streamKind,
      streamId,
    );
    const ciphertext = xchacha20poly1305(subkey, nonce, aad).encrypt(plaintext);
    const out = new Uint8Array(FRAME_HEADER_BYTES + ciphertext.byteLength);
    out.set(FRAME_MAGIC, 0);
    out[4] = FRAME_VERSION;
    new DataView(out.buffer, out.byteOffset, out.byteLength).setUint32(
      5,
      epoch,
      false,
    );
    out.set(nonce, 9);
    out.set(ciphertext, FRAME_HEADER_BYTES);
    return out;
  } finally {
    subkey.fill(0);
  }
}

/**
 * Opens and authenticates an encrypted stream/storage frame. Fails closed on
 * unknown epoch, tampered ciphertext, wrong stream binding, or newer version
 * (triggering `upgrade_required` halt). Never falls back to plaintext.
 */
export function openEncryptedFrame(
  session: E2eeSessionController,
  workspaceId: string,
  streamKind: E2eeStreamKind,
  streamId: string,
  frame: Uint8Array,
): { epoch: number; plaintext: Uint8Array } {
  const material = session.requireUnlocked(workspaceId);
  if (
    frame.byteLength < FRAME_HEADER_BYTES + 16 ||
    frame[0] !== FRAME_MAGIC[0] ||
    frame[1] !== FRAME_MAGIC[1] ||
    frame[2] !== FRAME_MAGIC[2] ||
    frame[3] !== FRAME_MAGIC[3]
  ) {
    throw new ContractError('e2ee_invalid_frame', false);
  }
  const version = frame[4]!;
  if (version > FRAME_VERSION) {
    session.haltWorkspace(
      workspaceId,
      'upgrade_required',
      'frame_version_unsupported',
    );
    throw new ContractError('e2ee_upgrade_required', false);
  }
  if (version !== FRAME_VERSION) {
    throw new ContractError('e2ee_invalid_frame', false);
  }
  const epoch = new DataView(
    frame.buffer,
    frame.byteOffset,
    frame.byteLength,
  ).getUint32(5, false);
  const epochKey = material.epochKeys.get(epoch);
  if (!epochKey) {
    throw new ContractError('e2ee_epoch_unavailable', false);
  }
  const nonce = frame.subarray(9, FRAME_HEADER_BYTES);
  const ciphertext = frame.subarray(FRAME_HEADER_BYTES);
  const subkey = deriveStreamKey(
    epochKey,
    material.genesisHash,
    workspaceId,
    epoch,
    streamKind,
    streamId,
  );
  try {
    const aad = buildFrameAad(
      version,
      material.genesisHash,
      workspaceId,
      epoch,
      streamKind,
      streamId,
    );
    const plaintext = xchacha20poly1305(subkey, nonce, aad).decrypt(ciphertext);
    return { epoch, plaintext };
  } catch {
    throw new ContractError('e2ee_decrypt_failed', false);
  } finally {
    subkey.fill(0);
  }
}

function classifyRepoStream(
  kind: 'meta' | 'flock' | 'doc',
  id?: string,
): { streamKind: E2eeStreamKind; streamId: string } {
  if (kind === 'meta') return { streamKind: 'meta', streamId: 'meta' };
  if (kind === 'flock') {
    const docId = id ?? 'workspace';
    if (docId.includes(':mf:'))
      return { streamKind: 'machine', streamId: docId };
    return { streamKind: 'workspace', streamId: docId };
  }
  const docId = id ?? 'session';
  if (docId.includes(':sh:')) return { streamKind: 'roost', streamId: docId };
  return { streamKind: 'session', streamId: docId };
}

/**
 * Wraps the native SQLite `repoStorage` host call so encrypted workspaces ONLY
 * persist ciphertext frames to `RepoSqliteStore` and decrypt exclusively in
 * runtime memory.
 */
export function createCiphertextRepoStorageCall(
  session: E2eeSessionController,
  workspaceId: string,
  inner: NativeRepoStorageCall,
): NativeRepoStorageCall {
  const sealB64 = (
    kind: 'meta' | 'flock' | 'doc',
    id: string | undefined,
    plaintextB64: string,
  ): string => {
    const { streamKind, streamId } = classifyRepoStream(kind, id);
    const sealed = sealEncryptedFrame(
      session,
      workspaceId,
      streamKind,
      streamId,
      base64ToBytes(plaintextB64),
    );
    return bytesToBase64(sealed);
  };

  const openB64 = (
    kind: 'meta' | 'flock' | 'doc',
    id: string | undefined,
    ciphertextB64: string,
  ): string => {
    const { streamKind, streamId } = classifyRepoStream(kind, id);
    const { plaintext } = openEncryptedFrame(
      session,
      workspaceId,
      streamKind,
      streamId,
      base64ToBytes(ciphertextB64),
    );
    return bytesToBase64(plaintext);
  };

  return async (params: RepoStorageParams): Promise<RepoStorageResult> => {
    switch (params.operation) {
      case 'saveDocSnapshot':
        return inner({
          ...params,
          snapshot: sealB64('doc', params.docId, params.snapshot),
        });
      case 'compactFlock':
        return inner({
          ...params,
          snapshot: sealB64(
            params.flockDocId ? 'flock' : 'meta',
            params.flockDocId,
            params.snapshot,
          ),
        });
      case 'saveMany':
        return inner({
          ...params,
          payloads: params.payloads.map((item) => {
            switch (item.type) {
              case 'doc-snapshot':
              case 'doc-update':
                return { ...item, data: sealB64('doc', item.docId, item.data) };
              case 'flock-doc-snapshot':
              case 'flock-doc-update':
                return {
                  ...item,
                  data: sealB64('flock', item.flockDocId, item.data),
                };
              case 'meta-snapshot':
              case 'meta-update':
                return { ...item, data: sealB64('meta', undefined, item.data) };
            }
          }),
        });
      case 'loadDoc': {
        const result = await inner(params);
        return {
          ...result,
          snapshot: result.snapshot
            ? openB64('doc', params.docId, result.snapshot)
            : undefined,
          updates: result.updates?.map((row) => ({
            ...row,
            data: openB64('doc', params.docId, row.data),
          })),
        };
      }
      case 'captureReplica': {
        const result = await inner(params);
        const kind = params.flockDocId ? 'flock' : 'meta';
        return {
          ...result,
          snapshot: result.snapshot
            ? openB64(kind, params.flockDocId, result.snapshot)
            : undefined,
          updates: result.updates?.map((row) => ({
            ...row,
            data: openB64(kind, params.flockDocId, row.data),
          })),
        };
      }
      default:
        return inner(params);
    }
  };
}

/**
 * Reads an encrypted checkpoint snapshot manifest or chunk through the
 * allowlisted native `e2eeCloud` snapshot transport, enforcing fail-closed
 * halt on revocation or unsupported protocol version.
 */
export async function readEncryptedSnapshot(
  session: E2eeSessionController,
  cloud: (params: E2eeCloudParams) => Promise<E2eeCloudResult>,
  args: {
    workspaceId: string;
    stateDigest: string;
    target: 'manifest' | 'chunk';
    chunkIndex?: number;
    credential?: string;
  },
): Promise<Uint8Array> {
  const reply = await cloud({
    transport: 'snapshot',
    workspaceId: args.workspaceId,
    stateDigest: args.stateDigest,
    target: args.target,
    ...(args.chunkIndex !== undefined ? { chunkIndex: args.chunkIndex } : {}),
    ...(args.credential ? { credential: args.credential } : {}),
  });
  if (!reply.ok || !reply.bodyBase64) {
    session.observeWorkspaceError(args.workspaceId, reply.errorCode);
    throw new ContractError(
      reply.errorCode ?? 'e2ee_snapshot_unavailable',
      true,
    );
  }
  if (
    reply.contentEncoding &&
    reply.contentEncoding.toLowerCase() !== 'identity'
  ) {
    throw new ContractError('e2ee_snapshot_encoded', false);
  }
  const bytes = base64ToBytes(reply.bodyBase64);
  if (
    reply.contentLength !== undefined &&
    bytes.byteLength !== reply.contentLength
  ) {
    throw new ContractError('e2ee_snapshot_truncated', true);
  }
  return bytes;
}

export interface ExecutionIntentInput {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly scope: string;
  readonly messageId: string;
  readonly contentDigest: string;
  readonly kind?: 1 | 2 | 3;
}

/**
 * Signs an E2EE 0.21 execution intent v2 record (canonical 227-char base64url)
 * using the active unlocked workspace's device signing key.
 */
export async function signWorkspaceExecutionIntent(
  session: E2eeSessionController,
  input: ExecutionIntentInput,
): Promise<string> {
  const material = session.requireUnlocked(input.workspaceId);
  return signExecutionIntentWithMaterial(material, input);
}

export async function signExecutionIntentWithMaterial(
  material: WorkspaceKeyMaterial,
  input: ExecutionIntentInput,
): Promise<string> {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol, e2eeExecutionIntent } = upstream;
  const kind = input.kind ?? e2eeExecutionIntent.E2EE_INTENT_KIND.memberInput;
  const genesisBytes = hexToBytes(material.genesisHash);
  const ledgerHeadBytes = hexToBytes(material.ledgerHead);
  const contentDigestBytes = hexToBytes(input.contentDigest);
  const deviceIdBytes = hexToBytes(material.deviceId);
  if (
    genesisBytes.length !== 32 ||
    ledgerHeadBytes.length !== 32 ||
    contentDigestBytes.length !== 32 ||
    deviceIdBytes.length !== 32
  ) {
    throw new ContractError('e2ee_invalid_intent_context', false);
  }
  const genesisVal = e2eeProtocol.Bytes.genesisHash(genesisBytes);
  const ledgerHeadVal = e2eeProtocol.Bytes.recordHash(ledgerHeadBytes);
  if (genesisVal._tag !== 'Success' || ledgerHeadVal._tag !== 'Success') {
    throw new ContractError('e2ee_invalid_intent_context', false);
  }
  const keySetResult = e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.signingSeed,
    encryptionSeed: material.signingSeed,
    transportSeed: material.signingSeed,
  });
  if (keySetResult._tag !== 'Success' || !keySetResult.success?.bundle) {
    throw new ContractError('e2ee_signing_key_invalid', false);
  }
  const bundle = keySetResult.success.bundle;
  const signature: Uint8Array = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.signingSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        return yield* e2eeProtocol.signExecutionIntent({
          kind,
          genesis: genesisVal.success,
          workspaceId: input.workspaceId,
          targetMachineId: input.targetMachineId,
          scope: input.scope,
          messageId: input.messageId,
          contentDigest: contentDigestBytes,
          ledgerPosition: material.ledgerPosition,
          ledgerHead: ledgerHeadVal.success,
          signer,
        });
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  );
  return e2eeExecutionIntent.encodeE2eeIntentRecord({
    kind,
    signerDeviceId: deviceIdBytes,
    ledgerPosition: material.ledgerPosition,
    ledgerHead: ledgerHeadBytes,
    signature,
  });
}

/**
 * Verifies a canonical 227-char base64url E2EE execution intent v2 record
 * against a device's ECDSA-P384 signing public key.
 */
export async function verifyWorkspaceExecutionIntent(
  encodedRecord: string,
  expected: {
    genesisHash: string;
    workspaceId: string;
    targetMachineId: string;
    scope: string;
    messageId: string;
    contentDigest: string;
    signingPublicKey: Uint8Array;
  },
): Promise<boolean> {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol, e2eeExecutionIntent } = upstream;
  const decoded = e2eeExecutionIntent.decodeE2eeIntentRecord(encodedRecord);
  if (!decoded) return false;
  const genesisVal = e2eeProtocol.Bytes.genesisHash(
    hexToBytes(expected.genesisHash),
  );
  const ledgerHeadVal = e2eeProtocol.Bytes.recordHash(decoded.ledgerHead);
  if (genesisVal._tag !== 'Success' || ledgerHeadVal._tag !== 'Success') {
    return false;
  }
  const result = e2eeProtocol.verifyExecutionIntent(
    {
      kind: decoded.kind,
      genesis: genesisVal.success,
      workspaceId: expected.workspaceId,
      targetMachineId: expected.targetMachineId,
      scope: expected.scope,
      messageId: expected.messageId,
      contentDigest: hexToBytes(expected.contentDigest),
      ledgerPosition: decoded.ledgerPosition,
      ledgerHead: ledgerHeadVal.success,
    },
    expected.signingPublicKey,
    decoded.signature,
  );
  return result._tag === 'Success' && result.success !== false;
}

/**
 * Validates and uploads an encrypted attachment via the native streaming
 * `e2eeAttachmentBlob` host call (4 MiB AES-GCM chunks in Swift CryptoKit,
 * never passing large payloads through the 12 MiB WebView envelope).
 */
export async function uploadEncryptedAttachmentViaHost(
  session: E2eeSessionController,
  transfer: (
    params: E2eeAttachmentBlobParams,
  ) => Promise<E2eeAttachmentBlobResult>,
  args: {
    workspaceId: string;
    sessionId: string;
    localUri: string;
    kind: 'image' | 'file';
    fileName: string;
    mimeType: string;
    attachmentToken?: string;
  },
): Promise<{ manifest: E2eeAttachmentManifest; sha256: string }> {
  session.requireUnlocked(args.workspaceId);
  const upstream = await loadUpstreamE2ee();
  const reply = await transfer({
    operation: 'upload',
    workspaceId: args.workspaceId,
    sessionId: args.sessionId,
    localUri: args.localUri,
    kind: args.kind,
    fileName: args.fileName,
    mimeType: args.mimeType,
    ...(args.attachmentToken ? { attachmentToken: args.attachmentToken } : {}),
  });
  if (!reply.manifest || !reply.sha256) {
    throw new ContractError('e2ee_attachment_upload_failed', true);
  }
  const validated =
    upstream.encryptedAttachment.EncryptedAttachmentSchema.parse(
      reply.manifest,
    ) as E2eeAttachmentManifest;
  upstream.encryptedAttachment.assertEncryptedAttachmentReference(
    args.kind,
    validated.parts[0],
    validated,
  );
  return { manifest: validated, sha256: reply.sha256 };
}

/**
 * Validates an encrypted attachment manifest and downloads/decrypts it to a
 * local file via the native streaming `e2eeAttachmentBlob` host call.
 */
export async function downloadEncryptedAttachmentViaHost(
  session: E2eeSessionController,
  transfer: (
    params: E2eeAttachmentBlobParams,
  ) => Promise<E2eeAttachmentBlobResult>,
  args: {
    workspaceId: string;
    sessionId: string;
    kind: 'image' | 'file';
    objectId: string;
    manifest: unknown;
    attachmentToken?: string;
  },
): Promise<{ localUri: string; manifest: E2eeAttachmentManifest }> {
  session.requireUnlocked(args.workspaceId);
  const upstream = await loadUpstreamE2ee();
  const validated =
    upstream.encryptedAttachment.assertEncryptedAttachmentReference(
      args.kind,
      args.objectId,
      args.manifest,
    ) as E2eeAttachmentManifest;
  const reply = await transfer({
    operation: 'download',
    workspaceId: args.workspaceId,
    sessionId: args.sessionId,
    manifest: validated,
    ...(args.attachmentToken ? { attachmentToken: args.attachmentToken } : {}),
  });
  if (!reply.localUri) {
    throw new ContractError('e2ee_attachment_download_failed', true);
  }
  return { localUri: reply.localUri, manifest: validated };
}

/** Strips secret attachment encryption manifests from any detached plaintext output. */
export async function stripAttachmentSecrets(value: unknown): Promise<void> {
  const upstream = await loadUpstreamE2ee();
  upstream.encryptedAttachment.stripEncryptedAttachmentMetadata(value);
}
