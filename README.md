<div align="center">
  <img src="docs/images/logo.png" alt="TermFlow Logo" width="108" height="108" />
  <h1>TermFlow</h1>
  <p><strong>纯原生 macOS 个人 SSH 终端、双栏 SFTP 与行内代码片段补全工作台</strong></p>

  <p>
    <img src="https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+" />
    <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0" />
    <img src="https://img.shields.io/badge/Version-v1.2.0-2091F6?style=flat-square" alt="Version v1.2.0" />
    <img src="https://img.shields.io/badge/Native-AppKit%20%2B%20SwiftTerm-21B568?style=flat-square" alt="Native AppKit + SwiftTerm" />
  </p>

  <p>
    <a href="#核心特性">核心特性</a> ·
    <a href="#界面预览">界面预览</a> ·
    <a href="#常用快捷键">常用快捷键</a> ·
    <a href="#隐私与安全设计">隐私与安全设计</a> ·
    <a href="#安装与源码构建">安装与源码构建</a>
  </p>
</div>

---

**TermFlow** 是一款专为个人开发者与运维工程师打造的原生 macOS SSH / 终端 / SFTP 客户端，基于 **Swift 6.0 + SwiftUI + AppKit + SwiftTerm** 构建。它剥离了团队协作、组织权限与强制云订阅等冗余负担，专注于零卡顿的原生交互体验与一线可用的**终端行内代码片段自动补全**。

## 核心特性

- **行内终端代码片段补全（Inline Snippets Autocomplete）**
  - 在 SSH 或本地 Shell 终端中输入命令前缀时，于当前光标下方实时弹出候选浮窗，支持前缀、子串与模糊匹配及精确字符高亮（5,000 条片段匹配 p95 < 5ms）。
  - 全键盘流畅操控：`↑` / `↓` 切换候选，`Enter` 自动退格替换已输入前缀并填入执行（可在设置中切换为仅填入），`Tab` 仅填入以便继续编辑参数，`Esc` 快速收起。
  - 支持 `{{var}}` 与 `{{var:default}}` 变量占位展开；在 `vim`、`htop`、`less`、`tmux` 等备用屏幕及密码提示场景下自动静默抑制，不打扰正常操作。
- **多标签与分屏原生终端**
  - 采用融合式 macOS 标题栏标签条，支持同时开启本地 Shell（默认 `/bin/zsh`）与多路 SSH 会话，切换至 Vaults 或 SFTP 视图时终端会话保持活跃不中断。
  - 支持水平/垂直分屏、终端内文本搜索、断线重连提示、可点击链接，以及右侧可折叠代码片段抽屉，并可从当前终端一键跳转对应主机的 SFTP。
- **主机仓库与分组管理（Hosts Vault）**
  - 支持分组、收藏、标签与拖拽排序，单主机可独立覆盖终端主题、配置跳板机（`ProxyJump`）、启动自动执行命令、KeepAlive 心跳与压缩开关。
  - 支持对 `~/.ssh/config` 执行只读导入，快速迁移既有主机配置。
- **双栏 SFTP 文件管理**
  - 左侧本地目录、右侧远程服务器目录并排浏览，支持上传/下载进度展示、新建目录、重命名、删除、修改权限（`chmod`）、拖拽传输以及远程配置文件内置文本编辑。
- **SSH 端口转发（Tunnels）**
  - 原生管理本地转发（`-L`）、远程转发（`-R`）与动态 SOCKS5 代理（`-D`）规则，支持一键启停、实时 PID 与状态展示，应用退出时自动清理活跃隧道进程。
- **7 套内置主题与自动更新**
  - 内置 `Termius Midnight`（默认）、`Dracula`、`Tokyo Night`、`Catppuccin Mocha`、`Nord`、`Solarized Dark`、`Clean Light` 共 7 套深浅主题，支持终端字体、字号、行高与光标样式自定义。
  - 内置基于 GitHub Releases 的自动检查更新机制，下载后自动校验 Bundle ID 与代码签名并支持原地更新重启。

## 界面预览

### 终端与行内代码片段补全

在终端输入命令关键词（如 `pu`）即可在光标下方即时匹配常用命令片段，支持字符级高亮、一键填入执行与变量展开：

<p align="center">
  <img src="docs/images/terminal-snippets.png" alt="TermFlow 终端与行内代码片段补全" width="100%" />
</p>

### 核心工作区一览

