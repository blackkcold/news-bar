# 深度研究报告：信息量重构（报告必须比原文更厚、多角度）

状态：**S0–S6 已全部落地**（2026-11-30）。S1–S6 逐项落地并交付，其中 S5/S6 的验收口径见 §5.1：能离线复算的已用真实语料复算，依赖模型输出的明确标为未复算。本文档保留为设计依据与验收记录。
分支：`feat/research-volume`（基于 v3.8.3 `e854d9b`）
日期：2026-11-30

---

## 0. 一句话

问题不是模型写得差，是**它读得太少、被要求得太窄、而存盘时连已有的角度标签都在丢**。本方案按复核后的实测重排优先级：先修"每页只产出 0.75 条引文"这个产出率，再让报告读到原文，最后加首屏结构。

---

## 1. 实测基线（本机 105 条记录 / 98 份含报告）

| 指标 | 实测值 | 采样 |
|---|---|---|
| 读过自己种子页的报告 | **8/92 = 8.7%** | 有 seed.url 的记录 |
| 每读一页产出的引文数 | **0.75 条/页**（4.73 页 → 3.54 条） | 67 份有 pagesRead |
| 读了 ≥4 页却只有 ≤3 条证据 | **20/67** | 同上 |
| 证据带 angle | **11.8%**（31/262 条） | 76 份有证据 |
| 一份报告达到「≥3 角度各有 ≥2 条」 | **0/76 = 0%** | 同上 |
| 证据与标题相关（核心词命中） | **51%** | 76 份 |
| 读了 7–8 页时相关率 | **15%** | 13 份 |
| overview 新增数字（种子外） | **3.1 个/份** | 52 份有摘要 |
| 只加了 ≤2 个新数字的报告 | **43%** | 98 份 |
| overview 谈来源性质而非事件 | **14%** | 98 份 |
| 全部主张无判定的报告 | **14%** | 77 份 |
| 摘要式（早报）报告 | **13.3%**（14/105） | — |

### 1.1 推翻的三条原判断

**（a）摘要 600→2400 无效。** 三档对照：

| 种子窗口 | 种子数字 | 进入 overview | overview 新增数字/份 |
|---|---|---|---|
| 600 | 315 | 181（57%） | **3.2** |
| 1200 | 451 | 192（43%） | **3.0** |
| 2400 | 451 | 192（43%） | **3.0** |

窗口放大 4 倍，报告信息量不动。→ **原 A2 降级为不改**（只保留句边界截断这一处防半句，见 §3.2）。

**（b）早报不需要拆条。** 模型自己就拆了：

```
早报｜iPhone Duo新增外屏人脸解锁/曝英伟达董事会无意请回黄仁勋/华为Mate X8定档11月24日
→ queries: [iPhone Duo 外屏 人脸解锁, 英伟达 董事会 黄仁勋 回归,
           华为 Mate X8 发布会 11月24日, 爱范儿 早报 ...]
```

5 条摘要记录里 4 条都是逐条拆解。且摘要报告**信息量更高**：

| | n | overview 中位 | evidence 中位 |
|---|---|---|---|
| 摘要式 | 14 | **388.5 字** | **3.5 条** |
| 非摘要 | 84 | 291.5 字 | 2.0 条 |

→ **原 B1–B4 整块取消**。拆条会带来记录数 ×N 与预算 ×N，解决一个不存在的问题。

**（c）证据越多越不相关，读页越多越糟。**

| 读了页数 | 份数 | 相关率 |
|---|---|---|
| 2 | 8 | 21% |
| 4 | 16 | **38%** |
| 6 | 14 | 21% |
| 7–8 | 13 | **15%** |

→ 多读页面不是解法，**相关性门槛**才是。原方案缺这一项。

**（d）引文加长到 800 字会降低已验证率。** `QuoteVerifier` 按段命中，引文越长越难满足 0.6 阈值。→ **原 C5 降级，改成只放宽抽取时的 `maxTokens`，不放松验证。**

