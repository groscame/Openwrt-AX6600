#!/usr/bin/env bash
# 按需编译状态管理与 AX6600 自动升级安全回归测试。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ON_DEMAND="$REPO_ROOT/.github/workflows/On-Demand-Build.yml"
CORE="$REPO_ROOT/.github/workflows/WRT-CORE.yml"
QCA="$REPO_ROOT/.github/workflows/QCA-ALL.yml"
STATE_HELPER="$REPO_ROOT/.github/scripts/prepare-build-state.sh"
UPDATER="$REPO_ROOT/Scripts/ax6600-update.sh"

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_contains() {
    grep -F -- "$2" "$1" >/dev/null || fail "$1 缺少：$2"
}
assert_not_contains() {
    if grep -F -- "$2" "$1" >/dev/null; then
        fail "$1 不应包含：$2"
    fi
}
line_of() {
    grep -n -F -- "$2" "$1" | head -n1 | cut -d: -f1
}

for file in "$ON_DEMAND" "$CORE" "$QCA" "$STATE_HELPER" "$UPDATER"; do
    [ -f "$file" ] || fail "文件不存在：$file"
done
bash -n "$STATE_HELPER"
sh -n "$UPDATER"
pass "Shell 语法检查"

# 1. 自动编译只能有一个入口；保留 QCA-ALL 手动备用。
assert_contains "$QCA" 'workflow_dispatch:'
assert_not_contains "$QCA" 'schedule:'
assert_not_contains "$QCA" 'workflow_run:'
assert_contains "$ON_DEMAND" "- cron: '0 21 * * *'"
assert_not_contains "$ON_DEMAND" 'push:'
assert_not_contains "$ON_DEMAND" "- 'Config/**'"
assert_contains "$ON_DEMAND" 'cancel-in-progress: false'
pass "仅上游变化自动编译，本仓库改动走手动触发"

# 2. 只有真实编译成功才记录；TEST 不发布 Release。
assert_contains "$ON_DEMAND" "needs.build.result == 'success'"
assert_contains "$ON_DEMAND" 'inputs.TEST != true'
assert_not_contains "$ON_DEMAND" 'always()'
assert_not_contains "$ON_DEMAND" 'continue-on-error: true'
assert_contains "$ON_DEMAND" 'prepare-build-state.sh'
assert_contains "$ON_DEMAND" 'state/.github/scripts/prepare-build-state.sh'
assert_contains "$ON_DEMAND" 'RUNNER_TEMP/prepare-build-state.sh'
assert_not_contains "$ON_DEMAND" 'bash "$GITHUB_WORKSPACE/.github/scripts/prepare-build-state.sh"'
assert_contains "$ON_DEMAND" 'git push origin "$STATE_BRANCH"'
assert_contains "$ON_DEMAND" 'PLUGIN_REPOS'
assert_contains "$ON_DEMAND" 'plugin_fp'
assert_contains "$ON_DEMAND" 'vernesong/OpenClash'
assert_not_contains "$ON_DEMAND" 'openwrt-passwall2'
assert_not_contains "$ON_DEMAND" 'openwrt-passwall-packages'
assert_contains "$ON_DEMAND" '"plugin_fp":'
assert_contains "$ON_DEMAND" '上游与插件源均未变化'
assert_contains "$CORE" 'WRT_TEST:'
assert_contains "$CORE" 'type: boolean'
assert_contains "$CORE" '- name: Upload Test Config'
RELEASE_BLOCK=$(grep -A3 -F -- '- name: Release Firmware' "$CORE")
printf '%s\n' "$RELEASE_BLOCK" | grep -F -- "if: env.WRT_TEST != 'true'" >/dev/null \
    || fail "TEST 模式仍可能发布 Release"
pass "编译状态记账与 TEST 发布隔离"

# 3. 在临时 Git 仓库中真实演练状态分支首次创建和再次读取。
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ax6600-on-demand.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid

git init --bare -q "$TMP/remote.git"
git init -q -b main "$TMP/seed"
printf 'seed\n' > "$TMP/seed/README.md"
git -C "$TMP/seed" add README.md
git -C "$TMP/seed" commit -q -m init
git -C "$TMP/seed" remote add origin "$TMP/remote.git"
git -C "$TMP/seed" push -q -u origin main

git clone -q "$TMP/remote.git" "$TMP/state-first"
(
    cd "$TMP/state-first"
    bash "$STATE_HELPER" build-state
    [ "$(git branch --show-current)" = build-state ]
    [ -z "$(git ls-files)" ] || { echo '孤儿分支仍跟踪主分支文件' >&2; exit 1; }
    printf '{"source_sha":"abc123"}\n' > last-build.json
    git add last-build.json
    git commit -q -m 'record state'
    git push -q origin build-state
)

