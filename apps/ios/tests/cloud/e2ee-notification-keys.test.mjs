import assert from 'node:assert/strict';
import test from 'node:test';
import {
  base64ToBytes,
  deriveNotificationKeys,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

const ok = (success) => ({ _tag: 'Success', success });
const material = (epoch) => ({
  genesisHash: 'ab'.repeat(32),
  epoch,
  epochKeys: new Map(
    Array.from({ length: epoch + 1 }, (_, e) => [
      e,
      new Uint8Array(32).fill(e + 1),
    ]),
  ),
});
const upstream = (derive) => ({
  e2eeProtocol: {
    Bytes: { genesisHash: ok, epochKey: ok },
    ...(derive ? { deriveNotificationKey: derive } : {}),
  },
});

test('the notification extension gets subkeys for only the newest three epochs, never an epoch key', async () => {
  const derived = [];
  const keys = await deriveNotificationKeys(
    upstream((scope, epochKey) => {
      derived.push(scope.epoch);
      // The subkey must differ from the epoch key it came from.
      return ok(new Uint8Array(32).fill(epochKey[0] + 100));
    }),
    material(5),
  );
  assert.deepEqual(derived, [5, 4, 3]);
  assert.deepEqual(
    keys.map((k) => k.epoch),
    [5, 4, 3],
  );
  for (const k of keys) {
    assert.equal(base64ToBytes(k.keyBase64).length, 32);
    assert.notEqual(base64ToBytes(k.keyBase64)[0], k.epoch + 1);
  }
});

test('a workspace younger than three epochs, or a bundled protocol without the derivation, never fails the unlock', async () => {
  const young = await deriveNotificationKeys(
    upstream(() => ok(new Uint8Array(32))),
    material(1),
  );
  assert.deepEqual(
    young.map((k) => k.epoch),
    [1, 0],
  );
  assert.deepEqual(await deriveNotificationKeys(upstream(), material(5)), []);
});
