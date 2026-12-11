import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  generateDeviceCredential,
  hashDeviceCredentialHex,
} from './e2ee-cloud-adapter.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  CUSTODY_SLOT_NAME,
  fetchAndVerifyWorkspaceLedger,
  openCustodySlot,
  sealCustodySlot,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

/** The device a restore is admitting, kept until it is saved as this phone's device. */
const RESTORE_SLOT_NAME = 'recovery_restore.sealed.v1';

type SealedDevice = NonNullable<Awaited<ReturnType<typeof openCustodySlot>>>;

export interface RestoreIdentity {
  readonly seeds: DeviceKeyTriad;
  readonly keySet: any;
  readonly credential: string;
  readonly credentialHash: string;
  /** Set when this phone's own saved device is restored, not a new one. */
  readonly installed?: SealedDevice;
}

interface RestoreScope {
  readonly bridge: E2eeHostBridge;
  readonly accountId: string;
  readonly workspaceId: string;
}

/** A slot that cannot be decrypted holds no usable keys. A Keychain that cannot be read
 * right now is different: that fails, so no second device is created beside the first. */
async function readSavedDevice(
  scope: RestoreScope,
  slot: string,
): Promise<SealedDevice | undefined> {
  try {
    return await openCustodySlot(
      scope.bridge,
      scope.accountId,
      scope.workspaceId,
      slot,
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
}

function openIdentity(
  upstream: UpstreamE2eeModule,
  saved: SealedDevice,
): Omit<RestoreIdentity, 'installed'> | undefined {
  if (!saved.deviceCredential) return undefined;
  try {
    const seeds: DeviceKeyTriad = {
      signatureSeed: base64ToBytes(saved.signatureSeedBase64),
      encryptionSeed: base64ToBytes(saved.encryptionSeedBase64),
      transportSeed: base64ToBytes(saved.transportSeedBase64),
    };
    assertDistinctDeviceSeeds(seeds);
    const derived = upstream.e2eeProtocol.deriveDeviceKeySet(seeds);
    if (
      derived._tag !== 'Success' ||
      bytesToHex(derived.success.deviceId) !== saved.deviceId.toLowerCase()
    ) {
      return undefined;
    }
    return {
      seeds,
      keySet: derived.success,
      credential: saved.deviceCredential,
      credentialHash: hashDeviceCredentialHex(saved.deviceCredential),
    };
  } catch {
    return undefined;
  }
}

/**
 * Chooses the device that a restore admits. Core saves the signed request before sending
 * it and accepts only the same device on a retry, so the keys and the credential must be
 * on disk first and be reused until the outcome is known:
 *
 * 1. the device of an unfinished restore, unless the ledger shows that it was removed;
 * 2. this phone's saved device, if the ledger still lists it;
 * 3. a new device. A request left by an older build names keys that were never saved.
 *    It can never be finished, so it is dropped.
 */
export async function prepareRestoreIdentity(
  scope: RestoreScope & {
    readonly upstream: UpstreamE2eeModule;
    readonly vaultId: string;
    readonly reference: {
      readonly genesis: string;
      readonly membershipId: string;
    };
    readonly local: {
      readonly delete: (key: string) => Effect.Effect<void, unknown>;
    };
  },
): Promise<RestoreIdentity> {
  const { upstream, reference } = scope;
  const genesis = reference.genesis.toLowerCase();
  const unfinished = await readSavedDevice(scope, RESTORE_SLOT_NAME);
  const installed = await readSavedDevice(scope, CUSTODY_SLOT_NAME);

  if (unfinished || installed) {
    const ledger = await fetchAndVerifyWorkspaceLedger(scope.bridge, upstream, {
      workspaceId: scope.workspaceId,
      expectedGenesisHash: genesis,
    });
    if (!ledger.ok) throw new ContractError(ledger.errorCode, true);
    const view = ledger.verifiedLedger;
    const standing = (saved: SealedDevice) => {
      const id = saved.deviceId.toLowerCase();
      const device = view.inspectState().devices.get(id);
      if (!device) return view.classifyDevice?.(id);
      return device.kind === 'personal' &&
        bytesToHex(device.membershipId.toBytes()) ===
          reference.membershipId.toLowerCase()
        ? 'active'
        : 'foreign';
    };
    const usable = (
      saved: SealedDevice | undefined,
      allowed: readonly string[],
    ) =>
      saved &&
      saved.genesisHash.toLowerCase() === genesis &&
      allowed.includes(standing(saved) ?? '')
        ? openIdentity(upstream, saved)
        : undefined;

    const pending = usable(unfinished, ['active', 'unknown']);
    if (pending) return pending;
    const own = usable(installed, ['active']);
    if (own) return { ...own, installed };
  }

  await Effect.runPromise(
    scope.local.delete(
      `vault-v1/${scope.vaultId}/workspace/${genesis}/${reference.membershipId.toLowerCase()}/restore`,
    ),
  );
  const seeds: DeviceKeyTriad = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  assertDistinctDeviceSeeds(seeds);
  const derived = upstream.e2eeProtocol.deriveDeviceKeySet(seeds);
  if (derived._tag !== 'Success') {
    throw new ContractError('e2ee_device_keys_invalid', false);
  }
  const { credentialBytes, credential, credentialHash } =
    generateDeviceCredential();
  credentialBytes.fill(0);
  await sealCustodySlot(
    scope.bridge,
    scope.accountId,
    scope.workspaceId,
    {
      v: 2,
      workspaceId: scope.workspaceId,
      genesisHash: genesis,
      deviceId: bytesToHex(derived.success.deviceId),
      safetyNumber: '',
      deviceCredential: credential,
      epoch: 0,
      ledgerHead: '',
      ledgerPosition: 0,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64: {},
    },
    RESTORE_SLOT_NAME,
  );
  return { seeds, keySet: derived.success, credential, credentialHash };
}

/** Call only once the device is saved in its own slot. A copy left behind is harmless:
 * it names that same device. */
export async function forgetRestoreIdentity(
  scope: RestoreScope,
): Promise<void> {
  try {
    await scope.bridge.custody({
      operation: 'deleteSlot',
      accountId: scope.accountId,
      workspaceId: scope.workspaceId,
      slot: RESTORE_SLOT_NAME,
    });
  } catch {
    // See above.
  }
}

const running = new WeakMap<E2eeHostBridge, Promise<unknown>>();

/** A restore that timed out in the UI can still be running when the user tries again.
 * The second waits, so that both use the same device. */
export function oneRestoreAtATime<T>(
  bridge: E2eeHostBridge,
  restore: () => Promise<T>,
): Promise<T> {
  const next = (running.get(bridge) ?? Promise.resolve()).then(
    restore,
    restore,
  );
  running.set(
    bridge,
    next.catch(() => undefined),
  );
  return next;
}
