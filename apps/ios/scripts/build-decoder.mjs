import { loadBackendConfig } from '../../../../backend-config.mjs';
import { buildDataRuntime } from '../../../packages/cloud-runtime/scripts/build.mjs';
import { buildUpstreamE2ee } from '../../../packages/cloud-runtime/scripts/build-upstream-e2ee.mjs';
import { buildUpstreamRoost } from '../../../packages/cloud-runtime/scripts/build-upstream-roost.mjs';
import { build } from 'esbuild';
import { bundleGenui } from './genui-bundle.mjs';
import { mkdir, writeFile, readFile, copyFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('../', import.meta.url));
await buildUpstreamRoost();
await buildUpstreamE2ee();
const output = root + '.generated/Resources';
await mkdir(output, { recursive: true });
await rm(output + '/FlockDecoder.html', { force: true });
await rm(output + '/Flock-LICENSE.txt', { force: true });
const markdownRepair = await build({
  // Shared with Android; see shared/markdown-repair/README.md.
  stdin: {
    contents: await readFile(
      root + '../../../shared/markdown-repair/entry.js',
      'utf8',
    ),
    resolveDir: root,
  },
  bundle: true,
  format: 'iife',
  platform: 'browser',
  target: 'safari16.4',
  write: false,
});
await writeFile(
  output + '/MarkdownRepair.js',
  markdownRepair.outputFiles[0].text,
);
await copyFile(
  root + '../../node_modules/remend/LICENSE',
  output + '/Remend-LICENSE.txt',
);
await writeFile(output + '/Genui.js', await bundleGenui());
await copyFile(
  root + '../../node_modules/acorn/LICENSE',
  output + '/Acorn-LICENSE.txt',
);
await copyFile(
  root + '../../node_modules/acorn-jsx/LICENSE',
  output + '/AcornJSX-LICENSE.txt',
);

const backends = loadBackendConfig();
await buildDataRuntime(output, backends);
await writeFile(
  root + '.generated/backend-config.json',
  JSON.stringify(backends),
);
