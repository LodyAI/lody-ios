import assert from 'node:assert/strict';
import test from 'node:test';
import { Flock } from '@loro-dev/flock-wasm/base64';
import { encodeFrame } from '../../../../packages/cloud-runtime/src/frames.ts';
import {
  catalogImportCheckpoint,
  importCatalogUpdates,
} from '../../../../packages/cloud-runtime/src/runtime/catalog-sync.ts';
import { projectRows } from '../../../../packages/cloud-runtime/src/protocol/catalog.ts';
import {
  catalogStatusView,
  planCommand,
  statusViewState,
} from '../../../../packages/cloud-runtime/src/runtime/status-view.ts';
import {
  applyParentConversation,
  parentConversationCandidates,
  validateSetParentConversation,
} from '../../../../packages/cloud-runtime/src/runtime/session-parent.ts';
import {
  CatalogStatusView,
  SetParentConversationParams,
} from '../../../../packages/cloud-runtime/src/contract/status-view.ts';

const NOW = Date.UTC(2026, 11, 13, 12);
const DAY = 86_400_000;
const session = (id, fields = {}) => ({
  id,
  machineId: 'm1',
  title: id,
  status: 'idle',
  archived: false,
  pinned: false,
  userId: 'u1',
  projectId: 'm1:unassigned',
  createdAt: new Date(NOW - 60_000).toISOString(),
  lastMessageAt: NOW - 60_000,
  lastReadAt: NOW - 60_000,
  ...fields,
});
const sources = (sessions, extra = {}) => ({
  catalog: { sessions, machineOwners: { m1: 'u1' } },
  machineCatalogs: new Map([['m1', { projects: [] }]]),
  userId: 'u1',
  readOnly: false,
  sections: [],
  sectionsLoaded: true,
  nowMs: NOW,
  ...extra,
});
const byId = (state) =>
  Object.fromEntries(state.sessions.map((s) => [s.id, s]));

test('the catalog keeps parentConversationId and unreadMessageAt, null included', () => {
  const flock = new Flock('relations');
  flock.set(['e', 'machine-m1'], true);
  flock.set(['m', 'machine-m1'], { name: 'Mac', ownerUserId: 'u1' });
  const rows = {
    attached: { parentConversationId: ' p ', unreadMessageAt: 5 },
    detached: { parentConversationId: null, unreadMessageAt: null },
    legacy: {},
  };
  for (const [id, fields] of Object.entries(rows)) {
    flock.set(['e', `session-${id}`], true);
    flock.set(['m', `session-${id}`], {
      machineId: 'm1',
      title: id,
      ...fields,
    });
  }
  // A field row written later (desktop's upsertDocMeta) overrides the document value.
  flock.set(['m', 'session-legacy', 'parentConversationId'], null);
  const catalog = projectRows(flock.scan(), 'meta');
  const get = (id) => catalog.sessions.find((s) => s.id === id);
  assert.equal(get('attached').parentConversationId, 'p');
  assert.equal(get('attached').unreadMessageAt, 5);
  assert.equal(get('detached').parentConversationId, null);
  assert.equal(get('detached').unreadMessageAt, null);
  assert.equal(get('legacy').parentConversationId, null);
  assert.equal('unreadMessageAt' in get('legacy'), false);
  // JSON to the host keeps null distinct from absent.
  const json = JSON.parse(JSON.stringify(get('detached')));
  assert.equal(json.parentConversationId, null);
  assert.equal(json.unreadMessageAt, null);
});

