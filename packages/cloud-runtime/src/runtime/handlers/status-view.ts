import { projectRows } from '../../protocol/catalog.ts';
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
import type { RuntimeContext } from './context.ts';

export function registerStatusView(ctx: RuntimeContext) {
  const { channel, state } = ctx;
  channel.handle(
    'statusViewCommand',
    async ({ workspaceId, command, scope }) => {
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
      if (state.metaReplica === meta && sessionRooms.length > 0) {
        if (ctx.projectMetaRooms)
          ctx.projectMetaRooms(meta.flock, sessionRooms);
        else if (ctx.projectMeta) ctx.projectMeta(meta.flock);
        else
          state.catalogs.set(
            'meta',
            projectRows(meta.flock.scan({ includeRaw: false }), 'meta'),
          );
      }
      if (workspace && state.workspaceReplica === workspace)
        state.pinSections = {
          sections: pinSectionRows(
            workspace.flock.scan({ prefix: ['pinSection'], includeRaw: false }),
          ),
          loaded: true,
        };
      ctx.publish();
      return { writes: count };
    },
  );
  channel.handle('snoozePresets', () => snoozePresets(serverClock.now()));
  channel.handle(
    'setParentConversation',
    async ({ workspaceId, sessionId, parentConversationId }) => {
      if (workspaceId !== state.workspace) throw new Error('workspace_changed');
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
      if (state.metaReplica === meta) {
        if (ctx.projectMetaRooms)
          ctx.projectMetaRooms(meta.flock, [`session-${sessionId}`]);
        else if (ctx.projectMeta) ctx.projectMeta(meta.flock);
        else
          state.catalogs.set(
            'meta',
            projectRows(meta.flock.scan({ includeRaw: false }), 'meta'),
          );
      }
      ctx.publish();
      return { writes };
    },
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
