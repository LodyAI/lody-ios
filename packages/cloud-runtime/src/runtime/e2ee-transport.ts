import type {
  AppendCasInput,
  AppendInput,
  PutSnapshotInput,
  ReadInput,
  ReadOnceInput,
  StreamRequestOptions,
  StreamsClient,
} from '@loro-dev/streams-client';
import type {
  PayloadProtectionKind,
  PayloadProtectionOpenInput,
  PayloadProtectionProvider,
  PayloadProtectionSealInput,
  PayloadProtectionSealResult,
} from '@loro-dev/streams-crdt';
import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import type {
  StreamsRoomIdentity,
  StreamsRoomPayloadProtectionResolver,
} from 'loro-repo/transport/streams';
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
import { decodeFrames, encodeFrame } from '../frames.ts';
import {
  getTodayDocId,
  parseTodayDate,
} from '../protocol/lody-shared/today-types.ts';
import { ContractError } from './channel.ts';
import {
  assertDistinctDeviceSeeds,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';
import { base64ToBytes, bytesToBase64 } from './repo-storage-base64.ts';
import type { NativeRepoStorageCall } from './native-sqlite-repo-store.ts';
import { getLoroSessionHistoryStreamId } from './upstream-roost.js';

export type E2eeDocumentPurpose =
  | 'doc-update'
  | 'doc-snapshot'
  | 'flock-update'
  | 'flock-snapshot'
  | 'roost-update';

export type E2eeStreamsModel = 'loro' | 'flock' | 'roost';

const STREAMS_MAX_OVERHEAD_BYTES = 4096;
const GENESIS_HASH_PATTERN = /^[0-9a-f]{64}$/;
const LSCE_MAGIC = new Uint8Array([0x4c, 0x53, 0x43, 0x45]); // "LSCE"
const LSCE_VERSION = 2;
const LSCE_UPDATE_BATCH_KIND = 1;
const LSCE_SNAPSHOT_KIND = 2;
const LSCE_PREFIX_BYTES = 10;
const LSCE_MAX_HEADER_BYTES = 512;
const LSCE_PROVIDER_AAD_DOMAIN = new TextEncoder().encode(
  'loro-streams-crdt-payload-protection/v2\0',
);
const STREAMS_ROOM_AAD_DOMAIN = new TextEncoder().encode(
  'loro-repo/streams-room-aad',
);
const STREAMS_ROOM_AAD_VERSION = new Uint8Array([1]);

/**
 * Pure-JS mirror of `loro-repo/transport/streams`'s `encodeStreamsRoomAdditionalData`
 * (kept free of value imports from `loro-repo/transport/streams` so browser bundles
 * that do not alias `@loro-dev/flock-wasm` never pull in the bundler `.wasm` entry).
 */
export function encodeStreamsRoomAdditionalData(
  namespace: string,
  room: StreamsRoomIdentity,
  envelopeAdditionalData: Uint8Array,
): Uint8Array {
  const encoder = new TextEncoder();
  const namespaceBytes = encoder.encode(namespace);
  let kind: number;
  let logicalId: Uint8Array;
  switch (room.kind) {
    case 'meta':
      kind = 0;
      logicalId = new Uint8Array();
      break;
    case 'doc':
      kind = 1;
      logicalId = encoder.encode(room.docId);
      break;
    case 'flock':
      kind = 2;
      logicalId = encoder.encode(room.flockDocId);
      break;
  }
  const fields = [
    STREAMS_ROOM_AAD_DOMAIN,
    STREAMS_ROOM_AAD_VERSION,
    namespaceBytes,
    new Uint8Array([kind]),
    logicalId,
    envelopeAdditionalData,
  ];
  let totalLength = 0;
  for (const field of fields) {
    if (field.byteLength > 0xffffffff) {
      throw new ContractError(
        'encrypt_failed',
        false,
        'Invalid Streams room payload-protection configuration',
      );
    }
    totalLength += 4 + field.byteLength;
  }
  const output = new Uint8Array(totalLength);
  const view = new DataView(output.buffer);
  let offset = 0;
  for (const field of fields) {
    view.setUint32(offset, field.byteLength, false);
    offset += 4;
    output.set(field, offset);
    offset += field.byteLength;
  }
  return output;
}

/**
 * Returns the canonical Lody E2EE payload-protection namespace bound into
 * `encodeStreamsRoomAdditionalData`: `lody-e2ee:<64-char-lowercase-hex-genesis>`.
 */
export function encryptedWorkspaceNamespace(genesisHash: string): string {
  if (!GENESIS_HASH_PATTERN.test(genesisHash)) {
    throw new ContractError(
      'e2ee_invalid_genesis',
      false,
      'Encrypted workspace namespace requires a 64-char lowercase hex genesis hash',
    );
  }
  return `lody-e2ee:${genesisHash}`;
}

/**
 * Maps a workspace-scoped Streams ID to its canonical `loro-repo`
 * `StreamsRoomIdentity`. Fails closed on any unrecognized stream ID.
 */
export function streamIdToStreamsRoomIdentity(
  workspaceId: string,
  streamId: string,
): StreamsRoomIdentity {
  if (!workspaceId || !streamId) {
    throw new ContractError('e2ee_unmapped_stream', false);
  }
  if (streamId === `${workspaceId}:meta`) {
    return { kind: 'meta' };
  }
  const sessionPrefix = `${workspaceId}:s:`;
  if (streamId.startsWith(sessionPrefix)) {
    const id = streamId.slice(sessionPrefix.length);
    if (!id) throw new ContractError('e2ee_unmapped_stream', false);
    return { kind: 'doc', docId: `session-${id}` };
  }
  const todayPrefix = `${workspaceId}:td:`;
  if (streamId.startsWith(todayPrefix)) {
    const rest = streamId.slice(todayPrefix.length);
    const dateLength = 10;
    if (rest.length >= dateLength + 2 && rest.at(-dateLength - 1) === ':') {
      const parsedDate = parseTodayDate(rest.slice(-dateLength));
      const encodedUser = rest.slice(0, -dateLength - 1);
      if (parsedDate && encodedUser) {
        let userId = '';
        try {
          userId = decodeURIComponent(encodedUser);
        } catch {
          userId = '';
        }
        if (userId) {
          return { kind: 'doc', docId: getTodayDocId(userId, parsedDate) };
        }
      }
    }
    throw new ContractError('e2ee_unmapped_stream', false);
  }
  const schedulePrefix = `${workspaceId}:schedule:`;
  if (streamId.startsWith(schedulePrefix)) {
    const id = streamId.slice(schedulePrefix.length);
    if (!id) throw new ContractError('e2ee_unmapped_stream', false);
    return { kind: 'doc', docId: `schedule-${id}` };
  }
  if (
    streamId === `${workspaceId}:wf:workspace` ||
    streamId === `${workspaceId}:sr` ||
    streamId === `${workspaceId}:shortcut-index` ||
    streamId === `${workspaceId}:dn` ||
    (streamId.startsWith(`${workspaceId}:mf:`) &&
      streamId.length > `${workspaceId}:mf:`.length) ||
    (streamId.startsWith(`${workspaceId}:cc:`) &&
      streamId.length > `${workspaceId}:cc:`.length)
  ) {
    return { kind: 'flock', flockDocId: streamId };
  }
  throw new ContractError(
    'e2ee_unmapped_stream',
    false,
    `Unmapped encrypted stream id: ${streamId}`,
  );
}

/**
 * Computes the canonical 64-char lowercase hex SHA-256 digest of a UTF-8 string
 * or byte buffer for E2EE 0.21 execution intent `contentDigest` binding.
 */
export function computeContentDigestHex(input: string | Uint8Array): string {
  const bytes =
    typeof input === 'string' ? new TextEncoder().encode(input) : input;
  return bytesToHex(sha256(bytes));
}

function resolveMaterialLedger(material: WorkspaceKeyMaterial): unknown {
  if (!material.verifiedLedger) {
    throw new ContractError('e2ee_ledger_unverified', false);
  }
  return material.verifiedLedger;
}

/** Public keys of unlocked material. Deriving them costs more than opening a frame. */
const keyBundles = new WeakMap<WorkspaceKeyMaterial, any>();

function deriveKeyBundleForMaterial(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
) {
  const known = keyBundles.get(material);
  if (known) return { bundle: known };
  assertDistinctDeviceSeeds(material.seeds);
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.seeds.signatureSeed,
    encryptionSeed: material.seeds.encryptionSeed,
    transportSeed: material.seeds.transportSeed,
  });
  if (keySet._tag !== 'Success' || !keySet.success?.bundle) {
    throw new ContractError('e2ee_signing_key_invalid', false);
  }
  keyBundles.set(material, keySet.success.bundle);
  return { bundle: keySet.success.bundle };
}

