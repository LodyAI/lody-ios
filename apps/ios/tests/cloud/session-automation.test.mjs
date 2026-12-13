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
          title: 'Fixing CI',
          status: 'idle',
          createdAt: '2026-12-01T00:00:00Z',
          autoDelivery: {
            state: 'fix',
            attempt: 2,
            updatedAt: 1700000000500,
          },
        },
      },
      { key: ['e', 'session-s3'], value: true },
      {
        key: ['m', 'session-s3'],
        value: {
          id: 's3',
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
  assert.deepEqual(byId.get('s2')?.autoDelivery, {
    state: 'fix',
    attempt: 2,
    updatedAt: 1700000000500,
  });
  assert.equal(byId.get('s3')?.autoDelivery, undefined);
});

test('sessionAutomationControl paginates encrypted list replies and retries once on stale nonce', async () => {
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
      const ctx = JSON.stringify([
        'session/automation-control',
        'ws-1',
        'm-1',
        's-1',
        p.proof.requestId,
      ]);
      const page1 = !p.operation.after;
      const responseObj = page1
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
                  continuation: { state: 'blocked', reason: 'target_stopped' },
                },
              ],
            },
          };
      const payload = await sealRpcSecret(
        p.responseKey,
        JSON.stringify(responseObj),
        ctx,
      );
      return { type: 'session/automation-control_encrypted', payload };
    },
  });

  assert.equal(handshakeCalls, 1);
  assert.equal(mintedIntents.length, 2);
  assert.equal(result.ok, true);
  assert.equal(result.waits?.length, 2);
  assert.equal(result.waits?.[0]?.id, 'w-1');
  assert.equal(result.waits?.[1]?.continuation?.reason, 'target_stopped');

  // Rotate nonce on the daemon: cached nonce fails once, then refreshes and succeeds.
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
        return {
          type: 'session/automation-control_response',
          sessionId: 's-1',
          success: false,
          error: 'Automation runtime changed',
        };
      }
      return {
        type: 'session/automation-control_response',
        sessionId: 's-1',
        success: true,
        result: { type: 'cancel' },
      };
    },
  });

  assert.equal(handshakeCalls, 2);
  assert.deepEqual(retryResult, { ok: true });
  clearAutomationRuntimeNonceCache();
});

test('automation settings normalize and map to wire format cleanly', () => {
  const normalized = normalizeAutomationSettings({
    recoverCapacity: true,
    archiveAfterMerge: false,
    compactWhenIdle: {
      contextTokens: 300_000,
      cacheTtlMs: 600_000,
      leadTimeMs: 60_000,
    },
    autoDeliver: {
      fixCi: true,
      resolveConflicts: false,
      merge: true,
      mergeMethod: 'squash',
    },
  });
  assert.deepEqual(normalized, {
    recoverCapacity: true,
    archiveAfterMerge: false,
    compactWhenIdleEnabled: true,
    compactWhenIdle: {
      contextTokens: 300_000,
      cacheTtlMs: 600_000,
      leadTimeMs: 60_000,
    },
    autoDeliverEnabled: true,
    autoDeliver: {
      fixCi: true,
      resolveConflicts: false,
      merge: true,
      mergeMethod: 'squash',
    },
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
