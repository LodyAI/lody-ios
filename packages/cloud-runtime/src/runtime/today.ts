import {
  LoroDoc,
  VersionVector,
  decodeImportBlobMeta,
  type PeerID,
} from 'loro-crdt';
import { StreamsClient } from '@loro-dev/streams-client';
import { decompress } from 'fzstd';
import type { Flock } from '@loro-dev/flock-wasm/base64';
import { decodeFrames, encodeFrame } from '../frames.ts';
import { stageFlockAppend } from './flock-stage.ts';
import {
  createTailReader,
  streamsWebSocket,
  streamsWebSocketEnabled,
  streamsWebSocketFor,
} from './live-read.ts';
import { resolveStreamsBucketId } from './streams-bucket.ts';
import type {
  TodayBreadcrumb,
  TodayCommand,
  TodayFocusIntent,
  TodayMention,
  TodayPageSnapshotPayload,
  TodayRow,
  TodaySubtreePayload,
  TodaySyncState,
} from '../contract/today.ts';
import {
  configureTodayTextStyles,
  createTodayPageUndo,
  createTodayLinkedHistory,
  moveTodayNodesBetweenPages,
  insertTodayRich,
  openTodayOutline,
  parseTodayPasteText,
  readTodayText,
  sliceTodayRich,
  TODAY_MENTION_CHAR,
  type FocusIntent,
  type TodayFragment,
  type TodayNodeId,
  type TodayNodeView,
  type TodayOutline,
  type TodayPageUndo,
  type TodayPastePosition,
  type TodayRichText,
} from '../protocol/lody-shared/today-outline.ts';
import {
  getLoroTodayStreamId,
  getTodayDocId,
  getTodayDocIdPrefix,
  parseTodayDate,
  parseTodayDocId,
  TODAY_DOC_PREFIX,
  type TodayDate,
} from '../protocol/lody-shared/today-types.ts';
import type {
  GrantProvider,
  MetaObserverBatch,
  MetaReplica,
} from './handlers/context.ts';

const MAX_BACKOFF_MS = 5 * 60 * 1000;
const BASE_BACKOFF_MS = 2_000;
const MAX_TODAY_DOC_BYTES = 8 * 1024 * 1024;
const IMPORT_SLICE_MS = 12;
const META_WATCH_COALESCE_MS = 200;
const MAX_CONCURRENT_BOOTSTRAPS = 2;

export function bytesToBase64(bytes: Uint8Array): string {
  const parts: string[] = [];
  const chunk = 0x4000;
  for (let i = 0; i < bytes.length; i += chunk) {
    parts.push(String.fromCharCode(...bytes.subarray(i, i + chunk)));
  }
  return btoa(parts.join(''));
}

export function base64ToBytes(b64: string): Uint8Array {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export function metaBatchTouchesToday(batch?: MetaObserverBatch): boolean {
  if (!batch || !Array.isArray(batch.events)) return true;
  for (const ev of batch.events) {
    const key = ev?.key;
    if (!Array.isArray(key) || key.length < 2) continue;
    const prefix = key[0];
    const docId = key[1];
    if (
      (prefix === 'e' || prefix === 'm') &&
      typeof docId === 'string' &&
      docId.startsWith(TODAY_DOC_PREFIX)
    ) {
      return true;
    }
  }
  return false;
}

export function listRegisteredTodayDates(
  flock: Flock,
  userId: string,
): string[] {
  if (!userId) return [];
  const startPrefix = getTodayDocIdPrefix(userId);
  const endPrefix = `${startPrefix.slice(0, -1)}.`;
  const deleted = new Set<string>();
  const dates = new Set<string>();
  const add = (docId: unknown) => {
    if (typeof docId !== 'string' || !docId.startsWith(startPrefix)) return;
    if (deleted.has(docId)) return;
    const parsed = parseTodayDocId(docId);
    if (parsed && parsed.userId === userId) dates.add(parsed.date);
  };
  for (const row of flock.scan({
    start: { kind: 'inclusive', key: ['e', startPrefix] },
    end: { kind: 'exclusive', key: ['e', endPrefix] },
    includeRaw: false,
  })) {
    const docId = row.key[1];
    if (typeof docId !== 'string') continue;
    if (row.key.length === 2 && row.value === false) {
      deleted.add(docId);
      continue;
    }
    if (row.value !== undefined) add(docId);
  }
  for (const row of flock.scan({
    start: { kind: 'inclusive', key: ['m', startPrefix] },
    end: { kind: 'exclusive', key: ['m', endPrefix] },
    includeRaw: false,
  })) {
    if (row.value !== undefined) add(row.key[1]);
  }
  return [...dates].sort((a, b) => b.localeCompare(a));
}

export function isTodayDocRegistered(
  flock: Flock,
  userId: string,
  date: TodayDate,
): boolean {
  const docId = getTodayDocId(userId, date);
  if (flock.get(['e', docId]) === false) return false;
  if (flock.get(['e', docId]) === true) return true;
  if (flock.get(['m', docId]) !== undefined) return true;
  return flock
    .scan({ prefix: ['m', docId], includeRaw: false })
    .some((row) => row.value !== undefined);
}

function mapFocusIntent(intent: FocusIntent): TodayFocusIntent | undefined {
  if (!intent) return undefined;
  if ('blockSelect' in intent) {
    return { kind: 'blockSelect', nodeIds: [...intent.blockSelect] };
  }
  if (intent.offset === 'end') {
    return { kind: 'caret', nodeId: intent.nodeId, toEnd: true };
  }
  return {
    kind: 'caret',
    nodeId: intent.nodeId,
    offset: intent.offset,
    toEnd: false,
  };
}

function unitKey(
  text: string,
  mentionsByStart: Map<number, TodayMention>,
  index: number,
): string {
  const ch = text[index]!;
  if (ch !== TODAY_MENTION_CHAR) return ch;
  const m = mentionsByStart.get(index);
  return m ? `\uFFFC:${m.kind}:${m.id}` : '\uFFFC::';
}

export function applyMinimalRichTextEdit(
  undo: TodayPageUndo,
  outline: TodayOutline,
  nodeId: TodayNodeId,
  nextRich: TodayRichText,
): boolean {
  const loroText = outline.getText(nodeId);
  if (!loroText) return false;
  const oldRich = readTodayText(loroText);
  const oldMap = new Map(oldRich.mentions.map((m) => [m.start, m]));
  const newMap = new Map(nextRich.mentions.map((m) => [m.start, m]));
  const oldLen = oldRich.text.length;
  const newLen = nextRich.text.length;
  let prefix = 0;
  const minLen = Math.min(oldLen, newLen);
  while (
    prefix < minLen &&
    unitKey(oldRich.text, oldMap, prefix) ===
      unitKey(nextRich.text, newMap, prefix)
  ) {
    prefix += 1;
  }
  let suffix = 0;
  while (
    suffix < minLen - prefix &&
    unitKey(oldRich.text, oldMap, oldLen - 1 - suffix) ===
      unitKey(nextRich.text, newMap, newLen - 1 - suffix)
  ) {
    suffix += 1;
  }
  const deleteCount = oldLen - prefix - suffix;
  const insertEnd = newLen - suffix;
  if (deleteCount === 0 && insertEnd <= prefix) return false;
  undo.editText(loroText, (t) => {
    if (deleteCount > 0) t.delete(prefix, deleteCount);
    if (insertEnd > prefix) {
      insertTodayRich(t, prefix, sliceTodayRich(nextRich, prefix, insertEnd));
    }
  });
  return true;
}

const SESSION_LINK_REGEX =
  /(?:\[[^\]]*\]\()?(?:lody:\/\/session\/([A-Za-z0-9_-]+)\?workspace=([A-Za-z0-9_%-]+)|lody:\/\/([A-Za-z0-9_%-]+)\/sessions\/([A-Za-z0-9_-]+))\)?/gi;