test('rows nest under resolveStatusViewParentRowId: parentConversationId, null detaches, archived ancestors are passed over', () => {
  const state = statusViewState(
    sources([
      session('root'),
      session('tab', { parentSessionId: 'root' }),
      // The mutable parent wins over the creation opener.
      session('moved', {
        openedBySessionId: 'root',
        parentConversationId: 'other',
      }),
      session('other'),
      // Explicitly standalone, though opened by root.
      session('alone', {
        openedBySessionId: 'root',
        parentConversationId: null,
      }),
      // Opened from a Tab: nests under the Tab's owner.
      session('fromTab', { openedBySessionId: 'tab' }),
      // Opener unknown locally: the recorded root stands in.
      session('lost', {
        openedBySessionId: 'missing-tab',
        openedByRootSessionId: 'root',
      }),
      // The archived middle conversation is passed over for its own parent.
      session('middle', { archived: true, openedBySessionId: 'root' }),
      session('grandchild', { openedBySessionId: 'middle' }),
      // An archived conversation never nests (desktop drops it from the tree).
      session('gone', { archived: true, openedBySessionId: 'root' }),
    ]),
    'team',
  );
  const rows = byId(state);
  assert.equal(rows.moved.openedById, 'other');
  assert.equal(rows.alone.openedById, null);
  assert.equal(rows.fromTab.openedById, 'root');
  assert.equal(rows.lost.openedById, 'root');
  assert.equal(rows.grandchild.openedById, 'root');
  const related = Object.fromEntries(state.related.map((s) => [s.id, s]));
  assert.equal(related.gone.openedById, null);
  assert.equal(related.middle.openedById, null);
  // Settle with its opened sub-conversations follows the same tree, never the archived one.
  const writes = planCommand(
    sources([
      session('root'),
      session('child', { openedBySessionId: 'root' }),
      session('alone', {
        openedBySessionId: 'root',
        parentConversationId: null,
      }),
      session('gone', { archived: true, openedBySessionId: 'root' }),
    ]),
    { type: 'settle', sessionId: 'root', includeOpened: true },
  );
  assert.deepEqual(writes.map((w) => w.sessionId).sort(), ['child', 'root']);
});

test('the layout input carries unreadMessageAt tri-state; null keeps a row quiet', () => {
  const state = statusViewState(
    sources([
      session('quiet', {
        lastMessageAt: NOW - 1000,
        lastReadAt: NOW - 5000,
        unreadMessageAt: null,
      }),
      session('alerting', {
        lastMessageAt: NOW - 1000,
        lastReadAt: NOW - 5000,
        unreadMessageAt: NOW - 2000,
      }),
      session('legacy', { lastMessageAt: NOW - 1000, lastReadAt: NOW - 5000 }),
    ]),
    'team',
  );
  const rows = byId(state);
  assert.equal(rows.quiet.unreadMessageAt, null);
  assert.equal(rows.alerting.unreadMessageAt, NOW - 2000);
  assert.equal('unreadMessageAt' in rows.legacy, false);
  const view = catalogStatusView(
    sources(
      state.sessions.map((s) =>
        session(s.id, {
          lastMessageAt: NOW - 1000,
          lastReadAt: NOW - 5000,
          ...(s.unreadMessageAt !== undefined
            ? { unreadMessageAt: s.unreadMessageAt }
            : {}),
        }),
      ),
    ),
  );
  const unread = Object.fromEntries(
    view.team.focus.map((r) => [r.id, r.unread]),
  );
  assert.deepEqual(unread, { alerting: true, legacy: true, quiet: false });
});

test('the catalog Status view exposes each listed row parent and is contract-valid', () => {
  const view = catalogStatusView(
    sources([
      session('root', { settledAt: NOW - 1000, lastMessageAt: NOW - 2000 }),
      session('child', { openedBySessionId: 'root' }),
      session('quiet', {
        lastMessageAt: NOW - 8 * DAY,
        lastReadAt: NOW - 8 * DAY,
      }),
      session('gone', { archived: true, openedBySessionId: 'root' }),
    ]),
  );
  assert.deepEqual(view.parents, { child: 'root' });
  // Settled only by an explicit settle; seven quiet days only mark idle.
  assert.deepEqual(
    view.team.settled.map((r) => r.id),
    ['root'],
  );
  const quiet = view.team.focus.find((r) => r.id === 'quiet');
  assert.equal(quiet.idle, true);
  assert.deepEqual(CatalogStatusView.parse(view).parents, { child: 'root' });
});

