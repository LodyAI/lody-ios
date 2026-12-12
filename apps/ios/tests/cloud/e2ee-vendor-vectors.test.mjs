import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { Result } from 'effect';

const root = fileURLToPath(new URL('../../../..', import.meta.url));
const vectorDir = fileURLToPath(new URL('./e2ee-vectors/', import.meta.url));
const provenance = JSON.parse(
  await readFile(
    path.join(
      root,
      'packages/cloud-runtime/vendor/upstream-e2ee/provenance.json',
    ),
    'utf8',
  ),
);
const manifest = JSON.parse(
  await readFile(path.join(vectorDir, 'shared-vectors.json'), 'utf8'),
);
const vector = async (name) =>
  JSON.parse(
    await readFile(path.join(vectorDir, `${name}-vector.json`), 'utf8'),
  );
const bundle =
  await import('../../../../packages/cloud-runtime/src/runtime/upstream-e2ee.js');
const protocol = bundle.e2eeProtocol;
const bytes = (hex) => new Uint8Array(Buffer.from(hex, 'hex'));
const hex = (value) => Buffer.from(value).toString('hex');
const ok = Result.getOrThrow;

test('shared E2EE vector copies stay byte-identical to the pinned upstream hashes', async () => {
  assert.ok(Object.keys(manifest.files).length >= 3);
  for (const [name, sha256] of [
    ...Object.entries(manifest.files),
    ...Object.entries(manifest.subsets).map(([name, entry]) => [
      name,
      entry.sha256,
    ]),
  ]) {
    const digest = crypto
      .createHash('sha256')
      .update(await readFile(path.join(vectorDir, name)))
      .digest('hex');
    assert.equal(
      digest,
      sha256,
      `${name} drifted from the pinned shared vector`,
    );
  }
});

test('the vendored bundle reproduces the content-v1 header and AAD bytes', async () => {
  const v = await vector('content-v1');
  assert.ok(v.contentCases.length > 0);
  for (const row of v.contentCases) {
    const purpose = row.purpose.replace(/-empty-plaintext$/, '');
    const scope = {
      genesis: v.params.genesis,
      epoch: v.params.orgEpoch,
      docEpoch: 0,
      resource: row.resource,
      purpose,
    };
    const header = ok(
      protocol.encodeContentHeader({
        ...scope,
        signerDeviceId: v.params.ownerDeviceId,
        ...('continuationOffset' in row
          ? { continuationOffset: row.continuationOffset }
          : {}),
      }),
    );
    assert.equal(hex(header), row.headerPrefix, row.purpose);
    const additional = row.additionalData
      ? bytes(row.additionalData)
      : undefined;
    assert.equal(
      hex(ok(protocol.contentAad(scope, header, additional))),
      row.aad,
      row.purpose,
    );
  }
});

test('the vendored bundle reproduces the notification-v1 subkey, binding and plaintext', async () => {
  const v = await vector('notification-v1');
  const epochKey = ok(protocol.Bytes.epochKey(bytes(v.epochKey)));
  for (const [name, row] of Object.entries(v.cases)) {
    const scope = { genesis: v.genesis, epoch: row.epoch };
    const key = ok(protocol.deriveNotificationKey(scope, epochKey));
    assert.equal(hex(key), row.notificationKey, name);
    assert.equal(
      hex(ok(protocol.notificationBinding(v.recipientUserId, v.eventId))),
      row.binding,
      name,
    );
    const opened = ok(
      protocol.openNotificationContentWithKey({
        scope,
        key,
        frame: bytes(row.frame),
        recipientUserId: v.recipientUserId,
        eventId: v.eventId,
      }),
    );
    assert.equal(
      hex(ok(protocol.encodeNotificationBody(opened))),
      row.plaintext,
      name,
    );
  }
});

test('device-local bindings name the device by deviceId, which the bundle derives from the KeyBundle, never the transport key', async () => {
  const v = await vector('device-local-binding');
  const pq = await vector('pq-signature');
  const entry = pq.deviceIds.find((item) => item.name === v.keyBundle.name);
  assert.equal(entry.deviceId, v.keyBundle.deviceIdHex);
  assert.notEqual(v.keyBundle.deviceIdHex, v.keyBundle.transportPublicKeyHex);
  const keyBundle = ok(
    protocol.deviceKeyBundle({
      controlPublicKey: bytes(entry.controlPublicKey),
      signingPublicKey: bytes(entry.signingPublicKey),
      encryptionPublicKey: bytes(entry.encryptionPublicKey),
      transportPublicKey: bytes(entry.transportPublicKey),
    }),
  );
  assert.equal(hex(protocol.deviceIdOf(keyBundle)), v.keyBundle.deviceIdHex);
});

test('a re-vendored bundle must expose the device-local byte builders and match the vector', async (t) => {
  const builders = bundle.e2eeInternal;
  if (provenance.commit === '0108e8abd39d063f2d9319a8faee754ea518c310') {
    assert.equal(
      builders,
      undefined,
      'this snapshot predates the exported builders; export them from entry.ts when re-vendoring',
    );
    t.skip('device-local builders not exported at this vendored commit');
    return;
  }
  assert.ok(
    builders,
    'a re-vendored bundle must export clientCustodyAad, installedEpochKeyHeader and rotationCandidateBindingPrefix as e2eeInternal (see vendor/upstream-e2ee/README.md)',
  );
  const v = await vector('device-local-binding');
  const device = bytes(v.keyBundle.deviceIdHex);
  const genesis = bytes(v.clientCustodyAad.genesisHex);
  const binding = {
    accountId: v.clientCustodyAad.accountId,
    workspaceId: v.clientCustodyAad.workspaceId,
    genesis: ok(protocol.Bytes.genesisHash(genesis)),
    deviceId: ok(protocol.Bytes.deviceId(device)),
    installationId: v.clientCustodyAad.installationId,
  };
  for (const row of v.clientCustodyAad.vectors) {
    assert.equal(
      hex(builders.clientCustodyAad(binding, row.purpose)),
      row.aadHex,
      row.purpose,
    );
  }
  const body = v.installedEpochKey;
  const header = builders.installedEpochKeyHeader(
    binding.genesis,
    binding.deviceId,
    body.epoch,
    ok(protocol.Bytes.epochCommitment(bytes(body.commitmentHex))),
  );
  header.set(bytes(body.epochKeyHex), header.length - 32);
  assert.equal(hex(header), body.bodyHex);
  assert.equal(
    hex(
      builders.rotationCandidateBindingPrefix(
        binding.genesis,
        binding.deviceId,
      ),
    ),
    v.rotationCandidate.bindingPrefixHex,
  );
});
