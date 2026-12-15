cask "cloud-gallery" do
  version "1.5.1"
  sha256 "aebdebdc329650d9e041bdd834908c19b26cde9f7d3fcf1dc384d2cf6dde176f"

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
