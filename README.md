# NewsBar — native macOS menu bar news and RSS reader

> A quiet macOS menu bar news aggregator — Weibo trending, Bilibili trending, and custom RSS feeds, all at a glance.

<p align="center">
  <strong>🌐 Languages</strong> ·
  <a href="#-languages">English</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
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

**NewsBar** is a **native macOS menu bar / status bar news app** built with SwiftUI. It brings **Weibo trending**, **Bilibili trending**, and your own **RSS feeds** together into one quiet, glanceable menu bar panel. Optional **AI-powered summaries** turn the day's noise into a curated briefing with citations.

Native SwiftUI/AppKit, with embedded AI Core search and Sparkle updates. Free to download; optional AI providers may charge for requests. Source-available under MITNC-1.0.

---

## Start with your reading workflow

- **Chinese trends in the macOS menu bar:** check Weibo hot search and Bilibili popular topics together, then open the original source instead of switching websites.
- **Personal RSS and Atom reader on Mac:** add your subscriptions, open the Dashboard for source-by-source reading and use local interest ranking. Pause learning or clear your profile when needed; see [how recommendations work](docs/recommendations-explained.md).
- **Article search and research briefing:** use ⌘K to find locally stored news, reading history and research first. Enable online search explicitly when needed; optional AI summaries show source links and research reports retain evidence.

