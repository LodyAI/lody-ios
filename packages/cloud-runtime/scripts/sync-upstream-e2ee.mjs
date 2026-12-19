import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../..', import.meta.url));
const vendorDir = path.join(
  root,
  'packages/cloud-runtime/vendor/upstream-e2ee',
);
const provenancePath = path.join(vendorDir, 'provenance.json');
const readmePath = path.join(vendorDir, 'README.md');

const REPOSITORY = 'https://github.com/LodyAI/Lody';
const DEFAULT_BRANCH = 'main';
const LICENSE = 'AGPL-3.0-only';

const PQ_SIGNATURE_WASM_FILE =
  'packages/e2ee-core/src/internal/crypto/pq-signature-wasm.generated.ts';
const XWING_HPKE_WASM_FILE =
  'packages/e2ee-core/src/internal/crypto/xwing-hpke-wasm.generated.ts';

const FULL_BROWSER_PACKAGES = [
  'client-e2ee',
  'cloud-api',
  'e2ee-client',
  'e2ee-core',
  'e2ee-machine-sharing',
  'loro-streams-rpc',
  'platform',
];

const LORO_STREAMS_RPC_ALLOWLIST = new Set([
  'packages/loro-streams-rpc/src/agent-config-exchange.ts',
  'packages/loro-streams-rpc/src/code-collab-v3-streams.ts',
  'packages/loro-streams-rpc/src/e2ee-client-bytes.ts',
  'packages/loro-streams-rpc/src/e2ee-client.ts',
  'packages/loro-streams-rpc/src/e2ee-code-collab-v3.ts',
  'packages/loro-streams-rpc/src/e2ee-feature-client.ts',
  'packages/loro-streams-rpc/src/e2ee-feature-parts.ts',
  'packages/loro-streams-rpc/src/e2ee-read-adapter.ts',
  'packages/loro-streams-rpc/src/e2ee-resource.ts',
  'packages/loro-streams-rpc/src/e2ee-store.ts',
  'packages/loro-streams-rpc/src/e2ee-streams.ts',
  'packages/loro-streams-rpc/src/e2ee-wire.ts',
  'packages/loro-streams-rpc/src/live-mode-policy.ts',
  'packages/loro-streams-rpc/src/rpc-secret.ts',
  'packages/loro-streams-rpc/src/rpc.ts',
]);

function isExcludedPath(relPath) {
  if (!relPath.endsWith('.ts') && !relPath.endsWith('.mjs')) {
    return true;
  }
  if (
    relPath.endsWith('.d.ts') ||
    relPath.includes('.test.') ||
    relPath.includes('.spec.') ||
    relPath.includes('/__tests__/')
  ) {
    return true;
  }
  if (relPath.startsWith('packages/e2ee-core/src/')) {
    if (
      relPath.startsWith('packages/e2ee-core/src/adapters/node-') ||
      relPath.startsWith('packages/e2ee-core/src/cloudflare/') ||
      relPath.startsWith('packages/e2ee-core/src/internal/testing/')
    ) {
      return true;
    }
  }
  if (relPath === 'packages/e2ee-machine-sharing/src/sqlite.ts') {
    return true;
  }
  if (relPath.startsWith('packages/loro-streams-rpc/src/')) {
    return !LORO_STREAMS_RPC_ALLOWLIST.has(relPath);
  }
  if (
    relPath === 'packages/platform/src/local.ts' ||
    relPath === 'packages/platform/src/react.ts'
  ) {
    return true;
  }
  return false;
}

async function walkFiles(dir, relBase) {
  const results = [];
  let entries;
  try {
    entries = await fs.readdir(dir, { withFileTypes: true });
  } catch {
    return results;
  }
  for (const entry of entries) {
    const fullPath = path.join(dir, entry.name);
    const relPath = path.posix.join(relBase, entry.name);
    if (entry.isDirectory()) {
      results.push(...(await walkFiles(fullPath, relPath)));
    } else if (entry.isFile()) {
      results.push(relPath);
    }
  }
  return results;
}

function sha256Buffer(buffer) {
  return crypto.createHash('sha256').update(buffer).digest('hex');
}