export function mapRoomToResource(
  _workspaceId: string,
  room: StreamsRoomIdentity,
): { resource: string; model: E2eeStreamsModel } {
  if (room.kind === 'meta') {
    return { resource: 'meta', model: 'flock' };
  }
  if (room.kind === 'flock') {
    return { resource: `flock:${room.flockDocId}`, model: 'flock' };
  }
  return { resource: `doc:${room.docId}`, model: 'loro' };
}

const TERMINAL_WORKSPACE_HALT_CODES = new Set([
  'e2ee_device_revoked',
  'e2ee_member_removed',
  'e2ee_member_revoked',
  'e2ee_credential_revoked',
  'e2ee_upgrade_required',
  'e2ee_workspace_locked',
  'e2ee_workspace_awaiting_approval',
  'e2ee_workspace_awaiting_keys',
  'e2ee_downgrade_refused',
  'e2ee_genesis_mismatch',
  'e2ee_invalid_genesis',
  'plaintext_forbidden',
  'wrong_payload_kind',
  'invalid_envelope',
]);

const NON_RETRYABLE_STREAM_CRYPTO_CODES = new Set([
  'unsupported-streams-context',
  'unsupported-streams-header',
  'unsupported-content-version',
  'unsupported-document-epoch',
  'invalid-streams-aad',
  'invalid-content-frame',
  'invalid-content-resource',
  'invalid-content-purpose',
  'content-too-large',
  'invalid-streams-model',
  'bad-content-signature',
  'content-authentication-failed',
  'commitment-mismatch',
  'content-context-mismatch',
  'content-scope-mismatch',
  'content-signer-mismatch',
  'invalid-signer-device',
  'invalid-content-additional-data',
  'invalid-content-nonce',
  'invalid-content-ciphertext',
  'invalid-snapshot-offset',
  'wrong_payload_kind',
  'plaintext_forbidden',
  'invalid_envelope',
]);

function extractErrorCode(error: unknown): string {
  if (error instanceof ContractError) {
    return error.code;
  }
  if (error && typeof error === 'object' && 'code' in error) {
    return String((error as { code?: unknown }).code ?? '');
  }
  return '';
}

function isNonRetryableStreamCryptoError(error: unknown): boolean {
  const code = extractErrorCode(error);
  return code.length > 0 && NON_RETRYABLE_STREAM_CRYPTO_CODES.has(code);
}

function isTerminalWorkspaceHaltError(
  error: unknown,
  session: E2eeSessionController,
  workspaceId: string,
): boolean {
  if (session.getStatus(workspaceId).state !== 'unlocked') {
    return true;
  }
  const code = extractErrorCode(error);
  return code.length > 0 && TERMINAL_WORKSPACE_HALT_CODES.has(code);
}

/**
 * Builds a `@loro-dev/streams-crdt` `PayloadProtectionProvider` backed directly
 * by upstream `@lody/e2ee-core`'s `makeStreamsUpdateBinding` (header 3 updates
 * and header 4 snapshots, byte-for-byte compatible with Desktop / Web / CLI).
 */
