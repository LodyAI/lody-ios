import type { PlainCodeCollab } from './plain-code-collab';
import { sha256 } from '@noble/hashes/sha2.js';
import { projectControl } from './local-projects';
import {
  e2eeTransportSupportsMethod,
  isEncryptedWorkspace,
  sealedRpc,
} from './machine-rpc';
import {
  toSessionFileDisplayPath,
  toSessionFileRequestPath,
  type SessionFileRootMount,
} from '../protocol/session-file-roots.ts';

type Grant = () => Promise<{
  token: string;
  gatewayBaseUrl: string;
  bucketId?: string;
  attachmentToken?: string;
  encrypted?: boolean;
}>;

export type PageCoverage = 'complete' | 'partial' | 'limited';

export type E2eeCodeCollabV3Context = CodeCollabV3Context;
type CodeCollabV3Context = {
  hostInstance: string;
  capabilityGeneration: number;
  capabilities: Readonly<Record<string, number>>;
};

export type MachineContext = {
  workspaceId: string;
  machineId: string;
  getGrant: Grant;
  signal: AbortSignal;
};

export type FileContext = MachineContext & {
  ownerSessionId: string;
  /** Active authenticated user ID for scoping cached handles and cursors. */
  userId?: string;
  /** Project group members used in place; empty for ordinary sessions. */
  mounts?: readonly SessionFileRootMount[];
  /** Machine protocolCapabilities from trusted workspace metadata. */
  capabilities?: Readonly<Record<string, number>>;
  /** Verified workspace content mode (`plaintext` or `e2ee`). */
  workspaceMode?: 'plaintext' | 'e2ee';
  /** Trusted read-only E2EE Code Collab v3 context snapshot. */
  e2eeV3Context?: E2eeCodeCollabV3Context;
  plainV3?: PlainCodeCollab;
  /** Optional override for tests to report E2EE v3 transport method support. */
  supportsE2eeV3Method?: (method: string) => Promise<boolean> | boolean;
  /** Optional local project ID for legacy fallback directory listing. */
  localProjectId?: string;
};

export const CODE_COLLAB_DEFAULT_PAGE_LIMIT = 64;
export const CODE_COLLAB_MAX_PAGE_LIMIT = 128;
export const CODE_COLLAB_DIFF_WINDOW_BYTES = 65_536;
export const CODE_COLLAB_V1_MAX_SIDE_BYTES = 1 * 1024 * 1024;
export const CODE_COLLAB_MAX_DIFF_BLOB_BYTES = 10 * 1024 * 1024;
const CODE_COLLAB_V3_MAX_BLOCKS_PER_RESPONSE = 16;
const CODE_COLLAB_V3_MAX_READ_LENGTH = 262_144;
const MAX_SCOPED_CURSORS = 64;
const E2EE_V3_HOST_INSTANCE_RE = /^[0-9a-f]{32}$/u;
const SHA256_DIGEST_RE = /^sha256:([0-9a-f]{64})$/u;
const GIT_SHA1_KEY_RE = /^git:([0-9a-f]{40})$/u;
const GIT_SHA256_KEY_RE = /^git:([0-9a-f]{64})$/u;
const PADDED_BASE64_RE =
  /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/u;
const utf8Encoder = new TextEncoder();

function normalizePageLimit(limit: number | undefined): number {
  if (limit === undefined) return CODE_COLLAB_DEFAULT_PAGE_LIMIT;
  if (!Number.isInteger(limit) || limit < 1) {
    throw codedError('invalid_limit', 'limit must be a positive integer');
  }
  return Math.min(limit, CODE_COLLAB_MAX_PAGE_LIMIT);
}

function codedError(code: string, message?: string): Error & { code: string } {
  const error = new Error(message ?? code) as Error & { code: string };
  error.code = code;
  return error;
}

/** Split a display path into what a file RPC takes (web `toSessionFileRequestPath`). */
function at(ctx: FileContext, path: string) {
  return toSessionFileRequestPath(path, ctx.mounts ?? []);
}
function shown(ctx: FileContext, path: string, rootId?: string) {
  return toSessionFileDisplayPath(path, ctx.mounts ?? [], rootId);
}

function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.byteLength; i += 1) {
    out += bytes[i]!.toString(16).padStart(2, '0');
  }
  return out;
}

type EncodedText =
  | { encoding: 'plain' | 'utf8-plain'; text: string; rawBytes: number }
  | {
      encoding: 'gzip-base64' | 'utf8-gzip-base64';
      data: string;
      rawBytes: number;
    }
  | { encoding: 'base64'; data: string; rawBytes: number };

const bytesOf = (base64: string) =>
  Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));

function decodeStrictBase64(value: string): Uint8Array {
  if (value.length % 4 !== 0 || !PADDED_BASE64_RE.test(value)) {
    throw codedError('invalid_rpc_response', 'Invalid padded base64 payload');
  }
  return value.length === 0 ? new Uint8Array(0) : bytesOf(value);
}

async function gunzipFromBytes(
  compressed: Uint8Array,
  maxBytes: number,
): Promise<Uint8Array> {
  const stream = new Blob([Uint8Array.from(compressed)])
    .stream()
    .pipeThrough(new DecompressionStream('gzip'));
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel();
        throw codedError('too_large', 'Decompressed payload exceeds limit');
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}

async function gunzipBytes(
  base64: string,
  maxBytes: number,
): Promise<Uint8Array> {
  return gunzipFromBytes(bytesOf(base64), maxBytes);
}

async function gunzip(base64: string) {
  const bytes = await gunzipBytes(base64, CODE_COLLAB_MAX_DIFF_BLOB_BYTES);
  return new TextDecoder().decode(bytes);
}

export async function decodeText(payload: EncodedText): Promise<string> {
  switch (payload.encoding) {
    case 'plain':
    case 'utf8-plain':
      return payload.text;
    case 'gzip-base64':
    case 'utf8-gzip-base64':
      return gunzip(payload.data);
    case 'base64':
      return new TextDecoder().decode(bytesOf(payload.data));
  }
}

/**
 * Splits a UTF-8 byte buffer into a complete UTF-8 prefix and 0..3 trailing bytes
 * of an incomplete multi-byte character when more chunks will follow.
 */
function splitUtf8Boundary(
  bytes: Uint8Array,
  isFinal: boolean,
): { text: string; remainder: Uint8Array } {
  if (bytes.byteLength === 0) {
    return { text: '', remainder: new Uint8Array(0) };
  }
  if (isFinal) {
    return {
      text: new TextDecoder('utf-8', { fatal: false }).decode(bytes),
      remainder: new Uint8Array(0),
    };
  }
  let cut = bytes.byteLength;
  const maxInspect = Math.min(4, bytes.byteLength);
  for (let back = 1; back <= maxInspect; back += 1) {
    const byte = bytes[bytes.byteLength - back]!;
    if ((byte & 0x80) === 0) {
      break;
    }
    if ((byte & 0xc0) === 0xc0) {
      let expected = 0;
      if ((byte & 0xe0) === 0xc0) expected = 2;
      else if ((byte & 0xf0) === 0xe0) expected = 3;
      else if ((byte & 0xf8) === 0xf0) expected = 4;
      if (expected > back) {
        cut = bytes.byteLength - back;
      }
      break;
    }
  }
  return {
    text: new TextDecoder('utf-8', { fatal: false }).decode(
      bytes.subarray(0, cut),
    ),
    remainder:
      cut < bytes.byteLength
        ? Uint8Array.from(bytes.subarray(cut))
        : new Uint8Array(0),
  };
}

function concatBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
  if (a.byteLength === 0) return b;
  if (b.byteLength === 0) return a;
  const out = new Uint8Array(a.byteLength + b.byteLength);
  out.set(a, 0);
  out.set(b, a.byteLength);
  return out;
}

type Sha256Hasher = ReturnType<typeof sha256.create>;

function requireV3Sha256Hasher(digest: unknown): {
  hasher: Sha256Hasher;
  expectedHex: string;
} {
  if (typeof digest !== 'string') {
    throw codedError('digest_mismatch', 'v3 descriptor digest must be sha256');
  }
  const shaMatch = SHA256_DIGEST_RE.exec(digest);
  if (!shaMatch) {
    throw codedError(
      'digest_mismatch',
      'v3 descriptor digest must match sha256:<64-hex>',
    );
  }
  return { hasher: sha256.create(), expectedHex: shaMatch[1]! };
}

/**
 * Verifies a complete v1 diff blob against its declared key before any bytes
 * are decoded or handed to the UI. Supports `sha256:<64hex>`, `git:<40hex>`
 * (Git SHA-1 with `blob <len>\0` header), and `git:<64hex>` (Git SHA-256 with
 * `blob <len>\0` header). Unknown key formats fail closed.
 */
async function verifyFullBlobDigest(
  bytes: Uint8Array,
  key: string,
): Promise<void> {
  const shaMatch = SHA256_DIGEST_RE.exec(key);
  if (shaMatch) {
    const actual = bytesToHex(sha256(bytes));
    if (actual !== shaMatch[1]) {
      throw codedError('digest_mismatch', 'Diff blob SHA-256 mismatch');
    }
    return;
  }
  const gitSha256Match = GIT_SHA256_KEY_RE.exec(key);
  if (gitSha256Match) {
    const hasher = sha256.create();
    hasher.update(utf8Encoder.encode(`blob ${bytes.byteLength}\0`));
    hasher.update(bytes);
    const actual = bytesToHex(hasher.digest());
    if (actual !== gitSha256Match[1]) {
      throw codedError('digest_mismatch', 'Diff blob Git SHA-256 mismatch');
    }
    return;
  }
  const gitSha1Match = GIT_SHA1_KEY_RE.exec(key);
  if (gitSha1Match) {
    const header = utf8Encoder.encode(`blob ${bytes.byteLength}\0`);
    const framed = concatBytes(header, bytes);
    const digest = new Uint8Array(
      await crypto.subtle.digest('SHA-1', Uint8Array.from(framed)),
    );
    const actual = bytesToHex(digest);
    if (actual !== gitSha1Match[1]) {
      throw codedError('digest_mismatch', 'Diff blob Git SHA-1 mismatch');
    }
    return;
  }
  throw codedError('digest_mismatch', 'Unsupported diff blob key format');
}

function verifyBlockDigest(bytes: Uint8Array, expectedDigest: string): void {
  const match = SHA256_DIGEST_RE.exec(expectedDigest);
  if (!match) {
    throw codedError('digest_mismatch', 'Invalid block digest format');
  }
  const actual = bytesToHex(sha256(bytes));
  if (actual !== match[1]) {
    throw codedError('digest_mismatch', 'Block SHA-256 digest mismatch');
  }
}

type E2eeV3ReadCapability =
  | 'codeCollabV3E2eeBrowse'
  | 'codeCollabV3E2eeDiffList'
  | 'codeCollabV3E2eeFiles'
  | 'codeCollabV3E2eeDiff';

function hasE2eeV3Cap(
  context: E2eeCodeCollabV3Context,
  cap: E2eeV3ReadCapability,
): boolean {
  const caps = context.capabilities;
  if (cap === 'codeCollabV3E2eeBrowse') {
    return (
      caps.codeCollabV3E2eeBrowse === 1 || caps.codeCollabV3E2eeFiles === 1
    );
  }
  if (cap === 'codeCollabV3E2eeDiffList') {
    return (
      caps.codeCollabV3E2eeDiffList === 1 || caps.codeCollabV3E2eeDiff === 1
    );
  }
  return caps[cap] === 1;
}

const E2EE_V3_READ_CAP_KEYS = [
  'codeCollabV3E2eeBrowse',
  'codeCollabV3E2eeDiffList',
  'codeCollabV3E2eeFiles',
  'codeCollabV3E2eeDiff',
] as const;

