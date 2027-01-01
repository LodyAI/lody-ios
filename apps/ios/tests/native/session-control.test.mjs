import test from 'node:test';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { LoroDoc } from 'loro-crdt/base64';
import { prepareInput } from '../../../../packages/cloud-runtime/src/runtime/queue-operations.ts';
import assert from 'node:assert/strict';
import {
  createMockRoostStreamsServer,
  createRoostFrameProducer,
  openTestSession,
  loadRuntime,
} from '../helpers.mjs';

const vectors = JSON.parse(
  readFileSync(
    new URL(
      '../../../../packages/cloud-runtime/src/protocol/lody-shared/session-input-vectors.json',
      import.meta.url,
    ),
    'utf8',
  ),
);

for (const backend of ['loro', 'roost']) {
  test(
    backend +
      ' WebView binds the same revision, receipt and run as desktop and Rust',
    async () => {
      const { projectSession } = await loadRuntime();
      const doc = new LoroDoc();
      try {
        const {
          receipt: base,
          request,
          history,
          queued,
          historyFingerprint,
        } = vectors;
        const { operationId, inputId, revisionId } = base;
        const { command, operationId: _, ...scope } = request;
        const { ownedRevision } = prepareInput(
          { ...scope, historyBackend: backend },
          {
            ...command,
            historyBackend: backend,
          },
        );
        assert.equal(
          ownedRevision,
          backend === 'loro' ? revisionId : vectors.roostRevision,
        );
        const reply = {
          id: 'assistant-active',
          role: 'assistant',
          userTurnId: inputId,
          status: 'handled',
          items: [],
          finished: true,
        };
        doc.getList('inputQueue').push(queued);
        const heads = doc.getMap('inputQueueHeads'),
          claims = doc.getMap('inputQueueClaims'),
          receipts = doc.getMap('inputQueueReceipts');
        for (const e of vectors.events) {
          const user = {
            ...history,
            queueRevisionId: e.changedRevision ? queued.revisionId : revisionId,
          };
          heads.set(inputId, e.missingHead ? 'next' : operationId);
          claims.set(revisionId, e.missingClaim ? 'other' : operationId);
          if (e.missingReceipt) receipts.delete(operationId);
          else
            receipts.set(operationId, {
              ...base,
              ...(e.destinationId && { destinationId: e.destinationId }),
              ...(e.state && { state: e.state }),
              ...(e.outcome && { outcome: e.outcome }),
              ...(e.delivery && {
                delivery: { historyFingerprint, ...e.delivery },
              }),
            });
          if (backend === 'loro') {
            const list = doc.getList('history');
            if (list.length) list.delete(0, list.length);
            list.push(user);
            list.push(reply);
          }
          doc.commit();
          const projected = projectSession(
            doc,
            'live',
            undefined,
            undefined,
            undefined,
            backend === 'roost' ? [user, reply] : undefined,
          );
          const row = projected.entries.find((r) => r.id === inputId);
          assert.equal(row.inputRevision, user.queueRevisionId, e.name);
          assert.deepEqual(
            {
              inputResult: row.inputResult ?? null,
              delivery: row.delivery ?? null,
              delivered: row.delivered ?? false,
              status: row.status === history.status ? null : row.status,
            },
            e.want,
            e.name,
          );
          assert.deepEqual(
            projected.queuedMessages.map((r) => r.cid),
            [queued.revisionId],
            e.name,
          );
        }
      } finally {
        doc.free();
      }
    },
  );
}

const send = {
  sessionId: 's1',
  machineId: 'm1',
  userId: 'u1',
  text: 'Next',
  cliType: 'builtin',
  agentType: 'codex',
};
const control = { sessionId: 's1', machineId: 'm1', turnId: 'active-reply' };

test('queue controls preserve identity, attachments and FIFO; stale and uncertain requests never replay', async () => {
  let reply = {
    applied: false,
    disposition: 'unsupported',
    recoveryOwned: true,
  };
  let appendFails = false;
  let rpcFails = false;
  const requests = [];
  const fixture = await openTestSession({
    failAppend: () => appendFails,
    onRpc: async (request) => {
      requests.push(request);
      if (rpcFails) throw new Error('reply_stream_lost');
      if (request.method === 'session/steer') {
        const { userTurnId, inputConfig } = request.params;
        const raw = fixture.server.toJSON();
        assert.equal(
          raw.history.filter((entry) => entry.id === userTurnId).length,
          1,
        );
        assert.equal(
          raw.history.find((entry) => entry.id === userTurnId).status,
          'pending_apply',
        );
        assert.ok(
          !raw.mq.some((item) => item.userTurnId === userTurnId),
          'Queue transfer must be durable before RPC',
        );
        assert.equal(inputConfig.inputBlocks[1].fileName, 'queued.txt');
      }
      return { result: reply };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const first = await fixture.runtime.sendTurn(send);
    const second = await fixture.runtime.sendTurn({
      ...send,
      text: 'Steer this',
      attachmentBlocks: [
        {
          type: 'file',
          fileId: 'file-1',
          fileName: 'queued.txt',
          mimeType: 'text/plain',
          sizeBytes: 12,
          transport: 'r2',
          sha256: 'fixture-sha',
          textPreview: true,
          uploadedAt: 1,
        },
      ],
    });
    assert.equal(
      (
        await fixture.runtime.controlTurn({
          ...control,
          action: 'steer',
          messageId: second.id,
        })
      ).state,
      'waiting',
    );
    const waiting = fixture.runtime
      .projectSession(fixture.server, 'live')
      .entries.find((entry) => entry.id === second.id);
    assert.equal(
      waiting.status,
      'pending_apply',
      'Unconfirmed steer retains its history position',
    );
    assert.equal(
      waiting.delivery,
      'unknown',
      'Durable intent alone does not establish an in-flight RPC on reopen',
    );
    // The CLI confirms non-delivery by returning this same history turn to pending.
    const requeue = async () => {
      const pending = fixture.server.getList('history').get(1);
      pending.set('status', 'pending');
      fixture.server.commit();
      await fixture.pushUpdate();
    };
    await requeue();
    const requeued = fixture.runtime
      .projectSession(fixture.server, 'live')
      .entries.find((entry) => entry.id === second.id);
    assert.equal(requeued.status, 'pending');
    assert.equal(requeued.delivery, 'waiting');
    assert.equal(
      requeued.status,
      'pending',
      'A requeued steer waits for ordinary dispatch instead of a retry',
    );
    rpcFails = true;
    const lost = await fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: second.id,
    });
    assert.equal(
      lost.state,
      'unknown',
      'A lost reply after the durable write is not an error: the machine owns the turn',
    );
    assert.equal(lost.reason, 'reply_stream_lost');
    rpcFails = false;
    await requeue();
    reply = { applied: true };
    assert.equal(
      (
        await fixture.runtime.controlTurn({
          ...control,
          action: 'steer',
          messageId: second.id,
        })
      ).state,
      'applied',
    );
    assert.equal(requests.length, 3);
    assert.equal(requests[0].method, 'session/steer');
    assert.equal(requests[0].params.expectedTurnId, 'active-reply');
    assert.equal(requests[0].params.userTurnId, second.id);
    requests.splice(1, 1);
    let projection = fixture.runtime.projectSession(fixture.server, 'live');
    assert.equal(
      projection.entries.find((entry) => entry.id === second.id).status,
      'pending_apply',
      'An RPC receipt cannot rewrite shared execution history',
    );
    assert.deepEqual(
      fixture.server.toJSON().mq.map((item) => item.userTurnId),
      [first.id],
    );
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        action: 'steer',
        messageId: second.id,
      }),
      /message_not_queued/,
    );
    reply = { success: true };
    assert.equal(
      (await fixture.runtime.controlTurn({ ...control, action: 'stop' })).state,
      'stopped',
    );
    assert.deepEqual(requests[2].params, {
      sessionId: 's1',
      turnId: 'active-reply',
    });
    assert.deepEqual(
      fixture.server.toJSON().mq.map((item) => item.userTurnId),
      [first.id],
      'Stop must leave the queue available for the machine to consume',
    );
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        turnId: 'old-reply',
        action: 'stop',
      }),
      /stale_turn/,
    );
    appendFails = true;
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        action: 'steer',
        messageId: first.id,
      }),
      /steer_unconfirmed/,
    );
    assert.equal(
      requests.length,
      3,
      'Unconfirmed durable write must not reach RPC',
    );
    const appends = fixture.appends.length;
    appendFails = false;
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        action: 'steer',
        messageId: first.id,
      }),
      /message_not_queued/,
    );
    assert.equal(
      fixture.appends.length,
      appends,
      'Uncertain steer must not replay on retry',
    );
    projection = fixture.runtime.projectSession(fixture.server, 'live');
    assert.equal(
      projection.entries.find((entry) => entry.id === first.id).status,
      'queued',
    );
  } finally {
    fixture.close();
  }
});

