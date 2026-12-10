import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import type {
  E2eeCloudParams,
  E2eeCloudResult,
  E2eeCustodyParams,
  E2eeCustodyResult,
  E2eePasskeyParams,
  E2eePasskeyResult,
  E2eeSaveFileParams,
  E2eeSaveFileResult,
  E2eeStateEvent,
  E2eeWorkspaceStateKind,
} from '../contract/e2ee.ts';
import { ContractError } from './channel.ts';

export type UpstreamE2eeModule = typeof import('./upstream-e2ee.js');

let upstreamE2eePromise: Promise<UpstreamE2eeModule> | undefined;

/**
 * Lazily loads the vendored E2EE 0.21 browser bundle only when an encrypted
 * workspace or E2EE command is invoked. Plaintext workspaces never import or
 * instantiate the embedded PQ WASM modules.
 */
export function loadUpstreamE2ee(): Promise<UpstreamE2eeModule> {
  upstreamE2eePromise ??= import('./upstream-e2ee.js');
  return upstreamE2eePromise;
}

export interface E2eeHostBridge {
  custody(params: E2eeCustodyParams): Promise<E2eeCustodyResult>;
  cloud(params: E2eeCloudParams): Promise<E2eeCloudResult>;
  passkey?(params: E2eePasskeyParams): Promise<E2eePasskeyResult>;
  saveFile?(params: E2eeSaveFileParams): Promise<E2eeSaveFileResult>;
  emitState(event: E2eeStateEvent): void;
}

/**
 * Independent 32-byte device key triad per upstream `@lody/e2ee-core`
 * `deriveDeviceKeySet` specification. Never reuse one seed across domains.
 */
export interface DeviceKeyTriad {
  readonly signatureSeed: Uint8Array;
  readonly encryptionSeed: Uint8Array;
  readonly transportSeed: Uint8Array;
}

export interface E2eeDeviceProfile {
  readonly client: 'mobile' | 'desktop' | 'daemon' | 'web';
  readonly name?: string;
  readonly model?: string;
  readonly os?: string;
  readonly osVersion?: string;
  readonly appVersion?: string;
}

const LOOPBACK_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]']);

/**
 * Mirrors upstream `@lody/e2ee-client/recovery-locator` (`recoveryServiceLocator`):
 * canonical origin of the product site URL. HTTPS is required; plain HTTP is
 * accepted only for loopback dev hosts. Returns `null` on missing, malformed,
 * credential-bearing, or non-HTTP(S) URLs so recovery fails closed.
 */
export function normalizeRecoveryServiceLocator(
  siteUrl: string | null | undefined,
): string | null {
  const value = typeof siteUrl === 'string' ? siteUrl.trim() : '';
  if (!value || value.length > 2048) return null;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (url.username || url.password) return null;
  if (
    url.protocol !== 'https:' &&
    !(url.protocol === 'http:' && LOOPBACK_HOSTS.has(url.hostname))
  ) {
    return null;
  }
  return url.origin;
}

export interface VerifiedEpochEnvelopeRecord {
  readonly senderDeviceId: string;
  readonly frame: Uint8Array;
}

export interface WorkspaceKeyMaterial {
  readonly workspaceId: string;
  readonly accountId: string;
  readonly genesisHash: string;
  readonly deviceId: string;
  readonly safetyNumber: string;
  /** 32-byte CSPRNG device credential (lowercase 64-char hex) for `E2eeDeviceAccess`. */
  deviceCredential?: string;
  epoch: number;
  ledgerPosition: number;
  ledgerHead: string;
  /** Independent 32-byte seeds (all wiped via `.fill(0)` on switch/halt/dispose). */
  readonly seeds: DeviceKeyTriad;
  /** Verified upstream `LedgerView` produced by `e2eeProtocol.verifyLedger`. */
  verifiedLedger: unknown;
  /** Active epoch symmetric keys (32 bytes each, keyed by epoch number; wiped on wipe()). */
  readonly epochKeys: Map<number, Uint8Array>;
  /** Verified mailbox epoch envelopes (opened on demand into fresh opaque `EpochKey`s). */
  epochEnvelopes?: Map<number, VerifiedEpochEnvelopeRecord>;
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a[i]! ^ b[i]!;
  return diff === 0;
}

export function assertDistinctDeviceSeeds(seeds: DeviceKeyTriad): void {
  const { signatureSeed, encryptionSeed, transportSeed } = seeds;
  for (const s of [signatureSeed, encryptionSeed, transportSeed]) {
    if (!(s instanceof Uint8Array) || s.byteLength !== 32) {
      throw new ContractError('e2ee_invalid_device_seeds', false);
    }
  }
  if (
    bytesEqual(signatureSeed, encryptionSeed) ||
    bytesEqual(signatureSeed, transportSeed) ||
    bytesEqual(encryptionSeed, transportSeed)
  ) {
    throw new ContractError(
      'e2ee_reused_device_seed',
      false,
      'signatureSeed, encryptionSeed, and transportSeed must be independent',
    );
  }
}

export function wipeKeyMaterial(material: WorkspaceKeyMaterial): void {
  material.seeds.signatureSeed.fill(0);
  material.seeds.encryptionSeed.fill(0);
  material.seeds.transportSeed.fill(0);
  material.deviceCredential = '';
  for (const key of material.epochKeys.values()) {
    key.fill(0);
  }
  material.epochKeys.clear();
  if (material.epochEnvelopes) {
    for (const env of material.epochEnvelopes.values()) {
      env.frame.fill(0);
    }
    material.epochEnvelopes.clear();
  }
  material.verifiedLedger = undefined;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i]!);
  }
  return btoa(binary);
}

export function base64ToBytes(encoded: string): Uint8Array {
  const binary = atob(encoded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

export function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += 1) {
    out += bytes[i]!.toString(16).padStart(2, '0');
  }
  return out;
}

export function hexToBytes(hex: string): Uint8Array {
  if (hex.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(hex)) {
    throw new Error('e2ee_invalid_hex');
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

const REVOKED_CODES = new Set([
  'e2ee_device_revoked',
  'e2ee_member_revoked',
  'e2ee_credential_revoked',
]);

const UPGRADE_CODES = new Set([
  'e2ee_upgrade_required',
  'upgrade_required',
  'upgrade-required',
  'unsupported_protocol_version',
]);

export function classifyE2eeErrorCode(
  code?: string,
): 'revoked' | 'upgrade_required' | undefined {
  if (!code) return undefined;
  if (REVOKED_CODES.has(code)) return 'revoked';
  if (UPGRADE_CODES.has(code)) return 'upgrade_required';
  return undefined;
}

export const CUSTODY_SLOT_NAME = 'device.sealed.v2';
const CUSTODY_IV_BYTES = 12;

interface SealedDeviceStatePayload {
  v: 2;
  workspaceId: string;
  genesisHash: string;
  deviceId: string;
  safetyNumber: string;
  /** 32-byte CSPRNG device credential (lowercase 64-char hex) for `E2eeDeviceAccess`. */
  deviceCredential?: string;
  epoch: number;
  ledgerPosition: number;
  ledgerHead: string;
  signatureSeedBase64: string;
  encryptionSeedBase64: string;
  transportSeedBase64: string;
  epochKeysBase64: Record<string, string>;
  epochEnvelopes?: Record<
    string,
    { senderDeviceId: string; frameBase64: string }
  >;
  pendingState?: 'awaiting_approval' | 'awaiting_keys';
}

function custodyAad(
  accountId: string,
  workspaceId: string,
  slot: string,
): Uint8Array<ArrayBuffer> {
  const bytes = new TextEncoder().encode(
    JSON.stringify(['lody-ios-custody-v2', accountId, workspaceId, slot]),
  );
  const out = new Uint8Array(new ArrayBuffer(bytes.byteLength));
  out.set(bytes);
  return out;
}

/**
 * Encrypts local device custody state with the Swift Keychain KEK (AES-256-GCM)
 * before writing to `hostCalls.e2eeCustody`. Plaintext key material never leaves
 * runtime memory unencrypted.
 */
export async function sealCustodySlot(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  payload: SealedDeviceStatePayload,
  slot = CUSTODY_SLOT_NAME,
): Promise<void> {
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
    const plaintext = new TextEncoder().encode(JSON.stringify(payload));
    const ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: custodyAad(accountId, workspaceId, slot),
        },
        key,
        plaintext,
      ),
    );
    plaintext.fill(0);
    const wrapped = new Uint8Array(CUSTODY_IV_BYTES + ciphertext.byteLength);
    wrapped.set(iv, 0);
    wrapped.set(ciphertext, CUSTODY_IV_BYTES);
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
  } finally {
    rawKek.fill(0);
  }
}

/**
 * Reads and decrypts a KEK-sealed custody slot via `hostCalls.e2eeCustody`.
 * Returns `undefined` if no slot exists; throws fail-closed on KEK mismatch or tampering.
 */
