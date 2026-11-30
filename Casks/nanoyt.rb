cask "nanoyt" do
  version "0.1.0"
  sha256 "0282e9d87d83753362381b8d2d7e05f1201b59d2bd961dc29639464e45ca53b5"

  url "https://github.com/vietphuon/nanoyt/releases/download/v#{version}/NanoYT-#{version}.zip"
  name "NanoYT"
  desc "Minimal native macOS floating YouTube player for Full-Screen Spaces"
  homepage "https://github.com/vietphuon/nanoyt"

  depends_on macos: ">= :ventura"
  depends_on formula: "yt-dlp"

  app "NanoYT.app"

  zap trash: [
    "~/Library/Preferences/dev.nanoyt.app.plist",
  ]
end
