import test from 'node:test';
import assert from 'node:assert/strict';
import { openTestSession } from '../helpers.mjs';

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
  let reply = { applied: false, disposition: 'unsupported' };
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
      'not_applied',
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
      'confirming',
      'Unconfirmed intent cannot be duplicated',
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
      'not_applied',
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
      'processing',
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
      text: 'Check this',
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
    assert.equal(row.editText, 'Check this');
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

    // Failed append leaves live replica untouched.
    failAppend = true;
    const failedRemove = await fixture.runtime.manageMessageQueue({
      action: 'remove',
      sessionId: 's1',
      itemId: cidsById[second.id],
    });
    assert.equal(failedRemove.state, 'unknown');
    assert.equal(
      fixture.runtime.projectSession(fixture.server, 'live').queuedMessages
        .length,
      3,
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
