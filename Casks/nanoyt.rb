cask "nanoyt" do
  version "0.1.0"
  sha256 "f69d3a36ffafc37f4e995e5d4877afbee6927d06ffaffbefa4c15edc7526be41"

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
