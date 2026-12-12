cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.13.0"
  sha256 arm:   "91cc1e6a8c164d654659116e4fef84089472d70d4900321e09310983f9380eaa",
         intel: "c7c6265d51d0d9abd1a69c6467866f60d443a6e34667d54bf8354e576598a08e"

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
