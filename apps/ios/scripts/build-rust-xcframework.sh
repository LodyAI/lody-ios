#!/usr/bin/env bash
# Builds LodyMobileUniffi.xcframework from Lody/apps/cli-rs/crates/lody-mobile-uniffi
# for aarch64-apple-ios and aarch64-apple-ios-sim and generates UniFFI Swift bindings.
# Output defaults to packages/LodyKit/Vendor/LodyMobileUniffi.xcframework (gitignored).
set -euo pipefail

DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-16.4}"
PROFILE="${CARGO_PROFILE:-release}"
LODY_REPO="${LODY_REPO_DIR:-${LODY_REPO_ROOT:-}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
OUT_DIR="${OUT_DIR:-$IOS_REPO_ROOT/packages/LodyKit/Vendor}"
BINDINGS_DIR=""
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: build-rust-xcframework.sh [options]

Options:
  --lody-repo <path>     Path to Lody monorepo root containing apps/cli-rs/crates/lody-mobile-uniffi
                         (or set LODY_REPO_DIR / LODY_REPO_ROOT env var)
  --out-dir <path>       Directory for LodyMobileUniffi.xcframework
                         (default: packages/LodyKit/Vendor)
  --bindings-dir <path>  Directory for generated UniFFI Swift bindings
                         (default: <out-dir>/LodyMobileUniffi.xcframework/bindings/swift)
  --debug                Build debug profile instead of release
  --dry-run              Print resolved paths and commands without building
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --lody-repo)
      LODY_REPO="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --bindings-dir)
      BINDINGS_DIR="$2"
      shift 2
      ;;
    --debug)
      PROFILE="debug"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$LODY_REPO" ]]; then
  for candidate in \
    "$IOS_REPO_ROOT/../Lody" \
    "$IOS_REPO_ROOT/../../Lody" \
    "$(dirname "$IOS_REPO_ROOT")/Lody"; do
    if [[ -d "$candidate/apps/cli-rs/crates/lody-mobile-uniffi" ]]; then
      LODY_REPO="$(cd "$candidate" && pwd)"
      break
    fi
  done
fi

if [[ -z "$LODY_REPO" || ! -d "$LODY_REPO/apps/cli-rs/crates/lody-mobile-uniffi" ]]; then
  echo "ERROR: Could not locate Lody/apps/cli-rs/crates/lody-mobile-uniffi." >&2
  echo "Pass --lody-repo <path-to-Lody> or set LODY_REPO_ROOT." >&2
  exit 1
fi

CLI_RS_DIR="$LODY_REPO/apps/cli-rs"
CRATE_DIR="$CLI_RS_DIR/crates/lody-mobile-uniffi"
FFI_XCFRAMEWORK_OUT="$OUT_DIR/lody_mobile_uniffiFFI.xcframework"
SWIFT_PACKAGE_DIR="$OUT_DIR/LodyMobileUniffi"
XCFRAMEWORK_OUT="$OUT_DIR/LodyMobileUniffi.xcframework"
if [[ -z "$BINDINGS_DIR" ]]; then
  BINDINGS_DIR="$SWIFT_PACKAGE_DIR/bindings/swift"
fi

echo "==> Lody repo:      $LODY_REPO"
echo "==> Crate dir:      $CRATE_DIR"
echo "==> Profile:        $PROFILE"
echo "==> Deployment min: iOS $DEPLOYMENT_TARGET"
echo "==> FFI XCFramework:$FFI_XCFRAMEWORK_OUT"
echo "==> Swift target:   $SWIFT_PACKAGE_DIR"
echo "==> Swift bindings: $BINDINGS_DIR"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "==> Dry run complete."
  exit 0
fi

for cmd in cargo rustup xcodebuild xcrun plutil; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: Required tool '$cmd' not found in PATH." >&2
    exit 1
  }
done

INSTALLED_TARGETS="$(rustup target list --installed)"
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  if ! grep -qx "$target" <<<"$INSTALLED_TARGETS"; then
    echo "ERROR: Rust target '$target' is not installed. Run: rustup target add $target" >&2
    exit 1
  fi
done

CARGO_PROFILE_ARGS=()
TARGET_SUBDIR="debug"
if [[ "$PROFILE" == "release" ]]; then
  CARGO_PROFILE_ARGS+=(--release)
  TARGET_SUBDIR="release"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lody-mobile-uniffi-xcframework.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

cd "$CLI_RS_DIR"

export IPHONEOS_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

echo "==> Building lody-mobile-uniffi for aarch64-apple-ios ($PROFILE)..."
cargo build -p lody-mobile-uniffi ${CARGO_PROFILE_ARGS[@]+"${CARGO_PROFILE_ARGS[@]}"} --target aarch64-apple-ios

echo "==> Building lody-mobile-uniffi for aarch64-apple-ios-sim ($PROFILE)..."
cargo build -p lody-mobile-uniffi ${CARGO_PROFILE_ARGS[@]+"${CARGO_PROFILE_ARGS[@]}"} --target aarch64-apple-ios-sim

