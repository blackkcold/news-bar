# 研究准确度审计：工具、数据与四项落地改动

状态：已完成，待发版（分支 `feat/research-accuracy-audit`，基于 `origin/main` 的 v3.10.0）。
日期：2026-12-02。
范围：只做「不改搜索次数也能提准」的确定性改动；不改判定规则（verdict 语义），不改弹窗与工作台。

## 1. 结论

1. **判定规则不是主要堵塞，证据结构才是。** 404 条 claim 里 41 条（10%）满足 E 类（≥1 个一/二级 + ≥2 个独立发布方）；若只要求「≥1 个一/二级支持者且无冲突」，是 69 条（17%）。72 份报告的 evidence 里一条一级/二级页面都没有。给每条单源 claim 补一个第二来源的**乐观上限是 12 份报告**（11 份 `unverified → confirmed`，1 份 → `mixed`），涉及 47 条 claim；把 D 类发布方全提为一级是另一条杠杆，只有 8 份。
2. **真实命中率低于上限，而且失败原因是结构性的。** 抽 10 条单源 claim 去找第二来源，严格命中 4 条；失败集中在「现有支持者本身就是通稿链下游」（第一财经写明「据央视新闻」、华尔街见闻写明「据彭博报道」）、原始页 WAF 拦截、检索后端整段返回空。因此 12 是天花板，不是预期。
3. **69 条无证据 claim 不是解析丢引。** 逐条回看，全部是模型自己写的背景句，0 条能由同一份报告里的引文补上；强制补引翻 0 份报告，还制造 1 个假阳性。引用管线不改。
4. **能立刻提准的是一处确定性缺陷与一处提示层缓解**：定向 `site:` 指南只覆盖 7 个行业、路径闸门误拒真实文章，这两项是确定性修复；合成提示补了「不得补写引文外的年份/数字」规则（实测已出现两处年份造假），但这只是提示层缓解，不能保证模型不再补年份，需真实 deep 端到端复核。三项都已在代码中落地。
5. **两处年份造假已在真实记录中确认**：SK 海力士 claim 把 2026 年预测写成 2025 年已发放（2025 实际约 65 万，预测 400 万）；横琴 claim 写「2025 年前 10 个月 634.4 亿」，原文是 2026 年，且 2025 全年不足 485 亿，算术上不成立。

## 2. 测量工具：`NewsBarAudit`（只读）

新增：

| 位置 | 作用 |
|---|---|
| `Package.swift` | 新增 `NewsBarAudit` executable target |
| `Sources/NewsBarAudit/main.swift` | 薄入口，只读；绝不写 store |
| `Sources/NewsBar/Services/Research/ResearchVerificationAudit.swift` | 审计引擎 + CLI 解析 + 输出 |
| `scripts/research-audit.sh` | 仓库根运行，透传参数 |
| `Tests/NewsBarTests/ResearchVerificationAuditTests.swift` | 12 个测试：fixtures、D 类提级 what-if、第二来源 what-if（含 C12 与 D 阻挡）、旧 JSONL、状态矩阵、tier 规则、syndication tier 口径 |

用法：

```bash
./scripts/research-audit.sh                                  # 全量
./scripts/research-audit.sh --json                           # 单个 pretty-printed JSON（不是 JSONL）
./scripts/research-audit.sh --record 0A01D256               # 单条（files 是整目录文件数，records/reports/claims 是匹配后的）
./scripts/research-audit.sh --what-if-promote-blocked       # 模拟「D 类发布方全提为一级」
./scripts/research-audit.sh --what-if-second-source         # 模拟「每条单源 claim 补一个一/二级支持者」
```

关键约束：verdict 重放调用 `ReportValidator.computeVerification` 与 `auditClaimStatus` 本身，所以重放结果与线上判定同源；claim class 是审计侧新写的诊断分类，**不保证与 claim status 一一对应**（例如两个一/二级反驳者加一个三级支持者，class 记为 `F_conflict`，status 记为 `unclear`）。C 类只从 **verified 且 `stance == .supports`** 的证据读取，publisher 归并与 `syndicationGroup` 去重完全复用 `ReportValidator`。

