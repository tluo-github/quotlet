cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.13.1"
  sha256 arm:   "e828c5ccc68dbde5459333dd353b8fa864d6c3d68ce9849c77afbce77ee721af",
         intel: "982089d5249a5e20cd3d99b7ee61ec0db09f165910dc78cdb2780309329990e1"

  url "https://github.com/tluo-github/quotlet/releases/download/v#{version}/Quotlet-#{version}-#{arch}.zip"
  name "Quotlet"
  desc "Claude, Codex, and Gemini usage limits and live tok/s in the menu bar"
  homepage "https://quotlet.com"

  depends_on macos: :ventura

  app "Quotlet.app"

  uninstall quit: "app.quotabar"

  zap trash: [
    "~/Library/Application Support/Quotlet",
    "~/Library/Caches/app.quotabar",
    "~/Library/Preferences/app.quotabar.plist",
  ]
end
