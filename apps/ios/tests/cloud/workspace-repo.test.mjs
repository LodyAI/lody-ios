import assert from 'node:assert/strict';
import http from 'node:http';
import test from 'node:test';
import { build } from 'esbuild';
import { IDBFactory, IDBKeyRange } from 'fake-indexeddb';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { LoroDoc, LoroMap } from 'loro-crdt/base64';

const root = new URL('../../../../', import.meta.url).pathname;

function encodeFrame(payload) {
  const out = new Uint8Array(4 + payload.byteLength);
  new DataView(out.buffer).setUint32(0, payload.byteLength, false);
  out.set(payload, 4);
  return out;
}

function encodeFlockUpdateFrame(update) {
  return encodeFrame(new TextEncoder().encode(JSON.stringify(update)));
}

function padOffset(n) {
  return String(n).padStart(20, '0');
}

async function loadWorkspaceRepoModules() {
  const bundle = await build({
    absWorkingDir: root,
    stdin: {
      contents: `
        export * from './packages/cloud-runtime/src/runtime/workspace-repo.ts';
        export { stageFlockAppend } from './packages/cloud-runtime/src/runtime/flock-stage.ts';
        export { openSettings, forgetSettings, setSettingsWorkspaceRepo } from './packages/cloud-runtime/src/runtime/settings.ts';
        export { sessionMcpSelection } from './packages/cloud-runtime/src/runtime/mcp.ts';
        export { resolveTurnRole, workspaceRoleMentions } from './packages/cloud-runtime/src/runtime/agent-roles.ts';
        export { readWorkspaceProjects } from './packages/cloud-runtime/src/runtime/project-groups.ts';
        export {
          openSession,
          closeSession,
          stopSessions,
          setSessionWorkspaceRepo,
          actOnPendingInput,
          respondPermission,
          controlTurn,
        } from './packages/cloud-runtime/src/runtime/session.ts';
      `,
      resolveDir: root,
      loader: 'ts',
    },
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
    plugins: [
      {
        name: 'base64-wasm',
        setup(b) {
          b.onResolve({ filter: /^loro-crdt$/ }, () =>
            b.resolve('loro-crdt/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          b.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
            b.resolve('@loro-dev/flock-wasm/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
        },
      },
    ],
  });
  return import(
    `data:text/javascript;base64,${Buffer.from(`${bundle.outputFiles[0].text}\n// ${crypto.randomUUID()}`).toString('base64')}`
  );
}

/** Minimal HTTP Loro Streams server for real LoroRepo + StreamsTransportAdapter tests. */
async function startSyntheticStreamsServer(streams) {
  const requests = [];
  const pendingPolls = new Set();
  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const path = parsed.pathname;
    const prefix = '/ds/lody/';
    if (!path.startsWith(prefix)) {
      res.writeHead(404).end();
      return;
    }
    const rest = path.slice(prefix.length);
    const isBootstrap = rest.endsWith('/bootstrap');
    const streamId = decodeURIComponent(
      isBootstrap ? rest.slice(0, -'/bootstrap'.length) : rest,
    );
    const entry = streams.get(streamId);
    requests.push({
      method: req.method,
      streamId,
      kind: isBootstrap ? 'bootstrap' : 'read',
      offset: parsed.searchParams.get('offset'),
      live: parsed.searchParams.get('live'),
    });

    if (!entry) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ code: 'not_found' }));
      return;
    }

    if (entry.rateLimit) {
      res.writeHead(429, {
        'Content-Type': 'application/json',
        ...(entry.retryAfterSeconds
          ? { 'Retry-After': String(entry.retryAfterSeconds) }
          : {}),
      });
      res.end(JSON.stringify({ code: 'rate_limited' }));
      return;
    }

    const totalLen = entry.frames.reduce((acc, f) => acc + f.byteLength, 0);
    const tailOffset = padOffset(totalLen);

    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end();
      return;
    }

    if (isBootstrap) {
      const boundary = 'lodytest';
      const chunks = [
        Buffer.from(
          `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
        ),
        Buffer.from('\r\n'),
      ];
      for (const frame of entry.frames) {
        chunks.push(
          Buffer.from(
            `--${boundary}\r\nContent-Type: application/octet-stream\r\n\r\n`,
          ),
        );
        chunks.push(Buffer.from(frame));
        chunks.push(Buffer.from('\r\n'));
      }
      chunks.push(Buffer.from(`--${boundary}--\r\n`));
      const body = Buffer.concat(chunks);
      res.writeHead(200, {
        'Content-Type': `multipart/mixed; boundary=${boundary}`,
        'Stream-Snapshot-Offset': '-1',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      res.end(body);
      return;
    }

    const requestedOffset = Number(parsed.searchParams.get('offset') ?? '0');
    const live = parsed.searchParams.get('live');
    let cursor = 0;
    const chunks = [];
    for (const frame of entry.frames) {
      const nextCursor = cursor + frame.byteLength;
      if (cursor >= requestedOffset) {
        chunks.push(frame);
      }
      cursor = nextCursor;
    }

    if (live === 'sse') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Stream-SSE-Data-Encoding': 'base64',
        'Stream-Next-Offset': tailOffset,
        'Stream-Up-To-Date': 'true',
      });
      if (chunks.length > 0) {
        const b64 = Buffer.concat(chunks.map((c) => Buffer.from(c))).toString(
          'base64',
        );
        res.write(`event: data\ndata: ${b64}\n\n`);
      }
      res.write(
        `event: control\ndata: ${JSON.stringify({ streamNextOffset: tailOffset, upToDate: true })}\n\n`,
      );
      const timer = setTimeout(() => {
        pendingPolls.delete(cancel);
        if (!res.writableEnded) res.end();
      }, 250);
      const cancel = () => {
        clearTimeout(timer);
        if (!res.writableEnded) res.end();
      };
      pendingPolls.add(cancel);
      req.on('close', () => {
        pendingPolls.delete(cancel);
        clearTimeout(timer);
      });
      return;
    }

    if (chunks.length === 0 && live === 'long-poll') {
      const timer = setTimeout(() => {
        pendingPolls.delete(cancel);
        if (!res.writableEnded) {
          res.writeHead(204, {
            'Stream-Next-Offset': tailOffset,
            'Stream-Up-To-Date': 'true',
          });
          res.end();
        }
      }, 250);
      const cancel = () => {
        clearTimeout(timer);
        if (!res.writableEnded) res.end();
      };
      pendingPolls.add(cancel);
      req.on('close', () => {
        pendingPolls.delete(cancel);
        clearTimeout(timer);
      });
      return;
    }

    const payload = Buffer.concat(chunks.map((c) => Buffer.from(c)));
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Stream-Next-Offset': tailOffset,
      'Stream-Up-To-Date': 'true',
    });
    res.end(payload);
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  const baseUrl = `http://127.0.0.1:${address.port}`;
  return {
    baseUrl,
    requests,
    async close() {
      for (const cancel of pendingPolls) cancel();
      pendingPolls.clear();
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

test(
  'LoroRepo persists meta, workspace Flock, and session doc with cursors across restarts (zero /bootstrap on warm reopen)',
  { timeout: 30_000 },
  async (t) => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const idb = new IDBFactory();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    t.after(() => {
      globalThis.indexedDB = prevIdb;
      globalThis.IDBKeyRange = prevRange;
    });

    const mod = await loadWorkspaceRepoModules();

    // Seed meta, workspace Flock, and session LoroDoc streams.
    const metaFlock = new Flock('seed-meta');
    metaFlock.set(['e', 'session-s1'], true);
    metaFlock.set(['m', 'session-s1', 'title'], 'Initial Title');
    metaFlock.commit();

    const wsFlock = new Flock('seed-ws');
    wsFlock.set(['pinSection', 'sec1'], {
      id: 'sec1',
      name: 'Urgent',
      orderKey: '80',
    });
    wsFlock.commit();

    const sessionDoc = new LoroDoc();
    const firstEntry = sessionDoc
      .getList('history')
      .pushContainer(new LoroMap());
    firstEntry.set('id', 'turn-1');
    firstEntry.set('role', 'user');
    sessionDoc.commit();

    const streams = new Map([
      ['w1:meta', { frames: [encodeFlockUpdateFrame(metaFlock.exportJson())] }],
      [
        'w1:wf:workspace',
        { frames: [encodeFlockUpdateFrame(wsFlock.exportJson())] },
      ],
      [
        'w1:s:s1',
        { frames: [encodeFrame(sessionDoc.export({ mode: 'update' }))] },
      ],
    ]);

    const server = await startSyntheticStreamsServer(streams);
    t.after(() => server.close());

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: server.baseUrl,
      expiresIn: 3600,
    });
    const suffix = `test-${crypto.randomUUID()}`;

    // --- Cold start ---
    const firstRepo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: suffix,
    });
    const meta1 = await firstRepo.joinMeta();
    const ws1 = await firstRepo.joinFlock('w1:wf:workspace');
    const doc1 = await firstRepo.joinSessionDoc('s1');

    const [metaWait1, wsWait1, docWait1] = await Promise.all([
      meta1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      ws1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      doc1.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    ]);
    assert.equal(metaWait1.status, 'complete');
    assert.equal(wsWait1.status, 'complete');
    assert.equal(docWait1.status, 'complete');

    assert.equal(
      meta1.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.equal(ws1.flock.get(['pinSection', 'sec1'])?.name, 'Urgent');
    assert.equal(doc1.doc.getList('history').toJSON()[0].id, 'turn-1');

    const coldBootstraps = server.requests.filter(
      (r) => r.kind === 'bootstrap',
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:meta').length,
      1,
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:wf:workspace').length,
      1,
    );
    assert.equal(
      coldBootstraps.filter((r) => r.streamId === 'w1:s:s1').length,
      1,
    );

    meta1.subscription.unsubscribe();
    ws1.subscription.unsubscribe();
    doc1.subscription.unsubscribe();
    await firstRepo.destroy();

    // Append incremental remote updates while client is offline.
    const wsV1 = wsFlock.version();
    wsFlock.set(['pinSection', 'sec2'], {
      id: 'sec2',
      name: 'Later',
      orderKey: '90',
    });
    wsFlock.commit();
    streams
      .get('w1:wf:workspace')
      .frames.push(encodeFlockUpdateFrame(wsFlock.exportJson(wsV1)));

    const docV1 = sessionDoc.version();
    const secondEntry = sessionDoc
      .getList('history')
      .pushContainer(new LoroMap());
    secondEntry.set('id', 'turn-2');
    secondEntry.set('role', 'assistant');
    sessionDoc.commit();
    streams
      .get('w1:s:s1')
      .frames.push(
        encodeFrame(sessionDoc.export({ mode: 'update', from: docV1 })),
      );

    // Clear request log before warm restart.
    server.requests.length = 0;

    // --- Warm restart (same IndexedDB) ---
    const secondRepo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: suffix,
    });
    t.after(() => secondRepo.destroy());

    const meta2 = await secondRepo.joinMeta();
    const ws2 = await secondRepo.joinFlock('w1:wf:workspace');
    const doc2 = await secondRepo.joinSessionDoc('s1');

    const [metaWait2, wsWait2, docWait2] = await Promise.all([
      meta2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      ws2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
      doc2.subscription.waitFor({ phase: 'caught-up', timeoutMs: 10_000 }),
    ]);
    assert.equal(metaWait2.status, 'complete');
    assert.equal(wsWait2.status, 'complete');
    assert.equal(docWait2.status, 'complete');

    // Persisted state + incremental catch-up updates both present.
    assert.equal(
      meta2.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.equal(ws2.flock.get(['pinSection', 'sec1'])?.name, 'Urgent');
    assert.equal(ws2.flock.get(['pinSection', 'sec2'])?.name, 'Later');
    assert.deepEqual(
      doc2.doc
        .getList('history')
        .toJSON()
        .map((e) => e.id),
      ['turn-1', 'turn-2'],
    );

    // ZERO /bootstrap requests on warm restart!
    const warmBootstraps = server.requests.filter(
      (r) => r.kind === 'bootstrap',
    );
    assert.deepEqual(
      warmBootstraps,
      [],
      `Expected 0 /bootstrap calls on warm restart, got: ${JSON.stringify(warmBootstraps)}`,
    );

    // One-shot cached openSettings via LoroRepo also issues 0 /bootstrap calls
    // for both :wf:workspace and :meta.
    mod.setSettingsWorkspaceRepo(() => secondRepo);
    t.after(() => mod.setSettingsWorkspaceRepo(undefined));
    const settingsRead = await mod.openSettings(
      'w1:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    );
    assert.equal(settingsRead.flock.get(['pinSection', 'sec2'])?.name, 'Later');
    const metaRead = await mod.openSettings(
      'w1:meta',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    );
    assert.equal(
      metaRead.flock.get(['m', 'session-s1', 'title']),
      'Initial Title',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );

    meta2.subscription.unsubscribe();
    ws2.subscription.unsubscribe();
    doc2.subscription.unsubscribe();
  },
);

test('live workspaceReplica serves MCP selection, role resolution, mentions, and projects with zero /bootstrap calls', async () => {
  const mod = await loadWorkspaceRepoModules();
  const wsFlock = new Flock('live-ws');
  const projectId = '11111111-1111-4111-8111-111111111111';
  wsFlock.set(['mcpServer', 'srv1'], {
    v: 1,
    id: 'srv1',
    name: 'Docs',
    transport: 'http',
    connection: {
      transport: 'http',
      url: 'https://mcp.example.test',
    },
    enabledByDefault: true,
    createdAt: 1,
    updatedAt: 1,
  });
  wsFlock.set(['projectMcpDefault', 'p1'], {
    projectId: 'p1',
    mcpServerIds: ['srv1'],
  });
  wsFlock.set(['agentRole', 'r1'], {
    v: 1,
    id: 'r1',
    ownerUserId: 'u1',
    visibility: 'workspace',
    name: 'Reviewer',
    description: 'Checks diffs',
    promptPrefix: 'Review carefully.',
    machineId: 'm1',
    agentConfigId: 'a1',
    runConfig: { modelId: 'gpt' },
    revision: 2,
    createdAt: 1,
    updatedAt: 2,
  });
  wsFlock.set(['project', projectId], {
    v: 1,
    id: projectId,
    name: 'Monorepo',
    ownerUserId: 'u1',
    createdAtMs: 1,
    revision: 1,
    members: [
      {
        id: 'repo1',
        source: { kind: 'github', repoFullName: 'acme/repo' },
        placement: { kind: 'root', dir: 'repo' },
      },
    ],
  });
  wsFlock.commit();

  let grantCalls = 0;
  const forbiddenGrant = async () => {
    grantCalls++;
    throw new Error('should not hit network when workspaceReplica is synced');
  };
  const syncedReplica = () => ({ flock: wsFlock, synced: true });

  const mcpIds = await mod.sessionMcpSelection(
    'w1',
    undefined,
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    syncedReplica,
    'p1',
  );
  assert.deepEqual(mcpIds, ['srv1']);

  const role = await mod.resolveTurnRole(
    {
      workspaceId: 'w1',
      roleId: 'r1',
      userId: 'u1',
      machineId: 'm1',
      agentConfigId: 'a1',
    },
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    undefined,
    syncedReplica,
  );
  assert.equal(role.id, 'r1');
  assert.equal(role.promptPrefix, 'Review carefully.');

  const machineFlock = new Flock('live-m1');
  machineFlock.set(['agentConfig', 'a1'], {
    id: 'a1',
    machineId: 'm1',
    name: 'Codex',
    agentType: 'codex',
    cliType: 'builtin',
  });
  machineFlock.commit();
  const mentions = await mod.workspaceRoleMentions(
    'w1',
    'u1',
    new Map([['m1', machineFlock]]),
    forbiddenGrant,
    () => ({ state: 'live', onlineMachineIds: ['m1'] }),
    { m1: 'Mac' },
    new Set(),
    syncedReplica,
  );
  assert.deepEqual(
    mentions.items.map((r) => r.name),
    ['Reviewer'],
  );

  const projects = await mod.readWorkspaceProjects(
    'w1',
    forbiddenGrant,
    AbortSignal.timeout(5_000),
    syncedReplica,
  );
  assert.deepEqual(
    projects.map((p) => p.id),
    [projectId],
  );
  assert.equal(grantCalls, 0);
});

test('openSettings deduplicates concurrent cached reads and refuses to hammer /bootstrap on rate_limited', async (t) => {
  const mod = await loadWorkspaceRepoModules();
  const streams = new Map([
    [
      'w-rl:wf:workspace',
      { frames: [], rateLimit: true, retryAfterSeconds: 60 },
    ],
    ['w-dedup:wf:workspace', { frames: [] }],
  ]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(() => server.close());
  const getGrant = async () => ({
    token: 'tok',
    gatewayBaseUrl: server.baseUrl,
    expiresIn: 3600,
  });

  // 1. rate_limited with 60s Retry-After fails fast after 1 attempt (not 3 retries in 1s).
  await assert.rejects(
    mod.openSettings(
      'w-rl:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    /rate_limited/,
  );
  assert.equal(
    server.requests.filter((r) => r.streamId === 'w-rl:wf:workspace').length,
    1,
  );

  // 2. Concurrent cached reads deduplicate into 1 bootstrap request.
  await Promise.all([
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    mod.openSettings(
      'w-dedup:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
  ]);
  assert.equal(
    server.requests.filter(
      (r) => r.streamId === 'w-dedup:wf:workspace' && r.kind === 'bootstrap',
    ).length,
    1,
  );
});

test('ResilientRemoteCursorStore times out on a wedged primary store and degrades to in-memory', async () => {
  const mod = await loadWorkspaceRepoModules();
  const store = mod.createResilientRemoteCursorStore({
    dbName: 'wedged-test',
    timeoutMs: 30,
    locks: undefined,
    createPrimaryStore: () => ({
      load: () => new Promise(() => {}),
      save: () => new Promise(() => {}),
      delete: () => new Promise(() => {}),
    }),
  });
  const cursor = {
    streamUrl: 'https://example.invalid/ds/lody/w1:s:s1',
    nextOffset: padOffset(42),
    serverLowerBoundVersion: {},
  };
  assert.equal(await store.load(cursor.streamUrl), null);
  await store.save(cursor);
  assert.deepEqual(await store.load(cursor.streamUrl), cursor);
  await store.delete(cursor.streamUrl);
  assert.equal(await store.load(cursor.streamUrl), null);
});

test('getLoroStreamsShardUrls validates shardHostSuffix and builds per-traffic pools', async () => {
  const mod = await loadWorkspaceRepoModules();
  assert.equal(
    mod.getLoroStreamsShardUrls('https://gateway.example', undefined),
    undefined,
  );
  assert.equal(
    mod.getLoroStreamsShardUrls('https://gateway.example', 'not a host/bad'),
    undefined,
  );
  const pools = mod.getLoroStreamsShardUrls(
    'https://gateway.example',
    'streams.example.test',
  );
  assert.deepEqual(pools.bootstrap, [
    'https://control-a.streams.example.test',
    'https://control-b.streams.example.test',
    'https://control-c.streams.example.test',
  ]);
  assert.deepEqual(pools.largePost, [
    'https://write-a.streams.example.test',
    'https://write-b.streams.example.test',
    'https://write-c.streams.example.test',
    'https://write-d.streams.example.test',
  ]);
  assert.deepEqual(pools.other, [
    'https://api-a.streams.example.test',
    'https://api-b.streams.example.test',
  ]);
});

test('stageFlockAppend reuses one stable staging peer and isolates failed appends', async () => {
  const mod = await loadWorkspaceRepoModules();
  const live = new Flock('live-peer');
  const appended = [];
  let shouldFail = false;
  const client = {
    async append(req) {
      if (shouldFail) {
        return {
          ok: false,
          result: { code: 'rate_limited', retryAfterMs: 5000 },
        };
      }
      appended.push(req.part.body);
      return { ok: true, result: { nextOffset: padOffset(appended.length) } };
    },
  };

  for (let i = 0; i < 5; i++) {
    await mod.stageFlockAppend(live, client, (staged) => {
      staged.set(['item', `k${i}`], i);
    });
  }
  const versionPeers = Object.keys(live.version());
  assert.equal(
    versionPeers.length,
    1,
    `Expected exactly 1 staging peer across 5 writes, got: ${JSON.stringify(versionPeers)}`,
  );
  assert.notEqual(versionPeers[0], 'live-peer');
  assert.equal(live.get(['item', 'k4']), 4);

  // Failed append leaves live Flock completely untouched.
  shouldFail = true;
  await assert.rejects(
    mod.stageFlockAppend(live, client, (staged) => {
      staged.set(['item', 'failed'], true);
    }),
    /rate_limited/,
  );
  assert.equal(live.get(['item', 'failed']), undefined);
});

test('openSettings decouples concurrent caller aborts and preserves cache on catchUp rate_limited', async (t) => {
  const mod = await loadWorkspaceRepoModules();
  const wsFlock = new Flock('seed-abort');
  wsFlock.set(['k'], 'v1');
  wsFlock.commit();

  const streams = new Map([
    [
      'w-abort:wf:workspace',
      { frames: [encodeFlockUpdateFrame(wsFlock.exportJson())] },
    ],
  ]);
  const server = await startSyntheticStreamsServer(streams);
  t.after(() => server.close());

  let releaseFirstGrant;
  let grantCalls = 0;
  const slowGrant = async () => {
    grantCalls += 1;
    if (grantCalls === 1) {
      await new Promise((resolve) => {
        releaseFirstGrant = resolve;
      });
    }
    return { token: 'tok', gatewayBaseUrl: server.baseUrl, expiresIn: 3600 };
  };

  // Start two concurrent cached reads; abort caller 1 before grant finishes.
  const c1 = new AbortController();
  const c2 = new AbortController();
  const p1 = mod.openSettings('w-abort:wf:workspace', slowGrant, c1.signal, {
    cached: true,
  });
  const p2 = mod.openSettings('w-abort:wf:workspace', slowGrant, c2.signal, {
    cached: true,
  });
  c1.abort(new Error('caller1_aborted'));
  await assert.rejects(p1, /caller1_aborted/);
  releaseFirstGrant();
  const r2 = await p2;
  assert.equal(r2.flock.get(['k']), 'v1');
  assert.equal(
    server.requests.filter(
      (r) => r.streamId === 'w-abort:wf:workspace' && r.kind === 'bootstrap',
    ).length,
    1,
  );

  // Now simulate 429 on catchUp: cached replica must be preserved and ZERO extra /bootstrap issued.
  server.requests.length = 0;
  streams.get('w-abort:wf:workspace').rateLimit = true;
  streams.get('w-abort:wf:workspace').retryAfterSeconds = 60;
  await assert.rejects(
    mod.openSettings(
      'w-abort:wf:workspace',
      slowGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    ),
    /rate_limited/,
  );
  assert.deepEqual(
    server.requests.filter((r) => r.kind === 'bootstrap'),
    [],
  );

  // Once 429 clears, the preserved cached replica catches up incrementally with 0 /bootstrap.
  streams.get('w-abort:wf:workspace').rateLimit = false;
  server.requests.length = 0;
  const r3 = await mod.openSettings(
    'w-abort:wf:workspace',
    slowGrant,
    AbortSignal.timeout(5_000),
    { cached: true },
  );
  assert.equal(r3.flock.get(['k']), 'v1');
  assert.deepEqual(
    server.requests.filter((r) => r.kind === 'bootstrap'),
    [],
  );
});

test(
  'LoroRepo session survives in-place recovery sync without disconnecting and unloads cleanly across reopen',
  { timeout: 30_000 },
  async (t) => {
    const prevIdb = globalThis.indexedDB;
    const prevRange = globalThis.IDBKeyRange;
    const idb = new IDBFactory();
    globalThis.indexedDB = idb;
    globalThis.IDBKeyRange = IDBKeyRange;
    t.after(() => {
      mod?.stopSessions();
      mod?.setSessionWorkspaceRepo(undefined);
      globalThis.indexedDB = prevIdb;
      globalThis.IDBKeyRange = prevRange;
    });

    const mod = await loadWorkspaceRepoModules();

    const doc = new LoroDoc();
    const turn1 = doc.getList('history').pushContainer(new LoroMap());
    turn1.set('id', 'u-1');
    turn1.set('role', 'user');
    turn1.set('userId', 'u1');
    turn1.set('status', 'handled');
    turn1.set('content', 'hello');
    doc.commit();

    const streams = new Map([
      ['w1:s:s1', { frames: [encodeFrame(doc.export({ mode: 'update' }))] }],
    ]);
    const server = await startSyntheticStreamsServer(streams);
    t.after(() => server.close());

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: server.baseUrl,
      expiresIn: 3600,
    });
    const repo = await mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant,
      webSocketEnabled: false,
      storageSuffix: `session-lifecycle-${crypto.randomUUID()}`,
    });
    t.after(() => repo.destroy());

    // 1. Direct LoroRepo syncDoc in-place keeps live room joined & receives next update.
    const joined = await repo.joinSessionDoc('s1');
    const statuses = [];
    const unsubStatus = joined.subscription.onStatusChange((s) =>
      statuses.push(s),
    );
    const caughtUp = await joined.subscription.waitFor({
      phase: 'caught-up',
      timeoutMs: 10_000,
    });
    assert.equal(caughtUp.status, 'complete');

    const v1 = doc.version();
    const turn2 = doc.getList('history').pushContainer(new LoroMap());
    turn2.set('id', 'a-1');
    turn2.set('role', 'assistant');
    turn2.set('content', 'reply');
    doc.commit();
    streams
      .get('w1:s:s1')
      .frames.push(encodeFrame(doc.export({ mode: 'update', from: v1 })));

    const syncRes = await repo.transport.syncDoc('session-s1', joined.doc);
    assert.equal(syncRes.ok, true);
    assert.equal(
      statuses.includes('disconnected'),
      false,
      `In-place syncDoc must not disconnect live subscription: ${JSON.stringify(statuses)}`,
    );
    assert.deepEqual(
      joined.doc
        .getList('history')
        .toJSON()
        .map((e) => e.id),
      ['u-1', 'a-1'],
    );
    unsubStatus();
    joined.subscription.unsubscribe();
    await repo.unloadSessionDoc('s1');

    // 2. openSession -> closeSession (unloads via repo.unloadDoc, no UAF) -> reopen with 0 /bootstrap.
    server.requests.length = 0;
    mod.setSessionWorkspaceRepo(() => repo);
    const events = [];
    await mod.openSession(
      's1',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const deadline = Date.now() + 5_000;
    while (
      Date.now() < deadline &&
      !events.some((e) => e.type === 'session' && e.synced === true)
    ) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.ok(
      events.some((e) => e.type === 'session' && e.synced === true),
      'Expected session to reach live via LoroRepo',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
      'Expected 0 /bootstrap after warm unload + reopen',
    );

    // 3. actOnPendingInput (recoverLoroInput) syncs in-place without triggering /bootstrap or breaking session.
    const rec = await mod.actOnPendingInput('s1', 'u-1', 'retry', () => ({
      userId: 'u1',
      machineId: 'm1',
      latestUserMsgId: 'u-1',
      dispatchesInput: true,
    }));
    assert.equal(rec.state, 'settled');
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );

    // 4. Close (unloads doc) and immediately reopen cleanly (no UAF, 0 /bootstrap).
    mod.closeSession();
    events.length = 0;
    await mod.openSession(
      's1',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const deadline2 = Date.now() + 5_000;
    while (
      Date.now() < deadline2 &&
      !events.some((e) => e.type === 'session' && e.synced === true)
    ) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.ok(
      events.some((e) => e.type === 'session' && e.synced === true),
      'Expected reopened session to reach live without UAF',
    );
    assert.deepEqual(
      server.requests.filter((r) => r.kind === 'bootstrap'),
      [],
    );
  },
);

test('openWorkspaceRepo throws WorkspaceRepoStorageError when IndexedDB open hangs past timeout', async (t) => {
  const prevIdb = globalThis.indexedDB;
  const prevRange = globalThis.IDBKeyRange;
  globalThis.indexedDB = {
    open() {
      return {};
    },
  };
  globalThis.IDBKeyRange = IDBKeyRange;
  t.after(() => {
    globalThis.indexedDB = prevIdb;
    globalThis.IDBKeyRange = prevRange;
  });

  const mod = await loadWorkspaceRepoModules();
  await assert.rejects(
    mod.openWorkspaceRepo({
      accountId: 'u1',
      workspaceId: 'w1',
      getGrant: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'http://127.0.0.1:1',
        expiresIn: 3600,
      }),
      webSocketEnabled: false,
      openTimeoutMs: 40,
      storageSuffix: `hung-${crypto.randomUUID()}`,
    }),
    (error) => mod.isWorkspaceRepoStorageError(error),
  );
});

