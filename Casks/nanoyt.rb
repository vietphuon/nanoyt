cask "nanoyt" do
  version "0.2.0"
  sha256 "1bff197bd8772c1004099ab774e87f8e3b7d9464af35cdd91e41490633b13544"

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