function intersectE2eeV3Caps(
  incoming: Record<string, unknown>,
  trusted: Readonly<Record<string, number>>,
): Record<string, number> {
  const files = incoming.codeCollabV3E2eeFiles === 1;
  const browse = files || incoming.codeCollabV3E2eeBrowse === 1;
  const diff = incoming.codeCollabV3E2eeDiff === 1;
  const diffList = diff || incoming.codeCollabV3E2eeDiffList === 1;
  const normalized: Record<string, number> = {};
  if (browse) normalized.codeCollabV3E2eeBrowse = 1;
  if (diffList) normalized.codeCollabV3E2eeDiffList = 1;
  if (files) normalized.codeCollabV3E2eeFiles = 1;
  if (diff) normalized.codeCollabV3E2eeDiff = 1;
  const out: Record<string, number> = {};
  for (const key of E2EE_V3_READ_CAP_KEYS) {
    if (normalized[key] === 1 && trusted[key] === 1) {
      out[key] = 1;
    }
  }
  return out;
}

function parseContextMismatchUpdate(
  raw: Record<string, unknown>,
  requiredCap: E2eeV3ReadCapability,
  active: E2eeCodeCollabV3Context,
): E2eeCodeCollabV3Context | undefined {
  const hostInstance = raw.hostInstance;
  const capabilityGeneration = raw.capabilityGeneration;
  const caps = raw.capabilities;
  if (
    typeof hostInstance !== 'string' ||
    !E2EE_V3_HOST_INSTANCE_RE.test(hostInstance)
  ) {
    return undefined;
  }
  if (
    typeof capabilityGeneration !== 'number' ||
    !Number.isInteger(capabilityGeneration) ||
    capabilityGeneration < 1 ||
    !Number.isSafeInteger(capabilityGeneration)
  ) {
    return undefined;
  }
  if (
    hostInstance === active.hostInstance &&
    capabilityGeneration === active.capabilityGeneration
  ) {
    return undefined;
  }
  if (!caps || typeof caps !== 'object' || Array.isArray(caps)) {
    return undefined;
  }
  // Never escalate beyond the trusted read-only capabilities already authorized by Meta.
  const intersected = intersectE2eeV3Caps(
    caps as Record<string, unknown>,
    active.capabilities,
  );
  const next: E2eeCodeCollabV3Context = {
    hostInstance,
    capabilityGeneration,
    capabilities: intersected,
  };
  return hasE2eeV3Cap(next, requiredCap) ? next : undefined;
}

function hasPlainV3Cap(
  context: CodeCollabV3Context,
  cap: E2eeV3ReadCapability,
): boolean {
  const caps = context.capabilities;
  switch (cap) {
    case 'codeCollabV3E2eeBrowse':
      return (
        caps.codeCollabV3StreamsBrowse === 1 ||
        caps.codeCollabV3StreamsFiles === 1
      );
    case 'codeCollabV3E2eeFiles':
      return caps.codeCollabV3StreamsFiles === 1;
    case 'codeCollabV3E2eeDiffList':
      return (
        caps.codeCollabV3StreamsDiffList === 1 ||
        caps.codeCollabV3StreamsDiff === 1
      );
    case 'codeCollabV3E2eeDiff':
      return caps.codeCollabV3StreamsDiff === 1;
  }
}

function e2eeV3OverrideKey(ctx: FileContext): string {
  return JSON.stringify([ctx.workspaceId, ctx.machineId, ctx.userId ?? '']);
}

async function refreshV3Context(
  ctx: FileContext,
  active: CodeCollabV3Context,
  response: Record<string, unknown>,
  cap: E2eeV3ReadCapability,
) {
  if (!ctx.plainV3) {
    const epoch = cacheEpoch;
    const updated = parseContextMismatchUpdate(response, cap, active);
    if (updated && ctx.workspaceMode === 'e2ee' && ctx.e2eeV3Context) {
      if (epoch === cacheEpoch) {
        const key = e2eeV3OverrideKey(ctx);
        const existing = refreshedE2eeV3Contexts.get(key);
        let mergedCaps = updated.capabilities;
        if (
          existing &&
          existing.epoch === epoch &&
          existing.context.hostInstance === updated.hostInstance &&
          existing.context.capabilityGeneration === updated.capabilityGeneration
        ) {
          mergedCaps = {
            ...existing.context.capabilities,
            ...updated.capabilities,
          };
        }
        if (
          !refreshedE2eeV3Contexts.has(key) &&
          refreshedE2eeV3Contexts.size >= MAX_SCOPED_CURSORS
        ) {
          const oldest = refreshedE2eeV3Contexts.keys().next().value;
          if (oldest !== undefined) refreshedE2eeV3Contexts.delete(oldest);
        }
        refreshedE2eeV3Contexts.set(key, {
          epoch,
          baseHostInstance: ctx.e2eeV3Context.hostInstance,
          baseGeneration: ctx.e2eeV3Context.capabilityGeneration,
          context: {
            hostInstance: updated.hostInstance,
            capabilityGeneration: updated.capabilityGeneration,
            capabilities: mergedCaps,
          },
        });
      }
    }
    return updated;
  }
  // The authenticated mismatch expired the cached snapshot. Only native session
  // access can authorize another Host instance on ordinary Streams.
  const next = await ctx.plainV3.context();
  if (
    next &&
    hasPlainV3Cap(next, cap) &&
    (next.hostInstance !== active.hostInstance ||
      next.capabilityGeneration !== active.capabilityGeneration)
  )
    return next;
  return undefined;
}

async function resolveV3Context(
  ctx: FileContext,
  requiredCap: E2eeV3ReadCapability,
  methods: readonly string[],
): Promise<CodeCollabV3Context | undefined> {
  if (ctx.workspaceMode === 'plaintext') {
    if (!ctx.plainV3) throw new Error('rpc_identity_unavailable');
    if (await isEncryptedWorkspace(ctx.workspaceId, ctx.getGrant))
      throw new Error('workspace_changed');
    const snapshot = await ctx.plainV3.context();
    if (!snapshot || !hasPlainV3Cap(snapshot, requiredCap)) return undefined;
    return snapshot;
  }
  if (ctx.workspaceMode !== 'e2ee') return undefined;
  const metaSnapshot = ctx.e2eeV3Context;
  if (!metaSnapshot || !hasE2eeV3Cap(metaSnapshot, requiredCap))
    return undefined;
  if (
    typeof metaSnapshot.hostInstance !== 'string' ||
    !E2EE_V3_HOST_INSTANCE_RE.test(metaSnapshot.hostInstance) ||
    !Number.isInteger(metaSnapshot.capabilityGeneration) ||
    metaSnapshot.capabilityGeneration < 1
  ) {
    return undefined;
  }
  // E2EE v3 must use the actual signed E2EE feature RPC channel.
  if (!(await isEncryptedWorkspace(ctx.workspaceId, ctx.getGrant))) {
    return undefined;
  }
  const checkMethod =
    ctx.supportsE2eeV3Method ??
    ((method: string) => e2eeTransportSupportsMethod(method));
  for (const method of methods) {
    if ((await checkMethod(method)) !== true) return undefined;
  }
  // Reuse an authenticated Host-restart context_mismatch update while Meta
  // still holds the pre-restart snapshot so subsequent readFileChunk / paged
  // calls stay consistent with the issued handle.
  const overrideKey = e2eeV3OverrideKey(ctx);
  const override = refreshedE2eeV3Contexts.get(overrideKey);
  if (override) {
    if (
      override.epoch === cacheEpoch &&
      override.baseHostInstance === metaSnapshot.hostInstance &&
      override.baseGeneration === metaSnapshot.capabilityGeneration
    ) {
      const intersected = intersectE2eeV3Caps(
        override.context.capabilities,
        metaSnapshot.capabilities,
      );
      const effective: E2eeCodeCollabV3Context = {
        hostInstance: override.context.hostInstance,
        capabilityGeneration: override.context.capabilityGeneration,
        capabilities: intersected,
      };
      if (hasE2eeV3Cap(effective, requiredCap)) {
        return effective;
      }
    } else {
      refreshedE2eeV3Contexts.delete(overrideKey);
    }
  }
  return metaSnapshot;
}

function supportsDiffBlobs(ctx: FileContext): boolean {
  return ctx.capabilities?.codeCollabDiffBlobs === 1;
}

function supportsOnDemandQueries(ctx: FileContext): boolean {
  return ctx.capabilities?.codeCollabOnDemandQueries === 1;
}

function supportsSessionDirectoryListing(ctx: FileContext): boolean {
  return Number(ctx.capabilities?.sessionDirectoryListing ?? 0) >= 1;
}

type Snapshot =
  | { kind: 'text'; text: EncodedText }
  | { kind: 'missing' | 'binary' | 'too_large' };
export type DiffSide = { kind: Snapshot['kind']; text?: string };

async function side(snapshot: Snapshot): Promise<DiffSide> {
  if (snapshot.kind === 'text')
    return { kind: 'text', text: await decodeText(snapshot.text) };
  if (snapshot.kind === 'missing') return { kind: 'missing', text: '' };
  return { kind: snapshot.kind };
}

type DiffResponse =
  | {
      status: 'ok';
      path: string;
      oldSnapshot: Snapshot;
      newSnapshot: Snapshot;
      add?: number;
      del?: number;
    }
  | { status: 'unavailable'; path: string; reason: string; message?: string };

export type DiffResult =
  | {
      status: 'ok';
      base: 'turn' | 'current';
      path: string;
      old: DiffSide;
      new: DiffSide;
      add?: number;
      del?: number;
      nextCursor?: string;
      coverage?: PageCoverage;
    }
  | {
      status: 'unavailable';
      base: 'turn' | 'current';
      path: string;
      reason: string;
      message?: string;
    };

async function toDiffResult(
  response: DiffResponse,
  base: 'turn' | 'current',
  displayPath: (path: string) => string,
): Promise<DiffResult> {
  if (response.status !== 'ok')
    return {
      status: 'unavailable',
      base,
      path: displayPath(response.path),
      reason: response.reason,
      message: response.message,
    };
  return {
    status: 'ok',
    base,
    path: displayPath(response.path),
    old: await side(response.oldSnapshot),
    new: await side(response.newSnapshot),
    add: response.add,
    del: response.del,
  };
}

type DiffBlobDescriptor = {
  key: string;
  rawBytes: number;
};

type DiffManifestEntry = {
  path: string;
  previousPath?: string;
  add?: number;
  del?: number;
  status:
    'ok' | 'binary' | 'missing' | 'too_large' | 'not_changed' | 'unavailable';
  error?: { code?: string; message?: string };
  base: DiffBlobDescriptor | null;
  head: DiffBlobDescriptor | null;
  version?: string;
};

type DiffManifestResponse =
  | {
      status: 'ok';
      base?: string;
      entries: DiffManifestEntry[];
      nextCursor: string | null;
    }
  | {
      status: 'unavailable';
      reason: string;
      message?: string;
    };

type ReadBlobResponse = {
  offset: number;
  length: number;
  totalBytes: number;
  encoding: 'gzip-base64';
  data: string;
};

type V3Block = {
  version: string;
  offset: number;
  rawLength: number;
  totalBytes: number;
  encoding: 'raw' | 'gzip' | 'zstd';
  encodedLength: number;
  blockDigest: string;
  data: string;
};

type V3DiffSideDescriptor = {
  handle: string;
  version: string;
  rawBytes: number;
  digest: string;
  blockBytes: number;
};

type V3DiffFileDetail = {
  path: string;
  status?:
    'ok' | 'binary' | 'missing' | 'too_large' | 'not_changed' | 'unavailable';
  base: V3DiffSideDescriptor | null;
  head: V3DiffSideDescriptor | null;
};

type V3DiffListEntry =
  | {
      path: string;
      previousPath?: string;
      status: 'ok' | 'binary' | 'missing' | 'too_large' | 'unavailable';
      add?: number;
      del?: number;
      version?: string;
    }
  | { error: 'item_too_large'; itemId: string };

