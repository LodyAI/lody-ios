export type MachineState = 'online' | 'offline' | 'unknown';
export type MachineResources = {
  cp: number;
  cc: number;
  mu: number;
  mt: number;
  df?: number;
  dt?: number;
};
export type MachinePresence = {
  state: 'live' | 'unknown';
  onlineMachineIds: string[];
  machineResources?: Record<string, MachineResources>;
};

export const unknownPresence: MachinePresence = {
  state: 'unknown',
  onlineMachineIds: [],
};

export function machineState(
  presence: MachinePresence,
  id: string,
): MachineState {
  if (presence.state !== 'live') return 'unknown';
  return presence.onlineMachineIds.includes(id) ? 'online' : 'offline';
}
