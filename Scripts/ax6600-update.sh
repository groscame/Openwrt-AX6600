#!/bin/sh
# =============================================================================
# AX6600 (JDCloud RE-CS-02) 固件自动更新器  —  v3
# 上游：groscame/Openwrt-AX6600 GitHub Actions 云编译 Release
# 适用：ImmortalWRT SNAPSHOT / qualcommax-ipq60xx / apk 包管理
#
# 安装：
#   /etc/ax6600-update.sh         主脚本（本文件）
#   /etc/ax6600-update.conf       可选配置（shell 语法覆盖默认值）
#   ln -sf /etc/ax6600-update.sh /usr/bin/ax6600-update
#
# 用法：
#   ax6600-update check     仅检查（默认）        exit 0=最新 10=有新版
#   ax6600-update fetch     下载+校验+预检（不刷）
#   ax6600-update backup    仅备份当前固件与配置
#   ax6600-update apply     完整流程：备份→下载→校验→刷机
#   ax6600-update clean     清理已下载固件（保留备份）
#   ax6600-update pause [N] 暂停自动升级 N 小时（默认 24），用于长时间跑任务
#   ax6600-update resume    立即取消暂停
#
# 退出码：0=成功/已最新  2=网络失败  3=资产或空间不足
#         4=下载或校验失败  5=机型/分区预检失败  6=安全闸门拦截
#         7=备份失败（禁止继续刷机）  8=刷机执行失败
# =============================================================================

set -u

# ----------------------------- 默认配置 --------------------------------------
# 注意：以下变量均在“未定义”时才赋默认值，便于 .conf 与命令行环境变量覆盖。
: "${REPO:=groscame/Openwrt-AX6600}"
: "${PROFILE:=PLUS}"                 # 该 fork 只构建 PLUS
: "${BOARD:=jdcloud,re-cs-02}"       # 本机 /tmp/sysinfo/board_name，格式是 "厂商,型号"（逗号）
: "${BOARD_FILE:=jdcloud_re-cs-02}"  # Release 产物文件名里的机型（下划线），与 BOARD 不同！
: "${KEEP_CONFIG:=1}"                # 1=sysupgrade -c 保留 /etc 配置
: "${FORCE:=0}"                      # 1=版本相同也刷
: "${MIN_UPTIME:=900}"               # 开机不足 15 分钟不刷（防重启风暴）
: "${MIN_FREE_MB:=200}"              # 下载目录剩余空间下限
: "${BACKUP_KEEP:=3}"                # 保留最近 N 份固件备份
: "${WINDOW_START:=2}"               # 自动刷机时间窗起始小时（本地时间）
: "${WINDOW_END:=3}"                 # 自动刷机时间窗结束小时（不含）
: "${DRY:=0}"                        # 1=只演练不写 flash
: "${WORK:=/root/ax6600-update}"     # 下载目录（overlay，非 /tmp 内存盘）
: "${BACKDIR:=/mnt/storage/ax6600-backup}"   # 备份目录（eMMC 大分区）
: "${MIN_TARGET_MB:=200}"           # 目标槽最小尺寸（本机 rootfs=1024MB，安全）
: "${PAUSE_FILE:=/etc/ax6600-update.pause}"  # 暂停标记（放在 /etc，随配置保留）
# GitHub 直连失败时的回退镜像（按顺序尝试）。没有 OpenClash/代理时也能提高成功率。
: "${MIRRORS:=https://ghfast.top/ https://gh-proxy.com/}"

CONF=/etc/ax6600-update.conf
[ -f "$CONF" ] && . "$CONF"

REPO_LOWER=$(echo "$REPO" | tr 'A-Z' 'a-z')  # 保留：供外部调试/将来扩展使用
: "$REPO_LOWER"
MODE="${1:-check}"
UA="Mozilla/5.0 (X11; Linux aarch64) ax6600-update/3.0"