type V3SideCursorState = {
  handle: string;
  version: string;
  rawBytes: number;
  digest: string;
  offset: number;
  remainder: Uint8Array;
  hasher: { hasher: Sha256Hasher; expectedHex: string };
};

type VerifiedTextSliceState = {
  bytes: Uint8Array;
  offset: number;
  remainder: Uint8Array;
};

type DiffCursorEntry =
  | {
      protocol: 'v1-verified';
      workspaceId: string;
      accessScope: string;
      machineId: string;
      sessionId: string;
      rootId: string;
      path: string;
      displayPath: string;
      base: 'turn' | 'current';
      scope?: 'branch' | 'uncommitted';
      turnId?: string;
      add?: number;
      del?: number;
      oldKind: DiffSide['kind'];
      newKind: DiffSide['kind'];
      oldSlice: VerifiedTextSliceState | null;
      newSlice: VerifiedTextSliceState | null;
    }
  | {
      protocol: 'v3';
      workspaceId: string;
      accessScope: string;
      machineId: string;
      sessionId: string;
      rootId: string;
      path: string;
      displayPath: string;
      base: 'turn' | 'current';
      scope?: 'branch' | 'uncommitted';
      turnId?: string;
      comparisonId: string;
      hostInstance: string;
      capabilityGeneration: number;
      add?: number;
      del?: number;
      oldSide: V3SideCursorState | null;
      newSide: V3SideCursorState | null;
    };

type ListPageCursorEntry = {
  kind: 'dir' | 'changes';
  protocol: 'v3' | 'on-demand' | 'manifest';
  workspaceId: string;
  accessScope: string;
  machineId: string;
  sessionId: string;
  rootId?: string;
  relativePath?: string;
  userId?: string;
  scope?: 'branch' | 'uncommitted';
  hostInstance?: string;
  capabilityGeneration?: number;
  serverCursor: string;
  stickyLimited: boolean;
};

const V3_REVISION_PREFIX = 'cc3.';

type V3FileHandleEntry = {
  epoch: number;
  workspaceId: string;
  machineId: string;
  sessionId: string;
  ownerSessionId: string;
  userId: string;
  rootId: string;
  path: string;
  hostInstance: string;
  capabilityGeneration: number;
  handle: string;
  version: string;
  rawBytes: number;
};

type RefreshedE2eeV3ContextEntry = {
  epoch: number;
  baseHostInstance: string;
  baseGeneration: number;
  context: E2eeCodeCollabV3Context;
};

let cacheEpoch = 1;
const diffCursors = new Map<string, DiffCursorEntry>();
const listPageCursors = new Map<string, ListPageCursorEntry>();
const v3FileHandles = new Map<string, V3FileHandleEntry>();
const refreshedE2eeV3Contexts = new Map<string, RefreshedE2eeV3ContextEntry>();

export function clearDiffCursors(): void {
  cacheEpoch += 1;
  diffCursors.clear();
  listPageCursors.clear();
  v3FileHandles.clear();
  refreshedE2eeV3Contexts.clear();
}

type PageContext = FileContext & {
  accessScope: string;
  assertCurrent: () => void;
};
const inFlightCursors = new Set<string>();

// A V1 continuation can deliver verified bytes without another Host check.
// Bind every cursor to the caller and the session owner. Fence both protocols
// before advancing or storing a page after an asynchronous read.
function guardedPages<A extends { cursor?: string }, R>(
  read: (ctx: PageContext, args: A) => Promise<R>,
) {
  return async (ctx: FileContext, args: A): Promise<R> => {
    const epoch = cacheEpoch;
    const { cursor } = args;
    const assertCurrent = () => {
      if (epoch !== cacheEpoch) throw codedError('stale');
    };
    if (cursor) {
      if (inFlightCursors.has(cursor)) throw codedError('invalid_cursor');
      inFlightCursors.add(cursor);
    }
    try {
      const result = await read(
        {
          ...ctx,
          accessScope: JSON.stringify([
            ctx.userId,
            ctx.ownerSessionId,
            ctx.workspaceMode,
          ]),
          assertCurrent,
        },
        args,
      );
      assertCurrent();
      return result;
    } finally {
      if (cursor) inFlightCursors.delete(cursor);
    }
  };
}

function putBoundedCursor<T>(
  map: Map<string, T>,
  prefix: string,
  entry: T,
): string {
  const token = `${prefix}_${bytesToHex(crypto.getRandomValues(new Uint8Array(12)))}`;
  if (map.size >= MAX_SCOPED_CURSORS) {
    const oldest = map.keys().next().value;
    if (oldest !== undefined) map.delete(oldest);
  }
  map.set(token, entry);
  return token;
}

function storeDiffCursor(entry: DiffCursorEntry): string {
  return putBoundedCursor(diffCursors, 'dcur', entry);
}

function storeListPageCursor(entry: ListPageCursorEntry): string {
  return putBoundedCursor(listPageCursors, 'lcur', entry);
}

function peekDiffCursor(
  token: string,
  expected: {
    workspaceId: string;
    accessScope: string;
    machineId: string;
    sessionId: string;
    rootId: string;
    path: string;
    base: 'turn' | 'current';
    scope?: 'branch' | 'uncommitted';
    turnId?: string;
  },
): DiffCursorEntry {
  const entry = diffCursors.get(token);
  if (!entry) {
    throw codedError('invalid_cursor', 'Unknown or expired diff cursor');
  }
  if (
    entry.workspaceId !== expected.workspaceId ||
    entry.accessScope !== expected.accessScope ||
    entry.machineId !== expected.machineId ||
    entry.sessionId !== expected.sessionId ||
    entry.path !== expected.path ||
    entry.rootId !== expected.rootId ||
    entry.base !== expected.base ||
    entry.scope !== expected.scope ||
    entry.turnId !== expected.turnId
  ) {
    throw codedError(
      'invalid_cursor',
      'Diff cursor does not match target request',
    );
  }
  return entry;
}

function peekListPageCursor(
  token: string,
  expected: {
    kind: 'dir' | 'changes';
    protocol: 'v3' | 'on-demand' | 'manifest';
    workspaceId: string;
    accessScope: string;
    machineId: string;
    sessionId: string;
    rootId?: string;
    relativePath?: string;
    userId?: string;
    scope?: 'branch' | 'uncommitted';
    hostInstance?: string;
    capabilityGeneration?: number;
  },
): ListPageCursorEntry {
  const entry = listPageCursors.get(token);
  if (!entry) {
    throw codedError('invalid_cursor', 'Unknown or expired page cursor');
  }
  if (
    entry.kind !== expected.kind ||
    entry.protocol !== expected.protocol ||
    entry.workspaceId !== expected.workspaceId ||
    entry.accessScope !== expected.accessScope ||
    entry.machineId !== expected.machineId ||
    entry.sessionId !== expected.sessionId ||
    entry.rootId !== expected.rootId ||
    entry.relativePath !== expected.relativePath ||
    entry.userId !== expected.userId ||
    entry.scope !== expected.scope ||
    entry.hostInstance !== expected.hostInstance ||
    entry.capabilityGeneration !== expected.capabilityGeneration
  ) {
    throw codedError(
      'invalid_cursor',
      'Page cursor does not match active protocol, host, or scope',
    );
  }
  return entry;
}

/**
 * Reads all 64 KiB chunks of a v1 diff blob (up to 1 MiB per side) and verifies
 * the full digest (SHA-256, Git SHA-1, or Git SHA-256) before returning bytes.
 */
async function readAndVerifyFullV1Blob(
  ctx: FileContext,
  sessionId: string,
  rootId: string | undefined,
  blob: DiffBlobDescriptor,
): Promise<{ kind: 'text'; bytes: Uint8Array } | { kind: 'too_large' }> {
  if (
    !Number.isInteger(blob.rawBytes) ||
    blob.rawBytes < 0 ||
    blob.rawBytes > CODE_COLLAB_V1_MAX_SIDE_BYTES
  ) {
    return { kind: 'too_large' };
  }
  const assembled = new Uint8Array(blob.rawBytes);
  let offset = 0;
  while (offset < blob.rawBytes) {
    const length = Math.min(
      CODE_COLLAB_DIFF_WINDOW_BYTES,
      blob.rawBytes - offset,
    );
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/read-blob',
      ctx.ownerSessionId,
      {
        sessionId,
        ...(rootId ? { rootId } : {}),
        key: blob.key,
        offset,
        length,
      },
      ctx.getGrant,
      ctx.signal,
    )) as ReadBlobResponse;
    if (
      !response ||
      response.encoding !== 'gzip-base64' ||
      typeof response.data !== 'string' ||
      response.offset !== offset ||
      response.totalBytes !== blob.rawBytes ||
      !Number.isInteger(response.length) ||
      response.length <= 0 ||
      response.offset + response.length > response.totalBytes
    ) {
      throw codedError('invalid_rpc_response', 'Malformed read-blob response');
    }
    const decoded = await gunzipBytes(
      response.data,
      Math.max(response.length, CODE_COLLAB_DIFF_WINDOW_BYTES),
    );
    if (decoded.byteLength !== response.length) {
      throw codedError(
        'invalid_rpc_response',
        'Decoded blob byte length mismatch',
      );
    }
    assembled.set(decoded, offset);
    offset += decoded.byteLength;
  }
  await verifyFullBlobDigest(assembled, blob.key);
  return { kind: 'text', bytes: assembled };
}

function sliceVerifiedWindow(state: VerifiedTextSliceState): {
  text: string;
  done: boolean;
} {
  if (state.offset >= state.bytes.byteLength) {
    const final = splitUtf8Boundary(state.remainder, true);
    state.remainder = new Uint8Array(0);
    return { text: final.text, done: true };
  }
  const end = Math.min(
    state.bytes.byteLength,
    state.offset + CODE_COLLAB_DIFF_WINDOW_BYTES,
  );
  const chunk = state.bytes.subarray(state.offset, end);
  state.offset = end;
  const done = state.offset >= state.bytes.byteLength;
  const combined = concatBytes(state.remainder, chunk);
  const split = splitUtf8Boundary(combined, done);
  state.remainder = split.remainder;
  return { text: split.text, done };
}

