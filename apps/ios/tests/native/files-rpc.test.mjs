import assert from 'node:assert/strict';
import { createHash, createHmac, verify, createCipheriv } from 'node:crypto';
import { gzipSync } from 'node:zlib';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import {
  createMemoryLocalStorage,
  createMockRoostStreamsServer,
  createRoostFrameProducer,
} from '../helpers.mjs';

const bundle = await build({
  define: { LODY_MOBILE_STREAMS_WS: 'false' },
  stdin: {
    contents:
      "export * from './files'; export * from './machine-rpc'; export * from './plain-code-collab'; export * from './mentions'; export * from './upstream-roost-history'; export * from './handlers/content'; export * from './handlers/context'; export * from './handlers/sharing';",
    resolveDir: new URL(
      '../../../../packages/cloud-runtime/src/runtime/',
      import.meta.url,
    ).pathname,
    loader: 'ts',
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'sharing-fixture',
      setup(b) {
        b.onResolve({ filter: /^\.\.\/sharing\/runtime\.ts$/ }, () => ({
          path: 'sharing',
          namespace: 'sharing-fixture',
        }));
        b.onLoad({ filter: /.*/, namespace: 'sharing-fixture' }, () => ({
          contents: `
          export const createSharingRuntime = deps => async args => ({ history: await deps.history(args.sessionId, AbortSignal.timeout(5000)) });
        `,
        }));
      },
    },
    {
      name: 'streams',
      setup(b) {
        const realStreams = fileURLToPath(
          import.meta.resolve('@loro-dev/streams-client'),
        );
        b.onResolve({ filter: /^loro-crdt\/base64$/ }, () => ({
          path: pathToFileURL(
            createRequire(import.meta.url).resolve('loro-crdt/base64'),
          ).href,
          external: true,
        }));
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `
            export * from ${JSON.stringify(realStreams)};
            import { StreamsClient as RealStreamsClient } from ${JSON.stringify(realStreams)};
            export class StreamsClient {
              constructor(args) {
                if (args && typeof args.url === 'string' && decodeURIComponent(args.url).includes(':sh:')) {
                  return new RealStreamsClient(args);
                }
                return new globalThis.__projectClient(args);
              }
            }
          `,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const runtime = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const ctx = () => ({
  ownerSessionId: 's1',
  workspaceId: 'w',
  machineId: 'm',
  getGrant: async () => ({
    token: 'synthetic',
    gatewayBaseUrl: 'https://example.invalid',
    expiresIn: 3600,
  }),
  signal: AbortSignal.timeout(1000),
});

// Replies are produced by a fake machine that unseals the request with the
// same owner-session key and seals its answer back, like machine-rpc-server.
function machine(handler, onSubscription) {
  const calls = [];
  let pending;
  const subscriptions = new Map();
  globalThis.__projectClient = class {
    constructor({ url }) {
      this.replyTo = decodeURIComponent(url).split('/ds/lody/')[1];
    }
    async *live({ signal, mode }) {
      assert.equal(mode, 'long-poll');
      const { envelope, params } = subscriptions.get(this.replyTo);
      for await (const value of onSubscription(params, signal))
        yield {
          type: 'data',
          mode,
          payload: {
            body: new TextEncoder().encode(
              JSON.stringify({
                id: envelope.id,
                result: await runtime.sealPayload(params.sessionId, value),
              }),
            ),
          },
        };
    }
    async create() {
      return { ok: true };
    }
    async append({ part }) {
      const envelope = JSON.parse(part.body);
      const params = runtime.isEnvelope(envelope.params)
        ? await runtime.openPayload(envelope.params)
        : envelope.params;
      if (envelope.method === 'session/history-unsubscribe')
        return { ok: true };
      calls.push({ method: envelope.method, params, id: envelope.id });
      if (envelope.method === 'session/history-subscribe') {
        subscriptions.set(envelope.replyTo, { envelope, params });
        return { ok: true };
      }
      const reply = await handler(envelope.method, params, envelope);
      pending = {
        id: envelope.id,
        ...(reply.error
          ? { error: reply.error }
          : {
              result:
                reply.encryptedResult ??
                (runtime.isEnvelope(envelope.params)
                  ? await runtime.sealPayload(
                      envelope.params.ownerSessionId,
                      reply.result,
                    )
                  : reply.result),
            }),
      };
      return { ok: true };
    }
    async readOnce() {
      return {
        ok: true,
        result: {
          nextOffset: '1',
          payload: {
            body: new TextEncoder().encode(JSON.stringify([pending])),
          },
        },
      };
    }
  };
  return calls;
}

test('sealed payloads round-trip and reject a foreign key id', async () => {
  const sealed = await runtime.sealPayload('s1', { hello: 'world' });
  assert.equal(sealed.type, 'code-collab-v2-content-envelope');
  assert.equal(sealed.keyId, await runtime.contentKeyId('s1'));
  assert.deepEqual(await runtime.openPayload(sealed), { hello: 'world' });
  await assert.rejects(
    runtime.openPayload({ ...sealed, ownerSessionId: 's2' }),
    /envelope_key_mismatch/,
  );
});

test('mobile Roost syncs directly over {workspaceId}:sh:{sessionId} with the workspace Streams grant', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: createMemoryLocalStorage(),
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 1);
  server.appendItems(
    await producer.acceptTurn({
      id: 'u-1',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'hello streams' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const controller = new AbortController();
  let status;
  t.after(async () => {
    controller.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  const reader = runtime.createUpstreamRoostHistory({
    accountId: 'user-1',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: controller.signal,
    onHistorySync: (next) => (status = next),
  });
  const latest = await reader.latest();
  assert.equal(latest.turns.length, 1);
  assert.equal(latest.turns[0].id, 'u-1');
  assert.equal(latest.turns[0].items[0].text, 'hello streams');
  assert.equal(status.source, 'streams');
  assert.ok(
    server.requestedUrls.every((req) =>
      req.url.includes('/ds/lody/w%3Ash%3As1'),
    ),
    'All Roost requests must target bucket lody stream {workspaceId}:sh:{sessionId}',
  );
  assert.ok(
    server.requestedUrls.every((req) => !req.url.includes('lody-rh')),
    'Legacy lody-rh bucket must never be requested',
  );
});

test('sharing a Roost session reads the complete Streams snapshot without invoking historyToken', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: createMemoryLocalStorage(),
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 2);
  server.appendItems(
    await producer.acceptTurn({
      id: 'turn-1',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'first' }],
    }),
  );
  server.appendItems(
    await producer.acceptTurn({
      id: 'turn-2',
      role: 'assistant',
      timestamp: '2026-01-01T00:00:01Z',
      finished: true,
      items: [{ itemId: 'a-1', type: 'text', text: 'second' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const controller = new AbortController();
  t.after(async () => {
    controller.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  // Open a live reader first so sharing exercises shared ref-counted replica reuse.
  const reader = runtime.createUpstreamRoostHistory({
    accountId: 'user-1',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: controller.signal,
  });
  await reader.latest();

  const handlers = new Map();
  const flock = {
    get: (key) =>
      key[0] === 'e' ? true : { machineId: 'm', historyBackend: 'roost' },
    scan: () => [],
  };
  runtime.registerSharing({
    state: {
      workspace: 'w',
      userId: 'user-1',
      workspaceMode: 'plaintext',
      unhealthy: new Set(),
      metaReplica: { flock },
      catalogs: new Map(),
    },
    channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
    getGrant: ctx().getGrant,
    observeMeta: () => () => {},
    broker: () => {
      throw new Error(
        'historyToken broker must not be called for Roost sharing',
      );
    },
  });
  const result = await handlers.get('sessionSharing')({
    workspaceId: 'w',
    sessionId: 's1',
  });
  assert.deepEqual(
    result.history.map((turn) => turn.id),
    ['turn-1', 'turn-2'],
  );
});

test('mobile Roost isolates IndexedDB history and localStorage device identity per account', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  const prevFetch = globalThis.fetch;
  const prevWs = globalThis.WebSocket;
  const prevStorage = Object.getOwnPropertyDescriptor(
    globalThis,
    'localStorage',
  );
  globalThis.indexedDB = new IDBFactory();
  globalThis.IDBKeyRange = IDBKeyRange;
  const storage = createMemoryLocalStorage();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: storage,
  });
  const server = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w', 's1', 3);
  server.appendItems(
    await producer.acceptTurn({
      id: 'cached-turn',
      role: 'user',
      timestamp: '2026-01-01T00:00:00Z',
      status: 'completed',
      items: [{ itemId: 't-1', type: 'text', text: 'cached' }],
    }),
  );
  globalThis.fetch = server.fetch;
  globalThis.WebSocket = undefined;
  const firstController = new AbortController();
  const secondController = new AbortController();
  const foreignController = new AbortController();
  t.after(async () => {
    firstController.abort();
    secondController.abort();
    foreignController.abort();
    server.closeSse();
    await runtime.suspendAllMobileRoostReplicas();
    await producer.close();
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
    globalThis.fetch = prevFetch;
    globalThis.WebSocket = prevWs;
    if (prevStorage)
      Object.defineProperty(globalThis, 'localStorage', prevStorage);
    else delete globalThis.localStorage;
  });

  const first = runtime.createUpstreamRoostHistory({
    accountId: 'account-a',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: firstController.signal,
  });
  assert.equal((await first.latest()).turns[0].id, 'cached-turn');
  const backwardCountAfterFirst = server.backwardRequests.length;
  assert.ok(backwardCountAfterFirst >= 1);
  firstController.abort();
  await runtime.suspendAllMobileRoostReplicas();

  // Warm reopen under the same account reuses persisted IndexedDB history without re-fetching backward pages.
  const second = runtime.createUpstreamRoostHistory({
    accountId: 'account-a',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: secondController.signal,
  });
  assert.equal((await second.latest()).turns[0].id, 'cached-turn');
  assert.equal(server.backwardRequests.length, backwardCountAfterFirst);

  // A 403 refusal fails closed on a foreign account and never leaks account-a's cached data.
  server.setRefuseStatus(403);
  const foreign = runtime.createUpstreamRoostHistory({
    accountId: 'account-b',
    workspaceId: 'w',
    sessionId: 's1',
    getGrant: ctx().getGrant,
    signal: foreignController.signal,
  });
  await assert.rejects(foreign.latest());
  assert.ok(storage.getItem('lody:roost-device-identity-v1:account-a'));
  assert.ok(storage.getItem('lody:roost-device-identity-v1:account-b'));
  assert.notEqual(
    storage.getItem('lody:roost-device-identity-v1:account-a'),
    storage.getItem('lody:roost-device-identity-v1:account-b'),
  );
});

test('turnDiff decodes the requested historical gzip snapshots', async () => {
  const gz = (text) => ({
    encoding: 'gzip-base64',
    data: gzipSync(Buffer.from(text)).toString('base64'),
    rawBytes: text.length,
  });
  const calls = machine(async (method, params) => {
    assert.equal(method, 'code-collab/open-turn-diff');
    return {
      result: {
        status: 'ok',
        path: params.path,
        turnId: params.turnId,
        oldSnapshot: { kind: 'text', text: gz('old\n') },
        newSnapshot: {
          kind: 'text',
          text: { encoding: 'plain', text: 'new\n', rawBytes: 4 },
        },
        add: 1,
        del: 1,
      },
    };
  });
  const turn = await runtime.turnDiff(ctx(), {
    sessionId: 's1',
    entryId: 'e1',
    path: 'a.ts',
  });
  assert.deepEqual(turn, {
    status: 'ok',
    base: 'turn',
    path: 'a.ts',
    old: { kind: 'text', text: 'old\n' },
    new: { kind: 'text', text: 'new\n' },
    add: 1,
    del: 1,
  });
  assert.equal(calls[0].params.turnId, 'e1');
  assert.equal(calls[0].params.sessionId, 's1');
});

test('unavailable turns stay historical even when the current diff is readable', async () => {
  const snapshot = (text) => ({
    kind: 'text',
    text: { encoding: 'plain', text, rawBytes: text.length },
  });
  for (const reason of ['turn_unavailable', 'not_changed', 'transient_io']) {
    machine(async (method, params) => ({
      result:
        method === 'code-collab/open-turn-diff'
          ? {
              status: 'unavailable',
              path: params.path,
              reason,
              message: 'Historical contents are unavailable',
            }
          : {
              status: 'ok',
              path: params.path,
              oldSnapshot: snapshot('value = 0\n'),
              newSnapshot: snapshot('value = 2\n'),
            },
    }));
    for (const entryId of ['e1', 'e2']) {
      assert.deepEqual(
        await runtime.turnDiff(ctx(), {
          sessionId: 's1',
          entryId,
          path: 'a.ts',
        }),
        {
          status: 'unavailable',
          base: 'turn',
          path: 'a.ts',
          reason,
          message: 'Historical contents are unavailable',
        },
      );
    }
    const current = await runtime.fileDiff(ctx(), {
      sessionId: 's1',
      path: 'a.ts',
    });
    assert.equal(current.base, 'current');
    assert.deepEqual(current.old, { kind: 'text', text: 'value = 0\n' });
    assert.deepEqual(current.new, { kind: 'text', text: 'value = 2\n' });
  }
});

test('explicit current diffs retain missing and oversize sides', async () => {
  machine(async () => ({
    result: {
      status: 'ok',
      path: 'b.ts',
      oldSnapshot: { kind: 'missing' },
      newSnapshot: { kind: 'too_large' },
    },
  }));
  const current = await runtime.fileDiff(ctx(), {
    sessionId: 's1',
    path: 'b.ts',
  });
  assert.equal(current.base, 'current');
  assert.deepEqual(current.old, { kind: 'missing', text: '' });
  assert.deepEqual(current.new, { kind: 'too_large' });
});

test('sealed RPC errors surface the machine code and message', async () => {
  machine(async () => ({
    error: { code: 'permission_denied', message: 'archived' },
  }));
  await assert.rejects(
    runtime.fileDiff(ctx(), { sessionId: 's1', path: 'a.ts' }),
    (error) =>
      error.message === 'archived' && error.code === 'permission_denied',
  );
});

test('readFile classifies text and binary previews and reports errors', async () => {
  assert.equal(runtime.READ_FILE_MAX_BYTES, 5 * 1024 * 1024);
  machine(async (method, params) => {
    assert.equal(method, 'file/preview');
    assert.equal(params.v, 3);
    assert.equal(params.maxBytes, 5 * 1024 * 1024);
    if (params.path === 'README.md')
      return {
        result: {
          status: 'ok',
          v: 3,
          path: 'README.md',
          digest: 'sha256:' + '0'.repeat(64),
          kind: 'text',
          content: { encoding: 'utf8-plain', text: '# hi\n', rawBytes: 5 },
          sizeBytes: 5,
        },
      };
    if (params.path === 'logo.png')
      return {
        result: {
          status: 'ok',
          v: 3,
          path: 'logo.png',
          digest: 'sha256:' + '0'.repeat(64),
          kind: 'binary',
          content: { encoding: 'base64', data: 'AAEC', rawBytes: 3 },
          mimeType: 'image/png',
          sizeBytes: 3,
        },
      };
    return {
      result: { status: 'error', v: 3, path: params.path, code: 'too_large' },
    };
  });
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'README.md' }),
    {
      status: 'ok',
      path: 'README.md',
      kind: 'text',
      text: '# hi\n',
      bytes: 5,
    },
  );
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'logo.png' }),
    {
      status: 'ok',
      path: 'logo.png',
      kind: 'binary',
      base64: 'AAEC',
      mimeType: 'image/png',
      bytes: 3,
    },
  );
  assert.deepEqual(
    await runtime.readFile(ctx(), { sessionId: 's1', path: 'big.bin' }),
    {
      status: 'error',
      path: 'big.bin',
      code: 'too_large',
      message: undefined,
    },
  );
});

test('listDir goes through local-project/control and sorts directories first', async () => {
  const calls = machine(async (method, params) => ({
    result: {
      ok: true,
      type: 'local-project/list-dir',
      result: {
        entries: [
          { name: 'z.ts', type: 'file' },
          { name: 'src', type: 'directory' },
          { name: 'A.md', type: 'file' },
        ],
        truncated: false,
      },
    },
  }));
  const result = await runtime.listDir(ctx(), {
    localProjectId: 'p',
    relativePath: '',
    userId: 'u1',
  });
  assert.deepEqual(
    result.entries.map((e) => e.name),
    ['src', 'A.md', 'z.ts'],
  );
  assert.equal(calls[0].method, 'local-project/control');
  assert.equal(calls[0].params.request.type, 'local-project/list-dir');
  assert.equal(calls[0].params.request.localProjectId, 'p');
  assert.equal(calls[0].params.request.requestedByUserId, 'u1');
});

test('listSessionDir lists the session folder through the owner envelope', async () => {
  const calls = machine(async () => ({
    result: {
      status: 'ok',
      v: 3,
      path: 'docs',
      entries: [
        { name: 'b.md', type: 'file' },
        { name: 'guides', type: 'directory' },
      ],
      truncated: true,
    },
  }));
  const result = await runtime.listSessionDir(ctx(), {
    sessionId: 'child',
    relativePath: 'docs',
  });
  assert.deepEqual(result, {
    entries: [
      { name: 'guides', type: 'directory' },
      { name: 'b.md', type: 'file' },
    ],
    truncated: true,
  });
  assert.equal(calls[0].method, 'file/list-dir');
  assert.deepEqual(calls[0].params, {
    v: 3,
    sessionId: 'child',
    path: 'docs',
    limit: 2000,
  });
});

test('listSessionDir yields to the project listing only when the machine cannot list', async () => {
  machine(async () => ({
    result: { status: 'error', v: 3, code: 'unsupported_protocol' },
  }));
  assert.equal(
    await runtime.listSessionDir(ctx(), { sessionId: 's1', relativePath: '' }),
    null,
  );
  machine(async () => ({
    result: { status: 'error', v: 3, code: 'path_not_allowed' },
  }));
  await assert.rejects(
    runtime.listSessionDir(ctx(), { sessionId: 's1', relativePath: 'escape' }),
    /path_not_allowed/,
  );
});

test('real file mentions use the owning project RPC, preserve spaces, and reject escaped paths', async () => {
  const calls = machine(async (_method, params) => ({
    result: {
      ok: true,
      type: params.request.type,
      result: {
        paths: [
          'src/auth/session.ts',
          'docs/My Notes.md',
          '../secret',
          '/outside',
          'bad\\path',
        ],
        truncated: false,
      },
    },
  }));
  const result = await runtime.mentionCatalog(
    { ...ctx(), localProjectId: 'p' },
    'file',
    'owner',
  );
  assert.equal(calls[0].method, 'local-project/control');
  assert.equal(calls[0].params.request.type, 'local-project/list-files');
  assert.equal(calls[0].params.request.localProjectId, 'p');
  assert.equal(calls[0].params.request.requestedByUserId, 'owner');
  assert.equal(
    result.items.find((item) => item.path === 'docs/My Notes.md').insertText,
    '@"docs/My Notes.md"',
  );
  assert(
    result.items.some(
      (item) => item.path === 'src/auth' && item.kind === 'directory',
    ),
  );
  assert(
    !result.items.some(
      (item) => item.path.includes('secret') || item.path === '/outside',
    ),
  );
  assert(result.incomplete);
});

test('skills retain the machine path behind a short token and report incomplete results', () => {
  const result = runtime.skillMentions([
    {
      groups: [
        {
          dir: '~/.agents/skills',
          scope: 'global',
          truncated: true,
          skills: [
            {
              name: 'auth-review',
              absolutePath: '/Users/test/My Skills/auth/SKILL.md',
              relativePath: '.agents/skills/auth/SKILL.md',
              description: 'Review auth',
            },
          ],
        },
        { dir: '.claude/skills', skills: [], error: 'offline' },
      ],
    },
  ]);
  assert.equal(result.items.length, 1);
  assert.equal(result.items[0].insertText, '$auth-review');
  assert(result.truncated && result.incomplete);
  assert.throws(
    () => runtime.skillMentions([{ groups: [{}] }]),
    /invalid_skill_group/,
  );
  assert.throws(
    () => runtime.fileMentions({ paths: null }),
    /invalid_file_list/,
  );
});

test('child file and diff requests use the workspace owner envelope but keep the child as the business session', async () => {
  const calls = machine(async (method, params, request) => {
    assert.equal(request.params.ownerSessionId, 'parent');
    assert.equal(params.sessionId, 'child');
    if (method === 'file/preview') {
      return {
        result: {
          status: 'ok',
          path: params.path,
          kind: 'text',
          content: {
            encoding: 'utf8-plain',
            text: '# child file',
            rawBytes: 12,
          },
          sizeBytes: 12,
        },
      };
    }
    if (method === 'code-collab/open-turn-diff') {
      return {
        result: {
          status: 'unavailable',
          path: params.path,
          reason: 'turn_unavailable',
        },
      };
    }
    return {
      result: {
        status: 'ok',
        path: params.path,
        oldSnapshot: { kind: 'missing' },
        newSnapshot: {
          kind: 'text',
          text: { encoding: 'plain', text: 'changed', rawBytes: 7 },
        },
      },
    };
  });
  const context = { ...ctx(), ownerSessionId: 'parent' };
  assert.equal(
    (await runtime.readFile(context, { sessionId: 'child', path: 'README.md' }))
      .text,
    '# child file',
  );
  assert.equal(
    (await runtime.fileDiff(context, { sessionId: 'child', path: 'README.md' }))
      .new.text,
    'changed',
  );
  assert.deepEqual(
    await runtime.turnDiff(context, {
      sessionId: 'child',
      entryId: 'turn',
      path: 'README.md',
    }),
    {
      status: 'unavailable',
      base: 'turn',
      path: 'README.md',
      reason: 'turn_unavailable',
      message: undefined,
    },
  );
  assert.deepEqual(calls.at(-1).params, {
    sessionId: 'child',
    turnId: 'turn',
    path: 'README.md',
  });
});

test('workspace changes use the session worktree and owner key, retaining deferred and binary files without projecting file bodies into UI state', async () => {
  const text = {
    kind: 'text',
    text: { encoding: 'plain', text: 'private body', rawBytes: 12 },
  };
  const calls = machine((method, params, envelope) => {
    assert.equal(method, 'code-collab/open-all-changes-diff');
    assert.equal(envelope.params.ownerSessionId, 'parent');
    assert.deepEqual(params, { sessionId: 'child' });
    return {
      result: {
        status: 'ok',
        base: 'abc123',
        truncated: true,
        entries: [
          {
            status: 'ok',
            path: 'new.ts',
            oldSnapshot: { kind: 'missing' },
            newSnapshot: text,
            add: 1,
            del: 0,
          },
          {
            status: 'ok',
            path: 'removed.ts',
            oldSnapshot: text,
            newSnapshot: { kind: 'missing' },
            add: 0,
            del: 1,
          },
          {
            status: 'ok',
            path: 'image.png',
            oldSnapshot: { kind: 'binary' },
            newSnapshot: { kind: 'binary' },
          },
          { status: 'deferred', path: 'large.ts', add: 200, del: 10 },
          {
            status: 'unavailable',
            path: 'unchanged.ts',
            reason: 'not_changed',
          },
        ],
      },
    };
  });
  const result = await runtime.workspaceChanges(
    { ...ctx(), ownerSessionId: 'parent' },
    { sessionId: 'child' },
  );
  assert.equal(result.base, 'abc123');
  assert.deepEqual(
    result.files.map((file) => file.path),
    ['image.png', 'large.ts', 'new.ts', 'removed.ts'],
  );
  assert.equal(result.files[1].add, 200);
  assert.equal(result.files[2].kind, 'added');
  assert.equal(result.files[3].kind, 'deleted');
  assert.ok(!JSON.stringify(result).includes('private body'));
  assert.equal(calls.length, 1);
});

test('uncommitted scope reaches the machine and keeps each file’s line changes', async () => {
  const text = {
    kind: 'text',
    text: { encoding: 'plain', text: 'one\ntwo', rawBytes: 7 },
  };
  const calls = machine((method, params) => {
    if (method === 'code-collab/open-all-changes-diff') {
      assert.deepEqual(params, { sessionId: 's1', scope: 'uncommitted' });
      return {
        result: {
          status: 'ok',
          base: 'HEAD',
          truncated: false,
          entries: [
            {
              status: 'ok',
              path: 'a.ts',
              oldSnapshot: text,
              newSnapshot: text,
              add: 4,
              del: 2,
            },
            { status: 'deferred', path: 'large.ts', add: 200, del: 10 },
            { status: 'unavailable', path: 'gone.ts', reason: 'not_changed' },
          ],
        },
      };
    }
    assert.equal(method, 'code-collab/open-current-diff');
    assert.deepEqual(params, {
      sessionId: 's1',
      path: 'a.ts',
      scope: 'uncommitted',
    });
    return {
      result: {
        status: 'ok',
        path: 'a.ts',
        oldSnapshot: text,
        newSnapshot: text,
        add: 4,
        del: 2,
      },
    };
  });
  const changes = await runtime.workspaceChanges(ctx(), {
    sessionId: 's1',
    scope: 'uncommitted',
  });
  assert.equal(changes.status, 'ok');
  assert.equal(changes.base, 'HEAD');
  assert.deepEqual(
    changes.files.map((file) => [file.path, file.add, file.del, file.kind]),
    [
      ['a.ts', 4, 2, 'modified'],
      ['large.ts', 200, 10, undefined],
    ],
  );
  const diff = await runtime.fileDiff(ctx(), {
    sessionId: 's1',
    path: 'a.ts',
    scope: 'uncommitted',
  });
  assert.equal(diff.status, 'ok');
  assert.equal(diff.add, 4);
  assert.equal(diff.del, 2);
  assert.deepEqual(diff.old, { kind: 'text', text: 'one\ntwo' });
  assert.deepEqual(diff.new, { kind: 'text', text: 'one\ntwo' });
  assert.equal(calls.length, 2);
});

test('workspace changes distinguish unavailable, rejected and successfully empty reads', async () => {
  machine(() => ({
    result: { status: 'unavailable', reason: 'transient_io' },
  }));
  assert.equal(
    (await runtime.workspaceChanges(ctx(), { sessionId: 's1' })).status,
    'unavailable',
  );
  machine(() => ({
    error: { code: 'method_not_found', message: 'Upgrade required' },
  }));
  await assert.rejects(runtime.workspaceChanges(ctx(), { sessionId: 's1' }));
  machine(() => ({
    result: { status: 'ok', base: 'HEAD', entries: [], truncated: false },
  }));
  assert.deepEqual(await runtime.workspaceChanges(ctx(), { sessionId: 's1' }), {
    status: 'ok',
    base: 'HEAD',
    files: [],
  });
});
test('readFile handler succeeds when unrelated machines are unhealthy or target machineReplicas is absent', async () => {
  const calls = machine(async (method, params) => {
    assert.equal(method, 'file/preview');
    return {
      result: {
        status: 'ok',
        v: 3,
        path: params.path,
        kind: 'text',
        content: { encoding: 'utf8-plain', text: '# ok\n', rawBytes: 5 },
        sizeBytes: 5,
      },
    };
  });
  const makeContext = ({
    metaReplica = { flock: { get: () => undefined, scan: () => [] } },
    unhealthy = new Set(),
    machineReplicas = new Map(),
    sessions = [
      {
        id: 's1',
        machineId: 'm-target',
        projectId: 'm-target:local:proj-1',
      },
    ],
  } = {}) => {
    const handlers = new Map();
    const runtimeCtx = {
      state: {
        workspace: 'w',
        userId: 'u1',
        workspaceReadOnly: false,
        metaReplica,
        presence: {},
        knownProjects: [],
        machineReplicas,
        catalogs: new Map([
          ['meta', { projects: [], sessions, machineIds: ['m-target'] }],
        ]),
        unhealthy,
        workspaceReplica: undefined,
        pinSections: { sections: [], loaded: false },
      },
      channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
      getGrant: ctx().getGrant,
    };
    runtime.registerContent(runtimeCtx);
    return { runtimeCtx, handlers };
  };

  // (a) An unrelated offline/reconnecting machine in state.unhealthy does not break readFile.
  {
    const { handlers } = makeContext({
      unhealthy: new Set(['m-unrelated']),
      machineReplicas: new Map([['m-target', {}]]),
    });
    const result = await handlers.get('readFile')({
      sessionId: 's1',
      path: 'README.md',
    });
    assert.deepEqual(result, {
      status: 'ok',
      path: 'README.md',
      kind: 'text',
      text: '# ok\n',
      bytes: 5,
    });
  }

  // (b) A session whose machine has no entry in state.machineReplicas (e.g. :mf not ready or not_found) still calls readFile.
  {
    const { handlers } = makeContext({
      unhealthy: new Set(['m-target', 'm-other']),
      machineReplicas: new Map(),
    });
    const result = await handlers.get('readFile')({
      sessionId: 's1',
      path: 'docs/guide.md',
    });
    assert.deepEqual(result, {
      status: 'ok',
      path: 'docs/guide.md',
      kind: 'text',
      text: '# ok\n',
      bytes: 5,
    });
  }

  assert.equal(calls.length, 2);

  // (c) meta unhealthy, missing metaReplica, unknown session, missing machineId, or invalid path still fail properly.
  {
    const { runtimeCtx } = makeContext({ unhealthy: new Set(['meta']) });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'README.md'),
      /metadata_not_ready/,
    );
  }
  {
    const { runtimeCtx } = makeContext({ metaReplica: null });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'README.md'),
      /metadata_not_ready/,
    );
  }
  {
    const { runtimeCtx } = makeContext();
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 'unknown-session', 'README.md'),
      /machine_unavailable/,
    );
  }
  {
    const { runtimeCtx } = makeContext({
      sessions: [{ id: 's-no-machine', machineId: '', projectId: 'p' }],
    });
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's-no-machine', 'README.md'),
      /machine_unavailable/,
    );
  }
  {
    const { runtimeCtx } = makeContext();
    assert.throws(
      () => runtime.machineFor(runtimeCtx, 's1', 'bad\0path.md'),
      /invalid_path/,
    );
  }
});

