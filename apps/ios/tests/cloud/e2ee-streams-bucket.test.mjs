import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import { build } from 'esbuild';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  E2eeSessionController,
  bytesToBase64,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';
import { presenceURL } from '../../../../packages/cloud-runtime/src/runtime/machine-presence.ts';
import {
  attemptProvisionMissingMetaStream,
  resolveStreamsBucketId,
} from '../../../../packages/cloud-runtime/src/runtime/streams-bucket.ts';

async function loadBundledModule(entryRelPath) {
  const outFile = path.join(
    os.tmpdir(),
    `lody-e2ee-bucket-${Date.now()}-${Math.random().toString(16).slice(2)}.mjs`,
  );
  await build({
    entryPoints: [path.resolve(process.cwd(), entryRelPath)],
    outfile: outFile,
    bundle: true,
    format: 'esm',
    platform: 'browser',
    target: 'es2022',
    logLevel: 'silent',
  });
  try {
    return await import(pathToFileURL(outFile).href);
  } finally {
    fs.rmSync(outFile, { force: true });
  }
}

test('presenceURL uses scoped grant.bucketId for .e2ee workspaces and defaults to lody for plaintext', () => {
  const e2eeUrl = presenceURL(
    {
      token: 'tok-e2ee',
      gatewayBaseUrl: 'https://streams.lody.ai/',
      bucketId: 'lody-e2ee-content',
      attachmentToken: 'a'.repeat(64),
    },
    'ws-enc-1',
  );
  assert.equal(
    e2eeUrl,
    'https://streams.lody.ai/ds/lody-e2ee-content/ws-enc-1%3Ameta?ephemeral=presence',
  );
  assert.equal(e2eeUrl.includes('/ds/lody/'), false);

  const plaintextUrl = presenceURL(
    {
      token: 'tok-plain',
      gatewayBaseUrl: 'https://streams.lody.ai/',
    },
    'ws-plain-1',
  );
  assert.equal(
    plaintextUrl,
    'https://streams.lody.ai/ds/lody/ws-plain-1%3Ameta?ephemeral=presence',
  );
});

test('session clientFor constructs StreamsClient URL with grant.bucketId (never hardcoded lody)', async () => {
  const { clientFor } = await loadBundledModule(
    'packages/cloud-runtime/src/runtime/session.ts',
  );
  const client = await clientFor('ws-enc-1:s:sess-42', async () => ({
    token: 'tok-e2ee',
    gatewayBaseUrl: 'https://streams.lody.ai/',
    bucketId: 'lody-e2ee-content',
    attachmentToken: 'b'.repeat(64),
  }));
  const serialized = JSON.stringify(client);
  assert.ok(
    serialized.includes('/ds/lody-e2ee-content/ws-enc-1%3As%3Asess-42'),
    `Expected StreamsClient to target scoped e2ee bucket, got: ${serialized}`,
  );
  assert.equal(serialized.includes('/ds/lody/'), false);
});

test('zero hardcoded /ds/lody/ URLs remain in cloud-runtime source files', () => {
  const runtimeDir = path.resolve(
    process.cwd(),
    'packages/cloud-runtime/src/runtime',
  );
  for (const name of [
    'index.ts',
    'workspace-repo.ts',
    'ephemeral-channel.ts',
    'machine-presence.ts',
    'prompt-suggestions.ts',
    'today.ts',
    'session.ts',
  ]) {
    const src = fs.readFileSync(path.join(runtimeDir, name), 'utf8');
    assert.equal(
      src.includes('/ds/lody/'),
      false,
      `${name} still contains hardcoded /ds/lody/`,
    );
  }
});

