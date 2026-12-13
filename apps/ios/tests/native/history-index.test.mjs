import assert from 'node:assert/strict';
import test from 'node:test';
import { LoroDoc, LoroMap, LoroText } from 'loro-crdt/base64';
import {
  disposeHistoryIndex,
  getHistoryIndex,
} from '../../../../packages/cloud-runtime/src/runtime/loro-history.ts';

test('completion count tracks text, mixed appends, edits and structural changes', () => {
  const doc = new LoroDoc();
  const history = doc.getList('history');
  history.push({ id: 'one', role: 'assistant', finished: true });
  const reply = history.pushContainer(new LoroMap());
  reply.set('role', 'assistant');
  const text = reply.setContainer('text', new LoroText());
  doc.commit();
  const index = getHistoryIndex(doc);
  assert.equal(index.finishedCount, 1);
  const original = index.getRows()[0];
  const counts = [];
  const stop = doc.subscribe(() => counts.push(index.finishedCount));
  try {
    text.insert(0, 'stream');
    doc.commit();
    assert.equal(index.getRows()[0], original);
    reply.set('finished', true);
    history.push({ id: 'three', role: 'user', finished: true });
    doc.commit();
    assert.equal(index.userTurnCount, 1);
    reply.set('id', 'reply');
    reply.set('finished', false);
    doc.commit();
    assert.equal(index.entryIds.has('reply'), true);
    reply.set('finished', true);
    doc.commit();
    reply.delete('finished');
    doc.commit();
    history.delete(0, 1);
    doc.commit();
    history.insert(0, { id: 'new', finished: true });
    doc.commit();
    assert.deepEqual(counts, [1, 3, 2, 3, 2, 1, 2]);
    reply.set('finished', true);
    assert.equal(index.finishedCount, 3, 'pending local write');
    doc.commit();
    assert.equal(index.finishedCount, 3);
  } finally {
    stop();
    disposeHistoryIndex(doc);
    doc.free();
  }
});

test('imported streaming edits preserve metadata and publish completion in the same batch', () => {
  const source = new LoroDoc();
  const history = source.getList('history');
  history.push({ id: 'first', role: 'user' });
  const reply = history.pushContainer(new LoroMap());
  reply.set('role', 'assistant');
  const text = reply.setContainer('text', new LoroText());
  source.commit();
  const doc = LoroDoc.fromSnapshot(source.export({ mode: 'snapshot' }));
  const index = getHistoryIndex(doc);
  const original = index.getRows()[0];
  const counts = [];
  const stop = doc.subscribe(() => counts.push(index.finishedCount));
  function sync() {
    source.commit();
    doc.import(source.export({ mode: 'update', from: doc.version() }));
  }
  try {
    for (let i = 0; i < 3; i++) {
      text.insert(i, 'x');
      sync();
      assert.equal(index.getRows()[0], original);
    }
    reply.set('finished', true);
    history.push({ id: 'next', role: 'user' });
    sync();
    assert.deepEqual(counts, [0, 0, 0, 1]);
    assert.equal(index.userTurnCount, 2);
    assert.equal(index.getRows()[0], original);
  } finally {
    stop();
    disposeHistoryIndex(doc);
    doc.free();
    source.free();
  }
});
