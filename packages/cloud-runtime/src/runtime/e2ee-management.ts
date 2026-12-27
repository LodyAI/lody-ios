import type { DeviceNotes } from './e2ee-device-notes.ts';
import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  handleVaultAbandonReplacement,
  handleVaultAddPasskey,
  handleVaultContinueReplacement,
  handleVaultListPasskeys,
  handleVaultPlan,
  handleVaultRemovePasskey,
  handleVaultRemovePassword,
  handleVaultReplace,
  handleVaultRestore,
  handleVaultSaveFile,
  handleVaultSecurityEvents,
  handleVaultSetPassword,
  handleVaultSetup,
} from './e2ee-recovery-vault.ts';
import {
  appendDueWriterPrefixes,
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  fetchAndVerifyWorkspaceLedger,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
  sealCustodySlot,
  sealEpochEnvelopeForRecipient,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type VerifiedEpochEnvelopeRecord,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';
import { verifyLedgerRecords } from './e2ee-ledger-cache.ts';
import type { E2eeExtensionHandlers } from './handlers/e2ee.ts';

function randomBytes(length: number): Uint8Array {
  return crypto.getRandomValues(new Uint8Array(length));
}

function formatSafetyNumber(deviceIdBytes: Uint8Array): string {
  const digest = sha256(deviceIdBytes);
  const groups: string[] = [];
  for (let i = 0; i < 6; i += 1) {
    const value = ((digest[i * 2]! << 8) | digest[i * 2 + 1]!) % 100_000;
    groups.push(String(value).padStart(5, '0'));
  }
  return groups.join(' ');
}

interface EncryptedRecoveryEnvelope {
  v: 2;
  kind: 'lody-e2ee-recovery-bundle';
  workspaceId: string;
  genesisHash: string;
  deviceId: string;
  kdf: {
    alg: 'PBKDF2-SHA256';
    iterations: number;
    saltBase64: string;
  };
  cipher: {
    alg: 'AES-256-GCM';
    ivBase64: string;
    ciphertextBase64: string;
  };
}

interface DecryptedRecoveryPayload {
  formatVersion: number;
  workspaceId: string;
  genesisHash: string;
  deviceId: string;
  signatureSeedBase64: string;
  encryptionPrivateBase64: string;
  transportPrivateBase64: string;
  credentialSecretBase64?: string;
  deviceCredential?: string;
  epoch0Base64?: string;
  epochKeysBase64?: Record<string, string>;
  epochEnvelopes?: Record<
    string,
    { senderDeviceId: string; frameBase64: string }
  >;
  deviceSeeds?: {
    signatureSeedBase64: string;
    encryptionSeedBase64: string;
    transportSeedBase64: string;
    deviceId: string;
  };
}

function recoveryBundleAad(
  workspaceId: string,
  genesisHash: string,
  deviceId: string,
): Uint8Array<ArrayBuffer> {
  const encoded = new TextEncoder().encode(
    JSON.stringify([
      'lody-e2ee-recovery-file/v2',
      workspaceId,
      genesisHash,
      deviceId,
    ]),
  );
  const out = new Uint8Array(new ArrayBuffer(encoded.byteLength));
  out.set(encoded);
  return out;
}

async function encryptRecoveryEnvelope(
  payload: DecryptedRecoveryPayload,
  password: string,
): Promise<{ bundleJson: string; fileName: string }> {
  const passphrase = password.normalize('NFC').trim();
  if (!passphrase) {
    throw new ContractError('e2ee_recovery_password_required', false);
  }
  const salt = randomBytes(16);
  const iv = randomBytes(12);
  const iterations = 210_000;
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(passphrase),
    'PBKDF2',
    false,
    ['deriveKey'],
  );
  const wrapKey = await crypto.subtle.deriveKey(
    {
      name: 'PBKDF2',
      salt: new Uint8Array(salt),
      iterations,
      hash: 'SHA-256',
    },
    keyMaterial,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt'],
  );
  const plaintext = new TextEncoder().encode(JSON.stringify(payload));
  let ciphertext: Uint8Array;
  try {
    ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        {
          name: 'AES-GCM',
          iv: new Uint8Array(iv),
          additionalData: recoveryBundleAad(
            payload.workspaceId,
            payload.genesisHash,
            payload.deviceId,
          ),
        },
        wrapKey,
        plaintext,
      ),
    );
  } finally {
    plaintext.fill(0);
  }
  const envelope: EncryptedRecoveryEnvelope = {
    v: 2,
    kind: 'lody-e2ee-recovery-bundle',
    workspaceId: payload.workspaceId,
    genesisHash: payload.genesisHash,
    deviceId: payload.deviceId,
    kdf: {
      alg: 'PBKDF2-SHA256',
      iterations,
      saltBase64: bytesToBase64(salt),
    },
    cipher: {
      alg: 'AES-256-GCM',
      ivBase64: bytesToBase64(iv),
      ciphertextBase64: bytesToBase64(ciphertext),
    },
  };
  return {
    bundleJson: JSON.stringify(envelope, null, 2),
    fileName: `lody-recovery-${payload.workspaceId}.lodykey.json`,
  };
}

async function decryptRecoveryEnvelope(
  bundleJson: string,
  password: string,
): Promise<{
  envelope: EncryptedRecoveryEnvelope;
  payload: DecryptedRecoveryPayload;
}> {
  let envelope: EncryptedRecoveryEnvelope;
  try {
    envelope = JSON.parse(bundleJson) as EncryptedRecoveryEnvelope;
  } catch {
    throw new ContractError('e2ee_recovery_bundle_invalid', false);
  }
  if (
    envelope.v !== 2 ||
    envelope.kind !== 'lody-e2ee-recovery-bundle' ||
    envelope.kdf?.alg !== 'PBKDF2-SHA256' ||
    envelope.cipher?.alg !== 'AES-256-GCM' ||
    !envelope.workspaceId ||
    !envelope.genesisHash ||
    !envelope.deviceId
  ) {
    throw new ContractError('e2ee_recovery_bundle_invalid', false);
  }
  const normalizedPassphrase = password.normalize('NFC').trim();
  const rawTrimmedPassphrase = password.trim();
  if (!normalizedPassphrase) {
    throw new ContractError('e2ee_recovery_password_required', false);
  }
  const salt = new Uint8Array(base64ToBytes(envelope.kdf.saltBase64));
  const iv = new Uint8Array(base64ToBytes(envelope.cipher.ivBase64));
  const ciphertext = new Uint8Array(
    base64ToBytes(envelope.cipher.ciphertextBase64),
  );
  const additionalData = recoveryBundleAad(
    envelope.workspaceId,
    envelope.genesisHash,
    envelope.deviceId,
  );
  const attemptDecrypt = async (passphrase: string): Promise<Uint8Array> => {
    const keyMaterial = await crypto.subtle.importKey(
      'raw',
      new TextEncoder().encode(passphrase),
      'PBKDF2',
      false,
      ['deriveKey'],
    );
    const unwrapKey = await crypto.subtle.deriveKey(
      {
        name: 'PBKDF2',
        salt,
        iterations: envelope.kdf.iterations,
        hash: 'SHA-256',
      },
      keyMaterial,
      { name: 'AES-GCM', length: 256 },
      false,
      ['decrypt'],
    );
    return new Uint8Array(
      await crypto.subtle.decrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData,
        },
        unwrapKey,
        ciphertext,
      ),
    );
  };
  let decrypted: Uint8Array;
  try {
    decrypted = await attemptDecrypt(normalizedPassphrase);
  } catch {
    if (rawTrimmedPassphrase === normalizedPassphrase) {
      throw new ContractError('e2ee_recovery_decrypt_failed', false);
    }
    try {
      decrypted = await attemptDecrypt(rawTrimmedPassphrase);
    } catch {
      throw new ContractError('e2ee_recovery_decrypt_failed', false);
    }
  }
  try {
    const payload = JSON.parse(
      new TextDecoder().decode(decrypted),
    ) as DecryptedRecoveryPayload;
    if (
      payload.workspaceId !== envelope.workspaceId ||
      payload.genesisHash !== envelope.genesisHash
    ) {
      throw new ContractError('e2ee_recovery_binding_mismatch', false);
    }
    return { envelope, payload };
  } finally {
    decrypted.fill(0);
  }
}

function mapDeviceKind(
  rawKind: unknown,
): 'desktop' | 'mobile' | 'machine' | 'web' | 'unknown' {
  if (rawKind === 'machine' || rawKind === 'cloud-machine') return 'machine';
  if (rawKind === 'mobile') return 'mobile';
  if (rawKind === 'desktop' || rawKind === 'personal') return 'desktop';
  if (rawKind === 'web') return 'web';
  return 'unknown';
}