export async function openCustodySlot(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  slot = CUSTODY_SLOT_NAME,
): Promise<SealedDeviceStatePayload | undefined> {
  const slotReply = await bridge.custody({
    operation: 'readSlot',
    accountId,
    workspaceId,
    slot,
  });
  if (!slotReply.ok || !slotReply.dataBase64) return undefined;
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
          additionalData: custodyAad(accountId, workspaceId, slot),
        },
        key,
        ciphertext,
      ),
    );
    try {
      const parsed = JSON.parse(
        new TextDecoder().decode(decrypted),
      ) as SealedDeviceStatePayload;
      if (parsed.v !== 2 || parsed.workspaceId !== workspaceId) {
        throw new ContractError('e2ee_custody_corrupt', false);
      }
      return parsed;
    } finally {
      decrypted.fill(0);
    }
  } finally {
    rawKek.fill(0);
  }
}

export type VerifiedLedgerFetchResult =
  | {
      readonly ok: true;
      readonly genesisHash: string;
      readonly checkpoint: {
        readonly headHash: string;
        readonly length: number;
      };
      readonly recordsHex: readonly string[];
      readonly records: readonly Uint8Array[];
      readonly verifiedLedger: any;
      readonly epoch: number;
      readonly ledgerPosition: number;
      readonly ledgerHead: string;
    }
  | {
      readonly ok: false;
      readonly haltState: Exclude<
        E2eeWorkspaceStateKind,
        'plaintext' | 'unlocked'
      >;
      readonly errorCode: string;
    };

/**
 * Fetches all pages of `action e2eeWorkspaces:history` via cursor pagination
 * and cryptographically verifies the full ledger via `e2eeProtocol.verifyLedger`.
 */
export async function fetchAndVerifyWorkspaceLedger(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  args: {
    readonly workspaceId: string;
    readonly credential?: string;
    readonly expectedGenesisHash?: string;
  },
): Promise<VerifiedLedgerFetchResult> {
  const allRecordsHex: string[] = [];
  let pageGenesisHash = '';
  let pageCheckpoint: { headHash: string; length: number } | undefined;
  let nextCursor: string | null = null;
  for (let pageIndex = 0; pageIndex < 256; pageIndex += 1) {
    const historyArgs: Record<string, unknown> = {
      workspaceId: args.workspaceId,
      ...(args.credential ? { credential: args.credential } : {}),
      ...(nextCursor !== null ? { cursor: nextCursor } : { fromIndex: 0 }),
      limit: 129,
    };
    const historyReply = await bridge.cloud({
      transport: 'convex',
      kind: 'action',
      path: 'e2eeWorkspaces:history',
      workspaceId: args.workspaceId,
      args: historyArgs,
    });
    const remoteError = classifyE2eeErrorCode(historyReply.errorCode);
    if (remoteError) {
      return {
        ok: false,
        haltState: remoteError,
        errorCode: historyReply.errorCode ?? remoteError,
      };
    }
    if (
      !historyReply.ok ||
      !historyReply.value ||
      typeof historyReply.value !== 'object'
    ) {
      return {
        ok: false,
        haltState: 'error',
        errorCode: historyReply.errorCode ?? 'ledger_unavailable',
      };
    }
    const page = historyReply.value as {
      genesisHash?: string;
      checkpoint?: { headHash: string; length: number };
      recordsHex?: string[];
      nextCursor?: string | null;
    };
    if (
      !page.genesisHash ||
      !page.checkpoint?.headHash ||
      !Array.isArray(page.recordsHex) ||
      (pageIndex === 0 && page.recordsHex.length === 0)
    ) {
      return {
        ok: false,
        haltState: 'error',
        errorCode: 'invalid_ledger_page',
      };
    }
    if (!pageGenesisHash) {
      pageGenesisHash = page.genesisHash;
      pageCheckpoint = page.checkpoint;
    } else if (
      page.genesisHash !== pageGenesisHash ||
      page.checkpoint.headHash !== pageCheckpoint?.headHash ||
      page.checkpoint.length !== pageCheckpoint?.length
    ) {
      return {
        ok: false,
        haltState: 'error',
        errorCode: 'invalid_ledger_page',
      };
    }
    allRecordsHex.push(...page.recordsHex);
    if (!page.nextCursor) {
      break;
    }
    if (page.nextCursor === nextCursor || page.recordsHex.length === 0) {
      return {
        ok: false,
        haltState: 'error',
        errorCode: 'invalid_ledger_page',
      };
    }
    nextCursor = page.nextCursor;
  }
  if (!pageGenesisHash || !pageCheckpoint || allRecordsHex.length === 0) {
    return { ok: false, haltState: 'error', errorCode: 'invalid_ledger_page' };
  }
  if (
    args.expectedGenesisHash &&
    pageGenesisHash.toLowerCase() !== args.expectedGenesisHash.toLowerCase()
  ) {
    return {
      ok: false,
      haltState: 'error',
      errorCode: 'e2ee_genesis_mismatch',
    };
  }
  const anchorRes = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(pageGenesisHash),
  );
  const tipHashRes = upstream.e2eeProtocol.Bytes.recordHash(
    hexToBytes(pageCheckpoint.headHash),
  );
  if (anchorRes._tag !== 'Success' || tipHashRes._tag !== 'Success') {
    return {
      ok: false,
      haltState: 'error',
      errorCode: 'invalid_ledger_anchor',
    };
  }
  const records = allRecordsHex.map((h) => hexToBytes(h));
  const verifyRes = upstream.e2eeProtocol.verifyLedger({
    anchor: anchorRes.success,
    records,
    checkpoint: {
      head: tipHashRes.success,
      length: pageCheckpoint.length,
    },
  });
  if (verifyRes._tag !== 'Success') {
    const err = verifyRes.failure;
    if (upstream.e2eeCore.upgradeHaltOf(err)) {
      return {
        ok: false,
        haltState: 'upgrade_required',
        errorCode: 'ledger_upgrade_required',
      };
    }
    return {
      ok: false,
      haltState: 'error',
      errorCode: err?.code ?? 'ledger_verification_failed',
    };
  }
  const verifiedLedger = verifyRes.success;
  const ledgerState =
    typeof verifiedLedger.inspectState === 'function'
      ? verifiedLedger.inspectState()
      : undefined;
  return {
    ok: true,
    genesisHash: pageGenesisHash,
    checkpoint: pageCheckpoint,
    recordsHex: allRecordsHex,
    records,
    verifiedLedger,
    epoch: Number(ledgerState?.epoch?.number ?? 0),
    ledgerPosition: pageCheckpoint.length - 1,
    ledgerHead: pageCheckpoint.headHash,
  };
}

/**
 * Appends any due writer prefix (e.g., position-1 declaration or periodic
 * checkpoint) before signing a Tag 4/7/8/12 record, updating `material` in place.
 */
export async function appendDueWriterPrefixes(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
): Promise<void> {
  if (!material.verifiedLedger) {
    throw new ContractError('e2ee_ledger_unverified', false);
  }
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.seeds.signatureSeed,
    encryptionSeed: material.seeds.encryptionSeed,
    transportSeed: material.seeds.transportSeed,
  });
  if (keySet._tag !== 'Success') {
    throw new ContractError('e2ee_device_keys_invalid', false);
  }
  for (let step = 0; step < 4; step += 1) {
    if (!upstream.e2eeProtocol.isWriterPrefixDue(material.verifiedLedger)) {
      return;
    }
    const prefixRecord: Uint8Array | null = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: material.seeds.signatureSeed,
            encryptionPublicKey: keySet.success.bundle.encryptionPublicKey,
            transportPublicKey: keySet.success.bundle.transportPublicKey,
          });
          return yield* upstream.e2eeProtocol.signWriterPrefix(
            material.verifiedLedger,
            signer,
          );
        }),
      ) as Effect.Effect<Uint8Array | null, unknown, never>,
    );
    if (!prefixRecord) return;
    const prefixHex = bytesToHex(prefixRecord);
    const appendReply = await bridge.cloud({
      transport: 'convex',
      kind: 'action',
      path: 'e2eeWorkspaces:appendRecord',
      workspaceId: material.workspaceId,
      args: {
        workspaceId: material.workspaceId,
        requestId: `writer-prefix-${bytesToHex(crypto.getRandomValues(new Uint8Array(12)))}`,
        recordHex: prefixHex,
      },
    });
    if (!appendReply.ok) {
      throw new ContractError(
        appendReply.errorCode ?? 'e2ee_writer_prefix_failed',
        true,
      );
    }
    const nextHead = upstream.e2eeProtocol.hashRecordBytes(prefixRecord);
    const nextLength = Number((material.verifiedLedger as any).length) + 1;
    const extended = upstream.e2eeProtocol.extendLedger(
      material.verifiedLedger,
      [prefixRecord],
      { head: nextHead, length: nextLength },
    );
    if (extended._tag !== 'Success') {
      throw new ContractError('e2ee_writer_prefix_extend_failed', false);
    }
    material.verifiedLedger = extended.success;
    material.ledgerPosition = nextLength - 1;
    material.ledgerHead = bytesToHex(nextHead.toBytes());
  }
}

