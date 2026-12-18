#!/usr/bin/env bash
# 在一个已 checkout 的独立工作区中准备孤儿 build-state 分支。
# 用法：prepare-build-state.sh <状态分支名>
set -euo pipefail

STATE_BRANCH="${1:?缺少状态分支名}"

case "$STATE_BRANCH" in
  ''|*[!A-Za-z0-9._/-]*|*..*|/*|*/|*//*)
    echo "非法状态分支名: $STATE_BRANCH" >&2
    exit 2
    ;;
esac

git rev-parse --is-inside-work-tree >/dev/null

if git ls-remote --exit-code --heads origin "refs/heads/$STATE_BRANCH" >/dev/null 2>&1; then
  git fetch --depth=1 origin "$STATE_BRANCH"
  git checkout -B "$STATE_BRANCH" FETCH_HEAD
else
  # 首次运行：从当前 checkout 建孤儿分支并清空主分支内容。
  git checkout --orphan "$STATE_BRANCH"
  # 工作区可能本就为空（例如远程 HEAD 指向不存在的分支），此时没有可删的文件。
  git rm -rf . >/dev/null 2>&1 || true
  git rm -rf --cached . >/dev/null 2>&1 || true
fi
