#!/bin/bash
# 门户网站：把 site/ 和 docs/ 里的截图打包到 build/site，再发布成只放静态文件的 Worker（site/wrangler.jsonc，quotlet.com）。
#   scripts/deploy-site.sh          只打包（本地预览：python3 -m http.server -d build/site 8000）
#   scripts/deploy-site.sh deploy   打包并发布
# 需要 cwebp（brew install webp）；发布用 cloud/ 里装好的 wrangler。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=build/site
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
# 下载按钮直接指向最新发布的 Apple 芯片（arm64）和 Intel 芯片（x86_64）DMG；查不到就退回单一 DMG 或 Releases 页面
DMG_ARM64=$(gh release view --repo tluo-github/zhiliang --json assets --jq '.assets[] | select(.name | endswith("-arm64.dmg")) | .url' 2>/dev/null | head -1 || true)
DMG_INTEL=$(gh release view --repo tluo-github/zhiliang --json assets --jq '.assets[] | select(.name | endswith("-x86_64.dmg")) | .url' 2>/dev/null | head -1 || true)
FALLBACK_DMG=$(gh release view --repo tluo-github/zhiliang --json assets --jq '.assets[] | select(.name | endswith(".dmg")) | .url' 2>/dev/null | head -1 || true)
FALLBACK_DMG=${FALLBACK_DMG:-https://github.com/tluo-github/zhiliang/releases/latest}
DMG_ARM64=${DMG_ARM64:-$FALLBACK_DMG}
DMG_INTEL=${DMG_INTEL:-$FALLBACK_DMG}
RELEASE=$(gh release view --repo tluo-github/zhiliang --json tagName --jq .tagName 2>/dev/null | sed 's/^v//' || true)
VERSION=${RELEASE:-$VERSION}

rm -rf "$OUT"
mkdir -p "$OUT/assets"
cp site/style.css site/main.js site/404.html "$OUT/"
[[ -f site/privacy.html ]] && cp site/privacy.html "$OUT/"
# 版本号和下载链接：下载按钮分别指向最新版 Apple 芯片和 Intel 芯片 DMG
sed -e "s|{{VERSION}}|${VERSION}|g" \
    -e "s|data-download=\"arm64\" href=\"https://github.com/tluo-github/zhiliang/releases/latest\"|data-download=\"arm64\" href=\"${DMG_ARM64}\"|g" \
    -e "s|data-download=\"x86_64\" href=\"https://github.com/tluo-github/zhiliang/releases/latest\"|data-download=\"x86_64\" href=\"${DMG_INTEL}\"|g" \
    site/index.html > "$OUT/index.html"
sips -s format png -z 256 256 Resources/AppIcon.icns --out "$OUT/assets/icon.png" > /dev/null
sips -s format png Resources/AppIcon.icns --out "$OUT/assets/og.png" > /dev/null
cp Sources/Zhiliang/ProviderAssets/*.png "$OUT/assets/"

for lang in en zh zh-Hant ja ko; do
  for page in usage settings panel; do
    cwebp -quiet -q 82 -resize 720 0 "docs/${page}-${lang}.png" -o "$OUT/assets/${page}-${lang}.webp"
  done
  cwebp -quiet -q 82 -resize 1440 0 "docs/history-${lang}.png" -o "$OUT/assets/history-${lang}.webp"
  for page in panel sessions stats usage settings history; do
    width=720; [[ $page != history ]] || width=1440
    for mode in light dark; do
      source="docs/${page}-${lang}.png"
      if [[ $page == panel && $mode == light ]] || [[ $page != panel && $mode == dark ]]; then
        source="docs/${page}-${lang}-${mode}.png"
      fi
      cwebp -quiet -q 82 -resize "$width" 0 "$source" -o "$OUT/assets/${page}-${lang}-${mode}.webp"
    done
  done
  # Zhiliang Cloud（总持）：网页后台（node cloud/scripts/web-demo.mjs --shots）和 iPhone App（scripts/make-ios-screenshots.sh）
  # 浅色是 docs/<页面>-<语言>.png，深色是 docs/<页面>-<语言>-dark.png
  for page in web-overview ios-overview ios-commands; do
    width=1440; [[ $page != ios-* ]] || width=660
    cwebp -quiet -q 82 -resize "$width" 0 "docs/${page}-${lang}.png" -o "$OUT/assets/${page}-${lang}-light.webp"
    cwebp -quiet -q 82 -resize "$width" 0 "docs/${page}-${lang}-dark.png" -o "$OUT/assets/${page}-${lang}-dark.webp"
  done
done

du -sh "$OUT"
if [[ "${1:-}" == "deploy" ]]; then
  if command -v wrangler >/dev/null 2>&1; then
    wrangler deploy --config site/wrangler.jsonc
  elif [[ -x ../zongchi/cloud/node_modules/.bin/wrangler ]]; then
    ../zongchi/cloud/node_modules/.bin/wrangler deploy --config site/wrangler.jsonc
  elif [[ -x "$HOME/Code/zongchi/cloud/node_modules/.bin/wrangler" ]]; then
    "$HOME/Code/zongchi/cloud/node_modules/.bin/wrangler" deploy --config site/wrangler.jsonc
  else
    npx wrangler deploy --config site/wrangler.jsonc
  fi
fi
