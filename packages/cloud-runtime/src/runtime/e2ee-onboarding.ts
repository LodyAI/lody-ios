import type { DeviceNotes } from './e2ee-device-notes.ts';
import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  generateDeviceCredential,
  makeWorkspaceSlug,
} from './e2ee-cloud-adapter.ts';
import {
  appendDueWriterPrefixes,
  appendLedgerRecord,
  retryLedgerConflict,
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  fetchAndVerifyWorkspaceLedger,
  hexToBytes,
  loadUpstreamE2ee,
  openCustodySlot,
  openWithKek,
  sealCustodySlot,
  sealEpochEnvelopeForRecipient,
  sealWithKek,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type VerifiedLedgerFetchResult,
} from './e2ee-session.ts';
import {
  queryE2eeWorkspaces,
  withOpenedWorkspaces,
  type RecoveryWorkspace,
} from './e2ee-recovery-workspaces.ts';
import type {
  E2eeCloudParams,
  E2eePairApproveResult,
} from '../contract/e2ee.ts';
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

const PENDING_WORKSPACE_CREATE_SLOT_PREFIX = 'workspace.create.pending.v1.';

interface PendingWorkspaceCreateIntent {
  v: 1;
  accountId: string;
  name: string;
  slug: string;
  explicitSlug?: string;
  requestId: string;
  genesisHash: string;
  genesisRecordHex: string;
  deviceId: string;
  safetyNumber: string;
  deviceCredential: string;
  deviceCredentialHash: string;
  signatureSeedBase64: string;
  encryptionSeedBase64: string;
  transportSeedBase64: string;
  epoch0Base64: string;
  createdAt: number;
}

/** Refusals that prove the service holds nothing for this request, as on the web
 * (`create-e2ee-workspace.ts`). Sending the saved request again could never succeed. */
const UNRESERVED_REFUSALS: ReadonlySet<string> = new Set([
  'e2ee_creation_not_enabled',
  'e2ee_creation_deleted',
  'e2ee_genesis_already_bound',
  'e2ee_account_identity_conflict',
  'workspace_slug_taken',
  'workspace_slug_unavailable',
  'free_workspace_limit_reached',
  'workspace_checkout_already_pending',
]);

function pendingCreateSlotName(
  trimmedName: string,
  explicitSlug: string | undefined,
): string {
  const digest = bytesToHex(
    sha256(
      new TextEncoder().encode(
        `lody-ios-pending-create-intent/v1\0${trimmedName}\0${explicitSlug ?? ''}`,
      ),
    ),
  ).slice(0, 32);
  return `${PENDING_WORKSPACE_CREATE_SLOT_PREFIX}${digest}`;
}

const pendingCreateAad = (accountId: string, slot: string) => [
  'lody-ios-pending-workspace-create-v1',
  accountId,
  slot,
];

async function sealPendingWorkspaceCreate(
  bridge: E2eeHostBridge,
  accountId: string,
  slot: string,
  intent: PendingWorkspaceCreateIntent,
): Promise<void> {
  const plaintext = new TextEncoder().encode(JSON.stringify(intent));
  let wrapped: Uint8Array;
  try {
    wrapped = await sealWithKek(
      bridge,
      accountId,
      pendingCreateAad(accountId, slot),
      plaintext,
    );
  } finally {
    plaintext.fill(0);
  }
  const writeReply = await bridge.custody({
    operation: 'writeSlot',
    accountId,
    slot,
    dataBase64: bytesToBase64(wrapped),
  });
  if (!writeReply.ok) {
    throw new ContractError('e2ee_custody_write_failed', true);
  }
}

async function openPendingWorkspaceCreate(
  bridge: E2eeHostBridge,
  accountId: string,
  slot: string,
): Promise<PendingWorkspaceCreateIntent | undefined> {
  const slotReply = await bridge.custody({
    operation: 'readSlot',
    accountId,
    slot,
  });
  if (!slotReply.ok || !slotReply.dataBase64) return undefined;
  let decrypted: Uint8Array;
  try {
    decrypted = await openWithKek(
      bridge,
      accountId,
      pendingCreateAad(accountId, slot),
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
    ) as PendingWorkspaceCreateIntent;
    if (
      parsed.v !== 1 ||
      parsed.accountId !== accountId ||
      !parsed.requestId ||
      !parsed.genesisHash ||
      !parsed.genesisRecordHex ||
      !parsed.deviceId ||
      !parsed.deviceCredential ||
      !parsed.deviceCredentialHash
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

async function deletePendingWorkspaceCreate(
  bridge: E2eeHostBridge,
  accountId: string,
  slot: string,
): Promise<void> {
  try {
    await bridge.custody({
      operation: 'deleteSlot',
      accountId,
      slot,
    });
  } catch {
    // Best-effort cleanup after workspace custody is finalized.
  }
}

function generateDistinctDeviceSeeds(): DeviceKeyTriad {
  const seeds: DeviceKeyTriad = {
    signatureSeed: randomBytes(32),
    encryptionSeed: randomBytes(32),
    transportSeed: randomBytes(32),
  };
  assertDistinctDeviceSeeds(seeds);
  return seeds;
}

/**
 * Encrypts the recovery private package into a portable JSON file payload using
 * PBKDF2-SHA256 + AES-256-GCM (WebCrypto iOS 16.4 compatible) so no plaintext
 * private keys ever touch disk or share sheets.
 */
async function sealRecoveryBundleJson(
  recoveryPackage: {
    formatVersion: number;
    deviceId: string;
    workspaceId?: string;
    genesisHash?: string;
    signatureSeed: Uint8Array;
    transportPublic: Uint8Array;
    encryptionPublic: Uint8Array;
    transportPrivate: Uint8Array;
    encryptionPrivate: Uint8Array;
    credentialSecret: Uint8Array;
  },
  metadata: {
    workspaceId: string;
    workspaceName: string;
    genesisHash: string;
    epoch0: Uint8Array;
    deviceSeeds: {
      signatureSeedBase64: string;
      encryptionSeedBase64: string;
      transportSeedBase64: string;
      deviceId: string;
    };
    deviceCredential: string;
  },
  password?: string,
): Promise<{ recoveryBundleJson: string; recoveryFileName: string }> {
  const passphrase = password?.normalize('NFC').trim() ?? '';
  if (passphrase.length === 0) {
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
  const epoch0Base64 = bytesToBase64(metadata.epoch0);
  const plaintext = new TextEncoder().encode(
    JSON.stringify({
      formatVersion: recoveryPackage.formatVersion,
      workspaceId: metadata.workspaceId,
      genesisHash: metadata.genesisHash,
      deviceId: recoveryPackage.deviceId,
      signatureSeedBase64: bytesToBase64(recoveryPackage.signatureSeed),
      encryptionPrivateBase64: bytesToBase64(recoveryPackage.encryptionPrivate),
      transportPrivateBase64: bytesToBase64(recoveryPackage.transportPrivate),
      credentialSecretBase64: bytesToBase64(recoveryPackage.credentialSecret),
      epoch0Base64,
      epochKeysBase64: { '0': epoch0Base64 },
      deviceSeeds: metadata.deviceSeeds,
      deviceCredential: metadata.deviceCredential,
    }),
  );
  const aad = new TextEncoder().encode(
    JSON.stringify([
      'lody-e2ee-recovery-file/v2',
      metadata.workspaceId,
      metadata.genesisHash,
      recoveryPackage.deviceId,
    ]),
  );
  let ciphertext: Uint8Array;
  try {
    ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        { name: 'AES-GCM', iv: new Uint8Array(iv), additionalData: aad },
        wrapKey,
        plaintext,
      ),
    );
  } finally {
    plaintext.fill(0);
  }
  const recoveryFileName = `lody-recovery-${metadata.workspaceId.slice(0, 8)}.lodykey.json`;
  const recoveryBundleJson = JSON.stringify(
    {
      v: 2,
      kind: 'lody-e2ee-recovery-bundle',
      workspaceId: metadata.workspaceId,
      genesisHash: metadata.genesisHash,
      deviceId: recoveryPackage.deviceId,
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
    },
    null,
    2,
  );
  return { recoveryBundleJson, recoveryFileName };
}

const LATER_APPROVAL_INTERVAL_MS = 10_000;

type ConvexCall = Extract<E2eeCloudParams, { transport: 'convex' }>;

interface PendingPairingState {
  readonly mode: 'requester' | 'approver';
  readonly direction: 'approver-shows' | 'requester-shows';
  readonly pairingSessionId: string;
  readonly workspaceId?: string;
  readonly secret: Uint8Array;
  readonly seeds?: DeviceKeyTriad;
  readonly deviceIdHex?: string;
  deviceCredential?: string;
  readonly safetyNumber?: string;
  requestId?: string;
  requestDigest?: Uint8Array;
  decodedRequest?: any;
  /** The first verified request of an approver session: the one shown to the person. */
  requestHex?: string;
  requestTagHex?: string;
  shownSafetyNumber?: string;
  /** The cleaned, authenticated label the approval page showed. */
  shownLabel?: string;
  targetWorkspaces?: Array<{ workspaceId: string; genesisHash: string }>;
  /** Approved workspaces whose new identity is already in custody. */
  installedWorkspaceIds?: Set<string>;
  /** Every requested workspace that an approval covers. */
  approvedWorkspaceIds?: Set<string>;
  /** Tags of approvals whose approver was checked against the ledger. */
  checkedApprovals?: Set<string>;
  /** Set while approvals are still read after the page reported the join. */
  collecting?: boolean;
  /** The exact join request, until the service has confirmed it. */
  unconfirmed?: ConvexCall;
  /** The workspaces the approval page offered, by id. */
  offeredWorkspaces?: ReadonlyMap<string, RecoveryWorkspace>;
  /** The exact approval, until the service has confirmed it: a retry resends what the
   * service may already hold. */
  publication?: {
    readonly call: ConvexCall;
    readonly admissions: readonly DeviceAdmission[];
  };
  /** Workspaces whose approval the service has confirmed. */
  publishedWorkspaceIds?: Set<string>;
  /** The approval under way. Allow pressed again after a timeout gets its result. */
  approving?: Promise<E2eePairApproveResult>;
  /** An admission may be in a ledger, so this request can no longer be declined. */
  signing?: boolean;
  /** Set once a requester start/request has been cancelled or withdrawn. */
  cancelled?: boolean;
  /** Prevents duplicate decline mutations when an in-flight submit settles after cancel. */
  declined?: boolean;
  /** Client-supplied attempt ids associated with this pending requester state. */
  attemptIds?: Set<string>;
  /** In-flight submit call so concurrent retries or cancellations share one request. */
  sendingPromise?: Promise<'sent' | 'unanswered'>;
  /** The account that sent a join request. */
  readonly accountId?: string;
  readonly createdAtMs: number;
  readonly expiresAtMs: number;
}

/** The new device's signed admission to one workspace, with its current key. */
interface DeviceAdmission {
  readonly workspaceId: string;
  readonly genesisHash: string;
  readonly credential: string;
  readonly record: Uint8Array;
  readonly approverDeviceId: Uint8Array;
  readonly delivery: { readonly id: string; readonly frameHex: string };
}

interface InFlightRequesterStart {
  cancelled: boolean;
  sessionIdHex?: string;
  readonly attemptId?: string;
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) {
    diff |= a[i]! ^ b[i]!;
  }
  return diff === 0;
}

/** True when the service, or the host before sending, said no. Any other failure leaves
 * open whether the call arrived. */
function isRefusal(code: string | undefined): boolean {
  return (
    code !== undefined &&
    /^(e2ee_(?!cloud_)|unauthenticated$|convex_(argument_validation|unauthorized|token_failed)$)/.test(
      code,
    )
  );
}

type StoredDevice = NonNullable<Awaited<ReturnType<typeof openCustodySlot>>>;

function hasEpochKeys(
  stored: StoredDevice | undefined,
): stored is StoredDevice {
  return (
    stored !== undefined &&
    Object.keys({ ...stored.epochKeysBase64, ...stored.epochEnvelopes })
      .length > 0
  );
}

function authenticateIncomingPairingRequest(
  upstream: UpstreamE2eeModule,
  secret: Uint8Array,
  accountId: string,
  val: {
    requestId?: string;
    requestHex?: string;
    requestTagHex?: string;
    deviceName?: string;
  },
  expectedGenesisHex?: string,
):
  | {
      readonly ok: true;
      readonly requestId?: string;
      readonly decoded: any;
      readonly requestDigest: Uint8Array;
      readonly requestHex: string;
      readonly requestTagHex: string;
      readonly safetyNumber?: string;
      readonly deviceLabel?: string;
    }
  | {
      readonly ok: false;
      readonly status: string;
      readonly errorCode: string;
    } {
  const { e2eeProtocol } = upstream;
  if (!val.requestHex || !val.requestTagHex) {
    return {
      ok: false,
      status: 'awaiting_requester',
      errorCode: 'e2ee_pairing_request_missing',
    };
  }
  const keysRes = e2eeProtocol.derivePairingKeys(secret);
  if (keysRes._tag !== 'Success') {
    return {
      ok: false,
      status: 'error',
      errorCode: 'e2ee_pairing_keys_failed',
    };
  }
  const pairingKeys = keysRes.success;
  try {
    const reqBytes = hexToBytes(val.requestHex);
    const tagBytes = hexToBytes(val.requestTagHex);
    const decodedRes = e2eeProtocol.decodePairingRequest(reqBytes);
    if (decodedRes._tag !== 'Success') {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_pairing_request_invalid',
      };
    }
    const decoded = decodedRes.success as {
      account: string;
      deviceName?: string;
      expiresAt: number;
      rows: Array<{
        genesis: Uint8Array;
        possessionEvidence: Uint8Array;
        credentialHash: Uint8Array;
      }>;
    };
    if (decoded.account !== accountId) {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_account_mismatch',
      };
    }
    const lifetimeRes = e2eeProtocol.checkPairingRequestLifetime(
      decoded,
      Date.now(),
    );
    if (lifetimeRes._tag !== 'Success') {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_pairing_expired',
      };
    }
    const verifyRes = e2eeProtocol.verifyPairingRequestTag(
      pairingKeys,
      decoded,
      tagBytes,
    );
    if (verifyRes._tag !== 'Success') {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_pairing_tag_invalid',
      };
    }
    if (!Array.isArray(decoded.rows) || decoded.rows.length === 0) {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_pairing_request_empty',
      };
    }
    let matchedBundle: any;
    for (const row of decoded.rows) {
      const bundleRes = e2eeProtocol.evidenceKeyBundle(row.possessionEvidence);
      if (bundleRes._tag !== 'Success') {
        return {
          ok: false,
          status: 'rejected',
          errorCode: 'e2ee_pairing_evidence_invalid',
        };
      }
      if (
        !matchedBundle &&
        (!expectedGenesisHex ||
          bytesToHex(row.genesis).toLowerCase() ===
            expectedGenesisHex.toLowerCase())
      ) {
        matchedBundle = bundleRes.success;
      }
    }
    if (!matchedBundle) {
      const firstBundleRes = e2eeProtocol.evidenceKeyBundle(
        decoded.rows[0]!.possessionEvidence,
      );
      if (firstBundleRes._tag === 'Success') {
        matchedBundle = firstBundleRes.success;
      }
    }
    const digestRes = e2eeProtocol.pairingRequestDigest(decoded);
    if (digestRes._tag !== 'Success') {
      return {
        ok: false,
        status: 'rejected',
        errorCode: 'e2ee_pairing_digest_failed',
      };
    }
    const requestDigest = digestRes.success as Uint8Array;
    const deviceIdBytes = matchedBundle
      ? (e2eeProtocol.deviceIdOf(matchedBundle) as Uint8Array)
      : undefined;
    const safetyNumber =
      deviceIdBytes && deviceIdBytes.byteLength === 32
        ? formatSafetyNumber(deviceIdBytes)
        : undefined;
    return {
      ok: true,
      requestId: val.requestId,
      decoded,
      requestDigest,
      requestHex: val.requestHex,
      requestTagHex: val.requestTagHex,
      safetyNumber,
      // Only the label inside the tagged request counts. The relay's own `deviceName` is
      // unauthenticated text: it never names a device on an approval page or in a note.
      deviceLabel: upstream.e2eeDeviceNotes.cleanE2eeDeviceLabel(
        decoded.deviceName,
      ) as string | undefined,
    };
  } finally {
    e2eeProtocol.disposePairingKeys(pairingKeys);
  }
}