test('set parent validates as desktop: no archived, Tab, self or cyclic parent', () => {
  const sessions = [
    session('a'),
    session('b', { openedBySessionId: 'a' }),
    session('c', { parentConversationId: 'b' }),
    session('tab', { parentSessionId: 'a' }),
    session('old', { archived: true }),
    session('x'),
  ];
  const check = (sessionId, parentConversationId) => {
    const result = validateSetParentConversation({
      sessionId,
      parentConversationId,
      sessions,
    });
    return result.ok ? result.resolvedParentId : result.error.code;
  };
  assert.equal(check('missing', 'a'), 'session_not_found');
  assert.equal(check('old', 'a'), 'session_archived');
  assert.equal(check('tab', 'x'), 'child_tab_unsupported');
  assert.equal(check('x', null), null);
  assert.equal(check('x', '  '), 'parent_not_found');
  assert.equal(check('x', 'nope'), 'parent_not_found');
  assert.equal(check('x', 'old'), 'parent_archived');
  assert.equal(check('a', 'a'), 'self_parent');
  // A Tab target resolves to the conversation that owns it.
  assert.equal(check('x', 'tab'), 'a');
  assert.equal(check('a', 'tab'), 'self_parent');
  // a is above b and c: attaching a under either is a cycle.
  assert.equal(check('a', 'b'), 'cycle');
  assert.equal(check('a', 'c'), 'cycle');
  assert.equal(check('c', 'x'), 'x');
  assert.deepEqual(
    parentConversationCandidates('a', sessions).map((s) => s.id),
    ['x'],
  );
  assert.deepEqual(
    parentConversationCandidates('c', sessions).map((s) => s.id),
    ['a', 'b', 'x'],
  );
  assert.deepEqual(parentConversationCandidates('tab', sessions), []);
  assert.equal(
    SetParentConversationParams.safeParse({
      workspaceId: 'w',
      sessionId: 'x',
      parentConversationId: null,
    }).success,
    true,
  );
  assert.equal(
    SetParentConversationParams.safeParse({ workspaceId: 'w', sessionId: 'x' })
      .success,
    false,
  );
});

test('set parent writes the field row (null detaches) and needs manage on both conversations', async () => {
  const appended = [];
  const flock = new Flock('meta');
  const meta = {
    flock,
    client: {
      async append({ part }) {
        appended.push(part.body);
        return { ok: true };
      },
    },
  };
  const all = [
    session('a'),
    session('b', { openedBySessionId: 'a' }),
    session('x'),
  ];
  for (const item of all) {
    flock.set(['e', 'session-' + item.id], true);
    flock.set(['m', 'session-' + item.id], item);
  }
  flock.commit();
  const src = sources(all);
  assert.equal(await applyParentConversation(src, meta, 'b', 'x'), 1);
  assert.equal(flock.get(['m', 'session-b', 'parentConversationId']), 'x');
  assert.equal(await applyParentConversation(src, meta, 'b', null), 1);
  // Detach appends an explicit null, as desktop's upsertDocMeta does.
  // Flock's JSON codec (flock-wasm 0.6.1+) preserves explicit null values
  // across importJson rather than misreading them as tombstones.
  assert.equal(flock.get(['m', 'session-b', 'parentConversationId']), null);
  const rows = projectRows(flock.scan(), 'meta').sessions;
  assert.equal(rows.find((s) => s.id === 'b').parentConversationId, null);
  assert.deepEqual(catalogStatusView(sources(rows)).parents, {});
  const update = JSON.parse(new TextDecoder().decode(appended[1].subarray(4)));
  const [entry] = Object.values(update.entries);
  assert.ok('d' in entry && entry.d === null);
  assert.equal(appended.length, 2);
  await assert.rejects(applyParentConversation(src, meta, 'a', 'b'), /cycle/);
  // Another member's machine the user cannot manage refuses the write.
  const foreign = sources([...all, session('theirs', { machineId: 'm9' })]);
  await assert.rejects(
    applyParentConversation(foreign, meta, 'b', 'theirs'),
    /forbidden/,
  );
  await assert.rejects(
    applyParentConversation(sources(all, { readOnly: true }), meta, 'b', null),
    /forbidden/,
  );
  assert.equal(appended.length, 2);
});

