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
import {
  e2eeTransportSupportsMethod,
  isEncryptedWorkspace,
  machineRpc,
} from '../machine-rpc';
import {
  GIT_HOST_CONTROL_METHOD,
  candidateList,
  gitHostControl,
  gitHostControlDirect,
  gitHostMachines,
  hostList,
  hostSummary,
  pullRequestList,
  pullRequestUnavailableReason,
  repoList,
  supportsGitHostRepoList,
  testSummary,
  type GitHostOperation,
} from '../git-hosts';
import { agentProviders } from '../provider-settings';
import {
  providerDetail,
  probeProvider,
  MODEL_OPTIONS_READ_TIMEOUT_MS,
  readProvider,
} from '../provider-detail';
import { createProviderRpc } from '../provider-rpc';
import { projectRows } from '../../protocol/catalog';
import {
  scopedWorkspaceGrant,
  syncWorkspaceReplica,
  waitForMetaAndMachines,
  type RuntimeContext,
} from './context.ts';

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
    if (args.action === 'list') {
      await waitForMetaAndMachines(state, args.workspaceId);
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
  const upsertInput = ({
    clearToken,
    token,
    ...input
  }: {
    clearToken?: boolean;
    token?: string;
    [key: string]: unknown;
  }) => ({
    kind: 'gitlab',
    ...input,
    ...(token ? { token } : clearToken ? { token: null } : {}),
  });
  channel.handle('gitHosts', async (args) => {
    if (args.action === 'machines')
      await waitForMetaAndMachines(state, args.workspaceId);
    const { flock, check, scopedGrant } = replicaScope(args);
    const encrypted = await isEncryptedWorkspace(args.workspaceId, scopedGrant);
    check();
    const isPrOverviewAction =
      args.action === 'list-github-prs' ||
      args.action === 'list-gitlab-mrs' ||
      args.action === 'list-repos' ||
      (args.action === 'machines' && args.includeEncrypted === true);
    if (encrypted) {
      // Plaintext-only GitLab Settings actions stay gated; PR Overview v3 reads route strictly over E2EE feature RPC.
      if (
        !isPrOverviewAction ||
        !(await e2eeTransportSupportsMethod(GIT_HOST_CONTROL_METHOD))
      )
        throw new Error('e2ee_feature_unavailable');
      check();
    }
    const online =
      state.presence.state === 'live' ? state.presence.onlineMachineIds : [];
    const machines = gitHostMachines(flock, args.userId, online, { encrypted });
    if (args.action === 'machines') return { machines };
    if (args.action === 'list-github-prs' && !encrypted) {
      // Never borrow a personal computer's `gh` credentials over unattributed plaintext remote RPC.
      return {
        pullRequests: [],
        pullRequestsUnavailableReason: 'permission_denied',
      };
    }
    const machine = machines.find((item) => item.id === args.machineId);
    if (!machine || !machine.online) throw new Error('machine_unavailable');
    const machineRoom = `machine-${machine.id}`;
    const machineRoot =
      (flock.get(['m', machineRoom]) as Record<string, unknown> | undefined) ??
      {};
    const caps =
      flock.get(['m', machineRoom, 'protocolCapabilities']) ??
      machineRoot.protocolCapabilities;
    if (
      args.action === 'list-github-prs' ||
      args.action === 'list-gitlab-mrs'
    ) {
      if (!machine.prListSupported) throw new Error('machine_outdated');
    } else if (args.action === 'list-repos') {
      if (!supportsGitHostRepoList(caps, encrypted))
        throw new Error('machine_outdated');
    } else if (machine.outdated) {
      throw new Error('machine_outdated');
    }
    const signal = AbortSignal.timeout(80_000);
    const rpc = (
      method: string,
      params: Record<string, unknown>,
      timeoutMs: number,
    ) =>
      machineRpc(
        args.workspaceId,
        machine.id,
        method,
        params,
        scopedGrant,
        signal,
        undefined,
        timeoutMs,
      );
    const run = (operation: GitHostOperation) =>
      encrypted
        ? gitHostControlDirect(operation, rpc)
        : gitHostControl(
            { workspaceId: args.workspaceId, machineId: machine.id },
            operation,
            rpc,
          );
    if (args.action === 'list-repos') {
      const outcome = await run({
        action: 'list-repos',
        ...(args.perPage ? { perPage: args.perPage } : {}),
      });
      check();
      if (!outcome.ok) return { error: outcome.error };
      return { repos: repoList(outcome.result.repos) };
    }
    if (args.action === 'list-github-prs') {
      const outcome = await run({
        action: 'list-github-prs',
        repoFullName: args.repoFullName,
        ...(args.states ? { states: args.states } : {}),
        ...(args.limit ? { limit: args.limit } : {}),
      });
      check();
      if (!outcome.ok) return { error: outcome.error };
      const reason = pullRequestUnavailableReason(
        outcome.result.pullRequestsUnavailableReason,
      );
      return {
        pullRequests: pullRequestList(outcome.result.pullRequests),
        ...(reason ? { pullRequestsUnavailableReason: reason } : {}),
      };
    }
    if (args.action === 'list-gitlab-mrs') {
      const outcome = await run({
        action: 'list-gitlab-mrs',
        remoteRepo: {
          provider: 'gitlab',
          baseUrl: args.baseUrl,
          repoPath: args.repoPath,
        },
        ...(args.states ? { states: args.states } : {}),
        ...(args.limit ? { limit: args.limit } : {}),
      });
      check();
      if (!outcome.ok) return { error: outcome.error };
      const reason = pullRequestUnavailableReason(
        outcome.result.pullRequestsUnavailableReason,
      );
      return {
        pullRequests: pullRequestList(outcome.result.pullRequests),
        ...(reason ? { pullRequestsUnavailableReason: reason } : {}),
      };
    }
    if (args.action === 'list') {
      // Discovery may fail on its own (slow probes); the configured list still shows.
      const [listed, found] = await Promise.all([
        run({ action: 'list', probe: true }),
        run({ action: 'discover', probe: true }).catch(() => undefined),
      ]);
      check();
      if (!listed.ok) return { error: listed.error };
      return {
        hosts: hostList(listed.result.hosts),
        discovered: found?.ok ? candidateList(found.result.discovered) : [],
      };
    }
    const outcome = await run(
      args.action === 'upsert'
        ? { action: 'upsert', input: upsertInput(args.input) }
        : { action: args.action, instanceId: args.instanceId },
    );
    check();
    if (!outcome.ok) return { error: outcome.error };
    const host = hostSummary(outcome.result.host);
    const testResult = testSummary(outcome.result.testResult);
    return {
      hosts: hostList(outcome.result.hosts),
      ...(host ? { host } : {}),
      ...(testResult ? { testResult } : {}),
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
      if (live !== fresh.flock) live.merge(fresh.flock);
      state.catalogs.set(
        args.machineId,
        projectRows(live.scan({ includeRaw: false }), args.machineId),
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
  channel.handle('agentRoles', async (args) => {
    if (args.action === 'list') {
      await waitForMetaAndMachines(state, args.workspaceId);
    }
    const { flock, check, scopedGrant } = replicaScope(args);
    const machines = new Map(
      [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
    );
    let request: Parameters<typeof roleSettings>[0];
    if (args.action === 'save') {
      if (args.base === null) {
        if (!args.targets?.length) throw new Error('role_invalid');
        request = { ...args, base: null, targets: args.targets };
      } else {
        request = { ...args, base: args.base };
      }
    } else {
      request = args;
    }
    return roleSettings(
      request,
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
        onWritten: (written, created, delta) =>
          syncWorkspaceReplica(ctx, written, created, delta),
      },
    );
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