/**
 * Seals an epoch key envelope for a verified active recipient device using
 * upstream `e2eeProtocol.prepareEpochEnvelope`.
 */
export async function sealEpochEnvelopeForRecipient(
  upstream: UpstreamE2eeModule,
  args: {
    readonly material: WorkspaceKeyMaterial;
    readonly recipientDeviceIdHex: string;
    readonly epoch?: number;
    readonly epochKey?: any;
    readonly ledger?: any;
  },
): Promise<{ readonly id: string; readonly frameHex: string }> {
  const material = args.material;
  const ledger = args.ledger ?? material.verifiedLedger;
  if (!ledger) {
    throw new ContractError('e2ee_ledger_unverified', false);
  }
  const epoch = args.epoch ?? material.epoch;
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed: material.seeds.signatureSeed,
    encryptionSeed: material.seeds.encryptionSeed,
    transportSeed: material.seeds.transportSeed,
  });
  if (keySet._tag !== 'Success') {
    throw new ContractError('e2ee_device_keys_invalid', false);
  }
  const genesisRes = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(material.genesisHash),
  );
  const senderRes = upstream.e2eeProtocol.Bytes.deviceId(
    hexToBytes(material.deviceId),
  );
  const recipientRes = upstream.e2eeProtocol.Bytes.deviceId(
    hexToBytes(args.recipientDeviceIdHex),
  );
  if (
    genesisRes._tag !== 'Success' ||
    senderRes._tag !== 'Success' ||
    recipientRes._tag !== 'Success'
  ) {
    throw new ContractError('e2ee_envelope_context_invalid', false);
  }
  const frame: Uint8Array = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* upstream.e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: material.seeds.signatureSeed,
          encryptionPublicKey: keySet.success.bundle.encryptionPublicKey,
          transportPublicKey: keySet.success.bundle.transportPublicKey,
        });
        const epochKey =
          args.epochKey ??
          (yield* readFreshEpochKey(upstream, material, epoch));
        return yield* upstream.e2eeProtocol.prepareEpochEnvelope({
          context: {
            genesis: genesisRes.success,
            epoch,
            sender: senderRes.success,
            recipient: recipientRes.success,
          },
          key: epochKey,
          signer,
          ledger: () => Effect.succeed(ledger),
        });
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  );
  return {
    id: bytesToHex(crypto.getRandomValues(new Uint8Array(16))),
    frameHex: bytesToHex(frame),
  };
}

export class E2eeSessionController {
  private readonly bridge: E2eeHostBridge;
  /** Durable in-memory pin: once a workspace is observed as E2EE, it can never downgrade to plaintext. */
  private readonly pinnedEncrypted = new Map<string, string>();
  /** Per-workspace state table so one halted/revoked workspace never contaminates another. */
  private readonly states = new Map<string, E2eeStateEvent>();
  /** Active workspace's live in-memory key material; wiped immediately on workspace switch or halt. */
  private activeMaterial: WorkspaceKeyMaterial | undefined;
  private activeWorkspaceId = '';
  private activeAccountId = '';
  private activeMode: 'plaintext' | 'e2ee' = 'plaintext';
  private deviceProfile: E2eeDeviceProfile = { client: 'mobile', os: 'iOS' };
  private serviceLocator: string | null = null;
  private readonly reportedDeviceProfiles = new Set<string>();
  private readonly reportedInstallations = new Set<string>();
  private readonly unlockListeners = new Set<(workspaceId: string) => void>();
  private readonly stateListeners = new Set<(event: E2eeStateEvent) => void>();
  private readonly pendingLedgerRefreshes = new Map<
    string,
    Promise<{
      readonly material: WorkspaceKeyMaterial;
      readonly records: readonly Uint8Array[];
      readonly recordsHex: readonly string[];
    }>
  >();

  constructor(bridge: E2eeHostBridge) {
    this.bridge = bridge;
  }

  setDeviceProfile(profile: E2eeDeviceProfile | undefined): void {
    if (!profile) return;
    const clean = (v?: string): string | undefined => {
      const trimmed = v?.trim().slice(0, 128);
      return trimmed ? trimmed : undefined;
    };
    const name = clean(profile.name);
    const model = clean(profile.model);
    const os = clean(profile.os);
    const osVersion = clean(profile.osVersion);
    const appVersion = clean(profile.appVersion);
    this.deviceProfile = {
      client: profile.client,
      ...(name ? { name } : {}),
      ...(model ? { model } : {}),
      ...(os ? { os } : {}),
      ...(osVersion ? { osVersion } : {}),
      ...(appVersion ? { appVersion } : {}),
    };
  }

  /**
   * Normalizes and stores the product site origin (`serviceLocator`) used by
   * the upstream Recovery Vault. Only HTTPS (or loopback HTTP for local dev)
   * without credentials is accepted; invalid values clear to `null` (fail-closed).
   */
  setServiceLocator(siteUrl: string | undefined): void {
    this.serviceLocator = normalizeRecoveryServiceLocator(siteUrl);
  }

  getServiceLocator(): string | null {
    return this.serviceLocator;
  }