**校准**：83 份带 `verification` 的报告逐份重放，`verdictMismatches=0`；另有 21 份没有 `verification` 对象的 legacy 报告，按 `.unverified` 与重算结果平凡匹配（不构成校准证据）。

## 3. claim 级堵塞分布（404 条 claim，104 份报告）

```
records=112 files=112 undecodable=0 withoutReport=8 reports=104 noClaimReports=21
verdicts: confirmed=1 mostlyConfirmed=1 unverified=102
claimClasses:
  A_no_verified_evidence      73   18.1%   无证据 id 或引文未通过逐字校验（69 条无 id，4 条引了但未通过）
  B_no_support_stance         33    8.2%   有 verified 证据，但无一条是支持立场
  C_single_tier12             28    6.9%   只有一个支持发布方，且是一/二级
  C_single_tier3             111   27.5%   只有一个支持发布方，且是三级
  D_multi_no_tier12           98   24.3%   ≥2 个独立发布方，但没有一/二级
  E_supported                 41   10.1%   满足「≥1 个一/二级 + ≥2 个独立发布方」
  F_conflict                  11    2.7%   同时存在支持与反驳
  F_refute_only                9    2.2%   只有反驳
reportsWithZeroTier12Evidence=72
reportsFullySupported=2
```

读法：

- **A+B = 106 条（26%）连一个可用的支持引文都没有**。这不是搜索能补的，是抽取/读页质量。
- **C = 139 条（34%）只有一个支持发布方**，其中 111 条那一家还是三级。第二来源实验正对这一类。
- **D = 98 条（24%）有 ≥2 个独立发布方，但没有一/二级**。它们可以是门户转载，也可以是 apple.com、wikipedia.org 这类域名；分类本身不判断「是不是门户」。
- `reportsWithZeroTier12Evidence=72` 的分母是 104 份报告（其中 22 份 evidence 为空）；`reportsFullySupported=2` 只统计「有 claim 且全部成立」的报告。

### 3.1 与手测基线的两处差异（已定案）

初版审计用「第一条被引证据是否一/二级」给单源 claim 分类，会把「引了一/二级页面但该页 stance 为 unclear / 未通过逐字校验」误算成 `C_single_tier12`。删除该启发式后，聚合从手测的 30/109 变为 28/111，差异只有两条，均来自 record `450B6248` 的 claim #3/#4：

- 证据：`E1 mofcom.gov.cn` tier 1、**stance unclear**、quoteVerified true；`E6 ciie.org` tier 3、supports、verified。
- 按 `buildClaims` 的口径，实际支持者只有 ciie.org 一家 → `C_single_tier3`。
- 复核方式：直接读该 record 的 `report.verification.claims` 与 `report.evidence` 字段，与上述一致。

**28/111 是正确值；手测基线把「引用了 tier-1/2 页面」误当成「存在 tier-1/2 支持者」。**

## 4. 各杠杆的天花板（除标注外为本轮实测/复算，可由 `research-audit.sh` 或测试复现）

> 快照：2026-12-02 的 83 份带 claim 报告。本机记录会随新报告增长，重跑 `research-audit.sh` 的数字会变大；本文数字以该日快照为准。

