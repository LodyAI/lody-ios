import type { runtimeCalls } from '../../contract/methods.ts';
import { ContractError } from '../channel.ts';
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
  e2eeManageAction?: HandlerOf<'e2eeManageAction'>;
  e2eeRecovery?: HandlerOf<'e2eeRecovery'>;
  e2eeReplaceCheckpoint?: HandlerOf<'e2eeReplaceCheckpoint'>;
}

function failClosed(): never {
  throw new ContractError(
    'e2ee_not_implemented',
    false,
    'E2EE operation is not enabled in this build yet',
  );
}

/**
 * Registers all E2EE 0.21 runtime calls. `e2eeStatus` returns the live
 * per-workspace security state from `ctx.e2ee`; workflow commands delegate to
 * registered extension handlers or fail closed.
 */
export function registerE2ee(
  ctx: RuntimeContext,
  extensions: E2eeExtensionHandlers = {},
) {
  const { channel } = ctx;
  channel.handle('e2eeStatus', async ({ workspaceId }) => {
    if (ctx.e2ee) return ctx.e2ee.getStatus(workspaceId);
    return { workspaceId, state: 'plaintext' as const };
  });
  channel.handle('e2eeCreateWorkspace', async (params) =>
    extensions.e2eeCreateWorkspace
      ? extensions.e2eeCreateWorkspace(params)
      : failClosed(),
  );
  channel.handle('e2eePairStart', async (params) =>
    extensions.e2eePairStart ? extensions.e2eePairStart(params) : failClosed(),
  );
  channel.handle('e2eePairPoll', async (params) =>
    extensions.e2eePairPoll ? extensions.e2eePairPoll(params) : failClosed(),
  );
  channel.handle('e2eePairApprove', async (params) =>
    extensions.e2eePairApprove
      ? extensions.e2eePairApprove(params)
      : failClosed(),
  );
  channel.handle('e2eeMachineOffer', async (params) =>
    extensions.e2eeMachineOffer
      ? extensions.e2eeMachineOffer(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteCreate', async (params) =>
    extensions.e2eeInviteCreate
      ? extensions.e2eeInviteCreate(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteJoin', async (params) =>
    extensions.e2eeInviteJoin
      ? extensions.e2eeInviteJoin(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteListPending', async (params) =>
    extensions.e2eeInviteListPending
      ? extensions.e2eeInviteListPending(params)
      : failClosed(),
  );
  channel.handle('e2eeInviteDecide', async (params) =>
    extensions.e2eeInviteDecide
      ? extensions.e2eeInviteDecide(params)
      : failClosed(),
  );
  channel.handle('e2eeManageList', async (params) =>
    extensions.e2eeManageList
      ? extensions.e2eeManageList(params)
      : failClosed(),
  );
  channel.handle('e2eeManageAction', async (params) =>
    extensions.e2eeManageAction
      ? extensions.e2eeManageAction(params)
      : failClosed(),
  );
  channel.handle('e2eeRecovery', async (params) =>
    extensions.e2eeRecovery ? extensions.e2eeRecovery(params) : failClosed(),
  );
  channel.handle('e2eeReplaceCheckpoint', async (params) =>
    extensions.e2eeReplaceCheckpoint
      ? extensions.e2eeReplaceCheckpoint(params)
      : failClosed(),
  );
}
