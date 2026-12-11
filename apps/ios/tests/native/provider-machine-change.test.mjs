import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';

const runtimeDir = new URL(
  '../../../../packages/cloud-runtime/src/runtime/',
  import.meta.url,
).pathname;
const bundle = await build({
  entryPoints: [`${runtimeDir}provider-machine-change.ts`],
  bundle: true,
  format: 'esm',
  platform: 'browser',
  write: false,
  plugins: [
    {
      name: 'seams',
      setup(b) {
        b.onResolve({ filter: /^\.\/e2ee-session$/ }, (args) => ({
          path: args.path,
          namespace: 'seam',
        }));
        b.onLoad({ filter: /.*/, namespace: 'seam' }, (args) => ({
          contents:
            'export const loadUpstreamE2ee = async () => { throw new Error("unused"); };',
          resolveDir: runtimeDir,
        }));
      },
    },
  ],
});
const { changeThroughMachine, resetUnansweredChanges } = await import(
  `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
);

// A machine that applies each operation once (by operationId) and can lose one answer.
function machine() {
  const configs = [
    {
      id: 'a1',
      machineId: 'm1',
      name: 'Agent',
      prompt: '',
      cliType: 'builtin',
      agentType: 'claude',
      env: {},
      revision: 1,
    },
  ];
  const seen = new Map();
  let lose = 0;
  const applied = [];
  const send = async (op) => {
    if (op.action === 'list')
      return { ok: true, configs: structuredClone(configs) };
    if (!seen.has(op.operationId)) {
      const index = configs.findIndex((c) => c.id === (op.id ?? op.config?.id));
      if (op.expectedRevision !== configs[index]?.revision)
        seen.set(op.operationId, {
          ok: false,
          code: 'conflict',
          error: 'stale',
        });
      else {
        applied.push(op);
        if (op.action === 'delete') configs.splice(index, 1);
        else
          configs[index] = {
            ...configs[index],
            ...op.config,
            revision: configs[index].revision + 1,
          };
        seen.set(op.operationId, { ok: true });
      }
    }
    if (lose-- > 0) throw new Error('setting_write_unknown');
    return seen.get(op.operationId);
  };
  return {
    send,
    applied,
    configs,
    loseNextAnswer: () => {
      lose = 1;
    },
  };
}
const base = {
  id: 'a1',
  machineId: 'm1',
  name: 'Agent',
  prompt: '',
  cliType: 'builtin',
  agentType: 'claude',
  command: '',
  args: [],
  readOnly: false,
};
const args = (m, request) => ({
  request: { workspaceId: 'w1', ...request },
  machine: { id: 'm1', online: true, supportsSetup: true },
  rows: { providers: [base], setups: [] },
  titleManaged: false,
  protocol: {},
  grant: async () => ({ token: 't', gatewayBaseUrl: 'https://x.test' }),
  signal: new AbortController().signal,
  check() {},
  send: m.send,
});
const edit = {
  action: 'save',
  id: 'a1',
  machineId: 'm1',
  base,
  fields: {
    name: 'Renamed',
    prompt: '',
    cliType: 'builtin',
    agentType: 'claude',
    command: '',
    args: [],
  },
};

test('an edit whose answer was lost is repeated, not reported as changed elsewhere', async () => {
  resetUnansweredChanges();
  const m = machine();
  m.loseNextAnswer();
  await assert.rejects(
    changeThroughMachine(args(m, edit)),
    /setting_write_unknown/,
  );
  const change = await changeThroughMachine(args(m, edit));
  assert.equal(change.provider.name, 'Renamed');
  assert.equal(m.applied.length, 1);
});

test('a removal whose answer was lost is repeated and the machine removes it once', async () => {
  resetUnansweredChanges();
  const m = machine();
  m.loseNextAnswer();
  const remove = { action: 'delete', base };
  await assert.rejects(
    changeThroughMachine(args(m, remove)),
    /setting_write_unknown/,
  );
  assert.deepEqual(await changeThroughMachine(args(m, remove)), {
    removeProvider: 'a1',
  });
  assert.equal(m.applied.length, 1);
  assert.equal(m.configs.length, 0);
});

test('an Agent changed elsewhere is still refused when no earlier answer was lost', async () => {
  resetUnansweredChanges();
  const m = machine();
  m.configs[0].name = 'Changed elsewhere';
  await assert.rejects(
    changeThroughMachine(args(m, edit)),
    /provider_conflict/,
  );
  assert.equal(m.applied.length, 0);
});

test('a setup retry or cancel whose answer was lost is repeated and applies once', async () => {
  for (const [action, expected] of [
    ['retrySetup', 'setup-retry'],
    ['deleteSetup', 'setup-cancel'],
  ]) {
    resetUnansweredChanges();
    const ids = new Set();
    let lose = 1;
    const send = async (op) => {
      ids.add(op.operationId);
      if (lose-- > 0) throw new Error('setting_write_unknown');
      return { ok: true };
    };
    const setup = {
      id: 's1',
      machineId: 'm1',
      name: 'Agent',
      agentType: 'claude',
      status: 'failed',
      attempt: 1,
      canRetry: true,
      canDelete: true,
    };
    const request = { action, setup };
    const make = () => ({
      ...args({ send }, request),
      rows: { providers: [], setups: [setup] },
    });
    await assert.rejects(changeThroughMachine(make()), /setting_write_unknown/);
    // The row has moved on by the time the user presses again; the operation is still repeated.
    const again = make();
    again.rows = { providers: [], setups: [] };
    await changeThroughMachine(again);
    assert.equal(ids.size, 1, expected);
  }
});

test('a Keep or Remove whose answer was lost is repeated and applies once', async () => {
  for (const decision of ['keep', 'remove']) {
    resetUnansweredChanges();
    const ids = new Set();
    let lose = 1;
    const send = async (op) => {
      ids.add(op.operationId);
      if (lose-- > 0) throw new Error('setting_write_unknown');
      return { ok: true };
    };
    const request = { action: 'review', id: 'a1', revision: 3, decision };
    await assert.rejects(
      changeThroughMachine(args({ send }, request)),
      /setting_write_unknown/,
    );
    const change = await changeThroughMachine(args({ send }, request));
    assert.equal(ids.size, 1, decision);
    assert.deepEqual(
      change,
      decision === 'keep' ? { kept: 'a1' } : { removeProvider: 'a1' },
    );
  }
});