test('readFileChunk forwards file/download-chunk with revision and gates on fileDownload capability', async () => {
  const rev = 'a'.repeat(64);
  const calls = machine(async (method, params) => {
    assert.equal(method, 'file/download-chunk');
    if (params.path === 'demo.mp4') {
      return {
        result: {
          status: 'ok',
          path: 'demo.mp4',
          revision: rev,
          sizeBytes: 6,
          offset: params.offset,
          data: params.offset === 0 ? 'AQID' : 'BAUG',
        },
      };
    }
    return { result: { status: 'error', code: 'paid_plan_required' } };
  });

  const first = await runtime.readFileChunk(ctx(), {
    sessionId: 's1',
    path: 'demo.mp4',
    offset: 0,
  });
  assert.deepEqual(first, {
    status: 'ok',
    path: 'demo.mp4',
    revision: rev,
    sizeBytes: 6,
    offset: 0,
    data: 'AQID',
  });
  const second = await runtime.readFileChunk(ctx(), {
    sessionId: 's1',
    path: 'demo.mp4',
    offset: 3,
    revision: rev,
  });
  assert.deepEqual(second, {
    status: 'ok',
    path: 'demo.mp4',
    revision: rev,
    sizeBytes: 6,
    offset: 3,
    data: 'BAUG',
  });
  assert.equal(calls[0].params.revision, undefined);
  assert.equal(calls[1].params.revision, rev);
  assert.deepEqual(
    await runtime.readFileChunk(ctx(), {
      sessionId: 's1',
      path: 'big.zip',
      offset: 0,
    }),
    { status: 'error', path: 'big.zip', code: 'paid_plan_required' },
  );

  // Capability gating in registerContent: machines without fileDownload >= 1 fail with unsupported_protocol without calling RPC.
  const callCountBefore = calls.length;
  const makeHandler = (fileDownload) => {
    const handlers = new Map();
    const metaFlock = {
      get: (key) => {
        if (key[0] === 'e') return true;
        if (key[0] === 's') return { machineId: 'm-target' };
        return undefined;
      },
      scan: ({ prefix } = {}) => {
        if (prefix?.[0] === 'm' && prefix?.[1] === 'machine-m-target') {
          return [
            {
              key: ['m', 'machine-m-target'],
              value: {
                protocolCapabilities:
                  fileDownload === undefined ? {} : { fileDownload },
              },
            },
          ];
        }
        return [];
      },
    };
    const runtimeCtx = {
      state: {
        workspace: 'w',
        unhealthy: new Set(),
        metaReplica: { flock: metaFlock },
        machineReplicas: new Map(),
        catalogs: new Map([
          [
            'meta',
            {
              projects: [],
              sessions: [{ id: 's1', machineId: 'm-target', projectId: 'p' }],
              machineIds: ['m-target'],
            },
          ],
        ]),
      },
      channel: { handle: (name, fn) => handlers.set(name, fn), emit() {} },
      getGrant: ctx().getGrant,
    };
    runtime.registerContent(runtimeCtx);
    return handlers.get('readFileChunk');
  };

  const unsupported = makeHandler(undefined);
  assert.deepEqual(
    await unsupported({ sessionId: 's1', path: 'demo.mp4', offset: 0 }),
    { status: 'error', path: 'demo.mp4', code: 'unsupported_protocol' },
  );
  assert.equal(calls.length, callCountBefore);

  const supported = makeHandler(1);
  assert.deepEqual(
    await supported({ sessionId: 's1', path: 'demo.mp4', offset: 0 }),
    {
      status: 'ok',
      path: 'demo.mp4',
      revision: rev,
      sizeBytes: 6,
      offset: 0,
      data: 'AQID',
    },
  );
  assert.equal(calls.length, callCountBefore + 1);
});

