import assert from 'node:assert/strict';
import test from 'node:test';
import { projectRows } from '../../../../packages/cloud-runtime/src/protocol/catalog.ts';
import {
  clearAutomationRuntimeNonceCache,
  normalizeAutomationSettings,
  sessionAutomationControl,
  toWireAutomationSettings,
} from '../../../../packages/cloud-runtime/src/runtime/automation.ts';
import { sealRpcSecret } from '../../../../packages/cloud-runtime/src/runtime/rpc-secret.ts';

function sealAutomationReply(
  params,
  responseObj,
  { workspaceId = 'ws-1', machineId = 'm-1', sessionId = 's-1' } = {},
) {
  const ctx = JSON.stringify([
    'session/automation-control',
    workspaceId,
    machineId,
    sessionId,
    params.proof.requestId,
  ]);
  return sealRpcSecret(
    params.responseKey,
    JSON.stringify(responseObj),
    ctx,
  ).then((payload) => ({
    type: 'session/automation-control_encrypted',
    payload,
  }));
}

test('projectRows projects valid SessionMeta.autoDelivery and drops invalid states', () => {
  const catalog = projectRows(
    [
      { key: ['e', 'session-s1'], value: true },
      {
        key: ['m', 'session-s1'],
        value: {
          id: 's1',
          machineId: 'm1',
          title: 'PR Fix',
          status: 'idle',
          createdAt: '2026-12-01T00:00:00Z',
          autoDelivery: {
            state: 'stalled',
            reason: 'request_blocked',
            blockReason: 'permission_denied',
            prUrl: 'https://github.com/LodyAI/Lody/pull/42',
            prIndex: 1,
            prTotal: 2,
            updatedAt: 1700000000000,
          },
        },
      },
      { key: ['e', 'session-s2'], value: true },
      {
        key: ['m', 'session-s2'],
        value: {
          id: 's2',
          machineId: 'm1',
          title: 'Invalid',
          status: 'idle',
          createdAt: '2026-12-01T00:00:00Z',
          autoDelivery: { state: 'unknown_state', updatedAt: 1 },
        },
      },
    ],
    'meta',
  );

  const byId = new Map(catalog.sessions.map((s) => [s.id, s]));
  assert.deepEqual(byId.get('s1')?.autoDelivery, {
    state: 'stalled',
    reason: 'request_blocked',
    blockReason: 'permission_denied',
    prUrl: 'https://github.com/LodyAI/Lody/pull/42',
    prIndex: 1,
    prTotal: 2,
    updatedAt: 1700000000000,
  });
  assert.equal(byId.get('s2')?.autoDelivery, undefined);
});

test('sessionAutomationControl paginates encrypted replies and retries only on AUTOMATION_RUNTIME_CHANGED', async () => {
  clearAutomationRuntimeNonceCache();
  let handshakeCalls = 0;
  let currentNonce = '11111111-1111-4111-8111-111111111111';
  const mintedIntents = [];

  const result = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'list' },
    rpc: async (method) => {
      assert.equal(method, 'machine/automation-control');
      handshakeCalls += 1;
      return {
        result: {
          type: 'machine/automation-control_response',
          machineId: 'm-1',
          success: true,
          runtimeNonce: currentNonce,
        },
      };
    },
    mintToken: async (intent) => {
      mintedIntents.push(intent);
      return `token-${intent.requestId}`;
    },
    sealedRpc: async (method, ownerSessionId, params) => {
      assert.equal(method, 'session/automation-control');
      assert.equal(ownerSessionId, 's-1');
      const p = /** @type {any} */ (params);
      const page1 = !p.operation.after;
      return sealAutomationReply(
        p,
        page1
          ? {
              type: 'session/automation-control_response',
              sessionId: 's-1',
              success: true,
              result: {
                type: 'list',
                waits: [
                  {
                    id: 'w-1',
                    sessionId: 's-1',
                    reason: 'Wait for CI checks',
                    state: 'waiting',
                    nextCheckAt: 1700000030000,
                  },
                ],
                next: 'cursor-2',
              },
            }
          : {
              type: 'session/automation-control_response',
              sessionId: 's-1',
              success: true,
              result: {
                type: 'list',
                waits: [
                  {
                    id: 'w-2',
                    sessionId: 's-1',
                    reason: 'Wait for deployment',
                    state: 'matched',
                    nextCheckAt: 1700000060000,
                    continuation: {
                      state: 'blocked',
                      reason: 'target_stopped',
                    },
                  },
                ],
                // Returning the same cursor must terminate pagination rather than loop.
                next: 'cursor-2',
              },
            },
      );
    },
  });

  assert.equal(handshakeCalls, 1);
  assert.equal(mintedIntents.length, 2);
  assert.equal(result.ok, true);
  assert.equal(result.waits?.length, 2);
  assert.equal(result.waits?.[1]?.continuation?.reason, 'target_stopped');

  // Cached nonce rejected with AUTOMATION_RUNTIME_CHANGED refreshes nonce once and succeeds.
  currentNonce = '22222222-2222-4222-8222-222222222222';
  const retryResult = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'cancel', id: 'w-1' },
    rpc: async () => {
      handshakeCalls += 1;
      return {
        result: {
          type: 'machine/automation-control_response',
          machineId: 'm-1',
          success: true,
          runtimeNonce: currentNonce,
        },
      };
    },
    mintToken: async (intent) => `tok-${intent.runtimeNonce}`,
    sealedRpc: async (_method, _owner, params) => {
      const p = /** @type {any} */ (params);
      if (p.proof.runtimeNonce !== currentNonce) {
        return sealAutomationReply(p, {
          type: 'session/automation-control_response',
          sessionId: 's-1',
          success: false,
          error: 'AUTOMATION_RUNTIME_CHANGED',
        });
      }
      return sealAutomationReply(p, {
        type: 'session/automation-control_response',
        sessionId: 's-1',
        success: true,
        result: { type: 'cancel' },
      });
    },
  });

  assert.equal(handshakeCalls, 2);
  assert.deepEqual(retryResult, { ok: true });

  // Deterministic rejections and transport timeouts must NEVER auto-replay a cached-nonce mutation.
  let rpcCalls = 0;
  const denied = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'cancel', id: 'w-1' },
    rpc: async () => {
      handshakeCalls += 1;
      return { result: { success: true, runtimeNonce: currentNonce } };
    },
    mintToken: async () => 'tok',
    sealedRpc: async (_method, _owner, params) => {
      rpcCalls += 1;
      return sealAutomationReply(params, {
        type: 'session/automation-control_response',
        sessionId: 's-1',
        success: false,
        error: 'AUTOMATION_PERMISSION_DENIED',
      });
    },
  });
  assert.equal(rpcCalls, 1);
  assert.equal(handshakeCalls, 2);
  assert.deepEqual(denied, {
    ok: false,
    error: 'AUTOMATION_PERMISSION_DENIED',
  });

  rpcCalls = 0;
  const timedOut = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'configure', settings: { recoverCapacity: true } },
    rpc: async () => {
      handshakeCalls += 1;
      return { result: { success: true, runtimeNonce: currentNonce } };
    },
    mintToken: async () => 'tok',
    sealedRpc: async () => {
      rpcCalls += 1;
      throw new Error('timeout');
    },
  });
  assert.equal(rpcCalls, 1);
  assert.equal(handshakeCalls, 2);
  assert.deepEqual(timedOut, { ok: false, error: 'timeout' });
  clearAutomationRuntimeNonceCache();
});

