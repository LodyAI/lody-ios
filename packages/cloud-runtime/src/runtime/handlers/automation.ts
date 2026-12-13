import { sessionAutomationControl } from '../automation.ts';
import { machineRpc, sealedRpc } from '../machine-rpc';
import {
  machineCapabilityVersion,
  machineFor,
  waitCatchUp,
  type RuntimeContext,
} from './context.ts';

export function registerAutomation(ctx: RuntimeContext): void {
  const { channel, state } = ctx;

  channel.handle('sessionAutomation', async (args) => {
    if (args.workspaceId !== state.workspace) {
      return { ok: false, error: 'metadata_not_ready' };
    }
    // Encrypted workspaces withhold remote automation RPC.
    if (state.workspaceMode !== 'plaintext') {
      return { ok: false, error: 'unsupported' };
    }
    await waitCatchUp(state, ['meta']);
    if (args.workspaceId !== state.workspace || !state.metaReplica) {
      return { ok: false, error: 'metadata_not_ready' };
    }

    let target: ReturnType<typeof machineFor>;
    try {
      target = machineFor(ctx, args.sessionId, '/');
    } catch (error) {
      return {
        ok: false,
        error:
          error instanceof Error && error.message
            ? error.message
            : 'session_not_ready',
      };
    }

    if (
      machineCapabilityVersion(
        state,
        target.machineId,
        'remoteAutomationControl',
      ) < 1
    ) {
      return { ok: false, error: 'unsupported' };
    }

    const userId = args.userId || state.userId;
    if (!userId) {
      return { ok: false, error: 'unauthorized' };
    }

    return sessionAutomationControl({
      workspaceId: target.workspaceId,
      machineId: target.machineId,
      sessionId: args.sessionId,
      userId,
      command: args.command,
      rpc: (method, params, timeoutMs) =>
        machineRpc(
          target.workspaceId,
          target.machineId,
          method,
          params,
          target.getGrant,
          AbortSignal.timeout(timeoutMs),
        ),
      sealedRpc: (method, ownerSessionId, params, timeoutMs) =>
        sealedRpc(
          target.workspaceId,
          target.machineId,
          method,
          ownerSessionId,
          params,
          target.getGrant,
          AbortSignal.timeout(timeoutMs),
        ),
      mintToken: (intent) =>
        ctx.broker('automationToken', { intent }).catch(() => undefined),
    });
  });
}
