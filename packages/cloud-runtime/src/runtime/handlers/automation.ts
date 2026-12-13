import { machineRpc, sealedRpc } from '../machine-rpc';
import { sessionAutomationControl } from '../automation';
import { machineFor, type RuntimeContext } from './context.ts';

export function registerAutomation(ctx: RuntimeContext) {
  const { channel, state } = ctx;

  async function waitMetaCatchUp(workspaceId: string) {
    if (!workspaceId || workspaceId !== state.workspace) return;
    if (state.metaReplica && !state.unhealthy.has('meta')) return;
    const wait = state.catchingUp?.get('meta');
    if (!wait) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([
      wait,
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, 3000);
      }),
    ]);
    if (timer !== undefined) clearTimeout(timer);
  }

  function machineCapabilities(machineId: string) {
    const room = `machine-${machineId}`;
    const meta = state.metaReplica?.flock;
    if (!meta) return undefined;
    return (meta.get(['m', room, 'protocolCapabilities']) ??
      (meta.get(['m', room]) as Record<string, unknown> | undefined)
        ?.protocolCapabilities) as Record<string, number> | undefined;
  }

  channel.handle('sessionAutomation', async (args) => {
    if (args.workspaceId !== state.workspace)
      return { ok: false, error: 'metadata_not_ready' };
    // Encrypted workspaces withhold remote automation RPC.
    if (state.workspaceMode !== 'plaintext')
      return { ok: false, error: 'unsupported' };
    await waitMetaCatchUp(args.workspaceId);
    if (args.workspaceId !== state.workspace)
      return { ok: false, error: 'metadata_not_ready' };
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
    const capabilities = machineCapabilities(target.machineId);
    if (!((capabilities?.remoteAutomationControl ?? 0) >= 1))
      return { ok: false, error: 'unsupported' };
    const userId = args.userId || state.userId;
    if (!userId) return { ok: false, error: 'unauthorized' };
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
