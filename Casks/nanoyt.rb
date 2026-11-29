cask "nanoyt" do
  version "0.1.0"
  sha256 :no_check # Replace with release archive SHA-256 on first GitHub Release

  url "https://github.com/OWNER/nanoyt/releases/download/v#{version}/NanoYT-#{version}.zip"
  name "NanoYT"
  desc "Minimal native macOS floating YouTube player for Full-Screen Spaces"
  homepage "https://github.com/OWNER/nanoyt"

  depends_on macos: ">= :ventura"
  depends_on formula: "yt-dlp"

  app "NanoYT.app"

  zap trash: [
    "~/Library/Preferences/dev.nanoyt.app.plist",
  ]
end
