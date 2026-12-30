<img src="Resources/MaClash.png" width="128" height="128" alt="MaClash">

# MaClash

一款极简、轻量的原生 macOS 菜单栏代理客户端，使用 SwiftUI 与 AppKit 构建。

MaClash 聚焦日常真正高频使用的核心能力：点击菜单栏即可在一屏内完成开关代理、切换系统代理 / 虚拟网卡（TUN）、切模式、节点测速与订阅切换；采用「**扁平订阅节点 + 纯文本规则**」模型，彻底告别复杂的代理组与臃肿主窗口。

[![Platform](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

---

## 核心功能

- **菜单栏一屏主控**：点击菜单栏图标弹出紧凑面板，无需常驻大主窗口；右键菜单提供快速开关、复制终端代理命令与打开设置。
- **单一总开关 + 灵活流量接管**：一个总开关控制启停，同时支持「系统代理」与「虚拟网卡（TUN）」独立开关（可单独开启，也可同时开启）；关闭或异常退出自动恢复原始系统代理配置。
- **一键复制终端代理命令**：面板顶部一键复制 `http_proxy` / `https_proxy` / `all_proxy` 环境变量命令。
- **扁平节点与并发测速**：订阅节点扁平展示，支持关键词/协议搜索、有界并发批量测速（实时进度 + 三色延迟色阶）与点击即切。
- **路由模式切换**：支持「规则 / 全局 / 直连」三段切换，全局模式自动同步当前选定节点。
- **极简订阅管理**：专注 HTTP/HTTPS 订阅链接导入、切换、一键更新、重命名与删除；更新订阅不会覆盖你的自定义规则与脚本。
- **纯文本规则 + 可选订阅自带规则 + JS 脚本**：在独立的「规则与设置」小窗中按行编辑 Clash 规则（支持 `#` 注释、`no-resolve` 与直接粘贴），支持一键开关「使用订阅自带规则」（自动折叠上游代理组为直连/拦截/当前默认节点，排在自定义规则之后，末尾固定兜底 `MATCH,<当前节点>`），可选编写 `main(config)` JS 脚本；应用前自动校验，核心拒绝时自动回滚至上一生效版本。

## 环境要求

- **操作系统**：macOS 26.0 及以上
- **编译环境**：Xcode / Swift 5.9+（SwiftPM）
- **核心二进制**：需提供兼容 Concord JSON-RPC 协议的 `FlClashCore` 可执行文件。默认打包脚本会从 `/Applications/FlClash.app/Contents/MacOS/FlClashCore` 复制并生成 SHA-256 校验文件，也可通过环境变量 `MACLASH_CORE_PATH` 指定路径。

## 从源码构建与运行

```bash
git clone https://github.com/Kesuan/MaClash.git
cd MaClash

# 构建并打包为 dist/MaClash.app（本地 ad-hoc 签名）
./scripts/build-app.sh

# 启动应用（菜单栏常驻；首次无订阅时自动弹出菜单栏面板）
open dist/MaClash.app
```

### 开启虚拟网卡（TUN）

1. 在菜单栏面板点击「虚拟网卡（需安装）」，或在「规则与设置 → 设置」中点击「安装后台服务」。
2. 在弹出的 macOS 系统管理员授权框中输入密码（或使用触控 ID），将最小权限后台服务安装到 `/Library/Application Support/MaClash/helper` 与 `/Library/LaunchDaemons/com.maclash.app.helper.plist`。
3. 安装完成后即可随时直接开关「虚拟网卡」接管本机全部 TCP/UDP 流量（支持无 Developer ID 证书的 ad-hoc 分发包与版本平滑升级）。

## 快捷键

| 快捷键 | 功能 |
|---|---|
| `⌘S` | 在规则编辑器中校验并应用更改 |
| `⌘,` | 右键菜单打开「规则与设置」 |
| `⌘Q` | 退出 MaClash（自动恢复系统代理） |

## 项目结构

| 模块 | 路径 | 职责 |
|---|---|---|
| `ConcordKit` | `Sources/ConcordKit` | Unix Socket 帧协议、HMAC-SHA256 握手与 JSON-RPC 2.0 客户端 |
| `CoreSupervisor` | `Sources/CoreSupervisor` | 核心进程生命周期管理、异常检测与优雅退出 |
| `AppCore` | `Sources/AppCore` | SQLite 持久化、订阅与配置合成、系统代理快照、纯文本规则校验、TUN Helper 协议 |
| `MaClash` | `Sources/MaClash` | 菜单栏 Popover 主界面、轻量「规则与设置」窗口与应用状态管理 |
| `MaClashHelper` | `Sources/MaClashHelper` | 基于 `/Library/LaunchDaemons` 与 `NSXPCListener` 的最小权限 TUN 守护进程 |

运行单元测试：

```bash
swift test
```

## 致谢

- 代理核心协议与内核能力基于 [FlClash](https://github.com/chen08209/FlClash)（Concord / Mihomo）。

## 开源许可

本项目采用 **GNU General Public License v3.0 (GPL-3.0)** 开源许可协议发布，详见 [LICENSE](LICENSE)。