test('interrupt guidance keeps the row only in the queue with steering state and clears cleanly on cancel or failure', async () => {
  let cancelResult = { success: true };
  let cancelCalls = 0;
  const fixture = await openTestSession({
    onRpc: async (request) => {
      assert.equal(request.method, 'session/cancel');
      cancelCalls += 1;
      const queued = fixture.server.toJSON().mq;
      assert.equal(queued.length, 1);
      assert.equal(queued[0].acpSessionConfig._lodySteerTarget, undefined);
      assert.equal(queued[0].acpSessionConfig._lodySteerMode, undefined);
      assert.equal(
        fixture.server.toJSON().lodySteerLinks?.[queued[0].userTurnId],
        undefined,
      );
      return { result: cancelResult };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const queued = await fixture.runtime.sendTurn(send);
    // A failed cancel clears steering state immediately without polluting mq or history.
    cancelResult = { success: false };
    const clearedEmit = fixture.nextEmit(
      (snapshot) =>
        snapshot.queuedMessages?.length === 1 &&
        snapshot.queuedMessages[0].steering !== true &&
        snapshot.queuedMessages[0].canSteer === true,
    );
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        action: 'steer',
        messageId: queued.id,
        interrupt: true,
      }),
      /steer_unconfirmed/,
    );
    let latest = await clearedEmit;
    assert.equal(
      latest.entries.find((e) => e.id === queued.id).status,
      'queued',
    );
    assert.equal(
      latest.entries.find((e) => e.id === queued.id).delivery,
      undefined,
    );
    assert.equal(latest.queuedMessages?.length, 1);
    assert.equal(latest.queuedMessages[0].steering, undefined);
    assert.equal(latest.queuedMessages[0].canSteer, true);

    // A successful cancel marks the queue row as steering without duplicating a transcript bubble.
    cancelResult = { success: true };
    const steeringEmit = fixture.nextEmit(
      (snapshot) =>
        snapshot.queuedMessages?.length === 1 &&
        snapshot.queuedMessages[0].steering === true,
    );
    const result = await fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: queued.id,
      interrupt: true,
    });
    assert.equal(result.state, 'applied');
    assert.equal(cancelCalls, 2);
    latest = await steeringEmit;
    assert.equal(
      latest.entries.find((e) => e.id === queued.id).status,
      'queued',
      'Interrupt-steer must not project a duplicate pending_apply bubble in the transcript',
    );
    assert.equal(
      latest.entries.find((e) => e.id === queued.id).delivery,
      undefined,
    );
    assert.equal(
      latest.entries.find((e) => e.id === 'active-reply').holdOpen,
      undefined,
    );
    assert.equal(latest.queuedMessages?.length, 1);
    assert.equal(latest.queuedMessages[0].id, queued.id);
    assert.equal(latest.queuedMessages[0].steering, true);
    assert.equal(latest.queuedMessages[0].canSteer, false);
    assert.equal(fixture.server.toJSON().mq.length, 1);

    // When the CLI finishes the canceled turn and promotes mq[0] to history,
    // the queue clears and the promoted turn stays an ordinary independent turn.
    fixture.server.getList('history').delete(0, 1);
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: true,
      items: [],
    });
    fixture.server.getMovableList('mq').delete(0, 1);
    fixture.server.getList('history').push({
      id: queued.id,
      role: 'user',
      status: 'processing',
      finished: true,
      items: [{ type: 'text', text: send.text }],
      inputConfig: { prompt: send.text },
    });
    fixture.server.getList('history').push({
      id: 'next-reply',
      role: 'assistant',
      userTurnId: queued.id,
      finished: true,
      items: [{ type: 'text', text: 'Done' }],
    });
    fixture.server.commit();
    latest = await fixture.pushUpdate();
    assert.equal(latest.queuedMessages, undefined);
    const promoted = latest.entries.find((e) => e.id === queued.id);
    assert.equal(promoted.status, 'processing');
    assert.equal(promoted.delivery, undefined);
    assert.equal(promoted.executionId, undefined);
    assert.equal(
      latest.entries.find((e) => e.id === 'next-reply').executionId,
      undefined,
    );
  } finally {
    fixture.close();
  }
});

