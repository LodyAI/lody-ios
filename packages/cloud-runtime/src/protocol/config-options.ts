/**
 * Shared sanitization and effort-key invariants for ACP configOptionValues.
 *
 * Invariants that types cannot enforce:
 * - Secret-looking option keys (matching `isSensitiveConfigOptionKey`) are
 *   stripped before values cross the runtime↔host bridge or enter session state.
 * - Option records are bounded to at most `maxKeys` (default 64) entries with
 *   key length 1..128 and values of `boolean` or non-empty `string <= 512`.
 * - Setting or clearing `reasoningEffort` is mutually exclusive across every
 *   effort alias (`EFFORT_CONFIG_IDS`) so stale aliases from previous turns or
 *   other clients never shadow the new choice.
 */

const SENSITIVE_OPTION_KEY =
  /(?:api[_-]?key|auth|bearer|credential|password|passwd|secret|token)/i;

export const EFFORT_CONFIG_IDS = [
  'reasoning_effort',
  'effort',
  'thought_level',
  'thinking',
] as const;

export const FAST_MODE_CONFIG_IDS = ['fast-mode', 'fast'] as const;

export const MODEL_SCOPED_DEFAULT_IDS = new Set<string>([
  ...EFFORT_CONFIG_IDS,
  ...FAST_MODE_CONFIG_IDS,
]);

export function isSensitiveConfigOptionKey(id: string): boolean {
  return SENSITIVE_OPTION_KEY.test(id);
}

export function sanitizeConfigOptionValues(
  raw: unknown,
  maxKeys = 64,
  isSensitive: (key: string) => boolean = isSensitiveConfigOptionKey,
): Record<string, string | boolean> {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {};
  const entries = Object.entries(raw as Record<string, unknown>).filter(
    ([key, value]) =>
      key.length > 0 &&
      key.length <= 128 &&
      !isSensitive(key) &&
      (typeof value === 'boolean' ||
        (typeof value === 'string' && value.length > 0 && value.length <= 512)),
  ) as [string, string | boolean][];
  return Object.fromEntries(entries.slice(0, maxKeys));
}

export function applyReasoningEffortOption(
  target: Record<string, unknown>,
  reasoningEffort: string | null | undefined,
  reasoningEffortConfigId?: string,
): void {
  if (reasoningEffort === undefined) return;
  const activeKey = reasoningEffortConfigId || 'reasoning_effort';
  for (const alias of EFFORT_CONFIG_IDS) {
    if (reasoningEffort === null || alias !== activeKey) {
      delete target[alias];
    }
  }
  if (reasoningEffort === null) {
    delete target[activeKey];
  } else {
    target[activeKey] = reasoningEffort;
  }
}
