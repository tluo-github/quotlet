cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.11.1"
  sha256 arm:   "b472d6e140ff49cd75d132c430fc02dc34ceb3f6ee44e6883650b96a4af2e497",
         intel: "78bbdb496d4d3f90a3876ac3c6df1eecff716d26deedbc17a33876f6c3805f58"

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
