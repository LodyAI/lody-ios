#!/usr/bin/env bash
# Build with the same staticlib packager used by Lody's mobile-uniffi releases.
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$scripts/../../.." && pwd)"
repo="${LODY_REPO_DIR:-${LODY_REPO_ROOT:-}}"
out="${OUT_DIR:-$root/packages/LodyKit/Vendor}"
profile="${CARGO_PROFILE:-release}"
bindings=""
sim_only=0
dry_run=0

while (($#)); do
  case "$1" in
    --lody-repo) repo="$2"; shift 2 ;;
    --out-dir) out="$2"; shift 2 ;;
    --bindings-dir) bindings="$2"; shift 2 ;;
    --profile) profile="$2"; shift 2 ;;
    --debug) profile=dev; shift ;;
    --dev-sim) profile=dev-sim; shift ;;
    --sim-only) sim_only=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--lody-repo PATH] [--sim-only] [--profile release|dev-sim|dev] [--dev-sim|--debug] [--out-dir DIR] [--bindings-dir DIR] [--dry-run]"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$repo" ]]; then
  for candidate in "$root/../Lody" "$root/../../Lody"; do
    if [[ -d "$candidate/apps/cli-rs" ]]; then repo="$candidate"; break; fi
  done
fi
packager="$repo/apps/cli-rs/scripts/mobile/package-mobile-uniffi.sh"
[[ -f "$packager" ]] || { echo "Missing Lody packager. Set --lody-repo or LODY_REPO_DIR." >&2; exit 1; }
[[ "$profile" != debug ]] || profile=dev
tag="mobile-uniffi-$(git -C "$repo" rev-parse --short=12 HEAD)"
work="$(mktemp -d "${TMPDIR:-/tmp}/lody-uniffi.XXXXXX")"
trap 'rm -rf "$work"' EXIT
args=(ios --tag "$tag" --out-dir "$work" --deployment-target "${DEPLOYMENT_TARGET:-16.4}" --profile "$profile")
fetch=(--out-dir "$out")
slice=ios-arm64
if ((sim_only)); then
  args+=(--sim-only)
  fetch+=(--sim-only)
  slice=ios-arm64-simulator
fi
if ((dry_run)); then
  printf '%q ' bash "$packager" "${args[@]}"
  printf '\nInstall in %s\n' "$out"
  exit 0
fi
bash "$packager" "${args[@]}"
archive="$work/lody-mobile-uniffi-ios-$tag.tar.gz"
"$scripts/fetch-rust-xcframework.sh" "${fetch[@]}" --from-tarball "$archive" \
  --sha256 "$(shasum -a 256 "$archive" | awk '{print $1}')"
if [[ -n "$bindings" ]]; then
  mkdir -p "$bindings"
  headers="$out/lody_mobile_uniffiFFI.xcframework/$slice/Headers/lody_mobile_uniffiFFI"
  cp "$out/LodyMobileUniffi/lody_mobile_uniffi.swift" "$headers/lody_mobile_uniffiFFI.h" "$bindings/"
  cp "$headers/module.modulemap" "$bindings/lody_mobile_uniffiFFI.modulemap"
fi