const sha256Digest = (bytes) =>
  `sha256:${createHash('sha256').update(bytes).digest('hex')}`;
const gitSha1Key = (bytes) =>
  `git:${createHash('sha1')
    .update(Buffer.concat([Buffer.from(`blob ${bytes.byteLength}\0`), bytes]))
    .digest('hex')}`;
const gitSha256Key = (bytes) =>
  `git:${createHash('sha256')
    .update(Buffer.concat([Buffer.from(`blob ${bytes.byteLength}\0`), bytes]))
    .digest('hex')}`;

test('workspaceChanges uses open-diff-manifest pagination when codeCollabDiffBlobs=1, keeps sticky limited coverage, retries after failure, and fences cursors', async () => {
  runtime.clearDiffCursors();
  let page2Attempts = 0;
  const calls = machine(async (method, params, envelope) => {
    assert.equal(method, 'code-collab/open-diff-manifest');
    assert.equal(envelope.params.ownerSessionId, 's1');
    assert.equal('ownerSessionId' in params, false);
    if (!params.cursor) {
      assert.equal(params.limit, 64);
      return {
        result: {
          status: 'ok',
          base: 'origin/main',
          entries: [
            {
              path: 'src/a.ts',
              status: 'ok',
              add: 3,
              del: 1,
              base: { key: sha256Digest(Buffer.from('a')), rawBytes: 1 },
              head: { key: sha256Digest(Buffer.from('b')), rawBytes: 1 },
            },
            {
              path: 'src/skipped.ts',
              status: 'unavailable',
              base: null,
              head: null,
            },
          ],
          nextCursor: 'page-2',
        },
      };
    }
    assert.equal(params.cursor, 'page-2');
    assert.equal(params.limit, 128);
    page2Attempts += 1;
    if (page2Attempts === 1) {
      return { error: { code: 'timeout', message: 'transient' } };
    }
    return {
      result: {
        status: 'ok',
        base: 'origin/main',
        entries: [
          {
            path: 'src/new.ts',
            status: 'ok',
            add: 5,
            del: 0,
            base: null,
            head: { key: sha256Digest(Buffer.from('hello')), rawBytes: 5 },
          },
        ],
        nextCursor: null,
      },
    };
  });
  const blobCtx = {
    ...ctx(),
    capabilities: { codeCollabDiffBlobs: 1, codeCollabV3StreamsDiffList: 1 },
  };
  const page1 = await runtime.workspaceChanges(blobCtx, { sessionId: 's1' });
  assert.equal(page1.status, 'ok');
  assert.equal(page1.base, 'origin/main');
  assert.deepEqual(page1.files, [
    { path: 'src/a.ts', add: 3, del: 1, kind: 'modified' },
  ]);
  assert.equal(page1.coverage, 'limited');
  assert.ok(
    typeof page1.nextCursor === 'string' && page1.nextCursor.length > 0,
  );

  // Cross-workspace cursor replay must be rejected.
  await assert.rejects(
    runtime.workspaceChanges(
      { ...blobCtx, workspaceId: 'other-workspace' },
      { sessionId: 's1', cursor: page1.nextCursor },
    ),
    (err) => err.code === 'invalid_cursor',
  );

  for (const changed of [{ userId: 'other' }, { ownerSessionId: 'other' }]) {
    await assert.rejects(
      runtime.workspaceChanges(
        { ...blobCtx, ...changed },
        { sessionId: 's1', cursor: page1.nextCursor },
      ),
      { code: 'invalid_cursor' },
    );
  }

  // Transient failure on page 2 keeps the cursor retryable.
  await assert.rejects(
    runtime.workspaceChanges(blobCtx, {
      sessionId: 's1',
      cursor: page1.nextCursor,
      limit: 500,
    }),
    (err) => err.code === 'timeout',
  );

  // Retry succeeds and preserves sticky limited coverage on the final page.
  const page2 = await runtime.workspaceChanges(blobCtx, {
    sessionId: 's1',
    cursor: page1.nextCursor,
    limit: 500,
  });
  assert.deepEqual(page2, {
    status: 'ok',
    base: 'origin/main',
    files: [{ path: 'src/new.ts', add: 5, del: 0, kind: 'added' }],
    coverage: 'limited',
  });
  assert.equal('nextCursor' in page2, false);
  assert.ok(calls.every((c) => c.method === 'code-collab/open-diff-manifest'));
});

