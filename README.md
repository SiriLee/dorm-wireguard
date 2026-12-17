# 局域网 WireGuard 隧道（自建）

把外网设备接回自己的局域网，直接访问 NAS、开发机、路由器面板、自建 Web 服务。
不依赖 Tailscale / ZeroTier 这类第三方协调服务。

**前提**：一台**常开的 Linux 主机**作为隧道端点，加上一条带真实公网 IPv4、且允许入站的线路（家庭宽带、部分宿舍宽带）。没有公网 IP 的话本文不适用。

> 本仓库的**实例取值**（域名、地址、网卡、peer 清单）不入库，放在 `local/instance.md`，约定见 [`local/README.md`](local/README.md)。正文一律使用占位符。

---

## 目录

- [0. 先确认可行性](#0-先确认可行性)
- [1. 原理](#1-原理)
- [2. 占位符](#2-占位符)
- [3. 服务端部署](#3-服务端部署)
- [4. 添加设备并交付配置](#4-添加设备并交付配置)
- [5. 验证](#5-验证)
- [6. 日常操作](#6-日常操作)
- [7. 排错](#7-排错)
- [8. 还原与卸载](#8-还原与卸载)
- [9. 安全](#9-安全)
- [附录 A：在 WSL2 上部署](#附录-a在-wsl2-上部署)

---

## 0. 先确认可行性

这三项决定了能不能做成，**任何一项不满足都要换方案**。

### 0.1 是否有真实公网 IPv4

```bash
curl -4 -s https://ifconfig.me/ip
```

再对比路由器后台 WAN 口显示的 IP。不一致、或出口 IP 落在这些网段，说明你在运营商 NAT 后面：

- `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`
- `100.64.0.0/10`（CG-NAT）

### 0.2 路径上是否只有一层 NAT

```bash
traceroute -n -m 6 223.5.5.5        # Windows 用 tracert -d -h 6 223.5.5.5
```

第二跳若是 `100.64.x.x` 或私有地址，说明还有一层 NAT，端口映射会失效。

### 0.3 入站端口是否放行

先映射一个**高位 TCP 端口**，在本机起监听，再从外网（手机蜂窝）访问：

```bash
python3 -m http.server 18080 --bind 0.0.0.0
```

能打开 `http://<PUBLIC_IP>:18080/` 就说明入站可用。**不要用 80 / 443 / 8080 测**——很多运营商封这些端口。

---

## 1. 原理

```
客户端 10.8.0.2
  │  UDP <WG_PORT>（加密隧道）
  ▼
<DOMAIN> / <PUBLIC_IP>（路由器 WAN 口）
  │  端口映射：<WG_PORT>/udp → <LAN_IP>:<WG_PORT>
  ▼
服务器 <LAN_IP>
  wg0 = 10.8.0.1/24  ── 解隧道 → 转发 → MASQUERADE
  ▼
<LAN_SUBNET> 内任意机器的任意端口
```

四件事：

1. **密钥**：每台设备一对 Curve25519 密钥。`[Interface]` 放本机私钥，`[Peer]` 放**对方**公钥。**服务端只需要客户端的公钥**，永远不需要客户端私钥。
2. **隧道**：UDP 承载加密后的 IP 包；未认证的包静默丢弃，端口扫描器看不到。
3. **分流**：客户端 `AllowedIPs` 只写隧道网段和局域网网段，其余流量仍走本地网络。写 `0.0.0.0/0` 才是全局代理。
4. **转发 + NAT**：服务端打开 `ip_forward`，对 `wg0 → 网卡` 做 MASQUERADE。这样局域网里的其他机器看到请求来自服务器，不用做任何改动。

> 只对公网暴露一个 UDP 端口。内网服务一律不做映射。

---

## 2. 占位符

| 占位符 | 含义 | 示例 |
|---|---|---|
| `<PUBLIC_IP>` | 路由器 WAN 口的公网 IPv4 | `203.0.113.10` |
| `<DOMAIN>` | 指向它的域名（配了 DDNS 就用域名） | `vpn.example.com` |
| `<WG_PORT>` | 隧道监听端口（UDP） | `51820` |
| `<WG_SUBNET>` | 隧道内部网段 | `10.8.0.0/24` |
| `<WG_SERVER_IP>` | 服务端在隧道内的地址 | `10.8.0.1` |
| `<LAN_SUBNET>` | 你的局域网网段 | `192.168.50.0/24` |
| `<LAN_IP>` | 服务器在局域网中的地址 | `192.168.50.10` |
| `<WAN_IF>` | 出网网卡名（`ip route` 里 default 那行） | `eth0` |

客户端 `Endpoint` 用域名更好：IP 变了只改 DNS，所有客户端配置不用动。

---

## 3. 服务端部署

### 3.1 路由器

| 外部端口 | 内部端口 | 内部 IP | 协议 |
|---|---|---|---|
| `<WG_PORT>` | `<WG_PORT>` | `<LAN_IP>` | **UDP** |

同时在 DHCP 里**保留** `<LAN_IP>`——IP 变了映射就失效。

### 3.2 一键脚本

仓库的 `scripts/` 包含两个文件：`setup.sh`（一次性初始化）和 `wg-peer`（日常管理）。把它们放到服务器上：

```bash
scp -r scripts/ <user>@<host>:~/
ssh <host>          # 交互式登录
sudo ~/scripts/setup.sh
```

`setup.sh` 会做这些（每一步的作用）：

| 步骤 | 作用 |
|---|---|
| 安装 `wireguard` | 提供 `wg`、`wg-quick` |
| 生成服务端密钥并写 `/etc/wireguard/wg0.conf`（600） | 服务端配置，含 `Address`、`ListenPort`、`PostUp/PostDown` 的 NAT 规则 |
| 写 `/etc/sysctl.d/99-wireguard.conf` 并生效 | `net.ipv4.ip_forward=1`，否则 VPN 客户端到不了局域网 |
| 安装 `/usr/local/bin/wg-peer` | 管理脚本 |
| 加 ufw 规则 | 见下 |
| `systemctl enable --now wg-quick@wg0` | 开机自启，服务启动时自动添加 NAT 规则 |

ufw 规则各有作用：

```bash
sudo ufw allow <WG_PORT>/udp                       # 放行隧道端口
sudo ufw allow in on wg0                           # VPN 客户端可访问服务器自身的服务
sudo ufw route allow in on wg0 out on <WAN_IF>     # 转发到局域网其他机器
sudo ufw route allow in on <WAN_IF> out on wg0     # 回程
```

> 默认配置里 `wg0` 入站是放行的，意味着任何人都能从 VPN 访问服务器上的所有服务（含 SSH）。这是“VPN 即内网”的语义；要收紧可以改成具体端口。

### 3.3 确认服务起来了

```bash
sudo wg show
```

应显示 `interface: wg0`、`listening port: <WG_PORT>`。此时还没有 peer。

---

## 4. 添加设备并交付配置

`wg-peer` 是服务端唯一的管理工具，三个子命令：

| 命令 | 作用 |
|---|---|
| `sudo wg-peer add <name>` | 生成密钥 → 分配隧道 IP → 写入 `wg0.conf` → 热加载 |
| `sudo wg-peer rm <name>` | 删除 peer 并热加载 |
| `sudo wg-peer list` | 名字 / 隧道 IP / 最近握手 / 对端地址 |

**它的 `add` 只把客户端配置打到标准输出**，提示信息走标准错误。服务器**不保存**客户端配置——保存了就多一份能冒充该设备的私钥。

### 4.1 默认：交互式生成（推荐）

```bash
ssh <host>
sudo wg-peer add <name>
```

屏幕上会先打出 `[Interface] ... [Peer] ...` 的配置——**复制下来**，保存成本地的 `<name>.conf`。
（`sudo` 会要密码；提示信息走 stderr，不混进配置。）

### 4.2 备选：本机一条命令直接生成文件

如果不想手工复制，可以让密码走标准输入、配置走标准输出：

```bash
read -rsp 'sudo 密码: ' PW; echo
ssh <host> "sudo -S -p '' wg-peer add <name>" <<<"$PW" > <name>.conf
unset PW
```

原因：ssh 远程执行命令**没有终端**，`sudo` 默认要从终端读密码会报错；`-S` 让它从标准输入读。

### 4.3 导入客户端

- **手机**：把 `<name>.conf` 发到手机，在文件管理器里点开 → 用 WireGuard 打开 / 导入。
- **PC**：WireGuard 客户端「从文件导入」。

### 4.4 配置丢失

服务器上没有副本，**丢了就 `rm` 后重新 `add`**（旧配置失效，新配置重新导入）。这是“不保存私钥”的代价，也是它干净的原因。

---

## 5. 验证

分三层，逐层确认：

| 层 | 方法 | 通过标志 |
|---|---|---|
| 隧道 | 服务端 `sudo wg show` 或 `sudo wg-peer list` | 有 `latest handshake`，收发字节增长 |
| 本机服务 | 客户端访问 `<LAN_IP>:<端口>` | 能通 |
| 局域网设备 | 客户端访问**另一台**内网机器 | 能通（这一层才验证转发 + NAT） |

---

## 6. 日常操作

```bash
sudo wg-peer list            # 看所有设备
sudo wg-peer rm <name>       # 撤销设备
sudo wg-peer add <name>      # 新增设备
```

### 限制某台设备的可达范围（可选）

`AllowedIPs` 只做地址绑定，**不是访问权限**。要限制某台设备，用防火墙规则；因为现有的 `ufw route` 是全放行的，规则必须**插到 `FORWARD` 链的最前面**：

```bash
# 只允许某个 peer 访问 192.168.50.10
sudo iptables -I FORWARD 1 -i wg0 -s 10.8.0.3 -d 192.168.50.10 -j ACCEPT
sudo iptables -I FORWARD 2 -i wg0 -s 10.8.0.3 -j DROP
```

⚠️ 这两条是**运行时状态**，重启或 `wg-quick` 重启后会消失。长期需要的话写进一个 systemd drop-in 或启动脚本；也可以直接在 ufw 里删掉通用 `route allow` 再按 peer 逐条放行。

---

## 7. 排错

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| 客户端显示发送有、接收 0，服务端 `wg show` 没有握手 | 包没到或端口没通 | 查路由器映射协议是否 **UDP**、`ufw allow <WG_PORT>/udp` |
| 服务端 `wg show` 里根本没有这个 peer | 没加载 | 看 `wg-peer add` 是否成功；或重载服务 |
| 握手成功但访问内网机器不通 | 转发或 NAT 缺了 | 检查 `ip_forward=1`、`POSTROUTING MASQUERADE`、`ufw route` 两条 |
| 小页面能开、大文件卡住 | MTU | 下调 MTU（1412 → 1380） |
| 能连，但换个网络就失效 | 公网 IP 变了 | 用域名 + DDNS，或更新客户端 Endpoint |
| 手机同时只能开一个 VPN | Android 限制 | 关掉其他 VPN 应用 |
| `sudo wg-peer add` 报 `command not found` 或权限错误 | 没安装或没 sudo | 确认 `setup.sh` 跑过，且以 sudo 运行 |

---

## 8. 还原与卸载

把服务器恢复成未配置状态：

```bash
sudo systemctl disable --now wg-quick@wg0      # 停服务；PostDown 会撤销 NAT 规则
sudo rm -f /etc/wireguard/wg0.conf
sudo rm -f /etc/sysctl.d/99-wireguard.conf
sudo sysctl -w net.ipv4.ip_forward=0           # 撤销转发（重启后也为 0）
sudo rm -f /usr/local/bin/wg-peer
sudo ufw delete allow <WG_PORT>/udp
sudo ufw delete allow in on wg0
sudo ufw delete route allow in on wg0 out on <WAN_IF>
sudo ufw delete route allow in on <WAN_IF> out on wg0
sudo apt remove --purge wireguard
```

还要手动处理的：

| 改动 | 撤销 |
|---|---|
| 路由器端口映射 | 后台删除该规则 |
| DHCP 保留 | 删除保留 |
| 客户端 | 手机/PC 上删除隧道 |
| `local/instance.md` | 保留记录；标「已退役」 |

---

## 9. 安全

- **只暴露一个 UDP 端口**，内网服务一律不做映射；
- WireGuard 对未认证的包静默丢弃；
- 每台设备独立密钥，丢失就 `wg-peer rm`；
- 服务端**不保存客户端配置**；客户端 `.conf` 含私钥，别提交到仓库、别贴进聊天记录；
- 拿到某台设备的私钥就等于拿到它的身份，默认能访问整个内网；需要限制见 [6. 限制某台设备的可达范围](#限制某台设备的可达范围可选)；
- `sudo wg-peer add/rm` 能修改 VPN 接入，属于管理员操作，别给不可信的人 sudo。

---

## 附录 A：在 WSL2 上部署

如果端点只能是笔记本上的 WSL2，有一个额外问题：**镜像网络模式下，内核态 WireGuard 收不到入站 UDP**。

**机制（源码级）**：镜像模式由 `src/linux/init/GnsPortTracker.cpp` 通过 seccomp 拦截 `bind()`/`listen()` 向 Windows 宿主登记端口；内核自己创建的 socket 不经过这两个调用，端口从未登记，入站包不会被转发。

**官方状态**：issue [microsoft/WSL#10842](https://github.com/microsoft/WSL/issues/10842) 自 2023-11 起仍为 **open**，2026-11 在 WSL 3.0.5 / kernel 6.18.58.1 上仍可复现。

**两种解法**：

1. **用户态实现** `wireguard-go`（本仓库 `wsl/` 下的脚本）：socket 由普通进程持有，工作正常；代价是多一个常驻进程、吞吐略低。
2. **内核实现 + 一次「假绑定」**：接口建立后，用用户态尝试绑定同一个 UDP 端口。绑定失败（`EADDRINUSE`），但登记已经完成；宿主对账逻辑只要发现还有 socket 占用该端口就会保留登记。**WSL 重启后要重做一次。**

判断是否切到用户态：

```bash
ip -d link show wg0
# 第二行 "tun type tun"  → 用户态
# 第二行 "wireguard ..." → 内核态
```

> `wg-quick` 的 `WG_QUICK_USERSPACE_IMPLEMENTATION` 环境变量**不是强制开关**，它只在「内核接口创建失败」时生效。所以 `wsl/up-userspace.sh` 直接手工执行 `wireguard-go` + `wg setconf`。

WSL 方案还需要在 Windows 防火墙放行 UDP 入站，并把路由器映射指向笔记本的局域网 IP：

```powershell
New-NetFirewallRule -DisplayName "wg-<WG_PORT>" -Direction Inbound -Protocol UDP -LocalPort <WG_PORT> -Action Allow
```

相关脚本：`wsl/up-userspace.sh`（启动）、`wsl/down-userspace.sh`（停止）、`wsl/rollback.sh`（回滚）。

---

## License

MIT，见 [LICENSE](LICENSE)。
