cask "nanoyt" do
  version "0.1.1"
  sha256 "44590d819c856fe253466a9b453ced2895e055763b1b767004263c413e06257e"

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
