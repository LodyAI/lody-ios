import { ContractError } from '../channel.ts';
import type { RuntimeContext } from './context.ts';

function failClosed(): never {
  throw new ContractError(
    'e2ee_not_implemented',
    false,
    'E2EE runtime is not enabled yet',
  );
}

/**
 * Registers fail-closed stubs for all E2EE 0.21 runtime calls so host↔runtime
 * handshake method verification succeeds on plaintext workspaces before PR-2
 * wires the encrypted data plane.
 */
export function registerE2ee(ctx: RuntimeContext) {
  const { channel } = ctx;
  channel.handle('e2eeStatus', async () => failClosed());
  channel.handle('e2eeCreateWorkspace', async () => failClosed());
  channel.handle('e2eePairStart', async () => failClosed());
  channel.handle('e2eePairPoll', async () => failClosed());
  channel.handle('e2eePairApprove', async () => failClosed());
  channel.handle('e2eeMachineOffer', async () => failClosed());
  channel.handle('e2eeInviteCreate', async () => failClosed());
  channel.handle('e2eeInviteJoin', async () => failClosed());
  channel.handle('e2eeInviteListPending', async () => failClosed());
  channel.handle('e2eeInviteDecide', async () => failClosed());
  channel.handle('e2eeManageList', async () => failClosed());
  channel.handle('e2eeManageAction', async () => failClosed());
  channel.handle('e2eeRecovery', async () => failClosed());
  channel.handle('e2eeReplaceCheckpoint', async () => failClosed());
}
