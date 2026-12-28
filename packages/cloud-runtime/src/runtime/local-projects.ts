import { type Flock } from '@loro-dev/flock-wasm/base64';
import { ContractError } from './channel.ts';
import { clientFor } from './session';
import { machineRpc } from './machine-rpc';
import { stageFlockAppend } from './flock-stage.ts';
import type { Project } from '../models/catalog.ts';

type Grant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  attachmentToken?: string;
}>;
export type DirectoryEntry = {
  name: string;
  absolutePath: string;
  error?: string;
  isGit?: boolean;
  hidden?: boolean;
  registeredProjectId?: string;
};
export type Directory = {
  path: string;
  parentPath: string | null;
  entries: DirectoryEntry[];
  truncated: boolean;
  nextCursor?: string;
};
export type DirectoryRoots = {
  platform: 'darwin' | 'linux' | 'win32';
  pathSeparator: '/' | '\\';
  homeDir: string;
  drives?: string[];
};
export type RegisteredProject = Project & {
  alreadyRegistered?: boolean;
};

const VALID_ERROR_CODE = /^[a-z][a-z0-9_]*$/;

export function isValidNewFolderName(name: string): boolean {
  if (
    !name ||
    name.length > 255 ||
    name !== name.trim() ||
    name === '.' ||
    name === '..' ||
    name.includes('/') ||
    name.includes('\\')
  ) {
    return false;
  }
  for (let i = 0; i < name.length; i += 1) {
    if (name.charCodeAt(i) < 32) return false;
  }
  return true;
}

export async function projectControl(
  workspaceId: string,
  machineId: string,
  request: Record<string, unknown>,
  getGrant: Grant,
  signal: AbortSignal,
) {
  // list-roots is machine-scoped. The daemon drops unknown fields before
  // dispatch, so its workspace belongs only on the outer RPC envelope.
  const target =
    request.type === 'local-project/list-roots'
      ? { type: request.type, machineId }
      : { ...request, workspaceId, machineId };
  let reply: Awaited<ReturnType<typeof machineRpc>>;
  try {
    reply = await machineRpc(
      workspaceId,
      machineId,
      'local-project/control',
      { request: target },
      getGrant,
      signal,
    );
  } catch (error) {
    if (error instanceof Error && error.name === 'TimeoutError')
      throw new ContractError('timeout', true, error.message);
    throw error;
  }
  const result = reply.result as
    | {
        ok?: boolean;
        type?: string;
        error?: string;
        message?: string;
        result?: unknown;
      }
    | undefined;
  if (reply.error || !result?.ok) {
    const rawCode =
      typeof result?.error === 'string' && VALID_ERROR_CODE.test(result.error)
        ? result.error
        : typeof reply.error?.code === 'string' &&
            VALID_ERROR_CODE.test(reply.error.code)
          ? reply.error.code
          : 'project_request_failed';
    throw new ContractError(
      rawCode,
      false,
      reply.error?.message ?? result?.message ?? rawCode,
    );
  }
  if (result.type !== request.type)
    throw new ContractError('invalid_project_response');
  return result.result as Record<string, unknown>;
}

export function rootsResult(value: Record<string, unknown>): DirectoryRoots {
  const platform = value.platform;
  const pathSeparator = value.pathSeparator;
  if (
    (platform !== 'darwin' && platform !== 'linux' && platform !== 'win32') ||
    (pathSeparator !== '/' && pathSeparator !== '\\') ||
    typeof value.homeDir !== 'string' ||
    !value.homeDir
  )
    throw new ContractError('invalid_roots');
  const drives = Array.isArray(value.drives)
    ? value.drives.filter(
        (drive): drive is string =>
          typeof drive === 'string' && drive.length > 0,
      )
    : undefined;
  return {
    platform,
    pathSeparator,
    homeDir: value.homeDir,
    ...(drives && drives.length > 0 ? { drives } : {}),
  };
}

