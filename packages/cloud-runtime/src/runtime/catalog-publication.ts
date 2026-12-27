import type { Catalog } from '../models/catalog.ts';
import type { createChannel } from './channel.ts';
import type { CatalogDeltaEvent } from '../contract/core.ts';
import type { z } from 'zod/v4';

type Frame = z.infer<typeof CatalogDeltaEvent>;
type Table = Frame['table'];
type Part = Pick<Frame, 'table' | 'runs'>;
type Projection = Record<Table, string[]>;
const tables = ['projects', 'sessions', 'metadata'] as const;

// Splitting before object keys keeps individual Status rows reusable. This
// is only a compression hint. Joining the fragments must restore the exact
// JSON, including new fields and nested layouts, without a second schema.
function fragments(text: string) {
  const rows: string[] = [];
  let start = 0;
  for (;;) {
    const end = text.indexOf('{"', start + 1);
    if (end < 0) break;
    rows.push(text.slice(start, end));
    start = end;
  }
  rows.push(text.slice(start));
  return rows;
}

function same(a: string[], b: string[]) {
  return a.length === b.length && a.every((item, i) => item === b[i]);
}

// A changed table is an ordered list of old ranges and new rows. Omission
// keeps a table, an empty run list clears it. Never refer to a staged row.
function appendTable(
  parts: Part[],
  table: Table,
  rows: string[],
  old: string[],
) {
  // Most revisions replace a few rows. Copy equal ends directly and only
  // index the middle, keeping source ranges disjoint even for duplicate rows.
  let start = 0;
  const limit = Math.min(rows.length, old.length);
  while (start < limit && rows[start] === old[start]) start++;
  let end = rows.length;
  let oldEnd = old.length;
  while (start < end && start < oldEnd && rows[end - 1] === old[oldEnd - 1]) {
    end--;
    oldEnd--;
  }
  // A single Status edit often changes the same slot in both mine and team.
  // Reserve aligned rows before matching moves so duplicates still consume
  // each source at most once. Avoid hashing the long unchanged middle.
  const aligned = end === oldEnd;
  const positions = new Map<string, number[]>();
  for (let i = oldEnd - 1; i >= start; i--) {
    const row = old[i]!;
    if (aligned && rows[i] === row) continue;
    const indices = positions.get(row);
    if (indices) indices.push(i);
    else positions.set(row, [i]);
  }
  let part: Part = { table, runs: [] };
  parts.push(part);
  let units = 0;
  if (start) part.runs.push({ type: 'copy', source: 0, count: start });
  for (let i = start; i < end; i++) {
    const row = rows[i]!;
    const source = aligned && old[i] === row ? i : positions.get(row)?.pop();
    const cost = source === undefined ? row.length + 4 : 0;
    if ((units && units + cost > 128 * 1024) || part.runs.length >= 512) {
      part = { table, runs: [] };
      parts.push(part);
      units = 0;
    }
    if (parts.length > 4096) return false;
    const last = part.runs.at(-1);
    if (source === undefined) {
      // One literal cannot be split across messages. Leave space for its envelope.
      if (
        row.length > 1024 * 1024 &&
        new TextEncoder().encode(JSON.stringify(row)).length >
          8 * 1024 * 1024 - 4096
      )
        return false;
      if (last?.type === 'insert') last.rows.push(row);
      else part.runs.push({ type: 'insert', rows: [row] });
    } else if (last?.type === 'copy' && last.source + last.count === source) {
      last.count++;
    } else {
      part.runs.push({ type: 'copy', source, count: 1 });
    }
    units += cost;
  }
  if (end < rows.length) {
    if (part.runs.length >= 512) {
      part = { table, runs: [] };
      parts.push(part);
    }
    part.runs.push({ type: 'copy', source: oldEnd, count: rows.length - end });
  }
  return parts.length <= 4096;
}

// The meta projector preserves source order on edits. Reuse the permutation
// only when every sort key matches by position, including stable ties.
export class SessionCreationOrder {
  private last?: { input: Catalog['sessions']; output: Catalog['sessions'] };
  private keys: string[] = [];
  private order: number[] = [];

