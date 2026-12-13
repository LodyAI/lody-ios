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
function metadata({ projects, sessions, statusView, ...fields }: Catalog) {
  return JSON.stringify({
    ...fields,
    statusView: statusView && { ...statusView, nowMs: undefined },
  }).split(/(?=\{")/);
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
  const positions = new Map<string, number[]>();
  for (let i = old.length - 1; i >= 0; i--) {
    const row = old[i]!;
    const indices = positions.get(row);
    if (indices) indices.push(i);
    else positions.set(row, [i]);
  }
  let part: Part = { table, runs: [] };
  parts.push(part);
  let units = 0;
  for (const row of rows) {
    const source = positions.get(row)?.pop();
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
  return parts.length <= 4096;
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

  reset() {
    this.previous = undefined;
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
      metadata: metadata(catalog),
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
