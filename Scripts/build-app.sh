#!/bin/bash
# Builds a release binary and wraps it in CloudGallery.app (ad-hoc signed) so it behaves like a
# normal Mac app: Dock icon, menu bar, stable bundle ID for the Keychain.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-1.3.1}"
BUILD_NUMBER="${BUILD_NUMBER:-10}"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/CloudGallery"

APP="CloudGallery.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CloudGallery"

# App icon. Classic .icns works everywhere. With Xcode 26's actool, the layered Icon Composer
# icon (Design/AppIcon.icon) is compiled too, so macOS 26 themes it automatically for
# Default, Dark, Clear and Tinted appearances.
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if [ -d Sources/CloudGallery/Resources/SFaceEmbedder.mlmodelc ]; then
  rm -rf "$APP/Contents/Resources/SFaceEmbedder.mlmodelc"
  cp -R Sources/CloudGallery/Resources/SFaceEmbedder.mlmodelc "$APP/Contents/Resources/SFaceEmbedder.mlmodelc"
fi
ICON_KEYS='<key>CFBundleIconFile</key><string>AppIcon</string>'
if xcrun --find actool >/dev/null 2>&1 && [ -d Design/AppIcon.icon ]; then
  ACT_OUT="$(mktemp -d)"
  if xcrun actool Design/AppIcon.icon --compile "$ACT_OUT" --output-format human-readable-text \
       --notices --warnings --errors --platform macosx --minimum-deployment-target 26.0 \
       --app-icon AppIcon --include-all-app-icons \
       --output-partial-info-plist "$ACT_OUT/partial.plist" >/dev/null 2>&1 \
     && [ -f "$ACT_OUT/Assets.car" ]; then
    cp "$ACT_OUT/Assets.car" "$APP/Contents/Resources/Assets.car"
    ICON_KEYS="$ICON_KEYS<key>CFBundleIconName</key><string>AppIcon</string>"
    echo "Compiled layered icon (Default / Dark / Clear / Tinted)."
  else
    echo "Note: actool could not compile Design/AppIcon.icon; using the standard icon."
  fi
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Cloud Gallery</string>
  <key>CFBundleDisplayName</key><string>Cloud Gallery</string>
  <key>CFBundleIdentifier</key><string>com.cloudgallery.app</string>
  $ICON_KEYS
  <key>CFBundleExecutable</key><string>CloudGallery</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built $APP (v$VERSION) — drag it to /Applications or run: open $APP"
