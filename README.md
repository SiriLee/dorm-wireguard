# 局域网 WireGuard 隧道（自建）

把外网设备接回自己的局域网，直接访问 NAS、开发机、路由器面板、自建 Web 服务。
不依赖 Tailscale / ZeroTier 这类第三方协调服务。

> **实测环境**：Ubuntu 26.04.1 LTS（内核 `7.0.0-48-generic`），家用宽带（真实公网 IPv4）+ 域名 + Cloudflare DDNS。数字与界面以 2026-12 为准。
>
> **实例取值**（域名、地址、网卡、peer 清单）在 `local/instance.md`（不入库），约定见 [`local/README.md`](local/README.md)。正文一律用占位符。

**适用前提**：一台**常开的 Linux 主机**作为隧道端点，加一条带真实公网 IPv4、且允许入站的线路。任一不满足就换方案（第三方中继等）。

---

## 目录

- [0. 先确认可行性](#0-先确认可行性)
- [1. 原理](#1-原理)
- [2. 占位符](#2-占位符)
- [3. 服务端部署](#3-服务端部署)
- [4. 添加设备并交付配置](#4-添加设备并交付配置)
- [5. 验收](#5-验收)
- [6. 日常操作](#6-日常操作)
- [7. 排错](#7-排错)
- [8. 干净还原](#8-干净还原)
- [9. 边界与陷阱](#9-边界与陷阱)
- [附录 A：在 WSL2 上部署](#附录-a在-wsl2-上部署)

---

## 0. 先确认可行性

三项，任一不满足都要换方案。

### 0.1 真实公网 IPv4

```bash
curl -4 -s https://ifconfig.me/ip
```

与路由器 WAN 口 IP 不一致，或落在 `10/8`、`172.16/12`、`192.168/16`、`100.64/10`，说明在运营商 NAT 后面。

### 0.2 只有一层 NAT

```bash
traceroute -n -m 6 223.5.5.5        # Windows: tracert -d -h 6 223.5.5.5
```

第二跳若是 `100.64.x.x` 或私有地址，说明还有一层 NAT，端口映射会失效。

### 0.3 入站端口放行

映射一个**高位 TCP 端口**，主机起监听，从外网（手机蜂窝）访问：

```bash
python3 -m http.server 18080 --bind 0.0.0.0
```

能打开 `http://<PUBLIC_IP>:18080/` 即通。**不要用 80 / 443 / 8080 测**——很多运营商封这些端口。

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

1. **密钥**：每台设备一对 Curve25519 密钥。`[Interface]` 放本机私钥，`[Peer]` 放**对方**公钥。**服务端只需要客户端公钥**，永远不需要客户端私钥。
2. **隧道**：UDP 承载加密后的 IP 包；未认证的包静默丢弃。
3. **分流**：客户端 `AllowedIPs` 只写隧道网段和局域网网段，其余流量仍走本地。
4. **转发 + NAT**：服务端开 `ip_forward`，对 `wg0 → 网卡` 做 MASQUERADE。局域网其他机器看到请求来自服务器，无需任何改动。

### 常见误解

- **只做端口映射不够**。主机还要开转发和 NAT，否则包到了也进不了局域网。
- **`AllowedIPs` 不是访问权限**，只是地址绑定。限制某台设备要靠防火墙。
- **DNS 不带端口**。域名能解析到 IP，但 URL 里该写的端口还得写。
- **服务端不需要保存客户端私钥**。保存它是为了“能补发”，不是运行需要。
- **高位端口不是安全边界**。真正挡住未授权访问的是 WireGuard 的密钥。
- **外部端口 ≠ 内部端口**。外部可以用任意未被封的 UDP 端口，内部仍是 `51820`。

---

## 2. 占位符

| 占位符 | 含义 | 示例 |
|---|---|---|
| `<PUBLIC_IP>` | 路由器 WAN 口公网 IPv4 | `203.0.113.10` |
| `<DOMAIN>` | 指向它的域名（配了 DDNS） | `vpn.example.com` |
| `<WG_PORT>` | 隧道端口（UDP） | `51820` |
| `<WG_SUBNET>` | 隧道网段 | `10.8.0.0/24` |
| `<WG_SERVER_IP>` | 服务端隧道地址 | `10.8.0.1` |
| `<LAN_SUBNET>` | 局域网网段 | `192.168.50.0/24` |
| `<LAN_IP>` | 服务器在局域网中的地址 | `192.168.50.10` |
| `<WAN_IF>` | 出网网卡（`ip route` 里 default 那行） | `eth0` |

客户端 `Endpoint` 用域名：IP 变了只改 DNS，客户端配置不用动。

---

## 3. 服务端部署

### 3.1 路由器

| 外部端口 | 内部端口 | 内部 IP | 协议 |
|---|---|---|---|
| `<WG_PORT>` | `<WG_PORT>` | `<LAN_IP>` | **UDP** |

同时在 DHCP 里**保留** `<LAN_IP>`。

### 3.2 一键脚本

仓库的 `scripts/` 有两个文件：`setup.sh`（初始化）和 `wg-peer`（日常管理）。

**部署前先改 `scripts/wg-peer` 顶部的两行**（对照 `local/instance.md`）：

```bash
ENDPOINT=<DOMAIN>:<WG_PORT>
LAN_SUBNET=<LAN_SUBNET>
```

然后把 `scripts/` 放到服务器上，执行：

```bash
scp -r scripts/ <user>@<host>:~/
ssh <host>
sudo ~/scripts/setup.sh
```

`setup.sh` 每一步的作用：

| 步骤 | 作用 |
|---|---|
| 安装 `wireguard` | 提供 `wg`、`wg-quick` |
| 检测默认网卡 | 写进 NAT 规则 |
| 生成服务端密钥，写 `/etc/wireguard/wg0.conf`（600） | 含 `Address`、`ListenPort`、`MTU`、`PostUp/PostDown` 的 NAT 规则 |
| 写 `/etc/sysctl.d/99-wireguard.conf` 并生效 | `net.ipv4.ip_forward=1` |
| 安装 `/usr/local/bin/wg-peer` | 管理脚本 |
| ufw 规则 | 见下 |
| `systemctl enable --now wg-quick@wg0` | 开机自启；启动时自动加 NAT 规则 |

ufw 四条规则各自的作用：

```bash
sudo ufw allow <WG_PORT>/udp                       # 放行隧道端口
sudo ufw allow in on wg0                           # VPN 客户端访问服务器自身服务
sudo ufw route allow in on wg0 out on <WAN_IF>     # 转发到局域网其他机器
sudo ufw route allow in on <WAN_IF> out on wg0     # 回程
```

> 默认 `wg0` 入站全放行，等于「VPN 即内网」；要收紧就改成具体端口。

### 3.3 确认服务

```bash
sudo wg show
```

应看到 `interface: wg0`、`listening port: <WG_PORT>`。此时还没有 peer。

---

## 4. 添加设备并交付配置

`wg-peer` 三个子命令：

| 命令 | 作用 |
|---|---|
| `sudo wg-peer add <name>` | 生成密钥、分配隧道 IP、写 `wg0.conf`、热加载 |
| `sudo wg-peer rm <name>` | 删除 peer 并热加载 |
| `sudo wg-peer list` | 名字 / 隧道 IP / 最近握手 / 对端地址 |

`add` 只把客户端配置打到 **stdout**，提示信息走 **stderr**；服务器**不保存**客户端配置。

### 4.1 默认：交互式生成（推荐）

```bash
ssh <host>
sudo wg-peer add <name>
```

屏幕上会打印 `[Interface] ... [Peer] ...` —— 复制下来，本地保存为 `<name>.conf`。

### 4.2 备选：本机一条命令落成文件

```bash
read -rsp 'sudo 密码: ' PW; echo
ssh <host> "sudo -S -p '' wg-peer add <name>" <<<"$PW" > <name>.conf
unset PW
```

原因：ssh 远程命令**没有终端**，`sudo` 默认要从终端读密码会报错；`-S` 让它从标准输入读。

### 4.3 导入与丢失

- **手机**：把 `<name>.conf` 发到手机，在文件管理器里点开 → 用 WireGuard 打开 / 导入。
- **PC**：WireGuard 客户端「从文件导入」。
- **丢失**：服务器上没有副本，`rm` 后重新 `add` 即可（旧配置失效）。

---

## 5. 验收

- [ ] 服务端 `sudo wg show` 有 `latest handshake`，收发字节在涨。
- [ ] 客户端能访问 `<LAN_IP>:<端口>`（本机服务）。
- [ ] 客户端能访问**另一台**内网机器（验证转发 + NAT）。
- [ ] `ssh <host> 'sudo wg-peer list'` 能看到该 peer 与最近握手。

---

## 6. 日常操作

```bash
sudo wg-peer list            # 看所有设备
sudo wg-peer rm <name>       # 撤销设备
sudo wg-peer add <name>      # 新增设备
```

### 限制某台设备的可达范围

现有 ufw `route` 规则是全放行的；限制要插到 `FORWARD` 链最前：

```bash
sudo iptables -I FORWARD 1 -i wg0 -s 10.8.0.3 -d 192.168.50.10 -j ACCEPT
sudo iptables -I FORWARD 2 -i wg0 -s 10.8.0.3 -j DROP
```

⚠️ 运行时状态，重启即失效；长期用写进 systemd drop-in，或删掉通用 `route allow` 改为按 peer 放行。

---

## 7. 排错

| 现象 | 最可能原因 | 处理 |
|---|---|---|
| 客户端发送有、接收 0；服务端 `wg show` 无握手 | 包没到或端口没通 | 查映射协议是否 **UDP**、`ufw allow <WG_PORT>/udp` |
| 服务端 `wg show` 根本没有该 peer | 没加载 | 看 `wg-peer add` 是否成功 |
| 握手成功但访问内网机器不通 | 转发或 NAT 缺 | 查 `ip_forward=1`、`MASQUERADE`、两条 `ufw route` |
| 小页面能开、大文件卡住 | MTU | 下调 MTU（1412 → 1380） |
| 换个网络就失效 | 公网 IP 变了 | 用域名 + DDNS，或更新客户端 `Endpoint` |
| 手机只能开一个 VPN | Android 限制 | 关其他 VPN 应用 |
| `wg-peer: command not found` | 没安装或没 sudo | 确认 `setup.sh` 跑过，且以 sudo 运行 |

---

## 8. 干净还原

**顺序：先摘公网入口，再拆主机，最后清客户端。** 入口没摘就拆主机，会出现「端口映射指向一台已停机的服务器」的中间状态。

改动分三类，还原的工作量不同：

| 类别 | 例子 | 还原方式 |
|---|---|---|
| 运行时状态 | `wg0` 接口、NAT 规则、`ip_forward` | 停服务或重启即消失 |
| 持久化改动 | `wg0.conf`、sysctl 文件、ufw 规则、systemd、软件包 | 逐条撤销，见下 |
| 外部状态 | 路由器映射、DHCP 保留、客户端隧道 | 手动，见下 |

### 8.1 主机侧

```bash
sudo systemctl disable --now wg-quick@wg0      # 停服务；PostDown 撤销 NAT
sudo rm -f /etc/wireguard/wg0.conf
sudo rm -f /etc/sysctl.d/99-wireguard.conf
sudo sysctl -w net.ipv4.ip_forward=0
sudo rm -f /usr/local/bin/wg-peer
sudo ufw delete allow <WG_PORT>/udp
sudo ufw delete allow in on wg0
sudo ufw delete route allow in on wg0 out on <WAN_IF>
sudo ufw delete route allow in on <WAN_IF> out on wg0
sudo apt remove --purge wireguard
```

### 8.2 外部状态

- 路由器：删除 `<WG_PORT>/udp` 映射；不再需要时删除 DHCP 保留；
- 客户端：手机 / PC 上删除隧道；
- `local/instance.md`：把实例标为「已退役」。

> 只做一半：仅想临时停用，`systemctl stop wg-quick@wg0` 即可，配置留着随时能起。

---

## 9. 边界与陷阱

- **服务器必须常开**。本方案没有“按需唤醒”，关机 / 休眠即断。
- **公网 IP 会变**。用域名 + DDNS；没有 DDNS 就每次手动改客户端 `Endpoint`。
- **端口封锁因运营商而异**。换端口重测；80 / 443 / 8080 常被封。
- **WSL2 做端点有额外问题**，见附录。
- 安全：只暴露一个 UDP 端口；每台设备独立密钥，丢了就 `wg-peer rm`；客户端 `.conf` 含私钥，不进仓库、不发聊天；`wg-peer` 属于管理员操作，别给不可信的人 sudo。

---

## 附录 A：在 WSL2 上部署

**问题**：镜像网络模式下，内核态 WireGuard 收不到入站 UDP。

**机制**：镜像模式在 `src/linux/init/GnsPortTracker.cpp` 通过 seccomp 拦截 `bind()`/`listen()` 向 Windows 宿主登记端口；内核自己创建的 socket 不经过这两个调用，端口未登记，入站包不会被转发。

**状态**：issue [microsoft/WSL#10842](https://github.com/microsoft/WSL/issues/10842) 自 2023-11 起仍为 **open**，2026-11 在 WSL 3.0.5 / kernel 6.18.58.1 上仍可复现。

**两种解法**：

1. **用户态实现** `wireguard-go`（本仓库 `wsl/` 下的脚本）：socket 由普通进程持有，工作正常；多一个常驻进程，吞吐略低。
2. **内核实现 + 一次「假绑定」**：接口建立后用用户态尝试绑定同一 UDP 端口，失败（`EADDRINUSE`）但登记已完成；WSL 重启后重做一次。

判断是否切到用户态：

```bash
ip -d link show wg0
# 第二行 "tun type tun"  → 用户态
# 第二行 "wireguard ..." → 内核态
```

> `wg-quick` 的 `WG_QUICK_USERSPACE_IMPLEMENTATION` **不是强制开关**，只在「内核接口创建失败」时生效；`wsl/up-userspace.sh` 因此直接手工执行 `wireguard-go` + `wg setconf`。

WSL 还需在 Windows 防火墙放行 UDP 入站，并把路由器映射指向笔记本的局域网 IP。

相关脚本：`wsl/up-userspace.sh`、`wsl/down-userspace.sh`、`wsl/rollback.sh`。

---

## 参考

- [WireGuard 官方文档](https://www.wireguard.com/install/)：安装与配置。
- [WireGuard Quick Start](https://www.wireguard.com/quickstart/)：密钥模型与 `AllowedIPs`。
- [microsoft/WSL#10842](https://github.com/microsoft/WSL/issues/10842)：镜像模式下内核态 socket 不镜像的问题。
- 相关实践：[自建服务器](https://github.com/SiriLee/dorm-server)、[自建网站](https://github.com/SiriLee/web-hosting)。

## 变更日志

- 2026-12-17：服务器版重写。`setup.sh` + `wg-peer` 管理；默认交互式交付；外置实例取值到 `local/`；WSL 内容移入附录。
