#!/bin/sh
# ============================================================
#  macOS 构建脚本（GitHub Actions macos-15-intel runner）
#  产物：build/AudioBridgeLeaf.app + dist/*.dmg，并发布到 Release
#  依赖：Xcode CLT 自带 clang / clang++ / hdiutil / codesign / plutil / openssl / patch
#  注意：所有紧跟中文标点的变量一律用 ${VAR} 包裹，否则 UTF-8 locale 下
#        bash 会把中文字节当变量名字符（$VAR，→ 变量名 VAR，）直接报错。
# ============================================================
set -e

APP="build/AudioBridgeLeaf.app"
VER="1.5.3"
SRC="src/abnd-leaf.cpp"
ARCH="x86_64"
MINTARGET="12.0"
# 内核源码最终预期指纹（v1.5.3 内核，LF 行尾）
SRC_SHA="165370DF494482AE8281931B835CFC827567E4C1F452D9923948DAB3CC12DC3B"
# 外壳源码预期指纹（= 当前 ui/main.m 实际内容，ci/ui-*.patch 已全部并入，构建时无需再打补丁）
# 以后若改动 ui/main.m，必须同步更新此值，否则外壳指纹校验会失败。
UI_SHA="F4C1F04EA3D16D3CEB8DAFBDBE88794DF21A1017B54590E7AF3F44F61007DF51"

rm -rf build dist
mkdir -p build dist src "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 全量跟踪日志：stderr + set -x 全部落 build/abnd-full.log，失败时由 ci/report.sh 回传
FULLLOG="build/abnd-full.log"
set -x
exec 2>>"$FULLLOG"

echo "=== 环境探测 ==="
uname -a || true
command -v patch || echo "patch 缺失"
patch --version 2>&1 | head -2 || true
command -v shasum || echo "shasum 缺失"
command -v openssl || echo "openssl 缺失"
ls -l ci || true

# --- 0. 内核源码：优先分片合并 src/parts/part_*.txt，其次 src/ 明文，最后 ci/ 压缩包还原 ---
# 分片是因为早期 GitHub MCP 单次写文件有体积上限，大文件只能切开传。
# 拼装顺序严格按 part_01 → part_NN，否则源码顺序错乱、指纹必挂。
if [ ! -f "$SRC" ] && [ -d src/parts ]; then
    echo "=== 合并内核源码分片 ==="
    : > "$SRC"
    for PF in $(ls src/parts/part_*.txt 2>/dev/null | sort); do
        echo "拼入 ${PF}（$(wc -c < "$PF") 字节）"
        cat "$PF" >> "$SRC"
    done
    echo "合并后字节数：$(wc -c < "$SRC")"
fi

# 注意：ci/abnd-leaf.cpp.gz.b64 是单行长文本，LibreSSL 的 base64 需 -A（忽略换行），
#      失败则退到 python3 解码，兼容性兜底跑三次。
if [ ! -f "$SRC" ]; then
    echo "=== 还原内核源码 ==="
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
    echo "还原后行数：$(wc -l < "$SRC")"
fi

# 指纹工具：shasum 优先，缺了退到 openssl（两者 macOS 均自带）
sha_of() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print toupper($1)}'
    else
        openssl dgst -sha256 -r "$1" | awk '{print toupper($1)}'
    fi
}

# --- 0b. 增量补丁链：ci/leaf-*.patch 按文件名（即版本号）升序依次应用 ---
# 压缩包里是早期基线源码，每个版本的改动各自一个补丁，必须按顺序全部打上。
echo "=== 补丁链开始 ==="
for PF in ci/leaf-*.patch; do
    if [ ! -f "$PF" ]; then echo "跳过不存在的 ${PF}"; continue; fi
    CUR=$(sha_of "$SRC")
    echo "当前补丁 ${PF} 源码 SHA=${CUR}"
    if [ "$CUR" = "$SRC_SHA" ]; then echo "源码已是目标版本，停止打补丁"; break; fi
    LOG="build/patch-$(basename "$PF" .patch).log"
    echo "应用补丁 ${PF} 输出到 ${LOG}"
    patch -p1 --batch --forward -i "$PF" > "$LOG" 2>&1 || echo "patch 非零退出，继续靠指纹判定"
    cat "$LOG" || true
done
echo "=== 补丁链结束 归一化行尾 ==="
if tr -d '\r' < "$SRC" > build/src.lf; then if [ -s build/src.lf ]; then cp build/src.lf "$SRC"; fi; fi

echo "源码行数：$(wc -l < "$SRC")"
ACTUAL_SHA=$(sha_of "$SRC")
echo "源码 SHA256=${ACTUAL_SHA}"
if [ "$ACTUAL_SHA" != "$SRC_SHA" ]; then
    echo "::error::源码指纹不符 expected=${SRC_SHA} actual=${ACTUAL_SHA}"
    exit 1
fi

