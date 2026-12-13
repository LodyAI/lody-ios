import assert from 'node:assert/strict';
import test from 'node:test';
import { LoroDoc, LoroMap, LoroText } from 'loro-crdt/base64';
import {
  disposeHistoryIndex,
  getHistoryIndex,
} from '../../../../packages/cloud-runtime/src/runtime/loro-history.ts';

test('completion counts survive pending writes, role changes and structural edits', (t) => {
  const doc = new LoroDoc();
  const index = getHistoryIndex(doc);
  t.after(() => {
    disposeHistoryIndex(doc);
    doc.free();
  });
  const history = doc.getList('history');
  const reply = history.pushContainer(new LoroMap());
  reply.set('finished', true);
  assert.equal(index.finishedCount, 1);
  doc.commit();
  assert.equal(index.finishedCount, 1);
  reply.set('role', 'assistant');
  reply.set('finished', false);
  doc.commit();
  assert.equal(index.finishedCount, 0);
  history.insert(0, { id: 'first', finished: true });
  doc.commit();
  assert.equal(index.finishedCount, 1);
  history.delete(0, 1);
  doc.commit();
  assert.equal(index.finishedCount, 0);
});

test('document observers see fresh metadata without rebuilding on streamed text', (t) => {
  const source = new LoroDoc();
  const history = source.getList('history');
  const reply = history.pushContainer(new LoroMap());
  reply.set('role', 'assistant');
  const turn = reply.setContainer('userTurnId', new LoroText());
  const text = reply.setContainer('text', new LoroText());
  source.commit();
  const doc = LoroDoc.fromSnapshot(source.export({ mode: 'snapshot' }));
  const index = getHistoryIndex(doc);
  t.after(() => {
    disposeHistoryIndex(doc);
    doc.free();
    source.free();
  });
  function sync() {
    source.commit();
    doc.import(source.export({ mode: 'update', from: doc.version() }));
  }
  const counts = [];
  const stop = index.subscribeDocument(() => counts.push(index.finishedCount));
  const generation = index.generation;
  text.insert(0, 'stream');
  sync();
  turn.insert(0, 'updated');
  sync();
  assert.equal(index.getRows()[0].userTurnId, 'updated');
  reply.set('finished', true);
  history.push({ id: 'next', role: 'user' });
  sync();
  assert.equal(index.userTurnCount, 1);
  assert.equal(index.generation, generation);
  source.getMap('session').set('awaitingUserSince', 1);
  sync();
  stop();
  reply.delete('finished');
  sync();
  assert.deepEqual(counts, [0, 0, 1, 1]);
  assert.equal(index.finishedCount, 0);
});