export function directoryResult(value: Record<string, unknown>): Directory {
  if (
    typeof value.path !== 'string' ||
    !value.path ||
    !Array.isArray(value.entries) ||
    !(value.parentPath === null || typeof value.parentPath === 'string') ||
    (value.truncated &&
      (typeof value.nextCursor !== 'string' || !value.nextCursor))
  )
    throw new ContractError('invalid_directory');
  return {
    path: value.path,
    parentPath: value.parentPath as string | null,
    entries: value.entries.map((entry) => {
      if (
        !entry ||
        typeof entry.name !== 'string' ||
        typeof entry.absolutePath !== 'string'
      )
        throw new ContractError('invalid_directory');
      const hints =
        entry.hints &&
        typeof entry.hints === 'object' &&
        !Array.isArray(entry.hints)
          ? (entry.hints as Record<string, unknown>)
          : undefined;
      return {
        name: entry.name,
        absolutePath: entry.absolutePath,
        ...(entry.error ? { error: String(entry.error) } : {}),
        ...(hints?.git === true ? { isGit: true } : {}),
        ...(entry.hidden === true ? { hidden: true } : {}),
        ...(typeof entry.registeredProjectId === 'string' &&
        entry.registeredProjectId
          ? { registeredProjectId: entry.registeredProjectId }
          : {}),
      };
    }),
    truncated: !!value.truncated,
    nextCursor:
      typeof value.nextCursor === 'string' ? value.nextCursor : undefined,
  };
}

export function createdDirectoryResult(value: Record<string, unknown>): {
  path: string;
} {
  if (typeof value.path !== 'string' || !value.path)
    throw new ContractError('invalid_directory');
  return { path: value.path };
}

// Invariant: a lost Flock append ACK must never be replayed until the synced
// machine replica confirms the project row exists and is visible.
const uncertain = new Set<string>();
export async function registerProject(
  workspaceId: string,
  machineId: string,
  prepared: Record<string, unknown>,
  flock: Flock,
  getGrant: Grant,
  signal: AbortSignal,
): Promise<RegisteredProject> {
  const { localProjectId, name, rootPath } = prepared;
  if (
    typeof localProjectId !== 'string' ||
    !localProjectId ||
    typeof name !== 'string' ||
    !name ||
    typeof rootPath !== 'string' ||
    !rootPath
  )
    throw new ContractError('invalid_project_response');
  const project = (
    value: Record<string, unknown>,
    alreadyRegistered = false,
  ): RegisteredProject => {
    if (typeof value.name !== 'string' || typeof value.rootPath !== 'string')
      throw new ContractError('invalid_project');
    return {
      id: `${machineId}:local:${localProjectId}`,
      machineId,
      name: value.name,
      rootPath: value.rootPath,
      ...(alreadyRegistered ? { alreadyRegistered: true } : {}),
    };
  };
  if (flock.get(['cmd', 'deleteLocalProject', localProjectId]) !== undefined)
    throw new ContractError('project_removal_pending');
  const existing = flock.get(['localProject', localProjectId]) as
    Record<string, unknown> | undefined;
  const key = `${workspaceId}:${machineId}:${localProjectId}`;
  const commitLocalProject = async (
    record: Record<string, unknown>,
  ): Promise<RegisteredProject> => {
    if (uncertain.has(key)) throw new ContractError('project_write_unknown');
    const client = await clientFor(`${workspaceId}:mf:${machineId}`, getGrant);
    signal.throwIfAborted();
    uncertain.add(key);
    try {
      await stageFlockAppend(flock, client, (staged) => {
        staged.set(
          ['localProject', localProjectId],
          record as Parameters<Flock['set']>[1],
        );
      });
    } catch {
      throw new ContractError('project_write_unknown');
    }
    uncertain.delete(key);
    return project(record, false);
  };
  if (existing) {
    if (existing.standaloneVisible === false) {
      return commitLocalProject({ ...existing, standaloneVisible: true });
    }
    uncertain.delete(key);
    return project(existing, true);
  }
  if (prepared.alreadyRegistered)
    throw new ContractError('project_sync_pending');
  const now = Date.now();
  return commitLocalProject({
    id: localProjectId,
    name,
    rootPath,
    createdAtMs: now,
    lastOpenedAtMs: now,
  });
}
