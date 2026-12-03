cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.9.5"
  sha256 arm:   "1e8d070a537aa6a296917859b2fbdfacb18ae06f31131a186f317858899725dc",
         intel: "61bef04040dc8e2f5143b02f57202669c0e237babd4b45962fc8d6b198094262"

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