test('ResilientRemoteCursorStore recovers primary persistence after transient failures and cooldown', async () => {
  const mod = await loadWorkspaceRepoModules();
  let wedged = true;
  const persisted = new Map();
  const store = mod.createResilientRemoteCursorStore({
    dbName: 'recover-test',
    timeoutMs: 25,
    cooldownMs: 40,
    maxConsecutiveFailures: 2,
    locks: undefined,
    createPrimaryStore: () => ({
      load: async (url) => {
        if (wedged) return new Promise(() => {});
        return persisted.get(url) ?? null;
      },
      save: async (cursor) => {
        if (wedged) return new Promise(() => {});
        persisted.set(cursor.streamUrl, cursor);
      },
      delete: async (url) => {
        if (wedged) return new Promise(() => {});
        persisted.delete(url);
      },
    }),
  });
  const url = 'https://example.invalid/ds/lody/w1:s:s-recover';
  const c1 = {
    streamUrl: url,
    nextOffset: padOffset(10),
    serverLowerBoundVersion: {},
  };
  const c2 = {
    streamUrl: url,
    nextOffset: padOffset(20),
    serverLowerBoundVersion: {},
  };

  // Two consecutive timeouts fail open to memory and enter cooldown.
  assert.equal(await store.load(url), null);
  await store.save(c1);
  assert.equal(persisted.size, 0);
  // During cooldown, fallback still serves c1 immediately without hanging.
  assert.deepEqual(await store.load(url), c1);

  // Fault clears + cooldown expires -> next save persists to primary again.
  wedged = false;
  await new Promise((r) => setTimeout(r, 55));
  await store.save(c2);
  assert.deepEqual(persisted.get(url), c2);
  assert.deepEqual(await store.load(url), c2);
});

