cask "zhiliang" do
  arch arm: "arm64", intel: "x86_64"

  version "0.14.0"
  sha256 arm:   "41058244de39ed7822a70d5f4275127eb5f55665b001ffea2900440d26d6cbb0",
         intel: "03e841ab97b8bb138d02c3cdec8bc8c9e1fe4929c573b908bf9e8a45a822b40a"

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
