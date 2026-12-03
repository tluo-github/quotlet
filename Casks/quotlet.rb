cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.6"
  sha256 arm:   "e1ac574d01e256352f5e4d6f1a232d95a1bba640cd5b4c5b019e3b20685acdb4",
         intel: "150a19035b9acd010a38806804d8a4479d9fff4d55432b7e6dc244f6e8828112"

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
