#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="ResponseAi"
APP_DIR="$ROOT_DIR/dist/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
EXECUTABLE="$ROOT_DIR/.build/release/$APP_NAME"
LEGACY_APP_DIR="$ROOT_DIR/dist/ResAI.app"

cd "$ROOT_DIR"

# macOS keys Accessibility and Input Monitoring grants to the signing identity.
# Picking whatever certificate the build Mac happens to hold, or falling back to
# ad-hoc signing, silently changes that identity and invalidates every user's
# grants on update, so the identity must always be chosen explicitly.
SIGN_IDENTITY="${RESAI_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "RESAI_CODESIGN_IDENTITY is required. Set it to the release signing identity (certificate name or SHA-1 hash) so Accessibility and Input Monitoring grants survive updates." >&2
  exit 1
fi
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Ad-hoc signing (RESAI_CODESIGN_IDENTITY=-) is not allowed: its identity changes on every build and macOS discards Accessibility and Input Monitoring grants." >&2
  exit 1
fi
if ! command -v codesign >/dev/null 2>&1 || ! command -v security >/dev/null 2>&1; then
  echo "codesign and security are required to sign ResponseAi.app." >&2
  exit 1
fi
if ! security find-identity -v -p codesigning 2>/dev/null | grep -F -- "$SIGN_IDENTITY" >/dev/null; then
  echo "Signing identity not found in the keychain: $SIGN_IDENTITY" >&2
  exit 1
fi

swift build -c release

# Retain the unstripped executable and matching symbols for crash reports from
# this exact build. UUID subdirectories keep earlier builds of the same version.
if command -v xcrun >/dev/null 2>&1; then
  SYMBOL_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/packaging/Info.plist")"
  SYMBOL_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT_DIR/packaging/Info.plist")"
  SYMBOL_UUID="$(xcrun dwarfdump --uuid "$EXECUTABLE" | awk 'NR == 1 { print $2 }')"
  if [[ -n "$SYMBOL_UUID" ]]; then
    SYMBOL_DIR="$ROOT_DIR/artifacts/symbols/$SYMBOL_VERSION-build$SYMBOL_BUILD/$SYMBOL_UUID"
    mkdir -p "$SYMBOL_DIR"
    cp "$EXECUTABLE" "$SYMBOL_DIR/$APP_NAME"
    xcrun dsymutil "$EXECUTABLE" -o "$SYMBOL_DIR/$APP_NAME.dSYM"
  fi
fi

rm -rf "$APP_DIR" "$LEGACY_APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE" "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/packaging/Info.plist" "$CONTENTS_DIR/Info.plist"

# The internal installer folder is never committed. It is embedded into the built
# bundle only (before signing, since editing Info.plist breaks the signature).
UPDATE_PREFIX="${RESAI_UPDATE_CLOUDSTORAGE_PREFIX:-}"
UPDATE_RELATIVE_PATH="${RESAI_UPDATE_RELATIVE_PATH:-}"
if [[ -n "$UPDATE_PREFIX" && -n "$UPDATE_RELATIVE_PATH" ]]; then
  for entry in "ResAIUpdateCloudStoragePrefix:$UPDATE_PREFIX" "ResAIUpdateRelativePath:$UPDATE_RELATIVE_PATH"; do
    key="${entry%%:*}"
    value="${entry#*:}"
    escaped="${value//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    /usr/libexec/PlistBuddy -c "Delete :$key" "$CONTENTS_DIR/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :$key string \"$escaped\"" "$CONTENTS_DIR/Info.plist"
    if [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$CONTENTS_DIR/Info.plist")" != "$value" ]]; then
      echo "Failed to embed $key into Info.plist exactly." >&2
      exit 1
    fi
  done
  echo "Auto update location embedded." >&2
else
  echo "RESAI_UPDATE_CLOUDSTORAGE_PREFIX / RESAI_UPDATE_RELATIVE_PATH not set; auto update is disabled in this build." >&2
fi
if [[ -f "$ROOT_DIR/packaging/assets/ResponseAi.icns" ]]; then
  cp "$ROOT_DIR/packaging/assets/ResponseAi.icns" "$RESOURCES_DIR/ResponseAi.icns"
fi
for template in ResponseAiTemplate.png ResponseAiTemplate@2x.png ResponseAiTemplate@3x.png; do
  if [[ -f "$ROOT_DIR/packaging/assets/$template" ]]; then
    cp "$ROOT_DIR/packaging/assets/$template" "$RESOURCES_DIR/$template"
  fi
done
chmod +x "$MACOS_DIR/$APP_NAME"

# Strip debug symbols before signing (stripping invalidates a signature, so it
# must run first). Roughly halves the shipped binary size.
if command -v xcrun >/dev/null 2>&1; then
  xcrun strip -x "$MACOS_DIR/$APP_NAME" || true
fi

# Hardened runtime blocks microphone access outright unless the audio-input
# entitlement is present, so the entitlements file must accompany every signature.
ENTITLEMENTS="$ROOT_DIR/packaging/ResponseAi.entitlements"
codesign --force --deep --options runtime --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP_DIR" >/dev/null
codesign --verify --strict "$APP_DIR"

# Print the identity macOS will match grants against, so a changed signer is
# visible at build time instead of after users lose their permissions.
SIGNED_TEAM_ID="$(codesign -dv "$APP_DIR" 2>&1 | awk -F= '/^TeamIdentifier=/ { print $2 }')"
if [[ -z "$SIGNED_TEAM_ID" || "$SIGNED_TEAM_ID" == "not set" ]]; then
  echo "Signed app has no Team ID; refusing to produce a bundle whose permission grants would not survive updates." >&2
  exit 1
fi
echo "Signed with team $SIGNED_TEAM_ID: $(codesign -d -r- "$APP_DIR" 2>&1 | sed -n 's/^designated => //p')" >&2

echo "$APP_DIR"
