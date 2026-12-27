#!/usr/bin/env bash
set -euo pipefail

# Link maps can contain non-UTF-8 bytes. Only accept a live definition in the app.
LC_ALL=C awk '
  /^# Symbols:/ { live = 1 }
  /^# Dead Stripped Symbols:/ { exit }
  live && /][[:space:]]+_uniffi_lody_mobile_uniffi_fn_func_open_mobile_lody_client_production$/ {
    found = 1
    exit
  }
  END { exit !found }
' "${1:?Supply the app link map}" ||
  { echo "::error::Missing Rust production client in Lody archive"; exit 1; }
