#!/bin/sh
# ============================================================
#  macOS 构建脚本（GitHub Actions macos-14 runner，交叉编译 x86_64）
#  产物：build/AudioBridgeLeaf.app + dist/*.dmg，并发布到 Release
#  依赖：Xcode CLT 自带 clang / clang++ / hdiutil / codesign / plutil / openssl / patch
# ============================================================
set -eu

APP="build/AudioBridgeLeaf.app"
VER="1.3.0"
SRC="src/abnd-leaf.cpp"
ARCH="x86_64"
MINTARGET="12.0"
# 内核源码预期指纹（确认压缩包解码 + 补丁应用后无损坏）
SRC_SHA="6A490CC57621552FB7CC705E45BDA760A87BADA2B6B10A4589DD3AC7B26816F9"

rm -rf build dist
mkdir -p build src "$APP/Contents/MacOS" "$APP/Contents/Resources"

# --- 0. 内核源码：优先用 src/ 明文，没有就从 ci/ 压缩包还原 ---
if [ ! -f "$SRC" ]; then
    echo "##[group]还原内核源码"
    openssl base64 -d -in ci/abnd-leaf.cpp.gz.b64 -out build/abnd-leaf.cpp.gz
    gunzip -c build/abnd-leaf.cpp.gz > "$SRC"
    echo "##[endgroup]"
fi

# --- 0b. 增量补丁：指纹不符则按 ci/leaf-$VER.patch 升级（补丁已应用则自动跳过）---
CUR_SHA=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
if [ "$CUR_SHA" != "$SRC_SHA" ] && [ -f "ci/leaf-$VER.patch" ]; then
    echo "##[group]应用补丁 ci/leaf-$VER.patch"
    patch -p1 --batch --forward -i "ci/leaf-$VER.patch" || {
        echo "::error::补丁应用失败（源码上下文不匹配）"
        exit 1
    }
    echo "##[endgroup]"
fi

echo "源码行数：$(wc -l < "$SRC")"
ACTUAL_SHA=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
echo "源码 SHA256：$ACTUAL_SHA"
if [ "$ACTUAL_SHA" != "$SRC_SHA" ]; then
    echo "::error::源码指纹不符（期望 $SRC_SHA，实际 $ACTUAL_SHA）"
    exit 1
fi

cp ui/Info.plist "$APP/Contents/Info.plist"

# --- 1. 音频内核：C++17，零第三方依赖（失败即中止）---
echo "##[group]编译音频内核"
clang++ -std=c++17 -O2 -Wno-unused-parameter \
    -arch "$ARCH" -mmacosx-version-min="$MINTARGET" \
    -o "$APP/Contents/MacOS/abnd-leaf" \
    "$SRC" \
    -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lpthread
ls -l "$APP/Contents/MacOS/abnd-leaf"
echo "##[endgroup]"

# --- 2. Cocoa 外壳（失败则退化为脚本启动器，保证 dmg 仍可用）---
echo "##[group]编译 Cocoa 外壳"
if clang -fobjc-arc -O2 -Wno-unused-parameter \
        -arch "$ARCH" -mmacosx-version-min="$MINTARGET" \
        -o "$APP/Contents/MacOS/AudioBridgeLeaf" \
        ui/main.m -framework Cocoa 2> build/ui-err.log; then
    echo "外壳编译成功"
else
    echo "::warning::外壳编译失败，退化为脚本启动器"
    cat build/ui-err.log
    cat > "$APP/Contents/MacOS/AudioBridgeLeaf" <<'LAUNCH'
#!/bin/sh
DIR=$(cd "$(dirname "$0")/.." && pwd)
exec "$DIR/MacOS/abnd-leaf" --auto
LAUNCH
fi
echo "##[endgroup]"

chmod +x "$APP/Contents/MacOS/"*
plutil -lint "$APP/Contents/Info.plist"

# --- 3. 临时签名（无开发者证书，仅消除部分强校验）---
codesign --force --deep --sign - "$APP" || echo "::warning::codesign 失败，继续"
file "$APP/Contents/MacOS/"*

# --- 4. 打包 dmg ---
mkdir -p dist/stage
cp -R "$APP" dist/stage/
ln -s /Applications "dist/stage/Applications"
[ -f "docs/使用说明.txt" ] && cp "docs/使用说明.txt" "dist/stage/使用说明.txt"

DMG="dist/AudioBridgeLeaf-$VER-macos-x86_64.dmg"
hdiutil create -volname "AudioBridge Leaf" \
    -srcfolder dist/stage -ov -format UDZO "$DMG"
shasum -a 256 "$DMG" | tee dist/sha256.txt
ls -la dist

# --- 5. 发布 Release ---
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    echo "##[group]发布 Release"
    NOTES="v1.3.0 新增：① 自动延迟校准（Hub 发 CALIB 探测包，Leaf 回 CALIB_RESP，按最小 RTT 算单程延迟与抖动，自动给播放时间轴留余量）；② 手动播放延迟（Hub 界面滑块 0~500ms，通过 DELAY 控制包下发，Leaf 直接改播放水位，实时生效）。双击 dmg，把 AudioBridge Leaf 拖进 Applications。首次打开请按住 Control 点图标→『打开』（未签名应用，属正常拦截）。先启动 Windows 端 AudioBridgeHub 并点『开始分发』。详细步骤见 dmg 内的『使用说明.txt』。"
    gh release delete "v$VER" --repo "$GITHUB_REPOSITORY" -y 2>/dev/null || true
    gh release create "v$VER" "$DMG" "dist/sha256.txt" \
        --repo "$GITHUB_REPOSITORY" \
        --title "AudioBridge Leaf v$VER (macOS x86_64)" \
        --notes "$NOTES" || echo "::warning::Release 发布失败，dmg 在 artifact 中"
    echo "##[endgroup]"
else
    echo "未提供 GH_TOKEN，跳过 Release 上传"
fi

echo "完成。"
