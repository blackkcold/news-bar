# 信源定向（Source Targeting）

状态：已落地并实跑验收（2026-12-02）；search 与域名达标，一手证据与角度覆盖未达标，结论见「验收」

## 现状

实测（2026-12-02，本机 109 份记录）：

- 35 天 792 次 Firecrawl 请求，83% 来自自动兴趣研究；自动路径只消耗 search，抓页走直连 HTTPS。
- 80 份有证据的报告共 284 条证据，一级+二级仅 53 条（18.7%）。
- 出现最多的五个域名全是门户转载：搜狐 37、凤凰 25、新浪 15、东方财富 11、网易 10。
- 49% 的报告单域名占 ≥50%，10 份全部来自单域名；同域名重复 32/284。

结论：请求量不是主因，「买到的是同一份信息的转载」才是。引擎只做事后分级（`SourceTierCatalog`），没有事前定向。

Firecrawl 的 `site:` 行为已实测（2026-12-02）：

- `site:counterpointresearch.com 双十一 智能手机 销量` → 8/8 命中该域。
- `site:stats.gov.cn 社会消费品零售总额 最新` → 6/6 为该域月度数据页。
- `site:counterpointresearch.com 金正恩 抵达 北京` → 0 条（本次）；但同域返回首页、栏目页、作者页的情况在 counterpoint 那次里出现 3 条。**域名过滤不能替代话题过滤。**

## 改动

### 1. `Sources/NewsBar/Services/Research/ResearchSourceGuide.swift`（新增）

一张静态表：话题关键词 → 1 个 publisher。只收录 2026-12-02 实测返回过相关内容的 7 个域名：

| 关键词类 | 域名 | 给什么 |
|---|---|---|
| 外交（访华/会谈/外交部/关税/制裁…） | fmprc.gov.cn | 会谈全文与记者会原话 |
| 统计（统计局/社零/CPI/GDP/海关…） | stats.gov.cn | 月度与季度统计表 |
| 商务（商务部/反倾销/以旧换新…） | mofcom.gov.cn | 发布会与商务数据 |
| 手机（手机/出货量/激活量/份额…） | counterpointresearch.com | 出货与份额 |
| 政策（国务院/国常会/发改委/补贴…） | gov.cn | 政策与发布会 |
| 票房（票房/排片/观影人次…） | piaofang.maoyan.com | 票房与排片 |
| 消费电子发布（发布会/苹果/华为/召回…） | ithome.com | 厂商声明与售后变更 |

规则（都有对应测试）：

- 首个关键词命中优先（`rules` 顺序即优先级，`ResearchSourceGuide.swift:108`）。
- 无命中返回 nil，模型查询原样保留——不认识的话题不猜 publisher。
- 查询形态 `site:<domain> <标题前 28 字>`，只截断不改写：结果会被当成「读者问的那件事」引用，注入词等于替读者改问题。
- `isEnabled`（`ResearchSourceGuide.swift:45`）是总开关，关掉即完全回到定向前的行为。

明确不入表，理由写进代码注释：

- `cninfo.com.cn`：公告是 PDF，`PageReader` 无 PDF 分支，搜到也读不了。**读不了的可靠信源等于没有。**
- `cpcaauto.com`：可信但本轮未实测，等一次真实查询再进。
- `reuters.com` / `bloomberg.com` / `ft.com`：主流通讯社，属已经能触达的二级，定向只会花掉一个槽位而不改变层级。

### 2. `PlannedQuery.siteDomain`（`ResearchReportParser.swift:19-38`）

定向查询带上域名，供搜索回来时逐条应用闸门（否则 provider 忽略 `site:` 时，转载会以普通候选身份进入页面池）。

增量路径不发检索（事件轮与缺口轮都在 `incremental == nil` 内），因此不为回放查询保留域名解析——那是死代码，本轮删掉了。

### 3. 预留槽位，不是追加（`ResearchPipeline.swift:1742-1795`）

`resolvedQueries` 有定向目标时只取 `limit - 1` 条模型查询，再拼上定向查询：