export function parseSessionLinksInRichText(
  text: string,
  workspaceId: string,
): TodayRichText {
  let out = '';
  const mentions: TodayMention[] = [];
  let lastIndex = 0;
  SESSION_LINK_REGEX.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = SESSION_LINK_REGEX.exec(text)) !== null) {
    const full = match[0];
    const isMarkdown = full.startsWith('[') && full.endsWith(')');
    if (full.startsWith('[') && !isMarkdown) continue;
    const sessionId = match[1] ?? match[4];
    const rawWorkspace = match[2] ?? match[3];
    let matchedWorkspace = '';
    try {
      matchedWorkspace = rawWorkspace ? decodeURIComponent(rawWorkspace) : '';
    } catch {
      matchedWorkspace = '';
    }
    if (!sessionId || matchedWorkspace !== workspaceId) continue;
    out += text.slice(lastIndex, match.index);
    mentions.push({ start: out.length, kind: 'session', id: sessionId });
    out += TODAY_MENTION_CHAR;
    lastIndex = match.index + full.length;
  }
  out += text.slice(lastIndex);
  return { text: out, mentions };
}

function hydrateSessionLinksInFragments(
  fragments: TodayFragment[],
  workspaceId: string,
): TodayFragment[] {
  return fragments.map((fragment) => {
    const hydrated =
      fragment.mentions && fragment.mentions.length > 0
        ? { text: fragment.text, mentions: fragment.mentions }
        : parseSessionLinksInRichText(fragment.text, workspaceId);
    return {
      ...fragment,
      text: hydrated.text,
      ...(hydrated.mentions.length > 0 ? { mentions: hydrated.mentions } : {}),
      children: hydrateSessionLinksInFragments(fragment.children, workspaceId),
    };
  });
}

export function serializeRichTextToMarkdown(
  rich: { text: string; mentions?: readonly TodayMention[] },
  workspaceId: string,
  resolveSessionTitle: (sessionId: string) => string | undefined,
  resolveMemberName: (userId: string) => string | undefined,
): string {
  const byStart = new Map((rich.mentions ?? []).map((m) => [m.start, m]));
  let out = '';
  for (let i = 0; i < rich.text.length; i += 1) {
    const ch = rich.text[i]!;
    if (ch !== TODAY_MENTION_CHAR) {
      out += ch;
      continue;
    }
    const mention = byStart.get(i);
    if (!mention) continue;
    if (mention.kind === 'session') {
      const title = (resolveSessionTitle(mention.id) ?? mention.id).replaceAll(
        ']',
        '\\]',
      );
      out += `[@${title}](lody://session/${encodeURIComponent(mention.id)}?workspace=${encodeURIComponent(workspaceId)})`;
    } else if (mention.kind === 'member') {
      const name = resolveMemberName(mention.id) ?? mention.id;
      out += `@${name}`;
    }
  }
  return out;
}

export function serializeFragmentsToMarkdown(
  fragments: readonly TodayFragment[],
  workspaceId: string,
  resolveSessionTitle: (sessionId: string) => string | undefined,
  resolveMemberName: (userId: string) => string | undefined,
  depth = 0,
): string {
  const lines: string[] = [];
  const walk = (items: readonly TodayFragment[], level: number) => {
    const indent = '  '.repeat(level);
    for (const item of items) {
      const prefix =
        item.todo === 'done'
          ? '- [x] '
          : item.todo === 'todo'
            ? '- [ ] '
            : '- ';
      const body = serializeRichTextToMarkdown(
        item,
        workspaceId,
        resolveSessionTitle,
        resolveMemberName,
      );
      const bodyLines = body.split('\n');
      lines.push(`${indent}${prefix}${bodyLines[0] ?? ''}`);
      for (let i = 1; i < bodyLines.length; i += 1) {
        lines.push(`${indent}  ${bodyLines[i]}`);
      }
      if (item.children.length > 0) walk(item.children, level + 1);
    }
  };
  walk(fragments, depth);
  return lines.join('\n');
}

function buildDescendantCounts(outline: TodayOutline): Map<string, number> {
  const counts = new Map<string, number>();
  const countOf = (id: TodayNodeId): number => {
    const existing = counts.get(id);
    if (existing !== undefined) return existing;
    let total = 0;
    for (const child of outline.childIds(id)) {
      total += 1 + countOf(child);
    }
    counts.set(id, total);
    return total;
  };
  for (const root of outline.childIds(null)) {
    countOf(root);
  }
  return counts;
}

function toContractRows(
  rows: readonly TodayNodeView[],
  counts: Map<string, number>,
): TodayRow[] {
  return rows.map((row) => ({
    id: row.id,
    parentId: row.parentId,
    depth: row.depth,
    text: row.text,
    mentions: row.mentions.map((m) => ({
      start: m.start,
      kind: m.kind,
      id: m.id,
    })),
    collapsed: row.collapsed,
    hasChildren: row.hasChildren,
    descendantCount: counts.get(row.id) ?? 0,
    ...(row.todo ? { todo: row.todo } : {}),
  }));
}

export type TodayManagerEnv = {
  getWorkspace: () => string;
  getMetaReplica: () => MetaReplica | undefined;
  isMetaHealthy: () => boolean;
  getGrant: GrantProvider;
  resolveSessionTitle: (sessionId: string) => string | undefined;
  discardMetaReplica: (flock: Flock) => void;
  observeMeta: (
    wake: (batch?: MetaObserverBatch) => void,
    filter?: (batch: MetaObserverBatch) => boolean,
  ) => () => void;
  emitPageUpdated: (payload: TodayPageSnapshotPayload) => void;
  emitDatesChanged: (payload: {
    workspaceId: string;
    userId: string;
    dates: string[];
  }) => void;
  emitDiagnostic?: (stage: string, stream: string) => void;
  createClient?: (streamId: string, gatewayBaseUrl: string) => StreamsClient;
};

