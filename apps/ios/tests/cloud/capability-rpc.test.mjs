import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { build } from 'esbuild';

const bundle = await build({
  entryPoints: [
    new URL(
      '../../../../packages/cloud-runtime/src/runtime/machine-rpc.ts',
      import.meta.url,
    ).pathname,
  ],
  bundle: true,
  write: false,
  format: 'iife',
  globalName: 'rpc',
  plugins: [
    {
      name: 'machine-rpc-client',
      setup(builder) {
        builder.onResolve({ filter: /^\.\/session$/ }, () => ({
          path: 'session',
          namespace: 'fixture',
        }));
        builder.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({
          contents:
            'export const clientFor = (...args) => globalThis.clientFor(...args);',
        }));
      },
    },
  ],
});
const load = (context) =>
  vm.runInNewContext(bundle.outputFiles[0].text + ';rpc.machineRpc;', context);

test('capability RPC waits past progress frames for the final result', async () => {
  let id,
    envelope,
    reads = 0;
  const progress = [];
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              envelope = JSON.parse(value.part.body);
              id = envelope.id;
              return { ok: true };
            },
          }
        : {
            create: async () => ({ ok: true }),
            readOnce: async () => {
              reads++;
              const result =
                reads === 1
                  ? { type: 'machine/acp-binary-progress' }
                  : {
                      type: 'machine/acp-capabilities-refresh_response',
                      success: true,
                    };
              return {
                ok: true,
                result: {
                  nextOffset: String(reads),
                  payload: {
                    body: new TextEncoder().encode(
                      JSON.stringify({ id, result }),
                    ),
                  },
                },
              };
            },
          },
  };
  const call = load(context);
  const reply = await call(
    'w',
    'm',
    'machine/acp-capabilities-refresh',
    { configId: 'g' },
    () => {},
    new AbortController().signal,
    (value) => progress.push(value),
    120000,
  );
  assert.equal(reads, 2);
  assert.equal(reply.result.success, true);
  assert.equal(envelope.expiresAt - envelope.sentAt, 120000);
  assert.equal(progress[0].type, 'machine/acp-binary-progress');
});

test('a cancelled provider request cannot append after late authorization/client construction', async () => {
  let releaseClient, clientRequested;
  const ready = new Promise((resolve) => {
    clientRequested = resolve;
  });
  const delayed = new Promise((resolve) => {
    releaseClient = resolve;
  });
  const outbound = [];
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) => {
      if (stream.includes(':rpc:req:')) {
        clientRequested();
        return delayed;
      }
      return { create: async () => ({ ok: true }) };
    },
  };
  const call = load(context);
  const controller = new AbortController();
  const result = call(
    'w',
    'm',
    'machine/acp-authenticate',
    { action: 'cancel' },
    () => {},
    controller.signal,
  );
  await ready;
  controller.abort();
  releaseClient({
    append: async (value) => {
      outbound.push(value);
      return { ok: true };
    },
  });
  await assert.rejects(result, { name: 'AbortError' });
  assert.deepEqual(outbound, []);
});

test('sequential machineRpc calls reuse one shared reply stream and advance offset', async () => {
  const createdStreams = [];
  const readOffsets = [];
  const sentEnvelopes = [];
  let seq = 0;
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              sentEnvelopes.push(JSON.parse(value.part.body));
              return { ok: true };
            },
          }
        : {
            create: async () => {
              createdStreams.push(stream);
              return { ok: true };
            },
            readOnce: async ({ offset }) => {
              readOffsets.push(offset);
              const envelope = sentEnvelopes[seq++];
              return {
                ok: true,
                result: {
                  nextOffset: String(seq * 100),
                  payload: {
                    body: new TextEncoder().encode(
                      JSON.stringify({ id: envelope.id, result: { n: seq } }),
                    ),
                  },
                },
              };
            },
          },
  };
  const call = load(context);
  const first = await call(
    'w1',
    'm1',
    'machine/ping',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    new AbortController().signal,
  );
  const second = await call(
    'w1',
    'm1',
    'machine/ping',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    new AbortController().signal,
  );
  assert.equal(first.result.n, 1);
  assert.equal(second.result.n, 2);
  assert.equal(createdStreams.length, 1);
  assert.equal(sentEnvelopes[0].replyTo, createdStreams[0]);
  assert.equal(sentEnvelopes[1].replyTo, createdStreams[0]);
  assert.deepEqual(readOffsets, ['-1', '100']);
});

