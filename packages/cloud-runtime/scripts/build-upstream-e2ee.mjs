import { build } from 'esbuild';
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const packageRoot = fileURLToPath(new URL('../', import.meta.url));
const root = path.join(packageRoot, 'vendor/upstream-e2ee');
const output = path.join(packageRoot, 'src/runtime/upstream-e2ee.js');

const SUBPATH_MAP = new Map([
  ['@lody/e2ee-core', 'packages/e2ee-core/src/index.ts'],
  ['@lody/e2ee-core/protocol', 'packages/e2ee-core/src/protocol/index.ts'],
  ['@lody/e2ee-core/services', 'packages/e2ee-core/src/services/index.ts'],
  ['@lody/e2ee-core/host', 'packages/e2ee-core/src/host/index.ts'],
  ['@lody/e2ee-core/internal', 'packages/e2ee-core/src/internal/index.ts'],
  [
    '@lody/e2ee-core/adapters/browser-crypto',
    'packages/e2ee-core/src/adapters/browser-crypto/index.ts',
  ],
  [
    '@lody/e2ee-core/adapters/browser-custody',
    'packages/e2ee-core/src/adapters/browser-custody/index.ts',
  ],
  [
    '@lody/e2ee-core/adapters/indexeddb',
    'packages/e2ee-core/src/adapters/indexeddb/index.ts',
  ],
  [
    '@lody/e2ee-core/adapters/loro-streams',
    'packages/e2ee-core/src/adapters/loro-streams/index.ts',
  ],
  ['@lody/e2ee-client', 'packages/e2ee-client/src/index.ts'],
  [
    '@lody/e2ee-client/remote-machine',
    'packages/e2ee-client/src/remote-machine.ts',
  ],
  ['@lody/e2ee-client/pairing', 'packages/e2ee-client/src/pairing.ts'],
  [
    '@lody/e2ee-client/account-pairing',
    'packages/e2ee-client/src/account-pairing.ts',
  ],
  [
    '@lody/e2ee-client/account-pairing/browser',
    'packages/e2ee-client/src/account-pairing-browser.ts',
  ],
  [
    '@lody/e2ee-client/automatic-pairing',
    'packages/e2ee-client/src/automatic-pairing.ts',
  ],
  [
    '@lody/e2ee-client/account-requester',
    'packages/e2ee-client/src/account-requester.ts',
  ],
  ['@lody/e2ee-client/history', 'packages/e2ee-client/src/admission.ts'],
  [
    '@lody/e2ee-client/checkpoint-join',
    'packages/e2ee-client/src/checkpoint-join.ts',
  ],
  ['@lody/e2ee-client/member', 'packages/e2ee-client/src/member.ts'],
  ['@lody/e2ee-client/errors', 'packages/e2ee-client/src/errors.ts'],
  ['@lody/e2ee-client/maintenance', 'packages/e2ee-client/src/maintenance.ts'],
  [
    '@lody/e2ee-client/recovery-restore',
    'packages/e2ee-client/src/recovery-restore.ts',
  ],
  [
    '@lody/e2ee-client/recovery-password',
    'packages/e2ee-client/src/recovery-password.ts',
  ],
  [
    '@lody/e2ee-client/recovery-locator',
    'packages/e2ee-client/src/recovery-locator.ts',
  ],
  [
    '@lody/e2ee-client/vault-replacement',
    'packages/e2ee-client/src/vault-replacement.ts',
  ],
  [
    '@lody/e2ee-client/passkey-unlock',
    'packages/e2ee-client/src/passkey-unlock.ts',
  ],
  [
    '@lody/e2ee-client/passkey-browser',
    'packages/e2ee-client/src/passkey-browser.ts',
  ],
  ['@lody/client-e2ee', 'packages/client-e2ee/src/index.ts'],
  ['@lody/client-e2ee/network', 'packages/client-e2ee/src/network.ts'],
  [
    '@lody/client-e2ee/snapshot-reader',
    'packages/client-e2ee/src/snapshot-reader.ts',
  ],
  ['@lody/client-e2ee/recovery', 'packages/client-e2ee/src/recovery.ts'],
  [
    '@lody/client-e2ee/recovery-workspaces',
    'packages/client-e2ee/src/recovery-workspaces.ts',
  ],
  [
    '@lody/client-e2ee/recovery-port',
    'packages/client-e2ee/src/recovery-port.ts',
  ],
  ['@lody/cloud-api', 'packages/cloud-api/src/index.ts'],
  [
    '@lody/cloud-api/seat-invite-preview',
    'packages/cloud-api/src/seat-invite-preview.ts',
  ],
  ['@lody/e2ee-machine-sharing', 'packages/e2ee-machine-sharing/src/index.ts'],
  [
    '@lody/e2ee-machine-sharing/indexeddb',
    'packages/e2ee-machine-sharing/src/indexeddb.ts',
  ],
  ['@lody/platform', 'packages/platform/src/index.ts'],
  ['@lody/platform/e2ee-passkey', 'packages/platform/src/e2ee-passkey.ts'],
  [
    '@lody/loro-streams-rpc/e2ee-client',
    'packages/loro-streams-rpc/src/e2ee-client.ts',
  ],
  ['@lody/shared', 'shared-entry.ts'],
  ['@lody/shared/code-collab', 'packages/shared/src/code-collab.ts'],
  ['@lody/shared/code-collab-v3', 'packages/shared/src/code-collab-v3.ts'],
  [
    '@lody/shared/encrypted-attachment',
    'packages/shared/src/encrypted-attachment.ts',
  ],
  [
    '@lody/shared/e2ee-device-notes',
    'packages/shared/src/e2ee-device-notes.ts',
  ],
  [
    '@lody/shared/e2ee-device-signature',
    'packages/shared/src/e2ee-device-signature.ts',
  ],
  [
    '@lody/shared/e2ee-execution-intent',
    'packages/shared/src/e2ee-execution-intent.ts',
  ],
  [
    '@lody/shared/e2ee-local-pairing',
    'packages/shared/src/e2ee-local-pairing.ts',
  ],
  [
    '@lody/shared/e2ee-remote-pairing',
    'packages/shared/src/e2ee-remote-pairing.ts',
  ],
  ['@lody/shared/e2ee-rpc', 'packages/shared/src/e2ee-rpc.ts'],
  [
    '@lody/shared/plugins/machine-rpc',
    'packages/shared/src/plugins/machine-rpc.ts',
  ],
  ['@lody/shared/ios-simulator', 'packages/shared/src/ios-simulator.ts'],
  ['@lody/shared/android-emulator', 'packages/shared/src/android-emulator.ts'],
  [
    '@lody/shared/local-machine-rpc',
    'packages/shared/src/local-machine-rpc.ts',
  ],
  [
    '@lody/shared/transient-gateway',
    'packages/shared/src/transient-gateway.ts',
  ],
  [
    '@lody/shared/workspace-streams-content',
    'packages/shared/src/workspace-streams-content.ts',
  ],
  ['convex/server', 'convex-shim.ts'],
  ['convex/values', 'convex-shim.ts'],
]);

