import type {
  AgentSessionDefaults,
  Capability,
  ModelChoice,
  ConfigOption,
} from '../models/send.ts';
import {
  FAST_MODE_CONFIG_IDS,
  MODEL_SCOPED_DEFAULT_IDS,
} from './config-options.ts';

export const isThoughtLevel = (option: ConfigOption) =>
  option.type === 'select' &&
  (option.category === 'thought_level' ||
    option.id === 'reasoning_effort' ||
    option.id === 'thought_level');

export const validConfigValue = (option: ConfigOption, value: unknown) =>
  option.type === 'boolean'
    ? typeof value === 'boolean'
    : typeof value === 'string' &&
      option.options.some((item) => item.id === value);

function modelSelectorCurrentValue(
  options: readonly ConfigOption[] | undefined,
): string | undefined {
  const current = options?.find(
    (option) => option.type === 'select' && option.category === 'model',
  )?.currentValue;
  return typeof current === 'string' && current.length > 0
    ? current
    : undefined;
}

function defaultsModelId(
  defaults: AgentSessionDefaults | undefined,
): string | undefined {
  const rawModel = defaults?.configOptionValues?.model;
  return (
    defaults?.modelId ?? (typeof rawModel === 'string' ? rawModel : undefined)
  );
}

/**
 * Resolves provider-level `sessionDefaults` for `targetModelId`.
 *
 * Invariant: Flat model-scoped keys (`MODEL_SCOPED_DEFAULT_IDS`) apply ONLY
 * when `targetModelId` matches the defaults' own model (or neither names a
 * model). Per-model `modelConfigOptionValues[targetModelId]` overlays on top.
 */
export function sessionDefaultValuesFor(
  defaults: AgentSessionDefaults | undefined,
  targetModelId?: string,
): Record<string, string | boolean> {
  if (!defaults) return {};
  const raw = defaults.configOptionValues ?? {};
  const baseModel = defaultsModelId(defaults);
  const matchesDefaultsModel =
    !baseModel || !targetModelId || targetModelId === baseModel;
  const resolved: Record<string, string | boolean> = {};
  for (const [id, value] of Object.entries(raw)) {
    if (!matchesDefaultsModel && MODEL_SCOPED_DEFAULT_IDS.has(id)) continue;
    resolved[id] = value;
  }
  if (targetModelId && defaults.modelConfigOptionValues?.[targetModelId]) {
    Object.assign(resolved, defaults.modelConfigOptionValues[targetModelId]);
  }
  return resolved;
}

/**
 * Composes the option list for `modelId` and reports whether its `currentValue`
 * fields actually describe `modelId`.
 *
 * Invariant: When `describesModel` is `false` (borrowed snapshot from another
 * probed model), callers may read option shape/choices but must NEVER borrow
 * `option.currentValue` as a default for `modelId`.
 */
export function resolveConfigOptionsFor(
  capability?: Capability,
  modelId?: string,
): { options: ConfigOption[]; describesModel: boolean } {
  const snapshot = capability?.configOptions ?? [];
  const snapshotModelId = modelSelectorCurrentValue(snapshot);
  if (!modelId || !snapshotModelId || modelId === snapshotModelId) {
    return { options: snapshot, describesModel: true };
  }
  const observed = capability?.modelConfigOptions?.[modelId];
  if (!observed) {
    return { options: snapshot, describesModel: false };
  }
  const observedById = new Map(observed.map((option) => [option.id, option]));
  const composed: ConfigOption[] = [];
  const used = new Set<string>();
  for (const option of snapshot) {
    if (option.type === 'select' && option.category === 'model') {
      composed.push(option);
      continue;
    }
    const replacement = observedById.get(option.id);
    if (replacement) {
      composed.push(replacement);
      used.add(option.id);
    }
  }
  for (const option of observed) {
    if (
      !used.has(option.id) &&
      !(option.type === 'select' && option.category === 'model')
    ) {
      composed.push(option);
    }
  }
  return { options: composed, describesModel: true };
}

export function effectiveConfigOptionsFor(
  capability?: Capability,
  modelId?: string,
): ConfigOption[] {
  return resolveConfigOptionsFor(capability, modelId).options;
}

function defaultModelIdFor(capability?: Capability): string | undefined {
  return (
    defaultsModelId(capability?.sessionDefaults) ??
    modelSelectorCurrentValue(capability?.configOptions)
  );
}

export function effortsFor(capability?: Capability, modelId?: string) {
  const model = modelId ?? defaultModelIdFor(capability);
  if (typeof model === 'string' && capability?.reasoningEfforts[model])
    return capability.reasoningEfforts[model];
  // Agents without a per-model catalog publish the current ladder in configOptions.
  return (
    effectiveConfigOptionsFor(capability, model)
      .find(isThoughtLevel)
      ?.options.map((option) => option.id) ?? []
  );
}