type VersionCounters = ReadonlyMap<PeerID, number>;

type OpenTodayPage = {
  /** The app opened this page; otherwise it is only held by `additions`. */
  hostOpen: boolean;
  key: string;
  workspaceId: string;
  userId: string;
  date: TodayDate;
  docId: string;
  streamId: string;
  doc: LoroDoc;
  outline: TodayOutline;
  undo: TodayPageUndo;
  controller: AbortController;
  syncState: TodaySyncState;
  retrySync?: () => void;
  initialSync: Promise<void>;
  resolveInitialSync: () => void;
  hasCachedSnapshot: boolean;
  streamExists: boolean;
  registeredInMeta: boolean;
  /** Edits in the cached page, which may not have been sent before it was closed. */
  openedVersion: VersionCounters;
  /** Edits known to be on the server, from what it returned and what it accepted. */
  serverVersion: Map<PeerID, number>;
  /** The server's page was read to its end once, so `serverVersion` is complete. */
  serverRead: boolean;
  revision: number;
  importing: boolean;
  importDirty: boolean;
  inCommand: boolean;
  uploadQueue: Promise<void>;
  uploadRetryTimer?: ReturnType<typeof setTimeout>;
  uploadFailures: number;
  registerRetryTimer?: ReturnType<typeof setTimeout>;
  registerFailures: number;
  registerInFlight: boolean;
  lastFocusIntent?: TodayFocusIntent;
  unsubscribeDoc: () => void;
  unsubscribeView: () => void;
  unsubscribeRestore: () => void;
  client?: StreamsClient;
};

const delay = (
  ms: number,
  signal: AbortSignal,
  onWaiting?: (wake: () => void) => void,
) =>
  new Promise<void>((resolve, reject) => {
    if (signal.aborted) {
      reject(new Error('cancelled'));
      return;
    }
    const abort = () => {
      clearTimeout(timer);
      reject(new Error('cancelled'));
    };
    const wake = () => {
      clearTimeout(timer);
      signal.removeEventListener('abort', abort);
      resolve();
    };
    const timer = setTimeout(wake, ms);
    signal.addEventListener('abort', abort, { once: true });
    onWaiting?.(wake);
  });

const yieldMacrotask = (signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    if (signal.aborted) {
      reject(new Error('cancelled'));
      return;
    }
    const abort = () => {
      clearTimeout(timer);
      reject(new Error('cancelled'));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', abort);
      resolve();
    }, 0);
    signal.addEventListener('abort', abort, { once: true });
  });

type OpenPageArgs = {
  workspaceId: string;
  userId: string;
  date: string;
  cachedSnapshotBase64?: string;
};

