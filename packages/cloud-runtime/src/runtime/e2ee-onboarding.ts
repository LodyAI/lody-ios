import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  generateDeviceCredential,
  makeWorkspaceSlug,
} from './e2ee-cloud-adapter.ts';
import {
  assertDistinctDeviceSeeds,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  sealCustodySlot,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
} from './e2ee-session.ts';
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
  },
  password?: string,
): Promise<{ recoveryBundleJson: string; recoveryFileName: string }> {
  const passphrase =
    password && password.trim().length > 0
      ? password.trim()
      : bytesToHex(randomBytes(16));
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
      epoch0Base64: bytesToBase64(metadata.epoch0),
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
  const safeSlug = metadata.workspaceName
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 32);
  const recoveryFileName = `lody-recovery-${safeSlug || metadata.workspaceId}.lodykey.json`;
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

interface PendingPairingState {
  readonly mode: 'requester' | 'approver';
  readonly pairingSessionId: string;
  readonly workspaceId?: string;
  readonly secret: Uint8Array;
  readonly seeds?: DeviceKeyTriad;
  readonly deviceIdHex?: string;
  deviceCredential?: string;
  readonly safetyNumber?: string;
  requestId?: string;
  requestDigest?: Uint8Array;
  readonly createdAtMs: number;
  readonly expiresAtMs: number;
}

interface PendingMachineOfferState {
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
}

export interface E2eeOnboardingController {
  readonly handlers: Pick<
    E2eeExtensionHandlers,
    | 'e2eeCreateWorkspace'
    | 'e2eePairStart'
    | 'e2eePairPoll'
    | 'e2eePairApprove'
    | 'e2eeMachineOffer'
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
  const pendingMachineOffers = new Map<string, PendingMachineOfferState>();

  function wipePairing(id: string) {
    const entry = pendingPairings.get(id);
    if (!entry) return;
    entry.secret.fill(0);
    entry.deviceCredential = '';
    if (entry.seeds) {
      entry.seeds.signatureSeed.fill(0);
      entry.seeds.encryptionSeed.fill(0);
      entry.seeds.transportSeed.fill(0);
    }
    pendingPairings.delete(id);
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
  }

