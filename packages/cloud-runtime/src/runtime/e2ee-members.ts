import type { DeviceNotes } from './e2ee-device-notes.ts';
import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import type {
  E2eeInviteCreateParams,
  E2eeInviteCreateResult,
  E2eeInviteDecideParams,
  E2eeInviteDecideResult,
  E2eeInviteJoinParams,
  E2eeInviteJoinResult,
  E2eeInviteListPendingParams,
  E2eeInviteListPendingResult,
  E2eeInviteRevokeParams,
  E2eeInviteRevokeResult,
  E2eeMemberRetireParams,
  E2eeMemberRetireResult,
  E2eePendingJoinRequest,
  E2eeReplaceCheckpointParams,
  E2eeReplaceCheckpointResult,
  E2eeSeatBillingPreview,
} from '../contract/e2ee.ts';
import type { z } from 'zod/v4';
import { ContractError } from './channel.ts';
import { generateDeviceCredential } from './e2ee-cloud-adapter.ts';
import type { RuntimeContext } from './handlers/context.ts';
import {
  CUSTODY_SLOT_NAME,
  pendingMemberJoinSlotName,
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  openCustodySlot,
  openWithKek,
  readFreshEpochKey,
  sealCustodySlot,
  sealWithKek,
  withWorkspaceCustodyLock,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type WorkspaceKeyMaterial,
  appendLedgerRecord,
  retryLedgerConflict,
  sealEpochEnvelopeForRecipient,
} from './e2ee-session.ts';

type SealedDeviceStatePayload = Parameters<typeof sealCustodySlot>[3];

const MEMBER_LINK_SECRETS_SLOT = 'member.invite.secrets.v1';
const INVITE_TTL_MS = 48 * 60 * 60 * 1000;
const CUSTODY_IV_BYTES = 12;
const RECOVERY_PBKDF2_MIN_ITERATIONS = 100_000;

export type JoinRequestMacStatus = 'verified' | 'tampered' | 'unverified';

interface StoredLinkSecretEntry {
  linkSecret: string;
  genesisHash: string;
  createdAt: number;
  expiresAt: number;
}

interface SealedLinkSecretsPayload {
  v: 1;
  workspaceId: string;
  secrets: Record<string, StoredLinkSecretEntry>;
}

interface PendingMemberJoinPayload {
  v: 1;
  workspaceId: string;
  genesisHash: string;
  token: string;
  requestId: string;
  deviceId: string;
  safetyNumber: string;
  deviceCredential: string;
  signatureSeedBase64: string;
  encryptionSeedBase64: string;
  transportSeedBase64: string;
  keyPackageHex: string;
  expiresAt: number;
}

const pendingMemberJoinAad = (
  accountId: string,
  workspaceId: string,
  slot: string,
) => ['lody-ios-pending-member-join-v1', accountId, workspaceId, slot];

function hasInstalledEpochMaterial(
  slot: SealedDeviceStatePayload | undefined,
): boolean {
  return Boolean(
    slot &&
    !slot.pendingState &&
    (Object.keys(slot.epochKeysBase64 ?? {}).length > 0 ||
      Object.keys(slot.epochEnvelopes ?? {}).length > 0),
  );
}

async function sealPendingMemberJoin(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  slot: string,
  payload: PendingMemberJoinPayload,
): Promise<void> {
  const plaintext = new TextEncoder().encode(JSON.stringify(payload));
  let wrapped: Uint8Array;
  try {
    wrapped = await sealWithKek(
      bridge,
      accountId,
      pendingMemberJoinAad(accountId, workspaceId, slot),
      plaintext,
    );
  } finally {
    plaintext.fill(0);
  }
  const writeReply = await bridge.custody({
    operation: 'writeSlot',
    accountId,
    workspaceId,
    slot,
    dataBase64: bytesToBase64(wrapped),
  });
  if (!writeReply.ok) {
    throw new ContractError('e2ee_custody_write_failed', true);
  }
}

async function openPendingMemberJoin(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  slot: string,
): Promise<PendingMemberJoinPayload | undefined> {
  const slotReply = await bridge.custody({
    operation: 'readSlot',
    accountId,
    workspaceId,
    slot,
  });
  if (!slotReply.ok || !slotReply.dataBase64) return undefined;
  let decrypted: Uint8Array;
  try {
    decrypted = await openWithKek(
      bridge,
      accountId,
      pendingMemberJoinAad(accountId, workspaceId, slot),
      base64ToBytes(slotReply.dataBase64),
    );
  } catch (error) {
    if (
      error instanceof ContractError &&
      error.code !== 'e2ee_custody_corrupt'
    ) {
      throw error;
    }
    return undefined;
  }
  try {
    const parsed = JSON.parse(
      new TextDecoder().decode(decrypted),
    ) as PendingMemberJoinPayload;
    if (
      parsed.v !== 1 ||
      parsed.workspaceId !== workspaceId ||
      !parsed.token ||
      !parsed.requestId ||
      !parsed.deviceId ||
      !parsed.deviceCredential ||
      !parsed.keyPackageHex
    ) {
      return undefined;
    }
    return parsed;
  } catch {
    return undefined;
  } finally {
    decrypted.fill(0);
  }
}

async function deletePendingMemberJoin(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  slot: string,
): Promise<void> {
  try {
    await bridge.custody({
      operation: 'deleteSlot',
      accountId,
      workspaceId,
      slot,
    });
  } catch {
    // Best-effort cleanup.
  }
}

interface MemberOfferWire {
  version: 2;
  workspaceId: string;
  genesisHash: string;
  endorser: string;
  token: string;
  mode: 'email' | 'link';
  expiresAt: number;
  checkpointPosition: number;
  checkpointHash: string;
  signature?: string;
}

interface MemberRequestWire {
  id?: string;
  requestId: string;
  workspaceId: string;
  accountId: string;
  keyPackageHex: string;
  signingPublicKey?: string;
  source?: 'email' | 'link';
  state?: string;
  createdAt?: number;
  expiresAt: number;
  applicantName?: string;
  applicantEmail?: string;
  offer: MemberOfferWire;
  requestMac?: string | null;
}

interface SeatInvitePreviewWire {
  status?: string;
  interval?: string;
  unitAmount?: number | null;
  proratedAmount?: number | null;
  invoiceAt?: number | null;
  seatCount?: number;
  nextSeatCount?: number;
  currency?: string;
  paymentAction?: string;
}

function normalizeSeatPreview(
  raw: SeatInvitePreviewWire | undefined,
): z.input<typeof E2eeSeatBillingPreview> | undefined {
  if (!raw || (raw.status !== 'billed' && raw.status !== 'not_billed')) {
    return undefined;
  }
  const interval =
    raw.interval === 'month' || raw.interval === 'year'
      ? raw.interval
      : undefined;
  const paymentAction =
    raw.paymentAction === 'method_required' ||
    raw.paymentAction === 'payment_required' ||
    raw.paymentAction === 'refresh'
      ? raw.paymentAction
      : undefined;
  return {
    status: raw.status,
    ...(interval ? { interval } : {}),
    ...(typeof raw.unitAmount === 'number' && Number.isFinite(raw.unitAmount)
      ? { unitAmount: raw.unitAmount }
      : {}),
    ...(typeof raw.proratedAmount === 'number' &&
    Number.isFinite(raw.proratedAmount)
      ? { proratedAmount: raw.proratedAmount }
      : {}),
    ...(typeof raw.invoiceAt === 'number' && Number.isFinite(raw.invoiceAt)
      ? { invoiceAt: raw.invoiceAt }
      : {}),
    ...(typeof raw.seatCount === 'number' &&
    Number.isInteger(raw.seatCount) &&
    raw.seatCount >= 0
      ? { seatCount: raw.seatCount }
      : {}),
    ...(typeof raw.nextSeatCount === 'number' &&
    Number.isInteger(raw.nextSeatCount) &&
    raw.nextSeatCount >= 0
      ? { nextSeatCount: raw.nextSeatCount }
      : {}),
    ...(typeof raw.currency === 'string' && raw.currency.trim().length > 0
      ? { currency: raw.currency.trim() }
      : {}),
    ...(paymentAction ? { paymentAction } : {}),
  };
}

interface LedgerHistoryPageWire {
  genesisHash?: string;
  checkpoint?: { headHash: string; length: number };
  recordsHex?: string[];
  position?: number;
  headHash?: string;
  epoch?: number;
}

interface PairingApprovalClaimWire {
  status?: string;
  approvals?: Array<{
    approvalHex?: string;
    approvalTagHex?: string;
    invitations?: Array<{
      workspaceId?: string;
      genesisHash?: string;
      admissionRecordHex?: string;
    }>;
  }>;
  epochKeyBase64?: string;
}

interface EncryptedRecoveryBundleWire {
  v: 1;
  workspaceId: string;
  genesisHash: string;
  saltBase64: string;
  ivBase64: string;
  iterations?: number;
  ciphertextBase64: string;
}

interface DecryptedRecoveryPayload {
  workspaceId: string;
  genesisHash: string;
  epoch: number;
  epochKeyBase64: string;
  seedsBase64?: {
    signatureSeedBase64: string;
    encryptionSeedBase64: string;
    transportSeedBase64: string;
  };
}

export interface E2eeMembersDeps {
  bridge: E2eeHostBridge;
  e2ee: E2eeSessionController;
  getAccountId: () => string;
  loadUpstream?: () => Promise<UpstreamE2eeModule>;
  now?: () => number;
  /** Records who approved a device; absent in tests that do not need notes. */
  notes?: Pick<DeviceNotes, 'remember'>;
}

function randomHex(byteLength: number): string {
  return bytesToHex(crypto.getRandomValues(new Uint8Array(byteLength)));
}

