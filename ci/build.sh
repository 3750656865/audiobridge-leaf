#!/bin/sh
# ============================================================
#  macOS 构建脚本（在 GitHub Actions 的 macos-13 runner 上执行）
#  产物：build/AudioBridgeLeaf.app + dist/*.dmg，并发布到 Release
#  依赖：Xcode CLT 自带 clang / clang++ / hdiutil / codesign / plutil / openssl
#  环境：GH_TOKEN（发布 Release 用，workflow 注入）
# ============================================================
set -eu

APP="build/AudioBridgeLeaf.app"
VER="1.0.0"
SRC="src/abnd-leaf.cpp"
# 内核源码的预期指纹（用于确认源码包解码无损坏）
SRC_SHA="B1B79FE6036BB652C89036D4C665E724F0D4B403FC59F9E6C061AE61CEB44387"

rm -rf build dist
mkdir -p build src "$APP/Contents/MacOS" "$APP/Contents/Resources"

# --- 0. 取内核源码：优先用 src/ 里的明文，没有就从 ci/ 的压缩包还原 ---
if [ ! -f "$SRC" ]; then
    echo "src/ 无明文源码，从 ci/abnd-leaf.cpp.gz.b64 还原..."
    openssl base64 -d -in ci/abnd-leaf.cpp.gz.b64 -out build/abnd-leaf.cpp.gz
    gunzip -c build/abnd-leaf.cpp.gz > "$SRC"
fi

echo "源码行数：$(wc -l < "$SRC")"
ACTUAL_SHA=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
echo "源码 SHA256：$ACTUAL_SHA"
if [ "$ACTUAL_SHA" != "$SRC_SHA" ]; then
    echo "::warning::源码指纹不符（期望 $SRC_SHA），但继续编译"
fi

cp ui/Info.plist "$APP/Contents/Info.plist"

# --- 1. 音频内核：C++17，零第三方依赖 ---
clang++ -std=c++17 -O2 -Wall -Wno-unused-parameter \
    -mmacosx-version-min=12.0 \
    -o "$APP/Contents/MacOS/abnd-leaf" \
    "$SRC" \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CoreFoundation \
    -lpthread

# --- 2. Cocoa 外壳 ---
clang -fobjc-arc -O2 -Wall \
    -mmacosx-version-min=12.0 \
    -o "$APP/Contents/MacOS/AudioBridgeLeaf" \
    ui/main.m -framework Cocoa

chmod +x "$APP/Contents/MacOS/"*
plutil -lint "$APP/Contents/Info.plist"

# --- 3. 临时签名（无开发者证书）---
codesign --force --deep --sign - "$APP"
codesign -dv "$APP" 2>&1 || true
file "$APP/Contents/MacOS/"*

# --- 4. 打包 dmg ---
mkdir -p dist/stage
cp -R "$APP" dist/stage/
ln -s /Applications "dist/stage/Applications"
cp "docs/使用说明.txt" "dist/stage/使用说明.txt"

DMG="dist/AudioBridgeLeaf-$VER-macos-x86_64.dmg"
hdiutil create -volname "AudioBridge Leaf" \
    -srcfolder dist/stage -ov -format UDZO "$DMG"
shasum -a 256 "$DMG" | tee "dist/sha256.txt"
ls -la dist

# --- 5. 发布到 Release ---
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    echo "发布 Release..."
    NOTES="双击 dmg 后把 AudioBridge Leaf 拖进 Applications。首次打开按住 Control 点图标选『打开』（未签名应用，属正常拦截）。详细步骤见 dmg 内的『使用说明.txt』。"
    gh release create "v$VER" "$DMG" "dist/sha256.txt" \
        --repo "$GITHUB_REPOSITORY" \
        --title "AudioBridge Leaf v$VER (macOS x86_64)" \
        --notes "$NOTES" \
        --clobber || \
    gh release upload "v$VER" "$DMG" "dist/sha256.txt" \
        --repo "$GITHUB_REPOSITORY" --clobber
else
    echo "未提供 GH_TOKEN，跳过 Release 上传（dmg 在 dist/ 下）"
fi

echo "完成。"