# --- 0c. 外壳源码补丁：ui/main.m 指纹不符则按 ui-*.patch 升级 ---
# 注意：UI 补丁名跟随「引入该 UI 改动的版本」，与打包版本 VER 解耦。
#       优先 ui-$VER.patch，没有就退到 ci/ui-1.4.0.patch（当前最新 UI 补丁）。
#       ui/main.m 的现有内容已包含 ui-1.4.0.patch 的全部改动，故 UI_SHA 直接取现值。
echo "=== 外壳补丁 ==="
CUR_UI=$(sha_of ui/main.m)
echo "ui/main.m SHA256=${CUR_UI}"
UI_PATCH=""
if [ "$CUR_UI" != "$UI_SHA" ]; then
    if [ -f "ci/ui-$VER.patch" ]; then
        UI_PATCH="ci/ui-$VER.patch"
    elif [ -f "ci/ui-1.4.0.patch" ]; then
        UI_PATCH="ci/ui-1.4.0.patch"
    else
        for PF in ci/ui-*.patch; do if [ -f "$PF" ]; then UI_PATCH="$PF"; fi; done
    fi
fi
if [ -n "$UI_PATCH" ]; then
    echo "应用补丁 ${UI_PATCH}"
    patch -p1 --batch --forward -i "$UI_PATCH" > build/patch-ui.log 2>&1 || echo "ui patch 非零退出，继续"
    cat build/patch-ui.log || true
else
    echo "无需外壳补丁"
fi

UI_NOW=$(sha_of ui/main.m)
echo "打补丁后 ui/main.m SHA256=${UI_NOW}"
if [ "$UI_NOW" != "$UI_SHA" ]; then
    echo "::error::外壳源码指纹不符 expected=${UI_SHA} actual=${UI_NOW}（若 ui/main.m 是刚改的，更新脚本顶部 UI_SHA）"
    exit 1
fi

cp ui/Info.plist "$APP/Contents/Info.plist"

# --- 1. 音频内核：C++17，零第三方依赖（失败即中止）---
echo "=== 编译音频内核 ==="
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

# --- 2. Cocoa 外壳（失败则退化为脚本启动器，保证 dmg 仍可用）---
echo "=== 编译 Cocoa 外壳 ==="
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

chmod +x "$APP/Contents/MacOS/"*
plutil -lint "$APP/Contents/Info.plist"

# --- 3. 临时签名（无开发者证书，仅消除部分强校验）---
codesign --force --deep --sign - "$APP" || echo "::warning::codesign 失败，继续"
file "$APP/Contents/MacOS/"*

# --- 4. 打包 dmg ---
echo "=== 打包 dmg ==="
mkdir -p dist/stage
cp -R "$APP" dist/stage/
ln -s /Applications "dist/stage/Applications"
if [ -f "docs/使用说明.txt" ]; then cp "docs/使用说明.txt" "dist/stage/使用说明.txt"; fi

DMG="dist/AudioBridgeLeaf-$VER-macos-x86_64.dmg"
hdiutil create -volname "AudioBridge Leaf" \
    -srcfolder dist/stage -ov -format UDZO "$DMG"
shasum -a 256 "$DMG" | tee dist/sha256.txt
# dist/stage 里有指向 /Applications 的绝对符号链接，upload-artifact 递归打包会踩到它；
# dmg 已生成，stage 不必留在 dist 中，清掉只留成品（dmg + sha256.txt）。
rm -rf dist/stage
ls -la dist

# --- 5. 发布 Release ---
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    echo "=== 发布 Release ==="
    NOTES="v1.5.3 内核升级（不丢包 + 消除噪音）：① 接收侧改为「重排窗口 + NACK 点名补包」，补回来的包按 seq 落位而不是贴在队尾，彻底消除补包导致的前后错位；② 缺口超时（重传也救不回来）才跳过，这是链路上唯一还剩 4ms 空洞的地方；③ 消费侧用 ppm 级变速重采样消化 48k 晶振漂移，取代老实现「超容差就成批丢样本」的做法（那正是一段段戳戳噪音的根源）；④ 硬裁仅保留真积压保护（目标 + 200ms）并加 2ms 淡入，断联/重连时清空重排窗口与 ring，避免旧 seq 让新链路被判重复包而全丢。双击 dmg，把 AudioBridge Leaf 拖进 Applications。首次打开请按住 Control 点图标→『打开』（未签名应用，属正常拦截）。详细步骤见 dmg 内的『使用说明.txt』。"
    gh release delete "v$VER" --repo "$GITHUB_REPOSITORY" -y 2>/dev/null || true
    gh release create "v$VER" "$DMG" "dist/sha256.txt" \
        --repo "$GITHUB_REPOSITORY" \
        --title "AudioBridge Leaf v$VER (macOS x86_64)" \
        --notes "$NOTES" || echo "::warning::Release 发布失败，dmg 在 artifact 中"
else
    echo "未提供 GH_TOKEN，跳过 Release 上传"
fi

echo "完成。"
