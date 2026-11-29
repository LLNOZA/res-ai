#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="ResponseAi"
APP_PATH="$ROOT_DIR/dist/$APP_NAME.app"

cd "$ROOT_DIR"

step() {
  printf '\n==> %s\n' "$1"
}

require_file() {
  if [[ ! -e "$1" ]]; then
    echo "Missing expected file: $1" >&2
    exit 1
  fi
}

last_output_line() {
  awk 'NF { line=$0 } END { print line }'
}

step "Swift tests"
swift test

step "Script syntax"
bash -n scripts/*.sh

step "Node syntax"
node --check services/vertex-proxy/server.js

step "Build app"
APP_OUTPUT="$("$ROOT_DIR/scripts/build_app.sh" | last_output_line)"
require_file "$APP_OUTPUT"

step "Verify app signature"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

step "Build package"
PKG_OUTPUT="$("$ROOT_DIR/scripts/build_pkg.sh" | last_output_line)"
require_file "$PKG_OUTPUT"

step "Check package signature"
if pkgutil --check-signature "$PKG_OUTPUT"; then
  :
else
  echo "Package is unsigned. This is acceptable for local testing; Developer ID Installer is required for public distribution."
fi

step "Build DMG"
DMG_OUTPUT="$("$ROOT_DIR/scripts/build_dmg.sh" | last_output_line)"
require_file "$DMG_OUTPUT"

step "Verify DMG"
hdiutil verify "$DMG_OUTPUT"
if codesign --verify --verbose=2 "$DMG_OUTPUT" >/dev/null 2>&1; then
  echo "DMG signature: present"
else
  echo "DMG signature: unsigned"
fi

cat <<EOF

Release verification complete.

App:
  $APP_OUTPUT
Package:
  $PKG_OUTPUT
DMG:
  $DMG_OUTPUT
EOF