test('interrupt acknowledgement without completion restores the same queued action', async (t) => {
  const fixture = await openTestSession({
    onRpc: async ({ method, params }) => {
      assert.equal(method, 'session/cancel');
      assert.equal(params.pauseInbox, false);
      assert.equal(params.turnId, control.turnId);
      return { result: { success: true } };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: control.turnId,
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const queued = await fixture.runtime.sendTurn(send);
    const request = {
      ...control,
      action: 'steer',
      messageId: queued.id,
      interrupt: true,
    };
    await assert.rejects(
      fixture.runtime.controlTurn({ ...request, turnId: 'old' }),
      /stale_turn/,
    );
    const now = Date.now();
    t.mock.timers.enable({ apis: ['Date'], now });
    const steering = fixture.nextEmit(
      (snapshot) => snapshot.queuedMessages?.[0]?.steering === true,
    );
    assert.equal((await fixture.runtime.controlTurn(request)).state, 'applied');
    await steering;
    t.mock.timers.tick(5000);
    const latest = await fixture.pushUpdate();
    assert.equal(latest.queuedMessages?.[0]?.canSteer, true);
    assert.equal(latest.queuedMessages?.[0]?.id, queued.id);
    assert.equal(fixture.server.toJSON().history.length, 1);
  } finally {
    fixture.close();
  }
});

test('interrupt steering a paused non-head row moves and unpauses it without creating a duplicate bubble, and Stop clears steering', async () => {
  const rpcCalls = [];
  const fixture = await openTestSession({
    onRpc: async (request) => {
      rpcCalls.push(request);
      return { result: { success: true } };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const first = await fixture.runtime.sendTurn({ ...send, text: 'First' });
    const second = await fixture.runtime.sendTurn({ ...send, text: 'Second' });
    const mq = fixture.server.getMovableList('mq');
    mq.get(0).set('paused', true);
    mq.get(1).set('paused', true);
    fixture.server.commit();
    await fixture.pushUpdate();

    const resendId = `queue-resend:${second.id}`;
    const steeringEmit = fixture.nextEmit(
      (snapshot) =>
        snapshot.queuedMessages?.length === 2 &&
        snapshot.queuedMessages[0].id === resendId &&
        snapshot.queuedMessages[0].steering === true,
    );
    const result = await fixture.runtime.controlTurn(
      {
        ...control,
        action: 'steer',
        messageId: second.id,
        interrupt: true,
      },
      { supportsOperationInbox: true },
    );
    assert.equal(result.state, 'applied');
    assert.equal(rpcCalls[0].method, 'session/cancel');
    assert.equal(rpcCalls[0].params.pauseInbox, false);

    let latest = await steeringEmit;
    assert.equal(latest.queuedMessages[0].id, resendId);
    assert.equal(latest.queuedMessages[0].paused, undefined);
    assert.equal(latest.queuedMessages[0].steering, true);
    assert.equal(latest.queuedMessages[0].canSteer, false);
    assert.equal(latest.queuedMessages[1].id, first.id);
    assert.equal(latest.queuedMessages[1].paused, true);
    assert.equal(
      latest.entries.find((e) => e.id === resendId).status,
      'queued',
    );
    assert.equal(fixture.server.toJSON().lodySteerLinks?.[resendId], undefined);

    const stoppedEmit = fixture.nextEmit(
      (snapshot) =>
        snapshot.queuedMessages?.length === 2 &&
        snapshot.queuedMessages[0].steering !== true,
    );
    const stopped = await fixture.runtime.controlTurn({
      ...control,
      action: 'stop',
    });
    assert.equal(stopped.state, 'stopped');
    latest = await stoppedEmit;
    assert.equal(latest.queuedMessages[0].steering, undefined);
    assert.equal(latest.queuedMessages[0].canSteer, true);
  } finally {
    fixture.close();
  }
});

test('interrupting a non-head queued message fails without changing its display or persistence', async () => {
  const fixture = await openTestSession({
    onRpc: () => {
      throw new Error('Unexpected RPC');
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    await fixture.runtime.sendTurn(send);
    const second = await fixture.runtime.sendTurn({ ...send, text: 'Second' });
    await assert.rejects(
      fixture.runtime.controlTurn({
        ...control,
        action: 'steer',
        interrupt: true,
        messageId: second.id,
      }),
      /message_not_first/,
    );
    const raw = fixture.runtime.docSnapshot();
    assert.equal(raw.lodySteerLinks?.[second.id], undefined);
    assert.equal(
      fixture.runtime
        .projectSession(fixture.server, 'live')
        .entries.find((e) => e.id === second.id).status,
      'queued',
    );
  } finally {
    fixture.close();
  }
});

test('queuedMessages projects cid, attachments, quotes, paused, editing lock and frozen run config', async () => {
  const fixture = await openTestSession();
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const sent = await fixture.runtime.sendTurn({
      ...send,
      text: 'Check @spec.md',
      modelId: 'gpt-5',
      modeId: 'plan',
      reasoningEffort: 'high',
      quotes: [{ id: 'q1', text: 'quoted snippet', comment: 'looks good' }],
      attachmentBlocks: [
        {
          type: 'file',
          fileId: 'file-1',
          fileName: 'spec.md',
          mimeType: 'text/markdown',
          sizeBytes: 42,
          transport: 'r2',
          sha256: 'abc',
          textPreview: true,
          uploadedAt: 1,
        },
      ],
    });
    assert.equal(sent.state, 'queued');
    const projection = fixture.runtime.projectSession(fixture.server, 'live');
    assert.equal(projection.queuedMessages?.length, 1);
    const row = projection.queuedMessages[0];
    assert.ok(row.cid.startsWith('cid:'));
    assert.equal(row.id, sent.id);
    assert.equal(row.editText, 'Check @spec.md');
    assert.deepEqual(
      row.references.map(({ kind, target, start, end }) => [
        kind,
        target,
        row.displayText.slice(start, end),
      ]),
      [
        ['file', 'spec.md', '@spec.md'],
        ['message_quote', 'q1', 'quoted snippet'],
      ],
    );
    assert.equal(row.quotes?.length, 1);
    assert.equal(row.quotes[0].text, 'quoted snippet');
    assert.equal(row.quotes[0].comment, 'looks good');
    assert.equal(row.attachments.length, 1);
    assert.equal(row.attachments[0].editId, 'kept:0');
    assert.equal(row.attachments[0].fileName, 'spec.md');
    assert.equal(row.runConfig?.modelId, 'gpt-5');
    assert.equal(row.runConfig?.modeId, 'plan');
    assert.equal(row.runConfig?.effort, 'high');
    assert.equal(row.canSteer, true);
  } finally {
    fixture.close();
  }
});

const queueHost = { machineId: 'm1', userId: 'u1', current: () => true };
const queueId = 'b06ff8ab-7dcc-47b3-824e-e6fa4083947c';
const v1 = 'qr1:' + 'a'.repeat(64);
const v2 = 'qr1:' + 'b'.repeat(64);
function sorted(value) {
  if (Array.isArray(value)) return value.map(sorted);
  if (!value || typeof value !== 'object') return value;
  return Object.fromEntries(
    Object.keys(value)
      .sort()
      .map((key) => [key, sorted(value[key])]),
  );
}

function queueDigest(req, roost = false) {
  const { command } = req.params;
  const params =
    command.action === 'remove' && command.leaseId === undefined
      ? { ...req.params, command: { ...command, leaseId: null } }
      : req.params;
  return createHash('sha256')
    .update(JSON.stringify(['w1', roost, sorted(params)]))
    .digest('hex');
}
const queueReply = (req, receipt) => ({
  result: {
    type: 'session/queue-operation_response',
    sessionId: 's1',
    receipt: {
      operationId: req.params.operationId,
      action: req.params.command.action,
      fingerprint: queueDigest(req),
      sourceFingerprint: 'c'.repeat(64),
      ...(req.params.command.action === 'save'
        ? {
            sourceRevisionId: req.params.command.revisionId,
          }
        : {}),
      ...receipt,
    },
  },
});

for (const historyBackend of ['loro', 'roost']) {
  test(
    historyBackend +
      ' owned dispatch keeps one exact storage command through loss and observes late verdicts without replay',
    async () => {
      const requests = [];
      const roostServer =
        historyBackend === 'roost' ? createMockRoostStreamsServer() : undefined;
      const fixture = await openTestSession({
        target:
          historyBackend === 'roost'
            ? { backend: 'roost', machineId: 'm1', protocolSupported: true }
            : { backend: 'loro' },
        roostServer,
        markDispatch: async () => {
          throw new Error('client cannot publish an owned input');
        },
        onRpc: async (req) => {
          requests.push(req);
          if (requests.length === 1) throw new Error('lost before storage');
          const fingerprint = queueDigest(req, historyBackend === 'roost');
          const revisionId = 'qr1:' + fingerprint;
          const reply = queueReply(req, {
            fingerprint,
            revisionId,
            state: 'claimed',
            inputId: queueId,
            destinationId: queueId,
            expectedTurnId: 'assistant-old',
          });
          const { receipt } = reply.result;
          fixture.server
            .getMap('inputQueueHeads')
            .set(queueId, receipt.operationId);
          fixture.server
            .getMap('inputQueueClaims')
            .set(revisionId, receipt.operationId);
          fixture.server
            .getMap('inputQueueReceipts')
            .set(receipt.operationId, receipt);
          fixture.server.commit();
          throw new Error('storage ACK lost');
        },
      });
      try {
        const host = { ...queueHost, ownsInput: () => true };
        const request = {
          ...send,
          queueHost: host,
          id: queueId,
          guide: true,
          steerTarget: 'assistant-old',
          text: '$reference',
          modelId: 'original',
          attachmentBlocks: [
            {
              type: 'file',
              fileId: 'uploaded',
              fileName: 'test.md',
              mimeType: 'text/markdown',
              transport: 'r2',
              sha256: 'abc',
              textPreview: true,
              uploadedAt: 1,
              sizeBytes: 25,
            },
          ],
        };
        const prepared = await fixture.runtime.sendTurn(
          request,
          async () => 'expanded once',
        );
        assert.equal(prepared.state, 'prepared');
        assert.equal(requests.length, 0);
        const { ownedRequest, ownedRevision } = prepared;
        const old = JSON.parse(ownedRequest);
        assert.equal(old.command.expectedTurnId, 'assistant-old');
        assert.equal(old.command.body.acpSessionConfig.prompt, 'expanded once');
        const changed = JSON.parse(ownedRequest);
        changed.command.body.task = 'changed before the first write';
        for (const invalid of [
          { ownedRequest },
          { ownedRevision },
          { ownedRequest: JSON.stringify(changed), ownedRevision },
        ]) {
          const denied = await fixture.runtime.sendTurn({
            ...request,
            ...invalid,
          });
          assert.equal(denied.state, 'not_sent');
          assert.equal(denied.reason, 'input_owner_changed');
        }
        await assert.rejects(
          fixture.runtime.actOnPendingInput(
            's1',
            queueId,
            'retry',
            () => ({
              userId: 'u1',
              machineId: 'm1',
              queueHost: host,
              historyBackend,
            }),
            {
              ownedRequest: JSON.stringify(changed),
              ownedRevision,
              readOnly: false,
              steerTarget: request.steerTarget,
            },
          ),
          /input_owner_changed/,
        );
        assert.equal(requests.length, 0);
        const sent = await fixture.runtime.sendTurn(
          {
            ...request,
            ownedRequest,
            ownedRevision,
            modelId: 'changed',
            attachmentBlocks: undefined,
          },
          async () => 'wrong',
        );
        assert.equal(sent.state, 'unknown');
        assert.equal(requests.length, 1);
        const inspect = (
          readOnly,
          queueHost = host,
          steerTarget = request.steerTarget,
          raw = ownedRequest,
        ) =>
          fixture.runtime.actOnPendingInput(
            's1',
            queueId,
            'retry',
            () => ({
              userId: 'u1',
              machineId: 'm1',
              queueHost,
              historyBackend,
            }),
            { ownedRequest: raw, ownedRevision, readOnly, steerTarget },
          );
        assert.deepEqual(await inspect(true), { state: 'pending' });
        await assert.rejects(
          inspect(false, { ...host, ownsInput: () => false }),
        );
        await assert.rejects(inspect(false, host, 'assistant-new'));
        assert.equal(requests.length, 1);
        await assert.rejects(inspect(false));
        const rpc = requests[0];
        assert.equal(rpc.method, 'session/queue-operation');
        assert.deepEqual(requests[1].params, rpc.params);
        assert.equal(
          rpc.params.command.body.acpSessionConfig.inputBlocks[1].fileId,
          'uploaded',
        );
        assert.equal(
          rpc.params.command.body.acpSessionConfig.modelId,
          'original',
        );
        assert.equal(rpc.params.command.historyBackend, historyBackend);
        assert.deepEqual(await inspect(false), { state: 'steer_confirming' });
        const receipts = fixture.server.getMap('inputQueueReceipts');
        const op = 'dispatch:' + queueId;
        const r = receipts.get(op);
        const delivery = {
          executionId: 'assistant-old',
          generation: 4,
          historyFingerprint: 'e'.repeat(64),
        };
        receipts.set(op, {
          ...r,
          state: 'queue_consumed',
          outcome: 'applied',
          delivery: {
            ...delivery,
            executionId: 'assistant-new',
            phase: 'applied',
          },
        });
        fixture.server.commit();
        await assert.rejects(inspect(true));
        receipts.set(op, {
          ...r,
          state: 'queue_consumed',
          outcome: 'delivery-unknown',
          delivery: { ...delivery, phase: 'unknown' },
        });
        fixture.server.commit();
        assert.deepEqual(await inspect(true), { state: 'steer_unknown' });
        assert.deepEqual(await inspect(false), { state: 'steer_unknown' });
        // In an independent recovery snapshot the original Steer was
        // refused, and the subsequent ordinary submission lost its ACK.
        receipts.set(op, {
          ...r,
          state: 'queue_consumed',
          outcome: 'not-applied',
          delivery: {
            executionId: 'assistant-' + queueId,
            historyFingerprint: delivery.historyFingerprint,
            phase: 'unknown',
          },
        });
        fixture.server.commit();
        assert.deepEqual(await inspect(false), { state: 'delivery_unknown' });
        const different = JSON.parse(ownedRequest);
        different.command.body.acpSessionConfig.inputBlocks[1].fileId = 'other';
        await assert.rejects(
          inspect(false, host, request.steerTarget, JSON.stringify(different)),
        );
        assert.equal(requests.length, 2);
        assert.equal(fixture.server.getList('history').length, 0);
        assert.equal(fixture.server.getMovableList('mq').length, 0);
        if (roostServer) assert.equal(roostServer.postedBatches.length, 0);
      } finally {
        fixture.close();
      }
    },
  );
}

test('owned dispatch cannot downgrade on an owner change or acknowledge a different body', async () => {
  const fixture = await openTestSession({
    onRpc: async (req) =>
      queueReply(req, {
        state: 'claimed',
        inputId: queueId,
        destinationId: queueId,
        revisionId: v1,
      }),
  });
  try {
    const host = { ...queueHost, ownsInput: () => true };
    const args = { ...send, id: queueId, queueHost: host };
    const prepared = await fixture.runtime.sendTurn(args);
    assert.equal(prepared.state, 'prepared');
    const request = {
      ...args,
      ownedRequest: prepared.ownedRequest,
      ownedRevision: prepared.ownedRevision,
    };
    const stale = await fixture.runtime.sendTurn({
      ...request,
      queueHost: undefined,
    });
    assert.equal(stale.state, 'unknown');
    assert.equal(fixture.server.getList('history').length, 0);
    const frozen = JSON.parse(prepared.ownedRequest);
    assert.equal(frozen.command.expectedTurnId, undefined);
    assert.equal(frozen.operationId, 'dispatch:' + queueId);
    // The RPC answers for the same input ID but for a different immutable request.
    const conflict = await fixture.runtime.sendTurn(request);
    assert.equal(conflict.state, 'unknown');
    assert.equal(fixture.server.getList('inputQueue').length, 0);
    assert.equal(fixture.server.getList('history').length, 0);
  } finally {
    fixture.close();
  }
});

test('ordinary storage is not execution and a reply cannot settle another revision', async () => {
  const receipts = [];
  let prepared;
  const fixture = await openTestSession({
    onRpc: async (req) => {
      assert.equal(req.method, 'session/queue-operation');
      const revisionId = prepared.ownedRevision;
      const reply = queueReply(req, {
        state: 'claimed',
        inputId: queueId,
        destinationId: queueId,
        fingerprint: revisionId.slice(4),
        revisionId,
      });
      const receipt = reply.result.receipt;
      receipts.push(receipt);
      fixture.server
        .getMap('inputQueueHeads')
        .set(queueId, receipt.operationId);
      fixture.server
        .getMap('inputQueueClaims')
        .set(revisionId, receipt.operationId);
      fixture.server
        .getMap('inputQueueReceipts')
        .set(receipt.operationId, receipt);
      fixture.server.commit();
      return reply;
    },
  });
  try {
    const host = { ...queueHost, ownsInput: () => true };
    const args = { ...send, id: queueId, queueHost: host };
    prepared = await fixture.runtime.sendTurn(args);
    assert.match(prepared.ownedRevision, /^qr1:[a-f0-9]{64}$/);
    const result = await fixture.runtime.sendTurn({
      ...args,
      ownedRequest: prepared.ownedRequest,
      ownedRevision: prepared.ownedRevision,
    });
    assert.equal(result.state, 'accepted');
    const read = () =>
      fixture.runtime.actOnPendingInput(
        's1',
        queueId,
        'retry',
        () => ({
          userId: 'u1',
          machineId: 'm1',
          queueHost: host,
          historyBackend: 'loro',
        }),
        {
          ownedRequest: prepared.ownedRequest,
          ownedRevision: prepared.ownedRevision,
          readOnly: true,
        },
      );
    assert.deepEqual(await read(), { state: 'accepted' });
    const history = fixture.server.getList('history');
    const snap = () =>
      fixture.runtime
        .projectSession(fixture.server, 'live')
        .entries.find((e) => e.id === queueId);
    const entry = {
      id: queueId,
      userId: 'u1',
      role: 'user',
      items: [{ type: 'text', text: 'Next' }],
      status: 'prepared',
    };
    const r = receipts[0],
      map = fixture.server.getMap('inputQueueReceipts');
    const delivery = {
      historyFingerprint: '3'.repeat(64),
      executionId: 'assistant-' + queueId,
      phase: 'unknown',
    };
    map.set(r.operationId, { ...r, state: 'queue_consumed', delivery });
    history.push({ ...entry, queueRevisionId: v1 });
    history.push({
      id: 'assistant-' + queueId,
      role: 'assistant',
      userTurnId: queueId,
      items: [],
      finished: true,
    });
    fixture.server.commit();
    assert.equal(snap().inputRevision, v1);
    assert.equal(snap().inputResult, undefined);
    history.delete(0, 1);
    history.insert(0, { ...entry, queueRevisionId: prepared.ownedRevision });
    fixture.server.commit();
    assert.equal(snap().inputResult, 'delivery_unknown');
    assert.equal(snap().status, 'delivery_unknown');
    assert.deepEqual(await read(), { state: 'delivery_unknown' });
    map.set(r.operationId, {
      ...r,
      state: 'queue_consumed',
      delivery: { ...delivery, phase: 'submitting', terminal: 'handled' },
    });
    fixture.server.commit();
    assert.deepEqual(await read(), { state: 'settled' });
    assert.equal(snap().inputRevision, prepared.ownedRevision);
    assert.equal(snap().inputResult, 'settled');
    assert.equal(snap().status, 'handled');
    assert.equal(receipts.length, 1);
  } finally {
    fixture.close();
  }
});

test('host queue rejects a stale move even if a peer only changed the order', async () => {
  const third = 'qr1:' + 'c'.repeat(64);
  const before = [v1, v2, third];
  const afterPeer = [third, v1, v2];
  const list = () => fixture.server.getList('inputQueue');
  const order = () =>
    list()
      .toJSON()
      .map((row) => row.revisionId);
  const fixture = await openTestSession({
    onRpc: async (req) => {
      const { expected, ordered } = req.params.command;
      if (!expected || order().some((id, i) => id !== expected[i]))
        return queueReply(req, { state: 'rejected', outcome: 'order_changed' });
      const rows = list().toJSON();
      list().delete(0, rows.length);
      for (const id of ordered)
        list().push(rows.find((row) => row.revisionId === id));
      fixture.server.commit();
      await fixture.pushUpdate();
      return queueReply(req, { state: 'accepted' });
    },
  });
  try {
    for (const revisionId of afterPeer)
      list().push({
        sessionId: 's1',
        workspaceId: 'w1',
        machineId: 'm1',
        userId: 'u1',
        inputId: 'input-' + before.indexOf(revisionId),
        revisionId,
        paused: false,
        timestamp: '2026-10-21T12:33:00.000Z',
        body: { task: 'queued', acpSessionConfig: {} },
      });
    fixture.server.commit();
    await fixture.pushUpdate();
    const move = (expectedIds) =>
      fixture.runtime.manageMessageQueue(
        {
          action: 'reorder',
          sessionId: 's1',
          expectedIds,
          orderedIds: [v2, v1, third],
        },
        undefined,
        undefined,
        undefined,
        undefined,
        queueHost,
      );
    assert.equal((await move(before)).state, 'rejected');
    assert.equal((await move(undefined)).state, 'rejected');
    assert.deepEqual(order(), afterPeer);
    assert.equal((await move(afterPeer)).state, 'ok');
    assert.deepEqual(order(), [v2, v1, third]);
  } finally {
    fixture.close();
  }
});

test('host queue saves only the leased revision and a stale Steer never edits the replacement', async () => {
  let lease, v1, v2;
  const fixture = await openTestSession({
    onRpc: async (req) => {
      const { command, operationId } = req.params;
      const list = fixture.server.getList('inputQueue');
      if (req.method !== 'session/queue-operation')
        throw new Error('unexpected direct RPC');
      const row = list.get(0);
      switch (command.action) {
        case 'enqueue':
          v1 = 'qr1:' + queueDigest(req);
          assert.equal(operationId, 'enqueue:' + queueId);
          assert.equal(
            fixture.server.getMap('inputQueueOffers').get(queueId),
            undefined,
          );
          list.push({
            sessionId: 's1',
            workspaceId: 'w1',
            machineId: 'm1',
            inputId: queueId,
            userId: 'u1',
            revisionId: v1,
            paused: false,
            timestamp: '2026-10-21T12:33:00.000Z',
            body: command.body,
          });
          break;
        case 'lock':
          assert.equal(command.revisionId, v1);
          lease = command.leaseId;
          break;
        case 'save':
          v2 = 'qr1:' + queueDigest(req);
          assert.equal(command.leaseId, lease);
          assert.equal(command.revisionId, v1);
          list.delete(0, 1);
          list.push({ ...row, revisionId: v2, body: command.body });
          break;
        default:
          throw new Error('cannot consume stale input');
      }
      fixture.server.commit();
      await fixture.pushUpdate();
      return queueReply(req, {
        state: 'accepted',
        inputId: queueId,
        revisionId: command.action === 'save' ? v2 : v1,
      });
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const request = { ...send, id: queueId, queue: true, queueHost };
    const prepared = await fixture.runtime.sendTurn(request);
    assert.equal(prepared.state, 'prepared');
    assert.equal(fixture.server.getList('inputQueue').length, 0);
    const sent = await fixture.runtime.sendTurn({
      ...request,
      ownedRequest: prepared.ownedRequest,
      ownedRevision: prepared.ownedRevision,
    });
    assert.equal(prepared.ownedRevision, v1);
    assert.deepEqual(sent, { id: queueId, state: 'queued', revisionId: v1 });
    const project = () =>
      fixture.runtime.projectSession(fixture.server, 'live').queuedMessages;
    const first = project()[0];
    assert.equal(first.cid, v1);
    assert.equal(first.revision, v1.slice(4));
    const manage = (action, args = {}) =>
      fixture.runtime.manageMessageQueue(
        { action, sessionId: 's1', itemId: v1, ...args },
        undefined,
        undefined,
        undefined,
        undefined,
        queueHost,
      );
    assert.equal((await manage('lock')).state, 'ok');
    const saved = await manage('save', {
      userId: 'u1',
      machineId: 'm1',
      text: 'replacement',
      retainedIds: [],
    });
    assert.deepEqual(saved, { state: 'ok', revisionId: v2 });
    assert.equal(project()[0].cid, v2);
    assert.equal(project()[0].editText, 'replacement');
    // Keep the raw queue fact across both a Roost window and an indexed
    // Loro page. The native reader may still need it for an incomplete row.
    const prior = {
      id: queueId,
      role: 'user',
      userId: 'u1',
      status: 'handled',
      queueRevisionId: v1,
      items: [{ type: 'text', text: 'prior' }],
    };
    const history = fixture.server.getList('history');
    history.push(prior);
    fixture.server.commit();
    for (const override of [undefined, [prior]]) {
      const window = (start) =>
        fixture.runtime.projectSession(
          fixture.server,
          'live',
          undefined,
          undefined,
          undefined,
          override,
          undefined,
          start,
        );
      const page = window(0);
      const row = page.entries.filter((entry) => entry.id === queueId);
      assert.equal(row.length, 1);
      assert.equal(row[0].inputRevision, v1);
      assert.equal(row[0].inputResult, undefined);
      assert.equal(page.queuedMessages[0].cid, v2);
      const shortened = window(2);
      assert.equal(shortened.queuedMessages[0].editText, 'replacement');
      assert.ok(!shortened.entries.some((entry) => entry.id === queueId));
    }
    history.delete(history.length - 1, 1);
    fixture.server.commit();
    const late = await fixture.runtime.controlTurn(
      {
        ...control,
        action: 'steer',
        messageId: queueId,
        queueSourceCid: first.cid,
        queueSourceRevision: first.revision,
      },
      { queueHost },
    );
    assert.equal(late.state, 'not_applied');
    assert.equal((await manage('remove')).state, 'gone');
    const down = await fixture.runtime.manageMessageQueue({
      action: 'remove',
      sessionId: 's1',
      itemId: v2,
    });
    assert.equal(down.state, 'rejected');
    assert.equal(fixture.server.getMovableList('mq').length, 0);
    assert.deepEqual(
      project().map((item) => item.editText),
      ['replacement'],
    );
    assert.equal(fixture.server.getList('history').length, 1);
  } finally {
    fixture.close();
  }
});

test('host queue keeps a save unconfirmed for a mismatched receipt or missing attachment', async () => {
  let response;
  const attachment = {
    type: 'file',
    fileName: 'origin.txt',
    fileId: 'reference',
    storageSessionId: 's1',
    sha256: 'd'.repeat(64),
    textPreview: false,
    uploadedAt: 10,
    mimeType: 'text/plain',
    sizeBytes: 7,
    transport: 'r2',
  };
  const fixture = await openTestSession({
    onRpc: async (req) => {
      const cmd = req.params.command;
      if (cmd.action === 'lock')
        return queueReply(req, {
          state: 'accepted',
          inputId: queueId,
          revisionId: v1,
        });
      assert.equal(cmd.action, 'save');
      assert.deepEqual(cmd.body.acpSessionConfig.inputBlocks[0], attachment);
      return queueReply(req, {
        state: 'accepted',
        inputId: queueId,
        revisionId: 'qr1:' + queueDigest(req),
        ...response,
      });
    },
  });
  try {
    const list = fixture.server.getList('inputQueue');
    list.push({
      sessionId: 's1',
      workspaceId: 'w1',
      machineId: 'm1',
      inputId: queueId,
      userId: 'u1',
      revisionId: v1,
      paused: false,
      timestamp: '2026-10-21T12:33:00.000Z',
      body: {
        task: 'original',
        acpSessionConfig: { prompt: 'original', inputBlocks: [attachment] },
      },
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const project = () =>
      fixture.runtime.projectSession(fixture.server, 'live').queuedMessages[0];
    assert.deepEqual(project().attachments, [
      { ...attachment, editId: 'kept:0' },
    ]);
    const manage = (action, overrides = {}) =>
      fixture.runtime.manageMessageQueue(
        { action, sessionId: 's1', itemId: v1, ...overrides },
        undefined,
        undefined,
        undefined,
        undefined,
        queueHost,
      );
    assert.equal((await manage('lock')).state, 'ok');
    const save = (retainedIds) =>
      manage('save', {
        userId: 'u1',
        machineId: 'm1',
        text: 'edited',
        retainedIds,
      });
    for (const ids of [['kept:1'], ['kept:0', 'kept:0']]) {
      assert.deepEqual(await save(ids), {
        state: 'rejected',
        reason: 'missing_attachment',
      });
    }
    for (response of [
      { inputId: 'other' },
      { state: 'claimed' },
      { sourceRevisionId: 'qr1:' + 'e'.repeat(64) },
      { operationId: 'different' },
      { fingerprint: v2.slice(4), revisionId: v2 },
      { sourceFingerprint: undefined },
      { revisionId: 'qr1:' + 'e'.repeat(64) },
    ]) {
      assert.equal((await save(['kept:0'])).state, 'unknown');
      assert.equal(project().cid, v1);
    }
    const claimed = { ...list.get(0), claim: 'auto:' + v1 };
    list.delete(0, 1);
    list.push(claimed);
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.equal(project().id, queueId);
    assert.equal(project().canSteer, false);
    assert.equal(fixture.server.getList('history').length, 0);
  } finally {
    fixture.close();
  }
});

test('an older marker-only enqueue requires an owner fence and never retries on mq', async () => {
  const fixture = await openTestSession({
    onRpc: async (req) => {
      assert.deepEqual(req.params.command, {
        action: 'resolveEnqueue',
        inputId: queueId,
      });
      return queueReply(req, {
        state: 'accepted',
        outcome: 'not_saved',
        inputId: queueId,
      });
    },
  });
  try {
    const request = { ...send, id: queueId, queue: true, queueHost };
    fixture.server.getMap('inputQueueOffers').set(queueId, {
      workspaceId: 'w1',
      sessionId: 's1',
      machineId: 'm1',
      userId: 'u1',
      backend: 'loro',
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const recover = (host, readOnly) =>
      fixture.runtime.actOnPendingInput(
        's1',
        queueId,
        'retry',
        () => ({ userId: 'u1', machineId: 'm1', queueHost: host }),
        { readOnly },
      );
    assert.deepEqual(await recover(queueHost, true), { state: 'pending' });
    assert.deepEqual(await recover(undefined, false), { state: 'pending' });
    assert.equal(
      (await fixture.runtime.sendTurn({ ...request, queueHost: undefined }))
        .state,
      'unknown',
    );
    assert.deepEqual(await recover(queueHost, false), { state: 'terminal' });
    assert.equal(fixture.server.getMovableList('mq').length, 0);
    assert.equal(fixture.server.getList('history').length, 0);
  } finally {
    fixture.close();
  }
});

for (const historyBackend of ['loro', 'roost']) {
  test(
    historyBackend +
      ' lost enqueue replies recover only the original version, including after consumption',
    async () => {
      const roost = historyBackend === 'roost';
      const roostServer = roost ? createMockRoostStreamsServer() : undefined;
      const producer = roost
        ? await createRoostFrameProducer('w1', 's1', 111)
        : undefined;
      const fixture = await openTestSession({
        target: roost
          ? { backend: 'roost', machineId: 'm1', protocolSupported: true }
          : { backend: 'loro' },
        roostServer,
        onRpc: async (req) => {
          const fp = queueDigest(req, roost);
          assert.equal(req.params.command.action, 'enqueue');
          assert.equal(
            req.params.command.body.acpSessionConfig.prompt,
            send.text,
          );
          if (!stored) {
            stored = fp;
            return { error: { message: 'lost' } };
          }
          assert.equal(fp, stored);
          return queueReply(req, {
            state: 'accepted',
            inputId: queueId,
            fingerprint: fp,
            revisionId: 'qr1:' + fp,
          });
        },
      });
      let stored;
      try {
        const request = { ...send, id: queueId, queue: true, queueHost };
        const prepared = await fixture.runtime.sendTurn(request);
        assert.equal(prepared.state, 'prepared');
        const { ownedRequest, ownedRevision: v1 } = prepared;
        assert.equal(stored, undefined);
        const frozen = { ownedRequest, ownedRevision: v1 };
        assert.equal(
          (
            await fixture.runtime.sendTurn({
              ...request,
              ...frozen,
              text: 'changed',
            })
          ).state,
          'unknown',
        );
        assert.equal(
          fixture.server.getMap('inputQueueOffers').get(queueId),
          undefined,
        );
        assert.deepEqual(
          await fixture.runtime.actOnPendingInput(
            's1',
            queueId,
            'retry',
            () => ({
              userId: 'u1',
              machineId: 'm1',
              queueHost,
              historyBackend,
            }),
            frozen,
          ),
          { state: 'queued', revisionId: v1 },
        );
        const inspect = async (source) => {
          fixture.server.commit();
          await fixture.pushUpdate();
          return fixture.runtime.actOnPendingInput(
            's1',
            queueId,
            'retry',
            () => ({
              userId: 'u1',
              machineId: 'm1',
              historyBackend,
              queueHost,
            }),
            { readOnly: true, ...(source ?? frozen) },
          );
        };
        const list = fixture.server.getList('inputQueue');
        const heads = fixture.server.getMap('inputQueueHeads');
        const receipts = fixture.server.getMap('inputQueueReceipts');
        const op = 'enqueue:' + queueId;
        const row = {
          sessionId: 's1',
          workspaceId: 'w1',
          machineId: 'm1',
          inputId: queueId,
          userId: 'u1',
          revisionId: v1,
          paused: false,
          timestamp: '2026-10-21T12:33:00.000Z',
          body: { task: send.text, acpSessionConfig: { prompt: send.text } },
        };
        list.push(row);
        assert.deepEqual(await inspect(), { state: 'pending' });
        heads.set(queueId, op);
        receipts.set(op, {
          action: 'enqueue',
          operationId: op,
          state: 'accepted',
          inputId: queueId,
          revisionId: v1,
          fingerprint: v1.slice(4),
          sourceFingerprint: 'c'.repeat(64),
        });
        assert.deepEqual(await inspect(), { state: 'queued', revisionId: v1 });
        list.delete(0, 1);
        list.push({ ...row, revisionId: v2 });
        assert.deepEqual(await inspect(), { state: 'pending' });
        list.delete(0, 1);
        const history = fixture.server.getList('history');
        const entry = {
          role: 'user',
          id: queueId,
          userId: 'u1',
          status: 'handled',
          queueRevisionId: v2,
        };
        if (roost) {
          const visible = fixture.nextEmit((page) =>
            page.entries.some(
              (e) => e.id === queueId && e.inputRevision === v1,
            ),
          );
          roostServer.appendItems(
            await producer.acceptTurn({
              ...entry,
              timestamp: row.timestamp,
              finished: true,
              items: [{ itemId: 't', type: 'text', text: send.text }],
              queueRevisionId: v1,
            }),
          );
          await visible;
        } else {
          history.push(entry);
          assert.deepEqual(await inspect(), { state: 'pending' });
          history.delete(0, 1);
          history.push({ ...entry, queueRevisionId: v1 });
        }
        assert.deepEqual(await inspect(), { state: 'pending' });
        const source = {
          queueSourceId: queueId,
          queueSourceRevision: v1.slice(4),
          queueSourceCid: v1,
          steerTarget: 'active-reply',
          queueOperationId: 'tap',
        };
        const claim = 'auto:' + v1;
        heads.set(queueId, claim);
        fixture.server.getMap('inputQueueClaims').set(v1, claim);
        const automatic = {
          action: 'automatic',
          operationId: claim,
          state: 'queue_consumed',
          inputId: queueId,
          destinationId: queueId,
          revisionId: v1,
          fingerprint: 'b'.repeat(64),
          sourceFingerprint: v1.slice(4),
          delivery: {
            phase: 'submitting',
            historyFingerprint: 'd'.repeat(64),
            executionId: 'assistant-' + queueId,
            terminal: 'handled',
          },
        };
        receipts.set(claim, automatic);
        assert.deepEqual(await inspect(), { state: 'settled', revisionId: v1 });
        assert.deepEqual(await inspect(source), { state: 'settled' });

        const { delivery, ...receipt } = automatic;
        const steer = {
          ...receipt,
          operationId: 'tap',
          action: 'steer',
          expectedTurnId: source.steerTarget,
          outcome: 'applied',
        };
        fixture.server.getMap('inputQueueClaims').set(v1, 'tap');
        receipts.set('tap', steer);
        heads.set(queueId, 'tap');
        assert.deepEqual(await inspect(source), { state: 'pending' });
        receipts.set('tap', {
          ...steer,
          delivery: {
            phase: 'applied',
            executionId: source.steerTarget,
            generation: 1,
            historyFingerprint: delivery.historyFingerprint,
          },
        });
        heads.delete(queueId);
        assert.deepEqual(await inspect(source), { state: 'pending' });
        heads.set(queueId, claim);
        assert.deepEqual(await inspect(source), { state: 'pending' });
        heads.set(queueId, 'tap');
        assert.deepEqual(await inspect(source), { state: 'steer_applied' });
        const sendTap = {
          ...source,
          steerTarget: undefined,
          queueOperationId: 'send-tap',
        };
        assert.deepEqual(await inspect(sendTap), { state: 'pending' });
        const applied = receipts.get('tap');
        receipts.set('tap', {
          ...applied,
          delivery: { ...applied.delivery, terminal: 'handled' },
        });
        assert.deepEqual(await inspect(sendTap), { state: 'settled' });
        assert.deepEqual(
          await inspect({ ...source, steerTarget: 'other-reply' }),
          { state: 'pending' },
        );
      } finally {
        await fixture.close();
        await producer?.close();
      }
    },
  );
}

test('a versioned Roost turn arriving during the empty queue read still needs its control receipt', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 112);
  let promote;
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    beforeBootstrap: async () => {
      const run = promote;
      promote = undefined;
      await run?.();
    },
  });
  try {
    const visible = fixture.nextEmit((page) =>
      page.entries.some((e) => e.id === queueId && e.inputRevision === v1),
    );
    promote = async () => {
      roostServer.appendItems(
        await producer.acceptTurn({
          id: queueId,
          role: 'user',
          userId: 'u1',
          status: 'handled',
          timestamp: '2026-10-21T12:33:00.000Z',
          queueRevisionId: v1,
          finished: true,
          items: [{ itemId: 't', type: 'text', text: send.text }],
        }),
      );
      await visible;
    };
    const result = await fixture.runtime.actOnPendingInput(
      's1',
      queueId,
      'retry',
      () => ({
        userId: 'u1',
        machineId: 'm1',
        historyBackend: 'roost',
        queueHost,
      }),
      { readOnly: true },
    );
    await visible;
    assert.deepEqual(result, { state: 'pending' });
  } finally {
    await fixture.close();
    await producer.close();
  }
});

test('host queue restores the draft only after the owner rejects this exact attempt', async () => {
  const fixture = await openTestSession();
  try {
    const list = fixture.server.getList('inputQueue');
    const receipts = fixture.server.getMap('inputQueueReceipts');
    const offer = 'enqueue:' + queueId;
    fixture.server.getMap('inputQueueHeads').set(queueId, offer);
    receipts.set(offer, {
      operationId: offer,
      state: 'accepted',
      action: 'enqueue',
      inputId: queueId,
      revisionId: v1,
      fingerprint: v1.slice(4),
      sourceFingerprint: 'c'.repeat(64),
    });
    list.push({
      sessionId: 's1',
      workspaceId: 'w1',
      machineId: 'm1',
      inputId: queueId,
      userId: 'u1',
      revisionId: v1,
      paused: false,
      timestamp: '2026-10-21T12:33:00.000Z',
      body: { task: 'original', acpSessionConfig: { prompt: 'original' } },
    });
    const inspect = (operationId, steerTarget = 'active-reply') =>
      fixture.runtime.actOnPendingInput(
        's1',
        queueId,
        'retry',
        () => ({ userId: 'u1', machineId: 'm1', queueHost }),
        {
          queueSourceId: queueId,
          queueSourceRevision: v1.slice(4),
          queueSourceCid: v1,
          queueOperationId: operationId,
          steerTarget,
          readOnly: true,
        },
      );
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.deepEqual(await inspect('attempt'), { state: 'pending' });
    receipts.set('attempt', {
      action: 'steer',
      operationId: 'attempt',
      state: 'rejected',
      outcome: 'locked',
      fingerprint: 'd'.repeat(64),
      revisionId: v1,
      inputId: queueId,
      expectedTurnId: 'active-reply',
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.deepEqual(await inspect('another'), { state: 'pending' });
    assert.deepEqual(await inspect('attempt', 'next'), { state: 'pending' });
    assert.deepEqual(await inspect('attempt'), { state: 'queued' });
    assert.equal(list.length, 1);
    assert.equal(fixture.server.getList('history').length, 0);
  } finally {
    fixture.close();
  }
});

test('host queue handoff requires the exact history revision, even if a competing automatic claim won', async () => {
  const fixture = await openTestSession();
  const op = 'auto:' + v1;
  try {
    const entry = {
      role: 'user',
      id: queueId,
      userId: 'u1',
      status: 'prepared',
      queueRevisionId: v2,
    };
    fixture.server.getList('history').push(entry);
    fixture.server.getMap('inputQueueClaims').set(v1, op);
    fixture.server.getMap('inputQueueHeads').set(queueId, op);
    fixture.server.getMap('inputQueueReceipts').set(op, {
      action: 'automatic',
      delivery: { phase: 'ready', historyFingerprint: 'd'.repeat(64) },
      operationId: op,
      state: 'queue_consumed',
      inputId: queueId,
      destinationId: queueId,
      revisionId: v1,
      fingerprint: 'b'.repeat(64),
      sourceFingerprint: 'a'.repeat(64),
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const inspect = () =>
      fixture.runtime.actOnPendingInput(
        's1',
        queueId,
        'retry',
        () => ({ userId: 'u1', machineId: 'm1', queueHost }),
        {
          queueSourceId: queueId,
          queueSourceRevision: v1.slice(4),
          queueSourceCid: v1,
          steerTarget: 'active-reply',
          readOnly: true,
        },
      );
    assert.deepEqual(await inspect(), { state: 'pending' });
    fixture.server.getList('history').delete(0, 1);
    fixture.server.getList('history').push({ ...entry, queueRevisionId: v1 });
    fixture.server.commit();
    await fixture.pushUpdate();
    assert.deepEqual(await inspect(), { state: 'accepted' });
    assert.equal(fixture.server.getList('history').length, 1);
  } finally {
    fixture.close();
  }
});

test('manageMessageQueue supports reorder, lock/unlock, in-place save, remove, and idle/paused send', async () => {
  let failAppend = false;
  const dispatched = [];
  const fixture = await openTestSession({
    failAppend: () => failAppend,
    onRpc: async (request) => {
      if (request.method === 'session/dispatch-turn') {
        dispatched.push(request.params);
        return { result: { accepted: true } };
      }
      return { result: { success: true } };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();
    const first = await fixture.runtime.sendTurn({
      ...send,
      text: 'First task',
      modelId: 'model-a',
      attachmentBlocks: [
        {
          type: 'file',
          fileId: 'file-a',
          fileName: 'a.txt',
          mimeType: 'text/plain',
          sizeBytes: 10,
          transport: 'r2',
          sha256: 'sha-a',
          textPreview: true,
          uploadedAt: 1,
        },
      ],
    });
    const second = await fixture.runtime.sendTurn({
      ...send,
      text: 'Second task',
      modelId: 'model-b',
    });
    const third = await fixture.runtime.sendTurn({
      ...send,
      text: 'Third task',
      modelId: 'model-c',
    });

    const initial = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    assert.deepEqual(
      initial.map((item) => item.id),
      [first.id, second.id, third.id],
    );
    const cidsById = Object.fromEntries(
      initial.map((item) => [item.id, item.cid]),
    );

    // Reorder: move third to top -> [third, first, second], preserving LoroMap $cids.
    const reordered = await fixture.runtime.manageMessageQueue({
      action: 'reorder',
      sessionId: 's1',
      orderedIds: [cidsById[third.id], cidsById[first.id], cidsById[second.id]],
    });
    assert.equal(reordered.state, 'ok');
    const afterReorder = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    assert.deepEqual(
      afterReorder.map((item) => item.id),
      [third.id, first.id, second.id],
    );
    assert.equal(afterReorder[0].cid, cidsById[third.id]);
    assert.equal(afterReorder[1].cid, cidsById[first.id]);

    // Lock and unlock first item.
    const locked = await fixture.runtime.manageMessageQueue({
      action: 'lock',
      sessionId: 's1',
      itemId: cidsById[first.id],
    });
    assert.equal(locked.state, 'ok');
    const afterLock = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    const lockedRow = afterLock.find((item) => item.id === first.id);
    assert.equal(lockedRow.isEditing, true);
    assert.equal(typeof lockedRow.editingStartedAt, 'number');
    assert.equal(lockedRow.canSteer, false);

    const unlocked = await fixture.runtime.manageMessageQueue({
      action: 'unlock',
      sessionId: 's1',
      itemId: cidsById[first.id],
    });
    assert.equal(unlocked.state, 'ok');
    const afterUnlock = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    const unlockedRow = afterUnlock.find((item) => item.id === first.id);
    assert.equal(unlockedRow.isEditing, undefined);
    assert.equal(unlockedRow.editingStartedAt, undefined);

    // Save edited content in place (keeping position & $cid, dropping original attachment, updating config).
    await fixture.runtime.manageMessageQueue({
      action: 'lock',
      sessionId: 's1',
      itemId: cidsById[first.id],
    });
    const emptySave = await fixture.runtime.manageMessageQueue({
      action: 'save',
      sessionId: 's1',
      itemId: cidsById[first.id],
      userId: 'u2',
      text: '   ',
      retainedIds: [],
    });
    assert.equal(emptySave.state, 'rejected');
    assert.equal(emptySave.reason, 'empty_message');

    const saved = await fixture.runtime.manageMessageQueue({
      action: 'save',
      sessionId: 's1',
      itemId: cidsById[first.id],
      userId: 'u2',
      userName: 'Alice',
      text: 'Updated first task',
      retainedIds: [],
      configChanged: true,
      modelId: 'model-x',
      modeId: 'code',
    });
    assert.equal(saved.state, 'ok');
    const afterSave = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    assert.deepEqual(
      afterSave.map((item) => item.id),
      [third.id, first.id, second.id],
    );
    const savedRow = afterSave[1];
    assert.equal(savedRow.cid, cidsById[first.id]);
    assert.equal(savedRow.task, 'Updated first task');
    assert.equal(savedRow.userId, 'u2');
    assert.equal(savedRow.userName, 'Alice');
    assert.equal(savedRow.isEditing, undefined);
    assert.equal(savedRow.attachments.length, 0);
    assert.equal(savedRow.runConfig?.modelId, 'model-x');
    assert.equal(savedRow.runConfig?.modeId, 'code');

    // Delete from the editor without unlocking. A failed write must retain the lease and order.
    const editLock = await fixture.runtime.manageMessageQueue({
      action: 'lock',
      sessionId: 's1',
      itemId: cidsById[second.id],
    });
    assert.equal(editLock.state, 'ok');
    failAppend = true;
    const failedRemove = await fixture.runtime.manageMessageQueue({
      action: 'remove',
      sessionId: 's1',
      itemId: cidsById[second.id],
    });
    assert.equal(failedRemove.state, 'unknown');
    const afterFailure = fixture.runtime.projectSession(
      fixture.server,
      'live',
    ).queuedMessages;
    assert.equal(afterFailure[2].isEditing, true);
    assert.deepEqual(
      afterFailure.map((item) => item.cid),
      afterReorder.map((item) => item.cid),
    );
    failAppend = false;

    // Remove second item, then removing again returns gone.
    const removed = await fixture.runtime.manageMessageQueue({
      action: 'remove',
      sessionId: 's1',
      itemId: cidsById[second.id],
    });
    assert.equal(removed.state, 'ok');
    const removedAgain = await fixture.runtime.manageMessageQueue({
      action: 'remove',
      sessionId: 's1',
      itemId: cidsById[second.id],
    });
    assert.equal(removedAgain.state, 'gone');
    assert.deepEqual(
      fixture.runtime
        .projectSession(fixture.server, 'live')
        .queuedMessages.map((i) => i.id),
      [third.id, first.id],
    );

    // Mark third item paused and send it explicitly while idle.
    const mq = fixture.server.getMovableList('mq');
    mq.get(0).set('paused', true);
    fixture.server.getList('history').delete(0, 1);
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: true,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();

    const sentPaused = await fixture.runtime.manageMessageQueue({
      action: 'send',
      sessionId: 's1',
      machineId: 'm1',
      itemId: cidsById[third.id],
      userId: 'u1',
    });
    assert.equal(sentPaused.state, 'ok');
    assert.equal(dispatched.length, 1);
    assert.equal(dispatched[0].userTurnId, `queue-resend:${third.id}`);
    assert.deepEqual(
      fixture.runtime
        .projectSession(fixture.server, 'live')
        .queuedMessages.map((i) => i.id),
      [first.id],
    );
  } finally {
    fixture.close();
  }
});

test('respondPermission re-validates requestId and remote outcome inside staging lock', async () => {
  let appendGate;
  let appendStarted;
  const fixture = await openTestSession({
    afterAppend: async (url) => {
      if (url.endsWith(':s:s1') && appendGate) {
        appendStarted?.resolve();
        await appendGate.promise;
      }
    },
  });
  try {
    const historyList = fixture.server.getList('history');
    const entry = historyList.pushContainer(
      new (await import('loro-crdt/base64')).LoroMap(),
    );
    const { LoroList, LoroMap } = await import('loro-crdt/base64');
    entry.set('id', 'active-reply');
    entry.set('role', 'assistant');
    entry.set('finished', false);
    const itemsList = entry.setContainer('items', new LoroList());
    const addTool = (itemId, requestId) => {
      const tool = itemsList.pushContainer(new LoroMap());
      tool.set('toolCallId', itemId);
      tool.set('type', 'tool_call');
      const req = tool.setContainer('permissionRequest', new LoroMap());
      req.set('requestId', requestId);
      req.set('options', [
        { optionId: 'allow', kind: 'allow_once' },
        { optionId: 'reject', kind: 'reject_once' },
      ]);
      return req;
    };
    const req1 = addTool('tool-1', 'r1');
    const req2 = addTool('tool-2', 'r-conflict');
    fixture.server.commit();
    await fixture.pushUpdate();

    // Case A: While staging lock is held by a sendTurn append, remote replaces r1 with r2.
    appendGate = Promise.withResolvers();
    appendStarted = Promise.withResolvers();
    const blockingSend = fixture.runtime.sendTurn({
      ...send,
      text: 'Hold lock A',
    });
    await appendStarted.promise;

    const staleReplyPromise = fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'active-reply',
      itemId: 'tool-1',
      requestId: 'r1',
      optionId: 'allow',
    });

    // Mutate remote permission request from r1 -> r2 while respondPermission is queued.
    req1.set('requestId', 'r2');
    fixture.server.commit();
    await fixture.pushUpdate();

    // Release blocking sendTurn; respondPermission must see r2 and return stale without writing outcome.
    const gateA = appendGate;
    appendGate = undefined;
    gateA.resolve();
    await blockingSend;

    const staleReply = await staleReplyPromise;
    assert.deepEqual(staleReply, { state: 'stale' });
    const reqAfterStale =
      fixture.server.toJSON().history[0].items[0].permissionRequest;
    assert.equal(reqAfterStale.requestId, 'r2');
    assert.equal(reqAfterStale.outcome, undefined);

    // Case B: While staging lock is held, remote writes a reject outcome on r-conflict.
    appendGate = Promise.withResolvers();
    appendStarted = Promise.withResolvers();
    const blockingSend2 = fixture.runtime.sendTurn({
      ...send,
      text: 'Hold lock B',
    });
    await appendStarted.promise;

    const conflictReplyPromise = fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'active-reply',
      itemId: 'tool-2',
      requestId: 'r-conflict',
      optionId: 'allow',
    });

    req2.set('outcome', { outcome: 'selected', optionId: 'reject' });
    fixture.server.commit();
    await fixture.pushUpdate();

    const gateB = appendGate;
    appendGate = undefined;
    gateB.resolve();
    await blockingSend2;

    const conflictReply = await conflictReplyPromise;
    assert.deepEqual(conflictReply, { state: 'conflict' });
    assert.deepEqual(
      fixture.server.toJSON().history[0].items[1].permissionRequest.outcome,
      { outcome: 'selected', optionId: 'reject' },
    );
  } finally {
    fixture.close();
  }
});

test('steer re-locates queue index inside staging lock after remote mq reorder', async () => {
  let appendGate;
  let appendStarted;
  const fixture = await openTestSession({
    afterAppend: async (url) => {
      if (url.endsWith(':s:s1') && appendGate) {
        appendStarted?.resolve();
        await appendGate.promise;
      }
    },
    onRpc: async () => ({ result: { applied: true } }),
  });
  try {
    const { LoroList, LoroMap } = await import('loro-crdt/base64');
    const entry = fixture.server
      .getList('history')
      .pushContainer(new LoroMap());
    entry.set('id', 'active-reply');
    entry.set('role', 'assistant');
    entry.set('finished', false);
    const itemsList = entry.setContainer('items', new LoroList());
    const tool = itemsList.pushContainer(new LoroMap());
    tool.set('toolCallId', 'tool-hold');
    tool.set('type', 'tool_call');
    const req = tool.setContainer('permissionRequest', new LoroMap());
    req.set('requestId', 'r-hold');
    req.set('options', [{ optionId: 'allow', kind: 'allow_once' }]);
    fixture.server.commit();
    await fixture.pushUpdate();

    const msgA = await fixture.runtime.sendTurn({ ...send, text: 'Msg A' });
    const msgB = await fixture.runtime.sendTurn({ ...send, text: 'Msg B' });

    // Hold the staging lock with respondPermission (which does NOT set state.sending).
    appendGate = Promise.withResolvers();
    appendStarted = Promise.withResolvers();
    const blockingPerm = fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'active-reply',
      itemId: 'tool-hold',
      requestId: 'r-hold',
      optionId: 'allow',
    });
    await appendStarted.promise;

    // Start steering A while it is at index 0.
    const steerPromise = fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: msgA.id,
    });

    // While steer is waiting on the staging lock, remote reorders [A, B] -> [B, A].
    fixture.server.getMovableList('mq').move(0, 1);
    fixture.server.commit();
    await fixture.pushUpdate();

    const gate = appendGate;
    appendGate = undefined;
    gate.resolve();
    await blockingPerm;

    const steered = await steerPromise;
    assert.deepEqual(steered, { state: 'applied' });

    const finalDoc = fixture.server.toJSON();
    const remainingMqIds = finalDoc.mq.map((q) => q.userTurnId);
    const historyIds = finalDoc.history.map((h) => h.id);
    assert.equal(
      remainingMqIds.includes(msgB.id),
      true,
      'B must not be deleted by stale index 0',
    );
    assert.equal(
      remainingMqIds.includes(msgA.id),
      false,
      'A must be removed from mq at its updated index',
    );
    assert.equal(
      historyIds.filter((id) => id === msgA.id).length,
      1,
      'A must appear once in history',
    );
  } finally {
    fixture.close();
  }
});

test('steer display-status append failure leaves live doc clean so subsequent sends have no causal gap', async () => {
  let failDisplayAppend = false;
  let sessionAppendCount = 0;
  const fixture = await openTestSession({
    failAppend: (url) => {
      if (!url.endsWith(':s:s1')) return false;
      sessionAppendCount += 1;
      return failDisplayAppend;
    },
    onRpc: async (request) => {
      if (request.method === 'session/steer') {
        // Fail the redundant display-status append right after RPC confirms delivery.
        failDisplayAppend = true;
        return { result: { applied: true } };
      }
      return { result: { accepted: true } };
    },
  });
  try {
    fixture.server.getList('history').push({
      id: 'active-reply',
      role: 'assistant',
      finished: false,
      items: [],
    });
    fixture.server.commit();
    await fixture.pushUpdate();

    const msgA = await fixture.runtime.sendTurn({ ...send, text: 'Steer A' });
    const steerResult = await fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: msgA.id,
    });
    assert.deepEqual(steerResult, { state: 'applied' });
    assert.equal(failDisplayAppend, true);

    // Re-enable appends and send follow-up message B. If live doc had imported the
    // failed display-status op, B would causally depend on an op missing from server
    // and server would hold B in pending instead of exposing it in mq.
    failDisplayAppend = false;
    const msgB = await fixture.runtime.sendTurn({
      ...send,
      text: 'Followup B',
    });
    assert.equal(msgB.state, 'queued');
    const serverMqIds = fixture.server.toJSON().mq.map((q) => q.userTurnId);
    assert.equal(
      serverMqIds.includes(msgB.id),
      true,
      'Subsequent send B must apply cleanly on server without causal hole',
    );
    assert.ok(sessionAppendCount >= 3);
  } finally {
    fixture.close();
  }
});

test('native steer and interrupt abort inside staging lock when acpSessionConfig attachments change', async () => {
  let appendGate;
  let appendStarted;
  const rpcs = [];
  const fixture = await openTestSession({
    afterAppend: async (url) => {
      if (url.endsWith(':s:s1') && appendGate) {
        appendStarted?.resolve();
        await appendGate.promise;
      }
    },
    onRpc: async (request) => {
      rpcs.push(request);
      return { result: { applied: true, success: true } };
    },
  });
  try {
    const { LoroList, LoroMap } = await import('loro-crdt/base64');
    const entry = fixture.server
      .getList('history')
      .pushContainer(new LoroMap());
    entry.set('id', 'active-reply');
    entry.set('role', 'assistant');
    entry.set('finished', false);
    const itemsList = entry.setContainer('items', new LoroList());
    const addTool = (toolCallId, requestId) => {
      const tool = itemsList.pushContainer(new LoroMap());
      tool.set('toolCallId', toolCallId);
      tool.set('type', 'tool_call');
      const req = tool.setContainer('permissionRequest', new LoroMap());
      req.set('requestId', requestId);
      req.set('options', [{ optionId: 'allow', kind: 'allow_once' }]);
    };
    addTool('tool-hold-1', 'r-hold-1');
    addTool('tool-hold-2', 'r-hold-2');
    fixture.server.commit();
    await fixture.pushUpdate();

    const attachment = {
      type: 'file',
      fileId: 'file-attach',
      fileName: 'secret.txt',
      mimeType: 'text/plain',
      sizeBytes: 12,
      transport: 'r2',
      sha256: 'fixture-sha',
      textPreview: true,
      uploadedAt: 1,
    };
    const msgNative = await fixture.runtime.sendTurn({
      ...send,
      text: 'Same body',
      attachmentBlocks: [attachment],
    });
    const msgInterrupt = await fixture.runtime.sendTurn({
      ...send,
      text: 'Paused body',
      attachmentBlocks: [attachment],
    });
    // Mark second message paused so interrupt path needs queue prep (stageSessionDocWrite).
    fixture.server.getMovableList('mq').get(1).set('paused', true);
    fixture.server.commit();
    await fixture.pushUpdate();

    // 1. Native steer: while queued behind respondPermission, remote strips attachment from acpSessionConfig.
    appendGate = Promise.withResolvers();
    appendStarted = Promise.withResolvers();
    const hold1 = fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'active-reply',
      itemId: 'tool-hold-1',
      requestId: 'r-hold-1',
      optionId: 'allow',
    });
    await appendStarted.promise;

    const nativeSteerPromise = fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: msgNative.id,
    });

    const mq0Config = fixture.server
      .getMovableList('mq')
      .get(0)
      .get('acpSessionConfig');
    mq0Config.set('inputBlocks', [{ type: 'text', text: 'Same body' }]);
    fixture.server.commit();
    await fixture.pushUpdate();

    const gate1 = appendGate;
    appendGate = undefined;
    gate1.resolve();
    await hold1;

    await assert.rejects(nativeSteerPromise, /message_not_queued/);
    assert.equal(rpcs.length, 0, 'No steer RPC may be sent after config edit');
    const afterNative = fixture.server.toJSON();
    assert.equal(
      afterNative.history.some((h) => h.id === msgNative.id),
      false,
      'Stale attachment must not be written into history',
    );
    assert.equal(
      afterNative.mq.some((q) => q.userTurnId === msgNative.id),
      true,
      'Updated queue item must remain in mq',
    );

    // 2. Interrupt steer: while queued behind respondPermission, remote strips attachment from paused item.
    appendGate = Promise.withResolvers();
    appendStarted = Promise.withResolvers();
    const hold2 = fixture.runtime.respondPermission({
      sessionId: 's1',
      entryId: 'active-reply',
      itemId: 'tool-hold-2',
      requestId: 'r-hold-2',
      optionId: 'allow',
    });
    await appendStarted.promise;

    const interruptSteerPromise = fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      interrupt: true,
      messageId: msgInterrupt.id,
    });

    const mq1Config = fixture.server
      .getMovableList('mq')
      .get(1)
      .get('acpSessionConfig');
    mq1Config.set('inputBlocks', [{ type: 'text', text: 'Paused body' }]);
    fixture.server.commit();
    await fixture.pushUpdate();

    const gate2 = appendGate;
    appendGate = undefined;
    gate2.resolve();
    await hold2;

    await assert.rejects(interruptSteerPromise, /message_not_queued/);
    assert.equal(
      rpcs.length,
      0,
      'No cancel RPC may be sent after interrupt target config changed',
    );
    assert.equal(
      fixture.server.toJSON().mq[1].paused,
      true,
      'Paused queue item must stay unmodified when interrupt aborts',
    );
  } finally {
    fixture.close();
  }
});