interface PendingMachineOfferState {
  readonly accountId: string;
  readonly offerId: string;
  readonly pairingSessionId: string;
  readonly workspaceId: string;
  readonly genesisHash: string;
  /** 256-bit CSPRNG hex secret — memory & CLI `--offer` only, never sent to Convex. */
  claimSecret: string;
  readonly expiresAt: number;
}

export interface E2eeOnboardingDeps {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly getAccountId: () => string;
  readonly getDeploymentUrl?: () => string;
  readonly getIngressUrl?: () => string;
  /** Records who approved a device; absent in tests that do not need notes. */
  readonly notes?: Pick<DeviceNotes, 'remember' | 'requestLabel'>;
}

export interface E2eeOnboardingController {
  readonly handlers: Pick<
    E2eeExtensionHandlers,
    | 'e2eeCreateWorkspace'
    | 'e2eePairStart'
    | 'e2eePairPoll'
    | 'e2eePairApprove'
    | 'e2eePairListPending'
    | 'e2eeMachineOffer'
    | 'e2eeAutoPair'
  >;
  /** Wipes all in-memory pairing secrets and remote machine `claimSecret`s. */
  clearPendingSecrets(): void;
  /** Test helper to inspect whether an offer still holds an in-memory `claimSecret`. */
  hasPendingMachineSecret(offerId: string): boolean;
}

/**
 * Implements PR-4 E2EE 0.21 onboarding, bidirectional 28-char/QR account
 * pairing (M1/M2), and anti-MITM remote machine `--offer` (`claimSecret` +
 * `claimMac`) using strictly vendored upstream 0.21 primitives.
 */
