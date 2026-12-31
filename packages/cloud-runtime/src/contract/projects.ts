import { z } from 'zod/v4';

export const Project = z
  .object({
    id: z.string().min(1),
    machineId: z.string(),
    name: z.string(),
    rootPath: z.string(),
    repoFullName: z.string().optional(),
    /** A multi-repository project's GitHub members (`projectRun`), in member order. */
    repositories: z.array(z.string()).optional(),
  })
  .meta({ id: 'Project' });

export const CapabilityChoice = z
  .object({
    id: z.string().min(1),
    name: z.string(),
    description: z.string().optional(),
  })
  .meta({ id: 'CapabilityChoice' });

const configOption = {
  id: z.string().min(1),
  name: z.string(),
  description: z.string().optional(),
  category: z.string().optional(),
  options: z.array(CapabilityChoice),
};

export const ConfigOption = z
  .discriminatedUnion('type', [
    z.object({
      ...configOption,
      type: z.literal('select'),
      currentValue: z.string().optional(),
    }),
    z.object({
      ...configOption,
      type: z.literal('boolean'),
      currentValue: z.boolean().optional(),
    }),
  ])
  .meta({ id: 'ConfigOption' });

/**
 * Sanitized provider-level conversation defaults (display/fallback only — never auto-sent
 * as turn overrides). Secret-looking keys are stripped before crossing the host bridge;
 * values stay `z.unknown()` because Swift contract codegen maps them to `JSONValue`.
 */
export const AgentSessionDefaults = z
  .object({
    modelId: z.string().optional(),
    modeId: z.string().optional(),
    configOptionValues: z.record(z.string(), z.unknown()).optional(),
    modelConfigOptionValues: z
      .record(z.string(), z.record(z.string(), z.unknown()))
      .optional(),
  })
  .meta({ id: 'AgentSessionDefaults' });

export const Capability = z
  .object({
    machineId: z.string(),
    /** The agent config (ACP provider) this was probed for; capabilities are per config, as web. */
    agentConfigId: z.string().optional(),
    cliType: z.string(),
    agentType: z.string(),
    models: z.array(CapabilityChoice),
    modes: z.array(CapabilityChoice),
    legacyModes: z.array(CapabilityChoice).optional(),
    fastModes: z.record(z.string(), z.boolean()).optional(),
    reasoningEfforts: z.record(z.string(), z.array(z.string())),
    reasoningEffortConfigId: z.string().optional(),
    configOptions: z.array(ConfigOption).optional(),
    modelConfigOptions: z.record(z.string(), z.array(ConfigOption)).optional(),
    sessionDefaults: AgentSessionDefaults.optional(),
    steer: z.boolean(),
  })
  .meta({ id: 'Capability' });

export const CreationOptionsParams = z
  .object({
    workspaceId: z.string().min(1),
    projectId: z.string().optional(),
    agentConfigId: z.string().min(1).optional(),
    /**
     * Schedule targets: every readable machine's agents, online or not (a
     * schedule runs later, as on Web). New chats omit it and get online agents.
     */
    includeOffline: z.boolean().optional(),
  })
  .meta({ id: 'CreationOptionsParams' });

export const CreationOptions = z
  .object({
    availability: z.enum(['online', 'offline', 'unknown']).optional(),
    onlineMachineIds: z.array(z.string()).optional(),
    sessionId: z.string().min(1),
    project: Project.optional(),
    agents: z.array(
      z.object({
        id: z.string(),
        name: z.string(),
        machineId: z.string(),
        machineName: z.string(),
        cliType: z.string(),
        agentType: z.string(),
        /** This account may refresh the agent's capabilities on its machine (owner or cloud machine). */
        manageable: z.boolean().optional(),
      }),
    ),
    capabilities: z.array(Capability),
  })
  .meta({ id: 'CreationOptions' });
export type CreationOptions = z.input<typeof CreationOptions>;

const browser = {
  workspaceId: z.string().min(1),
  browserId: z.string().min(1),
  userId: z.string(),
};