function mapMemberRole(
  rawRole: unknown,
): 'owner' | 'admin' | 'member' | 'guest' {
  if (rawRole === 'owner') return 'owner';
  if (rawRole === 'admin') return 'admin';
  if (rawRole === 'guest') return 'guest';
  return 'member';
}

export interface E2eeManagementDeps {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly getAccountId: () => string;
  /** Names devices from the workspace's notes; without it only IDs and types show. */
  readonly notes?: Pick<DeviceNotes, 'read' | 'flush' | 'requestLabel'>;
}

/** Above this many other devices a rotation sends no extra mailbox copies. */
const MAILBOX_COPY_LIMIT = 50;
/** The native host refuses a call while 16 are running; leave room for others. */
const MAILBOX_COPY_BATCH = 8;

/**
 * Queries `query e2eeMailbox:batchStatus` (chunked to at most 100 slots per call)
 * and summarizes delivery health for active devices at `epoch`.
 */
export async function queryMailboxBatchDeliverySummary(
  bridge: E2eeHostBridge,
  args: {
    readonly workspaceId: string;
    readonly credential?: string;
    readonly genesisHash: string;
    readonly epoch: number;
    readonly recipientDeviceIds: readonly string[];
  },
): Promise<
  | {
      readonly installed: number;
      readonly pending: number;
      readonly needsRepair: number;
    }
  | undefined
> {
  if (!args.credential || args.recipientDeviceIds.length === 0) {
    return undefined;
  }
  const genesis = args.genesisHash.toLowerCase();
  const uniqueRecipients = [
    ...new Set(args.recipientDeviceIds.map((d) => d.toLowerCase())),
  ];
  let installed = 0;
  let pending = 0;
  let needsRepair = 0;
  let anySucceeded = false;

  for (let offset = 0; offset < uniqueRecipients.length; offset += 100) {
    const chunk = uniqueRecipients.slice(offset, offset + 100);
    const slots = chunk.map((recipient) => ({
      genesis,
      epoch: args.epoch,
      recipient,
    }));
    const reply = await bridge.cloud({
      transport: 'convex',
      kind: 'query',
      path: 'e2eeMailbox:batchStatus',
      workspaceId: args.workspaceId,
      args: {
        workspaceId: args.workspaceId,
        credential: args.credential,
        slots,
      },
    });
    if (!reply.ok || !Array.isArray(reply.value)) {
      continue;
    }
    anySucceeded = true;
    for (const row of reply.value) {
      if (!row || typeof row !== 'object') continue;
      const status = (row as { status?: unknown }).status;
      if (status === 'InstallationReported') {
        installed += 1;
      } else if (status === 'EnvelopeStored') {
        pending += 1;
      } else if (status === 'NeedsEnvelope') {
        needsRepair += 1;
      }
    }
  }
  return anySucceeded ? { installed, pending, needsRepair } : undefined;
}

/**
 * Signs the record that publishes `nextEpoch` on top of the material's head:
 * tag 12 also revokes a device, tag 8 removes a member, tag 7 only rotates.
 */
async function signRotation(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
  args: {
    readonly action: string;
    readonly targetId?: string;
    readonly nextEpoch: number;
    readonly nextKey: Uint8Array;
  },
): Promise<{
  readonly record: Uint8Array;
  readonly recordHash: string;
  readonly commitment: string;
  readonly epochKey: unknown;
  readonly ledger: any;
  readonly position: number;
}> {
  const { e2eeProtocol } = upstream;
  const view = material.verifiedLedger as any;
  const { action, targetId, nextEpoch } = args;
  if (action === 'revoke_device' && !/^[0-9a-f]{64}$/i.test(targetId ?? '')) {
    throw new ContractError('e2ee_invalid_target_device', false);
  }
  if (action === 'revoke_member' && !/^[0-9a-f]{32}$/i.test(targetId ?? '')) {
    throw new ContractError('e2ee_invalid_target_member', false);
  }
  const keySet = e2eeProtocol.deriveDeviceKeySet(material.seeds);
  const epochKey = e2eeProtocol.Bytes.epochKey(args.nextKey);
  if (keySet._tag !== 'Success' || epochKey._tag !== 'Success') {
    throw new ContractError('e2ee_manage_key_error', false);
  }
  const { bundle, deviceId } = keySet.success;
  if (bytesToHex(deviceId) !== material.deviceId.toLowerCase()) {
    throw new ContractError('e2ee_device_identity_mismatch', false);
  }
  const commitment = e2eeProtocol.commitEpochKey(
    view.genesis,
    nextEpoch,
    epochKey.success,
  );
  if (commitment._tag !== 'Success') {
    throw new ContractError('e2ee_epoch_commit_failed', false);
  }
  const history = e2eeProtocol.sealHistoryPacket({
    genesis: view.genesis,
    epoch: nextEpoch,
    currentKey: epochKey.success,
    previousKey: await Effect.runPromise(
      readFreshEpochKey(upstream, material, material.epoch),
    ),
  });
  if (history._tag !== 'Success') {
    throw new ContractError('e2ee_history_packet_failed', false);
  }
  const body = e2eeProtocol.encodeCbor([
    hexToBytes(material.ledgerHead),
    deviceId,
    [
      ...(action === 'revoke_device'
        ? [12, hexToBytes(targetId!)]
        : action === 'revoke_member'
          ? [8, hexToBytes(targetId!)]
          : [7]),
      nextEpoch,
      commitment.success.toBytes(),
      history.success,
    ],
  ]);
  if (body._tag !== 'Success') {
    throw new ContractError('e2ee_record_encode_failed', false);
  }
  const prepared = e2eeProtocol.prepareLedgerRecord(view, body.success);
  if (prepared._tag !== 'Success') {
    throw new ContractError(
      `e2ee_record_prepare_failed_${prepared.failure?.code ?? 'unknown'}`,
      false,
    );
  }
  const record = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.seeds.signatureSeed,
          encryptionPublicKey: bundle.encryptionPublicKey,
          transportPublicKey: bundle.transportPublicKey,
        });
        return yield* e2eeProtocol.signLedgerRecord(prepared.success, signer);
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  );
  const hash = e2eeProtocol.hashRecordBytes(record);
  const position = material.ledgerPosition + 1;
  const extended = e2eeProtocol.extendLedger(view, [record], {
    head: hash,
    length: position + 1,
  });
  if (extended._tag !== 'Success') {
    throw new ContractError('e2ee_record_extend_failed', false);
  }
  return {
    record,
    recordHash: bytesToHex(hash.toBytes()),
    commitment: bytesToHex(commitment.success.toBytes()),
    epochKey: epochKey.success,
    ledger: extended.success,
    position,
  };
}

/**
 * Commits a rotation whose keys are staged. A failed reply does not say whether the
 * record landed: the same request is repeated, then the verified ledger decides.
 */
async function commitRotation(
  deps: E2eeManagementDeps,
  upstream: UpstreamE2eeModule,
  args: {
    readonly workspaceId: string;
    readonly record: Uint8Array;
    readonly recordHash: string;
  },
): Promise<
  | { readonly status: 'committed' }
  | { readonly status: 'refused' | 'unknown'; readonly code: string }
> {
  const request = {
    workspaceId: args.workspaceId,
    requestId: bytesToHex(randomBytes(16)),
    recordHex: bytesToHex(args.record),
  };
  let code = 'e2ee_append_record_failed';
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const reply = await deps.bridge
      .cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeWorkspaces:appendRecord',
        workspaceId: args.workspaceId,
        args: request,
      })
      .catch(() => undefined);
    if (reply?.ok) {
      return (reply.value as { status?: string } | undefined)?.status ===
        'conflict'
        ? { status: 'refused', code: 'e2ee_append_record_conflict' }
        : { status: 'committed' };
    }
    code = reply?.errorCode ?? code;
  }
  const latest = await deps.session
    .refreshWorkspaceLedger(args.workspaceId)
    .catch(() => undefined);
  const hash = upstream.e2eeProtocol.Bytes.recordHash(
    hexToBytes(args.recordHash),
  );
  if (latest && hash._tag === 'Success') {
    const landed = upstream.e2eeProtocol.hasVerifiedRecordHash(
      latest.material.verifiedLedger as any,
      hash.success,
    );
    if (landed._tag === 'Success' && landed.success) {
      return { status: 'committed' };
    }
  }
  // It may still land; the staged group stays so every device can open the key then.
  return { status: 'unknown', code };
}

