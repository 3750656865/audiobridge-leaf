#!/bin/sh
# ============================================================
#  macOS 构建脚本（GitHub Actions macos-15-intel runner，交叉编译 x86_64）
#  产物：build/AudioBridgeLeaf.app + dist/*.dmg，并发布到 Release
#  依赖：Xcode CLT 自带 clang / clang++ / hdiutil / codesign / plutil / openssl / patch
# ============================================================
set -eu

APP="build/AudioBridgeLeaf.app"
VER="1.4.0"
SRC="src/abnd-leaf.cpp"
ARCH="x86_64"
MINTARGET="12.0"
# 内核源码最终预期指纹（1.3.0 → 1.4.0 全部补丁应用后）
SRC_SHA="8887E68BCA7660EEE1BF400E3210298F20B0837EDC8707AEF583C1D2086B80CC"
# 外壳源码预期指纹（ui/main.m 补丁应用后）
UI_SHA="98040BCFD365DE69ACEF74C7AD392F388B14EC53FE59F042ACA3E51B468012DE"

rm -rf build dist
mkdir -p build dist src "$APP/Contents/MacOS" "$APP/Contents/Resources"

# --- 0. 内核源码：优先用 src/ 明文，没有就从 ci/ 压缩包还原 ---
# 注意：ci/abnd-leaf.cpp.gz.b64 是单行长文本，LibreSSL 的 base64 需 -A（忽略换行），
#      失败则退到 python3 解码，兼容性兜底跑三次。
if [ ! -f "$SRC" ]; then
    echo "##[group]还原内核源码"
    B64="ci/abnd-leaf.cpp.gz.b64"
    OUT="build/abnd-leaf.cpp.gz"
    echo "b64 字节数：$(wc -c < "$B64")"
    B64="$B64" OUT="$OUT" sh -c '
        if openssl base64 -d -A -in "$B64" -out "$OUT" 2>>build/restore.log && [ -s "$OUT" ]; then
            echo "解码方式：openssl -A"; exit 0
        fi
        if openssl base64 -d -in "$B64" -out "$OUT" 2>>build/restore.log && [ -s "$OUT" ]; then
            echo "解码方式：openssl"; exit 0
        fi
        if python3 -c "import base64,pathlib,sys; p=pathlib.Path(sys.argv[1]); pathlib.Path(sys.argv[2]).write_bytes(base64.b64decode(\"\".join(p.read_text().split())))" "$B64" "$OUT" 2>>build/restore.log && [ -s "$OUT" ]; then
            echo "解码方式：python3"; exit 0
        fi
        echo "三种解码全部失败"; exit 1
    ' || { echo "::error::base64 解码失败"; cat build/restore.log || true; exit 1; }
    echo "gzip 字节数：$(wc -c < "$OUT")"
    gunzip -c "$OUT" > "$SRC"
    echo "##[endgroup]"
fi

# --- 0b. 增量补丁链：ci/leaf-*.patch 按文件名（即版本号）升序依次应用 ---
# 压缩包里是早期基线源码，每个版本的改动各自一个补丁，必须按顺序全部打上；
# 已经打过的补丁 --forward 会自动跳过；循环内忽略单步退出码，最终靠 SRC_SHA 定生死。
for PF in ci/leaf-*.patch; do
    [ -f "$PF" ] || continue
    CUR=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
    if [ "$CUR" = "$SRC_SHA" ]; then break; fi
    LOG="build/patch-$(basename "$PF" .patch).log"
    echo "##[group]应用补丁 $PF（当前 SHA $CUR）"
    patch -p1 --batch --forward -i "$PF" > "$LOG" 2>&1 || true
    cat "$LOG" || true
    echo "##[endgroup]"
done
# 补丁器在 Windows 上可能留下 CRLF，统一归一到 LF 后计算指纹
if tr -d '\r' < "$SRC" > "build/src.lf" && [ -s "build/src.lf" ]; then cp "build/src.lf" "$SRC"; fi

echo "源码行数：$(wc -l < "$SRC")"
ACTUAL_SHA=$(shasum -a 256 "$SRC" | awk '{print toupper($1)}')
echo "源码 SHA256：$ACTUAL_SHA"
if [ "$ACTUAL_SHA" != "$SRC_SHA" ]; then
    echo "::error::源码指纹不符（期望 $SRC_SHA，实际 $ACTUAL_SHA）"
    exit 1
fi

# --- 0c. 外壳源码补丁：ui/main.m 指纹不符则按 ci/ui-$VER.patch 升级 ---
CUR_UI=$(shasum -a 256 ui/main.m | awk '{print toupper($1)}')
if [ "$CUR_UI" != "$UI_SHA" ] && [ -f "ci/ui-$VER.patch" ]; then
    echo "##[group]应用补丁 ci/ui-$VER.patch"
    echo "打补丁前 ui/main.m SHA256：$CUR_UI"
    patch -p1 --batch --forward -i "ci/ui-$VER.patch" > build/patch-ui.log 2>&1 || true
    cat build/patch-ui.log || true
    echo "##[endgroup]"
else
    echo "无需打外壳补丁（已是新版或补丁不存在）"
fi

UI_NOW=$(shasum -a 256 ui/main.m | awk '{print toupper($1)}')
echo "外壳源码 SHA256：$UI_NOW"
if [ "$UI_NOW" != "$UI_SHA" ]; then
    echo "::error::外壳源码指纹不符（期望 $UI_SHA，实际 $UI_NOW）"
    exit 1
fi

cp ui/Info.plist "$APP/Contents/Info.plist"

# --- 1. 音频内核：C++17，零第三方依赖（失败即中止）---
echo "##[group]编译音频内核"
if ! clang++ -std=c++17 -O2 -Wno-unused-parameter \
        -arch "$ARCH" -mmacosx-version-min="$MINTARGET" \
        -o "$APP/Contents/MacOS/abnd-leaf" \
        "$SRC" \
        -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lpthread \
        > build/leaf-build.log 2>&1; then
    echo "::error::内核编译失败"
    cat build/leaf-build.log
    exit 1
fi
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
if [ -f "docs/使用说明.txt" ]; then cp "docs/使用说明.txt" "dist/stage/使用说明.txt"; fi

DMG="dist/AudioBridgeLeaf-$VER-macos-x86_64.dmg"
hdiutil create -volname "AudioBridge Leaf" \
    -srcfolder dist/stage -ov -format UDZO "$DMG"
shasum -a 256 "$DMG" | tee dist/sha256.txt
ls -la dist

# --- 5. 发布 Release ---
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    echo "##[group]发布 Release"
    NOTES="v1.4.0 变更：① Mac 端打开即等待连接（--auto 不再因首轮找不到主机退出，持续广播发现；主机后开/重启也能自动连上，断联后每 10 秒重新发现）；② 延迟语义改为「主机音频延迟」：Hub 下发的延迟直接推迟主机音频的播放时刻，Mac 端只按水位吸收，不再叠加到播放缓冲上；③ 自动校准改为开关：打开后 Hub 每 3 秒实时采样补偿，关闭后归零，重复下发同值不会打断播放。双击 dmg，把 AudioBridge Leaf 拖进 Applications。首次打开请按住 Control 点图标→『打开』（未签名应用，属正常拦截）。先启动 Windows 端 AudioBridgeHub 并点『开始分发』。详细步骤见 dmg 内的『使用说明.txt』。"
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