export const LocalProjectsParams = z
  .discriminatedUnion('action', [
    z.object({ ...browser, action: z.literal('cancel') }),
    z.object({ ...browser, action: z.literal('machines') }),
    z.object({
      ...browser,
      action: z.literal('roots'),
      machineId: z.string().min(1),
    }),
    z.object({
      ...browser,
      action: z.literal('browse'),
      machineId: z.string().min(1),
      path: z.string().max(32768).optional(),
      cursor: z.string().optional(),
    }),
    z.object({
      ...browser,
      action: z.literal('createDirectory'),
      machineId: z.string().min(1),
      path: z.string().min(1).max(32768),
      name: z.string().min(1).max(255),
    }),
    z.object({
      ...browser,
      action: z.literal('add'),
      machineId: z.string().min(1),
      path: z.string().min(1).max(32768),
    }),
  ])
  .meta({ id: 'LocalProjectsParams' });

export const LocalProjectsResult = z
  .discriminatedUnion('outcome', [
    z.object({ outcome: z.literal('cancelled') }),
    z.object({
      outcome: z.literal('machines'),
      machines: z.array(
        z.object({
          id: z.string(),
          name: z.string(),
          os: z.string().optional(),
          online: z.boolean().optional(),
          supportsCreateDirectory: z.boolean(),
          canAdd: z.boolean(),
        }),
      ),
    }),
    z.object({
      outcome: z.literal('roots'),
      platform: z.enum(['darwin', 'linux', 'win32']),
      /** Kept as string (validated `'/' | '\\'` at runtime) because Swift contract codegen emits enum values as case identifiers. */
      pathSeparator: z.string().min(1),
      homeDir: z.string().min(1),
      drives: z.array(z.string()).optional(),
    }),
    z.object({
      outcome: z.literal('directory'),
      path: z.string().min(1),
      parentPath: z.string().nullable(),
      entries: z.array(
        z.object({
          name: z.string(),
          absolutePath: z.string(),
          error: z.string().optional(),
          isGit: z.boolean().optional(),
          hidden: z.boolean().optional(),
          registeredProjectId: z.string().optional(),
        }),
      ),
      truncated: z.boolean(),
      nextCursor: z.string().optional(),
    }),
    z.object({
      outcome: z.literal('directoryCreated'),
      path: z.string().min(1),
    }),
    z.object({
      outcome: z.literal('project'),
      project: Project,
      alreadyRegistered: z.boolean().optional(),
    }),
  ])
  .meta({ id: 'LocalProjectsResult' });

/** The workspace's multi-repository projects (web Project groups): the new-chat picker, Projects and Settings. */
export const ProjectGroupsParams = z
  .object({ workspaceId: z.string().min(1), userId: z.string() })
  .meta({ id: 'ProjectGroupsParams' });

export const ProjectGroupItem = z
  .object({
    id: z.string().min(1),
    name: z.string(),
    /** Its creator; only they can edit or delete it. */
    ownerUserId: z.string(),
    /** The machine its local members pin; null when it runs anywhere. */
    machineId: z.string().nullable(),
    /** Local members on different machines: it cannot start a conversation. */
    conflict: z.boolean(),
    members: z.array(
      z.object({
        id: z.string().min(1),
        kind: z.enum(['github', 'local']),
        label: z.string(),
        repoFullName: z.string().optional(),
        machineId: z.string().optional(),
        localProjectId: z.string().optional(),
        preferLocal: z.boolean().optional(),
        path: z.string(),
      }),
    ),
  })
  .meta({ id: 'ProjectGroupItem' });

export const ProjectGroupsResult = z
  .object({ groups: z.array(ProjectGroupItem) })
  .meta({ id: 'ProjectGroupsResult' });

export const WorktreeScriptConfig = z
  .object({
    bash: z.string().optional(),
    powershell: z.string().optional(),
    timeoutMs: z.number().int().positive().optional(),
  })
  .meta({ id: 'WorktreeScriptConfig' });

export const ProjectHistoryProviderRef = z
  .object({
    cliType: z.string().min(1),
    agentType: z.string().min(1),
    agentConfigId: z.string().min(1).optional(),
  })
  .meta({ id: 'ProjectHistoryProviderRef' });

export const ProjectHistoryItem = z
  .object({
    acpSessionId: z.string().min(1),
    title: z.string(),
    updatedAt: z.string().optional(),
    importedSessionId: z.string().optional(),
    status: z.enum(['available', 'imported', 'sync_conflict']),
  })
  .meta({ id: 'ProjectHistoryItem' });

export const ProjectHistoryProviderState = z
  .object({
    providerKey: z.string().min(1),
    provider: ProjectHistoryProviderRef,
    label: z.string(),
    canSync: z.boolean(),
    lastListedAt: z.number().optional(),
    sessions: z.array(ProjectHistoryItem),
  })
  .meta({ id: 'ProjectHistoryProviderState' });