async function sealMaterial(
  bridge: E2eeHostBridge,
  material: WorkspaceKeyMaterial,
): Promise<void> {
  const epochKeysBase64: Record<string, string> = {};
  for (const [epoch, bytes] of material.epochKeys) {
    epochKeysBase64[String(epoch)] = bytesToBase64(bytes);
  }
  const epochEnvelopes: Record<
    string,
    { senderDeviceId: string; frameBase64: string }
  > = {};
  for (const [epoch, envelope] of material.epochEnvelopes ?? []) {
    epochEnvelopes[String(epoch)] = {
      senderDeviceId: envelope.senderDeviceId,
      frameBase64: bytesToBase64(envelope.frame),
    };
  }
  await sealCustodySlot(bridge, material.accountId, material.workspaceId, {
    v: 2,
    workspaceId: material.workspaceId,
    genesisHash: material.genesisHash,
    deviceId: material.deviceId,
    safetyNumber: material.safetyNumber,
    ...(material.deviceCredential
      ? { deviceCredential: material.deviceCredential }
      : {}),
    epoch: material.epoch,
    ledgerPosition: material.ledgerPosition,
    ledgerHead: material.ledgerHead,
    signatureSeedBase64: bytesToBase64(material.seeds.signatureSeed),
    encryptionSeedBase64: bytesToBase64(material.seeds.encryptionSeed),
    transportSeedBase64: bytesToBase64(material.seeds.transportSeed),
    epochKeysBase64,
    ...(Object.keys(epochEnvelopes).length > 0 ? { epochEnvelopes } : {}),
  });
}

/**
 * Stages every envelope of a rotation before its record is committed, using upstream
 * `ownEpochStagedGroup` + `encodeEpochStagedGroup` via `mutation e2eeEpochStaging:stageGroup`.
 */
export async function stageEpochGroupBatch(
  bridge: E2eeHostBridge,
  upstream: Awaited<ReturnType<typeof loadUpstreamE2ee>>,
  args: {
    readonly workspaceId: string;
    readonly credential: string;
    readonly group: unknown;
    readonly round?: string;
    readonly includeReadback?: boolean;
  },
): Promise<{
  readonly ok: boolean;
  readonly group?: unknown;
  readonly errorCode?: string;
}> {
  const { e2eeHost } = upstream;
  const owned = e2eeHost.ownEpochStagedGroup(args.group);
  if (owned._tag !== 'Success') {
    throw new ContractError('e2ee_epoch_staging_invalid_group', false);
  }
  const encoded = e2eeHost.encodeEpochStagedGroup(owned.success);
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'mutation',
    path: 'e2eeEpochStaging:stageGroup',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.credential,
      group: encoded,
      ...(args.round !== undefined ? { round: args.round } : {}),
      ...(args.includeReadback ? { includeReadback: true } : {}),
    },
  });
  if (!reply.ok) {
    return {
      ok: false,
      errorCode: reply.errorCode ?? 'e2ee_epoch_staging_failed',
    };
  }
  const val =
    reply.value && typeof reply.value === 'object'
      ? (reply.value as { ok?: unknown; group?: unknown })
      : undefined;
  return {
    ok: val?.ok === true,
    ...(val?.group !== undefined ? { group: val.group } : {}),
  };
}

/**
 * Releases staging capacity (`e2eeEpochStaging:releaseGroupCapacity`) or deletes
 * a lost-race staged group (`e2eeEpochStaging:deleteGroup`) so the
 * staging quota never leaks on commit failure or epoch contention.
 */
export async function cleanupEpochStagedGroup(
  bridge: E2eeHostBridge,
  upstream: Awaited<ReturnType<typeof loadUpstreamE2ee>>,
  args: {
    readonly workspaceId: string;
    readonly credential: string;
    readonly key: unknown;
    readonly occupied?: { readonly epoch: number; readonly commitment: string };
  },
): Promise<boolean> {
  const { e2eeHost } = upstream;
  const wireKeyRes = e2eeHost.ownEpochStagedGroupKey(args.key);
  if (wireKeyRes._tag !== 'Success') return false;
  const key = wireKeyRes.success;

  if (
    args.occupied &&
    args.occupied.epoch === key.epoch &&
    /^[0-9a-f]{64}$/.test(args.occupied.commitment) &&
    args.occupied.commitment !== key.commitment
  ) {
    const reply = await bridge.cloud({
      transport: 'convex',
      kind: 'mutation',
      path: 'e2eeEpochStaging:deleteGroup',
      workspaceId: args.workspaceId,
      args: {
        workspaceId: args.workspaceId,
        credential: args.credential,
        key,
        occupied: {
          epoch: args.occupied.epoch,
          commitment: args.occupied.commitment,
        },
      },
    });
    return reply.ok;
  }

  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'mutation',
    path: 'e2eeEpochStaging:releaseGroupCapacity',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.credential,
      key,
    },
  });
  return reply.ok;
}

export interface E2eeManagementController {
  readonly handlers: Pick<
    E2eeExtensionHandlers,
    'e2eeManageList' | 'e2eeLedgerHistory' | 'e2eeManageAction' | 'e2eeRecovery'
  >;
}

const ADDS_DEVICE_OPERATIONS = new Set([
  'admitDevice',
  'admitMember',
  'admitCloudMachine',
]);

function shortHexId(hex: string): string {
  return hex.slice(0, 8);
}

function buildRecordFields(
  e2eeProtocol: UpstreamE2eeModule['e2eeProtocol'],
  body: any,
): Array<{ key: string; value: string }> {
  const fields: Array<{ key: string; value: string }> = [];
  const push = (key: string, value: string | number | null | undefined) => {
    if (value === undefined) return;
    fields.push({ key, value: value === null ? '' : String(value) });
  };
  push('signer', bytesToHex(body.signer.toBytes()));
  if (body.type === 'genesis') {
    push('userId', bytesToHex(body.userId.toBytes()));
    push('membershipId', bytesToHex(body.membershipId.toBytes()));
    push('transportPublicKey', bytesToHex(body.keyBundle.transportPublicKey));
    push('encryptionPublicKey', bytesToHex(body.keyBundle.encryptionPublicKey));
    push('epochCommitment', bytesToHex(body.epochCommitment.toBytes()));
    return fields;
  }
  push('previousHash', bytesToHex(body.previousHash.toBytes()));
  const op = body.operation;
  switch (op.type) {
    case 'admitMember':
      push('membershipId', bytesToHex(op.membershipId.toBytes()));
      push('userId', bytesToHex(op.request.userId.toBytes()));
      push(
        'deviceId',
        bytesToHex(e2eeProtocol.deviceIdOf(op.request.keyBundle)),
      );
      push(
        'transportPublicKey',
        bytesToHex(op.request.keyBundle.transportPublicKey),
      );
      push(
        'encryptionPublicKey',
        bytesToHex(op.request.keyBundle.encryptionPublicKey),
      );
      push(
        'possessionDigest',
        bytesToHex(op.request.possessionDigest.toBytes()),
      );
      push('requestId', bytesToHex(op.request.requestId.toBytes()));
      push('expiresAt', op.request.expiresAt);
      break;
    case 'setRole':
      push('membershipId', bytesToHex(op.membershipId.toBytes()));
      push('role', op.role);
      break;
    case 'admitDevice':
      push('kind', op.kind);
      push('deviceId', bytesToHex(e2eeProtocol.deviceIdOf(op.keyBundle)));
      push('transportPublicKey', bytesToHex(op.keyBundle.transportPublicKey));
      push('encryptionPublicKey', bytesToHex(op.keyBundle.encryptionPublicKey));
      push('possessionDigest', bytesToHex(op.possessionDigest.toBytes()));
      break;
    case 'revokeDevice':
      push('target', bytesToHex(op.target.toBytes()));
      break;
    case 'transferOwner':
      push(
        'successorMembershipId',
        bytesToHex(op.successorMembershipId.toBytes()),
      );
      break;
    case 'abandonEpoch':
      push('epoch', op.epoch);
      push('baseEpoch', op.baseEpoch);
      push('commitment', bytesToHex(op.commitment.toBytes()));
      break;
    case 'publishEpoch':
      push('epoch', op.epoch);
      push('commitment', bytesToHex(op.commitment.toBytes()));
      break;
    case 'removeMember':
      push('membershipId', bytesToHex(op.membershipId.toBytes()));
      break;
    case 'removeMemberAndPublishEpoch':
      push('membershipId', bytesToHex(op.membershipId.toBytes()));
      push('epoch', op.epoch);
      push('commitment', bytesToHex(op.commitment.toBytes()));
      break;
    case 'declareCapabilities':
      push('capabilities', (op.capabilities ?? []).join(', '));
      break;
    case 'revokeDeviceAndPublishEpoch':
    case 'revokeCloudMachineAndPublishEpoch':
      push('target', bytesToHex(op.target.toBytes()));
      push('epoch', op.epoch);
      push('commitment', bytesToHex(op.commitment.toBytes()));
      break;
    case 'admitCloudMachine':
      push('cloudDeviceId', bytesToHex(e2eeProtocol.deviceIdOf(op.keyBundle)));
      push('machineId', op.machineId);
      if (op.replaces) {
        push('replaces', bytesToHex(op.replaces.toBytes()));
      }
      push('transportPublicKey', bytesToHex(op.keyBundle.transportPublicKey));
      push('possessionDigest', bytesToHex(op.possessionDigest.toBytes()));
      break;
    case 'revokeCloudMachine':
      push('target', bytesToHex(op.target.toBytes()));
      break;
    case 'checkpoint':
      push('parentPosition', op.parentPosition);
      push('stateDigest', bytesToHex(op.stateDigest.toBytes()));
      break;
    default:
      break;
  }
  return fields;
}

