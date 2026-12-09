cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.12.0"
  sha256 arm:   "167ddc05d01f2f79c92f69eb3d7d0be0db0793bf32ca88b99d7ad087440fcb02",
         intel: "62b911bcfc5bf90864a2a152c11e9fc7dc7fccbcf154c4c63fe496a7294b8e5c"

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
