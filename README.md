<div align="center">
  <br />
  <img src="native/assets/AppIcon-1024.png" width="112" height="112" alt="AgentIris" />
  <h1>AgentIris</h1>
  <p>
    <strong>Ambient MagSafe 3 LED, 4-Edge Notch Glow &amp; Zero-App Alerts for AI Coding Agents</strong><br />
    专为 Apple Silicon MacBook 打造的纯原生 AI Coding Agent 环境光眸
  </p>
  <p>
    <a href="https://github.com/CharlieSunnis/AgentIris/releases/latest"><img src="https://img.shields.io/badge/release-v1.2.1-111827?style=flat-square" alt="v1.2.1" /></a>
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-111827?style=flat-square" alt="macOS 14+ Apple Silicon" />
    <img src="https://img.shields.io/badge/UI-SwiftUI%20Liquid%20Glass-111827?style=flat-square" alt="SwiftUI Liquid Glass" />
    <img src="https://img.shields.io/badge/footprint-~2.3%20MB%20%C2%B7%200%25%20Idle%20CPU-16a34a?style=flat-square" alt="~2.3 MB · 0% Idle CPU" />
  </p>
  <p>
    <a href="#english">English</a> &nbsp;·&nbsp;
    <a href="#简体中文">简体中文</a> &nbsp;·&nbsp;
    <a href="https://github.com/CharlieSunnis/AgentIris/releases/latest">Download DMG</a> &nbsp;·&nbsp;
    <a href="#automation--local-api">CLI &amp; API</a>
  </p>
</div>

---

<a id="english"></a>

## English

**AgentIris** (*Agent Iris = AI*) is a ~2.3 MB pure-native macOS menu bar utility built with Swift, SwiftUI **Liquid Glass**, IOKit SMC, and EventKit. It turns your MacBook's **MagSafe 3 charging LED**, an optional **4-edge notch-adaptive screen aura**, **battery-safe clamshell no-sleep**, and **native desktop & iCloud alerts** into a calm peripheral display for AI coding agents — with zero Electron, zero cloud backend, ~21 MB resting memory, and 0.0% idle CPU.

### Installation

```bash
brew install --cask charliesunnis/tap/agentiris
```

