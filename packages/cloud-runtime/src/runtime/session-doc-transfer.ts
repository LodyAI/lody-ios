import type {
  RepoStorageParams,
  RepoStorageResult,
  RepoStorageWriteItem,
} from '../contract/repo-storage.ts';
import type { NativeRepoStorageCall } from './native-sqlite-repo-store.ts';

// 768 KiB of SQLite bytes per bridge message. Split below the E2EE adapter so
// every ciphertext frame is still authenticated as a whole before import.
const chunkChars = 1024 * 1024;
type Load = Extract<RepoStorageParams, { operation: 'loadDoc' }>;

async function read(call: NativeRepoStorageCall, params: Load) {
  const first = await call(params);
  if (!first.nextPage) return first;
  const result: RepoStorageResult = {
    snapshotDigest: first.snapshotDigest,
    updates: [],
  };
  let page = first;
  for (;;) {
    if (page.snapshotDigest !== first.snapshotDigest)
      throw Object.assign(new Error('doc_page_changed'), {
        code: 'doc_page_changed',
      });
    if (page.snapshot)
      result.snapshot = (result.snapshot ?? '') + page.snapshot;
    for (const row of page.updates ?? []) {
      const last = result.updates!.at(-1);
      if (last && row.id === last.id) last.data += row.data;
      else result.updates!.push({ ...row });
    }
    if (!page.nextPage) return result;
    page = await call({ ...params, page: page.nextPage });
  }
}

export function withSessionDocTransfers(
  call: NativeRepoStorageCall,
): NativeRepoStorageCall {
  return async (params) => {
    if (params.operation === 'loadDoc' && params.docId.startsWith('session-')) {
      try {
        return await read(call, params);
      } catch (error) {
        // A concurrent compaction replaced our prefix. Discard *all* pieces.
        if ((error as { code?: string })?.code !== 'doc_page_changed')
          throw error;
        return read(call, params);
      }
    }
    if (
      params.operation !== 'saveDocSnapshot' &&
      params.operation !== 'saveMany'
    ) {
      return call(params);
    }
    const stage = async (docId: string, encoded: string) => {
      const transferId = crypto.randomUUID();
      const padding = encoded.endsWith('==')
        ? 2
        : Number(encoded.endsWith('='));
      const totalBytes = (encoded.length / 4) * 3 - padding;
      for (let i = 0; i < encoded.length; i += chunkChars) {
        await call({
          operation: 'stageDocChunk',
          workspaceId: params.workspaceId,
          accountId: params.accountId,
          docId,
          transferId,
          offset: (i / 4) * 3,
          totalBytes,
          data: encoded.slice(i, i + chunkChars),
        });
      }
      return transferId;
    };
    if (params.operation === 'saveDocSnapshot') {
      if (
        !params.docId.startsWith('session-') ||
        params.snapshot.length <= chunkChars
      ) {
        return call(params);
      }
      const transferId = await stage(params.docId, params.snapshot);
      return call({ ...params, snapshot: '', transferId });
    }
    // Stage the largest items first. A snapshot followed by a long tail of
    // tiny deltas should consume just one transfer and one atomic saveMany.
    const candidates: {
      index: number;
      item: Extract<
        RepoStorageWriteItem,
        { type: 'doc-snapshot' | 'doc-update' }
      >;
    }[] = [];
    let inline = 0;
    for (const [index, item] of params.payloads.entries()) {
      if (
        (item.type === 'doc-update' || item.type === 'doc-snapshot') &&
        item.docId.startsWith('session-')
      ) {
        inline += item.data.length;
        candidates.push({ index, item });
      }
    }
    if (inline <= chunkChars) return call(params);
    const payloads = [...params.payloads];
    candidates.sort((a, b) => b.item.data.length - a.item.data.length);
    for (const { index, item } of candidates) {
      const transferId = await stage(item.docId, item.data);
      payloads[index] = { ...item, data: '', transferId };
      inline -= item.data.length;
      if (inline <= chunkChars) break;
    }
    // All documents and (non-document) items retain their original atomic save.
    return call({ ...params, payloads });
  };
}
