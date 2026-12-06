#!/bin/sh
# ==========================================================
#  服务器端：允许 WireGuard 网段出公网 v1.0
#
#  用途：配合路由器的 peach_route 服务，让隧道流量能到达目标站点。
#
#  背景：
#    路由器把被校园网拦截的域名流量导入 WireGuard 隧道，
#    服务器收到后必须：
#      1. 允许转发（ip_forward）
#      2. 做源地址伪装（MASQUERADE），否则回程包回不去
#      3. 防火墙放行 wg0 -> 出口网卡
#
#    少任何一项的表现：路由器自己也打不开目标站（连接超时）。
#
#  适用：Debian/Ubuntu + ufw（阿里云/腾讯云轻量默认这套）
#
#  用法：
#    scp 一键配置脚本/server_peach_nat.sh root@47.94.146.53:/tmp/
#    ssh root@47.94.146.53 "sh /tmp/server_peach_nat.sh"
#
#    # 回滚
#    ssh root@47.94.146.53 "sh /tmp/server_peach_nat.sh --rollback"
#
#  幂等：重复执行不会重复添加规则。
#  改防火墙前自动备份到 /etc/ufw/before.rules.bak.<时间戳>。
# ==========================================================

WG_NET=10.66.66.0/24
WG_IF=wg0
TEST_URL=${TEST_URL:-https://fast.xpeach.codes/wallet}

die() { echo "错误: $*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "需要 root 权限"
[ -f /etc/ufw/before.rules ] || die "找不到 /etc/ufw/before.rules，这不是 ufw 系统？"

# 自动识别默认出口网卡
OUT_IF=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
[ -z "$OUT_IF" ] && OUT_IF=eth0
echo "出口网卡: $OUT_IF"

MARKER="# peach_tunnel: managed by server_peach_nat.sh"

rollback() {
	echo "=== 回滚 ==="
	# 1. 移除 before.rules 里的 NAT 块
	if grep -q "$MARKER" /etc/ufw/before.rules 2>/dev/null; then
		bk=$(ls -t /etc/ufw/before.rules.bak.* 2>/dev/null | head -1)
		if [ -n "$bk" ]; then
			cp "$bk" /etc/ufw/before.rules
			echo "[restore] 从 $bk 恢复"
		else
			die "找不到备份文件"
		fi
	elif grep -q -- "-s $WG_NET -o $OUT_IF -j MASQUERADE" /etc/ufw/before.rules 2>/dev/null; then
		# 早期手动配的没有 marker，直接删那一行
		cp /etc/ufw/before.rules /etc/ufw/before.rules.bak.$(date +%s)
		sed -i "/-A POSTROUTING -s ${WG_NET} -o ${OUT_IF} -j MASQUERADE/d" /etc/ufw/before.rules
		echo "[remove] 已从 before.rules 删除 NAT 行"
	else
		echo "[skip] before.rules 里没有对应的 NAT 配置"
	fi

	# 2. 移除 ufw 路由规则并重载
	ufw route delete allow in on "$WG_IF" out on "$OUT_IF" >/dev/null 2>&1
	ufw reload >/dev/null 2>&1

	# 3. 清掉运行时残留（ufw reload 在装了 Docker 的机器上不会清空 nat 链，
	#    必须在 reload 之后按实际计数循环删除）
	i=0
	while [ $i -lt 10 ]; do
		n=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-s $WG_NET -o $OUT_IF -j MASQUERADE")
		[ "${n:-0}" -eq 0 ] && break
		iptables -t nat -D POSTROUTING -s "$WG_NET" -o "$OUT_IF" -j MASQUERADE 2>/dev/null || break
		i=$((i + 1))
	done

	left=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-s $WG_NET -o $OUT_IF -j MASQUERADE")
	echo "[done] 已回滚，残留 NAT 规则: ${left:-0} 条"
}

apply() {
	echo "=== 1. 开启转发 ==="
	cur=$(sysctl -n net.ipv4.ip_forward 2>/dev/null)
	if [ "$cur" = "1" ]; then
		echo "[skip] ip_forward 已是 1"
	else
		sysctl -qw net.ipv4.ip_forward=1
		echo "[set] ip_forward=1"
	fi
	if ! grep -q '^net.ipv4.ip_forward=1' /etc/sysctl.conf 2>/dev/null; then
		echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
		echo "[set] 已写入 /etc/sysctl.conf（重启后保持）"
	else
		echo "[skip] /etc/sysctl.conf 已含 ip_forward=1"
	fi

	echo "=== 2. 配置 NAT ==="
	if grep -q -- "-s $WG_NET -o $OUT_IF -j MASQUERADE" /etc/ufw/before.rules; then
		echo "[skip] NAT 规则已存在"
	else
		bk=/etc/ufw/before.rules.bak.$(date +%s)
		cp /etc/ufw/before.rules "$bk"
		echo "[backup] $bk"
		{
			echo "$MARKER"
			echo "*nat"
			echo ":POSTROUTING ACCEPT [0:0]"
			echo "-A POSTROUTING -s $WG_NET -o $OUT_IF -j MASQUERADE"
			echo "COMMIT"
			echo ""
			cat "$bk"
		} > /tmp/br.new
		mv /tmp/br.new /etc/ufw/before.rules
		echo "[add] NAT $WG_NET -> $OUT_IF"
	fi

	echo "=== 3. 放行防火墙转发 ==="
	ufw route allow in on "$WG_IF" out on "$OUT_IF" >/dev/null 2>&1 \
		&& echo "[add] ufw route allow in on $WG_IF out on $OUT_IF" \
		|| echo "[skip] 规则已存在或已生效"
	ufw reload >/dev/null 2>&1 && echo "[reload] ufw 已重载"

	# 去重：装了 Docker 的机器上，ufw reload 不一定清空 nat 链，
	# 多次执行会堆出多条相同规则。这里只保留一条。
	n=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-s $WG_NET -o $OUT_IF -j MASQUERADE")
	if [ "${n:-0}" -gt 1 ]; then
		while [ "$n" -gt 1 ]; do
			iptables -t nat -D POSTROUTING -s "$WG_NET" -o "$OUT_IF" -j MASQUERADE 2>/dev/null || break
			n=$((n - 1))
		done
		echo "[dedupe] NAT 规则去重，保留 1 条"
	fi
}

verify() {
	echo "=== 验证 ==="
	printf "  ip_forward: "; sysctl -n net.ipv4.ip_forward
	printf "  NAT 规则  : "; iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-s $WG_NET"
	printf "  ufw 转发  : "; ufw status 2>/dev/null | grep -c "on $WG_IF"
	printf "  %s : " "$TEST_URL"
	code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 "$TEST_URL" 2>/dev/null)
	echo "${code:-000}"
	echo ""
	if [ "$code" = "200" ]; then
		echo "✅ 服务器可以访问目标站，路由器侧应该也能通了"
	else
		echo "⚠️  服务器返回 $code。服务器自己都打不开的话，先解决服务器出网问题"
	fi
}

case "$1" in
	--rollback|-r) rollback ;;
	*) apply; verify ;;
esac