export function createStreamsBindingProvider(
  session: E2eeSessionController,
  workspaceId: string,
  target: {
    readonly resource: string;
    readonly model: E2eeStreamsModel;
    readonly writeEpoch?: number | 'current';
  },
): PayloadProtectionProvider {
  // Opening needs no signer, and deriving one costs most of an open. A catalog
  // replay opens thousands of frames, so only sealing creates it.
  const withBinding = async <T>(
    purpose: 'seal' | 'open',
    run: (binding: {
      seal: (
        input: PayloadProtectionSealInput,
      ) => Effect.Effect<PayloadProtectionSealResult, unknown>;
      open: (
        input: PayloadProtectionOpenInput,
      ) => Effect.Effect<Uint8Array, unknown>;
    }) => Effect.Effect<T, unknown>,
  ): Promise<T> => {
    const material = session.requireUnlocked(workspaceId);
    const verifiedLedger = resolveMaterialLedger(material);
    const upstream = await loadUpstreamE2ee();
    const bundle =
      purpose === 'seal'
        ? deriveKeyBundleForMaterial(upstream, material).bundle
        : undefined;
    const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
      hexToBytes(material.genesisHash),
    );
    if (genesisRes._tag !== 'Success') {
      throw new ContractError('e2ee_invalid_genesis', false);
    }
    return await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = bundle
            ? yield* upstream.e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: material.seeds.signatureSeed,
                encryptionPublicKey: bundle.encryptionPublicKey,
                transportPublicKey: bundle.transportPublicKey,
              })
            : undefined;
          const binding =
            yield* upstream.e2eeLoroStreams.makeStreamsUpdateBinding({
              genesis: genesisRes.success,
              resource: target.resource,
              model: target.model,
              writeEpoch: target.writeEpoch ?? 'current',
              signer,
              ledger: () => Effect.succeed(verifiedLedger),
              readEpochKey: (epoch: number) =>
                readFreshEpochKey(upstream, material, epoch),
            });
          return yield* run(binding);
        }),
      ) as Effect.Effect<T, unknown, never>,
    );
  };

  const maybeHaltUpgradeRequired = async (error: unknown): Promise<void> => {
    const upstream = await loadUpstreamE2ee();
    if (upstream.e2eeCore.upgradeHaltOf(error) !== undefined) {
      session.haltWorkspace(
        workspaceId,
        'upgrade_required',
        'content_frame_upgrade_required',
      );
      throw new ContractError('e2ee_upgrade_required', false);
    }
  };

  return {
    maxSealOverheadBytes: STREAMS_MAX_OVERHEAD_BYTES,
    seal: async (
      input: PayloadProtectionSealInput,
    ): Promise<PayloadProtectionSealResult> => {
      try {
        return await withBinding('seal', (binding) => binding.seal(input));
      } catch (error) {
        await maybeHaltUpgradeRequired(error);
        throw error;
      }
    },
    open: async (input: PayloadProtectionOpenInput): Promise<Uint8Array> => {
      try {
        return await withBinding('open', (binding) => binding.open(input));
      } catch (firstError) {
        await maybeHaltUpgradeRequired(firstError);
        if (
          isTerminalWorkspaceHaltError(firstError, session, workspaceId) ||
          isNonRetryableStreamCryptoError(firstError)
        ) {
          throw firstError;
        }
        try {
          await session.refreshWorkspaceLedger(workspaceId);
        } catch (refreshError) {
          const nextState = session.getStatus(workspaceId).state;
          if (nextState === 'upgrade_required') {
            throw new ContractError('e2ee_upgrade_required', false);
          }
          if (nextState === 'revoked') {
            throw new ContractError('e2ee_device_revoked', false);
          }
          if (nextState !== 'unlocked') {
            throw refreshError;
          }
          throw firstError;
        }
        try {
          return await withBinding('open', (binding) => binding.open(input));
        } catch (retryError) {
          await maybeHaltUpgradeRequired(retryError);
          throw retryError;
        }
      }
    },
  };
}

/**
 * Builds a `@loro-dev/streams-crdt` `PayloadProtectionProvider` scoped to an
 * encrypted Roost session history stream (`resource = "roost:<ws>:sh:<sid>"`,
 * `model = "roost"`, purpose 10). Hard-rejects snapshot contexts/headers.
 */
export function createRoostPayloadProtectionProvider(
  session: E2eeSessionController,
  workspaceId: string,
  sessionId: string,
): PayloadProtectionProvider {
  if (
    typeof sessionId !== 'string' ||
    sessionId.length === 0 ||
    sessionId.trim() !== sessionId
  ) {
    throw new ContractError(
      'invalid_roost_session_id',
      false,
      'Encrypted Roost sessionId must be a non-empty trimmed string',
    );
  }
  let streamId: string;
  try {
    streamId = getLoroSessionHistoryStreamId(workspaceId, sessionId);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new ContractError('invalid_roost_session_id', false, detail);
  }
  const inner = createStreamsBindingProvider(session, workspaceId, {
    resource: `roost:${streamId}`,
    model: 'roost',
  });
  return {
    maxSealOverheadBytes: inner.maxSealOverheadBytes,
    seal: async (
      input: PayloadProtectionSealInput,
    ): Promise<PayloadProtectionSealResult> => {
      if (input?.context?.kind === 'snapshot') {
        throw new ContractError(
          'wrong_payload_kind',
          false,
          'Roost streams reject snapshot payloads',
        );
      }
      return await inner.seal(input);
    },
    open: async (input: PayloadProtectionOpenInput): Promise<Uint8Array> => {
      if (
        input?.context?.kind === 'snapshot' ||
        (input?.header &&
          input.header.byteLength === 1 &&
          input.header[0] === 4)
      ) {
        throw new ContractError(
          'wrong_payload_kind',
          false,
          'Roost streams reject snapshot payloads',
        );
      }
      return await inner.open(input);
    },
  };
}

/**
 * Returns a `StreamsRoomPayloadProtectionResolver` for `StreamsTransportAdapter`
 * enforcing `readPolicy: 'encrypted-only'` and `writePolicy: 'encrypt'` on
 * every logical room (`meta`, `:wf:workspace`, `:mf:*`, `:s:<id>`, `:sh:`).
 */
export function createStreamsPayloadProtectionResolver(
  session: E2eeSessionController,
  workspaceId: string,
): StreamsRoomPayloadProtectionResolver {
  return (room: StreamsRoomIdentity) => {
    const target = mapRoomToResource(workspaceId, room);
    return {
      mode: 'protected',
      config: {
        provider: createStreamsBindingProvider(session, workspaceId, target),
        readPolicy: 'encrypted-only',
        writePolicy: 'encrypt',
      },
    };
  };
}

function concatLsceBytes(...parts: readonly Uint8Array[]): Uint8Array {
  let total = 0;
  for (const part of parts) total += part.byteLength;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.byteLength;
  }
  return out;
}

function encodeLsceItems(items: readonly Uint8Array[]): Uint8Array {
  let total = 0;
  for (const item of items) total += 4 + item.byteLength;
  const out = new Uint8Array(total);
  const view = new DataView(out.buffer, out.byteOffset, out.byteLength);
  let cursor = 0;
  for (const item of items) {
    view.setUint32(cursor, item.byteLength, false);
    cursor += 4;
    out.set(item, cursor);
    cursor += item.byteLength;
  }
  return out;
}

function decodeLsceItems(payload: Uint8Array): Uint8Array[] {
  const out: Uint8Array[] = [];
  const view = new DataView(
    payload.buffer,
    payload.byteOffset,
    payload.byteLength,
  );
  let cursor = 0;
  while (cursor < payload.byteLength) {
    if (cursor + 4 > payload.byteLength) {
      throw new ContractError(
        'invalid_envelope',
        false,
        'corrupted LSCE items payload: truncated length prefix',
      );
    }
    const len = view.getUint32(cursor, false);
    cursor += 4;
    if (cursor + len > payload.byteLength) {
      throw new ContractError(
        'invalid_envelope',
        false,
        'corrupted LSCE items payload: truncated item payload',
      );
    }
    out.push(payload.slice(cursor, cursor + len));
    cursor += len;
  }
  return out;
}