function generateDistinctSeeds(): DeviceKeyTriad {
  const seeds: DeviceKeyTriad = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  assertDistinctDeviceSeeds(seeds);
  return seeds;
}

/**
 * Derives the canonical 32-byte device ID and key bundle from independent seeds
 * via upstream `e2eeProtocol.deriveDeviceKeySet`.
 */
function deriveCanonicalDeviceIdentity(
  upstream: UpstreamE2eeModule,
  seeds: DeviceKeyTriad,
): { deviceId: string; deviceIdBytes: Uint8Array } {
  assertDistinctDeviceSeeds(seeds);
  const res = upstream.e2eeProtocol.deriveDeviceKeySet(seeds);
  if (res._tag !== 'Success') {
    throw new ContractError('e2ee_device_key_derivation_failed', false);
  }
  const deviceIdBytes = res.success.deviceId as Uint8Array;
  if (
    !(deviceIdBytes instanceof Uint8Array) ||
    deviceIdBytes.byteLength !== 32
  ) {
    throw new ContractError('e2ee_invalid_device_id', false);
  }
  return {
    deviceId: bytesToHex(deviceIdBytes),
    deviceIdBytes,
  };
}

/**
 * Cryptographically verifies a signed ledger history page via upstream
 * `e2eeProtocol.verifyLedger`. Fails closed on any missing or invalid record.
 */
function verifySignedLedgerPage(
  upstream: UpstreamE2eeModule,
  page: LedgerHistoryPageWire | undefined,
  expectedGenesisHash: string,
): {
  verifiedLedger: unknown;
  ledgerHead: string;
  ledgerPosition: number;
  epoch: number;
} {
  if (
    !page ||
    !page.genesisHash ||
    page.genesisHash.toLowerCase() !== expectedGenesisHash.toLowerCase() ||
    !page.checkpoint?.headHash ||
    typeof page.checkpoint.length !== 'number' ||
    page.checkpoint.length < 1 ||
    !Array.isArray(page.recordsHex) ||
    page.recordsHex.length === 0
  ) {
    throw new ContractError('e2ee_invalid_ledger_page', false);
  }
  const anchorRes = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(page.genesisHash),
  );
  const tipHashRes = upstream.e2eeProtocol.Bytes.recordHash(
    hexToBytes(page.checkpoint.headHash),
  );
  if (anchorRes._tag !== 'Success' || tipHashRes._tag !== 'Success') {
    throw new ContractError('e2ee_invalid_ledger_anchor', false);
  }
  const records = page.recordsHex.map((h) => hexToBytes(h));
  const verifyRes = upstream.e2eeProtocol.verifyLedger({
    anchor: anchorRes.success,
    records,
    checkpoint: {
      head: tipHashRes.success,
      length: page.checkpoint.length,
    },
  });
  if (verifyRes._tag !== 'Success') {
    const upgradeHalt = upstream.e2eeCore.upgradeHaltOf?.(verifyRes.failure);
    if (upgradeHalt) {
      throw new ContractError('e2ee_upgrade_required', false);
    }
    throw new ContractError('e2ee_ledger_verification_failed', false);
  }
  const verifiedLedger = verifyRes.success;
  const inspected =
    typeof verifiedLedger.inspectState === 'function'
      ? verifiedLedger.inspectState()
      : undefined;
  const epoch =
    typeof inspected?.epoch === 'number' ? inspected.epoch : (page.epoch ?? 0);
  const ledgerPosition =
    typeof page.position === 'number' ? page.position : page.checkpoint.length;
  return {
    verifiedLedger,
    ledgerHead: page.checkpoint.headHash,
    ledgerPosition,
    epoch,
  };
}

function recoveryBundleAad(
  workspaceId: string,
  genesisHash: string,
): Uint8Array<ArrayBuffer> {
  const bytes = new TextEncoder().encode(
    JSON.stringify(['lody-e2ee-recovery-bundle-v1', workspaceId, genesisHash]),
  );
  const out = new Uint8Array(new ArrayBuffer(bytes.byteLength));
  out.set(bytes);
  return out;
}

/**
 * Authenticates and decrypts a password-protected recovery bundle JSON using
 * PBKDF2-SHA256 + AES-256-GCM bound to `(workspaceId, genesisHash)`.
 */
async function verifyAndDecryptRecoveryBundle(
  bundleJson: string,
  password: string | undefined,
  expectedWorkspaceId: string,
  expectedGenesisHash: string,
): Promise<{
  epoch: number;
  epochKeyBytes?: Uint8Array;
  epochKeysBase64?: Record<string, string>;
  epochEnvelopes?: Record<
    string,
    { senderDeviceId: string; frameBase64: string }
  >;
  seeds?: DeviceKeyTriad;
  deviceCredential?: string;
}> {
  if (!password || password.length === 0) {
    throw new ContractError('e2ee_recovery_password_required', false);
  }
  let rawParsed: Record<string, any>;
  try {
    rawParsed = JSON.parse(bundleJson) as Record<string, any>;
  } catch {
    throw new ContractError('e2ee_invalid_recovery_bundle', false);
  }
  if (
    !rawParsed ||
    rawParsed.workspaceId !== expectedWorkspaceId ||
    typeof rawParsed.genesisHash !== 'string' ||
    rawParsed.genesisHash.toLowerCase() !== expectedGenesisHash.toLowerCase()
  ) {
    throw new ContractError('e2ee_invalid_recovery_bundle', false);
  }

  // Support v2 `lody-e2ee-recovery-bundle` format (produced by e2eeCreateWorkspace & e2eeRecovery export).
  if (rawParsed.v === 2 && rawParsed.kind === 'lody-e2ee-recovery-bundle') {
    const kdf = rawParsed.kdf as
      { saltBase64?: string; iterations?: number } | undefined;
    const cipher = rawParsed.cipher as
      { ivBase64?: string; ciphertextBase64?: string } | undefined;
    if (
      typeof rawParsed.deviceId !== 'string' ||
      !kdf?.saltBase64 ||
      !cipher?.ivBase64 ||
      !cipher?.ciphertextBase64
    ) {
      throw new ContractError('e2ee_invalid_recovery_bundle', false);
    }
    const salt = base64ToBytes(kdf.saltBase64);
    const iv = base64ToBytes(cipher.ivBase64);
    const ciphertext = base64ToBytes(cipher.ciphertextBase64);
    const iterations = kdf.iterations ?? 210_000;
    const normalizedPassword = password.normalize('NFC').trim();
    const rawTrimmedPassword = password.trim();
    const aad = new TextEncoder().encode(
      JSON.stringify([
        'lody-e2ee-recovery-file/v2',
        rawParsed.workspaceId,
        rawParsed.genesisHash,
        rawParsed.deviceId,
      ]),
    );
    const attemptDecryptV2 = async (
      passphrase: string,
    ): Promise<Uint8Array> => {
      const passwordBytes = new TextEncoder().encode(passphrase);
      try {
        const baseKey = await crypto.subtle.importKey(
          'raw',
          passwordBytes,
          'PBKDF2',
          false,
          ['deriveKey'],
        );
        const aesKey = await crypto.subtle.deriveKey(
          {
            name: 'PBKDF2',
            salt: new Uint8Array(salt),
            iterations,
            hash: 'SHA-256',
          },
          baseKey,
          { name: 'AES-GCM', length: 256 },
          false,
          ['decrypt'],
        );
        return new Uint8Array(
          await crypto.subtle.decrypt(
            { name: 'AES-GCM', iv: new Uint8Array(iv), additionalData: aad },
            aesKey,
            new Uint8Array(ciphertext),
          ),
        );
      } finally {
        passwordBytes.fill(0);
      }
    };
    let plainBytes: Uint8Array;
    try {
      plainBytes = await attemptDecryptV2(normalizedPassword);
    } catch {
      if (rawTrimmedPassword === normalizedPassword) {
        throw new ContractError('e2ee_recovery_decrypt_failed', false);
      }
      try {
        plainBytes = await attemptDecryptV2(rawTrimmedPassword);
      } catch {
        throw new ContractError('e2ee_recovery_decrypt_failed', false);
      }
    }
    try {
      const payload = JSON.parse(
        new TextDecoder().decode(plainBytes),
      ) as Record<string, any>;
      const seeds: DeviceKeyTriad | undefined = payload.deviceSeeds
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
        : payload.signatureSeedBase64 &&
            payload.encryptionPrivateBase64 &&
            payload.transportPrivateBase64
          ? {
              signatureSeed: base64ToBytes(payload.signatureSeedBase64),
              encryptionSeed: base64ToBytes(payload.encryptionPrivateBase64),
              transportSeed: base64ToBytes(
                payload.transportPrivateBase64,
              ).subarray(16),
            }
          : undefined;
      const epochKeysBase64: Record<string, string> = {};
      if (
        payload.epochKeysBase64 &&
        typeof payload.epochKeysBase64 === 'object'
      ) {
        Object.assign(epochKeysBase64, payload.epochKeysBase64);
      } else if (typeof payload.epoch0Base64 === 'string') {
        epochKeysBase64['0'] = payload.epoch0Base64;
      }
      const epochs = Object.keys(epochKeysBase64)
        .map(Number)
        .filter((n) => Number.isInteger(n) && n >= 0)
        .sort((a, b) => b - a);
      const latestEpoch = epochs[0] ?? 0;
      const latestKey =
        epochs.length > 0
          ? base64ToBytes(epochKeysBase64[String(latestEpoch)]!)
          : undefined;
      return {
        epoch: latestEpoch,
        ...(latestKey && latestKey.length === 32
          ? { epochKeyBytes: latestKey }
          : {}),
        ...(Object.keys(epochKeysBase64).length > 0 ? { epochKeysBase64 } : {}),
        ...(payload.epochEnvelopes
          ? { epochEnvelopes: payload.epochEnvelopes }
          : {}),
        ...(seeds ? { seeds } : {}),
        ...(typeof payload.deviceCredential === 'string' &&
        payload.deviceCredential
          ? { deviceCredential: payload.deviceCredential }
          : {}),
      };
    } finally {
      plainBytes.fill(0);
    }
  }

  const parsed = rawParsed as EncryptedRecoveryBundleWire;
  if (
    parsed.v !== 1 ||
    typeof parsed.saltBase64 !== 'string' ||
    typeof parsed.ivBase64 !== 'string' ||
    typeof parsed.ciphertextBase64 !== 'string'
  ) {
    throw new ContractError('e2ee_invalid_recovery_bundle', false);
  }
  const salt = base64ToBytes(parsed.saltBase64);
  const iv = base64ToBytes(parsed.ivBase64);
  const ciphertext = base64ToBytes(parsed.ciphertextBase64);
  const iterations = parsed.iterations ?? RECOVERY_PBKDF2_MIN_ITERATIONS;
  if (
    salt.byteLength < 16 ||
    iv.byteLength !== 12 ||
    ciphertext.byteLength <= 16 ||
    !Number.isSafeInteger(iterations) ||
    iterations < RECOVERY_PBKDF2_MIN_ITERATIONS
  ) {
    throw new ContractError('e2ee_invalid_recovery_bundle', false);
  }
  const passwordBytes = new TextEncoder().encode(password);
  try {
    const baseKey = await crypto.subtle.importKey(
      'raw',
      passwordBytes,
      'PBKDF2',
      false,
      ['deriveKey'],
    );
    const aesKey = await crypto.subtle.deriveKey(
      {
        name: 'PBKDF2',
        salt: salt as Uint8Array<ArrayBuffer>,
        iterations,
        hash: 'SHA-256',
      },
      baseKey,
      { name: 'AES-GCM', length: 256 },
      false,
      ['decrypt'],
    );
    let decrypted: Uint8Array;
    try {
      decrypted = new Uint8Array(
        await crypto.subtle.decrypt(
          {
            name: 'AES-GCM',
            iv: iv as Uint8Array<ArrayBuffer>,
            additionalData: recoveryBundleAad(
              expectedWorkspaceId,
              expectedGenesisHash,
            ),
          },
          aesKey,
          ciphertext as Uint8Array<ArrayBuffer>,
        ),
      );
    } catch {
      throw new ContractError('e2ee_recovery_bundle_auth_failed', false);
    }
    try {
      const payload = JSON.parse(
        new TextDecoder().decode(decrypted),
      ) as DecryptedRecoveryPayload;
      if (
        !payload ||
        payload.workspaceId !== expectedWorkspaceId ||
        typeof payload.genesisHash !== 'string' ||
        payload.genesisHash.toLowerCase() !==
          expectedGenesisHash.toLowerCase() ||
        typeof payload.epochKeyBase64 !== 'string'
      ) {
        throw new ContractError('e2ee_invalid_recovery_bundle', false);
      }
      const epochKeyBytes = base64ToBytes(payload.epochKeyBase64);
      if (epochKeyBytes.byteLength !== 32) {
        epochKeyBytes.fill(0);
        throw new ContractError('e2ee_invalid_recovery_bundle', false);
      }
      let seeds: DeviceKeyTriad | undefined;
      if (payload.seedsBase64) {
        seeds = {
          signatureSeed: base64ToBytes(payload.seedsBase64.signatureSeedBase64),
          encryptionSeed: base64ToBytes(
            payload.seedsBase64.encryptionSeedBase64,
          ),
          transportSeed: base64ToBytes(payload.seedsBase64.transportSeedBase64),
        };
        assertDistinctDeviceSeeds(seeds);
      }
      return {
        epoch: typeof payload.epoch === 'number' ? payload.epoch : 0,
        epochKeyBytes,
        seeds,
      };
    } finally {
      decrypted.fill(0);
    }
  } finally {
    passwordBytes.fill(0);
  }
}

