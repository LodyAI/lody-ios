import { traceHistory } from '../trace-history.ts';
import { setStreamsAppVersion } from '../network-ingress.ts';
import { forgetSettings } from '../settings';
import { forgetShortcuts } from '../prompt-shortcuts';
import {
  closeSession,
  ensureSession,
  openSession,
  loadOlderSession,
  releaseReserve,
  traceSessionResume,
  traceStalledReads,
  stopEncryptedRoostSessionsForWorkspace,
  stopSessions,
  resumeSessions,
} from '../session';
import {
  disposeEncryptedRoostReplicasForWorkspace,
  drainPendingEncryptedRoostDeletions,
  suspendAllMobileRoostReplicas,
} from '../upstream-roost-history';
import { scopedWorkspaceGrant, type RuntimeContext } from './context.ts';
import {
  resumeTailReaders,
  setWorkspaceSocketGrant,
  streamsWebSocketEnabled,
} from '../live-read.ts';
import { clearMachineControlNonceCaches } from '../machine-control';
import { clearDiffCursors } from '../files';
import { resetPlainCodeCollab } from '../plain-code-collab';
import { resetSharedRpcReplies } from '../machine-rpc';
import { sessionActionMeta } from '../fork-session';
import {
  machineSupportsE2eeRoostStreams,
  machineSupportsSessionHistoryProtocol,
} from '../upstream-roost.js';

function e2eeHaltReasonForState(state: string): string {
  if (state === 'revoked') return 'e2ee_device_revoked';
  if (state === 'upgrade_required') return 'e2ee_upgrade_required';
  return 'e2ee_workspace_locked';
}

/** Below the `start` call's 10 s limit. */
const E2EE_START_WAIT_MS = 7_000;