function isLsceEnvelope(payload: Uint8Array): boolean {
  return (
    payload.byteLength >= LSCE_MAGIC.byteLength &&
    payload[0] === LSCE_MAGIC[0] &&
    payload[1] === LSCE_MAGIC[1] &&
    payload[2] === LSCE_MAGIC[2] &&
    payload[3] === LSCE_MAGIC[3]
  );
}

function createLsceEnvelopeHeader(
  kind: PayloadProtectionKind,
  providerHeader: Uint8Array,
): Uint8Array {
  if (
    providerHeader.byteLength === 0 ||
    providerHeader.byteLength > LSCE_MAX_HEADER_BYTES
  ) {
    throw new ContractError(
      'encrypt_failed',
      false,
      `LSCE provider header must be 1..${LSCE_MAX_HEADER_BYTES} bytes`,
    );
  }
  const header = new Uint8Array(LSCE_PREFIX_BYTES + providerHeader.byteLength);
  const view = new DataView(header.buffer);
  header.set(LSCE_MAGIC, 0);
  header[4] = LSCE_VERSION;
  header[5] =
    kind === 'update_batch' ? LSCE_UPDATE_BATCH_KIND : LSCE_SNAPSHOT_KIND;
  view.setUint16(6, providerHeader.byteLength, false);
  header[8] = 0;
  header[9] = 0;
  header.set(providerHeader, LSCE_PREFIX_BYTES);
  return header;
}

function parseLsceEnvelope(payload: Uint8Array): {
  readonly kind: PayloadProtectionKind;
  readonly header: Uint8Array;
  readonly authenticatedHeader: Uint8Array;
  readonly sealed: Uint8Array;
} {
  if (!isLsceEnvelope(payload)) {
    throw new ContractError(
      'plaintext_forbidden',
      false,
      'Plaintext Streams payload rejected in encrypted workspace',
    );
  }
  if (payload.byteLength < LSCE_PREFIX_BYTES) {
    throw new ContractError(
      'invalid_envelope',
      false,
      'Truncated LSCE v2 envelope header',
    );
  }
  const view = new DataView(
    payload.buffer,
    payload.byteOffset,
    payload.byteLength,
  );
  const headerLength = view.getUint16(6, false);
  if (
    payload[4] !== LSCE_VERSION ||
    headerLength === 0 ||
    headerLength > LSCE_MAX_HEADER_BYTES ||
    payload[8] !== 0 ||
    payload[9] !== 0
  ) {
    throw new ContractError(
      'invalid_envelope',
      false,
      'Unsupported LSCE envelope version or flags',
    );
  }
  const kindByte = payload[5];
  const kind: PayloadProtectionKind =
    kindByte === LSCE_UPDATE_BATCH_KIND
      ? 'update_batch'
      : kindByte === LSCE_SNAPSHOT_KIND
        ? 'snapshot'
        : (() => {
            throw new ContractError(
              'invalid_envelope',
              false,
              'Unsupported LSCE payload kind',
            );
          })();
  const headerEnd = LSCE_PREFIX_BYTES + headerLength;
  if (payload.byteLength <= headerEnd) {
    throw new ContractError(
      'invalid_envelope',
      false,
      'Truncated LSCE sealed payload',
    );
  }
  return {
    kind,
    header: payload.slice(LSCE_PREFIX_BYTES, headerEnd),
    authenticatedHeader: payload.slice(0, headerEnd),
    sealed: payload.slice(headerEnd),
  };
}

/**
 * Wraps a direct `StreamsClient` with fail-closed `LSCE` v2 +
 * `encodeStreamsRoomAdditionalData` encryption/decryption, byte-for-byte
 * interoperable with `loro-repo` `StreamsTransportAdapter` and `@loro-dev/streams-crdt`.
 */
