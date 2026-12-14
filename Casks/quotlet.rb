cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.13.2"
  sha256 arm:   "b9e9534af8748dd0a8e9950a31d619d5b69ae0d6f812e5f4c5f68d6e6085a196",
         intel: "203eb1dc3a889f22b7ae771427abffda30e2804acbe4dc89b507b50577eaa830"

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
