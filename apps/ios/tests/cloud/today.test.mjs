import assert from 'node:assert/strict';
import test from 'node:test';
import { build } from 'esbuild';
import { Flock } from '@loro-dev/flock-wasm/base64';
import {
  buildTodayLink,
  getLoroTodayStreamId,
  getTodayDocId,
  parseTodayDate,
  parseTodayDocId,
} from '../../../../packages/cloud-runtime/src/protocol/lody-shared/today-types.ts';
import {
  createTodayManager,
  listRegisteredTodayDates,
  parseSessionLinksInRichText,
  serializeFragmentsToMarkdown,
} from '../../../../packages/cloud-runtime/src/runtime/today.ts';

test('today-types encodes local user ids safely and rejects non-canonical docIds', () => {
  const date = parseTodayDate('2026-11-29');
  assert.ok(date);
  assert.equal(parseTodayDate('2026-02-30'), null);
  const docId = getTodayDocId('local:alice', date);
  assert.equal(docId, 'today-local%3Aalice-2026-11-29');
  assert.deepEqual(parseTodayDocId(docId), {
    userId: 'local:alice',
    date: '2026-11-29',
  });
  assert.equal(parseTodayDocId('today-local%3aalice-2026-11-29'), null);
  assert.equal(
    getLoroTodayStreamId('ws-1', 'local:alice', date),
    'ws-1:td:local%3Aalice:2026-11-29',
  );
  assert.equal(
    buildTodayLink('ws-1', 'local:alice', date),
    'lody://today/local%3Aalice/2026-11-29?workspace=ws-1',
  );
});

test('listRegisteredTodayDates filters by exact userId and skips deleted docs', () => {
  const flock = new Flock('today-index');
  flock.set(['e', 'today-alice-2026-11-27'], true);
  flock.set(['m', 'today-alice-2026-11-27', 'userId'], 'alice');
  flock.set(['m', 'today-alice-2026-11-27', 'date'], '2026-11-27');
  flock.set(['e', 'today-alice-2026-11-29'], true);
  flock.set(['m', 'today-alice-2026-11-29', 'userId'], 'alice');
  flock.set(['m', 'today-alice-2026-11-29', 'date'], '2026-11-29');
  flock.set(['e', 'today-alice-2026-11-28'], false);
  flock.set(['m', 'today-alice-2026-11-28', 'userId'], 'alice');
  flock.set(['e', 'today-alice-smith-2026-11-26'], true);
  flock.set(['m', 'today-alice-smith-2026-11-26', 'userId'], 'alice-smith');
  assert.deepEqual(listRegisteredTodayDates(flock, 'alice'), [
    '2026-11-29',
    '2026-11-27',
  ]);
  assert.deepEqual(listRegisteredTodayDates(flock, 'alice-smith'), [
    '2026-11-26',
  ]);
});

test('parseSessionLinksInRichText converts same-workspace session links into U+FFFC mentions', () => {
  const rich = parseSessionLinksInRichText(
    'Check [@Deploy](lody://session/s-1?workspace=ws-1) and lody://session/s-2?workspace=ws-2 and lody://session/s-3?workspace=ws-1!',
    'ws-1',
  );
  assert.equal(
    rich.text,
    'Check \uFFFC and lody://session/s-2?workspace=ws-2 and \uFFFC!',
  );
  assert.deepEqual(rich.mentions, [
    { start: 6, kind: 'session', id: 's-1' },
    { start: 50, kind: 'session', id: 's-3' },
  ]);
});

test('serializeFragmentsToMarkdown renders todos, mentions, and nested indentation', () => {
  const md = serializeFragmentsToMarkdown(
    [
      {
        text: 'Ship \uFFFC with \uFFFC',
        mentions: [
          { start: 5, kind: 'session', id: 's-1' },
          { start: 12, kind: 'member', id: 'u-2' },
        ],
        todo: 'todo',
        children: [{ text: 'Verify build', todo: 'done', children: [] }],
      },
    ],
    'ws-1',
    (id) => (id === 's-1' ? 'Release Notes' : undefined),
    (id) => (id === 'u-2' ? 'Bob' : undefined),
  );
  assert.equal(
    md,
    '- [ ] Ship [@Release Notes](lody://session/s-1?workspace=ws-1) with @Bob\n  - [x] Verify build',
  );
});