- 总数恒等于 `limit`（模型查询不足时 ≤ `limit`），事件本体查询保持第 0 位。
- 追加会让进度行出现「7 of 6」，v3.8.0 已经踩过一次；也会抬高请求数，这是本方案唯一不能做的事。
- quick 档不启用：它只有 2 个读页槽位，命中一手源后没有页面可与它对照。

### 4. 三道闸门（`ResearchPipeline.swift:2086-2130`）

定向查询的命中必须同时满足：

1. **域名**：`host == domain` 或 `host` 以 `.domain` 结尾（`stats.gov.cn` 接受 `www.stats.gov.cn`，不接受 `notstats.gov.cn`；末尾点按同域处理）。
2. **页面形态**：URL 末段是内容（slug / id / 页码），不是栏目索引。理由是实测：`site:` 结果的 snippet 由查询生成，栏目页的 snippet 会复述话题词，话题闸门拦不住——`…/cn/insights` 曾被判为「切题」。`piaofang.maoyan.com` 例外：它的 `/dashboard`、`/rankings/year` 本身就是数据。
3. **话题**：`TopicFingerprint.isOnTopic(title + " " + snippet, topic:)`。

未通过闸门的命中不进入 `hits`，因此不会被选页、读页、抽取。普通（非定向）查询的命中不受影响。

### 5. 命中的判定与缺口轮（`ResearchPipeline.swift:1216-1260`、`2074-2090`）

「命中」不按搜索返回算，而按**最终选中要读的页**算：`selection.selected` 里出现目标域才算命中。按原始命中算会把 `http://`、PDF、被去重的文章、被页数预算挤掉的页面都当成命中，于是少了一次补搜却什么也没读到。

`gapQueryLimit`：

- 档位查询数 ≥ 4（手动 standard 4、deep 6）：命中减一，未命中不减。
- 档位查询数 = 2（自动 standard）：无论命中与否都不减。它只有「事件 + 一个角度」，定向查询已经替换了那个角度，再拿走补搜就只剩事件本身。

全局搜索预算不变：命中的收益是「少一次补搜」，不是「多一次搜索」。

### 6. 选页优先（`ResearchPipeline.swift:2040-2075`）

目标域的命中排在选页队列最前。原因：`ithome.com` 与 `piaofang.maoyan.com` 在分级表里都是三级，普通 tier 排序会把它们挤出 4 个槽位——实测 4 个槽位时它在第 5 位，永远读不到。优先只改顺序，不改页数。

## 测试影响

新增 `Tests/NewsBarTests/ResearchSourceGuideTests.swift`（21 条）：

- 表：五类话题映射、无匹配返回 nil、查询形态、长标题只截断不改写、Latin 关键词按词边界匹配（shipping/GDPR 不再误命中 ppi/gdp）、同形词不误命中（小米/三星堆/苹果期货）、换行被折叠。
- 槽位：满计划时总数恒等于 limit、事件查询在首位、只丢最后一条计划查询；短计划不越过上限；模板兜底同样预留。
- 闸门：跨域拒绝、同域不同题拒绝、栏目页在 snippet 复述查询时仍被拒绝、同域同题接受、子域接受而形似域名拒绝、猫眼数据首页不被路径闸门误杀。
- 选页：目标域排在更高 tier 的命中之前；闸门按查询逐条生效（未限定查询不丢命中）。
- 预算：deep/手动 standard 命中减一、未命中不减、quick 为 0、自动 standard 不减。
- 路径：短数字路径（ithome `/0/889/123.htm`）算内容，栏目段（`/cn/insights`）不算。

既有测试不改：`resolvedQueries` 的 `sourceTarget` 有默认值 nil，旧调用行为不变。

## 验收

单测：

- `swift test --filter ResearchSourceGuideTests` → 21/21。
- 相关三套（guide + search shape + gap round）→ 46/46。
- 全量 `swift test` → 2310 通过 / 0 失败 / 6 skipped（较改动前多 6 条，即本轮新增的边界断言）。

真实 deep（2026-12-02，topic 与基线相同，manual / deep）：

