cask "cloud-gallery" do
  version "1.2.2"
  sha256 "9c3a8e890f86a3ec178173792bab88cf50624b484ae8d780f91c7deb4c249abb"

  url "https://github.com/balshaansingh29/CloudGallery/releases/download/v#{version}/CloudGallery.dmg"
  name "Cloud Gallery"
  desc "Stream-first photo browser for OneDrive, Google Drive, Dropbox & folders"
  homepage "https://github.com/balshaansingh29/CloudGallery"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sonoma

  app "CloudGallery.app"

  uninstall quit: "com.cloudgallery.app"

  zap trash: [
    "~/Library/Application Support/CloudGallery",
    "~/Library/Caches/CloudGallery",
    "~/Library/Preferences/com.cloudgallery.app.plist",
  ]
end
