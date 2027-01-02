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
import type {
  RepoStorageParams,
  RepoStorageResult,
} from '../contract/repo-storage.ts';
import { ContractError } from './channel.ts';
import {
  E2eeLedgerCache,
  verifyLedgerRecords,
  type KnownLedger,
  type LedgerRefusal,
} from './e2ee-ledger-cache.ts';
import { deriveRoostStorageKey } from './sealed-roost-storage.ts';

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
  /** Native database; without it the ledger is read from the server on every launch. */
  repoStorage?(params: RepoStorageParams): Promise<RepoStorageResult>;
  /** Duration of one opening stage, for diagnostics. Never carries content or identifiers. */
  trace?(stage: E2eeOpenStage, milliseconds: number): void;
  saveFile?(params: E2eeSaveFileParams): Promise<E2eeSaveFileResult>;
  emitState(event: E2eeStateEvent): void;
}

export type E2eeOpenStage =
  | 'device_keys'
  | 'ledger_local'
  | 'ledger_fetch'
  | 'ledger_verify'
  | 'epoch_key'
  | 'unlock_local'
  | 'unlock_server'
  | 'content_token';

const timed = async <T>(
  bridge: E2eeHostBridge,
  stage: E2eeOpenStage,
  run: () => Promise<T>,
): Promise<T> => {
  const started = performance.now();
  try {
    return await run();
  } finally {
    bridge.trace?.(stage, performance.now() - started);
  }
};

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

const HEX_BYTES = Array.from({ length: 256 }, (_, byte) =>
  byte.toString(16).padStart(2, '0'),
);

export function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += 1) {
    out += HEX_BYTES[bytes[i]!];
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
  'e2ee_member_removed',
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

/** A host call that rejects (timeout, channel reset) is a failed reply, not a missing key. */
async function cloudReply(
  bridge: E2eeHostBridge,
  params: Parameters<E2eeHostBridge['cloud']>[0],
): ReturnType<E2eeHostBridge['cloud']> {
  try {
    return await bridge.cloud(params);
  } catch (error) {
    return {
      ok: false,
      errorCode:
        error instanceof ContractError ? error.code : 'e2ee_cloud_unavailable',
    };
  }
}

/**
 * Delays between automatic attempts while a foreground workspace waits for
 * approval, a key or the network; the last one repeats.
 */
export const E2EE_RETRY_DELAYS_MS = [
  2_000, 4_000, 8_000, 15_000, 30_000, 60_000,
] as const;

export const CUSTODY_SLOT_NAME = 'device.sealed.v2';
export const PENDING_MEMBER_JOIN_SLOT_NAME = 'member.join.pending.v1';

export function pendingMemberJoinSlotName(requestId: string): string {
  const digest = bytesToHex(
    sha256(
      new TextEncoder().encode(
        `lody-ios-pending-member-join-slot/v1\0${requestId}`,
      ),
    ),
  ).slice(0, 32);
  return `${PENDING_MEMBER_JOIN_SLOT_NAME}.${digest}`;
}

const workspaceCustodyLocks = new Map<string, Promise<unknown>>();

/**
 * Serializes custody check-and-mutate operations for the same `(accountId, workspaceId)`
 * so a stale `e2eeMembers:claim` cleanup cannot race with a concurrent new invite write.
 */
export async function withWorkspaceCustodyLock<T>(
  accountId: string,
  workspaceId: string,
  fn: () => Promise<T>,
): Promise<T> {
  const key = `${accountId}:${workspaceId}`;
  const prev = workspaceCustodyLocks.get(key) ?? Promise.resolve();
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const tail = prev.then(
    () => gate,
    () => gate,
  );
  workspaceCustodyLocks.set(key, tail);
  await prev.catch(() => undefined);
  try {
    return await fn();
  } finally {
    release();
    if (workspaceCustodyLocks.get(key) === tail) {
      workspaceCustodyLocks.delete(key);
    }
  }
}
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
  /** Pending member join request id for `e2eeMembers:claim` status polling. */
  pendingJoinRequestId?: string;
  /** Pending member join invite token for idempotent retry binding. */
  pendingJoinToken?: string;
  /** Per-request custody slot name for the pending member join identity. */
  pendingJoinSlot?: string;
}

/** Runs `use` with the account's Keychain key, whose raw bytes are wiped afterwards. */
async function withKek<T>(
  bridge: E2eeHostBridge,
  accountId: string,
  usage: 'encrypt' | 'decrypt',
  use: (key: CryptoKey) => Promise<T>,
): Promise<T> {
  const kekReply = await bridge.custody({
    operation: 'getOrCreateKek',
    accountId,
  });
  if (!kekReply.ok || !kekReply.keyBase64) {
    throw new ContractError('e2ee_custody_kek_unavailable', false);
  }
  const rawKek = base64ToBytes(kekReply.keyBase64);
  try {
    if (rawKek.byteLength !== 32) {
      throw new ContractError('e2ee_custody_kek_invalid', false);
    }
    return await use(
      await crypto.subtle.importKey(
        'raw',
        rawKek as Uint8Array<ArrayBuffer>,
        'AES-GCM',
        false,
        [usage],
      ),
    );
  } finally {
    rawKek.fill(0);
  }
}

const aadBytes = (parts: readonly string[]) =>
  new Uint8Array(new TextEncoder().encode(JSON.stringify(parts)));

/** AES-256-GCM with the account's Keychain key; `aad` binds the purpose and scope. */
export function sealWithKek(
  bridge: E2eeHostBridge,
  accountId: string,
  aad: readonly string[],
  plaintext: Uint8Array,
): Promise<Uint8Array> {
  return withKek(bridge, accountId, 'encrypt', async (key) => {
    const iv = crypto.getRandomValues(new Uint8Array(CUSTODY_IV_BYTES));
    const ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        { name: 'AES-GCM', iv, additionalData: aadBytes(aad) },
        key,
        plaintext as Uint8Array<ArrayBuffer>,
      ),
    );
    const wrapped = new Uint8Array(CUSTODY_IV_BYTES + ciphertext.byteLength);
    wrapped.set(iv, 0);
    wrapped.set(ciphertext, CUSTODY_IV_BYTES);
    return wrapped;
  });
}

export async function openWithKek(
  bridge: E2eeHostBridge,
  accountId: string,
  aad: readonly string[],
  wrapped: Uint8Array,
): Promise<Uint8Array> {
  if (wrapped.byteLength <= CUSTODY_IV_BYTES + 16) {
    throw new ContractError('e2ee_custody_corrupt', false);
  }
  return withKek(
    bridge,
    accountId,
    'decrypt',
    async (key) =>
      new Uint8Array(
        await crypto.subtle.decrypt(
          {
            name: 'AES-GCM',
            iv: new Uint8Array(wrapped.subarray(0, CUSTODY_IV_BYTES)),
            additionalData: aadBytes(aad),
          },
          key,
          new Uint8Array(wrapped.subarray(CUSTODY_IV_BYTES)),
        ),
      ),
  );
}

