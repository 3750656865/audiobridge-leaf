#!/bin/sh
# ============================================================
#  构建日志回传：在 GitHub Actions 上把失败日志写成 issue，
#  方便在开发者本地（无 Actions 控制台权限时）读取编译错误。
#  用法：GH_TOKEN=... bash ci/report.sh build.log
# ============================================================
set -u

LOG="${1:-build.log}"

if [ ! -f "$LOG" ]; then
    echo "无日志文件，跳过上报"
    exit 0
fi

# 构建成功（build.sh 末尾会打印“完成。”）就不上报，避免噪声
if grep -q "完成。" "$LOG"; then
    echo "构建成功，无需上报"
    exit 0
fi

if [ -z "${GH_TOKEN:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
    echo "缺少 GH_TOKEN / GITHUB_REPOSITORY，跳过上报"
    exit 0
fi

# GitHub issue body 上限 65536，留余量只取尾部 50000 字符
# 编译错误通常在尾部，前面是无关的进度输出
tail -c 50000 "$LOG" > /tmp/fail-log.txt

echo "--- 失败日志尾部 ---"
tail -n 40 /tmp/fail-log.txt

echo "" > /tmp/issue.json
jq -Rs \
    --arg t "CI build failed #${GITHUB_RUN_NUMBER:-0}" \
    --arg r "${GITHUB_RUN_ID:-0}" \
    '{title: $t, body: ("运行 ID: " + $r + "\n\n```\n" + . + "\n```")}' \
    /tmp/fail-log.txt > /tmp/issue.json

curl -sS -X POST \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -d @/tmp/issue.json \
    "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues" \
    | head -c 400

echo ""
echo "已上报失败日志"
exit 0
