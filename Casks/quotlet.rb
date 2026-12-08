cask "quotlet" do
  arch arm: "arm64", intel: "x86_64"

  version "0.10.1"
  sha256 arm:   "175623cb1c6889f33a09628ed1a1f579c5989baf3af3924c7585b85f4ca62cca",
         intel: "e1831156e55357cbdaa4b055816c5b878c822f3f03132ca3d6feae80909a86d5"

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
