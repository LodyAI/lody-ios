import { serverClock } from '../server-clock.ts';
import {
  applyStatusViewWrites,
  pinSectionRows,
  planCommand,
  snoozePresets,
} from '../status-view.ts';
import {
  applyParentConversation,
  parentConversationCandidates,
} from '../session-parent.ts';
import {
  flushCatalogPublish,
  projectMetaReplica,
  type RuntimeContext,
} from './context.ts';

export function registerStatusView(ctx: RuntimeContext) {
  const { channel, state } = ctx;
  let statusWriteChain: Promise<void> = Promise.resolve();
  const serializeStatusWrite = <T>(fn: () => Promise<T>): Promise<T> => {
    const run = statusWriteChain.then(fn, fn);
    statusWriteChain = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  };
  channel.handle('statusViewCommand', ({ workspaceId, command, scope }) =>
    serializeStatusWrite(async () => {
      if (workspaceId !== state.workspace) throw new Error('workspace_changed');
      if (state.workspaceMode === 'e2ee') {
        ctx.e2ee?.requireUnlocked(workspaceId);
      }
      const meta = state.metaReplica;
      const sources = ctx.statusSources();
      if (!meta || state.unhealthy.has('meta') || !sources)
        throw new Error('metadata_not_ready');
      const workspace = state.workspaceReplica;
      const created = workspace?.missing === true;
      const writes = planCommand(sources, command, scope);
      const count = await applyStatusViewWrites(
        writes,
        meta,
        workspace,
        (replica) =>
          ctx.discardReplica(
            replica,
            replica === 'meta' ? meta.flock : workspace!.flock,
          ),
      );
      if (!count) return { writes: 0 };
      // The first section created the settings stream: read it now rather
      // than after the missing-stream retry delay.
      if (created && workspace?.missing === false) ctx.refreshWorkspace();
      // Show the result before the stream reads it back.
      const sessionRooms = [
        ...new Set(
          writes.flatMap((write) =>
            write.type === 'session' ? [`session-${write.sessionId}`] : [],
          ),
        ),
      ];
      if (sessionRooms.length > 0) {
        projectMetaReplica(ctx, meta, sessionRooms);
      }
      const hasSectionWrites = writes.some((w) => w.type !== 'session');
      if (hasSectionWrites && workspace) {
        const liveWorkspace = state.workspaceReplica;
        if (
          liveWorkspace &&
          liveWorkspace !== workspace &&
          state.workspace === workspaceId &&
          !liveWorkspace.missing
        ) {
          liveWorkspace.flock.importFile(workspace.flock.exportFile());
        }
        if (state.workspace === workspaceId && state.workspaceReplica) {
          state.pinSections = {
            sections: pinSectionRows(
              state.workspaceReplica.flock.scan({
                prefix: ['pinSection'],
                includeRaw: false,
              }),
            ),
            loaded: true,
          };
        }
      }
      flushCatalogPublish(ctx);
      return { writes: count };
    }),
  );
  channel.handle('snoozePresets', () => snoozePresets(serverClock.now()));
  channel.handle(
    'setParentConversation',
    ({ workspaceId, sessionId, parentConversationId }) =>
      serializeStatusWrite(async () => {
        if (workspaceId !== state.workspace)
          throw new Error('workspace_changed');
        if (state.workspaceMode === 'e2ee') {
          ctx.e2ee?.requireUnlocked(workspaceId);
        }
        const meta = state.metaReplica;
        const sources = ctx.statusSources();
        if (!meta || state.unhealthy.has('meta') || !sources)
          throw new Error('metadata_not_ready');
        const writes = await applyParentConversation(
          sources,
          meta,
          sessionId,
          parentConversationId,
        );
        projectMetaReplica(ctx, meta, [`session-${sessionId}`]);
        flushCatalogPublish(ctx);
        return { writes };
      }),
  );
  channel.handle(
    'parentConversationCandidates',
    ({ workspaceId, sessionId }) => {
      if (workspaceId !== state.workspace) throw new Error('workspace_changed');
      const sources = ctx.statusSources();
      if (!sources) throw new Error('metadata_not_ready');
      return {
        ids: parentConversationCandidates(
          sessionId,
          sources.catalog.sessions,
        ).map((session) => session.id),
      };
    },
  );
}
