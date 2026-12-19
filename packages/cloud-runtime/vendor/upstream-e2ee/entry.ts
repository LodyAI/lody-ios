// Browser-safe E2EE 0.21 entry point bundled by `scripts/build-upstream-e2ee.mjs`.
// PQ WASM modules (ML-DSA-65 + X-Wing) remain lazily initialized inside `@lody/e2ee-core`
// and are never instantiated on plaintext workspaces.
export * as e2eeCore from '@lody/e2ee-core';
export * as e2eeProtocol from '@lody/e2ee-core/protocol';
export * as e2eeServices from '@lody/e2ee-core/services';
export * as e2eeHost from '@lody/e2ee-core/host';
export * as e2eeBrowserCrypto from '@lody/e2ee-core/adapters/browser-crypto';
export * as e2eeBrowserCustody from '@lody/e2ee-core/adapters/browser-custody';
export * as e2eeIndexedDb from '@lody/e2ee-core/adapters/indexeddb';
export * as e2eeLoroStreams from '@lody/e2ee-core/adapters/loro-streams';
export * as e2eeClient from '@lody/e2ee-client';
export * as e2eeAccountPairing from '@lody/e2ee-client/account-pairing';
export * as e2eeAccountPairingBrowser from '@lody/e2ee-client/account-pairing/browser';
export * as e2eeAccountRequester from '@lody/e2ee-client/account-requester';
export * as e2eeMember from '@lody/e2ee-client/member';
export * as e2eeRemoteMachine from '@lody/e2ee-client/remote-machine';
export * as e2eeCheckpointJoin from '@lody/e2ee-client/checkpoint-join';
export * as e2eeRecoveryRestore from '@lody/e2ee-client/recovery-restore';
export * as e2eeRecoveryPassword from '@lody/e2ee-client/recovery-password';
export * as e2eeVaultReplacement from '@lody/e2ee-client/vault-replacement';
export * as e2eePasskeyUnlock from '@lody/e2ee-client/passkey-unlock';
export * as e2eePasskeyPlatform from '@lody/platform/e2ee-passkey';
export * as clientE2ee from '@lody/client-e2ee';
export * as clientE2eeNetwork from '@lody/client-e2ee/network';
export * as clientE2eeRecovery from '@lody/client-e2ee/recovery';
export * as clientE2eeRecoveryWorkspaces from '@lody/client-e2ee/recovery-workspaces';
export * as e2eeRpcClient from '@lody/loro-streams-rpc/e2ee-client';
export * as e2eeRpcResource from './packages/loro-streams-rpc/src/e2ee-resource.ts';
export * as e2eeRpcWire from './packages/loro-streams-rpc/src/e2ee-wire.ts';
export * as e2eeRpcShared from '@lody/shared/e2ee-rpc';
export * as scheduleRegistry from './packages/shared/src/schedule-registry.ts';
export * as encryptedAttachment from './packages/shared/src/encrypted-attachment.ts';
export * as e2eeExecutionIntent from './packages/shared/src/e2ee-execution-intent.ts';
export * as e2eeRemotePairing from './packages/shared/src/e2ee-remote-pairing.ts';
export * as e2eeDeviceNotes from './packages/shared/src/e2ee-device-notes.ts';
export * as e2eeDeviceSignature from './packages/shared/src/e2ee-device-signature.ts';
import { clientCustodyAad } from './packages/e2ee-core/src/adapters/browser-custody/custody.ts';
import { installedEpochKeyHeader } from './packages/e2ee-core/src/internal/keys/installed-keys.ts';
import { rotationCandidateBindingPrefix } from './packages/e2ee-core/src/internal/keys/publisher.ts';
export { getFunctionName, ConvexError } from './convex-shim.ts';
export const e2eeInternal = {
  clientCustodyAad,
  installedEpochKeyHeader,
  rotationCandidateBindingPrefix,
};
