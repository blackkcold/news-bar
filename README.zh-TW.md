# NewsBar — Mac 選單列新聞聚合與 RSS 閱讀器

> 一款安靜的 macOS 選單列新聞聚合器 — 微博熱搜、B站熱搜、自訂 RSS，一目了然。

<p align="center">
  <strong>🌐 語言</strong> ·
  <a href="README.md">English</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="#-語言">繁體中文</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Swift-5.9-orange" alt="Swift 5.9">
  <img src="https://img.shields.io/badge/macOS-15.0%2B-blue" alt="macOS 15.0+">
  <img src="https://img.shields.io/badge/License-MITNC--1.0-green" alt="MITNC-1.0 License">
  <img src="https://img.shields.io/badge/Platforms-macOS-lightgrey" alt="Platforms: macOS">
</p>

**NewsBar** 是一款基於 SwiftUI 的**原生 macOS 選單列 / 狀態列新聞應用**。它將**微博熱搜**、**B站熱搜**與**你自己的 RSS 訂閱源**匯聚到一個安靜、一目瞭然的選單列面板中。可選**AI 智慧摘要**將一天的資訊噪音整理成帶引用的精讀簡報。

原生 SwiftUI / AppKit，內嵌 AI Core 搜尋與 Sparkle 更新。應用免費下載；選用的 AI 服務可能計費。原始碼可用（MITNC-1.0）。

---

## 閱讀場景

從選單列查看微博、B站熱榜與 RSS 訂閱，在 Dashboard 按來源閱讀；本機興趣排序可暫停或清除，參見[推薦說明](docs/recommendations-explained.zh-CN.md)。⌘K 先搜尋本機新聞、閱讀歷史與研究，使用者明確允許後才補充網頁。選用的 AI 摘要及線上研究可能將相關內容傳送給設定的服務商並計費。