Or download `AgentIris-1.2.1-mac-arm64.dmg` from [GitHub Releases](https://github.com/CharlieSunnis/AgentIris/releases/latest) and drag **AgentIris.app** into `/Applications`.

> **First launch note:** AgentIris is ad-hoc signed. If macOS Gatekeeper blocks the first launch, run `xattr -dr com.apple.quarantine /Applications/AgentIris.app` once, then open from Applications and approve the one-time administrator prompt for MagSafe 3 & sleep control.

### Capabilities

#### Ambient Light
- **MagSafe 3 Hardware LED (`ACLC`)** — Zero-conflict rhythms (heartbeats, pulses, and green/amber alternations) that never mimic macOS native solid charging states or pure-amber charger fault blinks. Includes an in-panel **Custom Pattern Editor** (`0.35s–3.00s`, up to 8 steps per state) with live hardware preview and native-conflict warnings.
- **4-Edge & MacBook Notch Screen Glow** — Pure-GPU feathered Gaussian wash wrapping all four edges and the exact MacBook notch contour with no hard borders. Supports `30%–150%` intensity, **All Displays / Primary Only**, **screen-share & recording invisibility** (`sharingType = .none`), and **auto-pause in full-screen apps**.

#### Unified Alerts & Quiet Control
- **iCloud Phone & Watch Push** — Native `EventKit` writes time-sensitive, project-tagged reminders into a dedicated `"AgentIris"` iCloud list — pushing to iPhone and Apple Watch with no third-party app or server. Supports away/lid-closed gating, `10s / 15s / 30s` grace delay, and automatic cleanup on lid open.
- **Local Desktop Banners & Chime** — Native macOS background banners (click to jump straight to the matching Agent and project window) paired with a pure-Swift synthesized `0.52s` soft luminous chime (AirPods-friendly, adjustable volume, background-only gating).
- **Optional Webhook & Quiet Mode** — Single-URL webhook with automatic protocol detection for **Bark, Feishu / Lark, WeCom, DingTalk, ntfy, Discord, Slack, and JSON**. Unified per-state triggers (`Waiting / Error / Stalled / Done`), configurable stalled timeout (`Off / 2m / 5m / 10m`), Quiet Hours (`23:00–08:00`), and 30-minute Snooze.

#### Liquid Glass Menu Bar & Live Monitor
- **Grouped Menu Bar Dashboard** — Top-pinned macOS Liquid Glass panel organized into four hubs (**Lighting · Alerts · Behavior · History**) with bilingual UI (`System / 中文 / English`), silent 24h GitHub release checks, and a right-click quick menu.
- **Multi-Agent Monitor & Activity History** — Auto-detects installed agents, displays native app icons and active workspace folders (`cwd`), focuses matching project windows on click, and stores the latest 50 runs & today's totals locally in `~/.agentiris/history.json`.
- **Cross-Agent Relay Auto Mode & Timeline UI** — Configure **Auto Mode / Auto Target** or pin specific CLIs (`Codex CLI / Claude Code / Gemini CLI`) & modes (`Review / Diagnose / Plan / Implement`) inside AgentIris (`~/.agentiris/relay-config.json`), protected by hard read-only / Git worktree and round-limit ceilings. Watch live handoffs in a zero-idle-footprint **Relay Status Card** and inspect multi-round summaries, auto-routing rationales, and structured `P0/P1/P2` findings in a native **Liquid Glass Relay Timeline** (with Markdown copy & raw JSON access).
- **Adaptive Menu Bar Indicator** — Choose between **Dot Only**, **Dot + Active Count**, or **Dot + Live Timer** (native Apple `.numericText` rolling digits, synchronized with the panel). Always collapses to a minimal dot at 0.0% CPU when idle. *(Using the live menu bar timer increases active CPU usage.)*

#### Battery-Safe Clamshell No-Sleep
- Activates `pmset -a disablesleep 1` + PID-bound `caffeinate` **only while a task is actively running on AC power**.
- Real-time `IOKit.ps` power monitoring restores normal sleep the instant MagSafe is unplugged to prevent overheating in a bag, with automatic self-recovery after a crash or force-quit.

### MagSafe 3 Light Language

| State | Default Pattern | Meaning |
| :--- | :--- | :--- |
| **`working`** | Green double-beat heartbeat | Agent is actively running |
| **`waiting`** | Green triple-pulse | Waiting for your approval or decision |
| **`done`** | Slow Green ↔ Amber alternation | Task completed (clears on lid open or after 5 min) |
| **`error`** | Fast Amber ↔ Green alternation | Execution or tool error (25s pulse, then falls back) |
| **`stalled`** | Amber → Green double-pulse + pause | No heartbeat beyond stalled threshold (default `2m`; configurable `Off / 2m / 5m / 10m`) |
| **`idle`** | System default (`0x00`) | Returns LED control to macOS |

### Supported Agents

One-click integration uses a pure-C native hook reporter (~3 ms, zero Python startup) with signature-safe cleanup and automatic backups in `~/.agentiris/backups/`.

| Agent | Integration Method |
| :--- | :--- |
| **Antigravity (AGY)** | `~/.gemini/config/hooks.json` (includes decision-prompt `waiting` & error mapping) |
| **Claude Code** | `~/.claude/settings.json` (includes `AskUserQuestion` & permission hooks) |
| **Cursor** | `~/.cursor/hooks.json` |
| **Gemini CLI** | `~/.gemini/settings.json` |
| **Codex CLI** | `~/.codex/config.toml` |
| **Windsurf** | `~/.codeium/windsurf/hooks.json` |
| **WorkBuddy Code & Desktop** | `~/.codebuddy/settings.json` + lightweight POSIX `lstat()` transcript probe |
| **DeepSeek Harness** | `~/.dsh/agentiris-hooks.json` + opt-in bridge script |
| **Custom Tools / Scripts** | Local HTTP API (`127.0.0.1:4789`) or `agentiris run <cmd>` |

<a id="automation--local-api"></a>

<details>
<summary><strong>Hotkeys, CLI, URL Scheme &amp; Local HTTP API</strong></summary>

#### Global Hotkeys *(Carbon API — zero Accessibility permission required)*
- `⌥⌘I` — Toggle AgentIris panel
- `⌥⌘R` — Reset active sessions & LED
- `⌥⌘S` — Toggle 30-minute Snooze

#### `agentiris` CLI *(one-click install inside Behavior & Automation)*
```bash
agentiris run npm run build                 # Track any shell command with live LED & alerts
agentiris status                            # Print live JSON status
agentiris working MyApp "Building release"  # Report state manually
agentiris snooze 30                         # Snooze for 30 min (or `agentiris snooze off`)
agentiris reset                             # Clear sessions & restore LED
agentiris open                              # Open the menu bar panel
```

#### URL Scheme *(Apple Shortcuts / Raycast)*
```text
agentiris://open
agentiris://reset
agentiris://snooze?min=30          # or ?off=1
agentiris://quiet?on=1             # or ?on=0
agentiris://glow?on=1              # or ?on=0
agentiris://state/working?agent=shortcut&project=MyApp
```

#### Local HTTP API *(bound strictly to `127.0.0.1:4789`)*
```bash
GET  /status
POST /state/{working|waiting|done|error|stalled|idle}?agent=...&session=...&project=...&detail=...
POST /hook
GET  /relay
POST /relay
POST /snooze?min=30
POST /quiet?on=1
POST /reset
```

</details>

### Requirements, Privacy & Build

- **Requirements:** Apple Silicon Mac (M1 or newer) running macOS 14.0+. MagSafe 3 LED requires a MagSafe 3 port; Screen Glow, Desktop Banners, and iCloud Push work on all Apple Silicon Macs.
- **Privacy:** 100% local execution. No telemetry, no analytics, and no source code or prompts ever leave your Mac.
- **Build from source:**
  ```bash
  ./native/macos/build_dmg.sh
  # Output: dist-native/AgentIris-1.2.1-mac-arm64.dmg
  ```

---

<a id="简体中文"></a>

## 简体中文

**AgentIris**（**A**gent **I**ris = **AI**，意为「Agent 环境光眸」）是一款仅约 **2.3 MB** 的纯原生 macOS 菜单栏工具，基于 Swift、SwiftUI **Liquid Glass（液态玻璃）**、IOKit SMC 与 EventKit 构建。它将 MacBook 的 **MagSafe 3 充电指示灯**、**屏幕四周贴边柔光**、**拔电安全合盖防休眠** 与 **本机/iCloud 原生提醒** 整合为克制而精准的 AI Coding Agent 外设状态系统——无 Electron、无云端后端、收起态物理内存仅约 21 MB、空闲 CPU 为 0.0%。

### 快速安装

```bash
brew install --cask charliesunnis/tap/agentiris
```

或在 [GitHub Releases](https://github.com/CharlieSunnis/AgentIris/releases/latest) 下载 `AgentIris-1.2.1-mac-arm64.dmg`，将 **AgentIris.app** 拖入「应用程序」。

> **首次启动说明：** 本应用采用 ad-hoc 签名。若首次打开遇到 macOS 安全提示，执行一次 `xattr -dr com.apple.quarantine /Applications/AgentIris.app` 即可正常启动，并按提示完成一次 MagSafe 3 与防休眠授权。

### 核心能力

#### 环境光效
- **MagSafe 3 硬件指示灯（`ACLC`）** — 专属心跳、三连闪与绿橙交替灯语，彻底避开苹果原生常亮充电灯与纯橙色硬件故障闪；内置**自定义灯效编辑器**（`0.35s–3.00s`、每状态最多 8 步），支持实时硬件试看与原生冲突检测。
- **屏幕四周柔光（适配刘海屏）** — 纯 GPU 隐形贴边高斯柔光包裹四边与 MacBook 刘海轮廓，无硬边细线。支持 `30%–150%` 强度调节、**全部屏幕 / 仅主屏**、**投屏与录屏自动隐身**（`sharingType = .none`），以及**全屏应用自动暂停**。

#### 全渠道提醒与勿扰控制
- **iCloud 手机与手表推送** — 基于原生 `EventKit` 写入专属「AgentIris」iCloud 提醒列表，无需安装任何第三方手机 App 或自建服务器；支持仅离开/合盖触发、`10s / 15s / 30s` 宽限延迟，以及开盖自动清理。
- **本机后台横幅与环境音效** — 支持原生 macOS 后台通知横幅（点击直达对应 Agent 与项目窗口）以及纯 Swift 合成的 `0.52s` 柔和微光提示音（适配 AirPods，支持音量调节与仅后台触发）。
- **高级 Webhook 与勿扰策略** — 单地址自动识别 **Bark、飞书、企业微信、钉钉、ntfy、Discord、Slack 及通用 JSON**；全渠道共用统一触发状态勾选（`等待决策 / 异常 / 疑似卡住 / 完成`）、自定义卡顿阈值（`关闭 / 2m / 5m / 10m`）、夜间勿扰时段（`23:00–08:00`）与 30 分钟快速暂挂。

#### 液态玻璃菜单栏与实时监控
- **分组式液态玻璃面板** — 顶部锚定纯向下延展的 macOS 液态玻璃面板，归类为四大入口（**灯光与外观 · 通知与勿扰 · 行为与联动 · 任务历史**）；支持中英双语实时切换、24 小时静默版本检测与菜单栏右键快捷菜单。
- **多 Agent 监控与任务历史** — 自动识别本机已安装 Agent，展示原生应用图标与工作区项目名（`cwd`），点击直达对应项目窗口；本地记录最近 50 次任务耗时与今日统计（`~/.agentiris/history.json`）。
- **跨 Agent 智能自动流转与时间线报告 UI** — 支持开启 **智能自动模式 / 智能路由**（由主 Agent 与插件自主选择四种流转模式、目标 CLI、改动范围与推理深度，同时严守轮次熔断与只读/Worktree 硬边界），也可手动固定目标（`Codex / Claude / Gemini`）；流转期间主面板浮现实时状态卡片，点击直接进入原生 **液态玻璃流转时间线**，按多轮时间轴展示自动决策依据、完整总结、结构化 `P0/P1/P2` 问题卡与修复建议（支持一键复制 Markdown 或查看原始 JSON）。
- **自适应菜单栏样式** — 可切换 **极简光点 / 光点+活跃数 / 光点+实时计时**（采用与主界面一致的苹果原生 `.numericText` 跳变计时动画），空闲时自动收起为 0.0% CPU 极简光点。*（启用菜单计时器可能会导致活跃期 CPU 占用增加。）*

#### 拔电安全的合盖防休眠
- 仅在 **接通电源且存在活跃任务** 时启用 `pmset -a disablesleep 1` 与绑定 PID 的 `caffeinate`。
- 通过 `IOKit.ps` 实时监听电源变化，**拔掉充电线切电池瞬间立即恢复系统休眠**，防止合盖装包发烫，并具备异常退出后重启自恢复机制。

### MagSafe 3 灯语对照

| Agent 状态 | 默认灯效 | 含义 |
| :--- | :--- | :--- |
| **运行中 (`working`)** | 绿色双闪心跳 | Agent 正在后台执行 |
| **等待决策 (`waiting`)** | 绿色轻快三连闪 | 需要确认权限或做出决策 |
| **任务完成 (`done`)** | 绿 ↔ 橙 慢速交替 | 任务已完成（开盖清除，未开盖保留 5 分钟） |
| **异常报错 (`error`)** | 橙 ↔ 绿 快速交替 | 执行失败或工具报错（25 秒脉冲后回落） |
| **疑似卡住 (`stalled`)** | 橙 → 绿 双闪 + 长停顿 | 超过阈值无心跳（默认 `2m`，可设 `关闭 / 2m / 5m / 10m`） |
| **空闲 (`idle`)** | 系统默认 (`0x00`) | 交还 macOS 原生充电灯 |

### 支持的 Agent

一键接入采用纯 C 原生 Hook 上报器（约 3 ms，免 Python 冷启动），卸载仅精准清理 AgentIris 自身签名，并在修改前自动备份原配置至 `~/.agentiris/backups/`。

| Agent | 接入方式 |
| :--- | :--- |
| **Antigravity (AGY)** | `~/.gemini/config/hooks.json`（含决策等待与异常映射） |
| **Claude Code** | `~/.claude/settings.json`（含 `AskUserQuestion` 与权限等待） |
| **Cursor** | `~/.cursor/hooks.json` |
| **Gemini CLI** | `~/.gemini/settings.json` |
| **Codex CLI** | `~/.codex/config.toml` |
| **Windsurf** | `~/.codeium/windsurf/hooks.json` |
| **WorkBuddy Code / 桌面版** | `~/.codebuddy/settings.json` + 轻量 POSIX `lstat()` 会话日志探测 |
| **DeepSeek Harness** | `~/.dsh/agentiris-hooks.json` + 可选桥接脚本 |
| **任意脚本 / 自定义工具** | 本地 HTTP API（`127.0.0.1:4789`）或 `agentiris run <命令>` |

<details>
<summary><strong>快捷键、命令行 CLI、URL Scheme 与本地 API</strong></summary>

#### 全局快捷键 *（原生 Carbon API，无需辅助功能权限）*
- `⌥⌘I` — 打开 / 收起 AgentIris 主面板
- `⌥⌘R` — 重置所有会话与指示灯
- `⌥⌘S` — 开启 / 取消 30 分钟暂挂

#### `agentiris` 命令行 *（可在「行为与联动」中一键安装）*
```bash
agentiris run npm run build                 # 包裹任意耗时命令，自动联动灯效与提醒
agentiris status                            # 查看当前 JSON 状态
agentiris working MyApp "正在打包构建"       # 手动上报状态
agentiris snooze 30                         # 暂挂 30 分钟（`agentiris snooze off` 取消）
agentiris reset                             # 重置灯效
agentiris open                              # 呼出菜单栏面板
```

#### URL Scheme *（适配 Apple 快捷指令 / Raycast）*
```text
agentiris://open
agentiris://reset
agentiris://snooze?min=30          # 或 ?off=1
agentiris://quiet?on=1             # 或 ?on=0
agentiris://glow?on=1              # 或 ?on=0
agentiris://state/working?agent=shortcut&project=MyApp
```

#### 本地 HTTP API *（仅监听 `127.0.0.1:4789`）*
```bash
GET  /status
POST /state/{working|waiting|done|error|stalled|idle}?agent=...&session=...&project=...&detail=...
POST /hook
GET  /relay
POST /relay
POST /snooze?min=30
POST /quiet?on=1
POST /reset
```

</details>

### 系统要求、隐私与源码构建

- **系统要求：** Apple Silicon Mac（M1 及以上），macOS 14.0+。MagSafe 3 硬件灯效需配备 MagSafe 3 接口的 MacBook；屏幕四周柔光、桌面横幅与 iCloud 推送全系 Apple Silicon Mac 通用。
- **隐私承诺：** 100% 本地运行，无任何统计埋点，绝不上传源代码、提示词或会话记录。
- **本地构建：**
  ```bash
  ./native/macos/build_dmg.sh
  # 产物：dist-native/AgentIris-1.2.1-mac-arm64.dmg
  ```