async function decodeV3Blocks(
  blocks: readonly V3Block[],
  expectedVersion: string,
  expectedTotalBytes: number,
  startOffset: number,
  maxLength: number,
  nextOffset: number | null,
): Promise<{ raw: Uint8Array; endOffset: number; blockCount: number }> {
  if (!Array.isArray(blocks)) {
    throw codedError('invalid_rpc_response', 'v3 blocks must be an array');
  }
  const rangeEnd = Math.min(expectedTotalBytes, startOffset + maxLength);
  if (blocks.length === 0) {
    if (nextOffset !== null || startOffset !== rangeEnd) {
      throw codedError(
        'invalid_rpc_response',
        'Empty v3 blocks require nextOffset: null at EOF',
      );
    }
    return { raw: new Uint8Array(0), endOffset: startOffset, blockCount: 0 };
  }
  const parts: Uint8Array[] = [];
  let cursor = startOffset;
  let totalRaw = 0;
  for (const block of blocks) {
    if (
      block.version !== expectedVersion ||
      block.totalBytes !== expectedTotalBytes ||
      block.offset !== cursor ||
      !Number.isInteger(block.rawLength) ||
      block.rawLength < 1 ||
      block.rawLength > CODE_COLLAB_DIFF_WINDOW_BYTES ||
      !Number.isInteger(block.encodedLength) ||
      block.encodedLength < 1 ||
      block.encodedLength > CODE_COLLAB_DIFF_WINDOW_BYTES ||
      typeof block.data !== 'string'
    ) {
      throw codedError(
        'invalid_rpc_response',
        'Non-contiguous or malformed v3 block',
      );
    }
    if (block.encoding === 'raw' && block.encodedLength !== block.rawLength) {
      throw codedError(
        'invalid_rpc_response',
        'v3 raw block encodedLength must equal rawLength',
      );
    }
    const encodedBytes = decodeStrictBase64(block.data);
    if (encodedBytes.byteLength !== block.encodedLength) {
      throw codedError(
        'invalid_rpc_response',
        'v3 block decoded base64 length does not match encodedLength',
      );
    }
    let rawBytes: Uint8Array;
    if (block.encoding === 'raw') {
      rawBytes = encodedBytes;
    } else if (block.encoding === 'gzip') {
      rawBytes = await gunzipFromBytes(encodedBytes, block.rawLength);
    } else {
      throw codedError(
        'unsupported_encoding',
        `Unsupported v3 block encoding: ${block.encoding}`,
      );
    }
    if (rawBytes.byteLength !== block.rawLength) {
      throw codedError('invalid_rpc_response', 'v3 block rawLength mismatch');
    }
    verifyBlockDigest(rawBytes, block.blockDigest);
    cursor += rawBytes.byteLength;
    totalRaw += rawBytes.byteLength;
    if (cursor > rangeEnd || totalRaw > CODE_COLLAB_V3_MAX_READ_LENGTH) {
      throw codedError('invalid_rpc_response', 'v3 block range overflow');
    }
    parts.push(rawBytes);
  }
  if (nextOffset !== null) {
    if (
      !Number.isInteger(nextOffset) ||
      nextOffset !== cursor ||
      nextOffset <= startOffset ||
      nextOffset >= rangeEnd
    ) {
      throw codedError(
        'invalid_rpc_response',
        'v3 block nextOffset must advance strictly within requested range',
      );
    }
  } else if (cursor !== rangeEnd) {
    throw codedError(
      'invalid_rpc_response',
      'v3 nextOffset: null requires reaching requested range end or EOF',
    );
  }
  const combined = new Uint8Array(totalRaw);
  let pos = 0;
  for (const part of parts) {
    combined.set(part, pos);
    pos += part.byteLength;
  }
  return { raw: combined, endOffset: cursor, blockCount: blocks.length };
}

function advanceV3SideWithRaw(
  state: V3SideCursorState,
  raw: Uint8Array,
): { text: string; done: boolean } {
  state.hasher.hasher.update(raw);
  state.offset += raw.byteLength;
  const done = state.offset >= state.rawBytes;
  if (done) {
    const digest = bytesToHex(state.hasher.hasher.digest());
    if (digest !== state.hasher.expectedHex) {
      throw codedError('digest_mismatch', 'v3 diff side digest mismatch');
    }
  }
  const combined = concatBytes(state.remainder, raw);
  const split = splitUtf8Boundary(combined, done);
  state.remainder = split.remainder;
  return { text: split.text, done };
}

async function readV3DiffWindow(
  ctx: PageContext,
  cursor: Extract<DiffCursorEntry, { protocol: 'v3' }>,
  consumeToken?: string,
): Promise<DiffResult> {
  const reads: { handle: string; offset: number; length: number }[] = [];
  const targets: ('old' | 'new')[] = [];
  if (cursor.oldSide && cursor.oldSide.offset < cursor.oldSide.rawBytes) {
    reads.push({
      handle: cursor.oldSide.handle,
      offset: cursor.oldSide.offset,
      length: Math.min(
        CODE_COLLAB_DIFF_WINDOW_BYTES,
        cursor.oldSide.rawBytes - cursor.oldSide.offset,
      ),
    });
    targets.push('old');
  }
  if (cursor.newSide && cursor.newSide.offset < cursor.newSide.rawBytes) {
    reads.push({
      handle: cursor.newSide.handle,
      offset: cursor.newSide.offset,
      length: Math.min(
        CODE_COLLAB_DIFF_WINDOW_BYTES,
        cursor.newSide.rawBytes - cursor.newSide.offset,
      ),
    });
    targets.push('new');
  }
  let oldText = '';
  let newText = '';
  if (reads.length > 0) {
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-diff-read',
      ctx.ownerSessionId,
      {
        sessionId: cursor.sessionId,
        rootId: cursor.rootId,
        hostInstance: cursor.hostInstance,
        capabilityGeneration: cursor.capabilityGeneration,
        comparisonId: cursor.comparisonId,
        reads,
        acceptEncodings: ['raw', 'gzip'],
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as
      | {
          status: 'ok';
          results: {
            index: number;
            blocks?: V3Block[];
            nextOffset?: number | null;
            error?: { code: string };
          }[];
          nextIndex: number | null;
        }
      | { status: 'error'; code: string };
    if (!response || response.status !== 'ok') {
      const code =
        response && response.status === 'error'
          ? response.code
          : 'invalid_rpc_response';
      if (
        consumeToken &&
        (code === 'stale' ||
          code === 'handle_expired' ||
          code === 'permission_denied' ||
          code === 'forbidden' ||
          code === 'context_mismatch')
      ) {
        diffCursors.delete(consumeToken);
      }
      return {
        status: 'unavailable',
        base: cursor.base,
        path: cursor.displayPath,
        reason: code,
      };
    }
    if (
      !Array.isArray(response.results) ||
      response.results.length === 0 ||
      response.results.length > reads.length
    ) {
      throw codedError(
        'invalid_rpc_response',
        'v3 diff-read results length out of bounds',
      );
    }
    let totalBlocks = 0;
    let totalRaw = 0;
    const decodedBySide: { side: 'old' | 'new'; raw: Uint8Array }[] = [];
    for (let i = 0; i < response.results.length; i += 1) {
      const item = response.results[i]!;
      if (item.index !== i) {
        throw codedError(
          'invalid_rpc_response',
          'v3 diff-read results must be sequentially indexed from 0',
        );
      }
      const sideKey = targets[i]!;
      const req = reads[i]!;
      const isLast = i === response.results.length - 1;
      if (item.error) {
        if (item.blocks !== undefined || item.nextOffset !== undefined) {
          throw codedError(
            'invalid_rpc_response',
            'v3 diff-read error item must not carry blocks or nextOffset',
          );
        }
        return {
          status: 'unavailable',
          base: cursor.base,
          path: cursor.displayPath,
          reason: item.error.code,
        };
      }
      if (item.blocks === undefined || item.nextOffset === undefined) {
        throw codedError(
          'invalid_rpc_response',
          'v3 diff-read item missing blocks or nextOffset',
        );
      }
      if (!isLast && item.nextOffset !== null) {
        throw codedError(
          'invalid_rpc_response',
          'Only the last v3 diff-read item may be a short read',
        );
      }
      const sideState = sideKey === 'old' ? cursor.oldSide! : cursor.newSide!;
      const decoded = await decodeV3Blocks(
        item.blocks,
        sideState.version,
        sideState.rawBytes,
        req.offset,
        req.length,
        item.nextOffset,
      );
      totalBlocks += decoded.blockCount;
      totalRaw += decoded.raw.byteLength;
      if (
        totalBlocks > CODE_COLLAB_V3_MAX_BLOCKS_PER_RESPONSE ||
        totalRaw > CODE_COLLAB_V3_MAX_READ_LENGTH
      ) {
        throw codedError(
          'invalid_rpc_response',
          'v3 diff-read response exceeds block or byte budget',
        );
      }
      decodedBySide.push({ side: sideKey, raw: decoded.raw });
    }
    const lastItem = response.results[response.results.length - 1]!;
    const lastWasShortRead =
      lastItem.error === undefined && lastItem.nextOffset !== null;
    let expectedNextIndex: number | null = null;
    if (lastWasShortRead) {
      expectedNextIndex = response.results.length - 1;
    } else if (response.results.length < reads.length) {
      expectedNextIndex = response.results.length;
    }
    if (response.nextIndex !== expectedNextIndex) {
      throw codedError(
        'invalid_rpc_response',
        'v3 diff-read nextIndex does not match returned results',
      );
    }
    ctx.assertCurrent();
    // Commit cursor consumption and state advancement only after full response validation.
    if (consumeToken) diffCursors.delete(consumeToken);
    for (const entry of decodedBySide) {
      const sideState =
        entry.side === 'old' ? cursor.oldSide! : cursor.newSide!;
      const advanced = advanceV3SideWithRaw(sideState, entry.raw);
      if (entry.side === 'old') oldText = advanced.text;
      else newText = advanced.text;
    }
  } else {
    if (consumeToken) diffCursors.delete(consumeToken);
    if (cursor.oldSide && cursor.oldSide.remainder.byteLength > 0) {
      oldText = advanceV3SideWithRaw(cursor.oldSide, new Uint8Array(0)).text;
    }
    if (cursor.newSide && cursor.newSide.remainder.byteLength > 0) {
      newText = advanceV3SideWithRaw(cursor.newSide, new Uint8Array(0)).text;
    }
  }
  const oldDone =
    !cursor.oldSide ||
    (cursor.oldSide.offset >= cursor.oldSide.rawBytes &&
      cursor.oldSide.remainder.byteLength === 0);
  const newDone =
    !cursor.newSide ||
    (cursor.newSide.offset >= cursor.newSide.rawBytes &&
      cursor.newSide.remainder.byteLength === 0);
  const hasMore = !oldDone || !newDone;
  const nextCursor = hasMore ? storeDiffCursor(cursor) : undefined;
  return {
    status: 'ok',
    base: cursor.base,
    path: cursor.displayPath,
    old: cursor.oldSide
      ? { kind: 'text', text: oldText }
      : { kind: 'missing', text: '' },
    new: cursor.newSide
      ? { kind: 'text', text: newText }
      : { kind: 'missing', text: '' },
    add: cursor.add,
    del: cursor.del,
    ...(nextCursor ? { nextCursor } : {}),
    coverage: hasMore ? 'partial' : 'complete',
  };
}

export type WorkspaceChanges =
  | {
      status: 'ok';
      base: string;
      files: {
        path: string;
        add?: number;
        del?: number;
        kind?: 'added' | 'deleted' | 'modified';
      }[];
      nextCursor?: string;
      coverage?: PageCoverage;
    }
  | { status: 'unavailable'; reason: string; message?: string };

function mapManifestEntryKind(
  entry: DiffManifestEntry,
): 'added' | 'deleted' | 'modified' | undefined {
  if (entry.status === 'missing') return 'deleted';
  if (entry.base === null && entry.head !== null) return 'added';
  if (entry.base !== null && entry.head === null) return 'deleted';
  if (entry.base !== null && entry.head !== null) return 'modified';
  return undefined;
}

async function workspaceChangesV3(
  ctx: PageContext,
  v3Context: CodeCollabV3Context,
  args: {
    sessionId: string;
    scope?: 'branch' | 'uncommitted';
    cursor?: string;
    limit?: number;
  },
): Promise<WorkspaceChanges> {
  const limit = normalizePageLimit(args.limit);
  const priorCursor =
    args.cursor !== undefined
      ? peekListPageCursor(args.cursor, {
          kind: 'changes',
          protocol: 'v3',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          scope: args.scope,
          hostInstance: v3Context.hostInstance,
          capabilityGeneration: v3Context.capabilityGeneration,
        })
      : undefined;
  let activeContext = v3Context;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-diff',
      ctx.ownerSessionId,
      {
        sessionId: args.sessionId,
        rootId: 'main',
        hostInstance: activeContext.hostInstance,
        capabilityGeneration: activeContext.capabilityGeneration,
        source: {
          kind: 'current',
          ...(args.scope === undefined ? {} : { scope: args.scope }),
        },
        limit,
        ...(priorCursor ? { cursor: priorCursor.serverCursor } : {}),
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as
      | {
          status: 'ok';
          base?: string;
          entries: V3DiffListEntry[];
          nextCursor: string | null;
          coverage: PageCoverage;
        }
      | {
          status: 'error';
          code: string;
          hostInstance?: string;
          capabilityGeneration?: number;
          capabilities?: Record<string, number>;
        };
    if (!response) {
      throw codedError('invalid_rpc_response', 'Empty v3-diff response');
    }
    if (response.status === 'error') {
      if (
        response.code === 'context_mismatch' &&
        attempt === 0 &&
        args.cursor === undefined
      ) {
        const refreshed = await refreshV3Context(
          ctx,
          activeContext,
          response as unknown as Record<string, unknown>,
          'codeCollabV3E2eeDiffList',
        );
        if (refreshed) {
          activeContext = refreshed;
          continue;
        }
      }
      if (
        args.cursor &&
        (response.code === 'stale' ||
          response.code === 'permission_denied' ||
          response.code === 'forbidden' ||
          response.code === 'context_mismatch')
      ) {
        listPageCursors.delete(args.cursor);
      }
      return { status: 'unavailable', reason: response.code };
    }
    if (response.status !== 'ok' || !Array.isArray(response.entries)) {
      throw codedError(
        'invalid_rpc_response',
        'Malformed v3-diff list response',
      );
    }
    let stickyLimited =
      (priorCursor?.stickyLimited ?? false) || response.coverage === 'limited';
    const files: {
      path: string;
      add?: number;
      del?: number;
      kind?: 'added' | 'deleted' | 'modified';
    }[] = [];
    for (const entry of response.entries) {
      if ('error' in entry) {
        stickyLimited = true;
        continue;
      }
      if (entry.status === 'unavailable') {
        stickyLimited = true;
        continue;
      }
      let kind: 'added' | 'deleted' | 'modified' | undefined;
      if (entry.status === 'missing') kind = 'deleted';
      else if (entry.status === 'ok') kind = 'modified';
      files.push({
        path: entry.path,
        add: entry.add,
        del: entry.del,
        kind,
      });
    }
    ctx.assertCurrent();
    if (args.cursor) listPageCursors.delete(args.cursor);
    const serverNext = response.nextCursor ?? undefined;
    const nextCursor = serverNext
      ? storeListPageCursor({
          kind: 'changes',
          protocol: 'v3',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          scope: args.scope,
          hostInstance: activeContext.hostInstance,
          capabilityGeneration: activeContext.capabilityGeneration,
          serverCursor: serverNext,
          stickyLimited,
        })
      : undefined;
    let coverage: PageCoverage = response.coverage;
    if (stickyLimited) coverage = 'limited';
    else if (nextCursor) coverage = 'partial';
    return {
      status: 'ok',
      base: response.base ?? 'HEAD',
      files,
      ...(nextCursor ? { nextCursor } : {}),
      coverage,
    };
  }
  return { status: 'unavailable', reason: 'context_mismatch' };
}

async function workspaceChangesManifest(
  ctx: PageContext,
  args: {
    sessionId: string;
    scope?: 'branch' | 'uncommitted';
    cursor?: string;
    limit?: number;
  },
): Promise<WorkspaceChanges> {
  const limit = normalizePageLimit(args.limit);
  const priorCursor =
    args.cursor !== undefined
      ? peekListPageCursor(args.cursor, {
          kind: 'changes',
          protocol: 'manifest',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          scope: args.scope,
        })
      : undefined;
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/open-diff-manifest',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...(args.scope === undefined ? {} : { scope: args.scope }),
      limit,
      ...(priorCursor ? { cursor: priorCursor.serverCursor } : {}),
    },
    ctx.getGrant,
    ctx.signal,
  )) as DiffManifestResponse;
  if (!response) {
    throw codedError(
      'invalid_rpc_response',
      'Empty open-diff-manifest response',
    );
  }
  if (response.status !== 'ok') {
    if (
      args.cursor &&
      (response.reason === 'stale' ||
        response.reason === 'permission_denied' ||
        response.reason === 'forbidden')
    ) {
      listPageCursors.delete(args.cursor);
    }
    return response;
  }
  if (!Array.isArray(response.entries)) {
    throw codedError(
      'invalid_rpc_response',
      'Malformed open-diff-manifest entries',
    );
  }
  let stickyLimited = priorCursor?.stickyLimited ?? false;
  const files: {
    path: string;
    add?: number;
    del?: number;
    kind?: 'added' | 'deleted' | 'modified';
  }[] = [];
  for (const entry of response.entries) {
    if (entry.status === 'unavailable') {
      stickyLimited = true;
      continue;
    }
    files.push({
      path: entry.path,
      add: entry.add,
      del: entry.del,
      kind: mapManifestEntryKind(entry),
    });
  }
  ctx.assertCurrent();
  if (args.cursor) listPageCursors.delete(args.cursor);
  const serverNext = response.nextCursor ?? undefined;
  const nextCursor = serverNext
    ? storeListPageCursor({
        kind: 'changes',
        protocol: 'manifest',
        workspaceId: ctx.workspaceId,
        accessScope: ctx.accessScope,
        machineId: ctx.machineId,
        sessionId: args.sessionId,
        scope: args.scope,
        serverCursor: serverNext,
        stickyLimited,
      })
    : undefined;
  let coverage: PageCoverage = 'complete';
  if (stickyLimited) coverage = 'limited';
  else if (nextCursor) coverage = 'partial';
  return {
    status: 'ok',
    base: response.base ?? 'HEAD',
    files,
    ...(nextCursor ? { nextCursor } : {}),
    coverage,
  };
}