  /**
   * Clears in-memory keys and transient state for a deleted workspace
   * (`e2eeWorkspaces:deleteWorkspace`) while retaining `pinnedEncrypted`
   * so an unsigned server delete response can never downgrade the workspace ID.
   */
  forgetDeletedWorkspace(workspaceId: string): void {
    if (this.activeMaterial?.workspaceId === workspaceId) {
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    for (const key of this.pendingLedgerRefreshes.keys()) {
      if (key.endsWith(`:${workspaceId}`)) {
        this.pendingLedgerRefreshes.delete(key);
      }
    }
    for (const key of this.reportedDeviceProfiles) {
      if (key.startsWith(`${workspaceId}:`)) {
        this.reportedDeviceProfiles.delete(key);
      }
    }
    for (const key of this.reportedInstallations) {
      if (key.startsWith(`${workspaceId}:`)) {
        this.reportedInstallations.delete(key);
      }
    }
    this.states.delete(workspaceId);
    if (this.activeWorkspaceId === workspaceId) {
      this.activeWorkspaceId = '';
      this.activeMode = 'plaintext';
    }
  }

  onUnlocked(listener: (workspaceId: string) => void): () => void {
    this.unlockListeners.add(listener);
    return () => {
      this.unlockListeners.delete(listener);
    };
  }

  onStateChange(listener: (event: E2eeStateEvent) => void): () => void {
    this.stateListeners.add(listener);
    return () => {
      this.stateListeners.delete(listener);
    };
  }

  get currentWorkspaceId(): string {
    return this.activeWorkspaceId;
  }

  get currentMode(): 'plaintext' | 'e2ee' {
    return this.activeMode;
  }

  isPinnedEncrypted(workspaceId: string): boolean {
    return this.pinnedEncrypted.has(workspaceId);
  }

  pinnedGenesisHash(workspaceId: string): string | undefined {
    const hash = this.pinnedEncrypted.get(workspaceId);
    return hash || undefined;
  }

  /**
   * Enforces the no-downgrade invariant: an E2EE workspace can never be started
   * in plaintext mode, and a mismatched genesis hash is refused fail-closed.
   */
  assertModeAllowed(
    workspaceId: string,
    mode: 'plaintext' | 'e2ee',
    genesisHash?: string,
  ): void {
    const pinned = this.pinnedEncrypted.get(workspaceId);
    if (pinned !== undefined) {
      if (mode !== 'e2ee') {
        throw new ContractError(
          'e2ee_downgrade_refused',
          false,
          'Encrypted workspace cannot downgrade to plaintext',
        );
      }
      if (pinned && genesisHash && pinned !== genesisHash) {
        throw new ContractError(
          'e2ee_genesis_mismatch',
          false,
          'Workspace genesis hash does not match pinned value',
        );
      }
    }
    if (mode === 'e2ee') {
      if (!pinned && genesisHash) {
        this.pinnedEncrypted.set(workspaceId, genesisHash);
      } else if (pinned === undefined) {
        this.pinnedEncrypted.set(workspaceId, genesisHash ?? '');
      }
    }
  }

  /**
   * Immediately wipes any in-memory key material from the previous workspace
   * whenever the active account or workspace changes.
   */
  onScopeChange(
    workspaceId: string,
    accountId: string,
    mode: 'plaintext' | 'e2ee',
    genesisHash?: string,
  ): void {
    this.assertModeAllowed(workspaceId, mode, genesisHash);
    if (
      this.activeMaterial &&
      (this.activeMaterial.workspaceId !== workspaceId ||
        this.activeMaterial.accountId !== accountId ||
        mode !== 'e2ee')
    ) {
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId ||
      this.activeMode !== mode
    ) {
      this.pendingLedgerRefreshes.clear();
    }
    this.activeWorkspaceId = workspaceId;
    this.activeAccountId = accountId;
    this.activeMode = mode;
    if (mode === 'plaintext') {
      this.states.set(workspaceId, { workspaceId, state: 'plaintext' });
    }
  }

  /** Returns true when `workspaceId` is pinned, active, or tracked as E2EE. */
  isWorkspaceEncrypted(workspaceId: string): boolean {
    if (!workspaceId) return false;
    if (this.pinnedEncrypted.has(workspaceId)) return true;
    if (this.activeWorkspaceId === workspaceId && this.activeMode === 'e2ee') {
      return true;
    }
    const known = this.states.get(workspaceId);
    return known !== undefined && known.state !== 'plaintext';
  }

  /** Returns the current state projection for a workspace without triggering network I/O. */
  getStatus(workspaceId: string): E2eeStateEvent {
    const known = this.states.get(workspaceId);
    if (known) return known;
    if (this.pinnedEncrypted.has(workspaceId)) {
      return {
        workspaceId,
        state: 'locked',
        genesisHash: this.pinnedGenesisHash(workspaceId),
        requiresRecovery: true,
      };
    }
    return { workspaceId, state: 'plaintext' };
  }

  /** Returns unlocked key material for the active workspace, or throws fail-closed. */
  requireUnlocked(workspaceId: string): WorkspaceKeyMaterial {
    if (
      this.activeMode !== 'e2ee' ||
      this.activeWorkspaceId !== workspaceId ||
      !this.activeMaterial
    ) {
      const state = this.getStatus(workspaceId).state;
      throw new ContractError(
        state === 'revoked'
          ? 'e2ee_device_revoked'
          : state === 'upgrade_required'
            ? 'e2ee_upgrade_required'
            : 'e2ee_workspace_locked',
        false,
      );
    }
    const status = this.states.get(workspaceId);
    if (status?.state !== 'unlocked') {
      throw new ContractError(
        status?.state === 'revoked'
          ? 'e2ee_device_revoked'
          : status?.state === 'upgrade_required'
            ? 'e2ee_upgrade_required'
            : 'e2ee_workspace_locked',
        false,
      );
    }
    return this.activeMaterial;
  }

  /**
   * Installs verified key material (with distinct 3-seed device triad and
   * verified `LedgerView`) in memory for the active E2EE workspace.
   */
  installUnlockedMaterial(material: WorkspaceKeyMaterial): E2eeStateEvent {
    assertDistinctDeviceSeeds(material.seeds);
    this.assertModeAllowed(material.workspaceId, 'e2ee', material.genesisHash);
    if (this.activeMaterial && this.activeMaterial !== material) {
      wipeKeyMaterial(this.activeMaterial);
    }
    this.activeMaterial = material;
    this.activeWorkspaceId = material.workspaceId;
    this.activeAccountId = material.accountId;
    this.activeMode = 'e2ee';
    const event = this.publishState({
      workspaceId: material.workspaceId,
      state: 'unlocked',
      genesisHash: material.genesisHash,
      epoch: material.epoch,
      deviceId: material.deviceId,
      safetyNumber: material.safetyNumber,
    });
    for (const listener of this.unlockListeners) {
      try {
        listener(material.workspaceId);
      } catch {
        // Listener isolation
      }
    }
    return event;
  }

  /**
   * Refreshes the active unlocked workspace's verified ledger from
   * `e2eeWorkspaces:history` before signing any Tag 4/7/8/12 mutation or when
   * encountering an unknown signer/epoch frame, coalescing concurrent refreshes
   * per workspace and hydrating newly rotated epoch keys from `e2eeMailbox`.
   */
  async refreshWorkspaceLedger(workspaceId: string): Promise<{
    readonly material: WorkspaceKeyMaterial;
    readonly records: readonly Uint8Array[];
    readonly recordsHex: readonly string[];
  }> {
    const material = this.requireUnlocked(workspaceId);
    const refreshKey = `${material.accountId}:${workspaceId}`;
    const existing = this.pendingLedgerRefreshes.get(refreshKey);
    if (existing) {
      return await existing;
    }
    const isStillActive = (): boolean =>
      this.activeMaterial === material &&
      this.activeWorkspaceId === workspaceId &&
      this.activeAccountId === material.accountId &&
      this.states.get(workspaceId)?.state === 'unlocked';
    const refreshPromise = (async () => {
      const upstream = await loadUpstreamE2ee();
      const fetched = await fetchAndVerifyWorkspaceLedger(
        this.bridge,
        upstream,
        {
          workspaceId,
          credential: material.deviceCredential,
          expectedGenesisHash: material.genesisHash,
        },
      );
      if (!isStillActive()) {
        throw new ContractError('e2ee_workspace_locked', false);
      }
      if (!fetched.ok) {
        if (
          fetched.haltState === 'revoked' ||
          fetched.haltState === 'upgrade_required'
        ) {
          this.haltWorkspace(workspaceId, fetched.haltState, fetched.errorCode);
        }
        throw new ContractError(
          fetched.errorCode,
          fetched.haltState === 'error',
        );
      }
      const classification =
        typeof fetched.verifiedLedger.classifyDevice === 'function'
          ? fetched.verifiedLedger.classifyDevice(
              material.deviceId.toLowerCase(),
            )
          : 'unknown';
      if (classification === 'revoked' || classification === 'member-removed') {
        this.haltWorkspace(workspaceId, 'revoked', classification, {
          deviceId: material.deviceId,
        });
        throw new ContractError('e2ee_device_revoked', false);
      }
      const previousEpoch = material.epoch;
      material.verifiedLedger = fetched.verifiedLedger;
      material.ledgerPosition = fetched.ledgerPosition;
      material.ledgerHead = fetched.ledgerHead;
      material.epoch = fetched.epoch;

      const epochEnvelopes =
        material.epochEnvelopes ??
        new Map<number, VerifiedEpochEnvelopeRecord>();
      material.epochEnvelopes = epochEnvelopes;

      if (
        !material.epochKeys.has(fetched.epoch) &&
        !epochEnvelopes.has(fetched.epoch)
      ) {
        await hydrateEpochFromMailbox(this.bridge, upstream, {
          accountId: material.accountId,
          workspaceId,
          genesisHash: material.genesisHash,
          deviceId: material.deviceId,
          ...(material.deviceCredential
            ? { deviceCredential: material.deviceCredential }
            : {}),
          safetyNumber: material.safetyNumber,
          seeds: material.seeds,
          targetEpoch: fetched.epoch,
          ledgerPosition: fetched.ledgerPosition,
          ledgerHead: fetched.ledgerHead,
          verifiedLedger: fetched.verifiedLedger,
          epochKeys: material.epochKeys,
          epochEnvelopes,
          isStillActive,
          onInstallationReported: (wsId, ep) => {
            this.reportedInstallations.add(`${wsId}:${ep}`);
          },
        });
      }

      if (!isStillActive()) {
        throw new ContractError('e2ee_workspace_locked', false);
      }

      if (
        fetched.epoch > previousEpoch &&
        (material.epochKeys.has(fetched.epoch) ||
          epochEnvelopes.has(fetched.epoch))
      ) {
        this.publishState({
          workspaceId,
          state: 'unlocked',
          genesisHash: material.genesisHash,
          safetyNumber: material.safetyNumber,
          epoch: fetched.epoch,
          deviceId: material.deviceId,
        });
      }

      return {
        material,
        records: fetched.records,
        recordsHex: fetched.recordsHex,
      };
    })();
    this.pendingLedgerRefreshes.set(refreshKey, refreshPromise);
    try {
      return await refreshPromise;
    } finally {
      if (this.pendingLedgerRefreshes.get(refreshKey) === refreshPromise) {
        this.pendingLedgerRefreshes.delete(refreshKey);
      }
    }
  }

  /**
   * Fail-closed halt for a single workspace (revoked, upgrade_required, locked,
   * awaiting_approval, awaiting_keys, or error). Immediately wipes in-memory keys
   * for that workspace without affecting any other workspace.
   */
  haltWorkspace(
    workspaceId: string,
    state: Exclude<E2eeWorkspaceStateKind, 'plaintext' | 'unlocked'>,
    reason: string,
    extra?: Partial<
      Pick<E2eeStateEvent, 'safetyNumber' | 'requiresRecovery' | 'deviceId'>
    >,
  ): E2eeStateEvent {
    if (this.activeMaterial?.workspaceId === workspaceId) {
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    for (const key of this.pendingLedgerRefreshes.keys()) {
      if (key.endsWith(`:${workspaceId}`)) {
        this.pendingLedgerRefreshes.delete(key);
      }
    }
    return this.publishState({
      workspaceId,
      state,
      genesisHash: this.pinnedGenesisHash(workspaceId),
      reason,
      ...extra,
    });
  }

  /**
   * Activates an encrypted workspace:
   * 1. Lazily loads upstream `@lody/e2ee-core`.
   * 2. Decrypts KEK-sealed local device state from `e2eeCustody`.
   * 3. Fetches signed ledger history from `e2eeWorkspaces:history` via `e2eeCloud`
   *    and cryptographically verifies every record with `e2eeProtocol.verifyLedger`
   *    (never trusting unsigned `describe` flags for authorization).
   * 4. Checks device membership/revocation against the verified `LedgerView` and
   *    checks `upgradeHaltOf` for unsupported newer ledger records.
   * 5. Hydrates or requests missing epoch keys from `e2eeMailbox` (or enters
   *    `awaiting_keys` if the epoch key is not yet delivered).
   */
  async activateWorkspace(
    workspaceId: string,
    accountId: string,
    genesisHash?: string,
  ): Promise<E2eeStateEvent> {
    this.onScopeChange(workspaceId, accountId, 'e2ee', genesisHash);
    const upstream = await loadUpstreamE2ee();

    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }

    let stored: SealedDeviceStatePayload | undefined;
    try {
      stored = await openCustodySlot(this.bridge, accountId, workspaceId);
    } catch {
      return this.haltWorkspace(workspaceId, 'locked', 'corrupt_device_slot', {
        requiresRecovery: true,
      });
    }

    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }

    if (!stored) {
      return this.haltWorkspace(workspaceId, 'locked', 'missing_device_keys', {
        requiresRecovery: true,
      });
    }

    this.assertModeAllowed(workspaceId, 'e2ee', stored.genesisHash);

    // Fetch and cryptographically verify the signed ledger history using the
    // shared paginated helper (`e2eeWorkspaces:history` + `verifyLedger`).
    const fetched = await fetchAndVerifyWorkspaceLedger(this.bridge, upstream, {
      workspaceId,
      credential: stored.deviceCredential,
    });
    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }
    if (!fetched.ok) {
      const PENDING_APPROVAL_EXPECTED_ERRORS = new Set([
        'e2ee_device_unauthorized',
        'unauthorized',
        'forbidden',
        'e2ee_not_member',
        'not_member',
      ]);
      if (
        stored.pendingState === 'awaiting_approval' &&
        fetched.haltState === 'error' &&
        PENDING_APPROVAL_EXPECTED_ERRORS.has(fetched.errorCode)
      ) {
        return this.haltWorkspace(
          workspaceId,
          'awaiting_approval',
          'awaiting_admin_approval',
          { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
        );
      }
      return this.haltWorkspace(
        workspaceId,
        fetched.haltState,
        fetched.errorCode,
      );
    }
    const page = {
      genesisHash: fetched.genesisHash,
      checkpoint: fetched.checkpoint,
      recordsHex: fetched.recordsHex,
    };
    this.assertModeAllowed(workspaceId, 'e2ee', page.genesisHash);
    const verifiedLedger = fetched.verifiedLedger;
    const deviceIdBytes = hexToBytes(stored.deviceId);
    const deviceIdVal = upstream.e2eeProtocol.Bytes.deviceId(deviceIdBytes);
    if (deviceIdVal._tag !== 'Success') {
      return this.haltWorkspace(workspaceId, 'locked', 'invalid_device_id', {
        requiresRecovery: true,
      });
    }

    // Authorize device membership strictly from the cryptographically verified LedgerView.
    const classification =
      typeof verifiedLedger.classifyDevice === 'function'
        ? verifiedLedger.classifyDevice(stored.deviceId.toLowerCase())
        : 'unknown';
    if (classification === 'revoked' || classification === 'member-removed') {
      return this.haltWorkspace(workspaceId, 'revoked', classification, {
        deviceId: stored.deviceId,
      });
    }
    if (classification !== 'active') {
      return this.haltWorkspace(
        workspaceId,
        'awaiting_approval',
        'device_not_admitted_in_verified_ledger',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
      );
    }

    const ledgerState =
      typeof verifiedLedger.inspectState === 'function'
        ? verifiedLedger.inspectState()
        : undefined;
    const currentEpoch = Number(ledgerState?.epoch?.number ?? stored.epoch);
    const epochKeys = new Map<number, Uint8Array>();
    for (const [epochStr, keyB64] of Object.entries(
      stored.epochKeysBase64 ?? {},
    )) {
      const epochNum = Number(epochStr);
      if (!Number.isInteger(epochNum) || epochNum < 0) continue;
      const keyBytes = base64ToBytes(keyB64);
      if (keyBytes.length === 32) {
        epochKeys.set(epochNum, keyBytes);
      }
    }
    const epochEnvelopes = new Map<number, VerifiedEpochEnvelopeRecord>();
    for (const [epochStr, env] of Object.entries(stored.epochEnvelopes ?? {})) {
      const epochNum = Number(epochStr);
      if (!Number.isInteger(epochNum) || epochNum < 0) continue;
      if (!env?.senderDeviceId || !env.frameBase64) continue;
      epochEnvelopes.set(epochNum, {
        senderDeviceId: env.senderDeviceId,
        frame: base64ToBytes(env.frameBase64),
      });
    }

    const seeds: DeviceKeyTriad = {
      signatureSeed: base64ToBytes(stored.signatureSeedBase64),
      encryptionSeed: base64ToBytes(stored.encryptionSeedBase64),
      transportSeed: base64ToBytes(stored.transportSeedBase64),
    };
    const wipeLocal = () => {
      seeds.signatureSeed.fill(0);
      seeds.encryptionSeed.fill(0);
      seeds.transportSeed.fill(0);
      for (const k of epochKeys.values()) k.fill(0);
      for (const e of epochEnvelopes.values()) e.frame.fill(0);
    };
    try {
      assertDistinctDeviceSeeds(seeds);
    } catch {
      wipeLocal();
      return this.haltWorkspace(workspaceId, 'locked', 'corrupt_device_seeds', {
        requiresRecovery: true,
      });
    }

    if (!epochKeys.has(currentEpoch) && !epochEnvelopes.has(currentEpoch)) {
      await hydrateEpochFromMailbox(this.bridge, upstream, {
        accountId,
        workspaceId,
        genesisHash: page.genesisHash,
        deviceId: stored.deviceId,
        ...(stored.deviceCredential
          ? { deviceCredential: stored.deviceCredential }
          : {}),
        safetyNumber: stored.safetyNumber,
        seeds,
        targetEpoch: currentEpoch,
        ledgerPosition: page.checkpoint.length - 1,
        ledgerHead: page.checkpoint.headHash,
        verifiedLedger,
        epochKeys,
        epochEnvelopes,
        existingStored: stored,
        onInstallationReported: (wsId, ep) => {
          this.reportedInstallations.add(`${wsId}:${ep}`);
        },
      });
      if (!epochKeys.has(currentEpoch) && !epochEnvelopes.has(currentEpoch)) {
        wipeLocal();
        return this.haltWorkspace(
          workspaceId,
          'awaiting_keys',
          'missing_active_epoch_key',
          { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
        );
      }
    } else if (stored.pendingState) {
      const cleared: SealedDeviceStatePayload = {
        ...stored,
        epoch: currentEpoch,
        ledgerPosition: page.checkpoint.length - 1,
        ledgerHead: page.checkpoint.headHash,
      };
      delete cleared.pendingState;
      await sealCustodySlot(this.bridge, accountId, workspaceId, cleared);
    }

    const material: WorkspaceKeyMaterial = {
      workspaceId,
      accountId,
      genesisHash: page.genesisHash,
      deviceId: stored.deviceId,
      safetyNumber: stored.safetyNumber,
      ...(stored.deviceCredential
        ? { deviceCredential: stored.deviceCredential }
        : {}),
      epoch: currentEpoch,
      ledgerPosition: page.checkpoint.length - 1,
      ledgerHead: page.checkpoint.headHash,
      seeds,
      verifiedLedger,
      epochKeys,
      epochEnvelopes,
    };

    return this.installUnlockedMaterial(material);
  }

  /**
   * Acquires a scoped encrypted Streams token via `action e2eeContent:contentStreamsToken`
   * using exact `@lody/cloud-api` `E2eeContentTokenRequest` schema (`{ workspaceId, credential }`).
   * Plaintext `/api/loro-streams/token` is never called for `.e2ee` workspaces.
   */
  async fetchContentStreamsToken(
    workspaceId: string,
    rejectedToken?: string,
  ): Promise<{
    token: string;
    attachmentToken?: string;
    bucketId: string;
    gatewayBaseUrl: string;
    expiresIn: number;
    expiresAt: number;
  }> {
    const material = this.requireUnlocked(workspaceId);
    if (!material.deviceCredential) {
      throw new ContractError('e2ee_device_credential_missing', false);
    }
    const reply = await this.bridge.cloud({
      transport: 'convex',
      kind: 'action',
      path: 'e2eeContent:contentStreamsToken',
      workspaceId,
      args: {
        workspaceId,
        credential: material.deviceCredential,
        ...(rejectedToken ? { rejectedToken } : {}),
      },
    });
    const remoteError = classifyE2eeErrorCode(reply.errorCode);
    if (remoteError) {
      this.haltWorkspace(
        workspaceId,
        remoteError,
        reply.errorCode ?? remoteError,
      );
      throw new ContractError(reply.errorCode ?? remoteError, false);
    }
    if (!reply.ok || !reply.value || typeof reply.value !== 'object') {
      throw new ContractError(
        reply.errorCode ?? 'e2ee_content_token_failed',
        true,
      );
    }
    const val = reply.value as {
      token?: string;
      attachmentToken?: string;
      bucketId?: string;
      gatewayBaseUrl?: string;
      expiresIn?: number;
      expiresAt?: number;
    };
    const bucketId =
      typeof val.bucketId === 'string' ? val.bucketId.trim() : '';
    if (!bucketId || bucketId === 'lody') {
      throw new ContractError('e2ee_content_bucket_unavailable', false);
    }
    if (
      !val.token ||
      !val.gatewayBaseUrl ||
      typeof val.expiresIn !== 'number'
    ) {
      throw new ContractError('e2ee_content_token_invalid', false);
    }
    return {
      token: val.token,
      ...(val.attachmentToken ? { attachmentToken: val.attachmentToken } : {}),
      bucketId,
      gatewayBaseUrl: val.gatewayBaseUrl,
      expiresIn: val.expiresIn,
      expiresAt: val.expiresAt ?? Date.now() + val.expiresIn * 1000,
    };
  }

  /**
   * Handles a runtime transport or backend error for an E2EE workspace,
   * transitioning fail-closed if the error indicates revocation or protocol upgrade.
   */
  observeWorkspaceError(
    workspaceId: string,
    errorCode?: string,
  ): E2eeStateEvent | undefined {
    const classified = classifyE2eeErrorCode(errorCode);
    if (!classified) return undefined;
    return this.haltWorkspace(workspaceId, classified, errorCode ?? classified);
  }

  /** Wipes all active key material on runtime shutdown/reset. */
  dispose(): void {
    if (this.activeMaterial) {
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    this.pendingLedgerRefreshes.clear();
    this.reportedDeviceProfiles.clear();
    this.reportedInstallations.clear();
    this.activeWorkspaceId = '';
    this.activeAccountId = '';
    this.activeMode = 'plaintext';
  }

  private reportDeviceProfileIfNeeded(material: WorkspaceKeyMaterial): void {
    if (!material.deviceCredential) return;
    const dedupKey = `${material.workspaceId}:${material.deviceId.toLowerCase()}`;
    if (this.reportedDeviceProfiles.has(dedupKey)) return;
    this.reportedDeviceProfiles.add(dedupKey);
    const args: Record<string, unknown> = {
      workspaceId: material.workspaceId,
      credential: material.deviceCredential,
      profile: { ...this.deviceProfile },
    };
    void this.bridge
      .cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeWorkspaces:reportDeviceProfile',
        workspaceId: material.workspaceId,
        args,
      })
      .then((reply) => {
        if (!reply.ok) {
          this.reportedDeviceProfiles.delete(dedupKey);
        }
      })
      .catch(() => {
        this.reportedDeviceProfiles.delete(dedupKey);
      });
  }

