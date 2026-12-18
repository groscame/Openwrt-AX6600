#!/bin/sh
# ax6600-netcheck：周期性自检并自动修复常见网络问题，避免每次人工排查。
#
# 检查项：
#   1) tailor：tailscale.com / tailscale.io 被误设为 DIRECT 时，改回 PROXY
#      （只改这两行，tailscale 控制面 controlplane.tailscale.com 保持 DIRECT）
#   2) DNS：dnsmasq 的 localservice 被改回 0 时恢复为 1
#   3) 更新器：/etc/ax6600-update.sh 不存在或不可执行时告警到系统日志
#
# 用法：ax6600-netcheck [--dry-run]
set -u

RULES=/etc/openclash/custom/openclash_custom_rules.list
# 目标组必须用“订阅里一定存在”的组名；PROXY 在某些订阅里会在规则注入时尚未定义，
# 会触发 "Group & Proxy Not Found" 并被跳过，所以这里统一指向漏网之鱼。
TS_GROUP="🐟 漏网之鱼"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log() { logger -t ax6600-netcheck "$*" 2>/dev/null; echo "$*"; }

changed=0

# 1) tailscale 规则
if [ -f "$RULES" ]; then
	if grep -qx -- '- DOMAIN-SUFFIX,tailscale.com,DIRECT' "$RULES" 2>/dev/null || \
	   grep -qx -- '- DOMAIN-SUFFIX,tailscale.io,DIRECT' "$RULES" 2>/dev/null; then
		log "检测到 tailscale 域名被强制 DIRECT，改为 ${TS_GROUP}"
		if [ "$DRY" -eq 0 ]; then
			cp "$RULES" "$RULES.axbak.$(date +%Y%m%d%H%M%S)"
			awk -v g="$TS_GROUP" '
				$0 == "- DOMAIN-SUFFIX,tailscale.com,DIRECT" {
					print "- DOMAIN,controlplane.tailscale.com,DIRECT"
					print "- DOMAIN-SUFFIX,tailscale.com," g
					next
				}
				$0 == "- DOMAIN-SUFFIX,tailscale.io,DIRECT" {
					print "- DOMAIN-SUFFIX,tailscale.io," g
					next
				}
				{ print }
			' "$RULES" > "$RULES.axnew" && mv "$RULES.axnew" "$RULES"
		fi
		changed=1
	fi
fi

# 2) dnsmasq localservice
if [ "$(uci -q get dhcp.@dnsmasq[0].localservice 2>/dev/null)" = "0" ]; then
	log "dnsmasq localservice=0，恢复为 1（只服务内网）"
	[ "$DRY" -eq 0 ] && { uci set dhcp.@dnsmasq[0].localservice='1'; uci commit dhcp; }
	changed=1
fi

# 3) 更新器存在性
[ -x /etc/ax6600-update.sh ] || log "WARN: /etc/ax6600-update.sh 缺失或不可执行"

# 有改动才重载 OpenClash（避免无谓中断）
if [ "$changed" -eq 1 ] && [ "$DRY" -eq 0 ]; then
	log "规则有变更，重启 OpenClash 使生效"
	/etc/init.d/openclash restart >/dev/null 2>&1 || log "WARN: OpenClash 重启失败"
fi

[ "$changed" -eq 1 ] && exit 10
exit 0