export function wrapProtectedStreamsClient(
  client: StreamsClient,
  options: {
    readonly session: E2eeSessionController;
    readonly workspaceId: string;
    readonly room: StreamsRoomIdentity;
  },
): StreamsClient {
  const provider = createStreamsBindingProvider(
    options.session,
    options.workspaceId,
    mapRoomToResource(options.workspaceId, options.room),
  );

  const currentNamespace = (): string => {
    const material = options.session.requireUnlocked(options.workspaceId);
    return encryptedWorkspaceNamespace(material.genesisHash);
  };

  const sealEnvelope = async (
    kind: PayloadProtectionKind,
    plaintext: Uint8Array,
    continuationOffset?: string,
  ): Promise<Uint8Array> => {
    const namespace = currentNamespace();
    let authenticatedHeader: Uint8Array | undefined;
    let aadCalls = 0;
    const context = {
      protocol: 'loro-streams-crdt-payload-protection' as const,
      version: 2 as const,
      kind,
      ...(continuationOffset !== undefined ? { continuationOffset } : {}),
    };
    const result = await provider.seal({
      context,
      plaintext,
      additionalData: (header: Uint8Array) => {
        aadCalls += 1;
        if (aadCalls !== 1) {
          throw new ContractError('encrypt_failed', false);
        }
        authenticatedHeader = createLsceEnvelopeHeader(kind, header);
        const providerHeaderAad = concatLsceBytes(
          LSCE_PROVIDER_AAD_DOMAIN,
          authenticatedHeader,
        );
        return encodeStreamsRoomAdditionalData(
          namespace,
          options.room,
          providerHeaderAad,
        );
      },
    });
    if (aadCalls !== 1 || !authenticatedHeader || !result.sealed.byteLength) {
      throw new ContractError('encrypt_failed', false);
    }
    return concatLsceBytes(authenticatedHeader, result.sealed);
  };

  const openEnvelope = async (
    expectedKind: PayloadProtectionKind,
    payload: Uint8Array,
    continuationOffset?: string,
  ): Promise<Uint8Array> => {
    const namespace = currentNamespace();
    const parsed = parseLsceEnvelope(payload);
    if (parsed.kind !== expectedKind) {
      throw new ContractError('wrong_payload_kind', false);
    }
    const providerHeaderAad = concatLsceBytes(
      LSCE_PROVIDER_AAD_DOMAIN,
      parsed.authenticatedHeader,
    );
    const additionalData = encodeStreamsRoomAdditionalData(
      namespace,
      options.room,
      providerHeaderAad,
    );
    const context = {
      protocol: 'loro-streams-crdt-payload-protection' as const,
      version: 2 as const,
      kind: expectedKind,
      ...(continuationOffset !== undefined ? { continuationOffset } : {}),
    };
    return await provider.open({
      context,
      header: parsed.header,
      sealed: parsed.sealed,
      additionalData,
    });
  };

  const sealFramedUpdatesBody = async (
    body: Uint8Array | string,
  ): Promise<Uint8Array> => {
    const clearItems =
      typeof body === 'string'
        ? [new TextEncoder().encode(body)]
        : decodeFrames(body);
    const lsceEnvelope = await sealEnvelope(
      'update_batch',
      encodeLsceItems(clearItems),
    );
    return encodeFrame(lsceEnvelope);
  };

  const openFramedUpdatesBody = async (
    wireBody: Uint8Array,
  ): Promise<Uint8Array> => {
    if (wireBody.byteLength === 0) return wireBody;
    const wireFrames = decodeFrames(wireBody);
    const clearFramedParts: Uint8Array[] = [];
    for (const wireFrame of wireFrames) {
      const clearBatch = await openEnvelope('update_batch', wireFrame);
      for (const item of decodeLsceItems(clearBatch)) {
        clearFramedParts.push(encodeFrame(item));
      }
    }
    return concatLsceBytes(...clearFramedParts);
  };

  return new Proxy(client, {
    get(target, prop, receiver) {
      if (prop === 'append') {
        return async (input: AppendInput) => {
          if (!input.part) {
            return await target.append(input);
          }
          const sealedBody = await sealFramedUpdatesBody(
            input.part.body as Uint8Array | string,
          );
          return await target.append({
            ...input,
            part: {
              ...input.part,
              contentType: input.part.contentType ?? 'application/octet-stream',
              body: sealedBody,
            },
          });
        };
      }
      if (prop === 'appendCas') {
        return async (input: AppendCasInput) => {
          if (!input.part) {
            return await target.appendCas(input);
          }
          const sealedBody = await sealFramedUpdatesBody(
            input.part.body as Uint8Array | string,
          );
          return await target.appendCas({
            ...input,
            part: {
              ...input.part,
              contentType: input.part.contentType ?? 'application/octet-stream',
              body: sealedBody,
            },
          });
        };
      }
      if (prop === 'bootstrap') {
        return async (input?: StreamRequestOptions) => {
          const res = await target.bootstrap(input);
          if (!res.ok) return res;
          const snapshot =
            res.result.snapshot && res.result.snapshot.body.byteLength > 0
              ? {
                  ...res.result.snapshot,
                  body: await openEnvelope(
                    'snapshot',
                    res.result.snapshot.body,
                    res.result.snapshotOffset ?? undefined,
                  ),
                }
              : res.result.snapshot;
          const updates = await Promise.all(
            res.result.updates.map(async (part) =>
              part.body.byteLength > 0
                ? { ...part, body: await openFramedUpdatesBody(part.body) }
                : part,
            ),
          );
          return {
            ...res,
            result: {
              ...res.result,
              snapshot,
              updates,
            },
          };
        };
      }
      if (prop === 'readOnce') {
        return async (input?: ReadOnceInput) => {
          const res = await target.readOnce(input);
          if (!res.ok || !res.result.payload?.body?.byteLength) return res;
          const clearBody = await openFramedUpdatesBody(
            res.result.payload.body,
          );
          return {
            ...res,
            result: {
              ...res.result,
              payload: {
                ...res.result.payload,
                body: clearBody,
              },
            },
          };
        };
      }
      if (prop === 'read') {
        return async (input?: ReadInput) => {
          const res = await target.read(input);
          if (!res.ok || !res.result.payload?.body?.byteLength) return res;
          const clearBody = await openFramedUpdatesBody(
            res.result.payload.body,
          );
          return {
            ...res,
            result: {
              ...res.result,
              payload: {
                ...res.result.payload,
                body: clearBody,
              },
            },
          };
        };
      }
      if (prop === 'putSnapshot') {
        return async (input: PutSnapshotInput) => {
          const rawBody =
            typeof input.part.body === 'string'
              ? new TextEncoder().encode(input.part.body)
              : (input.part.body as Uint8Array);
          const sealedSnapshot = await sealEnvelope(
            'snapshot',
            rawBody,
            input.offset,
          );
          return await target.putSnapshot({
            ...input,
            part: {
              ...input.part,
              contentType: input.part.contentType ?? 'application/octet-stream',
              body: sealedSnapshot,
            },
          });
        };
      }
      if (prop === 'readLatestSnapshot') {
        return async (input?: StreamRequestOptions) => {
          const res = await target.readLatestSnapshot(input);
          if (!res.ok || !res.result || !res.result.payload.body.byteLength) {
            return res;
          }
          const clearBody = await openEnvelope(
            'snapshot',
            res.result.payload.body,
            res.result.snapshotOffset,
          );
          return {
            ...res,
            result: {
              ...res.result,
              payload: {
                ...res.result.payload,
                body: clearBody,
              },
            },
          };
        };
      }
      if (prop === 'readSnapshot') {
        return async (offset: string, input?: StreamRequestOptions) => {
          const res = await target.readSnapshot(offset, input);
          if (!res.ok || !res.result.payload.body.byteLength) return res;
          const clearBody = await openEnvelope(
            'snapshot',
            res.result.payload.body,
            res.result.snapshotOffset,
          );
          return {
            ...res,
            result: {
              ...res.result,
              payload: {
                ...res.result.payload,
                body: clearBody,
              },
            },
          };
        };
      }
      if (prop === 'live') {
        return () => {
          throw new ContractError(
            'e2ee_live_stream_unsupported',
            false,
            'Direct StreamsClient.live() is forbidden on encrypted streams; use readOnce or LoroRepo',
          );
        };
      }
      const value = Reflect.get(target, prop, receiver);
      return typeof value === 'function' ? value.bind(target) : value;
    },
  });
}

/**
 * Seals a document payload using upstream `@lody/e2ee-core` `sealDocument`
 * (canonical content v0 format, P-384 signed, XChaCha20-Poly1305 AEAD).
 */