test('TodayManager edits, folds, undoes, extracts with ancestors, and registers on first write', async () => {
  const metaFlock = new Flock('meta');
  const metaAppends = [];
  const metaReplica = {
    flock: metaFlock,
    client: {
      async append({ part }) {
        metaAppends.push(part.body);
        return { ok: true };
      },
    },
  };
  const pageUpdates = [];
  const datesEvents = [];
  const manager = createTodayManager({
    getWorkspace: () => 'ws-1',
    getMetaReplica: () => metaReplica,
    isMetaHealthy: () => true,
    getGrant: async () => {
      throw new Error('offline_in_test');
    },
    resolveSessionTitle: (id) => (id === 's-99' ? 'Auth refactor' : undefined),
    discardMetaReplica: () => {},
    observeMeta: () => () => {},
    emitPageUpdated: (payload) => pageUpdates.push(payload),
    emitDatesChanged: (payload) => datesEvents.push(payload),
  });

  try {
    const initial = manager.openPage({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
    });
    assert.equal(initial.isEmpty, true);
    assert.equal(metaAppends.length, 0);

    const inserted = manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'insertFirst', text: 'Parent goal' },
    });
    assert.equal(inserted.changed, true);
    assert.equal(inserted.page.visible.length, 1);
    const parentId = inserted.page.visible[0].id;

    // Wait a tick for async deferred registration on first write.
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(metaAppends.length, 1);
    assert.deepEqual(listRegisteredTodayDates(metaFlock, 'u-1'), [
      '2026-11-29',
    ]);
    assert.equal(datesEvents.length, 1);

    // Split into child + indent + cycle todo
    const split = manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'split',
        nodeId: parentId,
        offset: 11,
        intoChildren: true,
      },
    });
    const childId = split.page.visible[1].id;
    manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'editText',
        nodeId: childId,
        text: 'Child task',
        mentions: [],
        caretOffset: 10,
      },
    });
    manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'cycleTodo', ids: [childId] },
    });

    // Fold parent and verify descendantCount + subtree view still shows children
    const folded = manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'setCollapsed', nodeId: parentId, collapsed: true },
    });
    assert.equal(folded.page.visible.length, 1);
    assert.equal(folded.page.visible[0].collapsed, true);
    assert.equal(folded.page.visible[0].descendantCount, 1);

    const subtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(subtree.exists, true);
    assert.equal(subtree.visible.length, 1);
    assert.equal(subtree.visible[0].id, childId);
    assert.equal(subtree.visible[0].todo, 'todo');

    // Extract with ancestors for Convert to Task
    const extracted = manager.extract({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      ids: [childId],
      includeAncestors: true,
    });
    assert.equal(extracted.markdown, '- [ ] Child task');
    assert.equal(
      extracted.markdownWithAncestors,
      '- Parent goal\n  - [ ] Child task',
    );

    // Convert child to session mention in place
    const converted = manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: {
        type: 'convertToMention',
        nodeId: childId,
        kind: 'session',
        id: 's-99',
        expectedText: 'Child task',
        expectedMentions: [],
      },
    });
    assert.equal(converted.changed, true);
    const afterSubtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(afterSubtree.visible[0].text, '\uFFFC');
    assert.deepEqual(afterSubtree.visible[0].mentions, [
      { start: 0, kind: 'session', id: 's-99' },
    ]);

    // Undo restores previous text
    const undone = manager.runCommand({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      command: { type: 'undo' },
    });
    assert.equal(undone.changed, true);
    const restoredSubtree = manager.getSubtree({
      workspaceId: 'ws-1',
      userId: 'u-1',
      date: '2026-11-29',
      rootId: parentId,
    });
    assert.equal(restoredSubtree.visible[0].text, 'Child task');
  } finally {
    manager.closeAll();
  }
});

test('markSessionUnread sets lastReadAt before lastMessageAt', async () => {
  const bundle = await build({
    entryPoints: ['packages/cloud-runtime/src/runtime/archive-session.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    write: false,
  });
  const { markSessionUnread } = await import(
    `data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString('base64')}`
  );
  const flock = new Flock('unread-test');
  flock.set(['e', 'session-s1'], true);
  flock.set(['m', 'session-s1', 'lastMessageAt'], 5000);
  flock.set(['m', 'session-s1', 'lastReadAt'], 5000);
  flock.commit();
  let appended = 0;
  await markSessionUnread(
    { sessionId: 's1' },
    {
      flock,
      client: {
        async append() {
          appended += 1;
          return { ok: true };
        },
      },
    },
  );
  assert.equal(appended, 1);
  assert.equal(flock.get(['m', 'session-s1', 'lastReadAt']), 4999);
});