  private reportInstallationIfNeeded(material: WorkspaceKeyMaterial): void {
    if (!material.deviceCredential || !material.verifiedLedger) return;
    const envelope = material.epochEnvelopes?.get(material.epoch);
    if (!envelope) return;
    const dedupKey = `${material.workspaceId}:${material.epoch}`;
    if (this.reportedInstallations.has(dedupKey)) return;
    this.reportedInstallations.add(dedupKey);
    const credential = material.deviceCredential;
    const slot = {
      genesis: material.genesisHash.toLowerCase(),
      epoch: material.epoch,
      recipient: material.deviceId.toLowerCase(),
    };
    void this.bridge
      .cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeMailbox:status',
        workspaceId: material.workspaceId,
        args: {
          workspaceId: material.workspaceId,
          credential,
          slot,
        },
      })
      .then(async (statusReply) => {
        if (
          !statusReply.ok ||
          !statusReply.value ||
          typeof statusReply.value !== 'object'
        ) {
          this.reportedInstallations.delete(dedupKey);
          return;
        }
        const row = statusReply.value as {
          status?: unknown;
          revision?: unknown;
        };
        if (row.status === 'InstallationReported') {
          return;
        }
        if (
          typeof row.revision !== 'number' ||
          !Number.isSafeInteger(row.revision) ||
          row.revision < 0
        ) {
          this.reportedInstallations.delete(dedupKey);
          return;
        }
        const upstream = await loadUpstreamE2ee();
        const ok = await signAndReportEpochInstallation(this.bridge, upstream, {
          workspaceId: material.workspaceId,
          credential,
          genesisHash: material.genesisHash,
          epoch: material.epoch,
          deviceId: material.deviceId,
          seeds: material.seeds,
          verifiedLedger: material.verifiedLedger,
          revision: row.revision,
          source: {
            _tag: 'Envelope',
            sender: envelope.senderDeviceId.toLowerCase(),
            frameDigest: bytesToHex(sha256(envelope.frame)),
          },
        });
        if (!ok) this.reportedInstallations.delete(dedupKey);
      })
      .catch(() => {
        this.reportedInstallations.delete(dedupKey);
      });
  }

  private publishState(event: E2eeStateEvent): E2eeStateEvent {
    this.states.set(event.workspaceId, event);
    this.bridge.emitState(event);
    if (
      event.state === 'unlocked' &&
      this.activeMaterial?.workspaceId === event.workspaceId
    ) {
      this.reportDeviceProfileIfNeeded(this.activeMaterial);
      this.reportInstallationIfNeeded(this.activeMaterial);
    }
    for (const listener of this.stateListeners) {
      try {
        listener(event);
      } catch {
        // Listener isolation
      }
    }
    return event;
  }
}

