import test from 'node:test';
import assert from 'node:assert/strict';
import {
  activePromptSuggestions,
  promptSuggestionKey,
  promptSuggestionsURL,
} from '../../../../packages/cloud-runtime/src/runtime/prompt-suggestions.ts';
import { PROMPT_SUGGESTION_LIMITS } from '../../../../packages/cloud-runtime/src/contract/sync.ts';

test('promptSuggestionsURL builds shard and direct plaintext URLs and rejects encrypted grants', () => {
  assert.equal(
    promptSuggestionsURL(
      {
        token: 'secret',
        gatewayBaseUrl: 'https://api.streams.example.org',
        shardHostSuffix: 'streams.example.org',
      },
      'ws_1',
    ),
    'https://presence.streams.example.org/ds/lody/ws_1%3Ameta?ephemeral=prompt-suggestions',
  );
  assert.equal(
    promptSuggestionsURL(
      { token: 'secret', gatewayBaseUrl: 'https://streams.example.org/' },
      'ws_1',
    ),
    'https://streams.example.org/ds/lody/ws_1%3Ameta?ephemeral=prompt-suggestions',
  );
  assert.throws(
    () =>
      promptSuggestionsURL(
        {
          token: 'secret',
          gatewayBaseUrl: 'https://streams.example.org/',
          bucketId: 'lody-e2ee-content',
          encrypted: true,
        },
        'ws_enc',
      ),
    /ephemeral_channel_plaintext_only:prompt-suggestions/,
  );
});

test('activePromptSuggestions enforces acp-extension-core shape, key binding, bounds, and 512 entry cap', () => {
  const overId = 'a'.repeat(PROMPT_SUGGESTION_LIMITS.maxIdLength + 1);
  const states = {
    [promptSuggestionKey('m/2', 's:b')]: {
      machineId: 'm/2',
      sessionId: 's:b',
      sourceTurnId: 'turn-1',
      suggestionId: 'sug-1',
      result: { type: 'completed', text: 'Run unit tests' },
    },
    [promptSuggestionKey('m1', 's1')]: {
      machineId: 'm1',
      sessionId: 's1',
      result: { type: 'completed', text: 'Explain the diff' },
    },
    [promptSuggestionKey('m1', 'spoofed')]: {
      machineId: 'm1',
      sessionId: 'real',
      result: { type: 'completed', text: 'Should be ignored' },
    },
    [promptSuggestionKey('m1', 'empty-turn')]: {
      machineId: 'm1',
      sessionId: 'empty-turn',
      sourceTurnId: '',
      result: { type: 'completed', text: 'Reject empty sourceTurnId' },
    },
    [promptSuggestionKey('m1', 'empty-sug')]: {
      machineId: 'm1',
      sessionId: 'empty-sug',
      suggestionId: '',
      result: { type: 'completed', text: 'Reject empty suggestionId' },
    },
    [promptSuggestionKey('m1', 'over-turn')]: {
      machineId: 'm1',
      sessionId: 'over-turn',
      sourceTurnId: overId,
      result: { type: 'completed', text: 'Reject oversized sourceTurnId' },
    },
    [promptSuggestionKey(overId, 's-over-m')]: {
      machineId: overId,
      sessionId: 's-over-m',
      result: { type: 'completed', text: 'Reject oversized machineId' },
    },
    [promptSuggestionKey('m1', overId)]: {
      machineId: 'm1',
      sessionId: overId,
      result: { type: 'completed', text: 'Reject oversized sessionId' },
    },
    [promptSuggestionKey('m1', 's2')]: {
      machineId: 'm1',
      sessionId: 's2',
      result: { type: 'failed' },
    },
    [promptSuggestionKey('m1', 's3')]: {
      machineId: 'm1',
      sessionId: 's3',
      result: { type: 'completed', text: null },
    },
    [promptSuggestionKey('m1', 's4')]: {
      machineId: 'm1',
      sessionId: 's4',
      result: { type: 'completed', text: '   \n\t ' },
    },
    [promptSuggestionKey('m1', 's5')]: {
      machineId: 'm1',
      sessionId: 's5',
      result: {
        type: 'completed',
        text: 'x'.repeat(PROMPT_SUGGESTION_LIMITS.maxTextLength + 1),
      },
    },
    bad: null,
  };
  assert.deepEqual(activePromptSuggestions(states), [
    { machineId: 'm/2', sessionId: 's:b', text: 'Run unit tests' },
    { machineId: 'm1', sessionId: 's1', text: 'Explain the diff' },
  ]);

  // Bounded snapshot cap (512 deterministic sorted entries).
  const many = {};
  for (let i = 0; i < PROMPT_SUGGESTION_LIMITS.maxEntries + 15; i += 1) {
    const sid = `s-${String(i).padStart(4, '0')}`;
    many[promptSuggestionKey('m1', sid)] = {
      machineId: 'm1',
      sessionId: sid,
      result: { type: 'completed', text: `Next ${i}` },
    };
  }
  const capped = activePromptSuggestions(many);
  assert.equal(capped.length, PROMPT_SUGGESTION_LIMITS.maxEntries);
  assert.equal(capped[0].sessionId, 's-0000');
  assert.equal(
    capped.at(-1).sessionId,
    `s-${String(PROMPT_SUGGESTION_LIMITS.maxEntries - 1).padStart(4, '0')}`,
  );
});