  sorted(rows: Catalog['sessions']) {
    // Projectors replace edited arrays. Preserve identity on machine-only ticks.
    if (this.last?.input === rows) return this.last.output;
    if (
      this.keys.length !== rows.length ||
      !rows.every((row, i) => row.createdAt === this.keys[i])
    ) {
      const keys = rows.map((row) => row.createdAt);
      this.order = rows
        .map((_, i) => i)
        .sort((a, b) =>
          keys[b]! < keys[a]! ? -1 : keys[b]! > keys[a]! ? 1 : 0,
        );
      this.keys = keys;
    }
    const output = this.order.map((i) => rows[i]!);
    this.last = { input: rows, output };
    return output;
  }
}

export class CatalogPublication {
  private previous?: Projection;
  private revision = 0;
  private offset = 0;
  // The meta projector replaces changed session objects, including local edits.
  private readonly encoded = new WeakMap<object, string>();
  private encode = (row: object) => {
    let text = this.encoded.get(row);
    if (text === undefined) {
      text = JSON.stringify(row);
      this.encoded.set(row, text);
    }
    return text;
  };

  // The two scopes commonly share the same immutable layout. Encode its
  // fragments once, including across machine updates that leave it unchanged.
  private readonly layouts = new WeakMap<object, string[]>();
  private layoutRows(layout: object) {
    let rows = this.layouts.get(layout);
    if (!rows) {
      rows = fragments(JSON.stringify(layout));
      this.layouts.set(layout, rows);
    }
    return rows;
  }

  private metadata({ projects, sessions, statusView, ...fields }: Catalog) {
    if (!statusView) return fragments(JSON.stringify(fields));
    const { mine, team, nowMs, ...options } = statusView;
    // JSON.stringify owns all data, including any future fields. Only the
    // delimiters joining the two nested objects are supplied here.
    const tail = (value: object) => {
      const json = JSON.stringify(value);
      return json === '{}' ? ['}'] : fragments(',' + json.slice(1));
    };
    return ['{"statusView":{"mine":'].concat(
      this.layoutRows(mine),
      ',"team":',
      this.layoutRows(team),
      tail(options),
      tail(fields),
    );
  }

  reset() {
    this.previous = undefined;
  }

  matches(revision: number) {
    return this.previous !== undefined && this.revision === revision;
  }

  publish(
    channel: Pick<ReturnType<typeof createChannel>, 'emit' | 'catalogDeltas'>,
    catalog: Catalog,
    offset: number,
    streams: number,
  ) {
    const previous = this.previous;
    const next: Projection = {
      projects: catalog.projects.map(this.encode),
      sessions: catalog.sessions.map(this.encode),
      metadata: this.metadata(catalog),
    };
    const changed = tables.filter(
      (key) => !previous || !same(previous[key], next[key]),
    );
    // A new server offset needs a fresh clock sample even if the rows match.
    if (!changed.length && offset !== this.offset) changed.push('metadata');
    if (changed.length) {
      const revision = this.revision + 1;
      if (channel.catalogDeltas) {
        const parts: Part[] = [];
        for (const key of changed) {
          if (!appendTable(parts, key, next[key], previous?.[key] ?? [])) {
            this.reset();
            channel.emit('syncError', {
              reason: 'catalog_limit',
              stream: 'meta',
            });
            return false;
          }
        }
        parts.forEach((part, index) =>
          channel.emit('catalogDelta', {
            ...part,
            baseRevision: previous ? this.revision : 0,
            nowMs: index === 0 ? catalog.statusView?.nowMs : undefined,
            revision,
            index,
            total: parts.length,
          }),
        );
      } else {
        channel.emit('catalog', { catalog: JSON.stringify(catalog), revision });
      }
      this.offset = offset;
      this.revision = revision;
      this.previous = next;
    }
    channel.emit('synced', { revision: this.revision, streams });
    return changed.length > 0;
  }
}