| 杠杆 | 效果 | 结论 |
|---|---|---|
| 全量补域名分级条目（未知域名） | 0 份翻转 | 上一轮会话统计（82 个未知域名里 64 个只出现一次），当前工具没有该模式；结论依据是未知域名本来就按三级计算，`isKnown` 在 UI 与判定里都没用到 |
| 把所有三级域名一次提到二级 | 15/72 翻转，但解锁的是 cls.cn / eastmoney / sohu / yahoo / tradingview / ifeng / wikipedia | 上一轮临时 probe 复算（未做成 CLI 模式）；有资格的域名没收益，有收益的域名没资格 |
| D 类专属发布方全提为一级（`--what-if-promote-blocked`） | 8 份翻转（7→confirmed，1→mixed） | 模拟的是分层杠杆，只提「仅被 D 类 claim 引用」的发布方；其中 6 份报告全部 claim 是 D 类，给单源 claim 加第二来源翻不动它们 |
| 每条单源 claim 补一个独立一/二级支持者（`--what-if-second-source`） | **12 份翻转**（11→confirmed，1→mixed），涉及 47 条 claim | 这是「补第二来源」的真实乐观上限；A/B/F claim 不会被修复，D/A/B/F 仍会阻止到 confirmed/mostlyConfirmed，但已引用一/二级反驳者的报告可到 mixed（12 份中唯一那份 mixed 即此情形） |
| 第二来源可得性实测（10 条） | **4/10 严格命中**（pilot B 3/5、pilot A 1/5） | 失败原因：通稿链下游、WAF 412、检索后端空返回；实验记录在会话中，未落盘脚本 |
| 给 69 条无证据 claim 强制补引 | 0 份翻转，1 个假阳性 | 上一轮会话实验；69 的计数本轮可复现，实验本身未做成 CLI |
| 8 个垂类一手源定向（本轮落地） | 引导覆盖率 15/83 → 16/83（18% → 19%） | 新 8 条单独只多命中 1 条（「央行新规取消贷款罚息利率上下限」）；真实话题是事件标题，不是统计标题 |
| 事件主体官网定向（未做） | 9/293 条证据可覆盖，约 1 份报告 | 上一轮人工抽样估算，未复跑；方向合法，但属于下一轮，不在本次改动内 |

第二来源实验的失败细节（用于判断「还能不能救」）：

- **通稿链下游**：第一财经原文写明「据央视新闻」，华尔街见闻写明「据彭博报道」。换一个域名不等于换一个独立发布方。
- **WAF**：拱北海关原始页返回 412，抓不到正文。
- **后端空返回**：pilot A 第 5 条整段检索为空，不是查询写错。

## 5. 落地改动

### 5.1 A4c 合成提示保真规则（`ResearchPrompts.swift`）

- 英文块 `synthesisSystemPrompt(hasEvidence: true)`：`Claims: state only what the cited quotes state. Never add a year, a period, a number or an attribution that the quotes do not contain; a year fixed by the topic itself is allowed. A detail that needs an uncited source belongs in the overview, not in claims.`
- 中文块同位置：`主张（claims）：只写引用引文里有的内容。引文没有的年份、时间段、数字与归属，不得补写；话题本身已经确定的年份可以用。需要引文之外来源的细节写进 overview，不要写进 claims。`
- `ResearchPrompts.version` 5 → 6，注释记录触发事故（SK 海力士 2025/2026 年份错置）。
- 测试：`ReaderFacingTextTests.testSynthesisClaimsStayInsideCitedQuotes` 锁住两段规则文本与「话题年份可用」「写进 overview」两个例外。

### 5.2 A4a 定向源扩展（`ResearchSourceGuide.swift` + `ResearchPipeline.isContentPath`）

新增 8 条规则，插在商务部与 Counterpoint 之间，原有 7 条相对顺序不变：`pbc.gov.cn`、`nea.gov.cn`、`miit.gov.cn`、`cpcaauto.com`、`mem.gov.cn`、`cma.gov.cn`、`nhsa.gov.cn`、`spb.gov.cn`。每个域名都有 2026-12-02 实际抓取的页面与发布日期作证（见文件内注释）。

路径闸门 `isContentPath` 现在按以下顺序判断：

1. 路径里（不含末段）有 ≥8 位纯数字页面 id 段，且末段是文件样叶子（PBOC 的 19 位目录 + `index.html`）；恰好 8 位的日期段不算页面 id，否则 `/20261123/` 会把当天的列表页当成文章；
2. 查询参数中有一个全数字的 `id`，且末段词干以 `list` 结尾（CPCA `newslist.php?types=csjd&id=4378`）——该信号只用于保护这条实测文章，不对任意 `?id=` 放行；
3. 末段词干以 `list` 结尾则拒绝（`common_list.shtml`、`newslist.php`）；
4. 存在 8 位、以 `19`/`20` 开头的日期目录时，路径不得以 `/` 结尾，且日期之后必须有文件样叶子、叶子不是 `index`（NEA `/20261123/…/c.html` 通过；`/20261123/`、`/20261123/index.html`、`/20261123/list.html`、`/20261123/news/` 拒绝）；
5. 其余沿用旧的末段长度/数字规则。

