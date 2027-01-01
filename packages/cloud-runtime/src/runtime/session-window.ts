import type { Envelope } from './project.ts';

/** Keep room for the outer runtime event and the host's 12 MiB guard. */
export const SESSION_WINDOW_BYTES = 8 * 1024 * 1024;
export const HOST_SESSION_BYTES = 12 * 1024 * 1024;

// Item summaries are immutable across delivery and status changes. Cache
// their measurements independently of the accepted window's encoding.
const encodedItems = new WeakMap<object, { bytes: number; json?: string }>();

// Account for controls and queue bubbles before keeping the newest complete
// turns. Only allocate JSON for a window that has passed the byte check.
export function encodeWindow(
  snapshot: Envelope,
  historyLength: number,
  limit = SESSION_WINDOW_BYTES,
): string | { turns: number } {
  const { entries, ...header } = snapshot;
  let remaining = limit - jsonBytes({ ...header, entries: [] }, limit);
  let turns = 0;
  for (let i = entries.length - 1; i >= 0; i--) {
    if (i < entries.length - 1) remaining--;
    const { items, ...entry } = entries[i];
    remaining -= jsonBytes({ ...entry, items: [] }, remaining);
    for (const [position, item] of items.entries()) {
      if (position) remaining--;
      const cached = encodedItems.get(item);
      const bytes = cached?.bytes ?? jsonBytes(item, remaining);
      remaining -= bytes;
      if (remaining < 0) break;
      if (!cached) encodedItems.set(item, { bytes });
    }
    if (remaining < 0) return { turns: Math.max(1, turns) };
    // projectSession appends queued user bubbles after the transcript.
    if (i < historyLength && entry.role === 'user') turns++;
  }
  if (remaining < 0) return { turns: 1 };

  const parts = [JSON.stringify(header).slice(0, -1) + ',"entries":['];
  for (const { items, ...entry } of entries) {
    if (parts.length > 1) parts.push(',');
    parts.push(JSON.stringify(entry).slice(0, -1) + ',"items":[');
    for (const [position, item] of items.entries()) {
      const encoded = encodedItems.get(item)!;
      if (position) parts.push(',');
      parts.push((encoded.json ??= JSON.stringify(item)));
    }
    parts.push(']}');
  }
  parts.push(']}');
  return parts.join('');
}

export function textPreview(text: Pick<string, 'slice' | 'length'>) {
  const edge = 32 * 1024;
  if (text.length <= edge * 2) return;
  const head = text.slice(0, edge).replace(/[\uD800-\uDBFF]$/, '');
  const tail = text
    .slice(text.length - edge, text.length)
    .replace(/^[\uDC00-\uDFFF]/, '');
  return head + '\n\n…\n\n' + tail;
}

/** Several individually valid text blocks can still overflow one user turn. */
export function compactAssistantOutput(snapshot: Envelope) {
  snapshot.entries = snapshot.entries.map((entry) => {
    if (entry.role !== 'assistant') return entry;
    const items = entry.items.map((item) => {
      if (
        (item.type !== 'text' && item.type !== 'thought') ||
        !('text' in item)
      )
        return item;
      const text = textPreview(item.text);
      if (!text) return item;
      return { itemId: item.itemId, rev: item.rev, type: item.type, text };
    });
    return { ...entry, items };
  });
}

// Measure plain wire values before allocating a potentially oversized JSON string
// and a second UTF-8 copy. Stop as soon as the current window cannot fit.
export function jsonBytes(value: unknown, limit: number): number {
  if (typeof value === 'string') {
    let bytes = 2 + value.length;
    for (let i = 0; i < value.length && bytes <= limit; i++) {
      const c = value.charCodeAt(i);
      if (c === 34 || c === 92) bytes++;
      else if (c < 32) bytes += c === 11 || c < 8 || c > 13 ? 5 : 1;
      else if (c >= 0xd800 && c <= 0xdfff) {
        if (value.codePointAt(i)! > 0xffff) {
          bytes += 2;
          i++;
        } else bytes += 5; // An unpaired surrogate is escaped as \uXXXX.
      } else if (c >= 0x800) bytes += 2;
      else if (c >= 0x80) bytes++;
    }
    return bytes;
  }
  if (value == null) return 4;
  if (typeof value !== 'object') return JSON.stringify(value).length;
  let bytes = 2;
  if (Array.isArray(value)) {
    for (const item of value) {
      if (bytes > 2) bytes++;
      bytes += jsonBytes(item, limit - bytes);
      if (bytes > limit) break;
    }
  } else {
    const record = value as Record<string, unknown>;
    for (const key in record) {
      if (record[key] === undefined || !Object.hasOwn(record, key)) continue;
      if (bytes > 2) bytes++;
      bytes += jsonBytes(key, limit - bytes) + 1;
      bytes += jsonBytes(record[key], limit - bytes);
      if (bytes > limit) break;
    }
  }
  return bytes;
}
