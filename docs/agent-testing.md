# Agent 后台测试

这套入口给 agent / CI 用：在不启动窗口、不退出、不写入正在运行的 NewsBar 的前提下，跑完逻辑、解析、缓存、控制器、store 只读核对和阅读器离屏渲染。

## 快速开始

```bash
bash scripts/agent-test.sh --tier headless   # 默认；不开窗口
bash scripts/agent-test.sh --tier search     # 阅读搜索全套：QuickSearch/ReaderAutoSearch/ReaderSearch 类族、侧栏渲染与输入框
bash scripts/agent-test.sh --tier render     # 离屏快照
bash scripts/agent-test.sh --tier launch     # 同步入口 / 主 actor 探针
bash scripts/agent-test.sh --tier all        # 一次完整 swift test + headless CLI + render-reader + launch-probe
bash scripts/agent-test.sh --tier all --json # 机器可读报告
```

日志与产物写入 `.build/agent-test/<timestamp>/`。退出码 `0` 表示每一步都通过。

## 分层

| 层 | 内容 | 是否开窗口 | 是否碰运行实例 |
|---|---|---|---|
| `headless` | `AgentHeadlessTests`、评论解析/缓存/控制器、Feed 过滤；`NewsBarAgent check / store-summary / doctor / reader-tabs`；`newsbarctl recommend summary` 契约检查 | 否 | 否 |
| `search` | 单一筛选入口覆盖 `QuickSearch`、`ReaderAutoSearch`、`ReaderSearch` 类族（Rows/Feedback/RunOnly/Delivery/Adapter/Harness/Probe 等）、`ReaderAuxiliaryRailRenderingTests` 与原搜索提供商测试；直接由 `swift test` 构建，无前置 `swift build` | 仅离屏，不 makeKey | 否 |
| `render` | `FollowingReaderRenderingTests`、`WeiboMonitorRenderingTests` 的离屏快照；`render-reader` 三张 | 仅离屏，不 makeKey | 否 |
| `launch` | `--launch-probe`：进入 AppKit run loop，并断言主 actor 任务能执行 | 不显示窗口，`.prohibited` | 否 |
| `all` | 完整 `swift test` 仅执行一次（不再重跑 search/headless/render 的筛选 XCTest）；headless CLI、`render-reader` 与 `launch-probe` 真实验证全部保留 | 仅离屏 | 否 |

`NEWSBAR_TEST_HEADLESS=1` 会跳过唯一需要 key window 的 AX 树测试，避免抢焦点。`launch` 是 v3.4.0 主 actor 饿死事故的回归门禁：v3.4.0 的 async 入口会让探针只写出 `enteredRun`、缺少 `mainActorTask`，45 秒后超时失败。

筛选式测试必须有非零 XCTest 执行数，空匹配按失败处理（兼容 `Executed 1 test` 与 `Executed N tests` 两种摘要）；脚本构建步骤失败后会停止后续步骤，禁止拿过期二进制继续跑出连锁失败。每次运行使用唯一日志目录；`--json` 模式下进度与失败尾部输出到 stderr，stdout 只写最后单个可解析 JSON。

**编译不等于运行。** 改动合并后开发阶段以一次 `swift build --disable-automatic-resolution --build-tests` 作为编译/测试目标检查为准；它不执行任何测试。需要时再显式运行对应 `--tier` 或单条 `swift test --filter`，不要为“确认编译”重复跑筛选组或全量。编译通过不能代替 `search`，也不能证明候选词窗口、点击手感或真实模型回答的质量。

## AI Core 接入与三种模式

NewsBar 通过可选的嵌入式 `AICoreSearch` SwiftPM 模块接入 AI Core；该模块由宿主注入检索、模型、策略与最终校验端口，不是独立 HTTP API，也不需要 Python 服务或常驻进程。清单明确区分三种互斥模式：

- **默认（已发布依赖）**：未设置本地路径和 legacy 开关时，使用公开的 AI Core `v1.2.0` 精确依赖（`Package.resolved` 锁定 `adabe57b43bf5a51ee5eeb1c8cdaef9bae700440`）与 Sparkle `2.10.1`，定义 `NEWSBAR_AI_CORE`，启用单一模型循环及真实 H2 阶段。
- **本机开发路径**：显式设置非空 `NEWSBAR_AI_CORE_PATH`（路径或相对路径，不要把绝对个人路径写入仓库或文档）且目录含 `Package.swift` 时，接入本地 `AICoreSearch`，仍编译 `NEWSBAR_AI_CORE`；无效路径会使清单明确失败。
- **内置模式**：仅在 `NEWSBAR_AI_CORE_LEGACY=1` 时移除 AI Core 依赖并编译 `NEWSBAR_AI_CORE_LEGACY` 内置路径。该开关与 `NEWSBAR_AI_CORE_PATH` 同时使用、取 `0`/`1` 以外的值或路径无效都会明确失败，不会静默回退。`NEWSBAR_AI_CORE` 与 `NEWSBAR_AI_CORE_LEGACY` 始终互斥，并同时作用于已接入的 app/test target。