function normalizeSafetyNumber(value: string): string {
  return value.replace(/[\s-]+/g, '').toUpperCase();
}

export async function deriveSafetyNumberFromHex(
  materialHex: string,
): Promise<string> {
  const encoded = new TextEncoder().encode(
    `lody-e2ee/safety-number/v1\0${materialHex}`,
  );
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', encoded));
  const groups: string[] = [];
  for (let i = 0; i < 6; i += 1) {
    const n =
      ((digest[i * 4]! << 24) |
        (digest[i * 4 + 1]! << 16) |
        (digest[i * 4 + 2]! << 8) |
        digest[i * 4 + 3]!) >>>
      0;
    groups.push(String(n % 100000).padStart(5, '0'));
  }
  return groups.join(' ');
}

function secretSlotAad(
  accountId: string,
  workspaceId: string,
): Uint8Array<ArrayBuffer> {
  const bytes = new TextEncoder().encode(
    JSON.stringify([
      'lody-ios-member-secrets-v1',
      accountId,
      workspaceId,
      MEMBER_LINK_SECRETS_SLOT,
    ]),
  );
  const out = new Uint8Array(new ArrayBuffer(bytes.byteLength));
  out.set(bytes);
  return out;
}

async function readLinkSecrets(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
): Promise<Record<string, StoredLinkSecretEntry>> {
  const slotReply = await bridge.custody({
    operation: 'readSlot',
    accountId,
    workspaceId,
    slot: MEMBER_LINK_SECRETS_SLOT,
  });
  if (!slotReply.ok || !slotReply.dataBase64) return {};
  const wrapped = base64ToBytes(slotReply.dataBase64);
  if (wrapped.byteLength <= CUSTODY_IV_BYTES + 16) {
    throw new ContractError('e2ee_custody_corrupt', false);
  }
  const kekReply = await bridge.custody({
    operation: 'getOrCreateKek',
    accountId,
  });
  if (!kekReply.ok || !kekReply.keyBase64) {
    throw new ContractError('e2ee_custody_kek_unavailable', false);
  }
  const rawKek = base64ToBytes(kekReply.keyBase64);
  if (rawKek.byteLength !== 32) {
    rawKek.fill(0);
    throw new ContractError('e2ee_custody_kek_invalid', false);
  }
  try {
    const key = await crypto.subtle.importKey(
      'raw',
      rawKek as Uint8Array<ArrayBuffer>,
      'AES-GCM',
      false,
      ['decrypt'],
    );
    const iv = new Uint8Array(wrapped.subarray(0, CUSTODY_IV_BYTES));
    const ciphertext = new Uint8Array(wrapped.subarray(CUSTODY_IV_BYTES));
    const decrypted = new Uint8Array(
      await crypto.subtle.decrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: secretSlotAad(accountId, workspaceId),
        },
        key,
        ciphertext,
      ),
    );
    try {
      const parsed = JSON.parse(
        new TextDecoder().decode(decrypted),
      ) as SealedLinkSecretsPayload;
      if (parsed.v !== 1 || parsed.workspaceId !== workspaceId) {
        throw new ContractError('e2ee_custody_corrupt', false);
      }
      return parsed.secrets ?? {};
    } finally {
      decrypted.fill(0);
    }
  } finally {
    rawKek.fill(0);
  }
}

async function writeLinkSecrets(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  secrets: Record<string, StoredLinkSecretEntry>,
): Promise<void> {
  const keys = Object.keys(secrets);
  if (keys.length === 0) {
    await bridge.custody({
      operation: 'deleteSlot',
      accountId,
      workspaceId,
      slot: MEMBER_LINK_SECRETS_SLOT,
    });
    return;
  }
  const kekReply = await bridge.custody({
    operation: 'getOrCreateKek',
    accountId,
  });
  if (!kekReply.ok || !kekReply.keyBase64) {
    throw new ContractError('e2ee_custody_kek_unavailable', false);
  }
  const rawKek = base64ToBytes(kekReply.keyBase64);
  if (rawKek.byteLength !== 32) {
    rawKek.fill(0);
    throw new ContractError('e2ee_custody_kek_invalid', false);
  }
  try {
    const key = await crypto.subtle.importKey(
      'raw',
      rawKek as Uint8Array<ArrayBuffer>,
      'AES-GCM',
      false,
      ['encrypt'],
    );
    const iv = crypto.getRandomValues(new Uint8Array(CUSTODY_IV_BYTES));
    const payload: SealedLinkSecretsPayload = {
      v: 1,
      workspaceId,
      secrets,
    };
    const plaintext = new TextEncoder().encode(JSON.stringify(payload));
    const ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: secretSlotAad(accountId, workspaceId),
        },
        key,
        plaintext,
      ),
    );
    plaintext.fill(0);
    const wrapped = new Uint8Array(CUSTODY_IV_BYTES + ciphertext.byteLength);
    wrapped.set(iv, 0);
    wrapped.set(ciphertext, CUSTODY_IV_BYTES);
    const reply = await bridge.custody({
      operation: 'writeSlot',
      accountId,
      workspaceId,
      slot: MEMBER_LINK_SECRETS_SLOT,
      dataBase64: bytesToBase64(wrapped),
    });
    if (!reply.ok) {
      throw new ContractError('e2ee_custody_write_failed', true);
    }
  } finally {
    rawKek.fill(0);
  }
}

async function deleteLinkSecret(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  token: string,
): Promise<void> {
  const existing = await readLinkSecrets(bridge, accountId, workspaceId);
  if (!(token in existing)) return;
  delete existing[token];
  await writeLinkSecrets(bridge, accountId, workspaceId, existing);
}

/**
 * Classifies a pending member join request using the real upstream 0.21
 * constant-time `verifyMemberJoinRequestMac` primitive.
 */