function receive(flock, entries) {
  const bytes = new TextEncoder().encode(
    JSON.stringify({ version: 0, entries }),
  );
  return importCatalogUpdates(
    flock,
    encodeFrame(bytes),
    catalogImportCheckpoint(new AbortController().signal),
  );
}

test('catalog frames preserve null clocks and metadata through reparent, replay and restart', async () => {
  const flock = new Flock('reader');
  const key = ['m', 'session-b', 'parentConversationId'];
  const other = ['m', 'session-c', 'parentConversationId'];
  const field = JSON.stringify(key);
  const batches = [];
  flock.subscribe(({ source, events }) =>
    batches.push([source, events.length]),
  );
  const initial = {
    [field]: { c: '100,3,web,2', d: null, m: { tag: 'original' } },
    [JSON.stringify(other)]: { c: '100,1,web,2', d: null },
    '["title"]': { c: '100,2,web,2', d: 'title' },
    '["deleted"]': { c: '100,0,web,2' },
  };
  await receive(flock, initial);
  assert.deepEqual(flock.exportJson().entries, initial);
  assert.deepEqual(batches, [['import_json', 4]]);
  assert.equal(flock.get(key), null);
  assert.equal(flock.get(other), null);
  await receive(flock, { [field]: { c: '100,4,web,2', d: 'p2' } });
  await receive(flock, initial);
  assert.equal(flock.get(key), 'p2');
  assert.deepEqual(batches, [
    ['import_json', 4],
    ['import_json', 1],
  ]);
  await receive(flock, { [field]: { c: '100,1000000000,web,2', d: null } });
  const restored = new Flock('restored');
  restored.importFile(flock.exportFile());
  assert.equal(restored.get(key), null);
  assert.equal(restored.getEntry(key).clock.logicalCounter, 1_000_000_000);
  assert.equal(restored.get(['deleted']), undefined);
});

test('a rejected catalog frame publishes no partial detach', async () => {
  const flock = new Flock('reader');
  flock.put(['existing'], 'kept');
  flock.commit();
  const before = flock.exportJson();
  const batches = [];
  flock.subscribe((batch) => batches.push(batch));
  for (const invalid of [
    { c: 'broken', d: null },
    { c: 'broken', d: true },
    { c: '101,0,peer', d: null, m: 'bad-meta' },
  ]) {
    await assert.rejects(
      receive(flock, {
        '["parent"]': { c: '100,0,peer', d: null },
        '["next"]': invalid,
      }),
    );
    assert.deepEqual(flock.exportJson(), before);
    assert.deepEqual(batches, []);
  }
});

test('Flock imports preserve effective nulls after async hooks, string import and fromJson', async () => {
  const bundle = {
    version: 0,
    entries: {
      '["detach"]': { c: '100,0,p', d: 'old' },
      '["attach"]': { c: '101,0,p', d: null },
      '["skip"]': { c: '102,0,p', d: null },
    },
  };
  const flock = new Flock('reader');
  const calls = [];
  await flock.importJson({
    bundle,
    hooks: {
      async preprocess({ key }, payload) {
        calls.push(key[0]);
        if (key[0] === 'skip') return { accept: false, reason: 'skip' };
        return { data: payload.data === null ? 'new' : null };
      },
    },
  });
  assert.deepEqual(calls, ['detach', 'attach', 'skip']);
  assert.equal(flock.get(['detach']), null);
  assert.equal(flock.get(['attach']), 'new');
  assert.equal(flock.getEntry(['skip']), undefined);
  assert.equal(bundle.entries['["detach"]'].d, 'old');
  const parsed = new Flock('parsed');
  parsed.importJsonStr(JSON.stringify(bundle));
  assert.equal(parsed.get(['attach']), null);
  assert.equal(Flock.fromJson(bundle, 'copy').get(['attach']), null);
});
