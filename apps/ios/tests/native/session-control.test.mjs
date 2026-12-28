import test from 'node:test';
import assert from 'node:assert/strict';
import {
  createMockRoostStreamsServer,
  createRoostFrameProducer,
  openTestSession,
} from '../helpers.mjs';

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
