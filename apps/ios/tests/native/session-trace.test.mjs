import test from 'node:test';
import assert from 'node:assert/strict';
import { LoroDoc } from 'loro-crdt/base64';
import { loadRuntime } from '../helpers.mjs';

test('session reads report retries, status changes and the in-flight read on resume', async () => {
  const server = new LoroDoc();
  let reads = 0;
  globalThis.__sessionClient = class {
    async bootstrap() {
      return {
        ok: true,
        result: {
          snapshotOffset: '1',
          nextOffset: '1',
          upToDate: true,
          snapshot: { body: server.export({ mode: 'snapshot' }) },
          updates: [],
        },
      };
    }
    async readOnce() {
      reads += 1;
      if (reads === 1) return { ok: false, result: { code: 'timeout' } };
      return new Promise(() => {});
    }
  };
  const runtime = await loadRuntime();
  const traces = [];
  runtime.setSessionTraceSink((event) => traces.push(event));
  try {
    await runtime.openSession(
      's1',
      'w1',
      async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
      () => {},
      async () => {},
    );
    const deadline = Date.now() + 3000;
    while (reads < 2 && Date.now() < deadline)
      await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(reads, 2, 'The failed long-poll is retried');
    runtime.traceSessionResume();
    runtime.traceStalledReads(Date.now() + 49_000);
    assert.ok(
      !traces.some((trace) => trace.event === 'stalled'),
      'A long-poll inside its timeout is not stalled',
    );
    runtime.traceStalledReads(Date.now() + 51_000);
    runtime.traceStalledReads(Date.now() + 90_000);
    const stalled = traces.filter((trace) => trace.event === 'stalled');
    assert.equal(stalled.length, 1, 'A stalled read is reported once');
    assert.equal(stalled[0].stage, 'poll');
    assert.equal(stalled[0].status, 'syncing');
    const retry = traces.find((trace) => trace.event === 'retry');
    assert.equal(retry.sessionId, 's1');
    assert.equal(retry.stage, 'poll');
    assert.equal(retry.code, 'timeout');
    assert.equal(retry.attempts, 1);
    assert.equal(typeof retry.ageMs, 'number');
    assert.deepEqual(
      traces
        .filter((trace) => trace.event === 'status')
        .map((trace) => [trace.status, trace.code]),
      [
        ['live', undefined],
        ['syncing', 'timeout'],
      ],
    );
    const resume = traces.find((trace) => trace.event === 'resume');
    assert.equal(resume.status, 'syncing');
    assert.equal(resume.stage, 'poll');
    assert.equal(typeof resume.ageMs, 'number');
    for (const trace of traces)
      assert.ok(
        !JSON.stringify(trace).includes('synthetic'),
        'Traces never carry grants',
      );
  } finally {
    runtime.stopSessions();
    delete globalThis.__sessionClient;
  }
});

test('session traces carry concrete sanitized error provenance and details on bootstrap failure', async (t) => {
  const runtime = await loadRuntime();
  const realSetTimeout = globalThis.setTimeout;
  t.mock.method(globalThis, 'setTimeout', (fn, ms, ...args) =>
    realSetTimeout(fn, typeof ms === 'number' && ms >= 500 ? 1 : ms, ...args),
  );
  globalThis.__sessionClient = class {
    constructor() {}
    bootstrap() {
      throw new Error('unexpected_http_bootstrap');
    }
  };
  const traces = [];
  runtime.setSessionTraceSink((event) => traces.push(event));
  let attempts = 0;
  const fakeRepo = {
    workspaceId: 'w1',
    destroyed: () => false,
    getRoomFailure: () => ({
      kind: 'transport',
      code: 'internal_error',
      error: new Error('internal_error'),
      at: Date.now(),
      details: {
        failureKind: 'local_crdt',
        errorSource: 'crdt',
        errorStage: 'crdt_apply',
        errorOp: 'join',
        retryable: false,
        errorName: 'RuntimeError',
        errorDetail: 'join first sync failed: memory access out of bounds',
      },
    }),
    clearRoomFailure: () => {},
    unloadSessionDoc: async () => {},
    joinSessionDoc: async () => ({
      doc: new LoroDoc(),
      subscription: {
        onStatusChange: () => () => {},
        unsubscribe: () => {},
        waitFor: async () => {
          attempts += 1;
          return {
            status: 'error',
            error: Object.assign(
              new Error('Failed to join doc room: internal_error'),
              {
                streamsCode: 'internal_error',
                retryable: false,
                failureKind: 'local-crdt',
                streamsContext: {
                  source: 'crdt',
                  stage: 'crdt_apply',
                  operation: 'join',
                  retryable: false,
                },
              },
            ),
          };
        },
      },
    }),
  };
  runtime.setSessionWorkspaceRepo(() => fakeRepo);
  try {
    await runtime.openSession(
      's-err',
      'w1',
      async () => ({ token: 'synthetic', gatewayBaseUrl: 'https://x.invalid' }),
      () => {},
      async () => {},
    );
    const deadline = Date.now() + 4000;
    while (
      !traces.some(
        (trace) => trace.event === 'status' && trace.status === 'offline',
      ) &&
      Date.now() < deadline
    ) {
      await new Promise((resolve) => realSetTimeout(resolve, 10));
    }
    assert.equal(attempts, 2);
    const retries = traces.filter((trace) => trace.event === 'retry');
    assert.equal(retries.length, 2);
    for (const retry of retries) {
      assert.equal(retry.stage, 'bootstrap');
      assert.equal(retry.code, 'internal_error');
      assert.equal(retry.failureKind, 'local_crdt');
      assert.equal(retry.errorSource, 'crdt');
      assert.equal(retry.errorStage, 'crdt_apply');
      assert.equal(retry.errorOp, 'join');
      assert.equal(retry.retryable, false);
      assert.equal(retry.errorName, 'RuntimeError');
      assert.equal(
        retry.errorDetail,
        'join first sync failed: memory access out of bounds',
      );
    }
    const offline = traces.find(
      (trace) => trace.event === 'status' && trace.status === 'offline',
    );
    assert.ok(offline, 'terminal bootstrap failure emits offline status trace');
    assert.equal(offline.code, 'internal_error');
    assert.equal(offline.failureKind, 'local_crdt');
    assert.equal(offline.errorSource, 'crdt');
    assert.equal(offline.errorStage, 'crdt_apply');
    assert.equal(offline.errorName, 'RuntimeError');
    assert.equal(
      offline.errorDetail,
      'join first sync failed: memory access out of bounds',
    );
  } finally {
    runtime.stopSessions();
    runtime.setSessionWorkspaceRepo(undefined);
    delete globalThis.__sessionClient;
  }
});