export async function buildUpstreamE2ee(check = true) {
  const result = await build({
    absWorkingDir: root,
    entryPoints: ['entry.ts'],
    bundle: true,
    platform: 'browser',
    format: 'esm',
    target: 'safari16.4',
    minifyWhitespace: true,
    write: false,
    metafile: true,
    external: [
      'zod',
      'effect',
      '@ipld/dag-cbor',
      '@noble/ciphers/*',
      '@noble/curves/*',
      '@noble/hashes/*',
      '@loro-dev/streams-client',
      '@loro-dev/streams-crdt',
      '@loro-dev/streams-crdt/effect',
    ],
    plugins: [
      {
        name: 'upstream-e2ee-browser-boundary',
        setup(builder) {
          builder.onResolve({ filter: /^(@lody\/|convex\/)/ }, (args) => {
            const mapped = SUBPATH_MAP.get(args.path);
            if (mapped) {
              return { path: path.join(root, mapped) };
            }
            return undefined;
          });
          builder.onResolve(
            { filter: /^acp-extension-dsh\/capabilities$/ },
            () => ({
              path: path.join(
                packageRoot,
                'vendor/upstream-roost/packages/acp-extension-dsh/src/capabilities.ts',
              ),
            }),
          );
          builder.onResolve({ filter: /^\.\/schedule-time$/ }, (args) => {
            if (args.importer.endsWith('/schedule-registry.ts')) {
              return { path: path.join(root, 'schedule-time-shim.ts') };
            }
            return undefined;
          });
          builder.onResolve({ filter: /^\.\/ai$/ }, (args) => {
            if (args.importer.endsWith('/encrypted-attachment.ts')) {
              return { path: path.join(root, 'ai-constants-shim.ts') };
            }
            return undefined;
          });
        },
      },
    ],
  });
  const code = `// Generated from the pinned upstream snapshot; see vendor/upstream-e2ee/README.md.\n${result.outputFiles[0].text}`;
  const leaked = code.match(
    /from\s*["'](node:|better-sqlite3|electron-ipc-client|croner|schedule-time-unused|fs|path|crypto|os|worker_threads)["']/,
  );
  if (leaked) {
    throw new Error(
      `Disallowed Node/Electron dependency leaked into E2EE browser bundle: ${leaked[0]}`,
    );
  }
  if (check) {
    const current = await readFile(output, 'utf8').catch(() => '');
    if (current !== code) {
      throw new Error('Upstream E2EE bundle differs from its pinned source');
    }
  } else {
    await writeFile(output, code);
  }
  return result.metafile;
}

if (
  process.argv[1] &&
  path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  await buildUpstreamE2ee(process.argv.includes('--check'));
}
