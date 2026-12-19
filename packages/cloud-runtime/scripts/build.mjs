import { build } from 'esbuild';
import { defaults } from '../../../../backend-config.mjs';
import { mkdir, writeFile, readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const envLocalPath = new URL('../../../../.env.local', import.meta.url);

function parseEnvLocalValue(text, key) {
  let found;
  for (const line of text.split(/\r?\n/)) {
    if (!line.trim() || line.trim().startsWith('#')) continue;
    const match = line.match(/^\s*(?:export\s+)?([A-Z_]+)\s*=\s*(.*?)\s*$/);
    if (!match || match[1] !== key) continue;
    let value = match[2];
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    )
      value = value.slice(1, -1);
    found = value;
  }
  return found;
}

export async function resolveStreamsWebSocket(env = process.env, envLocalText) {
  let raw = env.LODY_LORO_STREAMS_WS_ENABLED;
  if (raw === undefined) {
    let text = envLocalText;
    if (text === undefined) {
      try {
        text = await readFile(envLocalPath, 'utf8');
      } catch (error) {
        if (error?.code !== 'ENOENT') throw error;
        text = '';
      }
    }
    raw = parseEnvLocalValue(text, 'LODY_LORO_STREAMS_WS_ENABLED');
  }
  const normalized = raw?.trim().toLowerCase();
  if (normalized === '0' || normalized === 'false') return false;
  return true;
}

export async function buildDataRuntime(
  output,
  backends = { ...defaults, STORAGE_SUFFIX: '' },
  localTrial = null,
) {
  // Only an explicit local build may opt in. Never take a route from .env.
  if (
    localTrial &&
    (backends.STORAGE_SUFFIX !== '' ||
      !Object.entries(defaults).every(
        ([key, value]) => backends[key] === value,
      ) ||
      typeof localTrial.gateway !== 'string' ||
      !/^https:\/\/api\.streams-api-x\.loro\.dev$/u.test(localTrial.gateway))
  ) {
    throw new Error('Invalid Streams trial scope');
  }
  const streamsWebSocket = await resolveStreamsWebSocket();
  const result = await build({
    define: {
      LODY_MOBILE_WORKER_URL: JSON.stringify(backends.CF_WORKER_URL),
      LODY_MOBILE_STORAGE_SUFFIX: JSON.stringify(backends.STORAGE_SUFFIX),
      LODY_MOBILE_STREAMS_WS: JSON.stringify(streamsWebSocket),
      LODY_MOBILE_STREAMS_TRIAL: JSON.stringify(
        localTrial ? { gateway: localTrial.gateway } : null,
      ),
    },
    plugins: [
      {
        name: 'bundled-loro-wasm',
        setup(build) {
          build.onResolve({ filter: /^loro-crdt$/ }, () =>
            build.resolve('loro-crdt/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
          build.onResolve({ filter: /^@loro-dev\/flock-wasm$/ }, () =>
            build.resolve('@loro-dev/flock-wasm/base64', {
              resolveDir: root,
              kind: 'import-statement',
            }),
          );
        },
      },
    ],
    entryPoints: [root + 'src/runtime/index.ts'],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    target: 'safari16.4',
    write: false,
  });
  await mkdir(output, { recursive: true });
  await writeFile(
    output + '/DataRuntime.html',
    '<!doctype html><title>Lody Data Runtime</title><meta http-equiv="Content-Security-Policy" content="default-src \'none\'; connect-src https: wss:; script-src \'unsafe-inline\' \'wasm-unsafe-eval\'"><script type="module">' +
      result.outputFiles[0].text.replaceAll('</script', '<\\/script') +
      '</script>',
  );
  for (const [name, dependency] of Object.entries({
    Flock: '@loro-dev/flock-wasm',
    Loro: 'loro-crdt',
    StreamsCrdt: '@loro-dev/streams-crdt',
    StreamsClient: '@loro-dev/streams-client',
    Fzstd: 'fzstd',
    Immer: 'immer',
    NobleCiphers: '@noble/ciphers',
    NobleCurves: '@noble/curves',
    NobleHashes: '@noble/hashes',
  })) {
    await writeFile(
      output + '/' + name + '-LICENSE.txt',
      await readFile(root + '../../node_modules/' + dependency + '/LICENSE'),
    );
  }
  await writeFile(
    output + '/E2eePqWasm-LICENSE.txt',
    await readFile(root + 'licenses/e2ee-pq-wasm-LICENSE.txt'),
  );
}