export function projectLedgerHistoryRecords(
  upstream: UpstreamE2eeModule,
  args: {
    readonly view: any;
    readonly records: readonly Uint8Array[];
    readonly recordsHex: readonly string[];
    readonly recordPositions?: readonly number[];
    readonly profiles: ReadonlyMap<string, { name?: string; email?: string }>;
    readonly notes: ReadonlyMap<
      string,
      { label?: string; approvedAt?: number }
    >;
  },
) {
  const { e2eeProtocol } = upstream;
  const inspected = args.view?.inspectState?.();
  const membershipToUserId = new Map<string, string>();
  if (inspected?.members instanceof Map) {
    for (const [mid, m] of inspected.members.entries()) {
      const uidBytes = m.userId?.toBytes?.();
      if (uidBytes) {
        membershipToUserId.set(
          mid.toLowerCase(),
          bytesToHex(uidBytes).toLowerCase(),
        );
      }
    }
  }

  const ordinals = new Map<string, number>();
  const deviceMember = new Map<string, string>();
  let contiguousPrefix = true;
  const admit = (membershipId: string) => {
    const key = membershipId.toLowerCase();
    if (contiguousPrefix && !ordinals.has(key)) {
      ordinals.set(key, ordinals.size + 1);
    }
  };
  const labelForMember = (membershipId: string | null): string | undefined => {
    if (!membershipId) return undefined;
    const key = membershipId.toLowerCase();
    const uid = membershipToUserId.get(key);
    const profileName = uid ? args.profiles.get(uid)?.name?.trim() : undefined;
    if (profileName) return profileName;
    const ordinal = ordinals.get(key);
    return ordinal !== undefined
      ? `Member ${ordinal}`
      : `Member ${shortHexId(key)}`;
  };
  const actorOf = (signer: any): string | null => {
    const signerHex = bytesToHex(signer.toBytes()).toLowerCase();
    const known = deviceMember.get(signerHex);
    if (known !== undefined) return known;
    const identity = e2eeProtocol.historicalDeviceIdentity?.(args.view, signer);
    if (identity?._tag === 'Success') {
      return bytesToHex(
        identity.success.memberInstance.toBytes(),
      ).toLowerCase();
    }
    return null;
  };
  const ownerOfDevice = (target: any): string | null => {
    const targetHex = bytesToHex(target.toBytes()).toLowerCase();
    const known = deviceMember.get(targetHex);
    if (known !== undefined) return known;
    const identity = e2eeProtocol.historicalDeviceIdentity?.(args.view, target);
    if (identity?._tag === 'Success') {
      return bytesToHex(
        identity.success.memberInstance.toBytes(),
      ).toLowerCase();
    }
    return null;
  };

  const projected: Array<{
    index: number;
    hash: string;
    operationType: string;
    actorLabel?: string;
    targetLabel?: string;
    deviceId?: string;
    deviceLabel?: string;
    deviceLabelFromNote?: boolean;
    role?: string;
    deviceKind?: string;
    epoch?: number;
    baseEpoch?: number;
    parentPosition?: number;
    machineId?: string;
    rekey?: boolean;
    capabilities?: string;
    approvedAt?: number;
    fields: Array<{ key: string; value: string }>;
    rawHex?: string;
  }> = [];

  for (let i = 0; i < args.records.length; i += 1) {
    const bytes = args.records[i]!;
    const rawHex = args.recordsHex[i] ?? bytesToHex(bytes);
    const position = args.recordPositions?.[i] ?? i;
    if (position !== i) contiguousPrefix = false;
    const decoded = e2eeProtocol.decodeRecord(bytes);
    if (decoded._tag !== 'Success') continue;
    const body = decoded.success.body;
    const hash = bytesToHex(e2eeProtocol.hashRecordBytes(bytes).toBytes());
    const fields = buildRecordFields(e2eeProtocol, body);

    if (body.type === 'genesis') {
      const membership = bytesToHex(body.membershipId.toBytes()).toLowerCase();
      const signerHex = bytesToHex(body.signer.toBytes()).toLowerCase();
      admit(membership);
      deviceMember.set(signerHex, membership);
      const note = args.notes.get(signerHex);
      projected.push({
        index: position,
        hash,
        operationType: 'genesis',
        ...(labelForMember(membership)
          ? { actorLabel: labelForMember(membership) }
          : {}),
        deviceId: signerHex,
        ...(note?.label
          ? { deviceLabel: note.label, deviceLabelFromNote: true }
          : {}),
        fields,
        rawHex,
      });
      continue;
    }

    const actorMid = actorOf(body.signer);
    const actorLabel = labelForMember(actorMid);
    const op = body.operation;
    let targetLabel: string | undefined;
    let deviceId: string | undefined;
    let role: string | undefined;
    let deviceKind: string | undefined;
    let epoch: number | undefined;
    let baseEpoch: number | undefined;
    let parentPosition: number | undefined;
    let machineId: string | undefined;
    let rekey: boolean | undefined;
    let capabilities: string | undefined;

    switch (op.type) {
      case 'admitMember': {
        const membership = bytesToHex(op.membershipId.toBytes()).toLowerCase();
        admit(membership);
        deviceId = bytesToHex(
          e2eeProtocol.deviceIdOf(op.request.keyBundle),
        ).toLowerCase();
        deviceMember.set(deviceId, membership);
        targetLabel = labelForMember(membership);
        break;
      }
      case 'setRole': {
        targetLabel = labelForMember(
          bytesToHex(op.membershipId.toBytes()).toLowerCase(),
        );
        role = String(op.role);
        break;
      }
      case 'admitDevice': {
        deviceId = bytesToHex(
          e2eeProtocol.deviceIdOf(op.keyBundle),
        ).toLowerCase();
        if (actorMid) deviceMember.set(deviceId, actorMid);
        deviceKind = String(op.kind);
        break;
      }
      case 'revokeDevice': {
        deviceId = bytesToHex(op.target.toBytes()).toLowerCase();
        targetLabel = labelForMember(ownerOfDevice(op.target));
        break;
      }
      case 'revokeDeviceAndPublishEpoch': {
        deviceId = bytesToHex(op.target.toBytes()).toLowerCase();
        targetLabel = labelForMember(ownerOfDevice(op.target));
        epoch = Number(op.epoch);
        break;
      }
      case 'transferOwner': {
        targetLabel = labelForMember(
          bytesToHex(op.successorMembershipId.toBytes()).toLowerCase(),
        );
        break;
      }
      case 'abandonEpoch': {
        epoch = Number(op.epoch);
        baseEpoch = Number(op.baseEpoch);
        break;
      }
      case 'publishEpoch': {
        epoch = Number(op.epoch);
        break;
      }
      case 'removeMember': {
        targetLabel = labelForMember(
          bytesToHex(op.membershipId.toBytes()).toLowerCase(),
        );
        break;
      }
      case 'removeMemberAndPublishEpoch': {
        targetLabel = labelForMember(
          bytesToHex(op.membershipId.toBytes()).toLowerCase(),
        );
        epoch = Number(op.epoch);
        break;
      }
      case 'declareCapabilities': {
        capabilities = (op.capabilities ?? []).join(', ');
        break;
      }
      case 'checkpoint': {
        parentPosition = Number(op.parentPosition);
        break;
      }
      case 'admitCloudMachine': {
        deviceId = bytesToHex(
          e2eeProtocol.deviceIdOf(op.keyBundle),
        ).toLowerCase();
        machineId = String(op.machineId);
        rekey = op.replaces !== null && op.replaces !== undefined;
        break;
      }
      case 'revokeCloudMachine': {
        deviceId = bytesToHex(op.target.toBytes()).toLowerCase();
        break;
      }
      case 'revokeCloudMachineAndPublishEpoch': {
        deviceId = bytesToHex(op.target.toBytes()).toLowerCase();
        epoch = Number(op.epoch);
        break;
      }
      default:
        break;
    }

    const note = deviceId ? args.notes.get(deviceId) : undefined;
    const approvedAt =
      ADDS_DEVICE_OPERATIONS.has(op.type) &&
      typeof note?.approvedAt === 'number' &&
      note.approvedAt > 0
        ? note.approvedAt
        : undefined;

    projected.push({
      index: position,
      hash,
      operationType: String(op.type),
      ...(actorLabel ? { actorLabel } : {}),
      ...(targetLabel ? { targetLabel } : {}),
      ...(deviceId ? { deviceId } : {}),
      ...(note?.label
        ? { deviceLabel: note.label, deviceLabelFromNote: true }
        : {}),
      ...(role ? { role } : {}),
      ...(deviceKind ? { deviceKind } : {}),
      ...(epoch !== undefined ? { epoch } : {}),
      ...(baseEpoch !== undefined ? { baseEpoch } : {}),
      ...(parentPosition !== undefined ? { parentPosition } : {}),
      ...(machineId ? { machineId } : {}),
      ...(rekey !== undefined ? { rekey } : {}),
      ...(capabilities ? { capabilities } : {}),
      ...(approvedAt !== undefined ? { approvedAt } : {}),
      fields,
      rawHex,
    });
  }

  return projected;
}

