import assert from 'node:assert/strict';
import test from 'node:test';
import { LoroDoc } from 'loro-crdt';
import {
  configureTodayTextStyles,
  openTodayOutline,
} from '../../../../packages/cloud-runtime/src/protocol/lody-shared/today-outline.ts';
import { createTodayManager } from '../../../../packages/cloud-runtime/src/runtime/today.ts';
import { decodeFrames } from '../../../../packages/cloud-runtime/src/frames.ts';

const SCOPE = { workspaceId: 'ws', userId: 'u', date: '2026-12-10' };

/** One page on a server, and devices that can lose their connection or stop. */
function makeServer(t) {
  const server = { frames: [], online: true };
  const managers = new Set();
  const requireOnline = () => {
    if (!server.online) throw new Error('offline');
  };
  const manager = () => {
    const created = createTodayManager({
      getWorkspace: () => SCOPE.workspaceId,
      getMetaReplica: () => undefined,
      isMetaHealthy: () => false,
      getGrant: async () => {
        requireOnline();
        return {
          token: 't',
          gatewayBaseUrl: 'https://streams.lody.test',
          expiresIn: 300,
        };
      },
      resolveSessionTitle: () => undefined,
      discardMetaReplica: () => {},
      observeMeta: () => () => {},
      emitPageUpdated: () => {},
      emitDatesChanged: () => {},
      createClient: () => ({
        async bootstrap() {
          requireOnline();
          if (!server.frames.length)
            return { ok: false, result: { code: 'not_found' } };
          return {
            ok: true,
            result: {
              snapshotOffset: '-1',
              snapshot: null,
              updates: server.frames.map((body) => ({ body })),
              nextOffset: String(server.frames.length),
              cursor: 'c',
              upToDate: true,
            },
          };
        },
        readOnce: ({ signal }) =>
          new Promise((_, reject) =>
            signal.addEventListener('abort', () => reject(new Error('x'))),
          ),
        async create() {
          requireOnline();
          return { ok: true, result: {} };
        },
        async append({ part }) {
          requireOnline();
          server.frames.push(part.body);
          return { ok: true, result: {} };
        },
      }),
    });
    managers.add(created);
    return created;
  };
  t.after(() => managers.forEach((each) => each.closeAll()));
  /** Opens the page as a fresh app start does, from its last saved snapshot. */
  server.device = () => {
    let cached;
    let running;
    const self = {
      open() {
        running = manager();
        running.openPage({ ...SCOPE, cachedSnapshotBase64: cached });
      },
      async add(text) {
        const command = { type: 'insertFirst', text };
        const result = await running.runCommand({ ...SCOPE, command });
        cached = result.page.snapshotBase64;
      },
      async addSession(sessionId) {
        running = manager();
        const result = await running.appendSessionToToday({
          ...SCOPE,
          sessionId,
          cachedSnapshotBase64: cached,
        });
        cached = result.snapshotBase64;
      },
      async addSessions(...ids) {
        running = manager();
        const results = await Promise.all(
          ids.map((sessionId) =>
            running.appendSessionToToday({
              ...SCOPE,
              sessionId,
              cachedSnapshotBase64: cached,
            }),
          ),
        );
        cached = results.at(-1).snapshotBase64;
      },
      close: () => running.closePage(SCOPE),
      show: () => running.openPage(SCOPE),
      copy: () => cached,
      reopen: (copy) =>
        running.openPage({ ...SCOPE, cachedSnapshotBase64: copy }),
      rows: () => running.openPage(SCOPE).visible,
      stop: () => running.closeAll(),
    };
    return self;
  };
  /** What a device that never saw the page reads from the server alone. */
  server.texts = () => {
    const doc = new LoroDoc();
    configureTodayTextStyles(doc);
    for (const body of server.frames)
      for (const frame of decodeFrames(body)) doc.import(frame);
    const outline = openTodayOutline(doc);
    return outline
      .getSnapshot()
      .visible.map((row) => row.mentions[0]?.id ?? row.text)
      .sort();
  };
  return server;
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 80));

async function withUnsentEdit(t) {
  const server = makeServer(t);
  const phone = server.device();
  phone.open();
  await settle();
  await phone.add('online');
  await settle();
  phone.stop();
  server.online = false;
  phone.open();
  await phone.add('offline');
  await settle();
  phone.stop();
  server.online = true;
  assert.deepEqual(server.texts(), ['online']);
  return { server, phone };
}