# ----------------------------- 日志与工具 ------------------------------------
log() { echo "[$(date '+%F %T')] $*"; logger -t ax6600-update "$*" 2>/dev/null || true; }
die() { _rc="${2:-1}"; log "ERROR: $1"; exit "$_rc"; }
warn() { log "WARN: $*"; }

need() {
	command -v "$1" >/dev/null 2>&1 || die "缺少必要命令：$1" 3
}

for c in curl sha256sum sysupgrade hexdump awk grep sed df tar; do need "$c"; done

# 配置必须显式且合理；尤其防止 clean/备份保留逻辑作用于危险目录。
for _name in MIN_UPTIME MIN_FREE_MB BACKUP_KEEP WINDOW_START WINDOW_END MIN_TARGET_MB; do
	eval "_value=\${$_name}"
	case "$_value" in
		''|*[!0-9]*) die "$_name 必须是非负整数，当前为 '$_value'" 6 ;;
	esac
done
[ "$BACKUP_KEEP" -ge 1 ] || die "BACKUP_KEEP 至少为 1，否则刷机后没有备份" 6
[ "$WINDOW_START" -lt 24 ] && [ "$WINDOW_END" -le 24 ] \
	|| die "刷机时间窗必须位于 0-24 小时内" 6
[ "$WINDOW_START" -lt "$WINDOW_END" ] \
	|| die "当前不支持跨日时间窗，要求 WINDOW_START < WINDOW_END" 6

for _dir in "$WORK" "$BACKDIR"; do
	case "$_dir" in
		''|/|/root|/etc|/mnt|/mnt/storage|/tmp|/usr|/bin|/sbin|/lib|/libexec|/overlay|*/../*|*/..)
			die "拒绝使用非专用或危险目录：$_dir" 6 ;;
		esac
done
case "$BACKDIR/" in
	"$WORK/"*) die "备份目录不能位于下载目录内" 6 ;;
esac
case "$WORK/" in
	"$BACKDIR/"*) die "下载目录不能位于备份目录内" 6 ;;
esac

# 单实例锁：防止 cron 与手动执行互相踩踏
LOCK=/tmp/ax6600-update.lock
if ! mkdir "$LOCK" 2>/dev/null; then
	# 陈旧锁清理（超过 6 小时视为残留）
	if [ -d "$LOCK" ] && [ -n "$(find "$LOCK" -mmin +360 2>/dev/null)" ]; then
		warn "清理陈旧锁 $LOCK"
		rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || die "无法获取锁" 6
	else
		die "另一个 ax6600-update 实例正在运行（${LOCK}）" 6
	fi