test('fetchContentStreamsToken preserves bucketId and attachmentToken; e2eeManageList exposes 32-hex membershipId for own-device filter & Tag 8', async () => {
  await loadUpstreamE2ee();
  const kek = crypto.getRandomValues(new Uint8Array(32));
  const kekBase64 = bytesToBase64(kek);
  const slots = new Map();
  const accountId = 'k97bckettest001';

  const bridge = {
    async custody(params) {
      if (params.operation === 'getOrCreateKek') {
        return { ok: true, keyBase64: kekBase64 };
      }
      const key = `${params.accountId}:${params.workspaceId}:${params.slot}`;
      if (params.operation === 'writeSlot') {
        slots.set(key, params.dataBase64);
        return { ok: true };
      }
      if (params.operation === 'readSlot') {
        const dataBase64 = slots.get(key);
        return dataBase64 ? { ok: true, dataBase64 } : { ok: false };
      }
      return { ok: true };
    },
    async cloud(params) {
      if (params.path === 'e2eeWorkspaces:create') {
        return { ok: true, value: { workspaceId: 'ws-bucket-1' } };
      }
      if (params.path === 'e2eeContent:contentStreamsToken') {
        return {
          ok: true,
          value: {
            token: 'jwt-e2ee-scoped',
            attachmentToken: 'c'.repeat(64),
            bucketId: 'lody-e2ee-content',
            gatewayBaseUrl: 'https://streams.lody.ai',
            routeCandidates: ['gcp', 'future-route', 'tokyo'],
            expiresIn: 300,
            expiresAt: Date.now() + 300_000,
          },
        };
      }
      if (params.path === 'e2eeWorkspaces:memberProfiles') {
        return {
          ok: true,
          value: { workspaceId: 'ws-bucket-1', profiles: [] },
        };
      }
      return { ok: true, value: {} };
    },
    emitState() {},
  };

  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const management = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Bucket Vault',
    recoveryPassword: 'test-recovery-password',
  });
  const token = await session.fetchContentStreamsToken(created.workspaceId);
  assert.equal(token.bucketId, 'lody-e2ee-content');
  assert.equal(token.attachmentToken, 'c'.repeat(64));
  assert.equal(token.gatewayBaseUrl, 'https://streams.lody.ai');
  // Both known routes reach the selector; unknown names are dropped.
  assert.deepEqual(token.routeCandidates, ['tokyo', 'gcp']);

  const summary = await management.handlers.e2eeManageList({
    workspaceId: created.workspaceId,
  });
  assert.equal(summary.members.length, 1);
  assert.equal(summary.devices.length, 1);
  assert.match(summary.members[0].accountId, /^[0-9a-f]{32}$/);
  assert.equal(summary.devices[0].accountId, summary.members[0].accountId);
  assert.equal(summary.devices[0].isCurrent, true);
});

test('resolveStreamsBucketId fails closed on encrypted workspaces when bucketId is missing, blank, or lody', () => {
  // Plaintext defaults to 'lody'
  assert.equal(resolveStreamsBucketId({}, false), 'lody');
  assert.equal(resolveStreamsBucketId({ bucketId: '' }, false), 'lody');
  assert.equal(
    resolveStreamsBucketId({ bucketId: 'custom-plain' }, false),
    'custom-plain',
  );

  // Encrypted workspaces MUST fail closed with e2ee_content_bucket_unavailable
  for (const bad of [
    {},
    { bucketId: '' },
    { bucketId: '   ' },
    { bucketId: 'lody' },
    { bucketId: ' lody ' },
  ]) {
    assert.throws(
      () => resolveStreamsBucketId(bad, true),
      /e2ee_content_bucket_unavailable/,
    );
    assert.throws(
      () => resolveStreamsBucketId({ ...bad, encrypted: true }),
      /e2ee_content_bucket_unavailable/,
    );
  }
  assert.equal(
    resolveStreamsBucketId({ bucketId: 'lody-e2ee-content' }, true),
    'lody-e2ee-content',
  );
  assert.throws(
    () =>
      presenceURL(
        {
          token: 'tok-e2ee',
          gatewayBaseUrl: 'https://streams.lody.ai/',
          bucketId: 'lody',
          encrypted: true,
        },
        'ws-enc-1',
      ),
    /e2ee_content_bucket_unavailable/,
  );
});

