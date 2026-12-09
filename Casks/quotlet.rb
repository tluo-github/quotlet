cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.11.0"
  sha256 arm:   "20d8a42497f81c1104399566e056e288fcea3ecd9117f511dc6ec348fab1c59c",
         intel: "f10d5e628008acc52b15d4a563e073c526c3d86e64c81514ce9be88fb0d8838f"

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
