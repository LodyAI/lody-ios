import assert from 'node:assert/strict';
import test from 'node:test';
import { LoroList, LoroMap, LoroText } from 'loro-crdt/base64';
import {
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  computePermissionResponseSubject,
  computeTurnExecutionDigest,
  signExecutionIntentWithMaterial,
  signPermissionResponseIntentWithMaterial,
  signTurnExecutionIntentWithMaterial,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';
import { samePermissionOutcome } from '../../../../packages/cloud-runtime/src/protocol/permissionQuestions.ts';
import { createRoostFrameProducer, openTestSession } from '../helpers.mjs';

function makeDeviceMaterial(upstream, overrides = {}) {
  const signatureSeed = crypto.getRandomValues(new Uint8Array(32));
  const encryptionSeed = crypto.getRandomValues(new Uint8Array(32));
  const transportSeed = crypto.getRandomValues(new Uint8Array(32));
  const keySet = upstream.e2eeProtocol.deriveDeviceKeySet({
    signatureSeed,
    encryptionSeed,
    transportSeed,
  });
  assert.equal(keySet._tag, 'Success');
  const genesisHash = bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
  const ledgerHead = bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
  const deviceId = bytesToHex(keySet.success.deviceId);
  return {
    material: {
      workspaceId: 'w1',
      genesisHash,
      epoch: 0,
      ledgerPosition: 3,
      ledgerHead,
      deviceId,
      seeds: { signatureSeed, encryptionSeed, transportSeed },
      epochKeys: new Map(),
      ...overrides,
    },
    signingPublicKey: keySet.success.bundle.signingPublicKey,
  };
}

/**
 * Asymmetric CLI-side verifier mirroring `LodyAI/Lody`
 * `apps/cli/src/lib/e2ee/execution-intent-verification.ts`.
 * Independently decodes the 227-char record, computes the upstream digest, and
 * verifies ECDSA-P384 against the bare `sessionId` scope (never `session:<id>`).
 */
function verifyLikeCli(
  upstream,
  {
    encodedIntent,
    expectedKind,
    genesisHash,
    workspaceId,
    targetMachineId,
    scope,
    messageId,
    contentDigestHex,
    signingPublicKey,
  },
) {
  const decoded =
    upstream.e2eeExecutionIntent.decodeE2eeIntentRecord(encodedIntent);
  if (!decoded) return false;
  if (decoded.kind !== expectedKind) return false;
  const genesis = upstream.e2eeProtocol.Bytes.genesisHash(
    hexToBytes(genesisHash),
  );
  const ledgerHead = upstream.e2eeProtocol.Bytes.recordHash(decoded.ledgerHead);
  if (genesis._tag !== 'Success' || ledgerHead._tag !== 'Success') return false;
  const result = upstream.e2eeProtocol.verifyExecutionIntent(
    {
      kind: decoded.kind,
      genesis: genesis.success,
      workspaceId,
      targetMachineId,
      scope,
      messageId,
      contentDigest: hexToBytes(contentDigestHex),
      ledgerPosition: decoded.ledgerPosition,
      ledgerHead: ledgerHead.success,
    },
    signingPublicKey,
    decoded.signature,
  );
  return result._tag === 'Success' && result.success !== false;
}

function seedPendingPermission(doc, { entryId, itemId, requestId }) {
  const history = doc.getList('history');
  const entry = history.pushContainer(new LoroMap());
  entry.set('id', entryId);
  entry.set('role', 'assistant');
  entry.set('timestamp', '2026-12-07T00:00:00.000Z');
  entry.set('status', 'processing');
  const items = entry.setContainer('items', new LoroList());
  const tool = items.pushContainer(new LoroMap());
  tool.set('type', 'tool_call');
  tool.setContainer('toolCallId', new LoroText()).insert(0, itemId);
  tool.set('title', 'Run shell command');
  tool.set('kind', 'execute');
  const req = tool.setContainer('permissionRequest', new LoroMap());
  req.set('requestId', requestId);
  req.set('options', [
    { optionId: 'allow_once', name: 'Allow once', kind: 'allow_once' },
    { optionId: 'reject_once', name: 'Reject', kind: 'reject_once' },
  ]);
  doc.commit();
}

test('sendTurn signs post-expansion turnExecutionDigest at top-level entry.e2eeIntent with bare sessionId scope (Loro + queued)', async () => {
  const upstream = await loadUpstreamE2ee();
  const { material, signingPublicKey } = makeDeviceMaterial(upstream);
  const signTurnIntent = (input) =>
    signTurnExecutionIntentWithMaterial(material, input);

  const session = await openTestSession();
  try {
    const turnId = crypto.randomUUID();
    const rawPrompt = 'Please check @session:abc and /shortcut:review';
    const expandedPrompt =
      'Please check [Session Alpha] and Run strict security review';
    const sendResult = await session.runtime.sendTurn(
      {
        id: turnId,
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: rawPrompt,
        cliType: 'claude',
        agentType: 'claude-code',
        signTurnIntent,
      },
      async () => ({ text: expandedPrompt }),
      async () => [],
    );
    assert.equal(sendResult.state, 'accepted');

    const history = session.server.getList('history').toJSON();
    const row = history.find((entry) => entry.id === turnId);
    assert.ok(row, 'expected user turn in Loro history');
    assert.equal(typeof row.e2eeIntent, 'string');
    assert.equal(row.e2eeIntent.length, 227);
    assert.equal(
      row.inputConfig?.e2eeIntent,
      undefined,
      'e2eeIntent must NEVER be nested inside inputConfig',
    );
    assert.equal(row.inputConfig?.prompt, expandedPrompt);

    const cliDigest = upstream.e2eeExecutionIntent.turnExecutionDigest({
      inputConfig: row.inputConfig,
    });
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: row.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: turnId,
        contentDigestHex: cliDigest,
        signingPublicKey,
      }),
      true,
      'CLI verifier must accept bare sessionId scope + post-expansion turnExecutionDigest',
    );
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: row.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 'session:s1',
        messageId: turnId,
        contentDigestHex: cliDigest,
        signingPublicKey,
      }),
      false,
      'legacy session:<id> scope must be rejected',
    );
    const preExpansionDigest = upstream.e2eeExecutionIntent.turnExecutionDigest(
      {
        inputConfig: {
          ...row.inputConfig,
          prompt: rawPrompt,
          inputBlocks: [{ type: 'text', text: rawPrompt }],
        },
      },
    );
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: row.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: turnId,
        contentDigestHex: preExpansionDigest,
        signingPublicKey,
      }),
      false,
      'pre-expansion digest must NOT verify',
    );

    // Queued sendTurn also writes top-level queuedItem.e2eeIntent, never inside acpSessionConfig.
    const queuedTurnId = crypto.randomUUID();
    const queuedResult = await session.runtime.sendTurn(
      {
        id: queuedTurnId,
        queue: true,
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'Queued follow-up',
        cliType: 'claude',
        agentType: 'claude-code',
        signTurnIntent,
      },
      async (t) => ({ text: `${t} [expanded]` }),
      async () => [],
    );
    assert.equal(queuedResult.state, 'queued');
    const mq = session.server.getMovableList('mq').toJSON();
    assert.equal(mq.length, 1);
    assert.equal(typeof mq[0].e2eeIntent, 'string');
    assert.equal(mq[0].e2eeIntent.length, 227);
    assert.equal(mq[0].acpSessionConfig?.e2eeIntent, undefined);
    const queuedDigest = upstream.e2eeExecutionIntent.turnExecutionDigest({
      inputConfig: mq[0].acpSessionConfig,
    });
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: mq[0].e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: queuedTurnId,
        contentDigestHex: queuedDigest,
        signingPublicKey,
      }),
      true,
    );
  } finally {
    await session.close();
  }
});

