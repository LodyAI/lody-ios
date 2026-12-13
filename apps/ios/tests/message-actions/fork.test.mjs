import test from 'node:test';
import assert from 'node:assert/strict';
import {
  forkOnce,
  forkTurnRejectReason,
  forkWorktreeAvailability,
  mapForkErrorCode,
  sessionActionMeta,
  settleWorktreeFork,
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

test('forkWorktreeAvailability checks runtime capability and project Git worktree eligibility', () => {
  const cap = {
    provenance: 'runtime',
    sessionFork: true,
    sessionForkWorktree: true,
  };
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'github', repoFullName: 'a/b' } },
      cap,
    ),
    'available',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'gitlab', repoFullName: 'a/b' } },
      cap,
    ),
    'available',
  );
  assert.equal(
    forkWorktreeAvailability(
      { isWorktree: true, project: { kind: 'local', localProjectId: 'p1' } },
      cap,
    ),
    'available',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'local', localProjectId: 'p1', useWorktree: true } },
      cap,
    ),
    'available',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'local', localProjectId: 'p1' } },
      cap,
      { git: true },
    ),
    'available',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'local', localProjectId: 'p1' } },
      cap,
      { git: false },
    ),
    'unavailable',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'local', localProjectId: 'p1' } },
      cap,
      undefined,
    ),
    'probe_local_git',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'project-group', groupId: 'g1' } },
      cap,
    ),
    'unavailable',
  );
  assert.equal(forkWorktreeAvailability({}, cap), 'unavailable');
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'github', repoFullName: 'a/b' } },
      { provenance: 'runtime', sessionFork: true, sessionForkWorktree: false },
    ),
    'unavailable',
  );
  assert.equal(
    forkWorktreeAvailability(
      { project: { kind: 'github', repoFullName: 'a/b' } },
      { provenance: 'cached', sessionFork: true, sessionForkWorktree: true },
    ),
    'unavailable',
  );
});

test('mapForkErrorCode maps CLI fork error codes to typed mobile reasons', () => {
  assert.equal(mapForkErrorCode('SOURCE_SESSION_ARCHIVED'), 'archived');
  assert.equal(
    mapForkErrorCode('SOURCE_TURN_NOT_FORKABLE'),
    'turn_unavailable',
  );
  assert.equal(mapForkErrorCode('SOURCE_SESSION_BUSY'), 'turn_unavailable');
  assert.equal(
    mapForkErrorCode('SOURCE_PROJECT_NOT_WORKTREE_CAPABLE', 'new_worktree'),
    'worktree_unavailable',
  );
  assert.equal(
    mapForkErrorCode('SOURCE_HEAD_UNAVAILABLE', 'new_worktree'),
    'worktree_unavailable',
  );
  assert.equal(
    mapForkErrorCode('WORKTREE_CREATE_FAILED', 'new_worktree'),
    'worktree_failed',
  );
  assert.equal(
    mapForkErrorCode('WORKTREE_SETUP_FAILED', 'new_worktree'),
    'worktree_failed',
  );
  assert.equal(mapForkErrorCode('MACHINE_ACCESS_DENIED'), 'read_only');
  assert.equal(
    mapForkErrorCode('ACP_FORK_FAILED', 'new_worktree'),
    'worktree_failed',
  );
  assert.equal(mapForkErrorCode('ACP_FORK_FAILED', 'shared'), undefined);
});

