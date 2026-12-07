cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.8"
  sha256 arm:   "97927837fb6d15818db6e8b259406c6067eeb3134c876896baca716ec737919d",
         intel: "0a4bde7a27c2156d27f58380a3e22550980ade663a586024268e752a0e744f4a"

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