export async function sealDocumentFrame(
  session: E2eeSessionController,
  workspaceId: string,
  args: {
    readonly resource: string;
    readonly purpose: E2eeDocumentPurpose;
    readonly plaintext: Uint8Array;
    readonly additionalData?: Uint8Array;
    readonly continuationOffset?: string;
    readonly epoch?: number;
  },
): Promise<Uint8Array> {
  const material = session.requireUnlocked(workspaceId);
  const verifiedLedger = resolveMaterialLedger(material);
  const upstream = await loadUpstreamE2ee();
  const { bundle } = deriveKeyBundleForMaterial(upstream, material);
  const epoch = args.epoch ?? material.epoch;
  const docScope = {
    genesis: material.genesisHash,
    epoch,
    resource: args.resource,
  };
  const scope = {
    ...docScope,
    purpose: args.purpose,
  };
  return await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        const epochKey = yield* readFreshEpochKey(upstream, material, epoch);
        const docKeyRes = upstream.e2eeProtocol.deriveDocumentKey(
          docScope,
          epochKey,
        );
        if (docKeyRes._tag !== 'Success') {
          return yield* Effect.fail(
            new ContractError('e2ee_document_key_failed', false),
          );
        }
        const documentKey = docKeyRes.success;
        try {
          return yield* upstream.e2eeProtocol.sealDocument({
            scope,
            documentKey,
            signer,
            ledger: () => Effect.succeed(verifiedLedger),
            plaintext: args.plaintext,
            ...(args.additionalData !== undefined
              ? { additionalData: args.additionalData }
              : {}),
            ...(args.continuationOffset !== undefined
              ? { continuationOffset: args.continuationOffset }
              : {}),
          });
        } finally {
          upstream.e2eeProtocol.disposeDocumentKey(documentKey);
        }
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  );
}

/**
 * Authenticates and decrypts an upstream `@lody/e2ee-core` content v0 document
 * frame via `inspectContentFrame` + `openDocument`. Fails closed on tampered
 * signatures/AEAD, unknown epoch, or mismatched scope.
 */
export async function openDocumentFrame(
  session: E2eeSessionController,
  workspaceId: string,
  args: {
    readonly resource: string;
    readonly purpose: E2eeDocumentPurpose;
    readonly frame: Uint8Array;
    readonly additionalData?: Uint8Array;
  },
): Promise<{ epoch: number; signerDeviceId: string; plaintext: Uint8Array }> {
  const openOnce = async (): Promise<{
    epoch: number;
    signerDeviceId: string;
    plaintext: Uint8Array;
  }> => {
    const material = session.requireUnlocked(workspaceId);
    const verifiedLedger = resolveMaterialLedger(material);
    const upstream = await loadUpstreamE2ee();
    const inspected = upstream.e2eeProtocol.inspectContentFrame(
      args.frame,
      args.purpose,
    );
    if (inspected._tag !== 'Success') {
      const upgradeHalt = upstream.e2eeCore.upgradeHaltOf(inspected.failure);
      if (upgradeHalt !== undefined) {
        session.haltWorkspace(
          workspaceId,
          'upgrade_required',
          'content_frame_upgrade_required',
        );
        throw new ContractError('e2ee_upgrade_required', false);
      }
      throw new ContractError('e2ee_invalid_frame', false);
    }
    const epoch = Number(inspected.success.epoch);
    const docScope = {
      genesis: material.genesisHash,
      epoch,
      resource: args.resource,
    };
    const scope = {
      ...docScope,
      purpose: args.purpose,
    };
    return await Effect.runPromise(
      Effect.gen(function* () {
        const epochKey = yield* readFreshEpochKey(upstream, material, epoch);
        const docKeyRes = upstream.e2eeProtocol.deriveDocumentKey(
          docScope,
          epochKey,
        );
        if (docKeyRes._tag !== 'Success') {
          return yield* Effect.fail(
            new ContractError('e2ee_document_key_failed', false),
          );
        }
        const documentKey = docKeyRes.success;
        try {
          const opened = yield* upstream.e2eeProtocol.openDocument(
            verifiedLedger,
            scope,
            documentKey,
            args.frame,
            args.additionalData,
          );
          return {
            epoch,
            signerDeviceId: String(opened.header.signerDeviceId),
            plaintext: opened.plaintext as Uint8Array,
          };
        } finally {
          upstream.e2eeProtocol.disposeDocumentKey(documentKey);
        }
      }) as Effect.Effect<
        { epoch: number; signerDeviceId: string; plaintext: Uint8Array },
        unknown,
        never
      >,
    );
  };

  try {
    return await openOnce();
  } catch (firstError) {
    if (isTerminalWorkspaceHaltError(firstError, session, workspaceId)) {
      throw firstError;
    }
    await session.refreshWorkspaceLedger(workspaceId);
    return await openOnce();
  }
}

/**
 * Seals an encrypted Machine RPC request payload using upstream
 * `e2eeProtocol.sealRpcRequestContent`.
 */
export async function sealEncryptedRpcRequest(
  session: E2eeSessionController,
  workspaceId: string,
  args: {
    readonly resource: string;
    readonly plaintext: Uint8Array;
    readonly additionalData?: Uint8Array;
  },
): Promise<Uint8Array> {
  const material = session.requireUnlocked(workspaceId);
  const upstream = await loadUpstreamE2ee();
  const { bundle } = deriveKeyBundleForMaterial(upstream, material);
  const scope = {
    genesis: material.genesisHash,
    epoch: material.epoch,
    resource: args.resource,
  };
  return await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        const epochKey = yield* readFreshEpochKey(
          upstream,
          material,
          material.epoch,
        );
        return yield* upstream.e2eeProtocol.sealRpcRequestContent({
          scope,
          epochKey,
          signer,
          plaintext: args.plaintext,
          ...(args.additionalData !== undefined
            ? { additionalData: args.additionalData }
            : {}),
        });
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  );
}

/**
 * Opens an encrypted Machine RPC response payload using upstream
 * `e2eeProtocol.openRpcResponseContent`.
 */
export async function openEncryptedRpcResponse(
  session: E2eeSessionController,
  workspaceId: string,
  args: {
    readonly resource: string;
    readonly expectedSigner: {
      readonly deviceId: string;
      readonly signingPublicKey: Uint8Array;
    };
    readonly frame: Uint8Array;
    readonly additionalData?: Uint8Array;
  },
): Promise<Uint8Array> {
  const material = session.requireUnlocked(workspaceId);
  const upstream = await loadUpstreamE2ee();
  const inspected = upstream.e2eeProtocol.inspectContentFrame(args.frame);
  if (inspected._tag !== 'Success') {
    throw new ContractError('e2ee_invalid_rpc_frame', false);
  }
  const epoch = Number(inspected.success.epoch);
  const scope = {
    genesis: material.genesisHash,
    epoch,
    resource: args.resource,
  };
  return await Effect.runPromise(
    Effect.gen(function* () {
      const epochKey = yield* readFreshEpochKey(upstream, material, epoch);
      return yield* upstream.e2eeProtocol.openRpcResponseContent({
        scope,
        epochKey,
        expectedSigner: args.expectedSigner,
        frame: args.frame,
        ...(args.additionalData !== undefined
          ? { additionalData: args.additionalData }
          : {}),
      });
    }) as Effect.Effect<Uint8Array, unknown, never>,
  );
}

