# 搜索产出（Search Yield）

状态：已落地并实跑验收（2026-12-02）

## 现状（2026-12-02，本机 82 份有证据报告）

- 440 次搜索 / 293 条证据 = 0.67 条/次；standard 0.56，deep 0.81。
- standard 无缺口轮时 0.55 个读页/次搜索；deep 1.03。
- deep 31 份记录里 **没有一份跑过缺口轮**：计划 1 + 8 页抽取 4 + 合成保留 2 = 7，已经吃掉旧上限 8。
- 非种子证据中位：standard 3 条 / 2 个域名 / 时间线 3 节点；deep 5 / 5 / 4。
- 近 18 份 v3/v4 报告只有 3 份有评论内容。
- 角度覆盖此前用 `report.evidence.angle` 量，口径错了：覆盖判定在合并前的 candidates 上做，展示层一页一条会把一页的第二个角度折掉。

结论：搜索量已不是主成本，漏点在「缺口轮没预算」「搜了不读」「读了抽不干」。

## 改动

### P0 诊断（`ResearchRunDiagnostics.swift`）

每次成功运行写一行 counts-only JSONL 到 `Research/diagnostics.jsonl`，512 KB 轮转，写失败忽略。

字段：search / ai / pages / queriesPlanned / queriesCompleted / candidates / foldedRows / capDropped / gapAllowance / gapQueries / gapPages / targetedSearchHit / targetedGatedPages / targetedSelectedPages / angleCounts / timelineNodes / nonSeedTimelineNodes / contract。

`capDropped` 同时计入字符上限与抽取批次上限（deep 4 批 = 8 页），因为两者都会让已付费的页到不了抽取。

不含话题、URL、引文。目的：让「搜索→读页→引文→合同」每一步都能离线复算。

### P1 预算链（`ResearchPrompts.swift`、`ResearchPipeline.swift`）

- `DepthProfile` 新增 `gapPageCount`：quick 0 / 自动 standard 2 / 手动 standard 2 / deep 4。
- AI 上限改为公式：`1 + ceil(pageCount/2) + 2 + ceil(gapPageCount/2)`（deep 9，其余不变）。
- `gapQueryLimit` 以 `gapPageLimit` 封顶：发不出去的查询不再计入缺口额度。
- `gapPageBudget` 的硬上限从 `pageCount` 改为 `gapPageCount`，缺口轮不再借首轮的读页额度。

效果：deep 缺口轮第一次有 2 个 AI 调用 / 4 页预算；最坏搜索仍是 10，但缺口轮的查询和页数终于配平。

### P2 读前闸门（`ResearchPipeline.swift`）

- 全局 `isSectionPage`：只拒绝末段是明确栏目词（insights/news/tag/video…）或 `.pdf` 的 URL。对 293 条历史证据只误伤 2 条（0.7%），且两条本来就该拒。
- 没有把定向查询的 `isContentPath` 全局化：它会把 BBC `/simp`、新华社 `c.html` 一起杀掉（实测 17/293）。
- 同等相关桶内，snippet 含 ASCII 数字的页优先。只排序，不拒绝。
- 定向命中的域名优先仍然必须先过全部闸门。

### P3 第二波按需（`ResearchPipeline.swift`）

- `runSearchWaves` 增加 `stopWhen`，只在波与波之间判断，不取消已在途的 3 条并发。
- 条件：可用主机数 ≥ `pageCount`，且池里至少有一个一级/二级域名。
- 定向查询前置到第一波（index 1）：标准的第二波往往只有它，早停会把预留槽位整个吞掉。
- `method.queries` 只记实际派发的首轮查询（`reportedQueries`），首轮结束后 `plannedQueryCount` 按实际派发重算，记录不会出现「3 of 6」。

### P4 深度契约（`ResearchDepthContract.swift`，观察模式）

- 计数：非种子已核实引文、含 ASCII 数字的引文、非种子域名、角度覆盖（按**排除 seed 后**的 candidates，2 条事实/角度）、必须角度。seed 事实已经回答了读者的问题，不算扩展。
- 阈值：quick 2/1/1/1/1；standard 3/2/2/2/1；deep 5/3/3/3/2。
- 必须角度 = time / compare / structure 中该话题类型支持的；政治话题只要求 time。
- 只记录，不阻断：先校准一周。缺口角度的顺序本来就是 time→compare→structure→cause→next，契约与它一致。

### P5 定向精度（`ResearchSourceGuide.swift`、`ResearchPipeline.swift`、`ResearchPrompts.swift`）

- `Target` 增加 `language`；counterpointresearch.com 标为英文站，用计划里的英文主语，其余站点保持标题。
- `subject(in:)` 从 `site:` 查询还原主语，锚点按查询语言判断；中文标题不再拿去判英文页面。
- 事件锚点：定向命中必须共享一个非通用 bigram，否则拒。实测拒绝 counterpoint 的年度出货量预测（只共享「手机」）。
- `双11` / `双 11` 归一为 `双十一`，两种写法都能过锚点。
- 规划器提示：话题映射到英文站时，要求计划额外给出一条英文检索词，紧跟在事件本体之后（`promptVersion` 5）。
- 无英文主语时跳过定向槽位：中文 `site:` 查询打英文站是必失，跳过省一次搜索，而不是为一条注定失败的查询花掉槽位。
- 定向命中按 guided query 自己返回、且过全部闸门的 **gated URL** 计，不按域名：同一域名下普通查询命中的页不算命中。诊断同时记录 `targetedGatedPages` 与 `targetedSelectedPages`，让「返回了但没选」与「根本没返回」可区分。

