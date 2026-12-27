import test from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { fileURLToPath } from 'node:url';
import { Flock } from '@loro-dev/flock-wasm/base64';

const bundle = await build({
  stdin: {
    contents: `export { registerProjects } from './packages/cloud-runtime/src/runtime/handlers/projects.ts';
    export { registerSessions } from './packages/cloud-runtime/src/runtime/handlers/sessions.ts';
    export { MachineRows } from './packages/cloud-runtime/src/runtime/machine-rows.ts';
    export { projectRows } from './packages/cloud-runtime/src/protocol/catalog.ts';
    export { creationOptions } from './packages/cloud-runtime/src/runtime/create-session.ts';`,
    resolveDir: process.cwd(),
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'synthetic-transport',
      setup(b) {
        b.onResolve({ filter: /^@loro-dev\/streams-client$/ }, () => ({
          path: 'client',
          namespace: 'fixture',
        }));
        b.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({
          resolveDir: process.cwd(),
          contents: `export * from ${JSON.stringify(fileURLToPath(import.meta.resolve('@loro-dev/streams-client')))}; export class StreamsClient { async create() { return { ok: true }; } }`,
        }));
      },
    },
  ],
});
const {
  registerProjects,
  registerSessions,
  creationOptions,
  MachineRows,
  projectRows,
} = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text + '\n//# sourceURL=creation-availability-bundle.mjs').toString('base64')}`
);
function fixture() {
  const meta = new Flock('meta'),
    machine = new Flock('machine');
  meta.set(['e', 'machine-online'], true);
  meta.set(['e', 'machine-broken'], true);
  machine.set(['agentConfig', 'coder'], {
    id: 'coder',
    machineId: 'online',
    name: 'Coder',
    cliType: 'builtin',
    agentType: 'codex',
  });
  const state = {
    catalogs: new Map(),
    workspace: 'w',
    userId: 'u',
    metaReplica: { flock: meta },
    machineReplicas: new Map([['online', machine]]),
    unhealthy: new Set(['broken']),
    presence: { state: 'live', onlineMachineIds: ['online'] },
  };
  return { meta, machine, state };
}
test('creation lists a healthy online machine while another machine cannot sync', async () => {
  const { state } = fixture(),
    handlers = new Map();
  registerProjects({
    state,
    channel: { handle: (name, fn) => handlers.set(name, fn) },
    getGrant: () => assert.fail('listing must not request a grant'),
    publish() {},
  });
  assert.deepEqual(
    (await handlers.get('creationOptions')({ workspaceId: 'w' })).agents.map(
      (a) => a.id,
    ),
    ['coder'],
  );
  state.unhealthy.add('online');
  assert.deepEqual(
    (await handlers.get('creationOptions')({ workspaceId: 'w' })).agents,
    [],
  );
  state.metaReplica = undefined;
  await assert.rejects(
    () => handlers.get('creationOptions')({ workspaceId: 'w' }),
    /metadata_not_ready/,
  );
});
test('creation waits for active error-free meta and online machine bootstraps without stalling on offline machines', async () => {
  const { meta, machine, state } = fixture(),
    handlers = new Map();
  state.catchingUp = new Map();
  state.metaReplica = undefined;
  state.machineReplicas.clear();
  let finishMeta;
  let finishOnline;
  state.catchingUp.set(
    'meta',
    new Promise((resolve) => {
      finishMeta = () => {
        state.metaReplica = { flock: meta };
        state.catchingUp.delete('meta');
        resolve();
      };
    }),
  );
  state.catchingUp.set(
    'online',
    new Promise((resolve) => {
      finishOnline = () => {
        state.machineReplicas.set('online', machine);
        state.catchingUp.delete('online');
        resolve();
      };
    }),
  );
  // An offline machine still catching up must not delay an online-only creation read.
  state.catchingUp.set('offline-slow', new Promise(() => {}));
  registerProjects({
    state,
    channel: { handle: (name, fn) => handlers.set(name, fn) },
    getGrant: () => assert.fail('listing must not request a grant'),
    publish() {},
  });
  const pending = handlers.get('creationOptions')({ workspaceId: 'w' });
  await Promise.resolve();
  finishMeta();
  await Promise.resolve();
  finishOnline();
  const result = await pending;
  assert.deepEqual(
    result.agents.map((a) => a.id),
    ['coder'],
  );
});
test('schedule targets keep an offline computer that new chats cannot use', async () => {
  const { state } = fixture(),
    handlers = new Map();
  registerProjects({
    state,
    channel: { handle: (name, fn) => handlers.set(name, fn) },
    getGrant: () => assert.fail('listing must not request a grant'),
    publish() {},
  });
  const options = (args) =>
    handlers.get('creationOptions')({ workspaceId: 'w', ...args });
  for (const presence of [
    { state: 'live', onlineMachineIds: [] },
    { state: 'syncing', onlineMachineIds: [] },
  ]) {
    state.presence = presence;
    assert.deepEqual((await options({})).agents, []);
    const schedule = await options({ includeOffline: true });
    assert.deepEqual(
      schedule.agents.map((a) => [a.machineId, a.id]),
      [['online', 'coder']],
    );
    assert.equal(schedule.availability, undefined);
  }
  state.unhealthy.add('online');
  assert.deepEqual((await options({ includeOffline: true })).agents, []);
});
test('creation uses matching per-model declarations instead of the probed model snapshot', () => {
  const { meta, machine, state } = fixture();
  machine.set(['acpCapability', 'coder'], {
    cliType: 'builtin',
    agentType: 'codex',
    sourceVersion: 'v2',
    fetchedAt: 2,
    models: [
      { modelId: 'small', name: 'Small' },
      { modelId: 'large', name: 'Large' },
    ],
    configOptions: [
      {
        id: 'reasoning_effort',
        category: 'thought_level',
        name: 'Effort',
        type: 'select',
        options: [{ value: 'low', name: 'Low' }],
      },
    ],
  });
  machine.set(['acpModelCapability', 'coder'], {
    version: 1,
    sourceVersion: 'v2',
    models: {
      small: { effortValues: ['low'], fastMode: false },
      large: { effortValues: ['high', 'max'], fastMode: true },
    },
  });
  const result = creationOptions(undefined, meta, state.machineReplicas)
    .capabilities[0];
  assert.deepEqual(result.reasoningEfforts.large, ['high', 'max']);
  assert.deepEqual(result.fastModes, { small: false, large: true });
  machine.set(['acpModelCapability', 'coder'], {
    version: 1,
    sourceVersion: 'old',
    models: { large: { effortValues: ['wrong'] } },
  });
  const stale = creationOptions(undefined, meta, state.machineReplicas)
    .capabilities[0];
  assert.equal(stale.reasoningEfforts.large, undefined);
  assert.equal(stale.fastModes, undefined);
});

test('creation follows each model’s recorded options from a refresh that read every model', () => {
  const { meta, machine, state } = fixture();
  const effort = (values) => ({
    id: 'thought_level',
    category: 'thought_level',
    name: 'Thinking',
    type: 'select',
    currentValue: values[0],
    options: values.map((value) => ({ value, name: value })),
  });
  const fast = {
    id: 'fast',
    name: 'Fast',
    type: 'boolean',
    currentValue: false,
    options: [],
  };
  machine.set(['agentConfig', 'dim'], {
    id: 'dim',
    name: 'Dimcode',
    machineId: 'online',
    cliType: 'builtin',
    agentType: 'dimcode',
    sessionDefaults: {
      modelId: 'flash',
      configOptionValues: {
        thought_level: 'low',
        api_key: 'secret-never-project',
      },
      modelConfigOptionValues: {
        plain: { auth_token: 'secret-never-project' },
      },
    },
  });
  // Dimcode probed on mimo: its snapshot ladder alone would serve every model.
  machine.set(['acpCapability', 'dim'], {
    cliType: 'builtin',
    agentType: 'dimcode',
    sourceVersion: 'v1',
    fetchedAt: 2,
    models: [],
    configOptions: [
      {
        id: 'model',
        category: 'model',
        name: 'Model',
        type: 'select',
        currentValue: 'mimo',
        options: ['mimo', 'flash', 'qwen', 'plain'].map((value) => ({
          value,
          name: value,
        })),
      },
      effort(['auto', 'none']),
    ],
  });
  machine.set(['acpModelConfigOptionsShape', 'dim', 's1'], {
    version: 1,
    configOptions: [effort(['auto', 'low', 'max']), fast],
  });
  machine.set(['acpModelConfigOptionsShape', 'dim', 's2'], {
    version: 1,
    configOptions: [],
  });
  machine.set(['acpModelConfigOptions', 'dim', 'flash'], {
    version: 1,
    sourceVersion: 'v0',
    shape: 's1',
  });
  machine.set(['acpModelConfigOptions', 'dim', 'plain'], {
    version: 1,
    sourceVersion: 'v1',
    shape: 's2',
  });
  // A pointer whose shape has not synced yet stays unknown.
  machine.set(['acpModelConfigOptions', 'dim', 'qwen'], {
    version: 1,
    sourceVersion: 'v1',
    shape: 'missing',
  });

  const result = creationOptions(undefined, meta, state.machineReplicas)
    .capabilities[0];
  assert.deepEqual(result.reasoningEfforts.flash, ['auto', 'low', 'max']);
  assert.deepEqual(result.reasoningEfforts.plain, []);
  assert.equal(result.reasoningEfforts.qwen, undefined);
  assert.deepEqual(result.fastModes, { flash: true, plain: false });
  assert.deepEqual(result.sessionDefaults, {
    modelId: 'flash',
    configOptionValues: { thought_level: 'low' },
  });
  assert.equal(
    result.modelConfigOptions?.flash?.find((o) => o.id === 'thought_level')
      ?.currentValue,
    'auto',
  );
  assert.equal(JSON.stringify(result).includes('secret-never-project'), false);
  // Fast exists only on a recorded model, so the control is offered and
  // hidden per model through fastModes.
  assert.ok(result.configOptions.some((option) => option.id === 'fast'));

  // A declaration still decides over a recorded list.
  machine.set(['acpModelCapability', 'dim'], {
    version: 1,
    sourceVersion: 'v1',
    models: { flash: { effortValues: ['high'], fastMode: false } },
  });
  const declared = creationOptions(undefined, meta, state.machineReplicas)
    .capabilities[0];
  assert.deepEqual(declared.reasoningEfforts.flash, ['high']);
  assert.equal(declared.fastModes.flash, false);
});

test('creating on a healthy machine is not rejected by an unrelated sync failure', async () => {
  const { state, meta } = fixture(),
    handlers = new Map();
  state.metaReplica.client = { append: async () => ({ ok: true }) };
  registerSessions(
    {
      state,
      getGrant: async () => ({
        token: 'fixture',
        gatewayBaseUrl: 'https://example.invalid',
      }),
      channel: { handle: (name, fn) => handlers.set(name, fn) },
      publish() {},
    },
    () => {},
  );
  const args = {
    workspaceId: 'w',
    sessionId: crypto.randomUUID(),
    machineId: 'online',
    agentConfigId: 'coder',
    userId: 'u',
    title: 'Test',
    billingEntitlement: null,
  };
  assert.equal((await handlers.get('createSession')(args)).state, 'created');
  assert.equal(
    meta.get(['m', `session-${args.sessionId}`]).agentConfigId,
    'coder',
  );
  state.unhealthy.add('online');
  assert.equal(
    (
      await handlers.get('createSession')({
        ...args,
        sessionId: crypto.randomUUID(),
      })
    ).state,
    'rejected',
  );
});

// The daemon merges repo metadata with machine rows; a provider may live in either.
test('creation merges live metadata agents with authoritative machine configs', () => {
  const { meta, machine, state } = fixture();
  const put = (id, fields, alive = true) => {
    meta.set(['e', `agent-${id}`], alive);
    meta.set(['m', `agent-${id}`], {
      id,
      machineId: 'online',
      name: id,
      cliType: 'builtin',
      agentType: 'codex',
      env: { SECRET: 'never-project' },
      ...fields,
    });
  };
  put('legacy', {});
  meta.set(['m', 'agent-legacy', 'name'], 'Codex');
  put('coder', { name: 'Old Coder' });
  put('removed', {}, false);
  put('foreign', { machineId: 'unreadable' });
  put('mismatch', { id: 'different' });
  const options = creationOptions(undefined, meta, state.machineReplicas);
  assert.deepEqual(
    options.agents
      .map(({ id, name }) => ({ id, name }))
      .sort((a, b) => a.id.localeCompare(b.id)),
    [
      { id: 'coder', name: 'Coder' },
      { id: 'legacy', name: 'Codex' },
    ],
  );
  assert.equal(JSON.stringify(options).includes('never-project'), false);
  meta.set(['e', 'agent-legacy'], false);
  assert.deepEqual(
    creationOptions(undefined, meta, state.machineReplicas).agents.map(
      (a) => a.id,
    ),
    ['coder'],
  );
});

test('createSession waits for active meta and target machine catch-ups and classifies transient readiness rejections', async () => {
  const { state, meta, machine } = fixture();
  const handlers = new Map();
  state.catchingUp = new Map();
  state.metaReplica = undefined;
  state.machineReplicas.clear();
  state.unhealthy.add('meta');
  state.unhealthy.add('online');
  let finishMeta;
  let finishOnline;
  state.catchingUp.set(
    'meta',
    new Promise((resolve) => {
      finishMeta = () => {
        state.metaReplica = {
          flock: meta,
          client: { append: async () => ({ ok: true }) },
        };
        state.unhealthy.delete('meta');
        state.catchingUp.delete('meta');
        resolve();
      };
    }),
  );
  state.catchingUp.set(
    'online',
    new Promise((resolve) => {
      finishOnline = () => {
        state.machineReplicas.set('online', machine);
        state.unhealthy.delete('online');
        state.catchingUp.delete('online');
        resolve();
      };
    }),
  );
  registerSessions(
    {
      state,
      getGrant: async () => ({
        token: 'fixture',
        gatewayBaseUrl: 'https://example.invalid',
      }),
      channel: { handle: (name, fn) => handlers.set(name, fn) },
      publish() {},
    },
    () => {},
  );
  const args = {
    workspaceId: 'w',
    sessionId: crypto.randomUUID(),
    machineId: 'online',
    agentConfigId: 'coder',
    userId: 'u',
    title: 'Shared task',
    billingEntitlement: null,
  };
  let settled = false;
  const pending = handlers
    .get('createSession')(args)
    .then((result) => {
      settled = true;
      return result;
    });
  await Promise.resolve();
  assert.equal(
    settled,
    false,
    'createSession must wait for active meta catch-up',
  );
  finishMeta();
  await Promise.resolve();
  assert.equal(
    settled,
    false,
    'createSession must wait for active target machine catch-up',
  );
  finishOnline();
  assert.equal((await pending).state, 'created');

  // Unsynced machine known in meta without an active catch-up returns machine_not_ready.
  state.machineReplicas.delete('online');
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
    }),
    { state: 'rejected', reason: 'machine_not_ready' },
  );

  // A removed/unknown computer returns a typed permanent machine_unavailable rejection.
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
      machineId: 'missing-machine',
    }),
    { state: 'rejected', reason: 'machine_unavailable' },
  );

  // A removed agent config on a synced machine returns agent_unavailable.
  state.machineReplicas.set('online', machine);
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
      agentConfigId: 'removed-agent',
    }),
    { state: 'rejected', reason: 'agent_unavailable' },
  );

  // A missing local project on a synced machine returns project_unavailable.
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
      projectId: 'online:local:deleted',
    }),
    { state: 'rejected', reason: 'project_unavailable' },
  );

  // A missing project group returns project_group_unavailable.
  state.workspaceReplica = { flock: new Flock('ws') };
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
      projectGroupId: 'missing-group',
    }),
    { state: 'rejected', reason: 'project_group_unavailable' },
  );
  delete state.workspaceReplica;

  // A GitHub project without a branch returns branch_required.
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
      projectId: 'github:Owner/Repo',
      branch: '',
    }),
    { state: 'rejected', reason: 'branch_required' },
  );

  // Unhealthy meta without an active catch-up returns metadata_not_ready.
  state.unhealthy.add('meta');
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      sessionId: crypto.randomUUID(),
    }),
    { state: 'rejected', reason: 'metadata_not_ready' },
  );
  state.unhealthy.delete('meta');

  // Workspace mismatch returns connection_switched.
  assert.deepEqual(
    await handlers.get('createSession')({
      ...args,
      workspaceId: 'other-workspace',
      sessionId: crypto.randomUUID(),
    }),
    { state: 'rejected', reason: 'connection_switched' },
  );
});

test('createTab waits for active meta and parent machine catch-ups before creating', async () => {
  const { state, meta, machine } = fixture();
  const handlers = new Map();
  const parentId = crypto.randomUUID();
  meta.set(['e', `session-${parentId}`], true);
  meta.set(['m', `session-${parentId}`], {
    id: parentId,
    machineId: 'online',
    agentConfigId: 'coder',
    cliType: 'builtin',
    agentType: 'codex',
    title: 'Parent',
    createdAt: new Date().toISOString(),
  });
  state.catchingUp = new Map();
  state.machineReplicas.clear();
  state.metaReplica.client = { append: async () => ({ ok: true }) };
  let finishOnline;
  state.catchingUp.set(
    'online',
    new Promise((resolve) => {
      finishOnline = () => {
        state.machineReplicas.set('online', machine);
        state.catchingUp.delete('online');
        resolve();
      };
    }),
  );
  registerSessions(
    {
      state,
      getGrant: async () => ({
        token: 'fixture',
        gatewayBaseUrl: 'https://example.invalid',
      }),
      channel: { handle: (name, fn) => handlers.set(name, fn) },
      publish() {},
    },
    () => {},
  );
  const pending = handlers.get('createTab')({
    workspaceId: 'w',
    sessionId: crypto.randomUUID(),
    parentSessionId: parentId,
    title: 'Tab 2',
    billingEntitlement: null,
  });
  await Promise.resolve();
  finishOnline();
  assert.equal((await pending).state, 'created');
});

test('live machine catalog and options share prefix reads without sharing caller policy or session IDs', (t) => {
  const { meta, machine, state } = fixture();
  machine.set(['localProject', 'p'], { name: 'App', rootPath: '/app' });
  const capability = {
    cliType: 'builtin',
    agentType: 'codex',
    fetchedAt: 1,
    configOptions: [
      { id: 'flag', name: 'Flag', type: 'boolean', currentValue: true },
    ],
  };
  machine.set(['acpCapability', 'coder'], capability);
  const scan = machine.scan.bind(machine);
  const reads = [];
  machine.scan = (options) => {
    assert.ok(options.prefix);
    reads.push(options.prefix.join('/'));
    return scan(options);
  };
  const cache = new MachineRows(machine, 'online');
  t.after(() => cache.dispose());
  const { catalog, providerRows } = cache.takeChanges();
  assert.ok(providerRows);
  const options = (...args) =>
    creationOptions(undefined, meta, state.machineReplicas, ...args);
  const first = options();
  assert.equal(first.capabilities[0].configOptions[0].id, 'flag');
  assert.equal(reads.length, new Set(reads).size);
  reads.length = 0;
  assert.notEqual(first.sessionId, options().sessionId);
  assert.deepEqual(
    options([], (key) => key === 'flag').capabilities[0].configOptions,
    [],
  );
  assert.equal(
    options([
      {
        machineId: 'online',
        configId: 'coder',
        value: { ...capability, fetchedAt: 2, configOptions: [] },
      },
    ]).capabilities[0].configOptions.length,
    0,
  );
  assert.equal(options().capabilities[0].configOptions.length, 1);
  machine.set(['cmd', 'other', 'p'], true);
  const command = cache.takeChanges();
  assert.equal(command.catalog, catalog);
  assert.equal(command.optionsChanged, false);
  assert.equal(
    creationOptions('online:local:p', meta, state.machineReplicas).project.name,
    'App',
  );
  machine.set(['agentConfig', 'coder'], {
    ...machine.get(['agentConfig', 'coder']),
    name: 'New',
  });
  assert.equal(options().agents[0].name, 'New');
  const changed = cache.takeChanges();
  assert.equal(changed.catalog.agentUsage.online.configs[0].name, 'New');
  assert.ok(changed.providerRows);
  machine.delete(['acpCapability', 'coder']);
  machine.set(['cmd', 'other', 'p'], false);
  assert.deepEqual(options().capabilities, []);
  const deleted = cache.takeChanges();
  assert.ok(deleted.providerRows);
  assert.ok(deleted.optionsChanged);
  assert.deepEqual(reads, []);
  machine.set(['rateLimit', 'codex', 'monthly'], { fiveHour: 5 });
  const usage = cache.takeChanges();
  assert.equal(usage.catalog.agentUsage.online.quotas.length, 1);
  assert.equal(usage.providerRows, undefined);
  assert.equal(usage.optionsChanged, false);
  assert.deepEqual(reads, ['rateLimit']);
  machine.set(['cmd', 'deleteLocalProject', 'p'], true);
  assert.throws(
    () => creationOptions('online:local:p', meta, state.machineReplicas),
    /project_unavailable/,
  );
  assert.deepEqual(cache.takeChanges().catalog.projects, []);
  machine.delete(['cmd', 'deleteLocalProject', 'p']);
  assert.equal(cache.takeChanges().catalog.projects[0].name, 'App');
  machine.set(['providerSetupCancellation', 'coder'], true);
  assert.ok(cache.takeChanges().providerRows);
});

test('machine projections follow imports, replacements, new keys and tombstones in Flock order', (t) => {
  const { meta, machine, state } = fixture();
  const remote = new Flock('remote');
  remote.merge(machine);
  const cache = new MachineRows(machine, 'online');
  t.after(() => cache.dispose());
  const options = () =>
    creationOptions(undefined, meta, state.machineReplicas).agents;
  const compare = () => {
    const { catalog, optionsChanged } = cache.takeChanges();
    assert.ok(optionsChanged);
    assert.deepEqual(
      catalog,
      projectRows(machine.scan({ includeRaw: false }), 'online'),
    );
    const fresh = new Flock('fresh');
    fresh.importFile(machine.exportFile());
    assert.deepEqual(
      options(),
      creationOptions(undefined, meta, new Map([['online', fresh]])).agents,
    );
  };
  compare();
  const coder = machine.get(['agentConfig', 'coder']);
  remote.set(['agentConfig', 'aaa'], { ...coder, id: 'aaa' });
  remote.set(['localProject', 'p'], { rootPath: '/p' });
  machine.merge(remote);
  compare();
  remote.delete(['agentConfig', 'coder']);
  remote.set(['localProject', 'p'], { rootPath: '/moved' });
  machine.importJson(remote.exportJson());
  compare();
  assert.deepEqual(
    options().map((a) => a.id),
    ['aaa'],
  );
  const next = new MachineRows(machine, 'online');
  t.after(() => next.dispose());
  cache.dispose();
  machine.set(['agentConfig', 'coder'], coder);
  assert.equal(options().length, 2);
  next.dispose();
  machine.delete(['agentConfig', 'aaa']);
  assert.deepEqual(
    options().map((a) => a.id),
    ['coder'],
  );
});

test('legacy capability keys preserve all builtin agent types', () => {
  const { meta, machine, state } = fixture();
  for (const id of ['grok', 'codex']) {
    machine.set(['acpCapability', 'builtin', id], {
      cliType: 'builtin',
      agentType: id,
      models: [{ modelId: id, name: id }],
      fetchedAt: 1,
    });
  }
  const result = creationOptions(undefined, meta, state.machineReplicas);
  assert.equal(result.capabilities.length, 2);
  for (const id of ['grok', 'codex']) {
    const capability = result.capabilities.find((c) => c.agentType === id);
    assert.equal(capability.agentConfigId, undefined);
    assert.equal(capability.models[0].id, id);
  }
});