test('concurrent machineRpc calls demux out-of-order replies and isolate cancellation', async () => {
  const createdStreams = [];
  const sent = [];
  let deliverNext;
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              sent.push(JSON.parse(value.part.body));
              return { ok: true };
            },
          }
        : {
            create: async () => {
              createdStreams.push(stream);
              return { ok: true };
            },
            readOnce: async ({ signal }) =>
              new Promise((resolve, reject) => {
                if (signal?.aborted) {
                  reject(new Error('aborted'));
                  return;
                }
                signal?.addEventListener(
                  'abort',
                  () => reject(new Error('aborted')),
                  { once: true },
                );
                deliverNext = resolve;
              }),
          },
  };
  const call = load(context);
  const c1 = new AbortController();
  const c2 = new AbortController();
  const p1 = call(
    'w1',
    'm1',
    'machine/a',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    c1.signal,
    undefined,
    30000,
    'id-1',
  );
  const p2 = call(
    'w1',
    'm1',
    'machine/b',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    c2.signal,
    undefined,
    30000,
    'id-2',
  );
  while (sent.length < 2 || !deliverNext) {
    await new Promise((r) => setTimeout(r, 5));
  }
  assert.equal(createdStreams.length, 1);
  assert.equal(sent[0].replyTo, sent[1].replyTo);

  // Cancel first request; second must keep waiting on the same shared reader.
  c1.abort();
  await assert.rejects(p1, { message: 'cancelled' });

  deliverNext({
    ok: true,
    result: {
      nextOffset: '42',
      payload: {
        body: new TextEncoder().encode(
          JSON.stringify({ id: 'id-2', result: { ok: 'second' } }),
        ),
      },
    },
  });
  const r2 = await p2;
  assert.equal(r2.result.ok, 'second');
});

test('shared reply stream rotates automatically after not_found error', async () => {
  const createdStreams = [];
  const sent = [];
  let failOnce = true;
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              sent.push(JSON.parse(value.part.body));
              return { ok: true };
            },
          }
        : {
            create: async () => {
              createdStreams.push(stream);
              return { ok: true };
            },
            readOnce: async () => {
              if (failOnce) {
                failOnce = false;
                return { ok: false, result: { code: 'not_found' } };
              }
              const latest = sent[sent.length - 1];
              return {
                ok: true,
                result: {
                  nextOffset: '10',
                  payload: {
                    body: new TextEncoder().encode(
                      JSON.stringify({
                        id: latest.id,
                        result: { recovered: true },
                      }),
                    ),
                  },
                },
              };
            },
          },
  };
  const call = load(context);
  await assert.rejects(
    call(
      'w1',
      'm1',
      'machine/ping',
      {},
      async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
      new AbortController().signal,
    ),
    { message: 'not_found' },
  );
  const recovered = await call(
    'w1',
    'm1',
    'machine/ping',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    new AbortController().signal,
  );
  assert.equal(recovered.result.recovered, true);
  assert.equal(createdStreams.length, 2);
  assert.notEqual(createdStreams[0], createdStreams[1]);
});

test('shared reader retries transient timeout without failing concurrent waiters', async () => {
  const sent = [];
  let reads = 0;
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    setTimeout,
    clearTimeout,
    clientFor: async (stream) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              sent.push(JSON.parse(value.part.body));
              return { ok: true };
            },
          }
        : {
            create: async () => ({ ok: true }),
            readOnce: async () => {
              reads++;
              if (reads === 1) {
                return { ok: false, result: { code: 'timeout' } };
              }
              const envelope = sent[0];
              return {
                ok: true,
                result: {
                  nextOffset: '20',
                  payload: {
                    body: new TextEncoder().encode(
                      JSON.stringify({
                        id: envelope.id,
                        result: { slow: true },
                      }),
                    ),
                  },
                },
              };
            },
          },
  };
  const call = load(context);
  const reply = await call(
    'w1',
    'm1',
    'session/fork',
    {},
    async () => ({ token: 't', gatewayBaseUrl: 'https://g' }),
    new AbortController().signal,
    undefined,
    120000,
  );
  assert.equal(reads, 2);
  assert.equal(reply.result.slow, true);
});

