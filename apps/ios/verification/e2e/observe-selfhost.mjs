// Preload only in the local HTTPS self-host process. The server keeps encrypted
// attachments in memory and /__state does not expose per-listener access logs.
import { subscribe } from 'node:diagnostics_channel';
import { appendFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';

const dir = process.env.LODY_E2E_AUDIT;
if (!dir) throw new Error('Set LODY_E2E_AUDIT to a private scratch directory');
mkdirSync(dir, { recursive: true, mode: 0o700 });

appendFileSync(join(dir, 'access.jsonl'), '', { mode: 0o600 });

subscribe('http.server.request.start', ({ request: req, response: res }) => {
  if (
    !req.socket.encrypted ||
    !['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(req.socket.remoteAddress)
  )
    return;
  const port = req.socket.localPort;
  const path = req.url.split('?', 1)[0];
  const upload = path.endsWith('/session-encrypted-files/upload');
  const download =
    req.method === 'GET' && path.includes('/session-encrypted-files/');
  const stream = path.startsWith('/ds/lody-ec/');
  const chunks = [];
  // Never save cookies, query strings, login bodies, prompts or CLI offers.
  if (upload || (stream && ['PUT', 'POST'].includes(req.method))) {
    // A data listener would drain the stream before async request handlers can read it.
    const push = req.push;
    req.push = function (chunk, encoding) {
      if (chunk) chunks.push(Buffer.from(chunk, encoding));
      return push.call(this, chunk, encoding);
    };
  }
  if (download) {
    for (const method of ['write', 'end']) {
      const original = res[method];
      res[method] = function (chunk, ...rest) {
        if (chunk && typeof chunk !== 'function')
          chunks.push(Buffer.from(chunk));
        return original.call(this, chunk, ...rest);
      };
    }
  }
  res.once('finish', () => {
    const record = { port, path, method: req.method, status: res.statusCode };
    if (chunks.length) {
      const bytes = Buffer.concat(chunks);
      record.bytes = bytes.length;
      record.sha256 = createHash('sha256').update(bytes).digest('hex');
      writeFileSync(join(dir, record.sha256 + '.bin'), bytes, { mode: 0o600 });
    }
    appendFileSync(join(dir, 'access.jsonl'), JSON.stringify(record) + '\n', {
      mode: 0o600,
    });
  });
});
