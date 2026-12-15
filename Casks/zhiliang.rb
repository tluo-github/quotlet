cask "zhiliang" do
  arch arm: "arm64", intel: "x86_64"

  version "0.13.3"
  sha256 arm:   "158c9c37719d5f70610a2e6e1cabdb9fd1c22ee98e8e978fca98a9668a0b12e3",
         intel: "a242da9c3d8e104fa32dd98a9022a81e825c708bfe6cacd630ced963f88a972c"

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