fi
cleanup() { rmdir "$LOCK" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

# 带重试的 GET 到 stdout：直连优先，失败后按 MIRRORS 逐个尝试。
# 注意：此函数的 stdout 会被调用方捕获，警告必须写 stderr。
fetch() {
	_url="$1"; _try=0
	while [ "$_try" -lt 3 ]; do
		_try=$((_try + 1))
		if curl -fsSL --connect-timeout 15 --max-time 60 \
			--retry 2 --retry-delay 3 -A "$UA" "$_url" 2>/dev/null; then
			return 0
		fi
		sleep 3
	done
	for _m in $MIRRORS; do
		echo "WARN: GitHub 直连失败，尝试镜像 ${_m}${_url}" >&2
		if curl -fsSL --connect-timeout 15 --max-time 60 \
			--retry 2 --retry-delay 3 -A "$UA" "${_m}${_url}" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

# 带断点续传的下载到文件：直连优先，失败后按 MIRRORS 逐个尝试。
fetch_to() {
	_url=$1; _out=$2; _max=${3:-600}; _try=0
	while [ "$_try" -lt 3 ]; do
		_try=$((_try + 1))
		if curl -fsSL --connect-timeout 15 --max-time "$_max" \
			--retry 2 --retry-delay 3 -C - -A "$UA" -o "$_out" "$_url" 2>/dev/null; then
			return 0
		fi
		warn "第 $_try 次下载失败，3 秒后续传：$_out"
		sleep 3
	done
	for _m in $MIRRORS; do
		warn "直连下载失败，尝试镜像：${_m}${_url}"
		rm -f "$_out"
		if curl -fsSL --connect-timeout 15 --max-time "$_max" \
			--retry 2 --retry-delay 3 -A "$UA" -o "$_out" "${_m}${_url}" 2>/dev/null; then
			return 0
		fi
	done
	rm -f "$_out"
	return 1
}

# =============================================================================
# 1. 权威识别分区布局
#    实测结论（本机 jdcloud,re-cs-02）：
#      platform.sh 只读 0:BOOTCONFIG 偏移 148 的字节决定写入 rootfs / rootfs_1，
#      而本机 emmc.sh 不翻转该字节 —— 即 byte@148 恒为 0，永远写 rootfs(p18)。
#      因此“双槽回退”在本机不存在，备份是唯一可靠回退手段。
#    本函数把该判定复现出来，用于：(a) 确认目标分区 (b) 校验分区尺寸。
# =============================================================================
detect_partition_layout() {
	# 0:BOOTCONFIG 设备节点（用 sysfs PARTNAME，不猜分区号）
	CFG_DEV=""
	for ue in /sys/class/block/mmcblk0p*/uevent; do
		[ -f "$ue" ] || continue
		if grep -q 'PARTNAME=0:BOOTCONFIG$' "$ue" 2>/dev/null; then
			CFG_DEV="/dev/$(basename "$(dirname "$ue")")"
			break
		fi
	done
	[ -n "$CFG_DEV" ] && [ -e "$CFG_DEV" ] || die "找不到 0:BOOTCONFIG 分区" 5

	# bootconfig 魔数校验，防止对非法/损坏的分区做判断
	MAGIC=$(hexdump -v -n 4 -e '4/1 "%02x "' "$CFG_DEV" 2>/dev/null | tr -d ' ')
	case "$MAGIC" in
		"a0a1a2a3"|"a1a1a2a3") : ;;
		*) die "0:BOOTCONFIG 魔数异常（${MAGIC}），拒绝继续" 5 ;;
	esac

	# 偏移 148 的 primaryboot 字节（与 platform.sh 完全一致）
	PART_NUM=$(hexdump -e '1/1 "%01x"' -n 1 -s 148 "$CFG_DEV" 2>/dev/null)
	[ -n "$PART_NUM" ] || die "无法读取 0:BOOTCONFIG 偏移 148" 5

	if [ "$PART_NUM" = "1" ]; then
		TARGET_ROOT="rootfs_1"; TARGET_KERN="0:HLOS_1"; TARGET_IDX=1
		: "$TARGET_KERN" "$TARGET_IDX"
	else
		TARGET_ROOT="rootfs";   TARGET_KERN="0:HLOS";   TARGET_IDX=0
		: "$TARGET_KERN" "$TARGET_IDX"
	fi

	# 解析目标分区设备与尺寸（MB）
	ROOT_DEV=""; ROOT_SECT=""
	for ue in /sys/class/block/mmcblk0p*/uevent; do
		[ -f "$ue" ] || continue
		if grep -q "PARTNAME=$TARGET_ROOT\$" "$ue" 2>/dev/null; then
			_d="/sys/class/block/$(basename "$(dirname "$ue")")"
			ROOT_DEV="/dev/$(basename "$_d")"
			ROOT_SECT=$(cat "$_d/size" 2>/dev/null)
			break
		fi
	done
	[ -n "$ROOT_DEV" ] && [ -e "$ROOT_DEV" ] || die "找不到目标分区 $TARGET_ROOT" 5

	ROOT_MB=$((ROOT_SECT / 2048))
	log "分区鉴别：$CFG_DEV byte@148=$PART_NUM → 目标 $TARGET_ROOT ($ROOT_DEV, ${ROOT_MB}MB)"

	# 关键安全断言：目标分区必须足够大以容纳镜像 root 负载。
	# 本机实测 rootfs=1024MB、rootfs_1=60MB；若哪天 byte 变成 1，
	# 60MB 槽装不下 ~79MB 的新固件 —— 必须在此拦下，否则会刷成砖。
	if [ "$ROOT_MB" -lt "$MIN_TARGET_MB" ]; then
		die "目标槽 $TARGET_ROOT 仅 ${ROOT_MB}MB < ${MIN_TARGET_MB}MB，不足以容纳固件；已阻止刷机（请先备份并由人工确认分区）" 5
	fi
}