## 阅读侧窗搜索与摘要

- `⌘K` 先查本机的新闻、阅读历史、AI 搜索档案与研究；返回或点击箭头提交，只有明确允许联网后才补充网页。方向键选中结果后按 Return 打开该条目，搜索与解读共用一个入口。
- 网页先按主题筛选再读取正文；有原文支持且能补充问题与首条标题之外的信息时才显示摘要，并可在展开后核对引文与来源。没有新增信息时保留结果列表；数字口径或单位不一致时不直接替换查询中的数字。
- 摘要失败后的手动重试只复用本次冻结的正文快照，不重新搜索、读页或调用工具；取消、撤权、离线、私密切换或关闭侧窗会立即失效旧快照与本次运行的内存检索/读页缓存。
- 侧窗明确区分无网页、无相关网页、搜索/读页超时、正文过短、超出时间窗、主题不符、依据不足，以及导航或未配置 AI 等结束原因；超时、故障和额度不足不混称“没有结果”。原生搜索结果与 450pt 默认成功态的首屏文字布局由离屏宿主与原生 SwiftUI `Text.LayoutKey`/滚动视口测试校验。

## 本轮发布验证与边界

当前 v3.14.0 发布准备步骤只运行了必要的增量验证：正式锁文件下过滤运行 H2 适配器冻结重试、推荐指南诊断、阅读模式脚本资源与进程语言测试（14 tests / 0 failures）；`swift package resolve` 正式生成并核对 `Package.resolved`；`swift package dump-package` 验证默认/本机/legacy 三模式及冲突、无效值失败；以及元数据解析、`bash -n scripts/agent-test.sh` 和 `git diff --check`。完整测试套件交由仓库 CI；签名、打包、appcast、差分安装与真实联网模型/搜索不在此步骤范围内。测试只使用离线 mock 夹具，不代表真实模型正确率或真实系统输入法/材质效果。

## Agent CLI

v3.4.2 起 agent 命令由独立可执行文件 `NewsBarAgent` 提供；App 入口只保留同步 `runApp()`。`NewsBar --agent ...` 会以 exit 2 明确失败，不会启动 GUI。

```bash
.build/debug/NewsBarAgent check
.build/debug/NewsBarAgent parse-comments <file|->
.build/debug/NewsBarAgent store-summary [--root <dir>]
.build/debug/NewsBarAgent render-reader <fixture> [--out <png>] \
  [--width <pt>] [--height <pt>] [--theme modern|retroEditorial] [--language zh|en]
.build/debug/NewsBarAgent doctor
.build/debug/NewsBarAgent reader-tabs [--json]
```

- `check`：6 条内置不变量（链接两侧空白、mention/topic 的 href、sinaurl 只解一层、http 降级、`data-href` 不误判、大写 `<A>`）。
- `parse-comments`：跑生产解析器，输出 `text` 与 `runs`，用于核对真实 payload。
- `store-summary`：**先复制**真实 store 到临时目录再读；原目录不会被 `load()` 的归档或重建写入。
- `render-reader`：离屏渲染 `FollowingReaderPane` 到 PNG；agent 进程显式激活 `TestIsolation`，使用 `.prohibited` 激活策略。
- `doctor`：分别报告真实 store 根（`storeRoot`）与隔离后的有效根（`effectiveRoot`）、agent 根目录、是否隔离、正在运行的实例数；只读，不启动第二个 App。
- `reader-tabs`：6 条接管规则的自检——同篇复用、utm/fbclid 归一化、后台 tab 激活、私密隔离、已跳转 tab 不接管、失败 tab 不接管；输出 JSON，退出码 `0` 全过 / `1` 有失败 / `2` 用法错误。不建窗口、不联网、不写 store。

## 推荐诊断与 `newsbarctl recommend summary`

`newsbarctl` 是独立 CLI（`.build/debug/newsbarctl`），不属于 `NewsBarAgent`。推荐汇总只从**正在运行**的 App 读取：