export const workspaceChanges = guardedPages(readWorkspaceChangesPage);

async function readWorkspaceChangesPage(
  ctx: PageContext,
  args: {
    sessionId: string;
    scope?: 'branch' | 'uncommitted';
    cursor?: string;
    limit?: number;
  },
): Promise<WorkspaceChanges> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeDiffList', [
    'code-collab/v3-diff',
  ]);
  ctx.assertCurrent();
  if (v3Context) {
    return workspaceChangesV3(ctx, v3Context, args);
  }
  if (supportsDiffBlobs(ctx)) {
    return workspaceChangesManifest(ctx, args);
  }
  if (args.cursor !== undefined) {
    throw codedError(
      'invalid_cursor',
      'Pagination cursor is not supported on legacy workspaceChanges RPC',
    );
  }
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/open-all-changes-diff',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...(args.scope === undefined ? {} : { scope: args.scope }),
    },
    ctx.getGrant,
    ctx.signal,
  )) as
    | {
        status: 'ok';
        base: string;
        entries: (
          | DiffResponse
          | { status: 'deferred'; path: string; add?: number; del?: number }
        )[];
      }
    | { status: 'unavailable'; reason: string; message?: string };
  if (response.status !== 'ok') return response;
  return {
    status: 'ok',
    base: response.base,
    files: response.entries
      .filter((entry) => entry.status !== 'unavailable')
      .map((entry) => {
        let kind: 'added' | 'deleted' | 'modified' | undefined;
        if (entry.status === 'ok') {
          kind = 'modified';
          if (entry.oldSnapshot.kind === 'missing') kind = 'added';
          else if (entry.newSnapshot.kind === 'missing') kind = 'deleted';
        }
        return { path: entry.path, add: entry.add, del: entry.del, kind };
      })
      .sort((a, b) => a.path.localeCompare(b.path)),
  };
}

function diffSideFor(kind: DiffSide['kind'], text: string): DiffSide {
  if (kind === 'text') return { kind: 'text', text };
  if (kind === 'missing') return { kind: 'missing', text: '' };
  return { kind };
}

function nextVerifiedV1Window(
  entry: Extract<DiffCursorEntry, { protocol: 'v1-verified' }>,
): DiffResult {
  const oldWin = entry.oldSlice
    ? sliceVerifiedWindow(entry.oldSlice)
    : { text: '', done: true };
  const newWin = entry.newSlice
    ? sliceVerifiedWindow(entry.newSlice)
    : { text: '', done: true };
  const hasMore = !oldWin.done || !newWin.done;
  const nextCursor = hasMore ? storeDiffCursor(entry) : undefined;
  return {
    status: 'ok',
    base: entry.base,
    path: entry.displayPath,
    old: diffSideFor(entry.oldKind, oldWin.text),
    new: diffSideFor(entry.newKind, newWin.text),
    add: entry.add,
    del: entry.del,
    ...(nextCursor ? { nextCursor } : {}),
    coverage: hasMore ? 'partial' : 'complete',
  };
}

async function openBlobDiff(
  ctx: PageContext,
  args: {
    sessionId: string;
    path: string;
    base: 'turn' | 'current';
    scope?: 'branch' | 'uncommitted';
    turnId?: string;
    cursor?: string;
  },
): Promise<DiffResult> {
  const target = at(ctx, args.path);
  const displayPath = shown(ctx, target.path, target.rootId);
  if (args.cursor !== undefined) {
    const entry = peekDiffCursor(args.cursor, {
      workspaceId: ctx.workspaceId,
      accessScope: ctx.accessScope,
      machineId: ctx.machineId,
      sessionId: args.sessionId,
      rootId: target.rootId ?? 'main',
      path: target.path,
      base: args.base,
      scope: args.scope,
      turnId: args.turnId,
    });
    if (entry.protocol !== 'v1-verified') {
      throw codedError('invalid_cursor', 'Diff cursor protocol mismatch');
    }
    diffCursors.delete(args.cursor);
    return nextVerifiedV1Window(entry);
  }
  const manifest = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/open-diff-manifest',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...target,
      ...(args.turnId === undefined ? {} : { turnId: args.turnId }),
      ...(args.scope === undefined ? {} : { scope: args.scope }),
    },
    ctx.getGrant,
    ctx.signal,
  )) as DiffManifestResponse;
  if (!manifest) {
    throw codedError(
      'invalid_rpc_response',
      'Empty open-diff-manifest response',
    );
  }
  if (manifest.status !== 'ok') {
    return {
      status: 'unavailable',
      base: args.base,
      path: displayPath,
      reason: manifest.reason,
      message: manifest.message,
    };
  }
  const entry = manifest.entries.find((item) => item.path === target.path);
  if (!entry) {
    return {
      status: 'unavailable',
      base: args.base,
      path: displayPath,
      reason: 'not_changed',
    };
  }
  if (entry.status === 'unavailable' || entry.status === 'not_changed') {
    return {
      status: 'unavailable',
      base: args.base,
      path: displayPath,
      reason: entry.error?.code ?? entry.status,
      message: entry.error?.message,
    };
  }
  if (entry.status === 'binary') {
    return {
      status: 'ok',
      base: args.base,
      path: displayPath,
      old: { kind: 'binary' },
      new: { kind: 'binary' },
      add: entry.add,
      del: entry.del,
      coverage: 'complete',
    };
  }
  if (entry.status === 'too_large') {
    return {
      status: 'ok',
      base: args.base,
      path: displayPath,
      old: { kind: 'too_large' },
      new: { kind: 'too_large' },
      add: entry.add,
      del: entry.del,
      coverage: 'complete',
    };
  }

  // v1 read-blob has no per-block digest: read and verify each side completely
  // (up to 1 MiB per side, 64 KiB chunks) BEFORE handing any text to the UI.
  let oldKind: DiffSide['kind'] = 'missing';
  let oldSlice: VerifiedTextSliceState | null = null;
  if (entry.base) {
    const verified = await readAndVerifyFullV1Blob(
      ctx,
      args.sessionId,
      target.rootId,
      entry.base,
    );
    if (verified.kind === 'too_large') {
      oldKind = 'too_large';
    } else {
      oldKind = 'text';
      oldSlice = {
        bytes: verified.bytes,
        offset: 0,
        remainder: new Uint8Array(0),
      };
    }
  }
  let newKind: DiffSide['kind'] = 'missing';
  let newSlice: VerifiedTextSliceState | null = null;
  if (entry.head) {
    const verified = await readAndVerifyFullV1Blob(
      ctx,
      args.sessionId,
      target.rootId,
      entry.head,
    );
    if (verified.kind === 'too_large') {
      newKind = 'too_large';
    } else {
      newKind = 'text';
      newSlice = {
        bytes: verified.bytes,
        offset: 0,
        remainder: new Uint8Array(0),
      };
    }
  }
  if (oldKind === 'too_large' || newKind === 'too_large') {
    return {
      status: 'ok',
      base: args.base,
      path: displayPath,
      old: diffSideFor(oldKind, ''),
      new: diffSideFor(newKind, ''),
      add: entry.add,
      del: entry.del,
      coverage: 'complete',
    };
  }
  ctx.assertCurrent();
  return nextVerifiedV1Window({
    protocol: 'v1-verified',
    rootId: target.rootId ?? 'main',
    workspaceId: ctx.workspaceId,
    accessScope: ctx.accessScope,
    machineId: ctx.machineId,
    sessionId: args.sessionId,
    path: target.path,
    displayPath,
    base: args.base,
    scope: args.scope,
    turnId: args.turnId,
    add: entry.add,
    del: entry.del,
    oldKind,
    newKind,
    oldSlice,
    newSlice,
  });
}