<table>
  <tr>
    <td width="50%" valign="top">
      <p align="center"><strong>Hosts Vault 主机仓库</strong></p>
      <img src="docs/images/hosts-vault.png" alt="Hosts Vault 主机仓库" width="100%" />
      <p align="center"><sub>分组筛选、收藏置顶、本机终端入口与卡片/列表双视图</sub></p>
    </td>
    <td width="50%" valign="top">
      <p align="center"><strong>双栏 SFTP 文件管理</strong></p>
      <img src="docs/images/sftp-workspace.png" alt="双栏 SFTP 文件管理" width="100%" />
      <p align="center"><sub>本地与远程双栏并排浏览、权限展示与文件传输</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <p align="center"><strong>SSH 端口转发</strong></p>
      <img src="docs/images/port-forwarding.png" alt="SSH 端口转发" width="100%" />
      <p align="center"><sub>本地 (-L)、远程 (-R) 与 SOCKS5 (-D) 隧道一键启停</sub></p>
    </td>
    <td width="50%" valign="top">
      <p align="center"><strong>设置与 7 套内置主题</strong></p>
      <img src="docs/images/settings-themes.png" alt="设置与主题" width="100%" />
      <p align="center"><sub>深浅主题切换、字体排版调节与行内补全偏好配置</sub></p>
    </td>
  </tr>
</table>

## 常用快捷键

| 快捷键 | 功能说明 |
| :--- | :--- |
| `⌘ K` | 打开全局命令面板（快速模糊跳转主机、代码片段、SFTP、本地终端与端口转发） |
| `⌘ T` | 新建本地终端标签页 |
| `⌘ W` | 关闭当前终端窗格或标签页 |
| `⌘ D` | 水平分屏（左右并排） |
| `⇧ ⌘ D` | 垂直分屏（上下堆叠） |
| `⌘ F` | 打开终端内搜索栏 |
| `⇧ ⌘ S` | 展开 / 收起右侧代码片段抽屉 |
| `⌘ 1` / `⌘ 2` | 快速切换 `Vaults` / `SFTP` 工作区 |
| `⌘ ,` | 打开设置与主题页面 |
| `↑` / `↓` · `Enter` · `Tab` · `Esc` | 行内代码片段浮窗中切换候选、填入并执行（可配置）、仅填入、关闭浮窗 |

## 隐私与安全设计

- **本地优先，无强制云同步**：所有主机配置、代码片段与设置均保存在本机 `~/Library/Application Support/TermFlow/`（支持通过环境变量 `TERMFLOW_DATA_DIR` 指定独立数据目录），支持纯 JSON 本地导入导出且导出文件**绝不包含**密钥材料。
- **本地加密凭据存储**：默认使用 `LocalEncryptedSecretStore`（AES-256-GCM 加密 `secrets.enc` + `0600` 权限 `secrets.key`）存储密码与私钥口令，避免重复构建时频繁触发 macOS Keychain 弹窗；代码架构同时保留可选的 `KeychainSecretStore` 实现。
- **OpenSSH 临时凭据隔离**：密码与私钥口令绝不通过命令行参数传递给 `ssh` / `sftp`，而是使用 `0700` 权限的临时 `SSH_ASKPASS` 机制注入并在完成后立即销毁。
- **严格只读 `~/.ssh/`**：SSH 配置与私钥导入不会修改用户的 `~/.ssh/config` 或原始私钥文件；内置已知主机管理界面可按需查看与清理 `~/.ssh/known_hosts` 过期条目。

## 安装与源码构建

### 方式一：下载预编译版本

前往 [GitHub Releases](https://github.com/shenxianmq/TermFlow/releases) 下载最新版本的 `.zip` 压缩包，解压后将 `TermFlow.app` 移至 `/Applications` 目录即可使用。

> 运行环境要求：**macOS 14.0 (Sonoma) 及以上**。

### 方式二：从源码构建与测试

需要安装 Xcode / Swift 6.0 及以上工具链：

```bash
# 克隆仓库
git clone https://github.com/shenxianmq/TermFlow.git
cd TermFlow

# 运行单元测试（Core / Engine / UI）
swift test

# 构建 Release 版本并打包 TermFlow.app
./scripts/build-app.sh

# 构建并同步安装到 /Applications/TermFlow.app
./scripts/build-app.sh --install
```

## 项目结构与文档

- `Sources/TermFlowCore`：核心领域模型、行内代码片段匹配与输入追踪器、本地存储与加密凭据抽象、主题目录与 SSH 配置解析。
- `Sources/TermFlowEngine`：OpenSSH 启动构造与 `SSH_ASKPASS` 隔离、PTY 会话控制、SFTP 客户端、端口转发管理、密钥生成与 GitHub Releases 更新服务。
- `Sources/TermFlowUI`：SwiftUI + AppKit 界面层、SwiftTerm 终端集成、行内补全浮窗、全局命令面板与窗口外观配置。
- `Sources/TermFlow`：macOS 桌面应用入口与菜单栏快捷键绑定。
- 架构与模块契约详规请参阅：[docs/contracts/ARCHITECTURE_CONTRACT.md](docs/contracts/ARCHITECTURE_CONTRACT.md)。
