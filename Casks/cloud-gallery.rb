cask "cloud-gallery" do
  version "1.3.0"
  sha256 "5d15f816d1e382a34d1ee7a10c1446e0ebf8ce901ee3c084aab0cadd03e15ff3"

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