# =============================================================================
# 2. 读取本机固件标识
#    实测本机没有 /etc/fw_build_info，版本号只能从 LuCI 的 10_system.js 取，
#    其格式为 "<标记>-YY.MM.DD-HH.MM.SS"。同时取 DISTRIB_REVISION 作为上游 commit 短哈希。
# =============================================================================
read_local_version() {
	. /etc/openwrt_release 2>/dev/null || true
	LOCAL_HASH="${DISTRIB_REVISION#r0-}"

	LOCAL_VER=""
	JS=/www/luci-static/resources/view/status/include/10_system.js
	if [ -f "$JS" ]; then
		LOCAL_VER=$(grep -oE '[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9]{2}\.[0-9]{2}\.[0-9]{2}' "$JS" 2>/dev/null | head -n1)
	fi
	[ -n "$LOCAL_VER" ] || die "无法确定本机固件版本号（$JS 未找到时间戳）" 1

	# 本机机型必须与预期一致，否则拒绝（防跨机型误刷）
	BOARD_REAL=$(cat /tmp/sysinfo/board_name 2>/dev/null || true)
	[ -n "$BOARD_REAL" ] || die "无法读取 board_name" 5
	if [ "$BOARD_REAL" != "$BOARD" ]; then
		die "机型不符：本机 '$BOARD_REAL' ≠ 预期 '$BOARD'，拒绝刷机" 5
	fi
	log "本机固件：${LOCAL_VER}（rev ${LOCAL_HASH}，机型 ${BOARD_REAL}）"
}

# =============================================================================
# 3. 发现最新 Release
#    关键修正：旧脚本用“提交版本 hash”判断是否需要更新，但实测同一 hash
#    会对应多个不同 Release（例：3f9c8f9 对应 26.12.06-07.10.26 / -08.10.26 /
#    26.12.07-08.18.48 三个构建），导致“本机已是该 hash”却仍有更新的构建被漏掉。
#    因此必须用 Release tag 里的构建时间戳（数值）比较，hash 仅作辅助信息。
# =============================================================================
discover_release() {
	ATOM=$(fetch "https://github.com/$REPO/releases.atom") \
		|| die "无法获取 releases.atom：GitHub 直连与镜像均不可达。请确认 OpenClash/代理是否运行，或直连是否可访问 GitHub" 2
	[ -n "$ATOM" ] || die "releases.atom 为空" 2

	TAG=""
	REMOTE_VER=""
	REMOTE_HASH=""
	BIN=""
	# atom 顺序为最新在前。逐个跳过仅含配置的 TEST Release、其他机型或其他 Profile，
	# 确保 check/fetch/apply 看到的“最新版”确实有可刷入本机的固件。
	OLDIFS=$IFS; IFS='
'
	for blk in $(printf '%s' "$ATOM" | awk 'BEGIN{RS="<entry>"} NR>1{print}'); do
		_t=$(printf '%s' "$blk" | grep -o '<title>[^<]*</title>' | head -n1 | sed 's:</\{0,1\}title>::g')
		case "$_t" in
			*"-${PROFILE}-"*) : ;;
			*) continue ;;
		esac
		_v=$(printf '%s' "$_t" | grep -oE '[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9]{2}\.[0-9]{2}\.[0-9]{2}' | head -n1)
		[ -n "$_v" ] || continue

		_assets=$(fetch "https://github.com/$REPO/releases/expanded_assets/$_t") \
			|| die "获取 Release 资产列表失败：$_t" 3
		_bin=$(printf '%s' "$_assets" | \
			grep -oE "[A-Za-z0-9._%-]*${BOARD_FILE}-squashfs-sysupgrade[A-Za-z0-9._%-]*\.bin" | head -n1)
		if [ -z "$_bin" ]; then
			log "跳过无本机 sysupgrade 固件的 Release：$_t"
			continue
		fi

		TAG="$_t"; REMOTE_VER="$_v"; BIN="$_bin"
		REMOTE_HASH=$(printf '%s' "$blk" | grep -o '提交版本：[0-9a-fA-F]\{7,40\}' | head -n1 | sed 's/提交版本：//')
		break
	done
	IFS=$OLDIFS

	[ -n "$TAG" ] || die "未找到含 $BOARD_FILE sysupgrade 固件的 $PROFILE 版 Release" 3
	log "最新可用发布：${TAG}（构建 ${REMOTE_VER}，提交 ${REMOTE_HASH:-未知}）"
}

