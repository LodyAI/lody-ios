import { machineMeta } from '../create-session';
import {
  fileDiff,
  listDirectory,
  readFile,
  readFileChunk,
  turnDiff,
  workspaceChanges,
} from '../files';
import { itemDetail } from '../session';
import { machineFor, type RuntimeContext } from './context.ts';

const boxed = (value: unknown) => (value === undefined ? undefined : { value });

export function registerContent(ctx: RuntimeContext) {
  const { channel, state } = ctx;
  channel.handle('itemDetail', async (args) => {
    const detail = await itemDetail(args);
    return {
      ...detail,
      rawInput: boxed(detail.rawInput),
      rawOutput: boxed(detail.rawOutput),
      options: Array.isArray(detail.options) ? detail.options : undefined,
      outcome: boxed(detail.outcome),
    };
  });
  channel.handle('turnDiff', (args) =>
    turnDiff(machineFor(ctx, args.sessionId, args.path), args),
  );
  channel.handle('workspaceChanges', (args) =>
    workspaceChanges(machineFor(ctx, args.sessionId, '/'), args),
  );
  channel.handle('fileDiff', (args) =>
    fileDiff(machineFor(ctx, args.sessionId, args.path), args),
  );
  channel.handle('readFile', (args) =>
    readFile(machineFor(ctx, args.sessionId, args.path), args),
  );
  channel.handle('readFileChunk', async (args) => {
    const files = machineFor(ctx, args.sessionId, args.path);
    const plainCtx = await files.plainV3?.context();
    const hasV3Files =
      files.e2eeV3Context?.capabilities.codeCollabV3E2eeFiles === 1 ||
      plainCtx?.capabilities.codeCollabV3StreamsFiles === 1;
    if (args.revision?.startsWith('cc3.') && !hasV3Files)
      return {
        status: 'error' as const,
        path: args.path,
        code: 'stale',
      };
    if (!supportsFileDownload(state, files.machineId) && !hasV3Files)
      return {
        status: 'error' as const,
        path: args.path,
        code: 'unsupported_protocol',
      };
    return readFileChunk(files, args);
  });
  channel.handle('listDir', async (args) => {
    if (args.workspaceId !== state.workspace)
      throw new Error('metadata_not_ready');
    const files = machineFor(ctx, args.sessionId, args.relativePath);
    return listDirectory(files, {
      sessionId: args.sessionId,
      relativePath: args.relativePath,
      userId: args.userId,
      cursor: args.cursor,
      limit: args.limit,
    });
  });
}

/** Machine meta `protocolCapabilities.sessionDirectoryListing` >= 1; missing means unsupported. */
export function listsSessionFolders(
  state: RuntimeContext['state'],
  machineId: string,
): boolean {
  const flock = state.metaReplica?.flock;
  if (!flock) return false;
  const capabilities = machineMeta(flock, machineId).protocolCapabilities;
  if (!capabilities || typeof capabilities !== 'object') return false;
  return (
    Number((capabilities as Record<string, unknown>).sessionDirectoryListing) >=
    1
  );
}

/** Machine meta `protocolCapabilities.fileDownload` >= 1; missing means unsupported. */
export function supportsFileDownload(
  state: RuntimeContext['state'],
  machineId: string,
): boolean {
  const flock = state.metaReplica?.flock;
  if (!flock) return false;
  const capabilities = machineMeta(flock, machineId).protocolCapabilities;
  if (!capabilities || typeof capabilities !== 'object') return false;
  return Number((capabilities as Record<string, unknown>).fileDownload) >= 1;
}
