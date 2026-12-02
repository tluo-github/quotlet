cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.4"
  sha256 arm:   "e91f25690bb862e58ad4dd802c62ea1263bae48958c217a3186aecab85e3c297",
         intel: "b3b7c61ad46d4a863c7322357ccbf020c9bbae62262a23aeb7c4dc48d503748e"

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
