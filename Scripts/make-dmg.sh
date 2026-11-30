#!/bin/bash
# Builds CloudGallery.app and packs it into CloudGallery.dmg with an Applications shortcut.
set -euo pipefail
cd "$(dirname "$0")/.."

./Scripts/build-app.sh

STAGE="$(mktemp -d)"
cp -R CloudGallery.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f CloudGallery.dmg
hdiutil create -volname "Cloud Gallery" -srcfolder "$STAGE" -ov -format UDZO CloudGallery.dmg
rm -rf "$STAGE"
echo "Created CloudGallery.dmg — open it and drag Cloud Gallery to Applications."