test('per-caller grant failure falls back to another live waiter grant on the shared channel', async () => {
  const sent = [];
  let authCalls = 0;
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    setTimeout,
    clearTimeout,
    clientFor: async (stream, getGrant) =>
      stream.includes(':rpc:req:')
        ? {
            append: async (value) => {
              sent.push(JSON.parse(value.part.body));
              return { ok: true };
            },
          }
        : {
            create: async () => ({ ok: true }),
            readOnce: async () => {
              authCalls++;
              const grant = await getGrant();
              assert.equal(grant.token, 'healthy-token');
              return {
                ok: true,
                result: {
                  nextOffset: '30',
                  payload: {
                    body: new TextEncoder().encode(
                      JSON.stringify(
                        sent.map((e) => ({ id: e.id, result: { ok: e.id } })),
                      ),
                    ),
                  },
                },
              };
            },
          },
  };
  const call = load(context);
  let failSecondGrant = false;
  const p1 = call(
    'w1',
    'm1',
    'machine/a',
    {},
    async () => ({ token: 'healthy-token', gatewayBaseUrl: 'https://g' }),
    new AbortController().signal,
    undefined,
    30000,
    'live-1',
  );
  const p2 = call(
    'w1',
    'm1',
    'machine/b',
    {},
    async () => {
      if (failSecondGrant) throw new Error('workspace_changed');
      failSecondGrant = true;
      return { token: 'healthy-token', gatewayBaseUrl: 'https://g' };
    },
    new AbortController().signal,
    undefined,
    30000,
    'poison-2',
  );
  const [r1, r2] = await Promise.all([p1, p2]);
  assert.equal(r1.result.ok, 'live-1');
  assert.equal(r2.result.ok, 'poison-2');
  assert.ok(authCalls >= 1);
});

test('Agent configuration in an encrypted workspace goes only through the signed channel, never as plaintext', async () => {
  const plaintext = [];
  const sent = [];
  const context = {
    crypto,
    Date,
    TextDecoder,
    AbortController,
    clientFor: async (stream) => {
      plaintext.push(stream);
      throw new Error('plaintext route used');
    },
  };
  const exports = vm.runInNewContext(
    bundle.outputFiles[0].text + ';rpc;',
    context,
  );
  exports.registerE2eeRpcHandler({
    isWorkspaceEncrypted: (workspaceId) => workspaceId === 'enc',
    send: async (options) => {
      sent.push(options);
      return { result: { ok: true }, requesterDevice: 'device-1' };
    },
    reset() {},
  });
  const grant = async () => ({ token: 't', gatewayBaseUrl: 'https://x.test' });
  const reply = await exports.machineRpc(
    'enc',
    'm1',
    'machine/agent-config',
    { action: 'prepare', exchangeId: 'e1' },
    grant,
    new AbortController().signal,
  );
  assert.equal(reply.requesterDevice, 'device-1');
  assert.deepEqual(
    sent.map((item) => item.method),
    ['machine/agent-config'],
  );
  assert.deepEqual(plaintext, []);
  // Without a registered encrypted channel the request fails instead of falling back.
  exports.registerE2eeRpcHandler(undefined);
  await assert.rejects(
    exports.machineRpc(
      'enc',
      'm1',
      'machine/agent-config',
      { action: 'prepare', exchangeId: 'e2' },
      async () => ({
        token: 't',
        gatewayBaseUrl: 'https://x.test',
        encrypted: true,
      }),
      new AbortController().signal,
    ),
    /e2ee_workspace_locked/,
  );
  assert.deepEqual(plaintext, []);
});
