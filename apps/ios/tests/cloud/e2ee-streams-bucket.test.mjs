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
    'machine-presence.ts',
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
  });
  const token = await session.fetchContentStreamsToken(created.workspaceId);
  assert.equal(token.bucketId, 'lody-e2ee-content');
  assert.equal(token.attachmentToken, 'c'.repeat(64));
  assert.equal(token.gatewayBaseUrl, 'https://streams.lody.ai');

  const summary = await management.handlers.e2eeManageList({
    workspaceId: created.workspaceId,
  });
  assert.equal(summary.members.length, 1);
  assert.equal(summary.devices.length, 1);
  assert.match(summary.members[0].accountId, /^[0-9a-f]{32}$/);
  assert.equal(summary.devices[0].accountId, summary.members[0].accountId);
  assert.equal(summary.devices[0].isCurrent, true);
});