# 版本比较：把 YY.MM.DD-HH.MM.SS 压平成可比较整数
ver_num() { echo "$1" | tr -d '.-'; }

# =============================================================================
# 4. 备份当前固件与关键配置（回退的唯一可靠手段）
#    注意 /etc 配置本来就由 sysupgrade -c 保留，但整槽镜像备份可在
#    “刷完起不来”时通过 U-Boot/串口或 9008 写回，这是防变砖的底线。
# =============================================================================
do_backup() {
	detect_partition_layout

	[ -d "$BACKDIR" ] || mkdir -p "$BACKDIR" 2>/dev/null \
		|| die "无法创建备份目录 $BACKDIR" 7

	AVAIL_MB=$(df -Pm "$BACKDIR" 2>/dev/null | awk 'NR==2{print $4}')
	[ -n "$AVAIL_MB" ] || die "无法读取 $BACKDIR 剩余空间" 7
	# 需要：整槽镜像(ROOT_MB) + 配置包(约 30MB) + 余量
	NEED_MB=$((ROOT_MB + 100))
	if [ "$AVAIL_MB" -lt "$NEED_MB" ]; then
		die "备份空间不足：${AVAIL_MB}MB < ${NEED_MB}MB" 7
	fi

	STAMP=$(date '+%Y%m%d-%H%M%S')
	BROOT="$BACKDIR/$STAMP"
	mkdir -p "$BROOT" || die "无法创建 $BROOT" 7

	log "备份正在运行的固件槽 ${ROOT_DEV}（${ROOT_MB}MB）→ ${BROOT}/rootfs.img"
	# 用 dd 整槽读取。失败即中止（绝不在没有备份的情况下继续刷机）
	if ! dd if="$ROOT_DEV" of="$BROOT/rootfs.img" bs=1M 2>/dev/null; then
		rm -rf "$BROOT"
		die "固件槽备份失败，已中止（不会刷机）" 7
	fi
	sync

	# 备份 /etc（配置），便于人工恢复
	if ! tar czf "$BROOT/etc.tar.gz" -C / etc 2>/dev/null; then
		warn "/etc 备份失败（不影响整槽镜像）"
	fi

	# 记录本次备份对应的版本与分区信息，回退时用来核对
	cat > "$BROOT/INFO.txt" <<EOF
backup_time=$STAMP
local_version=$LOCAL_VER
local_revision=$LOCAL_HASH
board=$BOARD_REAL
board_file=$BOARD_FILE
bootconfig_byte_148=$PART_NUM
target_partition=$TARGET_ROOT
partition_device=$ROOT_DEV
partition_size_mb=$ROOT_MB
backup_method=dd full partition image
restore_from_uboot=使用 U-Boot/串口或 9008 工具，将该 rootfs.img 写回 $ROOT_DEV
restore_note=写回前确认 0:BOOTCONFIG 偏移 148 仍为 ${PART_NUM}，否则分区目标会变
EOF

	# 记录镜像校验值，回退前可核对
	if command -v sha256sum >/dev/null 2>&1; then
		(cd "$BROOT" && sha256sum rootfs.img > rootfs.img.sha256 2>/dev/null) || true
	fi

	BACKUP_DIR_USED="$BROOT"
	log "备份完成：$BROOT"

	# 只保留最近 N 份，避免占满存储
	_n=$(ls -1d "$BACKDIR"/*/ 2>/dev/null | wc -l)
	if [ "$_n" -gt "$BACKUP_KEEP" ]; then
		ls -1d "$BACKDIR"/*/ 2>/dev/null | sort | head -n "$((_n - BACKUP_KEEP))" | while read -r old; do
			[ -n "$old" ] && rm -rf "$old" && log "清理旧备份：$old"
		done
	fi
}

# =============================================================================
# 5. 下载并校验固件
# =============================================================================
download_firmware() {
	# discover_release 已锁定“本机型 + sysupgrade”的资产；这里不再回退到通用文件名。
	[ -n "${BIN:-}" ] || die "内部错误：未选择固件资产" 3
	case "$BIN" in
		*"$BOARD_FILE"*squashfs-sysupgrade*.bin) : ;;
		*) die "产物名 '$BIN' 不是本机型 '$BOARD_FILE' 的 sysupgrade 固件，拒绝下载刷入" 5 ;;
	esac

	BASE="https://github.com/$REPO/releases/download/$TAG"
	log "固件文件：$BIN"

	mkdir -p "$WORK" || die "无法创建 $WORK" 3
	AVAIL_MB=$(df -Pm "$WORK" 2>/dev/null | awk 'NR==2{print $4}')
	[ "${AVAIL_MB:-0}" -ge "$MIN_FREE_MB" ] \
		|| die "$WORK 剩余 ${AVAIL_MB:-0}MB < ${MIN_FREE_MB}MB" 3

	log "下载固件（约 85MB）..."
	rm -f "$WORK/$BIN.part"
	fetch_to "$BASE/$BIN" "$WORK/$BIN.part" 900 \
		|| { rm -f "$WORK/$BIN.part"; die "固件下载失败（已重试 3 次）" 4; }
	mv -f "$WORK/$BIN.part" "$WORK/$BIN"

	log "下载 sha256sums.txt 并校验..."
	# 必须先删除旧校验文件：fetch_to 使用 curl -C - 续传，
	# 否则上一版本的 sha256sums.txt 会让续传从旧文件末尾开始，内容不会更新。
	rm -f "$WORK/sha256sums.txt"
	fetch_to "$BASE/sha256sums.txt" "$WORK/sha256sums.txt" 60 \
		|| die "sha256sums.txt 下载失败" 4

	EXPECT=$(awk -v f="$BIN" '$2 == f || $2 == "*"f { print $1; exit }' "$WORK/sha256sums.txt")
	if [ -z "$EXPECT" ]; then
		# 兜底：校验文件缺少条目时，用 GitHub API 的资产 digest（仅一次 API 调用）
		warn "sha256sums.txt 缺少 ${BIN} 的记录，尝试 GitHub API digest"
		API_JSON=$(fetch "https://api.github.com/repos/$REPO/releases/tags/$TAG" || true)
		if [ -n "$API_JSON" ]; then
			EXPECT=$(printf '%s' "$API_JSON" | \
				grep -o "\"name\":\"$BIN\"[^]]*\"digest\":\"sha256:[0-9a-f]*\"" | \
				grep -o 'sha256:[0-9a-f]*' | head -n1 | cut -d: -f2)
		fi
	fi
	[ -n "$EXPECT" ] || die "sha256sums.txt 中没有 $BIN 的记录，且 API digest 不可用" 4
	ACTUAL=$(sha256sum "$WORK/$BIN" | awk '{print $1}')
	[ "$EXPECT" = "$ACTUAL" ] || die "SHA256 不匹配（期望 ${EXPECT} 实际 ${ACTUAL}）" 4
	log "SHA256 校验通过：$ACTUAL"

	# 镜像结构预检：必须含本机型的 sysupgrade 目录，且 root 负载能装进目标槽
	if ! tar tf "$WORK/$BIN" >/dev/null 2>&1; then
		die "固件不是可读的 sysupgrade tar 归档" 4
	fi
	tar tf "$WORK/$BIN" 2>/dev/null | grep -q "sysupgrade-$BOARD_FILE/" \
		|| die "镜像内不含 sysupgrade-$BOARD_FILE/ 目录，机型不匹配" 5

	ROOT_PAYLOAD=$(tar tvf "$WORK/$BIN" 2>/dev/null | \
		awk -v p="sysupgrade-$BOARD_FILE/root" '$NF == p { print $3; exit }')
	if [ -n "$ROOT_PAYLOAD" ] && [ "$ROOT_PAYLOAD" -gt 0 ]; then
		PAY_MB=$((ROOT_PAYLOAD / 1048576))
		log "镜像 root 负载：${PAY_MB}MB，目标槽：${ROOT_MB}MB"
		if [ "$ROOT_PAYLOAD" -gt $((ROOT_MB * 1048576)) ]; then
			die "镜像 root 负载(${PAY_MB}MB) 大于目标槽(${ROOT_MB}MB)，会刷坏，已阻止" 5
		fi
	fi

	# 官方机型预检（只读，不写 flash）
	sysupgrade -T "$WORK/$BIN" >/dev/null 2>&1 \
		|| die "sysupgrade -T 预检失败：镜像与当前机型/分区不兼容" 5
	log "sysupgrade -T 机型预检通过"
}

