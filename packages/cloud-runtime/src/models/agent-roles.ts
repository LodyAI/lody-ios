import type { Capability } from './send';

export type RoleAgent = {
  machineId: string;
  machineName: string;
  id: string;
  name: string;
  cliType?: string;
  agentType?: string;
};
export type RoleTarget = {
  machineId: string;
  agentConfigId: string;
  alias?: string;
  machineName: string;
  agentName: string;
  state: 'configured' | 'machineUnavailable' | 'agentUnavailable';
  runConfig?: RoleRunConfig;
};
export type RoleRunConfig = {
  modelId?: string;
  modeId?: string;
  /** Strings or booleans when the runtime lists them; typed as the wire carries them. */
  configOptionValues?: Record<string, unknown>;
};
export type RoleTargetInput = {
  machineId: string;
  agentConfigId: string;
  alias?: string;
  runConfig?: RoleRunConfig;
};
export type AgentRoleItem = {
  id: string;
  ownerUserId: string;
  visibility: 'private' | 'workspace';
  name: string;
  description: string;
  promptPrefix: string;
  emoji?: string;
  revision: number;
  updatedAt: number;
  targets: RoleTarget[];
};
export type AgentRoleSnapshot = {
  roles: AgentRoleItem[];
  agents: RoleAgent[];
  capabilities?: Capability[];
  onlineMachineIds?: string[];
};
export type RoleFields = Pick<
  AgentRoleItem,
  'name' | 'description' | 'promptPrefix' | 'visibility'
> & { emoji?: string };
export type AgentRoleRequest = { workspaceId: string } & (
  | { action: 'list' }
  | {
      action: 'save';
      id: string;
      base: AgentRoleItem | null;
      fields: RoleFields;
      target?: RoleTargetInput;
      targetChanges?: {
        fromMachineId: string;
        machineId: string;
        agentConfigId: string;
      }[];
      targets?: RoleTargetInput[];
    }
  | { action: 'delete'; base: AgentRoleItem }
);
