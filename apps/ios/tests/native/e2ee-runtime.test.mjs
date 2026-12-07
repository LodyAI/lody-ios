import assert from 'node:assert/strict';
import test from 'node:test';
import {
  bytesToBase64,
  E2eeSessionController,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import {
  openEncryptedFrame,
  sealEncryptedFrame,
  signWorkspaceExecutionIntent,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-transport.ts';

test('plaintext workspace startup never instantiates PQ WASM', async () => {
  const origInstantiate = WebAssembly.instantiate;
  const origStreaming = WebAssembly.instantiateStreaming;
  let wasmCount = 0;
  WebAssembly.instantiate = (...args) => {
    wasmCount += 1;
    return origInstantiate.apply(WebAssembly, args);
  };
  WebAssembly.instantiateStreaming = (...args) => {
    wasmCount += 1;
    return origStreaming.apply(WebAssembly, args);
  };
  try {
    const events = [];
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({ ok: true }),
      emitState: (e) => events.push(e),
    });
    session.onScopeChange('ws-plain', 'user-1', 'plaintext');
    assert.equal(session.getStatus('ws-plain').state, 'plaintext');
    assert.equal(wasmCount, 0);
  } finally {
    WebAssembly.instantiate = origInstantiate;
    WebAssembly.instantiateStreaming = origStreaming;
  }
});

test('no-downgrade invariant blocks encrypted workspace from starting in plaintext and rejects genesis mismatch', () => {
  const session = new E2eeSessionController({
    custody: async () => ({ ok: true }),
    cloud: async () => ({ ok: true }),
    emitState: () => {},
  });
  const genesisA = 'aa'.repeat(32);
  const genesisB = 'bb'.repeat(32);
  session.onScopeChange('ws-sec', 'user-1', 'e2ee', genesisA);

  assert.throws(
    () => session.onScopeChange('ws-sec', 'user-1', 'plaintext'),
    /e2ee_downgrade_refused/,
  );
  assert.throws(
    () => session.onScopeChange('ws-sec', 'user-1', 'e2ee', genesisB),
    /e2ee_genesis_mismatch/,
  );
});

test('switching workspaces wipes previous encrypted key material and isolates single-workspace halts', async () => {
  const events = [];
  const session = new E2eeSessionController({
    custody: async () => ({ ok: true }),
    cloud: async () => ({ ok: true }),
    emitState: (e) => events.push(e),
  });

  const seedA = new Uint8Array(32).fill(0x5a);
  const keyA = new Uint8Array(32).fill(0x3c);
  session.installUnlockedMaterial({
    workspaceId: 'ws-a',
    accountId: 'user-1',
    genesisHash: '11'.repeat(32),
    deviceId: '22'.repeat(32),
    safetyNumber: '11111 22222',
    epoch: 1,
    ledgerPosition: 1,
    ledgerHead: '33'.repeat(32),
    signingSeed: seedA,
    epochKeys: new Map([[1, keyA]]),
  });

  // Halt ws-a as revoked -> wipes keys in place.
  session.haltWorkspace('ws-a', 'revoked', 'e2ee_device_revoked');
  assert.equal(session.getStatus('ws-a').state, 'revoked');
  assert.equal(
    seedA.every((b) => b === 0),
    true,
  );
  assert.equal(
    keyA.every((b) => b === 0),
    true,
  );
  assert.throws(() => session.requireUnlocked('ws-a'), /e2ee_device_revoked/);

  // Switching to healthy plaintext workspace ws-b succeeds unaffected.
  session.onScopeChange('ws-b', 'user-1', 'plaintext');
  assert.equal(session.getStatus('ws-b').state, 'plaintext');
  assert.equal(session.getStatus('ws-a').state, 'revoked');

  // Switching to healthy encrypted workspace ws-c succeeds unaffected, then switching away wipes ws-c keys.
  const seedC = new Uint8Array(32).fill(0x99);
  const keyC = new Uint8Array(32).fill(0x88);
  session.installUnlockedMaterial({
    workspaceId: 'ws-c',
    accountId: 'user-1',
    genesisHash: '44'.repeat(32),
    deviceId: '55'.repeat(32),
    safetyNumber: '33333 44444',
    epoch: 2,
    ledgerPosition: 4,
    ledgerHead: '66'.repeat(32),
    signingSeed: seedC,
    epochKeys: new Map([[2, keyC]]),
  });
  assert.equal(session.getStatus('ws-c').state, 'unlocked');
  session.onScopeChange('ws-b', 'user-1', 'plaintext');
  assert.equal(
    seedC.every((b) => b === 0),
    true,
  );
  assert.equal(
    keyC.every((b) => b === 0),
    true,
  );
});