# =============================================================================
# 6. 刷机前安全闸门
# =============================================================================

# 时间窗单独提前检查：避免白天手动 apply 先下载 85MB 再被拒绝。
check_window() {
	[ "${IGNORE_WINDOW:-0}" = "1" ] && return 0
	H=$(date '+%H' | sed 's/^0*//'); [ -n "$H" ] || H=0
	if [ "$H" -lt "$WINDOW_START" ] || [ "$H" -ge "$WINDOW_END" ]; then
		die "当前 ${H} 时不在刷机时间窗 ${WINDOW_START}:00-${WINDOW_END}:00 内（仅该时段自动刷机）" 6
	fi
}

safety_gates() {
	UP=$(awk '{print int($1)}' /proc/uptime)
	[ "$UP" -ge "$MIN_UPTIME" ] || die "开机仅 ${UP}s < ${MIN_UPTIME}s，跳过（防重启风暴）" 6

	LOAD100=$(awk '{print int($1*100)}' /proc/loadavg)
	[ "$LOAD100" -lt 800 ] || die "系统负载过高（${LOAD100}%），跳过本次刷机" 6

	# 主动检查关键服务：WiFi 若被判定未运行，刷机后可能彻底失联，故先告警
	if ! iw dev 2>/dev/null | grep -q Interface && [ -d /sys/class/ieee80211 ]; then
		warn "未检测到 WiFi 接口，刷机后可能失联；请确认是否继续"
	fi

	# 若配置要求必须有线可达，则强制检查 LAN 上联是否呈现
	if [ "${REQUIRE_WIFI:-0}" = "1" ]; then
		[ -d /sys/class/ieee80211/phy0 ] || die "无线物理设备缺失，按配置要求中止" 6
	fi
}

