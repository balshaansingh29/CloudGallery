#!/bin/bash
# One-line installer for Cloud Gallery on macOS.
# Usage: curl -fsSL https://raw.githubusercontent.com/balshaansingh29/CloudGallery/main/Scripts/install.sh | bash
set -euo pipefail

REPO="balshaansingh29/CloudGallery"
APP_NAME="CloudGallery.app"
DEST_DIR="/Applications"
if [ ! -w "$DEST_DIR" ]; then
  DEST_DIR="$HOME/Applications"
  mkdir -p "$DEST_DIR"
fi

TMP_DIR="$(mktemp -d)"
STAGED_APP="$DEST_DIR/.CloudGallery.app.new.$$"
BACKUP_APP="$DEST_DIR/.CloudGallery.app.backup.$$"

remove_bundle() {
  local target="$1"
  [ -n "$target" ] || return 0
  if [ -e "$target" ] || [ -L "$target" ]; then
    chflags -R nouchg "$target" 2>/dev/null || true
    chmod -R u+rwX "$target" 2>/dev/null || true
    rm -rf "$target" 2>/dev/null || true
  fi
}

quit_installed_instances() {
  local bundle_path="$1"
  [ -n "$bundle_path" ] || return 0
  local exec_prefix="$bundle_path/Contents/MacOS/"
  for pid in $(pgrep -f "$exec_prefix" 2>/dev/null || true); do
    kill -TERM "$pid" 2>/dev/null || true
  done
  sleep 0.3
  for pid in $(pgrep -f "$exec_prefix" 2>/dev/null || true); do
    kill -KILL "$pid" 2>/dev/null || true
  done
}

cleanup() {
  if [ -d "$TMP_DIR/mount" ]; then
    hdiutil detach "$TMP_DIR/mount" -quiet -force >/dev/null 2>&1 || true
  fi
  remove_bundle "$STAGED_APP"
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "Fetching latest Cloud Gallery release metadata..."
RELEASE_JSON="$(curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$REPO/releases/latest")"

DMG_URL="$(python3 -c '
import json, sys
data = json.load(sys.stdin)
for a in data.get("assets", []):
    if a.get("name", "").lower().endswith(".dmg"):
        print(a["browser_download_url"])
        break
' <<< "$RELEASE_JSON")"

SHA_URL="$(python3 -c '
import json, sys
data = json.load(sys.stdin)
for a in data.get("assets", []):
    if a.get("name", "").lower().endswith(".dmg.sha256"):
        print(a["browser_download_url"])
        break
' <<< "$RELEASE_JSON")"

TAG="$(python3 -c 'import json, sys; print(json.load(sys.stdin).get("tag_name", "latest"))' <<< "$RELEASE_JSON")"

if [ -z "$DMG_URL" ]; then
  echo "Error: Could not find CloudGallery.dmg in the latest release." >&2
  exit 1
fi

echo "Downloading Cloud Gallery ($TAG)..."
curl -fL --progress-bar "$DMG_URL" -o "$TMP_DIR/CloudGallery.dmg"

if [ -n "$SHA_URL" ]; then
  curl -fsSL "$SHA_URL" -o "$TMP_DIR/CloudGallery.dmg.sha256"
  EXPECTED_SHA="$(awk '{print $1}' "$TMP_DIR/CloudGallery.dmg.sha256")"
  ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/CloudGallery.dmg" | awk '{print $1}')"
  if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
    echo "Error: SHA-256 verification failed!" >&2
    exit 1
  fi
  echo "Verified SHA-256 checksum."
fi

mkdir -p "$TMP_DIR/mount"
hdiutil attach "$TMP_DIR/CloudGallery.dmg" -nobrowse -readonly -noverify -mountpoint "$TMP_DIR/mount" >/dev/null

if [ ! -d "$TMP_DIR/mount/$APP_NAME" ]; then
  echo "Error: $APP_NAME not found inside DMG." >&2
  exit 1
fi

DEST_APP="$DEST_DIR/$APP_NAME"
echo "Staging $APP_NAME in $DEST_DIR..."
remove_bundle "$STAGED_APP"
remove_bundle "$BACKUP_APP"
ditto "$TMP_DIR/mount/$APP_NAME" "$STAGED_APP"
xattr -dr com.apple.quarantine "$STAGED_APP" 2>/dev/null || true

quit_installed_instances "$DEST_APP"

echo "Installing to $DEST_APP..."
if [ -e "$DEST_APP" ] || [ -L "$DEST_APP" ]; then
  mv -f "$DEST_APP" "$BACKUP_APP"
fi
if mv -f "$STAGED_APP" "$DEST_APP"; then
  remove_bundle "$BACKUP_APP"
  for leftover in "$DEST_DIR"/.CloudGallery.app.backup.* "$DEST_DIR"/.CloudGallery.app.new.*; do
    [ -e "$leftover" ] || continue
    remove_bundle "$leftover"
  done
  for search_dir in "/Applications" "$HOME/Applications"; do
    [ -d "$search_dir" ] || continue
    for candidate in "$search_dir"/*.app; do
      [ -d "$candidate" ] || continue
      [ "$candidate" = "$DEST_APP" ] && continue
      bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$candidate/Contents/Info.plist" 2>/dev/null || true)"
      if [ "$bid" = "com.cloudgallery.app" ]; then
        quit_installed_instances "$candidate"
        remove_bundle "$candidate"
      fi
    done
  done
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST_APP" >/dev/null 2>&1 || true
else
  [ -e "$BACKUP_APP" ] && [ ! -e "$DEST_APP" ] && mv -f "$BACKUP_APP" "$DEST_APP"
  echo "Error: Failed to install $APP_NAME." >&2
  exit 1
fi

echo "Installed Cloud Gallery ($TAG) to $DEST_APP."
echo "Launch with: open \"$DEST_APP\""