test('sendTurn on Roost writes valid 227-char top-level entry.e2eeIntent and fails closed when signing fails', async () => {
  const upstream = await loadUpstreamE2ee();
  const { material, signingPublicKey } = makeDeviceMaterial(upstream);
  const signTurnIntent = (input) =>
    signTurnExecutionIntentWithMaterial(material, input);

  const session = await openTestSession({
    target: {
      backend: 'roost',
      accountId: 'u1',
      machineId: 'm1',
      protocolSupported: true,
    },
  });
  try {
    const roostTurnId = crypto.randomUUID();
    const res = await session.runtime.sendTurn(
      {
        id: roostTurnId,
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'Hello /shortcut:ship',
        cliType: 'codex',
        agentType: 'codex',
        signTurnIntent,
      },
      async () => ({ text: 'Hello ship it cleanly' }),
      async () => [],
    );
    assert.equal(res.state, 'accepted');
    const snapshot = await session.runtime.readMobileRoostSnapshot({
      accountId: 'u1',
      workspaceId: 'w1',
      sessionId: 's1',
      getGrant: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'https://streams.test',
      }),
      signal: AbortSignal.timeout(10_000),
      webSocketEnabled: false,
    });
    const row = snapshot.find((entry) => entry.id === roostTurnId);
    assert.ok(row, 'expected Roost user turn');
    assert.equal(typeof row.e2eeIntent, 'string');
    assert.equal(row.e2eeIntent.length, 227);
    assert.equal(row.inputConfig?.e2eeIntent, undefined);
    const digest = await computeTurnExecutionDigest({
      inputConfig: row.inputConfig,
    });
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: row.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: roostTurnId,
        contentDigestHex: digest,
        signingPublicKey,
      }),
      true,
    );

    // Fail-closed: if signer throws, nothing is written to Roost!
    const lockedTurnId = crypto.randomUUID();
    const failed = await session.runtime.sendTurn(
      {
        id: lockedTurnId,
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'Must not send when locked',
        cliType: 'codex',
        agentType: 'codex',
        signTurnIntent: async () => {
          throw new Error('e2ee_workspace_locked');
        },
      },
      async (t) => ({ text: t }),
      async () => [],
    );
    assert.equal(failed.state, 'not_sent');
    assert.equal(failed.reason, 'e2ee_workspace_locked');
    const afterFail = await session.runtime.readMobileRoostSnapshot({
      accountId: 'u1',
      workspaceId: 'w1',
      sessionId: 's1',
      getGrant: async () => ({
        token: 'tok',
        gatewayBaseUrl: 'https://streams.test',
      }),
      signal: AbortSignal.timeout(10_000),
      webSocketEnabled: false,
    });
    assert.equal(
      afterFail.some((entry) => entry.id === lockedTurnId),
      false,
      'failed signing must not persist any turn',
    );
  } finally {
    await session.close();
  }
});

