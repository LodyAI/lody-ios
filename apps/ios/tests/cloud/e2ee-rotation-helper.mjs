import { Effect } from 'effect';
import {
  appendDueWriterPrefixes,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

const random = () => crypto.getRandomValues(new Uint8Array(32));

/**
 * Admits a throwaway device and revokes it without a rotation, as web and desktop
 * can. The ledger then requires a rotation, the only state in which the server
 * stages keys for a plain one.
 */
export async function requireRotation(session, bridge, workspaceId) {
  const upstream = await loadUpstreamE2ee();
  const { e2eeProtocol: protocol } = upstream;
  const material = session.requireUnlocked(workspaceId);
  await appendDueWriterPrefixes(bridge, upstream, material);
  const signerOf = (seeds) => {
    const { bundle } = protocol.deriveDeviceKeySet(seeds).success;
    return protocol.makeDeviceKeySigner({
      signatureSeed: seeds.signatureSeed,
      encryptionPublicKey: bundle.encryptionPublicKey,
      transportPublicKey: bundle.transportPublicKey,
    });
  };
  const own = protocol.Bytes.deviceId(hexToBytes(material.deviceId)).success;
  const extra = {
    signatureSeed: random(),
    encryptionSeed: random(),
    transportSeed: random(),
  };
  const append = async (makeCommand) => {
    const record = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const prepared = protocol.prepareLedgerCommand(
            material.verifiedLedger,
            own,
            yield* makeCommand(),
          );
          if (prepared._tag !== 'Success') throw prepared.failure;
          return yield* protocol.signLedgerRecord(
            prepared.success,
            yield* signerOf(material.seeds),
          );
        }),
      ),
    );
    const head = protocol.hashRecordBytes(record);
    const extended = protocol.extendLedger(material.verifiedLedger, [record], {
      head,
      length: material.ledgerPosition + 2,
    });
    if (extended._tag !== 'Success') throw extended.failure;
    const reply = await bridge.cloud({
      transport: 'convex',
      kind: 'action',
      path: 'e2eeWorkspaces:appendRecord',
      workspaceId,
      args: {
        workspaceId,
        requestId: bytesToHex(random()),
        recordHex: bytesToHex(record),
      },
    });
    if (!reply.ok || reply.value?.status === 'conflict')
      throw new Error('requireRotation could not append');
    material.verifiedLedger = extended.success;
    material.ledgerPosition += 1;
    material.ledgerHead = bytesToHex(head.toBytes());
  };
  await append(function* () {
    const { membershipId } = material.verifiedLedger
      .inspectState()
      .devices.get(material.deviceId.toLowerCase());
    const admission = yield* protocol.prepareDeviceAdmission({
      genesis: material.verifiedLedger.genesis,
      membershipId,
      kind: 'personal',
      signer: yield* signerOf(extra),
    });
    return admission.command;
  });
  const { deviceId } = protocol.deriveDeviceKeySet(extra).success;
  await append(() =>
    Effect.succeed({
      _tag: 'RevokeDevice',
      target: protocol.Bytes.deviceId(deviceId).success,
    }),
  );
}
