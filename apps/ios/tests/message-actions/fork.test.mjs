import test from 'node:test';
import assert from 'node:assert/strict';
import {
  forkableTurn,
  forkTurnRejectReason,
} from '../../../../packages/cloud-runtime/src/runtime/fork-session.ts';
import { conversationCopyRange } from '../../../../packages/cloud-runtime/src/protocol/conversation-markdown.ts';
const turn = {
  id: 'answer',
  role: 'assistant',
  finished: true,
  acpTurnId: 'provider-turn',
};
const meta = {
  machineId: 'm',
  agentConfigId: 'a',
  cliType: 'builtin',
  agentType: 'codex',
};
const cap = { provenance: 'runtime', sessionFork: true };
test('fork selects an exact completed provider turn', () => {
  assert.equal(forkableTurn([turn], meta, cap, 'answer'), true);
  assert.equal(forkTurnRejectReason([turn], meta, cap, 'answer'), null);
});
test('fork refuses unavailable providers and invalid targets with typed reasons', () => {
  for (const [history, m, c, id, options, expected] of [
    [
      [{ ...turn, finished: false }],
      meta,
      cap,
      'answer',
      undefined,
      'turn_unavailable',
    ],
    [
      [turn],
      { ...meta, isArchived: true },
      cap,
      'answer',
      undefined,
      'archived',
    ],
    [[turn], meta, {}, 'answer', undefined, 'unsupported_provider'],
    [
      [turn],
      meta,
      { provenance: 'runtime', sessionFork: false },
      'answer',
      undefined,
      'unsupported_provider',
    ],
    [[turn], meta, cap, 'missing', undefined, 'turn_unavailable'],
    [
      [{ ...turn, acpTurnId: '' }],
      meta,
      cap,
      'answer',
      undefined,
      'turn_unavailable',
    ],
    [[turn], meta, cap, 'answer', { readOnly: true }, 'read_only'],
    [[turn], meta, undefined, 'answer', { machineReady: false }, 'not_ready'],
    [undefined, meta, cap, 'answer', undefined, 'not_ready'],
    [[turn], undefined, cap, 'answer', undefined, 'not_ready'],
  ]) {
    assert.equal(forkTurnRejectReason(history, m, c, id, options), expected);
    if (history && m && !options) {
      assert.equal(forkableTurn(history, m, c, id), false);
    }
  }
});

test('conversationCopyRange slices through the exact selected turn and rejects missing boundaries', () => {
  const history = [
    { id: 'u1', role: 'user' },
    { id: 'a1', role: 'assistant' },
    { id: 'u2', role: 'user' },
    { id: 'a2', role: 'assistant' },
  ];
  assert.deepEqual(conversationCopyRange(history), history);
  assert.deepEqual(conversationCopyRange(history, 'a1'), history.slice(0, 2));
  assert.deepEqual(conversationCopyRange(history, 'u1'), history.slice(0, 1));
  assert.throws(
    () => conversationCopyRange(history, 'missing'),
    /copy_boundary_missing/,
  );
});

test('uncertain and concurrent forks never replay the machine write', async () => {
  const { forkOnce } =
    await import('../../../../packages/cloud-runtime/src/runtime/fork-session.ts');
  const attempts = new Map();
  let calls = 0;
  const request = { sourceSessionId: 'source', targetSessionId: 'target' };
  const send = async () => {
    calls++;
    throw Error('lost response');
  };
  assert.deepEqual(
    await forkOnce(attempts, 'workspace:target', request, send),
    { state: 'unknown' },
  );
  assert.deepEqual(
    await forkOnce(attempts, 'workspace:target', request, send),
    { state: 'unknown' },
  );
  assert.equal(calls, 1);
});
test('fork accepts only a reply for its exact source and target', async () => {
  const { forkOnce } =
    await import('../../../../packages/cloud-runtime/src/runtime/fork-session.ts');
  const request = { sourceSessionId: 'source', targetSessionId: 'target' };
  assert.deepEqual(
    await forkOnce(new Map(), 'a', request, async () => ({
      result: { ...request, success: true },
    })),
    { state: 'created' },
  );
  assert.deepEqual(
    await forkOnce(new Map(), 'b', request, async () => ({
      result: { ...request, targetSessionId: 'other', success: true },
    })),
    { state: 'unknown' },
  );
});

test('session action metadata merges field rows and honors deletion', async () => {
  const { sessionActionMeta } =
    await import('../../../../packages/cloud-runtime/src/runtime/fork-session.ts');
  const rows = [
    { key: ['m', 'session-s', 'machineId'], value: 'm' },
    { key: ['m', 'session-s', 'agentConfigId'], value: 'a' },
  ];
  assert.deepEqual(sessionActionMeta(undefined, rows, true), {
    machineId: 'm',
    agentConfigId: 'a',
  });
  assert.deepEqual(
    sessionActionMeta({ machineId: 'old', agentType: 'codex' }, rows, true),
    { machineId: 'm', agentType: 'codex', agentConfigId: 'a' },
  );
  assert.equal(sessionActionMeta({ machineId: 'old' }, rows, false), undefined);
});