  const handlers: E2eeOnboardingController['handlers'] = {
    async e2eeCreateWorkspace(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const seeds = generateDistinctDeviceSeeds();
      const epoch0 = randomBytes(32);
      const membershipIdBytes = randomBytes(16);
      const { credentialBytes, credential, credentialHash } =
        generateDeviceCredential();
      const userIdRes = e2eeProtocol.accountUserId(accountId);
      const membershipRes = e2eeProtocol.Bytes.membershipId(membershipIdBytes);
      const epochKeyRes = e2eeProtocol.Bytes.epochKey(epoch0);
      const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
      credentialBytes.fill(0);
      if (
        userIdRes._tag !== 'Success' ||
        membershipRes._tag !== 'Success' ||
        epochKeyRes._tag !== 'Success' ||
        keySetRes._tag !== 'Success'
      ) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        epoch0.fill(0);
        throw new ContractError('e2ee_key_generation_failed', false);
      }

      const { bundle, deviceId } = keySetRes.success;
      const deviceIdHex = bytesToHex(deviceId);
      const safetyNumber = formatSafetyNumber(deviceId);

      const { genesisHash, genesisRecordHex, verifiedLedger } =
        await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: seeds.signatureSeed,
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

      const requestId = bytesToHex(randomBytes(16));
      const trimmedName = params.name.trim();
      const slug = makeWorkspaceSlug(trimmedName, params.slug);

      // Register encrypted workspace with Convex using exact `@lody/cloud-api`
      // `E2eeWorkspaceCreateRequest` schema (never send seeds, credential, or epoch0!).
      const createReply = await deps.bridge.cloud({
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
      if (
        !createReply.ok ||
        !createReply.value ||
        typeof createReply.value !== 'object'
      ) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        epoch0.fill(0);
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

      // Generate upstream recovery package and encrypt it into a portable recovery file.
      const recoveryPkg = await Effect.runPromise(
        e2eeProtocol.generateRecoveryPackage({
          accountId,
          workspaceId,
          genesisHash,
        }) as Effect.Effect<any, unknown, never>,
      );
      let recoveryBundleJson: string;
      let recoveryFileName: string;
      try {
        const sealed = await sealRecoveryBundleJson(
          recoveryPkg,
          {
            workspaceId,
            workspaceName: trimmedName,
            genesisHash,
            epoch0,
          },
          params.recoveryPassword,
        );
        recoveryBundleJson = sealed.recoveryBundleJson;
        recoveryFileName = sealed.recoveryFileName;
      } finally {
        e2eeProtocol.wipeRecoveryPackage(recoveryPkg);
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
        recoveryBundleJson,
        recoveryFileName,
      };
    },

    async e2eePairStart(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const now = Date.now();
      const expiresAtMs = now + e2eeProtocol.PAIRING_REQUEST_MAX_LIFETIME_MS;

      if (params.mode === 'approver') {
        // M2: Phone (already unlocked) generates 28-char Crockford code + QR payload for a new device.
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

        // In M2 (approver-shows), the approver holds the secret locally and polls
        // `e2eeAccountPairing:read({ lookupId })` until the requester submits.
        // `e2eeAccountPairing:publish` is only called after the approver verifies & approves.
        pendingPairings.set(sessionIdHex, {
          mode: 'approver',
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

      // M1: Phone (new device) parses 28-char Crockford code / QR payload from Desktop/existing device.
      if (!params.pairingCode || !params.pairingCode.trim()) {
        throw new ContractError('e2ee_pairing_code_required', false);
      }
      const parsedRes = e2eeProtocol.parsePairingString(params.pairingCode);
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
      const seeds = generateDistinctDeviceSeeds();
      const { credentialBytes, credential, credentialHash } =
        generateDeviceCredential();
      credentialBytes.fill(0);
      const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
      if (keySetRes._tag !== 'Success') {
        e2eeProtocol.disposePairingKeys(pairingKeys);
        secret.fill(0);
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw new ContractError('e2ee_key_generation_failed', false);
      }
      const { deviceId } = keySetRes.success;
      const deviceIdHex = bytesToHex(deviceId);
      const safetyNumber = formatSafetyNumber(deviceId);

      const pinnedGenesisHex = params.workspaceId
        ? deps.session.pinnedGenesisHash(params.workspaceId)
        : undefined;
      const rowGenesisHex =
        pinnedGenesisHex && /^[0-9a-f]{64}$/i.test(pinnedGenesisHex)
          ? pinnedGenesisHex.toLowerCase()
          : bytesToHex(
              sha256(new TextEncoder().encode(params.workspaceId ?? 'account')),
            );
      const rowGenesis = hexToBytes(rowGenesisHex);
      const deviceName = params.deviceLabel?.trim() || 'iOS Device';
      const pairingRequest = {
        account: accountId,
        lookupId: pairingKeys.lookupId,
        direction: 'approver-shows' as const,
        deviceName,
        expiresAt: expiresAtMs,
        rows: [
          {
            genesis: rowGenesis,
            possessionEvidence: deviceId,
            credentialHash: hexToBytes(credentialHash),
          },
        ],
      };
      const reqBodyRes = e2eeProtocol.encodePairingRequest(pairingRequest);
      if (reqBodyRes._tag !== 'Success') {
        e2eeProtocol.disposePairingKeys(pairingKeys);
        secret.fill(0);
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw new ContractError('e2ee_pairing_request_encode_failed', false);
      }
      const requestBytes = reqBodyRes.success as Uint8Array;
      const tagRes = e2eeProtocol.pairingRequestTag(
        pairingKeys,
        pairingRequest,
      );
      e2eeProtocol.disposePairingKeys(pairingKeys);
      if (tagRes._tag !== 'Success') {
        secret.fill(0);
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw new ContractError('e2ee_pairing_tag_failed', false);
      }

      const workspaces: Array<{ workspaceId: string; genesisHash: string }> =
        params.workspaceId
          ? [{ workspaceId: params.workspaceId, genesisHash: rowGenesisHex }]
          : [];

      // Exact `@lody/cloud-api` `E2eeAccountPairingSubmitRequest` schema.
      const submitReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeAccountPairing:submit',
        ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
        args: {
          lookupId: sessionIdHex,
          requestHex: bytesToHex(requestBytes),
          requestTagHex: bytesToHex(tagRes.success as Uint8Array),
          direction: 'approver-shows',
          deviceName,
          expiresAt: expiresAtMs,
          workspaces,
        },
      });
      if (!submitReply.ok) {
        secret.fill(0);
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        throw new ContractError(
          submitReply.errorCode ?? 'e2ee_pairing_submit_failed',
          true,
        );
      }

      pendingPairings.set(sessionIdHex, {
        mode: 'requester',
        pairingSessionId: sessionIdHex,
        workspaceId: params.workspaceId,
        secret,
        seeds,
        deviceIdHex,
        deviceCredential: credential,
        safetyNumber,
        createdAtMs: now,
        expiresAtMs,
      });

      return {
        pairingSessionId: sessionIdHex,
        status: 'awaiting_approval',
        safetyNumber,
      };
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
        // Cryptographically authenticate the pairing request HMAC tag under the 28-char secret!
        const keysRes = e2eeProtocol.derivePairingKeys(pending.secret);
        if (keysRes._tag !== 'Success') {
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'error',
            errorCode: 'e2ee_pairing_keys_failed',
          };
        }
        const pairingKeys = keysRes.success;
        const reqBytes = hexToBytes(val.requestHex);
        const tagBytes = hexToBytes(val.requestTagHex);
        const decodedRes = e2eeProtocol.decodePairingRequest(reqBytes);
        if (decodedRes._tag !== 'Success') {
          e2eeProtocol.disposePairingKeys(pairingKeys);
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'rejected',
            errorCode: 'e2ee_pairing_request_invalid',
          };
        }
        const decoded = decodedRes.success as {
          deviceName?: string;
          expiresAt: number;
          rows?: Array<{ possessionEvidence?: Uint8Array }>;
        };
        const lifetimeRes = e2eeProtocol.checkPairingRequestLifetime(
          decoded,
          Date.now(),
        );
        const verifyRes = e2eeProtocol.verifyPairingRequestTag(
          pairingKeys,
          decoded,
          tagBytes,
        );
        e2eeProtocol.disposePairingKeys(pairingKeys);
        if (lifetimeRes._tag !== 'Success' || verifyRes._tag !== 'Success') {
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'rejected',
            errorCode:
              lifetimeRes._tag !== 'Success'
                ? 'e2ee_pairing_expired'
                : 'e2ee_pairing_tag_invalid',
          };
        }
        if (val.requestId) {
          pending.requestId = val.requestId;
        }
        pending.requestDigest = sha256(reqBytes);
        const firstEvidence = decoded.rows?.[0]?.possessionEvidence;
        const safetyNumber =
          firstEvidence instanceof Uint8Array && firstEvidence.byteLength === 32
            ? formatSafetyNumber(firstEvidence)
            : undefined;
        return {
          pairingSessionId: pending.pairingSessionId,
          status: 'request_received',
          ...(safetyNumber ? { safetyNumber } : {}),
          deviceLabel: decoded.deviceName ?? val.deviceName,
        };
      }