const custodyAad = (accountId: string, workspaceId: string, slot: string) => [
  'lody-ios-custody-v2',
  accountId,
  workspaceId,
  slot,
];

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
  const plaintext = new TextEncoder().encode(JSON.stringify(payload));
  let wrapped: Uint8Array;
  try {
    wrapped = await sealWithKek(
      bridge,
      accountId,
      custodyAad(accountId, workspaceId, slot),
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
  const decrypted = await openWithKek(
    bridge,
    accountId,
    custodyAad(accountId, workspaceId, slot),
    base64ToBytes(slotReply.dataBase64),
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
}

type StoredDevice = NonNullable<Awaited<ReturnType<typeof openCustodySlot>>>;

/** Whether this phone's saved device can read the workspace. */
export function hasEpochKeys(
  stored: StoredDevice | undefined,
): stored is StoredDevice {
  return (
    stored !== undefined &&
    Object.keys({ ...stored.epochKeysBase64, ...stored.epochEnvelopes })
      .length > 0
  );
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
      /** The reply does not continue `base`; only the full ledger can tell why. */
      readonly conflict?: true;
      /** The server's full ledger does not contain what this phone verified before. */
      readonly diverged?: true;
      readonly haltState: Exclude<
        E2eeWorkspaceStateKind,
        'plaintext' | 'unlocked'
      >;
      readonly errorCode: string;
      /** The server could not be read; nothing was learned about this device. */
      readonly unavailable?: true;
    };

export type LedgerRelation =
  'continues' | 'e2ee_ledger_rollback' | 'e2ee_ledger_fork';

/** Whether the verified `next` contains everything in the verified `held`. */
export function compareLedgers(
  upstream: UpstreamE2eeModule,
  held: any,
  next: any,
): LedgerRelation {
  const continues = (from: any, to: any) =>
    upstream.e2eeProtocol.requireLedgerContinuation(from, to)._tag ===
    'Success';
  if (!held || continues(held, next)) return 'continues';
  return continues(next, held) ? 'e2ee_ledger_rollback' : 'e2ee_ledger_fork';
}

/**
 * Reads `action e2eeWorkspaces:history` page by page and cryptographically verifies every
 * record. With `base`, an already verified ledger, only newer records are read and they
 * must continue it.
 */
export async function fetchAndVerifyWorkspaceLedger(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
  args: {
    readonly workspaceId: string;
    readonly credential?: string;
    readonly expectedGenesisHash?: string;
    readonly base?: KnownLedger;
  },
): Promise<VerifiedLedgerFetchResult> {
  const { base } = args;
  const invalid = (errorCode: string): VerifiedLedgerFetchResult => ({
    ok: false,
    haltState: 'error',
    errorCode,
    ...(base ? { conflict: true as const } : {}),
  });
  const fetchStarted = performance.now();
  const newRecordsHex: string[] = [];
  let pageGenesisHash = '';
  let pageCheckpoint: { headHash: string; length: number } | undefined;
  let nextCursor: string | null = null;
  for (let pageIndex = 0; pageIndex < 256; pageIndex += 1) {
    const historyArgs: Record<string, unknown> = {
      workspaceId: args.workspaceId,
      ...(args.credential ? { credential: args.credential } : {}),
      ...(nextCursor !== null
        ? { cursor: nextCursor }
        : { fromIndex: base?.records.length ?? 0 }),
      limit: 129,
    };
    const historyReply = await cloudReply(bridge, {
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
    // The server's ledger is shorter than `base`.
    if (base && historyReply.errorCode === 'e2ee_invalid_cursor') {
      return invalid('e2ee_ledger_rollback');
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
        unavailable: true,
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
      (!base && pageIndex === 0 && page.recordsHex.length === 0)
    ) {
      return invalid('invalid_ledger_page');
    }
    if (!pageGenesisHash) {
      pageGenesisHash = page.genesisHash;
      pageCheckpoint = page.checkpoint;
    } else if (
      page.genesisHash !== pageGenesisHash ||
      page.checkpoint.headHash !== pageCheckpoint?.headHash ||
      page.checkpoint.length !== pageCheckpoint?.length
    ) {
      return invalid('invalid_ledger_page');
    }
    newRecordsHex.push(...page.recordsHex);
    if (!page.nextCursor) {
      break;
    }
    if (page.nextCursor === nextCursor || page.recordsHex.length === 0) {
      return invalid('invalid_ledger_page');
    }
    nextCursor = page.nextCursor;
  }
  bridge.trace?.('ledger_fetch', performance.now() - fetchStarted);
  if (!pageGenesisHash || !pageCheckpoint) {
    return invalid('invalid_ledger_page');
  }
  const expectedGenesisHash = args.expectedGenesisHash ?? base?.genesisHash;
  if (
    expectedGenesisHash &&
    pageGenesisHash.toLowerCase() !== expectedGenesisHash.toLowerCase()
  ) {
    return {
      ok: false,
      haltState: 'error',
      errorCode: 'e2ee_genesis_mismatch',
    };
  }
  const checkpoint = pageCheckpoint;
  const newRecords = newRecordsHex.map((h) => hexToBytes(h));
  let verifiedLedger: any;
  if (base && newRecords.length === 0) {
    if (
      checkpoint.length !== base.records.length ||
      checkpoint.headHash.toLowerCase() !== bytesToHex(base.view.head.toBytes())
    ) {
      return invalid('e2ee_ledger_fork');
    }
    verifiedLedger = base.view;
  } else {
    const checked = await timed(bridge, 'ledger_verify', () =>
      verifyLedgerRecords(upstream, {
        genesisHash: pageGenesisHash,
        records: newRecords,
        checkpoint,
        ...(base ? { base: base.view } : {}),
      }),
    );
    if (!checked.ok) {
      if (upstream.e2eeCore.upgradeHaltOf(checked.failure) !== undefined) {
        return {
          ok: false,
          haltState: 'upgrade_required',
          errorCode: 'ledger_upgrade_required',
        };
      }
      return invalid(checked.failure?.code ?? 'ledger_verification_failed');
    }
    verifiedLedger = checked.view;
  }
  const ledgerState =
    typeof verifiedLedger.inspectState === 'function'
      ? verifiedLedger.inspectState()
      : undefined;
  return {
    ok: true,
    genesisHash: pageGenesisHash,
    checkpoint,
    recordsHex: base ? [...base.recordsHex, ...newRecordsHex] : newRecordsHex,
    records: base ? [...base.records, ...newRecords] : newRecords,
    verifiedLedger,
    epoch: Number(ledgerState?.epoch?.number ?? 0),
    ledgerPosition: checkpoint.length - 1,
    ledgerHead: checkpoint.headHash,
  };
}

const LEDGER_CONFLICT = 'e2ee_append_record_conflict';

/**
 * Appends one signed record. The server answers `ok` with `status: 'conflict'` when
 * another record came first; that record was not accepted, so this throws.
 */
export async function appendLedgerRecord(
  bridge: E2eeHostBridge,
  args: {
    readonly workspaceId: string;
    readonly requestId: string;
    readonly recordHex: string;
    readonly evidenceHex?: string;
    readonly credentialHash?: string;
    readonly machinePairingSessionId?: string;
  },
  failureCode: string,
): Promise<void> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'action',
    path: 'e2eeWorkspaces:appendRecord',
    workspaceId: args.workspaceId,
    args,
  });
  if (!reply.ok) throw new ContractError(reply.errorCode ?? failureCode, true);
  if ((reply.value as { status?: string } | undefined)?.status === 'conflict') {
    throw new ContractError(LEDGER_CONFLICT, true);
  }
}

/**
 * Runs an approval again when its record lost a race. `approve` must start from a
 * refreshed ledger and repeat every check, because the winning record may change them.
 */
export async function retryLedgerConflict<T>(
  approve: () => Promise<T>,
): Promise<T> {
  for (let attempt = 1; ; attempt += 1) {
    try {
      return await approve();
    } catch (error) {
      const conflict =
        error instanceof ContractError && error.code === LEDGER_CONFLICT;
      if (!conflict || attempt === 3) throw error;
    }
  }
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
    await appendLedgerRecord(
      bridge,
      {
        workspaceId: material.workspaceId,
        requestId: `writer-prefix-${bytesToHex(crypto.getRandomValues(new Uint8Array(12)))}`,
        recordHex: prefixHex,
      },
      'e2ee_writer_prefix_failed',
    );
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

type DeviceStatus = 'active' | 'revoked' | 'member-removed' | 'unknown';

const classifyDevice = (view: any, deviceId: string): DeviceStatus =>
  typeof view?.classifyDevice === 'function'
    ? view.classifyDevice(deviceId.toLowerCase())
    : 'unknown';
const isRemoved = (
  status: DeviceStatus,
): status is 'revoked' | 'member-removed' =>
  status === 'revoked' || status === 'member-removed';

const PENDING_APPROVAL_EXPECTED_ERRORS = new Set([
  'e2ee_device_unauthorized',
  'unauthorized',
  'forbidden',
  'e2ee_not_member',
  'not_member',
]);

interface StoredKeys {
  readonly seeds: DeviceKeyTriad;
  readonly epochKeys: Map<number, Uint8Array>;
  readonly epochEnvelopes: Map<number, VerifiedEpochEnvelopeRecord>;
  readonly wipe: () => void;
}

const holdsEpoch = (keys: StoredKeys, epoch: number) =>
  keys.epochKeys.has(epoch) || keys.epochEnvelopes.has(epoch);

/** Decodes the keys of an opened custody slot; `undefined` when the seeds are corrupt. */
function unsealStoredKeys(
  stored: SealedDeviceStatePayload,
): StoredKeys | undefined {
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
  const wipe = () => {
    seeds.signatureSeed.fill(0);
    seeds.encryptionSeed.fill(0);
    seeds.transportSeed.fill(0);
    for (const k of epochKeys.values()) k.fill(0);
    for (const e of epochEnvelopes.values()) e.frame.fill(0);
  };
  try {
    assertDistinctDeviceSeeds(seeds);
  } catch {
    wipe();
    return undefined;
  }
  return { seeds, epochKeys, epochEnvelopes, wipe };
}

const materialFrom = (
  stored: SealedDeviceStatePayload,
  accountId: string,
  keys: StoredKeys,
  ledger: {
    readonly view: unknown;
    readonly epoch: number;
    readonly length: number;
    readonly headHash: string;
  },
): WorkspaceKeyMaterial => ({
  workspaceId: stored.workspaceId,
  accountId,
  genesisHash: stored.genesisHash,
  deviceId: stored.deviceId,
  safetyNumber: stored.safetyNumber,
  ...(stored.deviceCredential
    ? { deviceCredential: stored.deviceCredential }
    : {}),
  epoch: ledger.epoch,
  ledgerPosition: ledger.length - 1,
  ledgerHead: ledger.headHash,
  seeds: keys.seeds,
  verifiedLedger: ledger.view,
  epochKeys: keys.epochKeys,
  epochEnvelopes: keys.epochEnvelopes,
});

/** How many of the newest epochs keep a notification subkey, so a push sealed just before a rotation still opens. */
export const NOTIFICATION_KEY_EPOCHS = 3;

/**
 * Notification subkeys (public `deriveNotificationKey`) of the newest epochs this device can
 * open, for the native notification extension. Empty when the bundled protocol predates the
 * derivation. The extension receives only these subkeys, never an epoch key.
 */
export async function deriveNotificationKeys(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
): Promise<{ epoch: number; keyBase64: string }[]> {
  const protocol = upstream.e2eeProtocol as {
    deriveNotificationKey?: (
      scope: { genesis: unknown; epoch: number },
      key: unknown,
    ) => { _tag: string; success?: Uint8Array };
    disposeEpochKey?: (key: unknown) => void;
  };
  if (typeof protocol.deriveNotificationKey !== 'function') return [];
  const genesis = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(material.genesisHash),
  );
  if (genesis._tag !== 'Success') return [];
  const out: { epoch: number; keyBase64: string }[] = [];
  const oldest = Math.max(0, material.epoch - (NOTIFICATION_KEY_EPOCHS - 1));
  for (let epoch = material.epoch; epoch >= oldest; epoch -= 1) {
    try {
      const epochKey = await Effect.runPromise(
        readFreshEpochKey(upstream, material, epoch),
      );
      try {
        const derived = protocol.deriveNotificationKey(
          { genesis: genesis.success, epoch },
          epochKey,
        );
        if (derived._tag === 'Success' && derived.success) {
          out.push({ epoch, keyBase64: bytesToBase64(derived.success) });
          derived.success.fill(0);
        }
      } finally {
        protocol.disposeEpochKey?.(epochKey);
      }
    } catch {
      // An epoch this device cannot open simply has no subkey.
    }
  }
  return out;
}

function membershipIdKey(membershipId: unknown): string | undefined {
  if (typeof membershipId === 'string') {
    return membershipId.toLowerCase();
  }
  if (
    membershipId &&
    typeof membershipId === 'object' &&
    'toBytes' in membershipId &&
    typeof (membershipId as { toBytes?: unknown }).toBytes === 'function'
  ) {
    const bytes = (membershipId as { toBytes: () => Uint8Array }).toBytes();
    if (bytes instanceof Uint8Array) {
      return bytesToHex(bytes);
    }
  }
  if (membershipId instanceof Uint8Array) {
    return bytesToHex(membershipId);
  }
  return undefined;
}

export type RoostWorkspaceScope = {
  readonly genesisHash: string;
  readonly deviceId: string;
  deriveStorageKey(dbName: string): Uint8Array;
};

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
  private readonly workspaceDeletedListeners = new Set<
    (workspaceId: string) => void
  >();
  private readonly workspaceDeactivatedListeners = new Set<
    (workspaceId: string) => void
  >();
  private readonly pendingLedgerRefreshes = new Map<
    string,
    Promise<{
      readonly material: WorkspaceKeyMaterial;
      readonly records: readonly Uint8Array[];
      readonly recordsHex: readonly string[];
    }>
  >();
  private readonly pendingInactiveChecks = new Map<
    string,
    Promise<E2eeStateEvent>
  >();

  /** Bumped whenever an activation in flight may no longer change the workspace. */
  private activationVersion = 0;
  private activation: Promise<E2eeStateEvent> | undefined;
  /** Version of the attempt `activation` belongs to. */
  private activationOwner = 0;
  private foreground = false;
  /** The active workspace waits for something another attempt can obtain. */
  private retryable = false;
  private retryAttempt = 0;
  private retryTimer: ReturnType<typeof setTimeout> | undefined;

  private readonly retryDelays: readonly number[];
  private readonly ledgers: E2eeLedgerCache;
  /** Unlocked from the ledger on this phone; nothing is exchanged until the server's is read. */
  private readonly unconfirmed = new WeakSet<WorkspaceKeyMaterial>();
  /** Scopes whose server ledger diverged; the local one does not unlock them again. */
  private readonly diverged = new Set<string>();

  constructor(
    bridge: E2eeHostBridge,
    retryDelays: readonly number[] = E2EE_RETRY_DELAYS_MS,
  ) {
    this.bridge = bridge;
    this.retryDelays = retryDelays;
    this.ledgers = new E2eeLedgerCache(bridge);
  }

  /** Returning to the foreground retries at once; the background never polls. */
  setForeground(active: boolean): void {
    const resumed = active && !this.foreground;
    this.foreground = active;
    if (!active) {
      this.clearRetryTimer();
    } else if (resumed && this.retryable) {
      this.retryAttempt = 0;
      void this.retry();
    }
  }

  /** True while waiting for approval, a key or the network, never for a refusal. */
  isRetryable(workspaceId: string): boolean {
    return this.retryable && this.activeWorkspaceId === workspaceId;
  }

  /** A fresh invite-only view can check a pending claim without activating its workspace. */
  bindInviteAccount(accountId: string): void {
    if (!accountId || this.activeAccountId || this.activeWorkspaceId) {
      throw new ContractError('account_changed');
    }
    this.activeAccountId = accountId;
  }

  /** User-requested attempt; joins one already running. */
  async refreshWorkspace(
    workspaceId: string,
    accountIdOverride?: string,
  ): Promise<E2eeStateEvent> {
    if (this.activeWorkspaceId !== workspaceId || this.activeMode !== 'e2ee') {
      return this.checkInactivePendingWorkspace(workspaceId, accountIdOverride);
    }
    if (this.getStatus(workspaceId).state === 'unlocked' && !this.retryable) {
      return this.getStatus(workspaceId);
    }
    this.retryAttempt = 0;
    await this.retry();
    return this.getStatus(workspaceId);
  }

  /**
   * Checks a pending invited workspace against the server ledger and mailbox/staging
   * without disturbing the currently active workspace. Never installs active key material.
   */
  private async checkInactivePendingWorkspace(
    workspaceId: string,
    accountIdOverride?: string,
  ): Promise<E2eeStateEvent> {
    const accountId = this.activeAccountId || accountIdOverride;
    if (!accountId || !workspaceId) {
      return this.getStatus(workspaceId);
    }
    const key = `${accountId}:${workspaceId}`;
    const existing = this.pendingInactiveChecks.get(key);
    if (existing) {
      return existing;
    }
    const task = this.runInactivePendingCheck(accountId, workspaceId).finally(
      () => {
        if (this.pendingInactiveChecks.get(key) === task) {
          this.pendingInactiveChecks.delete(key);
        }
      },
    );
    this.pendingInactiveChecks.set(key, task);
    return task;
  }

  private async checkPendingJoinRequestOutcome(
    accountId: string,
    workspaceId: string,
    stored: SealedDeviceStatePayload,
  ): Promise<'member_join_rejected' | 'member_join_expired' | undefined> {
    if (
      stored.pendingState !== 'awaiting_approval' ||
      !stored.pendingJoinRequestId
    ) {
      return undefined;
    }
    if (this.activeAccountId !== accountId) return undefined;
    try {
      const reply = await this.bridge.cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeMembers:claim',
        workspaceId,
        args: {
          workspaceId,
          requestId: stored.pendingJoinRequestId,
        },
      });
      if (!reply.ok) {
        const code = (reply.errorCode ?? '').toLowerCase();
        if (
          code === 'e2ee_member_request_rejected' ||
          code === 'e2ee_join_request_rejected' ||
          code === 'e2ee_member_request_cancelled'
        ) {
          return 'member_join_rejected';
        }
        if (
          code === 'e2ee_member_request_expired' ||
          code === 'e2ee_join_request_expired'
        ) {
          return 'member_join_expired';
        }
        return undefined;
      }
      const claim =
        reply.value && typeof reply.value === 'object'
          ? (reply.value as { state?: string; expiresAt?: number })
          : undefined;
      if (!claim) return undefined;
      const state =
        typeof claim.state === 'string' ? claim.state.toLowerCase() : '';
      if (
        state === 'rejected' ||
        state === 'cancelled' ||
        state === 'declined'
      ) {
        return 'member_join_rejected';
      }
      if (
        state === 'expired' ||
        (state === 'pending' &&
          typeof claim.expiresAt === 'number' &&
          claim.expiresAt > 0 &&
          claim.expiresAt <= Date.now())
      ) {
        return 'member_join_expired';
      }
      return undefined;
    } catch {
      return undefined;
    }
  }

  private async clearPendingJoinCustody(
    accountId: string,
    workspaceId: string,
    stored: Pick<
      SealedDeviceStatePayload,
      'pendingJoinSlot' | 'pendingJoinRequestId'
    >,
    deleteDeviceSlot: boolean,
  ): Promise<void> {
    const slotsToDelete = new Set<string>([PENDING_MEMBER_JOIN_SLOT_NAME]);
    if (stored.pendingJoinSlot) {
      slotsToDelete.add(stored.pendingJoinSlot);
    }
    if (stored.pendingJoinRequestId) {
      slotsToDelete.add(pendingMemberJoinSlotName(stored.pendingJoinRequestId));
    }
    for (const slot of slotsToDelete) {
      try {
        await this.bridge.custody({
          operation: 'deleteSlot',
          accountId,
          workspaceId,
          slot,
        });
      } catch {
        // Best-effort cleanup.
      }
    }
    if (deleteDeviceSlot) {
      try {
        await this.bridge.custody({
          operation: 'deleteSlot',
          accountId,
          workspaceId,
          slot: CUSTODY_SLOT_NAME,
        });
      } catch {
        // Best-effort cleanup.
      }
    }
  }

  /**
   * Re-reads local custody before acting on an async `e2eeMembers:claim` rejection/expiry
   * so a stale response for an older request can never delete or revoke a newer join request
   * or an already-unlocked device.
   */
  private async isPendingJoinStillCurrent(
    accountId: string,
    workspaceId: string,
    expected: SealedDeviceStatePayload,
  ): Promise<boolean> {
    if (!expected.pendingJoinRequestId) return false;
    const latest = await openCustodySlot(
      this.bridge,
      accountId,
      workspaceId,
    ).catch(() => undefined);
    if (!latest) return false;
    return (
      latest.pendingState === 'awaiting_approval' &&
      latest.pendingJoinRequestId === expected.pendingJoinRequestId &&
      latest.deviceId.toLowerCase() === expected.deviceId.toLowerCase()
    );
  }

  private async runInactivePendingCheck(
    accountId: string,
    workspaceId: string,
  ): Promise<E2eeStateEvent> {
    const isStillSameAccount = () =>
      !this.activeAccountId || this.activeAccountId === accountId;
    try {
      const stored = await openCustodySlot(this.bridge, accountId, workspaceId);
      if (!isStillSameAccount() || !stored) {
        return this.getStatus(workspaceId);
      }
      const currentKind = this.states.get(workspaceId)?.state;
      const hasInstalledMaterial =
        !stored.pendingState &&
        (Object.keys(stored.epochKeysBase64 ?? {}).length > 0 ||
          Object.keys(stored.epochEnvelopes ?? {}).length > 0);
      const isPending =
        stored.pendingState === 'awaiting_approval' ||
        stored.pendingState === 'awaiting_keys' ||
        currentKind === 'awaiting_approval' ||
        currentKind === 'awaiting_keys';
      if (!isPending && !hasInstalledMaterial) {
        return this.getStatus(workspaceId);
      }

      const upstream = await loadUpstreamE2ee();
      if (!isStillSameAccount()) {
        return this.getStatus(workspaceId);
      }
      const fetched = await this.readLedger(upstream, {
        accountId,
        workspaceId,
        credential: stored.deviceCredential,
        genesisHash: stored.genesisHash,
      });
      if (!isStillSameAccount()) {
        return this.getStatus(workspaceId);
      }
      if (!fetched.ok) {
        if (
          stored.pendingState === 'awaiting_approval' &&
          fetched.haltState === 'error' &&
          PENDING_APPROVAL_EXPECTED_ERRORS.has(fetched.errorCode)
        ) {
          const outcome = await this.checkPendingJoinRequestOutcome(
            accountId,
            workspaceId,
            stored,
          );
          if (!isStillSameAccount()) {
            return this.getStatus(workspaceId);
          }
          if (outcome) {
            const rejectedEvent = await withWorkspaceCustodyLock(
              accountId,
              workspaceId,
              async () => {
                const stillCurrent = await this.isPendingJoinStillCurrent(
                  accountId,
                  workspaceId,
                  stored,
                );
                if (!isStillSameAccount() || !stillCurrent) {
                  return undefined;
                }
                await this.clearPendingJoinCustody(
                  accountId,
                  workspaceId,
                  stored,
                  true,
                );
                return this.publishState({
                  workspaceId,
                  state: 'revoked',
                  genesisHash: stored.genesisHash,
                  deviceId: stored.deviceId,
                  safetyNumber: stored.safetyNumber,
                  reason: outcome,
                });
              },
            );
            return rejectedEvent ?? this.getStatus(workspaceId);
          }
          return this.publishState({
            workspaceId,
            state: 'awaiting_approval',
            genesisHash: stored.genesisHash,
            deviceId: stored.deviceId,
            safetyNumber: stored.safetyNumber,
            reason: 'awaiting_admin_approval',
          });
        }
        return {
          workspaceId,
          state: fetched.haltState,
          genesisHash: stored.genesisHash,
          deviceId: stored.deviceId,
          safetyNumber: stored.safetyNumber,
          reason: fetched.errorCode,
        };
      }

      this.assertModeAllowed(workspaceId, 'e2ee', fetched.genesisHash);
      const classification = classifyDevice(
        fetched.verifiedLedger,
        stored.deviceId,
      );
      if (isRemoved(classification)) {
        void this.ledgers.setRefusal(accountId, workspaceId, {
          state: 'revoked',
          reason: classification,
          deviceId: stored.deviceId,
        });
        return this.publishState({
          workspaceId,
          state: 'revoked',
          genesisHash: fetched.genesisHash,
          deviceId: stored.deviceId,
          safetyNumber: stored.safetyNumber,
          reason: classification,
        });
      }
      if (classification !== 'active') {
        const outcome = await this.checkPendingJoinRequestOutcome(
          accountId,
          workspaceId,
          stored,
        );
        if (!isStillSameAccount()) {
          return this.getStatus(workspaceId);
        }
        if (outcome) {
          const rejectedEvent = await withWorkspaceCustodyLock(
            accountId,
            workspaceId,
            async () => {
              const stillCurrent = await this.isPendingJoinStillCurrent(
                accountId,
                workspaceId,
                stored,
              );
              if (!isStillSameAccount() || !stillCurrent) {
                return undefined;
              }
              await this.clearPendingJoinCustody(
                accountId,
                workspaceId,
                stored,
                true,
              );
              return this.publishState({
                workspaceId,
                state: 'revoked',
                genesisHash: fetched.genesisHash,
                deviceId: stored.deviceId,
                safetyNumber: stored.safetyNumber,
                reason: outcome,
              });
            },
          );
          return rejectedEvent ?? this.getStatus(workspaceId);
        }
        return this.publishState({
          workspaceId,
          state: 'awaiting_approval',
          genesisHash: fetched.genesisHash,
          deviceId: stored.deviceId,
          safetyNumber: stored.safetyNumber,
          reason: 'device_not_admitted_in_verified_ledger',
        });
      }

      const ledgerState =
        typeof fetched.verifiedLedger.inspectState === 'function'
          ? fetched.verifiedLedger.inspectState()
          : undefined;
      const currentEpoch = Number(ledgerState?.epoch?.number ?? stored.epoch);
      const keys = unsealStoredKeys(stored);
      if (!keys) {
        return {
          workspaceId,
          state: 'locked',
          genesisHash: fetched.genesisHash,
          deviceId: stored.deviceId,
          safetyNumber: stored.safetyNumber,
          reason: 'corrupt_device_seeds',
          requiresRecovery: true,
        };
      }
      try {
        if (!holdsEpoch(keys, currentEpoch)) {
          const hydrated = await hydrateEpochKey(this.bridge, upstream, {
            accountId,
            workspaceId,
            genesisHash: fetched.genesisHash,
            deviceId: stored.deviceId,
            ...(stored.deviceCredential
              ? { deviceCredential: stored.deviceCredential }
              : {}),
            safetyNumber: stored.safetyNumber,
            seeds: keys.seeds,
            targetEpoch: currentEpoch,
            ledgerPosition: fetched.checkpoint.length - 1,
            ledgerHead: fetched.checkpoint.headHash,
            verifiedLedger: fetched.verifiedLedger,
            epochKeys: keys.epochKeys,
            epochEnvelopes: keys.epochEnvelopes,
            existingStored: stored,
            isStillActive: isStillSameAccount,
            onInstallationReported: (wsId, ep) => {
              this.reportedInstallations.add(`${wsId}:${ep}`);
            },
          });
          if (!isStillSameAccount()) {
            return this.getStatus(workspaceId);
          }
          if (
            hydrated.status === 'halted' ||
            hydrated.status === 'unavailable'
          ) {
            const state =
              hydrated.status === 'halted' ? hydrated.state : 'error';
            if (state === 'revoked' || state === 'upgrade_required') {
              return this.publishState({
                workspaceId,
                state,
                genesisHash: fetched.genesisHash,
                deviceId: stored.deviceId,
                safetyNumber: stored.safetyNumber,
                reason: hydrated.code,
              });
            }
            return {
              workspaceId,
              state,
              genesisHash: fetched.genesisHash,
              deviceId: stored.deviceId,
              safetyNumber: stored.safetyNumber,
              reason: hydrated.code,
            };
          }
          if (hydrated.status === 'missing') {
            if (stored.pendingState !== 'awaiting_keys') {
              await sealCustodySlot(this.bridge, accountId, workspaceId, {
                ...stored,
                epoch: currentEpoch,
                ledgerPosition: fetched.checkpoint.length - 1,
                ledgerHead: fetched.checkpoint.headHash,
                pendingState: 'awaiting_keys',
              }).catch(() => {});
            }
            return this.publishState({
              workspaceId,
              state: 'awaiting_keys',
              genesisHash: fetched.genesisHash,
              deviceId: stored.deviceId,
              safetyNumber: stored.safetyNumber,
              reason: 'missing_active_epoch_key',
            });
          }
          if (stored.pendingState || stored.pendingJoinSlot) {
            await this.clearPendingJoinCustody(
              accountId,
              workspaceId,
              stored,
              false,
            );
          }
        } else if (stored.pendingState) {
          const cleared: SealedDeviceStatePayload = {
            ...stored,
            epoch: currentEpoch,
            ledgerPosition: fetched.checkpoint.length - 1,
            ledgerHead: fetched.checkpoint.headHash,
          };
          delete cleared.pendingState;
          delete cleared.pendingJoinRequestId;
          delete cleared.pendingJoinToken;
          delete cleared.pendingJoinSlot;
          if (isStillSameAccount()) {
            await sealCustodySlot(
              this.bridge,
              accountId,
              workspaceId,
              cleared,
            ).catch(() => {});
            await this.clearPendingJoinCustody(
              accountId,
              workspaceId,
              stored,
              false,
            );
          }
        }
      } finally {
        keys.wipe();
      }

      // Return unlocked without switching activeMaterial/activeWorkspaceId;
      // the caller opens the workspace explicitly to run normal activation.
      return {
        workspaceId,
        state: 'unlocked',
        genesisHash: fetched.genesisHash,
        epoch: currentEpoch,
        deviceId: stored.deviceId,
        safetyNumber: stored.safetyNumber,
      };
    } catch (error) {
      return {
        workspaceId,
        state: 'error',
        reason:
          error instanceof ContractError
            ? error.code
            : 'e2ee_cloud_unavailable',
      };
    }
  }

  private async retry(): Promise<void> {
    this.clearRetryTimer();
    const workspaceId = this.activeWorkspaceId;
    const accountId = this.activeAccountId;
    try {
      if (this.activation) await this.activation;
      else if (this.activeMaterial) {
        await this.refreshWorkspaceLedger(workspaceId);
      } else {
        await this.activateWorkspace(
          workspaceId,
          accountId,
          this.pinnedGenesisHash(workspaceId),
        );
      }
    } catch {
      // The published state already says what is wrong; only waiting states retry.
      if (
        this.activeWorkspaceId === workspaceId &&
        this.activeAccountId === accountId
      ) {
        this.scheduleRetry();
      }
    }
  }

  private setRetryable(retryable: boolean): void {
    this.retryable = retryable;
    if (retryable) {
      this.scheduleRetry();
    } else {
      this.retryAttempt = 0;
      this.clearRetryTimer();
    }
  }

  private scheduleRetry(): void {
    if (!this.foreground || !this.retryable || this.retryTimer) return;
    const delay =
      this.retryDelays[
        Math.min(this.retryAttempt, this.retryDelays.length - 1)
      ];
    this.retryAttempt += 1;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = undefined;
      void this.retry();
    }, delay);
  }

  private clearRetryTimer(): void {
    clearTimeout(this.retryTimer);
    this.retryTimer = undefined;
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
    if (this.activeAccountId) {
      void this.ledgers.forget(this.activeAccountId, workspaceId);
    }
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
    for (const listener of this.workspaceDeletedListeners) {
      try {
        listener(workspaceId);
      } catch {
        // Listener isolation
      }
    }
  }

  /** This host's own display facts, for its device note and pairing requests. */
  getDeviceProfile(): Readonly<E2eeDeviceProfile> {
    return this.deviceProfile;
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

  onWorkspaceDeleted(listener: (workspaceId: string) => void): () => void {
    this.workspaceDeletedListeners.add(listener);
    return () => {
      this.workspaceDeletedListeners.delete(listener);
    };
  }

  onWorkspaceDeactivated(listener: (workspaceId: string) => void): () => void {
    this.workspaceDeactivatedListeners.add(listener);
    return () => {
      this.workspaceDeactivatedListeners.delete(listener);
    };
  }

  /**
   * Returns a read-only storage scope for the currently unlocked E2EE workspace,
   * deriving per-database keys without exposing raw device seeds.
   */
  getRoostWorkspaceScope(workspaceId: string): RoostWorkspaceScope | undefined {
    const material = this.activeMaterial;
    if (
      this.activeMode !== 'e2ee' ||
      this.activeWorkspaceId !== workspaceId ||
      this.states.get(workspaceId)?.state !== 'unlocked' ||
      !material ||
      material.workspaceId !== workspaceId
    ) {
      return undefined;
    }
    const { genesisHash, deviceId } = material;
    return {
      genesisHash,
      deviceId,
      deriveStorageKey: (dbName: string): Uint8Array => {
        if (
          this.activeMode !== 'e2ee' ||
          this.activeWorkspaceId !== workspaceId ||
          this.states.get(workspaceId)?.state !== 'unlocked' ||
          this.activeMaterial !== material
        ) {
          throw new ContractError('e2ee_workspace_locked', false);
        }
        return deriveRoostStorageKey(
          material.seeds.encryptionSeed,
          material.genesisHash,
          dbName,
        );
      },
    };
  }

  /**
   * Checks verified-ledger write authorization for the active device. Fails closed
   * when locked, revoked, removed, recovery-only, guest, or missing a verified ledger.
   */
  canWriteWorkspace(workspaceId: string): boolean {
    const material = this.activeMaterial;
    if (
      this.activeMode !== 'e2ee' ||
      this.activeWorkspaceId !== workspaceId ||
      this.states.get(workspaceId)?.state !== 'unlocked' ||
      !material ||
      material.workspaceId !== workspaceId
    ) {
      return false;
    }
    const verifiedLedger = material.verifiedLedger as
      | {
          classifyDevice?: (deviceIdHex: string) => string;
          inspectState?: () => {
            devices?: ReadonlyMap<
              string,
              { kind?: string; membershipId?: unknown }
            >;
            members?: ReadonlyMap<string, { role?: string }>;
          };
        }
      | undefined;
    if (
      !verifiedLedger ||
      typeof verifiedLedger.classifyDevice !== 'function' ||
      typeof verifiedLedger.inspectState !== 'function'
    ) {
      return false;
    }
    const normalizedDeviceId = material.deviceId.toLowerCase();
    if (verifiedLedger.classifyDevice(normalizedDeviceId) !== 'active') {
      return false;
    }
    const ledgerState = verifiedLedger.inspectState();
    const device = ledgerState?.devices?.get(normalizedDeviceId);
    if (!device) {
      return false;
    }
    if (device.kind !== 'personal' && device.kind !== 'machine') {
      return false;
    }
    const memberKey = membershipIdKey(device.membershipId);
    if (!memberKey) {
      return false;
    }
    const member = ledgerState?.members?.get(memberKey);
    if (!member) {
      return false;
    }
    return (
      member.role === 'owner' ||
      member.role === 'admin' ||
      member.role === 'member'
    );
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
    let deactivatedWorkspaceId: string | undefined;
    if (
      this.activeMaterial &&
      (this.activeMaterial.workspaceId !== workspaceId ||
        this.activeMaterial.accountId !== accountId ||
        mode !== 'e2ee')
    ) {
      deactivatedWorkspaceId = this.activeMaterial.workspaceId;
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId ||
      this.activeMode !== mode
    ) {
      this.pendingLedgerRefreshes.clear();
      this.activationVersion += 1;
      this.activation = undefined;
      this.setRetryable(false);
    }
    if (this.activeAccountId !== accountId) {
      this.ledgers.clearMemory();
      this.pendingInactiveChecks.clear();
    }
    this.activeWorkspaceId = workspaceId;
    this.activeAccountId = accountId;
    this.activeMode = mode;
    if (mode === 'plaintext') {
      this.states.set(workspaceId, { workspaceId, state: 'plaintext' });
    }
    if (deactivatedWorkspaceId) {
      for (const listener of this.workspaceDeactivatedListeners) {
        try {
          listener(deactivatedWorkspaceId);
        } catch {
          // Listener isolation
        }
      }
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

  /** Returns the locally retained verified ledger for the unlocked workspace without mutating state. */
  async getKnownLedger(workspaceId: string): Promise<KnownLedger | undefined> {
    const material = this.requireUnlocked(workspaceId);
    const inMemory = this.ledgers.getMemory(material.accountId, workspaceId);
    if (inMemory) return inMemory;
    const upstream = await loadUpstreamE2ee();
    return this.ledgers.load(
      upstream,
      material.accountId,
      workspaceId,
      material.genesisHash,
    );
  }

  /**
   * Gives the native notification extension the subkeys of the newest epochs (an empty list
   * removes them). Best effort: a failure only means pushes show their generic text.
   */
  private syncNotificationKeys(material: WorkspaceKeyMaterial, clear = false) {
    const send = async (keys: { epoch: number; keyBase64: string }[]) =>
      this.bridge.custody({
        operation: 'syncNotificationKeys',
        accountId: material.accountId,
        workspaceId: material.workspaceId,
        genesisHash: material.genesisHash,
        keys,
      });
    const run = clear
      ? send([])
      : loadUpstreamE2ee().then(async (upstream) => {
          const keys = await deriveNotificationKeys(upstream, material);
          if (keys.length > 0 && this.activeMaterial === material)
            await send(keys);
        });
    run.catch(() => {});
  }

  /**
   * Installs verified key material (with distinct 3-seed device triad and
   * verified `LedgerView`) in memory for the active E2EE workspace.
   */
  installUnlockedMaterial(material: WorkspaceKeyMaterial): E2eeStateEvent {
    assertDistinctDeviceSeeds(material.seeds);
    this.assertModeAllowed(material.workspaceId, 'e2ee', material.genesisHash);
    let deactivatedWorkspaceId: string | undefined;
    if (this.activeMaterial && this.activeMaterial !== material) {
      const previous = this.activeMaterial;
      const isDistinctIdentity =
        previous.workspaceId !== material.workspaceId ||
        previous.accountId !== material.accountId ||
        previous.genesisHash !== material.genesisHash ||
        previous.deviceId.toLowerCase() !== material.deviceId.toLowerCase() ||
        !bytesEqual(
          previous.seeds.encryptionSeed,
          material.seeds.encryptionSeed,
        );
      if (isDistinctIdentity) {
        deactivatedWorkspaceId = previous.workspaceId;
      }
      wipeKeyMaterial(previous);
    }
    this.activationVersion += 1;
    this.setRetryable(false);
    this.activeMaterial = material;
    this.activeWorkspaceId = material.workspaceId;
    this.activeAccountId = material.accountId;
    this.activeMode = 'e2ee';
    this.syncNotificationKeys(material);
    if (deactivatedWorkspaceId) {
      for (const listener of this.workspaceDeactivatedListeners) {
        try {
          listener(deactivatedWorkspaceId);
        } catch {
          // Listener isolation
        }
      }
    }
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
      const read = () =>
        this.readLedger(upstream, {
          accountId: material.accountId,
          workspaceId,
          credential: material.deviceCredential,
          genesisHash: material.genesisHash,
        });
      let held: unknown;
      let fetched: VerifiedLedgerFetchResult;
      let relation: LedgerRelation = 'continues';
      do {
        held = material.verifiedLedger;
        fetched = await read();
        if (!isStillActive()) {
          throw new ContractError('e2ee_workspace_locked', false);
        }
        if (fetched.ok) {
          relation = compareLedgers(
            upstream,
            material.verifiedLedger,
            fetched.verifiedLedger,
          );
        }
        // This phone may have added a record, such as a rotation, after the server
        // answered. Only then is an older ledger a late reply: read again.
      } while (
        fetched.ok &&
        relation === 'e2ee_ledger_rollback' &&
        held !== material.verifiedLedger
      );
      if (fetched.ok && relation !== 'continues') {
        this.diverged.add(refreshKey);
        this.haltWorkspace(workspaceId, 'error', relation);
        throw new ContractError(relation, false);
      }
      if (!fetched.ok) {
        if (
          fetched.haltState === 'revoked' ||
          fetched.haltState === 'upgrade_required' ||
          fetched.diverged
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
      this.unconfirmed.delete(material);
      const previousEpoch = material.epoch;
      material.verifiedLedger = fetched.verifiedLedger;
      material.ledgerPosition = fetched.ledgerPosition;
      material.ledgerHead = fetched.ledgerHead;
      material.epoch = fetched.epoch;

      const epochEnvelopes =
        material.epochEnvelopes ??
        new Map<number, VerifiedEpochEnvelopeRecord>();
      material.epochEnvelopes = epochEnvelopes;

      const missing =
        !material.epochKeys.has(fetched.epoch) &&
        !epochEnvelopes.has(fetched.epoch);
      let hydrated: EpochHydration | undefined;
      if (missing) {
        hydrated = await hydrateEpochKey(this.bridge, upstream, {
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
      if (hydrated?.status === 'halted') {
        this.haltWorkspace(workspaceId, hydrated.state, hydrated.code, {
          deviceId: material.deviceId,
        });
        throw new ContractError(hydrated.code, false);
      }
      const installed = !hydrated || hydrated.status === 'installed';
      // An open workspace keeps its older epochs readable and fetches the new key again.
      this.setRetryable(!installed);

      if (installed && (missing || fetched.epoch > previousEpoch)) {
        this.syncNotificationKeys(material);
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
    retryable = false,
  ): E2eeStateEvent {
    if (this.activeWorkspaceId === workspaceId) {
      this.activationVersion += 1;
      this.setRetryable(retryable);
    }
    let deviceId: string | undefined;
    if (this.activeMaterial?.workspaceId === workspaceId) {
      deviceId = this.activeMaterial.deviceId;
      if (state === 'revoked' || state === 'upgrade_required') {
        this.syncNotificationKeys(this.activeMaterial, true);
      }
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    for (const key of this.pendingLedgerRefreshes.keys()) {
      if (key.endsWith(`:${workspaceId}`)) {
        this.pendingLedgerRefreshes.delete(key);
      }
    }
    const event = this.publishState({
      workspaceId,
      state,
      genesisHash: this.pinnedGenesisHash(workspaceId),
      reason,
      ...(deviceId ? { deviceId } : {}),
      ...extra,
    });
    if (
      (state === 'revoked' || state === 'upgrade_required') &&
      event.deviceId &&
      this.activeAccountId
    ) {
      void this.ledgers.setRefusal(this.activeAccountId, workspaceId, {
        state,
        reason,
        deviceId: event.deviceId,
      });
    }
    return event;
  }

  /** Keeps a record this phone has just committed, so a restart cannot forget it. */
  async rememberCommitted(
    material: WorkspaceKeyMaterial,
    record: Uint8Array,
  ): Promise<void> {
    await this.ledgers.extend(
      material.accountId,
      material.workspaceId,
      material.verifiedLedger,
      record,
    );
  }

  /**
   * Reads the server's ledger, only the new records when this phone holds a verified one.
   * The result must contain everything verified here before: a shorter or different
   * ledger is an error, never a replacement.
   */
  private async readLedger(
    upstream: UpstreamE2eeModule,
    scope: {
      readonly accountId: string;
      readonly workspaceId: string;
      readonly credential?: string;
      readonly genesisHash: string;
    },
  ): Promise<VerifiedLedgerFetchResult> {
    const { accountId, workspaceId } = scope;
    const key = `${accountId}:${workspaceId}`;
    const read = (base?: KnownLedger) =>
      fetchAndVerifyWorkspaceLedger(this.bridge, upstream, {
        workspaceId,
        credential: scope.credential,
        expectedGenesisHash: scope.genesisHash,
        ...(base ? { base } : {}),
      });
    const known = () =>
      this.ledgers.load(upstream, accountId, workspaceId, scope.genesisHash);
    let base: KnownLedger | undefined;
    let fetched: VerifiedLedgerFetchResult;
    let relation: LedgerRelation;
    do {
      base = await known();
      fetched = await read(base);
      if (!fetched.ok && fetched.conflict) fetched = await read();
      if (!fetched.ok) return fetched;
      relation = await this.ledgers.compare(
        upstream,
        accountId,
        workspaceId,
        fetched.verifiedLedger,
      );
      // Older than a ledger verified while this reply was on its way: read again.
    } while (relation === 'e2ee_ledger_rollback' && (await known()) !== base);
    if (relation !== 'continues') {
      this.diverged.add(key);
      return {
        ok: false,
        haltState: 'error',
        errorCode: relation,
        diverged: true,
      };
    }
    this.diverged.delete(key);
    void this.ledgers.remember(accountId, workspaceId, {
      genesisHash: fetched.genesisHash,
      view: fetched.verifiedLedger,
      records: fetched.records,
      recordsHex: fetched.recordsHex,
    });
    return fetched;
  }

  /**
   * Activates an encrypted workspace:
   * 1. Lazily loads upstream `@lody/e2ee-core`.
   * 2. Decrypts KEK-sealed local device state from `e2eeCustody`.
   * 3. With `localFirst` (opening a workspace), verifies the ledger kept on this phone and,
   *    when it shows this device active and the epoch key is here, unlocks from it;
   *    the server's newer records follow at once. Otherwise fetches signed ledger history from `e2eeWorkspaces:history` via `e2eeCloud`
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
    { localFirst = false }: { readonly localFirst?: boolean } = {},
  ): Promise<E2eeStateEvent> {
    this.onScopeChange(workspaceId, accountId, 'e2ee', genesisHash);
    this.clearRetryTimer();
    const version = ++this.activationVersion;
    const activation = this.runActivation(
      workspaceId,
      accountId,
      version,
      localFirst,
    );
    this.activation = activation;
    this.activationOwner = version;
    try {
      return await activation;
    } finally {
      if (this.activation === activation) this.activation = undefined;
    }
  }

  private async runActivation(
    workspaceId: string,
    accountId: string,
    version: number,
    localFirst: boolean,
  ): Promise<E2eeStateEvent> {
    const isCurrent = () => this.activationVersion === version;
    // A newer activation, unlock or halt decides the state; an old attempt only reports it.
    const superseded = async () => {
      if (
        this.activation &&
        this.activationOwner !== version &&
        this.activeWorkspaceId === workspaceId &&
        this.activeAccountId === accountId
      ) {
        await this.activation.catch(() => {});
      }
      return this.getStatus(workspaceId);
    };
    const started = performance.now();
    const upstream = await loadUpstreamE2ee();

    if (!isCurrent()) return superseded();

    let stored: SealedDeviceStatePayload | undefined;
    try {
      stored = await openCustodySlot(this.bridge, accountId, workspaceId);
    } catch {
      if (!isCurrent()) return superseded();
      return this.haltWorkspace(workspaceId, 'locked', 'corrupt_device_slot', {
        requiresRecovery: true,
      });
    }
    this.bridge.trace?.('device_keys', performance.now() - started);

    if (!isCurrent()) return superseded();

    if (!stored) {
      return this.haltWorkspace(workspaceId, 'locked', 'missing_device_keys', {
        requiresRecovery: true,
      });
    }

    this.assertModeAllowed(workspaceId, 'e2ee', stored.genesisHash);
    const deviceIdVal = upstream.e2eeProtocol.Bytes.deviceId(
      hexToBytes(stored.deviceId),
    );
    if (deviceIdVal._tag !== 'Success') {
      return this.haltWorkspace(workspaceId, 'locked', 'invalid_device_id', {
        requiresRecovery: true,
      });
    }

    const { deviceId, genesisHash } = stored;
    const local = await timed(this.bridge, 'ledger_local', () =>
      this.ledgers.load(upstream, accountId, workspaceId, genesisHash),
    );
    const localStatus = local
      ? classifyDevice(local.view, deviceId)
      : 'unknown';
    const refusal: Pick<LedgerRefusal, 'state' | 'reason'> | undefined =
      isRemoved(localStatus)
        ? { state: 'revoked', reason: localStatus }
        : await this.ledgers.refusal(accountId, workspaceId, deviceId);
    if (!isCurrent()) return superseded();
    if (
      localFirst &&
      local &&
      localStatus === 'active' &&
      !refusal &&
      !stored.pendingState &&
      !this.diverged.has(`${accountId}:${workspaceId}`)
    ) {
      const keys = unsealStoredKeys(stored);
      const epoch = Number(local.view.inspectState().epoch.number);
      if (keys && holdsEpoch(keys, epoch)) {
        const material = materialFrom(stored, accountId, keys, {
          view: local.view,
          epoch,
          length: local.records.length,
          headHash: bytesToHex(local.view.head.toBytes()),
        });
        this.unconfirmed.add(material);
        const event = this.installUnlockedMaterial(material);
        this.bridge.trace?.('unlock_local', performance.now() - started);
        this.setRetryable(true);
        this.refreshWorkspaceLedger(workspaceId).catch(() => {
          if (this.activeMaterial === material) this.scheduleRetry();
        });
        return event;
      }
      keys?.wipe();
    }

    // Nothing on this phone can unlock the workspace: the server's ledger decides.
    const fetched = await this.readLedger(upstream, {
      accountId,
      workspaceId,
      credential: stored.deviceCredential,
      genesisHash,
    });
    if (!isCurrent()) return superseded();
    if (!fetched.ok) {
      if (
        stored.pendingState === 'awaiting_approval' &&
        fetched.haltState === 'error' &&
        PENDING_APPROVAL_EXPECTED_ERRORS.has(fetched.errorCode)
      ) {
        const outcome = await this.checkPendingJoinRequestOutcome(
          accountId,
          workspaceId,
          stored,
        );
        if (!isCurrent()) return superseded();
        if (outcome) {
          const rejectedEvent = await withWorkspaceCustodyLock(
            accountId,
            workspaceId,
            async () => {
              const stillCurrent = await this.isPendingJoinStillCurrent(
                accountId,
                workspaceId,
                stored,
              );
              if (!isCurrent() || !stillCurrent) return undefined;
              await this.clearPendingJoinCustody(
                accountId,
                workspaceId,
                stored,
                true,
              );
              return this.haltWorkspace(workspaceId, 'revoked', outcome, {
                safetyNumber: stored.safetyNumber,
                deviceId: stored.deviceId,
              });
            },
          );
          return rejectedEvent ?? superseded();
        }
        return this.haltWorkspace(
          workspaceId,
          'awaiting_approval',
          'awaiting_admin_approval',
          { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
          true,
        );
      }
      return this.haltUnlessRefused(
        workspaceId,
        fetched.haltState,
        fetched.errorCode,
        stored.deviceId,
        fetched.unavailable,
        refusal,
      );
    }
    const page = {
      genesisHash: fetched.genesisHash,
      checkpoint: fetched.checkpoint,
      recordsHex: fetched.recordsHex,
    };
    this.assertModeAllowed(workspaceId, 'e2ee', page.genesisHash);
    const verifiedLedger = fetched.verifiedLedger;

    // Authorize device membership strictly from the cryptographically verified LedgerView.
    const classification = classifyDevice(verifiedLedger, stored.deviceId);
    if (isRemoved(classification)) {
      return this.haltWorkspace(workspaceId, 'revoked', classification, {
        deviceId: stored.deviceId,
      });
    }
    if (classification !== 'active') {
      const outcome = await this.checkPendingJoinRequestOutcome(
        accountId,
        workspaceId,
        stored,
      );
      if (!isCurrent()) return superseded();
      if (outcome) {
        const rejectedEvent = await withWorkspaceCustodyLock(
          accountId,
          workspaceId,
          async () => {
            const stillCurrent = await this.isPendingJoinStillCurrent(
              accountId,
              workspaceId,
              stored,
            );
            if (!isCurrent() || !stillCurrent) return undefined;
            await this.clearPendingJoinCustody(
              accountId,
              workspaceId,
              stored,
              true,
            );
            return this.haltWorkspace(workspaceId, 'revoked', outcome, {
              safetyNumber: stored.safetyNumber,
              deviceId: stored.deviceId,
            });
          },
        );
        return rejectedEvent ?? superseded();
      }
      return this.haltWorkspace(
        workspaceId,
        'awaiting_approval',
        'device_not_admitted_in_verified_ledger',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
        true,
      );
    }

    const ledgerState =
      typeof verifiedLedger.inspectState === 'function'
        ? verifiedLedger.inspectState()
        : undefined;
    const currentEpoch = Number(ledgerState?.epoch?.number ?? stored.epoch);
    const keys = unsealStoredKeys(stored);
    if (!keys) {
      return this.haltWorkspace(workspaceId, 'locked', 'corrupt_device_seeds', {
        requiresRecovery: true,
      });
    }
    const { seeds, epochKeys, epochEnvelopes } = keys;

    if (!holdsEpoch(keys, currentEpoch)) {
      const hydrated = await timed(this.bridge, 'epoch_key', () =>
        hydrateEpochKey(this.bridge, upstream, {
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
          isStillActive: isCurrent,
          onInstallationReported: (wsId, ep) => {
            this.reportedInstallations.add(`${wsId}:${ep}`);
          },
        }),
      );
      if (!isCurrent()) {
        keys.wipe();
        return superseded();
      }
      if (hydrated.status !== 'installed') keys.wipe();
      if (hydrated.status === 'halted' || hydrated.status === 'unavailable') {
        return this.haltUnlessRefused(
          workspaceId,
          hydrated.status === 'halted' ? hydrated.state : 'error',
          hydrated.code,
          stored.deviceId,
          hydrated.status === 'unavailable',
          refusal,
        );
      }
      if (hydrated.status === 'missing') {
        return this.haltWorkspace(
          workspaceId,
          'awaiting_keys',
          'missing_active_epoch_key',
          { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
          true,
        );
      }
      if (stored.pendingState || stored.pendingJoinSlot) {
        await this.clearPendingJoinCustody(
          accountId,
          workspaceId,
          stored,
          false,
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
      delete cleared.pendingJoinRequestId;
      delete cleared.pendingJoinToken;
      delete cleared.pendingJoinSlot;
      await sealCustodySlot(this.bridge, accountId, workspaceId, cleared);
      await this.clearPendingJoinCustody(accountId, workspaceId, stored, false);
      if (!isCurrent()) {
        keys.wipe();
        return superseded();
      }
    }

    // The server's ledger shows this device active, so an earlier refusal is over.
    if (refusal) {
      void this.ledgers.setRefusal(accountId, workspaceId, undefined);
    }
    const event = this.installUnlockedMaterial(
      materialFrom(stored, accountId, keys, {
        view: verifiedLedger,
        epoch: currentEpoch,
        length: page.checkpoint.length,
        headHash: page.checkpoint.headHash,
      }),
    );
    this.bridge.trace?.('unlock_server', performance.now() - started);
    return event;
  }

  /** A failed read never turns a refusal already verified for this device into an error. */
  private haltUnlessRefused(
    workspaceId: string,
    state: Exclude<E2eeWorkspaceStateKind, 'plaintext' | 'unlocked'>,
    code: string,
    deviceId: string,
    unavailable = false,
    refusal?: Pick<LedgerRefusal, 'state' | 'reason'>,
  ): E2eeStateEvent {
    if (state === 'error' && refusal) {
      return this.haltWorkspace(
        workspaceId,
        refusal.state,
        refusal.reason,
        { deviceId },
        // The app may have been updated since, which only the server's ledger can show.
        refusal.state === 'upgrade_required' && unavailable,
      );
    }
    const known = this.states.get(workspaceId);
    if (
      unavailable &&
      (known?.state === 'revoked' || known?.state === 'upgrade_required') &&
      known.deviceId === deviceId
    ) {
      return this.haltWorkspace(
        workspaceId,
        known.state,
        known.reason ?? code,
        {
          deviceId,
        },
      );
    }
    return this.haltWorkspace(
      workspaceId,
      state,
      code,
      { deviceId },
      unavailable,
    );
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
    routeCandidates?: string[];
    expiresIn: number;
    expiresAt: number;
  }> {
    const material = this.requireUnlocked(workspaceId);
    if (!material.deviceCredential) {
      throw new ContractError('e2ee_device_credential_missing', false);
    }
    const { deviceCredential } = material;
    // Every exchange of content needs this token. After an unlock from the local ledger it is
    // handed out only once the server's ledger is read, so nothing is sent under a
    // retired key or after a removal this phone has not seen yet.
    const confirmation = this.unconfirmed.has(material)
      ? this.refreshWorkspaceLedger(workspaceId).then(
          () => undefined,
          (error: unknown) => ({ error }),
        )
      : undefined;
    const reply = await timed(this.bridge, 'content_token', () =>
      this.bridge.cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeContent:contentStreamsToken',
        workspaceId,
        args: {
          workspaceId,
          credential: deviceCredential,
          ...(rejectedToken ? { rejectedToken } : {}),
        },
      }),
    );
    const remoteError = classifyE2eeErrorCode(reply.errorCode);
    if (remoteError) {
      this.haltWorkspace(
        workspaceId,
        remoteError,
        reply.errorCode ?? remoteError,
      );
      throw new ContractError(reply.errorCode ?? remoteError, false);
    }
    const unconfirmed = await confirmation;
    if (unconfirmed) throw unconfirmed.error;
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
      routeCandidates?: unknown;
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
      ...knownRoutes(val.routeCandidates),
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
    this.activationVersion += 1;
    this.activation = undefined;
    this.foreground = false;
    this.setRetryable(false);
    const deactivatedWorkspaceId = this.activeMaterial?.workspaceId;
    if (this.activeMaterial) {
      wipeKeyMaterial(this.activeMaterial);
      this.activeMaterial = undefined;
    }
    const disposeVersion = this.activationVersion;
    if (this.ledgers.hasPendingWrites) {
      void this.ledgers.flush().finally(() => {
        if (this.activationVersion === disposeVersion) {
          this.ledgers.clearMemory();
        }
      });
    } else {
      this.ledgers.clearMemory();
    }
    this.pendingLedgerRefreshes.clear();
    this.reportedDeviceProfiles.clear();
    this.reportedInstallations.clear();
    this.activeWorkspaceId = '';
    this.activeAccountId = '';
    this.activeMode = 'plaintext';
    if (deactivatedWorkspaceId) {
      for (const listener of this.workspaceDeactivatedListeners) {
        try {
          listener(deactivatedWorkspaceId);
        } catch {
          // Listener isolation
        }
      }
    }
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
        // The server accepts only an envelope it stores in the mailbox; a key read
        // from a staged group has none.
        if (row.status === 'NeedsEnvelope') return;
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

type EnvelopeOpenResult =
  | { readonly status: 'opened'; readonly key: unknown }
  /** These exact bytes can never be opened, or their sender was retired. */
  | { readonly status: 'rejected' | 'retired' }
  /** Wrong routing, an unknown sender or a local failure says nothing about the bytes. */
  | { readonly status: 'skipped' };

/**
 * Opens an epoch envelope under the verified ledger. The key always has to match
 * the ledger's commitment for `epoch`, and this device has to be active.
 *
 * `received` is for mailbox bytes: the epoch must be current and the sender still
 * active. `installed` is for envelopes that already passed that check, or that a
 * committed rotation record vouches for. They stay readable after the epoch or
 * their sender is retired, as an installed key does on the other clients.
 */
async function openEnvelope(
  upstream: UpstreamE2eeModule,
  args: {
    readonly genesisHash: string;
    readonly epoch: number;
    readonly senderDeviceId: string;
    readonly recipientDeviceId: string;
    readonly seeds: DeviceKeyTriad;
    readonly frame: Uint8Array;
    readonly verifiedLedger: unknown;
  },
  source: 'received' | 'installed',
): Promise<EnvelopeOpenResult> {
  const { e2eeProtocol, e2eeBrowserCrypto } = upstream;
  const view = args.verifiedLedger as any;
  const recipientId = args.recipientDeviceId.toLowerCase();
  const senderId = args.senderDeviceId.toLowerCase();
  const routing = e2eeProtocol.envelopeRouting(args.frame);
  if (
    routing._tag !== 'Success' ||
    routing.success.genesis !== args.genesisHash.toLowerCase() ||
    routing.success.epoch !== args.epoch ||
    routing.success.recipient !== recipientId ||
    routing.success.sender !== senderId
  ) {
    return { status: 'skipped' };
  }
  const genesis = e2eeProtocol.Bytes.genesisHash(hexToBytes(args.genesisHash));
  const epoch = e2eeProtocol.Bytes.epochNumber(args.epoch);
  const sender = e2eeProtocol.Bytes.deviceId(hexToBytes(senderId));
  const recipient = e2eeProtocol.Bytes.deviceId(hexToBytes(recipientId));
  if (
    genesis._tag !== 'Success' ||
    epoch._tag !== 'Success' ||
    sender._tag !== 'Success' ||
    recipient._tag !== 'Success'
  ) {
    return { status: 'skipped' };
  }
  const context = {
    genesis: genesis.success,
    epoch: epoch.success,
    sender: sender.success,
    recipient: recipient.success,
  };
  try {
    const devices = view.inspectState().devices;
    const own = devices.get(recipientId);
    const signingKey = e2eeProtocol.historicalDeviceSigningKey(
      view,
      sender.success,
    );
    const fact = e2eeProtocol.epochHistoryPacket(view, args.epoch);
    if (
      !own ||
      signingKey._tag !== 'Success' ||
      fact._tag !== 'Success' ||
      fact.success.abandoned
    ) {
      return { status: 'skipped' };
    }
    const signed = e2eeProtocol.authenticateEpochEnvelopeSignature(
      context,
      signingKey.success,
      args.frame,
    );
    if (signed._tag !== 'Success') {
      return {
        status:
          (signed.failure as { code?: string }).code === 'bad-signature'
            ? 'rejected'
            : 'skipped',
      };
    }
    if (source === 'received' && !devices.has(senderId)) {
      return { status: 'retired' };
    }
    const key = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const device = yield* e2eeBrowserCrypto.importBrowserDevice({
            signingPrivate: args.seeds.transportSeed,
            encryptionPrivate: args.seeds.encryptionSeed,
          });
          if (source === 'received') {
            return yield* e2eeProtocol.openEpochEnvelope({
              context,
              pair: device.encryption,
              frame: args.frame,
              ledger: () => Effect.succeed(view),
            });
          }
          const opened = yield* e2eeProtocol.openEpochKeyHpke(
            device.encryption,
            own.encryptionPublicKey,
            context,
            signed.success,
          );
          const commitment = e2eeProtocol.commitEpochKey(
            view.genesis,
            args.epoch,
            opened,
          );
          if (
            commitment._tag !== 'Success' ||
            !commitment.success.equals(fact.success.commitment)
          ) {
            return yield* Effect.fail({ code: 'commitment-mismatch' });
          }
          return opened;
        }),
      ) as Effect.Effect<unknown, unknown, never>,
    );
    return { status: 'opened', key };
  } catch (error) {
    const code = (error as { code?: string } | undefined)?.code;
    return {
      status:
        code === 'bad-signature' ||
        code === 'commitment-mismatch' ||
        code === 'open-failed'
          ? 'rejected'
          : 'skipped',
    };
  }
}

async function openInstalledEnvelope(
  upstream: UpstreamE2eeModule,
  material: WorkspaceKeyMaterial,
  epoch: number,
): Promise<unknown | undefined> {
  const envelope = material.epochEnvelopes?.get(epoch);
  if (!envelope || !material.verifiedLedger) return undefined;
  const opened = await openEnvelope(
    upstream,
    {
      genesisHash: material.genesisHash,
      epoch,
      senderDeviceId: envelope.senderDeviceId,
      recipientDeviceId: material.deviceId,
      seeds: material.seeds,
      frame: envelope.frame,
      verifiedLedger: material.verifiedLedger,
    },
    'installed',
  );
  return opened.status === 'opened' ? opened.key : undefined;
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

type StagedEnvelopeResult =
  | {
      readonly status: 'installed';
      readonly senderDeviceId: string;
      readonly frame: Uint8Array;
    }
  | { readonly status: 'missing' }
  | { readonly status: 'unavailable'; readonly code: string };

/**
 * Reads this device's envelope from the group staged with the committed rotation
 * record (`query e2eeEpochStaging:readGroup`). Web and desktop rotations deliver
 * every key this way and leave the mailbox empty.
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
): Promise<StagedEnvelopeResult> {
  const missing = { status: 'missing' } as const;
  if (!args.credential || !args.verifiedLedger) return missing;
  const { e2eeHost, e2eeProtocol } = upstream;
  const view = args.verifiedLedger as any;
  const committed = e2eeHost.getCommittedEpochStagingKey(
    view,
    args.targetEpoch,
  );
  if (committed._tag !== 'Success') return missing;
  const wireKeyRes = e2eeHost.ownEpochStagedGroupKey(committed.success);
  if (wireKeyRes._tag !== 'Success') return missing;
  const wireKey = wireKeyRes.success;
  if (wireKey.genesis !== args.genesisHash.toLowerCase()) return missing;

  const reply = await cloudReply(bridge, {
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
  if (!reply.ok) {
    // The server's answer to a device the rotation did not include.
    if (reply.errorCode === 'e2ee_staging_unauthorized') return missing;
    return {
      status: 'unavailable',
      code: reply.errorCode ?? 'e2ee_cloud_unavailable',
    };
  }
  if (reply.value === null || reply.value === undefined) return missing;
  const decoded = e2eeHost.decodeEpochStagedGroup(reply.value as any);
  if (decoded._tag !== 'Success') return missing;
  const group = decoded.success;
  if (
    group.genesis !== wireKey.genesis ||
    group.epoch !== wireKey.epoch ||
    group.commitment !== wireKey.commitment ||
    group.recordHash !== wireKey.recordHash
  ) {
    return missing;
  }
  const authenticated = e2eeProtocol.authenticateEpochStagedGroup(view, group);
  if (authenticated._tag !== 'Success') return missing;
  const senderDeviceId = bytesToHex(authenticated.success.sender.toBytes());
  const own = args.deviceId.toLowerCase();
  const envelope = group.envelopes.find(
    (row: { readonly recipient: string }) => row.recipient === own,
  );
  if (!envelope) return missing;
  const opened = await openEnvelope(
    upstream,
    {
      genesisHash: args.genesisHash,
      epoch: args.targetEpoch,
      senderDeviceId,
      recipientDeviceId: args.deviceId,
      seeds: args.seeds,
      frame: envelope.frame,
      verifiedLedger: view,
    },
    'installed',
  );
  if (opened.status !== 'opened') return missing;
  disposeOpenedKey(upstream, opened.key);
  return {
    status: 'installed',
    senderDeviceId,
    frame: new Uint8Array(envelope.frame),
  };
}

function disposeOpenedKey(upstream: UpstreamE2eeModule, key: unknown): void {
  (
    upstream.e2eeProtocol as { disposeEpochKey?: (key: unknown) => void }
  ).disposeEpochKey?.(key);
}

type EpochHydration =
  | { readonly status: 'installed' }
  /** Every source was read and none holds a usable envelope yet. */
  | { readonly status: 'missing' }
  | { readonly status: 'unavailable'; readonly code: string }
  | {
      readonly status: 'halted';
      readonly state: 'revoked' | 'upgrade_required';
      readonly code: string;
    };

const MAX_MAILBOX_PAGES = 16;

/**
 * Obtains this device's key for the current epoch from the mailbox or from the
 * rotation's staged group, and stores the verified envelope. Envelopes that can
 * never be opened are reported for repair so another device sends a new one.
 */
async function hydrateEpochKey(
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
    readonly isStillActive: () => boolean;
    readonly onInstallationReported?: (
      workspaceId: string,
      epoch: number,
    ) => void;
  },
): Promise<EpochHydration> {
  const credential =
    args.deviceCredential ?? args.existingStored?.deviceCredential;

  const persist = async (senderDeviceId: string, frame: Uint8Array) => {
    // Pairing may have replaced this identity meanwhile; never write the old one back.
    const latest = await openCustodySlot(
      bridge,
      args.accountId,
      args.workspaceId,
    ).catch(() => undefined);
    if (
      !args.isStillActive() ||
      (latest && latest.deviceId.toLowerCase() !== args.deviceId.toLowerCase())
    ) {
      return false;
    }
    args.epochEnvelopes.set(args.targetEpoch, { senderDeviceId, frame });
    const epochKeysBase64: Record<string, string> = {
      ...(args.existingStored?.epochKeysBase64 ?? {}),
    };
    for (const [k, v] of args.epochKeys) {
      epochKeysBase64[String(k)] = bytesToBase64(v);
    }
    const epochEnvelopes: Record<
      string,
      { senderDeviceId: string; frameBase64: string }
    > = {
      ...(args.existingStored?.epochEnvelopes ?? {}),
    };
    for (const [k, v] of args.epochEnvelopes) {
      epochEnvelopes[String(k)] = {
        senderDeviceId: v.senderDeviceId,
        frameBase64: bytesToBase64(v.frame),
      };
    }
    // A failed write costs another fetch on the next launch, not this session.
    await sealCustodySlot(bridge, args.accountId, args.workspaceId, {
      v: 2,
      workspaceId: args.workspaceId,
      genesisHash: args.genesisHash,
      deviceId: args.deviceId,
      ...(credential ? { deviceCredential: credential } : {}),
      safetyNumber: args.safetyNumber,
      epoch: args.targetEpoch,
      ledgerPosition: args.ledgerPosition,
      ledgerHead: args.ledgerHead,
      signatureSeedBase64: bytesToBase64(args.seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(args.seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(args.seeds.transportSeed),
      epochKeysBase64,
      epochEnvelopes,
    }).catch(() => {});
    // Clear any lingering pending-join slots once epoch keys are installed.
    const pendingSlots = new Set<string>();
    if (args.existingStored?.pendingJoinSlot) {
      pendingSlots.add(args.existingStored.pendingJoinSlot);
    }
    if (args.existingStored?.pendingJoinRequestId) {
      pendingSlots.add(
        pendingMemberJoinSlotName(args.existingStored.pendingJoinRequestId),
      );
    }
    if (args.existingStored?.pendingState) {
      pendingSlots.add(PENDING_MEMBER_JOIN_SLOT_NAME);
    }
    for (const slot of pendingSlots) {
      await bridge
        .custody({
          operation: 'deleteSlot',
          accountId: args.accountId,
          workspaceId: args.workspaceId,
          slot,
        })
        .catch(() => {});
    }
    return true;
  };

  const unusable: { id: string; digest: string }[] = [];
  let unavailable: string | undefined;
  let cursor: string | null = null;
  for (let page = 0; page < MAX_MAILBOX_PAGES; page += 1) {
    const reply = await cloudReply(bridge, {
      transport: 'convex',
      kind: 'query',
      path: 'e2eeMailbox:fetch',
      workspaceId: args.workspaceId,
      args: {
        workspaceId: args.workspaceId,
        credential: credential ?? '',
        epoch: args.targetEpoch,
        cursor,
        limit: 100,
        includeSlot: true,
      },
    });
    const halted = classifyE2eeErrorCode(reply.errorCode);
    if (halted) {
      return {
        status: 'halted',
        state: halted,
        code: reply.errorCode ?? halted,
      };
    }
    if (!reply.ok) {
      unavailable = reply.errorCode ?? 'e2ee_cloud_unavailable';
      break;
    }
    const value = (reply.value ?? {}) as {
      items?: Array<{ sender?: string; frameHex?: string }>;
      next?: string | null;
      slot?: { revision?: number };
    };
    for (const item of value.items ?? []) {
      if (!item?.sender || !item.frameHex) continue;
      let frame: Uint8Array;
      try {
        frame = hexToBytes(item.frameHex);
      } catch {
        continue;
      }
      const opened = await openEnvelope(
        upstream,
        {
          genesisHash: args.genesisHash,
          epoch: args.targetEpoch,
          senderDeviceId: item.sender,
          recipientDeviceId: args.deviceId,
          seeds: args.seeds,
          frame,
          verifiedLedger: args.verifiedLedger,
        },
        'received',
      );
      const digest = bytesToHex(sha256(frame));
      if (opened.status === 'opened') {
        disposeOpenedKey(upstream, opened.key);
        if (!(await persist(item.sender, frame))) return { status: 'missing' };
        if (credential) {
          void signAndReportEpochInstallation(bridge, upstream, {
            workspaceId: args.workspaceId,
            credential,
            genesisHash: args.genesisHash,
            epoch: args.targetEpoch,
            deviceId: args.deviceId,
            seeds: args.seeds,
            verifiedLedger: args.verifiedLedger,
            revision: value.slot?.revision ?? 0,
            source: {
              _tag: 'Envelope',
              sender: item.sender.toLowerCase(),
              frameDigest: digest,
            },
          })
            .then((ok) => {
              if (ok) {
                args.onInstallationReported?.(
                  args.workspaceId,
                  args.targetEpoch,
                );
              }
            })
            .catch(() => {});
        }
        return { status: 'installed' };
      }
      // The same repair ids as the shared client, so a repeat changes nothing.
      if (opened.status === 'rejected') {
        unusable.push({ id: `rejected:${args.targetEpoch}:${digest}`, digest });
      } else if (opened.status === 'retired') {
        unusable.push({ id: `retired:${digest}`, digest });
      }
    }
    if (!value.next || value.next === cursor || !value.items?.length) break;
    cursor = value.next;
  }

  const staged = await readEpochKeyFromStagedGroup(bridge, upstream, {
    workspaceId: args.workspaceId,
    credential,
    genesisHash: args.genesisHash,
    targetEpoch: args.targetEpoch,
    deviceId: args.deviceId,
    seeds: args.seeds,
    verifiedLedger: args.verifiedLedger,
  });
  if (staged.status === 'installed') {
    return (await persist(staged.senderDeviceId, staged.frame))
      ? { status: 'installed' }
      : { status: 'missing' };
  }
  if (staged.status === 'unavailable') {
    const halted = classifyE2eeErrorCode(staged.code);
    if (halted) return { status: 'halted', state: halted, code: staged.code };
    unavailable ??= staged.code;
  }
  if (credential && args.isStillActive()) {
    for (const { id, digest } of unusable) {
      await requestMailboxRepair(bridge, {
        workspaceId: args.workspaceId,
        credential,
        slot: {
          genesis: args.genesisHash,
          epoch: args.targetEpoch,
          recipient: args.deviceId,
        },
        id,
        rejectedDigest: digest,
      }).catch(() => false);
    }
  }
  return unavailable
    ? { status: 'unavailable', code: unavailable }
    : { status: 'missing' };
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
  if (Number.isInteger(epoch) && epoch >= 0 && material.verifiedLedger) {
    return Effect.tryPromise({
      try: async () => {
        const installed = await openInstalledEnvelope(
          upstream,
          material,
          epoch,
        );
        if (installed) return installed;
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
          const anchorKey = await openInstalledEnvelope(
            upstream,
            material,
            anchorEpoch,
          );
          if (anchorKey) {
            const found = tryAnchor(anchorEpoch, anchorKey);
            if (found) return found;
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

/** Route names the selector understands; anything else is ignored. */
function knownRoutes(value: unknown): { routeCandidates?: string[] } {
  if (!Array.isArray(value)) return {};
  const routes = ['tokyo', 'gcp'].filter((route) => value.includes(route));
  return routes.length > 0 ? { routeCandidates: routes } : {};
}
