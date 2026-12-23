import assert from 'node:assert/strict';
import test from 'node:test';
import { Flock } from '@loro-dev/flock-wasm/base64';
import {
  gitHostControl,
  gitHostControlDirect,
  gitHostMachines,
  pullRequestList,
} from '../../../../packages/cloud-runtime/src/runtime/git-hosts.ts';
import {
  createRpcSecretRecipient,
  sealRpcSecret,
} from '../../../../packages/cloud-runtime/src/runtime/rpc-secret.ts';

const scope = { workspaceId: 'ws1', machineId: 'm1' };

/** A computer that answers `machine/git-host-control` the way the CLI's RPC server does. */
function fakeMachine(answer, overrides = {}) {
  const sent = [];
  const pending = new Map();
  const rpc = async (method, params) => {
    sent.push({ method, params: JSON.parse(JSON.stringify(params)) });
    assert.equal(method, 'machine/git-host-control');
    if (params.action === 'prepare') {
      assert.equal(params.rpcSecretVersion, 2);
      const recipient = await createRpcSecretRecipient();
      const runtimeNonce = 'nonce-' + params.requestId;
      pending.set(params.requestId, { recipient, runtimeNonce });
      return {
        result: {
          type: 'machine/git-host-control_response',
          machineId: overrides.machineId ?? scope.machineId,
          success: true,
          action: 'prepare',
          requestId: params.requestId,
          runtimeNonce,
          operationPublicKey: recipient.key,
        },
      };
    }
    const entry = pending.get(params.requestId);
    pending.delete(params.requestId);
    const context = JSON.stringify([
      'machine/git-host-control',
      scope.workspaceId,
      scope.machineId,
      params.requestId,
      params.runtimeNonce,
    ]);
    const operation = JSON.parse(
      await entry.recipient.decrypt(params.operationEnvelope, context),
    );
    entry.recipient.dispose();
    const result = {
      type: 'machine/git-host-control',
      ...answer(operation),
    };
    return {
      result: {
        type: 'machine/git-host-control_response',
        machineId: scope.machineId,
        success: true,
        action: 'execute',
        requestId: overrides.requestId ?? params.requestId,
        runtimeNonce: params.runtimeNonce,
        resultEnvelope: await sealRpcSecret(
          params.responseKey,
          JSON.stringify({ result }),
          context,
        ),
      },
    };
  };
  return { rpc, sent };
}

test('a GitLab token reaches the computer only inside the sealed operation', async () => {
  let received;
  const machine = fakeMachine((operation) => {
    received = operation;
    return {
      ok: true,
      hosts: [
        { id: 'gitlab:git.example.com', baseUrl: 'https://git.example.com' },
      ],
      host: {
        id: 'gitlab:git.example.com',
        baseUrl: 'https://git.example.com',
      },
    };
  });
  const outcome = await gitHostControl(
    scope,
    {
      action: 'upsert',
      input: {
        kind: 'gitlab',
        baseUrl: 'https://git.example.com',
        authMode: 'pat',
        token: 'glpat-secret-value',
      },
    },
    machine.rpc,
  );
  assert.equal(outcome.ok, true);
  assert.equal(outcome.result.host.id, 'gitlab:git.example.com');
  assert.equal(received.input.token, 'glpat-secret-value');
  assert.equal(machine.sent.length, 2);
  assert.ok(!JSON.stringify(machine.sent).includes('glpat-secret-value'));
});

test('the computer refusal is returned as written', async () => {
  const machine = fakeMachine(() => ({
    ok: false,
    error: 'Invalid Git host URL',
  }));
  const outcome = await gitHostControl(
    scope,
    { action: 'test', instanceId: 'gitlab:x' },
    machine.rpc,
  );
  assert.deepEqual(outcome, { ok: false, error: 'Invalid Git host URL' });
});

