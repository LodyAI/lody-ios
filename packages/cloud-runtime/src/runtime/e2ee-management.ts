import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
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
  epoch0Base64?: string;
  epochKeysBase64?: Record<string, string>;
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
  const passphrase = password.trim();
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
  const passphrase = password.trim();
  if (!passphrase) {
    throw new ContractError('e2ee_recovery_password_required', false);
  }
  const salt = new Uint8Array(base64ToBytes(envelope.kdf.saltBase64));
  const iv = new Uint8Array(base64ToBytes(envelope.cipher.ivBase64));
  const ciphertext = new Uint8Array(
    base64ToBytes(envelope.cipher.ciphertextBase64),
  );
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
  let decrypted: Uint8Array;
  try {
    decrypted = new Uint8Array(
      await crypto.subtle.decrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: recoveryBundleAad(
            envelope.workspaceId,
            envelope.genesisHash,
            envelope.deviceId,
          ),
        },
        unwrapKey,
        ciphertext,
      ),
    );
  } catch {
    throw new ContractError('e2ee_recovery_decrypt_failed', false);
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

function mapMemberRole(rawRole: unknown): 'owner' | 'admin' | 'member' {
  if (rawRole === 'owner') return 'owner';
  if (rawRole === 'admin') return 'admin';
  return 'member';
}

export interface E2eeManagementDeps {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly getAccountId: () => string;
}

export interface E2eeManagementController {
  readonly handlers: Pick<
    E2eeExtensionHandlers,
    'e2eeManageList' | 'e2eeManageAction' | 'e2eeRecovery'
  >;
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
          role: 'owner' | 'admin' | 'member';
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

      const devices: Array<{
        deviceId: string;
        accountId: string;
        label: string;
        kind: 'desktop' | 'mobile' | 'machine' | 'web' | 'unknown';
        isCurrent: boolean;
        revoked: boolean;
        safetyNumber: string;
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
          const label = d.machineId
            ? d.machineId
            : isCurrent
              ? 'This Device'
              : `Device ${deviceIdHex.slice(0, 8)}`;
          devices.push({
            deviceId: deviceIdHex,
            accountId: member?.membershipId ?? (midHex || accountId),
            label,
            kind: mapDeviceKind(d.kind),
            isCurrent,
            revoked: false,
            safetyNumber,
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

      return {
        workspaceId,
        genesisHash: material.genesisHash,
        epoch: Number(inspected?.epoch?.number ?? material.epoch),
        ownDeviceId: material.deviceId,
        safetyNumber: material.safetyNumber,
        devices,
        members,
      };
    },

    async e2eeManageAction({ workspaceId, action, targetId }) {
      const material = deps.session.requireUnlocked(workspaceId);
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      assertDistinctDeviceSeeds(material.seeds);

      const currentEpoch = material.epoch;
      const nextEpoch = currentEpoch + 1;
      const nextEpochKeyBytes = randomBytes(32);

      const genesisRes = e2eeProtocol.Bytes.genesisHash(
        hexToBytes(material.genesisHash),
      );
      const nextEpochKeyRes = e2eeProtocol.Bytes.epochKey(nextEpochKeyBytes);
      const keySetRes = e2eeProtocol.deriveDeviceKeySet(material.seeds);
      if (
        genesisRes._tag !== 'Success' ||
        nextEpochKeyRes._tag !== 'Success' ||
        keySetRes._tag !== 'Success'
      ) {
        nextEpochKeyBytes.fill(0);
        throw new ContractError('e2ee_manage_key_error', false);
      }

      const { bundle, deviceId } = keySetRes.success;
      const ownDeviceHex = bytesToHex(deviceId);
      if (ownDeviceHex !== material.deviceId.toLowerCase()) {
        nextEpochKeyBytes.fill(0);
        throw new ContractError('e2ee_device_identity_mismatch', false);
      }

      const commitmentRes = e2eeProtocol.commitEpochKey(
        genesisRes.success,
        nextEpoch,
        nextEpochKeyRes.success,
      );
      if (commitmentRes._tag !== 'Success') {
        nextEpochKeyBytes.fill(0);
        throw new ContractError('e2ee_epoch_commit_failed', false);
      }

      // Seal the 72-byte history packet chaining currentEpoch -> nextEpoch.
      const prevEpochKey = await Effect.runPromise(
        readFreshEpochKey(upstream, material, currentEpoch),
      );
      const historyPacketRes = e2eeProtocol.sealHistoryPacket({
        genesis: genesisRes.success,
        epoch: nextEpoch,
        currentKey: nextEpochKeyRes.success,
        previousKey: prevEpochKey,
      });
      if (historyPacketRes._tag !== 'Success') {
        nextEpochKeyBytes.fill(0);
        throw new ContractError('e2ee_history_packet_failed', false);
      }

      // Build canonical CBOR operation:
      // - Tag 12 (revokeDeviceAndPublishEpoch) for atomic device revocation + rotation
      // - Tag 8 (removeMemberAndPublishEpoch) for atomic member removal + rotation
      // - Tag 7 (publishEpoch) for manual epoch rotation
      let operationCbor: unknown[];
      if (action === 'revoke_device') {
        if (!targetId || !/^[0-9a-f]{64}$/i.test(targetId)) {
          nextEpochKeyBytes.fill(0);
          throw new ContractError('e2ee_invalid_target_device', false);
        }
        operationCbor = [
          12,
          hexToBytes(targetId),
          nextEpoch,
          commitmentRes.success.toBytes(),
          historyPacketRes.success,
        ];
      } else if (action === 'revoke_member') {
        if (!targetId || !/^[0-9a-f]{32}$/i.test(targetId)) {
          nextEpochKeyBytes.fill(0);
          throw new ContractError('e2ee_invalid_target_member', false);
        }
        operationCbor = [
          8,
          hexToBytes(targetId),
          nextEpoch,
          commitmentRes.success.toBytes(),
          historyPacketRes.success,
        ];
      } else {
        operationCbor = [
          7,
          nextEpoch,
          commitmentRes.success.toBytes(),
          historyPacketRes.success,
        ];
      }

      const { signedRecord, nextHeadHex, nextLedger, prefixRecords } =
        await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: material.seeds.signatureSeed,
                encryptionPublicKey: bundle.encryptionPublicKey,
                transportPublicKey: bundle.transportPublicKey,
              });
              let workingLedger = material.verifiedLedger;
              let workingHead = material.ledgerHead;
              let workingLength = material.ledgerPosition + 1;
              const appendedPrefixes: Array<{
                expectedHeadHash: string;
                recordHex: string;
              }> = [];

              // Append due writer prefix (position-1 capabilities or periodic checkpoint) before ordinary op.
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
                appendedPrefixes.push({
                  expectedHeadHash: workingHead,
                  recordHex: bytesToHex(prefixRecord),
                });
                workingHead = bytesToHex(prefixHash.toBytes());
                workingLength += 1;
              }

              const previousHashBytes = hexToBytes(workingHead);
              const bodyEncodedRes = e2eeProtocol.encodeCbor([
                previousHashBytes,
                deviceId,
                operationCbor,
              ]);
              if (bodyEncodedRes._tag !== 'Success') {
                return yield* Effect.fail(
                  new ContractError('e2ee_record_encode_failed', false),
                );
              }
              const preparedRes = e2eeProtocol.prepareLedgerRecord(
                workingLedger,
                bodyEncodedRes.success,
              );
              if (preparedRes._tag !== 'Success') {
                return yield* Effect.fail(
                  new ContractError(
                    `e2ee_record_prepare_failed_${preparedRes.failure?.code ?? 'unknown'}`,
                    false,
                  ),
                );
              }
              const record = yield* e2eeProtocol.signLedgerRecord(
                preparedRes.success,
                signer,
              );
              const recordHash = e2eeProtocol.hashRecordBytes(record);
              const extended = yield* Effect.fromResult(
                e2eeProtocol.extendLedger(workingLedger, [record], {
                  head: recordHash,
                  length: workingLength + 1,
                }),
              );
              return {
                signedRecord: record,
                nextHeadHex: bytesToHex(recordHash.toBytes()),
                nextLedger: extended,
                prefixRecords: appendedPrefixes,
                expectedOpHead: workingHead,
              };
            }),
          ) as Effect.Effect<
            {
              signedRecord: Uint8Array;
              nextHeadHex: string;
              nextLedger: unknown;
              prefixRecords: Array<{
                expectedHeadHash: string;
                recordHex: string;
              }>;
              expectedOpHead: string;
            },
            unknown,
            never
          >,
        );

      // Submit any due writer prefix records + the signed operation record via exact
      // `@lody/cloud-api` `action e2eeWorkspaces:appendRecord` (`{ workspaceId, requestId, recordHex }`).
      for (const prefix of prefixRecords) {
        const prefixReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'action',
          path: 'e2eeWorkspaces:appendRecord',
          workspaceId,
          args: {
            workspaceId,
            requestId: bytesToHex(randomBytes(16)),
            recordHex: prefix.recordHex,
          },
        });
        if (!prefixReply.ok) {
          nextEpochKeyBytes.fill(0);
          throw new ContractError(
            prefixReply.errorCode ?? 'e2ee_append_record_failed',
            true,
          );
        }
      }
      const appendReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeWorkspaces:appendRecord',
        workspaceId,
        args: {
          workspaceId,
          requestId: bytesToHex(randomBytes(16)),
          recordHex: bytesToHex(signedRecord),
        },
      });
      if (!appendReply.ok) {
        nextEpochKeyBytes.fill(0);
        throw new ContractError(
          appendReply.errorCode ?? 'e2ee_append_record_failed',
          true,
        );
      }

      // Advance local verified state & persist KEK-sealed custody slot with new epoch key.
      material.verifiedLedger = nextLedger;
      material.epoch = nextEpoch;
      material.ledgerPosition += 1 + prefixRecords.length;
      material.ledgerHead = nextHeadHex;
      material.epochKeys.set(nextEpoch, nextEpochKeyBytes);

      const epochKeysBase64: Record<string, string> = {};
      for (const [ep, bytes] of material.epochKeys.entries()) {
        epochKeysBase64[String(ep)] = bytesToBase64(bytes);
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
      });

      deps.session.installUnlockedMaterial(material);

      const status =
        action === 'revoke_device'
          ? 'device_revoked_and_rotated'
          : action === 'revoke_member'
            ? 'member_removed_and_rotated'
            : 'epoch_rotated';
      return { ok: true, epoch: nextEpoch, status };
    },

    async e2eeRecovery(params) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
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
              epochKeysBase64,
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

      // operation === 'restore': fetch signed ledger history using exact
      // `@lody/cloud-api` `E2eeWorkspaceHistoryRequest` (`fromIndex`, `limit`),
      // verify with upstream verifyLedger, validate derived deviceId, seal KEK custody, and unlock!
      const historyReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeWorkspaces:history',
        workspaceId: payload.workspaceId,
        args: { workspaceId: payload.workspaceId, fromIndex: 0, limit: 129 },
      });
      if (
        !historyReply.ok ||
        !historyReply.value ||
        typeof historyReply.value !== 'object'
      ) {
        return {
          ok: false,
          errorCode: historyReply.errorCode ?? 'e2ee_ledger_unavailable',
        };
      }
      const page = historyReply.value as {
        genesisHash?: string;
        checkpoint?: { headHash: string; length: number };
        recordsHex?: string[];
      };
      if (
        !page.genesisHash ||
        page.genesisHash !== payload.genesisHash ||
        !page.checkpoint?.headHash ||
        !Array.isArray(page.recordsHex) ||
        page.recordsHex.length === 0
      ) {
        return { ok: false, errorCode: 'e2ee_recovery_genesis_mismatch' };
      }
      const anchorRes = e2eeProtocol.Bytes.genesisHash(
        hexToBytes(page.genesisHash),
      );
      const headRes = e2eeProtocol.Bytes.recordHash(
        hexToBytes(page.checkpoint.headHash),
      );
      if (anchorRes._tag !== 'Success' || headRes._tag !== 'Success') {
        return { ok: false, errorCode: 'e2ee_ledger_anchor_invalid' };
      }
      const verifyRes = e2eeProtocol.verifyLedger({
        anchor: anchorRes.success,
        records: page.recordsHex.map((h) => hexToBytes(h)),
        checkpoint: { head: headRes.success, length: page.checkpoint.length },
      });
      if (verifyRes._tag !== 'Success') {
        return { ok: false, errorCode: 'e2ee_ledger_verification_failed' };
      }
      const verifiedLedger = verifyRes.success;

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

      const currentEpoch = Number(
        verifiedLedger.inspectState?.()?.epoch?.number ?? 0,
      );
      if (!epochKeys.has(currentEpoch)) {
        seeds.signatureSeed.fill(0);
        seeds.encryptionSeed.fill(0);
        seeds.transportSeed.fill(0);
        for (const k of epochKeys.values()) k.fill(0);
        return { ok: false, errorCode: 'e2ee_recovery_missing_epoch_key' };
      }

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
        epoch: currentEpoch,
        ledgerPosition: page.checkpoint.length - 1,
        ledgerHead: page.checkpoint.headHash,
        signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
        encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
        transportSeedBase64: bytesToBase64(seeds.transportSeed),
        epochKeysBase64,
      });

      deps.session.installUnlockedMaterial({
        workspaceId: payload.workspaceId,
        accountId,
        genesisHash: payload.genesisHash,
        deviceId: restoredDeviceId,
        safetyNumber,
        epoch: currentEpoch,
        ledgerPosition: page.checkpoint.length - 1,
        ledgerHead: page.checkpoint.headHash,
        seeds,
        verifiedLedger,
        epochKeys,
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