IOS_LIB="$CLI_RS_DIR/target/aarch64-apple-ios/$TARGET_SUBDIR/liblody_mobile_uniffi.a"
SIM_ARM64_LIB="$CLI_RS_DIR/target/aarch64-apple-ios-sim/$TARGET_SUBDIR/liblody_mobile_uniffi.a"
SIM_LIB="$SIM_ARM64_LIB"

if grep -qx "x86_64-apple-ios" <<<"$INSTALLED_TARGETS"; then
  echo "==> Building lody-mobile-uniffi for x86_64-apple-ios ($PROFILE)..."
  cargo build -p lody-mobile-uniffi ${CARGO_PROFILE_ARGS[@]+"${CARGO_PROFILE_ARGS[@]}"} --target x86_64-apple-ios
  SIM_X86_LIB="$CLI_RS_DIR/target/x86_64-apple-ios/$TARGET_SUBDIR/liblody_mobile_uniffi.a"
  if [[ -f "$SIM_X86_LIB" ]]; then
    SIM_LIB="$WORK_DIR/liblody_mobile_uniffi_sim_universal.a"
    lipo -create "$SIM_ARM64_LIB" "$SIM_X86_LIB" -output "$SIM_LIB"
  fi
fi

for lib in "$IOS_LIB" "$SIM_LIB"; do
  if [[ ! -f "$lib" ]]; then
    echo "ERROR: Expected static library missing: $lib" >&2
    exit 1
  fi
done

GENERATED_SWIFT_DIR="$WORK_DIR/generated-swift"
mkdir -p "$GENERATED_SWIFT_DIR"

echo "==> Generating UniFFI Swift bindings..."
cargo run -p lody-mobile-uniffi --features bindgen-cli --bin uniffi-bindgen -- \
  generate \
  --library "$SIM_LIB" \
  --language swift \
  --out-dir "$GENERATED_SWIFT_DIR" \
  --no-format

SWIFT_FILE="$GENERATED_SWIFT_DIR/lody_mobile_uniffi.swift"
HEADER_FILE="$GENERATED_SWIFT_DIR/lody_mobile_uniffiFFI.h"
MODULEMAP_FILE="$GENERATED_SWIFT_DIR/lody_mobile_uniffiFFI.modulemap"

for f in "$SWIFT_FILE" "$HEADER_FILE" "$MODULEMAP_FILE"; do
  if [[ ! -s "$f" ]]; then
    echo "ERROR: Expected UniFFI binding missing: $f" >&2
    exit 1
  fi
done

package_framework() {
  local slice_name="$1"
  local static_lib="$2"
  local module_name="$3"
  local bundle_id="$4"
  local framework_dir="$WORK_DIR/$slice_name/$module_name.framework"
  mkdir -p "$framework_dir/Headers" "$framework_dir/Modules"
  cp "$static_lib" "$framework_dir/$module_name"
  cp "$HEADER_FILE" "$framework_dir/Headers/lody_mobile_uniffiFFI.h"
  cat > "$framework_dir/Modules/module.modulemap" <<MAP
framework module $module_name {
  umbrella header "lody_mobile_uniffiFFI.h"
  export *
  module * { export * }
}
MAP
  plutil -create xml1 "$framework_dir/Info.plist"
  for pair in \
    "CFBundleIdentifier=$bundle_id" \
    "CFBundleName=$module_name" \
    "CFBundleExecutable=$module_name" \
    "CFBundlePackageType=FMWK" \
    "CFBundleShortVersionString=1.0" \
    "CFBundleVersion=1" \
    "MinimumOSVersion=$DEPLOYMENT_TARGET"; do
    plutil -insert "${pair%%=*}" -string "${pair#*=}" "$framework_dir/Info.plist"
  done
  echo "$framework_dir"
}

FFI_IOS_FRAMEWORK="$(package_framework iphoneos-ffi "$IOS_LIB" lody_mobile_uniffiFFI ai.lody.mobile.lody-mobile-uniffiFFI)"
FFI_SIM_FRAMEWORK="$(package_framework iphonesimulator-ffi "$SIM_LIB" lody_mobile_uniffiFFI ai.lody.mobile.lody-mobile-uniffiFFI)"

rm -rf "$FFI_XCFRAMEWORK_OUT" "$XCFRAMEWORK_OUT" "$SWIFT_PACKAGE_DIR"
mkdir -p "$OUT_DIR" "$SWIFT_PACKAGE_DIR"

echo "==> Packaging lody_mobile_uniffiFFI.xcframework..."
xcodebuild -create-xcframework \
  -framework "$FFI_IOS_FRAMEWORK" \
  -framework "$FFI_SIM_FRAMEWORK" \
  -output "$FFI_XCFRAMEWORK_OUT" >/dev/null

cp "$SWIFT_FILE" "$SWIFT_PACKAGE_DIR/lody_mobile_uniffi.swift"
mkdir -p "$BINDINGS_DIR"
cp "$SWIFT_FILE" "$HEADER_FILE" "$MODULEMAP_FILE" "$BINDINGS_DIR/"

echo "==> Built $FFI_XCFRAMEWORK_OUT"
echo "==> Swift target source written to $SWIFT_PACKAGE_DIR/lody_mobile_uniffi.swift"
echo "==> Swift bindings written to $BINDINGS_DIR"