本專案的正式下載來自 [blackkcold/news-bar Releases](https://github.com/blackkcold/news-bar/releases/latest)。開發者可參考[隔離 CLI 與測試](docs/agent-testing.md)。

---

## ✨ 功能特色

- **📚 閱讀研究與核驗提醒** — 從文章卡片或閱讀器側欄開啟可追溯報告；本機搜尋可查找報告與證據，臨時報告視窗可關閉且不遺失原閱讀位置。啟用提醒後，可從已核主張或更正通知進入對應報告／版本對照。
- **🔥 微博熱搜** — 即時微博熱搜話題
- **📺 B站熱搜** — B站熱門內容與熱搜
- **📡 自訂 RSS 訂閱** — 添加任意 RSS/Atom 源，完全可擴展
- **🤖 AI 摘要** — 一份共享的雙分類簡報（趨勢概覽 / 每日精選），同時服務於 Popup 與 Dashboard；帶引用的列點擊可開啟原文。**兩層智慧觸發**：常態以「距上次總結 ≥ 1 小時」為基準，識別到微博「爆」標籤話題時**立即觸發**總結，並強制將爆標籤話題納入【趨勢概覽】優先展示；爆標籤成功總結後 15 分鐘內不重複觸發。
- **📊 編輯式儀表板** — 響應式抬頭、共享 AI 簡報、重製的趨勢卡片，以及帶獨立重新整理操作的按來源 RSS 版面
- **⏱ 自適應智慧重新整理** — 啟動抓取 + 可見性感知的熱搜輪詢 + 自適應 RSS 節奏
- **🔄 自動更新** — 檢查 GitHub Releases，一鍵下載
- **🔐 安全儲存** — API Key 使用 AES-256-GCM 加密，綁定裝置
- **📰 復古報刊主題** — 可選 1960 年代編輯風設計：紙張紋理、磚紅點綴、方形剪報卡片、印刷風來源徽記
- **🪟 現代材質主題** — 原生 SwiftUI 材質外觀，搭配清晰的編輯式頁面抬頭
- **🌓 深色模式** — 淺色 / 深色 / 跟隨系統，即時切換
- **📦 原生應用** — SwiftUI / AppKit 與內嵌 SwiftPM 模組，無需獨立部署 AI Core 服務

---

## 📦 安裝

> [官方穩定版與下載入口](https://github.com/blackkcold/news-bar/releases/latest) · Apple 晶片 · macOS 15.0+

從 [Releases](https://github.com/blackkcold/news-bar/releases/latest) 下載最新 DMG，拖入 **Applications** 即可。

本 App 使用固定自簽憑證簽名（無 Apple Developer ID，未公證）。首次開啟如被 Gatekeeper 攔截，請到 **系統設定 → 隱私權與安全性 → 仍要打開**。之後所有版本由 Sparkle 原地升級，不再重複攔截。

> 需要 **macOS 15.0+**

## 🚀 使用說明

1. 點擊**選單列圖示**展開新聞面板
2. 點擊任意新聞條目在瀏覽器中開啟
3. **帶引用的 AI 摘要列**顯示常駐來源角標，點擊跳轉原文
4. 點擊頂部**檢查更新**手動檢查新版本
5. 點擊底部 ⚙️ 開啟設定，設定 RSS 源與 AI 摘要
6. 點擊 📊 開啟 **Dashboard** 檢視完整新聞：熱點趨勢卡片、AI 簡報面板，以及固定雙欄網格的按來源 RSS 區域
7. 在「設定 → 一般 → 主題」切換**現代材質**或**復古報刊**主題
8. 在設定面板底部結束

> Popup 與 Dashboard 複用全域重新整理後產生的一份詳細 AI 簡報。Popup 每類最多顯示兩條，Dashboard 顯示完整結果。Dashboard 另提供獨立的 AI 重新整理按鈕。

---

## 🤖 啟用 AI 摘要

設定 → **AI** 標籤頁：選擇 AI 供應商並填入 API Key。支援 **DeepSeek**、**MiniMax**、**OpenCode Go/Zen**、**Google AI Studio**、**Ollama Cloud**，以及**使用者自訂供應商**（端點、模型 ID、認證標頭）。

Popup 和 Dashboard 共用一個摘要長度預設（預設 360 字）與每日 AI 呼叫上限（預設 50，可選 20/50/100）。自動總結結合近 12/24 小時趨勢歷史，僅在顯著變化及冷卻條件滿足時重建；Dashboard 的 AI 按鈕仍可強制獨立重新整理摘要。

### 支援的 AI 供應商

| Provider | Endpoint | Models |
|---|---|---|
| DeepSeek | api.deepseek.com | deepseek-v4-flash, deepseek-v4-pro |
| MiniMax | api.minimaxi.com | MiniMax-M3, MiniMax-M2.7, MiniMax-M2.7-highspeed, MiniMax-M2.5, MiniMax-M2.5-highspeed, MiniMax-M2.1, MiniMax-M2.1-highspeed, MiniMax-M2 |
| OpenCode Go | opencode.ai/inference/go | deepseek-v4.1-flash, deepseek-v4-pro, ... |
| OpenCode Zen | opencode.ai/inference | deepseek-v4.1-flash, glm-5.3, kimi-k3, ... |
| Google AI Studio | generativelanguage.googleapis.com | gemini-3.6-flash, gemini-3.5-flash, gemini-3.5-flash-lite, gemini-3.1-flash-lite, gemini-3.1-pro-preview, gemini-3-flash-preview, gemini-2.5-pro, gemini-2.5-flash, gemini-2.5-flash-lite |
| Ollama Cloud | ollama.com | deepseek-v4-flash:cloud, deepseek-v4-pro:cloud, gpt-oss:20b-cloud, gpt-oss:120b-cloud, kimi-k3:cloud, minimax-m3:cloud, ... |
| Custom | 使用者自訂 | 自訂端點 / 模型 ID |

> **OpenCode Go** 使用 OpenCode Console 的 Go 訂閱 Key；舊 `open-code-go.aiizhi.com` 的 Key 已失效，請在 `opencode.ai/console → Go` 重新取得。

> **OpenCode Zen** 使用 OpenCode Console 的 API Key；舊 `open-code-zen.aiizhi.com` 的 Key 已失效。免費模型僅限 OpenCode 用戶端呼叫，NewsBar 只列出付費模型。

> **模型摺疊**：預設僅顯示各供應商的 DeepSeek 系模型（若有）；在「一般 → 開發者選項」開啟「顯示全部 AI 模型」可檢視該供應商全部官方模型。

---

## 🛠 開發

```bash
# 建置
swift build -c release --arch arm64

# 或使用官方打包腳本（建置 App + DMG）
bash scripts/build.sh
```

### 發布流程

```bash
# 1. 先在 release/vX.Y.Z 更新 version.txt 與 RELEASE_NOTES.md
swift test                    # 執行全量測試
bash scripts/build.sh         # 官方 App 與 DMG 打包
# 2. 向 main 提交 PR，等待必需 CI 通過後合併
git tag -a vX.Y.Z -m "vX.Y.Z — summary"
git push origin vX.Y.Z
bash scripts/release.sh       # GitHub Release + DMG/SHA256 上傳
```

完整的 PR、CI、合併、打標籤與驗證流程見 [docs/release-conventions.md](docs/release-conventions.md)。

---

## 📂 專案結構

```text
Sources/NewsBar/
├── main.swift              # 入口點、單實例檢查
├── AppDelegate.swift       # 狀態列、popover、視窗管理
├── Models/
│   ├── AIProvider.swift        # 多供應商 AI 定義
│   ├── NewsItem.swift          # 新聞條目模型（含微博熱搜標籤）
│   ├── NewsSource.swift        # 來源列舉（微博/B站/RSS）
│   ├── AppSettings.swift       # 使用者設定（Observable）
│   ├── CacheEntry.swift        # 快取條目
│   └── AppVersion.swift        # 版本號解析
├── Services/
│   ├── NewsOrchestrator.swift  # 核心協調器：重新整理、快取、共享 AI 狀態機
│   ├── Update/SparkleUpdater.swift # Sparkle 原地升級（EdDSA 校驗）
│   ├── WeiboHotService.swift   # 微博熱搜抓取
│   ├── BilibiliHotService.swift# B站熱搜抓取
│   ├── RSSService.swift        # RSS/Atom 解析
│   ├── AISummaryService.swift  # AI 摘要（多供應商）
│   ├── CacheManager.swift      # 檔案快取（actor）
│   ├── KeychainManager.swift   # 已棄用 — 僅用於一次性遷移
│   ├── EncryptedKeyStore.swift # AES-256-GCM 加密檔案儲存
│   ├── RateLimiter.swift       # 限速器（actor）
│   ├── RefreshLog.swift        # 重新整理日誌（actor，環形緩衝）
│   └── SecurityPolicies.swift  # URL/清洗/XML 安全
├── Views/
│   ├── MenuBar/                # 複用 popover 元件，緊湊共享 AI 簡報
│   ├── Settings/               # 設定視窗標籤頁
│   ├── Dashboard/              # Dashboard 視窗、完整 AI 簡報 + 按來源重新整理
│   └── Theme/                  # 現代材質 / 復古報刊原語
└── Extensions/
    ├── URLOpener.swift          # 安全 URL 開啟
    └── View+Glass.swift         # 玻璃效果 + 自適應配色
```

---

## ⚙️ 技術堆疊

- **Swift 5.9** + **SwiftUI** (macOS 15.0+)
- **AppKit**: NSStatusBar, NSPopover
- **AI APIs**: DeepSeek / MiniMax / OpenCode / Google AI Studio / Ollama Cloud / 自訂
- **儲存**: 加密檔案（AES-256-GCM, CryptoKit）、UserDefaults、檔案快取（actor）
- **內嵌依賴**：[AI Core Search](https://github.com/blackkcold/ai-core)（固定 SwiftPM 產品）與 Sparkle（更新）

---

## 🔗 相關連結

- [Releases](https://github.com/blackkcold/news-bar/releases/latest)
- [微博熱搜 API](https://s.weibo.com)
- [B站熱搜 API](https://www.bilibili.com)
- [DeepSeek Platform](https://platform.deepseek.com)
- [MiniMax Platform](https://platform.minimaxi.com)
- [Google AI Studio](https://aistudio.google.com)
- [Ollama Cloud](https://ollama.com)

---

## 📄 授權

本儲存庫原創專案內容採用 [MITNC-1.0](LICENSE)（`LicenseRef-MITNC-1.0`），屬於原始碼可用（source-available），並非 OSI 認可的開源授權。歷史版本與第三方或獨立授權素材保留原有授權。

© 2024-2026 [blackkcold](https://github.com/blackkcold) and contributors.
詳見 [LICENSE](LICENSE)。

---

## 🌐 語言

- [English](README.md)
- [简体中文](README.zh-CN.md)
- **繁體中文** — 本檔案
- [日本語](README.ja.md)
- [한국어](README.ko.md)
