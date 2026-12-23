# DHCP Easy

一款轻量级 macOS 桌面工具，用于快速在指定网卡上**配置静态 IP、一键启动 DHCP 服务、可选共享上网（NAT），并实时查看与管理客户端租约**。

适合硬件调试、服务器/交换机/开发板直连、实验室临时组网等需要快速给对端设备分配 IP 地址的场景。

## 功能特性

- **一键启动**：自动设置目标网卡的静态 IP 与子网掩码、检查并释放 UDP 67 端口、拉起后台 DHCP 服务。
- **网卡自动监测**：优先排序 USB 有线网卡、雷电网卡与内置以太网，实时显示物理网线连接状态与速率。
- **预设网段与地址池联动**：内置 `1.1.1.x`、`192.168.2.x`、`10.10.10.x` 快捷预设，支持按服务地址和掩码自动推算合理地址池，避开服务端自身 IP。
- **启动前检查**：在启动前自动校验网线状态、地址池网段与范围、共享上网网卡冲突及租约时长。
- **可选共享上网（NAT）**：开启后通过 macOS `pf` 与内核 IP 转发，将客户端流量经指定上联网卡（如 Wi-Fi）转发上网，停止服务时自动回收 `pf` 引用并恢复转发开关。
- **租约实时查看与管理**：显示客户端 IP、MAC、主机名与剩余租期，支持一键复制 IP/MAC、手动释放单个租约，以及基于 MAC 的租约记忆与持久化。
- **实时日志与导出**：内置日志窗口，支持一键复制或导出到桌面。

## 系统要求

- macOS 14.0（Sonoma）及以上
- 管理员权限（用于配置网卡 IP、绑定 UDP 67 端口与配置 `pf` NAT 规则）

## 安装使用

### 方式一：下载安装包（推荐）

1. 前往 [Releases](https://github.com/baby-lang/dhcp-easy/releases) 页面下载最新的 `DHCP-Easy.dmg`。
2. 打开 DMG，将 `DHCPEasy.app` 拖入 `Applications` 文件夹。
3. 首次打开若 macOS 提示“无法验证开发者”（安装包当前使用 ad-hoc 签名，未经 Apple 公证）：
   - 前往 **系统设置 → 隐私与安全性**，在底部点击 **仍要打开**；或
   - 在终端执行：
     ```bash
     xattr -cr /Applications/DHCPEasy.app
     ```

### 方式二：从源码编译打包

需要安装 Xcode 15+ 或 Swift 5.9+ 命令行工具：

```bash
git clone https://github.com/baby-lang/dhcp-easy.git
cd dhcp-easy

# 运行单元测试
swift test

# 编译并生成 DHCP-Easy.dmg
./build-dmg.sh
```

## 快速上手

1. 用网线（或 USB-C 转网口）将 Mac 连接到目标设备。
2. 打开 **DHCP Easy**，在左侧选择用于发放 DHCP 的网卡。
3. 选择预设网段或自定义服务地址、子网掩码、地址池与 DNS。
   - 如需让对端设备通过本机上网，打开 **共享上网** 并选择上联网卡（例如 `Wi-Fi`）。
4. 确认「检查」区域没有红色报错后，点击右上角 **一键启动**（快捷键 `⌘↩`），输入管理员密码授权。
5. 目标设备接入后，右侧「租约」表格会显示已分配的 IP、MAC、主机名和剩余时间；点击 IP 可直接复制。
6. 使用完毕后点击 **停止**，后台守护进程与 NAT 规则会自动清理。

## 权限与安全说明

- **为什么需要管理员密码**：DHCP 服务端必须监听特权端口 `UDP 67`，配置网卡 IP 需要调用 `networksetup` / `ifconfig`，共享上网需要配置 `pfctl` 与 `sysctl`。
- **前后台分离架构**：界面以普通用户身份运行，仅在点击「一键启动」时通过一次授权拉起 `--server-mode` 后台守护进程；界面与后台通过仅限当前用户访问（`0600`）的 Unix Domain Socket 通信，停止服务或释放租约无需再次输密码。
- **端口冲突处理**：启动前会自动卸载 macOS 自带的 `bootpd` 并释放占用 `UDP 67` 的进程。若此前开启过系统自带的「互联网共享」，请注意不要同时运行。
- **网卡 IP 恢复**：`networksetup -setmanual` 会将目标网卡设为静态 IP；停止服务后如需将该网卡恢复为自动获取（DHCP），可在 **系统设置 → 网络** 中切回「使用 DHCP」。

## 项目结构

```text
dhcp-easy/
├── Package.swift                 # SwiftPM 配置（DHCPEasyCore / DHCPEasy / DHCPEasyTests）
├── Sources/
│   ├── DHCPEasyCore/             # 核心协议与纯逻辑模块（可独立测试）
│   │   ├── DHCPPacket.swift      # RFC 2131 DHCP 报文解析与序列化
│   │   ├── LeaseStore.swift      # 地址池分配、租约过期回收与持久化
│   │   └── Models.swift          # IPv4 工具、IPC 消息协议与按行分帧 LineBuffer
│   └── DHCPEasy/                 # macOS 应用与后台守护进程
│       ├── AppMain.swift         # 应用入口与 --server-mode 守护进程分派
│       ├── ContentView.swift     # SwiftUI 主界面与分段 IP 输入控件
│       ├── DHCPServerCore.swift  # 事件驱动 DHCP 守护进程与 pf NAT 管理
│       ├── InterfaceManager.swift# 网卡发现、硬件端口映射与链路状态检测
│       └── ServerManager.swift   # 前端状态管理、授权启动与 IPC 客户端
├── Tests/
│   └── DHCPEasyTests/            # 核心单元测试
├── Resources/Info.plist          # App Bundle 元信息
├── generate-icon.py              # 应用图标生成脚本
└── build-dmg.sh                  # Release 构建、签名与 DMG 打包脚本
```

## 本地文件位置

- 应用配置：`UserDefaults`（`com.lijinhui.dhcpeasy`）
- 租约记录、运行日志与 IPC socket：`~/Library/Application Support/DHCPEasy/`
- 导出的日志：默认保存到 `~/Desktop/DHCPEasy-log-*.txt`

## 版权

版权所有 © 2026 李金辉。保留所有权利。