git clone -q "$TMP/remote.git" "$TMP/state-second"
(
    cd "$TMP/state-second"
    bash "$STATE_HELPER" build-state
    [ "$(git branch --show-current)" = build-state ]
    grep -F 'abc123' last-build.json >/dev/null
)
if (cd "$TMP/state-second" && bash "$STATE_HELPER" 'bad..branch') 2>/dev/null; then
    fail "状态助手接受了非法分支名"
fi
pass "build-state 首次初始化、推送、再次读取及分支名校验"

# 4. 更新器必须具备全部安全闸门，并保持执行顺序。
for marker in \
    'PARTNAME=0:BOOTCONFIG$' \
    'BOARD_REAL' \
    'MIN_TARGET_MB' \
    'sha256sum' \
    'sysupgrade -T' \
    'BACKUP_DIR_USED' \
    'BACKUP_KEEP' \
    'WINDOW_START' \
    'MIN_UPTIME' \
    'sysupgrade -c' \
    'DRY=1，仅演练，未写入 flash'
do
    assert_contains "$UPDATER" "$marker"
done
assert_contains "$UPDATER" '跳过无本机 sysupgrade 固件的 Release'
assert_contains "$UPDATER" '不再回退到通用文件名'
assert_contains "$UPDATER" '备份目录不能位于下载目录内'
assert_contains "$UPDATER" 'rm -f "$WORK/sha256sums.txt"'
assert_contains "$UPDATER" 'API digest'
assert_contains "$UPDATER" '下载目录不能位于备份目录内'

WINDOW_CALL_LINE=$(grep -n 'MODE" = "apply" ] && check_window' "$UPDATER" | cut -d: -f1)
DOWNLOAD_LINE=$(grep -n '^download_firmware$' "$UPDATER" | cut -d: -f1)
SAFETY_LINE=$(grep -n '^safety_gates$' "$UPDATER" | cut -d: -f1)
BACKUP_LINE=$(grep -n '^do_backup$' "$UPDATER" | cut -d: -f1)
APPLY_LINE=$(line_of "$UPDATER" 'exec $CMD "$WORK/$BIN"')
[ -n "$DOWNLOAD_LINE" ] && [ -n "$SAFETY_LINE" ] && [ -n "$BACKUP_LINE" ] && [ -n "$APPLY_LINE" ] \
    || fail "无法识别主流程"
[ -n "$WINDOW_CALL_LINE" ] || fail "缺少下载前的时间窗检查调用"
[ "$WINDOW_CALL_LINE" -lt "$DOWNLOAD_LINE" ] \
    || fail "时间窗检查必须在下载之前，避免白天误触白下载"
[ "$DOWNLOAD_LINE" -lt "$SAFETY_LINE" ] \
    && [ "$SAFETY_LINE" -lt "$BACKUP_LINE" ] \
    && [ "$BACKUP_LINE" -lt "$APPLY_LINE" ] \
    || fail "主流程顺序必须保持时间窗→下载→安全闸门→备份→刷机"
pass "更新器安全断言与主流程顺序"

# 5. 危险配置必须在 clean 前被拒绝，且不得删除已有文件。
mkdir -p "$TMP/update/work" "$TMP/update/fakebin"
printf 'keep\n' > "$TMP/update/work/keep.txt"
for cmd in curl sha256sum sysupgrade hexdump awk grep sed df tar; do
    printf '#!/bin/sh\nexit 0\n' > "$TMP/update/fakebin/$cmd"
    chmod +x "$TMP/update/fakebin/$cmd"
done
set +e
PATH="$TMP/update/fakebin:/usr/bin:/bin" \
WORK="$TMP/update/work" BACKDIR="$TMP/update/work/backups" \
    sh "$UPDATER" clean >"$TMP/update/rejected.log" 2>&1
RC=$?
set -e
[ "$RC" -eq 6 ] || fail "嵌套备份目录未被拒绝（退出码 $RC）"
[ -f "$TMP/update/work/keep.txt" ] || fail "拒绝配置后仍删除了下载目录"

set +e
PATH="$TMP/update/fakebin:/usr/bin:/bin" \
WORK="$TMP/update/work" BACKDIR="$TMP/update/backups" BACKUP_KEEP=0 \
    sh "$UPDATER" clean >"$TMP/update/zero-keep.log" 2>&1
RC=$?
set -e
[ "$RC" -eq 6 ] || fail "BACKUP_KEEP=0 未被拒绝（退出码 $RC）"
[ -f "$TMP/update/work/keep.txt" ] || fail "BACKUP_KEEP=0 后仍删除了下载目录"
pass "危险清理与零备份配置在写入前阻断"

printf '全部按需编译与自动升级回归测试通过。\n'
