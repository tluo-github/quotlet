cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.9"
  sha256 arm:   "13a05fe37f08809c2dd11416b8b21ae99042b6ba5d63ebb66968e7e15e6da00e",
         intel: "3bcfe63ccb177145519bc70fe28fd5025e40b63babc3d7bfc56f285db1113042"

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