export function createTodayManager(env: TodayManagerEnv) {
  const pages = new Map<string, OpenTodayPage>();
  /** Running additions per page key, with the page as it was last closed during them. */
  const additions = new Map<string, { running: number; closed?: Uint8Array }>();
  const linked = createTodayLinkedHistory<OpenTodayPage>();
  const watchedUsers = new Map<string, string>(); // userId -> last dates signature
  let stopMetaWatch: (() => void) | undefined;
  let metaWatchTimer: ReturnType<typeof setTimeout> | undefined;
  let activeBootstraps = 0;
  const bootstrapWaiters: Array<() => void> = [];

  const acquireBootstrapSlot = (signal: AbortSignal): Promise<() => void> => {
    if (signal.aborted) return Promise.reject(new Error('cancelled'));
    const release = () => {
      activeBootstraps = Math.max(0, activeBootstraps - 1);
      const next = bootstrapWaiters.shift();
      if (next) next();
    };
    if (activeBootstraps < MAX_CONCURRENT_BOOTSTRAPS) {
      activeBootstraps += 1;
      return Promise.resolve(release);
    }
    return new Promise<() => void>((resolve, reject) => {
      const admit = () => {
        signal.removeEventListener('abort', abort);
        activeBootstraps += 1;
        resolve(release);
      };
      const abort = () => {
        const idx = bootstrapWaiters.indexOf(admit);
        if (idx >= 0) bootstrapWaiters.splice(idx, 1);
        reject(new Error('cancelled'));
      };
      signal.addEventListener('abort', abort, { once: true });
      bootstrapWaiters.push(admit);
    });
  };

  const pageKey = (workspaceId: string, userId: string, date: string) =>
    `${workspaceId}\0${userId}\0${date}`;

  const flushMetaWatch = () => {
    metaWatchTimer = undefined;
    const workspaceId = env.getWorkspace();
    const meta = env.getMetaReplica();
    if (!workspaceId || !meta) return;
    for (const [userId, lastSig] of watchedUsers) {
      const dates = listRegisteredTodayDates(meta.flock, userId);
      const sig = dates.join(',');
      if (sig !== lastSig) {
        watchedUsers.set(userId, sig);
        env.emitDatesChanged({ workspaceId, userId, dates });
      }
    }
    for (const page of pages.values()) {
      if (page.workspaceId !== workspaceId) continue;
      if (
        !page.registeredInMeta &&
        isTodayDocRegistered(meta.flock, page.userId, page.date)
      ) {
        page.registeredInMeta = true;
        clearTimeout(page.registerRetryTimer);
        page.registerRetryTimer = undefined;
        page.registerFailures = 0;
      }
    }
  };

  const ensureMetaWatch = () => {
    if (stopMetaWatch) return;
    stopMetaWatch = env.observeMeta((batch) => {
      if (batch && !metaBatchTouchesToday(batch)) return;
      if (metaWatchTimer !== undefined) return;
      metaWatchTimer = setTimeout(flushMetaWatch, META_WATCH_COALESCE_MS);
    }, metaBatchTouchesToday);
  };

  const stopMetaWatchIfIdle = () => {
    if (pages.size === 0 && watchedUsers.size === 0) {
      clearTimeout(metaWatchTimer);
      metaWatchTimer = undefined;
      stopMetaWatch?.();
      stopMetaWatch = undefined;
    }
  };

  const buildSnapshotPayload = (
    page: OpenTodayPage,
    includeSnapshotBytes: boolean,
  ): TodayPageSnapshotPayload => {
    const snap = page.outline.getSnapshot();
    const counts = buildDescendantCounts(page.outline);
    const focusIntent = page.lastFocusIntent;
    page.lastFocusIntent = undefined;
    let snapshotBase64: string | undefined;
    if (includeSnapshotBytes) {
      const exported = page.doc.export({ mode: 'snapshot' });
      if (exported.length <= MAX_TODAY_DOC_BYTES) {
        snapshotBase64 = bytesToBase64(exported);
      }
    }
    return {
      workspaceId: page.workspaceId,
      userId: page.userId,
      date: page.date,
      visible: toContractRows(snap.visible, counts),
      isEmpty: snap.isEmpty,
      canUndo: page.undo.canUndo(),
      canRedo: page.undo.canRedo(),
      syncState: page.syncState,
      revision: page.revision,
      ...(focusIntent ? { focusIntent } : {}),
      ...(snapshotBase64 ? { snapshotBase64 } : {}),
    };
  };

  const emitPage = (page: OpenTodayPage, includeSnapshotBytes: boolean) => {
    if (page.controller.signal.aborted) return;
    if (page.syncState !== 'syncing') page.resolveInitialSync();
    page.revision += 1;
    env.emitPageUpdated(buildSnapshotPayload(page, includeSnapshotBytes));
  };

  async function ensureClient(page: OpenTodayPage): Promise<StreamsClient> {
    if (page.client) return page.client;
    const authorization = await env.getGrant();
    const bucket = resolveStreamsBucketId(
      authorization,
      Boolean(authorization.encrypted),
    );
    const rawClient = env.createClient
      ? env.createClient(page.streamId, authorization.gatewayBaseUrl)
      : new StreamsClient({
          url: `${authorization.gatewayBaseUrl.replace(/\/$/, '')}/ds/${encodeURIComponent(bucket)}/${encodeURIComponent(page.streamId)}`,
          auth: async () => (await env.getGrant()).token,
          ...streamsWebSocketFor(
            env.getGrant,
            authorization.gatewayBaseUrl,
            page.streamId,
          ),
          retry: { maxAttempts: 1 },
          timeout: {
            connectTimeoutMs: 15_000,
            uploadTimeoutMs: 15_000,
            pollTimeoutMs: 35_000,
          },
        });
    const client = authorization.protectStreamsClient
      ? authorization.protectStreamsClient(page.streamId, rawClient)
      : rawClient;
    page.client = client;
    return client;
  }

  function scheduleRegistration(page: OpenTodayPage, immediate: boolean) {
    if (page.controller.signal.aborted || page.registeredInMeta) return;
    if (page.outline.getSnapshot().isEmpty) return;
    const meta = env.getMetaReplica();
    if (meta && isTodayDocRegistered(meta.flock, page.userId, page.date)) {
      page.registeredInMeta = true;
      clearTimeout(page.registerRetryTimer);
      page.registerRetryTimer = undefined;
      page.registerFailures = 0;
      return;
    }
    if (immediate) {
      clearTimeout(page.registerRetryTimer);
      page.registerRetryTimer = undefined;
      page.registerFailures = 0;
    }
    if (page.registerInFlight || page.registerRetryTimer) return;
    const run = async () => {
      if (page.controller.signal.aborted || page.registeredInMeta) return;
      const currentMeta = env.getMetaReplica();
      if (
        !currentMeta ||
        !env.isMetaHealthy() ||
        env.getWorkspace() !== page.workspaceId
      ) {
        retryLater();
        return;
      }
      if (isTodayDocRegistered(currentMeta.flock, page.userId, page.date)) {
        page.registeredInMeta = true;
        page.registerFailures = 0;
        return;
      }
      page.registerInFlight = true;
      try {
        await stageFlockAppend(
          currentMeta.flock,
          currentMeta.client,
          (staged) => {
            staged.set(['e', page.docId], true);
            staged.set(['m', page.docId, 'userId'], page.userId);
            staged.set(['m', page.docId, 'date'], page.date);
          },
          { signal: page.controller.signal },
        );
        page.registeredInMeta = true;
        page.registerFailures = 0;
        const dates = listRegisteredTodayDates(currentMeta.flock, page.userId);
        watchedUsers.set(page.userId, dates.join(','));
        env.emitDatesChanged({
          workspaceId: page.workspaceId,
          userId: page.userId,
          dates,
        });
      } catch {
        retryLater();
      } finally {
        page.registerInFlight = false;
      }
    };
    const retryLater = () => {
      if (page.controller.signal.aborted || page.registeredInMeta) return;
      const waitMs = Math.min(
        MAX_BACKOFF_MS,
        BASE_BACKOFF_MS * 2 ** Math.min(page.registerFailures++, 8),
      );
      page.registerRetryTimer = setTimeout(() => {
        page.registerRetryTimer = undefined;
        void run();
      }, waitMs);
    };
    void run();
  }

  function recordOnServer(
    page: OpenTodayPage,
    bytes: Uint8Array,
    isSnapshot: boolean,
  ) {
    const meta = decodeImportBlobMeta(bytes, false);
    const start = meta.partialStartVersionVector.toJSON();
    for (const [peer, end] of meta.partialEndVersionVector.toJSON()) {
      const known = page.serverVersion.get(peer) ?? 0;
      // An update past a gap does not prove that the server has the edits before it.
      if (end > known && (isSnapshot || (start.get(peer) ?? 0) <= known)) {
        page.serverVersion.set(peer, end);
      }
    }
  }

  function uploadedVersion(page: OpenTodayPage): Map<PeerID, number> {
    const version = new Map(page.serverVersion);
    if (!page.serverRead) {
      // Until the server was read, send new edits only, not the whole cached page.
      for (const [peer, counter] of page.openedVersion) {
        version.set(peer, Math.max(counter, version.get(peer) ?? 0));
      }
    }
    return version;
  }

  const hasNewerEdits = (page: OpenTodayPage, than: VersionCounters) =>
    [...page.doc.version().toJSON()].some(
      ([peer, counter]) => counter > (than.get(peer) ?? 0),
    );

  /** Sends what the server lacks, such as edits made offline before the page was closed. */
  function serverCaughtUp(page: OpenTodayPage) {
    page.serverRead = true;
    if (hasNewerEdits(page, page.serverVersion)) queueUpload(page);
  }

  function queueUpload(page: OpenTodayPage) {
    if (page.controller.signal.aborted) return;
    page.uploadQueue = page.uploadQueue
      .then(async () => {
        if (page.controller.signal.aborted) return;
        const from = uploadedVersion(page);
        if (!hasNewerEdits(page, from)) return;
        const delta = page.doc.export({
          mode: 'update',
          from: new VersionVector(from),
        });
        const client = await ensureClient(page);
        if (!page.streamExists) {
          const created = await client.create({
            contentType: 'application/octet-stream',
          });
          if (!created.ok && created.result.code !== 'conflict') {
            throw new Error(created.result.code);
          }
          page.streamExists = true;
        }
        const appended = await client.append({
          part: {
            contentType: 'application/octet-stream',
            body: encodeFrame(delta),
          },
        });
        if (!appended.ok) throw new Error(appended.result.code);
        recordOnServer(page, delta, false);
        page.uploadFailures = 0;
      })
      .catch(() => {
        if (page.controller.signal.aborted) return;
        if (page.uploadRetryTimer) return;
        const waitMs = Math.min(
          MAX_BACKOFF_MS,
          BASE_BACKOFF_MS * 2 ** Math.min(page.uploadFailures++, 8),
        );
        page.uploadRetryTimer = setTimeout(() => {
          page.uploadRetryTimer = undefined;
          queueUpload(page);
        }, waitMs);
      });
  }

  function startSyncLoop(page: OpenTodayPage) {
    const { signal } = page.controller;
    const importBodies = async (
      bodies: Array<{ bytes: Uint8Array; isSnapshot: boolean }>,
    ) => {
      page.importing = true;
      page.importDirty = false;
      let sliceStart = performance.now();
      let importedAny = false;
      try {
        for (const entry of bodies) {
          if (signal.aborted) return;
          if (!entry.bytes.length) continue;
          if (entry.isSnapshot) {
            if (
              importedAny &&
              performance.now() - sliceStart >= IMPORT_SLICE_MS
            ) {
              await yieldMacrotask(signal);
              sliceStart = performance.now();
            }
            const raw =
              entry.bytes[0] === 0x28 &&
              entry.bytes[1] === 0xb5 &&
              entry.bytes[2] === 0x2f &&
              entry.bytes[3] === 0xfd
                ? decompress(entry.bytes)
                : entry.bytes;
            page.doc.import(raw);
            recordOnServer(page, raw, true);
            importedAny = true;
          } else {
            for (const frame of decodeFrames(entry.bytes)) {
              if (signal.aborted) return;
              if (!frame.length) continue;
              if (
                importedAny &&
                performance.now() - sliceStart >= IMPORT_SLICE_MS
              ) {
                await yieldMacrotask(signal);
                sliceStart = performance.now();
              }
              page.doc.import(frame);
              recordOnServer(page, frame, false);
              importedAny = true;
            }
          }
        }
      } finally {
        page.importing = false;
      }
    };

    void (async () => {
      let failures = 0;
      while (!signal.aborted) {
        let tail: ReturnType<typeof createTailReader> | undefined;
        try {
          if (page.syncState !== 'live' && page.syncState !== 'syncing') {
            page.syncState = 'syncing';
            emitPage(page, false);
          }
          const authorization = await env.getGrant();
          if (signal.aborted) return;
          const client = await ensureClient(page);
          const reader = (tail =
            streamsWebSocketEnabled && !authorization.encrypted
              ? createTailReader(
                  client,
                  streamsWebSocket(
                    env.getGrant,
                    authorization.gatewayBaseUrl,
                    page.workspaceId,
                  ),
                )
              : undefined);
          let initial: Awaited<ReturnType<StreamsClient['bootstrap']>>;
          const releaseBootstrap = await acquireBootstrapSlot(signal);
          try {
            initial = await client.bootstrap({ signal });
            if (signal.aborted) return;
            if (!initial.ok) {
              if (initial.result.code === 'not_found') {
                page.streamExists = false;
                serverCaughtUp(page);
                const wasLive = page.syncState === 'live';
                page.syncState = 'live';
                failures = 0;
                if (!wasLive) {
                  emitPage(page, false);
                } else {
                  page.resolveInitialSync();
                }
              } else {
                throw new Error(initial.result.code);
              }
            } else {
              page.streamExists = true;
              const data = initial.result;
              const bodies: Array<{ bytes: Uint8Array; isSnapshot: boolean }> =
                [];
              if (data.snapshotOffset !== '-1' && data.snapshot) {
                bodies.push({ bytes: data.snapshot.body, isSnapshot: true });
              }
              for (const part of data.updates) {
                bodies.push({ bytes: part.body, isSnapshot: false });
              }
              await importBodies(bodies);
            }
          } finally {
            releaseBootstrap();
          }
          if (signal.aborted) return;
          if (!initial.ok) {
            // Wait before checking again if another peer created this page.
            await delay(15_000, signal);
            continue;
          }
          const data = initial.result;
          let offset = data.nextOffset;
          let cursor = data.cursor;
          let upToDate = data.upToDate;
          if (upToDate) {
            page.syncState = 'live';
            failures = 0;
            serverCaughtUp(page);
            if (!page.outline.getSnapshot().isEmpty) {
              scheduleRegistration(page, true);
            }
            page.importDirty = false;
            emitPage(page, true);
          } else if (page.importDirty) {
            page.importDirty = false;
            emitPage(page, false);
          }
          while (!signal.aborted) {
            const read = { offset, cursor, signal };
            const response =
              upToDate && reader
                ? await reader.read(read)
                : await client.readOnce({
                    ...read,
                    ...(upToDate ? { live: 'long-poll' as const } : {}),
                  });
            if (signal.aborted) return;
            if (!response.ok) throw new Error(response.result.code);
            const next = response.result;
            if (next.payload?.body.length) {
              await importBodies([
                { bytes: next.payload.body, isSnapshot: false },
              ]);
              if (signal.aborted) return;
            }
            offset = next.nextOffset;
            cursor = next.cursor;
            upToDate = next.upToDate;
            const becameLive = upToDate && page.syncState !== 'live';
            if (becameLive) {
              page.syncState = 'live';
              serverCaughtUp(page);
              if (!page.outline.getSnapshot().isEmpty) {
                scheduleRegistration(page, true);
              }
            }
            if (upToDate) {
              failures = 0;
            }
            if (becameLive || page.importDirty) {
              page.importDirty = false;
              emitPage(page, upToDate);
            }
            if (next.closed) throw new Error('stream_closed');
            if (!next.payload?.body.length && upToDate) {
              await delay(1_000, signal);
            }
          }
        } catch {
          if (signal.aborted) return;
          if (page.syncState !== 'offline') {
            page.syncState = 'offline';
            emitPage(page, false);
          }
          const waitMs = Math.min(
            MAX_BACKOFF_MS,
            BASE_BACKOFF_MS * 2 ** Math.min(failures++, 8),
          );
          try {
            await delay(waitMs, signal, (wake) => {
              page.retrySync = wake;
            });
          } catch {
            return;
          } finally {
            page.retrySync = undefined;
          }
        } finally {
          tail?.close();
        }
      }
    })();
  }

  function openPage(args: OpenPageArgs): TodayPageSnapshotPayload {
    const page = loadPage(args);
    page.hostOpen = true;
    // A native retry reopens the same page. Wake its existing reader without
    // replacing the document, losing pending edits or starting a second loop.
    page.retrySync?.();
    return buildSnapshotPayload(page, false);
  }

  function loadPage(args: OpenPageArgs): OpenTodayPage {
    if (args.workspaceId !== env.getWorkspace())
      throw new Error('workspace_changed');
    const parsedDate = parseTodayDate(args.date);
    if (!parsedDate) throw new Error('invalid_today_date');
    const key = pageKey(args.workspaceId, args.userId, parsedDate);
    const existing = pages.get(key);
    if (existing) return existing;

    const doc = new LoroDoc();
    configureTodayTextStyles(doc);
    let hasCachedSnapshot = false;
    if (args.cachedSnapshotBase64) {
      try {
        const bytes = base64ToBytes(args.cachedSnapshotBase64);
        if (bytes.length > 0 && bytes.length <= MAX_TODAY_DOC_BYTES) {
          doc.import(bytes);
          hasCachedSnapshot = true;
        }
      } catch {
        // Ignore corrupt local cache; server bootstrap will recover.
      }
    }
    const closed = additions.get(key)?.closed;
    if (closed) {
      // The app's copy is older: it gets this one only when the addition returns.
      doc.import(closed);
      hasCachedSnapshot = true;
    }
    const outline = openTodayOutline(doc);
    const undo = createTodayPageUndo(doc, {
      setTimer: (cb, ms) => {
        const id = setTimeout(cb, ms);
        return () => clearTimeout(id);
      },
    });
    const meta = env.getMetaReplica();
    const registeredInMeta = meta
      ? isTodayDocRegistered(meta.flock, args.userId, parsedDate)
      : false;
    let resolveInitialSync: () => void = () => {};
    const initialSync = new Promise<void>((resolve) => {
      resolveInitialSync = resolve;
    });
    const page: OpenTodayPage = {
      hostOpen: false,
      key,
      workspaceId: args.workspaceId,
      userId: args.userId,
      date: parsedDate,
      docId: getTodayDocId(args.userId, parsedDate),
      streamId: getLoroTodayStreamId(args.workspaceId, args.userId, parsedDate),
      doc,
      outline,
      undo,
      controller: new AbortController(),
      syncState: 'syncing',
      initialSync,
      resolveInitialSync,
      hasCachedSnapshot,
      streamExists: false,
      registeredInMeta,
      openedVersion: doc.version().toJSON(),
      serverVersion: new Map(),
      serverRead: false,
      revision: 0,
      importing: false,
      importDirty: false,
      inCommand: false,
      uploadQueue: Promise.resolve(),
      uploadFailures: 0,
      registerFailures: 0,
      registerInFlight: false,
      unsubscribeDoc: () => {},
      unsubscribeView: () => {},
      unsubscribeRestore: () => {},
    };
    page.unsubscribeRestore = undo.onRestore((intent) => {
      page.lastFocusIntent = mapFocusIntent(intent);
    });
    page.unsubscribeDoc = doc.subscribe((batch) => {
      if (batch.by === 'local') {
        queueUpload(page);
        if (!page.outline.getSnapshot().isEmpty) {
          scheduleRegistration(page, true);
        }
      }
      if (page.importing) {
        page.importDirty = true;
        return;
      }
      if (page.inCommand) return;
      emitPage(page, true);
    });
    page.unsubscribeView = outline.onViewChange(() => {
      if (page.inCommand) return;
      emitPage(page, false);
    });

    pages.set(key, page);
    ensureMetaWatch();
    if (!watchedUsers.has(args.userId)) {
      const dates = meta
        ? listRegisteredTodayDates(meta.flock, args.userId)
        : [];
      watchedUsers.set(args.userId, dates.join(','));
    }
    // Spec: opening a page with local content that isn't registered yet registers immediately.
    if (!page.outline.getSnapshot().isEmpty && !page.registeredInMeta) {
      scheduleRegistration(page, true);
    }
    startSyncLoop(page);
    return page;
  }

  function closePage(args: {
    workspaceId: string;
    userId: string;
    date: string;
  }) {
    const key = pageKey(args.workspaceId, args.userId, args.date);
    const page = pages.get(key);
    if (!page) return;
    pages.delete(key);
    if (linked.partner(page)) linked.clear();
    disposePage(page);
    stopMetaWatchIfIdle();
  }

  function disposePage(page: OpenTodayPage) {
    const addition = additions.get(page.key);
    if (addition) addition.closed = page.doc.export({ mode: 'snapshot' });
    page.controller.abort();
    page.resolveInitialSync();
    clearTimeout(page.uploadRetryTimer);
    clearTimeout(page.registerRetryTimer);
    page.unsubscribeDoc();
    page.unsubscribeView();
    page.unsubscribeRestore();
    page.outline.dispose();
    page.undo.dispose();
    page.doc.free();
  }

  function closeAll() {
    linked.clear();
    for (const page of pages.values()) disposePage(page);
    pages.clear();
    watchedUsers.clear();
    clearTimeout(metaWatchTimer);
    metaWatchTimer = undefined;
    stopMetaWatch?.();
    stopMetaWatch = undefined;
  }

  function listDates(args: { workspaceId: string; userId: string }) {
    if (args.workspaceId !== env.getWorkspace())
      throw new Error('workspace_changed');
    const meta = env.getMetaReplica();
    const dates = meta ? listRegisteredTodayDates(meta.flock, args.userId) : [];
    ensureMetaWatch();
    watchedUsers.set(args.userId, dates.join(','));
    return { workspaceId: args.workspaceId, userId: args.userId, dates };
  }

  function getSubtree(args: {
    workspaceId: string;
    userId: string;
    date: string;
    rootId: string;
  }): TodaySubtreePayload {
    const page = pages.get(pageKey(args.workspaceId, args.userId, args.date));
    if (!page) throw new Error('today_page_not_open');
    const rootId = args.rootId as TodayNodeId;
    const rootView = page.outline.getNode(rootId);
    const subtree = page.outline.getSubtree(rootId);
    if (!rootView || !subtree) {
      return {
        workspaceId: page.workspaceId,
        userId: page.userId,
        date: page.date,
        rootId: args.rootId,
        exists: false,
        breadcrumbs: [],
        visible: [],
        isEmpty: true,
        canUndo: page.undo.canUndo(),
        canRedo: page.undo.canRedo(),
        syncState: page.syncState,
        revision: page.revision,
      };
    }
    const counts = buildDescendantCounts(page.outline);
    const breadcrumbs: TodayBreadcrumb[] = [];
    let parentId = rootView.parentId;
    const seen = new Set<string>([rootView.id]);
    while (parentId && !seen.has(parentId)) {
      seen.add(parentId);
      const ancestor = page.outline.getNode(parentId);
      if (!ancestor) break;
      breadcrumbs.unshift({
        id: ancestor.id,
        text: ancestor.text,
        mentions: ancestor.mentions.map((m) => ({
          start: m.start,
          kind: m.kind,
          id: m.id,
        })),
      });
      parentId = ancestor.parentId;
    }
    return {
      workspaceId: page.workspaceId,
      userId: page.userId,
      date: page.date,
      rootId: args.rootId,
      exists: true,
      root: toContractRows([rootView], counts)[0],
      breadcrumbs,
      visible: toContractRows(subtree.visible, counts),
      isEmpty: subtree.isEmpty,
      canUndo: page.undo.canUndo(),
      canRedo: page.undo.canRedo(),
      syncState: page.syncState,
      revision: page.revision,
    };
  }

  function buildPastePosition(
    kind: 'page-start' | 'page-end' | 'after' | 'text',
    nodeId?: string,
    offset?: number,
  ): TodayPastePosition {
    if (kind === 'page-start') return { kind: 'page-start' };
    if (kind === 'page-end') return { kind: 'page-end' };
    if (kind === 'after') {
      if (!nodeId) throw new Error('invalid_paste_position');
      return { kind: 'after', nodeId: nodeId as TodayNodeId };
    }
    if (!nodeId) throw new Error('invalid_paste_position');
    return {
      kind: 'text',
      nodeId: nodeId as TodayNodeId,
      offset: offset ?? 0,
    };
  }

  const withCommandSuppressed = <T>(
    suppressed: OpenTodayPage[],
    fn: () => T,
  ): T => {
    for (const p of suppressed) p.inCommand = true;
    try {
      return fn();
    } finally {
      for (const p of suppressed) p.inCommand = false;
    }
  };

  async function runCommand(args: {
    workspaceId: string;
    userId: string;
    date: string;
    command: TodayCommand;
  }): Promise<{
    changed: boolean;
    page: TodayPageSnapshotPayload;
    otherPage?: TodayPageSnapshotPayload;
  }> {
    if (args.workspaceId !== env.getWorkspace())
      throw new Error('workspace_changed');
    const page = pages.get(pageKey(args.workspaceId, args.userId, args.date));
    if (!page) throw new Error('today_page_not_open');
    const { outline, undo } = page;
    const cmd = args.command;
    let changed = false;
    let intent: FocusIntent = null;
    let otherPage: OpenTodayPage | undefined;

    if (cmd.type === 'moveAcross') {
      const target = pages.get(
        pageKey(args.workspaceId, args.userId, cmd.targetDate),
      );
      if (target && target !== page && !cmd.ids.includes(cmd.within ?? '')) {
        if (cmd.index === undefined && target.syncState === 'syncing') {
          const readiness = new AbortController();
          try {
            await Promise.race([
              target.initialSync,
              delay(12_000, readiness.signal),
            ]);
          } finally {
            readiness.abort();
          }
        }
        const targetReady =
          !(cmd.index === undefined && target.syncState === 'syncing') &&
          !page.controller.signal.aborted &&
          !target.controller.signal.aborted &&
          args.workspaceId === env.getWorkspace() &&
          !(
            cmd.index === undefined &&
            target.syncState === 'offline' &&
            !target.hasCachedSnapshot &&
            target.outline.getSnapshot().isEmpty
          );
        if (targetReady) {
          const ids = cmd.ids as TodayNodeId[];
          const parentId = (cmd.parentId ?? null) as TodayNodeId | null;
          withCommandSuppressed([page, target], () => {
            undo.setSelection({ blockSelect: ids });
            const moved = moveTodayNodesBetweenPages(
              page,
              ids,
              target,
              {
                parentId,
                index: cmd.index ?? target.outline.childIds(parentId).length,
              },
              {
                within: cmd.within as TodayNodeId | undefined,
                expandParent: true,
              },
            );
            if (moved.length > 0) {
              linked.record(page, target);
              target.undo.setSelection({ blockSelect: moved });
              target.lastFocusIntent = { kind: 'blockSelect', nodeIds: moved };
              otherPage = target;
              changed = true;
            }
          });
        }
      }
    } else if (cmd.type === 'setSelection') {
      if (cmd.blockSelect) {
        undo.setSelection({
          blockSelect: cmd.blockSelect as TodayNodeId[],
        });
      } else if (cmd.nodeId) {
        undo.setSelection({
          nodeId: cmd.nodeId as TodayNodeId,
          anchor: cmd.anchor ?? 0,
          focus: cmd.focus ?? cmd.anchor ?? 0,
        });
      } else {
        undo.setSelection(null);
      }
      return { changed: false, page: buildSnapshotPayload(page, false) };
    } else {
      const partner =
        cmd.type === 'undo' || cmd.type === 'redo'
          ? linked.partner(page)
          : undefined;
      const suppressed = partner ? [page, partner] : [page];
      withCommandSuppressed(suppressed, () => {
        switch (cmd.type) {
          case 'editText': {
            if (cmd.caretOffset !== undefined) {
              undo.setSelection({
                nodeId: cmd.nodeId as TodayNodeId,
                anchor: cmd.caretOffset,
                focus: cmd.caretOffset,
              });
            }
            changed = applyMinimalRichTextEdit(
              undo,
              outline,
              cmd.nodeId as TodayNodeId,
              { text: cmd.text, mentions: cmd.mentions },
            );
            break;
          }

          case 'insertFirst':
            intent = undo.structural(() =>
              outline.insertFirst(
                cmd.text,
                cmd.parentId as TodayNodeId | undefined,
              ),
            );
            changed = intent !== null;
            break;

          case 'split':
            intent = undo.structural(() =>
              outline.split(cmd.nodeId as TodayNodeId, cmd.offset, {
                intoChildren: cmd.intoChildren,
              }),
            );
            changed = intent !== null;
            break;

          case 'enterOnEmpty':
            intent = undo.structural(() =>
              outline.enterOnEmpty(cmd.nodeId as TodayNodeId, {
                within: cmd.within as TodayNodeId | undefined,
              }),
            );
            changed = intent !== null;
            break;

          case 'mergeWithPrevious':
            intent = undo.structural(() =>
              outline.mergeWithPrevious(cmd.nodeId as TodayNodeId, {
                within: cmd.within as TodayNodeId | undefined,
              }),
            );
            changed = intent !== null;
            break;

          case 'mergeWithNext':
            intent = undo.structural(() =>
              outline.mergeWithNext(cmd.nodeId as TodayNodeId, {
                within: cmd.within as TodayNodeId | undefined,
              }),
            );
            changed = intent !== null;
            break;

          case 'indent':
            changed = undo.structural(() =>
              outline.indent(cmd.ids as TodayNodeId[]),
            );
            break;

          case 'outdent':
            changed = undo.structural(() =>
              outline.outdent(cmd.ids as TodayNodeId[], {
                within: cmd.within as TodayNodeId | undefined,
              }),
            );
            break;

          case 'moveUp':
            changed = undo.structural(() =>
              outline.moveUp(cmd.ids as TodayNodeId[]),
            );
            break;

          case 'moveDown':
            changed = undo.structural(() =>
              outline.moveDown(cmd.ids as TodayNodeId[]),
            );
            break;

          case 'moveTo':
            changed = undo.structural(() =>
              outline.moveTo(cmd.ids as TodayNodeId[], {
                parentId: cmd.parentId as TodayNodeId | null,
                index: cmd.index,
              }),
            );
            break;

          case 'cycleTodo':
            changed = undo.structural(() =>
              outline.cycleTodo(cmd.ids as TodayNodeId[]),
            );
            break;

          case 'setTodo':
            changed = undo.structural(() =>
              outline.setTodo(
                cmd.ids as TodayNodeId[],
                cmd.state === 'none' ? undefined : cmd.state,
              ),
            );
            break;

          case 'setCollapsed':
            outline.setCollapsed(cmd.nodeId as TodayNodeId, cmd.collapsed);
            changed = true;
            break;

          case 'deleteNodes':
            intent = undo.structural(() =>
              outline.deleteNodes(cmd.ids as TodayNodeId[], {
                within: cmd.within as TodayNodeId | undefined,
              }),
            );
            changed = true;
            break;

          case 'insertMention':
            intent = undo.structural(() =>
              outline.insertMention(
                cmd.nodeId as TodayNodeId,
                cmd.offset,
                cmd.deleteCount,
                { kind: cmd.kind, id: cmd.id },
              ),
            );
            changed = intent !== null;
            break;

          case 'insertMentionNode':
            intent = undo.structural(() =>
              outline.insertMentionNode(
                {
                  parentId: cmd.parentId as TodayNodeId | null,
                  index: cmd.index,
                },
                { kind: cmd.kind, id: cmd.id },
              ),
            );
            changed = intent !== null;
            break;

          case 'convertToMention':
            changed = undo.structural(() =>
              outline.convertToMention(
                cmd.nodeId as TodayNodeId,
                { kind: cmd.kind, id: cmd.id },
                { text: cmd.expectedText, mentions: cmd.expectedMentions },
              ),
            );
            break;

          case 'pasteText': {
            const position = buildPastePosition(
              cmd.positionKind,
              cmd.nodeId,
              cmd.offset,
            );
            const parsed = parseTodayPasteText(cmd.text);
            const hydrated = hydrateSessionLinksInFragments(
              parsed,
              args.workspaceId,
            );
            intent = undo.structural(() => outline.paste(position, hydrated));
            changed = intent !== null;
            break;
          }

          case 'pasteFragments': {
            const position = buildPastePosition(
              cmd.positionKind,
              cmd.nodeId,
              cmd.offset,
            );
            const parsed = JSON.parse(cmd.fragmentsJson) as TodayFragment[];
            if (!Array.isArray(parsed)) throw new Error('invalid_fragments');
            intent = undo.structural(() => outline.paste(position, parsed));
            changed = intent !== null;
            break;
          }

          case 'undo':
          case 'redo': {
            const focused = linked.step(page, cmd.type);
            if (focused && partner) {
              const unfocused = focused === page ? partner : page;
              unfocused.lastFocusIntent = undefined;
              otherPage = partner;
              changed = true;
            } else {
              changed = cmd.type === 'undo' ? undo.undo() : undo.redo();
            }
            break;
          }
        }
      });
    }

    if (intent) {
      page.lastFocusIntent = mapFocusIntent(intent);
    }
    if (page.controller.signal.aborted) throw new Error('today_page_not_open');
    if (changed) {
      page.revision += 1;
      if (otherPage) otherPage.revision += 1;
    }
    return {
      changed,
      page: buildSnapshotPayload(page, changed),
      ...(otherPage
        ? { otherPage: buildSnapshotPayload(otherPage, true) }
        : {}),
    };
  }

  function extract(args: {
    workspaceId: string;
    userId: string;
    date: string;
    ids: string[];
    includeAncestors?: boolean;
  }) {
    const page = pages.get(pageKey(args.workspaceId, args.userId, args.date));
    if (!page) throw new Error('today_page_not_open');
    const fragments = page.outline.extract(args.ids as TodayNodeId[]);
    const resolveMember = (id: string) => id;
    const markdown = serializeFragmentsToMarkdown(
      fragments,
      args.workspaceId,
      env.resolveSessionTitle,
      resolveMember,
    );
    let markdownWithAncestors: string | undefined;
    if (
      args.includeAncestors &&
      args.ids.length === 1 &&
      fragments.length === 1
    ) {
      const target = page.outline.getNode(args.ids[0] as TodayNodeId);
      const ancestors: TodayNodeView[] = [];
      let parentId = target?.parentId ?? null;
      const seen = new Set<string>();
      while (parentId && !seen.has(parentId)) {
        seen.add(parentId);
        const anc = page.outline.getNode(parentId);
        if (!anc) break;
        ancestors.unshift(anc);
        parentId = anc.parentId;
      }
      if (ancestors.length > 0) {
        let wrapped: TodayFragment = fragments[0]!;
        for (let i = ancestors.length - 1; i >= 0; i -= 1) {
          const anc = ancestors[i]!;
          wrapped = {
            text: anc.text,
            ...(anc.mentions.length > 0 ? { mentions: [...anc.mentions] } : {}),
            ...(anc.todo ? { todo: anc.todo } : {}),
            children: [wrapped],
          };
        }
        markdownWithAncestors = serializeFragmentsToMarkdown(
          [wrapped],
          args.workspaceId,
          env.resolveSessionTitle,
          resolveMember,
        );
      }
    }
    return {
      fragmentsJson: JSON.stringify(fragments),
      markdown,
      ...(markdownWithAncestors ? { markdownWithAncestors } : {}),
    };
  }

  async function appendSessionToToday(args: {
    workspaceId: string;
    userId: string;
    date: string;
    sessionId: string;
    cachedSnapshotBase64?: string;
  }) {
    const page = loadPage(args);
    const wasOpen = page.hostOpen;
    const rootCount = page.outline.childIds(null).length;
    const intent = page.undo.structural(() =>
      page.outline.insertMentionNode(
        { parentId: null, index: rootCount },
        { kind: 'session', id: args.sessionId },
      ),
    );
    const nodeId =
      intent && 'nodeId' in intent
        ? intent.nodeId
        : (page.outline.childIds(null).at(-1) ?? '');
    const addition = additions.get(page.key) ?? { running: 0 };
    additions.set(page.key, addition);
    addition.running += 1;
    if (!wasOpen) {
      // The cached page may hold unsent edits, which are found once the server was read.
      await Promise.race([
        page.initialSync,
        delay(12_000, page.controller.signal).catch(() => {}),
      ]);
    }
    await page.uploadQueue;
    // Allow registration microtask to run before closing.
    if (!wasOpen) await new Promise((r) => setTimeout(r, 50));
    addition.running -= 1;
    if (addition.running === 0) additions.delete(page.key);
    // The page may have been closed, or closed and opened again, meanwhile.
    const current = pages.get(page.key);
    const exported =
      current?.doc.export({ mode: 'snapshot' }) ?? addition.closed;
    const snapshotBase64 =
      exported && exported.length <= MAX_TODAY_DOC_BYTES
        ? bytesToBase64(exported)
        : undefined;
    if (current && !current.hostOpen && addition.running === 0) {
      closePage(args);
    }
    return {
      nodeId,
      ...(snapshotBase64 ? { snapshotBase64 } : {}),
    };
  }

  return {
    listDates,
    openPage,
    closePage,
    closeAll,
    getSubtree,
    runCommand,
    extract,
    appendSessionToToday,
  };
}
