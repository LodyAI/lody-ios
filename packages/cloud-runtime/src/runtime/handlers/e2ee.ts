import type { runtimeCalls } from '../../contract/methods.ts';
import { ContractError } from '../channel.ts';
import { createRuntimeMemberHandlers } from '../e2ee-members.ts';
import type { RuntimeContext } from './context.ts';
import type { z } from 'zod/v4';

type HandlerOf<K extends keyof typeof runtimeCalls> = (
  params: z.output<(typeof runtimeCalls)[K]['params']>,
) => Promise<z.input<(typeof runtimeCalls)[K]['result']>>;

/**
 * Modular extension points populated by PR-4 (onboarding/pairing), PR-5
 * (member invitations/approvals/checkpoint replacement), and PR-6
 * (management/recovery). Unregistered commands fail closed.
 */
export interface E2eeExtensionHandlers {
  e2eeCreateWorkspace?: HandlerOf<'e2eeCreateWorkspace'>;
  e2eePairStart?: HandlerOf<'e2eePairStart'>;
  e2eePairPoll?: HandlerOf<'e2eePairPoll'>;
  e2eePairApprove?: HandlerOf<'e2eePairApprove'>;
  e2eeMachineOffer?: HandlerOf<'e2eeMachineOffer'>;
  e2eeInviteCreate?: HandlerOf<'e2eeInviteCreate'>;
  e2eeInviteJoin?: HandlerOf<'e2eeInviteJoin'>;
  e2eeInviteListPending?: HandlerOf<'e2eeInviteListPending'>;
  e2eeInviteDecide?: HandlerOf<'e2eeInviteDecide'>;
  e2eeManageList?: HandlerOf<'e2eeManageList'>;
  e2eeLedgerHistory?: HandlerOf<'e2eeLedgerHistory'>;
  e2eeManageAction?: HandlerOf<'e2eeManageAction'>;
  e2eeRecovery?: HandlerOf<'e2eeRecovery'>;
  e2eeReplaceCheckpoint?: HandlerOf<'e2eeReplaceCheckpoint'>;
  e2eeMachineSharingList?: HandlerOf<'e2eeMachineSharingList'>;
  e2eeMachineSharingUpdate?: HandlerOf<'e2eeMachineSharingUpdate'>;
  e2eeAutoPair?: HandlerOf<'e2eeAutoPair'>;
  e2eeInviteRevoke?: HandlerOf<'e2eeInviteRevoke'>;
  e2eeMemberRetire?: HandlerOf<'e2eeMemberRetire'>;
  e2eePairListPending?: HandlerOf<'e2eePairListPending'>;
}

function failClosed(): never {
  throw new ContractError(
    'e2ee_not_implemented',
    false,
    'E2EE operation is not enabled in this build yet',
  );
}

/**
 * Registers all E2EE 0.21 runtime calls. `e2eeRefresh` retries a workspace that is
 * waiting or failed; `e2eeStatus` returns the live
 * per-workspace security state from `ctx.e2ee`; workflow commands delegate to
 * registered extension handlers or fail closed.
 */
export function registerE2ee(
  ctx: RuntimeContext,
  extensions: E2eeExtensionHandlers = {},
) {
  const { channel } = ctx;
  const members = createRuntimeMemberHandlers(ctx);
  const resolved: E2eeExtensionHandlers = {
    ...members,
    ...extensions,
  };
  channel.handle('startInviteAccount', ({ accountId }) => {
    if (!ctx.e2ee) return failClosed();
    if (ctx.state.workspace || ctx.state.userId) {
      throw new ContractError('account_changed');
    }
    ctx.e2ee.bindInviteAccount(accountId);
    ctx.state.userId = accountId;
    return {};
  });
  channel.handle('e2eeStatus', async ({ workspaceId }) => {
    if (ctx.e2ee) return ctx.e2ee.getStatus(workspaceId);
    return { workspaceId, state: 'plaintext' as const };
  });
  channel.handle('e2eeRefresh', async ({ workspaceId }) => {
    if (ctx.e2ee) return ctx.e2ee.refreshWorkspace(workspaceId);
    return { workspaceId, state: 'plaintext' as const };
  });
  channel.handle('e2eeCreateWorkspace', async (params) =>
    resolved.e2eeCreateWorkspace
      ? resolved.e2eeCreateWorkspace(params)
      : failClosed(),
  );
  channel.handle('e2eePairStart', async (params) =>
    resolved.e2eePairStart ? resolved.e2eePairStart(params) : failClosed(),
  );
  channel.handle('e2eePairPoll', async (params) =>
    resolved.e2eePairPoll ? resolved.e2eePairPoll(params) : failClosed(),
  );
  channel.handle('e2eePairApprove', async (params) =>
    resolved.e2eePairApprove ? resolved.e2eePairApprove(params) : failClosed(),
  );
  channel.handle('e2eeMachineOffer', async (params) =>
    resolved.e2eeMachineOffer
      ? resolved.e2eeMachineOffer(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteCreate', async (params) =>
    resolved.e2eeInviteCreate
      ? resolved.e2eeInviteCreate(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteJoin', async (params) =>
    resolved.e2eeInviteJoin ? resolved.e2eeInviteJoin(params) : failClosed(),
  );
  channel.handle('e2eeInviteListPending', async (params) =>
    resolved.e2eeInviteListPending
      ? resolved.e2eeInviteListPending(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteDecide', async (params) =>
    resolved.e2eeInviteDecide
      ? resolved.e2eeInviteDecide(params)
      : failClosed(),
  );
  channel.handle('e2eeManageList', async (params) =>
    resolved.e2eeManageList ? resolved.e2eeManageList(params) : failClosed(),
  );
  channel.handle('e2eeLedgerHistory', async (params) =>
    resolved.e2eeLedgerHistory
      ? resolved.e2eeLedgerHistory(params)
      : failClosed(),
  );
  channel.handle('e2eeManageAction', async (params) =>
    resolved.e2eeManageAction
      ? resolved.e2eeManageAction(params)
      : failClosed(),
  );
  channel.handle('e2eeRecovery', async (params) =>
    resolved.e2eeRecovery ? resolved.e2eeRecovery(params) : failClosed(),
  );
  channel.handle('e2eeReplaceCheckpoint', async (params) =>
    resolved.e2eeReplaceCheckpoint
      ? resolved.e2eeReplaceCheckpoint(params)
      : failClosed(),
  );
  channel.handle('e2eeMachineSharingList', async (params) =>
    resolved.e2eeMachineSharingList
      ? resolved.e2eeMachineSharingList(params)
      : failClosed(),
  );
  channel.handle('e2eeMachineSharingUpdate', async (params) =>
    resolved.e2eeMachineSharingUpdate
      ? resolved.e2eeMachineSharingUpdate(params)
      : failClosed(),
  );
  channel.handle('e2eeAutoPair', async (params) =>
    resolved.e2eeAutoPair ? resolved.e2eeAutoPair(params) : failClosed(),
  );
  channel.handle('e2eeInviteRevoke', async (params) =>
    resolved.e2eeInviteRevoke
      ? resolved.e2eeInviteRevoke(params)
      : failClosed(),
  );
  channel.handle('e2eeMemberRetire', async (params) =>
    resolved.e2eeMemberRetire
      ? resolved.e2eeMemberRetire(params)
      : failClosed(),
  );
  channel.handle('e2eePairListPending', async (params) =>
    resolved.e2eePairListPending
      ? resolved.e2eePairListPending(params)
      : failClosed(),
  );
}
