import assert from 'node:assert/strict';
import test from 'node:test';
import { Flock } from '@loro-dev/flock-wasm/base64';
import {
  listMachinesFromMeta,
  renameMachineMeta,
  removeMachineMeta,
  pingWorkspaceMachine,
} from '../../../../packages/cloud-runtime/src/runtime/machine-settings.ts';

function fakeClient() {
  const appended = [];
  return {
    appended,
    async append(payload) {
      appended.push(payload);
      return { ok: true, result: { offset: String(appended.length) } };
    },
  };
}

function seedMeta() {
  const meta = new Flock('seed');
  meta.set(['e', 'machine-m1'], true);
  meta.set(['m', 'machine-m1'], {
    name: 'Studio Mac',
    os: 'darwin',
    cliVersion: '0.120.0',
    ownerUserId: 'u1',
  });
  meta.set(['e', 'machine-m2'], true);
  meta.set(['m', 'machine-m2'], {
    name: 'Build Box',
    os: 'linux',
    cliVersion: '0.119.0',
    ownerUserId: 'u1',
  });
  meta.set(['e', 'machine-m3'], true);
  meta.set(['m', 'machine-m3'], {
    name: 'Alice Laptop',
    os: 'darwin',
    cliVersion: '0.120.0',
    ownerUserId: 'u2',
  });
  meta.set(['e', 'machine-cm1'], true);
  meta.set(['m', 'machine-cm1'], {
    name: 'Lody Cloud Machine',
    os: 'linux',
    cliVersion: '0.120.0',
    ownerUserId: 'svc_ws_ws1',
    hostType: 'cloud',
  });
  meta.commit();

  const m1Flock = new Flock('m1-seed');
  m1Flock.set(['localProject', 'p1'], {
    name: 'lody-ios',
    rootPath: '/Users/dev/lody-ios',
  });
  m1Flock.set(['agentConfig', 'a1'], {
    id: 'a1',
    name: 'Claude Code',
    cliType: 'claude',
    agentType: 'claude',
  });
  m1Flock.commit();

  return { meta, machineFlocks: new Map([['m1', m1Flock]]) };
}

test('listMachinesFromMeta projects online, hostType, resources and version', () => {
  const { meta, machineFlocks } = seedMeta();
  const list = listMachinesFromMeta(meta, machineFlocks, {
    state: 'live',
    onlineMachineIds: ['m1', 'm3'],
  });
  assert.equal(list.length, 4);
  const m1 = list.find((m) => m.id === 'm1');
  assert.ok(m1);
  assert.equal(m1.name, 'Studio Mac');
  assert.equal(m1.os, 'darwin');
  assert.equal(m1.cliVersion, '0.120.0');
  assert.equal(m1.hostType, 'personal');
  assert.equal(m1.online, true);
  assert.equal(m1.projects.length, 1);
  assert.equal(m1.projects[0].localProjectId, 'p1');
  assert.equal(m1.agents.length, 1);
  assert.equal(m1.agents[0].name, 'Claude Code');

  const cm1 = list.find((m) => m.id === 'cm1');
  assert.ok(cm1);
  assert.equal(cm1.hostType, 'cloud');
  assert.equal(cm1.online, false);
});

test('renameMachineMeta enforces ownership, conflict, and persists cleanly', async () => {
  const { meta, machineFlocks } = seedMeta();
  const client = fakeClient();

  await assert.rejects(
    () =>
      renameMachineMeta(
        {
          machineId: 'm3',
          expectedName: 'Alice Laptop',
          name: 'Hacked',
          userId: 'u1',
        },
        { flock: meta, client },
      ),
    /machine_read_only/,
  );

  await assert.rejects(
    () =>
      renameMachineMeta(
        {
          machineId: 'm1',
          expectedName: 'Stale Name',
          name: 'New Name',
          userId: 'u1',
        },
        { flock: meta, client },
      ),
    /machine_conflict/,
  );

  await renameMachineMeta(
    {
      machineId: 'm1',
      expectedName: 'Studio Mac',
      name: 'Studio Mac Pro',
      userId: 'u1',
    },
    { flock: meta, client },
  );
  assert.equal(client.appended.length, 1);
  const updated = listMachinesFromMeta(meta, machineFlocks, {
    state: 'live',
    onlineMachineIds: ['m1'],
  }).find((m) => m.id === 'm1');
  assert.equal(updated?.name, 'Studio Mac Pro');
});

test('removeMachineMeta blocks online machines and enforces owner/admin permissions', async () => {
  const { meta, machineFlocks } = seedMeta();
  const client = fakeClient();
  const presence = { state: 'live', onlineMachineIds: ['m1'] };

  await assert.rejects(
    () =>
      removeMachineMeta(
        { machineId: 'm1', userId: 'u1', allowAdmin: true, presence },
        { flock: meta, client },
      ),
    /machine_online/,
  );

  await assert.rejects(
    () =>
      removeMachineMeta(
        { machineId: 'm3', userId: 'u1', allowAdmin: false, presence },
        { flock: meta, client },
      ),
    /machine_read_only/,
  );

  await removeMachineMeta(
    { machineId: 'm2', userId: 'u1', allowAdmin: false, presence },
    { flock: meta, client },
  );
  assert.equal(client.appended.length, 1);
  assert.equal(
    listMachinesFromMeta(meta, machineFlocks, presence).some(
      (m) => m.id === 'm2',
    ),
    false,
  );

  await removeMachineMeta(
    { machineId: 'm3', userId: 'u1', allowAdmin: true, presence },
    { flock: meta, client },
  );
  assert.equal(
    listMachinesFromMeta(meta, machineFlocks, presence).some(
      (m) => m.id === 'm3',
    ),
    false,
  );
});

test('a ping with no answer in time is reported as a timeout, as desktop says "Ping timed out"', async () => {
  const presence = { state: 'live', onlineMachineIds: ['m1'] };
  const timedOut = async () => {
    throw new DOMException('The operation timed out.', 'TimeoutError');
  };
  await assert.rejects(
    pingWorkspaceMachine(
      { workspaceId: 'w', machineId: 'm1' },
      async () => ({ token: 't', gatewayBaseUrl: 'https://example.com' }),
      new AbortController().signal,
      presence,
      timedOut,
    ),
    /machine_ping_timeout/,
  );
  const refused = async () => ({
    error: { code: 'denied', message: 'denied' },
  });
  await assert.rejects(
    pingWorkspaceMachine(
      { workspaceId: 'w', machineId: 'm1' },
      async () => ({ token: 't', gatewayBaseUrl: 'https://example.com' }),
      new AbortController().signal,
      presence,
      refused,
    ),
    /denied/,
  );
});
