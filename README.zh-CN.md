# sing-box

[![English](https://img.shields.io/badge/English-switch-lightgrey?style=flat-square)](README.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-current-blue?style=flat-square)](README.zh-CN.md)

在 Debian、Ubuntu 或 Alpine 上安装最新稳定版 sing-box。支持 systemd、OpenRC，以及没有初始化系统的容器中的后台运行模式。

单个脚本 `sb.sh` 会安装四个入站，使用随机凭据和 `50000-59999` 范围内的随机空闲端口：

| 协议 | 传输方式 | 端口 |
| --- | --- | --- |
| VLESS + REALITY + XTLS Vision | TCP | 随机 50000-59999 |
| Hysteria2 | UDP | 随机 50000-59999 |
| TUIC v5 | UDP | 随机 50000-59999 |
| Snell v6 | TCP | 随机 50000-59999 |

安装完成后会显示所选端口，重新安装时会复用这些端口。

REALITY、Hysteria2 和 TUIC 都使用 `www.npmjs.com` 作为 SNI。Hysteria2 和 TUIC 使用自签名证书，因此客户端会跳过证书校验。

## 安装

```sh
curl -fsSL https://raw.githubusercontent.com/xingkb/sing-box/main/sb.sh -o sb.sh && sh sb.sh
```

默认模式为 `64`（客户端链接优先 IPv6，出站优先 IPv4）。当 IPv4 和 IPv6 都可用时，安装输出会同时包含两种链接。

`sb.sh` 只负责安装和管理 sing-box。使用独立的 [TuneTCP](#tunetcp-网络调优) 脚本进行网络调优是可选需求，可以与 sing-box 配合使用。

### 模式

`sh sb.sh <mode>` 用于选择地址偏好。第一位是客户端配置和链接顺序偏好的地址族；第二位是服务端出站/DNS 偏好，其中也包括 REALITY 握手。

| 模式 | 客户端偏好 | 出站偏好 |
| --- | --- | --- |
| `44` | IPv4 | IPv4 |
| `46` | IPv4 | IPv6 |
| `64`（默认） | IPv6 | IPv4 |
| `66` | IPv6 | IPv6 |

```sh
sh sb.sh 66        # 客户端和出站都优先使用 IPv6
sh sb.sh 64 4      # 模式 64，仅输出/使用 IPv4 链接
sh sb.sh 66 6      # 模式 66，仅输出/使用 IPv6 链接
```

所选模式会被保存，未传入模式参数时自动复用（全新安装默认 `64`）。重新运行安装脚本会保留已有凭据和合法端口。

### 链接输出中的地址族

默认情况下，当 IPv4 和 IPv6 都可用时会同时输出两种链接，顺序由模式的第一位决定：

- 省略 `4`/`6` 参数：双栈输出
- `4`：仅输出 IPv4 链接
- `6`：仅输出 IPv6 链接

每条链接备注都会追加 `-v4` 或 `-v6` 后缀，例如 `#hysteria2-v4`、`#reality-v6`。

```sh
SERVER=203.0.113.10 sh sb.sh --show   # 覆盖链接中使用的服务器地址
```

`SERVER=` 对所有模式以及 `--show` / `--client-config` 都生效。

## 用法

```sh
sh sb.sh --show           # 仅输出导入链接（每行一条，双栈）
sh sb.sh --show 4         # 仅输出 IPv4 导入链接
sh sb.sh --show 6         # 仅输出 IPv6 导入链接
sh sb.sh --show d         # 输出原详细样式（地址、链接、凭据）
sh sb.sh --show d 4       # 详细样式，仅 IPv4
sh sb.sh --client-config  # 重新生成客户端配置（安装时也会自动生成）
sh sb.sh --uninstall      # 停止并移除安装内容及其防火墙规则
```

`--show d` 保留原有输出布局：区段标题以及 `uuid`、`public key`、`short id`、`sni`、`password`、`psk` 等凭据字段分别分行打印。普通 `--show` 面向脚本和快速复制：只输出导入链接 / Snell 配置行，不包含标题或凭据字段。

## 端口

端口不是硬编码的。首次安装时，脚本使用系统随机数从 `50000-59999` 中选择四个互不重复且当前未被使用的端口，并通过 `/proc/net/*` 检查端口占用情况。端口保存在 `config.json` 中；重新安装时如果端口仍然合法就会继续使用。服务和防火墙规则使用同一组端口。

## TuneTCP 网络调优

`tunetcp.sh`（基于 TuneTCP v3.0.0）是本仓库附带的一个独立的 Linux TCP/UDP 网络调优脚本。它完全独立运行：`sb.sh` 不会自动调用它，可以根据需要单独应用或卸载，不影响 sing-box 的安装和管理。

它可以与 `sb.sh` 配合使用：先安装 sing-box，再使用推荐给代理场景的 `proxy` 配置调优内核网络栈。`proxy` 配置默认面向跨境/高延迟链路和 sing-box 的 `Hysteria2`（QUIC/UDP）场景，同时也兼顾 `TUIC`、`REALITY`、`Snell`：

- 自动探测 RTT / 抖动 / 丢包（可用 `-t <客户端IP>` 或 `-r <毫秒>` 覆盖），目标为 Anycast 或结果异常时会提示；`proxy` 调优默认始终生效，RTT `>= 150 ms` 时会明确提示进入高延迟代理场景；
- 缓冲区按 `4x BDP` 计算（仍受内存档位上限约束，原为 `2x`），提高 TCP 默认缓冲区，并保留按丢包调整的 TCP 重传参数；
- 提高 UDP 单 socket 最小缓冲区以及 `udp_mem` 水位余量（按最大缓冲区的 `6x`，原为 `4x`），适配 Hysteria2/QUIC 与 TUIC 的突发流量；
- 仍会启用 `fq` + BBR、ECN 和 MTU 探测；`balanced` 保持原有保守默认值不变。

一键下载并按默认配置执行（推荐 `proxy` 配置，非交互）：

```sh
curl -fsSL https://raw.githubusercontent.com/xingkb/sing-box/main/tunetcp.sh -o tunetcp.sh && sh tunetcp.sh -p proxy -y
```

其他常用命令：

```sh
sh tunetcp.sh --status                    # 只读查看当前状态
sh tunetcp.sh --dry-run -p proxy          # 仅预览，不写入
sh tunetcp.sh -p proxy -y                 # 应用调优（proxy 配置）
sh tunetcp.sh --uninstall                 # 按安装前快照恢复
```

- 配置：`balanced`（TuneTCP 默认）和 `proxy`（推荐给跨境/高延迟 sing-box 服务器）。
- TuneTCP 会在 `/var/lib/tunetcp/` 保存安装前快照，`--uninstall` 会恢复原始 sysctl 值和 qdisc。
- 执行 `sh sb.sh --uninstall` 只清理 sing-box，不会撤销 TuneTCP；如需恢复请另行运行 `sh tunetcp.sh --uninstall`。

## 防火墙与校验

- 脚本会自动检测并放行本机防火墙：
  - **ufw**：`ufw allow <port>/<proto>`
  - **firewalld**：`firewall-cmd --permanent --add-port=<port>/<proto>`，然后 reload
  - **iptables/ip6tables**：添加带 `sing-box` 注释的 INPUT ACCEPT 规则；如可用，通过 `netfilter-persistent save` 或 OpenRC `iptables save` 持久化
  - `--uninstall` 会删除脚本添加的规则；端口变化时也会清理旧的端口规则。
- **默认屏蔽出站 SMTP 端口**：检测到活跃的本机防火墙时，会在放行入站端口的同时屏蔽出站 TCP `25`、`465`、`587`：
  - **ufw**：`ufw deny out 25/tcp`、`ufw deny out 465/tcp`、`ufw deny out 587/tcp`
  - **firewalld**：永久 direct `OUTPUT` DROP 规则（IPv4 和 IPv6），reload 后生效
  - **iptables/ip6tables**：添加带 `sing-box` 注释的 `OUTPUT` DROP 规则，并与放行规则一起持久化
  - 设置 `BLOCK_MAIL_PORTS=0 sh sb.sh` 可跳过屏蔽或移除脚本之前添加的屏蔽规则；脚本不会改动用户已有的规则，`--uninstall` 只会删除自己添加的规则。
- 如果没有检测到活跃的本机防火墙，脚本会打印警告并提示需要放行的端口，同时提示未屏蔽出站 SMTP 端口。**云安全组 / 云服务商防火墙仍需手动放行** TCP `VLESS_PORT`、UDP `HY2_PORT`、UDP `TUIC_PORT`、TCP `SNELL_V6_PORT`。
- 下载的 sing-box 压缩包在解压前会使用 GitHub Release API 中的 SHA-256 asset digest 进行校验。如果无法获取 digest（例如 API 触发限流），可设置 token：`GITHUB_TOKEN=... sh sb.sh`。

## 客户端配置

配置文件写入 `/root/sing-box`，其中包含凭据，请通过安全渠道复制。重新运行安装脚本会保留凭据和端口。

| 文件 | 适用客户端 |
| --- | --- |
| `clash-pc.yaml` | Clash Verge Rev、Clash Party（Windows、macOS、Linux） |
| `clash-mobile.yaml` | 基于 mihomo 的应用（Android、iOS） |
| `singbox-pc.json` | sing-box 1.14+（Windows、macOS、Linux） |
| `singbox-android.json` | sing-box 1.14+（Android） |
| `singbox-ios.json` | sing-box 1.14+（iOS） |
| `egern.yaml` | Egern（Apple 设备） |

- 客户端配置只包含一个 `server` 地址：显式传入 `4`/`6` 参数优先，否则使用模式的第一位，必要时回退到另一个地址族。
- **已移除 Snell v5**，只保留 Snell v6。sing-box 配置包含 `snell-v6`。Clash（mihomo）和 Egern 没有 Snell v6 客户端，因此这些配置只包含其余三个节点：`reality`、`hysteria2`、`tuic`。
- sing-box 和 Clash 配置会对 REALITY 流量启用多路复用（h2mux，带 padding），通常最多使用 4 条 TCP 连接。以下两种情况没有多路复用：
  - **Egern** 的 VLESS 没有多路复用选项，因此每条代理连接都会向服务器新建一条 TCP 连接。
  - **`vless://` 链接**在[分享链接标准](https://github.com/XTLS/Xray-core/discussions/716)中没有多路复用字段。导入链接后，请在客户端中自行开启多路复用（h2mux，开启 padding）。服务端同时接受启用或未启用多路复用的连接。

## 许可证

GPL-3.0。见 [LICENSE](LICENSE)。