async function fetchMemberProfiles(
  bridge: E2eeHostBridge,
  workspaceId: string,
): Promise<Map<string, { name?: string; email?: string }>> {
  const profiles = new Map<string, { name?: string; email?: string }>();
  const profileReply = await bridge
    .cloud({
      transport: 'convex',
      kind: 'query',
      path: 'e2eeWorkspaces:memberProfiles',
      workspaceId,
      args: { workspaceId },
    })
    .catch(() => ({ ok: false as const, value: undefined }));
  if (profileReply.ok && profileReply.value) {
    const list = Array.isArray(profileReply.value)
      ? profileReply.value
      : typeof profileReply.value === 'object' &&
          Array.isArray((profileReply.value as { profiles?: unknown }).profiles)
        ? (
            profileReply.value as {
              profiles: Array<{
                cryptoUserId?: string;
                accountId?: string;
                userId?: string;
                name?: string | null;
                email?: string | null;
              }>;
            }
          ).profiles
        : [];
    for (const item of list as Array<{
      cryptoUserId?: string;
      accountId?: string;
      userId?: string;
      name?: string | null;
      email?: string | null;
    }>) {
      const key = item.cryptoUserId ?? item.accountId ?? item.userId;
      if (key) {
        profiles.set(key.toLowerCase(), {
          ...(item.name ? { name: item.name } : {}),
          ...(item.email ? { email: item.email } : {}),
        });
      }
    }
  }
  return profiles;
}

/**
 * Implements PR-6 E2EE 0.21 management (verified ledger device/member listing,
 * Tag 12 atomic device revocation + epoch rotation, Tag 8 member removal +
 * rotation, Tag 7 manual rotation) and encrypted recovery file export, verify,
 * and restore using strictly upstream 0.21 primitives and allowlisted
 * `E2EECloud.swift` Convex paths.
 */
