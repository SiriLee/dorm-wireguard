#!/usr/bin/env bash
# 以用户态实现（wireguard-go）启动隧道。
#
# 适用场景：WSL2 镜像网络模式，或任何「内核态 WireGuard 收不到入站 UDP」的环境。
# 幂等：重复执行不会留下重复的 iptables 规则。
#
# 用法：sudo ./up-userspace.sh
set -euo pipefail

# ---- 按需修改 ----
IF=wg0                       # 隧道接口名
WG_ADDR=10.8.0.1/24          # 服务端隧道地址
WG_SUBNET=10.8.0.0/24        # 隧道网段（用于 NAT 规则）
LAN_IF=eth0                  # 出网网卡，用 ip route 查看 default 那行的 dev
MTU=1412                     # PPPoE 线路用 1412；WAN MTU 1500 时可用 1420
# ------------------

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$REPO_DIR/server/wg0.conf"

[[ $EUID -eq 0 ]] || { echo "需要 root：sudo $0"; exit 1; }
[[ -f "$CONF" ]] || { echo "缺少配置 $CONF，请从 server/wg0.conf.example 复制并填写"; exit 1; }
command -v wireguard-go >/dev/null 2>&1 || { echo "缺少 wireguard-go：sudo apt install wireguard-go"; exit 1; }

echo "== 1. 清理旧接口 =="
# 若接口由 wg-quick 创建，先让它执行 PostDown，否则它加的规则会残留
if ip link show "$IF" >/dev/null 2>&1; then
  wg-quick down "$CONF" 2>/dev/null || true
fi
pkill -f "wireguard-go $IF" 2>/dev/null || true
ip link del "$IF" 2>/dev/null || true

# 幂等清理：同一规则可能有多份，循环删干净
while iptables -D FORWARD -i "$IF" -j ACCEPT 2>/dev/null; do :; done
while iptables -D FORWARD -o "$IF" -j ACCEPT 2>/dev/null; do :; done
while iptables -t nat -D POSTROUTING -s "$WG_SUBNET" -o "$LAN_IF" -j MASQUERADE 2>/dev/null; do :; done
echo "旧接口与残留规则已清理"

echo "== 2. 启动用户态实现 =="
wireguard-go "$IF"
sleep 1
echo "[ok] wireguard-go 已在后台"

echo "== 3. 应用配置 =="
wg setconf "$IF" <(wg-quick strip "$CONF")

echo "== 4. 地址 / MTU / 启用 =="
ip addr add "$WG_ADDR" dev "$IF"
ip link set mtu "$MTU" dev "$IF"
ip link set up dev "$IF"

echo "== 5. 转发与 NAT =="
sysctl -qw net.ipv4.ip_forward=1
iptables -A FORWARD -i "$IF" -j ACCEPT
iptables -A FORWARD -o "$IF" -j ACCEPT
iptables -t nat -A POSTROUTING -s "$WG_SUBNET" -o "$LAN_IF" -j MASQUERADE

echo
echo "== 状态（第 2 行应为 tun type tun）=="
ip -d link show "$IF" | sed -n '2,3p'
echo
echo "[ok] 用户态隧道已就绪"