function classifyRepoResource(
  workspaceId: string,
  kind: 'meta' | 'flock' | 'doc',
  id?: string,
): { resource: string; purpose: E2eeDocumentPurpose } {
  if (kind === 'meta') {
    return { resource: `${workspaceId}:meta`, purpose: 'flock-update' };
  }
  if (kind === 'flock') {
    return {
      resource: id ?? `${workspaceId}:wf:workspace`,
      purpose: 'flock-update',
    };
  }
  const docId = id ?? 'session';
  if (docId.includes(':sh:')) {
    const resource = docId.startsWith('roost:') ? docId : `roost:${docId}`;
    return { resource, purpose: 'roost-update' };
  }
  const resource = docId.startsWith('session-')
    ? `${workspaceId}:s:${docId.slice('session-'.length)}`
    : docId;
  return { resource, purpose: 'doc-update' };
}

// Bound simultaneous plaintext and ciphertext buffers on a long replay.
// Keep input order so the native save remains a single atomic transaction.
async function mapStorageFrames<T, R>(
  rows: readonly T[],
  map: (row: T) => Promise<R>,
): Promise<R[]> {
  const output: R[] = [];
  for (let i = 0; i < rows.length; i += 4) {
    output.push(...(await Promise.all(rows.slice(i, i + 4).map(map))));
  }
  return output;
}

/**
 * Wraps the native SQLite `repoStorage` host call so encrypted workspaces ONLY
 * persist authentic upstream 0.21 `sealDocument` ciphertext frames to
 * `RepoSqliteStore` and decrypt exclusively in runtime memory via `openDocument`.
 */
export function createCiphertextRepoStorageCall(
  session: E2eeSessionController,
  workspaceId: string,
  inner: NativeRepoStorageCall,
): NativeRepoStorageCall {
  const sealB64 = async (
    kind: 'meta' | 'flock' | 'doc',
    id: string | undefined,
    plaintextB64: string,
  ): Promise<string> => {
    const { resource, purpose } = classifyRepoResource(workspaceId, kind, id);
    const sealed = await sealDocumentFrame(session, workspaceId, {
      resource,
      purpose,
      plaintext: base64ToBytes(plaintextB64),
    });
    return bytesToBase64(sealed);
  };

  const openB64 = async (
    kind: 'meta' | 'flock' | 'doc',
    id: string | undefined,
    ciphertextB64: string,
  ): Promise<string> => {
    const { resource, purpose } = classifyRepoResource(workspaceId, kind, id);
    const { plaintext } = await openDocumentFrame(session, workspaceId, {
      resource,
      purpose,
      frame: base64ToBytes(ciphertextB64),
    });
    try {
      return bytesToBase64(plaintext);
    } finally {
      plaintext.fill(0);
    }
  };

  return async (params: RepoStorageParams): Promise<RepoStorageResult> => {
    switch (params.operation) {
      case 'stageDocChunk':
        // Only the bridge below this adapter can split an already sealed frame.
        throw new ContractError('invalid_doc_chunk', false);
      case 'saveDocSnapshot':
        return inner({
          ...params,
          snapshot: await sealB64('doc', params.docId, params.snapshot),
        });
      case 'compactFlock':
        return inner({
          ...params,
          snapshot: await sealB64(
            params.flockDocId ? 'flock' : 'meta',
            params.flockDocId,
            params.snapshot,
          ),
        });
      case 'saveMany': {
        const sealedPayloads = await mapStorageFrames(
          params.payloads,
          async (item) => {
            switch (item.type) {
              case 'doc-snapshot':
              case 'doc-update':
                return {
                  ...item,
                  data: await sealB64('doc', item.docId, item.data),
                };
              case 'flock-doc-snapshot':
              case 'flock-doc-update':
                return {
                  ...item,
                  data: await sealB64('flock', item.flockDocId, item.data),
                };
              case 'meta-snapshot':
              case 'meta-update':
                return {
                  ...item,
                  data: await sealB64('meta', undefined, item.data),
                };
            }
          },
        );
        return inner({ ...params, payloads: sealedPayloads });
      }
      case 'loadDoc': {
        const result = await inner(params);
        const snapshot = result.snapshot
          ? await openB64('doc', params.docId, result.snapshot)
          : undefined;
        const updates = result.updates
          ? await mapStorageFrames(result.updates, async (row) => ({
              ...row,
              data: await openB64('doc', params.docId, row.data),
            }))
          : undefined;
        return { ...result, snapshot, updates };
      }
      case 'captureReplica': {
        const result = await inner(params);
        const kind = params.flockDocId ? 'flock' : 'meta';
        const snapshot = result.snapshot
          ? await openB64(kind, params.flockDocId, result.snapshot)
          : undefined;
        const updates = result.updates
          ? await Promise.all(
              result.updates.map(async (row) => ({
                ...row,
                data: await openB64(kind, params.flockDocId, row.data),
              })),
            )
          : undefined;
        return { ...result, snapshot, updates };
      }
      default:
        return inner(params);
    }
  };
}

/**
 * Reads an encrypted checkpoint snapshot manifest or chunk through the
 * allowlisted native `e2eeCloud` snapshot transport. Validates manifest CBOR
 * using upstream `decodeSnapshotManifest` and halts with `upgrade_required` on
 * unsupported manifest versions.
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
  if (args.target === 'manifest') {
    const upstream = await loadUpstreamE2ee();
    const decoded = upstream.e2eeProtocol.decodeSnapshotManifest(bytes);
    if (decoded._tag !== 'Success') {
      if (upstream.e2eeCore.upgradeHaltOf(decoded.failure) !== undefined) {
        session.haltWorkspace(
          args.workspaceId,
          'upgrade_required',
          'snapshot_manifest_upgrade_required',
        );
        throw new ContractError('e2ee_upgrade_required', false);
      }
      throw new ContractError('e2ee_snapshot_manifest_invalid', false);
    }
  }
  return bytes;
}

export interface ExecutionIntentInput {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly scope: string;
  readonly messageId: string;
  readonly contentDigest: string;
  readonly kind?: 1 | 2 | 3 | 4;
}

export interface TurnExecutionIntentInput {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly sessionId: string;
  readonly userTurnId: string;
  readonly inputConfig: Record<string, unknown>;
  readonly derivedFrom?: { sessionId: string; userTurnId: string };
  readonly scheduleRun?: Record<string, unknown>;
}

export interface PermissionResponseIntentInput {
  readonly workspaceId: string;
  readonly targetMachineId: string;
  readonly sessionId: string;
  readonly requestId: string;
  readonly outcome: Record<string, unknown>;
  readonly toolCall?: Record<string, unknown>;
  readonly prompt?: Record<string, unknown>;
}

/**
 * Computes the canonical E2EE 0.21 turn execution digest using the vendored
 * upstream `LodyAI/Lody` `turnExecutionDigest` helper (never hand-rolled).
 */