test('fileDiff v1 verifies full side (Git SHA-1, Git SHA-256, raw SHA-256) before returning any text and caps sides at 1 MiB', async () => {
  runtime.clearDiffCursors();
  // Verify Git SHA-1 and Git SHA-256 keys with `blob <len>\0` header.
  const oldBuf = Buffer.from('git-sha1-old\n', 'utf8');
  const newBuf = Buffer.from('git-sha256-new\n', 'utf8');
  const oldKey = gitSha1Key(oldBuf);
  const newKey = gitSha256Key(newBuf);
  const blobs = new Map([
    [oldKey, oldBuf],
    [newKey, newBuf],
  ]);
  machine(async (method, params) => {
    if (method === 'code-collab/open-diff-manifest') {
      return {
        result: {
          status: 'ok',
          base: 'HEAD',
          entries: [
            {
              path: params.path,
              status: 'ok',
              base: { key: oldKey, rawBytes: oldBuf.byteLength },
              head: { key: newKey, rawBytes: newBuf.byteLength },
            },
          ],
          nextCursor: null,
        },
      };
    }
    const buf = blobs.get(params.key);
    const slice = buf.subarray(params.offset, params.offset + params.length);
    return {
      result: {
        offset: params.offset,
        length: slice.byteLength,
        totalBytes: buf.byteLength,
        encoding: 'gzip-base64',
        data: gzipSync(slice).toString('base64'),
      },
    };
  });
  const blobCtx = { ...ctx(), capabilities: { codeCollabDiffBlobs: 1 } };
  const ok = await runtime.fileDiff(blobCtx, { sessionId: 's1', path: 'g.ts' });
  assert.equal(ok.status, 'ok');
  assert.equal(ok.old.text, 'git-sha1-old\n');
  assert.equal(ok.new.text, 'git-sha256-new\n');

  // Corrupted second 64KiB chunk must fail on the FIRST fileDiff call (zero unverified text delivered).
  const multiBuf = Buffer.concat([
    Buffer.from('a'.repeat(65536), 'utf8'),
    Buffer.from('second-chunk\n', 'utf8'),
  ]);
  const multiKey = sha256Digest(multiBuf);
  machine(async (method, params) => {
    if (method === 'code-collab/open-diff-manifest') {
      return {
        result: {
          status: 'ok',
          entries: [
            {
              path: params.path,
              status: 'ok',
              base: { key: multiKey, rawBytes: multiBuf.byteLength },
              head: null,
            },
          ],
          nextCursor: null,
        },
      };
    }
    const slice =
      params.offset === 0
        ? multiBuf.subarray(0, 65536)
        : Buffer.from('TAMPERED-2ND\n', 'utf8');
    return {
      result: {
        offset: params.offset,
        length: slice.byteLength,
        totalBytes: multiBuf.byteLength,
        encoding: 'gzip-base64',
        data: gzipSync(slice).toString('base64'),
      },
    };
  });
  await assert.rejects(
    runtime.fileDiff(blobCtx, { sessionId: 's1', path: 'multi.ts' }),
    (err) => err.code === 'digest_mismatch',
  );

  // Side over 1 MiB returns too_large without issuing read-blob.
  const oversizeCalls = machine(async (method) => {
    if (method === 'code-collab/open-diff-manifest') {
      return {
        result: {
          status: 'ok',
          entries: [
            {
              path: 'huge.ts',
              status: 'ok',
              base: { key: multiKey, rawBytes: 1024 * 1024 + 1 },
              head: null,
            },
          ],
          nextCursor: null,
        },
      };
    }
    throw new Error(`must not read oversize v1 blob: ${method}`);
  });
  const huge = await runtime.fileDiff(blobCtx, {
    sessionId: 's1',
    path: 'huge.ts',
  });
  assert.equal(huge.status, 'ok');
  assert.equal(huge.old.kind, 'too_large');
  assert.equal(oversizeCalls.length, 1);
});

