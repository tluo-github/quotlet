cask "zhiliang" do
  arch arm: "arm64", intel: "x86_64"

  version "0.14.2"
  sha256 arm:   "fc6b5ce3368bd204ec98f9691cdcc9689a721221120009e63b88f67769be0c33",
         intel: "f272b2e8aeb1a051a1801445047f66ed7ee206f027e23a85e429bcdbe284f6ff"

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
