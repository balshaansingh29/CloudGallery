class CloudGallery < Formula
  desc "Stream-first photo browser for OneDrive, Google Drive, Dropbox & folders"
  homepage "https://github.com/balshaansingh29/CloudGallery"
  url "https://github.com/balshaansingh29/CloudGallery/archive/refs/tags/v1.1.2.tar.gz"
  sha256 "511d2b3f84409fb85f1b1a068a7390ec0777320611416238597f500a04f5d0cc"
  head "https://github.com/balshaansingh29/CloudGallery.git", branch: "main"

  depends_on xcode: ["15.0", :build]
  depends_on macos: :sonoma

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin_path = Utils.safe_popen_read("swift", "build", "--disable-sandbox", "-c", "release", "--show-bin-path").strip

    app = prefix/"CloudGallery.app"
    (app/"Contents/MacOS").mkpath
    (app/"Contents/Resources").mkpath

    cp "#{bin_path}/CloudGallery", app/"Contents/MacOS/CloudGallery"
    cp "Resources/AppIcon.icns", app/"Contents/Resources/AppIcon.icns"

    icon_keys = "<key>CFBundleIconFile</key><string>AppIcon</string>"
    if File.directory?("Design/AppIcon.icon") && which("xcrun")
      act_out = buildpath/"act_out"
      act_out.mkpath
      if quiet_system("xcrun", "actool", "Design/AppIcon.icon",
                      "--compile", act_out,
                      "--output-format", "human-readable-text",
                      "--notices", "--warnings", "--errors",
                      "--platform", "macosx",
                      "--minimum-deployment-target", "26.0",
                      "--app-icon", "AppIcon",
                      "--include-all-app-icons",
                      "--output-partial-info-plist", act_out/"partial.plist") &&
         (act_out/"Assets.car").exist?
        cp act_out/"Assets.car", app/"Contents/Resources/Assets.car"
        icon_keys += "<key>CFBundleIconName</key><string>AppIcon</string>"
      end
    end

    (app/"Contents/Info.plist").write <<~PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>CFBundleName</key><string>Cloud Gallery</string>
        <key>CFBundleDisplayName</key><string>Cloud Gallery</string>
        <key>CFBundleIdentifier</key><string>com.cloudgallery.app</string>
        #{icon_keys}
        <key>CFBundleExecutable</key><string>CloudGallery</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleVersion</key><string>1</string>
        <key>CFBundleShortVersionString</key><string>#{version}</string>
        <key>LSMinimumSystemVersion</key><string>14.0</string>
        <key>NSHighResolutionCapable</key><true/>
        <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
      </dict>
      </plist>
    PLIST

    system "codesign", "--force", "--deep", "--sign", "-", app

    (bin/"cloud-gallery").write <<~SH
      #!/bin/bash
      SRC="#{opt_prefix}/CloudGallery.app"
      DEST_DIR="/Applications"
      if [ ! -w "$DEST_DIR" ]; then
        DEST_DIR="$HOME/Applications"
        /bin/mkdir -p "$DEST_DIR"
      fi
      DEST="$DEST_DIR/CloudGallery.app"
      if [ ! -e "$DEST" ]; then
        STAGED="$DEST_DIR/.CloudGallery.app.new.$$"
        /bin/rm -rf "$STAGED"
        if /usr/bin/ditto "$SRC" "$STAGED"; then
          /bin/mv "$STAGED" "$DEST" || /bin/rm -rf "$STAGED"
        else
          /bin/rm -rf "$STAGED"
        fi
      fi
      exec /usr/bin/open -a "$DEST" "$@"
    SH
  end

  def caveats
    <<~EOS
      CloudGallery.app was built into:
        #{opt_prefix}/CloudGallery.app

      To copy it into /Applications right away (done automatically on first `cloud-gallery` launch):
        ditto "#{opt_prefix}/CloudGallery.app" /Applications/CloudGallery.app
    EOS
  end

  test do
    assert_path_exists prefix/"CloudGallery.app/Contents/MacOS/CloudGallery"
    assert_path_exists bin/"cloud-gallery"
  end
end