test('worktree fork handles dirty confirmation and async accepted settlement without replaying', async () => {
  const attempts = new Map();
  const baseRequest = {
    sourceSessionId: 'source',
    targetSessionId: 'target',
    targetContext: { kind: 'new-worktree' },
  };
  let calls = 0;
  const dirtyOutcome = await forkOnce(
    attempts,
    'ws:target',
    baseRequest,
    async () => {
      calls++;
      return {
        result: {
          sourceSessionId: 'source',
          targetSessionId: 'target',
          success: false,
          disposition: 'confirmation-required',
          reason: 'SOURCE_WORKTREE_DIRTY',
          error: { code: 'SOURCE_WORKTREE_DIRTY', message: 'Dirty' },
        },
      };
    },
  );
  assert.deepEqual(dirtyOutcome, {
    state: 'confirmation_required',
    reason: 'source_worktree_dirty',
  });
  assert.equal(attempts.has('ws:target'), false);

  const confirmedRequest = {
    sourceSessionId: 'source',
    targetSessionId: 'target',
    targetContext: { kind: 'new-worktree', acknowledgeDirtySource: true },
  };
  const settledOutcome = await forkOnce(
    attempts,
    'ws:target',
    confirmedRequest,
    async () => {
      calls++;
      return {
        result: {
          sourceSessionId: 'source',
          targetSessionId: 'target',
          success: true,
          disposition: 'accepted',
        },
      };
    },
    {
      destination: 'new_worktree',
      awaitAccepted: async () => ({ state: 'created' }),
    },
  );
  assert.deepEqual(settledOutcome, { state: 'created' });
  assert.equal(calls, 2);

  // Subsequent duplicate call returns cached outcome without resending.
  const duplicate = await forkOnce(
    attempts,
    'ws:target',
    confirmedRequest,
    async () => {
      calls++;
      return {
        result: {
          sourceSessionId: 'source',
          targetSessionId: 'target',
          success: true,
        },
      };
    },
  );
  assert.deepEqual(duplicate, { state: 'created' });
  assert.equal(calls, 2);

  // Unexpected confirmation-required after acknowledgeDirtySource fails closed instead of looping.
  const loopGuard = await forkOnce(
    new Map(),
    'ws:loop',
    confirmedRequest,
    async () => ({
      result: {
        sourceSessionId: 'source',
        targetSessionId: 'target',
        success: false,
        disposition: 'confirmation-required',
        reason: 'SOURCE_WORKTREE_DIRTY',
      },
    }),
  );
  assert.deepEqual(loopGuard, { state: 'rejected', reason: 'worktree_failed' });
});

test('settleWorktreeFork resolves on meta arrival, failure receipt, or abort and cleans up watchers', async () => {
  // 1. Meta arrives after subscribe -> created and failure watcher aborted.
  let metaPresent = false;
  let metaListener = null;
  let metaUnsubscribed = false;
  let failureAborted = false;
  let targetPublished = false;
  const controller1 = new AbortController();
  const pending1 = settleWorktreeFork({
    hasTargetMeta: () => metaPresent,
    observeMeta: (cb) => {
      metaListener = cb;
      return () => {
        metaUnsubscribed = true;
      };
    },
    watchFailure: (signal) =>
      new Promise(() => {
        signal.addEventListener('abort', () => {
          failureAborted = true;
        });
      }),
    onTargetReady: () => {
      targetPublished = true;
    },
    signal: controller1.signal,
  });
  metaPresent = true;
  metaListener();
  assert.deepEqual(await pending1, { state: 'created' });
  assert.equal(targetPublished, true);
  assert.equal(metaUnsubscribed, true);
  assert.equal(failureAborted, true);

  // 2. Failure receipt arrives on target doc -> rejected with reason and meta unsubscribed.
  let metaUnsubscribed2 = false;
  let resolveFailure = null;
  const controller2 = new AbortController();
  const pending2 = settleWorktreeFork({
    hasTargetMeta: () => false,
    observeMeta: () => () => {
      metaUnsubscribed2 = true;
    },
    watchFailure: () =>
      new Promise((resolve) => {
        resolveFailure = resolve;
      }),
    signal: controller2.signal,
  });
  resolveFailure('worktree_failed');
  assert.deepEqual(await pending2, {
    state: 'rejected',
    reason: 'worktree_failed',
  });
  assert.equal(metaUnsubscribed2, true);

  // 3. Deadline / abort -> unknown and both watchers cleaned up.
  let metaUnsubscribed3 = false;
  let failureAborted3 = false;
  const controller3 = new AbortController();
  const pending3 = settleWorktreeFork({
    hasTargetMeta: () => false,
    observeMeta: () => () => {
      metaUnsubscribed3 = true;
    },
    watchFailure: (signal) =>
      new Promise(() => {
        signal.addEventListener('abort', () => {
          failureAborted3 = true;
        });
      }),
    signal: controller3.signal,
  });
  controller3.abort();
  assert.deepEqual(await pending3, { state: 'unknown' });
  assert.equal(metaUnsubscribed3, true);
  assert.equal(failureAborted3, true);
});