async function verifyAndOpenEpochEnvelope(
  upstream: UpstreamE2eeModule,
  args: {
    genesisHash: string;
    epoch: number;
    senderDeviceId: string;
    recipientDeviceId: string;
    seeds: DeviceKeyTriad;
    frame: Uint8Array;
    verifiedLedger: unknown;
  },
): Promise<unknown | undefined> {
  const { e2eeProtocol, e2eeBrowserCrypto } = upstream;
  const genesisRes = e2eeProtocol.Bytes.genesisHash(
    hexToBytes(args.genesisHash),
  );
  const epochRes = e2eeProtocol.Bytes.epochNumber(args.epoch);
  const senderRes = e2eeProtocol.Bytes.deviceId(
    hexToBytes(args.senderDeviceId),
  );
  const recipientRes = e2eeProtocol.Bytes.deviceId(
    hexToBytes(args.recipientDeviceId),
  );
  if (
    genesisRes._tag !== 'Success' ||
    epochRes._tag !== 'Success' ||
    senderRes._tag !== 'Success' ||
    recipientRes._tag !== 'Success'
  ) {
    return undefined;
  }
  try {
    return await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const browserDevice = yield* e2eeBrowserCrypto.importBrowserDevice({
            signingPrivate: args.seeds.transportSeed,
            encryptionPrivate: args.seeds.encryptionSeed,
          });
          return yield* e2eeProtocol.openEpochEnvelope({
            context: {
              genesis: genesisRes.success,
              epoch: epochRes.success,
              sender: senderRes.success,
              recipient: recipientRes.success,
            },
            pair: browserDevice.encryption,
            frame: args.frame,
            ledger: () => Effect.succeed(args.verifiedLedger),
          });
        }),
      ) as Effect.Effect<unknown, unknown, never>,
    );
  } catch {
    return undefined;
  }
}

/**
 * Signs an upstream v2 installation report (`encodeInstallationReport`) and
 * posts it best-effort to `mutation e2eeMailbox:report`.
 */