export function fastModeFor(
  capability: Capability | undefined,
  choice: ModelChoice,
) {
  const model = choice.modelId ?? defaultModelIdFor(capability);
  if (typeof model === 'string' && capability?.fastModes?.[model] === false)
    return undefined;
  const resolved = resolveConfigOptionsFor(capability, model);
  const option = resolved.options.find(
    (item) =>
      (FAST_MODE_CONFIG_IDS as readonly string[]).includes(item.id) &&
      item.type === 'boolean',
  );
  if (!option) return undefined;
  const defaults = sessionDefaultValuesFor(capability?.sessionDefaults, model);
  const observedCurrent = resolved.describesModel
    ? option.currentValue
    : undefined;
  const value =
    choice.configOptionValues?.[option.id] ??
    defaults[option.id] ??
    observedCurrent;
  return { id: option.id, enabled: value === true };
}

export function withFastMode(
  capability: Capability | undefined,
  choice: ModelChoice,
  enabled: boolean,
): ModelChoice {
  const mode = fastModeFor(capability, choice);
  if (!mode) return choice;
  return {
    ...choice,
    configOptionValues: { ...choice.configOptionValues, [mode.id]: enabled },
  };
}

// Match @lody/shared BUILTIN_DEFAULT_MODE_IDS and resolvePermissionModeFace:
// explicit permissions, legacy modes, then a generic mode selector.
const BUILTIN_DEFAULT_MODE_IDS: Record<string, string> = {
  antigravity: 'default',
  kimi: 'auto',
  grok: 'default',
  claude: 'auto',
  codex: 'agent-auto-review',
  deepseek: 'workspace-write',
};

export function builtinDefaultModeId(
  cliType?: string,
  agentType?: string,
): string | undefined {
  return cliType === 'builtin' && agentType
    ? BUILTIN_DEFAULT_MODE_IDS[agentType]
    : undefined;
}

export function permissionModeFor(
  capability: Capability | undefined,
  choice: ModelChoice,
) {
  const model = choice.modelId ?? defaultModelIdFor(capability);
  const defaults = sessionDefaultValuesFor(capability?.sessionDefaults, model);
  const resolved = resolveConfigOptionsFor(capability, model);
  const selectors = resolved.options.filter((item) => item.type === 'select');
  const explicitOption = selectors.find(
    (item) => item.id === 'permission_mode' || item.category === '_permission',
  );
  const modeOption = selectors.find(
    (item) =>
      item.category === 'mode' &&
      item.id !== 'interaction_mode' &&
      !isThoughtLevel(item),
  );
  const builtinDefault = builtinDefaultModeId(
    capability?.cliType,
    capability?.agentType,
  );
  const modes = capability?.legacyModes ?? capability?.modes ?? [];
  if (!explicitOption && modes.length) {
    const validMode = (candidate: unknown): string | undefined =>
      typeof candidate === 'string' &&
      modes.some((item) => item.id === candidate)
        ? candidate
        : undefined;
    const observedMode = resolved.describesModel
      ? modeOption?.currentValue
      : undefined;
    const value =
      validMode(choice.modeId) ??
      (modeOption
        ? validMode(choice.configOptionValues?.[modeOption.id])
        : undefined) ??
      validMode(capability?.sessionDefaults?.modeId) ??
      (modeOption ? validMode(defaults[modeOption.id]) : undefined) ??
      validMode(builtinDefault) ??
      validMode(observedMode);
    return {
      options: modes,
      value,
      configId: undefined,
    };
  }
  const option = explicitOption ?? modeOption;
  if (!option?.options.length) return undefined;
  const validForOption = (candidate: unknown): string | undefined =>
    typeof candidate === 'string' && validConfigValue(option, candidate)
      ? candidate
      : undefined;
  const observedCurrent = resolved.describesModel
    ? option.currentValue
    : undefined;
  const value =
    validForOption(choice.configOptionValues?.[option.id]) ??
    (!explicitOption ? validForOption(choice.modeId) : undefined) ??
    validForOption(defaults[option.id]) ??
    (!explicitOption
      ? validForOption(capability?.sessionDefaults?.modeId)
      : undefined) ??
    validForOption(builtinDefault) ??
    validForOption(observedCurrent);
  return {
    options: option.options,
    value,
    configId: option.id,
  };
}

export function withPermissionMode(
  capability: Capability | undefined,
  choice: ModelChoice,
  value: string,
): ModelChoice {
  const permission = permissionModeFor(capability, choice);
  if (!permission?.options.some((item) => item.id === value)) return choice;
  if (permission.configId)
    return {
      ...choice,
      configOptionValues: {
        ...choice.configOptionValues,
        [permission.configId]: value,
      },
    };
  return { ...choice, modeId: value };
}
