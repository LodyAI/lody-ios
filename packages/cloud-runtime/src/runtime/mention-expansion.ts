import type {
  MentionCatalog,
  MentionCategory,
  MentionItem,
} from '../models/mentions';
import {
  CODE_SPAN_SOURCE,
  EXPANDED_ROLE_SOURCE,
  EXPANDED_SESSION_SOURCE,
  EXPANDED_SKILL_SOURCE,
  QUOTED_PATH_SOURCE,
  mentionPrompt,
} from '../protocol/message-references.ts';

// Explicit session/Role IDs survive native text-only draft restoration and
// renames. Code spans/fences, quoted file references, and already-expanded
// skill/session/Role blocks own their text so copied prompts never re-expand.
// A session/Role chip may follow non-ASCII text with no space (`让@role:<id>`);
// a skill keeps its whitespace boundary and requires a letter so prose like
// `价格$5`, `costs $100`, or `$1` stays prose.
//
// Invariant: Named capture groups (`skill`, `ref`) keep token extraction
// immune to capture groups inside shared skip branches (`EXPANDED_SKILL_SOURCE`).
const referencePattern = new RegExp(
  [
    CODE_SPAN_SOURCE,
    QUOTED_PATH_SOURCE,
    EXPANDED_SKILL_SOURCE,
    EXPANDED_SESSION_SOURCE,
    EXPANDED_ROLE_SOURCE,
    '(?<skillSpace>^|\\s)(?<skill>\\$(?=[^\\s$@]*\\p{L})[^\\s$@]+)(?=\\s|$)',
    '(?<refSpace>^|\\s|(?<![\\w$@./:-]))(?<ref>@session:[^\\s@]+|@role:[^\\s@]+(?:@[^\\s@]+)?)(?=\\s|$)',
  ].join('|'),
  'gu',
);

function categoryOf(token: string): MentionCategory {
  if (token.startsWith('$')) return 'skill';
  if (token.startsWith('@session:')) return 'session';
  return 'role';
}

export async function expandMentions(
  text: string,
  load: (category: MentionCategory) => Promise<MentionCatalog>,
): Promise<string> {
  const categories = new Set<MentionCategory>();
  for (const match of text.matchAll(referencePattern)) {
    const token = match.groups?.skill ?? match.groups?.ref;
    if (token) categories.add(categoryOf(token));
  }
  try {
    const catalogs = await Promise.all(
      [...categories].map(async (category) => {
        const catalog = await load(category);
        // A partial skill scan can hide a project override. Role IDs bind to an
        // exact live target, so missing rows on another machine cannot shadow it.
        if (catalog.truncated || (catalog.incomplete && category !== 'role'))
          throw new Error('mention_catalog_incomplete');
        return catalog;
      }),
    );
    const items = catalogs.flatMap((catalog) => catalog.items);
    for (const match of text.matchAll(referencePattern)) {
      const ref = match.groups?.ref;
      if (
        ref?.startsWith('@role:') &&
        !items.some((item) => item.insertText === ref)
      )
        throw new Error('role_unavailable');
    }
    return expandMentionText(text, items);
  } catch {
    throw new Error('mention_expansion_failed');
  }
}

export function expandMentionText(
  text: string,
  items: readonly MentionItem[],
): string {
  const byToken = new Map<string, MentionItem>();
  const ambiguous = new Set<string>();
  for (const item of items) {
    if (!item.insertText) continue;
    if (byToken.has(item.insertText)) ambiguous.add(item.insertText);
    byToken.set(item.insertText, item);
  }
  // One pass over the original text: expansion text is never re-interpreted.
  let result = '';
  let cursor = 0;
  for (const match of text.matchAll(referencePattern)) {
    const index = match.index ?? 0;
    const whole = match[0];
    const skill = match.groups?.skill;
    const ref = match.groups?.ref;
    const token = skill ?? ref;
    if (!token) continue;
    const item = byToken.get(token);
    if (!item) continue;
    if (ambiguous.has(token)) throw new Error('ambiguous_mention');
    if (
      item.kind === 'skill' &&
      /^\s*\[Skill Path\]\(/.test(text.slice(index + whole.length))
    )
      continue;
    const space =
      (skill ? match.groups?.skillSpace : match.groups?.refSpace) ?? '';
    result += text.slice(cursor, index) + space + mentionPrompt(item);
    cursor = index + whole.length;
  }
  return result + text.slice(cursor);
}
