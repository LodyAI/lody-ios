import { Effect } from 'effect';
import type {
  E2eeCloudParams,
  E2eeCloudResult,
  E2eeCustodyParams,
  E2eeCustodyResult,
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
  readonly epochEnvelopes?: Map<number, VerifiedEpochEnvelopeRecord>;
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

  constructor(bridge: E2eeHostBridge) {
    this.bridge = bridge;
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
    this.activeWorkspaceId = workspaceId;
    this.activeAccountId = accountId;
    this.activeMode = mode;
    if (mode === 'plaintext') {
      this.states.set(workspaceId, { workspaceId, state: 'plaintext' });
    }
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
    return this.publishState({
      workspaceId: material.workspaceId,
      state: 'unlocked',
      genesisHash: material.genesisHash,
      epoch: material.epoch,
      deviceId: material.deviceId,
      safetyNumber: material.safetyNumber,
    });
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

    if (stored.pendingState === 'awaiting_approval') {
      return this.haltWorkspace(
        workspaceId,
        'awaiting_approval',
        'awaiting_admin_approval',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
      );
    }

    // Fetch and cryptographically verify the signed ledger history using exact
    // `@lody/cloud-api` `E2eeWorkspaceHistoryRequest` paging (`fromIndex`, `limit`, `cursor`).
    const allRecordsHex: string[] = [];
    let pageGenesisHash = '';
    let pageCheckpoint: { headHash: string; length: number } | undefined;
    let nextCursor: string | null = null;
    for (let pageIndex = 0; pageIndex < 256; pageIndex += 1) {
      const historyArgs: Record<string, unknown> = {
        workspaceId,
        ...(stored.deviceCredential
          ? { credential: stored.deviceCredential }
          : {}),
        ...(nextCursor !== null ? { cursor: nextCursor } : { fromIndex: 0 }),
        limit: 129,
      };
      const historyReply = await this.bridge.cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeWorkspaces:history',
        workspaceId,
        args: historyArgs,
      });

      if (
        this.activeWorkspaceId !== workspaceId ||
        this.activeAccountId !== accountId
      ) {
        return this.getStatus(workspaceId);
      }

      const remoteError = classifyE2eeErrorCode(historyReply.errorCode);
      if (remoteError) {
        return this.haltWorkspace(
          workspaceId,
          remoteError,
          historyReply.errorCode ?? remoteError,
        );
      }

      if (
        !historyReply.ok ||
        !historyReply.value ||
        typeof historyReply.value !== 'object'
      ) {
        return this.haltWorkspace(
          workspaceId,
          'error',
          historyReply.errorCode ?? 'ledger_unavailable',
        );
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
        return this.haltWorkspace(workspaceId, 'error', 'invalid_ledger_page');
      }
      if (!pageGenesisHash) {
        pageGenesisHash = page.genesisHash;
        pageCheckpoint = page.checkpoint;
      } else if (
        page.genesisHash !== pageGenesisHash ||
        page.checkpoint.headHash !== pageCheckpoint?.headHash ||
        page.checkpoint.length !== pageCheckpoint?.length
      ) {
        return this.haltWorkspace(workspaceId, 'error', 'invalid_ledger_page');
      }
      allRecordsHex.push(...page.recordsHex);
      if (!page.nextCursor) {
        break;
      }
      if (page.nextCursor === nextCursor || page.recordsHex.length === 0) {
        return this.haltWorkspace(workspaceId, 'error', 'invalid_ledger_page');
      }
      nextCursor = page.nextCursor;
    }
    if (!pageGenesisHash || !pageCheckpoint || allRecordsHex.length === 0) {
      return this.haltWorkspace(workspaceId, 'error', 'invalid_ledger_page');
    }
    const page = {
      genesisHash: pageGenesisHash,
      checkpoint: pageCheckpoint,
      recordsHex: allRecordsHex,
    };
    this.assertModeAllowed(workspaceId, 'e2ee', page.genesisHash);

    const anchorRes = upstream.e2eeProtocol.Bytes.genesisHash(
      hexToBytes(page.genesisHash),
    );
    const tipHashRes = upstream.e2eeProtocol.Bytes.recordHash(
      hexToBytes(page.checkpoint.headHash),
    );
    if (anchorRes._tag !== 'Success' || tipHashRes._tag !== 'Success') {
      return this.haltWorkspace(workspaceId, 'error', 'invalid_ledger_anchor');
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
      const err = verifyRes.failure;
      const upgradeHalt = upstream.e2eeCore.upgradeHaltOf(err);
      if (upgradeHalt) {
        return this.haltWorkspace(
          workspaceId,
          'upgrade_required',
          'ledger_upgrade_required',
        );
      }
      return this.haltWorkspace(
        workspaceId,
        'error',
        err?.code ?? 'ledger_verification_failed',
      );
    }

    const verifiedLedger = verifyRes.success;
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
      // Pull encrypted epoch key envelope from e2eeMailbox using exact `@lody/cloud-api`
      // `E2eeMailboxRequests['fetch']` schema and verify + open via X-Wing HPKE.
      const mailboxReply = await this.bridge.cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeMailbox:fetch',
        workspaceId,
        args: {
          workspaceId,
          credential: stored.deviceCredential ?? '',
          epoch: currentEpoch,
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
              items?: Array<{ sender?: string; frameHex?: string }>;
            })
          : undefined;
      for (const item of mailboxValue?.items ?? []) {
        if (!item?.sender || !item.frameHex) continue;
        let frameBytes: Uint8Array;
        try {
          frameBytes = hexToBytes(item.frameHex);
        } catch {
          continue;
        }
        const opened = await verifyAndOpenEpochEnvelope(upstream, {
          genesisHash: page.genesisHash,
          epoch: currentEpoch,
          senderDeviceId: item.sender,
          recipientDeviceId: stored.deviceId,
          seeds,
          frame: frameBytes,
          verifiedLedger,
        });
        if (opened) {
          epochEnvelopes.set(currentEpoch, {
            senderDeviceId: item.sender,
            frame: frameBytes,
          });
          // Re-seal updated custody slot so cold restart does not need mailbox refetch.
          await sealCustodySlot(this.bridge, accountId, workspaceId, {
            ...stored,
            epoch: currentEpoch,
            ledgerPosition: page.checkpoint.length - 1,
            ledgerHead: page.checkpoint.headHash,
            epochEnvelopes: {
              ...(stored.epochEnvelopes ?? {}),
              [String(currentEpoch)]: {
                senderDeviceId: item.sender,
                frameBase64: bytesToBase64(frameBytes),
              },
            },
          }).catch(() => {});
          break;
        }
      }
      if (!epochKeys.has(currentEpoch) && !epochEnvelopes.has(currentEpoch)) {
        wipeLocal();
        return this.haltWorkspace(
          workspaceId,
          'awaiting_keys',
          'missing_active_epoch_key',
          { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
        );
      }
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
    this.activeWorkspaceId = '';
    this.activeAccountId = '';
    this.activeMode = 'plaintext';
  }

  private publishState(event: E2eeStateEvent): E2eeStateEvent {
    this.states.set(event.workspaceId, event);
    this.bridge.emitState(event);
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
 * Produces a fresh owned opaque upstream `Bytes.EpochKey` for `epoch` from the
 * active unlocked workspace material (either a locally held 32-byte key or a
 * verified mailbox epoch envelope opened via X-Wing HPKE).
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
  return Effect.fail(new ContractError('e2ee_epoch_unavailable', false));
}