# =============================================================================
# 主流程
# =============================================================================
case "$MODE" in
	check|fetch|apply|backup|clean|pause|resume) : ;;
	*) die "未知模式 '$MODE'（可用 check/fetch/apply/backup/clean/pause/resume）" 1 ;;
esac

[ "$MODE" = "clean" ] && { rm -rf "$WORK" 2>/dev/null; log "已清理 ${WORK}（备份保留在 ${BACKDIR}）"; exit 0; }

# 暂停 / 恢复自动升级：标记文件记录到期时间（epoch 秒）。
# 暂停期间 apply 直接退出，不做下载、不备份、不刷机；check 仍可查看版本。
read_pause_until() {
	[ -f "$PAUSE_FILE" ] || return 1
	_until=$(sed -n 's/^UNTIL=//p' "$PAUSE_FILE" 2>/dev/null | head -n1)
	case "$_until" in ''|*[!0-9]*) return 1 ;; esac
	echo "$_until"
	return 0
}

if [ "$MODE" = "pause" ]; then
	_hours="${2:-24}"
	case "$_hours" in ''|*[!0-9]*) die "暂停时长必须是整数小时，例如：ax6600-update pause 24" 1 ;; esac
	[ "$_hours" -ge 1 ] && [ "$_hours" -le 720 ] || die "暂停时长需在 1-720 小时之间" 1
	_until=$(( $(date +%s) + _hours * 3600 ))
	{
		echo "# ax6600-update 暂停标记，到期自动恢复"
		echo "UNTIL=$_until"
		echo "PAUSED_AT=$(date '+%F %T')"
		echo "HOURS=$_hours"
	} > "$PAUSE_FILE"
	log "已暂停自动升级 ${_hours} 小时，到期时间：$(date -d "@$_until" '+%F %T' 2>/dev/null || echo "$_until")"
	exit 0