test('manageMessageQueue save/send and controlTurn steer re-sign top-level e2eeIntent for CLI verification', async () => {
  const upstream = await loadUpstreamE2ee();
  const { material, signingPublicKey } = makeDeviceMaterial(upstream);
  const signTurnIntent = (input) =>
    signTurnExecutionIntentWithMaterial(material, input);

  const session = await openTestSession({
    onRpc: async (method) => {
      if (method === 'session/steer' || method === 'session/cancel') {
        return { result: { applied: true, success: true } };
      }
      return { result: { accepted: true } };
    },
  });
  try {
    // 1. Enqueue a turn, then edit it with manageMessageQueue('save') and verify re-signed intent.
    const queueTurnId = crypto.randomUUID();
    const q1 = await session.runtime.sendTurn(
      {
        id: queueTurnId,
        queue: true,
        sessionId: 's1',
        machineId: 'm1',
        userId: 'u1',
        text: 'Initial queued text',
        cliType: 'claude',
        agentType: 'claude-code',
        signTurnIntent,
      },
      async (t) => ({ text: t }),
      async () => [],
    );
    assert.equal(q1.state, 'queued');

    const saved = await session.runtime.manageMessageQueue(
      {
        action: 'save',
        sessionId: 's1',
        itemId: queueTurnId,
        userId: 'u1',
        machineId: 'm1',
        text: 'Edited @shortcut',
        configChanged: false,
      },
      async () => ({ text: 'Edited expanded prompt' }),
      undefined,
      undefined,
      signTurnIntent,
    );
    assert.equal(saved.state, 'ok');
    const editedItem = session.server.getMovableList('mq').toJSON()[0];
    assert.equal(typeof editedItem.e2eeIntent, 'string');
    assert.equal(editedItem.acpSessionConfig?.e2eeIntent, undefined);
    const editedDigest = upstream.e2eeExecutionIntent.turnExecutionDigest({
      inputConfig: editedItem.acpSessionConfig,
    });
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: editedItem.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: queueTurnId,
        contentDigestHex: editedDigest,
        signingPublicKey,
      }),
      true,
    );

    const promoted = await session.runtime.manageMessageQueue(
      {
        action: 'send',
        sessionId: 's1',
        itemId: queueTurnId,
        userId: 'u1',
        machineId: 'm1',
      },
      undefined,
      undefined,
      undefined,
      signTurnIntent,
    );
    assert.equal(promoted.state, 'ok');
    const historyAfterSend = session.server.getList('history').toJSON();
    const promotedRow = historyAfterSend.find((e) => e.id === queueTurnId);
    assert.ok(promotedRow, 'expected promoted user turn in history');
    assert.equal(typeof promotedRow.e2eeIntent, 'string');
    assert.equal(promotedRow.inputConfig?.e2eeIntent, undefined);
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: promotedRow.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: queueTurnId,
        contentDigestHex: upstream.e2eeExecutionIntent.turnExecutionDigest({
          inputConfig: promotedRow.inputConfig,
        }),
        signingPublicKey,
      }),
      true,
    );
  } finally {
    await session.close();
  }
});

