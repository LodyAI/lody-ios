import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const fetch = fileURLToPath(
  new URL('../../scripts/fetch-rust-xcframework.sh', import.meta.url),
);

test('UniFFI installs a verified static archive and preserves the last good pair on failure', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'uniffi-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const src = join(root, 'src');
  const out = join(root, 'Vendor');
  const archive = join(root, 'ios.tar.gz');
  const ffi = 'lody_mobile_uniffiFFI.xcframework';
  const swift = 'lody_mobile_uniffi.swift';
  const lib = 'liblody_mobile_uniffi.a';
  for (const slice of ['ios-arm64', 'ios-arm64_x86_64-simulator']) {
    const dir = join(src, ffi, slice);
    mkdirSync(join(dir, 'Headers'), { recursive: true });
    writeFileSync(join(dir, lib), 'library');
    writeFileSync(join(dir, 'Headers/module.modulemap'), 'module');
    writeFileSync(join(dir, 'Headers/lody_mobile_uniffiFFI.h'), 'header');
  }
  writeFileSync(join(src, ffi, 'Info.plist'), 'plist');
  writeFileSync(join(src, swift), 'bindings');
  function pack() {
    execFileSync('tar', ['-czf', archive, '-C', src, ffi, swift], {
      env: { ...process.env, COPYFILE_DISABLE: '1' },
    });
    return createHash('sha256').update(readFileSync(archive)).digest('hex');
  }
  function install(sha) {
    return spawnSync(
      fetch,
      ['--from-tarball', archive, '--sha256', sha, '--out-dir', out],
      { encoding: 'utf8' },
    );
  }
  const good = install(pack());
  assert.equal(good.status, 0, good.stderr);
  function checkInstalled() {
    assert.equal(
      readFileSync(join(out, 'LodyMobileUniffi', swift), 'utf8'),
      'bindings',
    );
    assert.equal(
      readFileSync(join(out, ffi, 'ios-arm64', lib), 'utf8'),
      'library',
    );
  }
  checkInstalled();
  writeFileSync(join(src, swift), 'replacement');
  pack();
  const mismatch = install('0'.repeat(64));
  assert.notEqual(mismatch.status, 0);
  assert.match(mismatch.stderr, /SHA-256 mismatch/);
  rmSync(join(src, ffi, 'ios-arm64', lib));
  const missing = install(pack());
  assert.notEqual(missing.status, 0);
  assert.match(missing.stderr, /missing archive entries/);
  checkInstalled();
});

test('UniFFI headers install in a module-named directory so the Rust client links beside other static XCFrameworks such as convex-swift', (t) => {
  // Xcode copies every static XCFramework's Headers/ into one include/ dir,
  // so two top-level module.modulemap files fail the build with "Multiple
  // commands produce include/module.modulemap". Clang still finds
  // Headers/<module>/module.modulemap by module name.
  const root = mkdtempSync(join(tmpdir(), 'uniffi-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const src = join(root, 'src');
  const out = join(root, 'Vendor');
  const archive = join(root, 'ios.tar.gz');
  const ffi = 'lody_mobile_uniffiFFI.xcframework';
  const slices = ['ios-arm64', 'ios-arm64_x86_64-simulator'];
  for (const slice of slices) {
    const dir = join(src, ffi, slice);
    mkdirSync(join(dir, 'Headers'), { recursive: true });
    writeFileSync(join(dir, 'liblody_mobile_uniffi.a'), 'library');
    writeFileSync(join(dir, 'Headers/module.modulemap'), 'module map');
    writeFileSync(join(dir, 'Headers/lody_mobile_uniffiFFI.h'), 'header');
  }
  writeFileSync(join(src, ffi, 'Info.plist'), 'plist');
  writeFileSync(join(src, 'lody_mobile_uniffi.swift'), 'bindings');
  execFileSync(
    'tar',
    ['-czf', archive, '-C', src, ffi, 'lody_mobile_uniffi.swift'],
    { env: { ...process.env, COPYFILE_DISABLE: '1' } },
  );
  const sha = createHash('sha256').update(readFileSync(archive)).digest('hex');
  const result = spawnSync(
    fetch,
    ['--from-tarball', archive, '--sha256', sha, '--out-dir', out],
    { encoding: 'utf8' },
  );
  assert.equal(result.status, 0, result.stderr);
  for (const slice of slices) {
    const headers = join(out, ffi, slice, 'Headers');
    assert.deepEqual(readdirSync(headers), ['lody_mobile_uniffiFFI']);
    const nested = join(headers, 'lody_mobile_uniffiFFI');
    assert.equal(
      readFileSync(join(nested, 'module.modulemap'), 'utf8'),
      'module map',
    );
    assert.equal(
      readFileSync(join(nested, 'lody_mobile_uniffiFFI.h'), 'utf8'),
      'header',
    );
  }
});
