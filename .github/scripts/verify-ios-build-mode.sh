#!/bin/bash
set -euo pipefail

ios_directory="${1:?Usage: verify-ios-build-mode.sh <ios-directory>}"
project="$ios_directory/Lody.xcodeproj/project.pbxproj"
if [ ! -f "$project" ]; then
  echo "::error::Native Xcode project is missing; run pnpm prebuild" >&2
  exit 1
fi
if [ -e "$ios_directory/Pods" ] || [ -e "$ios_directory/Podfile" ]; then
  echo "::error::Stale CocoaPods output in the XcodeGen project: $ios_directory" >&2
  exit 1
fi
if grep -Ei '(React[-./]|ReactAppDependencyProvider|RCTBridge|ExpoModules|Expo[./]|hermes[-.]|Metro|RNReanimated|RNScreens)' "$project"; then
  echo '::error::React Native build reference in the standalone native project' >&2
  exit 1
fi
echo 'Standalone XcodeGen project verified.'

if [[ "${LODY_REQUIRE_RUST_UNIFFI:-}" == 1 ]]; then
  package="$ios_directory/../../packages/LodyKit"
  if ! grep -q 'LodyKit in Frameworks' "$project" ||
     [[ ! -s "$package/Vendor/lody_mobile_uniffiFFI.xcframework/ios-arm64/liblody_mobile_uniffi.a" ]]; then
    echo "::error::Missing LodyKit app linkage or UniFFI arm64 device library" >&2
    exit 1
  fi
  swift package --package-path "$package" dump-package | jq -e '
    def depends($target; $dependency):
      any(.targets[]; .name == $target and any(.dependencies[]; .byName[0] == $dependency));
    depends("LodyKit"; "LodyMobileUniffi") and depends("LodyMobileUniffi"; "lody_mobile_uniffiFFI")
  ' >/dev/null || { echo "::error::Missing SwiftPM Rust dependency"; exit 1; }
  echo 'LodyKit SwiftPM dependency on LodyMobileUniffi verified.'
fi
