import { isLodyPromptSuggestion } from 'acp-extension-core';
import {
  PROMPT_SUGGESTION_LIMITS,
  type PromptSuggestionEntry,
} from '../contract/sync.ts';
import {
  CHANNEL_POLICY,
  metaEphemeralURL,
  watchMetaEphemeral,
  type EphemeralGrant,
  type PlaintextEphemeralGrant,
} from './ephemeral-channel.ts';

/**
 * Official Lody prompt-suggestions ephemeral protocol (`@lody/shared/prompt-suggestions`).
 * Read-only, plaintext-only subscriber on `{workspace}:meta?ephemeral=prompt-suggestions`.
 */
export const PROMPT_SUGGESTION_CHANNEL = 'prompt-suggestions' as const;
export const PROMPT_SUGGESTION_TTL_MS =
  CHANNEL_POLICY['prompt-suggestions'].ttlMs;

export type { PromptSuggestionEntry };

export function promptSuggestionKey(
  machineId: string,
  sessionId: string,
): string {
  return `${encodeURIComponent(machineId)}:${encodeURIComponent(sessionId)}`;
}

export function promptSuggestionsURL(
  grant: PlaintextEphemeralGrant,
  workspace: string,
): string {
  return metaEphemeralURL(PROMPT_SUGGESTION_CHANNEL, grant, workspace);
}

export function parsePromptSuggestionEntry(
  key: string,
  value: unknown,
): PromptSuggestionEntry | null {
  if (!isLodyPromptSuggestion(value)) return null;
  const { maxIdLength, maxTextLength } = PROMPT_SUGGESTION_LIMITS;
  const machineId = (value as Record<string, unknown>).machineId;
  if (
    typeof machineId !== 'string' ||
    machineId.length === 0 ||
    machineId.length > maxIdLength ||
    value.sessionId.length > maxIdLength
  ) {
    return null;
  }
  if (
    (value.sourceTurnId !== undefined &&
      value.sourceTurnId.length > maxIdLength) ||
    (value.suggestionId !== undefined &&
      value.suggestionId.length > maxIdLength)
  ) {
    return null;
  }
  if (key !== promptSuggestionKey(machineId, value.sessionId)) return null;
  if (value.result.type !== 'completed') return null;
  const { text } = value.result;
  if (
    typeof text !== 'string' ||
    text.length > maxTextLength ||
    text.trim().length === 0
  ) {
    return null;
  }
  return { machineId, sessionId: value.sessionId, text };
}

export function activePromptSuggestions(
  states: Record<string, unknown>,
): PromptSuggestionEntry[] {
  if (!states || typeof states !== 'object') return [];
  const entries: PromptSuggestionEntry[] = [];
  for (const [key, value] of Object.entries(states)) {
    const parsed = parsePromptSuggestionEntry(key, value);
    if (parsed) entries.push(parsed);
  }
  entries.sort((a, b) => {
    if (a.machineId !== b.machineId) {
      return a.machineId < b.machineId ? -1 : 1;
    }
    if (a.sessionId !== b.sessionId) {
      return a.sessionId < b.sessionId ? -1 : 1;
    }
    return 0;
  });
  return entries.length > PROMPT_SUGGESTION_LIMITS.maxEntries
    ? entries.slice(0, PROMPT_SUGGESTION_LIMITS.maxEntries)
    : entries;
}

export function watchPromptSuggestions(
  workspace: string,
  getGrant: () => Promise<EphemeralGrant>,
  publish: (suggestions: PromptSuggestionEntry[]) => void,
): () => void {
  let last = '';
  const emit = (entries: PromptSuggestionEntry[]) => {
    const next = JSON.stringify(entries);
    if (last === next) return;
    last = next;
    publish(entries);
  };
  return watchMetaEphemeral({
    channel: PROMPT_SUGGESTION_CHANNEL,
    workspace,
    getGrant,
    onDisconnect: () => emit([]),
    onSnapshot: (states) => emit(activePromptSuggestions(states)),
  });
}
