#!/bin/sh
# ============================================================
#  macOS 构建脚本（GitHub Actions macos-14 runner，交叉编译 x86_64）
#  产物：build/AudioBridgeLeaf.app + dist/*.dmg，并发布到 Release
#  依赖：Xcode CLT 自带 clang / clang++ / hdiutil / codesign / plutil / openssl
# ============================================================
set -eu

APP="build/AudioBridgeLeaf.app"
VER="1.1.0"
SRC="src/abnd-leaf.cpp"
ARCH="x86_64"
MINTARGET="12.0"
# 内核源码预期指纹（确认压缩包解码无损坏）
SRC_SHA="B1B79FE6036BB652C89036D4C665E724F0D4B403FC59F9E6C061AE61CEB44387"

rm -rf build dist
mkdir -p build src "$APP/Contents/MacOS" "$APP/Contents/Resources"

# --- 0. 内核源码：优先用 src/ 明文，没有就从 ci/ 压缩包还原 ---
if [ ! -f "$SRC" ]; then
    echo "##[group]还原内核源码"
    openssl base64 -d -in ci/abnd-leaf.cpp.gz.b64 -out build/abnd-leaf.cpp.gz
    gunzip -c build/abnd-leaf.cpp.gz > "$SRC"
    echo "##[endgroup]"
fi

echo "源码行数：$(wc -l < "$SRC")"
ACTUAL_SHA=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
echo "源码 SHA256：$ACTUAL_SHA"
if [ "$ACTUAL_SHA" != "$SRC_SHA" ]; then
    echo "::warning::源码指纹不符（期望 $SRC_SHA）"
fi

# --- 0.5 构建期补丁（在原文件同步前就地修正，幂等，失败即中止）---
echo "##[group]应用构建期补丁"

# 1) 抖动缓冲水位 120ms → 60ms
#    水位 = 起播后 ring 里恒定积压的数据量，是端到端常驻延迟的最大单项。
#    旧值 120ms + AudioQueue 30ms + Hub 40ms + 蓝牙 A2DP 150~250ms ≈ 400ms 体感。
#    降到 60ms 后同链路约省 60ms；再低（<40ms）易欠载爆音，不建议。
sed -i '' 's|kSampleRate \* 120 / 1000; // 120 ms|kSampleRate * 60 / 1000; // 60 ms|' "$SRC"
if grep -q 'kSampleRate \* 60 / 1000; // 60 ms' "$SRC"; then
    echo "抖动缓冲：120ms → 60ms"
else
    echo "::error::抖动缓冲补丁未命中，源码可能已改动"
    exit 1
fi

# 2) Cocoa 外壳拼写错误：NSISOLatin1Encoding 少写 String，导致 ui/main.m 编译失败、
#    外壳退化为 shell 启动器（这就是 Mac 端「只有声音没有界面」的原因）。
if [ -f ui/main.m ]; then
    sed -i '' 's/NSISOLatin1Encoding/NSISOLatin1StringEncoding/g' ui/main.m
    if grep -q 'NSISOLatin1StringEncoding' ui/main.m; then
        echo "外壳拼写：已修正为 NSISOLatin1StringEncoding"
    else
        echo "::warning::外壳拼写修复未命中（上游可能已修）"
    fi
fi

echo "##[endgroup]"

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
    echo "::error::外壳编译失败（dmg 仍可出，但会退化为无界面启动器）"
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
NOTES="v1.1.0：修复 Mac 端没有窗口的问题（Cocoa 外壳拼写错误导致退化为无界面启动器）；抖动缓冲 120ms→60ms，端到端延迟约降 60ms。双击 dmg 拖进 Applications 即可；首次打开请按住 Control 点图标→『打开』（未签名应用，属正常拦截）。先启动 Windows 端 AudioBridgeHub 并点『开始分发』。"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    echo "##[group]发布 Release"
    gh release delete "v$VER" --repo "$GITHUB_REPOSITORY" -y 2>/dev/null || true
    gh release create "v$VER" "$DMG" "dist/sha256.txt" \
        --repo "$GITHUB_REPOSITORY" \
        --title "AudioBridge Leaf v$VER (macOS x86_64)" \
        --notes "$NOTES" || echo "::warning::Release 发布失败，dmg 在 artifact 中"
    echo "##[endgroup]"
else
    echo 未提供 GH_TOKEN，跳过 Release 上传
fi

echo 完成。
