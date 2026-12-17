cask "cloud-gallery" do
  version "1.5.2"
  sha256 "4190b1e303ba27935208153d317a22a08cfce15b7a5745135dd711db2dd55243"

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
