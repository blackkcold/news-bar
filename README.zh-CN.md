# NewsBar — Mac 菜单栏新闻聚合与 RSS 阅读器

> 一款安静的 macOS 菜单栏新闻聚合器 — 微博热搜、B站热搜、自定义 RSS，一目了然。

<p align="center">
  <strong>🌐 语言</strong> ·
  <a href="README.md">English</a> ·
  <a href="#-语言">简体中文</a> ·
  <a href="README.zh-TW.md">繁體中文</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Swift-5.9-orange" alt="Swift 5.9">
  <img src="https://img.shields.io/badge/macOS-15.0%2B-blue" alt="macOS 15.0+">
  <img src="https://img.shields.io/badge/License-MITNC--1.0-green" alt="MITNC-1.0 License">
  <img src="https://img.shields.io/badge/Platforms-macOS-lightgrey" alt="Platforms: macOS">
</p>

**NewsBar** 是一款基于 SwiftUI 的**原生 macOS 菜单栏 / 状态栏新闻应用**。它将**微博热搜**、**B站热搜**和**你自己的 RSS 订阅源**汇聚到一个安静、一目了然的菜单栏面板中。可选**AI 智能摘要**将一天的信息噪音整理成带引用的精读简报。

原生 SwiftUI / AppKit，内嵌 AI Core 搜索与 Sparkle 更新。应用免费下载；可选 AI 服务商可能计费。源码可用（MITNC-1.0）。

---

## 按你的阅读场景开始

- **Mac 菜单栏热榜**：把微博热搜、B站热门和订阅源聚合到一处，点击来源打开原文，不用在多个网站来回切换。
- **个人 RSS / Atom 阅读器**：添加自己的订阅，进入 Dashboard 按来源阅读；本地兴趣排序可暂停学习、清除记录和调整关注，详见[推荐原理与我的兴趣](docs/recommendations-explained.zh-CN.md)。
- **资讯检索与研究简报**：⌘K 优先搜索本机新闻、阅读历史与研究，明确开启联网后才补充网页；可选 AI 摘要保留原文入口，研究报告附证据。

兴趣学习与推荐排序在本机执行；联网搜索、AI 摘要及主动研究可能将必要内容交给所选服务商，产生服务商费用，详见[推荐与数据隐私说明](docs/recommendations-explained.zh-CN.md)。