test('sessionAutomationControl rejects plaintext success downgrade and sessionId mismatch', async () => {
  clearAutomationRuntimeNonceCache();
  const handshake = async () => ({
    result: {
      type: 'machine/automation-control_response',
      machineId: 'm-1',
      success: true,
      runtimeNonce: '44444444-4444-4444-8444-444444444444',
    },
  });

  const downgrade = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'cancel', id: 'w-1' },
    rpc: handshake,
    mintToken: async () => 'tok',
    sealedRpc: async () => ({
      type: 'session/automation-control_response',
      sessionId: 's-1',
      success: true,
      result: { type: 'cancel' },
    }),
  });
  assert.deepEqual(downgrade, { ok: false, error: 'invalid_response' });

  const mismatch = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'cancel', id: 'w-1' },
    rpc: handshake,
    mintToken: async () => 'tok',
    sealedRpc: async (_m, _o, params) =>
      sealAutomationReply(params, {
        type: 'session/automation-control_response',
        sessionId: 's-other',
        success: true,
        result: { type: 'cancel' },
      }),
  });
  assert.deepEqual(mismatch, { ok: false, error: 'invalid_response' });
  clearAutomationRuntimeNonceCache();
});

test('normalizeAutomationSettings enforces contract bounds and toWireAutomationSettings maps disables/defaults', () => {
  const outOfRange = normalizeAutomationSettings({
    compactWhenIdle: { contextTokens: 10, cacheTtlMs: 0, leadTimeMs: -1 },
    autoDeliver: { fixCi: false, mergeMethod: 'bogus' },
  });
  assert.equal(outOfRange.compactWhenIdleEnabled, false);
  assert.equal(outOfRange.compactWhenIdle, undefined);
  assert.deepEqual(outOfRange.autoDeliver, {
    fixCi: false,
    resolveConflicts: true,
    merge: true,
  });

  assert.deepEqual(toWireAutomationSettings({ autoDeliverEnabled: false }), {
    autoDeliver: false,
  });
  assert.deepEqual(
    toWireAutomationSettings({
      recoverCapacity: true,
      compactWhenIdleEnabled: true,
    }),
    {
      recoverCapacity: true,
      compactWhenIdle: {
        contextTokens: 300_000,
        cacheTtlMs: 600_000,
        leadTimeMs: 60_000,
      },
    },
  );
});

test('sessionAutomationControl reports HTTP refusal status and handshake unavailability', async () => {
  clearAutomationRuntimeNonceCache();
  const unsupported = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'settings' },
    rpc: async () => ({ result: { success: false, error: 'unavailable' } }),
    sealedRpc: async () => {
      throw new Error('should not call sealedRpc');
    },
    mintToken: async () => 'unused',
  });
  assert.deepEqual(unsupported, { ok: false, error: 'unsupported' });

  const denied = await sessionAutomationControl({
    workspaceId: 'ws-1',
    machineId: 'm-1',
    sessionId: 's-1',
    userId: 'u-1',
    command: { action: 'settings' },
    rpc: async () => ({
      result: {
        type: 'machine/automation-control_response',
        machineId: 'm-1',
        success: true,
        runtimeNonce: '33333333-3333-4333-8333-333333333333',
      },
    }),
    sealedRpc: async () => {
      throw new Error('should not call sealedRpc');
    },
    mintToken: async () => ({ status: 403 }),
  });
  assert.deepEqual(denied, { ok: false, error: 'unauthorized', status: 403 });
  clearAutomationRuntimeNonceCache();
});