```bash
.build/debug/newsbarctl recommend summary --window 7d --json
```

- 前提：App 内「隐私与数据 → 兴趣与推荐」已开启推荐诊断、本地学习可用，并由用户显式授权 15 分钟；授权前会展示固定日期范围、覆盖是否完整、计数（不足 20 条时只给日期范围），授权中可看到剩余时间并随时撤销。
- 窗口只有 `7d` / `30d`，且必须等于授权时选定的窗口；CLI 不能扩大范围。
- 退出码：`0` ok / insufficient_data，`2` 用法错误，`3` App 未运行，`4` 未授权或限流，`5` 存储不可用或超时。
- App 未运行时直接返回 `app_unavailable`：不唤醒 App、不写命令队列、不排队。响应只走内存 socket，不落 `AgentPaths`、outbox 或日志；App 退出后授权失效。
- 已交付给 Agent 的汇总无法收回；撤销只阻止后续读取。

`bash scripts/agent-test.sh --tier headless` 会跑 `scripts/check-recommend-cli.sh`，核对退出码、字段白名单、无队列写入与不拉起 App。

## 隔离模型

- v3.4.1 的 launch probe 不构造 `AppSettings`、不碰任何 store；它只验证 AppKit run loop 与主 actor。
- 测试：`TestIsolation` 在 XCTest 下自动启用，store、缓存、ImageCache、偏好都走临时目录。
- 渲染：窗口不 `makeKeyAndOrderFront`，AX 树测试在 headless 模式下跳过。
- 脚本只报告正在运行的实例数，从不退出或重启它。
- v3.4.2 的 `NewsBarAgent` 会在入口显式激活 `TestIsolation`，不依赖外部 env。

## 覆盖边界（明确不做自动化）

以下项目不在后台自动化的范围内，发版也不把它们当作手工闸门；需要时由阅读者自行选择是否验证：

- 系统浏览器真实打开外链（`open` 会切前台）。
- 真实微博网络与登录态下的评论刷新（自动化只走 fixture / 缓存副本）。
- VoiceOver 激活与真实窗口的键位手感。

自动证据覆盖：解析结果、runs 与空白、缓存兼容、controller 的 pending/分页、Feed 过滤、三套主题与两种宽度的离屏渲染、store 只读一致性，以及阅读侧窗搜索的输入/提交/重试、H2 冻结投递、结果投影与首屏布局。

以下能力仍需单独验证，不能由离线测试替代：真实模型回答质量、真实联网搜索与配额、真实系统输入法候选窗、VoiceOver 播报、真实窗口材质/对比度，以及打包后的签名、appcast 与差分更新链路。

## Fixture

`Tests/NewsBarHeadlessTests/Fixtures/reader.json` 是 `render-reader` 的样例：

```json
{
  "width": 558,
  "height": 900,
  "theme": "modern",
  "language": "zh",
  "post": { "mid": "...", "uid": "...", "screenName": "...", "text": "...", "createdAt": "2026-11-23T07:00:00Z" },
  "user": { "uid": "...", "screenName": "...", "priority": "p0" },
  "comments": [
    { "id": "...", "mid": "...", "uid": "...", "screenName": "...", "text": "...", "createdAt": "2026-11-23T08:45:00Z",
      "runs": [{ "kind": "link", "text": "链接", "url": "https://example.com/a" }] }
  ]
}
```

日期用 ISO-8601；`runs` 可省略，省略时按纯文本渲染。图片 URL 会走真实 `ImageCache`，后台检查不建议放远程图片。

## 新增检查

- 解析不变量：加到 `Sources/NewsBar/Agent/AgentChecks.swift`，`check` 命令会自动包含。
- 新的 headless 测试：放进 `Tests/NewsBarHeadlessTests/`，不要创建 `NSWindow`。
- 新的渲染命令参数：扩展 `AgentReaderRender` 的 option 解析，并在脚本的 `render` 分支补一条 `run_step`。

## 已知抖动

全量层包含既有的 `RecommendationTests.testFiveHundredCandidateRankingTiming`（debug 构建下 500 候选排序的 P95 上限，v3.4.1 从 200ms 调整为 600ms：稳态约 150ms，负载抖动曾到 430ms）。它仍能拦住 4 倍的真实回归；`all` 档若只因这一条失败，先确认 full-tests 日志中没有其他失败，再单独复跑：

```bash
swift test --filter RecommendationTests/testFiveHundredCandidateRankingTiming
```

发版证据以干净全量结果为准。
