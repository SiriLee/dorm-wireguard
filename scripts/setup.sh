#!/usr/bin/env bash
# 一次性配置 dorm 服务器上的 WireGuard 服务端。
# 可重复执行；已存在的 /etc/wireguard/wg0.conf 不会被覆盖。
#
# 用法：sudo ./setup.sh
set -euo pipefail

STAGE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WG_IF=wg0
WG_DIR=/etc/wireguard
WG_CONF="$WG_DIR/wg0.conf"
WG_PORT=51820
WG_ADDR=10.8.0.1/24
WG_SUBNET=10.8.0.0/24
MTU=1412
SYSCTL_FILE=/etc/sysctl.d/99-wireguard.conf

[[ $EUID -eq 0 ]] || { echo "需要 root：sudo $0" >&2; exit 1; }

IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
[[ -n "$IFACE" ]] || { echo "无法确定默认网卡" >&2; exit 1; }
echo "[i] 默认网卡: $IFACE"

# 1. 软件
if ! command -v wg >/dev/null 2>&1 || ! command -v wg-quick >/dev/null 2>&1; then
  echo "[i] 安装 wireguard ..."
  apt-get update -qq
  apt-get install -y wireguard
fi

# 2. 服务端配置（仅在不存在时生成）
if [[ -f "$WG_CONF" ]]; then
  echo "[i] $WG_CONF 已存在，跳过生成"
else
  echo "[i] 生成 $WG_CONF 与服务端密钥 ..."
  install -d -m 755 "$WG_DIR"
  umask 077
  priv=$(wg genkey)
  cat > "$WG_CONF" <<EOF
[Interface]
Address    = $WG_ADDR
ListenPort = $WG_PORT
PrivateKey = $priv
MTU        = $MTU

PostUp   = iptables -t nat -A POSTROUTING -s $WG_SUBNET -o $IFACE -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s $WG_SUBNET -o $IFACE -j MASQUERADE
EOF
  chmod 600 "$WG_CONF"
fi

# 3. 转发
printf 'net.ipv4.ip_forward=1\n' > "$SYSCTL_FILE"
chmod 644 "$SYSCTL_FILE"
sysctl -q -p "$SYSCTL_FILE"

# 4. 管理脚本
install -m 755 "$STAGE/wg-peer" /usr/local/bin/wg-peer
echo "[i] 已安装 /usr/local/bin/wg-peer"

# 5. 防火墙
if command -v ufw >/dev/null 2>&1; then
  echo "[i] 添加 ufw 规则 ..."
  ufw allow "$WG_PORT/udp" >/dev/null
  ufw allow in on "$WG_IF" >/dev/null
  ufw route allow in on "$WG_IF" out on "$IFACE" >/dev/null
  ufw route allow in on "$IFACE" out on "$WG_IF" >/dev/null
fi

# 6. 自启并启动
systemctl enable --now "wg-quick@$WG_IF"

echo
echo "[i] 服务端公钥：$(wg show "$WG_IF" public-key)"
echo "[i] 状态："
wg show "$WG_IF" || true