async function openV3Diff(
  ctx: PageContext,
  v3Context: CodeCollabV3Context,
  args: {
    sessionId: string;
    path: string;
    base: 'turn' | 'current';
    scope?: 'branch' | 'uncommitted';
    turnId?: string;
    cursor?: string;
  },
): Promise<DiffResult> {
  const target = at(ctx, args.path);
  const rootId = target.rootId ?? 'main';
  const displayPath = shown(ctx, target.path, target.rootId);
  if (args.cursor !== undefined) {
    const entry = peekDiffCursor(args.cursor, {
      workspaceId: ctx.workspaceId,
      accessScope: ctx.accessScope,
      machineId: ctx.machineId,
      sessionId: args.sessionId,
      rootId: target.rootId ?? 'main',
      path: target.path,
      base: args.base,
      scope: args.scope,
      turnId: args.turnId,
    });
    if (
      entry.protocol !== 'v3' ||
      entry.hostInstance !== v3Context.hostInstance ||
      entry.capabilityGeneration !== v3Context.capabilityGeneration
    ) {
      throw codedError(
        'invalid_cursor',
        'Diff cursor does not match active v3 host context',
      );
    }
    return readV3DiffWindow(ctx, entry, args.cursor);
  }
  let activeContext = v3Context;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-diff',
      ctx.ownerSessionId,
      {
        sessionId: args.sessionId,
        rootId,
        hostInstance: activeContext.hostInstance,
        capabilityGeneration: activeContext.capabilityGeneration,
        source:
          args.base === 'turn'
            ? { kind: 'turn', turnId: args.turnId! }
            : {
                kind: 'current',
                ...(args.scope === undefined ? {} : { scope: args.scope }),
              },
        path: target.path,
        acceptEncodings: ['raw', 'gzip'],
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as
      | {
          status: 'ok';
          comparisonId: string;
          details: V3DiffFileDetail[];
        }
      | {
          status: 'error';
          code: string;
          hostInstance?: string;
          capabilityGeneration?: number;
          capabilities?: Record<string, number>;
        };
    if (!response) {
      throw codedError('invalid_rpc_response', 'Empty v3-diff detail response');
    }
    if (response.status === 'error') {
      if (response.code === 'context_mismatch' && attempt === 0) {
        const refreshed = await refreshV3Context(
          ctx,
          activeContext,
          response as unknown as Record<string, unknown>,
          'codeCollabV3E2eeDiff',
        );
        if (refreshed) {
          activeContext = refreshed;
          continue;
        }
      }
      return {
        status: 'unavailable',
        base: args.base,
        path: displayPath,
        reason: response.code,
      };
    }
    if (response.status !== 'ok' || !Array.isArray(response.details)) {
      throw codedError(
        'invalid_rpc_response',
        'Malformed v3-diff detail response',
      );
    }
    const detail = response.details[0];
    if (!detail || detail.path !== target.path) {
      return {
        status: 'unavailable',
        base: args.base,
        path: displayPath,
        reason: 'not_changed',
      };
    }
    if (detail.status === 'unavailable' || detail.status === 'not_changed') {
      return {
        status: 'unavailable',
        base: args.base,
        path: displayPath,
        reason: detail.status,
      };
    }
    if (detail.status === 'binary') {
      return {
        status: 'ok',
        base: args.base,
        path: displayPath,
        old: { kind: 'binary' },
        new: { kind: 'binary' },
        coverage: 'complete',
      };
    }
    if (detail.status === 'too_large') {
      return {
        status: 'ok',
        base: args.base,
        path: displayPath,
        old: { kind: 'too_large' },
        new: { kind: 'too_large' },
        coverage: 'complete',
      };
    }
    const oldSide: V3SideCursorState | null = detail.base
      ? {
          handle: detail.base.handle,
          version: detail.base.version,
          rawBytes: detail.base.rawBytes,
          digest: detail.base.digest,
          offset: 0,
          remainder: new Uint8Array(0),
          hasher: requireV3Sha256Hasher(detail.base.digest),
        }
      : null;
    const newSide: V3SideCursorState | null = detail.head
      ? {
          handle: detail.head.handle,
          version: detail.head.version,
          rawBytes: detail.head.rawBytes,
          digest: detail.head.digest,
          offset: 0,
          remainder: new Uint8Array(0),
          hasher: requireV3Sha256Hasher(detail.head.digest),
        }
      : null;
    const cursorState: Extract<DiffCursorEntry, { protocol: 'v3' }> = {
      protocol: 'v3',
      workspaceId: ctx.workspaceId,
      accessScope: ctx.accessScope,
      machineId: ctx.machineId,
      sessionId: args.sessionId,
      rootId,
      path: target.path,
      displayPath,
      base: args.base,
      scope: args.scope,
      turnId: args.turnId,
      comparisonId: response.comparisonId,
      hostInstance: activeContext.hostInstance,
      capabilityGeneration: activeContext.capabilityGeneration,
      oldSide,
      newSide,
    };
    ctx.assertCurrent();
    return readV3DiffWindow(ctx, cursorState);
  }
  return {
    status: 'unavailable',
    base: args.base,
    path: displayPath,
    reason: 'context_mismatch',
  };
}

export const fileDiff = guardedPages(readFileDiffPage);

async function readFileDiffPage(
  ctx: PageContext,
  args: {
    sessionId: string;
    path: string;
    scope?: 'branch' | 'uncommitted';
    cursor?: string;
  },
): Promise<DiffResult> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeDiff', [
    'code-collab/v3-diff',
    'code-collab/v3-diff-read',
  ]);
  ctx.assertCurrent();
  if (v3Context) {
    return openV3Diff(ctx, v3Context, {
      sessionId: args.sessionId,
      path: args.path,
      base: 'current',
      scope: args.scope,
      cursor: args.cursor,
    });
  }
  if (supportsDiffBlobs(ctx)) {
    return openBlobDiff(ctx, {
      sessionId: args.sessionId,
      path: args.path,
      base: 'current',
      scope: args.scope,
      cursor: args.cursor,
    });
  }
  if (args.cursor !== undefined) {
    throw codedError(
      'invalid_cursor',
      'Pagination cursor is not supported on legacy fileDiff RPC',
    );
  }
  const target = at(ctx, args.path);
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/open-current-diff',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...target,
      ...(args.scope === undefined ? {} : { scope: args.scope }),
    },
    ctx.getGrant,
    ctx.signal,
  )) as DiffResponse;
  return toDiffResult(response, 'current', (path) =>
    shown(ctx, path, target.rootId),
  );
}

export const turnDiff = guardedPages(readTurnDiffPage);

async function readTurnDiffPage(
  ctx: PageContext,
  args: { sessionId: string; entryId: string; path: string; cursor?: string },
): Promise<DiffResult> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeDiff', [
    'code-collab/v3-diff',
    'code-collab/v3-diff-read',
  ]);
  ctx.assertCurrent();
  if (v3Context) {
    return openV3Diff(ctx, v3Context, {
      sessionId: args.sessionId,
      path: args.path,
      base: 'turn',
      turnId: args.entryId,
      cursor: args.cursor,
    });
  }
  if (supportsDiffBlobs(ctx)) {
    return openBlobDiff(ctx, {
      sessionId: args.sessionId,
      path: args.path,
      base: 'turn',
      turnId: args.entryId,
      cursor: args.cursor,
    });
  }
  if (args.cursor !== undefined) {
    throw codedError(
      'invalid_cursor',
      'Pagination cursor is not supported on legacy turnDiff RPC',
    );
  }
  const target = at(ctx, args.path);
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/open-turn-diff',
    ctx.ownerSessionId,
    { sessionId: args.sessionId, turnId: args.entryId, ...target },
    ctx.getGrant,
    ctx.signal,
  )) as DiffResponse;
  return toDiffResult(response, 'turn', (path) =>
    shown(ctx, path, target.rootId),
  );
}

export type DirectoryEntry = { name: string; type: 'file' | 'directory' };

export type DirectoryListingResult = {
  entries: DirectoryEntry[];
  truncated: boolean;
  nextCursor?: string;
  coverage?: PageCoverage;
};

export async function listDir(
  ctx: MachineContext,
  args: { localProjectId: string; relativePath: string; userId: string },
): Promise<DirectoryListingResult> {
  const result = await projectControl(
    ctx.workspaceId,
    ctx.machineId,
    {
      type: 'local-project/list-dir',
      localProjectId: args.localProjectId,
      relativePath: args.relativePath,
      requestedByUserId: args.userId,
      limit: 2000,
    },
    ctx.getGrant,
    ctx.signal,
  );
  if (!Array.isArray(result.entries)) throw new Error('invalid_directory');
  return {
    entries: sortEntries(result.entries as DirectoryEntry[]),
    truncated: !!result.truncated,
  };
}

type SessionListResponse =
  | {
      status: 'ok';
      path: string;
      entries: DirectoryEntry[];
      truncated: boolean;
    }
  | { status: 'error'; code: string; message?: string };

/**
 * One folder of the session's own workspace (its worktree when it has one) through
 * the machine's `file/list-dir` (capability `sessionDirectoryListing`): the same root
 * and owner envelope `readFile` uses, so a listed file always opens. Null when the
 * machine answers `unsupported_protocol` (an encrypted workspace's reader).
 */
export async function listSessionDir(
  ctx: FileContext,
  args: { sessionId: string; relativePath: string },
): Promise<DirectoryListingResult | null> {
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'file/list-dir',
    ctx.ownerSessionId,
    { v: 3, sessionId: args.sessionId, path: args.relativePath, limit: 2000 },
    ctx.getGrant,
    ctx.signal,
  )) as SessionListResponse;
  if (response.status !== 'ok') {
    if (response.code === 'unsupported_protocol') return null;
    throw new Error(response.code || 'invalid_directory');
  }
  if (!Array.isArray(response.entries)) throw new Error('invalid_directory');
  return {
    entries: sortEntries(response.entries),
    truncated: !!response.truncated,
  };
}

type V3DirEntry =
  | { name: string; kind: 'dir' | 'file' | 'symlink' | 'special' }
  | { error: 'item_too_large'; itemId: string };

