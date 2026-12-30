#!/usr/bin/env bash
# =============================================================================
# 把本仓库一键推送到你的 GitHub 仓库
#
# 用法：
#   ./push-to-github.sh <owner/repo>            # 例如 octocat/f7005mv3-daily
#   ./push-to-github.sh <完整仓库URL>            # https 或 ssh 均可
#   ./push-to-github.sh <owner/repo> --ssh443   # github.com 直连不通时走 443 端口 SSH
#
# 认证方式（任选其一，token 不会写入任何文件或 shell 历史）：
#   1) 环境变量：  GH_TOKEN=ghp_xxx ./push-to-github.sh owner/repo
#   2) 交互输入：  直接运行，脚本会提示输入（不回显）
#   3) SSH 密钥：  加 --ssh 或 --ssh443 参数，使用本机已配置的 SSH key
#
# 网络不通时可叠加：
#   HTTPS_PROXY=http://127.0.0.1:7890 ./push-to-github.sh owner/repo
#   ./push-to-github.sh owner/repo --ssh443      # 走 ssh.github.com:443
# =============================================================================
set -euo pipefail

usage() { sed -n '2,20p' "$0"; exit "${1:-0}"; }
[ $# -ge 1 ] || usage 1
case "$1" in -h|--help) usage 0 ;; esac

TARGET="$1"; shift
MODE="https"
for a in "$@"; do
  case "$a" in
    --ssh)    MODE="ssh" ;;
    --ssh443) MODE="ssh443" ;;
    -h|--help) usage 0 ;;
    *) echo "未知参数: $a" >&2; usage 1 ;;
  esac
done

cd "$(dirname "$0")"
command -v git >/dev/null || { echo "缺少 git" >&2; exit 1; }
git rev-parse --git-dir >/dev/null 2>&1 || { echo "当前目录不是 git 仓库" >&2; exit 1; }

# 规范化 owner/repo
case "$TARGET" in
  https://github.com/*|git@github.com:*|ssh://git@github.com/*) URL="$TARGET" ;;
  */*) URL="$TARGET" ;;
  *) echo "目标应为 owner/repo 或完整 URL" >&2; exit 1 ;;
esac
OWNER_REPO="${URL#https://github.com/}"; OWNER_REPO="${OWNER_REPO#git@github.com:}"
OWNER_REPO="${OWNER_REPO#ssh://git@github.com/}"; OWNER_REPO="${OWNER_REPO%.git}"

case "$MODE" in
  ssh)    REMOTE="git@github.com:${OWNER_REPO}.git" ;;
  ssh443) REMOTE="ssh://git@ssh.github.com:443/${OWNER_REPO}.git" ;;
  https)
    TOKEN="${GH_TOKEN:-}"
    if [ -z "$TOKEN" ]; then
      printf 'GitHub Personal Access Token（输入不回显，需含 repo 权限）: '
      IFS= read -rs TOKEN; echo
    fi
    [ -n "$TOKEN" ] || { echo "未提供 token" >&2; exit 1; }
    # token 只出现在本次 push 的 URL 参数里，不写入 .git/config
    REMOTE="https://x-access-token:${TOKEN}@github.com/${OWNER_REPO}.git"
    ;;
esac

BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || echo main)"
echo "目标仓库: $OWNER_REPO"
echo "认证方式: $MODE"
echo "分支:     $BRANCH"
git -c credential.helper= push "$REMOTE" "HEAD:refs/heads/$BRANCH" --force-with-lease 2>&1 | sed "s/${TOKEN:-__NONE__}/***/g"

echo
echo "推送完成。接下来："
echo "  1) 打开 https://github.com/${OWNER_REPO}/actions 确认 Actions 已启用"
echo "  2) 首次可手动 Run workflow（可勾选 force）验证整条链路"
echo "  3) 之后每天 UTC 21:30 自动运行，上游有更新才发布新 release"
