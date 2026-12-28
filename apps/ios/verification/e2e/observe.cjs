// Preload only in mobile-selfhost-server. Observe HTTPS without consuming the
// request stream, logging credentials, or changing routing or response bytes.
const fs = require('node:fs');
const https = require('node:https');
const { createHash } = require('node:crypto');

if (process.argv[1]?.endsWith('mobile-selfhost-server.mts')) {
  const log = process.env.LODY_E2E_ACCESS_LOG;
  // Create the file before the server publishes readiness. The first state
  // response can reach the driver before Node dispatches its finish event.
  fs.closeSync(fs.openSync(log, 'a', 0o600));
  const tokens = new Set();
  const record = (row) =>
    fs.appendFileSync(log, JSON.stringify(row) + '\n', { mode: 0o600 });
  const emit = https.Server.prototype.emit;
  https.Server.prototype.emit = function (event, req, res, ...args) {
    if (event === 'request' || event === 'upgrade') {
      const path = decodeURIComponent(req.url.split('?')[0]);
      const row = {
        port: req.socket.localPort,
        tls: req.socket.encrypted,
        path,
        method: req.method,
      };
      const local = /^127\.0\.0\.1:(\d+)$/.exec(req.headers.host || '');
      if (local) row.clientPort = Number(local[1]);
      if (req.method === 'OPTIONS' && path.startsWith('/ds/')) {
        row.iosWebView = req.headers.origin === 'https://lody.ai';
      }
      if (event === 'upgrade') record({ ...row, upgrade: true });
      else {
        const attachment = path.includes('/session-encrypted-');
        const input = [],
          output = [];
        if (attachment) {
          row.matchedIssuedToken = tokens.has(req.headers.authorization);
          if (req.method === 'POST')
            row.sessionId = req.headers['x-session-id'];
        }
        if (attachment || /^\/api\/(action|query|mutation)$/.test(path)) {
          const receive = req.emit;
          req.emit = function (name, ...parts) {
            if (name === 'data') input.push(Buffer.from(parts[0]));
            return receive.call(this, name, ...parts);
          };
          for (const method of ['write', 'end']) {
            const send = res[method];
            res[method] = function (chunk, ...rest) {
              if (chunk && typeof chunk !== 'function')
                output.push(Buffer.from(chunk));
              return send.call(this, chunk, ...rest);
            };
          }
        }
        res.once('finish', () => {
          if (attachment) {
            const bytes = Buffer.concat(req.method === 'POST' ? input : output);
            row.cipherBytes = bytes.length;
            row.sha256 = createHash('sha256').update(bytes).digest('hex');
            if (req.method === 'POST')
              fs.writeFileSync(log + '.' + row.sha256, bytes, { mode: 0o600 });
          } else if (input.length) {
            try {
              row.rpc = JSON.parse(Buffer.concat(input)).path;
              const reply = JSON.parse(Buffer.concat(output));
              row.result = reply.status;
              if (reply.value?.attachmentToken)
                tokens.add('Bearer ' + reply.value.attachmentToken);
            } catch {
              row.decodeError = true;
            }
          }
          if (row.iosWebView)
            row.originAllowed =
              res.getHeader('access-control-allow-origin') ===
              req.headers.origin;
          record({ ...row, code: res.statusCode });
        });
      }
    }
    return emit.call(this, event, req, res, ...args);
  };
}