「文件样叶子」= 含 `.`，或长度 ≥12，或含 ASCII 数字。这一条是复核补上的：没有它，`/20261123/news/`、`/20261123/news/?id=1`、`/12345678/news/` 会被三个新信号放行，而旧规则全部拒绝——那是行为回归。

PBOC 的真实文章也以 `index.html` 结尾，但第 1 条会先接收，所以第 4 条的 `index` 判断不会误拒它们。CPCA 的 `newslist.php` 旧规则本来就接受（12 字符）；`id` 信号的作用是防止新增的第 3 条把它误杀。旧规则真正误拒的只有 NEA `c.html` 和两个 PBOC `index.html`，共 3 条。

**明确排除并记录原因的来源**：`caac.gov.cn`（月度页仅 PDF，年度/季度页可读）、`csrc.gov.cn`（统计为 docx 附件）、`sse.com.cn`/`szse.cn`（表格 JS 渲染）、`caam.org.cn`（月度分析正文是 PNG，https 失败）、`nmpa.gov.cn`（412）、`ceic.ac.cn` 与 `data.earthquake.cn`（空壳）、`cninfo.com.cn`（PDF）。

**覆盖率要如实写**：83 个有 claim 的历史话题里，旧 7 条规则命中 15 个（18%），加上新 8 条后合计 16 个（19%）；新 8 条单独只多命中 1 个。瓶颈是历史话题多为事件标题；本次不改变这个事实。另有一处既有话题的定向目标发生移动：「8点1氪丨央行新规…」原先命中 `ithome.com`，新增 `pbc.gov.cn` 的「央行新规」后改投 pbc；这是新增规则优先命中的结果，不是覆盖率净增。

## 6. 测试影响

- 新增测试：审计工具 12 个、源指南路由 8 个 + 非匹配 1 个 + 旧题回归 1 个 + 闸门矩阵 9×真 / 13×假 + 8 个相邻/同形负例 + 3 个气象预警正例（`ResearchSourceGuideTests` 现 50 个）、提示规则 1 个。
- 现有测试无删除、无语义放宽；`ReportValidator` 仅提升访问级并抽函数，行为不变（83 份可重放报告 0 mismatch 可证）。
- `ResearchRunDiagnostics` 新增可选字段 `targetedTargetDomain`，旧 JSONL 解码测试已更新并保留旧样本；该字段只在计划里真的带 `site:` 查询时写入。

## 7. 验收证据

```text
$ swift build
Build complete!
EXIT=0

$ swift test --filter ResearchVerificationAuditTests
Executed 12 tests, with 0 failures

$ swift test --filter ResearchSourceGuideTests
Executed 50 tests, with 0 failures

$ swift test --filter ResearchRunDiagnosticsTests
Executed 2 tests, with 0 failures

$ swift test --filter ReaderFacingTextTests
Executed 15 tests, with 0 failures

$ swift test
Executed 2370 tests, with 6 tests skipped and 0 failures (0 unexpected) in 115.111s
EXIT=0

$ ./scripts/research-audit.sh        # 摘录：前 104 行是逐报告明细，以下为末尾汇总
records=112 files=112 undecodable=0 withoutReport=8 reports=104 noClaimReports=21
verdicts: confirmed=1 mostlyConfirmed=1 unverified=102
claimClasses: A_no_verified_evidence=73 B_no_support_stance=33 C_single_tier12=28 C_single_tier3=111 D_multi_no_tier12=98 E_supported=41 F_conflict=11 F_refute_only=9
reportsWithZeroTier12Evidence=72
reportsFullySupported=2
verdictMismatches=0

$ ./scripts/research-audit.sh --what-if-second-source
what-if add one tier-1/2 supporter to every single-supporter claim:
  1C977BFF unverified -> confirmed repairedClaims=5 topic=AI服务器+iPhone Duo双驱动，鸿海Q3净利润大增34%超预期
  2F0AAEA7 unverified -> confirmed repairedClaims=5 topic=中国物流与采购联合会：物流行业平台化转型意愿较为明显
  69135420 unverified -> confirmed repairedClaims=4 topic=被老师打到抽搐女孩父母常年在外务工
  AA56913E unverified -> confirmed repairedClaims=3 topic=刚拒绝黄仁勋回归，英伟达官宣全员加薪，热门接班人曝光
  ACEB7ED3 unverified -> confirmed repairedClaims=4 topic=横琴粤澳深度合作区前10个月进出口值同比增超六成
  ADDD16FE unverified -> confirmed repairedClaims=4 topic=ST人福：终止重组质粒-肝细胞生长因子注射液研发项目，计提约4亿元资产减值准备
  B367F575 unverified -> confirmed repairedClaims=1 topic=OpenAI正式反诉苹果 指控其获取未发布硬件机密、施压供应商限制合作
  BDA2EFEE unverified -> mixed     repairedClaims=1 topic=8点1氪丨Anthropic IPO定价83美元；iPhone Duo铰链风波升级；浑水宣布做空英伟达
  C517250C unverified -> confirmed repairedClaims=5 topic=高盛交易员：市场等着“沃什救市”
  D10672F1 unverified -> confirmed repairedClaims=5 topic=新疆油田天然气日产突破1700万立方米 创历史新高
  D674E0BA unverified -> confirmed repairedClaims=5 topic=蔡磊已进渐冻症终末期
  E1AA1A9D unverified -> confirmed repairedClaims=5 topic=中信证券：银行板块适度休整有助于带来更优配置窗口
```