export function classifyJoinRequestMac(
  upstream: UpstreamE2eeModule,
  input: {
    localLinkSecret: string | undefined;
    workspaceId: string;
    genesisHash: string;
    token: string;
    keyPackageHex: string;
    requestMac: string | null | undefined;
  },
): JoinRequestMacStatus {
  if (!input.localLinkSecret) {
    return 'unverified';
  }
  const ok = upstream.e2eeMember.verifyMemberJoinRequestMac({
    linkSecret: input.localLinkSecret,
    workspaceId: input.workspaceId,
    genesisHash: input.genesisHash,
    token: input.token,
    keyPackageHex: input.keyPackageHex,
    requestMac: input.requestMac,
  });
  return ok ? 'verified' : 'tampered';
}

function parsePastedInviteInput(
  params: z.output<typeof E2eeInviteJoinParams>,
): {
  token?: string;
  memberOfferJson?: string;
  shareSecret?: string;
  workspaceId?: string;
} {
  let token = params.inviteToken?.trim();
  let memberOfferJson = params.memberOffer?.trim();
  let shareSecret = params.shareSecret?.trim();
  let workspaceId = params.workspaceId?.trim();

  if (token && (token.startsWith('https://') || token.startsWith('lody://'))) {
    const hashIdx = token.indexOf('#');
    const withoutFragment = hashIdx >= 0 ? token.slice(0, hashIdx) : token;
    const rawFragment = hashIdx >= 0 ? token.slice(hashIdx + 1) : '';
    if (rawFragment) {
      const frag = new URLSearchParams(rawFragment);
      if (!shareSecret) shareSecret = frag.get('s') ?? undefined;
      if (!memberOfferJson) memberOfferJson = frag.get('e2ee') ?? undefined;
    }
    try {
      const parsed = new URL(withoutFragment);
      const segments = parsed.pathname.split('/').filter(Boolean);
      if (
        parsed.protocol === 'https:' &&
        segments[0] === 'join' &&
        segments[1]
      ) {
        token = segments[1];
      } else if (parsed.protocol === 'lody:') {
        const offerParam = parsed.searchParams.get('memberOffer');
        if (offerParam && !memberOfferJson) memberOfferJson = offerParam;
        token =
          parsed.searchParams.get('inviteId') ??
          parsed.searchParams.get('token') ??
          undefined;
      }
      const ws = parsed.searchParams.get('workspace');
      if (ws && !workspaceId) workspaceId = ws;
    } catch {
      // Leave token as-is for downstream validation to fail closed.
    }
  }
  return { token, memberOfferJson, shareSecret, workspaceId };
}

async function callConvex<T>(
  bridge: E2eeHostBridge,
  kind: 'query' | 'mutation' | 'action',
  path: string,
  args: Record<string, unknown>,
  workspaceId?: string,
): Promise<T> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind,
    path,
    ...(workspaceId ? { workspaceId } : {}),
    args,
  });
  if (!reply.ok) {
    throw new ContractError(
      reply.errorCode ?? 'e2ee_cloud_failed',
      reply.status !== undefined && reply.status >= 500,
    );
  }
  return reply.value as T;
}

