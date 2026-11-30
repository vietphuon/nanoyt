cask "nanoyt" do
  version "0.1.0"
  sha256 "ff1b36fdc813733c70686ba9c632fa32d1b8fb5695fd070d3bbee9bdac7ec72b"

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