export function createE2eeManagementController(
  deps: E2eeManagementDeps,
): E2eeManagementController {
  const handlers: E2eeManagementController['handlers'] = {
    async e2eeManageList({ workspaceId }) {
      const material = deps.session.requireUnlocked(workspaceId);
      const verifiedLedger = material.verifiedLedger as {
        inspectState?: () => {
          epoch?: { number?: number };
          members?: ReadonlyMap<
            string,
            { userId?: { toBytes?: () => Uint8Array }; role?: string }
          >;
          devices?: ReadonlyMap<
            string,
            {
              deviceId?: { toBytes?: () => Uint8Array };
              membershipId?: { toBytes?: () => Uint8Array };
              kind?: string;
              machineId?: string;
            }
          >;
        };
      };
      const inspected = verifiedLedger?.inspectState?.();
      const accountId = deps.getAccountId();

      // Fetch optional display names from allowlisted `e2eeWorkspaces:memberProfiles`
      // (`{ workspaceId, profiles: [{ cryptoUserId, name, image }] }`; never used for authorization).
      const profiles = new Map<string, { name?: string; email?: string }>();
      const profileReply = await deps.bridge
        .cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeWorkspaces:memberProfiles',
          workspaceId,
          args: { workspaceId },
        })
        .catch(() => ({ ok: false as const, value: undefined }));
      if (profileReply.ok && profileReply.value) {
        const list = Array.isArray(profileReply.value)
          ? profileReply.value
          : typeof profileReply.value === 'object' &&
              Array.isArray(
                (profileReply.value as { profiles?: unknown }).profiles,
              )
            ? (
                profileReply.value as {
                  profiles: Array<{
                    cryptoUserId?: string;
                    accountId?: string;
                    userId?: string;
                    name?: string | null;
                    email?: string | null;
                  }>;
                }
              ).profiles
            : [];
        for (const item of list as Array<{
          cryptoUserId?: string;
          accountId?: string;
          userId?: string;
          name?: string | null;
          email?: string | null;
        }>) {
          const key = item.cryptoUserId ?? item.accountId ?? item.userId;
          if (key) {
            profiles.set(key.toLowerCase(), {
              ...(item.name ? { name: item.name } : {}),
              ...(item.email ? { email: item.email } : {}),
            });
          }
        }
      }

      const memberByMembership = new Map<
        string,
        {
          membershipId: string;
          userId: string;
          role: 'owner' | 'admin' | 'member' | 'guest';
          revoked: boolean;
          deviceCount: number;
        }
      >();
      if (inspected?.members instanceof Map) {
        for (const [mid, m] of inspected.members.entries()) {
          const midLower = mid.toLowerCase();
          const uidBytes = m.userId?.toBytes?.();
          const uid = uidBytes ? bytesToHex(uidBytes) : midLower;
          memberByMembership.set(midLower, {
            membershipId: midLower,
            userId: uid.toLowerCase(),
            role: mapMemberRole(m.role),
            revoked: false,
            deviceCount: 0,
          });
        }
      }

      // Names come only from the workspace's own notes and this phone's own facts, never
      // from labels the server stores. A note may have been written by another member or
      // device, so a name taken from one is marked.
      const notes = await (deps.notes?.read(workspaceId) ??
        Promise.resolve(new Map()));
      const ownLabel = await deps.notes?.requestLabel();
      const devices: Array<{
        deviceId: string;
        accountId: string;
        label: string;
        kind: 'desktop' | 'mobile' | 'machine' | 'web' | 'unknown';
        isCurrent: boolean;
        revoked: boolean;
        safetyNumber: string;
        labelFromNote?: true;
        approvedAt?: number;
      }> = [];
      if (inspected?.devices instanceof Map) {
        for (const [deviceIdHex, d] of inspected.devices.entries()) {
          const midBytes = d.membershipId?.toBytes?.();
          const midHex = midBytes ? bytesToHex(midBytes).toLowerCase() : '';
          const member = memberByMembership.get(midHex);
          if (member) {
            member.deviceCount += 1;
          }
          const safetyNumber = /^[0-9a-f]{64}$/i.test(deviceIdHex)
            ? formatSafetyNumber(hexToBytes(deviceIdHex))
            : material.safetyNumber;
          const isCurrent =
            deviceIdHex.toLowerCase() === material.deviceId.toLowerCase();
          const note = isCurrent
            ? undefined
            : (notes.get(deviceIdHex.toLowerCase()) as
                { label?: string; approvedAt?: number } | undefined);
          const fallback = d.machineId
            ? d.machineId
            : isCurrent
              ? (ownLabel ?? 'This Device')
              : `Device ${deviceIdHex.slice(0, 8)}`;
          const label = note?.label ?? fallback;
          devices.push({
            deviceId: deviceIdHex,
            accountId: member?.membershipId ?? (midHex || accountId),
            label,
            kind: mapDeviceKind(d.kind),
            isCurrent,
            revoked: false,
            safetyNumber,
            ...(note?.label ? { labelFromNote: true as const } : {}),
            ...(note?.approvedAt ? { approvedAt: note.approvedAt } : {}),
          });
        }
      }

      const members = [...memberByMembership.values()].map((m) => {
        const profile = profiles.get(m.userId);
        return {
          accountId: m.membershipId,
          ...(profile?.name ? { name: profile.name } : {}),
          ...(profile?.email ? { email: profile.email } : {}),
          role: m.role,
          deviceCount: m.deviceCount,
          revoked: m.revoked,
        };
      });

      const currentEpoch = Number(inspected?.epoch?.number ?? material.epoch);
      const deliverySummary = await queryMailboxBatchDeliverySummary(
        deps.bridge,
        {
          workspaceId,
          credential: material.deviceCredential,
          genesisHash: material.genesisHash,
          epoch: currentEpoch,
          recipientDeviceIds: devices
            .filter((d) => !d.revoked)
            .map((d) => d.deviceId),
        },
      ).catch(() => undefined);

      return {
        workspaceId,
        genesisHash: material.genesisHash,
        epoch: currentEpoch,
        ownDeviceId: material.deviceId,
        safetyNumber: material.safetyNumber,
        devices,
        members,
        ...(deliverySummary ? { deliverySummary } : {}),
      };
    },

    async e2eeLedgerHistory({ workspaceId, mode }) {
      const material = deps.session.requireUnlocked(workspaceId);
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const view = material.verifiedLedger as any;
      const totalLength = Number(view.length);
      const headHash = bytesToHex(view.head.toBytes());
      const stateDigestRes = e2eeProtocol.ledgerStateDigest(view);
      if (stateDigestRes._tag !== 'Success') {
        throw new ContractError('e2ee_ledger_state_digest_failed', false);
      }
      const expectedStateDigest = bytesToHex(stateDigestRes.success.toBytes());
      const [profiles, notes] = await Promise.all([
        fetchMemberProfiles(deps.bridge, workspaceId),
        deps.notes?.read(workspaceId) ?? Promise.resolve(new Map()),
      ]);

      if (mode === 'audit') {
        // Explicit full replay from genesis against the pinned verified endpoint.
        // Never mutates local pins, caches, or runtime state.
        const checkpoint = { length: totalLength, headHash };
        let auditedView: any = undefined;
        const allRecords: Uint8Array[] = [];
        const allRecordsHex: string[] = [];
        let cursor: string | undefined;
        for (let pageIndex = 0; pageIndex < 256; pageIndex += 1) {
          const reply = await deps.bridge.cloud({
            transport: 'convex',
            kind: 'action',
            path: 'e2eeWorkspaces:history',
            workspaceId,
            args: {
              workspaceId,
              ...(material.deviceCredential
                ? { credential: material.deviceCredential }
                : {}),
              checkpoint,
              ...(cursor ? { cursor } : {}),
            },
          });
          if (!reply.ok || !reply.value || typeof reply.value !== 'object') {
            throw new ContractError(
              reply.errorCode ?? 'e2ee_audit_fetch_failed',
              true,
            );
          }
          const page = reply.value as {
            genesisHash?: string;
            checkpoint?: { length?: number; headHash?: string };
            recordsHex?: string[];
            nextCursor?: string | null;
          };
          if (
            !page.genesisHash ||
            page.genesisHash.toLowerCase() !==
              material.genesisHash.toLowerCase() ||
            page.checkpoint?.length !== checkpoint.length ||
            page.checkpoint?.headHash?.toLowerCase() !==
              checkpoint.headHash.toLowerCase()
          ) {
            throw new ContractError('e2ee_audit_endpoint_conflict', false);
          }
          if (!Array.isArray(page.recordsHex) || page.recordsHex.length === 0) {
            throw new ContractError('e2ee_audit_empty_page', false);
          }
          const pageBytes = page.recordsHex.map((hex) => hexToBytes(hex));
          const pageEndLength = allRecords.length + pageBytes.length;
          const pageEndHead = bytesToHex(
            e2eeProtocol.hashRecordBytes(pageBytes.at(-1)!).toBytes(),
          );
          const checked = await verifyLedgerRecords(upstream, {
            genesisHash: material.genesisHash,
            records: pageBytes,
            checkpoint: { length: pageEndLength, headHash: pageEndHead },
            base: auditedView,
          });
          if (!checked.ok) {
            if (checked.failure?.code === 'upgrade-required') {
              throw new ContractError('e2ee_audit_upgrade_required', false);
            }
            throw new ContractError(
              `e2ee_audit_verify_failed_${checked.failure?.code ?? 'unknown'}`,
              false,
            );
          }
          auditedView = checked.view;
          allRecords.push(...pageBytes);
          allRecordsHex.push(...page.recordsHex);
          if (page.nextCursor === null || page.nextCursor === undefined) {
            break;
          }
          if (page.nextCursor === cursor) {
            throw new ContractError('e2ee_audit_cursor_conflict', false);
          }
          cursor = page.nextCursor;
        }
        if (
          !auditedView ||
          Number(auditedView.length) !== totalLength ||
          bytesToHex(auditedView.head.toBytes()).toLowerCase() !==
            headHash.toLowerCase()
        ) {
          throw new ContractError('e2ee_audit_endpoint_conflict', false);
        }
        const auditedDigest = e2eeProtocol.ledgerStateDigest(auditedView);
        if (
          auditedDigest._tag !== 'Success' ||
          bytesToHex(auditedDigest.success.toBytes()).toLowerCase() !==
            expectedStateDigest.toLowerCase()
        ) {
          throw new ContractError('e2ee_audit_state_conflict', false);
        }
        const records = projectLedgerHistoryRecords(upstream, {
          view: auditedView,
          records: allRecords,
          recordsHex: allRecordsHex,
          profiles,
          notes,
        });
        return {
          workspaceId,
          genesisHash: material.genesisHash,
          headHash,
          totalLength,
          records,
          auditedFullHistory: true,
          stateDigest: expectedStateDigest,
        };
      }

      // Local mode: return only locally retained verified records without network history fetch.
      const known = await deps.session.getKnownLedger(workspaceId);
      const localRecords = known?.records ?? [];
      const localRecordsHex = known?.recordsHex ?? [];
      const records = projectLedgerHistoryRecords(upstream, {
        view,
        records: localRecords,
        recordsHex: localRecordsHex,
        ...(known?.recordPositions
          ? { recordPositions: known.recordPositions }
          : {}),
        profiles,
        notes,
      });
      return {
        workspaceId,
        genesisHash: material.genesisHash,
        headHash,
        totalLength,
        records,
        auditedFullHistory: records.length >= totalLength && totalLength > 0,
        stateDigest: expectedStateDigest,
      };
    },

    async e2eeManageAction({ workspaceId, action, targetId }) {
      let material = deps.session.requireUnlocked(workspaceId);
      // Best-effort refresh to latest ledger head before signing Tag 7/8/12 or deleting (prevents stale_head).
      await deps.session.refreshWorkspaceLedger(workspaceId).catch(() => {});
      material = deps.session.requireUnlocked(workspaceId);

      if (action === 'delete_workspace') {
        const view = material.verifiedLedger as {
          inspectState?: () => {
            devices?: Map<string, any>;
            members?: Map<string, any>;
          };
        };
        const state = view?.inspectState?.();
        const ownDevice = state?.devices?.get(material.deviceId.toLowerCase());
        const ownMembershipIdHex = ownDevice?.membershipId?.toBytes
          ? bytesToHex(ownDevice.membershipId.toBytes())
          : undefined;
        const ownMember = ownMembershipIdHex
          ? state?.members?.get(ownMembershipIdHex)
          : undefined;
        if (!ownMember || ownMember.role !== 'owner') {
          throw new ContractError(
            'e2ee_delete_owner_only',
            false,
            'Only the workspace owner can delete an encrypted workspace',
          );
        }
        const reply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'action',
          path: 'e2eeWorkspaces:deleteWorkspace',
          workspaceId,
          args: { workspaceId },
        });
        if (!reply.ok) {
          if (reply.errorCode === 'workspace_deletion_in_progress') {
            throw new ContractError('workspace_deletion_in_progress', true);
          }
          throw new ContractError(
            reply.errorCode ?? 'e2ee_delete_workspace_failed',
            false,
          );
        }
        const value =
          reply.value && typeof reply.value === 'object'
            ? (reply.value as { deleted?: unknown })
            : undefined;
        if (value?.deleted !== true) {
          throw new ContractError('e2ee_delete_workspace_failed', false);
        }
        await deps.bridge
          .custody({
            operation: 'clearScope',
            accountId: material.accountId,
            workspaceId,
          })
          .catch(() => {});
        deps.session.forgetDeletedWorkspace(workspaceId);
        return { ok: true, status: 'deleted' };
      }

      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol, e2eeHost } = upstream;
      assertDistinctDeviceSeeds(material.seeds);
      const credential = material.deviceCredential;
      if (!credential) {
        throw new ContractError('e2ee_device_credential_missing', false);
      }
      // The server stages keys for a plain rotation only while the ledger asks for
      // one, and a rotation must not commit without staged keys.
      if (
        action === 'rotate_epoch' &&
        !(material.verifiedLedger as any).inspectState().epoch.rotationRequired
      ) {
        return {
          ok: true,
          epoch: material.epoch,
          status: 'rotation_not_required',
        };
      }
      // Staging binds to the server's current head, so due prefixes are appended first.
      await appendDueWriterPrefixes(deps.bridge, upstream, material);

      const nextEpoch = material.epoch + 1;
      const nextKey = randomBytes(32);
      let keepKey = false;
      const isActive = () => {
        try {
          return deps.session.requireUnlocked(workspaceId) === material;
        } catch {
          return false;
        }
      };
      try {
        const rotation = await signRotation(upstream, material, {
          action,
          targetId,
          nextEpoch,
          nextKey,
        });
        const { ledger, record, recordHash, commitment, epochKey } = rotation;

        // One envelope for every device active after the record, this one included:
        // its own copy recovers the key when the commit's reply is lost.
        const recipients = [
          ...(ledger.inspectState().devices as Map<string, unknown>).keys(),
        ].sort();
        const envelopes: { recipient: string; frame: Uint8Array }[] = [];
        for (const recipient of recipients) {
          const sealed = await sealEpochEnvelopeForRecipient(upstream, {
            material,
            recipientDeviceIdHex: recipient,
            epoch: nextEpoch,
            epochKey,
            ledger,
          });
          envelopes.push({ recipient, frame: hexToBytes(sealed.frameHex) });
        }
        const stagedKey = {
          genesis: material.genesisHash.toLowerCase(),
          epoch: nextEpoch,
          commitment,
          recordHash,
        };
        const group = e2eeHost.ownEpochStagedGroup({
          ...stagedKey,
          record,
          envelopes,
        });
        if (
          group._tag !== 'Success' ||
          e2eeProtocol.authenticateEpochStagedGroup(ledger, group.success, true)
            ._tag !== 'Success'
        ) {
          throw new ContractError('e2ee_epoch_staging_invalid_group', false);
        }

        const cleanup = async () => {
          const latest = await deps.session
            .refreshWorkspaceLedger(workspaceId)
            .catch(() => undefined);
          const winner = (
            latest?.material.verifiedLedger as any
          )?.inspectState().epoch;
          const winning =
            winner?.number === nextEpoch
              ? bytesToHex(winner.keyCommitment.toBytes())
              : undefined;
          await cleanupEpochStagedGroup(deps.bridge, upstream, {
            workspaceId,
            credential,
            key: stagedKey,
            ...(winning && winning !== commitment
              ? { occupied: { epoch: nextEpoch, commitment: winning } }
              : {}),
          }).catch(() => {});
        };

        // Nothing has changed for anyone until the server holds every envelope.
        const staged = await stageEpochGroupBatch(deps.bridge, upstream, {
          workspaceId,
          credential,
          group: group.success,
          includeReadback: true,
        });
        const readback = staged.ok
          ? e2eeHost.decodeEpochStagedGroup(staged.group as any)
          : undefined;
        if (
          readback?._tag !== 'Success' ||
          !e2eeHost.sameEpochStagedGroup(readback.success, group.success)
        ) {
          await cleanup();
          throw new ContractError(
            staged.errorCode ?? 'e2ee_key_delivery_failed',
            true,
          );
        }

        const outcome = await commitRotation(deps, upstream, {
          workspaceId,
          record,
          recordHash,
        });
        if (outcome.status === 'refused') await cleanup();
        if (outcome.status !== 'committed') {
          throw new ContractError(outcome.code, true);
        }

        // After a switch or a halt the material is wiped: write nothing. The staged
        // copy restores the key on the next activation.
        if (isActive()) {
          // A refresh may have moved past this record already; never move back.
          const advanced = material.ledgerPosition < rotation.position;
          if (advanced) {
            material.verifiedLedger = ledger;
            material.epoch = nextEpoch;
            material.ledgerPosition = rotation.position;
            material.ledgerHead = recordHash;
          }
          material.epochKeys.set(nextEpoch, nextKey);
          keepKey = true;
          const persistedLedger = advanced
            ? deps.session.rememberCommitted(material, record)
            : undefined;
          await sealMaterial(deps.bridge, material).catch(() => {});
          if (persistedLedger) {
            await persistedLedger;
          }
        }

        // Released iOS versions cannot read staged groups; they read the mailbox.
        const peers = envelopes.filter(
          (row) => row.recipient !== material.deviceId.toLowerCase(),
        );
        if (peers.length <= MAILBOX_COPY_LIMIT) {
          for (let at = 0; at < peers.length; at += MAILBOX_COPY_BATCH) {
            await Promise.all(
              peers.slice(at, at + MAILBOX_COPY_BATCH).map((row) =>
                deps.bridge
                  .cloud({
                    transport: 'convex',
                    kind: 'mutation',
                    path: 'e2eeMailbox:put',
                    workspaceId,
                    args: {
                      workspaceId,
                      credential,
                      id: bytesToHex(randomBytes(16)),
                      frameHex: bytesToHex(row.frame),
                    },
                  })
                  .catch(() => undefined),
              ),
            );
          }
        }
        if (isActive()) deps.session.installUnlockedMaterial(material);
      } finally {
        if (!keepKey) nextKey.fill(0);
      }

      return {
        ok: true,
        epoch: nextEpoch,
        status:
          action === 'revoke_device'
            ? 'device_revoked_and_rotated'
            : action === 'revoke_member'
              ? 'member_removed_and_rotated'
              : 'epoch_rotated',
      };
    },

    async e2eeRecovery(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }

      if (params.operation === 'vaultPlan') {
        return handleVaultPlan(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultSetup') {
        return handleVaultSetup(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultListPasskeys') {
        return handleVaultListPasskeys(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultAddPasskey') {
        return handleVaultAddPasskey(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultRemovePasskey') {
        return handleVaultRemovePasskey(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultSetPassword') {
        return handleVaultSetPassword(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultRemovePassword') {
        return handleVaultRemovePassword(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultSaveFile') {
        return handleVaultSaveFile(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultReplace') {
        return handleVaultReplace(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultContinueReplacement') {
        return handleVaultContinueReplacement(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultAbandonReplacement') {
        return handleVaultAbandonReplacement(
          { session: deps.session, bridge: deps.bridge, accountId },
          params,
        );
      }
      if (params.operation === 'vaultSecurityEvents') {
        return handleVaultSecurityEvents({
          session: deps.session,
          bridge: deps.bridge,
          accountId,
        });
      }
      if (params.operation === 'vaultRestore') {
        // Auto-detect legacy iOS v2 `.lodykey.json` files passed via `fileBase64`
        // so a single file picker seamlessly supports both upstream vault-v1
        // binary recovery files and legacy `.lodykey.json` bundles.
        if (params.fileBase64 && !params.bundleJson) {
          try {
            const rawText = new TextDecoder('utf-8', { fatal: true }).decode(
              base64ToBytes(params.fileBase64),
            );
            const trimmed = rawText.trimStart();
            if (trimmed.startsWith('{')) {
              const maybeLegacy = JSON.parse(trimmed) as {
                v?: unknown;
                kind?: unknown;
              };
              if (
                maybeLegacy.v === 2 &&
                maybeLegacy.kind === 'lody-e2ee-recovery-bundle'
              ) {
                params = {
                  ...params,
                  operation: 'restore',
                  bundleJson: rawText,
                };
              }
            }
          } catch {
            // Not UTF-8 JSON — proceed as upstream binary vault-v1 recovery file.
          }
        }
        if (params.operation === 'vaultRestore') {
          return handleVaultRestore(
            { session: deps.session, bridge: deps.bridge, accountId },
            params,
          );
        }
      }

      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;

      if (params.operation === 'export') {
        if (!params.workspaceId) {
          throw new ContractError('e2ee_workspace_required', false);
        }
        const material = deps.session.requireUnlocked(params.workspaceId);
        const recoveryPkg = await Effect.runPromise(
          e2eeProtocol.generateRecoveryPackage({
            accountId,
            workspaceId: params.workspaceId,
            genesisHash: material.genesisHash,
          }) as Effect.Effect<any, unknown, never>,
        );
        try {
          const epochKeysBase64: Record<string, string> = {};
          for (const [ep, bytes] of material.epochKeys.entries()) {
            epochKeysBase64[String(ep)] = bytesToBase64(bytes);
          }
          const epochEnvelopesRecord: Record<
            string,
            { senderDeviceId: string; frameBase64: string }
          > = {};
          if (material.epochEnvelopes) {
            for (const [ep, env] of material.epochEnvelopes.entries()) {
              epochEnvelopesRecord[String(ep)] = {
                senderDeviceId: env.senderDeviceId,
                frameBase64: bytesToBase64(env.frame),
              };
            }
          }
          // If this device unlocked via mailbox envelope rather than raw epochKeys,
          // open the active epoch key via readFreshEpochKey so the exported bundle
          // can restore directly on a fresh device.
          if (!epochKeysBase64[String(material.epoch)]) {
            const activeEpochKey = await Effect.runPromise(
              readFreshEpochKey(upstream, material, material.epoch),
            ).catch(() => undefined);
            const activeBytes = (
              activeEpochKey as { toBytes?: () => Uint8Array } | undefined
            )?.toBytes?.();
            if (
              activeBytes instanceof Uint8Array &&
              activeBytes.length === 32
            ) {
              epochKeysBase64[String(material.epoch)] =
                bytesToBase64(activeBytes);
            }
          }
          const exported = await encryptRecoveryEnvelope(
            {
              formatVersion: recoveryPkg.formatVersion,
              workspaceId: params.workspaceId,
              genesisHash: material.genesisHash,
              deviceId: recoveryPkg.deviceId,
              signatureSeedBase64: bytesToBase64(recoveryPkg.signatureSeed),
              encryptionPrivateBase64: bytesToBase64(
                recoveryPkg.encryptionPrivate,
              ),
              transportPrivateBase64: bytesToBase64(
                recoveryPkg.transportPrivate,
              ),
              credentialSecretBase64: bytesToBase64(
                recoveryPkg.credentialSecret,
              ),
              ...(material.deviceCredential
                ? { deviceCredential: material.deviceCredential }
                : {}),
              epochKeysBase64,
              ...(Object.keys(epochEnvelopesRecord).length > 0
                ? { epochEnvelopes: epochEnvelopesRecord }
                : {}),
              deviceSeeds: {
                signatureSeedBase64: bytesToBase64(
                  material.seeds.signatureSeed,
                ),
                encryptionSeedBase64: bytesToBase64(
                  material.seeds.encryptionSeed,
                ),
                transportSeedBase64: bytesToBase64(
                  material.seeds.transportSeed,
                ),
                deviceId: material.deviceId,
              },
            },
            params.password ?? '',
          );
          return {
            ok: true,
            workspaceId: params.workspaceId,
            genesisHash: material.genesisHash,
            bundleJson: exported.bundleJson,
            fileName: exported.fileName,
            summary: `Epoch ${material.epoch} · ${material.safetyNumber}`,
          };
        } finally {
          e2eeProtocol.wipeRecoveryPackage(recoveryPkg);
        }
      }

      if (!params.bundleJson) {
        return { ok: false, errorCode: 'e2ee_recovery_bundle_required' };
      }

      let decrypted: {
        envelope: EncryptedRecoveryEnvelope;
        payload: DecryptedRecoveryPayload;
      };
      try {
        decrypted = await decryptRecoveryEnvelope(
          params.bundleJson,
          params.password ?? '',
        );
      } catch (err) {
        return {
          ok: false,
          errorCode:
            err instanceof ContractError
              ? err.code
              : 'e2ee_recovery_decrypt_failed',
        };
      }

      const { envelope, payload } = decrypted;
      if (params.workspaceId && params.workspaceId !== payload.workspaceId) {
        return { ok: false, errorCode: 'e2ee_recovery_workspace_mismatch' };
      }

      if (params.operation === 'verify') {
        return {
          ok: true,
          workspaceId: payload.workspaceId,
          genesisHash: payload.genesisHash,
          summary: `Verified · ${payload.genesisHash.slice(0, 16)}…`,
        };
      }

      // operation === 'restore': fetch full paginated signed ledger history via shared helper,
      // verify with upstream verifyLedger, validate derived deviceId, seal KEK custody (preserving
      // deviceCredential!), and unlock (falling back to e2eeMailbox:fetch if latest epoch key is remote).
      const fetched = await fetchAndVerifyWorkspaceLedger(
        deps.bridge,
        upstream,
        {
          workspaceId: payload.workspaceId,
          credential: payload.deviceCredential,
          expectedGenesisHash: payload.genesisHash,
        },
      );
      if (!fetched.ok) {
        return {
          ok: false,
          errorCode:
            fetched.errorCode === 'e2ee_genesis_mismatch'
              ? 'e2ee_recovery_genesis_mismatch'
              : fetched.errorCode,
        };
      }
      const verifiedLedger = fetched.verifiedLedger;

      const seeds: DeviceKeyTriad = payload.deviceSeeds
        ? {
            signatureSeed: base64ToBytes(
              payload.deviceSeeds.signatureSeedBase64,
            ),
            encryptionSeed: base64ToBytes(
              payload.deviceSeeds.encryptionSeedBase64,
            ),
            transportSeed: base64ToBytes(
              payload.deviceSeeds.transportSeedBase64,
            ),
          }
        : {
            signatureSeed: base64ToBytes(payload.signatureSeedBase64),
            encryptionSeed: base64ToBytes(payload.encryptionPrivateBase64),
            transportSeed: base64ToBytes(
              payload.transportPrivateBase64,
            ).subarray(16),
          };
      assertDistinctDeviceSeeds(seeds);
      const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
      if (keySetRes._tag !== 'Success') {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        return { ok: false, errorCode: 'e2ee_recovery_seeds_invalid' };
      }
      const restoredDeviceId = bytesToHex(keySetRes.success.deviceId);
      const safetyNumber = formatSafetyNumber(keySetRes.success.deviceId);

      const classification =
        typeof verifiedLedger.classifyDevice === 'function'
          ? verifiedLedger.classifyDevice(restoredDeviceId)
          : 'unknown';
      if (classification !== 'active') {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        return {
          ok: false,
          errorCode: `e2ee_recovery_device_${classification}`,
        };
      }

      const epochKeys = new Map<number, Uint8Array>();
      if (payload.epochKeysBase64) {
        for (const [epStr, b64] of Object.entries(payload.epochKeysBase64)) {
          const ep = Number(epStr);
          const bytes = base64ToBytes(b64);
          if (Number.isInteger(ep) && ep >= 0 && bytes.length === 32) {
            epochKeys.set(ep, bytes);
          }
        }
      } else if (payload.epoch0Base64) {
        const bytes = base64ToBytes(payload.epoch0Base64);
        if (bytes.length === 32) epochKeys.set(0, bytes);
      }
      const epochEnvelopes = new Map<number, VerifiedEpochEnvelopeRecord>();
      if (payload.epochEnvelopes) {
        for (const [epStr, env] of Object.entries(payload.epochEnvelopes)) {
          const ep = Number(epStr);
          if (
            Number.isInteger(ep) &&
            ep >= 0 &&
            env?.senderDeviceId &&
            env.frameBase64
          ) {
            epochEnvelopes.set(ep, {
              senderDeviceId: env.senderDeviceId,
              frame: base64ToBytes(env.frameBase64),
            });
          }
        }
      }

      const currentEpoch = fetched.epoch;
      const epochKeysBase64: Record<string, string> = {};
      for (const [ep, bytes] of epochKeys.entries()) {
        epochKeysBase64[String(ep)] = bytesToBase64(bytes);
      }

      await sealCustodySlot(deps.bridge, accountId, payload.workspaceId, {
        v: 2,
        workspaceId: payload.workspaceId,
        genesisHash: payload.genesisHash,
        deviceId: restoredDeviceId,
        safetyNumber,
        ...(payload.deviceCredential
          ? { deviceCredential: payload.deviceCredential }
          : {}),
        epoch: currentEpoch,
        ledgerPosition: fetched.ledgerPosition,
        ledgerHead: fetched.ledgerHead,
        signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
        encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
        transportSeedBase64: bytesToBase64(seeds.transportSeed),
        epochKeysBase64,
        ...(payload.epochEnvelopes
          ? { epochEnvelopes: payload.epochEnvelopes }
          : {}),
      });

      if (!epochKeys.has(currentEpoch) && !epochEnvelopes.has(currentEpoch)) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        for (const k of epochKeys.values()) k.fill(0);
        // Attempt mailbox fallback via activateWorkspace before failing.
        const activated = await deps.session.activateWorkspace(
          payload.workspaceId,
          accountId,
          payload.genesisHash,
        );
        if (activated.state === 'unlocked') {
          return {
            ok: true,
            workspaceId: payload.workspaceId,
            genesisHash: envelope.genesisHash,
            summary: `Restored · Epoch ${activated.epoch ?? currentEpoch}`,
          };
        }
        await deps.bridge
          .custody({
            operation: 'deleteSlot',
            accountId,
            workspaceId: payload.workspaceId,
            slot: 'device.sealed.v2',
          })
          .catch(() => {});
        return {
          ok: false,
          errorCode:
            activated.state === 'awaiting_keys'
              ? 'e2ee_recovery_missing_epoch_key'
              : (activated.reason ?? 'e2ee_recovery_missing_epoch_key'),
        };
      }

      deps.session.installUnlockedMaterial({
        workspaceId: payload.workspaceId,
        accountId,
        genesisHash: payload.genesisHash,
        deviceId: restoredDeviceId,
        safetyNumber,
        ...(payload.deviceCredential
          ? { deviceCredential: payload.deviceCredential }
          : {}),
        epoch: currentEpoch,
        ledgerPosition: fetched.ledgerPosition,
        ledgerHead: fetched.ledgerHead,
        seeds,
        verifiedLedger,
        epochKeys,
        ...(epochEnvelopes.size > 0 ? { epochEnvelopes } : {}),
      });

      return {
        ok: true,
        workspaceId: payload.workspaceId,
        genesisHash: envelope.genesisHash,
        summary: `Restored · Epoch ${currentEpoch}`,
      };
    },
  };

  return { handlers };
}
