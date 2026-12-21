import assert from 'node:assert/strict';
import { test } from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';

const bundleOptions = {
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/settings.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'streams',
      setup(b) {
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'mock',
          namespace: 'test',
        }));
        b.onLoad({ filter: /.*/, namespace: 'test' }, () => ({
          contents: `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export class StreamsClient { constructor(args) { return new globalThis.__settingsClient(args); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
};
const bundle = await build(bundleOptions);
const {
  settingsRows,
  editSetting,
  remoteSettings,
  openSettings,
  forgetSettings,
} = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);

const providerBundle = await build({
  ...bundleOptions,
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/provider-settings.ts',
      import.meta.url,
    ).pathname,
  ],
});
const { providerRows, agentProviders } = await import(
  `data:text/javascript;base64,${Buffer.from(providerBundle.outputFiles[0].text).toString('base64')}`
);

const detailBundle = await build({
  ...bundleOptions,
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/provider-detail.ts',
      import.meta.url,
    ).pathname,
  ],
});
const { providerDetail, providerRevision, capabilityProjection } = await import(
  `data:text/javascript;base64,${Buffer.from(detailBundle.outputFiles[0].text).toString('base64')}`
);
const detailRequest = {
  workspaceId: 'w1',
  userId: 'owner',
  machineId: 'm1',
  id: '10000000-0000-4000-8000-000000000001',
};

test('machine rename respects field metadata, excludes removed machines, and keeps ownership', () => {
  const flock = new Flock('machine-settings');
  flock.set(['e', 'machine-m1'], true);
  flock.set(['m', 'machine-m1'], { name: 'Old', ownerUserId: 'owner' });
  flock.set(['m', 'machine-m1', 'name'], 'Current');
  flock.set(['e', 'machine-m2'], false);
  flock.set(['m', 'machine-m2'], { name: 'Removed' });
  const [item] = settingsRows('machine', flock);
  assert.equal(item.name, 'Current');
  assert.equal(settingsRows('machine', flock).length, 1);
  editSetting(flock, { kind: 'machine', edit: { item, name: ' Renamed ' } });
  assert.equal(flock.get(['m', 'machine-m1', 'name']), 'Renamed');
  assert.equal(flock.get(['m', 'machine-m1']).ownerUserId, 'owner');
  assert.throws(
    () =>
      editSetting(flock, { kind: 'machine', edit: { item, name: 'Again' } }),
    /setting_conflict/,
  );
});

test('agent rows are listed without environment values and never edited in the shared document', () => {
  const flock = new Flock('agent-settings');
  const key = ['agentConfig', 'a1'];
  const row = {
    id: 'a1',
    machineId: 'm1',
    name: 'Codex',
    prompt: 'Old',
    env: { SECRET: 'fixture-only' },
  };
  flock.set(key, row);
  const [item] = settingsRows('agent', flock, 'm1');
  assert.equal(item.env, undefined);
  assert.equal(settingsRows('agent', flock, 'another-machine').length, 0);
  assert.throws(
    () =>
      editSetting(flock, {
        kind: 'agent',
        edit: { item, name: 'My Codex', prompt: 'New instructions' },
      }),
    /agent_config_via_machine/,
  );
  assert.deepEqual(flock.get(key), row);
});

test('remote save reaches the correct stream using framed updates; failures are not reported as success', async () => {
  const remote = new Flock('server');
  remote.set(['e', 'machine-one'], true);
  remote.set(['m', 'machine-one'], { name: 'Old', ownerUserId: 'owner' });
  let fail = false,
    writes = 0;
  const urls = [];
  globalThis.__settingsClient = class {
    constructor({ url }) {
      urls.push(decodeURIComponent(url));
    }
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          snapshot: { body: remote.exportFile() },
          updates: [],
          nextOffset: '1',
          upToDate: true,
        },
      };
    }
    async append({ part }) {
      writes++;
      if (fail) return { ok: false, result: { code: 'network' } };
      assert.equal(
        new DataView(part.body.buffer, part.body.byteOffset).getUint32(0),
        part.body.length - 4,
      );
      remote.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      return { ok: true, result: {} };
    }
  };
  const grant = async () => ({
    token: 'fixture',
    gatewayBaseUrl: 'https://example.com',
  });
  const request = { workspaceId: 'w1', kind: 'machine' };
  const [item] = await remoteSettings(
    request,
    'owner',
    grant,
    AbortSignal.timeout(5000),
  );
  await remoteSettings(
    { ...request, edit: { item, name: 'Docs' } },
    'owner',
    grant,
    AbortSignal.timeout(5000),
  );
  assert.equal(remote.get(['m', 'machine-one', 'name']), 'Docs');
  assert.ok(urls.every((url) => url === 'https://example.com/ds/lody/w1:meta'));
  fail = true;
  const [latest] = settingsRows('machine', remote);
  await assert.rejects(
    remoteSettings(
      {
        ...request,
        edit: { item: latest, name: 'Failed' },
      },
      'owner',
      grant,
      AbortSignal.timeout(5000),
    ),
    /setting_write_unknown/,
  );
  assert.equal(remote.get(['m', 'machine-one', 'name']), 'Docs');
  assert.equal(writes, 2, 'a failed write must not be replayed');
});

test('remote machine writes require the authenticated machine owner and agent edits are refused', async () => {
  const meta = new Flock('ownership');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], { name: 'Shared Mac', ownerUserId: 'owner' });
  let writes = 0;
  globalThis.__settingsClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          snapshot: { body: meta.exportFile() },
          updates: [],
          nextOffset: '1',
          upToDate: true,
        },
      };
    }
    async append() {
      writes++;
      return { ok: true, result: {} };
    }
  };
  const grant = async () => ({
    token: 'fixture',
    gatewayBaseUrl: 'https://example.com',
  });
  const request = { workspaceId: 'w1', kind: 'machine' };
  const [item] = await remoteSettings(
    request,
    'other-member',
    grant,
    AbortSignal.timeout(5000),
  );
  assert.equal(item.readOnly, true);
  await assert.rejects(
    remoteSettings(
      { ...request, edit: { item, name: 'Not mine' } },
      'other-member',
      grant,
      AbortSignal.timeout(5000),
    ),
    /setting_read_only/,
  );
  await assert.rejects(
    remoteSettings(
      {
        workspaceId: 'w1',
        kind: 'agent',
        edit: {
          item: { kind: 'agent', id: 'a1', machineId: 'm1' },
          name: 'Not mine',
          prompt: 'changed',
        },
      },
      'other-member',
      grant,
      AbortSignal.timeout(5000),
    ),
    /setting_read_only|agent_config_via_machine/,
  );
  assert.equal(writes, 0);
  const [owned] = await remoteSettings(
    request,
    'owner',
    grant,
    AbortSignal.timeout(5000),
  );
  assert.equal(owned.readOnly, false);
  await remoteSettings(
    { ...request, edit: { item: owned, name: 'Mine' } },
    'owner',
    grant,
    AbortSignal.timeout(5000),
  );
  assert.equal(writes, 1);
});

/**
 * The machine's side of `machine/agent-config`, as specified: revisions, idempotent operations,
 * keys kept by `null`, and a display copy it republishes into the shared document.
 */
function fakeMachine(machineId, display) {
  const configs = new Map();
  const setups = new Map();
  const pending = new Map();
  const answered = new Map();
  const ops = [];
  let revision = 0;
  const publish = () => {
    for (const row of display.scan())
      if (['agentConfig', 'providerSetup'].includes(row.key[0]))
        display.delete(row.key);
    const shown = (c) => ({
      id: c.id,
      machineId,
      name: c.name,
      prompt: c.prompt ?? '',
      cliType: c.cliType,
      agentType: c.agentType,
      env: {},
    });
    for (const { config } of configs.values())
      display.set(['agentConfig', config.id], shown(config));
    for (const { config } of pending.values())
      display.set(['agentConfig', config.id], {
        ...shown(config),
        needsReview: true,
      });
    for (const [id, item] of setups)
      display.set(['providerSetup', id], {
        v: 1,
        id,
        machineId,
        config: shown(item.config),
        status: item.status,
        attempt: item.attempt,
        createdAt: 1,
        updatedAt: 1,
        ...(item.failureCode ? { failureCode: item.failureCode } : {}),
      });
    display.commit();
  };
  const viewOf = ({ config, revision: current }) => {
    const { env, ...rest } = config;
    return {
      ...structuredClone(rest),
      revision: current,
      env: Object.fromEntries(
        Object.entries(env).map(([name, value]) => [
          name,
          /_BASE_URL$/.test(name) && /^https:\/\/[^@?]*$/.test(value)
            ? { set: true, value }
            : { set: true },
        ]),
      ),
    };
  };
  const conflict = { ok: false, code: 'conflict', error: 'changed elsewhere' };
  const apply = (op) => {
    if (op.action === 'list')
      return {
        ok: true,
        configs: [...configs.values()].map(viewOf),
        pendingReview: [...pending.values()].map(viewOf),
      };
    if (op.action === 'review') {
      const found = pending.get(op.id);
      if (found?.revision !== op.expectedRevision) return conflict;
      pending.delete(op.id);
      if (op.decision === 'keep') configs.set(op.id, found);
      return { ok: true };
    }
    if (op.action === 'save') {
      const current = configs.get(op.config.id);
      if (
        op.expectedRevision === null
          ? !!current
          : current?.revision !== op.expectedRevision
      )
        return conflict;
      const env = {};
      for (const [name, value] of Object.entries(op.config.env)) {
        const next = value ?? current?.config.env[name];
        if (next === undefined)
          return { ok: false, code: 'invalid', error: 'unset key' };
        env[name] = next;
      }
      const config = { ...structuredClone(op.config), env };
      revision += 1;
      if (op.setup)
        setups.set(config.id, { config, status: 'queued', attempt: 1 });
      else configs.set(config.id, { config, revision });
      return { ok: true, id: config.id, revision };
    }
    if (op.action === 'delete') {
      if (configs.get(op.id)?.revision !== op.expectedRevision) return conflict;
      configs.delete(op.id);
      return { ok: true };
    }
    if (op.action === 'setup-retry') {
      const setup = setups.get(op.id);
      if (!setup) return { ok: false, code: 'not-found', error: 'gone' };
      Object.assign(setup, { status: 'queued', attempt: setup.attempt + 1 });
      delete setup.failureCode;
      return { ok: true };
    }
    if (op.action === 'setup-cancel') {
      setups.delete(op.id);
      return { ok: true };
    }
    return { ok: false, code: 'invalid', error: 'unknown' };
  };
  return {
    ops,
    configs,
    setups,
    pending,
    republish: publish,
    failSetup(id) {
      Object.assign(setups.get(id), {
        status: 'failed',
        failureCode: 'verification-failed',
      });
      publish();
    },
    /** Another device changes the Agent; its revision moves on. */
    change(id, patch) {
      const current = configs.get(id);
      revision += 1;
      configs.set(id, { config: { ...current.config, ...patch }, revision });
      publish();
    },
    async send(op) {
      ops.push(structuredClone(op));
      if (op.operationId && answered.has(op.operationId))
        return answered.get(op.operationId);
      const outcome = apply(op);
      if (op.operationId) answered.set(op.operationId, outcome);
      publish();
      return outcome;
    },
  };
}

const providerId = '10000000-0000-4000-8000-000000000001';
const providerFields = {
  name: 'My Codex',
  prompt: 'Instructions',
  cliType: 'builtin',
  agentType: 'codex',
  command: '',
  args: [],
};
const providerScope = { workspaceId: 'w1', userId: 'owner' };
const providerSave = {
  ...providerScope,
  action: 'save',
  machineId: 'm1',
  id: providerId,
  base: null,
  fields: providerFields,
};

function providerFixture() {
  const meta = new Flock('provider-meta');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], {
    name: 'Laptop',
    os: 'darwin',
    ownerUserId: 'owner',
    protocolCapabilities: { providerSetup: 1, machineAgentConfig: 1 },
  });
  const machine = new Flock('provider-machine');
  const store = fakeMachine('m1', machine);
  const others = new Map();
  const writes = [];
  let replyOverrides = {};
  let rpcResult;
  globalThis.__settingsClient = class {
    constructor({ url }) {
      this.stream = decodeURIComponent(url).split('/ds/lody/')[1];
    }
    async bootstrap() {
      const flock =
        this.stream === 'w1:meta' ? meta : (others.get(this.stream) ?? machine);
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          snapshot: { body: flock.exportFile() },
          updates: [],
          nextOffset: '1',
          upToDate: true,
        },
      };
    }
    async create() {
      return { ok: true, result: {} };
    }
    async append({ part }) {
      if (this.stream.includes(':rpc:req:')) {
        const request = JSON.parse(part.body);
        assert.equal(request.method, 'machine/acp-capabilities-refresh');
        assert.deepEqual(request.params, { configId: providerId, force: true });
        rpcResult = {
          id: request.id,
          result: {
            machineId: 'm1',
            configId: providerId,
            cliType: 'builtin',
            agentType: 'codex',
            success: false,
            authRequired: true,
            error: 'synthetic-private-provider-output',
            ...replyOverrides,
          },
        };
        return { ok: true, result: {} };
      }
      writes.push(this.stream);
      machine.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      return { ok: true, result: {} };
    }
    async readOnce() {
      return {
        ok: true,
        result: {
          nextOffset: '1',
          payload: {
            body: new TextEncoder().encode(JSON.stringify(rpcResult)),
          },
        },
      };
    }
  };
  const grant = async () => ({
    token: 'fixture',
    gatewayBaseUrl: 'https://example.com',
  });
  const run = (request) =>
    agentProviders(
      request,
      grant,
      new AbortController().signal,
      { state: 'live', onlineMachineIds: ['m1'] },
      () => {},
      undefined,
      store.send,
    );
  const readDetail = () =>
    providerDetail(
      detailRequest,
      grant,
      new AbortController().signal,
      () => {},
      store.send,
    );
  return {
    meta,
    machine,
    store,
    readDetail,
    others,
    writes,
    run,
    overrideReply: (value) => {
      replyOverrides = value;
    },
  };
}

const seed = (store, extra = {}) =>
  store.configs.set(providerId, {
    revision: 7,
    config: {
      id: providerId,
      machineId: 'm1',
      ...providerFields,
      env: { API_KEY: 'synthetic-private-key' },
      ...extra,
    },
  });
const leaks = (value) =>
  [
    'synthetic-private-key',
    'synthetic-hidden-value',
    'tp-synthetic-private-key',
  ].some((secret) => JSON.stringify(value).includes(secret));
const firstProvider = async (run) =>
  (await run({ ...providerScope, action: 'list' })).providers[0];

test('adding an Agent goes through the machine request and never writes the shared document', async () => {
  const { store, run, writes } = providerFixture();
  const result = await run(providerSave);
  assert.deepEqual(
    store.ops.map((op) => [op.action, op.expectedRevision, op.setup]),
    [['save', null, true]],
  );
  assert.deepEqual(store.ops[0].config.env, {});
  assert.equal(result.setups[0].status, 'queued');
  assert.equal(result.providers.length, 0);
  // With its own runtime given, the Agent is taken at once without a setup.
  const otherId = '10000000-0000-4000-8000-000000000002';
  const direct = await run({
    ...providerSave,
    id: otherId,
    fields: {
      ...providerFields,
      runtimeOverrides: {
        action: 'merge',
        value: { codexPath: '/bin/codex' },
        remove: [],
      },
    },
  });
  assert.equal(store.ops[1].setup, undefined);
  assert.ok(direct.providers.some((item) => item.id === otherId));
  assert.deepEqual(writes, []);
});

test('who may change Agents, and why a change is refused, follow the machine rules', async () => {
  const { meta, store, run, writes } = providerFixture();
  await assert.rejects(
    run({ ...providerSave, userId: 'member' }),
    /setting_read_only/,
  );
  // A signed-in member may manage a cloud machine of the workspace.
  meta.set(['m', 'machine-m1', 'ownerUserId'], 'svc_ws_w1');
  await run({ ...providerSave, userId: 'member' });
  meta.set(['m', 'machine-m1', 'ownerUserId'], 'owner');
  // A machine that does not run the request yet is never written to.
  meta.set(['m', 'machine-m1', 'protocolCapabilities'], { providerSetup: 1 });
  const listed = await run({ ...providerScope, action: 'list' });
  assert.equal(listed.machines[0].agentBlock, 'outdated');
  await assert.rejects(
    run({ ...providerSave, id: '10000000-0000-4000-8000-000000000003' }),
    /machine_outdated/,
  );
  assert.equal(store.ops.length, 1);
  // Refreshing writes no configuration, so the owner of such a machine may still refresh.
  assert.equal(listed.machines[0].readOnly, false);
  assert.deepEqual(writes, []);
});

test('editing keeps stored keys, changes only what was named, and never shows a key', async () => {
  const { store, run, readDetail, writes } = providerFixture();
  seed(store, {
    description: 'Work',
    env: {
      API_KEY: 'synthetic-private-key',
      KEEP: 'synthetic-hidden-value',
      DELETE: 'old',
      ANTHROPIC_BASE_URL: 'https://api.example.com/path',
    },
    runtimeOverrides: { codexPath: '/bin/codex', futureLaunch: 'preserve' },
    titleGeneration: { configOptionValues: { model: 'small' } },
  });
  store.change(providerId, {});
  const detail = await readDetail();
  const revision = store.configs.get(providerId).revision;
  assert.equal(detail.revision, String(revision));
  assert.equal(leaks(detail), false);
  assert.deepEqual(
    detail.env.find((row) => row.key === 'API_KEY'),
    { key: 'API_KEY', hasValue: true },
  );
  assert.deepEqual(detail.endpoints, [
    { key: 'ANTHROPIC_BASE_URL', value: 'https://api.example.com/path' },
  ]);
  const base = await firstProvider(run);
  const saved = await run({
    ...providerSave,
    base,
    fields: {
      ...providerFields,
      detailRevision: detail.revision,
      envPatch: { DELETE: null, NEW: '', API_KEY: 'synthetic-replaced-key' },
      runtimeOverrides: {
        action: 'merge',
        value: { codexPath: '/new/codex' },
        remove: [],
      },
    },
  });
  const sent = store.ops.at(-1);
  assert.equal(sent.expectedRevision, revision);
  assert.equal(sent.config.env.KEEP, null);
  assert.equal(sent.config.env.DELETE, undefined);
  const stored = store.configs.get(providerId).config;
  assert.equal(stored.env.KEEP, 'synthetic-hidden-value');
  assert.equal(stored.env.DELETE, undefined);
  assert.equal(stored.env.NEW, '');
  assert.equal(stored.env.API_KEY, 'synthetic-replaced-key');
  assert.equal(stored.runtimeOverrides.futureLaunch, 'preserve');
  assert.deepEqual(stored.titleGeneration, {
    configOptionValues: { model: 'small' },
  });
  assert.equal(leaks(saved), false);
  assert.deepEqual(writes, []);
});

test('a conflict is shown and nothing is overwritten', async () => {
  const { store, run, readDetail, writes } = providerFixture();
  seed(store);
  store.change(providerId, {});
  const detail = await readDetail();
  const base = await firstProvider(run);
  // Another device changes the Agent after this one looked.
  store.change(providerId, { name: 'Renamed elsewhere' });
  const attempts = [
    { ...providerFields, name: 'Mine', detailRevision: detail.revision },
    { ...providerFields, name: 'Mine' },
  ];
  for (const fields of attempts)
    await assert.rejects(
      run({ ...providerSave, base, fields }),
      /provider_conflict/,
    );
  await assert.rejects(
    run({ ...providerScope, action: 'delete', base }),
    /provider_conflict/,
  );
  assert.equal(store.configs.get(providerId).config.name, 'Renamed elsewhere');
  assert.equal(store.ops.filter((op) => op.action === 'save').length, 0);
  assert.equal(store.ops.filter((op) => op.action === 'delete').length, 0);
  // The machine itself refuses an edit based on an outdated revision.
  const fresh = await firstProvider(run);
  const stale = await readDetail();
  store.change(providerId, { prompt: 'again' });
  await assert.rejects(
    run({
      ...providerSave,
      base: { ...fresh, prompt: 'again' },
      fields: {
        ...providerFields,
        prompt: 'again',
        detailRevision: stale.revision,
      },
    }),
    /provider_conflict/,
  );
  assert.equal(store.configs.get(providerId).config.name, 'Renamed elsewhere');
  assert.deepEqual(writes, []);
});

test('an Agent waiting for review shows what it would run and is decided with its revision', async () => {
  const { store, run, writes } = providerFixture();
  store.pending.set(providerId, {
    revision: 3,
    config: {
      id: providerId,
      machineId: 'm1',
      ...providerFields,
      cliType: 'custom',
      agentType: `custom-${providerId}`,
      customAcp: { command: '/bin/agent', args: ['--acp'] },
      env: {
        API_KEY: 'synthetic-private-key',
        ANTHROPIC_BASE_URL: 'https://api.example.com',
      },
    },
  });
  store.republish();
  const listed = await run({ ...providerScope, action: 'list' });
  assert.equal(listed.providers[0].needsReview, true);
  const read = await run({
    ...providerScope,
    action: 'reviewRead',
    machineId: 'm1',
    id: providerId,
  });
  assert.equal(read.review.command, '/bin/agent --acp');
  assert.equal(read.review.revision, 3);
  assert.deepEqual(
    read.review.env.map((item) => [item.name, item.value]),
    [
      ['API_KEY', undefined],
      ['ANTHROPIC_BASE_URL', 'https://api.example.com'],
    ],
  );
  assert.equal(leaks(read), false);
  const stale = {
    ...providerScope,
    action: 'review',
    machineId: 'm1',
    id: providerId,
    decision: 'keep',
  };
  await assert.rejects(run({ ...stale, revision: 2 }), /provider_conflict/);
  assert.equal(store.pending.size, 1);
  const kept = await run({ ...stale, revision: 3 });
  assert.equal(
    kept.providers.find((item) => item.id === providerId).needsReview,
    undefined,
  );
  assert.equal(store.configs.has(providerId), true);
  assert.deepEqual(writes, []);
  store.pending.set(providerId, {
    revision: 5,
    config: store.configs.get(providerId).config,
  });
  store.configs.delete(providerId);
  const removed = await run({ ...stale, decision: 'remove', revision: 5 });
  assert.equal(removed.providers.length, 0);
  assert.equal(store.configs.size + store.pending.size, 0);
});

test('removing an Agent and managing its setup use the machine request only', async () => {
  const { store, run, writes } = providerFixture();
  seed(store);
  store.change(providerId, {});
  const revision = store.configs.get(providerId).revision;
  const removed = await run({
    ...providerScope,
    action: 'delete',
    base: await firstProvider(run),
  });
  assert.equal(removed.providers.length, 0);
  assert.deepEqual(
    store.ops
      .filter((op) => op.action === 'delete')
      .map((op) => op.expectedRevision),
    [revision],
  );
  assert.equal(store.configs.size, 0);
  const created = await run(providerSave);
  await assert.rejects(
    run({ ...providerScope, action: 'retrySetup', setup: created.setups[0] }),
    /provider_conflict/,
  );
  store.failSetup(providerId);
  const failed = (await run({ ...providerScope, action: 'list' })).setups[0];
  const retried = await run({
    ...providerScope,
    action: 'retrySetup',
    setup: failed,
  });
  assert.deepEqual(
    [retried.setups[0].status, retried.setups[0].attempt],
    ['queued', 2],
  );
  const cancelled = await run({
    ...providerScope,
    action: 'deleteSetup',
    setup: retried.setups[0],
  });
  assert.equal(cancelled.setups.length, 0);
  assert.equal(store.setups.size, 0);
  assert.ok(store.ops.some((op) => op.action === 'setup-retry'));
  assert.ok(store.ops.some((op) => op.action === 'setup-cancel'));
  assert.deepEqual(writes, []);
});

test('presets, Codex profiles and custom launch commands reach the machine as one request', async () => {
  const { meta, store, run } = providerFixture();
  const listed = await run({ ...providerScope, action: 'list' });
  const preset = listed.presets.find(
    (item) => item.id === 'mimo-over-claude-code',
  );
  const created = await run({
    ...providerSave,
    fields: {
      ...providerFields,
      agentType: 'claude',
      presetId: preset.id,
      presetModeId: 'token-plan',
      presetEndpoint: 'https://token-plan-sgp.xiaomimimo.com/anthropic',
      envPatch: { ANTHROPIC_AUTH_TOKEN: 'tp-synthetic-private-key' },
    },
  });
  const config = store.setups.get(providerId).config;
  assert.equal(
    config.env.ANTHROPIC_BASE_URL,
    'https://token-plan-sgp.xiaomimimo.com/anthropic',
  );
  assert.equal(config.brandId, 'mimo');
  assert.equal(leaks(created), false);
  const codexAuth = {
    mode: 'api-key',
    profileId: '20000000-0000-4000-8000-000000000001',
    baseUrl: 'https://codex.example.com/v1',
  };
  const codexId = '10000000-0000-4000-8000-000000000004';
  await assert.rejects(
    run({
      ...providerSave,
      id: codexId,
      fields: { ...providerFields, codexAuth },
    }),
    /codex_profiles_unsupported/,
  );
  meta.set(['m', 'machine-m1', 'protocolCapabilities'], {
    providerSetup: 1,
    machineAgentConfig: 1,
    codexAuthProfiles: 1,
  });
  await run({
    ...providerSave,
    id: codexId,
    fields: { ...providerFields, codexAuth },
  });
  const customId = '10000000-0000-4000-8000-000000000005';
  const custom = {
    ...providerFields,
    cliType: 'custom',
    agentType: 'custom',
    command: '/usr/local/bin/agent',
    args: ['--acp'],
  };
  await run({ ...providerSave, id: customId, fields: custom });
  const stored = store.setups.get(customId) ?? store.configs.get(customId);
  assert.equal(stored.config.agentType, `custom-${customId}`);
  assert.equal(stored.config.customAcp.command, '/usr/local/bin/agent');
  // The machine does not publish a launch command: leaving it blank keeps the stored one.
  store.configs.set(customId, { revision: 9, config: stored.config });
  store.setups.delete(customId);
  store.change(customId, {});
  const base = (await run({ ...providerScope, action: 'list' })).providers.find(
    (item) => item.id === customId,
  );
  await run({
    ...providerSave,
    id: customId,
    base,
    fields: {
      ...custom,
      agentType: base.agentType,
      command: '',
      args: [],
      name: 'Renamed',
    },
  });
  assert.equal(
    store.configs.get(customId).config.customAcp.command,
    '/usr/local/bin/agent',
  );
  assert.equal(store.configs.get(customId).config.name, 'Renamed');
});

test('Claude, Grok and MiniMax isolated accounts follow the desktop account modes', async () => {
  const { meta, machine, store, run, readDetail } = providerFixture();
  const accountProfile = {
    mode: 'oauth',
    profileId: '20000000-0000-4000-8000-000000000002',
  };
  const claude = {
    ...providerFields,
    name: 'Work Claude',
    agentType: 'claude',
  };
  await assert.rejects(
    run({ ...providerSave, fields: { ...claude, accountProfile } }),
    /agent_profiles_unsupported/,
  );
  meta.set(['m', 'machine-m1', 'protocolCapabilities'], {
    providerSetup: 1,
    machineAgentConfig: 1,
    agentAccountProfiles: 1,
  });
  const listed = await run({ ...providerScope, action: 'list' });
  assert.equal(listed.machines[0].supportsAgentProfiles, true);
  for (const agentType of ['antigravity', 'minimax'])
    assert.ok(
      listed.catalog.some(
        (item) => item.cliType === 'builtin' && item.agentType === agentType,
      ),
    );
  // An isolated account cannot carry the agent's own login keys.
  await assert.rejects(
    run({
      ...providerSave,
      fields: {
        ...claude,
        accountProfile,
        envPatch: { ANTHROPIC_API_KEY: 'synthetic-private-key' },
      },
    }),
    /invalid_account_profile/,
  );
  // Only Claude, Grok and MiniMax built-ins have isolated accounts.
  await assert.rejects(
    run({ ...providerSave, fields: { ...providerFields, accountProfile } }),
    /invalid_account_profile/,
  );
  await run({
    ...providerSave,
    fields: { ...claude, accountProfile, profileSharedAssets: true },
  });
  const sent = store.ops.at(-1).config;
  assert.deepEqual(sent.accountProfile, accountProfile);
  assert.equal(sent.profileSharedAssets, true);
  // Shared assets only mean something with an isolated account.
  await run({
    ...providerSave,
    id: '10000000-0000-4000-8000-000000000006',
    fields: { ...claude, profileSharedAssets: true },
  });
  assert.equal(store.ops.at(-1).config.profileSharedAssets, undefined);

  // The machine publishes the account; rows and the detail show it without the launch guard.
  store.setups.clear();
  seed(store, {
    ...claude,
    env: { MINIMAX_CODE_PATH: '\0lody-account-profile-v1' },
    runtimeOverrides: { claudeCodeExecutable: '\0lody-account-profile-v1' },
    accountProfile,
    profileSharedAssets: true,
  });
  store.change(providerId, {});
  machine.set(['agentConfig', providerId], {
    ...machine.get(['agentConfig', providerId]),
    accountProfile,
    profileSharedAssets: true,
  });
  const row = (await run({ ...providerScope, action: 'list' })).providers.find(
    (item) => item.id === providerId,
  );
  assert.equal(row.account, 'isolated-shared');
  const detail = await readDetail();
  assert.deepEqual(detail.accountProfile, accountProfile);
  assert.equal(detail.profileSharedAssets, true);
  assert.equal(detail.supportsAgentProfiles, true);
  assert.deepEqual(detail.runtimeOverrides, {});
  assert.equal(
    detail.env.some((entry) => entry.key === 'MINIMAX_CODE_PATH'),
    false,
  );
  // The account is fixed once created; the shared-assets switch is not.
  await assert.rejects(
    run({
      ...providerSave,
      base: row,
      fields: {
        ...claude,
        detailRevision: detail.revision,
        accountProfile: {
          mode: 'oauth',
          profileId: '20000000-0000-4000-8000-000000000003',
        },
      },
    }),
    /provider_identity_immutable/,
  );
  await run({
    ...providerSave,
    base: row,
    fields: {
      ...claude,
      detailRevision: detail.revision,
      profileSharedAssets: false,
    },
  });
  assert.equal(
    store.configs.get(providerId).config.profileSharedAssets,
    undefined,
  );
  assert.deepEqual(
    store.configs.get(providerId).config.accountProfile,
    accountProfile,
  );
});

test('rows say when models were last read and whether quota can be refreshed, as desktop rows do', async () => {
  const { meta, machine, run } = providerFixture();
  machine.set(['agentConfig', providerId], {
    id: providerId,
    machineId: 'm1',
    ...providerFields,
    env: {},
  });
  machine.set(['acpCapability', providerId], {
    cliType: 'builtin',
    agentType: 'codex',
    modes: [],
    models: [{ id: 'gpt', name: 'GPT' }],
    fetchedAt: 1_700_000_000_000,
    rateLimits: { query: true },
  });
  let row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.capabilitiesReadAt, 1_700_000_000_000);
  // Without the machine's quota request the row offers no quota refresh.
  assert.equal(row.quotaRefreshable, undefined);
  meta.set(['m', 'machine-m1', 'protocolCapabilities'], {
    providerSetup: 1,
    machineAgentConfig: 1,
    providerRateLimitsRefresh: 1,
  });
  row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.quotaRefreshable, true);
  // A capability read for another agent is not this provider's.
  machine.set(['acpCapability', providerId], {
    cliType: 'builtin',
    agentType: 'claude',
    modes: [],
    models: [],
    fetchedAt: 5,
  });
  row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.capabilitiesReadAt, undefined);
  assert.equal(row.quotaRefreshable, undefined);
});

test('a cloud machine of this workspace is opened by any member, as desktop allows', async () => {
  const { meta, store, run } = providerFixture();
  seed(store);
  store.republish();
  const member = { ...detailRequest, userId: 'member' };
  const open = () =>
    providerDetail(
      member,
      async () => ({ token: 'fixture', gatewayBaseUrl: 'https://example.com' }),
      new AbortController().signal,
      () => {},
      store.send,
    );
  meta.set(['m', 'machine-m1', 'ownerUserId'], 'svc_ws_w1');
  let listed = await run({
    ...providerScope,
    userId: 'member',
    action: 'list',
  });
  assert.equal(listed.machines[0].agentBlock, undefined);
  assert.equal((await open()).id, providerId);
  // Another workspace's cloud machine is never this member's to manage.
  meta.set(['m', 'machine-m1', 'ownerUserId'], 'svc_ws_w2');
  listed = await run({ ...providerScope, userId: 'member', action: 'list' });
  assert.equal(listed.machines[0].agentBlock, 'not-owner');
  await assert.rejects(open(), /setting_read_only/);
  await assert.rejects(
    run({ ...providerSave, userId: 'member' }),
    /setting_read_only/,
  );
});

test('an Agent the machine cannot read now is not opened from the display row', async () => {
  const { store } = providerFixture();
  const accountProfile = {
    mode: 'oauth',
    profileId: '20000000-0000-4000-8000-000000000002',
  };
  seed(store, {
    agentType: 'claude',
    accountProfile,
    profileSharedAssets: true,
  });
  store.republish();
  const open = (send) =>
    providerDetail(
      detailRequest,
      async () => ({ token: 'fixture', gatewayBaseUrl: 'https://example.com' }),
      new AbortController().signal,
      () => {},
      send,
    );
  // The display row lacks the account; opening it would show the machine default account.
  await assert.rejects(
    open(async () => {
      throw new Error('machine_write_unknown');
    }),
    /provider_detail_unavailable/,
  );
  await assert.rejects(
    open(async () => ({ ok: false, code: 'busy', error: 'synthetic' })),
    /provider_detail_unavailable/,
  );
  // Trying again once the machine answers opens the full Agent.
  const detail = await open(store.send);
  assert.deepEqual(detail.accountProfile, accountProfile);
});

test('model options keep their category, so an empty model list is judged as desktop does', () => {
  const projected = capabilityProjection({
    configOptions: [
      {
        id: 'engine',
        name: 'Engine',
        type: 'select',
        category: 'model',
        options: [],
      },
      {
        id: 'model_style',
        name: 'Style',
        type: 'select',
        category: 'mode',
        options: [{ value: 'a', name: 'A' }],
      },
    ],
  });
  assert.deepEqual(
    projected.options.map((option) => [option.id, option.category]),
    [
      ['engine', 'model'],
      ['model_style', 'mode'],
    ],
  );
});

test('rows tell when the machine last read a usable model list, as desktop toasts do', async () => {
  const { machine, run } = providerFixture();
  machine.set(['agentConfig', providerId], {
    id: providerId,
    machineId: 'm1',
    ...providerFields,
    env: {},
  });
  machine.set(['acpCapability', providerId], {
    cliType: 'builtin',
    agentType: 'codex',
    modes: [],
    models: [{ id: 'gpt', name: 'GPT' }],
    fetchedAt: 1_700_000_000_000,
  });
  let row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.modelListReadAt, 1_700_000_000_000);
  // A read that produced an empty model selector is not a usable list.
  machine.set(['acpCapability', providerId], {
    cliType: 'builtin',
    agentType: 'codex',
    modes: [],
    models: [],
    configOptions: [
      { id: 'engine', type: 'select', category: 'model', options: [] },
    ],
    fetchedAt: 1_700_000_000_000,
  });
  row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.capabilitiesReadAt, 1_700_000_000_000);
  assert.equal(row.modelListReadAt, undefined);
  // Models offered only through a model selector still count.
  machine.set(['acpCapability', providerId], {
    cliType: 'builtin',
    agentType: 'codex',
    modes: [],
    models: [],
    configOptions: [
      {
        id: 'engine',
        type: 'select',
        category: 'model',
        options: [{ value: 'a', name: 'A' }],
      },
    ],
    fetchedAt: 1_700_000_000_000,
  });
  row = (await run({ ...providerScope, action: 'list' })).providers[0];
  assert.equal(row.modelListReadAt, 1_700_000_000_000);
});

test('machines are listed online first, then by name, as on desktop', async () => {
  const { meta, run } = providerFixture();
  for (const [id, name, owner] of [
    ['m2', 'Alpha', 'teammate'],
    ['m3', 'Zulu', 'owner'],
  ]) {
    meta.set(['e', `machine-${id}`], true);
    meta.set(['m', `machine-${id}`], {
      name,
      os: 'linux',
      ownerUserId: owner,
      protocolCapabilities: { providerSetup: 1, machineAgentConfig: 1 },
    });
  }
  const listed = await agentProviders(
    { ...providerScope, action: 'list' },
    async () => ({ token: 'fixture', gatewayBaseUrl: 'https://example.com' }),
    new AbortController().signal,
    { state: 'live', onlineMachineIds: ['m1', 'm2'] },
    () => {},
    { meta, machines: new Map() },
  );
  assert.deepEqual(
    listed.machines.map((item) => item.name),
    ['Alpha', 'Laptop', 'Zulu'],
  );
  void run;
});

test('provider refresh uses the persisted target and returns only the safe auth-required state', async () => {
  const { machine, run } = providerFixture();
  machine.set(['agentConfig', providerId], {
    id: providerId,
    machineId: 'm1',
    ...providerFields,
    env: {},
  });
  const base = providerRows(machine, 'm1', false).providers[0];
  const refreshed = await run({ ...providerScope, action: 'refresh', base });
  assert.equal(refreshed.authRequired, true);
  assert.equal(
    JSON.stringify(refreshed).includes('synthetic-private-provider-output'),
    false,
  );
  await assert.rejects(
    run({
      ...providerScope,
      action: 'refresh',
      base: { ...base, agentType: 'claude' },
    }),
    /provider_conflict/,
  );
});

test('provider refresh rejects a result for another provider even when success is true', async () => {
  const { machine, run, overrideReply } = providerFixture();
  machine.set(['agentConfig', providerId], {
    id: providerId,
    machineId: 'm1',
    ...providerFields,
    env: {},
  });
  const base = providerRows(machine, 'm1', false).providers[0];
  overrideReply({ success: true, configId: 'another-provider' });
  await assert.rejects(
    run({ ...providerScope, action: 'refresh', base }),
    /provider_refresh_failed/,
  );
});

test('cached settings select a compact newer snapshot without replaying the backlog', async () => {
  forgetSettings();
  const remote = new Flock('cached-settings');
  remote.set(['name'], 'Before', 1);
  const before = remote.exportFile();
  const offset = 9007199254740993000n;
  let fresh = false;
  globalThis.__settingsClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: String(offset),
          snapshot: { body: fresh ? remote.exportFile() : before },
          updates: [],
          nextOffset: String(offset),
          upToDate: true,
        },
      };
    }
    async head() {
      return {
        ok: true,
        result: {
          snapshotOffset: String(offset + 2n * 1024n * 1024n),
          nextOffset: String(offset + 2n * 1024n * 1024n),
        },
      };
    }
    async readOnce() {
      // A wrong incremental choice returns the old projection, not a bootstrap error.
      return {
        ok: true,
        result: {
          nextOffset: String(offset + 2n * 1024n * 1024n),
          upToDate: true,
        },
      };
    }
  };
  const grant = async () => ({
    token: 'fixture',
    gatewayBaseUrl: 'https://example.com',
  });
  const signal = new AbortController().signal;
  const first = await openSettings('adaptive-settings', grant, signal, {
    cached: true,
  });
  assert.equal(first.flock.get(['name']), 'Before');
  remote.set(['name'], 'After', 2);
  fresh = true;
  const next = await openSettings('adaptive-settings', grant, signal, {
    cached: true,
  });
  assert.equal(next.flock.get(['name']), 'After');
});

test('cached settings retain cheap incremental updates and reset each completed read budget', async () => {
  forgetSettings();
  const remote = new Flock('incremental-settings');
  remote.set(['name'], 'Before', 1);
  const snapshot = remote.exportFile();
  let payload;
  globalThis.__settingsClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          snapshot: { body: snapshot },
          updates: [],
          nextOffset: '1',
          upToDate: true,
        },
      };
    }
    async head() {
      return {
        ok: true,
        result: { snapshotOffset: '1', nextOffset: '99999999' },
      };
    }
    async readOnce() {
      return {
        ok: true,
        result: { payload: { body: payload }, nextOffset: '2', upToDate: true },
      };
    }
  };
  const grant = async () => ({
    token: 'fixture',
    gatewayBaseUrl: 'https://example.com',
  });
  const signal = new AbortController().signal;
  await openSettings('incremental-settings', grant, signal, { cached: true });
  for (let i = 0; i < 9; i++) {
    const version = remote.version();
    const name = `Update ${i}`;
    remote.set(['name'], name, i + 2);
    remote.set(['padding'], String(i).repeat(1024 * 1024), i + 2);
    const json = new TextEncoder().encode(
      JSON.stringify(remote.exportJson(version)),
    );
    payload = new Uint8Array(json.length + 4);
    new DataView(payload.buffer).setUint32(0, json.length, false);
    payload.set(json, 4);
    const next = await openSettings('incremental-settings', grant, signal, {
      cached: true,
    });
    assert.equal(next.flock.get(['name']), name);
    assert.equal(next.flock.get(['padding']).length, 1024 * 1024);
  }
});