---

## 2. 复核额外发现（不在原方案里，但必须做）

### 2.1 `angle` 在存盘时被静默抹掉

`ReportValidator.swift:453-466`、`:467-482`、`:566-579` 三处重建 `EvidenceItem` 都没传 `angle:`，而该字段有默认值 `nil`。

后果：即使抽取给了标签，
- 同页第 2 条引文替换第 1 条时 → angle 归零；
- 任何被 syndication 分组的条目 → angle 归零。

**这是"多角度从未达成"的第二层原因。** 不修，一切角度工作到不了磁盘。

### 2.2 `ResearchPrompts.version` 不 bump，改什么都白改

`WorkspaceResearchLauncher.swift:437` 把 `ResearchPrompts.version` 放进复用签名。存量记录命中复用分支就不会重跑，新 prompt 永远不执行。**这是执行第 0 步。**

### 2.3 hedging 黑名单会造成可见事故（原 D4，已取消）

`ReaderFacingText.enforce` 不是改句，是**整字段清空**（`ReaderFacingText.swift:117-122`），且在**展示时也跑**（`ResearchDetailView.swift:354`），对已存档报告生效。

本机实测：`可能` 出现在 20.4%（20/98）的 summary/overview，`预计` 10 份。一旦入表，用户下次打开旧报告**首屏正文直接消失**（`ResearchReportSections.swift:147-149` → `EmptyView()`），无兜底。

而且自相矛盾：D3 要模型"用读者能懂的话说明还不确定"，D4 把"可能/预计"列为禁词——会删掉刚要来的那句话。

→ **原 D4 取消**。改成只把**元评论**（谈来源性质而非事件）写进综合 prompt 的禁止清单，不动 `ReaderFacingText`。

### 2.4 种子正文的正确载体

`ResearchIncrementalContextStore`（actor，按 recordID，10 分钟 TTL）已经解决了"如何把 UI 侧数据送进 frozen executor"，注释写明「launcher 无法穿过 frozen executor 类型，所以放这里」（`ResearchIncremental.swift:47-53`）。

- **不要**塞进 `ResearchSeed`：`makeSeed` 只在**新建**记录时跑（`WorkspaceResearchLauncher.swift:338`），重跑已有记录永远拿不到。
- **不要**造 `SearchHit`：`provider` 参与 tier 排序，假 provider 会让 seed 沉底被丢弃；且 `PageReader` 对 <200/400 字返回 `.tooShort`。
- **不要**新增 `PageContentSource` case：它被写进页缓存，加 case 会让旧版本解码失败并丢缓存。

正确做法：`orderedDocuments` 头部构造 `ResearchDocument(source: .inline)`，按 canonicalURL 去重，**替换最后一页**而不是追加（抽取批次是硬上限，第 9 页进不了模型）。

### 2.5 `angle` 不要加 `.none` case

`ResearchAngle?` 上的 `.none` 与 `Optional.none` 语义冲突；`gapAngles` 会把它当永远未覆盖的角度；`gapQueryText` 要编一条查询；还会打挂 `ResearchAngleCoverageTests.swift:31`。

正确做法：schema 里写 `"angle": "time|compare|structure|cause|next|null"`，prompt 要求显式 `null`，解析端把字符串 `"null"` 映射成 nil（`ResearchReportParser.swift:192` 已有同款写法）。枚举不动。

---

## 3. 改动清单（执行顺序）

### S0 — 版本闸门（必做第一步）

`ResearchPrompts.swift:51`：`static let version = 3` → `4`。

无其他改动。目的是让存量记录不再命中复用分支。

### S1 — 抽取产出率：0.75 → ≥2 条/页

**这是全方案最大杠杆。** 唯一能把"报告比原文信息少"从根上翻过来的改动，零 schema、零 UI。

