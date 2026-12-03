import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc } from 'loro-crdt/base64';
import type {
  IncompleteRecoveryStore,
  JsonObject,
  RemoteCursor,
  RemoteCursorStore,
} from '@loro-dev/streams-crdt';
import type {
  LoadedFlockReplica,
  StorageAdapter,
  StorageSavePayload,
} from 'loro-repo';
import { z } from 'zod';
import type {
  RepoStorageParams,
  RepoStorageResult,
  RepoStorageWriteItem,
} from '../contract/repo-storage.ts';

export type NativeRepoStorageCall = (
  params: RepoStorageParams,
) => Promise<RepoStorageResult>;

export class NativeSqliteStorageError extends Error {
  readonly code: string;
  constructor(code: string, message: string, cause?: unknown) {
    super(message, cause !== undefined ? { cause } : undefined);
    this.name = 'NativeSqliteStorageError';
    this.code = code;
  }
}

const BASE64_CHUNK_SIZE = 8192;
const DIGEST_CACHE_LIMIT = 1024;
const FLOCK_FILE_MAGIC_V1 = [70, 76, 79, 75] as const;
const FLOCK_FILE_MAGIC_V2 = [70, 76, 75, 50] as const;
const DEFAULT_FLOCK_FILE_EXPORT_BUDGET_MS = 8;
const PENDING_UPDATES_SYMBOL = Symbol.for(
  'loro-repo.document-pending-updates.v1',
);
const IMPORT_COMPLETENESS_SYMBOL = Symbol.for(
  'loro-repo.document-import-completeness.v1',
);

const textDecoder = new TextDecoder();

const incompleteRecoverySchema = z.object({
  streamUrl: z.string().url(),
  observedTailOffset: z.string().min(1),
  observedSnapshotOffset: z.string().nullable(),
  attempts: z.number().int().nonnegative(),
  updatedAtMs: z.number().finite(),
});

export function bytesToBase64(bytes: Uint8Array): string {
  if (bytes.byteLength === 0) return '';
  let binary = '';
  for (let offset = 0; offset < bytes.byteLength; offset += BASE64_CHUNK_SIZE) {
    const end = Math.min(offset + BASE64_CHUNK_SIZE, bytes.byteLength);
    binary += String.fromCharCode(...bytes.subarray(offset, end));
  }
  return btoa(binary);
}