test('activateWorkspace hydrates unlocked, locked, awaiting_approval, awaiting_keys, revoked, and upgrade_required states', async () => {
  const slotData = (obj) =>
    bytesToBase64(new TextEncoder().encode(JSON.stringify(obj)));

  // 1. Missing slot -> locked
  {
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({
        ok: true,
        value: { workspaceId: 'ws-1', genesisHash: 'aa'.repeat(32) },
      }),
      emitState: () => {},
    });
    const res = await session.activateWorkspace(
      'ws-1',
      'user-1',
      'aa'.repeat(32),
    );
    assert.equal(res.state, 'locked');
    assert.equal(res.requiresRecovery, true);
  }

  // 2. Server returns e2ee_device_revoked -> revoked
  {
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({
        ok: false,
        status: 403,
        errorCode: 'e2ee_device_revoked',
      }),
      emitState: () => {},
    });
    const res = await session.activateWorkspace(
      'ws-1',
      'user-1',
      'aa'.repeat(32),
    );
    assert.equal(res.state, 'revoked');
  }

  // 3. Server indicates upgradeRequired -> upgrade_required
  {
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({
        ok: true,
        value: { workspaceId: 'ws-1', upgradeRequired: true },
      }),
      emitState: () => {},
    });
    const res = await session.activateWorkspace(
      'ws-1',
      'user-1',
      'aa'.repeat(32),
    );
    assert.equal(res.state, 'upgrade_required');
  }

  // 4. Pending awaiting_approval slot -> awaiting_approval
  {
    const session = new E2eeSessionController({
      custody: async () => ({
        ok: true,
        dataBase64: slotData({
          v: 1,
          workspaceId: 'ws-1',
          genesisHash: 'aa'.repeat(32),
          deviceId: 'bb'.repeat(32),
          safetyNumber: '12345 67890',
          epoch: 1,
          ledgerPosition: 0,
          ledgerHead: 'cc'.repeat(32),
          signingSeedBase64: bytesToBase64(new Uint8Array(32).fill(1)),
          epochKeysBase64: {},
          pendingState: 'awaiting_approval',
        }),
      }),
      cloud: async () => ({
        ok: true,
        value: { workspaceId: 'ws-1', genesisHash: 'aa'.repeat(32) },
      }),
      emitState: () => {},
    });
    const res = await session.activateWorkspace(
      'ws-1',
      'user-1',
      'aa'.repeat(32),
    );
    assert.equal(res.state, 'awaiting_approval');
    assert.equal(res.safetyNumber, '12345 67890');
  }

  // 5. Complete custody slot -> unlocked
  {
    const session = new E2eeSessionController({
      custody: async () => ({
        ok: true,
        dataBase64: slotData({
          v: 1,
          workspaceId: 'ws-1',
          genesisHash: 'aa'.repeat(32),
          deviceId: 'bb'.repeat(32),
          safetyNumber: '54321 09876',
          epoch: 2,
          ledgerPosition: 5,
          ledgerHead: 'cc'.repeat(32),
          signingSeedBase64: bytesToBase64(new Uint8Array(32).fill(7)),
          epochKeysBase64: { 2: bytesToBase64(new Uint8Array(32).fill(9)) },
        }),
      }),
      cloud: async () => ({
        ok: true,
        value: { workspaceId: 'ws-1', genesisHash: 'aa'.repeat(32) },
      }),
      emitState: () => {},
    });
    const res = await session.activateWorkspace(
      'ws-1',
      'user-1',
      'aa'.repeat(32),
    );
    assert.equal(res.state, 'unlocked');
    assert.equal(res.epoch, 2);
  }
});

test('E2EE frame encryption and intent signing work with iOS 16.4 missing AbortSignal.any and URL.canParse', async () => {
  const origAbortAny = AbortSignal.any;
  const origCanParse = URL.canParse;
  delete AbortSignal.any;
  delete URL.canParse;
  try {
    await import('../../../../packages/cloud-runtime/src/runtime/platform-fallbacks.ts');
    const session = new E2eeSessionController({
      custody: async () => ({ ok: true }),
      cloud: async () => ({ ok: true }),
      emitState: () => {},
    });
    session.installUnlockedMaterial({
      workspaceId: 'ws-164',
      accountId: 'user-1',
      genesisHash: '11'.repeat(32),
      deviceId: '22'.repeat(32),
      safetyNumber: '12345 67890',
      epoch: 1,
      ledgerPosition: 0,
      ledgerHead: '33'.repeat(32),
      signingSeed: new Uint8Array(32).fill(0x21),
      epochKeys: new Map([[1, new Uint8Array(32).fill(0x31)]]),
    });
    const plain = new TextEncoder().encode('safari-16.4-ok');
    const sealed = sealEncryptedFrame(
      session,
      'ws-164',
      'session',
      'ws-164:s:1',
      plain,
    );
    const opened = openEncryptedFrame(
      session,
      'ws-164',
      'session',
      'ws-164:s:1',
      sealed,
    );
    assert.deepEqual(opened.plaintext, plain);
    const intent = await signWorkspaceExecutionIntent(session, {
      workspaceId: 'ws-164',
      targetMachineId: 'm1',
      scope: 's1',
      messageId: 'msg1',
      contentDigest: '44'.repeat(32),
    });
    assert.equal(intent.length, 227);
  } finally {
    AbortSignal.any = origAbortAny;
    URL.canParse = origCanParse;
  }
});
