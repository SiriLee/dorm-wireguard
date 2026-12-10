#!/usr/bin/env bash
# 回滚到未配置隧道之前的状态。
# 用法：sudo ./rollback.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$REPO_DIR/server/wg0.conf"

[[ $EUID -eq 0 ]] || { echo "需要 root：sudo $0"; exit 1; }

echo "== 1. 关闭隧道（内核态与用户态都覆盖）=="
if ip link show wg0 >/dev/null 2>&1; then
  wg-quick down "$CONF" 2>/dev/null && echo "wg-quick 已关闭" || echo "wg-quick 未接管，交给下一步"
fi
bash "$REPO_DIR/down-userspace.sh" || true

echo
echo "== 2. 卸载软件包 =="
apt-get remove -y wireguard-go wireguard-tools iptables || true

echo
echo "== 3. 需要手动收尾的事项 =="
cat <<'EOF'
  [ ] 路由器后台：删除隧道端口（UDP）那条映射
  [ ] Windows 防火墙（管理员 PowerShell）：
        Remove-NetFirewallRule -DisplayName 'wg-<端口>'
  [ ] 客户端：删除隧道或卸载 App
  [ ] 若有做访问控制，清理相关 iptables 规则
EOF

echo
echo "本仓库目录保留不动，确认无误后可自行删除。"
