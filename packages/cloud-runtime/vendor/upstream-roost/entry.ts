export { IndexedDbStorage } from '@loro-dev/roost';
export {
  createRoostHistoryReplica,
  encryptedRoostReplicaDbName,
  ROOST_HISTORY_REPLICA_DB_PREFIX,
  RoostLocalReadOnlyError,
  roostReplicaDbName,
  resetRoostDeviceIdentityCacheForTests,
} from './packages/components/src/lib/roost-history-replica';
export {
  RoostCloudHistoryRequestError,
  RoostCloudHistoryTransportError,
} from './packages/shared/src/roost-cloud-history';
export {
  LORO_STREAMS_BUCKET_ID,
  getLoroSessionHistoryStreamId,
} from './packages/shared/src/loro-streams-routing';
export { readSessionHistoryMetadata } from './session-data';
export { buildPendingUserHistoryEntry } from './packages/shared/src/session-input';
export {
  HistoryEntryWriteSchema,
  parseHistoryWrite,
} from './packages/shared/src/history-write-schema';
export {
  E2EE_ROOST_STREAMS_PROTOCOL_VERSION,
  SESSION_HISTORY_PROTOCOL_VERSION,
  resolveNewSessionHistoryBackend,
  machineSupportsE2eeRoostStreams,
  machineSupportsSessionHistoryProtocol,
} from './packages/shared/src/machine-protocol-capabilities';