## 与方案的偏差

- **deep 首轮查询数保持 6，没有降到 5**：本次真实运行模型只给了 5 条，降上限省不到任何请求，却可能少一个角度；降量交给 P3 的第二波按需。
- **P4 只观察不阻断**：按推荐先校准一周，避免多数报告多出一条 limitation。
- **P6 自动频次未动**：这是产品取舍（83% 的搜索来自自动 run），需要单独决定。

## 测试

新增 34 条：P5 16、P4 8、P0 2、P3 5、`reportedQueries` 3。全量 **2345 通过 / 0 失败 / 6 skipped**。唯一一次失败是 `ResearchReportReaderRenderingTests` 的渲染快照抖动，单独重跑与整轮重跑都通过；diff 不涉及视图代码。

## 实跑（2026-12-02，同一 topic / 同一条记录）

第一次（英文提示前）：search 6 / ai 6 / pages 8 / evidence 8 / domains 7 / tiers `{3:8}` / timeline 4；`gapAllowance=2`、`gapPages=4`、`gapQueries=0`；`targetedSearchHit=false`（计划无英文查询，中文 `site:` 查询打英文站未中）。合同 37 条候选 / 21 条含数字 / 7 域名 / 5 角度；诊断两处 bug 已修。

第二次（英文提示后）：search 6 / ai 6 / pages 7 / evidence 7 / domains 6 / tiers `{1:1, 3:6}` / timeline 5；`targetedSearchHit=true`，但当时按域名计，不能证明来自定向查询。合同 26 / 26 / 20 / 6 / 5 / 3。

第三次（复核修复后，最终）：search 6 / ai 6 / pages 8 / evidence 8 / domains 7 / tiers `{1:1, 3:7}` / timeline 5 / claims 5；`targetedGatedPages=2`、`targetedSelectedPages=1`、`targetedSearchHit=true`，tier-1 行是双 11 原文 “China Double 11 Smartphone Sales Drop 17% on Weak Demand”；`queriesPlanned=6`、`queriesCompleted=6`；合同 31 / 31 / 18 / 7 / 5 / 3、`unmet` 为空；`gapQueries=0`（覆盖已满）。

第三次为跑通临时把 `researchDailyTaskCap` 从 5 提到 10，跑完已恢复为 5（当日 ledger 已 6/5，仍处于用尽状态）。

## 验收

| 指标 | 11-27 基线 | 12-02 旧包 | 第三次（最终） |
|---|---|---|---|
| search | 9 | 6 | 6 |
| pages | 9 | 8 | 8 |
| evidence | 6 | 8 | 8 |
| domains | 4 | 7 | 7 |
| tiers | `{3:6}` | `{1:1, 3:7}` | `{1:1, 3:7}` |
| 非种子引文（展示） | 6 | 8 | 8 |
| 含数字引文（展示） | — | — | 5 |
| 时间线 / 主张 | 8 / — | 5 / 5 | 5 / 5 |
| 缺口轮 | 否 | 否 | 否（覆盖已满） |
| 定向命中 | — | 未证明 | 是（gated 2 / selected 1） |
| 候选层合同 | — | — | 31 引文 / 18 含数字 / 7 域名 / 5 角度，达标 |

读法：

- 搜索 6 次，与旧包相同，比 11-27 基线少 3 次；没有为了深度再加搜索。P3 的按需早停这次没有触发（6/6 全部派发），所以「更省」在本条话题上没有发生。
- 定向第一次真正可证明命中：guided query 自己返回 2 条过闸页，选中 1 条，且是双 11 原文；这同时验证了英文主语、前置槽位与 gated URL 口径。
- 信息扩展分两层：读者可见 8 条证据 / 7 域名 / 5 时间线 / 5 主张；候选层 31 条已核实引文 / 18 条含数字 / 5/5 角度。合同用候选层衡量抽取能力，不能当成读者可见的事实数。
- 缺口轮仍未运行，因为五个角度在首轮已全覆盖；P1 的预算（allowance 2 / pages 4）是保险，不是每次都会花。
- 一手来源只有 1 条（Counterpoint），未达到「≥2」的目标；另一条要等第二次定向或更强的发现，不在本次承诺内。

## 风险与回滚

- P1 每次 deep 多 1 次 AI 调用；若担心成本，只保留「查询数 ≤ 读页数」的联动即可。
- P3 早停条件严格（池满 + 一级/二级）；一个常量可关。
- P5 可能让定向查询经常不中，白丢一个槽位；缺口轮保持满额，不会连坐。
- 无 schema 变更；回滚只需 revert 代码。