本项目 NewsBar 的正式下载来自 [blackkcold/news-bar Releases](https://github.com/blackkcold/news-bar/releases/latest)，请在此核对发布信息。开发者和 Agent 可使用[隔离 CLI 与测试说明](docs/agent-testing.md)；应用内嵌 AI Core 搜索模块，不要求另装 Python 服务。

---

## ✨ 功能特性

- **📚 阅读研究与核验提醒** — 在文章卡片或阅读器侧栏打开可追溯报告；本地搜索可查找报告和证据，临时报告窗口可关闭且不丢失原阅读位置。启用提醒后，可从已核主张或更正通知进入对应报告/版本对照。
- **🔥 微博热搜** — 实时微博热搜话题
- **📺 B站热搜** — B站热门内容与热搜
- **📡 自定义 RSS 订阅** — 添加任意 RSS/Atom 源，完全可扩展
- **🤖 AI 摘要** — 一份共享的双分类简报（趋势概览 / 每日精选），同时服务于 Popup 与 Dashboard；带引用的行点击可打开原文。**两层智能触发**：常态以「距上次总结 ≥ 1 小时」为基准，识别到微博「爆」标签话题时**立即触发**总结，并强制将爆标签话题纳入【趋势概览】优先展示；爆标签成功总结后 15 分钟内不重复触发。
- **🔎 研究工作台** — 一个以主题为中心的窗口整合研究、事件、证据与历史版本；RSS-only 更新检查、关注线索收集、事件/研究自动关联与通知协调。**监测本身不启动 AI/搜索**，只有你显式发起或已开启的自动研究规则才会运行研究管线
- **🗞️ 新闻事件监测** — 把已有 RSS、热搜与研究条目组织成可追溯的事件，保留证据、时间线与冲突状态；跟进检查只使用已启用的 RSS 源，不发起全网搜索或额外 AI 请求
- **📊 编辑式仪表盘** — 响应式抬头、共享 AI 简报、重制的趋势卡片，以及带独立刷新操作的按来源 RSS 布局
- **⏱ 自适应智能刷新** — 启动抓取 + 可见性感知的热搜轮询 + 自适应 RSS 节奏
- **🔄 自动更新** — 检查 GitHub Releases，一键下载
- **🔐 安全存储** — API Key 使用 AES-256-GCM 加密，绑定设备
- **📰 复古报刊主题** — 可选 1960 年代编辑风设计：纸张纹理、砖红点缀、方形剪报卡片、印刷风来源徽记
- **🪟 现代材质主题** — 原生 SwiftUI 材质外观，搭配清晰的编辑式页面抬头
- **🌓 暗色模式** — 浅色 / 深色 / 跟随系统，实时切换
- **📦 原生应用** — SwiftUI / AppKit 与内嵌 SwiftPM 模块，无需独立部署 AI Core 服务

---

## 📦 安装

> [官方稳定版及下载入口](https://github.com/blackkcold/news-bar/releases/latest) · Apple 芯片 · macOS 15.0+

从 [Releases](https://github.com/blackkcold/news-bar/releases/latest) 下载最新 DMG，拖入 **Applications** 即可。

本 App 使用固定自签证书签名（无 Apple Developer ID，未公证）。首次打开如被 Gatekeeper 拦截，请到 **系统设置 → 隐私与安全性 → 仍要打开**。之后所有版本由 Sparkle 原地升级，不再重复拦截。

> 需要 **macOS 15.0+**

## 🚀 使用说明

1. 点击**菜单栏图标**展开新闻面板
2. 点击任意新闻条目在浏览器中打开
3. **带引用的 AI 摘要行**显示常驻来源角标，点击跳转原文
4. 点击顶部**检查更新**手动检查新版本
5. 点击底部 ⚙️ 打开设置，配置 RSS 源与 AI 摘要
6. 点击 📊 打开 **Dashboard** 查看完整新闻视图：热点趋势卡片、AI 简报面板，以及固定双列网格的按来源 RSS 区域
7. 在「设置 → 通用 → 主题」切换**现代材质**或**复古报刊**主题
8. 在设置面板底部退出

> Popup 与 Dashboard 复用全局刷新后生成的一份详细 AI 简报。Popup 每类最多显示两条，Dashboard 显示完整结果。Dashboard 还提供独立的 AI 刷新按钮。

---

## 🤖 启用 AI 摘要

设置 → **AI** → **连接**：选择 AI 提供商并填入 API Key。支持 **DeepSeek**、**MiniMax**、**OpenCode Go/Zen**、**Google AI Studio**、**Ollama Cloud**，以及**用户自定义提供商**（端点、模型 ID、认证头）。

Popup 和 Dashboard 共用一个摘要长度预设（默认 360 字）和每日 AI 调用上限（默认 50，可选 20/50/100）。自动总结结合近 12/24 小时趋势历史，仅在显著变化及冷却条件满足时重建；Dashboard 的 AI 按钮仍可强制独立刷新摘要。

设置 → **AI** → **用量与限额** 里另有 OpenCode 价目表：Go / Go Plus / Teams / Zen 四档，逐模型列出输入、输出、缓存读单价，以及官方文档中该套餐的月额度。整张表来自官方目录的生成物，打开不发起任何请求。

### 支持的 AI 提供商

| Provider | Endpoint | Models |
|---|---|---|
| DeepSeek | api.deepseek.com | deepseek-v4-flash, deepseek-v4-pro |
| MiniMax | api.minimaxi.com | MiniMax-M3, MiniMax-M2.7, MiniMax-M2.7-highspeed, MiniMax-M2.5, MiniMax-M2.5-highspeed, MiniMax-M2.1, MiniMax-M2.1-highspeed, MiniMax-M2 |
| OpenCode Go | opencode.ai/inference/go | deepseek-v4.1-flash, deepseek-v4-pro, ... |
| OpenCode Zen | opencode.ai/inference | deepseek-v4.1-flash, glm-5.3, kimi-k3, ... |
| Google AI Studio | generativelanguage.googleapis.com | gemini-3.6-flash, gemini-3.5-flash, gemini-3.5-flash-lite, gemini-3.1-flash-lite, gemini-3.1-pro-preview, gemini-3-flash-preview, gemini-2.5-pro, gemini-2.5-flash, gemini-2.5-flash-lite |
| Ollama Cloud | ollama.com | deepseek-v4-flash:cloud, deepseek-v4-pro:cloud, gpt-oss:20b-cloud, gpt-oss:120b-cloud, kimi-k3:cloud, minimax-m3:cloud, ... |
| Custom | 用户自定义 | 自定义端点 / 模型 ID |

> **OpenCode Go** 使用 OpenCode Console 的 Go 订阅 Key；旧 `open-code-go.aiizhi.com` 的 Key 已失效，请在 `opencode.ai/console → Go` 重新获取。

> **OpenCode Zen** 使用 OpenCode Console 的 API Key；旧 `open-code-zen.aiizhi.com` 的 Key 已失效。免费模型仅限 OpenCode 客户端调用，NewsBar 只列出付费模型。

> **模型折叠**：默认仅显示各供应商的 DeepSeek 系模型（若有）；在「通用 → 开发者选项」开启「显示全部 AI 模型」可查看该供应商全部官方模型。

---

## 🛠 开发

```bash
# 构建
swift build -c release --arch arm64

# 或使用官方打包脚本（构建 App + DMG）
bash scripts/build.sh

# 仅本地验证 App（不生成 DMG；输出：release/<version>/NewsBar.app）
bash scripts/package-local.sh
```

### 发布流程

```bash
# 1. 先在 release/vX.Y.Z 更新 version.txt 与 RELEASE_NOTES.md
swift test                    # 运行全量测试
bash scripts/build.sh         # 官方 App 与 DMG 打包
# 2. 向 main 提交 PR，等待必需 CI 通过后合并
git tag -a vX.Y.Z -m "vX.Y.Z — summary"
git push origin vX.Y.Z
bash scripts/release.sh       # GitHub Release + DMG/SHA256 上传
```

完整的 PR、CI、合并、打标签与验证流程见 [docs/release-conventions.md](docs/release-conventions.md)。

不启动窗口、不碰运行实例的后台检查见 [docs/agent-testing.md](docs/agent-testing.md)。

---

## 📂 项目结构

```text
Sources/NewsBar/
├── main.swift              # 入口点、单实例检查
├── AppDelegate.swift       # 状态栏、popover、窗口管理
├── Models/
│   ├── AIProvider.swift        # 多提供商 AI 定义
│   ├── NewsItem.swift          # 新闻条目模型（含微博热搜标签）
│   ├── NewsSource.swift        # 来源枚举（微博/B站/RSS）
│   ├── AppSettings.swift       # 用户设置（Observable）
│   ├── CacheEntry.swift        # 缓存条目
│   └── AppVersion.swift        # 版本号解析
├── Services/
│   ├── NewsOrchestrator.swift  # 核心协调器：刷新、缓存、共享 AI 状态机
│   ├── Update/SparkleUpdater.swift # Sparkle 原地升级（EdDSA 校验）
│   ├── WeiboHotService.swift   # 微博热搜抓取
│   ├── BilibiliHotService.swift# B站热搜抓取
│   ├── RSSService.swift        # RSS/Atom 解析
│   ├── AISummaryService.swift  # AI 摘要（多提供商）
│   ├── CacheManager.swift      # 文件缓存（actor）
│   ├── KeychainManager.swift   # 已弃用 — 仅用于一次性迁移
│   ├── EncryptedKeyStore.swift # AES-256-GCM 加密文件存储
│   ├── RateLimiter.swift       # 限速器（actor）
│   ├── RefreshLog.swift        # 刷新日志（actor，环形缓冲）
│   └── SecurityPolicies.swift  # URL/清洗/XML 安全
├── Views/
│   ├── MenuBar/                # 复用 popover 组件，紧凑共享 AI 简报
│   ├── Settings/               # 设置窗口标签页
│   ├── Dashboard/              # Dashboard 窗口、完整 AI 简报 + 按来源刷新
│   └── Theme/                  # 现代材质 / 复古报刊原语
└── Extensions/
    ├── URLOpener.swift          # 安全 URL 打开
    └── View+Glass.swift         # 玻璃效果 + 自适应配色
```

---

## ⚙️ 技术栈

- **Swift 5.9** + **SwiftUI** (macOS 15.0+)
- **AppKit**: NSStatusBar, NSPopover
- **AI APIs**: DeepSeek / MiniMax / OpenCode / Google AI Studio / Ollama Cloud / 自定义
- **存储**: 加密文件（AES-256-GCM, CryptoKit）、UserDefaults、文件缓存（actor）
- **内嵌依赖**：[AI Core Search](https://github.com/blackkcold/ai-core)（固定 SwiftPM 产品）与 Sparkle（更新）

---

## 🔗 相关链接

- [推荐原理与我的兴趣](docs/recommendations-explained.zh-CN.md) — 本地兴趣、排序过程与隐私说明
- [Releases](https://github.com/blackkcold/news-bar/releases/latest)
- [微博热搜 API](https://s.weibo.com)
- [B站热搜 API](https://www.bilibili.com)
- [DeepSeek Platform](https://platform.deepseek.com)
- [MiniMax Platform](https://platform.minimaxi.com)
- [Google AI Studio](https://aistudio.google.com)
- [Ollama Cloud](https://ollama.com)

---

## 📄 许可证

本仓库原创项目内容采用 [MITNC-1.0](LICENSE)（`LicenseRef-MITNC-1.0`），属于源码可用（source-available），并非 OSI 认可的开源许可。历史版本保留其原有许可；第三方组件和独立授权材料继续适用其原许可。

© 2024-2026 [blackkcold](https://github.com/blackkcold) and contributors.
详见 [LICENSE](LICENSE)。

---

## 🌐 语言

- [English](README.md)
- **简体中文** — 本文件
- [繁體中文](README.zh-TW.md)
- [日本語](README.ja.md)
- [한국어](README.ko.md)
