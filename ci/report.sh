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
    echo "#### 内核编译日志 build/leaf-build.log"
    echo '```'
    if [ -f build/leaf-build.log ]; then head -c 20000 build/leaf-build.log; else echo '(无此文件)'; fi
    echo
    echo '```'
    echo "#### 外壳编译日志 build/ui-err.log"
    echo '```'
    if [ -f build/ui-err.log ]; then head -c 20000 build/ui-err.log; else echo '(无此文件)'; fi
    echo
    echo '```'
} > "$BODY"

SHORT=$(printf '%s' "${GITHUB_SHA:-unknown}" | cut -c1-7)
gh issue create --repo "$REPO" \
    --title "[CI 诊断] 构建失败 $SHORT" \
    --body-file "$BODY" \
    || echo "创建 issue 失败（不影响主流程）"

exit 0