12 行；11 confirmed + 1 mixed；`repairedClaims` 合计 47。以上为 2026-12-02 的 83 份报告快照；本机记录会随新报告增长，重跑数字会大于此。`BDA2EFEE` 的 `unverified -> mixed` 不是 bug：该报告已有 `nytimes.com` 的一/二级反驳引文，补上一个一/二级支持者后同时满足 `mixed` 分支的两侧条件。

同日独立复核在这台机器上跑出过 3 个与本次改动无关的 flake（2 个性能阈值、1 个渲染字节不一致），单独重跑均通过；上表是本机最终一次全量运行，0 失败。最终独立复核本身也复跑出 2369 tests / 0 失败（当时新增测试尚未加入）。

退出码：未知参数 `2`，目录不存在 `1`。

## 8. 风险与回滚

| 风险 | 控制 |
|---|---|
| 提示版本升级影响已存报告 | 存储记录保留各自的 `promptVersion`；不重算历史结论 |
| 闸门放宽后读入列表页 | 只接受三种实测形态；数字 id 必须跟文件样叶子；日期目录不得以 `/` 结尾、必须有非 `index` 的文件样叶子；`id` 信号只作用于 `list` 词干；`list` 词干拒绝兜底；矩阵测试锁死 13 个列表 URL（含 3 个本次复核补的日期目录短节名形态） |
| 新域名规则误路由 | 8 条规则都有代表题；新增 8 个负例（6 个同形异义 + 快递包装 + 药品冷链）与 3 个气象预警正例；7 条旧题回归断言目标不变。`灾情/受灾/救灾`、`台风/暴雨`、`中选结果` 仍偏宽，代价是一次搜索槽，本轮接受该风险 |
| 覆盖率提升有限（18%→19%） | 文档与代码注释如实记录，不把它包装成准确度突破 |
| 工具误写本机数据 | `NewsBarAudit` 只读；不调用任何 save/write 路径 |

回滚：整条分支独立，未合入 main、未发版；回滚即丢弃分支。

## 9. 遗留决策（需要产品判断）

1. 是否在合并前跑 1 条真实 `deep`（约 9 次搜索）确认提示与源指南无回归。建议跑，理由是上一轮实测发现过单测全绿但端到端 failed 的情况。
2. 下一轮是否做「事件主体官网定向」（苹果/英伟达/宝马这类）。它是唯一能动「72 份报告零一/二级证据」的方向，但本轮实测统计类关键词只多命中 1 条，说明必须换关键词形态，而不是继续扩垂类表。
3. 判定规则（全称合取 + 每条两个独立发布方）是否保持。本轮所有数据都指向「保持规则、补证据结构」；改规则会静默改写 83 份有校验对象的存量报告（其中 81 份 unverified、2 份已确认/基本确认；另 21 份没有 `verification` 对象，不受影响），不建议。「补第二来源」的乐观上限是 12 份，但真实命中率 4/10，收益不应按上限预期。