test('reopening an offline page retries immediately and keeps unsent edits', async (t) => {
  const server = makeServer(t);
  const phone = server.device();
  server.online = false;
  phone.open();
  await phone.add('offline');
  await settle();
  server.online = true;
  assert.equal(phone.show().syncState, 'offline');
  await settle();
  assert.equal(phone.show().syncState, 'live');
  assert.deepEqual(server.texts(), ['offline']);
  assert.equal(server.frames.length, 1);
});

test('an offline edit is sent after the page was closed and opened again', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  phone.open();
  await settle();
  assert.deepEqual(server.texts(), ['offline', 'online']);
  await phone.add('later');
  await settle();
  assert.deepEqual(server.texts(), ['later', 'offline', 'online']);
});

test('a second device shows the offline edit and one made right after reopening', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  phone.open();
  await phone.add('later');
  await settle();
  const other = server.device();
  other.open();
  await settle();
  assert.deepEqual(
    other
      .rows()
      .map((row) => row.text)
      .sort(),
    ['later', 'offline', 'online'],
  );
});

test('an edit stuck by an older version is sent, with the later edits that need it', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  const before = server.frames.length;
  phone.open();
  await phone.add('later');
  await settle();
  phone.stop();
  // The older version sent only the new edit, never the cached one it builds on.
  server.frames.length = before + 1;
  assert.deepEqual(server.texts(), ['online'], 'the later edit waits for it');
  phone.open();
  await settle();
  assert.deepEqual(server.texts(), ['later', 'offline', 'online']);
});

test('a page first written offline is created on the server', async (t) => {
  const server = makeServer(t);
  const phone = server.device();
  server.online = false;
  phone.open();
  await phone.add('offline');
  phone.stop();
  server.online = true;
  phone.open();
  await settle();
  assert.deepEqual(server.texts(), ['offline']);
});

test('opening a page with nothing unsent sends nothing', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  phone.open();
  await settle();
  phone.stop();
  const sent = server.frames.length;
  for (let i = 0; i < 2; i += 1) {
    phone.open();
    await settle();
    phone.stop();
  }
  assert.equal(server.frames.length, sent);
});

test('adding a session to a closed page also sends its unsent edits', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  await phone.addSession('session-1');
  assert.deepEqual(server.texts(), ['offline', 'online', 'session-1']);
});

test('a page opened while a session is being added stays open', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  const adding = phone.addSession('session-1');
  phone.show();
  await phone.add('while adding');
  await adding;
  await phone.add('after adding');
  await settle();
  const texts = [
    'after adding',
    'offline',
    'online',
    'session-1',
    'while adding',
  ];
  assert.deepEqual(server.texts(), texts);
  assert.equal(phone.rows().length, texts.length);
});

test('adding two sessions at once to a closed page adds both, then closes it', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  await phone.addSessions('session-1', 'session-2');
  assert.deepEqual(server.texts(), [
    'offline',
    'online',
    'session-1',
    'session-2',
  ]);
  await assert.rejects(phone.add('not open'), /today_page_not_open/);
});

test('a page edited and closed while a session is being added keeps the edit', async (t) => {
  const { server, phone } = await withUnsentEdit(t);
  server.online = false;
  const adding = phone.addSession('session-1');
  phone.show();
  await phone.add('while adding');
  phone.close();
  await adding;
  server.online = true;
  phone.open();
  await settle();
  assert.deepEqual(server.texts(), [
    'offline',
    'online',
    'session-1',
    'while adding',
  ]);
});

for (const closedAgain of [false, true]) {
  test(`a page closed, reopened from the old copy${closedAgain ? ', edited and closed again' : ' and edited'} while a session is added keeps everything`, async (t) => {
    const { server, phone } = await withUnsentEdit(t);
    server.online = false;
    const oldCopy = phone.copy();
    const adding = phone.addSession('session-1');
    phone.show();
    await phone.add('before closing');
    phone.close();
    phone.reopen(oldCopy);
    await phone.add('after reopening');
    if (closedAgain) phone.close();
    await adding;
    const texts = [
      'after reopening',
      'before closing',
      'offline',
      'online',
      'session-1',
    ];
    if (!closedAgain) assert.equal(phone.rows().length, texts.length);
    // Only what the addition returned is left on the phone.
    phone.stop();
    server.online = true;
    phone.open();
    await settle();
    assert.deepEqual(server.texts(), texts);
  });
}
