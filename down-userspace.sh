#!/usr/bin/env bash
# 关闭用户态隧道，并撤销为它添加的全部转发/NAT 规则。
# 幂等：重复执行不会报错。
#
# 用法：sudo ./down-userspace.sh
set -uo pipefail

IF=wg0
WG_SUBNET=10.8.0.0/24
LAN_IF=eth0

[[ $EUID -eq 0 ]] || { echo "需要 root：sudo $0"; exit 1; }

echo "== 1. 撤销 NAT 与转发规则 =="
n=0
while iptables -t nat -D POSTROUTING -s "$WG_SUBNET" -o "$LAN_IF" -j MASQUERADE 2>/dev/null; do n=$((n+1)); done
echo "POSTROUTING MASQUERADE 已删 $n 条"
n=0
while iptables -D FORWARD -i "$IF" -j ACCEPT 2>/dev/null; do n=$((n+1)); done
echo "FORWARD -i 已删 $n 条"
n=0
while iptables -D FORWARD -o "$IF" -j ACCEPT 2>/dev/null; do n=$((n+1)); done
echo "FORWARD -o 已删 $n 条"

echo "== 2. 恢复 ip_forward =="
sysctl -qw net.ipv4.ip_forward=0
echo "ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)"

echo "== 3. 关闭接口 =="
pkill -f "wireguard-go $IF" 2>/dev/null && echo "wireguard-go 已停止" || echo "wireguard-go 未在运行"
ip link del "$IF" 2>/dev/null && echo "接口已删除" || echo "接口不存在"

echo "[ok] 已关闭"