test('fileDiff with codeCollabDiffBlobs=1 paginates 64KiB windows, preserves multi-byte UTF-8, verifies SHA-256, and rejects reused/cross-session cursors', async () => {
  runtime.clearDiffCursors();
  // Place a 3-byte UTF-8 char ("中") straddling the 65,536-byte boundary.
  const oldBuf = Buffer.concat([
    Buffer.from('a'.repeat(65535), 'utf8'),
    Buffer.from('中tail\n', 'utf8'),
  ]);
  const newBuf = Buffer.from('updated\n', 'utf8');
  const oldKey = sha256Digest(oldBuf);
  const newKey = sha256Digest(newBuf);
  const blobs = new Map([
    [oldKey, oldBuf],
    [newKey, newBuf],
  ]);

  const calls = machine(async (method, params) => {
    if (method === 'code-collab/open-diff-manifest') {
      return {
        result: {
          status: 'ok',
          base: 'HEAD',
          entries: [
            {
              path: params.path,
              status: 'ok',
              add: 1,
              del: 1,
              base: { key: oldKey, rawBytes: oldBuf.byteLength },
              head: { key: newKey, rawBytes: newBuf.byteLength },
            },
          ],
          nextCursor: null,
        },
      };
    }
    if (method === 'code-collab/read-blob') {
      const buf = blobs.get(params.key);
      assert.ok(buf);
      const slice = buf.subarray(params.offset, params.offset + params.length);
      return {
        result: {
          offset: params.offset,
          length: slice.byteLength,
          totalBytes: buf.byteLength,
          encoding: 'gzip-base64',
          data: gzipSync(slice).toString('base64'),
        },
      };
    }
    throw new Error(`unexpected method ${method}`);
  });

  const blobCtx = { ...ctx(), capabilities: { codeCollabDiffBlobs: 1 } };
  const first = await runtime.fileDiff(blobCtx, {
    sessionId: 's1',
    path: 'doc.txt',
  });
  assert.equal(first.status, 'ok');
  assert.equal(first.coverage, 'partial');
  assert.ok(
    typeof first.nextCursor === 'string' && first.nextCursor.length > 0,
  );
  assert.equal(first.new.text, 'updated\n');

  // No RPC is needed to page through a verified blob. Recheck the full local
  // binding even when two roots have a document with the same relative path.
  for (const changed of [
    { userId: 'other' },
    { ownerSessionId: 'other' },
    { mounts: [{ rootId: 'member:lib', mountPath: 'lib' }] },
  ]) {
    await assert.rejects(
      runtime.fileDiff(
        { ...blobCtx, ...changed },
        {
          sessionId: 's1',
          path: changed.mounts ? 'lib/doc.txt' : 'doc.txt',
          cursor: first.nextCursor,
        },
      ),
      { code: 'invalid_cursor' },
    );
  }

  // Cross-session cursor reuse must be rejected.
  await assert.rejects(
    runtime.fileDiff(blobCtx, {
      sessionId: 'other-session',
      path: 'doc.txt',
      cursor: first.nextCursor,
    }),
    (err) => err.code === 'invalid_cursor',
  );

  const second = await runtime.fileDiff(blobCtx, {
    sessionId: 's1',
    path: 'doc.txt',
    cursor: first.nextCursor,
  });
  assert.equal(second.status, 'ok');
  assert.equal(second.coverage, 'complete');
  assert.equal(second.nextCursor, undefined);
  assert.equal(first.old.text + second.old.text, oldBuf.toString('utf8'));
  assert.equal(second.new.text, '');

  // Reusing a consumed cursor must be rejected.
  await assert.rejects(
    runtime.fileDiff(blobCtx, {
      sessionId: 's1',
      path: 'doc.txt',
      cursor: first.nextCursor,
    }),
    (err) => err.code === 'invalid_cursor',
  );
  assert.ok(
    calls.every(
      (c) =>
        c.method === 'code-collab/open-diff-manifest' ||
        c.method === 'code-collab/read-blob',
    ),
  );
});

test('fileDiff fails closed on digest mismatch or permission_denied without downgrading to legacy RPC', async () => {
  const wrongKey = sha256Digest(Buffer.from('expected'));
  const calls = machine(async (method) => {
    if (method === 'code-collab/open-diff-manifest') {
      return {
        result: {
          status: 'ok',
          entries: [
            {
              path: 'a.ts',
              status: 'ok',
              base: { key: wrongKey, rawBytes: 8 },
              head: null,
            },
          ],
          nextCursor: null,
        },
      };
    }
    if (method === 'code-collab/read-blob') {
      return {
        result: {
          offset: 0,
          length: 8,
          totalBytes: 8,
          encoding: 'gzip-base64',
          data: gzipSync(Buffer.from('tampered')).toString('base64'),
        },
      };
    }
    throw new Error(`must not downgrade to ${method}`);
  });
  await assert.rejects(
    runtime.fileDiff(
      { ...ctx(), capabilities: { codeCollabDiffBlobs: 1 } },
      { sessionId: 's1', path: 'a.ts' },
    ),
    (err) => err.code === 'digest_mismatch',
  );
  assert.ok(calls.every((c) => c.method !== 'code-collab/open-current-diff'));

  const deniedCalls = machine(async (method) => {
    if (method === 'code-collab/open-diff-manifest') {
      return { error: { code: 'permission_denied', message: 'revoked' } };
    }
    throw new Error(`must not downgrade to ${method}`);
  });
  await assert.rejects(
    runtime.fileDiff(
      { ...ctx(), capabilities: { codeCollabDiffBlobs: 1 } },
      { sessionId: 's1', path: 'a.ts' },
    ),
    (err) => err.code === 'permission_denied',
  );
  assert.equal(deniedCalls.length, 1);
});

test('listDirectory selects code-collab/list-dir when codeCollabOnDemandQueries=1 and paginates', async () => {
  const calls = machine(async (method, params) => {
    assert.equal(method, 'code-collab/list-dir');
    if (!params.cursor) {
      return {
        result: {
          status: 'ok',
          path: params.path,
          entries: [{ name: 'src', kind: 'dir' }],
          truncated: true,
          nextCursor: 'c2',
        },
      };
    }
    return {
      result: {
        status: 'ok',
        path: params.path,
        entries: [{ name: 'README.md', kind: 'file' }],
        truncated: false,
      },
    };
  });
  const onDemandCtx = {
    ...ctx(),
    capabilities: {
      codeCollabOnDemandQueries: 1,
      sessionDirectoryListing: 1,
    },
  };
  const p1 = await runtime.listDirectory(onDemandCtx, {
    sessionId: 's1',
    relativePath: '',
    userId: 'u1',
  });
  assert.deepEqual(p1.entries, [{ name: 'src', type: 'directory' }]);
  assert.equal(p1.truncated, true);
  assert.equal(p1.coverage, 'partial');
  assert.ok(typeof p1.nextCursor === 'string' && p1.nextCursor.length > 0);
  // Cross-user/role cursor replay must be rejected.
  await assert.rejects(
    runtime.listDirectory(onDemandCtx, {
      sessionId: 's1',
      relativePath: '',
      userId: 'other-user',
      cursor: p1.nextCursor,
    }),
    (err) => err.code === 'invalid_cursor',
  );
  const p2 = await runtime.listDirectory(onDemandCtx, {
    sessionId: 's1',
    relativePath: '',
    userId: 'u1',
    cursor: p1.nextCursor,
    limit: 32,
  });
  assert.deepEqual(p2, {
    entries: [{ name: 'README.md', type: 'file' }],
    truncated: false,
    coverage: 'complete',
  });
  assert.equal(calls.length, 2);
});

