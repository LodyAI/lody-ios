import type {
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
import { ContractError } from './channel.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';
import type { NativeRepoStorageCall } from './native-sqlite-repo-store.ts';

export type E2eeDocumentPurpose =
  | 'doc-update'
  | 'doc-snapshot'
  | 'flock-update'
  | 'flock-snapshot'
  | 'roost-update';

export type E2eeStreamsModel = 'loro' | 'flock' | 'roost';

const STREAMS_MAX_OVERHEAD_BYTES = 4096;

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

function deriveKeyBundleForMaterial(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
) {
  assertDistinctDeviceSeeds(material.seeds);
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.seeds.signatureSeed,
    encryptionSeed: material.seeds.encryptionSeed,
    transportSeed: material.seeds.transportSeed,
  });
  if (keySet._tag !== 'Success' || !keySet.success?.bundle) {
    throw new ContractError('e2ee_signing_key_invalid', false);
  }
  return keySet.success;
}

function mapRoomToResource(
  workspaceId: string,
  room: StreamsRoomIdentity,
): { resource: string; model: E2eeStreamsModel } {
  if (room.kind === 'meta') {
    return { resource: `${workspaceId}:meta`, model: 'flock' };
  }
  if (room.kind === 'flock') {
    return { resource: room.flockDocId, model: 'flock' };
  }
  const docId = room.docId;
  if (docId.includes(':sh:')) {
    return { resource: docId, model: 'roost' };
  }
  if (docId.startsWith('session-')) {
    return {
      resource: `${workspaceId}:s:${docId.slice('session-'.length)}`,
      model: 'loro',
    };
  }
  return { resource: docId, model: 'loro' };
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
  const withBinding = async <T>(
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
    const { bundle } = deriveKeyBundleForMaterial(upstream, material);
    const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
      hexToBytes(material.genesisHash),
    );
    if (genesisRes._tag !== 'Success') {
      throw new ContractError('e2ee_invalid_genesis', false);
    }
    return await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: material.seeds.signatureSeed,
            encryptionPublicKey: bundle.encryptionPublicKey,
            transportPublicKey: bundle.transportPublicKey,
          });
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

  return {
    maxSealOverheadBytes: STREAMS_MAX_OVERHEAD_BYTES,
    seal: (
      input: PayloadProtectionSealInput,
    ): Promise<PayloadProtectionSealResult> =>
      withBinding((binding) => binding.seal(input)),
    open: (input: PayloadProtectionOpenInput): Promise<Uint8Array> =>
      withBinding((binding) => binding.open(input)),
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
  const material = session.requireUnlocked(workspaceId);
  const verifiedLedger = resolveMaterialLedger(material);
  const upstream = await loadUpstreamE2ee();
  const inspected = upstream.e2eeProtocol.inspectContentFrame(
    args.frame,
    args.purpose,
  );
  if (inspected._tag !== 'Success') {
    const upgradeHalt = upstream.e2eeCore.upgradeHaltOf(inspected.failure);
    if (upgradeHalt) {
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
    return { resource: docId, purpose: 'roost-update' };
  }
  const resource = docId.startsWith('session-')
    ? `${workspaceId}:s:${docId.slice('session-'.length)}`
    : docId;
  return { resource, purpose: 'doc-update' };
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
        const sealedPayloads = await Promise.all(
          params.payloads.map(async (item) => {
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
          }),
        );
        return inner({ ...params, payloads: sealedPayloads });
      }
      case 'loadDoc': {
        const result = await inner(params);
        const snapshot = result.snapshot
          ? await openB64('doc', params.docId, result.snapshot)
          : undefined;
        const updates = result.updates
          ? await Promise.all(
              result.updates.map(async (row) => ({
                ...row,
                data: await openB64('doc', params.docId, row.data),
              })),
            )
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
      if (upstream.e2eeCore.upgradeHaltOf(decoded.failure)) {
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
