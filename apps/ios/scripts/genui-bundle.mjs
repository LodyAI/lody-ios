// Bundles Lody's `@lody/genui` runtime with the iOS bridge (`runtime/genui/index.ts`)
// into one IIFE for JavaScriptCore (`GenuiBridge.swift`). The runtime source comes from
// the enclosing Lody checkout (`packages/genui`), or from the copy
// `.github/scripts/link-lody-mobile.sh` places beside a standalone checkout; acorn and
// acorn-jsx always resolve from this app's pinned dependencies.
import { build } from 'esbuild';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const checkout = path.resolve(root, '../..');

export function genuiSourceRoot() {
  const candidates = [
    process.env.LODY_GENUI_ROOT,
    // Lody checkout: apps/mobile/ios → packages/genui.
    path.resolve(checkout, '../../../packages/genui'),
    // Standalone checkout: copied one level up next to `shared/`.
    path.resolve(checkout, '../genui'),
  ].filter(Boolean);
  const found = candidates.find((candidate) =>
    existsSync(path.join(candidate, 'src/index.ts')),
  );
  if (!found) {
    throw new Error(
      `@lody/genui not found (tried ${candidates.join(', ')}); run .github/scripts/link-lody-mobile.sh`,
    );
  }
  return found;
}

// acorn-jsx `require`s acorn while @lody/genui imports it: resolve both as ESM so the
// bundle carries one acorn.
const pinned = {
  name: 'genui-pinned-dependencies',
  setup(context) {
    context.onResolve({ filter: /^acorn(-jsx)?$/ }, async (args) => {
      if (args.pluginData === 'pinned') return undefined;
      const resolved = await context.resolve(args.path, {
        kind: 'import-statement',
        resolveDir: root,
        pluginData: 'pinned',
      });
      return resolved.errors.length > 0
        ? { errors: resolved.errors }
        : { path: resolved.path };
    });
  },
};

/** Returns the bundled script text. */
export async function bundleGenui() {
  const genui = genuiSourceRoot();
  const result = await build({
    entryPoints: [path.join(root, 'runtime/genui/index.ts')],
    alias: { '@lody/genui': path.join(genui, 'src/index.ts') },
    plugins: [pinned],
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: 'safari16.4',
    minify: true,
    legalComments: 'none',
    write: false,
  });
  return result.outputFiles[0].text;
}
