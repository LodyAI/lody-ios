"""Verify the Lody release manifest and install only its static iOS bindings."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

PACKAGE = Path(__file__).resolve().parents[3] / 'packages/LodyKit'
MODULE = 'lody_mobile_uniffiFFI'
FRAMEWORK = f'{MODULE}.xcframework'
SWIFT = 'lody_mobile_uniffi.swift'
TARGET = 'LodyMobileUniffi'
REPO = 'LodyAI/Lody'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def github(*args):
    return subprocess.check_output(['gh', *args], text=True).strip()


def download(lock, tag, work):
    require(re.fullmatch(r'mobile-uniffi-[A-Za-z0-9._-]+', tag or ''), 'invalid release tag')
    filename = f'lody-mobile-uniffi-ios-{tag}.tar.gz'
    github('release', 'download', tag, '--repo', REPO, '--dir', str(work),
           '--pattern', 'manifest.json', '--pattern', filename)
    manifest = json.loads((work / 'manifest.json').read_text())
    require(manifest['schemaVersion'] == 1 and manifest['tag'] == tag, 'wrong manifest schema or tag')
    require(manifest['uniffiVersion'] == lock['uniffiVersion'] == '0.32.2', 'unsupported UniFFI version')
    ios = manifest['artifacts']['ios']
    require(ios['file'] == filename, 'wrong iOS asset')
    require(type(ios['bytes']) is int and ios['bytes'] > 0, 'invalid byte count')
    source, tree = manifest['sourceSha'], manifest['cliRsTreeHash']
    require(all(re.fullmatch('[0-9a-f]{40}', sha) for sha in (source, tree)), 'invalid git metadata')
    if tag == lock['tag']:
        for key in ('sourceSha', 'cliRsTreeHash'):
            require(manifest[key] == lock[key], f'{key} differs from lock')
        require((ios['sha256'], ios['bytes']) == (lock['iosArchiveSha256'], lock['iosArchiveBytes']),
                'iOS digest or size differs from lock')
    else:
        # Explicit dispatch override: bind the release manifest to the actual tagged source.
        require(github('api', f'repos/{REPO}/commits/{tag}', '--jq', '.sha') == source, 'wrong tagged commit')
        actual = github('api', f'repos/{REPO}/contents/apps?ref={source}',
                        '--jq', '.[] | select(.name == "cli-rs" and .type == "dir") | .sha')
        require(actual == tree, 'wrong cli-rs tree')
        print(f'::notice::Using explicit release {tag} at {source}, SHA-256 {ios["sha256"]}')
    archive = work / filename
    require(archive.stat().st_size == ios['bytes'], 'archive size mismatch')
    return archive, ios['sha256']


def unpack(archive, digest, stage, sim_only):
    require(re.fullmatch('[0-9a-fA-F]{64}', digest or ''), 'expected a SHA-256 digest')
    slices = ['ios-arm64-simulator'] if sim_only else ['ios-arm64', 'ios-arm64_x86_64-simulator']
    expected = {SWIFT, f'{FRAMEWORK}/Info.plist'}
    for name in slices:
        for item in ('liblody_mobile_uniffi.a', 'Headers/lody_mobile_uniffiFFI.h', 'Headers/module.modulemap'):
            expected.add(f'{FRAMEWORK}/{name}/{item}')
    with archive.open('rb') as stream:
        sha = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            sha.update(chunk)
        require(sha.hexdigest() == digest.lower(), 'archive SHA-256 mismatch')
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode='r:gz') as tar:
            for entry in tar:
                if entry.isdir():
                    continue
                name = entry.name.removeprefix('./')
                require(entry.isfile() and entry.size > 0 and name in expected, f'unexpected archive entry: {name}')
                expected.remove(name)
                path = stage / TARGET / SWIFT if name == SWIFT else stage / name
                if path.parent.name == 'Headers':
                    # Xcode merges every static XCFramework's Headers/ into one
                    # include/ dir, so a top-level module.modulemap collides with
                    # other packages (convex-swift). Clang finds Headers/<module>/.
                    path = path.parent / MODULE / path.name
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open('xb') as output:
                    shutil.copyfileobj(tar.extractfile(entry), output)
    require(not expected, f'missing archive entries: {sorted(expected)}')


def install(stage, vendor):
    # Stage on the destination filesystem. Roll both paths back if either rename fails.
    installed, backups = [], []
    try:
        for name in (FRAMEWORK, TARGET):
            dest = vendor / name
            backup = stage / ('old-' + name)
            if dest.exists() or dest.is_symlink():
                dest.rename(backup)
                backups.append((backup, dest))
            (stage / name).rename(dest)
            installed.append(dest)
    except BaseException:
        for dest in installed:
            dest.rename(stage / dest.name)
        for backup, dest in backups:
            backup.rename(dest)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--lockfile', type=Path)
    mode.add_argument('--from-tarball', type=Path)
    parser.add_argument('--sha256')
    parser.add_argument('--sim-only', action='store_true', help='accept only a local arm64 simulator build')
    parser.add_argument('--tag', help='explicit release override')
    parser.add_argument('--out-dir', type=Path, default=PACKAGE / 'Vendor')
    args = parser.parse_args()
    if args.lockfile:
        require(not args.sim_only and args.sha256 is None, 'release validation requires all slices and manifest digest')
        lock = json.loads(args.lockfile.read_text())
        require(lock['repo'] == REPO, 'unexpected release repository')
        tag = args.tag or lock['tag']
        require(tag, 'pending first release, specify --tag or pin a release')
    else:
        require(args.sha256 and args.tag is None, 'local archive requires --sha256 and no tag')
    args.out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out_dir) as tmp:
        stage = Path(tmp)
        archive, digest = download(lock, tag, stage) if args.lockfile else (args.from_tarball, args.sha256)
        unpack(archive, digest, stage, args.sim_only)
        install(stage, args.out_dir)
        print(f'Installed verified {archive.name} in {args.out_dir}')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, tarfile.TarError, subprocess.CalledProcessError) as error:
        sys.exit(f'UniFFI verification failed: {error}')
