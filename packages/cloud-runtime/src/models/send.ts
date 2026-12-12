import type { Project } from './catalog.ts';

export type CapabilityChoice = {
  id: string;
  name: string;
  description?: string;
};

export type ConfigOption = {
  id: string;
  name: string;
  description?: string;
  category?: string;
  options: CapabilityChoice[];
} & (
  | { type: 'select'; currentValue?: string }
  | { type: 'boolean'; currentValue?: boolean }
);

export type AgentSessionDefaults = {
  modelId?: string;
  modeId?: string;
  configOptionValues?: Record<string, string | boolean>;
  modelConfigOptionValues?: Record<string, Record<string, string | boolean>>;
};

export type Capability = {
  machineId: string;
  /** The agent config (ACP provider) this was probed for; capabilities are per config, as web. */
  agentConfigId?: string;
  cliType: string;
  agentType: string;
  models: CapabilityChoice[];
  modes: CapabilityChoice[];
  // Actual legacy ACP modes, before the model picker folds in config selectors.
  legacyModes?: CapabilityChoice[];
  reasoningEfforts: Record<string, string[]>;
  fastModes?: Record<string, boolean>;
  reasoningEffortConfigId?: string;
  configOptions?: ConfigOption[];
  /** Per-model observed config options (from desktop capability refresh), preserving each model's own currentValue and labels. */
  modelConfigOptions?: Record<string, ConfigOption[]>;
  /** Provider conversation defaults from `agentConfig.sessionDefaults` (display/effective fallback only, never auto-sent as overrides). */
  sessionDefaults?: AgentSessionDefaults;
  steer: boolean;
};

export type CreationOptions = {
  availability?: 'online' | 'offline' | 'unknown';
  onlineMachineIds?: string[];
  sessionId: string;
  project?: Project;
  agents: {
    id: string;
    name: string;
    machineId: string;
    machineName: string;
    cliType: string;
    agentType: string;
  }[];
  capabilities: Capability[];
};

export type ModelChoice = {
  modelId?: string;
  effort?: string;
  modeId?: string;
  configOptionValues?: Record<string, string | boolean>;
};

export type ProjectPrefs = ModelChoice & {
  machineId?: string;
  agentKey?: string;
};

export type CreatePrefs = {
  projectId?: string;
  context?: 'project' | 'chat';
  projects?: Record<string, ProjectPrefs>;
  modelChoices?: Record<string, ModelChoice>;
};