test('an answer for another request or computer is rejected', async () => {
  await assert.rejects(
    gitHostControl(
      scope,
      { action: 'list' },
      fakeMachine(() => ({ ok: true }), { requestId: 'other' }).rpc,
    ),
    /git_host_unanswered/,
  );
  await assert.rejects(
    gitHostControl(
      scope,
      { action: 'list' },
      fakeMachine(() => ({ ok: true }), { machineId: 'm2' }).rpc,
    ),
    /git_host_unanswered/,
  );
});

test('GitLab settings list only the user’s own personal computers, online first', () => {
  const meta = new Flock('seed');
  const machine = (id, fields) => {
    meta.set(['e', `machine-${id}`], true);
    meta.set(['m', `machine-${id}`], fields);
  };
  const current = { gitHostControl: 3, rpcSecretV2: 1, e2eeRemoteControl: 1 };
  machine('a', {
    name: 'Zed Mac',
    ownerUserId: 'u1',
    protocolCapabilities: current,
  });
  machine('b', {
    name: 'Alpha Box',
    ownerUserId: 'u1',
    protocolCapabilities: { rpcSecretV2: 1 },
  });
  machine('c', {
    name: 'Teammate',
    ownerUserId: 'u2',
    protocolCapabilities: current,
  });
  machine('d', { name: 'Cloud', ownerUserId: 'svc_ws_ws1', hostType: 'cloud' });
  meta.commit();
  assert.deepEqual(gitHostMachines(meta, 'u1', ['a']), [
    {
      id: 'a',
      name: 'Zed Mac',
      os: '',
      online: true,
      outdated: false,
      prListSupported: true,
      e2eeRemoteControl: true,
    },
    {
      id: 'b',
      name: 'Alpha Box',
      os: '',
      online: false,
      outdated: true,
      prListSupported: false,
      e2eeRemoteControl: false,
    },
  ]);
  assert.equal(
    gitHostMachines(meta, 'u1', ['a'], { encrypted: true })[0].prListSupported,
    true,
  );
});

test('gitHostControlDirect and pullRequestList sanitize canonical URLs and reject unsafe schemes', async () => {
  const outcome = await gitHostControlDirect(
    {
      action: 'list-github-prs',
      repoFullName: 'LodyAI/Lody',
      states: 'open',
      limit: 20,
    },
    async (method, params) => {
      assert.equal(method, 'machine/git-host-control');
      assert.equal(params.action, 'list-github-prs');
      return {
        result: {
          type: 'machine/git-host-control',
          ok: true,
          pullRequests: [
            {
              provider: 'gitlab',
              baseUrl: 'https://git.example.com/sub/',
              repoFullName: 'team/app',
              number: 42,
              url: 'javascript:alert(1)',
              title: 'Fix MR',
              status: 'open',
              displayStatus: 'open',
              authorAvatarUrl: '//evil.example/avatar.png',
              updatedAtMs: 1700000000000,
              ci: 'f',
              merge: 'd',
            },
            {
              provider: 'github',
              baseUrl: 'https://github.com',
              repoFullName: 'LodyAI/Lody',
              number: 99,
              url: 'https://github.com/LodyAI/Lody/pull/99',
              title: 'Merged PR',
              status: 'merged',
              displayStatus: 'queued',
              authorAvatarUrl: 'https://avatars.githubusercontent.com/u/1',
              updatedAtMs: 1700000001000,
              ci: 's',
              merge: 'q',
            },
          ],
        },
      };
    },
  );
  assert.equal(outcome.ok, true);
  const parsed = pullRequestList(outcome.result.pullRequests);
  assert.equal(parsed.length, 2);
  assert.equal(
    parsed[0].url,
    'https://git.example.com/sub/team/app/-/merge_requests/42',
  );
  assert.equal(parsed[0].authorAvatarUrl, undefined);
  assert.equal(parsed[1].displayStatus, 'merged');
  assert.equal(parsed[1].merge, undefined);
  assert.equal(
    parsed[1].authorAvatarUrl,
    'https://avatars.githubusercontent.com/u/1',
  );
});
