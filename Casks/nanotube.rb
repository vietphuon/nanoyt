cask "nanotube" do
  version "0.2.0"
  sha256 "42950e01170b05d4a8601299e97f6af5a69420b557490804b4ecb86021f511a8"

  url "https://github.com/vietphuon/nanotube/releases/download/v#{version}/NanoTube-#{version}.zip"
  name "NanoTube"
  desc "Minimal native macOS floating YouTube player for Full-Screen Spaces"
  homepage "https://github.com/vietphuon/nanotube"

  depends_on macos: ">= :ventura"
  depends_on formula: "yt-dlp"

  app "NanoTube.app"

  zap trash: [
    "~/Library/Preferences/dev.nanotube.app.plist",
  ]
end