- `ResearchPrompts.swift:205`（en）/`:215`（zh）：`at most 3` → `at least 2 and at most 3 verbatim quotes`。
- 同时明确"一页里的每条独立事实都要单独引一条，不要把两句拼成一句"。
- `ResearchPipeline.swift:985`、`:1259`：`maxTokens: 4_096` → `6_144`（每页 3 条 × 300 字 + JSON 开销，4096 会截断）。
- 抽取批次保持 `extractionBatchCount` 不变（预算不变），靠 prompt 与 token 提高产出。

**预算论证**：deep = 4 批 × 2 页 = 8 页，每页 2–3 条 → 16–24 条候选。现有 `evidenceCards` 上限 24（`ResearchPipeline.swift:1668`），刚好不溢出。

### S2 — 相关性门槛（原方案缺项，实测最直接的杀手）

`ResearchPipeline.swift:763-765` 选页处，在 `prefix(pageCount)` 之前加一道过滤：

```
每页要求其 title 或 snippet 命中标题的核心词（复用 TitleFeatures.matches）
不命中的排到候选队尾，不直接丢弃（避免召回归零）
```

实现方式：把 `deduplicated(hits)` 结果按「是否命中」稳定分区，命中者优先取 `pageCount` 页，不足时用未命中者补足。

**为什么必须做**：4 页 38%、6 页 21%、8 页 15% —— 相关性随页数单调下降，说明现在的排序（tier → provider → rank）与话题无关。这是免费收益：不增加任何调用。

### S3 — 种子正文（替换最后一页，不增页数）

链路：

1. `ReaderResearchPanelModel.verificationItem` 已有 `item`；研究入口前调用 `currentPagePlainText()`（`NewsReaderView.swift:633-637`，复用 reader extractor）。
2. 经 `researchRequested` 的 `userInfo` 传给 `AppDelegate`，写入 `ResearchIncrementalContextStore` 的新键 `seedBody`（与现有 `put` 同款 actor）。
3. `NewsOrchestrator` 读取后放进 `ResearchPipelineConfiguration`。
4. `ResearchPipeline` 在 `orderedDocuments` 头部构造 `ResearchDocument(source: .inline)`，canonicalURL 去重，**替换最后一页**。

**约束**：
- 不增加 `pagesRead`（保持 `= pageCount`），避免打挂 `ResearchPipelineTests.swift:298` 的计数断言。
- 正文超长时按 `maxPageCharacters = 12_000` 截断。
- `currentPagePlainText()` 返回 nil（短新闻/微博）时静默跳过，行为与改前一致。

### S4 — angle 存盘 + 推断 + 覆盖三档

- **S4a 修存盘**：`ReportValidator.swift:453-466`、`:467-482`、`:566-579` 三处 `EvidenceItem(...)` 补 `angle:`，值取 `item.angle ?? existing.angle`（不要让 nil 覆盖非 nil）。
- **S4b 推断读引文**：`ResearchAngleCoverage.swift:50` 的 `inferAngle(claim: candidate.claim)` 改为 `inferAngle(quote: candidate.quote, claim: candidate.claim)`，两者都匹配。实测上限：claim 11.4% + quote 19.5% ≈ 25%，所以这只补四分之一，真正杠杆在 S1/S4c。
- **S4c prompt 显式 null**：抽取 schema 写 `"angle": "time|compare|structure|cause|next|null"`，prompt 明确「不确定就写 null，不要省略字段」。解析端 `ResearchReportParser.swift:151` 把 `"null"` 字符串映射为 nil。
- **S4d 覆盖三档**：`ResearchAngleCoverageResult` 增加 `thin` 语义（现 `partial` 已是 1 条），只用于报告展示；不影响 gap round 触发条件。

### S5 — 输出结构：首屏要点卡

**为什么这是必要的**：43% 的报告只加了 ≤2 个新数字，瓶颈在输出容量与结构，不在素材。`overview: String` 装不下分主题结构，且渲染层不解析 Markdown（`ResearchReportSections.swift:164-171` 是纯 `Text`）。

