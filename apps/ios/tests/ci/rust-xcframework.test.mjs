import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  copyFileSync,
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

const verifyLink = fileURLToPath(
  new URL('../../../../.github/scripts/verify-rust-link.sh', import.meta.url),
);

const fetch = fileURLToPath(
  new URL('../../scripts/fetch-rust-xcframework.sh', import.meta.url),
);

function sdkFixture(t, simOnly = false) {
  const root = mkdtempSync(join(tmpdir(), 'uniffi-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const src = join(root, 'src');
  const out = join(root, 'Vendor');
  const archive = join(root, 'ios.tar.gz');
  const ffi = 'lody_mobile_uniffiFFI.xcframework';
  const swift = 'lody_mobile_uniffi.swift';
  const lib = 'liblody_mobile_uniffi.a';
  const slices = simOnly
    ? ['ios-arm64-simulator']
    : ['ios-arm64', 'ios-arm64_x86_64-simulator'];
  for (const slice of slices) {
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
  function install(sha = pack()) {
    return spawnSync(
      fetch,
      [
        '--from-tarball',
        archive,
        '--sha256',
        sha,
        '--out-dir',
        out,
        ...(simOnly ? ['--sim-only'] : []),
      ],
      { encoding: 'utf8' },
    );
  }
  function checkInstalled(library = 'library') {
    assert.equal(
      readFileSync(join(out, 'LodyMobileUniffi', swift), 'utf8'),
      'bindings',
    );
    assert.equal(readFileSync(join(out, ffi, slices[0], lib), 'utf8'), library);
  }
  return {
    root,
    src,
    out,
    archive,
    ffi,
    swift,
    lib,
    slices,
    pack,
    install,
    checkInstalled,
  };
}

test('UniFFI preserves the last good pair on archive failures', (t) => {
  const { src, ffi, swift, lib, pack, install, checkInstalled } = sdkFixture(t);
  const good = install();
  assert.equal(good.status, 0, good.stderr);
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

test('prebuild keeps the requested self-host SDK after a local simulator install', (t) => {
  const { root, out, install, checkInstalled } = sdkFixture(t, true);
  const local = install();
  assert.equal(local.status, 0, local.stderr);
  writeFileSync(join(root, 'curl'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  const build = spawnSync(fetch, ['--ensure', '--out-dir', out], {
    encoding: 'utf8',
    env: { PATH: root + ':' + process.env.PATH, LODY_REQUIRE_RUST_UNIFFI: '1' },
  });
  assert.equal(build.status, 0, build.stderr);
  checkInstalled();
});

test('default builds reuse a complete SDK offline and follow a new pin even with unchanged Swift', (t) => {
  const { root, src, out, archive, ffi, lib, pack, checkInstalled } =
    sdkFixture(t);
  const tag = 'mobile-uniffi-first';
  const lock = join(root, 'rust-uniffi.lock.json');
  const asset = (tag) => 'lody-mobile-uniffi-ios-' + tag + '.tar.gz';
  const publicRelease = (tag) => {
    const sha256 = pack();
    const bytes = readFileSync(archive).length;
    const metadata = {
      tag,
      sourceSha: 'a'.repeat(40),
      cliRsTreeHash: 'b'.repeat(40),
      uniffiVersion: '0.32.2',
    };
    const manifest = {
      schemaVersion: 1,
      ...metadata,
      artifacts: { ios: { file: asset(tag), sha256, bytes } },
    };
    writeFileSync(
      lock,
      JSON.stringify({
        repo: 'LodyAI/Lody',
        ...metadata,
        iosArchiveSha256: sha256,
        iosArchiveBytes: bytes,
      }),
    );
    writeFileSync(join(root, 'manifest.json'), JSON.stringify(manifest));
    copyFileSync(archive, join(root, asset(tag)));
  };
  const env = { PATH: root + ':' + process.env.PATH, FIXTURES: root };
  // Only the downloader is replaced. The install and verification run as in prebuild.
  writeFileSync(
    join(root, 'curl'),
    '#!/bin/sh\nset -eu\nwhile [ "$1" != --output ]; do shift; done\ncp "$FIXTURES/$(basename "$3")" "$2"\n',
    { mode: 0o755 },
  );
  function ensure(extra = {}) {
    return spawnSync(fetch, ['--ensure', lock, '--out-dir', out], {
      encoding: 'utf8',
      env: { ...env, ...extra },
    });
  }
  publicRelease(tag);
  const fresh = ensure();
  assert.equal(fresh.status, 0, fresh.stderr);
  checkInstalled();
  rmSync(join(root, asset(tag)));
  assert.equal(
    ensure().status,
    0,
    'repeat build reuses verified files offline',
  );
  const device = join(out, ffi, 'ios-arm64', lib);
  rmSync(device);
  assert.notEqual(
    ensure().status,
    0,
    'an incomplete SDK cannot satisfy the pin',
  );
  publicRelease(tag);
  assert.equal(ensure().status, 0);
  checkInstalled();
  writeFileSync(join(src, ffi, 'ios-arm64', lib), 'updated');
  publicRelease('mobile-uniffi-next');
  assert.equal(ensure({ LODY_REQUIRE_RUST_UNIFFI: '0' }).status, 0);
  checkInstalled();
  const next = ensure();
  assert.equal(next.status, 0, next.stderr);
  checkInstalled('updated');
  publicRelease(tag);
  writeFileSync(join(root, asset(tag)), 'bad archive');
  assert.notEqual(ensure().status, 0);
  checkInstalled('updated');
});

test('UniFFI headers install in a module-named directory so the Rust client links beside other static XCFrameworks such as convex-swift', (t) => {
  // Xcode copies every static XCFramework's Headers/ into one include/ dir,
  // so two top-level module.modulemap files fail the build with "Multiple
  // commands produce include/module.modulemap". Clang still finds
  // Headers/<module>/module.modulemap by module name.
  const { out, ffi, slices, install } = sdkFixture(t);
  const result = install();
  assert.equal(result.status, 0, result.stderr);
  for (const slice of slices) {
    const headers = join(out, ffi, slice, 'Headers');
    assert.deepEqual(readdirSync(headers), ['lody_mobile_uniffiFFI']);
    const nested = join(headers, 'lody_mobile_uniffiFFI');
    assert.equal(
      readFileSync(join(nested, 'module.modulemap'), 'utf8'),
      'module',
    );
    assert.equal(
      readFileSync(join(nested, 'lody_mobile_uniffiFFI.h'), 'utf8'),
      'header',
    );
  }
});

test('the archive gate requires the production Rust client in live app symbols', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'rust-link-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const file = join(root, 'Lody-arm64.map');
  const definition =
    '0x100  0x20  [ 31] _uniffi_lody_mobile_uniffi_fn_func_open_mobile_lody_client_production';
  function verify(live, dead) {
    writeFileSync(
      file,
      ['# Symbols:', live, '# Dead Stripped Symbols:', dead].join('\n') + '\n',
    );
    return spawnSync('bash', [verifyLink, file], { encoding: 'utf8' });
  }
  const linked = verify(definition, '');
  assert.equal(linked.status, 0, linked.stderr);
  assert.notEqual(verify('', definition).status, 0);
  assert.notEqual(verify(definition + '_stub', '').status, 0);
});