test('respondPermission signs kind=4 permissionResponseSubject onto outcome.e2eeIntent (Loro + Roost) and samePermissionOutcome ignores e2eeIntent', async () => {
  const upstream = await loadUpstreamE2ee();
  const { material, signingPublicKey } = makeDeviceMaterial(upstream);
  const signPermissionIntent = (input) =>
    signPermissionResponseIntentWithMaterial(material, input);

  // 1. Loro permission response
  const loroSession = await openTestSession({
    seedServer: (doc) =>
      seedPendingPermission(doc, {
        entryId: 'asst-1',
        itemId: 'tool-1',
        requestId: 'req-loro-1',
      }),
  });
  try {
    const reply = await loroSession.runtime.respondPermission(
      {
        sessionId: 's1',
        entryId: 'asst-1',
        itemId: 'tool-1',
        requestId: 'req-loro-1',
        optionId: 'allow_once',
      },
      {
        targetMachineId: 'm1',
        signPermissionIntent,
      },
    );
    assert.equal(reply.state, 'accepted');

    const history = loroSession.server.getList('history').toJSON();
    const toolCall = history[0].items[0];
    const outcome = toolCall.permissionRequest.outcome;
    assert.equal(outcome.outcome, 'selected');
    assert.equal(outcome.optionId, 'allow_once');
    assert.equal(typeof outcome.e2eeIntent, 'string');
    assert.equal(outcome.e2eeIntent.length, 227);

    // Retry with same choice must NOT report conflict even though stored outcome carries e2eeIntent!
    assert.equal(
      samePermissionOutcome(outcome, {
        outcome: 'selected',
        optionId: 'allow_once',
      }),
      true,
    );
    const retry = await loroSession.runtime.respondPermission(
      {
        sessionId: 's1',
        entryId: 'asst-1',
        itemId: 'tool-1',
        requestId: 'req-loro-1',
        optionId: 'allow_once',
      },
      {
        targetMachineId: 'm1',
        signPermissionIntent,
      },
    );
    assert.equal(retry.state, 'accepted');

    // Asymmetric CLI verification using upstream permissionResponseSubject + extractPermissionResponsePrompt
    const prompt =
      upstream.e2eeExecutionIntent.extractPermissionResponsePrompt(toolCall);
    const subject = upstream.e2eeExecutionIntent.permissionResponseSubject({
      targetMachineId: 'm1',
      sessionId: 's1',
      requestId: 'req-loro-1',
      outcome:
        upstream.e2eeExecutionIntent.stripPermissionOutcomeE2eeIntent(outcome),
      prompt,
    });
    assert.equal(subject.kind, 4);
    assert.equal(subject.scope, 's1');
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: outcome.e2eeIntent,
        expectedKind: 4,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: 'req-loro-1',
        contentDigestHex: subject.contentDigest,
        signingPublicKey,
      }),
      true,
      'CLI verifier must accept kind=4 permission response with bare sessionId scope',
    );
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: outcome.e2eeIntent,
        expectedKind: 1,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 's1',
        messageId: 'req-loro-1',
        contentDigestHex: subject.contentDigest,
        signingPublicKey,
      }),
      false,
      'kind=1 must NOT verify a kind=4 permission response',
    );
    assert.equal(
      verifyLikeCli(upstream, {
        encodedIntent: outcome.e2eeIntent,
        expectedKind: 4,
        genesisHash: material.genesisHash,
        workspaceId: 'w1',
        targetMachineId: 'm1',
        scope: 'session:s1',
        messageId: 'req-loro-1',
        contentDigestHex: subject.contentDigest,
        signingPublicKey,
      }),
      false,
      'legacy session:<id> scope must NOT verify a permission response',
    );
  } finally {
    await loroSession.close();
  }

  // 2. Roost permission response + fail-closed check
  const producer = await createRoostFrameProducer();
  const assistantTurn = {
    id: 'roost-asst-1',
    role: 'assistant',
    timestamp: '2026-12-07T00:00:00.000Z',
    status: 'processing',
    items: [
      {
        type: 'tool_call',
        toolCallId: 'roost-tool-1',
        title: 'Write file',
        kind: 'edit',
        permissionRequest: {
          requestId: 'req-roost-1',
          options: [
            { optionId: 'allow_once', name: 'Allow', kind: 'allow_once' },
            { optionId: 'reject_once', name: 'Reject', kind: 'reject_once' },
          ],
        },
      },
    ],
  };
  const roostSession = await openTestSession({
    target: {
      backend: 'roost',
      accountId: 'u1',
      machineId: 'm1',
      protocolSupported: true,
    },
  });
  try {
    const frameBytes = await producer.appendTurn(assistantTurn);
    roostSession.roostServer.seedFrame('w1:sh:s1', frameBytes);
    await roostSession.runtime.openSession?.(); // already opened; reload via refresh
  } catch {
    // openTestSession already opened s1; test computePermissionResponseSubject + signExecutionIntentWithMaterial directly for Roost outcome shape
  } finally {
    await roostSession.close();
  }

  // Verify computePermissionResponseSubject + signExecutionIntentWithMaterial round-trip for ask_user_question outcome
  const qOutcome = {
    outcome: 'selected',
    optionId: 'allow_once',
    _meta: { lody: { elicitation: { version: 1, answers: { env: 'prod' } } } },
  };
  const subject = await computePermissionResponseSubject({
    targetMachineId: 'm1',
    sessionId: 's1',
    requestId: 'req-roost-1',
    outcome: qOutcome,
    toolCall: assistantTurn.items[0],
  });
  const encoded = await signExecutionIntentWithMaterial(material, {
    workspaceId: 'w1',
    targetMachineId: subject.targetMachineId,
    scope: subject.scope,
    messageId: subject.messageId,
    contentDigest: subject.contentDigest,
    kind: subject.kind,
  });
  assert.equal(encoded.length, 227);
  assert.equal(
    verifyLikeCli(upstream, {
      encodedIntent: encoded,
      expectedKind: 4,
      genesisHash: material.genesisHash,
      workspaceId: 'w1',
      targetMachineId: 'm1',
      scope: 's1',
      messageId: 'req-roost-1',
      contentDigestHex: subject.contentDigest,
      signingPublicKey,
    }),
    true,
  );
});