function extractEmbeddedWasmSha256(sourceText, relPath) {
  const match = sourceText.match(/['"]([A-Za-z0-9+/=]{100,})['"]/);
  if (!match) {
    throw new Error(`Could not find base64 WASM payload in ${relPath}`);
  }
  return sha256Buffer(Buffer.from(match[1], 'base64'));
}

function parseArgs(argv) {
  let lodyDir = null;
  let commit = null;
  let branch = null;
  let checkOnly = false;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--lody-dir') {
      lodyDir = argv[i + 1] ?? null;
      i += 1;
    } else if (arg === '--commit') {
      commit = argv[i + 1] ?? null;
      i += 1;
    } else if (arg === '--branch') {
      branch = argv[i + 1] ?? null;
      i += 1;
    } else if (arg === '--check') {
      checkOnly = true;
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        'Usage: node packages/cloud-runtime/scripts/sync-upstream-e2ee.mjs --lody-dir <path> [--commit <sha>] [--branch <name>] [--check]',
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  if (!lodyDir) {
    throw new Error('Missing required argument: --lody-dir <path>');
  }
  return {
    lodyDir: path.resolve(lodyDir),
    commit,
    branch,
    checkOnly,
  };
}

function resolveUpstreamBranch(lodyDir, requestedBranch) {
  if (requestedBranch) return requestedBranch;
  try {
    const detected = execFileSync(
      'git',
      ['-C', lodyDir, 'branch', '--show-current'],
      { encoding: 'utf8' },
    ).trim();
    if (detected) return detected;
  } catch {
    // Fall back to default branch when detached or unavailable.
  }
  return DEFAULT_BRANCH;
}

function resolveUpstreamCommit(lodyDir, expectedCommit) {
  const headCommit = execFileSync('git', ['-C', lodyDir, 'rev-parse', 'HEAD'], {
    encoding: 'utf8',
  }).trim();
  if (expectedCommit && headCommit !== expectedCommit) {
    throw new Error(
      `Upstream checkout at ${lodyDir} is at ${headCommit}, expected ${expectedCommit}`,
    );
  }
  return expectedCommit ?? headCommit;
}

async function collectSharedFiles(lodyDir, existingProvenance) {
  // Start with the existing browser-safe @lody/shared allowlist from provenance.json,
  // keeping any files that still exist upstream, and follow relative imports so newly
  // added transitive browser-safe modules are picked up automatically.
  const queue = existingProvenance.files
    .map((entry) => entry.path)
    .filter((relPath) => relPath.startsWith('packages/shared/src/'));
  const selected = new Set();

  while (queue.length > 0) {
    const relPath = queue.shift();
    if (!relPath || selected.has(relPath)) continue;
    const fullPath = path.join(lodyDir, relPath);
    let source;
    try {
      source = await fs.readFile(fullPath, 'utf8');
    } catch {
      continue;
    }
    selected.add(relPath);

    const importRe =
      /(?:from|import)\s*['"](\.[^'"]+)['"]|import\(\s*['"](\.[^'"]+)['"]\s*\)/g;
    let match;
    while ((match = importRe.exec(source)) !== null) {
      const specifier = match[1] ?? match[2];
      if (!specifier) continue;
      const baseDir = path.posix.dirname(relPath);
      const rawTarget = path.posix.normalize(
        path.posix.join(baseDir, specifier),
      );
      const candidates = [
        rawTarget,
        `${rawTarget}.ts`,
        `${rawTarget}.mjs`,
        `${rawTarget}/index.ts`,
        `${rawTarget}/index.mjs`,
        rawTarget.replace(/\.js$/, '.ts'),
        rawTarget.replace(/\.js$/, '.mjs'),
      ];
      for (const candidate of candidates) {
        if (
          candidate.startsWith('packages/shared/src/') &&
          !isExcludedPath(candidate) &&
          !selected.has(candidate)
        ) {
          try {
            const stat = await fs.stat(path.join(lodyDir, candidate));
            if (stat.isFile()) {
              queue.push(candidate);
              break;
            }
          } catch {
            // Try next candidate
          }
        }
      }
    }
  }

  return [...selected];
}

async function collectAllFiles(lodyDir, existingProvenance) {
  const selected = new Set();

  for (const pkg of FULL_BROWSER_PACKAGES) {
    const pkgSrcDir = path.join(lodyDir, 'packages', pkg, 'src');
    const files = await walkFiles(pkgSrcDir, `packages/${pkg}/src`);
    for (const relPath of files) {
      if (!isExcludedPath(relPath)) {
        selected.add(relPath);
      }
    }
  }

  for (const relPath of await collectSharedFiles(lodyDir, existingProvenance)) {
    selected.add(relPath);
  }

  return [...selected].sort((a, b) => a.localeCompare(b));
}

function updateReadmeCommit(readmeText, commit) {
  const updated = readmeText.replace(
    /\[`[0-9a-f]{40}`\]\(https:\/\/github\.com\/LodyAI\/Lody\/commit\/[0-9a-f]{40}\)/,
    `[\`${commit}\`](https://github.com/LodyAI/Lody/commit/${commit})`,
  );
  if (updated === readmeText && !readmeText.includes(commit)) {
    throw new Error('Could not find commit link to update in README.md');
  }
  return updated;
}

async function main() {
  const {
    lodyDir,
    commit: requestedCommit,
    branch: requestedBranch,
    checkOnly,
  } = parseArgs(process.argv.slice(2));
  const commit = resolveUpstreamCommit(lodyDir, requestedCommit);
  const branch = resolveUpstreamBranch(lodyDir, requestedBranch);
  const existingProvenance = JSON.parse(
    await fs.readFile(provenancePath, 'utf8'),
  );

  const relPaths = await collectAllFiles(lodyDir, existingProvenance);
  const newFiles = [];
  let pqSignatureSha256 = null;
  let xwingHpkeSha256 = null;
  const drifts = [];

  for (const relPath of relPaths) {
    const srcPath = path.join(lodyDir, relPath);
    const destPath = path.join(vendorDir, relPath);
    const srcBuf = await fs.readFile(srcPath);
    const digest = sha256Buffer(srcBuf);
    newFiles.push({ path: relPath, sha256: digest });

    if (relPath === PQ_SIGNATURE_WASM_FILE) {
      pqSignatureSha256 = extractEmbeddedWasmSha256(
        srcBuf.toString('utf8'),
        relPath,
      );
    } else if (relPath === XWING_HPKE_WASM_FILE) {
      xwingHpkeSha256 = extractEmbeddedWasmSha256(
        srcBuf.toString('utf8'),
        relPath,
      );
    }

    if (checkOnly) {
      try {
        const destBuf = await fs.readFile(destPath);
        if (!destBuf.equals(srcBuf)) {
          drifts.push(`modified: ${relPath}`);
        }
      } catch {
        drifts.push(`missing: ${relPath}`);
      }
    } else {
      await fs.mkdir(path.dirname(destPath), { recursive: true });
      await fs.writeFile(destPath, srcBuf);
    }
  }

  // Remove stale vendored files that are no longer in the allowlist.
  const selectedSet = new Set(relPaths);
  const existingVendored = await walkFiles(
    path.join(vendorDir, 'packages'),
    'packages',
  );
  for (const relPath of existingVendored) {
    if (!selectedSet.has(relPath)) {
      if (checkOnly) {
        drifts.push(`stale: ${relPath}`);
      } else {
        await fs.rm(path.join(vendorDir, relPath), { force: true });
      }
    }
  }

  if (!pqSignatureSha256 || !xwingHpkeSha256) {
    throw new Error('Failed to compute pqWasm digests from upstream sources');
  }

  const nextProvenance = {
    repository: REPOSITORY,
    branch,
    commit,
    license: LICENSE,
    pqWasm: {
      pqSignatureSha256,
      xwingHpkeSha256,
    },
    files: newFiles,
  };
  const nextProvenanceText = `${JSON.stringify(nextProvenance, null, 2)}\n`;
  const existingReadme = await fs.readFile(readmePath, 'utf8');
  const nextReadmeText = updateReadmeCommit(existingReadme, commit);

  if (checkOnly) {
    const existingProvenanceText = await fs.readFile(provenancePath, 'utf8');
    if (existingProvenanceText !== nextProvenanceText) {
      drifts.push('provenance.json out of date');
    }
    if (existingReadme !== nextReadmeText) {
      drifts.push('README.md commit link out of date');
    }
    if (drifts.length > 0) {
      console.error(
        `vendor/upstream-e2ee is out of sync with ${lodyDir} (${commit}):\n` +
          drifts.map((line) => `  - ${line}`).join('\n'),
      );
      process.exit(1);
    }
    console.log(
      `vendor/upstream-e2ee matches ${lodyDir} @ ${commit} (${newFiles.length} files).`,
    );
    return;
  }

  await fs.writeFile(provenancePath, nextProvenanceText, 'utf8');
  await fs.writeFile(readmePath, nextReadmeText, 'utf8');
  console.log(
    `Synced ${newFiles.length} browser-safe files from ${lodyDir} @ ${commit} into vendor/upstream-e2ee.`,
  );
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exit(1);
});