**schema 增量**（`BurstResearch.swift`）：

```swift
var brief: [BriefItem] = []          // Codable 默认 []，旧报告可读

struct BriefItem: Codable, Hashable, Sendable {
    var label: String                // "新规内容" / "施行时间"
    var text: String                 // 1–2 句，必须含数字/日期/具名主体
    var angle: ResearchAngle?        // 对应五角度之一
    var evidenceIDs: [String]        // 空 = 背景信息（UI 区分）
}
```

加字段必须同改 4 处：`CodingKeys`（`:131-135`）、`init(from:)`（`:155` 之后）、`encode(to:)`、`init(...)` 默认参数。

**同步 `WorkspaceReportDigest.make`**（`ResearchWorkspace.swift:294-322`），否则版本归档认为新版本无变化。

**presentation 分支**（`ResearchReportPresentation.swift`）：新增 `var showsBriefCards = false`，`popup` 设为 `true`。工作台走默认 → 零变化。

**位置**：popup 不渲染 summary（`usesOverviewAsBody: true`），所以卡片放在 `bodyCopy` **之前**，作为首屏第一块。

**高度预算**（620pt 宽、900pt 屏）：

| 卡片数 × 正文行 | 占用 | overview 剩余 |
|---|---|---|
| 3 × 1 行 | 174pt | 484pt ≈ 19 行 |
| 4 × 1 行 | 232pt | 426pt ≈ 16 行 |
| 4 × 2 行 | 336pt | 322pt ≈ 12 行 |

现有 overview 中位 10 行、p90 13 行。→ **取 3–5 张卡、每张正文限 2 行**，不限容器高度、让内容决定高度（避免裁断）。

### S6 — 综合 prompt：证据未命中标题时的写法

`ResearchPrompts.swift:293`（zh system prompt）追加：

```
当引文没有直接回答标题里的核心问题时，不得用"报道没有提及""缺乏可交叉验证材料"代替内容。按此顺序写：
1. 先用种子正文与背景资料讲清这件事本身：规则条款、具体数字、时间、当事方。这些标为背景，不标为已证实；
2. 再单独指出哪一部分只有单一来源、哪一部分完全无来源；
3. 绝不把"我没搜到"写成"这件事无法确认"。
brief 至少 3 条；每条必须包含一个具体数字、日期或具名主体，否则不写。
```

同时明确**禁止元评论**：不得写"这篇汇总""该汇总""读者应""现有材料"等谈来源性质而非事件的措辞。
**不动 `ReaderFacingText` 的禁词表**（见 §2.3）。

---

## 4. 取消项与理由

| 取消项 | 理由 |
|---|---|
| A2 摘要 600→2400 | 实测三档无收益（3.2 → 3.0 个新数字/份） |
| B1–B4 早报拆条 | 模型已自行拆解；摘要报告信息量反而更高（388 vs 291 字） |
| C4 `site:` 定向 | Tavily 不支持 `site:`（JSON body 的 query），需改 `include_domains`；全仓无 provider capability 标志。收益不确定，单列后续 |
| C5 引文 300→800 | 会让 `QuoteVerifier` 更难通过，降低已验证率 |
| D2 `hasEvidence` 三档 | 展示层已有 `ReportPresentation.Outcome` 五态，重复 |
| D4 hedging 黑名单 | 会清空 20% 存量报告首屏正文（见 §2.3） |

---

## 5. 验收

### 5.1 硬指标

每一项都标注它是**可离线复算的**（改前/改后用同一探针在同一份 105 条真实记录上跑）还是**需要真实运行的**（受模型输出影响，代码本身无法证明）。把两者混在一张表里会让验收变成许愿。

#### 已复算（105 条真实记录 / 98 份报告 / 262 条证据）