export const ProjectHistorySyncSummary = z
  .object({
    listed: z.number().int(),
    imported: z.number().int(),
    refreshed: z.number().int(),
    skipped: z.number().int(),
    conflicted: z.number().int(),
    failed: z.number().int(),
    failures: z.array(
      z.object({
        acpSessionId: z.string(),
        message: z.string(),
      }),
    ),
  })
  .meta({ id: 'ProjectHistorySyncSummary' });

export const ProjectDefaultMcpServer = z
  .object({
    id: z.string().min(1),
    name: z.string().min(1),
    transport: z.enum(['stdio', 'http']),
    description: z.string().optional(),
    connectionSummary: z.string().optional(),
    enabledByDefault: z.boolean(),
    configured: z.boolean(),
  })
  .meta({ id: 'ProjectDefaultMcpServer' });

export const ProjectDefaultMcpState = z
  .object({
    servers: z.array(ProjectDefaultMcpServer),
    selectedIds: z.array(z.string()),
    customized: z.boolean(),
    inheritingMachineDefault: z.boolean(),
    canManage: z.boolean(),
    readOnlyReason: z
      .enum(['signed_out', 'not_owner', 'not_in_workspace', 'no_project'])
      .optional(),
  })
  .meta({ id: 'ProjectDefaultMcpState' });

const projectSettingsScope = {
  workspaceId: z.string().min(1),
  userId: z.string(),
};

export const ProjectSettingsParams = z
  .discriminatedUnion('action', [
    z.object({
      ...projectSettingsScope,
      action: z.literal('getWorktree'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('setWorktree'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      phase: z.enum(['setup', 'cleanup']),
      config: WorktreeScriptConfig,
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('getDefaultMcp'),
      projectKind: z.enum(['local', 'github']),
      machineId: z.string().optional(),
      localProjectId: z.string().optional(),
      repoFullName: z.string().optional(),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('setDefaultMcp'),
      projectKind: z.enum(['local', 'github']),
      machineId: z.string().optional(),
      localProjectId: z.string().optional(),
      repoFullName: z.string().optional(),
      serverIds: z.array(z.string()),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('getHistory'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('syncHistory'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      provider: ProjectHistoryProviderRef,
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('importHistory'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      provider: ProjectHistoryProviderRef,
      acpSessionIds: z.array(z.string().min(1)).max(500),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('resolveHistoryConflict'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      provider: ProjectHistoryProviderRef,
      sessionId: z.string().min(1),
      acpSessionId: z.string().min(1),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('deleteLocalProject'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      projectName: z.string().optional(),
      originalRootPath: z.string().optional(),
    }),
    z.object({
      ...projectSettingsScope,
      action: z.literal('renameLocalProject'),
      machineId: z.string().min(1),
      localProjectId: z.string().min(1),
      name: z.string().min(1),
    }),
  ])
  .meta({ id: 'ProjectSettingsParams' });

export const ProjectSettingsResult = z
  .discriminatedUnion('outcome', [
    z.object({
      outcome: z.literal('worktree'),
      shell: z.enum(['bash', 'powershell']),
      setup: WorktreeScriptConfig,
      cleanup: WorktreeScriptConfig,
    }),
    z.object({
      outcome: z.literal('worktreeSaved'),
      phase: z.enum(['setup', 'cleanup']),
      config: WorktreeScriptConfig,
    }),
    z.object({
      outcome: z.literal('defaultMcp'),
      state: ProjectDefaultMcpState,
    }),
    z.object({
      outcome: z.literal('history'),
      providers: z.array(ProjectHistoryProviderState),
    }),
    z.object({
      outcome: z.literal('historySynced'),
      provider: ProjectHistoryProviderState,
    }),
    z.object({
      outcome: z.literal('historyImported'),
      provider: ProjectHistoryProviderState,
      summary: ProjectHistorySyncSummary,
    }),
    z.object({
      outcome: z.literal('historyConflictResolved'),
      provider: ProjectHistoryProviderState,
    }),
    z.object({
      outcome: z.literal('deleted'),
    }),
    z.object({
      outcome: z.literal('renamed'),
      name: z.string(),
    }),
  ])
  .meta({ id: 'ProjectSettingsResult' });
