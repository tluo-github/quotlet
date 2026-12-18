cask "zhiliang" do
  arch arm: "arm64", intel: "x86_64"

  version "0.14.3"
  sha256 arm:   "93b5051015f61858c8c544069a587848273655bbd4be0b0363218d08f88bd51c",
         intel: "c314a48a416cb0b2a7aef0ba4d7150d6ab524e43c4d34cd1da9ecb9be94745bf"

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