test('fetchContentStreamsToken rejects missing or plaintext lody bucketId with e2ee_content_bucket_unavailable', async () => {
  await loadUpstreamE2ee();
  const kekBase64 = bytesToBase64(crypto.getRandomValues(new Uint8Array(32)));
  const slots = new Map();
  let returnedBucket = 'lody';
  const bridge = {
    async custody(params) {
      if (params.operation === 'getOrCreateKek') {
        return { ok: true, keyBase64: kekBase64 };
      }
      const key = `${params.accountId}:${params.workspaceId}:${params.slot}`;
      if (params.operation === 'writeSlot') {
        slots.set(key, params.dataBase64);
        return { ok: true };
      }
      if (params.operation === 'readSlot') {
        const dataBase64 = slots.get(key);
        return dataBase64 ? { ok: true, dataBase64 } : { ok: false };
      }
      return { ok: true };
    },
    async cloud(params) {
      if (params.path === 'e2eeWorkspaces:create') {
        return { ok: true, value: { workspaceId: 'ws-bad-bucket-1' } };
      }
      if (params.path === 'e2eeContent:contentStreamsToken') {
        return {
          ok: true,
          value: {
            token: 'jwt-bad',
            bucketId: returnedBucket,
            gatewayBaseUrl: 'https://streams.lody.ai',
            expiresIn: 300,
          },
        };
      }
      return { ok: true, value: {} };
    },
    emitState() {},
  };

  const session = new E2eeSessionController(bridge);
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => 'k97badbcket001',
  });
  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Bad Bucket Vault',
    recoveryPassword: 'test-recovery-password',
  });

  await assert.rejects(
    () => session.fetchContentStreamsToken(created.workspaceId),
    /e2ee_content_bucket_unavailable/,
  );

  returnedBucket = '';
  await assert.rejects(
    () => session.fetchContentStreamsToken(created.workspaceId),
    /e2ee_content_bucket_unavailable/,
  );
});

test('attemptProvisionMissingMetaStream auto-provisions only writable meta once and never auto-creates machine or workspace streams', async () => {
  let provisionCalls = 0;
  const first = await attemptProvisionMissingMetaStream({
    mode: 'meta',
    readOnly: false,
    alreadyAttempted: false,
    provision: async () => {
      provisionCalls += 1;
      return true;
    },
  });
  assert.deepEqual(first, { attempted: true, recovered: true });
  assert.equal(provisionCalls, 1);

  // Repeated not_found within same unsynced cycle must NOT tight-loop
  const repeat = await attemptProvisionMissingMetaStream({
    mode: 'meta',
    readOnly: false,
    alreadyAttempted: first.attempted,
    provision: async () => {
      provisionCalls += 1;
      return true;
    },
  });
  assert.deepEqual(repeat, { attempted: true, recovered: false });
  assert.equal(provisionCalls, 1);

  // Read-only workspace must NOT attempt creation
  const readOnly = await attemptProvisionMissingMetaStream({
    mode: 'meta',
    readOnly: true,
    alreadyAttempted: false,
    provision: async () => {
      provisionCalls += 1;
      return true;
    },
  });
  assert.deepEqual(readOnly, { attempted: false, recovered: false });
  assert.equal(provisionCalls, 1);

  // Non-meta streams (machine flock / wf:workspace) must NEVER auto-provision
  for (const mode of ['machine-1', 'ws-enc-1:wf:workspace']) {
    const nonMeta = await attemptProvisionMissingMetaStream({
      mode,
      readOnly: false,
      alreadyAttempted: false,
      provision: async () => {
        provisionCalls += 1;
        return true;
      },
    });
    assert.deepEqual(nonMeta, { attempted: false, recovered: false });
  }
  assert.equal(provisionCalls, 1);

  // Failed creation returns attempted: true, recovered: false without throwing
  const failed = await attemptProvisionMissingMetaStream({
    mode: 'meta',
    readOnly: false,
    alreadyAttempted: false,
    provision: async () => {
      throw new Error('forbidden');
    },
  });
  assert.deepEqual(failed, { attempted: true, recovered: false });
});