export function registerLifecycle(ctx: RuntimeContext) {
  const { channel, state, getGrant, emitSession, markDispatch } = ctx;
  const getDocMeta = (
    roomId: string,
  ): { exists: boolean; meta?: Record<string, unknown> } | undefined => {
    const replica = state.metaReplica;
    if (!replica || state.unhealthy.has('meta')) return undefined;
    const exists = replica.flock.get(['e', roomId]);
    if (exists === false) return { exists: false };
    const meta = sessionActionMeta(
      replica.flock.get(['m', roomId]),
      replica.flock.scan({ prefix: ['m', roomId], includeRaw: false }),
      exists,
    );
    return meta
      ? {
          exists: true,
          meta: { id: roomId.slice(roomId.indexOf('-') + 1), ...meta },
        }
      : undefined;
  };
  const resolveTarget = (id: string) => {
    const workspace = state.workspace;
    const user = state.userId;
    const isCurrent = () =>
      state.workspace === workspace && state.userId === user;
    const resolve = () => {
      if (!isCurrent()) throw new Error('workspace_changed');
      const meta = getDocMeta(`session-${id}`)?.meta;
      if (!meta) return undefined;
      if (meta.historyBackend === 'loro') return { backend: 'loro' as const };
      if (typeof meta.machineId !== 'string' || !meta.machineId)
        return undefined;
      if (meta.historyBackend === undefined)
        return { backend: 'loro' as const };
      if (meta.historyBackend !== 'roost')
        throw new Error('history_backend_unsupported');
      if (!user) return undefined;
      const machine = getDocMeta(`machine-${meta.machineId}`)?.meta;
      const capabilityCarrier = machine as
        | {
            protocolCapabilities?: Record<string, unknown>;
          }
        | undefined;
      const isEncrypted =
        state.workspaceMode === 'e2ee' ||
        (ctx.e2ee?.isWorkspaceEncrypted(workspace) ?? false);
      return {
        backend: 'roost' as const,
        accountId: user,
        machineId: meta.machineId as string,
        protocolSupported:
          machine === undefined ||
          machineSupportsSessionHistoryProtocol(capabilityCarrier),
        ...(isEncrypted
          ? {
              encrypted: true,
              e2eeRoostSupported:
                machine === undefined ||
                machineSupportsE2eeRoostStreams(capabilityCarrier),
            }
          : {}),
        ...(state.workspaceReadOnly === true
          ? { workspaceReadOnly: true }
          : {}),
        isArchived: meta.isArchived === true,
        latestUserMsgId:
          typeof meta.latestUserMsgId === 'string'
            ? meta.latestUserMsgId
            : undefined,
        isCurrent,
      };
    };
    resolve.isCurrent = isCurrent;
    resolve.legacyFallbackAllowed = () => {
      const replica = state.metaReplica;
      if (!replica) return true;
      const room = `session-${id}`;
      const meta = sessionActionMeta(
        replica.flock.get(['m', room]),
        replica.flock.scan({ prefix: ['m', room], includeRaw: false }),
        replica.flock.get(['e', room]),
      );
      return !meta?.historyBackend || meta.historyBackend === 'loro';
    };
    return resolve;
  };
  channel.handle('ensureSession', async ({ sessionId }) => {
    ctx.cancelSessionPrefetch?.(sessionId);
    traceHistory('ensure', sessionId);
    const result = ensureSession(
      sessionId,
      state.workspace,
      getGrant,
      emitSession,
      markDispatch,
      resolveTarget(sessionId),
    );
    ctx.publishSubscriptions();
    await result;
    return {};
  });
  let scopeStartVersion = 0;
  let catalogStartedForScope = '';
  let isForegroundActive = false;
  const scopeKeyFor = (
    workspaceId: string,
    userId: string,
    mode: string | undefined,
  ) => `${workspaceId}:${userId}:${mode ?? 'plaintext'}`;
  const startCatalogForActiveScope = (
    workspaceId: string,
    userId: string,
    mode: string | undefined,
    forceRefresh: boolean,
    active: boolean,
  ) => {
    const key = scopeKeyFor(workspaceId, userId, mode);
    if (catalogStartedForScope === key) return;
    catalogStartedForScope = key;
    if (forceRefresh && streamsWebSocketEnabled)
      setWorkspaceSocketGrant(
        workspaceId,
        scopedWorkspaceGrant(ctx, workspaceId, userId),
        userId,
      );
    ctx.watch('meta');
    if (forceRefresh) ctx.refreshWorkspace();
    refreshClock();
    if (active) ctx.startPresence();
  };
  ctx.e2ee?.onStateChange((event) => {
    if (event.state !== 'unlocked') {
      if (event.workspaceId === state.workspace) {
        catalogStartedForScope = '';
        ctx.stopSessionPrefetch?.();
      }
      stopEncryptedRoostSessionsForWorkspace(
        event.workspaceId,
        e2eeHaltReasonForState(event.state),
      );
      void disposeEncryptedRoostReplicasForWorkspace(event.workspaceId, {
        deleteDatabase: event.state === 'revoked',
      });
    }
  });
  ctx.e2ee?.onWorkspaceDeactivated?.((workspaceId) => {
    if (workspaceId === state.workspace) {
      catalogStartedForScope = '';
      ctx.stopSessionPrefetch?.();
    }
    stopEncryptedRoostSessionsForWorkspace(
      workspaceId,
      'e2ee_workspace_locked',
    );
    void disposeEncryptedRoostReplicasForWorkspace(workspaceId);
  });
  ctx.e2ee?.onWorkspaceDeleted?.((workspaceId) => {
    if (workspaceId === state.workspace) {
      catalogStartedForScope = '';
      ctx.stopSessionPrefetch?.();
    }
    stopEncryptedRoostSessionsForWorkspace(workspaceId, 'e2ee_device_revoked');
    void disposeEncryptedRoostReplicasForWorkspace(workspaceId, {
      deleteDatabase: true,
    });
  });
  ctx.e2ee?.onUnlocked((unlockedWorkspaceId) => {
    if (
      unlockedWorkspaceId !== state.workspace ||
      state.workspaceMode !== 'e2ee' ||
      !state.userId
    ) {
      return;
    }
    startCatalogForActiveScope(
      state.workspace,
      state.userId,
      state.workspaceMode,
      true,
      isForegroundActive,
    );
  });
  channel.handle(
    'start',
    async ({
      workspaceId,
      userId,
      active,
      knownRepos,
      workspaceReadOnly,
      nativeRepoStorage,
      workspaceMode,
      genesisHash,
      deviceProfile,
      serviceLocator,
    }) => {
      setStreamsAppVersion(deviceProfile?.appVersion);
      if (deviceProfile) {
        ctx.e2ee?.setDeviceProfile(deviceProfile);
      }
      if (serviceLocator !== undefined) {
        ctx.e2ee?.setServiceLocator(serviceLocator);
      }
      const nextMode = workspaceMode ?? 'plaintext';
      // Enforce no-downgrade invariant before mutating any workspace state.
      ctx.e2ee?.assertModeAllowed(workspaceId, nextMode, genesisHash);
      const version = ++scopeStartVersion;
      await drainPendingEncryptedRoostDeletions();
      if (version !== scopeStartVersion) return {};
      const nextNativeRepoStorage = nativeRepoStorage === true;
      const previousWorkspace = state.workspace;
      if (
        workspaceId !== state.workspace ||
        userId !== state.userId ||
        nextNativeRepoStorage !== state.nativeRepoStorage ||
        nextMode !== (state.workspaceMode ?? 'plaintext')
      ) {
        forgetSettings();
        forgetShortcuts();
        ctx.stopSessionPrefetch?.();
        if (previousWorkspace) {
          await disposeEncryptedRoostReplicasForWorkspace(previousWorkspace);
        }
        await suspendAllMobileRoostReplicas();
        await ctx.disposeProviderOperations?.();
        await ctx.resetWorkspaceRepo?.();
      }
      if (version !== scopeStartVersion) return {};
      const scopeChanged =
        workspaceId !== state.workspace ||
        userId !== state.userId ||
        nextMode !== (state.workspaceMode ?? 'plaintext');
      if (scopeChanged) {
        catalogStartedForScope = '';
        ctx.stopPresence();
        stopSessions();
        resetSharedRpcReplies();
        resetPlainCodeCollab(state);
        clearDiffCursors();
        clearMachineControlNonceCaches();
        ctx.closeTodayPages?.();
        ctx.cancelLocalProjectBrowsers?.();
        state.workspaceReplica = undefined;
        state.pinSections = { sections: [], loaded: false };
      }
      ctx.e2ee?.onScopeChange(workspaceId, userId, nextMode, genesisHash);
      state.workspace = workspaceId;
      state.userId = userId;
      state.nativeRepoStorage = nextNativeRepoStorage;
      state.workspaceMode = nextMode;
      state.genesisHash = genesisHash;
      state.workspaceReadOnly = workspaceReadOnly === true;
      state.knownProjects = Object.entries(knownRepos ?? {}).map(
        ([id, repoFullName]) => ({ id, repoFullName }),
      );
      isForegroundActive = active;
      ctx.setForeground?.(active);
      ctx.e2ee?.setForeground(active);
      if (nextMode === 'e2ee') {
        // A slow network must not fail `start`, or the host restarts the runtime until
        // it gives up. A later unlock starts the catalog through `onUnlocked`.
        let timer: ReturnType<typeof setTimeout> | undefined;
        const e2eeState = await Promise.race([
          ctx.e2ee?.activateWorkspace(workspaceId, userId, genesisHash, {
            localFirst: true,
          }),
          new Promise<undefined>((resolve) => {
            timer = setTimeout(resolve, E2EE_START_WAIT_MS, undefined);
          }),
        ]).finally(() => clearTimeout(timer));
        if (version !== scopeStartVersion) return {};
        if (e2eeState?.state !== 'unlocked') {
          return {};
        }
      }
      startCatalogForActiveScope(
        workspaceId,
        userId,
        nextMode,
        scopeChanged,
        active,
      );
      return {};
    },
  );
  // Foreground: recalibrate and recompute time-derived Status view tiers.
  const refreshClock = () =>
    void ctx.syncClock?.().then((accepted) => {
      if (accepted) ctx.publish();
    });
  channel.handle('setActive', ({ active }) => {
    isForegroundActive = active;
    ctx.e2ee?.setForeground(active);
    if (!state.workspace) return {};
    ctx.setForeground?.(active);
    if (active) {
      refreshClock();
      ctx.publish();
      ctx.startPresence();
      ctx.reconnectWorkspaceRepo?.();
      resumeTailReaders();
      resumeSessions();
      traceSessionResume();
    } else {
      ctx.stopPresence();
      void suspendAllMobileRoostReplicas();
    }
    ctx.refreshSessionPrefetch?.();
    return {};
  });
  channel.handle('ping', () => {
    traceStalledReads();
    return {};
  });
  ctx.warmSession = (sessionId: string) => {
    if (!state.workspace) return;
    ctx.cancelSessionPrefetch?.(sessionId);
    traceHistory('warm', sessionId);
    void openSession(
      sessionId,
      state.workspace,
      getGrant,
      emitSession,
      markDispatch,
      false,
      resolveTarget(sessionId),
    );
    ctx.publishSubscriptions();
  };
  channel.handle(
    'openSession',
    async ({ sessionId, historyStart, historyAnchorId }) => {
      ctx.cancelSessionPrefetch?.(sessionId);
      traceHistory('open', sessionId);
      const result = openSession(
        sessionId,
        state.workspace,
        getGrant,
        emitSession,
        markDispatch,
        true,
        resolveTarget(sessionId),
        historyStart,
        historyAnchorId,
      );
      ctx.publishSubscriptions();
      await result;
      return {};
    },
  );
  channel.handle('loadOlderSession', async ({ sessionId }) => {
    await loadOlderSession(sessionId);
    return {};
  });
  channel.handle('closeSession', () => {
    closeSession();
    ctx.publishSubscriptions();
    ctx.refreshSessionPrefetch?.();
    return {};
  });
  channel.handle('releaseReserve', ({ sessionId }) => {
    releaseReserve(sessionId);
    ctx.publishSubscriptions();
    ctx.refreshSessionPrefetch?.();
    return {};
  });
  channel.handle(
    'restoreSessions',
    ({ ids, current, reserved, historyStart, historyAnchorId }) => {
      const { workspace } = state;
      for (const id of ids) {
        if (id === current || reserved.includes(id)) continue;
        ctx.cancelSessionPrefetch?.(id);
        traceHistory('restore', id);
        void openSession(
          id,
          workspace,
          getGrant,
          emitSession,
          markDispatch,
          false,
          resolveTarget(id),
        );
      }
      for (const id of reserved) {
        ctx.cancelSessionPrefetch?.(id);
        traceHistory('reserve', id);
        void ensureSession(
          id,
          workspace,
          getGrant,
          emitSession,
          markDispatch,
          resolveTarget(id),
        ).catch(() => {});
      }
      if (current) {
        ctx.cancelSessionPrefetch?.(current);
        traceHistory('current', current);
        void openSession(
          current,
          workspace,
          getGrant,
          emitSession,
          markDispatch,
          true,
          resolveTarget(current),
          historyStart,
          historyAnchorId,
        );
      } else closeSession();
      ctx.publishSubscriptions();
      ctx.refreshSessionPrefetch?.();
      return {};
    },
  );
}