test('E2EE v3 read-only path activates only with trusted context and capable transport, verifies blockDigest, and handles context_mismatch once', async () => {
  const hostA = 'a'.repeat(32);
  const hostB = 'b'.repeat(32);
  const oldBytes = Buffer.from('old-v3\n');
  const newBytes = Buffer.from('new-v3\n');
  const calls = [];
  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee',
    supportsMethod: (method) =>
      method === 'code-collab/v3-query' ||
      method === 'code-collab/v3-diff' ||
      method === 'code-collab/v3-diff-read',
    send: async ({ method, params }) => {
      calls.push({ method, params });
      if (method === 'code-collab/v3-query') {
        if (params.hostInstance === hostA) {
          return {
            result: {
              status: 'error',
              code: 'context_mismatch',
              hostInstance: hostB,
              capabilityGeneration: 2,
              capabilities: { codeCollabV3E2eeBrowse: 1 },
            },
          };
        }
        return {
          result: {
            status: 'ok',
            revision: 'rev1',
            entries: [
              { name: 'app', kind: 'dir' },
              { name: 'index.ts', kind: 'file' },
            ],
            nextCursor: null,
            coverage: 'complete',
            consistency: 'live',
          },
        };
      }
      if (method === 'code-collab/v3-diff') {
        return {
          result: {
            status: 'ok',
            comparisonId: 'cmp1',
            details: [
              {
                path: 'index.ts',
                status: 'ok',
                base: {
                  handle: 'h-old',
                  version: 'v1',
                  rawBytes: oldBytes.byteLength,
                  digest: sha256Digest(oldBytes),
                  blockBytes: 65536,
                },
                head: {
                  handle: 'h-new',
                  version: 'v2',
                  rawBytes: newBytes.byteLength,
                  digest: sha256Digest(newBytes),
                  blockBytes: 65536,
                },
              },
            ],
            nextCursor: null,
          },
        };
      }
      if (method === 'code-collab/v3-diff-read') {
        return {
          result: {
            status: 'ok',
            results: [
              {
                index: 0,
                blocks: [
                  {
                    version: 'v1',
                    offset: 0,
                    rawLength: oldBytes.byteLength,
                    totalBytes: oldBytes.byteLength,
                    encoding: 'raw',
                    encodedLength: oldBytes.byteLength,
                    blockDigest: sha256Digest(oldBytes),
                    data: oldBytes.toString('base64'),
                  },
                ],
                nextOffset: null,
              },
              {
                index: 1,
                blocks: [
                  {
                    version: 'v2',
                    offset: 0,
                    rawLength: newBytes.byteLength,
                    totalBytes: newBytes.byteLength,
                    encoding: 'gzip',
                    encodedLength: gzipSync(newBytes).byteLength,
                    blockDigest: sha256Digest(newBytes),
                    data: gzipSync(newBytes).toString('base64'),
                  },
                ],
                nextOffset: null,
              },
            ],
            nextIndex: null,
          },
        };
      }
      return {
        result: { status: 'ok', base: 'HEAD', entries: [], nextCursor: null },
      };
    },
    reset: () => {},
  });

  try {
    const e2eeCtx = {
      ...ctx(),
      workspaceId: 'w-e2ee',
      workspaceMode: 'e2ee',
      capabilities: {
        codeCollabV3E2eeBrowse: 1,
        codeCollabV3E2eeDiff: 1,
        codeCollabDiffBlobs: 1,
      },
      e2eeV3Context: {
        hostInstance: hostA,
        capabilityGeneration: 1,
        capabilities: {
          codeCollabV3E2eeBrowse: 1,
          codeCollabV3E2eeDiff: 1,
        },
      },
    };
    const listing = await runtime.listDirectory(e2eeCtx, {
      sessionId: 's1',
      relativePath: '',
      userId: 'u1',
    });
    assert.deepEqual(listing, {
      entries: [
        { name: 'app', type: 'directory' },
        { name: 'index.ts', type: 'file' },
      ],
      truncated: false,
      coverage: 'complete',
    });
    assert.equal(calls[0].params.hostInstance, hostA);
    assert.equal(calls[1].params.hostInstance, hostB);

    const diff = await runtime.fileDiff(e2eeCtx, {
      sessionId: 's1',
      path: 'index.ts',
    });
    assert.deepEqual(diff, {
      status: 'ok',
      base: 'current',
      path: 'index.ts',
      old: { kind: 'text', text: 'old-v3\n' },
      new: { kind: 'text', text: 'new-v3\n' },
      add: undefined,
      del: undefined,
      coverage: 'complete',
    });

    // When transport does NOT support v3 methods, fall back to codeCollabDiffBlobs without calling v3.
    const callsBefore = calls.length;
    const manifestOnly = await runtime.workspaceChanges(
      { ...e2eeCtx, supportsE2eeV3Method: () => false },
      { sessionId: 's1' },
    );
    assert.equal(manifestOnly.status, 'ok');
    assert.equal(calls[callsBefore].method, 'code-collab/open-diff-manifest');
  } finally {
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('machineE2eeCodeCollabV3Context intersects exact v1 read-only caps and strips save', () => {
  const host = '0123456789abcdef0123456789abcdef';
  const flock = {
    get: (key) => {
      if (key[2] === 'protocolCapabilities') {
        return {
          codeCollabV3E2eeBrowse: 1,
          codeCollabV3E2eeDiff: 1,
          codeCollabV3E2eeSave: 1,
        };
      }
      if (key[2] === 'codeCollabV3E2eeContext') {
        return {
          hostInstance: host,
          capabilityGeneration: 3,
          capabilities: {
            codeCollabV3E2eeBrowse: 1,
            codeCollabV3E2eeDiff: 1,
            codeCollabV3E2eeSave: 1,
          },
        };
      }
      return undefined;
    },
  };
  const e2eeResult = runtime.machineE2eeCodeCollabV3Context(
    { workspaceMode: 'e2ee', metaReplica: { flock } },
    'm1',
  );
  assert.deepEqual(e2eeResult, {
    hostInstance: host,
    capabilityGeneration: 3,
    capabilities: {
      codeCollabV3E2eeBrowse: 1,
      codeCollabV3E2eeDiffList: 1,
      codeCollabV3E2eeDiff: 1,
    },
  });
  // Plaintext workspace never gets an E2EE v3 context.
  assert.equal(
    runtime.machineE2eeCodeCollabV3Context(
      { workspaceMode: 'plaintext', metaReplica: { flock } },
      'm1',
    ),
    undefined,
  );
});

test('E2EE v3 enforces encodedLength, nextOffset, nextIndex, and rejects cross-hostInstance list cursor replay', async () => {
  runtime.clearDiffCursors();
  const hostA = 'a'.repeat(32);
  const hostB = 'b'.repeat(32);
  const bytes = Buffer.from('hello-v3\n');
  let mode = 'bad-encoded-length';
  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee',
    supportsMethod: () => true,
    send: async ({ method }) => {
      if (method === 'code-collab/v3-query') {
        return {
          result: {
            status: 'ok',
            revision: 'r1',
            entries: [],
            nextCursor: 'srv-page-2',
            coverage: 'partial',
            consistency: 'live',
          },
        };
      }
      if (method === 'code-collab/v3-diff') {
        return {
          result: {
            status: 'ok',
            comparisonId: 'cmp1',
            details: [
              {
                path: 'a.ts',
                status: 'ok',
                base: {
                  handle: 'h1',
                  version: 'v1',
                  rawBytes: bytes.byteLength,
                  digest: sha256Digest(bytes),
                  blockBytes: 65536,
                },
                head: null,
              },
            ],
            nextCursor: null,
          },
        };
      }
      if (method === 'code-collab/v3-diff-read') {
        if (mode === 'bad-encoded-length') {
          return {
            result: {
              status: 'ok',
              results: [
                {
                  index: 0,
                  blocks: [
                    {
                      version: 'v1',
                      offset: 0,
                      rawLength: bytes.byteLength,
                      totalBytes: bytes.byteLength,
                      encoding: 'raw',
                      encodedLength: bytes.byteLength + 1,
                      blockDigest: sha256Digest(bytes),
                      data: bytes.toString('base64'),
                    },
                  ],
                  nextOffset: null,
                },
              ],
              nextIndex: null,
            },
          };
        }
        return {
          result: {
            status: 'ok',
            results: [
              {
                index: 0,
                blocks: [
                  {
                    version: 'v1',
                    offset: 0,
                    rawLength: bytes.byteLength,
                    totalBytes: bytes.byteLength,
                    encoding: 'raw',
                    encodedLength: bytes.byteLength,
                    blockDigest: sha256Digest(bytes),
                    data: bytes.toString('base64'),
                  },
                ],
                nextOffset: null,
              },
            ],
            nextIndex: 0, // invalid: all items finished so nextIndex must be null
          },
        };
      }
      throw new Error(`unexpected ${method}`);
    },
    reset: () => {},
  });
  try {
    const baseCtx = {
      ...ctx(),
      workspaceId: 'w-e2ee',
      workspaceMode: 'e2ee',
      e2eeV3Context: {
        hostInstance: hostA,
        capabilityGeneration: 1,
        capabilities: { codeCollabV3E2eeBrowse: 1, codeCollabV3E2eeDiff: 1 },
      },
    };
    await assert.rejects(
      runtime.fileDiff(baseCtx, { sessionId: 's1', path: 'a.ts' }),
      (err) => err.code === 'invalid_rpc_response',
    );
    mode = 'bad-next-index';
    await assert.rejects(
      runtime.fileDiff(baseCtx, { sessionId: 's1', path: 'a.ts' }),
      (err) => err.code === 'invalid_rpc_response',
    );

    // Empty page with nextCursor returns cursor; replaying it on a different hostInstance fails closed.
    const emptyPage = await runtime.listDirectory(baseCtx, {
      sessionId: 's1',
      relativePath: '',
      userId: 'u1',
    });
    assert.deepEqual(emptyPage.entries, []);
    assert.ok(emptyPage.nextCursor);
    await assert.rejects(
      runtime.listDirectory(
        {
          ...baseCtx,
          e2eeV3Context: {
            hostInstance: hostB,
            capabilityGeneration: 1,
            capabilities: { codeCollabV3E2eeBrowse: 1 },
          },
        },
        {
          sessionId: 's1',
          relativePath: '',
          userId: 'u1',
          cursor: emptyPage.nextCursor,
        },
      ),
      (err) => err.code === 'invalid_cursor',
    );
  } finally {
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('v3 rejects non-sha256 descriptor.digest and wires readFile / readFileChunk over E2EE v3', async () => {
  runtime.clearDiffCursors();
  const hostA = 'a'.repeat(32);
  const content = Buffer.from('hello v3 file read\n', 'utf8');
  const digest = sha256Digest(content);
  let badDigest = true;

  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee',
    supportsMethod: () => true,
    send: async ({ method, params }) => {
      if (method === 'code-collab/v3-diff') {
        return {
          result: {
            status: 'ok',
            comparisonId: 'cmp-bad',
            details: [
              {
                path: 'a.ts',
                status: 'ok',
                base: {
                  handle: 'h1',
                  version: 'v1',
                  rawBytes: content.byteLength,
                  digest: badDigest ? 'git:' + '1'.repeat(40) : digest,
                  blockBytes: 65536,
                },
                head: null,
              },
            ],
            nextCursor: null,
          },
        };
      }
      if (method === 'code-collab/v3-query' && params.kind === 'file') {
        return {
          result: {
            status: 'ok',
            file: {
              handle: 'fh-1',
              version: 'fv-1',
              rawBytes: content.byteLength,
              kind: 'text',
              digest,
              blockBytes: 65536,
            },
          },
        };
      }
      if (method === 'code-collab/v3-read') {
        const slice = content.subarray(
          params.offset,
          params.offset + params.length,
        );
        return {
          result: {
            status: 'ok',
            blocks: [
              {
                version: 'fv-1',
                offset: params.offset,
                rawLength: slice.byteLength,
                totalBytes: content.byteLength,
                encoding: 'raw',
                encodedLength: slice.byteLength,
                blockDigest: sha256Digest(slice),
                data: slice.toString('base64'),
              },
            ],
            nextOffset: null,
          },
        };
      }
      throw new Error(`unexpected ${method}`);
    },
    reset: () => {},
  });

  try {
    const e2eeCtx = {
      ...ctx(),
      workspaceId: 'w-e2ee',
      workspaceMode: 'e2ee',
      e2eeV3Context: {
        hostInstance: hostA,
        capabilityGeneration: 1,
        capabilities: {
          codeCollabV3E2eeFiles: 1,
          codeCollabV3E2eeDiff: 1,
        },
      },
    };
    await assert.rejects(
      runtime.fileDiff(e2eeCtx, { sessionId: 's1', path: 'a.ts' }),
      (err) => err.code === 'digest_mismatch',
    );
    badDigest = false;

    const file = await runtime.readFile(e2eeCtx, {
      sessionId: 's1',
      path: 'note.txt',
    });
    assert.deepEqual(file, {
      status: 'ok',
      path: 'note.txt',
      kind: 'text',
      text: 'hello v3 file read\n',
      bytes: content.byteLength,
    });

    const chunk = await runtime.readFileChunk(e2eeCtx, {
      sessionId: 's1',
      path: 'note.txt',
      offset: 0,
    });
    assert.equal(chunk.status, 'ok');
    assert.equal(chunk.path, 'note.txt');
    assert.ok(chunk.revision.startsWith('cc3.'));
    assert.equal(chunk.sizeBytes, content.byteLength);
    assert.equal(chunk.offset, 0);
    assert.equal(chunk.data, content.toString('base64'));

    // Follow-up chunk with matching scope succeeds; switching user/owner/host or dropping v3 returns stale without downgrading.
    const eofChunk = await runtime.readFileChunk(e2eeCtx, {
      sessionId: 's1',
      path: 'note.txt',
      offset: content.byteLength,
      revision: chunk.revision,
    });
    assert.equal(eofChunk.status, 'ok');
    assert.equal(eofChunk.data, '');

    assert.deepEqual(
      await runtime.readFileChunk(
        { ...e2eeCtx, userId: 'other-user' },
        {
          sessionId: 's1',
          path: 'note.txt',
          offset: 0,
          revision: chunk.revision,
        },
      ),
      { status: 'error', path: 'note.txt', code: 'stale' },
    );
    assert.deepEqual(
      await runtime.readFileChunk(
        { ...e2eeCtx, ownerSessionId: 'other-owner' },
        {
          sessionId: 's1',
          path: 'note.txt',
          offset: 0,
          revision: chunk.revision,
        },
      ),
      { status: 'error', path: 'note.txt', code: 'stale' },
    );
    assert.deepEqual(
      await runtime.readFileChunk(
        {
          ...e2eeCtx,
          e2eeV3Context: undefined,
          capabilities: { fileDownload: 1 },
        },
        {
          sessionId: 's1',
          path: 'note.txt',
          offset: 0,
          revision: chunk.revision,
        },
      ),
      { status: 'error', path: 'note.txt', code: 'stale' },
    );
  } finally {
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('readFileV3E2ee caps preview at 64KiB with requireDigest:false, rejects short-reads as too_large, and blocks late-response cache resurrection', async () => {
  runtime.clearDiffCursors();
  const hostA = 'a'.repeat(32);
  let mode = 'over-64k';
  let releaseQuery;
  const seenCalls = [];

  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee',
    supportsMethod: () => true,
    send: async ({ method, params }) => {
      seenCalls.push({ method, params });
      if (method === 'code-collab/v3-query' && params.kind === 'file') {
        assert.equal(params.requireDigest, false);
        if (mode === 'over-64k') {
          return {
            result: {
              status: 'ok',
              file: {
                handle: 'fh-big',
                version: 'v-big',
                rawBytes: 65537,
                kind: 'text',
                blockBytes: 65536,
              },
            },
          };
        }
        if (mode === 'short-read') {
          const part = Buffer.from('partial', 'utf8');
          return {
            result: {
              status: 'ok',
              file: {
                handle: 'fh-short',
                version: 'v-short',
                rawBytes: 100,
                kind: 'text',
                blockBytes: 65536,
              },
              inlineBlocks: [
                {
                  version: 'v-short',
                  offset: 0,
                  rawLength: part.byteLength,
                  totalBytes: 100,
                  encoding: 'raw',
                  encodedLength: part.byteLength,
                  blockDigest: sha256Digest(part),
                  data: part.toString('base64'),
                },
              ],
              nextOffset: part.byteLength,
            },
          };
        }
        await new Promise((resolve) => {
          releaseQuery = resolve;
        });
        return {
          result: {
            status: 'ok',
            file: {
              handle: 'fh-late',
              version: 'v-late',
              rawBytes: 5,
              kind: 'text',
              blockBytes: 65536,
            },
          },
        };
      }
      throw new Error(`unexpected ${method}`);
    },
    reset: () => {},
  });

  try {
    const e2eeCtx = {
      ...ctx(),
      workspaceId: 'w-e2ee',
      workspaceMode: 'e2ee',
      userId: 'u1',
      e2eeV3Context: {
        hostInstance: hostA,
        capabilityGeneration: 1,
        capabilities: { codeCollabV3E2eeFiles: 1 },
      },
    };
    assert.deepEqual(
      await runtime.readFile(e2eeCtx, { sessionId: 's1', path: 'big.txt' }),
      { status: 'error', path: 'big.txt', code: 'too_large' },
    );
    assert.ok(seenCalls.every((c) => c.method === 'code-collab/v3-query'));

    mode = 'short-read';
    assert.deepEqual(
      await runtime.readFile(e2eeCtx, { sessionId: 's1', path: 'short.txt' }),
      { status: 'error', path: 'short.txt', code: 'too_large' },
    );

    // Clearing cache while v3-query is in flight must return stale and never resurrect cache.
    mode = 'late-clear';
    const pending = runtime.readFileChunk(e2eeCtx, {
      sessionId: 's1',
      path: 'late.txt',
      offset: 0,
    });
    await new Promise((r) => setTimeout(r, 10));
    runtime.clearDiffCursors();
    releaseQuery();
    assert.deepEqual(await pending, {
      status: 'error',
      path: 'late.txt',
      code: 'stale',
    });
  } finally {
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('ordinary owner reads use signed v3 on the shared stream and accept only replies bound to that request', async () => {
  runtime.resetSharedRpcReplies();
  const root = Buffer.alloc(32, 7);
  const authGeneration = '3e926d93-6ba8-4509-ae25-fcc25f3ce945';
  const snapshot = {
    hostInstance: 'a'.repeat(32),
    capabilityGeneration: 2,
    capabilities: {
      codeCollabV3StreamsBrowse: 1,
      codeCollabV3StreamsFiles: 1,
      codeCollabV3StreamsDiff: 1,
      codeCollabV3StreamsDiffList: 1,
    },
  };
  let issued;
  const state = {
    workspace: 'w',
    userId: 'owner',
    workspaceMode: 'plaintext',
    metaReplica: { flock: { get: () => undefined, scan: () => [] } },
    machineReplicas: new Map(),
    unhealthy: new Set(),
    catalogs: new Map([
      [
        'meta',
        { sessions: [{ id: 's1', machineId: 'm', projectId: 'm:local:p' }] },
      ],
    ]),
  };
  let access = 'unavailable';
  const broker = async (op, { intent }) => {
    if (access === 'denied-' + op) return { status: 403 };
    if (op === 'rpcContext') {
      if (access === 'unavailable') throw new Error('share_request_timeout');
      if (access === 'malformed')
        return JSON.stringify({ hostInstance: snapshot.hostInstance });
      assert.deepEqual(intent, { workspaceId: 'w' });
      return JSON.stringify({
        machines: [{ machineId: 'm', context: snapshot }],
      });
    }
    assert.equal(op, 'rpcIdentity');
    assert.equal(intent.workspaceId, 'w');
    issued = intent;
    return JSON.stringify({
      authGeneration,
      grantToken: 'rpc-identity-v1.abc.' + 'x'.repeat(43),
      callerDeviceId: intent.callerDeviceId,
      replyRootKey: root.toString('base64url'),
      expiresAt: Date.now() + 900000,
    });
  };
  const handlers = new Map();
  const app = {
    state,
    getGrant: ctx().getGrant,
    broker,
    channel: { handle: (name, fn) => handlers.set(name, fn) },
  };
  runtime.registerContent(app);
  const list = () =>
    handlers.get('listDir')({
      workspaceId: 'w',
      sessionId: 's1',
      relativePath: '/',
      userId: 'owner',
    });
  let previous;
  let mode = 'normal';
  machine(async (method, { params, v3Proof: p, ...other }, request) => {
    assert.equal(method, 'code-collab/v3-query');
    assert.deepEqual(other, {});
    assert.equal(params.hostInstance, snapshot.hostInstance);
    assert.equal(params.capabilityGeneration, 2);
    assert.equal(params.kind, 'dir');
    assert.equal(p.kind, 'session-read-pop-v1');
    assert.equal(p.requestId, request.id);
    assert.equal(p.callerDeviceId, issued.callerDeviceId);
    assert.equal(p.replyTo, request.replyTo);
    assert.equal(p.expiresAt, request.expiresAt);
    assert.equal(
      JSON.stringify(request).includes(root.toString('base64url')),
      false,
    );
    const digest =
      'sha256:' +
      createHash('sha256')
        .update(
          'lody.code-collab-v3.intent.v1\0' +
            JSON.stringify(params, Object.keys(params).sort()),
        )
        .digest('hex');
    assert.equal(p.intentDigest, digest);
    const input = [
      'lody.code-collab-v3.pop.v1',
      p.kind,
      p.callerDeviceId,
      'w',
      'm',
      's1',
      's1',
      authGeneration,
      request.id,
      method,
      request.replyTo,
      request.expiresAt,
      digest,
    ].join('\0');
    assert.ok(
      verify(
        null,
        Buffer.from(input),
        {
          key: { kty: 'OKP', crv: 'Ed25519', x: issued.popPublicKey },
          format: 'jwk',
        },
        Buffer.from(p.popSignature, 'base64url'),
      ),
    );
    const result = {
      status: 'ok',
      entries: [{ kind: 'file', name: 'README.md' }],
      nextCursor: null,
      coverage: 'complete',
    };
    if (mode === 'legacy') return { result };
    if (mode === 'replay') return { encryptedResult: previous };
    const iv = Buffer.alloc(12, 1);
    const cipher = createCipheriv(
      'aes-256-gcm',
      createHmac('sha256', root).update('lody.rpc.machine.v1\0m').digest(),
      iv,
    );
    cipher.setAAD(Buffer.from('lody.rpc.reply.v1\0' + p.popSignature));
    const ciphertext = Buffer.concat([
      cipher.update(JSON.stringify(result)),
      cipher.final(),
      cipher.getAuthTag(),
    ]);
    previous = {
      ...request.params,
      iv: iv.toString('base64url'),
      ciphertext: ciphertext.toString('base64url'),
    };
    return { encryptedResult: previous };
  });
  const read = () =>
    handlers.get('readFile')({ sessionId: 's1', path: 'README.md' });
  await assert.rejects(read(), /rpc_identity_unavailable/);
  access = 'malformed';
  await assert.rejects(read(), /rpc_identity_unavailable/);
  for (const op of ['rpcContext', 'rpcIdentity']) {
    access = 'denied-' + op;
    await assert.rejects(list(), {
      code: 'permission_denied',
      message: 'permission_denied',
    });
  }
  access = 'owner';
  assert.deepEqual((await list()).entries, [
    { name: 'README.md', type: 'file' },
  ]);
  mode = 'replay';
  await assert.rejects(list(), { name: 'OperationError' });
  mode = 'legacy';
  await assert.rejects(list(), { name: 'OperationError' });
  const files = runtime.machineFor(app, 's1', '/');
  await assert.rejects(
    files.plainV3.authorize('code-collab/v3-save', 's1', {}),
    /rpc_identity_unavailable/,
  );
  state.userId = 'other';
  await assert.rejects(files.plainV3.context(), /rpc_identity_unavailable/);
  runtime.resetSharedRpcReplies();
});

test('one verified owner directory serves concurrent machines for two minutes and cannot cross a login', async (t) => {
  t.mock.timers.enable({ apis: ['Date'], now: 1000 });
  const state = { workspaceMode: 'plaintext', workspace: 'w', userId: 'first' };
  let requests = 0;
  const broker = async () => {
    requests++;
    return JSON.stringify({
      machines: [
        { machineId: 'old' },
        {
          machineId: 'new',
          context: {
            hostInstance: 'a'.repeat(32),
            capabilityGeneration: requests,
            capabilities: {
              codeCollabV3StreamsBrowse: 1,
              codeCollabV3StreamsFiles: 1,
              codeCollabV3StreamsDiffList: 1,
              codeCollabV3StreamsDiff: 1,
            },
          },
        },
      ],
    });
  };
  const machine = (id) => runtime.plainCodeCollab(state, broker, id);
  const old = machine('old'),
    fresh = machine('new');
  const [legacy, snapshot] = await Promise.all([
    old.context(),
    fresh.context(),
  ]);
  assert.equal(legacy, undefined);
  assert.equal(snapshot.capabilityGeneration, 1);
  await assert.rejects(machine('not-owned').context(), {
    code: 'permission_denied',
    message: 'permission_denied',
  });
  t.mock.timers.tick(119999);
  assert.equal((await fresh.context()).capabilityGeneration, 1);
  t.mock.timers.tick(1);
  assert.equal((await fresh.context()).capabilityGeneration, 2);
  runtime.resetPlainCodeCollab(state);
  state.userId = 'second';
  await assert.rejects(fresh.context(), /rpc_identity_unavailable/);
  assert.equal((await machine('new').context()).capabilityGeneration, 3);
});

test('plainCodeCollab accepts null context rows for legacy fallback and refuses to downgrade a previously admitted v3 machine', async (t) => {
  t.mock.timers.enable({ apis: ['Date'], now: 1000 });
  const state = { workspaceMode: 'plaintext', workspace: 'w', userId: 'u1' };
  const v3Context = {
    hostInstance: 'b'.repeat(32),
    capabilityGeneration: 1,
    capabilities: {
      codeCollabV3StreamsBrowse: 1,
      codeCollabV3StreamsFiles: 1,
      codeCollabV3StreamsDiffList: 1,
      codeCollabV3StreamsDiff: 1,
    },
  };
  let phase = 1;
  const broker = async () =>
    JSON.stringify({
      machines:
        phase === 1
          ? [
              { machineId: 'teammate' },
              { machineId: 'null-ctx', context: null },
              { machineId: 'v3-machine', context: v3Context },
            ]
          : [
              { machineId: 'teammate' },
              { machineId: 'null-ctx', context: null },
              { machineId: 'v3-machine' },
            ],
    });
  const teammate = runtime.plainCodeCollab(state, broker, 'teammate');
  const nullCtx = runtime.plainCodeCollab(state, broker, 'null-ctx');
  const v3Machine = runtime.plainCodeCollab(state, broker, 'v3-machine');

  assert.equal(await teammate.context(), undefined);
  assert.equal(await nullCtx.context(), undefined);
  assert.equal((await v3Machine.context()).capabilityGeneration, 1);

  // Expire directory cache; v3-machine loses its context and must NOT downgrade to legacy.
  phase = 2;
  t.mock.timers.tick(120_000);
  assert.equal(await teammate.context(), undefined);
  assert.equal(await nullCtx.context(), undefined);
  await assert.rejects(v3Machine.context(), {
    code: 'permission_denied',
    message: 'permission_denied',
  });
  runtime.resetPlainCodeCollab(state);
});

test('plainCodeCollab admits partial read capability subsets and resolves implied browse/diffList caps', async () => {
  const state = { workspaceMode: 'plaintext', workspace: 'w', userId: 'u1' };
  const broker = async () =>
    JSON.stringify({
      machines: [
        {
          machineId: 'files-only',
          context: {
            hostInstance: 'c'.repeat(32),
            capabilityGeneration: 1,
            capabilities: {
              codeCollabV3StreamsFiles: 1,
              codeCollabV3StreamsSave: 1,
            },
          },
        },
      ],
    });
  const snap = await runtime
    .plainCodeCollab(state, broker, 'files-only')
    .context();
  assert.deepEqual(snap.capabilities, {
    codeCollabV3StreamsBrowse: 1,
    codeCollabV3StreamsFiles: 1,
  });
  runtime.resetPlainCodeCollab(state);
});

test('a v3 continuation can only advance once, and clearing scope discards an in-flight page', async () => {
  runtime.clearDiffCursors();
  const files = {
    ...ctx(),
    workspaceId: 'w-e2ee',
    workspaceMode: 'e2ee',
    userId: 'u1',
    e2eeV3Context: {
      hostInstance: 'a'.repeat(32),
      capabilityGeneration: 1,
      capabilities: { codeCollabV3E2eeBrowse: 1 },
    },
  };
  const enter = Promise.withResolvers();
  const release = Promise.withResolvers();
  let pageReads = 0;
  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee',
    supportsMethod: () => true,
    reset: () => {},
    send: async ({ method }) => {
      assert.equal(method, 'code-collab/v3-query');
      pageReads += 1;
      if (pageReads === 2) {
        enter.resolve();
        await release.promise;
      }
      return {
        result: {
          status: 'ok',
          entries: [{ kind: 'file', name: 'visible.txt' }],
          nextCursor: 'next',
          coverage: 'partial',
        },
      };
    },
  });
  const list = (cursor) =>
    runtime.listDirectory(files, {
      sessionId: 's1',
      relativePath: '',
      userId: 'u1',
      cursor,
    });
  try {
    const first = await list();
    const late = list(first.nextCursor);
    await enter.promise;
    await assert.rejects(list(first.nextCursor), { code: 'invalid_cursor' });
    runtime.clearDiffCursors();
    release.resolve();
    await assert.rejects(late, { code: 'stale' });
    await assert.rejects(list(first.nextCursor), { code: 'invalid_cursor' });
    assert.equal((await list()).entries[0].name, 'visible.txt');
  } finally {
    release.resolve();
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('E2EE context_mismatch refresh persists across subsequent readFileChunk calls without escalating caps', async () => {
  runtime.clearDiffCursors();
  const hostA = 'a'.repeat(32);
  const hostB = 'b'.repeat(32);
  const fullData = Buffer.concat([
    Buffer.alloc(65_536, 0x41),
    Buffer.alloc(1024, 0x42),
  ]);
  const files = {
    ...ctx(),
    workspaceId: 'w-e2ee-restart',
    workspaceMode: 'e2ee',
    userId: 'u1',
    e2eeV3Context: {
      hostInstance: hostA,
      capabilityGeneration: 1,
      capabilities: {
        codeCollabV3E2eeBrowse: 1,
        codeCollabV3E2eeFiles: 1,
      },
    },
  };
  const seenHosts = [];
  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee-restart',
    supportsMethod: () => true,
    reset: () => {},
    send: async ({ method, params }) => {
      seenHosts.push(`${method}:${params.hostInstance}`);
      if (method === 'code-collab/v3-query') {
        if (params.hostInstance === hostA) {
          return {
            result: {
              status: 'error',
              code: 'context_mismatch',
              hostInstance: hostB,
              capabilityGeneration: 2,
              capabilities: {
                codeCollabV3E2eeBrowse: 1,
                codeCollabV3E2eeFiles: 1,
                // Attempted escalation beyond Meta must be ignored.
                codeCollabV3E2eeDiff: 1,
              },
            },
          };
        }
        return {
          result: {
            status: 'ok',
            file: {
              handle: 'fh-restarted',
              version: 'v1',
              rawBytes: fullData.length,
              kind: 'text',
              blockBytes: 65_536,
            },
          },
        };
      }
      if (method === 'code-collab/v3-read') {
        assert.equal(params.hostInstance, hostB);
        const slice = fullData.subarray(
          params.offset,
          params.offset + params.length,
        );
        return {
          result: {
            status: 'ok',
            blocks: [
              {
                version: 'v1',
                offset: params.offset,
                rawLength: slice.length,
                totalBytes: fullData.length,
                encoding: 'raw',
                encodedLength: slice.length,
                blockDigest: sha256Digest(slice),
                data: slice.toString('base64'),
              },
            ],
            nextOffset: null,
          },
        };
      }
      throw new Error(`unexpected method ${method}`);
    },
  });
  try {
    const chunk0 = await runtime.readFileChunk(files, {
      sessionId: 's1',
      path: 'big.txt',
      offset: 0,
    });
    assert.equal(chunk0.status, 'ok');
    assert.equal(Buffer.from(chunk0.data, 'base64').length, 65_536);

    // Meta still has stale hostA, but chunk 2 must reuse refreshed hostB instead of returning stale.
    const chunk1 = await runtime.readFileChunk(files, {
      sessionId: 's1',
      path: 'big.txt',
      offset: 65_536,
      revision: chunk0.revision,
    });
    assert.equal(chunk1.status, 'ok');
    assert.equal(Buffer.from(chunk1.data, 'base64').length, 1024);
    assert.deepEqual(seenHosts, [
      `code-collab/v3-query:${hostA}`,
      `code-collab/v3-query:${hostB}`,
      `code-collab/v3-read:${hostB}`,
      `code-collab/v3-read:${hostB}`,
    ]);
  } finally {
    runtime.clearDiffCursors();
    runtime.registerE2eeRpcHandler(undefined);
  }
});

test('listDirV3 marks symlink-filtered directories as limited and readFileV3 preserves raw binary on late invalid UTF-8', async () => {
  runtime.clearDiffCursors();
  const hostA = 'd'.repeat(32);
  // First 9 KiB valid ASCII, followed by invalid UTF-8 bytes 0xFF 0xFE.
  const tricky = Buffer.concat([
    Buffer.alloc(9000, 0x61),
    Buffer.from([0xff, 0xfe, 0x80]),
  ]);
  const files = {
    ...ctx(),
    workspaceId: 'w-e2ee-strict',
    workspaceMode: 'e2ee',
    userId: 'u1',
    e2eeV3Context: {
      hostInstance: hostA,
      capabilityGeneration: 1,
      capabilities: {
        codeCollabV3E2eeBrowse: 1,
        codeCollabV3E2eeFiles: 1,
      },
    },
  };
  runtime.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (ws) => ws === 'w-e2ee-strict',
    supportsMethod: () => true,
    reset: () => {},
    send: async ({ method, params }) => {
      if (method === 'code-collab/v3-query' && params.kind === 'dir') {
        return {
          result: {
            status: 'ok',
            entries: [
              { kind: 'file', name: 'regular.txt' },
              { kind: 'symlink', name: 'linked-dir' },
            ],
            nextCursor: null,
            coverage: 'complete',
          },
        };
      }
      if (method === 'code-collab/v3-query' && params.kind === 'file') {
        return {
          result: {
            status: 'ok',
            file: {
              handle: 'fh-tricky',
              version: 'v1',
              rawBytes: tricky.length,
              // Simulate Host 8 KiB prefix probe misclassifying late-binary file as text.
              kind: 'text',
              blockBytes: 65_536,
            },
            inlineBlocks: [
              {
                version: 'v1',
                offset: 0,
                rawLength: tricky.length,
                totalBytes: tricky.length,
                encoding: 'raw',
                encodedLength: tricky.length,
                blockDigest: sha256Digest(tricky),
                data: tricky.toString('base64'),
              },
            ],
            nextOffset: null,
          },
        };
      }
      throw new Error(`unexpected ${method}`);
    },
  });
  try {
    const dir = await runtime.listDirectory(files, {
      sessionId: 's1',
      relativePath: '',
      userId: 'u1',
    });
    assert.deepEqual(dir.entries, [{ name: 'regular.txt', type: 'file' }]);
    assert.equal(dir.coverage, 'limited');
    assert.equal(dir.truncated, true);

    const file = await runtime.readFile(files, {
      sessionId: 's1',
      path: 'tricky.dat',
    });
    assert.equal(file.status, 'ok');
    assert.equal(file.kind, 'binary');
    assert.deepEqual(Buffer.from(file.base64, 'base64'), tricky);
  } finally {
    runtime.clearDiffCursors();
    runtime.registerE2eeRpcHandler(undefined);
  }
});