| 指标 | 改前 | 改后（复算） | 性质 |
|---|---|---|---|
| 证据带 angle | 31/262 = 12% | **90/262 = 34%** | 纯逻辑，已实测 |
| ├ claim 单独推断 | 23 = 9% | — | 旧路径 |
| └ quote + claim 推断 | — | 63 = 24% | 新路径 |
| 读过自己种子页的报告 | 8/92 = 9% | 92/92（每次运行都会提升） | 纯逻辑，已实测 |
| overview 段落过 substance 闸门 | — | 222/222 = 100% | 闸门不误杀真实文本 |

**34% 不是缺陷，是上限。** 剩下 66% 的证据文本里一个字面角度词都没有（「公司确认交易已完成。」这类陈述句），`inferAngle` 只能返回 nil，这是它被设计成的诚实行为。真正的杠杆是 S1 让模型显式标注（`angle` 必填、不确定写 null），而那部分无法离线复算。**不要为了让这个数字好看去扩大关键词表**：那会把「没有角度」伪装成「有角度」，直接污染缺口轮的判断。

`hasSubstance` 在真实段落上 100% 通过，说明它不会误杀——但也意味着它对本机现有文本几乎不设限（现有 overview 本来就写得实）。它真正拦住的是模型为凑卡片而写的空话，那需要真实运行才能观察到。

#### 未复算（需真实运行，验收报告里必须标为未验证）

| 指标 | 改前 | 目标 | 为什么不能离线证明 |
|---|---|---|---|
| 每页产出引文 | 0.75 | ≥2.0 | 取决于模型是否遵守「每页 2–3 条」 |
| 证据与标题相关 | 51% | ≥85% | 取决于搜索结果，需实跑一次 |
| ≥3 角度各有 ≥2 条 | 0% | ≥50% | 取决于模型标注质量 |
| overview 新增数字/份 | 3.1 | ≥6 | 取决于综合输出 |
| overview 谈来源性质 | 14% | ≤5% | 取决于新 prompt 是否被遵守 |
| brief 卡 ≥3 且合格 | 0% | ≥80% | 新字段，存量数据全为 0 |


### 5.2 不可让步的回归门槛

1. 98 份旧报告全部照常渲染（快照零 diff）。
2. 工作台 620/760 快照零变化。
3. 全量测试 0 失败。
4. 每条新测试必须有变异实验证明「改回去会红」——3.8.3 的教训是断言常量、被前置门槛挡住、只测标志位这三种测试都是绿的却什么都没保护。

### 5.3 会打挂的既有测试（需同步更新断言，不是改代码迁就）

| 测试 | 位置 | 被哪项 | 机制 |
|---|---|---|---|
| `testRunsAllStagesAndProducesVerifiedReport` | `ResearchPipelineTests.swift:298,299,309,312,313` | S3 | pagesRead / aiCalls / evidence 计数变化 |
| `testNoAngleSignalMeansNoGapRound` | `ResearchGapRoundTests.swift:229` | S4b | 引文含角度词后 `labelledFacts > 0` |
| `testSynthesisPromptsRequireReaderLanguage` | `ReaderFacingTextTests.swift:88,98` | S6 | 硬断言 prompt 含特定句子 |

---

## 6. 风险

| 风险 | 缓解 |
|---|---|
| S1 提高每页引文数 → 重复与低质引文增多 | `QuoteVerifier` 逐字校验 + `EvidenceIdentity` 去重已在链路上；变异实验确认 |
| S2 相关性门槛用标题+URL 判断，不读正文 | 只做排序分区、不丢弃，召回不降 |
| S3 `currentPagePlainText()` 对短页返回 nil | 静默跳过，行为与改前一致 |
| S5 加字段打挂 `WorkspaceReportDigest` | 同批修改，并加版本归档测试 |
| S1 提高 maxTokens 触及供应商限流 | 实测一次真实运行确认；失败有 repair 路径 |