test('Roost steer aborts without accepting old turn or deleting NEW queue item when edited during receipt append', async () => {
  const roostServer = createMockRoostStreamsServer();
  const producer = await createRoostFrameProducer('w1', 's1', 19);
  roostServer.appendItems(
    await producer.acceptTurn({
      id: 'active-reply',
      role: 'assistant',
      timestamp: '2026-11-01T00:00:01.000Z',
      finished: false,
      items: [],
    }),
  );

  let receiptGate;
  let receiptStarted;
  const rpcs = [];
  const fixture = await openTestSession({
    target: { backend: 'roost', machineId: 'm1', protocolSupported: true },
    roostServer,
    afterAppend: async (url) => {
      if (url.endsWith(':s:s1') && receiptGate) {
        receiptStarted?.resolve();
        await receiptGate.promise;
      }
    },
    onRpc: async (request) => {
      rpcs.push(request);
      return { result: { applied: true } };
    },
  });
  try {
    const queued = await fixture.runtime.sendTurn({ ...send, text: 'old' });
    assert.equal(queued.state, 'queued');
    const postsBefore = roostServer.postedBatches.length;

    // Gate persistRoostControlReceipt's append on :s:s1; while waiting, another
    // peer edits the queued message from 'old' -> 'NEW'.
    receiptGate = Promise.withResolvers();
    receiptStarted = Promise.withResolvers();
    const steerPromise = fixture.runtime.controlTurn({
      ...control,
      action: 'steer',
      messageId: queued.id,
    });
    await receiptStarted.promise;

    const mq0 = fixture.server.getMovableList('mq').get(0);
    mq0.set('task', 'NEW');
    mq0.get('acpSessionConfig').set('prompt', 'NEW');
    mq0
      .get('acpSessionConfig')
      .set('inputBlocks', [{ type: 'text', text: 'NEW' }]);
    fixture.server.commit();
    await fixture.pushUpdate();

    const gate = receiptGate;
    receiptGate = undefined;
    gate.resolve();

    await assert.rejects(steerPromise, /message_not_queued/);
    assert.equal(
      roostServer.postedBatches.length,
      postsBefore,
      'Stale old turn must not be written to Roost history',
    );
    assert.equal(rpcs.length, 0, 'No steer RPC may be sent for stale content');
    const finalMq = fixture.server.toJSON().mq;
    assert.equal(finalMq.length, 1, 'Edited NEW queue item must be preserved');
    assert.equal(finalMq[0].userTurnId, queued.id);
    assert.equal(finalMq[0].task, 'NEW');
  } finally {
    fixture.close();
  }
});