export async function computeTurnExecutionDigest(input: {
  readonly inputConfig: Record<string, unknown>;
  readonly derivedFrom?: { sessionId: string; userTurnId: string };
  readonly scheduleRun?: Record<string, unknown>;
}): Promise<string> {
  const upstream = await loadUpstreamE2ee();
  return upstream.e2eeExecutionIntent.turnExecutionDigest({
    inputConfig: input.inputConfig,
    ...(input.derivedFrom ? { derivedFrom: input.derivedFrom } : {}),
    ...(input.scheduleRun ? { scheduleRun: input.scheduleRun } : {}),
  });
}

/**
 * Computes the canonical E2EE 0.21 permission-response intent subject (`kind = 4`,
 * bare `scope = sessionId`, `messageId = requestId`) using the vendored upstream
 * `LodyAI/Lody` `permissionResponseSubject` & `extractPermissionResponsePrompt`.
 */
export async function computePermissionResponseSubject(input: {
  readonly targetMachineId: string;
  readonly sessionId: string;
  readonly requestId: string;
  readonly outcome: Record<string, unknown>;
  readonly toolCall?: Record<string, unknown>;
  readonly prompt?: Record<string, unknown>;
}): Promise<{
  readonly kind: 4;
  readonly targetMachineId: string;
  readonly scope: string;
  readonly messageId: string;
  readonly contentDigest: string;
}> {
  const upstream = await loadUpstreamE2ee();
  const prompt =
    input.prompt ??
    (input.toolCall
      ? upstream.e2eeExecutionIntent.extractPermissionResponsePrompt(
          input.toolCall,
        )
      : undefined);
  return upstream.e2eeExecutionIntent.permissionResponseSubject({
    targetMachineId: input.targetMachineId,
    sessionId: input.sessionId,
    requestId: input.requestId,
    outcome: input.outcome,
    ...(prompt !== undefined ? { prompt } : {}),
  });
}

/**
 * Signs a canonical E2EE 0.21 `kind = 1` member-input turn execution intent
 * with bare `scope = sessionId` and upstream `turnExecutionDigest`.
 */
export async function signTurnExecutionIntent(
  session: E2eeSessionController,
  input: TurnExecutionIntentInput,
): Promise<string> {
  const material = session.requireUnlocked(input.workspaceId);
  return signTurnExecutionIntentWithMaterial(material, input);
}

export async function signTurnExecutionIntentWithMaterial(
  material: WorkspaceKeyMaterial,
  input: TurnExecutionIntentInput,
): Promise<string> {
  const contentDigest = await computeTurnExecutionDigest({
    inputConfig: input.inputConfig,
    derivedFrom: input.derivedFrom,
    scheduleRun: input.scheduleRun,
  });
  return signExecutionIntentWithMaterial(material, {
    workspaceId: input.workspaceId,
    targetMachineId: input.targetMachineId,
    scope: input.sessionId,
    messageId: input.userTurnId,
    contentDigest,
    kind: 1,
  });
}

/**
 * Signs a canonical E2EE 0.21 `kind = 4` permission-response execution intent
 * with bare `scope = sessionId` and upstream `permissionResponseSubject`.
 */
export async function signPermissionResponseIntent(
  session: E2eeSessionController,
  input: PermissionResponseIntentInput,
): Promise<string> {
  const material = session.requireUnlocked(input.workspaceId);
  return signPermissionResponseIntentWithMaterial(material, input);
}

export async function signPermissionResponseIntentWithMaterial(
  material: WorkspaceKeyMaterial,
  input: PermissionResponseIntentInput,
): Promise<string> {
  const subject = await computePermissionResponseSubject({
    targetMachineId: input.targetMachineId,
    sessionId: input.sessionId,
    requestId: input.requestId,
    outcome: input.outcome,
    toolCall: input.toolCall,
    prompt: input.prompt,
  });
  return signExecutionIntentWithMaterial(material, {
    workspaceId: input.workspaceId,
    targetMachineId: subject.targetMachineId,
    scope: subject.scope,
    messageId: subject.messageId,
    contentDigest: subject.contentDigest,
    kind: subject.kind,
  });
}

/**
 * Signs an E2EE 0.21 execution intent v2 record (canonical 227-char base64url)
 * using the active unlocked workspace's independent 3-seed device key triad.
 */
export async function signWorkspaceExecutionIntent(
  session: E2eeSessionController,
  input: ExecutionIntentInput,
): Promise<string> {
  const material = session.requireUnlocked(input.workspaceId);
  return signExecutionIntentWithMaterial(material, input);
}

/**
 * Signs a Schedule declaration (`E2EE_INTENT_KIND.scheduleDeclaration = 3`)
 * using upstream `scheduleDeclarationSubject(document, manualRunKey)` so CLI
 * runners accept the `scheduleAuthorizations` entry on E2EE workspaces.
 */
export async function signWorkspaceScheduleDeclaration(
  session: E2eeSessionController,
  workspaceId: string,
  document: {
    readonly definition: Record<string, unknown>;
    readonly prompt: string;
    readonly message?: unknown;
  },
  manualRunKey?: string,
): Promise<string> {
  const upstream = await loadUpstreamE2ee();
  const subject = upstream.e2eeExecutionIntent.scheduleDeclarationSubject(
    document,
    manualRunKey,
  );
  return signWorkspaceExecutionIntent(session, {
    kind: subject.kind,
    workspaceId,
    targetMachineId: subject.targetMachineId,
    scope: subject.scope,
    messageId: subject.messageId,
    contentDigest: subject.contentDigest,
  });
}

export async function signExecutionIntentWithMaterial(
  material: WorkspaceKeyMaterial,
  input: ExecutionIntentInput,
): Promise<string> {
  assertDistinctDeviceSeeds(material.seeds);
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
  const { bundle } = deriveKeyBundleForMaterial(upstream, material);
  const signature: Uint8Array = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.seeds.signatureSeed,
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
    kind?: 1 | 2 | 3 | 4;
  },
): Promise<boolean> {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol, e2eeExecutionIntent } = upstream;
  const decoded = e2eeExecutionIntent.decodeE2eeIntentRecord(encodedRecord);
  if (!decoded) return false;
  if (expected.kind !== undefined && decoded.kind !== expected.kind) {
    return false;
  }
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
