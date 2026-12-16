#!/bin/bash
# Standalone checkouts (this repository's own CI) lack the files a Lody checkout provides one
# level up: apps/mobile/backend-config.mjs and apps/mobile/shared, plus packages/genui (bundled by
# apps/ios/scripts/genui-bundle.mjs, which looks for it beside `shared/`). Fetch them from Lody.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
parent="$(dirname "$root")"
if [ -f "$parent/backend-config.mjs" ] && [ -d "$parent/shared/markdown-repair" ] &&
  { [ -f "$parent/genui/src/index.ts" ] || [ -f "$parent/../../packages/genui/src/index.ts" ]; }; then
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git clone --quiet --depth 1 --filter=blob:none --sparse --branch "${LODY_REF:-main}" https://github.com/LodyAI/Lody.git "$work/lody"
git -C "$work/lody" sparse-checkout set --no-cone /apps/mobile/backend-config.mjs /apps/mobile/shared/ /packages/genui/
cp "$work/lody/apps/mobile/backend-config.mjs" "$parent/backend-config.mjs"
rm -rf "$parent/shared"
cp -R "$work/lody/apps/mobile/shared" "$parent/shared"
rm -rf "$parent/genui"
cp -R "$work/lody/packages/genui" "$parent/genui"