async function listDirV3(
  ctx: PageContext,
  v3Context: CodeCollabV3Context,
  args: {
    sessionId: string;
    relativePath: string;
    userId: string;
    cursor?: string;
    limit?: number;
  },
): Promise<DirectoryListingResult> {
  const target = at(ctx, args.relativePath);
  const rootId = target.rootId ?? 'main';
  const limit = normalizePageLimit(args.limit);
  const priorCursor =
    args.cursor !== undefined
      ? peekListPageCursor(args.cursor, {
          kind: 'dir',
          protocol: 'v3',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          rootId,
          relativePath: target.path,
          userId: args.userId,
          hostInstance: v3Context.hostInstance,
          capabilityGeneration: v3Context.capabilityGeneration,
        })
      : undefined;
  let activeContext = v3Context;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-query',
      ctx.ownerSessionId,
      {
        sessionId: args.sessionId,
        rootId,
        hostInstance: activeContext.hostInstance,
        capabilityGeneration: activeContext.capabilityGeneration,
        kind: 'dir',
        path: target.path,
        limit,
        ...(priorCursor ? { cursor: priorCursor.serverCursor } : {}),
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as
      | {
          status: 'ok';
          entries: V3DirEntry[];
          nextCursor: string | null;
          coverage: PageCoverage;
        }
      | {
          status: 'error';
          code: string;
          hostInstance?: string;
          capabilityGeneration?: number;
          capabilities?: Record<string, number>;
        };
    if (!response) {
      throw codedError('invalid_directory', 'Empty v3-query dir response');
    }
    if (response.status === 'error') {
      if (
        response.code === 'context_mismatch' &&
        attempt === 0 &&
        args.cursor === undefined
      ) {
        const refreshed = await refreshV3Context(
          ctx,
          activeContext,
          response as unknown as Record<string, unknown>,
          'codeCollabV3E2eeBrowse',
        );
        if (refreshed) {
          activeContext = refreshed;
          continue;
        }
      }
      if (
        args.cursor &&
        (response.code === 'stale' ||
          response.code === 'permission_denied' ||
          response.code === 'forbidden' ||
          response.code === 'context_mismatch')
      ) {
        listPageCursors.delete(args.cursor);
      }
      throw codedError(response.code || 'invalid_directory');
    }
    if (response.status !== 'ok' || !Array.isArray(response.entries)) {
      throw codedError('invalid_directory', 'Malformed v3-query dir response');
    }
    let stickyLimited =
      (priorCursor?.stickyLimited ?? false) || response.coverage === 'limited';
    const mapped: DirectoryEntry[] = [];
    for (const entry of response.entries) {
      if ('error' in entry) {
        stickyLimited = true;
        continue;
      }
      if (entry.kind === 'dir') {
        mapped.push({ name: entry.name, type: 'directory' });
      } else if (entry.kind === 'file') {
        mapped.push({ name: entry.name, type: 'file' });
      } else {
        // Filtering symlinks/special entries omits visible items; align with Rust SDK `limited`.
        stickyLimited = true;
      }
    }
    ctx.assertCurrent();
    if (args.cursor) listPageCursors.delete(args.cursor);
    const serverNext = response.nextCursor ?? undefined;
    const nextCursor = serverNext
      ? storeListPageCursor({
          kind: 'dir',
          protocol: 'v3',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          rootId,
          relativePath: target.path,
          userId: args.userId,
          hostInstance: activeContext.hostInstance,
          capabilityGeneration: activeContext.capabilityGeneration,
          serverCursor: serverNext,
          stickyLimited,
        })
      : undefined;
    let coverage: PageCoverage = response.coverage;
    if (stickyLimited) coverage = 'limited';
    else if (nextCursor) coverage = 'partial';
    return {
      entries: sortEntries(mapped),
      truncated: coverage === 'limited' || nextCursor !== undefined,
      ...(nextCursor ? { nextCursor } : {}),
      coverage,
    };
  }
  throw codedError('context_mismatch');
}

type OnDemandListDirResponse =
  | {
      status: 'ok';
      path: string;
      entries: {
        name: string;
        kind: 'file' | 'dir' | 'symlink' | 'special';
      }[];
      truncated: boolean;
      nextCursor?: string;
    }
  | { status: 'error'; code: string; message?: string };

async function listDirOnDemand(
  ctx: PageContext,
  args: {
    sessionId: string;
    relativePath: string;
    userId: string;
    cursor?: string;
    limit?: number;
  },
): Promise<DirectoryListingResult> {
  const target = at(ctx, args.relativePath);
  const limit = normalizePageLimit(args.limit);
  const priorCursor =
    args.cursor !== undefined
      ? peekListPageCursor(args.cursor, {
          kind: 'dir',
          protocol: 'on-demand',
          workspaceId: ctx.workspaceId,
          accessScope: ctx.accessScope,
          machineId: ctx.machineId,
          sessionId: args.sessionId,
          rootId: target.rootId,
          relativePath: target.path,
          userId: args.userId,
        })
      : undefined;
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/list-dir',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...(target.rootId ? { rootId: target.rootId } : {}),
      path: target.path,
      limit,
      ...(priorCursor ? { cursor: priorCursor.serverCursor } : {}),
    },
    ctx.getGrant,
    ctx.signal,
  )) as OnDemandListDirResponse;
  if (!response || response.status !== 'ok') {
    const code =
      response && response.status === 'error'
        ? response.code
        : 'invalid_directory';
    if (
      args.cursor &&
      (code === 'stale' || code === 'permission_denied' || code === 'forbidden')
    ) {
      listPageCursors.delete(args.cursor);
    }
    throw codedError(code || 'invalid_directory');
  }
  if (!Array.isArray(response.entries)) {
    throw codedError('invalid_directory');
  }
  let filteredNonRegular = false;
  const mapped: DirectoryEntry[] = [];
  for (const entry of response.entries) {
    if (entry.kind === 'dir') {
      mapped.push({ name: entry.name, type: 'directory' });
    } else if (entry.kind === 'file') {
      mapped.push({ name: entry.name, type: 'file' });
    } else {
      filteredNonRegular = true;
    }
  }
  ctx.assertCurrent();
  if (args.cursor) listPageCursors.delete(args.cursor);
  const serverNext = response.nextCursor || undefined;
  const stickyLimited =
    (priorCursor?.stickyLimited ?? false) ||
    filteredNonRegular ||
    (!!response.truncated && !serverNext);
  const nextCursor = serverNext
    ? storeListPageCursor({
        kind: 'dir',
        protocol: 'on-demand',
        workspaceId: ctx.workspaceId,
        accessScope: ctx.accessScope,
        machineId: ctx.machineId,
        sessionId: args.sessionId,
        rootId: target.rootId,
        relativePath: target.path,
        userId: args.userId,
        serverCursor: serverNext,
        stickyLimited,
      })
    : undefined;
  let coverage: PageCoverage = 'complete';
  if (stickyLimited) coverage = 'limited';
  else if (nextCursor) coverage = 'partial';
  return {
    entries: sortEntries(mapped),
    truncated: stickyLimited || !!nextCursor,
    ...(nextCursor ? { nextCursor } : {}),
    coverage,
  };
}

/**
 * Shared directory listing entry point: selects the strongest trusted protocol
 * (E2EE v3 -> code-collab/list-dir -> file/list-dir -> local-project/list-dir)
 * without downgrading on errors or timeouts.
 */
export const listDirectory = guardedPages(readListDirectoryPage);

async function readListDirectoryPage(
  ctx: PageContext,
  args: {
    sessionId: string;
    relativePath: string;
    userId: string;
    cursor?: string;
    limit?: number;
  },
): Promise<DirectoryListingResult> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeBrowse', [
    'code-collab/v3-query',
  ]);
  ctx.assertCurrent();
  if (v3Context) {
    return listDirV3(ctx, v3Context, args);
  }
  if (supportsOnDemandQueries(ctx)) {
    return listDirOnDemand(ctx, args);
  }
  if (args.cursor !== undefined) {
    throw codedError(
      'invalid_cursor',
      'Pagination cursor is not supported on legacy directory listing RPC',
    );
  }
  if (supportsSessionDirectoryListing(ctx)) {
    const listing = await listSessionDir(ctx, {
      sessionId: args.sessionId,
      relativePath: args.relativePath,
    });
    if (listing) return listing;
  }
  if (!ctx.localProjectId) throw new Error('project_unavailable');
  return listDir(ctx, {
    localProjectId: ctx.localProjectId,
    relativePath: args.relativePath,
    userId: args.userId,
  });
}

function sortEntries(entries: DirectoryEntry[]): DirectoryEntry[] {
  return entries
    .filter(
      (entry) =>
        entry &&
        typeof entry.name === 'string' &&
        (entry.type === 'file' || entry.type === 'directory'),
    )
    .map(({ name, type }) => ({ name, type }))
    .sort((a, b) => {
      if (a.type !== b.type) return a.type === 'directory' ? -1 : 1;
      return a.name.localeCompare(b.name, undefined, { sensitivity: 'base' });
    });
}

export {
  downloadEncryptedAttachmentViaHost,
  stripAttachmentSecrets,
  uploadEncryptedAttachmentViaHost,
} from './e2ee-transport.ts';

export const READ_FILE_MAX_BYTES = 5 * 1024 * 1024;

type PreviewResponse =
  | {
      status: 'ok';
      path: string;
      kind: 'text' | 'binary';
      content: EncodedText;
      mimeType?: string;
      sizeBytes: number;
    }
  | { status: 'error'; path: string; code: string; message?: string };

export type FileContent =
  | { status: 'ok'; path: string; kind: 'text'; text: string; bytes: number }
  | {
      status: 'ok';
      path: string;
      kind: 'binary';
      base64: string;
      mimeType?: string;
      bytes: number;
    }
  | { status: 'error'; path: string; code: string; message?: string };

function bytesToBase64(bytes: Uint8Array): string {
  if (bytes.byteLength === 0) return '';
  let binary = '';
  const step = 0x8000;
  for (let i = 0; i < bytes.byteLength; i += step) {
    binary += String.fromCharCode(
      ...bytes.subarray(i, Math.min(i + step, bytes.byteLength)),
    );
  }
  return btoa(binary);
}

type V3FileDescriptor = {
  handle: string;
  version: string;
  rawBytes: number;
  kind: 'text' | 'binary';
  digest?: string;
  blockBytes: number;
};

type V3QueryFileResponse =
  | {
      status: 'ok';
      file: V3FileDescriptor;
      inlineBlocks?: V3Block[];
      nextOffset?: number | null;
    }
  | {
      status: 'error';
      code: string;
      hostInstance?: string;
      capabilityGeneration?: number;
      capabilities?: Record<string, number>;
    };

type V3ReadResponse =
  | { status: 'ok'; blocks: V3Block[]; nextOffset: number | null }
  | { status: 'error'; code: string };

async function queryV3File(
  ctx: FileContext,
  v3Context: CodeCollabV3Context,
  args: {
    sessionId: string;
    rootId: string;
    path: string;
    requireDigest: boolean;
    inlineBudgetBytes?: number;
  },
): Promise<
  | {
      ok: true;
      context: CodeCollabV3Context;
      file: V3FileDescriptor;
      inlineBlocks?: V3Block[];
      nextOffset?: number | null;
    }
  | { ok: false; code: string }
> {
  let activeContext = v3Context;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const response = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-query',
      ctx.ownerSessionId,
      {
        sessionId: args.sessionId,
        rootId: args.rootId,
        hostInstance: activeContext.hostInstance,
        capabilityGeneration: activeContext.capabilityGeneration,
        kind: 'file',
        path: args.path,
        requireDigest: args.requireDigest,
        acceptEncodings: ['raw', 'gzip'],
        ...(args.inlineBudgetBytes
          ? { inlineBudgetBytes: args.inlineBudgetBytes }
          : {}),
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as V3QueryFileResponse;
    if (!response) {
      throw codedError('invalid_rpc_response', 'Empty v3-query file response');
    }
    if (response.status === 'error') {
      if (response.code === 'context_mismatch' && attempt === 0) {
        const refreshed = await refreshV3Context(
          ctx,
          activeContext,
          response as unknown as Record<string, unknown>,
          'codeCollabV3E2eeFiles',
        );
        if (refreshed) {
          activeContext = refreshed;
          continue;
        }
      }
      return { ok: false, code: response.code };
    }
    if (response.status !== 'ok' || !response.file) {
      throw codedError(
        'invalid_rpc_response',
        'Malformed v3-query file response',
      );
    }
    return {
      ok: true,
      context: activeContext,
      file: response.file,
      inlineBlocks: response.inlineBlocks,
      nextOffset: response.nextOffset,
    };
  }
  return { ok: false, code: 'context_mismatch' };
}