export function base64ToBytes(encoded: string): Uint8Array {
  if (!encoded) return new Uint8Array(0);
  const binary = atob(encoded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

function matchesMagic(
  bytes: Uint8Array,
  magic: readonly [number, number, number, number],
): boolean {
  if (bytes.length < 4) return false;
  return (
    bytes[0] === magic[0] &&
    bytes[1] === magic[1] &&
    bytes[2] === magic[2] &&
    bytes[3] === magic[3]
  );
}

function isFlockFile(bytes: Uint8Array): boolean {
  return (
    matchesMagic(bytes, FLOCK_FILE_MAGIC_V2) ||
    matchesMagic(bytes, FLOCK_FILE_MAGIC_V1)
  );
}

function isCurrentFlockSnapshotFormat(bytes: Uint8Array): boolean {
  return matchesMagic(bytes, FLOCK_FILE_MAGIC_V2);
}

function isJsonObject(value: unknown): value is JsonObject {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function normalizeRemoteCursor(value: unknown): RemoteCursor | undefined {
  if (!isJsonObject(value)) return undefined;
  const { streamUrl, nextOffset, updatedAtMs, serverLowerBoundVersion } = value;
  if (
    typeof streamUrl !== 'string' ||
    typeof nextOffset !== 'string' ||
    typeof updatedAtMs !== 'number' ||
    !isJsonObject(serverLowerBoundVersion)
  ) {
    return undefined;
  }
  return {
    streamUrl,
    nextOffset,
    updatedAtMs,
    serverLowerBoundVersion,
  };
}

function parseCheckpointCursors(cursorsJson: string): RemoteCursor[] {
  try {
    const parsed = JSON.parse(cursorsJson);
    if (!Array.isArray(parsed)) return [];
    const cursors: RemoteCursor[] = [];
    for (const item of parsed) {
      const normalized = normalizeRemoteCursor(item);
      if (normalized) cursors.push(normalized);
    }
    return cursors;
  } catch {
    return [];
  }
}

function applyStoredDocUpdates(doc: LoroDoc, updates: Uint8Array[]): boolean {
  const unresolved = new Map<string, Array<{ start: number; end: number }>>();
  for (const bytes of updates) {
    const status = doc.import(bytes);
    if (status.pending) {
      for (const [peer, span] of status.pending) {
        const key = String(peer);
        const spans = unresolved.get(key) ?? [];
        spans.push(span);
        unresolved.set(key, spans);
      }
    }
    for (const [peer, applied] of status.success) {
      const key = String(peer);
      const existing = unresolved.get(key);
      if (!existing) continue;
      const remaining: Array<{ start: number; end: number }> = [];
      for (const span of existing) {
        if (applied.end <= span.start || applied.start >= span.end) {
          remaining.push(span);
        } else {
          if (span.start < applied.start) {
            remaining.push({ start: span.start, end: applied.start });
          }
          if (applied.end < span.end) {
            remaining.push({ start: applied.end, end: span.end });
          }
        }
      }
      if (remaining.length > 0) unresolved.set(key, remaining);
      else unresolved.delete(key);
    }
  }
  const complete = unresolved.size === 0;
  const tagged = doc as unknown as Record<symbol, unknown>;
  tagged[IMPORT_COMPLETENESS_SYMBOL] = complete;
  tagged[PENDING_UPDATES_SYMBOL] = complete
    ? []
    : updates.map((bytes) => bytes.slice());
  return complete;
}

function mergeFlockChunk(
  flock: Flock | undefined,
  bytes: Uint8Array,
): { flock: Flock; format: 'file' | 'json' } {
  if (isFlockFile(bytes)) {
    const target = flock ?? new Flock();
    target.importFile(bytes);
    return { flock: target, format: 'file' };
  }
  const bundle = JSON.parse(textDecoder.decode(bytes));
  const target = flock ?? new Flock();
  target.importJson(bundle);
  return { flock: target, format: 'json' };
}

type HydratedFlockState = {
  flock: Flock;
  needsCompaction: boolean;
  hadSnapshot: boolean;
  snapshotDigest: string | undefined;
  maxUpdateId: number;
};

function hydrateFlockRows(
  flockDocId: string | undefined,
  snapshotBase64: string | undefined,
  snapshotDigest: string | undefined,
  updateRows: ReadonlyArray<{ id: number; data: string }>,
): HydratedFlockState | undefined {
  const baseSnapshot = snapshotBase64
    ? base64ToBytes(snapshotBase64)
    : undefined;
  const updates = updateRows.map((row) => base64ToBytes(row.data));
  if (!baseSnapshot && updates.length === 0) return undefined;

  let flock: Flock | undefined;
  let loadedJsonUpdate = false;
  let baseUpdateIndex = -1;

  try {
    if (baseSnapshot) {
      const merged = mergeFlockChunk(undefined, baseSnapshot);
      flock = merged.flock;
      if (merged.format === 'json') loadedJsonUpdate = true;
    } else {
      baseUpdateIndex = updates.findIndex((bytes) => isFlockFile(bytes));
      if (baseUpdateIndex >= 0) {
        flock = new Flock();
        flock.importFile(updates[baseUpdateIndex]);
      }
    }
    for (let index = 0; index < updates.length; index += 1) {
      if (index === baseUpdateIndex) continue;
      const merged = mergeFlockChunk(flock, updates[index]);
      flock = merged.flock;
      if (merged.format === 'json') loadedJsonUpdate = true;
    }
  } catch (error) {
    const label =
      flockDocId === undefined
        ? 'Failed to hydrate metadata snapshot'
        : `Failed to hydrate Flock document "${flockDocId}"`;
    throw new Error(label, { cause: error });
  }

  if (!flock) return undefined;

  const rewriteSnapshot =
    baseSnapshot !== undefined && !isCurrentFlockSnapshotFormat(baseSnapshot);
  const needsCompaction =
    updates.length > 0 ||
    rewriteSnapshot ||
    (flockDocId === undefined && loadedJsonUpdate);

  let maxUpdateId = 0;
  for (const row of updateRows) {
    if (row.id > maxUpdateId) maxUpdateId = row.id;
  }

  return {
    flock,
    needsCompaction,
    hadSnapshot: snapshotBase64 !== undefined,
    snapshotDigest,
    maxUpdateId,
  };
}

async function exportFlockFileSnapshot(flock: Flock): Promise<Uint8Array> {
  const incremental = (
    flock as unknown as {
      exportFileV2Incremental?: (options: {
        budgetMs: number;
      }) => Promise<Uint8Array>;
    }
  ).exportFileV2Incremental;
  if (typeof incremental === 'function') {
    return await incremental.call(flock, {
      budgetMs: DEFAULT_FLOCK_FILE_EXPORT_BUDGET_MS,
    });
  }
  return flock.exportFile();
}

function extractHostErrorCode(error: unknown): string {
  if (error && typeof error === 'object') {
    const code = (error as { code?: unknown }).code;
    if (typeof code === 'string' && code.length > 0) return code;
  }
  return 'native_storage_error';
}

function wrapStorageError(operation: string, error: unknown): never {
  const code = extractHostErrorCode(error);
  if (code === 'stale_checkpoint') {
    throw new Error('Checkpoint belongs to a deleted Flock replica', {
      cause: error,
    });
  }
  if (code === 'workspace_changed' || code === 'runtime_replaced') {
    throw error instanceof Error ? error : new Error(code);
  }
  throw new NativeSqliteStorageError(
    code,
    `Native SQLite repo storage failed (${operation}: ${code})`,
    error,
  );
}

/**
 * LoroRepo persistence backed by native iOS SQLite via the host↔runtime contract.
 * Exposes `storage` (StorageAdapter with atomic replica-bound checkpoints),
 * `cursorStore` (RemoteCursorStore for LoroDoc sessions), and
 * `incompleteRecoveryStore` (IncompleteRecoveryStore).
 */
export class NativeSqliteRepoStore {
  private readonly accountId: string;
  private readonly workspaceId: string;
  private readonly callHost: NativeRepoStorageCall;
  private readonly onWriteFailure?: (error: unknown) => void;
  private readonly docSnapshotDigests = new Map<string, string>();
  private readonly compactionTimers = new Set<ReturnType<typeof setTimeout>>();
  private metaSnapshotDigest: string | undefined;
  private closed = false;

  readonly storage: StorageAdapter;
  readonly cursorStore: RemoteCursorStore<JsonObject>;
  readonly incompleteRecoveryStore: IncompleteRecoveryStore;

  constructor(options: {
    accountId: string;
    workspaceId: string;
    callHost: NativeRepoStorageCall;
    onWriteFailure?: (error: unknown) => void;
  }) {
    this.accountId = options.accountId;
    this.workspaceId = options.workspaceId;
    this.callHost = options.callHost;
    this.onWriteFailure = options.onWriteFailure;
    this.storage = this.createStorageAdapter();
    this.cursorStore = this.createCursorStore();
    this.incompleteRecoveryStore = this.createIncompleteRecoveryStore();
  }

  close(): void {
    this.closed = true;
    for (const timer of this.compactionTimers) clearTimeout(timer);
    this.compactionTimers.clear();
    this.docSnapshotDigests.clear();
    this.metaSnapshotDigest = undefined;
  }

  private ensureOpen(): void {
    if (this.closed) {
      throw new Error('NativeSqliteRepoStore has been closed');
    }
  }

  private async invoke(
    params: RepoStorageParams,
    isWrite: boolean,
  ): Promise<RepoStorageResult> {
    this.ensureOpen();
    try {
      return await this.callHost(params);
    } catch (error) {
      try {
        wrapStorageError(params.operation, error);
      } catch (wrapped) {
        if (isWrite) {
          this.onWriteFailure?.(wrapped);
        }
        throw wrapped;
      }
    }
  }

  private cacheDocDigest(docId: string, digest: string): void {
    this.docSnapshotDigests.delete(docId);
    this.docSnapshotDigests.set(docId, digest);
    if (this.docSnapshotDigests.size > DIGEST_CACHE_LIMIT) {
      const oldest = this.docSnapshotDigests.keys().next().value;
      if (oldest !== undefined) this.docSnapshotDigests.delete(oldest);
    }
  }

  private createStorageAdapter(): StorageAdapter {
    return {
      docCursorIndex: {
        load: async (docId) => {
          const result = await this.invoke(
            {
              operation: 'docCursorIndexLoad',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              docId,
            },
            false,
          );
          return result.urls ?? [];
        },
        add: async (docId, streamUrl) => {
          await this.invoke(
            {
              operation: 'docCursorIndexAdd',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              docId,
              streamUrl,
            },
            true,
          );
        },
        delete: async (docId) => {
          await this.invoke(
            {
              operation: 'docCursorIndexDelete',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              docId,
            },
            true,
          );
        },
      },
      save: async (payload) => this.savePayloads([payload]),
      saveMany: async (payloads) => this.savePayloads(payloads),
      compactMeta: async () => {
        await this.loadMeta();
      },
      compactFlockDoc: async (flockDocId) => {
        await this.loadFlockDoc(flockDocId);
      },
      loadDoc: async (docId) => this.loadDoc(docId),
      loadFlockDoc: async (flockDocId) =>
        (await this.loadFlockDoc(flockDocId)) as unknown as Awaited<
          ReturnType<NonNullable<StorageAdapter['loadFlockDoc']>>
        >,
      deleteDoc: async (docId) => {
        await this.invoke(
          {
            operation: 'deleteDoc',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            docId,
          },
          true,
        );
        this.docSnapshotDigests.delete(docId);
      },
      deleteFlockDoc: async (flockDocId) => {
        await this.invoke(
          {
            operation: 'deleteFlockDoc',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            flockDocId,
          },
          true,
        );
      },
      loadMeta: async () =>
        (await this.loadMeta()) as unknown as Awaited<
          ReturnType<StorageAdapter['loadMeta']>
        >,
      loadMetaReplica: async () => this.loadReplica(undefined),
      loadFlockDocReplica: async (flockDocId) => this.loadReplica(flockDocId),
      close: () => this.close(),
    };
  }

  private async encodeWriteItem(
    payload: StorageSavePayload,
  ): Promise<RepoStorageWriteItem> {
    switch (payload.type) {
      case 'doc-snapshot': {
        let bytes = payload.snapshot;
        let expectedDigest = this.docSnapshotDigests.get(payload.docId);
        if (expectedDigest === undefined) {
          const existing = await this.invoke(
            {
              operation: 'loadDoc',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              docId: payload.docId,
            },
            false,
          );
          if (existing.snapshot) {
            const doc = LoroDoc.fromSnapshot(base64ToBytes(existing.snapshot));
            try {
              doc.import(bytes);
              bytes = doc.export({ mode: 'snapshot' });
            } finally {
              doc.free();
            }
            expectedDigest = existing.snapshotDigest;
          }
        }
        return {
          type: 'doc-snapshot',
          docId: payload.docId,
          data: bytesToBase64(bytes),
          ...(expectedDigest ? { expectedDigest } : {}),
        };
      }
      case 'doc-update':
        return {
          type: 'doc-update',
          docId: payload.docId,
          data: bytesToBase64(payload.update),
        };
      case 'flock-doc-snapshot':
        return {
          type: 'flock-doc-snapshot',
          flockDocId: payload.flockDocId,
          data: bytesToBase64(payload.snapshot),
        };
      case 'flock-doc-update':
        return {
          type: 'flock-doc-update',
          flockDocId: payload.flockDocId,
          data: bytesToBase64(payload.update),
        };
      case 'meta-snapshot':
        return {
          type: 'meta-snapshot',
          data: bytesToBase64(payload.snapshot),
          ...(this.metaSnapshotDigest
            ? { expectedDigest: this.metaSnapshotDigest }
            : {}),
        };
      case 'meta-update':
        return {
          type: 'meta-update',
          data: bytesToBase64(payload.update),
        };
    }
  }

  private async savePayloads(
    payloads: readonly StorageSavePayload[],
  ): Promise<void> {
    if (payloads.length === 0) return;
    const encoded: RepoStorageWriteItem[] = [];
    for (const payload of payloads) {
      encoded.push(await this.encodeWriteItem(payload));
    }
    try {
      const result = await this.invoke(
        {
          operation: 'saveMany',
          workspaceId: this.workspaceId,
          accountId: this.accountId,
          payloads: encoded,
        },
        true,
      );
      if (result.digests) {
        for (const [key, digest] of Object.entries(result.digests)) {
          if (key === 'meta') {
            this.metaSnapshotDigest = digest;
          } else if (key.startsWith('doc:')) {
            this.cacheDocDigest(key.slice(4), digest);
          }
        }
      }
    } catch (error) {
      this.docSnapshotDigests.clear();
      this.metaSnapshotDigest = undefined;
      throw error;
    }
  }

  private async loadDoc(docId: string): Promise<LoroDoc | undefined> {
    const result = await this.invoke(
      {
        operation: 'loadDoc',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        docId,
      },
      false,
    );
    const updateRows = result.updates ?? [];
    if (!result.snapshot && updateRows.length === 0) return undefined;
    const baseBytes = result.snapshot
      ? base64ToBytes(result.snapshot)
      : undefined;
    const doc = baseBytes ? LoroDoc.fromSnapshot(baseBytes) : new LoroDoc();
    if (updateRows.length === 0) {
      if (result.snapshotDigest) {
        this.cacheDocDigest(docId, result.snapshotDigest);
      }
      return doc;
    }
    let maxId = 0;
    const updateBytes: Uint8Array[] = [];
    for (const row of updateRows) {
      if (row.id > maxId) maxId = row.id;
      updateBytes.push(base64ToBytes(row.data));
    }
    const complete = applyStoredDocUpdates(doc, updateBytes);
    if (!complete) return doc;
    const consolidated = doc.export({ mode: 'snapshot' });
    const saved = await this.invoke(
      {
        operation: 'saveDocSnapshot',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        docId,
        snapshot: bytesToBase64(consolidated),
        deleteUpdatesUpTo: maxId,
      },
      true,
    );
    if (saved.snapshotDigest) {
      this.cacheDocDigest(docId, saved.snapshotDigest);
    }
    return doc;
  }

  private async compactLoaded(
    flockDocId: string | undefined,
    state: HydratedFlockState,
  ): Promise<void> {
    const consolidated = await exportFlockFileSnapshot(state.flock);
    const result = await this.invoke(
      {
        operation: 'compactFlock',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        ...(flockDocId !== undefined ? { flockDocId } : {}),
        hadSnapshot: state.hadSnapshot,
        ...(state.snapshotDigest !== undefined
          ? { expectedDigest: state.snapshotDigest }
          : {}),
        maxUpdateId: state.maxUpdateId,
        snapshot: bytesToBase64(consolidated),
      },
      true,
    );
    if (flockDocId === undefined && result.applied && result.snapshotDigest) {
      this.metaSnapshotDigest = result.snapshotDigest;
    }
  }

  private async loadMeta(): Promise<Flock | undefined> {
    const result = await this.invoke(
      {
        operation: 'captureReplica',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        createCheckpoint: false,
      },
      false,
    );
    const state = hydrateFlockRows(
      undefined,
      result.snapshot,
      result.snapshotDigest,
      result.updates ?? [],
    );
    if (!state) return undefined;
    if (state.needsCompaction) {
      await this.compactLoaded(undefined, state);
    } else if (result.snapshotDigest) {
      this.metaSnapshotDigest = result.snapshotDigest;
    }
    return state.flock;
  }

  private async loadFlockDoc(flockDocId: string): Promise<Flock | undefined> {
    const result = await this.invoke(
      {
        operation: 'captureReplica',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        flockDocId,
        createCheckpoint: false,
      },
      false,
    );
    const state = hydrateFlockRows(
      flockDocId,
      result.snapshot,
      result.snapshotDigest,
      result.updates ?? [],
    );
    if (!state) return undefined;
    if (state.needsCompaction) {
      await this.compactLoaded(flockDocId, state);
    }
    return state.flock;
  }

  private async loadReplica(
    flockDocId: string | undefined,
  ): Promise<LoadedFlockReplica> {
    const result = await this.invoke(
      {
        operation: 'captureReplica',
        workspaceId: this.workspaceId,
        accountId: this.accountId,
        ...(flockDocId !== undefined ? { flockDocId } : {}),
        createCheckpoint: true,
      },
      false,
    );
    const checkpoint = result.checkpoint;
    if (!checkpoint) {
      throw new NativeSqliteStorageError(
        'missing_checkpoint',
        'Native SQLite captureReplica returned no checkpoint record',
      );
    }
    const state = hydrateFlockRows(
      flockDocId,
      result.snapshot,
      result.snapshotDigest,
      result.updates ?? [],
    );
    if (state && flockDocId === undefined && result.snapshotDigest) {
      this.metaSnapshotDigest = result.snapshotDigest;
    }
    if (state?.needsCompaction) {
      if (flockDocId === undefined && state.hadSnapshot) {
        // Defer multi-MB :meta compaction off the cold/warm startup critical path;
        // compactFlock uses snapshot_digest CAS so concurrent writes stay safe.
        const timer = setTimeout(() => {
          this.compactionTimers.delete(timer);
          if (this.closed) return;
          void this.compactLoaded(undefined, state).catch(() => {});
        }, 2_000);
        this.compactionTimers.add(timer);
      } else {
        await this.compactLoaded(flockDocId, state).catch(() => {});
      }
    }

    const cursors = new Map<string, RemoteCursor>(
      parseCheckpointCursors(checkpoint.cursorsJson).map((cursor) => [
        cursor.streamUrl,
        cursor,
      ]),
    );
    const generation = checkpoint.generation;
    let tail: Promise<void> = Promise.resolve();

    const commit = (streamUrl: string, cursor: RemoteCursor | undefined) => {
      const task = tail.then(async () => {
        if (this.closed) {
          throw new Error('Checkpoint storage has been closed');
        }
        await this.invoke(
          {
            operation: 'writeCheckpoint',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            ...(flockDocId !== undefined ? { flockDocId } : {}),
            generation,
            streamUrl,
            ...(cursor ? { cursorJson: JSON.stringify(cursor) } : {}),
          },
          true,
        );
        if (cursor) cursors.set(streamUrl, cursor);
        else cursors.delete(streamUrl);
      });
      tail = task.catch(() => {});
      return task;
    };

    const checkpointStore: RemoteCursorStore<JsonObject> = {
      load: async (streamUrl) => {
        const found = cursors.get(streamUrl);
        return found ? structuredClone(found) : null;
      },
      save: (cursor) => commit(cursor.streamUrl, structuredClone(cursor)),
      delete: (streamUrl) => commit(streamUrl, undefined),
    };

    return {
      flock: (state?.flock ??
        new Flock()) as unknown as LoadedFlockReplica['flock'],
      checkpointStore,
    };
  }

  private createCursorStore(): RemoteCursorStore<JsonObject> {
    return {
      load: async (streamUrl) => {
        const result = await this.invoke(
          {
            operation: 'loadCursor',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            streamUrl,
          },
          false,
        );
        if (!result.cursorJson) return null;
        try {
          const normalized = normalizeRemoteCursor(
            JSON.parse(result.cursorJson),
          );
          if (normalized && normalized.streamUrl === streamUrl) {
            return normalized;
          }
        } catch {
          // Fall through to remove malformed row.
        }
        await this.invoke(
          {
            operation: 'deleteCursor',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            streamUrl,
          },
          true,
        ).catch(() => {});
        return null;
      },
      save: async (cursor) => {
        await this.invoke(
          {
            operation: 'saveCursor',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            streamUrl: cursor.streamUrl,
            cursorJson: JSON.stringify(cursor),
          },
          true,
        );
      },
      delete: async (streamUrl) => {
        await this.invoke(
          {
            operation: 'deleteCursor',
            workspaceId: this.workspaceId,
            accountId: this.accountId,
            streamUrl,
          },
          true,
        );
      },
    };
  }

  private createIncompleteRecoveryStore(): IncompleteRecoveryStore {
    return {
      load: async (streamUrl) => {
        try {
          const result = await this.invoke(
            {
              operation: 'loadRecovery',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              streamUrl,
            },
            false,
          );
          if (!result.recordJson) return null;
          const parsed = incompleteRecoverySchema.safeParse(
            JSON.parse(result.recordJson),
          );
          return parsed.success && parsed.data.streamUrl === streamUrl
            ? parsed.data
            : null;
        } catch {
          return null;
        }
      },
      save: async (record) => {
        try {
          await this.invoke(
            {
              operation: 'saveRecovery',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              streamUrl: record.streamUrl,
              recordJson: JSON.stringify(record),
            },
            true,
          );
        } catch {
          // Advisory recovery metadata must never break sync.
        }
      },
      delete: async (streamUrl) => {
        try {
          await this.invoke(
            {
              operation: 'deleteRecovery',
              workspaceId: this.workspaceId,
              accountId: this.accountId,
              streamUrl,
            },
            true,
          );
        } catch {
          // Advisory recovery metadata must never break sync.
        }
      },
    };
  }
}