export async function signAndReportEpochInstallation(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  args: {
    readonly workspaceId: string;
    readonly credential: string;
    readonly genesisHash: string;
    readonly epoch: number;
    readonly deviceId: string;
    readonly seeds: DeviceKeyTriad;
    readonly verifiedLedger: unknown;
    readonly revision?: number;
    readonly source:
      | {
          readonly _tag: 'Envelope';
          readonly sender: string;
          readonly frameDigest: string;
        }
      | { readonly _tag: 'LocalPublication'; readonly recordHash: string };
    readonly publicationHex?: string;
  },
): Promise<boolean> {
  if (!args.credential) return false;
  const { e2eeProtocol } = upstream;
  const ledger = args.verifiedLedger as {
    inspectState?: () => {
      epoch?: {
        number?: number;
        keyCommitment?: { toBytes?: () => Uint8Array };
        commitment?: { toBytes?: () => Uint8Array };
      };
    };
  };
  const epochInfo = ledger?.inspectState?.()?.epoch;
  const commitmentBytes =
    epochInfo?.keyCommitment?.toBytes?.() ?? epochInfo?.commitment?.toBytes?.();
  if (
    !(commitmentBytes instanceof Uint8Array) ||
    commitmentBytes.length !== 32
  ) {
    return false;
  }
  const keySet = e2eeProtocol.deriveDeviceKeySet(args.seeds);
  if (keySet._tag !== 'Success') return false;
  const ctx = {
    genesis: args.genesisHash.toLowerCase(),
    epoch: args.epoch,
    recipient: args.deviceId.toLowerCase(),
    commitment: bytesToHex(commitmentBytes),
    revision: args.revision ?? 0,
    source: args.source,
  };
  const bodyRes = e2eeProtocol.installationBody(ctx);
  if (bodyRes._tag !== 'Success') return false;
  const reportBytes = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const signer = yield* e2eeProtocol.makeDeviceKeySigner({
          signatureSeed: args.seeds.signatureSeed,
          encryptionPublicKey: keySet.success.bundle.encryptionPublicKey,
          transportPublicKey: keySet.success.bundle.transportPublicKey,
        });
        const sig = yield* signer.signDevice(
          e2eeProtocol.INSTALLATION_REPORT_DOMAIN,
          bodyRes.success,
        );
        const encoded = e2eeProtocol.encodeInstallationReport(ctx, sig);
        if (encoded._tag !== 'Success') {
          return yield* Effect.fail(
            new Error('encode_installation_report_failed'),
          );
        }
        return encoded.success as Uint8Array;
      }),
    ) as Effect.Effect<Uint8Array, unknown, never>,
  ).catch(() => undefined);
  if (!reportBytes) return false;
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'mutation',
    path: 'e2eeMailbox:report',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.credential,
      reportHex: bytesToHex(reportBytes),
      ...(args.publicationHex !== undefined
        ? { publicationHex: args.publicationHex }
        : {}),
    },
  });
  return reply.ok;
}

/**
 * Requests mailbox repair (`mutation e2eeMailbox:repair`) when a received
 * epoch envelope fails cryptographic authentication/decryption.
 */
export async function requestMailboxRepair(
  bridge: E2eeHostBridge,
  args: {
    readonly workspaceId: string;
    readonly credential: string;
    readonly slot: {
      readonly genesis: string;
      readonly epoch: number;
      readonly recipient: string;
    };
    readonly id: string;
    readonly rejectedDigest?: string;
  },
): Promise<boolean> {
  if (!args.credential || !args.id) return false;
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'mutation',
    path: 'e2eeMailbox:repair',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.credential,
      slot: {
        genesis: args.slot.genesis.toLowerCase(),
        epoch: args.slot.epoch,
        recipient: args.slot.recipient.toLowerCase(),
      },
      id: args.id,
      ...(args.rejectedDigest !== undefined
        ? { rejectedDigest: args.rejectedDigest.toLowerCase() }
        : {}),
    },
  });
  return reply.ok;
}

/**
 * Reads and verifies an epoch staged group (`query e2eeEpochStaging:readGroup`)
 * when a large-workspace rotation staged envelopes in batch groups rather than
 * direct single-envelope mailbox delivery, returning the verified envelope for
 * `args.deviceId` if present and cryptographically valid.
 */
export async function readEpochKeyFromStagedGroup(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  args: {
    readonly workspaceId: string;
    readonly credential?: string;
    readonly genesisHash: string;
    readonly targetEpoch: number;
    readonly deviceId: string;
    readonly seeds: DeviceKeyTriad;
    readonly verifiedLedger: unknown;
  },
): Promise<
  { readonly senderDeviceId: string; readonly frame: Uint8Array } | undefined
> {
  if (!args.credential || !args.verifiedLedger) return undefined;
  const { e2eeHost, e2eeProtocol } = upstream;
  const keyRes =
    typeof e2eeHost.getCommittedEpochStagingKey === 'function'
      ? e2eeHost.getCommittedEpochStagingKey(
          args.verifiedLedger,
          args.targetEpoch,
        )
      : undefined;
  if (!keyRes || keyRes._tag !== 'Success') return undefined;
  const wireKeyRes = e2eeHost.ownEpochStagedGroupKey(keyRes.success);
  if (wireKeyRes._tag !== 'Success') return undefined;
  const wireKey = wireKeyRes.success;
  if (wireKey.genesis !== args.genesisHash.toLowerCase()) return undefined;

  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeEpochStaging:readGroup',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.credential,
      key: wireKey,
    },
  });
  if (!reply.ok || reply.value === null || reply.value === undefined) {
    return undefined;
  }
  const decodedRes = e2eeHost.decodeEpochStagedGroup(reply.value);
  if (decodedRes._tag !== 'Success') return undefined;
  const group = decodedRes.success;
  if (
    group.genesis !== wireKey.genesis ||
    group.epoch !== wireKey.epoch ||
    group.commitment !== wireKey.commitment ||
    group.recordHash !== wireKey.recordHash
  ) {
    return undefined;
  }
  if (typeof e2eeProtocol.authenticateEpochStagedGroup === 'function') {
    const authRes = e2eeProtocol.authenticateEpochStagedGroup(
      group,
      args.verifiedLedger,
    );
    if (authRes && authRes._tag === 'Failure') {
      return undefined;
    }
  }
  const ownLower = args.deviceId.toLowerCase();
  const envelopes: readonly {
    readonly recipient?: string;
    readonly sender?: string;
    readonly frame?: Uint8Array;
  }[] = Array.isArray(group.envelopes) ? group.envelopes : [];
  for (const env of envelopes) {
    if (!env?.frame || !(env.frame instanceof Uint8Array)) continue;
    const routing = e2eeProtocol.envelopeRouting(env.frame);
    if (routing._tag !== 'Success') continue;
    if (routing.success.recipient !== ownLower) continue;
    const opened = await verifyAndOpenEpochEnvelope(upstream, {
      genesisHash: args.genesisHash,
      epoch: args.targetEpoch,
      senderDeviceId: routing.success.sender,
      recipientDeviceId: args.deviceId,
      seeds: args.seeds,
      frame: env.frame,
      verifiedLedger: args.verifiedLedger,
    });
    if (opened) {
      return {
        senderDeviceId: routing.success.sender,
        frame: new Uint8Array(env.frame),
      };
    }
  }
  return undefined;
}

