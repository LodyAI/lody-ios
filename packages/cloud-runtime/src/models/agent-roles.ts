import type { RoleRunConfig } from '../protocol/agent-roles.ts';
import type { Capability } from './send.ts';

export type { RoleRunConfig };

export type RoleRunConfigInput = {
  modelId?: string;
  modeId?: string;
  /** Unvalidated wire input; the runtime strips non-primitive and sensitive keys. */
  configOptionValues?: Record<string, unknown>;
};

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
export type RoleTargetInput = {
  machineId: string;
  agentConfigId: string;
  alias?: string;
  runConfig?: RoleRunConfigInput;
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
export type AgentRoleBase = Omit<AgentRoleItem, 'targets'> & {
  targets: (Omit<RoleTarget, 'runConfig'> & {
    runConfig?: RoleRunConfigInput;
  })[];
};
export type AgentRoleSaveRequest = {
  action: 'save';
  id: string;
  fields: RoleFields;
} & (
  | { base: null; targets: RoleTargetInput[] }
  | { base: AgentRoleBase; targets?: RoleTargetInput[] }
);
export type AgentRoleRequest = { workspaceId: string } & (
  | { action: 'list' }
  | AgentRoleSaveRequest
  | { action: 'delete'; base: AgentRoleBase }
);