export function createE2eeMemberService(deps: E2eeMembersDeps) {
  const getUpstream = deps.loadUpstream ?? loadUpstreamE2ee;
  const now = deps.now ?? (() => Date.now());

  async function e2eeInviteCreate(
    params: z.output<typeof E2eeInviteCreateParams>,
  ): Promise<z.input<typeof E2eeInviteCreateResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const { e2eeProtocol, e2eeMember } = upstream;
    const isEmail = Boolean(params.email && params.email.trim().length > 0);
    // Real Convex `e2eeMembers:createInvitation` requires a 64-hex token (`/^[0-9a-f]{64}$/`).
    const token = randomHex(32);
    const expiresAt = now() + INVITE_TTL_MS;

    const checkpoint =
      material.verifiedLedger &&
      typeof e2eeMember.memberOfferCheckpoint === 'function'
        ? (e2eeMember.memberOfferCheckpoint(material.verifiedLedger) as {
            checkpointPosition: number;
            checkpointHash: string;
          })
        : {
            checkpointPosition: Math.floor(material.ledgerPosition / 129) * 129,
            checkpointHash:
              Math.floor(material.ledgerPosition / 129) * 129 === 0
                ? material.genesisHash
                : material.ledgerHead,
          };

    const keySetRes = e2eeProtocol.deriveDeviceKeySet(material.seeds);
    if (keySetRes._tag !== 'Success') {
      throw new ContractError('e2ee_signing_key_invalid', false);
    }
    const { bundle } = keySetRes.success;
    const unsignedOffer: Omit<MemberOfferWire, 'signature'> = {
      version: 2,
      workspaceId: params.workspaceId,
      genesisHash: material.genesisHash,
      endorser: material.deviceId,
      token,
      mode: isEmail ? 'email' : 'link',
      expiresAt,
      checkpointPosition: checkpoint.checkpointPosition,
      checkpointHash: checkpoint.checkpointHash,
    };

    // Sign composite ML-DSA-65 + Ed25519 member offer endorsement (6810 hex chars).
    const offer = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: material.seeds.signatureSeed,
            encryptionPublicKey: bundle.encryptionPublicKey,
            transportPublicKey: bundle.transportPublicKey,
          });
          return yield* e2eeMember.signMemberOffer(unsignedOffer, signer);
        }),
      ) as Effect.Effect<MemberOfferWire, unknown, never>,
    );

    // Exact `@lody/cloud-api` `E2eeMemberRequests['createInvitation']`:
    // `{ workspaceId, credential, offer, email? }` — never upload linkSecret!
    await callConvex<{ offer: MemberOfferWire }>(
      deps.bridge,
      'mutation',
      'e2eeMembers:createInvitation',
      {
        workspaceId: params.workspaceId,
        credential: material.deviceCredential ?? '',
        offer,
        ...(isEmail ? { email: params.email!.trim() } : {}),
      },
      params.workspaceId,
    );

    // Canonical public offer fragment for cross-platform Web / Desktop / iOS `/join/$token`
    // interop — public pins only (never `signature` or `genesisRecordHex`).
    const publicOffer = {
      version: offer.version,
      workspaceId: offer.workspaceId,
      genesisHash: offer.genesisHash,
      endorser: offer.endorser,
      token: offer.token,
      mode: offer.mode,
      expiresAt: offer.expiresAt,
      checkpointPosition: offer.checkpointPosition,
      checkpointHash: offer.checkpointHash,
    };
    const encodedPublicOffer = encodeURIComponent(JSON.stringify(publicOffer));

    if (isEmail) {
      return {
        invitationId: token,
        inviteUrl: `https://lody.ai/join/${offer.token}#e2ee=${encodedPublicOffer}`,
        shareSecret: 'email',
        expiresAt,
      };
    }

    // Generate 128-bit out-of-band linkSecret using real upstream 0.21 primitive.
    const linkSecret: string = e2eeMember.generateMemberLinkSecret();
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    secrets[token] = {
      linkSecret,
      genesisHash: material.genesisHash,
      createdAt: now(),
      expiresAt,
    };
    await writeLinkSecrets(deps.bridge, accountId, params.workspaceId, secrets);

    return {
      invitationId: token,
      inviteUrl: `https://lody.ai/join/${offer.token}#e2ee=${encodedPublicOffer}&s=${encodeURIComponent(linkSecret)}`,
      shareSecret: linkSecret,
      expiresAt,
    };
  }

  async function e2eeInviteJoin(
    params: z.output<typeof E2eeInviteJoinParams>,
  ): Promise<z.input<typeof E2eeInviteJoinResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const upstream = await getUpstream();
    const { e2eeProtocol, e2eeMember } = upstream;
    const parsed = parsePastedInviteInput(params);
    let offer: MemberOfferWire | undefined;
    if (parsed.memberOfferJson) {
      try {
        offer = JSON.parse(parsed.memberOfferJson) as MemberOfferWire;
      } catch {
        throw new ContractError('e2ee_invalid_member_offer', false);
      }
    }
    const token = parsed.token ?? offer?.token;
    if (!token) {
      throw new ContractError('e2ee_invalid_invite_token', false);
    }
    if (!offer || !offer.workspaceId || !offer.genesisHash) {
      const preview = await callConvex<
        | { status: 'unavailable' }
        | { status: 'available'; offer: MemberOfferWire }
      >(deps.bridge, 'query', 'e2eeMembers:preview', { token });
      if (!preview || preview.status !== 'available' || !preview.offer) {
        throw new ContractError('e2ee_invite_unavailable', false);
      }
      offer = preview.offer;
    }

    const workspaceId = offer.workspaceId;
    const genesisHash = offer.genesisHash;
    const userIdRes = e2eeProtocol.accountUserId(accountId);
    const genesisRes = e2eeProtocol.Bytes.genesisHash(hexToBytes(genesisHash));
    if (userIdRes._tag !== 'Success' || genesisRes._tag !== 'Success') {
      throw new ContractError('e2ee_invalid_account_id', false);
    }

    const requestIdHex =
      offer.mode === 'email'
        ? (e2eeMember.emailMemberRequestId(workspaceId, token) as string)
        : bytesToHex(
            sha256(
              new TextEncoder().encode(
                `lody-e2ee/member-join-request/v1\0${accountId}\0${workspaceId}\0${token}`,
              ),
            ),
          ).slice(0, 32);
    const requestIdRes = e2eeProtocol.Bytes.requestId(hexToBytes(requestIdHex));
    if (requestIdRes._tag !== 'Success') {
      throw new ContractError('e2ee_invalid_request_id', false);
    }

    const pendingJoinSlot = pendingMemberJoinSlotName(requestIdHex);

    // Only short-circuit before submit when the workspace is actively unlocked right now
    // in memory. Never short-circuit purely on historical custody keys on disk, because a
    // removed/revoked member still has old epoch keys locally and must be able to re-join
    // with a new invite.
    const liveStatus = deps.e2ee.getStatus(workspaceId);
    if (
      liveStatus.state === 'unlocked' &&
      (!liveStatus.genesisHash ||
        liveStatus.genesisHash.toLowerCase() === genesisHash.toLowerCase())
    ) {
      await deletePendingMemberJoin(
        deps.bridge,
        accountId,
        workspaceId,
        pendingJoinSlot,
      );
      return {
        requestId: requestIdHex,
        workspaceId,
        status: 'committed',
        safetyNumber: liveStatus.safetyNumber,
      };
    }

    // When local custody already has installed epoch keys for this workspace (e.g.
    // non-current workspace or after a cold restart), verify current membership against
    // the ledger BEFORE generating fresh keys or calling `e2eeMembers:submit`:
    // - If still active (`unlocked`), return `committed` directly without sending a
    //   conflicting new keyPackageHex for the same requestId (`e2ee_member_conflict`).
    // - If removed/revoked, fall through to submit the new invite with a fresh identity.
    const existingInstalled = await openCustodySlot(
      deps.bridge,
      accountId,
      workspaceId,
    ).catch(() => undefined);
    if (
      hasInstalledEpochMaterial(existingInstalled) &&
      existingInstalled?.genesisHash.toLowerCase() === genesisHash.toLowerCase()
    ) {
      const verified = await deps.e2ee.refreshWorkspace(workspaceId, accountId);
      if (verified.state === 'unlocked') {
        await deletePendingMemberJoin(
          deps.bridge,
          accountId,
          workspaceId,
          pendingJoinSlot,
        );
        return {
          requestId: requestIdHex,
          workspaceId,
          status: 'committed',
          safetyNumber: verified.safetyNumber ?? existingInstalled.safetyNumber,
        };
      }
    }

    let seeds: DeviceKeyTriad | undefined;
    let credential = '';
    let deviceId = '';
    let keyPackageHex = '';
    let safetyNumber = '';

    // Reuse persisted pending join identity (keys + requestId + signed keyPackageHex)
    // keyed per requestId so retrying invite A after trying invite B preserves exact keys.
    const existingPending = await openPendingMemberJoin(
      deps.bridge,
      accountId,
      workspaceId,
      pendingJoinSlot,
    );
    if (
      existingPending &&
      existingPending.token === token &&
      existingPending.requestId === requestIdHex &&
      existingPending.genesisHash.toLowerCase() === genesisHash.toLowerCase()
    ) {
      try {
        const restoredSeeds: DeviceKeyTriad = {
          signatureSeed: base64ToBytes(existingPending.signatureSeedBase64),
          encryptionSeed: base64ToBytes(existingPending.encryptionSeedBase64),
          transportSeed: base64ToBytes(existingPending.transportSeedBase64),
        };
        const derived = deriveCanonicalDeviceIdentity(upstream, restoredSeeds);
        if (derived.deviceId === existingPending.deviceId.toLowerCase()) {
          seeds = restoredSeeds;
          credential = existingPending.deviceCredential;
          deviceId = existingPending.deviceId;
          keyPackageHex = existingPending.keyPackageHex;
          safetyNumber = existingPending.safetyNumber;
        } else {
          restoredSeeds.signatureSeed.fill(0);
          restoredSeeds.encryptionSeed.fill(0);
          restoredSeeds.transportSeed.fill(0);
        }
      } catch {
        // Damaged pending join slot: fall through to generate a fresh identity.
      }
    }

    if (!seeds) {
      const freshSeeds = generateDistinctSeeds();
      const generatedCredential = generateDeviceCredential();
      generatedCredential.credentialBytes.fill(0);
      const derived = deriveCanonicalDeviceIdentity(upstream, freshSeeds);
      const keySetRes = e2eeProtocol.deriveDeviceKeySet(freshSeeds);
      if (keySetRes._tag !== 'Success') {
        freshSeeds.signatureSeed.fill(0);
        freshSeeds.encryptionSeed.fill(0);
        freshSeeds.transportSeed.fill(0);
        throw new ContractError('e2ee_device_key_derivation_failed', false);
      }
      const { bundle } = keySetRes.success;

      // Encode genuine v2 member key package (`evidenceHex` + `credentialHash` + P-384 `bindingSignature`).
      keyPackageHex = await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const signer = yield* e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: freshSeeds.signatureSeed,
              encryptionPublicKey: bundle.encryptionPublicKey,
              transportPublicKey: bundle.transportPublicKey,
            });
            const { evidence } = yield* e2eeProtocol.prepareMemberJoin({
              genesis: genesisRes.success,
              requestId: requestIdRes.success,
              userId: userIdRes.success,
              expiresAt: offer.expiresAt,
              signer,
            });
            const bindingSignature =
              yield* e2eeProtocol.signDeviceCredentialBinding({
                genesis: genesisRes.success,
                pairingSessionId: requestIdRes.success.toBytes(),
                credentialHash: hexToBytes(generatedCredential.credentialHash),
                signer,
              });
            return e2eeMember.encodeMemberKeyPackage({
              evidence,
              credentialHash: generatedCredential.credentialHash,
              bindingSignature,
            }) as string;
          }),
        ) as Effect.Effect<string, unknown, never>,
      );
      safetyNumber = await deriveSafetyNumberFromHex(keyPackageHex);
      seeds = freshSeeds;
      credential = generatedCredential.credential;
      deviceId = derived.deviceId;

      // Persist the pending join identity BEFORE submitting to the server so a lost
      // network response can be retried with the exact same keys and requestId.
      try {
        await sealPendingMemberJoin(
          deps.bridge,
          accountId,
          workspaceId,
          pendingJoinSlot,
          {
            v: 1,
            workspaceId,
            genesisHash,
            token,
            requestId: requestIdHex,
            deviceId,
            safetyNumber,
            deviceCredential: credential,
            signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
            encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
            transportSeedBase64: bytesToBase64(seeds.transportSeed),
            keyPackageHex,
            expiresAt: offer.expiresAt,
          },
        );
      } catch (err) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw err;
      }
    }

    let requestMac: string | undefined;
    let transientSecret = parsed.shareSecret;
    if (transientSecret) {
      const validSecret =
        upstream.e2eeMember.parseMemberLinkSecret(transientSecret);
      if (!validSecret) {
        transientSecret = undefined;
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw new ContractError('e2ee_invalid_link_secret', false);
      }
      validSecret.fill(0);
      // Compute 64-char lowercase hex requestMac via real upstream 0.21 primitive.
      requestMac = upstream.e2eeMember.computeMemberJoinRequestMac({
        linkSecret: transientSecret,
        workspaceId,
        genesisHash,
        token,
        keyPackageHex,
      });
      // Immediately clear secret after computing requestMac; never persist or log.
      transientSecret = undefined;
    }

    let submitted: MemberRequestWire;
    try {
      submitted = await callConvex<MemberRequestWire>(
        deps.bridge,
        'mutation',
        'e2eeMembers:submit',
        {
          token,
          keyPackageHex,
          ...(requestMac ? { requestMac } : {}),
        },
        workspaceId,
      );
    } catch (err) {
      seeds.signatureSeed.fill(0);
      seeds.encryptionSeed.fill(0);
      seeds.transportSeed.fill(0);
      throw err;
    }

    const submittedRequestId =
      submitted.requestId ?? submitted.id ?? requestIdHex;

    // Serialize custody updates per `(accountId, workspaceId)` so stale-claim cleanup
    // cannot race with writing the new pending `device.sealed.v2`.
    return await withWorkspaceCustodyLock(accountId, workspaceId, async () => {
      const latestInstalled = await openCustodySlot(
        deps.bridge,
        accountId,
        workspaceId,
      ).catch(() => undefined);
      const latestStatus = deps.e2ee.getStatus(workspaceId);
      const isCommitted = submitted.state === 'committed';
      const shouldPreserveInstalled =
        latestStatus.state === 'unlocked' ||
        (isCommitted &&
          hasInstalledEpochMaterial(latestInstalled) &&
          latestInstalled?.genesisHash.toLowerCase() ===
            genesisHash.toLowerCase());
      if (shouldPreserveInstalled) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        await deletePendingMemberJoin(
          deps.bridge,
          accountId,
          workspaceId,
          pendingJoinSlot,
        );
        return {
          requestId: submittedRequestId,
          workspaceId,
          status: submitted.state ?? 'committed',
          safetyNumber:
            latestStatus.safetyNumber ??
            latestInstalled?.safetyNumber ??
            safetyNumber,
        };
      }

      const nextPendingState = isCommitted
        ? 'awaiting_keys'
        : 'awaiting_approval';
      const sealedPending: SealedDeviceStatePayload = {
        v: 2,
        workspaceId,
        genesisHash,
        deviceId,
        safetyNumber,
        deviceCredential: credential,
        epoch: 0,
        ledgerPosition: offer.checkpointPosition ?? 0,
        ledgerHead: offer.checkpointHash ?? genesisHash,
        signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
        encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
        transportSeedBase64: bytesToBase64(seeds.transportSeed),
        epochKeysBase64: {},
        pendingState: nextPendingState,
        ...(isCommitted
          ? {}
          : {
              pendingJoinRequestId: submittedRequestId,
              pendingJoinToken: token,
              pendingJoinSlot,
            }),
      };
      await sealCustodySlot(deps.bridge, accountId, workspaceId, sealedPending);
      if (isCommitted) {
        await deletePendingMemberJoin(
          deps.bridge,
          accountId,
          workspaceId,
          pendingJoinSlot,
        );
      }
      seeds.signatureSeed.fill(0);
      seeds.encryptionSeed.fill(0);
      seeds.transportSeed.fill(0);

      deps.bridge.emitState({
        workspaceId,
        state: nextPendingState,
        genesisHash,
        deviceId,
        safetyNumber,
        reason: isCommitted
          ? 'member_join_committed_awaiting_keys'
          : 'member_join_submitted',
      });

      return {
        requestId: submittedRequestId,
        workspaceId,
        status: submitted.state ?? 'pending',
        safetyNumber,
      };
    });
  }

  async function e2eeInviteListPending(
    params: z.output<typeof E2eeInviteListPendingParams>,
  ): Promise<z.input<typeof E2eeInviteListPendingResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const reply = await callConvex<{
      items?: MemberRequestWire[];
      seatPreview?: SeatInvitePreviewWire;
    }>(
      deps.bridge,
      'query',
      'e2eeMembers:pending',
      {
        workspaceId: params.workspaceId,
        credential: material.deviceCredential ?? '',
      },
      params.workspaceId,
    );
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    const requests: z.input<typeof E2eePendingJoinRequest>[] = [];
    for (const item of reply?.items ?? []) {
      const token = item.offer?.token ?? '';
      const localSecret = token ? secrets[token]?.linkSecret : undefined;
      const macStatus = classifyJoinRequestMac(upstream, {
        localLinkSecret: localSecret,
        workspaceId: params.workspaceId,
        genesisHash: material.genesisHash,
        token,
        keyPackageHex: item.keyPackageHex,
        requestMac: item.requestMac,
      });
      const safetyNumber = await deriveSafetyNumberFromHex(item.keyPackageHex);
      requests.push({
        requestId: item.requestId,
        accountId: item.accountId,
        ...(item.applicantName ? { memberName: item.applicantName } : {}),
        ...(item.applicantEmail ? { memberEmail: item.applicantEmail } : {}),
        macStatus,
        safetyNumber,
        createdAt: item.createdAt ?? now(),
        expiresAt: item.expiresAt,
      });
    }
    const seatPreview = normalizeSeatPreview(reply?.seatPreview);
    return {
      requests,
      ...(seatPreview ? { seatPreview } : {}),
    };
  }

  async function e2eeInviteDecide(
    params: z.output<typeof E2eeInviteDecideParams>,
  ): Promise<z.input<typeof E2eeInviteDecideResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const request = await callConvex<MemberRequestWire>(
      deps.bridge,
      'query',
      'e2eeMembers:read',
      {
        workspaceId: params.workspaceId,
        credential: material.deviceCredential ?? '',
        requestId: params.requestId,
      },
      params.workspaceId,
    );
    if (!request || request.workspaceId !== params.workspaceId) {
      throw new ContractError('e2ee_join_request_not_found', false);
    }
    const token = request.offer?.token ?? '';
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    const localSecret = token ? secrets[token]?.linkSecret : undefined;
    const macStatus = classifyJoinRequestMac(upstream, {
      localLinkSecret: localSecret,
      workspaceId: params.workspaceId,
      genesisHash: material.genesisHash,
      token,
      keyPackageHex: request.keyPackageHex,
      requestMac: request.requestMac,
    });

    if (!params.approve) {
      await callConvex(
        deps.bridge,
        'mutation',
        'e2eeMembers:reject',
        {
          workspaceId: params.workspaceId,
          credential: material.deviceCredential ?? '',
          requestId: params.requestId,
        },
        params.workspaceId,
      );
      if (token) {
        await deleteLinkSecret(
          deps.bridge,
          accountId,
          params.workspaceId,
          token,
        );
      }
      return { ok: true, status: 'rejected' };
    }

    // Hard runtime gate: tampered join requests can NEVER be approved.
    if (macStatus === 'tampered') {
      throw new ContractError(
        'e2ee_join_request_tampered',
        false,
        'Join request MAC verification failed; approval is blocked',
      );
    }

    // Unverified join requests require explicit safety number confirmation.
    if (macStatus === 'unverified') {
      const expectedSafety = await deriveSafetyNumberFromHex(
        request.keyPackageHex,
      );
      if (
        !params.confirmedSafetyNumber ||
        normalizeSafetyNumber(params.confirmedSafetyNumber) !==
          normalizeSafetyNumber(expectedSafety)
      ) {
        throw new ContractError(
          'e2ee_safety_number_confirmation_required',
          false,
          'Safety number confirmation is required for unverified join requests',
        );
      }
    }

    // Refresh the verified workspace ledger before signing Tag 1 `AdmitMember` so
    // concurrent advances by other devices (e.g. Vault Replacement, device admission,
    // or rotation) do not cause `e2ee_unauthorized_transition` against a stale head.
    const { material: freshMaterial } = await deps.e2ee.refreshWorkspaceLedger(
      params.workspaceId,
    );

    // Decode & verify the applicant's v2 member key package, sign real Tag 1 `AdmitMember`
    // ledger record (with due writer prefixes), append to Convex, and deliver current epoch key
    // to the admitted device via `e2eeMailbox:put`.
    const { e2eeProtocol, e2eeMember } = upstream;
    let decodedPkg: {
      evidenceHex: string;
      credentialHash: string;
      bindingSignature: string;
      evidence: Uint8Array;
      genesis: { toBytes: () => Uint8Array };
      request: {
        requestId: { toBytes: () => Uint8Array };
        userId: { toBytes: () => Uint8Array };
        keyBundle: {
          signingPublicKey: Uint8Array;
          encryptionPublicKey: Uint8Array;
          transportPublicKey: Uint8Array;
        };
        expiresAt: number | null;
        possessionDigest: { toBytes: () => Uint8Array };
      };
    };
    try {
      decodedPkg = e2eeMember.decodeMemberKeyPackage(request.keyPackageHex);
    } catch {
      throw new ContractError('e2ee_invalid_member_key_package', false);
    }

    if (
      bytesToHex(decodedPkg.genesis.toBytes()).toLowerCase() !==
      freshMaterial.genesisHash.toLowerCase()
    ) {
      throw new ContractError('e2ee_member_genesis_mismatch', false);
    }

    const keySetRes = e2eeProtocol.deriveDeviceKeySet(freshMaterial.seeds);
    const approverDeviceIdRes = e2eeProtocol.Bytes.deviceId(
      hexToBytes(freshMaterial.deviceId),
    );
    const membershipIdRes = e2eeProtocol.Bytes.membershipId(
      decodedPkg.request.requestId.toBytes(),
    );
    const genesisRes = e2eeProtocol.Bytes.genesisHash(
      hexToBytes(freshMaterial.genesisHash),
    );
    if (
      keySetRes._tag !== 'Success' ||
      approverDeviceIdRes._tag !== 'Success' ||
      membershipIdRes._tag !== 'Success' ||
      genesisRes._tag !== 'Success'
    ) {
      throw new ContractError('e2ee_signing_key_invalid', false);
    }
    const { bundle } = keySetRes.success;
    const admittedDeviceIdBytes = e2eeProtocol.deviceIdOf(
      decodedPkg.request.keyBundle,
    ) as Uint8Array;
    const admittedDeviceIdRes = e2eeProtocol.Bytes.deviceId(
      admittedDeviceIdBytes,
    );
    if (admittedDeviceIdRes._tag !== 'Success') {
      throw new ContractError('e2ee_invalid_member_key_package', false);
    }

    const deliverKey = async (frameHex: string) => {
      await callConvex(
        deps.bridge,
        'mutation',
        'e2eeMailbox:put',
        {
          workspaceId: params.workspaceId,
          credential: freshMaterial.deviceCredential ?? '',
          id: randomHex(16),
          frameHex,
        },
        params.workspaceId,
      );
      // Immediately delete consumed linkSecret after approval.
      if (token) {
        await deleteLinkSecret(
          deps.bridge,
          accountId,
          params.workspaceId,
          token,
        );
      }
      return { ok: true, status: 'approved' } as const;
    };
    /** True only for this request's own membership, account and device, all still active. */
    const isAdmitted = (view: any): boolean => {
      const state = view.inspectState();
      const member = state.members.get(
        bytesToHex(membershipIdRes.success.toBytes()),
      );
      const device = state.devices.get(bytesToHex(admittedDeviceIdBytes));
      return (
        member?.userId.equals(decodedPkg.request.userId) === true &&
        device?.kind === 'personal' &&
        device.membershipId.equals(membershipIdRes.success)
      );
    };
    if (isAdmitted(freshMaterial.verifiedLedger)) {
      // An earlier approval was accepted, but its reply or the key delivery was lost.
      const envelope = await sealEpochEnvelopeForRecipient(upstream, {
        material: freshMaterial,
        recipientDeviceIdHex: bytesToHex(admittedDeviceIdBytes),
      });
      return deliverKey(envelope.frameHex);
    }

    const {
      prefixRecordsHex,
      admitRecordHex,
      nextLedger,
      nextHeadHex,
      envelopeFrameHex,
    } = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: freshMaterial.seeds.signatureSeed,
            encryptionPublicKey: bundle.encryptionPublicKey,
            transportPublicKey: bundle.transportPublicKey,
          });
          let workingLedger = freshMaterial.verifiedLedger;
          let workingLength =
            typeof (workingLedger as { length?: number })?.length === 'number'
              ? (workingLedger as { length: number }).length
              : freshMaterial.ledgerPosition + 1;
          const prefixes: string[] = [];

          while (e2eeProtocol.isWriterPrefixDue(workingLedger)) {
            const prefixRecord = yield* e2eeProtocol.signWriterPrefix(
              workingLedger,
              signer,
            );
            const prefixHash = e2eeProtocol.hashRecordBytes(prefixRecord);
            workingLedger = yield* Effect.fromResult(
              e2eeProtocol.extendLedger(workingLedger, [prefixRecord], {
                head: prefixHash,
                length: workingLength + 1,
              }),
            );
            prefixes.push(bytesToHex(prefixRecord));
            workingLength += 1;
          }

          const preparedRes = e2eeProtocol.prepareLedgerCommand(
            workingLedger,
            approverDeviceIdRes.success,
            {
              _tag: 'AdmitMember',
              membershipId: membershipIdRes.success,
              request: decodedPkg.request,
            },
          );
          if (preparedRes._tag !== 'Success') {
            return yield* Effect.fail(
              new ContractError(
                `e2ee_member_admit_check_${preparedRes.failure?.code ?? 'failed'}`,
                false,
              ),
            );
          }
          const admitRecord = yield* e2eeProtocol.signLedgerRecord(
            preparedRes.success,
            signer,
          );
          const admitHash = e2eeProtocol.hashRecordBytes(admitRecord);
          const extended = yield* Effect.fromResult(
            e2eeProtocol.extendLedger(workingLedger, [admitRecord], {
              head: admitHash,
              length: workingLength + 1,
            }),
          );

          // Seal the current epoch key for the newly admitted device via X-Wing HPKE envelope.
          const currentKey = yield* readFreshEpochKey(
            upstream,
            freshMaterial,
            freshMaterial.epoch,
          );
          const envelopeFrame = yield* e2eeProtocol.prepareEpochEnvelope({
            context: {
              genesis: genesisRes.success,
              epoch: freshMaterial.epoch,
              sender: approverDeviceIdRes.success,
              recipient: admittedDeviceIdRes.success,
            },
            key: currentKey,
            signer,
            ledger: () => Effect.succeed(extended),
          });

          return {
            prefixRecordsHex: prefixes,
            admitRecordHex: bytesToHex(admitRecord),
            nextLedger: extended,
            nextHeadHex: bytesToHex(admitHash.toBytes()),
            envelopeFrameHex: bytesToHex(envelopeFrame as Uint8Array),
          };
        }),
      ) as Effect.Effect<
        {
          prefixRecordsHex: string[];
          admitRecordHex: string;
          nextLedger: unknown;
          nextHeadHex: string;
          envelopeFrameHex: string;
        },
        unknown,
        never
      >,
    );

    for (const prefixHex of prefixRecordsHex) {
      await appendLedgerRecord(
        deps.bridge,
        {
          workspaceId: params.workspaceId,
          requestId: randomHex(16),
          recordHex: prefixHex,
        },
        'e2ee_cloud_failed',
      );
    }

    // Exact `@lody/cloud-api` `E2eeAppendRecordRequest` for Tag 1 `AdmitMember`:
    // `{ workspaceId, requestId, recordHex, evidenceHex, credentialHash }`.
    try {
      await appendLedgerRecord(
        deps.bridge,
        {
          workspaceId: params.workspaceId,
          requestId: randomHex(16),
          recordHex: admitRecordHex,
          evidenceHex: decodedPkg.evidenceHex,
          credentialHash: decodedPkg.credentialHash,
        },
        'e2ee_cloud_failed',
      );
    } catch (error) {
      // The record may have been accepted without its reply arriving. The server then no
      // longer lists the request, so finish now instead of relying on another attempt.
      const after = await deps.e2ee
        .refreshWorkspaceLedger(params.workspaceId)
        .catch(() => undefined);
      if (after && isAdmitted(after.material.verifiedLedger)) {
        return e2eeInviteDecide(params);
      }
      throw error;
    }

    // A join request names no device, so only the approval time is recorded; the new
    // member's device adds its own name once it is open.
    deps.notes?.remember(params.workspaceId, {
      deviceId: bytesToHex(admittedDeviceIdBytes),
      at: now(),
    });
    // Advance verified ledger state locally and upload the sealed epoch key via `e2eeMailbox:put`.
    freshMaterial.verifiedLedger = nextLedger;
    freshMaterial.ledgerPosition += 1 + prefixRecordsHex.length;
    freshMaterial.ledgerHead = nextHeadHex;

    return deliverKey(envelopeFrameHex);
  }

  /**
   * Accepts an approved member join checkpoint: verifies the signed ledger via
   * upstream `e2eeProtocol.verifyLedger`, derives the canonical 32-byte `deviceId`
   * via `e2eeProtocol.deriveDeviceKeySet`, and installs live `verifiedLedger`.
   */
  async function acceptMemberJoinCheckpoint(args: {
    workspaceId: string;
    requestId: string;
    checkpointPosition: number;
    checkpointHash: string;
    genesisHash: string;
    epoch: number;
    epochKeyBytes?: Uint8Array;
    seeds?: DeviceKeyTriad;
  }): Promise<WorkspaceKeyMaterial> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const upstream = await getUpstream();
    const claim = await callConvex<MemberRequestWire>(
      deps.bridge,
      'query',
      'e2eeMembers:claim',
      { workspaceId: args.workspaceId, requestId: args.requestId },
      args.workspaceId,
    );
    if (!claim || claim.state !== 'committed') {
      throw new ContractError('e2ee_join_not_committed', true);
    }
    const history = await callConvex<LedgerHistoryPageWire>(
      deps.bridge,
      'action',
      'e2eeWorkspaces:history',
      {
        workspaceId: args.workspaceId,
        fromIndex: args.checkpointPosition,
        limit: 129,
      },
      args.workspaceId,
    );
    const verified = verifySignedLedgerPage(
      upstream,
      history,
      args.genesisHash,
    );

    const seeds = args.seeds ?? generateDistinctSeeds();
    const { deviceId } = deriveCanonicalDeviceIdentity(upstream, seeds);
    const safetyNumber = await deriveSafetyNumberFromHex(deviceId);
    const resolvedEpoch = args.epoch ?? verified.epoch;
    const epochKeys = new Map<number, Uint8Array>();
    const epochKeysBase64: Record<string, string> = {};
    if (args.epochKeyBytes && args.epochKeyBytes.byteLength === 32) {
      epochKeys.set(resolvedEpoch, new Uint8Array(args.epochKeyBytes));
      epochKeysBase64[String(resolvedEpoch)] = bytesToBase64(
        args.epochKeyBytes,
      );
    }

    const sealed: SealedDeviceStatePayload = {
      v: 2,
      workspaceId: args.workspaceId,
      genesisHash: args.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: verified.ledgerPosition,
      ledgerHead: verified.ledgerHead,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64,
    };
    await sealCustodySlot(deps.bridge, accountId, args.workspaceId, sealed);

    const material: WorkspaceKeyMaterial = {
      workspaceId: args.workspaceId,
      accountId,
      genesisHash: args.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: verified.ledgerPosition,
      ledgerHead: verified.ledgerHead,
      seeds,
      verifiedLedger: verified.verifiedLedger,
      epochKeys,
    };
    deps.e2ee.installUnlockedMaterial(material);
    return material;
  }

  /**
   * In-place checkpoint replacement for a revoked device:
   * 1. Verifies replacement credentials cryptographically BEFORE modifying custody
   *    (pairing code -> upstream `verifyPairingApprovalTag` against `e2eeAccountPairing:claim`;
   *     recovery bundle -> PBKDF2 + AES-256-GCM decryption & workspace/genesis binding check).
   * 2. Verifies the signed ledger checkpoint via upstream `verifyLedger` (starting at `checkpointPosition`).
   * 3. Deletes the revoked `'device.sealed.v2'` slot, seals the canonical 32-byte device identity,
   *    and installs unlocked material with a live `verifiedLedger`.
   */
  async function e2eeReplaceCheckpoint(
    params: z.output<typeof E2eeReplaceCheckpointParams>,
  ): Promise<z.input<typeof E2eeReplaceCheckpointResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const upstream = await getUpstream();
    if (!params.pairingCode && !params.recoveryBundleJson) {
      throw new ContractError('e2ee_replacement_credentials_required', false);
    }

    // 1. Read workspace checkpoint metadata first so credentials can be bound to genesisHash.
    const described = await callConvex<{
      genesisHash: string;
      checkpointPosition: number;
      checkpointHash: string;
      epoch: number;
      epochKeyBase64?: string;
    }>(
      deps.bridge,
      'query',
      'e2eeWorkspaces:describe',
      { workspaceId: params.workspaceId },
      params.workspaceId,
    );
    if (!described || !described.genesisHash || !described.checkpointHash) {
      throw new ContractError('e2ee_checkpoint_unavailable', true);
    }

    let recoveredEpochKey: Uint8Array | undefined;
    let recoveredEpochKeysBase64: Record<string, string> | undefined;
    let recoveredEpochEnvelopes:
      | Record<string, { senderDeviceId: string; frameBase64: string }>
      | undefined;
    let recoveredSeeds: DeviceKeyTriad | undefined;
    let recoveredDeviceCredential: string | undefined;

    // 2. Cryptographically verify the replacement credential BEFORE clearing custody or unlocking.
    if (params.pairingCode) {
      const parsedPairing = upstream.e2eeProtocol.parsePairingString(
        params.pairingCode,
      );
      if (parsedPairing._tag !== 'Success') {
        throw new ContractError('e2ee_invalid_pairing_code', false);
      }
      const secret = parsedPairing.success as Uint8Array;
      const keysRes = upstream.e2eeProtocol.derivePairingKeys(secret);
      secret.fill(0);
      if (keysRes._tag !== 'Success') {
        throw new ContractError('e2ee_invalid_pairing_code', false);
      }
      const pairingKeys = keysRes.success;
      try {
        // Exact `@lody/cloud-api` `E2eeAccountPairingRequests['claim']`: `{ lookupId }`.
        const claim = await callConvex<PairingApprovalClaimWire>(
          deps.bridge,
          'query',
          'e2eeAccountPairing:claim',
          {
            lookupId: bytesToHex(pairingKeys.lookupId),
          },
          params.workspaceId,
        );
        const firstApproval = claim?.approvals?.[0];
        if (
          !claim ||
          claim.status !== 'approved' ||
          !firstApproval?.approvalHex ||
          !firstApproval.approvalTagHex
        ) {
          throw new ContractError('e2ee_pairing_approval_required', false);
        }
        const decodedApprovalRes = upstream.e2eeProtocol.decodePairingApproval(
          hexToBytes(firstApproval.approvalHex),
        );
        if (decodedApprovalRes._tag !== 'Success') {
          throw new ContractError('e2ee_pairing_approval_invalid', false);
        }
        const approval = decodedApprovalRes.success as {
          rows?: Array<{ genesis: Uint8Array }>;
        };
        const matchesGenesis = (approval.rows ?? []).some(
          (row) =>
            bytesToHex(row.genesis).toLowerCase() ===
            described.genesisHash.toLowerCase(),
        );
        if (!matchesGenesis) {
          throw new ContractError('e2ee_pairing_workspace_mismatch', false);
        }
        const tagVerify = upstream.e2eeProtocol.verifyPairingApprovalTag(
          pairingKeys,
          decodedApprovalRes.success,
          hexToBytes(firstApproval.approvalTagHex),
        );
        if (tagVerify._tag !== 'Success') {
          throw new ContractError('e2ee_pairing_approval_invalid', false);
        }
        if (claim.epochKeyBase64) {
          const rawKey = base64ToBytes(claim.epochKeyBase64);
          if (rawKey.byteLength === 32) {
            recoveredEpochKey = rawKey;
          }
        }
      } finally {
        upstream.e2eeProtocol.disposePairingKeys(pairingKeys);
      }
    } else if (params.recoveryBundleJson) {
      const decrypted = await verifyAndDecryptRecoveryBundle(
        params.recoveryBundleJson,
        params.password,
        params.workspaceId,
        described.genesisHash,
      );
      recoveredEpochKey = decrypted.epochKeyBytes;
      recoveredEpochKeysBase64 = decrypted.epochKeysBase64;
      recoveredEpochEnvelopes = decrypted.epochEnvelopes;
      recoveredSeeds = decrypted.seeds;
      recoveredDeviceCredential = decrypted.deviceCredential;
    }

    // 3. Fetch signed ledger starting from checkpointPosition using exact `@lody/cloud-api`
    //    `E2eeWorkspaceHistoryRequest` (`fromIndex`, `limit`) and verify via upstream `verifyLedger`.
    const checkpointPosition = described.checkpointPosition ?? 0;
    const history = await callConvex<LedgerHistoryPageWire>(
      deps.bridge,
      'action',
      'e2eeWorkspaces:history',
      {
        workspaceId: params.workspaceId,
        fromIndex: checkpointPosition,
        limit: 129,
      },
      params.workspaceId,
    );
    const verified = verifySignedLedgerPage(
      upstream,
      history,
      described.genesisHash,
    );

    // 4. Only after both credential & ledger verification pass, clear the revoked `'device.sealed.v2'` slot.
    deps.e2ee.haltWorkspace(
      params.workspaceId,
      'locked',
      'replacing_checkpoint',
    );
    await deps.bridge.custody({
      operation: 'deleteSlot',
      accountId,
      workspaceId: params.workspaceId,
      slot: CUSTODY_SLOT_NAME,
    });

    // 5. Derive canonical 32-byte device ID from independent device seeds & seal into custody.
    const seeds = recoveredSeeds ?? generateDistinctSeeds();
    const { deviceId } = deriveCanonicalDeviceIdentity(upstream, seeds);
    const safetyNumber = await deriveSafetyNumberFromHex(deviceId);
    const resolvedEpoch = described.epoch ?? verified.epoch;
    const epochKeys = new Map<number, Uint8Array>();
    const epochKeysBase64: Record<string, string> = {};
    if (recoveredEpochKeysBase64) {
      for (const [epStr, b64] of Object.entries(recoveredEpochKeysBase64)) {
        const ep = Number(epStr);
        const bytes = base64ToBytes(b64);
        if (Number.isInteger(ep) && ep >= 0 && bytes.length === 32) {
          epochKeys.set(ep, bytes);
          epochKeysBase64[String(ep)] = b64;
        }
      }
    }
    const epochKeyBytes =
      recoveredEpochKey ??
      (described.epochKeyBase64
        ? base64ToBytes(described.epochKeyBase64)
        : undefined);
    if (epochKeyBytes && epochKeyBytes.byteLength === 32) {
      epochKeys.set(resolvedEpoch, new Uint8Array(epochKeyBytes));
      epochKeysBase64[String(resolvedEpoch)] = bytesToBase64(epochKeyBytes);
    }

    const sealed: SealedDeviceStatePayload = {
      v: 2,
      workspaceId: params.workspaceId,
      genesisHash: described.genesisHash,
      deviceId,
      safetyNumber,
      ...(recoveredDeviceCredential
        ? { deviceCredential: recoveredDeviceCredential }
        : {}),
      epoch: resolvedEpoch,
      ledgerPosition: verified.ledgerPosition,
      ledgerHead: verified.ledgerHead,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64,
      ...(recoveredEpochEnvelopes
        ? { epochEnvelopes: recoveredEpochEnvelopes }
        : {}),
    };
    await sealCustodySlot(deps.bridge, accountId, params.workspaceId, sealed);

    if (
      !epochKeys.has(resolvedEpoch) &&
      !recoveredEpochEnvelopes?.[String(resolvedEpoch)]
    ) {
      const activated = await deps.e2ee.activateWorkspace(
        params.workspaceId,
        accountId,
        described.genesisHash,
      );
      if (activated.state === 'unlocked') {
        return {
          ok: true,
          state: 'unlocked',
          epoch: activated.epoch ?? resolvedEpoch,
        };
      }
    }

    const material: WorkspaceKeyMaterial = {
      workspaceId: params.workspaceId,
      accountId,
      genesisHash: described.genesisHash,
      deviceId,
      safetyNumber,
      ...(recoveredDeviceCredential
        ? { deviceCredential: recoveredDeviceCredential }
        : {}),
      epoch: resolvedEpoch,
      ledgerPosition: verified.ledgerPosition,
      ledgerHead: verified.ledgerHead,
      seeds,
      verifiedLedger: verified.verifiedLedger,
      epochKeys,
    };
    deps.e2ee.installUnlockedMaterial(material);

    return {
      ok: true,
      state: 'unlocked',
      epoch: resolvedEpoch,
    };
  }

  async function e2eeInviteRevoke(
    params: z.output<typeof E2eeInviteRevokeParams>,
  ): Promise<z.input<typeof E2eeInviteRevokeResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    if (!material.deviceCredential) {
      throw new ContractError('e2ee_device_credential_missing', false);
    }
    const reply = await callConvex<{ revoked?: boolean }>(
      deps.bridge,
      'mutation',
      'e2eeMembers:revoke',
      {
        workspaceId: params.workspaceId,
        credential: material.deviceCredential,
        token: params.token,
      },
      params.workspaceId,
    );
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    if (params.token in secrets) {
      delete secrets[params.token];
      await writeLinkSecrets(
        deps.bridge,
        accountId,
        params.workspaceId,
        secrets,
      );
    }
    return {
      ok: true,
      revoked: reply?.revoked !== false,
    };
  }

  async function e2eeMemberRetire(
    params: z.output<typeof E2eeMemberRetireParams>,
  ): Promise<z.input<typeof E2eeMemberRetireResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    let state = 'cancelled';
    if (params.token && params.keyPackageHex) {
      const reply = await callConvex<{ state?: string }>(
        deps.bridge,
        'mutation',
        'e2eeMembers:retire',
        {
          token: params.token,
          keyPackageHex: params.keyPackageHex,
        },
        params.workspaceId,
      );
      if (typeof reply?.state === 'string' && reply.state.length > 0) {
        state = reply.state;
      }
    }
    // Clear local custody and in-memory keys while permanently preserving the
    // non-downgrade `.e2ee` pin (`forgetDeletedWorkspace` never unpins `pinnedEncrypted`).
    await deps.bridge
      .custody({
        operation: 'clearScope',
        accountId,
        workspaceId: params.workspaceId,
      })
      .catch(() => {});
    deps.e2ee.forgetDeletedWorkspace(params.workspaceId);
    return {
      ok: true,
      state,
    };
  }

  return {
    e2eeInviteCreate,
    e2eeInviteJoin,
    e2eeInviteListPending,
    e2eeInviteDecide: (params: z.output<typeof E2eeInviteDecideParams>) =>
      retryLedgerConflict(() => e2eeInviteDecide(params)),
    e2eeInviteRevoke,
    e2eeMemberRetire,
    e2eeReplaceCheckpoint,
    acceptMemberJoinCheckpoint,
  };
}

export function createRuntimeMemberHandlers(ctx: RuntimeContext) {
  const bridge: E2eeHostBridge = {
    custody: (params) => ctx.channel.request('e2eeCustody', params),
    cloud: (params) => ctx.channel.request('e2eeCloud', params),
    emitState: (event) => ctx.channel.emit('e2eeStateChanged', event),
  };
  if (!ctx.e2ee) return {};
  return createE2eeMemberService({
    bridge,
    e2ee: ctx.e2ee,
    getAccountId: () => ctx.state.userId,
    ...(ctx.deviceNotes ? { notes: ctx.deviceNotes } : {}),
  });
}
