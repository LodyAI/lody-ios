import { machineRpc } from '../machine-rpc';
import {
  androidEmulatorControl,
  createPreview,
  iosSimulatorControl,
  previewTarget,
  revokePreview,
  statusPreview,
} from '../preview';
import { sessionDoc } from '../session';
import { sessionActionMeta } from '../fork-session';
import { readMobileRoostSnapshot } from '../upstream-roost-history';
import { readShareHistory } from '../sharing/history.ts';
import { createSharingRuntime } from '../sharing/runtime.ts';
import {
  machineCapabilities,
  machineCapabilityVersion,
  machineFor,
  waitCatchUp,
  type RuntimeContext,
} from './context.ts';

export function registerSharing(ctx: RuntimeContext) {
  const { channel, state, getGrant } = ctx;
  const shareRuntime = createSharingRuntime({
    sessions: () => state.catalogs.get('meta')?.sessions ?? [],
    history: async (id, signal) => {
      const flock = state.metaReplica?.flock;
      if (!flock || state.unhealthy.has('meta'))
        throw new Error('metadata_not_ready');
      const room = `session-${id}`;
      const meta = sessionActionMeta(
        flock.get(['m', room]),
        flock.scan({ prefix: ['m', room], includeRaw: false }),
        flock.get(['e', room]),
      );
      if (!meta) throw new Error('session_not_ready');
      if (meta.historyBackend === undefined || meta.historyBackend === 'loro')
        return readShareHistory(state.workspace, id, getGrant, signal);
      if (
        meta.historyBackend !== 'roost' ||
        typeof meta.machineId !== 'string' ||
        !meta.machineId
      )
        throw new Error('history_backend_unsupported');
      const workspace = state.workspace;
      const user = state.userId;
      return readMobileRoostSnapshot({
        accountId: user,
        workspaceId: workspace,
        sessionId: id,
        getGrant,
        signal,
        isCurrent: () => state.workspace === workspace && state.userId === user,
      });
    },
    progress: (progress) => channel.emit('shareProgress', progress),
    broker: ctx.broker,
  });
  function previewControl(sessionId: string, userId: string) {
    const { workspaceId, machineId, getGrant } = machineFor(
      ctx,
      sessionId,
      '/',
    );
    return {
      workspaceId,
      machineId,
      sessionId,
      userId,
      rpc: (method: string, params: object, timeoutMs: number) =>
        machineRpc(
          workspaceId,
          machineId,
          method,
          params,
          getGrant,
          AbortSignal.timeout(timeoutMs),
          undefined,
          timeoutMs,
        ),
      mintToken: (intent: object) =>
        ctx.broker('previewToken', { intent }).catch(() => undefined),
    };
  }
  function webPreviewControl(sessionId: string, userId: string) {
    const control = previewControl(sessionId, userId);
    return {
      ...control,
      directWeb:
        machineCapabilityVersion(state, control.machineId, 'previewControl') >=
        2,
    };
  }
  channel.handle('sessionSharing', async (args) => {
    if (args.workspaceId !== state.workspace)
      throw new Error('share_workspace_changed');
    if (state.workspaceMode !== 'plaintext')
      throw new Error('e2ee_sharing_disabled');
    const shared = await shareRuntime(args);
    return shared ? { outcome: 'state', ...shared } : { outcome: 'closed' };
  });
  channel.handle('sessionPreview', async (args) => {
    const workspace = state.workspace;
    const doc = sessionDoc(args.sessionId);
    const target = doc && previewTarget(doc);
    if (args.action === 'status') {
      await waitCatchUp(state, ['meta']);
      if (state.workspace !== workspace) throw new Error('workspace_changed');
      const control = webPreviewControl(args.sessionId, args.userId);
      return statusPreview({ ...control, target });
    }
    if (args.action === 'revoke') {
      await waitCatchUp(state, ['meta']);
      if (state.workspace !== workspace) throw new Error('workspace_changed');
      const control = webPreviewControl(args.sessionId, args.userId);
      const stopProcess = args.stopProcess === true;
      if (stopProcess) {
        if (
          machineCapabilityVersion(
            state,
            control.machineId,
            'previewStopProcess',
          ) < 1
        ) {
          return { error: 'unsupported' };
        }
      }
      return revokePreview({
        ...control,
        ...(stopProcess ? { stopProcess: true } : {}),
      });
    }
    if (!target) return { error: 'unavailable' };
    await waitCatchUp(state, ['meta']);
    if (state.workspace !== workspace) throw new Error('workspace_changed');
    const control = webPreviewControl(args.sessionId, args.userId);
    return createPreview({ ...control, target, restart: args.restart });
  });
  channel.handle('iosSimulatorControl', async (args) => {
    if (args.workspaceId !== state.workspace)
      throw new Error('metadata_not_ready');
    await waitCatchUp(state, ['meta']);
    if (args.workspaceId !== state.workspace)
      throw new Error('metadata_not_ready');
    const control = previewControl(args.sessionId, args.userId);
    const capabilities = machineCapabilities(state, control.machineId);
    // Older CLIs drop unknown methods without replying.
    if (!((capabilities?.iosSimulator ?? 0) >= 1))
      return { error: 'unsupported', capabilities };
    let command = args.command;
    if (command.action === 'stop') {
      if (command.shutdownDevice === true) {
        if (!((capabilities?.iosSimulatorShutdown ?? 0) >= 1)) {
          return { error: 'unsupported', capabilities };
        }
      } else if ('shutdownDevice' in command) {
        const { shutdownDevice: _shutdownDevice, ...rest } = command;
        command = rest;
      }
    }
    return iosSimulatorControl({ ...control, command });
  });
  channel.handle('androidEmulatorControl', async (args) => {
    if (args.workspaceId !== state.workspace)
      throw new Error('metadata_not_ready');
    await waitCatchUp(state, ['meta']);
    if (args.workspaceId !== state.workspace)
      throw new Error('metadata_not_ready');
    const control = previewControl(args.sessionId, args.userId);
    const capabilities = machineCapabilities(state, control.machineId);
    if (!((capabilities?.androidEmulator ?? 0) >= 1))
      return { error: 'unsupported', capabilities };
    let command = args.command;
    // The CLI's strict schema rejects `quality` unless it advertises the preset.
    if (
      command.action === 'start' &&
      !((capabilities?.androidEmulatorQuality ?? 0) >= 1)
    ) {
      const { quality: _quality, ...rest } = command;
      command = rest;
    }
    if (command.action === 'stop') {
      if (command.shutdownDevice === true) {
        if (!((capabilities?.androidEmulatorShutdown ?? 0) >= 1)) {
          return { error: 'unsupported', capabilities };
        }
      } else if ('shutdownDevice' in command) {
        const { shutdownDevice: _shutdownDevice, ...rest } = command;
        command = rest;
      }
    }
    return androidEmulatorControl({ ...control, command });
  });
}