test(
  'same-tick close + reopen on LoroRepo does not unload successor doc, and terminal room error auto-recovers',
  { timeout: 15_000 },
  async (t) => {
    const mod = await loadWorkspaceRepoModules();
    t.after(() => {
      mod.stopSessions();
      mod.setSessionWorkspaceRepo(undefined);
    });

    const doc = new LoroDoc();
    const u1 = doc.getList('history').pushContainer(new LoroMap());
    u1.set('id', 'u-1');
    u1.set('role', 'user');
    u1.set('content', 'hi');
    doc.commit();

    let joinCount = 0;
    let unloadCount = 0;
    let statusCb;
    let unsubCount = 0;

    const fakeRepo = {
      accountId: 'u1',
      workspaceId: 'w1',
      gatewayBaseUrl: 'http://127.0.0.1:1',
      destroyed: () => false,
      async joinSessionDoc() {
        joinCount += 1;
        return {
          doc,
          subscription: {
            onStatusChange(cb) {
              statusCb = cb;
              cb('joined');
              return () => {
                if (statusCb === cb) statusCb = undefined;
              };
            },
            async waitFor() {
              return { status: 'complete' };
            },
            unsubscribe() {
              unsubCount += 1;
            },
          },
        };
      },
      async unloadSessionDoc() {
        unloadCount += 1;
      },
      async persistSessionDoc() {},
    };

    const getGrant = async () => ({
      token: 'tok-1',
      gatewayBaseUrl: 'http://127.0.0.1:1',
      expiresIn: 3600,
    });
    mod.setSessionWorkspaceRepo(() => fakeRepo);

    const events = [];
    await mod.openSession(
      's-reopen',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    const waitLive = async () => {
      const deadline = Date.now() + 6_000;
      while (
        Date.now() < deadline &&
        !events.some((e) => e.type === 'session' && e.synced === true)
      ) {
        await new Promise((r) => setTimeout(r, 15));
      }
      assert.ok(events.some((e) => e.type === 'session' && e.synced === true));
    };
    await waitLive();
    assert.equal(joinCount, 1);

    // 1. Same-tick close + reopen: delayed cleanup from old SessionState must
    // NOT call unloadSessionDoc while successor owns the same repo/session.
    events.length = 0;
    mod.closeSession();
    await mod.openSession(
      's-reopen',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(
      unloadCount,
      0,
      'Old SessionState cleanup must not unload a reopened successor on the same repo',
    );
    assert.equal(joinCount, 2);

    // 2a. Transient 'error' that self-heals to 'joined' within the grace window
    // (e.g. StreamsCrdt enterPersistenceDegraded) must NOT tear down the live room.
    events.length = 0;
    const prevUnsubsBeforeTransient = unsubCount;
    statusCb?.('error');
    await new Promise((r) => setTimeout(r, 50));
    statusCb?.('joined');
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(
      joinCount,
      2,
      'Transient error recovering to joined must not tear down and rejoin the live room',
    );
    assert.equal(
      unsubCount,
      prevUnsubsBeforeTransient,
      'Transient error recovering to joined must keep the existing subscription',
    );

    // 2b. Sustained terminal 'error' after initial sync triggers automatic teardown + rejoin
    // once the transient error grace window expires.
    events.length = 0;
    const prevUnsubs = unsubCount;
    statusCb?.('error');
    const rejoinDeadline = Date.now() + 6_000;
    while (Date.now() < rejoinDeadline && joinCount < 3) {
      await new Promise((r) => setTimeout(r, 25));
    }
    await waitLive();
    assert.ok(
      joinCount >= 3,
      `Expected automatic rejoin after terminal room error, joinCount=${joinCount}`,
    );
    assert.ok(
      unsubCount > prevUnsubs,
      'Expected old subscription to be unsubscribed',
    );

    // 3. Hanging unload on old repo instance must NOT block reopen on a new repo instance.
    let resolveHungUnload;
    const hungRepo = {
      ...fakeRepo,
      unloadSessionDoc() {
        return new Promise((resolve) => {
          resolveHungUnload = resolve;
        });
      },
    };
    mod.stopSessions();
    mod.setSessionWorkspaceRepo(() => hungRepo);
    events.length = 0;
    await mod.openSession(
      's-isolated',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    mod.closeSession();
    await new Promise((r) => setTimeout(r, 20));

    // Switch to a fresh repo instance for the same workspace/session id.
    const freshRepo = { ...fakeRepo };
    mod.setSessionWorkspaceRepo(() => freshRepo);
    events.length = 0;
    await mod.openSession(
      's-isolated',
      'w1',
      getGrant,
      (ev) => events.push(ev),
      async () => {},
    );
    await waitLive();
    resolveHungUnload?.();
  },
);
