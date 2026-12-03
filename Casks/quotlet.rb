cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.7"
  sha256 arm:   "ef57ba7f2bd79499b009a33ef3bfcfd06f2c37330a05c509f1b1bee3ec609263",
         intel: "baf40900f2b2a25067699fb459e80bd2c215222bb71846080a018b208de4aadb"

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