async function hydrateEpochFromMailbox(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  args: {
    readonly accountId: string;
    readonly workspaceId: string;
    readonly genesisHash: string;
    readonly deviceId: string;
    readonly deviceCredential?: string;
    readonly safetyNumber: string;
    readonly seeds: DeviceKeyTriad;
    readonly targetEpoch: number;
    readonly ledgerPosition: number;
    readonly ledgerHead: string;
    readonly verifiedLedger: unknown;
    readonly epochKeys: Map<number, Uint8Array>;
    readonly epochEnvelopes: Map<
      number,
      { senderDeviceId: string; frame: Uint8Array }
    >;
    readonly existingStored?: SealedDeviceStatePayload;
    readonly isStillActive?: () => boolean;
    readonly onInstallationReported?: (
      workspaceId: string,
      epoch: number,
    ) => void;
  },
): Promise<boolean> {
  const mailboxReply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeMailbox:fetch',
    workspaceId: args.workspaceId,
    args: {
      workspaceId: args.workspaceId,
      credential: args.deviceCredential ?? '',
      epoch: args.targetEpoch,
      cursor: null,
      limit: 100,
      includeSlot: true,
    },
  });
  const mailboxValue =
    mailboxReply.ok &&
    mailboxReply.value &&
    typeof mailboxReply.value === 'object'
      ? (mailboxReply.value as {
          items?: Array<{ id?: string; sender?: string; frameHex?: string }>;
          slot?: { revision?: number };
        })
      : undefined;
  const slotRevision =
    typeof mailboxValue?.slot?.revision === 'number'
      ? mailboxValue.slot.revision
      : 0;

  const persistHydratedEnvelope = async (
    senderDeviceId: string,
    frameBytes: Uint8Array,
  ) => {
    if (args.isStillActive && !args.isStillActive()) {
      throw new ContractError('e2ee_workspace_locked', false);
    }
    args.epochEnvelopes.set(args.targetEpoch, {
      senderDeviceId,
      frame: frameBytes,
    });
    const epochKeysBase64: Record<string, string> = {
      ...(args.existingStored?.epochKeysBase64 ?? {}),
    };
    for (const [k, v] of args.epochKeys) {
      epochKeysBase64[String(k)] = bytesToBase64(v);
    }
    const epochEnvelopesRecord: Record<
      string,
      { senderDeviceId: string; frameBase64: string }
    > = {
      ...(args.existingStored?.epochEnvelopes ?? {}),
    };
    for (const [k, v] of args.epochEnvelopes) {
      epochEnvelopesRecord[String(k)] = {
        senderDeviceId: v.senderDeviceId,
        frameBase64: bytesToBase64(v.frame),
      };
    }
    if (args.isStillActive && !args.isStillActive()) {
      throw new ContractError('e2ee_workspace_locked', false);
    }
    await sealCustodySlot(bridge, args.accountId, args.workspaceId, {
      v: 2,
      workspaceId: args.workspaceId,
      genesisHash: args.genesisHash,
      deviceId: args.deviceId,
      ...(args.deviceCredential
        ? { deviceCredential: args.deviceCredential }
        : args.existingStored?.deviceCredential
          ? { deviceCredential: args.existingStored.deviceCredential }
          : {}),
      safetyNumber: args.safetyNumber,
      epoch: args.targetEpoch,
      ledgerPosition: args.ledgerPosition,
      ledgerHead: args.ledgerHead,
      signatureSeedBase64: bytesToBase64(args.seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(args.seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(args.seeds.transportSeed),
      epochKeysBase64,
      epochEnvelopes: epochEnvelopesRecord,
    }).catch(() => {});

    const effectiveCred =
      args.deviceCredential ?? args.existingStored?.deviceCredential;
    if (effectiveCred) {
      void signAndReportEpochInstallation(bridge, upstream, {
        workspaceId: args.workspaceId,
        credential: effectiveCred,
        genesisHash: args.genesisHash,
        epoch: args.targetEpoch,
        deviceId: args.deviceId,
        seeds: args.seeds,
        verifiedLedger: args.verifiedLedger,
        revision: slotRevision,
        source: {
          _tag: 'Envelope',
          sender: senderDeviceId.toLowerCase(),
          frameDigest: bytesToHex(sha256(frameBytes)),
        },
      })
        .then((ok) => {
          if (ok) {
            args.onInstallationReported?.(args.workspaceId, args.targetEpoch);
          }
        })
        .catch(() => {});
    }
  };

  for (const item of mailboxValue?.items ?? []) {
    if (!item?.sender || !item.frameHex) continue;
    let frameBytes: Uint8Array;
    try {
      frameBytes = hexToBytes(item.frameHex);
    } catch {
      continue;
    }
    const opened = await verifyAndOpenEpochEnvelope(upstream, {
      genesisHash: args.genesisHash,
      epoch: args.targetEpoch,
      senderDeviceId: item.sender,
      recipientDeviceId: args.deviceId,
      seeds: args.seeds,
      frame: frameBytes,
      verifiedLedger: args.verifiedLedger,
    });
    if (opened) {
      await persistHydratedEnvelope(item.sender, frameBytes);
      return true;
    }
    // Envelope failed cryptographic authentication/decryption: request repair best-effort.
    if (item.id && args.deviceCredential) {
      void requestMailboxRepair(bridge, {
        workspaceId: args.workspaceId,
        credential: args.deviceCredential,
        slot: {
          genesis: args.genesisHash,
          epoch: args.targetEpoch,
          recipient: args.deviceId,
        },
        id: item.id,
        rejectedDigest: bytesToHex(sha256(frameBytes)),
      }).catch(() => {});
    }
  }

  // Fallback for large-workspace epoch rotations staged via `e2eeEpochStaging:stageGroup`.
  const staged = await readEpochKeyFromStagedGroup(bridge, upstream, {
    workspaceId: args.workspaceId,
    credential: args.deviceCredential ?? args.existingStored?.deviceCredential,
    genesisHash: args.genesisHash,
    targetEpoch: args.targetEpoch,
    deviceId: args.deviceId,
    seeds: args.seeds,
    verifiedLedger: args.verifiedLedger,
  });
  if (staged) {
    await persistHydratedEnvelope(staged.senderDeviceId, staged.frame);
    return true;
  }
  return false;
}

/**
 * Produces a fresh owned opaque upstream `Bytes.EpochKey` for `epoch` from the
 * active unlocked workspace material (either a locally held 32-byte key, a
 * verified mailbox epoch envelope opened via X-Wing HPKE, or backward
 * recovery through the verified ledger's `previousEpochKey` history chain).
 */
export function readFreshEpochKey(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
  epoch: number,
): Effect.Effect<unknown, ContractError> {
  const raw = material.epochKeys.get(epoch);
  if (raw) {
    const keyRes = upstream.e2eeProtocol.Bytes.epochKey(raw);
    if (keyRes._tag === 'Success') {
      return Effect.succeed(keyRes.success);
    }
    return Effect.fail(new ContractError('e2ee_invalid_epoch_key', false));
  }
  const envelope = material.epochEnvelopes?.get(epoch);
  if (envelope && material.verifiedLedger) {
    return Effect.tryPromise({
      try: async () => {
        const opened = await verifyAndOpenEpochEnvelope(upstream, {
          genesisHash: material.genesisHash,
          epoch,
          senderDeviceId: envelope.senderDeviceId,
          recipientDeviceId: material.deviceId,
          seeds: material.seeds,
          frame: envelope.frame,
          verifiedLedger: material.verifiedLedger,
        });
        if (!opened) {
          throw new ContractError('e2ee_epoch_envelope_invalid', false);
        }
        return opened;
      },
      catch: (err) =>
        err instanceof ContractError
          ? err
          : new ContractError('e2ee_epoch_unavailable', false),
    });
  }
  if (Number.isInteger(epoch) && epoch >= 0 && material.verifiedLedger) {
    return Effect.tryPromise({
      try: async () => {
        const verifiedLedger = material.verifiedLedger as {
          inspectState?: () => { epoch?: { number?: number } };
        };
        const ledgerEpoch = Number(
          verifiedLedger.inspectState?.()?.epoch?.number ?? material.epoch,
        );
        if (!Number.isInteger(ledgerEpoch) || !(epoch < ledgerEpoch)) {
          throw new ContractError('e2ee_epoch_unavailable', false);
        }
        const packetRes = upstream.e2eeProtocol.epochHistoryPacket(
          verifiedLedger,
          epoch,
        );
        if (
          packetRes._tag !== 'Success' ||
          packetRes.success?.abandoned === true
        ) {
          throw new ContractError('e2ee_epoch_unavailable', false);
        }
        const candidateAnchorSet = new Set<number>();
        for (const k of material.epochKeys.keys()) {
          if (k > epoch && k <= ledgerEpoch) candidateAnchorSet.add(k);
        }
        for (const k of material.epochEnvelopes?.keys() ?? []) {
          if (k > epoch && k <= ledgerEpoch) candidateAnchorSet.add(k);
        }
        const candidateAnchors = [...candidateAnchorSet].sort((a, b) => a - b);
        const disposeKey = (
          upstream.e2eeProtocol as { disposeEpochKey?: (k: unknown) => void }
        ).disposeEpochKey;

        const tryAnchor = (anchorEpoch: number, anchorKey: unknown) => {
          try {
            const recovered = upstream.e2eeProtocol.recoverLedgerHistory(
              verifiedLedger,
              anchorKey,
              anchorEpoch,
            );
            if (recovered._tag !== 'Success') return undefined;
            const targetKey = recovered.success.get(epoch);
            for (const [kEpoch, kVal] of recovered.success) {
              if (kEpoch !== epoch) {
                disposeKey?.(kVal);
              }
            }
            return targetKey;
          } finally {
            disposeKey?.(anchorKey);
          }
        };

        for (const anchorEpoch of candidateAnchors) {
          const anchorRaw = material.epochKeys.get(anchorEpoch);
          if (anchorRaw) {
            const anchorKeyRes =
              upstream.e2eeProtocol.Bytes.epochKey(anchorRaw);
            if (anchorKeyRes._tag === 'Success') {
              const found = tryAnchor(anchorEpoch, anchorKeyRes.success);
              if (found) return found;
            }
          }
          const anchorEnvelope = material.epochEnvelopes?.get(anchorEpoch);
          if (anchorEnvelope) {
            const openedAnchor = await verifyAndOpenEpochEnvelope(upstream, {
              genesisHash: material.genesisHash,
              epoch: anchorEpoch,
              senderDeviceId: anchorEnvelope.senderDeviceId,
              recipientDeviceId: material.deviceId,
              seeds: material.seeds,
              frame: anchorEnvelope.frame,
              verifiedLedger,
            });
            if (openedAnchor) {
              const found = tryAnchor(anchorEpoch, openedAnchor);
              if (found) return found;
            }
          }
        }
        throw new ContractError('e2ee_epoch_unavailable', false);
      },
      catch: (err) =>
        err instanceof ContractError
          ? err
          : new ContractError('e2ee_epoch_unavailable', false),
    });
  }
  return Effect.fail(new ContractError('e2ee_epoch_unavailable', false));
}