async function readFileV3(
  ctx: FileContext,
  v3Context: CodeCollabV3Context,
  args: { sessionId: string; path: string },
): Promise<FileContent> {
  const target = at(ctx, args.path);
  const rootId = target.rootId ?? 'main';
  const displayPath = shown(ctx, target.path, target.rootId);
  const queried = await queryV3File(ctx, v3Context, {
    sessionId: args.sessionId,
    rootId,
    path: target.path,
    requireDigest: false,
    inlineBudgetBytes: CODE_COLLAB_DIFF_WINDOW_BYTES,
  });
  if (!queried.ok) {
    return { status: 'error', path: displayPath, code: queried.code };
  }
  const { file, context: activeContext } = queried;
  // Preview only serves complete files fitting within a single 64 KiB window;
  // larger files return `too_large` so the caller streams them via `readFileChunk`.
  if (
    !Number.isInteger(file.rawBytes) ||
    file.rawBytes < 0 ||
    file.rawBytes > CODE_COLLAB_DIFF_WINDOW_BYTES
  ) {
    return { status: 'error', path: displayPath, code: 'too_large' };
  }
  const fullHasher =
    file.digest !== undefined ? requireV3Sha256Hasher(file.digest) : undefined;
  let bytes: Uint8Array;
  if (file.rawBytes === 0) {
    bytes = new Uint8Array(0);
  } else if (queried.inlineBlocks && queried.inlineBlocks.length > 0) {
    const inlineDecoded = await decodeV3Blocks(
      queried.inlineBlocks,
      file.version,
      file.rawBytes,
      0,
      file.rawBytes,
      queried.nextOffset ?? null,
    );
    if (
      (queried.nextOffset ?? null) !== null ||
      inlineDecoded.endOffset !== file.rawBytes
    ) {
      return { status: 'error', path: displayPath, code: 'too_large' };
    }
    bytes = inlineDecoded.raw;
  } else {
    const readRes = (await sealedRpc(
      ctx.workspaceId,
      ctx.machineId,
      'code-collab/v3-read',
      ctx.ownerSessionId,
      {
        sessionId: args.sessionId,
        rootId,
        hostInstance: activeContext.hostInstance,
        capabilityGeneration: activeContext.capabilityGeneration,
        handle: file.handle,
        offset: 0,
        length: file.rawBytes,
        acceptEncodings: ['raw', 'gzip'],
      },
      ctx.getGrant,
      ctx.signal,
      ctx.plainV3,
    )) as V3ReadResponse;
    if (!readRes || readRes.status !== 'ok') {
      const code =
        readRes && readRes.status === 'error'
          ? readRes.code
          : 'invalid_rpc_response';
      return { status: 'error', path: displayPath, code };
    }
    const decoded = await decodeV3Blocks(
      readRes.blocks,
      file.version,
      file.rawBytes,
      0,
      file.rawBytes,
      readRes.nextOffset,
    );
    if (readRes.nextOffset !== null || decoded.endOffset !== file.rawBytes) {
      return { status: 'error', path: displayPath, code: 'too_large' };
    }
    bytes = decoded.raw;
  }
  if (fullHasher) {
    fullHasher.hasher.update(bytes);
    if (bytesToHex(fullHasher.hasher.digest()) !== fullHasher.expectedHex) {
      throw codedError('digest_mismatch', 'v3 file SHA-256 digest mismatch');
    }
  }
  // Keep exact raw bytes for binary files, NUL bytes, or invalid UTF-8 after the
  // Host's 8 KiB prefix probe so sharing never corrupts bytes with U+FFFD.
  if (file.kind === 'binary' || bytes.includes(0)) {
    return {
      status: 'ok',
      path: displayPath,
      kind: 'binary',
      base64: bytesToBase64(bytes),
      bytes: file.rawBytes,
    };
  }
  try {
    return {
      status: 'ok',
      path: displayPath,
      kind: 'text',
      text: new TextDecoder('utf-8', { fatal: true }).decode(bytes),
      bytes: file.rawBytes,
    };
  } catch {
    return {
      status: 'ok',
      path: displayPath,
      kind: 'binary',
      base64: bytesToBase64(bytes),
      bytes: file.rawBytes,
    };
  }
}

function storeV3FileHandle(entry: V3FileHandleEntry): string {
  const token = `${V3_REVISION_PREFIX}${bytesToHex(crypto.getRandomValues(new Uint8Array(12)))}`;
  if (v3FileHandles.size >= MAX_SCOPED_CURSORS) {
    const oldest = v3FileHandles.keys().next().value;
    if (oldest !== undefined) v3FileHandles.delete(oldest);
  }
  v3FileHandles.set(token, entry);
  return token;
}

async function readFileChunkV3(
  ctx: FileContext,
  v3Context: CodeCollabV3Context,
  args: { sessionId: string; path: string; offset: number; revision?: string },
): Promise<FileChunk> {
  const target = at(ctx, args.path);
  const rootId = target.rootId ?? 'main';
  const displayPath = shown(ctx, target.path, target.rootId);
  const userId = ctx.userId ?? '';
  const epoch = cacheEpoch;

  let revisionToken: string;
  let entry: V3FileHandleEntry;
  if (args.revision !== undefined) {
    if (!args.revision.startsWith(V3_REVISION_PREFIX)) {
      return { status: 'error', path: displayPath, code: 'stale' };
    }
    const found = v3FileHandles.get(args.revision);
    if (
      !found ||
      found.epoch !== epoch ||
      found.workspaceId !== ctx.workspaceId ||
      found.machineId !== ctx.machineId ||
      found.sessionId !== args.sessionId ||
      found.ownerSessionId !== ctx.ownerSessionId ||
      found.userId !== userId ||
      found.rootId !== rootId ||
      found.path !== target.path ||
      found.hostInstance !== v3Context.hostInstance ||
      found.capabilityGeneration !== v3Context.capabilityGeneration
    ) {
      return { status: 'error', path: displayPath, code: 'stale' };
    }
    revisionToken = args.revision;
    entry = found;
  } else {
    const queried = await queryV3File(ctx, v3Context, {
      sessionId: args.sessionId,
      rootId,
      path: target.path,
      requireDigest: false,
    });
    if (epoch !== cacheEpoch) {
      return { status: 'error', path: displayPath, code: 'stale' };
    }
    if (!queried.ok) {
      return { status: 'error', path: displayPath, code: queried.code };
    }
    entry = {
      epoch,
      workspaceId: ctx.workspaceId,
      machineId: ctx.machineId,
      sessionId: args.sessionId,
      ownerSessionId: ctx.ownerSessionId,
      userId,
      rootId,
      path: target.path,
      hostInstance: queried.context.hostInstance,
      capabilityGeneration: queried.context.capabilityGeneration,
      handle: queried.file.handle,
      version: queried.file.version,
      rawBytes: queried.file.rawBytes,
    };
    revisionToken = storeV3FileHandle(entry);
  }

  if (args.offset > entry.rawBytes) {
    return { status: 'error', path: displayPath, code: 'range_out_of_bounds' };
  }
  if (args.offset === entry.rawBytes) {
    return {
      status: 'ok',
      path: displayPath,
      revision: revisionToken,
      sizeBytes: entry.rawBytes,
      offset: args.offset,
      data: '',
    };
  }
  const length = Math.min(
    CODE_COLLAB_DIFF_WINDOW_BYTES,
    entry.rawBytes - args.offset,
  );
  const readRes = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'code-collab/v3-read',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      rootId,
      hostInstance: entry.hostInstance,
      capabilityGeneration: entry.capabilityGeneration,
      handle: entry.handle,
      offset: args.offset,
      length,
      acceptEncodings: ['raw', 'gzip'],
    },
    ctx.getGrant,
    ctx.signal,
    ctx.plainV3,
  )) as V3ReadResponse;
  if (epoch !== cacheEpoch) {
    return { status: 'error', path: displayPath, code: 'stale' };
  }
  if (!readRes || readRes.status !== 'ok') {
    const rawCode =
      readRes && readRes.status === 'error'
        ? readRes.code
        : 'invalid_rpc_response';
    if (
      rawCode === 'stale' ||
      rawCode === 'handle_expired' ||
      rawCode === 'context_mismatch' ||
      rawCode === 'permission_denied' ||
      rawCode === 'forbidden'
    ) {
      v3FileHandles.delete(revisionToken);
    }
    const mappedCode =
      rawCode === 'handle_expired' || rawCode === 'context_mismatch'
        ? 'stale'
        : rawCode;
    return { status: 'error', path: displayPath, code: mappedCode };
  }
  const decoded = await decodeV3Blocks(
    readRes.blocks,
    entry.version,
    entry.rawBytes,
    args.offset,
    length,
    readRes.nextOffset,
  );
  if (epoch !== cacheEpoch) {
    return { status: 'error', path: displayPath, code: 'stale' };
  }
  return {
    status: 'ok',
    path: displayPath,
    revision: revisionToken,
    sizeBytes: entry.rawBytes,
    offset: args.offset,
    data: bytesToBase64(decoded.raw),
  };
}

export async function readFile(
  ctx: FileContext,
  args: { sessionId: string; path: string },
): Promise<FileContent> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeFiles', [
    'code-collab/v3-query',
    'code-collab/v3-read',
  ]);
  if (v3Context) {
    return readFileV3(ctx, v3Context, args);
  }
  // A link under a Project group member's directory reads that member's root,
  // as on web; the main root alone would report it outside the workspace.
  const target = at(ctx, args.path);
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'file/preview',
    ctx.ownerSessionId,
    {
      v: 3,
      sessionId: args.sessionId,
      ...target,
      maxBytes: READ_FILE_MAX_BYTES,
    },
    ctx.getGrant,
    ctx.signal,
  )) as PreviewResponse;
  const path = (reported: string | undefined) =>
    reported === undefined ? args.path : shown(ctx, reported, target.rootId);
  if (response.status !== 'ok')
    return {
      status: 'error',
      path: path(response.path),
      code: response.code,
      message: response.message,
    };
  if (response.kind === 'binary' && response.content.encoding === 'base64')
    return {
      status: 'ok',
      path: path(response.path),
      kind: 'binary',
      base64: response.content.data,
      mimeType: response.mimeType,
      bytes: response.sizeBytes,
    };
  return {
    status: 'ok',
    path: path(response.path),
    kind: 'text',
    text: await decodeText(response.content),
    bytes: response.sizeBytes,
  };
}

type DownloadChunkResponse =
  | {
      status: 'ok';
      path: string;
      revision: string;
      sizeBytes: number;
      offset: number;
      data: string;
    }
  | { status: 'error'; code: string };

export type FileChunk =
  | {
      status: 'ok';
      path: string;
      revision: string;
      sizeBytes: number;
      offset: number;
      data: string;
    }
  | { status: 'error'; path: string; code: string };

export async function readFileChunk(
  ctx: FileContext,
  args: { sessionId: string; path: string; offset: number; revision?: string },
): Promise<FileChunk> {
  const v3Context = await resolveV3Context(ctx, 'codeCollabV3E2eeFiles', [
    'code-collab/v3-query',
    'code-collab/v3-read',
  ]);
  if (v3Context) {
    return readFileChunkV3(ctx, v3Context, args);
  }
  if (args.revision?.startsWith(V3_REVISION_PREFIX)) {
    return { status: 'error', path: args.path, code: 'stale' };
  }
  const target = at(ctx, args.path);
  const response = (await sealedRpc(
    ctx.workspaceId,
    ctx.machineId,
    'file/download-chunk',
    ctx.ownerSessionId,
    {
      sessionId: args.sessionId,
      ...target,
      offset: args.offset,
      ...(args.revision === undefined ? {} : { revision: args.revision }),
    },
    ctx.getGrant,
    ctx.signal,
  )) as DownloadChunkResponse;
  if (response.status !== 'ok')
    return {
      status: 'error',
      path: args.path,
      code: response.code || 'read_failed',
    };
  return {
    status: 'ok',
    path: shown(ctx, response.path, target.rootId),
    revision: response.revision,
    sizeBytes: response.sizeBytes,
    offset: response.offset,
    data: response.data,
  };
}
