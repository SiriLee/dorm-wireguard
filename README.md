# 局域网 WireGuard 隧道（自建）

把外网设备接回自己的内网，直接访问 NAS、开发机、路由器面板、自建 Web 服务。
不依赖 Tailscale / ZeroTier 这类第三方协调服务。

适用前提：**你有一条带真实公网 IPv4、且允许入站的线路**（家庭宽带、部分宿舍宽带）。
如果没有公网 IP，本文不适用，请改用第三方中继方案。

> 本文以「一台 Linux 主机作为隧道端点」为例。**WSL2 用户请先看 [已知坑](#已知坑-wsl2-镜像模式收不到入站-udp)**，那是本文最重要的一段。

---

## 目录

- [0. 先确认可行性](#0-先确认可行性)
- [1. 拓扑](#1-拓扑)
- [2. 变量对照表](#2-变量对照表)
- [3. 部署](#3-部署)
- [4. 已知坑：WSL2 镜像模式](#已知坑-wsl2-镜像模式收不到入站-udp)
- [5. 增加设备、撤销、限权](#5-增加设备撤销限权)
- [6. 排错清单](#6-排错清单)
- [7. 回滚](#7-回滚)
- [8. 安全提醒](#8-安全提醒)

---

## 0. 先确认可行性

这三项决定了能不能做成，**任何一项不满足都要换方案**。

### 0.1 是否有真实公网 IPv4

```bash
curl -4 -s https://ifconfig.me/ip
```

再对比路由器后台 WAN 口显示的 IP。两者不一致、或出口 IP 落在下面这些段，说明你在运营商 NAT 后面：

- `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`（本地地址）
- `100.64.0.0/10`（运营商级 NAT，CG-NAT）

### 0.2 路径上是否只有一层 NAT

Windows：

```powershell
tracert -d -h 6 223.5.5.5
```

Linux/macOS：

```bash
traceroute -n -m 6 223.5.5.5
```

第二跳若出现 `100.64.x.x` 或私有地址，说明运营商或光猫多加了一层 NAT，端口映射会失效。

### 0.3 入站端口是否放行

先随便映射一个**高位 TCP 端口**，在本机跑个监听，再从外网（手机蜂窝网络）访问：

```bash
python3 -m http.server 18080 --bind 0.0.0.0
```

外部用浏览器或 `curl` 访问 `http://<公网IP>:18080/`。能出页面就说明入站可用。

> 不要用 80 / 443 / 8080 测，很多运营商封这些端口的入站。

---

## 1. 拓扑

```
外网设备 10.8.0.2
  │  UDP <WG_PORT>（加密隧道）
  ▼
<PUBLIC_IP>（路由器 WAN 口）
  │  虚拟服务器 / 端口转发：<WG_PORT>/udp → <LAN_IP>:<WG_PORT>
  ▼
隧道端点 <LAN_IP>
  wg0 = <WG_SERVER_IP>/24  ── 解隧道 → 转发 + MASQUERADE
  ▼
<LAN_SUBNET> 内任意机器的任意端口
```

要点：**只对公网暴露一个 UDP 端口**。内网所有服务都不做映射，只走隧道访问。

---

## 2. 变量对照表

下面的步骤里用到这些占位符，替换成你自己的值：

| 占位符 | 含义 | 示例 |
|---|---|---|
| `<PUBLIC_IP>` | 路由器 WAN 口的公网 IPv4 | `203.0.113.10` |
| `<WG_PORT>` | 隧道监听端口（UDP） | `51820` |
| `<WG_SUBNET>` | 隧道内部网段 | `10.8.0.0/24` |
| `<WG_SERVER_IP>` | 服务端在隧道内的地址 | `10.8.0.1` |
| `<LAN_SUBNET>` | 你的局域网网段 | `192.168.50.0/24` |
| `<LAN_IP>` | 隧道端点主机在局域网中的地址 | `192.168.50.10` |
| `<WAN_IF>` | 出网网卡名（`ip route` 里 default 那行） | `eth0` |

---

## 3. 部署

### 3.1 路由器：加一条端口映射

在路由器的「虚拟服务器 / 端口转发 / NAT」里加一条：

| 外部端口 | 内部端口 | 内部 IP | 协议 |
|---|---|---|---|
| `<WG_PORT>` | `<WG_PORT>` | `<LAN_IP>` | **UDP** |

把 `<LAN_IP>` 在 DHCP 里固定下来（IP 与 MAC 绑定），否则重启后可能变化，映射就失效了。

### 3.2 防火墙

Windows 上若隧道端点在 WSL 里，需要放行 UDP 入站：

```powershell
New-NetFirewallRule -DisplayName "wg-<WG_PORT>" -Direction Inbound -Protocol UDP -LocalPort <WG_PORT> -Action Allow
```

Linux 上确保没有 `ufw` / `firewalld` 挡住 UDP。

### 3.3 安装

Debian/Ubuntu：

```bash
sudo apt-get update
sudo apt-get install -y wireguard-tools iptables
```

WSL2 还需要用户态实现，见 [已知坑](#已知坑-wsl2-镜像模式收不到入站-udp)：

```bash
sudo apt-get install -y wireguard-go
```

### 3.4 生成密钥

每台设备一对 Curve25519 密钥。`wg genkey` 出**私钥**，`wg pubkey` 从私钥算出**公钥**。

```bash
umask 077
cd <你的仓库目录>

# 服务端
wg genkey > server/private.key
wg pubkey < server/private.key > server/public.key

# 第一台客户端
wg genkey > clients/client-1.key
wg pubkey < clients/client-1.key > clients/client-1.pub
```

规则只有一条：**`[Interface]` 放本机私钥，`[Peer]` 放对方公钥。**

### 3.5 服务端配置

把 `server/wg0.conf.example` 复制为 `server/wg0.conf`，填入服务端私钥和客户端公钥：

```ini
[Interface]
Address    = <WG_SERVER_IP>/24
ListenPort = <WG_PORT>
PrivateKey = <SERVER_PRIVATE_KEY>
MTU        = 1412

[Peer]
# client-1
PublicKey  = <CLIENT_1_PUBLIC_KEY>
AllowedIPs = 10.8.0.2/32
```

- `MTU = 1412`：PPPoE 线路（WAN MTU 1492）下留出的安全值；若你的 WAN 是 1500，用 1420 也行。
- 每个客户端一个 `[Peer]`，一个独立的 `/32` 地址。

### 3.6 启动

**普通 Linux**：

```bash
sudo wg-quick up ./server/wg0.conf
```

**WSL2**：不要用 `wg-quick`，用仓库里的脚本（原因见下一节）：

```bash
sudo ./up-userspace.sh
```

脚本开头有几个可调变量（接口名、隧道地址、出网网卡、MTU），按需修改。

### 3.7 客户端配置

把 `clients/client.conf.example` 复制为 `clients/client-1.conf`：

```ini
[Interface]
PrivateKey = <CLIENT_PRIVATE_KEY>
Address    = 10.8.0.2/32

[Peer]
PublicKey           = <SERVER_PUBLIC_KEY>
Endpoint            = <PUBLIC_IP>:<WG_PORT>
AllowedIPs          = <WG_SUBNET>, <LAN_SUBNET>
PersistentKeepalive = 25
```

- `AllowedIPs` 必须同时包含隧道网段和局域网网段，否则发往内网的包不会进隧道；
- 用**分流模式**（只写这两个网段），不要写 `0.0.0.0/0`，否则所有流量都绕一圈。

### 3.8 验证

分三层，逐层确认：

| 层 | 方法 | 通过标志 |
|---|---|---|
| 隧道 | 服务端 `sudo wg show` | 有 `latest handshake`，收发字节增长 |
| 本机服务 | 客户端访问 `<LAN_IP>:<端口>` | 服务端监听日志里出现隧道地址作为源 IP |
| 局域网设备 | 客户端访问**另一台**内网机器 | 能通（这一层才验证转发 + NAT） |

---

## 已知坑：WSL2 镜像模式收不到入站 UDP

**症状**：客户端显示「发送有字节、接收 0 字节」，服务端 `wg0` 完全没有流量，`wg show` 里 peer 没有握手。

**机制（源码级）**：镜像模式由 `src/linux/init/GnsPortTracker.cpp` 通过 seccomp 拦截 `bind()` / `listen()`，借此向 Windows 宿主登记「这个端口需要被镜像」。**内核自己创建的 socket 不经过这两个调用**，端口从未登记，入站包就不会被转发。VXLAN、GENEVE、WireGuard 设备 socket 都受影响。

**官方状态**：issue [microsoft/WSL#10842](https://github.com/microsoft/WSL/issues/10842) 自 2023-11 起仍为 **open**，2026-11 在 WSL 3.0.5 / kernel 6.18.58.1 上仍可复现。这是「缺失的功能」而非待修的 bug，不要指望短期修复。

**两种解法**：

1. **用户态实现**（本仓库 `up-userspace.sh`）：socket 由普通进程持有，走正常的 bind 登记，稳定可靠。代价是多一个常驻进程，吞吐略低于内核实现。
2. **内核实现 + 一次「假绑定」**（更轻）：接口建立后，用用户态尝试绑定同一个 UDP 端口。绑定必然失败，但登记已经完成：

```python
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.bind(("0.0.0.0", 51820))
except OSError as e:
    print(e)   # [Errno 98] Address already in use —— 预期之内
```

宿主的对账逻辑只要发现仍有 socket 占用该端口就会保留登记，内核 socket 也算。**发行版重启后需要重做一次。**

**排查结论的推导方式**（其他环境也适用）：

| 检查 | 结果 | 排除 |
|---|---|---|
| 改用内网地址做 Endpoint | 仍然收不到 | 路由器、公网映射、运营商 |
| 用用户态 HTTP 服务测同一路径 | 能通 | 局域网隔离、防火墙 |
| 核对三方公钥 | 一致 | 密钥不匹配 |

**修复**：改用用户态实现 `wireguard-go`。

```bash
sudo wg-quick down ./server/wg0.conf   # 先关掉内核态实例
sudo ./up-userspace.sh                 # 用用户态实现启动
```

判断是否生效：

```bash
ip -d link show wg0
# 第二行是 "tun type tun"  → 用户态
# 第二行是 "wireguard ..." → 仍是内核态
```

> 注意：`wg-quick` 的 `WG_QUICK_USERSPACE_IMPLEMENTATION` 环境变量**不是强制开关**，它只在「内核接口创建失败」时才生效。所以必须绕开 `wg-quick`，直接 `wireguard-go` + `wg setconf`（`up-userspace.sh` 做的就是这件事）。

---

## 5. 增加设备、撤销、限权

### 5.1 增加设备

不需要重启隧道，已有连接不受影响。

```bash
cd <你的仓库目录>
NAME=client-2

wg genkey | tee clients/$NAME.key | wg pubkey > clients/$NAME.pub

cat >> server/wg0.conf <<EOF

[Peer]
# $NAME
PublicKey  = $(cat clients/$NAME.pub)
AllowedIPs = 10.8.0.3/32
EOF

# 热加载
( umask 077; sudo wg-quick strip ./server/wg0.conf > /tmp/wg0.stripped )
sudo wg setconf wg0 /tmp/wg0.stripped
rm -f /tmp/wg0.stripped
```

> 临时文件必须由**当前用户**创建（`umask 077`），否则 root 会在 `/tmp` 留下一个含私钥、全局可读的文件。

生成客户端配置后，手机可用二维码导入：

```bash
qrencode -o clients/$NAME.png -r clients/$NAME.conf
```

### 5.2 撤销设备

从 `server/wg0.conf` 删掉对应的 `[Peer]` 段，重跑上面的 `wg setconf`。其他设备不受影响。

### 5.3 限制某台设备的可达范围

服务端的 `AllowedIPs` 只做地址绑定，**不是访问权限**。要限制，用防火墙规则，且必须插在通用 `ACCEPT` **之前**：

```bash
# 只允许 client-2 访问 192.168.50.10
sudo iptables -I FORWARD 1 -i wg0 -s 10.8.0.3 -d 192.168.50.10 -j ACCEPT
# 其余全部丢弃
sudo iptables -I FORWARD 2 -i wg0 -s 10.8.0.3 -j DROP
```

用 `-I`（插入）而不是 `-A`（追加），否则会被前面的通用放行规则覆盖。

---

## 6. 排错清单

按顺序排查，不要跳步。

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| 服务端 `wg show` 里根本没有该 peer | 配置没加载 | 重跑 `wg setconf` 热加载 |
| 有 peer，但没有 `latest handshake` | 包没到，或端口未放行 | 查路由器映射协议是否选了 UDP、防火墙 |
| 有 peer，只有发送无接收 | 对方网络封了 UDP | 换端口（如 443/udp）重试；或对方换了网络 |
| 握手成功，访问内网设备不通 | 转发或 NAT 缺了 | 检查 `ip_forward=1` 与 `POSTROUTING MASQUERADE` |
| 小页面能开，大文件卡住 | MTU 不匹配 | 下调 MTU（1412 → 1380） |
| 能连，但换个网络就失效 | 公网 IP 变了 | 配 DDNS，或更新客户端 Endpoint |
| 手机同时只能开一个 VPN | Android 限制 | 关掉其他 VPN 应用 |

---

## 7. 回滚

改动分两类，**大部分是运行时状态，重启即消失**。

**运行时状态**（`wg0` 接口、iptables 规则、`ip_forward`、`wireguard-go` 进程）：

```bash
sudo ./down-userspace.sh
```

**持久化改动**（需要手动撤销）：

| 改动 | 撤销 |
|---|---|
| 软件包 | `sudo apt remove --purge wireguard-tools wireguard-go iptables` |
| 路由器映射 | 后台删除该规则 |
| Windows 防火墙 | `Remove-NetFirewallRule -DisplayName 'wg-<WG_PORT>'` |
| 客户端 | 删除隧道或卸载 App |

---

## 8. 安全提醒

- **只暴露一个 UDP 端口**，内网服务一律不做映射；
- WireGuard 对未认证的包静默丢弃，端口扫描器看不到，但仍然不要在服务端跑无关服务；
- 每台设备独立密钥，丢失就删 peer；
- 密钥和配置文件**不要提交到任何仓库**（本仓库的 `.gitignore` 已排除）；
- 给别人用之前想清楚：拿到私钥就等于拿到这个身份，默认能访问整个内网。需要限制就用 [5.3](#53-限制某台设备的可达范围)。

---

## License

MIT，见 [LICENSE](LICENSE)。
