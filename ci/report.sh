#!/bin/sh
# ============================================================
#  构建失败时将关键日志回传到 Issue（便于无 token 环境下排障）
#  workflow 中仅在 failure() 时调用，任何异常都不应影响主流程
# ============================================================
set -u

REPO="${GITHUB_REPOSITORY:-}"
if [ -z "$REPO" ] || [ -z "${GH_TOKEN:-}" ]; then
    echo "缺少 GITHUB_REPOSITORY / GH_TOKEN，跳过日志回传"
    exit 0
fi

BODY=$(mktemp -t abnd-diag)
{
    echo "### CI 构建失败诊断"
    echo
    echo "- commit: ${GITHUB_SHA:-unknown}"
    echo "- run: ${GITHUB_RUN_ID:-unknown}"
    echo "- time: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo
    echo "#### 工作区概况"
    echo '```'
    ls -la 2>/dev/null || true
    echo '--- build/ ---'
    ls -la build 2>/dev/null || echo '(无 build 目录)'
    echo '--- ci/ ---'
    ls -la ci 2>/dev/null || echo '(无 ci 目录)'
    echo '```'
    echo "#### build/abnd-full.log（完整跟踪，末尾 12000 字节）"
    echo '```'
    if [ -f build/abnd-full.log ]; then tail -c 12000 build/abnd-full.log; else echo '(无此文件)'; fi
    echo
    echo '```'
    for f in build/restore.log build/patch-*.log build/leaf-build.log build/ui-err.log; do
        echo "#### $f"
        echo '```'
        if [ -f "$f" ]; then head -c 20000 "$f"; else echo '(无此文件)'; fi
        echo
        echo '```'
    done
    echo "#### src/abnd-leaf.cpp 摘要"
    echo '```'
    if [ -f src/abnd-leaf.cpp ]; then
        wc -c src/abnd-leaf.cpp
        shasum -a 256 src/abnd-leaf.cpp
        sed -n '1,5p' src/abnd-leaf.cpp
    else
        echo '(无 src/abnd-leaf.cpp)'
    fi
    echo '```'
} > "$BODY"

SHORT=$(printf '%s' "${GITHUB_SHA:-unknown}" | cut -c1-7)
gh issue create --repo "$REPO" \
    --title "[CI 诊断] 构建失败 $SHORT" \
    --body-file "$BODY" \
    || echo "创建 issue 失败（不影响主流程）"

exit 0
