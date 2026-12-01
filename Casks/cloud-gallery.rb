cask "cloud-gallery" do
  version "1.2.3"
  sha256 "d83abe9bf290682860bb9b2bc7105f6bd79f530885349c4122553628a16b9576"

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
