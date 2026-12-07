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

export interface WorkspaceKeyMaterial {
  readonly workspaceId: string;
  readonly accountId: string;
  readonly genesisHash: string;
  readonly deviceId: string;
  readonly safetyNumber: string;
  epoch: number;
  ledgerPosition: number;
  ledgerHead: string;
  /** Signing private key / seed for ECDSA-P384 execution intents (wiped on wipe()). */
  signingSeed: Uint8Array;
  /** Active epoch symmetric keys (32 bytes each, keyed by epoch number; wiped on wipe()). */
  readonly epochKeys: Map<number, Uint8Array>;
}

export function wipeKeyMaterial(material: WorkspaceKeyMaterial): void {
  material.signingSeed.fill(0);
  for (const key of material.epochKeys.values()) {
    key.fill(0);
  }
  material.epochKeys.clear();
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

interface StoredDeviceSlot {
  v: 1;
  workspaceId: string;
  genesisHash: string;
  deviceId: string;
  safetyNumber: string;
  epoch: number;
  ledgerPosition: number;
  ledgerHead: string;
  signingSeedBase64: string;
  epochKeysBase64: Record<string, string>;
  pendingState?: 'awaiting_approval' | 'awaiting_keys';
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
   * Installs verified key material in memory for the active E2EE workspace
   * (used after custody restore, pairing completion, or workspace creation).
   */
  installUnlockedMaterial(material: WorkspaceKeyMaterial): E2eeStateEvent {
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
   * Activates an encrypted workspace by loading upstream E2EE core lazily,
   * checking server workspace admission/ledger head via `e2eeCloud`, and
   * hydrating sealed device state from `e2eeCustody`.
   */
  async activateWorkspace(
    workspaceId: string,
    accountId: string,
    genesisHash?: string,
  ): Promise<E2eeStateEvent> {
    this.onScopeChange(workspaceId, accountId, 'e2ee', genesisHash);

    // Ensure upstream E2EE browser bundle loads cleanly before any crypto work.
    await loadUpstreamE2ee();

    // Bail out if another workspace took over while loading.
    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }

    const describe = await this.bridge.cloud({
      transport: 'convex',
      kind: 'query',
      path: 'e2eeWorkspaces:describe',
      workspaceId,
      args: { workspaceId },
    });

    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }

    const classified = classifyE2eeErrorCode(describe.errorCode);
    if (classified) {
      return this.haltWorkspace(
        workspaceId,
        classified,
        describe.errorCode ?? classified,
      );
    }

    if (describe.ok && describe.value && typeof describe.value === 'object') {
      const record = describe.value as Record<string, unknown>;
      const remoteGenesis =
        typeof record.genesisHash === 'string' ? record.genesisHash : undefined;
      if (remoteGenesis) {
        this.assertModeAllowed(workspaceId, 'e2ee', remoteGenesis);
      }
      if (record.upgradeRequired === true) {
        return this.haltWorkspace(
          workspaceId,
          'upgrade_required',
          'protocol_upgrade_required',
        );
      }
    }

    const slotReply = await this.bridge.custody({
      operation: 'readSlot',
      accountId,
      workspaceId,
      slot: 'device.state.v1',
    });

    if (
      this.activeWorkspaceId !== workspaceId ||
      this.activeAccountId !== accountId
    ) {
      return this.getStatus(workspaceId);
    }

    if (!slotReply.ok || !slotReply.dataBase64) {
      return this.haltWorkspace(workspaceId, 'locked', 'missing_device_keys', {
        requiresRecovery: true,
      });
    }

    let stored: StoredDeviceSlot;
    try {
      const jsonText = new TextDecoder().decode(
        base64ToBytes(slotReply.dataBase64),
      );
      stored = JSON.parse(jsonText) as StoredDeviceSlot;
      if (
        stored.v !== 1 ||
        stored.workspaceId !== workspaceId ||
        typeof stored.genesisHash !== 'string' ||
        !stored.genesisHash ||
        typeof stored.deviceId !== 'string' ||
        !stored.deviceId
      ) {
        throw new Error('malformed_device_slot');
      }
    } catch {
      return this.haltWorkspace(workspaceId, 'locked', 'corrupt_device_slot', {
        requiresRecovery: true,
      });
    }

    if (stored.pendingState === 'awaiting_approval') {
      return this.haltWorkspace(
        workspaceId,
        'awaiting_approval',
        'awaiting_admin_approval',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
      );
    }
    if (stored.pendingState === 'awaiting_keys') {
      return this.haltWorkspace(
        workspaceId,
        'awaiting_keys',
        'awaiting_epoch_keys',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
      );
    }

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

    if (!epochKeys.has(stored.epoch)) {
      for (const k of epochKeys.values()) k.fill(0);
      return this.haltWorkspace(
        workspaceId,
        'awaiting_keys',
        'missing_active_epoch_key',
        { safetyNumber: stored.safetyNumber, deviceId: stored.deviceId },
      );
    }

    const material: WorkspaceKeyMaterial = {
      workspaceId,
      accountId,
      genesisHash: stored.genesisHash,
      deviceId: stored.deviceId,
      safetyNumber: stored.safetyNumber,
      epoch: stored.epoch,
      ledgerPosition: stored.ledgerPosition,
      ledgerHead: stored.ledgerHead,
      signingSeed: base64ToBytes(stored.signingSeedBase64),
      epochKeys,
    };

    return this.installUnlockedMaterial(material);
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