      // Requester mode (M1): poll `e2eeAccountPairing:claim({ lookupId })` for approval.
      const pollReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'query',
        path: 'e2eeAccountPairing:claim',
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
          status: 'awaiting_approval',
          safetyNumber: pending.safetyNumber,
        };
      }
      const val = pollReply.value as {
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
      };
      if (
        val.status === 'declined' ||
        val.status === 'rejected' ||
        val.status === 'cancelled' ||
        val.status === 'expired'
      ) {
        wipePairing(pending.pairingSessionId);
        return {
          pairingSessionId: pending.pairingSessionId,
          status: val.status === 'declined' ? 'rejected' : val.status,
        };
      }
      const firstApproval = val.approvals?.[0];
      if (!firstApproval?.approvalHex || !firstApproval.approvalTagHex) {
        return {
          pairingSessionId: pending.pairingSessionId,
          status: val.status ?? 'awaiting_approval',
          safetyNumber: pending.safetyNumber,
        };
      }

      // Authenticate approval HMAC tag under the 28-char secret before trusting checkpoint pins.
      const keysRes = e2eeProtocol.derivePairingKeys(pending.secret);
      if (keysRes._tag !== 'Success') {
        return {
          pairingSessionId: pending.pairingSessionId,
          status: 'error',
          errorCode: 'e2ee_pairing_keys_failed',
        };
      }
      const pairingKeys = keysRes.success;
      const approvalBytes = hexToBytes(firstApproval.approvalHex);
      const tagBytes = hexToBytes(firstApproval.approvalTagHex);
      const decodedApprovalRes =
        e2eeProtocol.decodePairingApproval(approvalBytes);
      if (decodedApprovalRes._tag !== 'Success') {
        e2eeProtocol.disposePairingKeys(pairingKeys);
        return {
          pairingSessionId: pending.pairingSessionId,
          status: 'rejected',
          errorCode: 'e2ee_pairing_approval_invalid',
        };
      }
      const verifyRes = e2eeProtocol.verifyPairingApprovalTag(
        pairingKeys,
        decodedApprovalRes.success,
        tagBytes,
      );
      e2eeProtocol.disposePairingKeys(pairingKeys);
      if (verifyRes._tag !== 'Success') {
        return {
          pairingSessionId: pending.pairingSessionId,
          status: 'rejected',
          errorCode: 'e2ee_pairing_approval_tag_invalid',
        };
      }

      const accountId = deps.getAccountId();
      const firstInvitation = firstApproval.invitations?.[0];
      const completedWorkspaceId =
        firstInvitation?.workspaceId ?? pending.workspaceId;
      const genesisHash = firstInvitation?.genesisHash;
      if (
        completedWorkspaceId &&
        genesisHash &&
        pending.seeds &&
        pending.deviceIdHex
      ) {
        const derived = e2eeProtocol.deriveDeviceKeySet(pending.seeds);
        if (
          derived._tag !== 'Success' ||
          bytesToHex(derived.success.deviceId) !== pending.deviceIdHex
        ) {
          wipePairing(pending.pairingSessionId);
          return {
            pairingSessionId: pending.pairingSessionId,
            status: 'rejected',
            errorCode: 'e2ee_device_identity_mismatch',
          };
        }
        await sealCustodySlot(deps.bridge, accountId, completedWorkspaceId, {
          v: 2,
          workspaceId: completedWorkspaceId,
          genesisHash,
          deviceId: pending.deviceIdHex,
          safetyNumber: pending.safetyNumber ?? '',
          ...(pending.deviceCredential
            ? { deviceCredential: pending.deviceCredential }
            : {}),
          epoch: 0,
          ledgerPosition: 0,
          ledgerHead: genesisHash,
          signatureSeedBase64: bytesToBase64(pending.seeds.signatureSeed),
          encryptionSeedBase64: bytesToBase64(pending.seeds.encryptionSeed),
          transportSeedBase64: bytesToBase64(pending.seeds.transportSeed),
          epochKeysBase64: {},
        });
        wipePairing(pending.pairingSessionId);
        // Trigger verified-ledger activation so session state tracks verifiedLedger / awaiting_keys cleanly.
        await deps.session
          .activateWorkspace(completedWorkspaceId, accountId, genesisHash)
          .catch(() => {});
      } else {
        wipePairing(pending.pairingSessionId);
      }

      return {
        pairingSessionId: pending.pairingSessionId,
        status: 'completed',
        safetyNumber: pending.safetyNumber,
        ...(completedWorkspaceId ? { completedWorkspaceId } : {}),
      };
    },

    async e2eePairApprove(params) {
      const pending = pendingPairings.get(params.pairingSessionId);
      if (!pending || pending.mode !== 'approver') {
        throw new ContractError('e2ee_pairing_session_missing', false);
      }
      if (!params.approve) {
        const declineRequestId = pending.requestId ?? pending.pairingSessionId;
        wipePairing(pending.pairingSessionId);
        await deps.bridge.cloud({
          transport: 'convex',
          kind: 'mutation',
          path: 'e2eeAccountPairing:decline',
          ...(pending.workspaceId ? { workspaceId: pending.workspaceId } : {}),
          args: { requestId: declineRequestId },
        });
        return { ok: true, status: 'rejected' };
      }

      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const keysRes = e2eeProtocol.derivePairingKeys(pending.secret);
      if (keysRes._tag !== 'Success') {
        throw new ContractError('e2ee_pairing_keys_failed', false);
      }
      const pairingKeys = keysRes.success;
      const workspaceId = params.workspaceId ?? pending.workspaceId;
      const material = workspaceId
        ? deps.session.requireUnlocked(workspaceId)
        : undefined;

      const pairingApproval = {
        requestDigest:
          pending.requestDigest ??
          sha256(new TextEncoder().encode(pending.pairingSessionId)),
        approverDeviceId: material
          ? hexToBytes(material.deviceId)
          : new Uint8Array(32),
        rows: [
          {
            genesis: material
              ? hexToBytes(material.genesisHash)
              : new Uint8Array(32),
            admissionRecordHash: material
              ? hexToBytes(material.ledgerHead)
              : new Uint8Array(32),
          },
        ],
      };
      const approvalBytesRes =
        e2eeProtocol.encodePairingApproval(pairingApproval);
      if (approvalBytesRes._tag !== 'Success') {
        e2eeProtocol.disposePairingKeys(pairingKeys);
        throw new ContractError('e2ee_pairing_approval_encode_failed', false);
      }
      const approvalBytes = approvalBytesRes.success as Uint8Array;
      const tagRes = e2eeProtocol.pairingApprovalTag(
        pairingKeys,
        pairingApproval,
      );
      e2eeProtocol.disposePairingKeys(pairingKeys);
      if (tagRes._tag !== 'Success') {
        throw new ContractError('e2ee_pairing_tag_failed', false);
      }

      const invitations =
        workspaceId && material
          ? [
              {
                workspaceId,
                credential: material.deviceCredential ?? '',
                genesisHash: material.genesisHash,
              },
            ]
          : [];

      // Exact `@lody/cloud-api` `E2eeAccountPairingRequests['publish']` schema.
      const approveReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeAccountPairing:publish',
        ...(workspaceId ? { workspaceId } : {}),
        args: {
          lookupId: pending.pairingSessionId,
          approvalHex: bytesToHex(approvalBytes),
          approvalTagHex: bytesToHex(tagRes.success as Uint8Array),
          invitations,
        },
      });
      wipePairing(pending.pairingSessionId);
      if (!approveReply.ok) {
        throw new ContractError(
          approveReply.errorCode ?? 'e2ee_pairing_approve_failed',
          true,
        );
      }
      return { ok: true, status: 'approved' };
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
        const checkpointPosition =
          Math.floor(material.ledgerPosition / 129) * 129;
        const checkpointHash =
          checkpointPosition === 0 ? material.genesisHash : material.ledgerHead;
        const deploymentUrl =
          e2eeRemotePairing.normalizeHttpsOrigin(
            deps.getDeploymentUrl?.() ?? 'https://lody.ai',
          ) ?? 'https://lody.ai';
        const ingressUrl =
          e2eeRemotePairing.normalizeHttpsOrigin(
            deps.getIngressUrl?.() ?? 'https://lody.ai',
          ) ?? 'https://lody.ai';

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
                  deploymentUrl: `${deploymentUrl}/`,
                  ingressUrl: `${ingressUrl}/`,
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
          claimSecret,
          status: 'pending',
        };
      }

      // operation === 'poll'
      const offerId = params.offerId;
      if (!offerId) {
        throw new ContractError('e2ee_machine_offer_id_required', false);
      }
      const pending = pendingMachineOffers.get(offerId);
      if (!pending || !pending.claimSecret) {
        // Memory secret was lost (e.g. page closed/re-entered): refuse auto-approval fail-closed!
        return {
          offerId,
          status: 'claim_secret_lost',
          autoApproved: false,
        };
      }

      const material = deps.session.requireUnlocked(params.workspaceId);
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
      if (remote.status !== 'claimed' || !remote.material) {
        if (
          remote.status === 'expired' ||
          remote.status === 'cancelled' ||
          remote.status === 'conflict'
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

      // Only after macVerified === true do we auto-approve via exact `@lody/cloud-api`
      // `e2eeMachinePairing:complete` schema (`{ workspaceId, credential, pairingSessionId, includeBootstrap }`).
      const approveReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'mutation',
        path: 'e2eeMachinePairing:complete',
        workspaceId: params.workspaceId,
        args: {
          workspaceId: params.workspaceId,
          credential: material.deviceCredential ?? '',
          pairingSessionId: pending.pairingSessionId,
          includeBootstrap: true,
        },
      });
      wipeMachineOffer(offerId);
      if (!approveReply.ok) {
        throw new ContractError(
          approveReply.errorCode ?? 'e2ee_machine_approve_failed',
          true,
        );
      }

      return {
        offerId,
        status: 'approved',
        autoApproved: true,
        ...((remote.material.machineId ?? remote.machineId)
          ? { machineId: remote.material.machineId ?? remote.machineId }
          : {}),
        ...(remote.machineName ? { machineName: remote.machineName } : {}),
      };
    },
  };

  return {
    handlers,
    clearPendingSecrets,
    hasPendingMachineSecret: (offerId: string) =>
      Boolean(pendingMachineOffers.get(offerId)?.claimSecret),
  };
}
