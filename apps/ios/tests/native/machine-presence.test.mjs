import test from 'node:test';
import assert from 'node:assert/strict';
import {
  availableCreationOptions,
  machineResources,
  onlineMachines,
  presenceURL,
} from '../../../../packages/cloud-runtime/src/runtime/machine-presence.ts';
import { machineState } from '@lody/cloud-runtime/models/machines';

test('only fresh machine heartbeats establish liveness; multiple instances do not double-count a computer', () => {
  const now = 100_000;
  const beat = (machineId, updatedAt, kind = 'machine') => ({
    machineId,
    instanceId: 'instance',
    updatedAt,
    kind,
  });
  assert.deepEqual(
    onlineMachines(
      {
        a: beat('a', now),
        duplicate: beat('a', now - 30_000),
        stale: beat('b', now - 90_000),
        session: beat('c', now, 'session'),
        invalid: beat('d', NaN),
        deleted: null,
      },
      now,
    ),
    ['a'],
  );
  assert.deepEqual(onlineMachines({ a: beat('a', now) }, now + 90_000), []);
  assert.equal(
    machineState({ state: 'unknown', onlineMachineIds: ['a'] }, 'a'),
    'unknown',
  );
  assert.equal(
    machineState({ state: 'live', onlineMachineIds: ['a'] }, 'b'),
    'offline',
  );
});

test('an online workspace device cannot make a different local project available', () => {
  const options = {
    sessionId: 'draft',
    project: { id: 'a:local:p', machineId: 'a' },
    agents: [{ id: 'agent-a', machineId: 'a' }],
    capabilities: [],
  };
  const elsewhere = { state: 'live', onlineMachineIds: ['b'] };
  assert.equal(
    availableCreationOptions(options, elsewhere).availability,
    'offline',
  );
  assert.deepEqual(availableCreationOptions(options, elsewhere).agents, []);
  const recovered = availableCreationOptions(options, {
    state: 'live',
    onlineMachineIds: ['a', 'b'],
  });
  assert.equal(recovered.availability, 'online');
  assert.equal(recovered.agents[0].id, 'agent-a');
  assert.equal(recovered.sessionId, 'draft');
  assert.deepEqual(
    availableCreationOptions(options, {
      state: 'unknown',
      onlineMachineIds: ['a'],
    }).agents,
    [],
  );
});

test('chat and GitHub projects can choose any online computer, independently of registration count', () => {
  const options = {
    sessionId: 'draft',
    agents: [{ machineId: 'a' }, { machineId: 'b' }],
    capabilities: [],
  };
  const presence = { state: 'live', onlineMachineIds: ['b'] };
  for (const project of [
    undefined,
    { id: 'github:owner/repo', machineId: 'a' },
  ]) {
    const result = availableCreationOptions({ ...options, project }, presence);
    assert.equal(result.availability, 'online');
    assert.deepEqual(result.agents, [{ machineId: 'b' }]);
  }
});

test('presence uses the workspace meta channel and a grant-provided dedicated origin without leaking the token', () => {
  assert.equal(
    presenceURL(
      { gatewayBaseUrl: 'https://gateway.example', token: 'secret' },
      'w',
    ),
    'https://gateway.example/ds/lody/w%3Ameta?ephemeral=presence',
  );
  assert.equal(
    presenceURL(
      {
        gatewayBaseUrl: 'https://gateway.example:444',
        token: 'secret',
        shardHostSuffix: 'streams.example',
      },
      'w',
    ),
    'https://presence.streams.example/ds/lody/w%3Ameta?ephemeral=presence',
  );
});

test('creation exposes confirmed machine presence independently of installed assistants', () => {
  const options = { agents: [], capabilities: [] };
  assert.deepEqual(
    availableCreationOptions(options, {
      state: 'live',
      onlineMachineIds: ['empty-machine'],
    }).onlineMachineIds,
    ['empty-machine'],
  );
  assert.deepEqual(
    availableCreationOptions(options, { state: 'live', onlineMachineIds: [] })
      .onlineMachineIds,
    [],
  );
  assert.equal(
    availableCreationOptions(options, {
      state: 'unknown',
      onlineMachineIds: [],
    }).onlineMachineIds,
    undefined,
  );
});

test('machineResources selects the freshest valid resource payload per online computer', () => {
  const now = 200_000;
  const beat = (machineId, updatedAt, r) => ({
    kind: 'machine',
    machineId,
    instanceId: `inst-${updatedAt}`,
    updatedAt,
    ...(r === undefined ? {} : { r }),
  });
  assert.deepEqual(
    machineResources(
      {
        old: beat('mac', now - 20_000, { cp: 100, cc: 16, mu: 100, mt: 640 }),
        fresh: beat('mac', now - 5_000, {
          cp: 384,
          cc: 16,
          mu: 392,
          mt: 640,
          df: 1420,
          dt: 5000,
        }),
        stale: beat('gone', now - 90_000, { cp: 50, cc: 8, mu: 80, mt: 160 }),
        unpairedDisk: beat('bad-disk', now, {
          cp: 50,
          cc: 8,
          mu: 80,
          mt: 160,
          df: 100,
        }),
        nullDisk: beat('linux', now, {
          cp: 120,
          cc: 4,
          mu: 40,
          mt: 160,
          df: null,
          dt: null,
        }),
        invalidCores: beat('bad-cores', now, { cp: 10, cc: 0, mu: 10, mt: 80 }),
      },
      now,
    ),
    {
      linux: { cp: 120, cc: 4, mu: 40, mt: 160 },
      mac: { cp: 384, cc: 16, mu: 392, mt: 640, df: 1420, dt: 5000 },
    },
  );
});