| 指标 | 基线 11-27 | 本次实测 | 目标 | 结果 |
|---|---|---|---|---|
| search 次数 | 9 | 6 | ≤ 9 | 达标（少 3 次） |
| evidence 条数 | 6 | 8 | — | 变多 |
| evidence 域名数 | 4 | 7 | 不下降 | 达标 |
| 一手/主流证据 | 1 条（counterpoint，按今日分级表） | 1 条（counterpoint，另一篇文章） | ≥ 2 | **未达标** |
| 角度覆盖（按 report.evidence.angle） | 3/5（time/structure/compare） | 2/5（time/structure） | 不下降 | **未达标** |

读法（必须一起看，否则会误判）：

- 基线记录里 counterpoint 那条当时记为三级；v3.8.2 把它记为一级。按同一张分级表重算，基线与本次都是 1 条一手，**定向没有把一手证据从 0 变 1，而是把同一家机构的另一篇文章也读了进来**。要 ≥2 需要两次定向或更好的发现，不是这次能给的。
- 角度覆盖的下降发生在抽取打标签，不在检索：本次计划里 time/compare/structure/cause/next 都有对应查询（去年对比、品牌排名、补贴政策、双11后计划），但抽取只标出 time 与 structure。这与「五角度是扩展维度、计划角度是事件侧面」是同一类问题的残留，属下一轮。
- 定向查询的**计划与派发**端到端生效：`method.queries` 第 6 条是 `site:counterpointresearch.com 2026 双十一手机销量`，总数仍为 6（5 条模型 + 1 条定向），没有出现第 7 次搜索，说明预留槽位成立。
- **但不能证明那条 counterpoint 证据来自定向查询**：运行记录不保存「页面 ← 哪条查询」的对应关系，而普通查询本来就能命中该域（基线就是靠英文查询拿到 counterpoint 的）。本次那篇文章的主题（2026 出货量预测）与话题只共享最低限度的词，既可能是定向查询带回的，也可能是普通查询带回来的。要证实归因，需要让候选页记录获胜查询（schema 变更），或用 `isEnabled = false` 对同一话题做一次 A/B；本轮没做，不写成已证明。
- 本次**缺口轮没有运行**：`ai = 6`、上限 8、合成保留 2，余额为 0，因此「命中减一条补搜」这条路径这次没有被执行到；9→6 的下降来自预留槽位本身与缺口轮本来就没有预算。
- 本次运行落在基线同一条记录上（产品本来就把同 topic 的手动重跑写回原记录），运行前快照在 `/tmp/newsbar-baseline/0A01D256-before-rerun.json`。

已知局限（本轮不修）：

- 中文话题 + 英文内容站点时，`site:` 查询会返回该站的相邻文章（本次拿到的是出货量预测，不是双 11 原始报告）。机制有效，但精确度受查询语言限制。
- 自动 standard 档只有 2 条查询，定向替换掉其中一个角度后靠缺口轮补；若 AI 预算在缺口轮前耗尽，就只剩事件 + 定向两条。
- 选页优先只对通过全部闸门的命中生效（`isTargetedHit`）。只按域名优先会把目标站的栏目页提到第一位并计为定向命中——这是第二轮复核抓到的缺陷，已修并加了回归测试。

## 风险与回滚

- 总开关一行关闭：`ResearchSourceGuide.isEnabled = false`。
- 每个 run 最多 1 条定向查询，是常量不是配置，不可能放大花费。
- 表写错（域名迁移、子域不同）最坏是多花 1 次搜索：两道闸门在，错误命中进不了页面池。
- 定向失败损失一个角度槽位，缺口轮可补；这是设计取舍，不是缺陷。
- 跨域转载仍测不出来：本方案只承诺「一手来源变多」，不承诺「verdict 变好」。41% 的 claim 只有 1 个支持域名，那条堵塞在「补抓第二个独立来源」，不在这里。

## 观测

一周后用 `method.queries` 里带 `site:` 的条数 ÷ `evidence[].domain` 命中该域的条数离线复算命中率。不改 schema：`method.queries` 本来就是字符串数组，定向查询原样记在里面。
