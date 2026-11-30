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
        export { openSettings, forgetSettings, setSettingsWorkspaceRepo } from './packages/cloud-runtime/src/runtime/settings.ts';
        export { sessionMcpSelection } from './packages/cloud-runtime/src/runtime/mcp.ts';
        export { resolveTurnRole, workspaceRoleMentions } from './packages/cloud-runtime/src/runtime/agent-roles.ts';
        export { readWorkspaceProjects } from './packages/cloud-runtime/src/runtime/project-groups.ts';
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

    if (chunks.length === 0 && (live === 'long-poll' || live === 'sse')) {
      if (live === 'sse') {
        res.writeHead(200, {
          'Content-Type': 'text/event-stream',
          'Stream-Next-Offset': tailOffset,
          'Stream-Up-To-Date': 'true',
        });
        res.write(': ok\n\n');
      }
      const timer = setTimeout(() => {
        pendingPolls.delete(cancel);
        if (!res.writableEnded) {
          if (live !== 'sse') {
            res.writeHead(204, {
              'Stream-Next-Offset': tailOffset,
              'Stream-Up-To-Date': 'true',
            });
          }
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

    // One-shot cached openSettings via LoroRepo also issues 0 /bootstrap calls.
    mod.setSettingsWorkspaceRepo(() => secondRepo);
    t.after(() => mod.setSettingsWorkspaceRepo(undefined));
    const settingsRead = await mod.openSettings(
      'w1:wf:workspace',
      getGrant,
      AbortSignal.timeout(5_000),
      { cached: true },
    );
    assert.equal(settingsRead.flock.get(['pinSection', 'sec2'])?.name, 'Later');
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
