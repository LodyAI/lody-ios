import type { CreationOptions as CreationOptionsWire } from '../../contract/methods.ts';
import { projectRows } from '../../protocol/catalog.ts';
import { creationOptions } from '../create-session';
import { createCapabilityRefresh } from '../capability-refresh';
import { machineRpc } from '../machine-rpc';
import {
  createdDirectoryResult,
  directoryResult,
  isValidNewFolderName,
  projectControl,
  registerProject,
  rootsResult,
} from '../local-projects';
import { availableCreationOptions } from '../machine-presence';
import { readWorkspaceProjects } from '../project-groups';
import { projectGroupItems } from '../../protocol/project-groups.ts';
import { runProjectSettings } from '../project-settings';
import { scopedWorkspaceGrant, type RuntimeContext } from './context.ts';

export function registerProjects(ctx: RuntimeContext) {
  const { channel, state, getGrant } = ctx;
  const refreshMissing = createCapabilityRefresh(
    (owner, agent, signal) =>
      machineRpc(
        owner,
        agent.machineId,
        'machine/acp-capabilities-refresh',
        { configId: agent.id },
        async () => {
          if (state.workspace !== owner) throw new Error('workspace_changed');
          return getGrant();
        },
        signal,
      ),
    () => state.workspace,
    () => {
      channel.emit('creationOptionsChanged', {});
      ctx.publish();
    },
  );
  const browsers = new Map<string, AbortController>();
  const inFlightWrites = new Set<string>();
  ctx.cancelLocalProjectBrowsers = () => {
    for (const controller of browsers.values()) controller.abort();
    browsers.clear();
  };
  function browserSignal(browserId: string) {
    let controller = browsers.get(browserId);
    if (!controller) {
      controller = new AbortController();
      browsers.set(browserId, controller);
    }
    return controller.signal;
  }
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
  channel.handle('creationOptions', async (args) => {
    if (args.workspaceId === state.workspace) {
      await waitCatchUp(['meta']);
      if (
        args.workspaceId === state.workspace &&
        state.metaReplica &&
        !state.unhealthy.has('meta')
      ) {
        const localMachineId =
          args.projectId &&
          !args.projectId.startsWith('github:') &&
          !args.projectId.startsWith('group:') &&
          args.projectId.includes(':local:')
            ? args.projectId.slice(0, args.projectId.indexOf(':local:'))
            : undefined;
        let machineModes: string[];
        if (localMachineId) {
          machineModes = [localMachineId];
        } else if (!args.includeOffline && state.presence.state === 'live') {
          machineModes = [...state.presence.onlineMachineIds];
        } else {
          const modes = new Set<string>([
            ...state.machineReplicas.keys(),
            ...(state.catalogs.get('meta')?.machineIds ?? []),
            ...(state.catchingUp?.keys() ?? []),
          ]);
          modes.delete('meta');
          machineModes = [...modes];
        }
        await waitCatchUp(machineModes);
      }
    }
    if (
      args.workspaceId !== state.workspace ||
      !state.metaReplica ||
      state.unhealthy.has('meta')
    )
      throw new Error('metadata_not_ready');
    const options = creationOptions(
      args.projectId,
      state.metaReplica.flock,
      new Map(
        [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
      ),
      refreshMissing.rows(state.workspace),
    );
    if (args.includeOffline) return options as CreationOptionsWire;
    const available = availableCreationOptions(
      options,
      state.presence,
    ) as CreationOptionsWire;
    if (args.agentConfigId)
      refreshMissing(state.workspace, {
        ...available,
        agents: available.agents.filter(
          (agent) => agent.id === args.agentConfigId,
        ),
      });
    return available;
  });
  // The workspace's multi-repository projects for the new-chat picker (a fresh read).
  channel.handle('projectGroups', async (args) => {
    const workspace = state.workspace;
    if (args.workspaceId !== workspace) throw new Error('metadata_not_ready');
    const projects = await readWorkspaceProjects(
      workspace,
      getGrant,
      AbortSignal.timeout(30000),
      () =>
        state.workspace === workspace ? state.workspaceReplica : undefined,
    );
    if (state.workspace !== workspace) throw new Error('workspace_changed');
    const names = (machineId: string, localProjectId: string) => {
      const row = state.machineReplicas
        .get(machineId)
        ?.get(['localProject', localProjectId]) as
        Record<string, unknown> | undefined;
      return typeof row?.name === 'string' && row.name ? row.name : undefined;
    };
    return { groups: projectGroupItems(projects, names) };
  });
  channel.handle('localProjects', async (args) => {
    const { workspace, machineReplicas } = state;
    if (args.workspaceId !== workspace) throw new Error('metadata_not_ready');
    if (args.action === 'cancel') {
      browsers.get(args.browserId)?.abort();
      browsers.delete(args.browserId);
      return { outcome: 'cancelled' };
    }
    await waitCatchUp(['meta']);
    if (
      args.workspaceId !== state.workspace ||
      !state.metaReplica ||
      state.unhealthy.has('meta')
    )
      throw new Error('metadata_not_ready');
    const metaCatalog = state.catalogs.get('meta');
    // Invariant: machine ownership follows desktop/Web rules — read-only workspaces
    // never allow writes, and service-owned machines (`svc_ws_*`) are addable only in
    // plaintext workspaces (never `.e2ee`).
    const isMachineAddable = (id: string): boolean => {
      if (state.workspaceReadOnly) return false;
      const owner = metaCatalog?.machineOwners?.[id];
      if (!owner || owner === args.userId) return true;
      return state.workspaceMode !== 'e2ee' && owner === `svc_ws_${workspace}`;
    };
    if (args.action === 'machines') {
      const onlineIds =
        state.presence.state === 'live'
          ? new Set(state.presence.onlineMachineIds)
          : undefined;
      const machines = (metaCatalog?.machineIds ?? []).map((id) => {
        const name = metaCatalog?.machineNames?.[id]?.trim() || id;
        const os = metaCatalog?.machineOs?.[id];
        const caps = metaCatalog?.machineCapabilities?.[id];
        return {
          id,
          name,
          ...(os ? { os } : {}),
          ...(onlineIds !== undefined ? { online: onlineIds.has(id) } : {}),
          supportsCreateDirectory:
            (caps?.localProjectCreateDirectory ?? 0) >= 1,
          canAdd: isMachineAddable(id),
        };
      });
      machines.sort((left, right) => {
        if (left.canAdd !== right.canAdd) return left.canAdd ? -1 : 1;
        const leftOnline = left.online !== false;
        const rightOnline = right.online !== false;
        if (leftOnline !== rightOnline) return leftOnline ? -1 : 1;
        return left.name.localeCompare(right.name);
      });
      return { outcome: 'machines', machines };
    }
    const { machineId } = args;
    await waitCatchUp([machineId]);
    if (
      args.workspaceId !== state.workspace ||
      !machineReplicas.has(machineId) ||
      state.unhealthy.has(machineId)
    )
      throw new Error('machine_unavailable');
    const scopedGrant = scopedWorkspaceGrant(ctx, workspace, args.userId);
    const signal = AbortSignal.any([
      browserSignal(args.browserId),
      AbortSignal.timeout(35000),
    ]);
    const flock = machineReplicas.get(machineId)!;
    switch (args.action) {
      case 'roots':
        return {
          outcome: 'roots',
          ...rootsResult(
            await projectControl(
              workspace,
              machineId,
              { type: 'local-project/list-roots' },
              scopedGrant,
              signal,
            ),
          ),
        };
      case 'browse':
        if (args.path?.includes('\0')) throw new Error('invalid_path');
        return {
          outcome: 'directory',
          ...directoryResult(
            await projectControl(
              workspace,
              machineId,
              {
                type: 'local-project/browse-dir',
                absolutePath: args.path,
                cursor: args.cursor,
                limit: 100,
              },
              scopedGrant,
              signal,
            ),
          ),
        };
      case 'createDirectory':
      case 'add': {
        if (args.path.includes('\0')) throw new Error('invalid_path');
        if (state.workspaceReadOnly) throw new Error('workspace_read_only');
        if (!isMachineAddable(machineId)) throw new Error('access_denied');
        const writeKey = `${workspace}:${machineId}`;
        if (inFlightWrites.has(writeKey)) throw new Error('project_not_ready');
        if (args.action === 'createDirectory') {
          if (!isValidNewFolderName(args.name))
            throw new Error('invalid_request');
          inFlightWrites.add(writeKey);
          try {
            const created = createdDirectoryResult(
              await projectControl(
                workspace,
                machineId,
                {
                  type: 'local-project/create-directory',
                  parentPath: args.path,
                  name: args.name,
                },
                scopedGrant,
                signal,
              ),
            );
            return { outcome: 'directoryCreated', path: created.path };
          } finally {
            inFlightWrites.delete(writeKey);
          }
        }
        inFlightWrites.add(writeKey);
        try {
          const prepared = await projectControl(
            workspace,
            machineId,
            { type: 'local-project/prepare-add', rootPath: args.path },
            scopedGrant,
            signal,
          );
          signal.throwIfAborted();
          if (
            args.workspaceId !== state.workspace ||
            machineReplicas.get(machineId) !== flock
          )
            throw new Error('metadata_not_ready');
          const registered = await registerProject(
            state.workspace,
            machineId,
            prepared,
            flock,
            scopedGrant,
            signal,
          );
          if (machineReplicas.get(machineId) === flock) {
            state.catalogs.set(machineId, projectRows(flock.scan(), machineId));
            ctx.publish();
          }
          const { alreadyRegistered, ...project } = registered;
          return {
            outcome: 'project',
            project,
            ...(alreadyRegistered ? { alreadyRegistered: true } : {}),
          };
        } finally {
          inFlightWrites.delete(writeKey);
        }
      }
    }
  });
  channel.handle('projectSettings', async (args) => {
    const replica = state.metaReplica;
    if (
      args.workspaceId !== state.workspace ||
      !replica ||
      state.unhealthy.has('meta')
    )
      throw new Error('metadata_not_ready');
    const checkScope = () => {
      if (
        args.workspaceId !== state.workspace ||
        args.userId !== state.userId ||
        state.metaReplica !== replica ||
        state.unhealthy.has('meta')
      )
        throw new Error('workspace_changed');
    };
    checkScope();
    const machines = new Map(
      [...state.machineReplicas].filter(([id]) => !state.unhealthy.has(id)),
    );
    return runProjectSettings(args, {
      meta: replica.flock,
      machineFlocks: machines,
      workspaceReplica: () => state.workspaceReplica,
      grant: scopedWorkspaceGrant(ctx, args.workspaceId, args.userId),
      checkScope,
      onStreamDiscovered: () => ctx.refreshWorkspace(),
      onWorkspaceWritten: (written, created) => {
        const live = state.workspaceReplica;
        if (created || live?.missing) {
          ctx.refreshWorkspace();
        } else if (live && live.synced && !live.missing) {
          live.flock.importFile(written.exportFile());
        }
        channel.emit('mcpCatalogChanged', {});
      },
    });
  });
}
