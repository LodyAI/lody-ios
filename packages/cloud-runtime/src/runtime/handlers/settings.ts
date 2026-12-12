import type {
  PromptShortcut,
  PromptShortcutIndexEntry,
  ShortcutRequest,
} from '../../models/prompt-shortcuts.ts';
import { promptShortcuts } from '../prompt-shortcuts';
import { readMcpCatalog } from '../mcp';
import { roleSettings } from '../role-settings';
import { remoteSettings } from '../settings';
import {
  listMachinesFromMeta,
  pingWorkspaceMachine,
  removeMachineMeta,
  renameMachineMeta,
} from '../machine-settings';
import { machineRpc } from '../machine-rpc';
import { agentProviders } from '../provider-settings';
import {
  providerDetail,
  probeProvider,
  MODEL_OPTIONS_READ_TIMEOUT_MS,
  readProvider,
} from '../provider-detail';
import { createProviderRpc } from '../provider-rpc';
import { projectRows } from '../../protocol/catalog';
import type { AgentRoleSnapshotWire } from '../../contract/settings.ts';
import { scopedWorkspaceGrant, type RuntimeContext } from './context.ts';

export function registerSettings(ctx: RuntimeContext) {
  const { channel, state, getGrant } = ctx;
  channel.handle('promptShortcuts', async (args) => {
    if (args.workspaceId !== state.workspace || args.userId !== state.userId)
      throw new Error('workspace_changed');
    const value = await promptShortcuts(
      args as ShortcutRequest,
      args.userId,
      scopedWorkspaceGrant(ctx, args.workspaceId, args.userId),
      AbortSignal.timeout(120000),
    );
    if (args.action === 'list')
      return { action: 'list', entries: value as PromptShortcutIndexEntry[] };
    if (args.action === 'read' || args.action === 'select')
      return { action: 'read', shortcut: value as PromptShortcut };
    return { action: 'save', entry: value as PromptShortcutIndexEntry };
  });
  channel.handle('remoteSettings', async (args) => {
    if (
      args.workspaceId !== state.workspace ||
      !state.metaReplica ||
      state.unhealthy.size
    )
      throw new Error('metadata_not_ready');
    const scopedGrant = async () => {
      const check = () => {
        if (
          args.workspaceId !== state.workspace ||
          args.userId !== state.userId
        )
          throw new Error('workspace_changed');
      };
      check();
      const value = await getGrant();
      check();
      return value;
    };
    return {
      settings: await remoteSettings(
        args,
        args.userId,
        scopedGrant,
        AbortSignal.timeout(35000),
      ),
    };
  });
  channel.handle('machineSettings', async (args) => {
    if (args.action === 'list' && args.workspaceId === state.workspace) {
      await waitCatchUp(['meta']);
      if (args.workspaceId === state.workspace) {
        const machineModes = new Set<string>([
          ...state.machineReplicas.keys(),
          ...(state.catalogs.get('meta')?.machineIds ?? []),
          ...(state.catchingUp?.keys() ?? []),
        ]);
        machineModes.delete('meta');
        await waitCatchUp([...machineModes]);
      }
    }
    const { check, scopedGrant } = replicaScope(args);
    const replica = state.metaReplica!;
    const machineFlocks = new Map(
      [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
    );
    const presence = {
      state:
        state.presence.state === 'live'
          ? ('live' as const)
          : ('unknown' as const),
      onlineMachineIds: state.presence.onlineMachineIds,
    };
    const republishMeta = () => {
      if (state.metaReplica !== replica) return;
      if (ctx.projectMeta) {
        ctx.projectMeta(replica.flock);
      } else {
        state.catalogs.set(
          'meta',
          projectRows(replica.flock.scan({ includeRaw: false }), 'meta'),
        );
      }
      ctx.publish();
    };
    if (args.action === 'rename') {
      await renameMachineMeta(
        {
          machineId: args.machineId,
          expectedName: args.expectedName,
          name: args.name,
          userId: args.userId,
        },
        replica,
      );
      check();
      republishMeta();
    } else if (args.action === 'remove') {
      await removeMachineMeta(
        {
          machineId: args.machineId,
          userId: args.userId,
          allowAdmin: args.allowAdmin === true,
          presence,
        },
        replica,
      );
      check();
      republishMeta();
    } else if (args.action === 'ping') {
      const latencyMs = await pingWorkspaceMachine(
        { workspaceId: args.workspaceId, machineId: args.machineId },
        scopedGrant,
        AbortSignal.timeout(30_000),
        presence,
        machineRpc,
        check,
      );
      return {
        machines: listMachinesFromMeta(replica.flock, machineFlocks, presence),
        presenceState: presence.state,
        latencyMs,
      };
    }
    return {
      machines: listMachinesFromMeta(replica.flock, machineFlocks, presence),
      presenceState: presence.state,
    };
  });
  const replicaScope = (args: { workspaceId: string; userId: string }) => {
    const replica = state.metaReplica;
    const check = () => {
      if (
        args.workspaceId !== state.workspace ||
        args.userId !== state.userId ||
        !replica ||
        state.metaReplica !== replica ||
        state.unhealthy.has('meta')
      )
        throw new Error('workspace_changed');
    };
    check();
    const scopedGrant = async () => {
      check();
      const value = await getGrant();
      check();
      return value;
    };
    return { flock: replica!.flock, check, scopedGrant };
  };
  const providerScope = (args: { workspaceId: string; userId: string }) => {
    const replica = state.metaReplica;
    const check = () => {
      if (
        !replica ||
        replica.flock !== state.metaReplica?.flock ||
        args.workspaceId !== state.workspace ||
        args.userId !== state.userId ||
        state.unhealthy.has('meta')
      )
        throw new Error('workspace_changed');
    };
    const scopedGrant = async () => {
      check();
      const value = await getGrant();
      check();
      return value;
    };
    check();
    return { check, scopedGrant };
  };
  let providerRpc: ReturnType<typeof createProviderRpc> | undefined;
  let providerRpcScope = '';
  let providerRpcReplica = state.metaReplica?.flock;
  let providerDisposal: Promise<{ unconfirmedFlowIds: string[] }> | undefined;
  ctx.disposeProviderOperations = () => {
    const previous = providerRpc;
    providerRpc = undefined;
    providerRpcScope = '';
    providerRpcReplica = undefined;
    if (!previous)
      return providerDisposal ?? Promise.resolve({ unconfirmedFlowIds: [] });
    const cleanup = previous.dispose().then((result) => {
      for (const flowId of result.unconfirmedFlowIds)
        channel.emit('agentProviderAuthChanged', {
          flowId,
          status: 'error',
          errorCode: 'provider_auth_cancel_unknown',
          methods: [],
          fields: [],
          acceptsAuthorizationCode: false,
          requiresAuthorizationConsent: false,
        });
      return result;
    });
    const pending = cleanup.finally(() => {
      if (providerDisposal === pending) providerDisposal = undefined;
    });
    providerDisposal = pending;
    return pending;
  };
  const providerService = async (args: {
    workspaceId: string;
    userId: string;
  }) => {
    const key = JSON.stringify([args.workspaceId, args.userId]);
    const { check, scopedGrant } = providerScope(args);
    if (
      providerDisposal ||
      providerRpcScope !== key ||
      providerRpcReplica !== state.metaReplica?.flock
    )
      await ctx.disposeProviderOperations!();
    check();
    providerRpcScope = key;
    providerRpcReplica = state.metaReplica?.flock;
    providerRpc ??= createProviderRpc({
      grant: scopedGrant,
      check,
      online: (machineId) =>
        state.presence.state === 'live' &&
        state.presence.onlineMachineIds.includes(machineId),
      progress: (value) => channel.emit('agentProviderAuthChanged', value),
      operationProgress: (value) =>
        channel.emit('agentProviderOperationProgress', value),
    });
    return providerRpc;
  };
  channel.handle('agentProviderAuth', async (args) =>
    (await providerService(args)).auth(args),
  );
  channel.handle('agentProviderOperation', async (args) => {
    const result = await (await providerService(args)).operation(args);
    if (result.success && args.action === 'rate-limits-refresh') {
      const { check, scopedGrant } = providerScope(args);
      const live = state.machineReplicas.get(args.machineId);
      const fresh = await readProvider(
        args,
        scopedGrant,
        AbortSignal.timeout(35000),
        check,
      );
      check();
      if (!live || state.machineReplicas.get(args.machineId) !== live)
        throw new Error('provider_quota_sync_unknown');
      live.importFile(fresh.flock.exportFile());
      state.catalogs.set(
        args.machineId,
        projectRows(live.scan(), args.machineId),
      );
      ctx.publish();
    }
    return result;
  });
  channel.handle('agentProviderDetail', async (args) => {
    const { check, scopedGrant } = providerScope(args);
    return providerDetail(args, scopedGrant, AbortSignal.timeout(35000), check);
  });
  channel.handle('agentProviderProbe', async (args) => {
    const { check, scopedGrant } = providerScope(args);
    if (
      state.presence.state !== 'live' ||
      !state.presence.onlineMachineIds.includes(args.machineId)
    )
      throw new Error('machine_unavailable');
    return probeProvider(
      args,
      scopedGrant,
      AbortSignal.timeout(
        args.readModelOptions ? MODEL_OPTIONS_READ_TIMEOUT_MS + 5000 : 125000,
      ),
      check,
      (progress) =>
        channel.emit('agentProviderRefreshProgress', {
          machineId: args.machineId,
          id: args.id,
          ...progress,
        }),
    );
  });
  channel.handle('agentProviders', async (args) => {
    const { check, scopedGrant } = providerScope(args);
    // A list reads the already-synced workspace replicas; writes open fresh copies.
    const machines = new Map(
      [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
    );
    return agentProviders(
      args,
      scopedGrant,
      AbortSignal.timeout(125000),
      state.presence,
      check,
      state.metaReplica && !state.unhealthy.has('meta')
        ? { meta: state.metaReplica.flock, machines }
        : undefined,
    );
  });
  async function waitCatchUp(modes: readonly string[]) {
    const pending = modes.flatMap((mode) => {
      const waiting =
        mode === 'meta'
          ? state.unhealthy.has('meta') || !state.metaReplica
          : state.unhealthy.has(mode) || !state.machineReplicas.has(mode);
      const wait = waiting ? state.catchingUp?.get(mode) : undefined;
      return wait ? [wait] : [];
    });
    if (!pending.length) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([
      Promise.all(pending),
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, 3000);
      }),
    ]);
    if (timer !== undefined) clearTimeout(timer);
  }
  channel.handle('agentRoles', async (args) => {
    if (args.action === 'list' && args.workspaceId === state.workspace) {
      await waitCatchUp(['meta']);
      if (args.workspaceId === state.workspace) {
        const machineModes = new Set<string>([
          ...state.machineReplicas.keys(),
          ...(state.catalogs.get('meta')?.machineIds ?? []),
          ...(state.catchingUp?.keys() ?? []),
        ]);
        machineModes.delete('meta');
        await waitCatchUp([...machineModes]);
      }
    }
    const { flock, check, scopedGrant } = replicaScope(args);
    const machines = new Map(
      [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
    );
    return (await roleSettings(
      args,
      args.userId,
      flock,
      machines,
      scopedGrant,
      AbortSignal.timeout(35000),
      check,
      {
        workspaceReplica: () => state.workspaceReplica,
        presence: state.presence,
        onStreamDiscovered: () => ctx.refreshWorkspace(),
        onWritten: (written, created) => {
          const live = state.workspaceReplica;
          if (created || live?.missing) {
            ctx.refreshWorkspace();
            return;
          }
          if (live && live.synced && !live.missing)
            live.flock.importFile(written.exportFile());
        },
      },
    )) as AgentRoleSnapshotWire;
  });
  channel.handle('mcpCatalog', async (args) => {
    const check = () => {
      if (args.workspaceId !== state.workspace)
        throw new Error('workspace_changed');
    };
    check();
    return readMcpCatalog(
      args.workspaceId,
      scopedWorkspaceGrant(ctx, args.workspaceId, state.userId),
      AbortSignal.timeout(35000),
      check,
      {
        workspaceReplica: () => state.workspaceReplica,
        onStreamDiscovered: () => ctx.refreshWorkspace(),
      },
    );
  });
}
