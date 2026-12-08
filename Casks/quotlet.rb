cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.10.0"
  sha256 arm:   "3089a6851b3ff4eea92a57751f44bad2e1aa20ce4222730cdff6285642ff010a",
         intel: "c6db14e73dc3f2cf2831f343e1b235c163edc1921f96be110702d35c2c9a8bb2"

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
