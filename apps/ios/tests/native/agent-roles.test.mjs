import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { openTestSession } from '../helpers.mjs';

const bundle = await build({
  stdin: {
    contents: `export {roleSettings,roleSnapshot} from './packages/cloud-runtime/src/runtime/role-settings.ts';
export {roleMentions,workspaceRoleMentions} from './packages/cloud-runtime/src/runtime/agent-roles.ts';
export {expandMentions} from './packages/cloud-runtime/src/runtime/mention-expansion.ts';
export {registerMentions} from './packages/cloud-runtime/src/runtime/handlers/mentions.ts';
export {registerSettings} from './packages/cloud-runtime/src/runtime/handlers/settings.ts';`,
    resolveDir: process.cwd(),
  },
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
          contents: `export * from ${JSON.stringify(import.meta.resolve('@loro-dev/streams-client').replace(/^file:\/\//, ''))}; export class StreamsClient { constructor(args) { return new globalThis.__roleClient(args); } }`,
          resolveDir: '/',
        }));
      },
    },
  ],
});
const runtime = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);
const grant = async () => ({
  token: 'fixture',
  gatewayBaseUrl: 'https://example.invalid',
});
const fields = (name = 'Reviewer') => ({
  name,
  description: 'Find regressions',
  promptPrefix: 'Review carefully.',
  visibility: 'private',
});
const row = (id, patch = {}) => ({
  v: 1,
  id,
  ownerUserId: 'me',
  ...fields(id),
  machineId: 'm1',
  agentConfigId: 'a1',
  runConfig: { modelId: 'model', configOptionValues: { safe: 'yes' } },
  revision: 1,
  createdAt: 1,
  updatedAt: 1,
  ...patch,
});
function catalog(machineIds = ['m1', 'm2']) {
  const remote = new Flock(`role-${crypto.randomUUID()}`),
    meta = new Flock('meta');
  const machines = new Map(
    machineIds.map((machineId, i) => {
      const flock = new Flock(machineId);
      flock.set(['agentConfig', `a${i + 1}`], {
        id: `a${i + 1}`,
        machineId,
        name: 'Coder',
        cliType: 'builtin',
        agentType: 'codex',
        env: { TOKEN: 'fixture-secret' },
      });
      flock.commit();
      meta.set(['m', `machine-${machineId}`, 'name'], `Machine ${i + 1}`);
      return [machineId, flock];
    }),
  );
  meta.commit();
  let presence = { state: 'live', onlineMachineIds: ['m1', 'm2'] };
  let writes = 0,
    creates = 0,
    denied = false,
    lost = false,
    missing = false,
    bootstrapHook;
  globalThis.__roleClient = class {
    constructor({ url }) {
      assert.equal(
        decodeURIComponent(url),
        'https://example.invalid/ds/lody/w:wf:workspace',
      );
    }
    async bootstrap() {
      bootstrapHook?.();
      if (missing) return { ok: false, result: { code: 'not_found' } };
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
    async create() {
      creates++;
      missing = false;
      return { ok: true, result: {} };
    }
    async append({ part }) {
      writes++;
      if (denied) return { ok: false, result: { code: 'forbidden' } };
      assert.equal(
        new DataView(part.body.buffer, part.body.byteOffset).getUint32(0),
        part.body.length - 4,
      );
      remote.importJson(
        JSON.parse(new TextDecoder().decode(part.body.subarray(4))),
      );
      if (lost) throw new Error('lost ACK');
      return { ok: true, result: {} };
    }
  };
  const put = (id, patch = {}) => {
    remote.set(['agentRole', id], row(id, patch));
    remote.commit();
  };
  const call = (request, user = 'me', check = () => {}) =>
    runtime.roleSettings(
      { workspaceId: 'w', ...request },
      user,
      meta,
      machines,
      grant,
      AbortSignal.timeout(5000),
      check,
    );
  return {
    remote,
    meta,
    machines,
    put,
    call,
    list: (user) => call({ action: 'list' }, user),
    presence: (value) => (presence = value),
    writes: () => writes,
    creates: () => creates,
    deny: () => (denied = true),
    lose: () => (lost = true),
    missing: () => (missing = true),
    bootstrap: (fn) => (bootstrapHook = fn),
    save: (base, patch) =>
      call({
        action: 'save',
        id: base.id,
        base,
        fields: {
          name: base.name,
          description: base.description,
          promptPrefix: base.promptPrefix,
          visibility: base.visibility,
          ...patch,
        },
      }),
    mentions: () =>
      runtime.workspaceRoleMentions('w', 'me', machines, grant, () => presence),
  };
}
test('discovery filters private rows, keeps broken targets visible, and lists only safe pinned run config', async () => {
  const c = catalog();
  c.put('mine', {
    emoji: '🧪',
    runConfig: {
      modelId: 'model',
      configOptionValues: { safe: 'yes', api_key: 'fixture-secret' },
      memory: { providerId: 'p', memoryId: 'fixture-memory' },
    },
  });
  c.put('shared', { ownerUserId: 'other', visibility: 'workspace' });
  c.put('hidden', { ownerUserId: 'other' });
  c.put('broken', { agentConfigId: 'deleted' });
  c.put('future', { v: 3 });
  c.put('malformed-memory', {
    runConfig: {
      memory: { providerId: 'p', memoryId: 'm', secret: 'fixture-secret' },
    },
  });
  const snapshot = await c.list();
  assert.deepEqual(
    snapshot.roles.map((x) => x.id),
    ['broken', 'mine', 'shared'],
  );
  assert.equal(snapshot.roles[0].targets[0].state, 'agentUnavailable');
  assert.equal(snapshot.roles[0].targets[0].machineName, 'Machine 1');
  assert.equal(JSON.stringify(snapshot).includes('fixture-secret'), false);
  // The new-chat Role row seeds the composer from what a target pins (web), so the
  // safe pinned values are listed; secret-shaped keys and memory never leave the row.
  const mine = snapshot.roles.find((role) => role.id === 'mine');
  assert.deepEqual(mine.targets[0].runConfig, {
    modelId: 'model',
    configOptionValues: { safe: 'yes' },
  });
  assert.equal(mine.emoji, '🧪');
  assert.equal(snapshot.roles.find((role) => role.id === 'shared').emoji, '🪼');
  assert.equal(JSON.stringify(snapshot).includes('fixture-memory'), false);
  assert.deepEqual(
    (await c.mentions()).items.map((x) => x.path),
    ['mine', 'shared'],
  );
  assert.deepEqual(
    (await c.list('other')).roles.map((x) => x.id),
    ['hidden', 'shared'],
  );
});
test('a new private role uses a verified Agent and round-trips through the official framed Flock row', async () => {
  const c = catalog();
  c.missing();
  assert.equal((await c.list()).roles.length, 0);
  assert.equal(c.creates(), 0);
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'new',
      base: null,
      fields: fields(''),
      target: { machineId: 'm1', agentConfigId: 'a1' },
    }),
    /role_invalid/,
  );
  assert.equal(c.creates(), 0, 'Validation precedes stream creation');
  const result = await c.call({
    action: 'save',
    id: 'new',
    base: null,
    fields: fields(),
    target: { machineId: 'm2', agentConfigId: 'a2' },
  });
  assert.equal(c.creates(), 1);
  assert.equal(c.writes(), 1);
  assert.equal(result.roles[0].visibility, 'private');
  const saved = c.remote.get(['agentRole', 'new']);
  assert.equal(saved.v, 1);
  assert.equal(saved.ownerUserId, 'me');
  assert.equal(saved.machineId, 'm2');
  assert.deepEqual(saved.runConfig, {});
  assert.equal(saved.revision, 1);
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'new',
      base: null,
      fields: fields(),
      target: { machineId: 'm2', agentConfigId: 'a2' },
    }),
    /role_conflict/,
  );
  assert.equal(c.writes(), 1, 'An uncertain create ID is never replayed');
});
test('editing shared fields preserves v2 targets, memory, future fields and frozen run config; no-op keeps revision', async () => {
  const c = catalog();
  const targets = [
    {
      machineId: 'm1',
      agentConfigId: 'a1',
      alias: 'Studio-review',
      runConfig: { modelId: 'm', memory: { providerId: 'p', memoryId: 'mem' } },
    },
    {
      machineId: 'm2',
      agentConfigId: 'a2',
      runConfig: { modeId: 'plan', configOptionValues: { reasoning: 'high' } },
    },
  ];
  c.put('multi', {
    v: 2,
    targets,
    futureField: { keep: 'yes' },
    description: '  Old guidance  ',
    promptPrefix: '  Prefix  ',
  });
  const initial = (await c.list()).roles[0];
  // Swift JSONSerialization may reorder object keys while preserving the same value.
  const base = Object.fromEntries(Object.entries(initial).reverse());
  base.targets = base.targets.map((target) =>
    Object.fromEntries(Object.entries(target).reverse()),
  );
  await c.save(base, {});
  assert.equal(c.writes(), 0);
  await c.save(base, {
    name: 'Mobile',
    description: 'New guidance',
    visibility: 'workspace',
  });
  const saved = c.remote.get(['agentRole', 'multi']);
  assert.equal(saved.v, 2);
  assert.deepEqual(saved.targets, targets);
  assert.deepEqual(saved.futureField, { keep: 'yes' });
  assert.equal(saved.revision, 2);
  assert.equal(saved.createdAt, 1);
  const mentions = await c.mentions();
  assert.deepEqual(mentions.items.map((x) => x.path).sort(), [
    'multi@m1',
    'multi@m2',
  ]);
  assert.ok(mentions.items.every((x) => x.subtitle === 'New guidance'));
  console.log(
    JSON.stringify({
      observation: 'metadata-edit',
      storedVersion: saved.v,
      revision: saved.revision,
      targetsPreserved: true,
      mentions: mentions.items.map((x) => x.insertText),
    }),
  );
});
test('switching an inline target preserves memory on the same machine and only carries it across machines with a matching association', async () => {
  const c = catalog();
  const m1 = c.machines.get('m1');
  m1.set(['agentConfig', 'a1b'], {
    id: 'a1b',
    machineId: 'm1',
    name: 'Researcher',
    cliType: 'builtin',
    agentType: 'claude',
  });
  m1.commit();
  const memory = { providerId: 'p', memoryId: 'mem' };
  c.put('review', {
    alias: 'Studio-review',
    runConfig: { modelId: 'old', modeId: 'plan', memory },
  });

  // Same-machine switch clears model/mode and keeps the machine's memory binding.
  const [initial] = (await c.list()).roles;
  const sameMachineRequest = {
    action: 'save',
    id: initial.id,
    base: initial,
    fields: fields(initial.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm1', agentConfigId: 'a1b' },
    ],
  };
  await c.call(sameMachineRequest);
  const sameMachine = c.remote.get(['agentRole', initial.id]);
  assert.equal(sameMachine.v, 1);
  assert.equal(sameMachine.machineId, 'm1');
  assert.equal(sameMachine.agentConfigId, 'a1b');
  assert.equal(sameMachine.alias, 'Studio-review');
  assert.equal(sameMachine.revision, 2);
  assert.deepEqual(sameMachine.runConfig, { memory });
  await assert.rejects(c.call(sameMachineRequest), /role_conflict/);
  assert.equal(c.writes(), 1);

  // Moving to another machine without that memory association drops memory.
  const [afterSame] = (await c.list()).roles;
  await c.call({
    action: 'save',
    id: afterSame.id,
    base: afterSame,
    fields: fields(afterSame.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const movedWithoutMemory = c.remote.get(['agentRole', initial.id]);
  assert.equal(movedWithoutMemory.machineId, 'm2');
  assert.equal(movedWithoutMemory.agentConfigId, 'a2');
  assert.deepEqual(movedWithoutMemory.runConfig, {});

  // Moving to another machine that has the same memory association preserves it.
  const m2 = c.machines.get('m2');
  m2.set(['memory', 'p', 'mem'], {
    providerId: 'p',
    memoryId: 'mem',
    machineId: 'm2',
    name: 'Shared identity',
  });
  m2.commit();
  c.put('with-memory', {
    runConfig: { modelId: 'old', memory },
  });
  const withMemory = (await c.list()).roles.find(
    (role) => role.id === 'with-memory',
  );
  await c.call({
    action: 'save',
    id: withMemory.id,
    base: withMemory,
    fields: fields(withMemory.name),
    targetChanges: [
      { fromMachineId: 'm1', machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const movedWithMemory = c.remote.get(['agentRole', 'with-memory']);
  assert.equal(movedWithMemory.machineId, 'm2');
  assert.equal(movedWithMemory.agentConfigId, 'a2');
  assert.deepEqual(movedWithMemory.runConfig, { memory });
  const readback = (await c.list()).roles.find(
    (role) => role.id === 'with-memory',
  );
  assert.equal(readback.targets[0].agentConfigId, 'a2');
});

test('switches in v2 and legacy additional targets preserve the other binding', async () => {
  for (const v of [1, 2]) {
    const c = catalog();
    const first = {
      machineId: 'm1',
      agentConfigId: 'a1',
      runConfig: { modelId: 'keep' },
    };
    const second = {
      machineId: 'm2',
      agentConfigId: 'removed',
      runConfig: { modeId: 'old' },
      future: 'keep',
    };
    c.put(
      'multi',
      v === 1
        ? { ...first, additionalTargets: [second] }
        : { v, targets: [first, second] },
    );
    const [base] = (await c.list()).roles;
    const request = {
      action: 'save',
      id: base.id,
      base,
      fields: fields(base.name),
    };
    for (const [machineId, agentConfigId, error] of [
      ['m1', 'a1', /role_invalid/],
      ['m2', 'removed-again', /role_target_unavailable/],
    ]) {
      await assert.rejects(
        c.call({
          ...request,
          targetChanges: [{ fromMachineId: 'm2', machineId, agentConfigId }],
        }),
        error,
      );
    }
    assert.equal(c.writes(), 0);
    await c.call({
      ...request,
      targetChanges: [
        { fromMachineId: 'm2', machineId: 'm2', agentConfigId: 'a2' },
      ],
    });
    const saved = c.remote.get(['agentRole', base.id]);
    assert.equal(saved.v, v);
    const [storedFirst, storedSecond] =
      v === 1 ? [saved, ...saved.additionalTargets] : saved.targets;
    assert.deepEqual(storedFirst.runConfig, first.runConfig);
    assert.deepEqual(storedSecond, {
      ...second,
      agentConfigId: 'a2',
      runConfig: {},
    });
    assert.equal(c.writes(), 1);
  }
});

test('moving bindings prunes shadowed duplicate targets instead of exposing stale config', async () => {
  for (const v of [1, 2]) {
    const c = catalog(['m1', 'm2', 'm3']);
    const first = { machineId: 'm1', agentConfigId: 'a1' };
    const hidden = { ...first, alias: 'Old', runConfig: { modelId: 'old' } };
    const second = {
      machineId: 'm2',
      agentConfigId: 'a2',
      alias: 'Current',
      runConfig: { memory: { providerId: 'p', memoryId: 'mem' } },
    };
    c.put(
      'multi',
      v === 1
        ? { ...first, additionalTargets: [hidden, second] }
        : { v, targets: [first, hidden, second] },
    );
    const [base] = (await c.list()).roles;
    assert.equal(base.targets.length, 2);
    await c.call({
      action: 'save',
      id: base.id,
      base,
      fields: fields(base.name),
      targetChanges: [
        { fromMachineId: 'm1', machineId: 'm3', agentConfigId: 'a3' },
        { fromMachineId: 'm2', machineId: 'm1', agentConfigId: 'a1' },
      ],
    });
    assert.equal(c.writes(), 1);
    const saved = c.remote.get(['agentRole', base.id]);
    const storedTargets =
      v === 1 ? [saved, ...(saved.additionalTargets ?? [])] : saved.targets;
    assert.equal(storedTargets.length, 2);
    assert.equal(storedTargets[0].machineId, 'm3');
    assert.equal(storedTargets[0].agentConfigId, 'a3');
    assert.equal(storedTargets[1].machineId, 'm1');
    assert.equal(storedTargets[1].agentConfigId, 'a1');
    assert.equal(storedTargets[1].alias, 'Current');
    assert.deepEqual(storedTargets[1].runConfig, {});
  }
});

test('only the owner can mutate; private and forged bases do not bypass discovery or write grants', async () => {
  const c = catalog();
  c.put('shared', { visibility: 'workspace', ownerUserId: 'other' });
  c.put('private', { ownerUserId: 'other' });
  const shared = (await c.list()).roles[0];
  await assert.rejects(
    c.save({ ...shared, ownerUserId: 'me' }, { name: 'Takeover' }),
    /role_read_only/,
  );
  await assert.rejects(
    c.call({ action: 'delete', base: shared }),
    /role_read_only/,
  );
  await assert.rejects(
    c.call({
      action: 'delete',
      base: { ...shared, id: 'private', ownerUserId: 'me' },
    }),
    /role_read_only/,
  );
  assert.equal(c.writes(), 0);
  c.put('owned');
  const owned = (await c.list()).roles.find((x) => x.id === 'owned');
  c.deny();
  await assert.rejects(c.save(owned, { name: 'Denied' }), /role_forbidden/);
  assert.equal(c.remote.get(['agentRole', 'owned']).name, 'owned');
  c.bootstrap(() => {
    throw new Error('forbidden');
  });
  await assert.rejects(c.list(), /role_forbidden/);
});
test('name aliases, invalid bindings, stale save/delete and workspace changes are rejected before append', async () => {
  const c = catalog();
  c.put('one', { name: 'Code Reviewer' });
  c.put('two');
  let base = (await c.list()).roles.find((x) => x.id === 'two');
  await assert.rejects(
    c.save(base, { name: 'Code-Reviewer' }),
    /role_duplicate/,
  );
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'missing',
      base: null,
      fields: fields(),
      target: { machineId: 'm2', agentConfigId: 'a1' },
    }),
    /role_target_unavailable/,
  );
  c.put('two', { revision: 2, promptPrefix: 'Updated on desktop' });
  await assert.rejects(c.save(base, { name: 'Overwrite' }), /role_conflict/);
  await assert.rejects(c.call({ action: 'delete', base }), /role_conflict/);
  let switched = false;
  c.bootstrap(() => (switched = true));
  await assert.rejects(
    c.call({ action: 'list' }, 'me', () => {
      if (switched) throw new Error('workspace_changed');
    }),
    /workspace_changed/,
  );
  assert.equal(c.writes(), 0);
});
test('a lost delete ACK requires refresh and never replays a destructive write', async () => {
  const c = catalog();
  c.put('delete');
  const base = (await c.list()).roles[0];
  c.lose();
  await assert.rejects(
    c.call({ action: 'delete', base }),
    /role_write_unknown/,
  );
  assert.equal(c.writes(), 1);
  assert.equal((await c.list()).roles.length, 0);
  await assert.rejects(c.call({ action: 'delete', base }), /role_read_only/);
  assert.equal(c.writes(), 1);
  console.log(
    JSON.stringify({
      observation: 'lost-delete-ack',
      writes: c.writes(),
      readback: 'absent',
    }),
  );
});
test('fresh v2 role references reach durable history and queue with an explicit machine, never change the current turn Role', async () => {
  const c = catalog();
  c.put('multi', {
    v: 2,
    targets: [
      { machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  const base = (await c.list()).roles[0];
  await c.save(base, { name: 'Latest', promptPrefix: 'LATEST INSTRUCTIONS' });
  const calls = [];
  const f = await openTestSession({
    onRpc(request) {
      calls.push(request);
      return { result: { accepted: true } };
    },
  });
  const args = {
    sessionId: 's1',
    machineId: 'm1',
    userId: 'u1',
    cliType: 'builtin',
    agentType: 'codex',
    text: '@role:multi@m2 Review changes',
  };
  const expand = (text) => runtime.expandMentions(text, c.mentions);
  try {
    const result = await f.runtime.sendTurn(args, expand);
    assert.equal(result.state, 'accepted');
    const prompt = calls[0].params.inputConfig.prompt;
    assert.equal(
      prompt,
      '[Agent Role: Latest (agentRoleId: multi, agentRoleMachineId: m2)] Review changes',
    );
    assert.equal(
      prompt.includes('LATEST INSTRUCTIONS'),
      false,
      'Only IDs cross into the instruction; daemon resolves the catalog',
    );
    assert.equal(calls[0].params.inputConfig.agentRoleId, undefined);
    assert.equal(f.server.toJSON().history[0].inputConfig.prompt, prompt);
    const queued = await f.runtime.sendTurn({ ...args, queue: true }, expand);
    assert.equal(queued.state, 'queued');
    assert.equal(f.server.toJSON().mq[0].acpSessionConfig.prompt, prompt);
    const latest = (await c.list()).roles[0];
    await c.call({ action: 'delete', base: latest });
    const count = f.appends.length;
    const blocked = await f.runtime.sendTurn({ ...args, queue: true }, expand);
    assert.equal(blocked.state, 'not_sent');
    assert.equal(f.appends.length, count);
    assert.equal(calls.length, 1);
    console.log(
      JSON.stringify({
        observation: 'role-reference-delivery',
        persisted: f.server.toJSON().history[0].inputConfig.prompt,
        queued: f.server.toJSON().mq[0].acpSessionConfig.prompt,
        deletedReference: blocked.state,
      }),
    );
  } finally {
    f.runtime.closeSession();
  }
});

test('Role references are global across authorized machines and require current live presence', async () => {
  const c = catalog();
  c.put('multi', {
    v: 2,
    targets: [
      { machineId: 'm1', agentConfigId: 'a1' },
      { machineId: 'm2', agentConfigId: 'a2' },
    ],
  });
  c.presence({ state: 'live', onlineMachineIds: ['m2'] });
  assert.deepEqual(
    (await c.mentions()).items.map((item) => item.path),
    ['multi@m2'],
  );
  c.bootstrap(() => c.presence({ state: 'unknown', onlineMachineIds: [] }));
  const unavailable = await c.mentions();
  assert.equal(unavailable.incomplete, true);
  assert.deepEqual(unavailable.items, []);
  await assert.rejects(
    runtime.expandMentions('@role:multi@m2', c.mentions),
    /mention_expansion_failed/,
  );
  assert.equal(c.writes(), 0);
});

test('a Role on a healthy computer still expands while another catalog cannot sync', async () => {
  const c = catalog();
  c.put('reviewer');
  c.put('other', { machineId: 'm2', agentConfigId: 'a2' });
  const unhealthy = new Set(['m2']);
  const catalogFor = runtime.registerMentions({
    state: {
      workspace: 'w',
      userId: 'me',
      metaReplica: { flock: c.meta },
      catalogs: new Map(),
      machineReplicas: c.machines,
      unhealthy,
      presence: { state: 'live', onlineMachineIds: ['m1', 'm2'] },
    },
    channel: { handle() {} },
    getGrant: grant,
  });
  const partial = await catalogFor({
    category: 'role',
    workspaceId: 'w',
    userId: 'me',
  });
  assert.deepEqual(
    partial.items.map((item) => item.path),
    ['reviewer'],
  );
  assert.equal(partial.incomplete, true);
  const expand = () =>
    runtime.expandMentions('@role:reviewer', (category) =>
      catalogFor({ category, workspaceId: 'w', userId: 'me' }),
    );
  assert.equal(
    await expand(),
    '[Agent Role: reviewer (agentRoleId: reviewer)]',
  );
  unhealthy.add('m1');
  await assert.rejects(expand(), /mention_expansion_failed/);
  unhealthy.clear();
  unhealthy.add('meta');
  await assert.rejects(expand(), /mention_expansion_failed/);
});

test('agentRoles handler ignores unhealthy machine streams, reuses synced workspaceReplica, and updates it on writes', async () => {
  const c = catalog();
  c.put('reviewer');
  c.put('other-machine', { machineId: 'm2', agentConfigId: 'a2' });
  const workspaceFlock = new Flock('ws-synced');
  workspaceFlock.importFile(c.remote.exportFile());
  const unhealthy = new Set(['m2']);
  const handlers = new Map();
  let refreshed = 0;
  let bootstraps = 0;
  c.bootstrap(() => {
    bootstraps++;
  });
  const state = {
    workspace: 'w',
    userId: 'me',
    metaReplica: { flock: c.meta },
    workspaceReplica: { flock: workspaceFlock, synced: true, missing: false },
    catalogs: new Map(),
    machineReplicas: c.machines,
    unhealthy,
    presence: { state: 'live', onlineMachineIds: ['m1'] },
  };
  runtime.registerSettings({
    state,
    channel: {
      handle(name, fn) {
        handlers.set(name, fn);
      },
      emit() {},
    },
    getGrant: grant,
    publish() {},
    refreshWorkspace() {
      refreshed++;
    },
  });
  const agentRoles = handlers.get('agentRoles');
  // Unhealthy machine m2 must not fail agentRoles; synced workspaceReplica avoids any bootstrap.
  const listed = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(bootstraps, 0);
  assert.deepEqual(
    listed.agents.map((a) => a.machineId),
    ['m1'],
  );
  assert.equal(
    listed.roles.find((r) => r.id === 'other-machine').targets[0].state,
    'machineUnavailable',
  );
  // Saving bootstraps fresh, updates remote, and merges into the synced workspaceReplica immediately.
  const reviewer = listed.roles.find((r) => r.id === 'reviewer');
  const saved = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'save',
    id: reviewer.id,
    base: reviewer,
    fields: {
      name: 'Renamed Reviewer',
      description: reviewer.description,
      promptPrefix: reviewer.promptPrefix,
      visibility: reviewer.visibility,
    },
  });
  assert.equal(bootstraps, 1);
  assert.equal(
    saved.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  const reread = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(bootstraps, 1, 'Immediate reread uses updated workspaceReplica');
  assert.equal(
    reread.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // If workspaceReplica was marked missing, a list that discovers the stream wakes the watcher.
  state.workspaceReplica = {
    flock: new Flock('ws-missing'),
    missing: true,
    synced: false,
  };
  const discovered = await agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  assert.equal(refreshed, 1);
  assert.equal(
    discovered.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // An active error-free meta catch-up resolves before agentRoles list checks replicaScope.
  let finishCatchUp;
  const catchingUp = new Map([
    [
      'meta',
      new Promise((resolve) => {
        finishCatchUp = resolve;
      }),
    ],
  ]);
  state.catchingUp = catchingUp;
  state.workspaceReplica = {
    flock: workspaceFlock,
    synced: true,
    missing: false,
  };
  unhealthy.add('meta');
  const pendingList = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    unhealthy.delete('meta');
    catchingUp.delete('meta');
    finishCatchUp();
  }, 10);
  const afterCatchUp = await pendingList;
  assert.equal(
    afterCatchUp.roles.find((r) => r.id === 'reviewer').name,
    'Renamed Reviewer',
  );
  // Active error-free machine catch-up (unhealthy) and initial bootstrap (missing from
  // machineReplicas) both resolve before agentRoles list classifies target availability.
  let finishM2CatchUp;
  catchingUp.set(
    'm2',
    new Promise((resolve) => {
      finishM2CatchUp = resolve;
    }),
  );
  unhealthy.add('m2');
  const pendingMachineCatchUp = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    unhealthy.delete('m2');
    catchingUp.delete('m2');
    finishM2CatchUp();
  }, 10);
  const afterMachineCatchUp = await pendingMachineCatchUp;
  assert.equal(
    afterMachineCatchUp.roles.find((r) => r.id === 'other-machine').targets[0]
      .state,
    'configured',
  );
  const m2Flock = state.machineReplicas.get('m2');
  state.machineReplicas.delete('m2');
  let finishM2Bootstrap;
  catchingUp.set(
    'm2',
    new Promise((resolve) => {
      finishM2Bootstrap = resolve;
    }),
  );
  const pendingMachineBootstrap = agentRoles({
    workspaceId: 'w',
    userId: 'me',
    action: 'list',
  });
  setTimeout(() => {
    state.machineReplicas.set('m2', m2Flock);
    catchingUp.delete('m2');
    finishM2Bootstrap();
  }, 10);
  const afterMachineBootstrap = await pendingMachineBootstrap;
  assert.equal(
    afterMachineBootstrap.roles.find((r) => r.id === 'other-machine').targets[0]
      .state,
    'configured',
  );
  // Meta unhealthy without an active catch-up must still reject agentRoles immediately.
  unhealthy.add('meta');
  await assert.rejects(
    agentRoles({ workspaceId: 'w', userId: 'me', action: 'list' }),
    /workspace_changed/,
  );
});

test('roleSnapshot includes role-safe capabilities and live onlineMachineIds', async () => {
  const c = catalog();
  const m1 = c.machines.get('m1');
  m1.set(['acpCapability', 'a1'], {
    cliType: 'builtin',
    agentType: 'codex',
    provenance: 'runtime',
    fetchedAt: 100,
    models: [{ modelId: 'gpt-5', name: 'GPT-5' }],
    modes: [{ id: 'agent-auto-review', name: 'Auto review' }],
    configOptions: [
      {
        id: 'model',
        name: 'Model',
        type: 'select',
        category: 'model',
        currentValue: 'gpt-5',
        options: [{ value: 'gpt-5', name: 'GPT-5' }],
      },
      {
        id: 'reasoning_effort',
        name: 'Reasoning',
        type: 'select',
        category: 'thought_level',
        currentValue: 'high',
        options: [
          { value: 'low', name: 'Low' },
          { value: 'high', name: 'High' },
        ],
      },
      {
        id: 'fast-mode',
        name: 'Fast',
        type: 'boolean',
        currentValue: false,
        options: [],
      },
      {
        id: 'private_cookie',
        name: 'Private Cookie',
        type: 'select',
        currentValue: 'x',
        options: [{ value: 'x', name: 'X' }],
      },
      {
        id: 'session_id',
        name: 'Session ID',
        type: 'select',
        currentValue: 'y',
        options: [{ value: 'y', name: 'Y' }],
      },
    ],
  });
  m1.commit();

  const liveSnap = runtime.roleSnapshot(c.remote, 'me', c.meta, c.machines, {
    state: 'live',
    onlineMachineIds: ['m1'],
  });
  assert.deepEqual(liveSnap.onlineMachineIds, ['m1']);
  const cap = liveSnap.capabilities.find(
    (item) => item.machineId === 'm1' && item.agentConfigId === 'a1',
  );
  assert.ok(cap);
  assert.deepEqual(
    cap.configOptions.map((o) => o.id),
    ['model', 'reasoning_effort', 'fast-mode'],
  );

  const unknownSnap = runtime.roleSnapshot(c.remote, 'me', c.meta, c.machines, {
    state: 'unknown',
    onlineMachineIds: ['m1'],
  });
  assert.equal(unknownSnap.onlineMachineIds, undefined);
});

test('full targets authoring supports runConfig, v1<->v2 transitions, aliases, memory preservation, and conflict/no-op checks', async () => {
  const c = catalog(['m1', 'm2']);
  const memory = { providerId: 'nmem', memoryId: 'reviewer-mem' };
  const m2 = c.machines.get('m2');
  m2.set(['memory', 'nmem', 'reviewer-mem'], {
    providerId: 'nmem',
    memoryId: 'reviewer-mem',
    machineId: 'm2',
    name: 'Reviewer Mem',
  });
  m2.commit();

  // 1. Create single-target role with full runConfig (strips secret-shaped keys & memory from input, drops alias on v1).
  const created = await c.call({
    action: 'save',
    id: 'r1',
    base: null,
    fields: fields('Architect'),
    targets: [
      {
        machineId: 'm1',
        agentConfigId: 'a1',
        alias: 'should-drop-on-single',
        runConfig: {
          modelId: 'gpt-5',
          modeId: 'agent-auto-review',
          configOptionValues: {
            reasoning_effort: 'high',
            'fast-mode': true,
            api_key: 'never-store',
            cookie: 'never-store',
          },
          memory: { providerId: 'forged', memoryId: 'forged' },
        },
      },
    ],
  });
  assert.equal(c.writes(), 1);
  const storedV1 = c.remote.get(['agentRole', 'r1']);
  assert.equal(storedV1.v, 1);
  assert.equal(storedV1.alias, undefined);
  assert.deepEqual(storedV1.runConfig, {
    modelId: 'gpt-5',
    modeId: 'agent-auto-review',
    configOptionValues: { reasoning_effort: 'high', 'fast-mode': true },
  });

  // Seed stored memory on m1 and verify no-op with reordered configOptionValues keys writes 0 times.
  c.remote.set(['agentRole', 'r1'], {
    ...storedV1,
    runConfig: { ...storedV1.runConfig, memory },
  });
  c.remote.commit();
  const baseV1 = (await c.list()).roles.find((r) => r.id === 'r1');
  await c.call({
    action: 'save',
    id: 'r1',
    base: baseV1,
    fields: fields('Architect'),
    targets: [
      {
        machineId: 'm1',
        agentConfigId: 'a1',
        runConfig: {
          modelId: 'gpt-5',
          modeId: 'agent-auto-review',
          configOptionValues: { 'fast-mode': true, reasoning_effort: 'high' },
        },
      },
    ],
  });
  assert.equal(c.writes(), 1, 'Reordered option keys must be a no-op');

  // 2. Duplicate alias colliding with role name or another target is rejected.
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'r1',
      base: baseV1,
      fields: fields('Architect'),
      targets: [
        {
          machineId: 'm1',
          agentConfigId: 'a1',
          alias: 'Architect',
          runConfig: baseV1.targets[0].runConfig,
        },
        {
          machineId: 'm2',
          agentConfigId: 'a2',
          alias: 'm2-arch',
          runConfig: {},
        },
      ],
    }),
    /role_duplicate/,
  );

  // 3. Upgrade to 2 targets -> v2, preserves m1 memory and carries matching memory onto m2.
  await c.call({
    action: 'save',
    id: 'r1',
    base: baseV1,
    fields: fields('Architect'),
    targets: [
      {
        machineId: 'm1',
        agentConfigId: 'a1',
        alias: 'arch-studio',
        runConfig: {
          modelId: 'gpt-5',
          modeId: 'agent-auto-review',
          configOptionValues: { reasoning_effort: 'xhigh', 'fast-mode': false },
        },
      },
      {
        machineId: 'm2',
        agentConfigId: 'a2',
        alias: 'arch-laptop',
        runConfig: { modelId: 'gpt-5-mini' },
      },
    ],
  });
  assert.equal(c.writes(), 2);
  const storedV2 = c.remote.get(['agentRole', 'r1']);
  assert.equal(storedV2.v, 2);
  assert.equal(storedV2.machineId, undefined);
  assert.equal(storedV2.targets.length, 2);
  assert.equal(storedV2.targets[0].alias, 'arch-studio');
  assert.deepEqual(storedV2.targets[0].runConfig, {
    modelId: 'gpt-5',
    modeId: 'agent-auto-review',
    configOptionValues: { reasoning_effort: 'xhigh', 'fast-mode': false },
    memory,
  });
  assert.equal(storedV2.targets[1].alias, 'arch-laptop');
  assert.deepEqual(storedV2.targets[1].runConfig, {
    modelId: 'gpt-5-mini',
    memory,
  });

  // 4. Stale runConfig base triggers role_conflict.
  await assert.rejects(
    c.call({
      action: 'save',
      id: 'r1',
      base: baseV1,
      fields: fields('Architect'),
      targets: [{ machineId: 'm1', agentConfigId: 'a1', runConfig: {} }],
    }),
    /role_conflict/,
  );

  // 5. Remove second target -> drops back to v1 and removes alias.
  const baseV2 = (await c.list()).roles.find((r) => r.id === 'r1');
  await c.call({
    action: 'save',
    id: 'r1',
    base: baseV2,
    fields: fields('Architect'),
    targets: [
      {
        machineId: 'm1',
        agentConfigId: 'a1',
        alias: 'arch-studio',
        runConfig: { modelId: 'gpt-5' },
      },
    ],
  });
  const downgradedV1 = c.remote.get(['agentRole', 'r1']);
  assert.equal(downgradedV1.v, 1);
  assert.equal(downgradedV1.targets, undefined);
  assert.equal(downgradedV1.alias, undefined);
  assert.deepEqual(downgradedV1.runConfig, { modelId: 'gpt-5', memory });
  assert.equal(created.roles.length, 1);
});