export function createE2eeOnboardingController(
  deps: E2eeOnboardingDeps,
): E2eeOnboardingController {
  const pendingPairings = new Map<string, PendingPairingState>();
  /** Finished approvals, for an Allow pressed again because the reply was lost. */
  const approvedSessionIds = new Set<string>();
  const inFlightRequesterStarts = new Set<InFlightRequesterStart>();
  const pendingMachineOffers = new Map<string, PendingMachineOfferState>();

  function wipePairing(id: string) {
    const entry = pendingPairings.get(id);
    if (!entry) return;
    entry.cancelled = true;
    entry.secret.fill(0);
    entry.deviceCredential = '';
    if (entry.seeds) {
      entry.seeds.signatureSeed.fill(0);
      entry.seeds.encryptionSeed.fill(0);
      entry.seeds.transportSeed.fill(0);
    }
    pendingPairings.delete(id);
  }

  /**
   * True only for a verified request whose own tagged direction says the new device shows the
   * code. An unreadable relay or any other request leaves the join to report its own result.
   */
  async function isShownByNewDevice(
    upstream: UpstreamE2eeModule,
    secret: Uint8Array,
    accountId: string,
    lookupId: string,
  ): Promise<boolean> {
    const reply = await deps.bridge
      .cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeAccountPairing:read',
        args: { lookupId },
      })
      .catch(() => undefined);
    if (!reply?.ok || !reply.value || typeof reply.value !== 'object') {
      return false;
    }
    const auth = authenticateIncomingPairingRequest(
      upstream,
      secret,
      accountId,
      reply.value as { requestHex?: string; requestTagHex?: string },
    );
    return auth.ok && auth.decoded.direction === 'requester-shows';
  }

  /** Keeps the request that is about to be shown, so nothing else can be approved. */
  function keepShownRequest(
    pending: PendingPairingState,
    auth: Extract<
      ReturnType<typeof authenticateIncomingPairingRequest>,
      { ok: true }
    >,
  ) {
    pending.requestId = auth.requestId;
    pending.requestDigest = auth.requestDigest;
    pending.decodedRequest = auth.decoded;
    pending.requestHex = auth.requestHex;
    pending.requestTagHex = auth.requestTagHex;
    pending.shownSafetyNumber = auth.safetyNumber;
    pending.shownLabel = auth.deviceLabel;
  }

  /** Which requested workspaces this device holds keys for. The stored identity names the
   * genesis, so the service's list only says where to look. */
  async function offerWorkspaces(pending: PendingPairingState) {
    const rows = pending.decodedRequest.rows as { genesis: Uint8Array }[];
    const requested = new Set(
      rows.map(({ genesis }) => bytesToHex(genesis).toLowerCase()),
    );
    const accountId = deps.getAccountId();
    const listed = await queryE2eeWorkspaces(deps.bridge);
    const offered = await Promise.all(
      listed.map(async (workspace) => {
        const stored = await openCustodySlot(
          deps.bridge,
          accountId,
          workspace.id,
        ).catch(() => undefined);
        const genesisHash = stored?.genesisHash.toLowerCase();
        return hasEpochKeys(stored) && genesisHash && requested.has(genesisHash)
          ? [{ ...workspace, genesisHash }]
          : [];
      }),
    );
    pending.offeredWorkspaces = new Map(
      offered.flat().map((workspace) => [workspace.id, workspace]),
    );
    const approvableWorkspaceIds = [...pending.offeredWorkspaces.keys()];
    return {
      approvableWorkspaceIds,
      otherWorkspaceCount: requested.size - approvableWorkspaceIds.length,
    };
  }

  /** True when the relay now holds another request than the one already shown. */
  function differsFromShown(
    pending: PendingPairingState,
    relayed: { requestHex?: string; requestTagHex?: string },
  ) {
    return (
      pending.requestHex !== undefined &&
      (relayed.requestHex !== pending.requestHex ||
        relayed.requestTagHex !== pending.requestTagHex)
    );
  }

  async function declineRequestId(
    requestId: string,
    workspaceId?: string,
  ): Promise<void> {
    await deps.bridge
      .cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeAccountPairing:decline',
        ...(workspaceId ? { workspaceId } : {}),
        args: { requestId },
      })
      .catch(() => undefined);
  }

  /**
   * Sends a join request. Without an answer it may or may not have arrived, so the keys
   * stay and the same bytes are sent again: the service accepts an exact resend.
   */
  async function sendJoinRequest(
    pending: PendingPairingState,
  ): Promise<'sent' | 'unanswered'> {
    if (pending.sendingPromise) return pending.sendingPromise;
    if (!pending.unconfirmed) return 'sent';
    const work = (async (): Promise<'sent' | 'unanswered'> => {
      const reply = await deps.bridge
        .cloud(pending.unconfirmed!)
        .catch(() => undefined);
      if (reply?.ok) {
        pending.requestId = (
          (reply.value ?? {}) as { requestId?: string }
        ).requestId;
        pending.unconfirmed = undefined;
        // If cancelled while submit was in flight, decline as soon as the server assigns requestId.
        if (pending.cancelled && !pending.declined && pending.requestId) {
          pending.declined = true;
          await declineRequestId(pending.requestId, pending.workspaceId);
        }
        return 'sent';
      }
      if (!reply || !isRefusal(reply.errorCode)) return 'unanswered';
      wipePairing(pending.pairingSessionId);
      throw new ContractError(
        reply.errorCode ?? 'e2ee_pairing_submit_failed',
        reply.errorCode !== 'e2ee_account_pairing_conflict',
      );
    })();
    pending.sendingPromise = work;
    try {
      return await work;
    } finally {
      if (pending.sendingPromise === work) pending.sendingPromise = undefined;
    }
  }

  /** True when this device is still admitted to the workspace and holds keys for it. */
  async function holdsWorkspaceKeys(
    accountId: string,
    workspaceId: string,
    ledger: Extract<VerifiedLedgerFetchResult, { ok: true }>,
  ): Promise<boolean> {
    const stored = await openCustodySlot(
      deps.bridge,
      accountId,
      workspaceId,
    ).catch(() => undefined);
    return (
      hasEpochKeys(stored) &&
      ledger.verifiedLedger.classifyDevice?.(stored.deviceId.toLowerCase()) ===
        'active'
    );
  }

  /**
   * Checks one approved workspace against its verified ledger: the exact record the
   * approval names must be there and must admit this device. The approval names its
   * approver by the first row only (formats-v1 §17.2), so that row also checks the signer.
   */
  async function verifyApprovedRow(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState & { deviceIdHex: string },
    target: { workspaceId: string; genesisHash: string },
    admissionRecordHash: Uint8Array,
    approverDeviceId: Uint8Array | undefined,
  ): Promise<
    | Extract<VerifiedLedgerFetchResult, { ok: true }>
    | 'waiting'
    | 'approver_mismatch'
  > {
    const { e2eeProtocol } = upstream;
    const fetched = await fetchAndVerifyWorkspaceLedger(deps.bridge, upstream, {
      workspaceId: target.workspaceId,
      credential: pending.deviceCredential,
      expectedGenesisHash: target.genesisHash,
    });
    if (!fetched.ok) return 'waiting';
    const admissionHash = e2eeProtocol.Bytes.recordHash(admissionRecordHash);
    if (admissionHash._tag !== 'Success') return 'waiting';
    const recorded = e2eeProtocol.hasVerifiedRecordHash(
      fetched.verifiedLedger,
      admissionHash.success,
    );
    const deviceIdHex = pending.deviceIdHex.toLowerCase();
    if (
      recorded._tag !== 'Success' ||
      recorded.success !== true ||
      fetched.verifiedLedger.classifyDevice?.(deviceIdHex) !== 'active'
    ) {
      return 'waiting';
    }
    const record = fetched.records.find((item) =>
      bytesEqual(
        e2eeProtocol.hashRecordBytes(item).toBytes(),
        admissionRecordHash,
      ),
    );
    const decoded = record ? e2eeProtocol.decodeRecord(record) : undefined;
    const body =
      decoded?._tag === 'Success' && decoded.success.body?.type === 'ordinary'
        ? decoded.success.body
        : undefined;
    if (
      body?.operation?.type !== 'admitDevice' ||
      bytesToHex(
        e2eeProtocol.deviceIdOf(body.operation.keyBundle),
      ).toLowerCase() !== deviceIdHex ||
      (approverDeviceId && !bytesEqual(body.signer.toBytes(), approverDeviceId))
    ) {
      return 'approver_mismatch';
    }
    return fetched;
  }

  type JoinReply = Awaited<
    ReturnType<
      NonNullable<E2eeOnboardingController['handlers']['e2eePairPoll']>
    >
  >;

  /**
   * Reads every approval of a join request and stores the new identity for each approved
   * workspace. `reply` ends this poll; `ended` is how the request itself ended.
   */
  async function collectApprovals(
    pending: PendingPairingState,
    from: 'foreground' | 'background',
  ): Promise<{ reply: JoinReply } | { ended?: string }> {
    const { pairingSessionId, safetyNumber } = pending;
    const stop = (status: string, errorCode?: string) => ({
      reply: {
        pairingSessionId,
        status,
        ...(errorCode ? { errorCode } : { safetyNumber }),
      },
    });
    // An approval counts only until this request's own expiry.
    if (Date.now() >= pending.expiresAtMs) return { ended: 'expired' };
    // A cancel wipes the request's secrets while a poll waits for the network.
    const cancelled = () => pendingPairings.get(pairingSessionId) !== pending;
    const cancelledReply = { reply: { pairingSessionId, status: 'cancelled' } };
    if (pending.unconfirmed) {
      try {
        const answer = await sendJoinRequest(pending);
        if (cancelled()) return cancelledReply;
        if (answer === 'unanswered') return stop('sending');
      } catch (error) {
        return stop(
          'rejected',
          error instanceof ContractError
            ? error.code
            : 'e2ee_pairing_submit_failed',
        );
      }
    }
    const reply = await deps.bridge.cloud({
      transport: 'convex',
      kind: 'query',
      path: 'e2eeAccountPairing:claim',
      ...(pending.workspaceId ? { workspaceId: pending.workspaceId } : {}),
      args: { lookupId: pairingSessionId },
    });
    if (cancelled()) return cancelledReply;
    if (!reply.ok || !reply.value || typeof reply.value !== 'object') {
      return stop('awaiting_approval');
    }
    const val = reply.value as {
      status?: string;
      approvals?: Array<{ approvalHex?: string; approvalTagHex?: string }>;
    };
    if (val.status === 'declined') return { ended: 'rejected' };
    if (
      val.status === 'rejected' ||
      val.status === 'cancelled' ||
      val.status === 'expired'
    ) {
      return { ended: val.status };
    }

    const upstream = await loadUpstreamE2ee();
    const { e2eeProtocol } = upstream;
    const { seeds, deviceIdHex } = pending;
    if (!seeds || !deviceIdHex) return stop('awaiting_approval');
    const derived = e2eeProtocol.deriveDeviceKeySet(seeds);
    if (
      derived._tag !== 'Success' ||
      bytesToHex(derived.success.deviceId) !== deviceIdHex
    ) {
      wipePairing(pairingSessionId);
      return stop('rejected', 'e2ee_device_identity_mismatch');
    }

    // The computer publishes one approval per attempt, so a workspace that failed at first
    // can arrive in a later one.
    let refused: string | undefined;
    for (const { approvalHex, approvalTagHex } of val.approvals ?? []) {
      if (!approvalHex || !approvalTagHex) continue;
      const approval = readApproval(
        upstream,
        pending,
        approvalHex,
        approvalTagHex,
      );
      if (typeof approval === 'string') {
        refused ??= approval;
        continue;
      }
      const outcome = await installApproval(
        upstream,
        pending,
        { seeds, deviceIdHex },
        approval,
        approvalTagHex,
        { cancelled, from },
      );
      if (outcome === 'cancelled') return cancelledReply;
      if (outcome === 'approver_mismatch') {
        refused ??= 'e2ee_pairing_approver_mismatch';
      }
    }
    if (pending.installedWorkspaceIds?.size) return {};
    return refused ? stop('rejected', refused) : stop('awaiting_approval');
  }

  type DecodedApproval = {
    readonly requestDigest: Uint8Array;
    readonly approverDeviceId: Uint8Array;
    readonly rows: ReadonlyArray<{
      readonly genesis: Uint8Array;
      readonly admissionRecordHash: Uint8Array;
    }>;
  };

  /** Authenticates one approval under the pairing secret, before any of it is trusted.
   * Returns an error code when it is not for this request. */
  function readApproval(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState,
    approvalHex: string,
    approvalTagHex: string,
  ): DecodedApproval | string {
    const { e2eeProtocol } = upstream;
    const decoded = e2eeProtocol.decodePairingApproval(hexToBytes(approvalHex));
    if (decoded._tag !== 'Success') return 'e2ee_pairing_approval_invalid';
    const approval = decoded.success as DecodedApproval;
    const keys = e2eeProtocol.derivePairingKeys(pending.secret);
    if (keys._tag !== 'Success') return 'e2ee_pairing_keys_failed';
    const verified = e2eeProtocol.verifyPairingApprovalTag(
      keys.success,
      approval,
      hexToBytes(approvalTagHex),
    );
    e2eeProtocol.disposePairingKeys(keys.success);
    if (verified._tag !== 'Success') return 'e2ee_pairing_approval_tag_invalid';
    if (
      !pending.requestDigest ||
      !bytesEqual(approval.requestDigest, pending.requestDigest)
    ) {
      return 'e2ee_pairing_request_digest_mismatch';
    }
    const first = approval.rows[0];
    return first && requestedWorkspace(pending, first.genesis)
      ? approval
      : 'e2ee_pairing_approval_row_missing';
  }

  function requestedWorkspace(
    pending: PendingPairingState,
    genesis: Uint8Array,
  ) {
    return pending.targetWorkspaces?.find(
      (item) =>
        item.genesisHash.toLowerCase() === bytesToHex(genesis).toLowerCase(),
    );
  }

  /** One approval can cover several requested workspaces. Its first row carries the approver
   * check, so nothing is installed from an approval before that passes. */
  async function installApproval(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState,
    device: { readonly seeds: DeviceKeyTriad; readonly deviceIdHex: string },
    approval: DecodedApproval,
    approvalTag: string,
    poll: {
      readonly cancelled: () => boolean;
      readonly from: 'foreground' | 'background';
    },
  ): Promise<'read' | 'waiting' | 'approver_mismatch' | 'cancelled'> {
    const accountId = deps.getAccountId();
    const { seeds, deviceIdHex } = device;
    const installedIds = (pending.installedWorkspaceIds ??= new Set());
    const approvedIds = (pending.approvedWorkspaceIds ??= new Set());
    const checked = (pending.checkedApprovals ??= new Set());
    for (const [index, row] of approval.rows.entries()) {
      const target = requestedWorkspace(pending, row.genesis);
      const checksApprover = index === 0 && !checked.has(approvalTag);
      if (!target || (installedIds.has(target.workspaceId) && !checksApprover))
        continue;
      const verified = await verifyApprovedRow(
        upstream,
        { ...pending, deviceIdHex },
        target,
        row.admissionRecordHash,
        index === 0 ? approval.approverDeviceId : undefined,
      );
      if (poll.cancelled()) return 'cancelled';
      if (typeof verified === 'string') {
        if (checksApprover) return verified;
        continue;
      }
      if (checksApprover) {
        checked.add(approvalTag);
        for (const { genesis } of approval.rows) {
          const approved = requestedWorkspace(pending, genesis);
          if (approved) approvedIds.add(approved.workspaceId);
        }
      }
      if (installedIds.has(target.workspaceId)) continue;
      // Meanwhile the person may have got in another way. That device stays.
      if (
        poll.from === 'background' &&
        (await holdsWorkspaceKeys(accountId, target.workspaceId, verified))
      ) {
        installedIds.add(target.workspaceId);
        continue;
      }
      if (poll.cancelled()) return 'cancelled';
      deps.session.assertModeAllowed(
        target.workspaceId,
        'e2ee',
        target.genesisHash,
      );
      // Copied now, because a cancel wipes the seeds.
      const identity = {
        v: 2 as const,
        workspaceId: target.workspaceId,
        genesisHash: target.genesisHash,
        deviceId: deviceIdHex,
        safetyNumber: pending.safetyNumber ?? '',
        ...(pending.deviceCredential
          ? { deviceCredential: pending.deviceCredential }
          : {}),
        epoch: verified.epoch,
        ledgerPosition: verified.ledgerPosition,
        ledgerHead: verified.ledgerHead,
        signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
        encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
        transportSeedBase64: bytesToBase64(seeds.transportSeed),
        epochKeysBase64: {},
      };
      // Remove any stale/revoked custody slot before installing the newly admitted device.
      await deps.bridge
        .custody({
          operation: 'deleteSlot',
          accountId,
          workspaceId: target.workspaceId,
          slot: 'device.sealed.v2',
        })
        .catch(() => {});
      await sealCustodySlot(
        deps.bridge,
        accountId,
        target.workspaceId,
        identity,
      );
      installedIds.add(target.workspaceId);
      if (
        poll.from === 'background' &&
        deps.session.currentWorkspaceId === target.workspaceId
      ) {
        await deps.session.activateWorkspace(
          target.workspaceId,
          accountId,
          target.genesisHash,
        );
      }
    }
    return 'read';
  }

  /** The page is done, but the request is not: goes on reading approvals until every
   * requested workspace is installed or the request ends. */
  async function collectLaterApprovals(pending: PendingPairingState) {
    if (pending.collecting) return;
    pending.collecting = true;
    const open = () =>
      pendingPairings.get(pending.pairingSessionId) === pending;
    while (
      open() &&
      (pending.installedWorkspaceIds?.size ?? 0) <
        (pending.targetWorkspaces?.length ?? 0)
    ) {
      await new Promise((resolve) => {
        setTimeout(resolve, LATER_APPROVAL_INTERVAL_MS);
      });
      if (!open()) return;
      // A failed read is tried again at the next turn.
      const progress = await collectApprovals(pending, 'background').catch(
        () => ({ ended: undefined }),
      );
      if ('ended' in progress && progress.ended) break;
    }
    if (open()) wipePairing(pending.pairingSessionId);
  }

  /** Reports a join whose approved workspaces are installed, or whose time is up. */
  async function settleJoin(
    pending: PendingPairingState,
    ended: 'ended' | 'open',
  ) {
    const { pairingSessionId, safetyNumber } = pending;
    const installed = [...(pending.installedWorkspaceIds ?? [])].flatMap(
      (id) =>
        pending.targetWorkspaces?.find((item) => item.workspaceId === id) ?? [],
    );
    const unfinished = unfinishedWorkspaces(pending);
    const openWorkspaceId = deps.session.currentWorkspaceId;
    const { workspaceId: completedWorkspaceId, genesisHash } =
      installed.find((item) => item.workspaceId === openWorkspaceId) ??
      installed[0]!;
    // Activating would close the workspace on screen. The identity is stored, so the app
    // opens the joined workspace itself, and that fetches its keys.
    if (!openWorkspaceId || openWorkspaceId === completedWorkspaceId) {
      const activated = await deps.session.activateWorkspace(
        completedWorkspaceId,
        deps.getAccountId(),
        genesisHash,
      );
      if (activated.state !== 'unlocked') {
        // Keep the request so the caller can poll until the keys arrive, or check again.
        // A failure the session retries by itself waits too: the page stops on `error`.
        const retried =
          activated.state === 'error' &&
          deps.session.isRetryable(completedWorkspaceId);
        const waiting = retried || activated.state === 'awaiting_keys';
        let status: string = activated.state;
        if (waiting && Date.now() >= pending.expiresAtMs) status = 'error';
        else if (waiting) status = 'awaiting_keys';
        return {
          pairingSessionId,
          status,
          safetyNumber,
          ...unfinished,
          ...(activated.reason && !(retried && status === 'awaiting_keys')
            ? { errorCode: activated.reason }
            : {}),
        };
      }
    }
    // The computer can still approve the other requested workspaces, for example when it
    // tries one again that failed. Only this request holds the identity they are for.
    if (
      ended === 'open' &&
      installed.length < (pending.targetWorkspaces?.length ?? 0)
    ) {
      void collectLaterApprovals(pending);
    } else {
      wipePairing(pairingSessionId);
    }
    return {
      pairingSessionId,
      status: 'completed',
      safetyNumber,
      completedWorkspaceId,
      ...unfinished,
    };
  }

  function unfinishedWorkspaces(pending: PendingPairingState) {
    const ids = [...(pending.approvedWorkspaceIds ?? [])].filter(
      (id) => !pending.installedWorkspaceIds?.has(id),
    );
    return ids.length > 0 ? { unfinishedWorkspaceIds: ids } : {};
  }

  function wipeMachineOffer(offerId: string) {
    const entry = pendingMachineOffers.get(offerId);
    if (!entry) return;
    entry.claimSecret = '';
    pendingMachineOffers.delete(offerId);
  }

  function clearPendingSecrets() {
    for (const id of [...pendingPairings.keys()]) wipePairing(id);
    for (const id of [...pendingMachineOffers.keys()]) wipeMachineOffer(id);
    approvedSessionIds.clear();
  }

  /** Checks the shown request once more and admits its device to one workspace. */
  async function admitShownDevice(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState,
    session: E2eeSessionController,
    workspaceId: string,
  ): Promise<DeviceAdmission> {
    const { e2eeProtocol } = upstream;
    if (
      !pending.decodedRequest ||
      !pending.requestTagHex ||
      !pending.requestDigest
    ) {
      throw new ContractError('e2ee_pairing_request_missing', false);
    }

    // Refresh unlocked workspace's verified ledger to latest head before signing Tag 4.
    const { material, records } =
      await session.refreshWorkspaceLedger(workspaceId);

    // The relay must still hold exactly the request that was shown. One that is gone was
    // withdrawn, declined or has expired.
    const current = await deps.bridge.cloud({
      transport: 'convex',
      kind: 'query',
      path: 'e2eeAccountPairing:read',
      workspaceId,
      args: { lookupId: pending.pairingSessionId },
    });
    if (!current.ok) {
      throw new ContractError(current.errorCode ?? 'e2ee_cloud_failed', true);
    }
    if (
      current.value &&
      differsFromShown(pending, current.value as { requestHex?: string })
    ) {
      throw new ContractError('e2ee_pairing_tampered', false);
    }
    // Once an approval is published, the service may be done with the request.
    if (!current.value && !pending.publishedWorkspaceIds?.size) {
      throw new ContractError('e2ee_pairing_expired', false);
    }

    // Re-verify request tag and lifetime right before signing (upstream invariant).
    const recheckKeysRes = e2eeProtocol.derivePairingKeys(pending.secret);
    if (recheckKeysRes._tag !== 'Success') {
      throw new ContractError('e2ee_pairing_keys_failed', false);
    }
    const recheckKeys = recheckKeysRes.success;
    try {
      const lifetimeRes = e2eeProtocol.checkPairingRequestLifetime(
        pending.decodedRequest,
        Date.now(),
      );
      const tagRes = e2eeProtocol.verifyPairingRequestTag(
        recheckKeys,
        pending.decodedRequest,
        hexToBytes(pending.requestTagHex),
      );
      if (lifetimeRes._tag !== 'Success' || tagRes._tag !== 'Success') {
        throw new ContractError(
          lifetimeRes._tag !== 'Success'
            ? 'e2ee_pairing_expired'
            : 'e2ee_pairing_tag_invalid',
          false,
        );
      }
    } finally {
      e2eeProtocol.disposePairingKeys(recheckKeys);
    }

    const requestRows = pending.decodedRequest.rows as Array<{
      genesis: Uint8Array;
      possessionEvidence: Uint8Array;
      credentialHash: Uint8Array;
    }>;
    const row = requestRows.find(
      (r) =>
        bytesToHex(r.genesis).toLowerCase() ===
        material.genesisHash.toLowerCase(),
    );
    if (!row) {
      throw new ContractError('e2ee_pairing_workspace_not_in_request', false);
    }

    const ledgerView = material.verifiedLedger as any;
    const ledgerState = ledgerView.inspectState();
    const ownDevice = ledgerState.devices.get(material.deviceId.toLowerCase());
    if (!ownDevice || ownDevice.kind !== 'personal') {
      throw new ContractError('e2ee_approver_unauthorized', false);
    }
    const keyBundleRes = e2eeProtocol.evidenceKeyBundle(row.possessionEvidence);
    if (keyBundleRes._tag !== 'Success') {
      throw new ContractError('e2ee_pairing_evidence_invalid', false);
    }
    const keyBundle = keyBundleRes.success;
    // The page showed the device of the open workspace's row. Other rows name other devices,
    // since a computer has its own in every workspace; the checked tag binds them all.
    if (
      workspaceId === pending.workspaceId &&
      formatSafetyNumber(e2eeProtocol.deviceIdOf(keyBundle)) !==
        pending.shownSafetyNumber
    ) {
      throw new ContractError('e2ee_pairing_tampered', false);
    }
    const possessionDigest = e2eeProtocol.possessionDigestOf(
      row.possessionEvidence,
    );
    const verifyEvidenceRes = e2eeProtocol.verifyDeviceEvidence(
      row.possessionEvidence,
      {
        genesis: ledgerView.genesis,
        targetMembershipId: ownDevice.membershipId,
        kind: 'personal',
        keyBundle,
        possessionDigest,
      },
    );
    if (verifyEvidenceRes._tag !== 'Success') {
      throw new ContractError('e2ee_pairing_evidence_invalid', false);
    }

    const targetDeviceIdHex = bytesToHex(
      e2eeProtocol.deviceIdOf(keyBundle),
    ).toLowerCase();
    const existingDevice = ledgerState.devices.get(targetDeviceIdHex);

    let admitRecord: Uint8Array | undefined;
    if (
      existingDevice?.kind === 'personal' &&
      existingDevice.membershipId.equals(ownDevice.membershipId)
    ) {
      for (const rec of records) {
        const decodedRec = e2eeProtocol.decodeRecord(rec);
        if (
          decodedRec._tag === 'Success' &&
          decodedRec.success.body?.type === 'ordinary' &&
          decodedRec.success.body.operation?.type === 'admitDevice' &&
          decodedRec.success.body.operation.kind === 'personal' &&
          bytesToHex(
            e2eeProtocol.deviceIdOf(
              decodedRec.success.body.operation.keyBundle,
            ),
          ).toLowerCase() === targetDeviceIdHex
        ) {
          admitRecord = rec;
          break;
        }
      }
    }

    if (!admitRecord) {
      await appendDueWriterPrefixes(deps.bridge, upstream, material);
      const ownKeySet = e2eeProtocol.deriveDeviceKeySet(material.seeds);
      if (ownKeySet._tag !== 'Success') {
        throw new ContractError('e2ee_signing_key_invalid', false);
      }
      const ownDeviceIdVal = e2eeProtocol.Bytes.deviceId(
        hexToBytes(material.deviceId),
      );
      if (ownDeviceIdVal._tag !== 'Success') {
        throw new ContractError('e2ee_signing_key_invalid', false);
      }
      const command = {
        _tag: 'AdmitDevice' as const,
        kind: 'personal' as const,
        keyBundle,
        possessionDigest,
      };
      const preparedRes = e2eeProtocol.prepareLedgerCommand(
        material.verifiedLedger,
        ownDeviceIdVal.success,
        command,
      );
      if (preparedRes._tag !== 'Success') {
        throw new ContractError(
          `e2ee_admit_prepare_failed_${preparedRes.failure?.code ?? 'unknown'}`,
          false,
        );
      }
      admitRecord = await Effect.runPromise(
        Effect.scoped(
          Effect.gen(function* () {
            const signer = yield* e2eeProtocol.makeDeviceKeySigner({
              signatureSeed: material.seeds.signatureSeed,
              encryptionPublicKey: ownKeySet.success.bundle.encryptionPublicKey,
              transportPublicKey: ownKeySet.success.bundle.transportPublicKey,
            });
            return yield* e2eeProtocol.signLedgerRecord(
              preparedRes.success,
              signer,
            );
          }),
        ) as Effect.Effect<Uint8Array, unknown, never>,
      );
      const admitRecordHex = bytesToHex(admitRecord);
      pending.signing = true;
      await appendLedgerRecord(
        deps.bridge,
        {
          workspaceId,
          requestId: `account-device-${bytesToHex(randomBytes(16))}`,
          recordHex: admitRecordHex,
          evidenceHex: bytesToHex(row.possessionEvidence),
          credentialHash: bytesToHex(row.credentialHash),
        },
        'e2ee_admit_append_failed',
      );
      // The person approved this device just now; one already in the ledger was approved
      // earlier, so this click is not its approval time. A retry keeps the first time.
      if (!existingDevice) {
        deps.notes?.remember(workspaceId, {
          deviceId: targetDeviceIdHex,
          ...(pending.shownLabel ? { label: pending.shownLabel } : {}),
          at: Date.now(),
        });
      }
      const nextHead = e2eeProtocol.hashRecordBytes(admitRecord);
      const nextLength = Number((material.verifiedLedger as any).length) + 1;
      const extended = e2eeProtocol.extendLedger(
        material.verifiedLedger,
        [admitRecord],
        { head: nextHead, length: nextLength },
      );
      if (extended._tag !== 'Success') {
        throw new ContractError('e2ee_admit_extend_failed', false);
      }
      material.verifiedLedger = extended.success;
      material.ledgerPosition = nextLength - 1;
      material.ledgerHead = bytesToHex(nextHead.toBytes());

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
      await sealCustodySlot(deps.bridge, material.accountId, workspaceId, {
        v: 2,
        workspaceId,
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
        ...(Object.keys(epochEnvelopesRecord).length > 0
          ? { epochEnvelopes: epochEnvelopesRecord }
          : {}),
      });
    }

    // Seal current epoch key envelope for the newly admitted personal device.
    const delivery = await sealEpochEnvelopeForRecipient(upstream, {
      material,
      recipientDeviceIdHex: targetDeviceIdHex,
    });
    const decodedAdmit = e2eeProtocol.decodeRecord(admitRecord);
    return {
      workspaceId,
      genesisHash: material.genesisHash,
      credential: material.deviceCredential ?? '',
      record: admitRecord,
      approverDeviceId:
        decodedAdmit._tag === 'Success' &&
        decodedAdmit.success.body?.type === 'ordinary'
          ? decodedAdmit.success.body.signer.toBytes()
          : hexToBytes(material.deviceId),
      delivery,
    };
  }

  /** Admits the shown device to each workspace. One that fails leaves the others alone. */
  async function admitToWorkspaces(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState,
    workspaceIds: readonly string[],
  ) {
    const openId = deps.session.currentWorkspaceId;
    const scope = {
      session: deps.session,
      bridge: deps.bridge,
      accountId: deps.getAccountId(),
    };
    const closed = workspaceIds.flatMap((id) => {
      const offered =
        id === openId ? undefined : pending.offeredWorkspaces?.get(id);
      return offered ? [offered] : [];
    });
    return withOpenedWorkspaces(scope, closed, async (opened) => {
      const admissions: DeviceAdmission[] = [];
      const failures: { workspaceId: string; error: unknown }[] = [];
      for (const workspaceId of workspaceIds) {
        const session =
          opened.find(({ workspace }) => workspace.id === workspaceId)
            ?.session ?? deps.session;
        try {
          admissions.push(
            await retryLedgerConflict(() =>
              admitShownDevice(upstream, pending, session, workspaceId),
            ),
          );
        } catch (error) {
          failures.push({ workspaceId, error });
        }
      }
      return { admissions, failures };
    });
  }

  /** One approval for every admission, its rows in the protocol's order. Its first row's
   * signer is the approver it names (formats-v1 §17.2). */
  function signPublication(
    upstream: UpstreamE2eeModule,
    pending: PendingPairingState,
    unsorted: readonly DeviceAdmission[],
  ): NonNullable<PendingPairingState['publication']> {
    const { e2eeProtocol } = upstream;
    const admissions = unsorted.toSorted((a, b) =>
      a.genesisHash < b.genesisHash ? -1 : 1,
    );
    const keys = e2eeProtocol.derivePairingKeys(pending.secret);
    if (keys._tag !== 'Success') {
      throw new ContractError('e2ee_pairing_keys_failed', false);
    }
    const approval = {
      requestDigest: pending.requestDigest,
      approverDeviceId: admissions[0]!.approverDeviceId,
      rows: admissions.map(({ genesisHash, record }) => ({
        genesis: hexToBytes(genesisHash),
        admissionRecordHash: e2eeProtocol.hashRecordBytes(record).toBytes(),
      })),
    };
    const encoded = e2eeProtocol.encodePairingApproval(approval);
    const tag = e2eeProtocol.pairingApprovalTag(keys.success, approval);
    e2eeProtocol.disposePairingKeys(keys.success);
    if (encoded._tag !== 'Success' || tag._tag !== 'Success') {
      throw new ContractError('e2ee_pairing_approval_encode_failed', false);
    }
    // Exact `@lody/cloud-api` `E2eeAccountPairingRequests['publish']` schema.
    return {
      admissions,
      call: {
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeAccountPairing:publish',
        workspaceId: admissions[0]!.workspaceId,
        args: {
          lookupId: pending.pairingSessionId,
          approvalHex: bytesToHex(encoded.success as Uint8Array),
          approvalTagHex: bytesToHex(tag.success as Uint8Array),
          invitations: admissions.map((item) => ({
            workspaceId: item.workspaceId,
            credential: item.credential,
            genesisHash: item.genesisHash,
            admissionRecordHex: bytesToHex(item.record),
            delivery: { ...item.delivery },
          })),
        },
      },
    };
  }

  /** Sends the signed approval. Without a confirmation it stays, and the next try resends
   * it: the service refuses another one for the same admission. */
  async function publishApproval(pending: PendingPairingState) {
    const { publication } = pending;
    if (!publication) return;
    const reply = await deps.bridge.cloud(publication.call);
    if (!reply.ok) {
      throw new ContractError(
        reply.errorCode ?? 'e2ee_pairing_approve_failed',
        true,
      );
    }
    pending.publication = undefined;
    const published = (pending.publishedWorkspaceIds ??= new Set());
    const delivered = (
      reply.value as { deliveredWorkspaces?: string[] } | undefined
    )?.deliveredWorkspaces;
    for (const {
      workspaceId,
      credential,
      delivery,
    } of publication.admissions) {
      published.add(workspaceId);
      if (Array.isArray(delivered) && delivered.includes(workspaceId)) continue;
      // One lost delivery must not hold back the next workspace's.
      await deps.bridge
        .cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeMailbox:put',
          workspaceId,
          args: {
            workspaceId,
            credential,
            id: delivery.id,
            frameHex: delivery.frameHex,
          },
        })
        .catch(() => undefined);
    }
  }

  /** Lets the shown device into the chosen workspaces. What the service never confirmed goes
   * first, unchanged. */
  async function approveShown(
    pending: PendingPairingState,
    workspaceIds: readonly string[],
    autoPairId: string | undefined,
  ): Promise<E2eePairApproveResult> {
    const upstream = await loadUpstreamE2ee();
    const admissions = [...(pending.publication?.admissions ?? [])];
    await publishApproval(pending);
    const { admissions: added, failures } = await admitToWorkspaces(
      upstream,
      pending,
      workspaceIds.filter((id) => !pending.publishedWorkspaceIds?.has(id)),
    );
    if (added.length > 0) {
      pending.publication = signPublication(upstream, pending, added);
      await publishApproval(pending);
      admissions.push(...added);
    }
    // Nothing can be retried once the request is over, and this session's code with it.
    const over = failures.find(
      ({ error }) =>
        error instanceof ContractError &&
        /^e2ee_pairing_(tampered|expired)$/.test(error.code),
    );
    if (failures.length === 0 || (over && added.length === 0)) {
      wipePairing(pending.pairingSessionId);
    }
    if (failures.length === 0) approvedSessionIds.add(pending.pairingSessionId);
    if (over && added.length === 0) throw over.error;
    if (failures.length > 0 && !pending.publishedWorkspaceIds?.size) {
      throw failures[0]!.error;
    }
    // Best-effort: mark an associated `e2eeAutomaticPairing` discovery record as `'approved'`
    // ONLY AFTER cryptographic pairing-code verification, Tag 4 AdmitDevice, and epoch envelope delivery succeeded,
    // AND after confirming the discovery record matches this authenticated request's account, workspace, and genesis.
    if (typeof autoPairId === 'string' && /^[0-9a-f]{32}$/.test(autoPairId)) {
      const autoPairRecord = await deps.bridge
        .cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeAutomaticPairing:read',
          workspaceId: workspaceIds[0],
          args: { id: autoPairId },
        })
        .catch(() => null);
      const rec =
        autoPairRecord?.ok &&
        autoPairRecord.value &&
        typeof autoPairRecord.value === 'object'
          ? (autoPairRecord.value as {
              context?: {
                version?: unknown;
                id?: unknown;
                accountId?: unknown;
                workspaceId?: unknown;
                genesisHash?: unknown;
                expiresAt?: unknown;
              };
              state?: unknown;
            })
          : null;
      const c = rec?.context;
      const matchesAuthenticatedRequest =
        rec?.state === 'pending' &&
        c?.version === 1 &&
        c.id === autoPairId &&
        c.accountId === deps.getAccountId() &&
        admissions.some(
          (item) =>
            item.workspaceId === c.workspaceId &&
            item.genesisHash.toLowerCase() ===
              String(c.genesisHash).toLowerCase(),
        ) &&
        typeof c.expiresAt === 'number' &&
        c.expiresAt > Date.now();
      if (matchesAuthenticatedRequest) {
        await deps.bridge
          .cloud({
            transport: 'convex',
            kind: 'mutation',
            path: 'e2eeAutomaticPairing:exchange',
            workspaceId: String(c.workspaceId),
            args: { id: autoPairId, terminal: 'approved' },
          })
          .catch(() => {});
      }
    }
    return {
      ok: true,
      status: 'approved',
      ...(failures.length > 0
        ? {
            unapprovedWorkspaceIds: failures.map((item) => item.workspaceId),
          }
        : {}),
    };
  }

  const handlers = {
    async e2eeCreateWorkspace(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const recoveryPassword =
        params.recoveryPassword?.normalize('NFC').trim() ?? '';
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const trimmedName = params.name.trim();
      const normalizedExplicitSlug = params.slug?.trim() || undefined;
      const pendingCreateSlot = pendingCreateSlotName(
        trimmedName,
        normalizedExplicitSlug,
      );

      let seeds: DeviceKeyTriad | undefined;
      let epoch0: Uint8Array | undefined;
      let credential = '';
      let credentialHash = '';
      let deviceIdHex = '';
      let safetyNumber = '';
      let genesisHash = '';
      let genesisRecordHex = '';
      let verifiedLedger: unknown;
      let requestId = '';
      let slug = '';

      // Reuse a persisted pending creation intent on retry so idempotent server
      // reconciliation (`e2eeWorkspaces:create`) returns the already-created workspace
      // with matching keys instead of stranding an orphaned workspace.
      const pending = await openPendingWorkspaceCreate(
        deps.bridge,
        accountId,
        pendingCreateSlot,
      );
      if (
        pending &&
        pending.name === trimmedName &&
        (pending.explicitSlug ?? undefined) === normalizedExplicitSlug
      ) {
        try {
          const restoredSeeds: DeviceKeyTriad = {
            signatureSeed: base64ToBytes(pending.signatureSeedBase64),
            encryptionSeed: base64ToBytes(pending.encryptionSeedBase64),
            transportSeed: base64ToBytes(pending.transportSeedBase64),
          };
          const restoredEpoch0 = base64ToBytes(pending.epoch0Base64);
          assertDistinctDeviceSeeds(restoredSeeds);
          const derived = e2eeProtocol.deriveDeviceKeySet(restoredSeeds);
          const genesisBytes = hexToBytes(pending.genesisHash);
          const recordBytes = hexToBytes(pending.genesisRecordHex);
          const anchorRes = e2eeProtocol.Bytes.genesisHash(genesisBytes);
          const headRes = e2eeProtocol.Bytes.recordHash(genesisBytes);
          if (
            restoredEpoch0.byteLength === 32 &&
            derived._tag === 'Success' &&
            bytesToHex(derived.success.deviceId) ===
              pending.deviceId.toLowerCase() &&
            anchorRes._tag === 'Success' &&
            headRes._tag === 'Success'
          ) {
            const verifyRes = e2eeProtocol.verifyLedger({
              anchor: anchorRes.success,
              records: [recordBytes],
              checkpoint: { head: headRes.success, length: 1 },
            });
            if (verifyRes._tag === 'Success') {
              seeds = restoredSeeds;
              epoch0 = restoredEpoch0;
              credential = pending.deviceCredential;
              credentialHash = pending.deviceCredentialHash;
              deviceIdHex = pending.deviceId;
              safetyNumber = pending.safetyNumber;
              genesisHash = pending.genesisHash;
              genesisRecordHex = pending.genesisRecordHex;
              verifiedLedger = verifyRes.success;
              requestId = pending.requestId;
              slug = pending.slug;
            } else {
              restoredSeeds.signatureSeed.fill(0);
              restoredSeeds.encryptionSeed.fill(0);
              restoredSeeds.transportSeed.fill(0);
              restoredEpoch0.fill(0);
            }
          } else {
            restoredSeeds.signatureSeed.fill(0);
            restoredSeeds.encryptionSeed.fill(0);
            restoredSeeds.transportSeed.fill(0);
            restoredEpoch0.fill(0);
          }
        } catch {
          // Damaged pending intent: fall through to generate a fresh one.
        }
      }

      if (!seeds || !epoch0) {
        // A retry at the free limit must never turn into a new request.
        if (params.resumeOnly) {
          throw new ContractError('free_workspace_limit_reached', false);
        }
        const freshSeeds = generateDistinctDeviceSeeds();
        const freshEpoch0 = randomBytes(32);
        const membershipIdBytes = randomBytes(16);
        const generatedCredential = generateDeviceCredential();
        const userIdRes = e2eeProtocol.accountUserId(accountId);
        const membershipRes =
          e2eeProtocol.Bytes.membershipId(membershipIdBytes);
        const epochKeyRes = e2eeProtocol.Bytes.epochKey(freshEpoch0);
        const keySetRes = e2eeProtocol.deriveDeviceKeySet(freshSeeds);
        generatedCredential.credentialBytes.fill(0);
        if (
          userIdRes._tag !== 'Success' ||
          membershipRes._tag !== 'Success' ||
          epochKeyRes._tag !== 'Success' ||
          keySetRes._tag !== 'Success'
        ) {
          freshSeeds.signatureSeed.fill(0);
          freshSeeds.encryptionSeed.fill(0);
          freshSeeds.transportSeed.fill(0);
          freshEpoch0.fill(0);
          throw new ContractError('e2ee_key_generation_failed', false);
        }

        const { bundle, deviceId } = keySetRes.success;
        deviceIdHex = bytesToHex(deviceId);
        safetyNumber = formatSafetyNumber(deviceId);
        credential = generatedCredential.credential;
        credentialHash = generatedCredential.credentialHash;

        const signed = await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: freshSeeds.signatureSeed,
                encryptionPublicKey: bundle.encryptionPublicKey,
                transportPublicKey: bundle.transportPublicKey,
              });
              const { genesis, record } = yield* e2eeProtocol.signGenesisRecord(
                {
                  userId: userIdRes.success,
                  membershipId: membershipRes.success,
                  initialKey: epochKeyRes.success,
                  signer,
                },
              );
              const headRes = e2eeProtocol.Bytes.recordHash(genesis.toBytes());
              if (headRes._tag !== 'Success') {
                return yield* Effect.fail(
                  new ContractError('e2ee_genesis_invalid', false),
                );
              }
              const view = yield* Effect.fromResult(
                e2eeProtocol.verifyLedger({
                  anchor: genesis,
                  records: [record],
                  checkpoint: { head: headRes.success, length: 1 },
                }),
              );
              return {
                genesisHash: bytesToHex(genesis.toBytes()),
                genesisRecordHex: bytesToHex(record),
                verifiedLedger: view,
              };
            }),
          ) as Effect.Effect<
            {
              genesisHash: string;
              genesisRecordHex: string;
              verifiedLedger: unknown;
            },
            unknown,
            never
          >,
        );

        genesisHash = signed.genesisHash;
        genesisRecordHex = signed.genesisRecordHex;
        verifiedLedger = signed.verifiedLedger;
        requestId = bytesToHex(randomBytes(16));
        slug = makeWorkspaceSlug(trimmedName, normalizedExplicitSlug);
        seeds = freshSeeds;
        epoch0 = freshEpoch0;

        // Persist the sealed pending creation intent BEFORE submitting the create RPC
        // so a lost response can reconcile idempotently on retry.
        try {
          await sealPendingWorkspaceCreate(
            deps.bridge,
            accountId,
            pendingCreateSlot,
            {
              v: 1,
              accountId,
              name: trimmedName,
              slug,
              ...(normalizedExplicitSlug
                ? { explicitSlug: normalizedExplicitSlug }
                : {}),
              requestId,
              genesisHash,
              genesisRecordHex,
              deviceId: deviceIdHex,
              safetyNumber,
              deviceCredential: credential,
              deviceCredentialHash: credentialHash,
              signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
              encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
              transportSeedBase64: bytesToBase64(seeds.transportSeed),
              epoch0Base64: bytesToBase64(epoch0),
              createdAt: Date.now(),
            },
          );
        } catch (err) {
          seeds.signatureSeed.fill(0);
          seeds.encryptionSeed.fill(0);
          seeds.transportSeed.fill(0);
          epoch0.fill(0);
          throw err;
        }
      }

      // Register encrypted workspace with Convex using exact `@lody/cloud-api`
      // `E2eeWorkspaceCreateRequest` schema (never send seeds, credential, or epoch0!).
      let createReply: Awaited<ReturnType<E2eeHostBridge['cloud']>>;
      try {
        createReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'action',
          path: 'e2eeWorkspaces:create',
          args: {
            accountId,
            name: trimmedName,
            slug,
            requestId,
            genesisRecordHex,
            deviceCredentialHash: credentialHash,
            developerMode: true,
          },
        });
      } catch (err) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        epoch0.fill(0);
        throw err;
      }
      if (
        !createReply.ok ||
        !createReply.value ||
        typeof createReply.value !== 'object'
      ) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        epoch0.fill(0);
        if (
          !createReply.ok &&
          UNRESERVED_REFUSALS.has(createReply.errorCode ?? '')
        ) {
          await deletePendingWorkspaceCreate(
            deps.bridge,
            accountId,
            pendingCreateSlot,
          );
        }
        throw new ContractError(
          createReply.errorCode ?? 'e2ee_create_workspace_failed',
          true,
        );
      }
      const created = createReply.value as { workspaceId?: string };
      if (!created.workspaceId) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        epoch0.fill(0);
        throw new ContractError('e2ee_create_workspace_invalid_reply', false);
      }
      const workspaceId = created.workspaceId;

      // Persist KEK-sealed device state (including deviceCredential) in Swift Keychain custody.
      await sealCustodySlot(deps.bridge, accountId, workspaceId, {
        v: 2,
        workspaceId,
        genesisHash,
        deviceId: deviceIdHex,
        safetyNumber,
        deviceCredential: credential,
        epoch: 0,
        ledgerPosition: 0,
        ledgerHead: genesisHash,
        signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
        encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
        transportSeedBase64: bytesToBase64(seeds.transportSeed),
        epochKeysBase64: { '0': bytesToBase64(epoch0) },
      });

      // Workspace custody is now durable under `workspaceId`; clear only this creation intent.
      await deletePendingWorkspaceCreate(
        deps.bridge,
        accountId,
        pendingCreateSlot,
      );

      // The app makes the account's recovery backup next. Only a caller that gives a password
      // gets a recovery file for this workspace alone.
      let recovery:
        { recoveryBundleJson: string; recoveryFileName: string } | undefined;
      if (recoveryPassword.length > 0) {
        const recoveryPkg = await Effect.runPromise(
          e2eeProtocol.generateRecoveryPackage({
            accountId,
            workspaceId,
            genesisHash,
          }) as Effect.Effect<any, unknown, never>,
        );
        try {
          recovery = await sealRecoveryBundleJson(
            recoveryPkg,
            {
              workspaceId,
              workspaceName: trimmedName,
              genesisHash,
              epoch0,
              deviceSeeds: {
                signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
                encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
                transportSeedBase64: bytesToBase64(seeds.transportSeed),
                deviceId: deviceIdHex,
              },
              deviceCredential: credential,
            },
            recoveryPassword,
          );
        } finally {
          e2eeProtocol.wipeRecoveryPackage(recoveryPkg);
        }
      }

      deps.session.installUnlockedMaterial({
        workspaceId,
        accountId,
        genesisHash,
        deviceId: deviceIdHex,
        safetyNumber,
        deviceCredential: credential,
        epoch: 0,
        ledgerPosition: 0,
        ledgerHead: genesisHash,
        seeds,
        verifiedLedger,
        epochKeys: new Map([[0, epoch0]]),
      });

      return {
        workspaceId,
        genesisHash,
        deviceId: deviceIdHex,
        safetyNumber,
        ...recovery,
      };
    },

    async e2eePairStart(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const inFlightStart: InFlightRequesterStart | undefined =
        params.mode === 'requester'
          ? { cancelled: false, attemptId: params.attemptId }
          : undefined;
      if (inFlightStart) inFlightRequesterStarts.add(inFlightStart);
      try {
        const upstream = await loadUpstreamE2ee();
        const { e2eeProtocol } = upstream;
        const now = Date.now();
        const expiresAtMs = now + e2eeProtocol.PAIRING_REQUEST_MAX_LIFETIME_MS;
        if (inFlightStart?.cancelled) {
          throw new ContractError('e2ee_pairing_cancelled', false);
        }

        if (params.mode === 'approver') {
          const expectedGenesisHex = params.workspaceId
            ? deps.session.pinnedGenesisHash(params.workspaceId)
            : undefined;
          if (params.pairingCode && params.pairingCode.trim()) {
            // requester-shows: Approver enters or scans the 28-char code shown by the new device.
            const parsedRes = e2eeProtocol.parsePairingString(
              params.pairingCode,
            );
            if (parsedRes._tag !== 'Success') {
              const code = parsedRes.failure?.code ?? 'invalid';
              throw new ContractError(`e2ee_pairing_code_${code}`, false);
            }
            const secret = parsedRes.success as Uint8Array;
            const keysRes = e2eeProtocol.derivePairingKeys(secret);
            if (keysRes._tag !== 'Success') {
              secret.fill(0);
              throw new ContractError('e2ee_pairing_keys_failed', false);
            }
            const pairingKeys = keysRes.success;
            const sessionIdHex = bytesToHex(pairingKeys.lookupId);
            e2eeProtocol.disposePairingKeys(pairingKeys);

            const pending: PendingPairingState = {
              mode: 'approver',
              direction: 'requester-shows',
              pairingSessionId: sessionIdHex,
              workspaceId: params.workspaceId,
              secret,
              createdAtMs: now,
              expiresAtMs,
            };
            pendingPairings.set(sessionIdHex, pending);

            const readReply = await deps.bridge.cloud({
              transport: 'convex',
              kind: 'query',
              path: 'e2eeAccountPairing:read',
              ...(params.workspaceId
                ? { workspaceId: params.workspaceId }
                : {}),
              args: { lookupId: sessionIdHex },
            });
            if (
              readReply.ok &&
              readReply.value &&
              typeof readReply.value === 'object'
            ) {
              const val = readReply.value as {
                requestId?: string;
                status?: string;
                requestHex?: string;
                requestTagHex?: string;
                deviceName?: string;
              };
              if (val.requestHex && val.requestTagHex) {
                const auth = authenticateIncomingPairingRequest(
                  upstream,
                  secret,
                  accountId,
                  val,
                  expectedGenesisHex,
                );
                if (!auth.ok) {
                  wipePairing(sessionIdHex);
                  throw new ContractError(auth.errorCode, false);
                }
                keepShownRequest(pending, auth);
                return {
                  ...(await offerWorkspaces(pending)),
                  pairingSessionId: sessionIdHex,
                  status: 'request_received',
                  ...(auth.safetyNumber
                    ? { safetyNumber: auth.safetyNumber }
                    : {}),
                  ...(auth.deviceLabel
                    ? { deviceLabel: auth.deviceLabel }
                    : {}),
                };
              }
            }
            return {
              pairingSessionId: sessionIdHex,
              status: 'awaiting_requester',
            };
          }

          // approver-shows (M2): Phone (already unlocked) generates 28-char Crockford code + QR payload.
          const secret = randomBytes(16);
          const encodedRes = e2eeProtocol.encodePairingSecret(secret);
          if (encodedRes._tag !== 'Success') {
            secret.fill(0);
            throw new ContractError('e2ee_pairing_code_failed', false);
          }
          const rawCode = encodedRes.success as string;
          const formattedCode = e2eeProtocol.formatPairingString(rawCode);
          const qrPayload = e2eeProtocol.pairingQrPayload(rawCode);
          const keysRes = e2eeProtocol.derivePairingKeys(secret);
          if (keysRes._tag !== 'Success') {
            secret.fill(0);
            throw new ContractError('e2ee_pairing_keys_failed', false);
          }
          const pairingKeys = keysRes.success;
          const sessionIdHex = bytesToHex(pairingKeys.lookupId);
          e2eeProtocol.disposePairingKeys(pairingKeys);

          pendingPairings.set(sessionIdHex, {
            mode: 'approver',
            direction: 'approver-shows',
            pairingSessionId: sessionIdHex,
            workspaceId: params.workspaceId,
            secret,
            createdAtMs: now,
            expiresAtMs,
          });

          return {
            pairingSessionId: sessionIdHex,
            status: 'awaiting_requester',
            pairingCode: formattedCode,
            qrPayload,
          };
        }

        // Requester mode: supports both approver-shows (pairingCode provided) and
        // requester-shows (pairingCode omitted -> generates 28-char code + QR).
        let secret: Uint8Array;
        let direction: 'approver-shows' | 'requester-shows';
        let formattedCode: string | undefined;
        let qrPayload: string | undefined;
        if (params.pairingCode && params.pairingCode.trim()) {
          const parsedRes = e2eeProtocol.parsePairingString(params.pairingCode);
          if (parsedRes._tag !== 'Success') {
            const code = parsedRes.failure?.code ?? 'invalid';
            throw new ContractError(`e2ee_pairing_code_${code}`, false);
          }
          secret = parsedRes.success as Uint8Array;
          direction = 'approver-shows';
        } else {
          secret = randomBytes(16);
          const encodedRes = e2eeProtocol.encodePairingSecret(secret);
          if (encodedRes._tag !== 'Success') {
            secret.fill(0);
            throw new ContractError('e2ee_pairing_code_failed', false);
          }
          const rawCode = encodedRes.success as string;
          formattedCode = e2eeProtocol.formatPairingString(rawCode);
          qrPayload = e2eeProtocol.pairingQrPayload(rawCode);
          direction = 'requester-shows';
        }

        const keysRes = e2eeProtocol.derivePairingKeys(secret);
        if (keysRes._tag !== 'Success') {
          secret.fill(0);
          throw new ContractError('e2ee_pairing_keys_failed', false);
        }
        const pairingKeys = keysRes.success;
        const sessionIdHex = bytesToHex(pairingKeys.lookupId);
        if (inFlightStart) {
          inFlightStart.sessionIdHex = sessionIdHex;
          if (inFlightStart.cancelled) {
            e2eeProtocol.disposePairingKeys(pairingKeys);
            secret.fill(0);
            throw new ContractError('e2ee_pairing_cancelled', false);
          }
        }
        // The service takes one request per code, so scanning the same code again goes on
        // with the request this device already sent.
        const sent = pendingPairings.get(sessionIdHex);
        if (
          sent?.mode === 'requester' &&
          sent.accountId === accountId &&
          now < sent.expiresAtMs &&
          (!params.workspaceId ||
            sent.targetWorkspaces?.some(
              (item) => item.workspaceId === params.workspaceId,
            ))
        ) {
          e2eeProtocol.disposePairingKeys(pairingKeys);
          secret.fill(0);
          if (params.attemptId) {
            sent.attemptIds ??= new Set();
            sent.attemptIds.add(params.attemptId);
          }
          const answer = await sendJoinRequest(sent);
          if (
            inFlightStart?.cancelled ||
            sent.cancelled ||
            pendingPairings.get(sessionIdHex) !== sent
          ) {
            throw new ContractError('e2ee_pairing_cancelled', false);
          }
          return {
            pairingSessionId: sessionIdHex,
            status: answer === 'sent' ? 'awaiting_approval' : 'sending',
            safetyNumber: sent.safetyNumber,
          };
        }
        // Both sides show the same kind of code. One that already carries a new device's own
        // request can only be approved, so name that instead of failing as a join.
        if (
          direction === 'approver-shows' &&
          (await isShownByNewDevice(upstream, secret, accountId, sessionIdHex))
        ) {
          e2eeProtocol.disposePairingKeys(pairingKeys);
          secret.fill(0);
          throw new ContractError('e2ee_pairing_shown_by_new_device', false);
        }
        if (inFlightStart?.cancelled) {
          e2eeProtocol.disposePairingKeys(pairingKeys);
          secret.fill(0);
          throw new ContractError('e2ee_pairing_cancelled', false);
        }
        const seeds = generateDistinctDeviceSeeds();
        const { credentialBytes, credential, credentialHash } =
          generateDeviceCredential();
        credentialBytes.fill(0);
        const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
        const userIdRes = e2eeProtocol.accountUserId(accountId);
        const wipeOnError = () => {
          e2eeProtocol.disposePairingKeys(pairingKeys);
          secret.fill(0);
          seeds.signatureSeed.fill(0);
          seeds.encryptionSeed.fill(0);
          seeds.transportSeed.fill(0);
        };
        if (keySetRes._tag !== 'Success' || userIdRes._tag !== 'Success') {
          wipeOnError();
          throw new ContractError('e2ee_key_generation_failed', false);
        }
        const { bundle, deviceId } = keySetRes.success;
        const deviceIdHex = bytesToHex(deviceId);
        const safetyNumber = formatSafetyNumber(deviceId);
        const ownUserIdHex = bytesToHex(
          userIdRes.success.toBytes(),
        ).toLowerCase();

        // Determine target encrypted workspaces (single workspace or all account `.e2ee` workspaces).
        let targetWorkspaceIds: string[] = [];
        if (params.workspaceId) {
          targetWorkspaceIds = [params.workspaceId];
        } else {
          const wsReply = await deps.bridge.cloud({
            transport: 'convex',
            kind: 'query',
            path: 'e2eeMembers:workspaces',
            args: {},
          });
          if (inFlightStart?.cancelled) {
            wipeOnError();
            throw new ContractError('e2ee_pairing_cancelled', false);
          }
          if (wsReply.ok && wsReply.value) {
            const list = Array.isArray(wsReply.value)
              ? wsReply.value
              : Array.isArray(
                    (wsReply.value as { workspaces?: unknown }).workspaces,
                  )
                ? (wsReply.value as { workspaces: unknown[] }).workspaces
                : [];
            for (const item of list as Array<{
              id?: string;
              contentMode?: string;
            }>) {
              if (
                item?.id &&
                (!item.contentMode || item.contentMode === 'e2ee')
              ) {
                targetWorkspaceIds.push(item.id);
              }
            }
          }
        }
        if (targetWorkspaceIds.length === 0) {
          wipeOnError();
          throw new ContractError('e2ee_no_encrypted_workspaces', false);
        }

        // Build genuine CBOR `possess/v3` device admission evidence for every target workspace.
        const rows: Array<{
          genesis: Uint8Array;
          possessionEvidence: Uint8Array;
          credentialHash: Uint8Array;
        }> = [];
        const workspaces: Array<{ workspaceId: string; genesisHash: string }> =
          [];
        const credentialHashBytes = hexToBytes(credentialHash);

        let alreadyJoined = false;
        let unavailable: ContractError | undefined;
        for (const targetWsId of targetWorkspaceIds) {
          const fetched = await fetchAndVerifyWorkspaceLedger(
            deps.bridge,
            upstream,
            { workspaceId: targetWsId },
          );
          if (inFlightStart?.cancelled) {
            wipeOnError();
            throw new ContractError('e2ee_pairing_cancelled', false);
          }
          if (!fetched.ok) {
            unavailable = new ContractError(
              fetched.errorCode,
              fetched.haltState === 'error',
            );
            // An account-wide request leaves out a workspace it cannot read.
            if (!params.workspaceId) continue;
            wipeOnError();
            throw unavailable;
          }
          if (
            !params.workspaceId &&
            (await holdsWorkspaceKeys(accountId, targetWsId, fetched))
          ) {
            alreadyJoined = true;
            continue;
          }
          const inspected = fetched.verifiedLedger.inspectState?.();
          let membershipIdObj: any;
          if (inspected?.members instanceof Map) {
            for (const [midHex, m] of inspected.members.entries()) {
              const uidBytes = m?.userId?.toBytes?.();
              if (
                uidBytes &&
                bytesToHex(uidBytes).toLowerCase() === ownUserIdHex
              ) {
                const midRes = e2eeProtocol.Bytes.membershipId(
                  hexToBytes(String(midHex)),
                );
                if (midRes._tag === 'Success') {
                  membershipIdObj = midRes.success;
                }
                break;
              }
            }
          }
          if (!membershipIdObj) {
            if (params.workspaceId) {
              wipeOnError();
              throw new ContractError('e2ee_membership_not_found', false);
            }
            continue;
          }
          const genesisVal = e2eeProtocol.Bytes.genesisHash(
            hexToBytes(fetched.genesisHash),
          );
          if (genesisVal._tag !== 'Success') {
            wipeOnError();
            throw new ContractError('e2ee_invalid_genesis', false);
          }
          const preparedEvidence: Uint8Array = await Effect.runPromise(
            Effect.scoped(
              Effect.gen(function* () {
                const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                  signatureSeed: seeds.signatureSeed,
                  encryptionPublicKey: bundle.encryptionPublicKey,
                  transportPublicKey: bundle.transportPublicKey,
                });
                const prepared = yield* e2eeProtocol.prepareDeviceAdmission({
                  genesis: genesisVal.success,
                  membershipId: membershipIdObj,
                  kind: 'personal',
                  signer,
                });
                return prepared.evidence as Uint8Array;
              }),
            ) as Effect.Effect<Uint8Array, unknown, never>,
          );
          rows.push({
            genesis: hexToBytes(fetched.genesisHash),
            possessionEvidence: preparedEvidence,
            credentialHash: credentialHashBytes,
          });
          workspaces.push({
            workspaceId: targetWsId,
            genesisHash: fetched.genesisHash,
          });
        }

        if (rows.length === 0) {
          wipeOnError();
          if (unavailable) throw unavailable;
          throw new ContractError(
            alreadyJoined
              ? 'e2ee_pairing_already_joined'
              : 'e2ee_membership_not_found',
            false,
          );
        }

        const deviceName =
          (await deps.notes?.requestLabel()) ||
          params.deviceLabel?.trim() ||
          'iOS Device';
        const pairingRequest = {
          account: accountId,
          lookupId: pairingKeys.lookupId,
          direction,
          deviceName,
          expiresAt: expiresAtMs,
          rows,
        };
        const digestRes = e2eeProtocol.pairingRequestDigest(pairingRequest);
        const reqBodyRes = e2eeProtocol.encodePairingRequest(pairingRequest);
        const tagRes = e2eeProtocol.pairingRequestTag(
          pairingKeys,
          pairingRequest,
        );
        e2eeProtocol.disposePairingKeys(pairingKeys);
        if (
          digestRes._tag !== 'Success' ||
          reqBodyRes._tag !== 'Success' ||
          tagRes._tag !== 'Success'
        ) {
          secret.fill(0);
          seeds.signatureSeed.fill(0);
          seeds.encryptionSeed.fill(0);
          seeds.transportSeed.fill(0);
          throw new ContractError('e2ee_pairing_request_encode_failed', false);
        }
        const requestDigest = digestRes.success as Uint8Array;
        const requestBytes = reqBodyRes.success as Uint8Array;

        // Exact `@lody/cloud-api` `E2eeAccountPairingSubmitRequest` schema.
        const unconfirmed = {
          transport: 'convex' as const,
          kind: 'mutation' as const,
          path: 'e2eeAccountPairing:submit',
          ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
          args: {
            lookupId: sessionIdHex,
            requestHex: bytesToHex(requestBytes),
            requestTagHex: bytesToHex(tagRes.success as Uint8Array),
            direction,
            deviceName,
            expiresAt: expiresAtMs,
            workspaces,
          },
        };
        if (inFlightStart?.cancelled) {
          secret.fill(0);
          seeds.signatureSeed.fill(0);
          seeds.encryptionSeed.fill(0);
          seeds.transportSeed.fill(0);
          throw new ContractError('e2ee_pairing_cancelled', false);
        }
        const pending: PendingPairingState = {
          mode: 'requester',
          accountId,
          unconfirmed,
          direction,
          pairingSessionId: sessionIdHex,
          workspaceId: params.workspaceId ?? workspaces[0]?.workspaceId,
          secret,
          seeds,
          deviceIdHex,
          deviceCredential: credential,
          safetyNumber,
          requestDigest,
          requestHex: unconfirmed.args.requestHex,
          requestTagHex: unconfirmed.args.requestTagHex,
          targetWorkspaces: workspaces,
          attemptIds: new Set(params.attemptId ? [params.attemptId] : []),
          createdAtMs: now,
          expiresAtMs,
        };
        pendingPairings.set(sessionIdHex, pending);
        const answer = await sendJoinRequest(pending);
        if (
          inFlightStart?.cancelled ||
          pending.cancelled ||
          pendingPairings.get(sessionIdHex) !== pending
        ) {
          throw new ContractError('e2ee_pairing_cancelled', false);
        }

        return {
          pairingSessionId: sessionIdHex,
          status: answer === 'sent' ? 'awaiting_approval' : 'sending',
          safetyNumber,
          ...(formattedCode ? { pairingCode: formattedCode } : {}),
          ...(qrPayload ? { qrPayload } : {}),
        };
      } finally {
        if (inFlightStart) inFlightRequesterStarts.delete(inFlightStart);
      }
    },

    async e2eePairPoll(params) {
      const pending = pendingPairings.get(params.pairingSessionId);
      if (!pending) {
        return {
          pairingSessionId: params.pairingSessionId,
          status: 'expired',
          errorCode: 'e2ee_pairing_session_missing',
        };
      }
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;

      if (pending.mode === 'approver') {
        const accountId = deps.getAccountId();
        const pollReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeAccountPairing:read',
          ...(pending.workspaceId ? { workspaceId: pending.workspaceId } : {}),
          args: { lookupId: pending.pairingSessionId },
        });
        if (
          !pollReply.ok ||
          !pollReply.value ||
          typeof pollReply.value !== 'object'
        ) {
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'awaiting_requester',
          };
        }
        const val = pollReply.value as {
          requestId?: string;
          status?: string;
          requestHex?: string;
          requestTagHex?: string;
          deviceName?: string;
        };
        if (!val.requestHex || !val.requestTagHex) {
          return {
            pairingSessionId: pending.pairingSessionId,
            status: val.status ?? 'awaiting_requester',
          };
        }
        if (differsFromShown(pending, val)) {
          wipePairing(pending.pairingSessionId);
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'rejected',
            errorCode: 'e2ee_pairing_tampered',
          };
        }
        const expectedGenesisHex = pending.workspaceId
          ? deps.session.pinnedGenesisHash(pending.workspaceId)
          : undefined;
        const auth = authenticateIncomingPairingRequest(
          upstream,
          pending.secret,
          accountId,
          val,
          expectedGenesisHex,
        );
        if (!auth.ok) {
          return {
            pairingSessionId: pending.pairingSessionId,
            status: auth.status,
            errorCode: auth.errorCode,
          };
        }
        keepShownRequest(pending, auth);
        return {
          ...(await offerWorkspaces(pending)),
          pairingSessionId: pending.pairingSessionId,
          status: 'request_received',
          ...(auth.safetyNumber ? { safetyNumber: auth.safetyNumber } : {}),
          ...(auth.deviceLabel ? { deviceLabel: auth.deviceLabel } : {}),
        };
      }

      const progress = await collectApprovals(pending, 'foreground');
      if ('reply' in progress) return progress.reply;
      if (progress.ended && !pending.installedWorkspaceIds?.size) {
        wipePairing(pending.pairingSessionId);
        return {
          pairingSessionId: pending.pairingSessionId,
          status: progress.ended,
        };
      }
      if (progress.ended) return settleJoin(pending, 'ended');
      // This request holds the only copy of the new identity, so it keeps trying the other
      // approved workspaces until it expires.
      const unfinished = unfinishedWorkspaces(pending);
      if (unfinished.unfinishedWorkspaceIds) {
        return {
          pairingSessionId: pending.pairingSessionId,
          status: 'awaiting_keys',
          safetyNumber: pending.safetyNumber,
          ...unfinished,
        };
      }
      return settleJoin(pending, 'open');
    },

    async e2eePairApprove(params) {
      if (!params.approve) {
        let targetSessionId = params.pairingSessionId;
        if (!targetSessionId && params.pairingCode?.trim()) {
          const upstream = await loadUpstreamE2ee();
          const parsedRes = upstream.e2eeProtocol.parsePairingString(
            params.pairingCode,
          );
          if (parsedRes._tag === 'Success') {
            const secret = parsedRes.success as Uint8Array;
            const keysRes = upstream.e2eeProtocol.derivePairingKeys(secret);
            secret.fill(0);
            if (keysRes._tag === 'Success') {
              targetSessionId = bytesToHex(keysRes.success.lookupId);
              upstream.e2eeProtocol.disposePairingKeys(keysRes.success);
            }
          }
        }

        let cancelledInFlight = false;
        for (const start of inFlightRequesterStarts) {
          if (
            (params.attemptId && start.attemptId === params.attemptId) ||
            (targetSessionId && start.sessionIdHex === targetSessionId)
          ) {
            start.cancelled = true;
            cancelledInFlight = true;
          }
        }

        let pending = targetSessionId
          ? pendingPairings.get(targetSessionId)
          : undefined;
        if (!pending && params.attemptId) {
          for (const candidate of pendingPairings.values()) {
            if (candidate.attemptIds?.has(params.attemptId)) {
              pending = candidate;
              break;
            }
          }
        }

        if (!pending) {
          if (cancelledInFlight || !params.pairingSessionId) {
            return { ok: true, status: 'rejected' };
          }
          throw new ContractError('e2ee_pairing_session_missing', false);
        }

        if (pending.approving || pending.signing) {
          throw new ContractError('e2ee_account_pairing_conflict', false);
        }

        // For a join request this is the id the service gave this device's own request, never
        // one looked up by the code, which another device may have used.
        const joined = (pending.installedWorkspaceIds?.size ?? 0) > 0;
        pending.cancelled = true;
        const { requestId, requestHex, requestTagHex, workspaceId } = pending;
        const lookupId = pending.pairingSessionId;
        const wasUnconfirmed = Boolean(pending.unconfirmed);
        const notExpired = Date.now() < pending.expiresAtMs;
        wipePairing(lookupId);
        // An approval this device already used cannot be withdrawn.
        if (joined) return { ok: true, status: 'completed' };
        let declineRequestId = requestId;
        if (!declineRequestId && wasUnconfirmed && notExpired) {
          // Without an answer, read the relay for our exact request instead of resending submit.
          const readReply = await deps.bridge
            .cloud({
              transport: 'convex',
              kind: 'query',
              path: 'e2eeAccountPairing:read',
              ...(workspaceId ? { workspaceId } : {}),
              args: { lookupId },
            })
            .catch(() => undefined);
          if (
            readReply?.ok &&
            readReply.value &&
            typeof readReply.value === 'object'
          ) {
            const val = readReply.value as {
              requestId?: string;
              requestHex?: string;
              requestTagHex?: string;
            };
            if (
              val.requestId &&
              val.requestHex === requestHex &&
              val.requestTagHex === requestTagHex
            ) {
              declineRequestId = val.requestId;
            }
          }
        }
        if (!declineRequestId || pending.declined) {
          return { ok: true, status: 'rejected' };
        }
        pending.declined = true;
        await deps.bridge.cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeAccountPairing:decline',
          ...(workspaceId ? { workspaceId } : {}),
          args: { requestId: declineRequestId },
        });
        return { ok: true, status: 'rejected' };
      }

      const pending = params.pairingSessionId
        ? pendingPairings.get(params.pairingSessionId)
        : undefined;
      if (!pending && approvedSessionIds.has(params.pairingSessionId ?? '')) {
        return { ok: true, status: 'approved' };
      }
      if (!pending || pending.mode !== 'approver') {
        throw new ContractError('e2ee_pairing_session_missing', false);
      }

      const single = params.workspaceId ?? pending.workspaceId;
      const workspaceIds = [
        ...new Set(params.workspaceIds ?? (single ? [single] : [])),
      ];
      if (workspaceIds.length === 0) {
        throw new ContractError('e2ee_workspace_required', false);
      }
      if (
        params.workspaceIds?.some((id) => !pending.offeredWorkspaces?.has(id))
      ) {
        throw new ContractError('e2ee_pairing_workspace_not_in_request', false);
      }

      const work = (pending.approving ??= approveShown(
        pending,
        workspaceIds,
        params.autoPairId,
      ));
      try {
        return await work;
      } finally {
        if (pending.approving === work) pending.approving = undefined;
      }
    },

    async e2eeMachineOffer(params) {
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol, e2eeRemotePairing } = upstream;

      if (params.operation === 'cancel') {
        const offerId = params.offerId;
        if (offerId) {
          const pending = pendingMachineOffers.get(offerId);
          const material = deps.session.requireUnlocked(params.workspaceId);
          wipeMachineOffer(offerId);
          await deps.bridge.cloud({
            transport: 'convex',
            kind: 'mutation',
            path: 'e2eeMachinePairing:cancel',
            workspaceId: params.workspaceId,
            args: {
              workspaceId: params.workspaceId,
              credential: material.deviceCredential ?? '',
              pairingSessionId: pending?.pairingSessionId ?? offerId,
            },
          });
        }
        return {
          ...(offerId ? { offerId } : {}),
          status: 'cancelled',
        };
      }

      if (params.operation === 'create') {
        const material = deps.session.requireUnlocked(params.workspaceId);
        const accountId = deps.getAccountId();
        if (!accountId) {
          throw new ContractError('e2ee_unauthenticated', false);
        }

        const inspected = (
          material.verifiedLedger as {
            inspectState?: () => {
              devices?: ReadonlyMap<
                string,
                { membershipId?: { toBytes?: () => Uint8Array } }
              >;
            };
          }
        )?.inspectState?.();
        const ownDeviceRecord = inspected?.devices?.get(
          material.deviceId.toLowerCase(),
        );
        const membershipIdBytes = ownDeviceRecord?.membershipId?.toBytes?.();
        const membershipId = membershipIdBytes
          ? bytesToHex(membershipIdBytes)
          : '00'.repeat(16);
        const pairingSessionId = bytesToHex(randomBytes(16));
        const token = bytesToHex(randomBytes(32));
        const expiresAt = Date.now() + 10 * 60_000;
        const checkpoint = e2eeProtocol.latestVerifiedCheckpoint(
          material.verifiedLedger,
        );
        const checkpointPosition = Number(checkpoint?.position ?? 0);
        const checkpointHash = checkpoint?.hash
          ? bytesToHex(checkpoint.hash.toBytes())
          : material.genesisHash;
        const rawDeployment =
          params.deploymentUrl?.trim() ||
          deps.getDeploymentUrl?.() ||
          'https://lody.ai';
        const rawIngress =
          params.ingressUrl?.trim() || deps.getIngressUrl?.() || rawDeployment;
        const deploymentUrl =
          e2eeRemotePairing.normalizeHttpsOrigin(rawDeployment) ??
          rawDeployment.replace(/\/+$/, '');
        const ingressUrl =
          e2eeRemotePairing.normalizeHttpsOrigin(rawIngress) ??
          rawIngress.replace(/\/+$/, '');

        // 1. Sign real upstream `RemoteMachineOfferV2` using the 3-seed device signer.
        const keySetRes = e2eeProtocol.deriveDeviceKeySet(material.seeds);
        if (keySetRes._tag !== 'Success') {
          throw new ContractError('e2ee_signing_key_invalid', false);
        }
        const { bundle } = keySetRes.success;
        const signedOffer = await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: material.seeds.signatureSeed,
                encryptionPublicKey: bundle.encryptionPublicKey,
                transportPublicKey: bundle.transportPublicKey,
              });
              return yield* e2eeRemotePairing.signRemoteMachineOfferV2(
                {
                  version: 2,
                  accountId,
                  workspaceId: params.workspaceId,
                  genesisHash: material.genesisHash,
                  membershipId,
                  checkpointPosition,
                  checkpointHash,
                  pairingSessionId,
                  deploymentUrl,
                  ingressUrl,
                  expiresAt,
                  token,
                },
                signer,
              );
            }),
          ) as Effect.Effect<any, unknown, never>,
        );

        // 2. Register signed offer via exact `@lody/cloud-api` `e2eeMachinePairing:begin`
        //    schema (`{ workspaceId, credential, offer }`) — NEVER include `claimSecret`!
        const beginReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeMachinePairing:begin',
          workspaceId: params.workspaceId,
          args: {
            workspaceId: params.workspaceId,
            credential: material.deviceCredential ?? '',
            offer: signedOffer,
          },
        });
        if (!beginReply.ok) {
          throw new ContractError(
            beginReply.errorCode ?? 'e2ee_machine_offer_begin_failed',
            true,
          );
        }

        // 3. Generate 256-bit CSPRNG `claimSecret` (memory + CLI command ONLY).
        const claimSecret = bytesToHex(randomBytes(32));
        const encodedPayload =
          e2eeRemotePairing.encodeRemoteMachineCommandPayload(
            signedOffer,
            claimSecret,
          );
        const cliCommand = `lody machine pair --offer ${encodedPayload}`;
        const offerId = pairingSessionId;

        pendingMachineOffers.set(offerId, {
          accountId,
          offerId,
          pairingSessionId,
          workspaceId: params.workspaceId,
          genesisHash: material.genesisHash,
          claimSecret,
          expiresAt,
        });

        return {
          offerId,
          cliCommand,
          offer: encodedPayload,
          expiresAt,
          claimSecret,
          status: 'pending',
        };
      }

      // Poll and explicit approval both re-read and verify the claim.
      const offerId = params.offerId;
      if (!offerId) {
        throw new ContractError('e2ee_machine_offer_id_required', false);
      }
      const pending = pendingMachineOffers.get(offerId);
      if (
        !pending ||
        !pending.claimSecret ||
        pending.workspaceId !== params.workspaceId
      ) {
        // Without the in-memory secret we cannot authenticate a claim.
        return {
          offerId,
          status: 'claim_secret_lost',
          autoApproved: false,
        };
      }

      const requireCurrentOffer = () => {
        const current = deps.session.requireUnlocked(params.workspaceId);
        if (
          pendingMachineOffers.get(offerId) !== pending ||
          pending.accountId !== deps.getAccountId() ||
          current.genesisHash !== pending.genesisHash ||
          Date.now() >= pending.expiresAt
        ) {
          throw new ContractError('e2ee_machine_offer_invalid', false);
        }
        return current;
      };
      const material = requireCurrentOffer();
      const statusReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeMachinePairing:inspect',
        workspaceId: params.workspaceId,
        args: {
          workspaceId: params.workspaceId,
          credential: material.deviceCredential ?? '',
          pairingSessionId: pending.pairingSessionId,
        },
      });
      requireCurrentOffer();
      if (
        !statusReply.ok ||
        !statusReply.value ||
        typeof statusReply.value !== 'object'
      ) {
        return {
          offerId,
          status: 'pending',
          autoApproved: false,
        };
      }

      const remote = statusReply.value as {
        status?: string;
        material?: any;
        claimMac?: string | null;
        machineId?: string;
        machineName?: string;
      };
      // Admitted while this phone still holds the offer: the append or the key delivery lost
      // its reply. The checks below run again, then only the key is sent.
      const admitted =
        remote.status === 'admitted' || remote.status === 'ready';
      if (admitted && !remote.material) {
        if (params.operation === 'approve') wipeMachineOffer(offerId);
        return {
          offerId,
          status: params.operation === 'poll' ? 'registered' : 'approved',
          autoApproved: false,
          ...(remote.machineId ? { machineId: remote.machineId } : {}),
          ...(remote.machineName ? { machineName: remote.machineName } : {}),
        };
      }
      if ((remote.status !== 'claimed' && !admitted) || !remote.material) {
        if (
          params.operation === 'approve' &&
          (remote.status === 'expired' ||
            remote.status === 'cancelled' ||
            remote.status === 'conflict')
        ) {
          wipeMachineOffer(offerId);
        }
        return {
          offerId,
          status: remote.status ?? 'pending',
          autoApproved: false,
          ...(remote.machineId ? { machineId: remote.machineId } : {}),
          ...(remote.machineName ? { machineName: remote.machineName } : {}),
        };
      }

      // Constant-time anti-MITM claimMac verification via upstream `verifyRemoteMachineClaimMacV1`.
      if (typeof remote.claimMac !== 'string' || !remote.claimMac) {
        return {
          offerId,
          status: 'mac_verification_failed',
          autoApproved: false,
          ...(remote.machineId ? { machineId: remote.machineId } : {}),
          ...(remote.machineName ? { machineName: remote.machineName } : {}),
        };
      }

      const macVerified = await e2eeRemotePairing.verifyRemoteMachineClaimMacV1(
        {
          claimSecret: pending.claimSecret,
          pairingSessionId: pending.pairingSessionId,
          genesisHash: pending.genesisHash,
          material: remote.material,
          claimMac: remote.claimMac,
        },
      );

      if (macVerified !== true) {
        return {
          offerId,
          status: 'mac_verification_failed',
          autoApproved: false,
          ...(remote.machineId ? { machineId: remote.machineId } : {}),
          ...(remote.machineName ? { machineName: remote.machineName } : {}),
        };
      }

      // 1. Validate machine's possessionEvidence, keyBundle, deviceId, and v2 credential binding.
      const machineMaterial = remote.material as {
        pairingSessionId: string;
        machineId: string;
        deviceId: string;
        credentialHash: string;
        possessionEvidenceHex: string;
        bindingSignature: string;
      };
      const evidenceBytes = hexToBytes(machineMaterial.possessionEvidenceHex);
      const bundleRes = e2eeProtocol.evidenceKeyBundle(evidenceBytes);
      if (bundleRes._tag !== 'Success') {
        throw new ContractError('e2ee_machine_evidence_invalid', false);
      }
      const machineBundle = bundleRes.success;
      const derivedMachineDeviceId = bytesToHex(
        e2eeProtocol.deviceIdOf(machineBundle),
      ).toLowerCase();
      if (derivedMachineDeviceId !== machineMaterial.deviceId.toLowerCase()) {
        throw new ContractError('e2ee_machine_device_id_mismatch', false);
      }
      const bindingVerified = await Effect.runPromise(
        upstream.e2eeDeviceSignature.verifyDeviceCredentialBindingV2(
          {
            genesis: hexToBytes(pending.genesisHash),
            pairingSessionId: hexToBytes(machineMaterial.pairingSessionId),
            deviceId: hexToBytes(machineMaterial.deviceId),
            credentialHash: hexToBytes(machineMaterial.credentialHash),
          },
          machineBundle.signingPublicKey,
          hexToBytes(machineMaterial.bindingSignature),
        ) as Effect.Effect<boolean, unknown, never>,
      );
      if (!bindingVerified) {
        throw new ContractError('e2ee_machine_binding_invalid', false);
      }

      // Bind approval to the authenticated claim the user saw. Never sign, refresh
      // the ledger or send keys from a poll, including after a lost reply.
      requireCurrentOffer();
      if (machineMaterial.pairingSessionId !== offerId) {
        throw new ContractError('e2ee_machine_offer_invalid', false);
      }
      const confirmationSummary = bytesToHex(
        sha256(new TextEncoder().encode(remote.claimMac)),
      );
      if (params.operation === 'poll') {
        return {
          offerId,
          status: 'claimed',
          machineId: machineMaterial.machineId,
          confirmationSummary,
          expiresAt: pending.expiresAt,
          autoApproved: false,
        };
      }
      if (
        params.operation !== 'approve' ||
        params.machineId !== machineMaterial.machineId ||
        params.confirmationSummary !== confirmationSummary
      ) {
        throw new ContractError('e2ee_machine_claim_changed', false);
      }

      // 2. Refresh verified ledger to latest head and verify machine possession evidence.
      const { material: freshMaterial } =
        await deps.session.refreshWorkspaceLedger(params.workspaceId);
      requireCurrentOffer();
      const freshLedgerView = freshMaterial.verifiedLedger as any;
      const ledgerState = freshLedgerView.inspectState();
      const ownDevice = ledgerState.devices.get(
        freshMaterial.deviceId.toLowerCase(),
      );
      if (!ownDevice || ownDevice.kind !== 'personal') {
        throw new ContractError('e2ee_approver_unauthorized', false);
      }
      const possessionDigest = e2eeProtocol.possessionDigestOf(evidenceBytes);
      const verifyEvidenceRes = e2eeProtocol.verifyDeviceEvidence(
        evidenceBytes,
        {
          genesis: freshLedgerView.genesis,
          targetMembershipId: ownDevice.membershipId,
          kind: 'machine',
          machineId: machineMaterial.machineId,
          keyBundle: machineBundle,
          possessionDigest,
        },
      );
      if (verifyEvidenceRes._tag !== 'Success') {
        throw new ContractError('e2ee_machine_evidence_invalid', false);
      }

      // 3. Admit machine on-chain (Tag 4 AdmitDevice kind:'machine') or authorizeExisting.
      // NEVER call `e2eeMachinePairing:complete` from iOS (Convex restricts it to machine devices!).
      const existingMachineDevice = ledgerState.devices.get(
        derivedMachineDeviceId,
      );
      if (
        existingMachineDevice &&
        existingMachineDevice.kind === 'machine' &&
        existingMachineDevice.machineId === machineMaterial.machineId &&
        existingMachineDevice.membershipId.equals(ownDevice.membershipId)
      ) {
        // Returns the session unchanged when it is already admitted.
        const authReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeMachinePairing:authorizeExisting',
          workspaceId: params.workspaceId,
          args: {
            workspaceId: params.workspaceId,
            credential: freshMaterial.deviceCredential ?? '',
            pairingSessionId: pending.pairingSessionId,
          },
        });
        if (!authReply.ok) {
          throw new ContractError(
            authReply.errorCode ?? 'e2ee_machine_authorize_failed',
            true,
          );
        }
      } else if (admitted) {
        // Only the verified ledger decides who receives a key.
        throw new ContractError('e2ee_machine_not_in_ledger', true);
      } else {
        await appendDueWriterPrefixes(deps.bridge, upstream, freshMaterial);
        requireCurrentOffer();
        const latestState = (
          freshMaterial.verifiedLedger as any
        ).inspectState();
        let previousDeviceId: any = null;
        for (const d of latestState.devices.values()) {
          if (
            d.kind === 'machine' &&
            d.machineId === machineMaterial.machineId
          ) {
            previousDeviceId = d.deviceId;
            break;
          }
        }
        const ownKeySet = e2eeProtocol.deriveDeviceKeySet(freshMaterial.seeds);
        const ownDeviceIdVal = e2eeProtocol.Bytes.deviceId(
          hexToBytes(freshMaterial.deviceId),
        );
        if (ownKeySet._tag !== 'Success' || ownDeviceIdVal._tag !== 'Success') {
          throw new ContractError('e2ee_signing_key_invalid', false);
        }
        const command = {
          _tag: 'AdmitDevice' as const,
          kind: 'machine' as const,
          machineId: machineMaterial.machineId,
          replaces: previousDeviceId,
          keyBundle: machineBundle,
          possessionDigest,
        };
        const preparedRes = e2eeProtocol.prepareLedgerCommand(
          freshMaterial.verifiedLedger,
          ownDeviceIdVal.success,
          command,
        );
        if (preparedRes._tag !== 'Success') {
          throw new ContractError(
            `e2ee_machine_admit_prepare_failed_${preparedRes.failure?.code ?? 'unknown'}`,
            false,
          );
        }
        requireCurrentOffer();
        const admitRecord: Uint8Array = await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: freshMaterial.seeds.signatureSeed,
                encryptionPublicKey:
                  ownKeySet.success.bundle.encryptionPublicKey,
                transportPublicKey: ownKeySet.success.bundle.transportPublicKey,
              });
              return yield* e2eeProtocol.signLedgerRecord(
                preparedRes.success,
                signer,
              );
            }),
          ) as Effect.Effect<Uint8Array, unknown, never>,
        );
        requireCurrentOffer();
        await appendLedgerRecord(
          deps.bridge,
          {
            workspaceId: params.workspaceId,
            requestId: `remote-device-${bytesToHex(randomBytes(16))}`,
            recordHex: bytesToHex(admitRecord),
            evidenceHex: machineMaterial.possessionEvidenceHex,
            credentialHash: machineMaterial.credentialHash,
            machinePairingSessionId: pending.pairingSessionId,
          },
          'e2ee_machine_append_failed',
        );
        requireCurrentOffer();
        // A machine's claim carries no name, so only the approval time is recorded; the
        // machine adds its own name once it is running.
        deps.notes?.remember(params.workspaceId, {
          deviceId: derivedMachineDeviceId,
          at: Date.now(),
        });
        const nextHead = e2eeProtocol.hashRecordBytes(admitRecord);
        const nextLength =
          Number((freshMaterial.verifiedLedger as any).length) + 1;
        const extended = e2eeProtocol.extendLedger(
          freshMaterial.verifiedLedger,
          [admitRecord],
          { head: nextHead, length: nextLength },
        );
        if (extended._tag !== 'Success') {
          throw new ContractError('e2ee_machine_extend_failed', false);
        }
        freshMaterial.verifiedLedger = extended.success;
        freshMaterial.ledgerPosition = nextLength - 1;
        freshMaterial.ledgerHead = bytesToHex(nextHead.toBytes());

        const epochKeysBase64: Record<string, string> = {};
        for (const [ep, bytes] of freshMaterial.epochKeys.entries()) {
          epochKeysBase64[String(ep)] = bytesToBase64(bytes);
        }
        const epochEnvelopesRecord: Record<
          string,
          { senderDeviceId: string; frameBase64: string }
        > = {};
        if (freshMaterial.epochEnvelopes) {
          for (const [ep, env] of freshMaterial.epochEnvelopes.entries()) {
            epochEnvelopesRecord[String(ep)] = {
              senderDeviceId: env.senderDeviceId,
              frameBase64: bytesToBase64(env.frame),
            };
          }
        }
        await sealCustodySlot(
          deps.bridge,
          freshMaterial.accountId,
          params.workspaceId,
          {
            v: 2,
            workspaceId: params.workspaceId,
            genesisHash: freshMaterial.genesisHash,
            deviceId: freshMaterial.deviceId,
            safetyNumber: freshMaterial.safetyNumber,
            ...(freshMaterial.deviceCredential
              ? { deviceCredential: freshMaterial.deviceCredential }
              : {}),
            epoch: freshMaterial.epoch,
            ledgerPosition: freshMaterial.ledgerPosition,
            ledgerHead: freshMaterial.ledgerHead,
            signatureSeedBase64: bytesToBase64(
              freshMaterial.seeds.signatureSeed,
            ),
            encryptionSeedBase64: bytesToBase64(
              freshMaterial.seeds.encryptionSeed,
            ),
            transportSeedBase64: bytesToBase64(
              freshMaterial.seeds.transportSeed,
            ),
            epochKeysBase64,
            ...(Object.keys(epochEnvelopesRecord).length > 0
              ? { epochEnvelopes: epochEnvelopesRecord }
              : {}),
          },
        );
      }

      // 4. Deliver current epoch key envelope to the newly admitted machine via e2eeMailbox:put.
      requireCurrentOffer();
      const envelope = await sealEpochEnvelopeForRecipient(upstream, {
        material: freshMaterial,
        recipientDeviceIdHex: derivedMachineDeviceId,
      });
      requireCurrentOffer();
      const mailboxReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeMailbox:put',
        workspaceId: params.workspaceId,
        args: {
          workspaceId: params.workspaceId,
          credential: freshMaterial.deviceCredential ?? '',
          id: envelope.id,
          frameHex: envelope.frameHex,
        },
      });
      if (!mailboxReply.ok) {
        // The offer stays, so the next approval sends the key again.
        throw new ContractError(
          mailboxReply.errorCode ?? 'e2ee_machine_mailbox_failed',
          true,
        );
      }
      wipeMachineOffer(offerId);

      return {
        offerId,
        status: 'approved',
        autoApproved: false,
        machineId: machineMaterial.machineId,
        ...(remote.machineName ? { machineName: remote.machineName } : {}),
      };
    },

    async e2eeAutoPair(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const isHex32 = (v?: string): v is string =>
        typeof v === 'string' && /^[0-9a-f]{32}$/.test(v);

      if (params.operation === 'announce') {
        if (!params.workspaceId || !params.genesisHash) {
          return { ok: false, errorCode: 'e2ee_auto_pair_invalid_input' };
        }
        const id = isHex32(params.id) ? params.id : bytesToHex(randomBytes(16));
        const expiresAt = Date.now() + 10 * 60 * 1000;
        const deviceName = (
          (await deps.notes?.requestLabel()) ||
          params.deviceName?.trim() ||
          'iOS Device'
        ).slice(0, 128);
        const context = {
          version: 1 as const,
          id,
          accountId,
          workspaceId: params.workspaceId,
          genesisHash: params.genesisHash.toLowerCase(),
          deviceName,
          expiresAt,
        };
        const reply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeAutomaticPairing:exchange',
          workspaceId: params.workspaceId,
          args: { id, context },
        });
        if (!reply.ok) {
          return {
            ok: false,
            errorCode: reply.errorCode ?? 'e2ee_auto_pair_failed',
          };
        }
        const stateVal = (reply.value as { state?: string } | undefined)?.state;
        const state =
          stateVal === 'approved' ||
          stateVal === 'declined' ||
          stateVal === 'cancelled'
            ? stateVal
            : 'pending';
        return { ok: true, id, state };
      }

      if (params.operation === 'poll') {
        if (!isHex32(params.id)) {
          return { ok: false, errorCode: 'e2ee_auto_pair_invalid_id' };
        }
        const reply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeAutomaticPairing:read',
          args: { id: params.id },
        });
        if (!reply.ok) {
          return {
            ok: false,
            errorCode: reply.errorCode ?? 'e2ee_auto_pair_failed',
          };
        }
        if (!reply.value || typeof reply.value !== 'object') {
          return {
            ok: false,
            id: params.id,
            errorCode: 'e2ee_auto_pair_not_found',
          };
        }
        const rec = reply.value as {
          context?: {
            id?: string;
            accountId?: string;
            workspaceId?: string;
            genesisHash?: string;
            deviceName?: string;
            expiresAt?: number;
          };
          state?: string;
        };
        if (rec.context?.accountId && rec.context.accountId !== accountId) {
          return {
            ok: false,
            id: params.id,
            errorCode: 'e2ee_auto_pair_account_mismatch',
          };
        }
        const state =
          rec.state === 'approved' ||
          rec.state === 'declined' ||
          rec.state === 'cancelled'
            ? rec.state
            : 'pending';
        return { ok: true, id: params.id, state };
      }

      if (params.operation === 'pending') {
        const reply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeAutomaticPairing:pending',
          args: {},
        });
        if (!reply.ok) {
          return {
            ok: false,
            errorCode: reply.errorCode ?? 'e2ee_auto_pair_failed',
          };
        }
        const now = Date.now();
        const rawList = Array.isArray(reply.value) ? reply.value : [];
        const expectedGenesis = params.workspaceId
          ? deps.session
              .getStatus(params.workspaceId)
              .genesisHash?.toLowerCase()
          : params.genesisHash?.toLowerCase();
        const records: Array<{
          id: string;
          workspaceId: string;
          genesisHash: string;
          deviceName: string;
          expiresAt: number;
          state: 'pending' | 'approved' | 'declined' | 'cancelled';
        }> = [];
        for (const item of rawList) {
          if (!item || typeof item !== 'object') continue;
          const rec = item as {
            context?: {
              version?: unknown;
              id?: unknown;
              accountId?: unknown;
              workspaceId?: unknown;
              genesisHash?: unknown;
              deviceName?: unknown;
              expiresAt?: unknown;
            };
            state?: unknown;
          };
          const c = rec.context;
          if (!c || c.version !== 1) continue;
          if (!isHex32(c.id as string | undefined)) continue;
          if (c.accountId !== accountId) continue;
          if (typeof c.workspaceId !== 'string' || !c.workspaceId) continue;
          if (typeof c.genesisHash !== 'string' || !c.genesisHash) continue;
          if (typeof c.expiresAt !== 'number' || c.expiresAt <= now) continue;
          if (rec.state !== 'pending') continue;
          if (params.workspaceId && c.workspaceId !== params.workspaceId) {
            continue;
          }
          if (
            expectedGenesis &&
            c.genesisHash.toLowerCase() !== expectedGenesis
          ) {
            continue;
          }
          records.push({
            id: c.id as string,
            workspaceId: c.workspaceId,
            genesisHash: c.genesisHash.toLowerCase(),
            // Unauthenticated relay text; the host shows "New device" until the code is verified.
            deviceName: '',
            expiresAt: c.expiresAt,
            state: 'pending',
          });
        }
        return { ok: true, records };
      }

      // operation === 'respond': strictly terminal-only exchange (never combines context + terminal).
      // Approval MUST go through the 28-char/QR cryptographic pairing flow (`e2eePairApprove` with `autoPairId`);
      // direct `e2eeAutoPair(operation: 'respond')` only permits `'declined'` or `'cancelled'`.
      if (params.terminal === 'approved') {
        return { ok: false, errorCode: 'e2ee_auto_pair_code_required' };
      }
      if (
        !isHex32(params.id) ||
        (params.terminal !== 'declined' && params.terminal !== 'cancelled')
      ) {
        return { ok: false, errorCode: 'e2ee_auto_pair_invalid_input' };
      }
      const reply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeAutomaticPairing:exchange',
        ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
        args: { id: params.id, terminal: params.terminal },
      });
      if (!reply.ok) {
        return {
          ok: false,
          errorCode: reply.errorCode ?? 'e2ee_auto_pair_failed',
        };
      }
      return { ok: true, id: params.id, state: params.terminal };
    },

    async e2eePairListPending() {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const reply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeAccountPairing:pending',
        args: {},
      });
      if (!reply.ok || !Array.isArray(reply.value)) {
        return { requests: [] };
      }
      const requests: {
        requestId: string;
        status: 'pending' | 'approved' | 'declined' | 'expired';
        deviceName: string;
        approximateLocation?: string;
        requestedAt: number;
        expiresAt: number;
      }[] = [];
      for (const raw of reply.value) {
        if (!raw || typeof raw !== 'object') continue;
        const row = raw as Record<string, unknown>;
        const requestId =
          typeof row.requestId === 'string' && row.requestId.length > 0
            ? row.requestId
            : '';
        if (!requestId) continue;
        const rawStatus = row.status;
        const status: 'pending' | 'approved' | 'declined' | 'expired' =
          rawStatus === 'approved' ||
          rawStatus === 'declined' ||
          rawStatus === 'expired'
            ? rawStatus
            : 'pending';
        // Unauthenticated relay text is never shown as a device name.
        const deviceName = '';
        const approximateLocation =
          typeof row.approximateLocation === 'string' &&
          row.approximateLocation.trim()
            ? row.approximateLocation.trim()
            : undefined;
        const requestedAt =
          typeof row.requestedAt === 'number' &&
          Number.isFinite(row.requestedAt) &&
          row.requestedAt >= 0
            ? Math.floor(row.requestedAt)
            : 0;
        const expiresAt =
          typeof row.expiresAt === 'number' &&
          Number.isFinite(row.expiresAt) &&
          row.expiresAt >= 0
            ? Math.floor(row.expiresAt)
            : 0;
        requests.push({
          requestId,
          status,
          deviceName,
          ...(approximateLocation ? { approximateLocation } : {}),
          requestedAt,
          expiresAt,
        });
      }
      return { requests };
    },
  } satisfies E2eeOnboardingController['handlers'];

  return {
    handlers: {
      ...handlers,
      e2eeMachineOffer: (params) =>
        retryLedgerConflict(() => handlers.e2eeMachineOffer(params)),
    },
    clearPendingSecrets,
    hasPendingMachineSecret: (offerId: string) =>
      Boolean(pendingMachineOffers.get(offerId)?.claimSecret),
  };
}
