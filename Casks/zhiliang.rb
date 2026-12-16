cask "zhiliang" do
  arch arm: "arm64", intel: "x86_64"

  version "0.14.1"
  sha256 arm:   "28ae15009832e0e7174f14fa34eb1e50d6d3453d747fd7cee596076e0304da43",
         intel: "a579e59a9e9763bd1f7057c8af3688107b7a6c5df7d6d59f9bfd00f4f0461ba2"

  url "https://github.com/tluo-github/zhiliang/releases/download/v#{version}/Zhiliang-#{version}-#{arch}.zip"
  name "Zhiliang"
  desc "Claude, Codex, and Gemini usage limits and live tok/s in the menu bar"
  homepage "https://quotlet.com"

  depends_on macos: :ventura

  app "Zhiliang.app"

  uninstall quit: "app.quotabar"

  zap trash: [
    "~/Library/Application Support/Quotlet",
    "~/Library/Caches/app.quotabar",
    "~/Library/Preferences/app.quotabar.plist",
  ]
end