fi

if [ "$MODE" = "resume" ]; then
	rm -f "$PAUSE_FILE"
	log "已恢复自动升级（删除暂停标记 $PAUSE_FILE）"
	exit 0
fi

read_local_version
detect_partition_layout

# 暂停期内不执行任何刷机动作（先于下载与备份判断，避免浪费流量）。
if [ "$MODE" = "apply" ]; then
	if _pu=$(read_pause_until); then
		_now=$(date +%s)
		if [ "$_now" -lt "$_pu" ]; then
			log "自动升级处于暂停期（至 $(date -d "@$_pu" '+%F %T' 2>/dev/null || echo "$_pu")），本次跳过。恢复：ax6600-update resume"
			exit 0
		fi
		log "暂停期已结束，删除过期标记 $PAUSE_FILE"
		rm -f "$PAUSE_FILE"
	fi
fi

[ "$MODE" = "backup" ] && { do_backup; log "仅备份完成"; exit 0; }

discover_release

CUR_NUM=$(ver_num "$LOCAL_VER")
NEW_NUM=$(ver_num "$REMOTE_VER")

if [ "$FORCE" != "1" ] && [ "$NEW_NUM" -le "$CUR_NUM" ]; then
	log "已是最新版本，无需更新（本机 ${LOCAL_VER} ≥ 远端 ${REMOTE_VER}）"
	exit 0
fi

log "发现新版：${LOCAL_VER} → ${REMOTE_VER}"
[ "$MODE" = "check" ] && exit 10

# apply 在下载前先确认时间窗，白天误触不会白下载。
[ "$MODE" = "apply" ] && check_window

download_firmware

[ "$MODE" = "fetch" ] && { log "固件已就绪（未刷机）：$WORK/$BIN"; exit 0; }

# ---- apply：先备份，再刷 ----
safety_gates

# 备份失败绝不允许继续（这是防变砖的底线）
BACKUP_DIR_USED=""
do_backup
[ -n "$BACKUP_DIR_USED" ] || die "备份未完成，拒绝刷机" 7

# 写历史记录，便于事后核对
{
	echo "$(date '+%F %T') $LOCAL_HASH($LOCAL_VER) -> ${REMOTE_HASH:-$TAG}($REMOTE_VER) backup=$BACKUP_DIR_USED"
} >> /root/ax6600-update-history.log 2>/dev/null || true

if [ "$KEEP_CONFIG" = "1" ]; then
	CMD="sysupgrade -c"; else CMD="sysupgrade -n"
fi

log "准备执行：$CMD $WORK/$BIN"
if [ "$DRY" = "1" ]; then
	log "DRY=1，仅演练，未写入 flash"
	log "真实命令会是：$CMD $WORK/$BIN"
	exit 0
fi

# 刷机前释放锁，避免 sysupgrade 重启后残留（/tmp 会随重启清空，此处只是整洁）
cleanup
trap - EXIT INT TERM

log "开始刷机，设备将重启。备份位于 $BACKUP_DIR_USED"
exec $CMD "$WORK/$BIN"