Learning and ranking are handled on the Mac. Online search, configured AI summary providers and research you request may send relevant content to external services and incur provider charges; the [privacy and recommendation guide](docs/recommendations-explained.md#data-and-privacy) explains the boundaries.

For this particular NewsBar project use the download in [blackkcold/news-bar Releases](https://github.com/blackkcold/news-bar/releases/latest) and verify signing information there. Developers and coding agents can use the [isolated CLI and test guide](docs/agent-testing.md); the packaged app uses an embedded AI Core search library, not a separately installed Python server.

---

## ✨ Features

- **📚 Research Reading & Verified Alerts** — Open traceable research from article cards or the reader sidebar, search reports and evidence locally, and use a closable report view without losing your reading position. Optional notifications link verified claims and corrections to the relevant report or version comparison.
- **🔥 Weibo Trending** — Real-time Weibo hot search topics
- **📺 Bilibili Trending** — Bilibili popular & trending content
- **📡 Custom RSS Feeds** — Add any RSS/Atom source; fully extensible
- **🔎 Research Workspace** — One subject-centric window for topics, events, evidence and versioned reports; RSS-only update checks, followed-topic lead collection, automatic local linking and coordinated notifications. **Monitoring itself never starts AI or search**; only an explicit research action or an automatic rule you enabled runs the research pipeline.
- **🗞️ News Event Monitor** — Organise existing RSS, trend and research items into traceable events with evidence, timelines and conflict status. Follow-up checks use enabled RSS feeds only; they do not launch web-wide searches or additional AI/search requests.
- **🤖 AI Summary** — One shared dual-category briefing (Trend Overview / Daily Essentials) served across Popup and Dashboard; cited rows open the original source. **Two-layer smart triggering**: a regular 1-hour baseline, plus an **immediate trigger when a Weibo "爆" (burst) label appears**, which forces the burst topic into the Trend Overview and prioritises it. Burst summaries are throttled to once per 15 minutes.
- **📊 Editorial Dashboard** — Responsive masthead, shared AI briefing, redesigned trend cards, and per-source RSS layout with individual refresh actions
- **⏱ Adaptive Smart Refresh** — Startup fetch + visibility-aware hot-trend polling + adaptive RSS cadence
- **🔄 Auto Update** — Check GitHub Releases, one-click download
- **🔐 Secure Storage** — API Key encrypted with AES-256-GCM, machine-bound
- **📰 Retro Editorial Theme** — Optional 1960s editorial design with paper texture, brick-red accents, square clipping cards, and print-style source marks
- **🪟 Modern Material Theme** — Native SwiftUI material appearance with clear editorial page headings
- **🌓 Dark Mode** — Light / Dark / System auto, real-time switching
- **📦 Native app** — SwiftUI/AppKit with embedded SwiftPM libraries; no separate AI Core service required

---

## 📦 Install

> [Official stable release and download](https://github.com/blackkcold/news-bar/releases/latest) · Apple silicon · macOS 15.0+

Download the latest DMG from [Releases](https://github.com/blackkcold/news-bar/releases/latest) and drag it to **Applications**.

NewsBar is signed with a fixed self-signed certificate (no Apple Developer ID, not notarized). If Gatekeeper blocks the first launch, choose **System Settings → Privacy & Security → Open Anyway**. Every later version updates in place through Sparkle.

> Requires **macOS 15.0+**

## 🚀 Usage

1. Click the **menu bar icon** to expand the news panel
2. Click any news item to open it in your browser
3. **Cited AI summary rows** show a persistent source badge; click to open the original
4. Click **Check Update** at the top to manually check for new versions
5. Click ⚙️ at the bottom to open Settings and configure RSS sources and AI
6. Click 📊 to open the **Dashboard** for the full news view: hot-trend cards, the AI briefing panel, and a per-source RSS region in a fixed two-column grid
7. Choose **Modern Material** or **Retro Editorial** under Settings → General → Theme
8. Quit from the bottom of the Settings panel

> Popup and Dashboard reuse one detailed AI briefing generated after a global refresh. Popup shows at most two rows per category; Dashboard shows the full result. The Dashboard also provides an independent AI refresh button.

---

## 🤖 Enable AI Summary

Settings → **AI** → **Connection**: pick a provider and enter your API Key. Supported providers: **DeepSeek**, **MiniMax**, **OpenCode Go/Zen**, **Google AI Studio**, **Ollama Cloud**, plus **user-defined custom providers** (endpoint, model IDs, auth header).

Popup and Dashboard share one summary length preset (default 360 words) and one daily request cap (default 50, configurable 20/50/100). Automatic summaries use 12/24-hour trend history and only regenerate after meaningful changes and cooldown checks; the Dashboard AI button still forces an independent summary regeneration.

Settings → **AI** → **Usage & limits** also opens the OpenCode price list: Go, Go Plus, Teams and Zen, with every model's input, output and cache-read price and the documented monthly allowance per plan. It is a static reference generated from the official catalog — opening it makes no request.

### Supported AI Providers

| Provider | Endpoint | Models |
|---|---|---|
| DeepSeek | api.deepseek.com | deepseek-v4-flash, deepseek-v4-pro |
| MiniMax | api.minimaxi.com | MiniMax-M3, MiniMax-M2.7, MiniMax-M2.7-highspeed, MiniMax-M2.5, MiniMax-M2.5-highspeed, MiniMax-M2.1, MiniMax-M2.1-highspeed, MiniMax-M2 |
| OpenCode Go | opencode.ai/inference/go | deepseek-v4.1-flash, deepseek-v4-pro, ... |
| OpenCode Zen | opencode.ai/inference | deepseek-v4.1-flash, glm-5.3, kimi-k3, ... |
| Google AI Studio | generativelanguage.googleapis.com | gemini-3.6-flash, gemini-3.5-flash, gemini-3.5-flash-lite, gemini-3.1-flash-lite, gemini-3.1-pro-preview, gemini-3-flash-preview, gemini-2.5-pro, gemini-2.5-flash, gemini-2.5-flash-lite |
| Ollama Cloud | ollama.com | deepseek-v4-flash:cloud, deepseek-v4-pro:cloud, gpt-oss:20b-cloud, gpt-oss:120b-cloud, kimi-k3:cloud, minimax-m3:cloud, ... |
| Custom | Your own | Custom endpoint / model IDs |

> **OpenCode Go** uses the Go subscription key from OpenCode Console. Keys issued for the retired `open-code-go.aiizhi.com` endpoint are not valid; reissue at `opencode.ai/console → Go`.

> **OpenCode Zen** uses a Console API key. Keys issued for the retired `open-code-zen.aiizhi.com` endpoint are not valid; free models are available only inside OpenCode, so NewsBar lists paid models only.

> **Model folding**: by default only DeepSeek-family models are shown for each provider (where available); enable **Show All AI Models** under General → Developer Options to see the full official model list.

---

## 🛠 Develop

```bash
# Build
swift build -c release --arch arm64

# Or use the official packaging script (builds app + DMG)
bash scripts/build.sh

# Local verification app only (no DMG; output: release/<version>/NewsBar.app)
bash scripts/package-local.sh
```

### Release Workflow

```bash
# 1. Update version.txt and RELEASE_NOTES.md on release/vX.Y.Z first
swift test                    # Run the full test suite
bash scripts/build.sh         # Official app + DMG packaging
# 2. Open a PR to main, wait for required CI, then merge
git tag -a vX.Y.Z -m "vX.Y.Z — summary"
git push origin vX.Y.Z
bash scripts/release.sh       # GitHub Release + DMG/SHA256 upload
```

See [docs/release-conventions.md](docs/release-conventions.md) for the complete PR, CI, merge, tagging and verification workflow.

Background checks that open no window and leave a running copy untouched: see [docs/agent-testing.md](docs/agent-testing.md).

---

## 📂 Project Structure

```text
Sources/NewsBar/
├── main.swift              # Entry point, single-instance check
├── AppDelegate.swift       # Status bar, popover, window management
├── Models/
│   ├── AIProvider.swift        # Multi-provider AI definitions
│   ├── NewsItem.swift          # News item model (incl. Weibo hot label)
│   ├── NewsSource.swift        # Source enum (Weibo/Bilibili/RSS)
│   ├── AppSettings.swift       # User settings (Observable)
│   ├── CacheEntry.swift        # Cache entry
│   └── AppVersion.swift        # App version resolution
├── Services/
│   ├── NewsOrchestrator.swift  # Core coordinator: refresh, cache, shared AI state machine
│   ├── Update/SparkleUpdater.swift # Sparkle in-place updates (EdDSA)
│   ├── WeiboHotService.swift   # Weibo trending fetcher
│   ├── BilibiliHotService.swift# Bilibili trending fetcher
│   ├── RSSService.swift        # RSS/Atom parser
│   ├── AISummaryService.swift  # AI summary (multi-provider)
│   ├── CacheManager.swift      # File cache (actor)
│   ├── KeychainManager.swift   # Deprecated — retained for one-time migration only
│   ├── EncryptedKeyStore.swift # AES-256-GCM encrypted file storage
│   ├── RateLimiter.swift       # Rate limiter (actor)
│   ├── RefreshLog.swift        # Refresh log (actor, ring buffer)
│   └── SecurityPolicies.swift  # URL/sanitize/XML safety
├── Views/
│   ├── MenuBar/                # Popover components with compact shared AI briefing
│   ├── Settings/               # Settings window panes (sidebar groups)
│   ├── Dashboard/              # Dashboard window, full AI briefing + per-source refresh
│   └── Theme/                  # Modern Material / Retro Editorial primitives
└── Extensions/
    ├── URLOpener.swift          # Safe URL opening
    └── View+Glass.swift         # Glass effect + adaptive color scheme
```

---

## ⚙️ Tech Stack

- **Swift 5.9** + **SwiftUI** (macOS 15.0+)
- **AppKit**: NSStatusBar, NSPopover
- **AI APIs**: DeepSeek / MiniMax / OpenCode / Google AI Studio / Ollama Cloud / Custom
- **Storage**: Encrypted file (AES-256-GCM, CryptoKit), UserDefaults, file-based cache (actor)
- **Embedded dependencies**: [AI Core Search](https://github.com/blackkcold/ai-core) (pinned SwiftPM product) and Sparkle (updates)

---

## 🔗 Related Links

- [How NewsBar recommends](docs/recommendations-explained.md) — local interests, ranking process and privacy
- [Releases](https://github.com/blackkcold/news-bar/releases/latest)
- [Weibo Trending API](https://s.weibo.com)
- [Bilibili Trending API](https://www.bilibili.com)
- [DeepSeek Platform](https://platform.deepseek.com)
- [MiniMax Platform](https://platform.minimaxi.com)
- [Google AI Studio](https://aistudio.google.com)
- [Ollama Cloud](https://ollama.com)

---

## 📄 License

The repository's original project material is available under [MITNC-1.0](LICENSE) (`LicenseRef-MITNC-1.0`), a source-available license, not OSI-approved open source. Earlier releases retain their original licenses; third-party components and independently licensed material retain their own terms.

© 2024-2026 [blackkcold](https://github.com/blackkcold) and contributors.
See [LICENSE](LICENSE) for details.

---

## 🌐 Languages

- **English** — this file
- [简体中文](README.zh-CN.md)
- [繁體中文](README.zh-TW.md)
- [日本語](README.ja.md)
- [한국어](README.ko.md)
