# Release Conventions · 发版规范

> 统一发版流程和格式，确保一致性和可追溯性。

---

## 版本号格式

```
vX.Y.Z
```

- **X** (Major): 重大架构变更、不兼容 API 变更
- **Y** (Minor): 新功能、显著改进
- **Z** (Patch): Bug 修复、安全补丁、小幅优化

---

## GitHub Release 标题格式

```
NewsBar vX.Y.Z
```

**示例**:
- ✅ `NewsBar v1.3.3`
- ✅ `NewsBar v1.2.1`
- ❌ `v1.3.3 — 安全加固 & 架构优化` (副标题不应出现在标题)
- ❌ `Release v1.3.3` (必须包含产品名)

---

## Release Body 格式

```markdown
## vX.Y.Z — 副标题

### 🔐 安全修复
- **修复名称**：详细描述

### 🐛 Bug 修复
- **修复名称**：详细描述

### ✨ 新功能
- **功能名称**：详细描述

### 🔧 改进
- 文件名: 改动描述

### 🔧 技术细节
- 文件名: 改动描述

### 📦 安装
下载 `NewsBar-X.Y.Z.dmg`，拖入 Applications 即可。
```

**分类标签**:
| 标签 | 用途 |
|------|------|
| 🔐 安全修复 | 安全漏洞修复、加固 |
| 🐛 Bug 修复 | 功能缺陷修复 |
| ✨ 新功能 | 新增功能特性 |
| 🔧 改进 | 代码重构、性能优化 |
| 🔧 技术细节 | 架构变更、API 变更 |
| 📦 安装 | 安装说明（可选） |

---

## RELEASE_NOTES.md 格式

`RELEASE_NOTES.md` 作为**单一真实来源**，格式与 Release Body 一致：

```markdown
## vX.Y.Z — 副标题

### 🔐 安全修复
- ...

---

## vX.Y.(Z-1) — 副标题
```

**规则**:
- 新版本添加在文件顶部（最新版本在最前）
- 版本之间用 `---` 分隔
- 内容与 GitHub Release Body 保持同步

---

## 发版流程

顺序是硬约束，不是约定：`scripts/build.sh` 与 `scripts/release.sh` 都会校验
**分支为 `release/*` + 工作区干净 + `v$VERSION` tag 存在且指向 HEAD**，任何一条不满足
就立即退出。因此 tag 必须打在「将被发布的那个提交」上，构建只能在打 tag 之后进行。
（本文档曾经把构建写在提交与打 tag 之前，还要求在 `main` 上构建——照着做会在
`build.sh` 上撞两次硬停。已按脚本实际行为更正。）

```bash
# 1. 从 main 创建发版分支
git switch main
git pull --ff-only origin main
git switch -c release/vX.Y.Z

# 2. 更新 version.txt、RELEASE_NOTES.md、.release.json 的 summary 与相关项目文档
# RELEASE_NOTES.md 在顶部添加新版本，内容与 GitHub Release Body 保持同步
# .release.json 的 summary 会成为发版提交的标题后缀，必须写本版内容

# 3. 先跑测试（此时还没有 tag，不能跑 build.sh）
swift test

# 4. 提交并推送 release 分支
git add <本次发版文件>
git commit -m "release: vX.Y.Z — 副标题"
git push -u origin release/vX.Y.Z

# 5. 创建 PR，等待全部 required checks 通过后合并
gh pr create --base main --head release/vX.Y.Z \
  --title "release: vX.Y.Z — 副标题" \
  --body "$(cat <<'EOF'
## vX.Y.Z — 副标题
### 变更摘要
...
EOF
)"

# 查看 CI；失败时在 release 分支修复并重新等待
# 注意 DashboardReaderPresentationRenderingTests 有计时抖动：同一 SHA 的 push run
# 通过而 PR run 失败时先重跑失败 job，不要改代码去迁就它。
gh pr checks --watch
gh pr merge --merge --delete-branch=false

# 6. 在 release 分支上把合并提交取过来，然后打 tag
#    不能切到 main：build.sh 拒绝非 release/* 分支，而 main 可能被另一个 worktree 占用
git pull --ff-only origin main
git tag -a vX.Y.Z -m "vX.Y.Z — 副标题"
git push origin vX.Y.Z
# 校验 tag 与 HEAD 一致，不一致时 build.sh 会拒绝
[ "$(git rev-list -n1 vX.Y.Z)" = "$(git rev-parse HEAD)" ] || echo "tag 不在 HEAD 上"

# 7. 在 tag 对应提交上构建并生成 appcast（必须在打 tag 之后）
bash scripts/build.sh
bash scripts/appcast.sh
# 验收：codesign --verify --deep --strict、hdiutil verify、SHA256 一致、
#      appcast 版本号与 EdDSA 签名有效

# 8. 创建 GitHub Release，上传 DMG / SHA256 / appcast.xml / delta
bash scripts/release.sh

# 9. 验证远端 Tag、Release 标题、Release Body 与全部附件
gh release view vX.Y.Z
curl -fsSL https://github.com/blackkcold/news-bar/releases/latest/download/appcast.xml | head
```

---

## 本地打包（验证用）

本地验证构建统一输出到：

```
release/{version}/NewsBar.app
```

使用：

```bash
bash scripts/package-local.sh
# 已有本地 bundle 时，确认后覆盖：
bash scripts/package-local.sh --force
```

规则：

- 本地打包**不生成 DMG**，不更新 `release/latest`，也不创建 GitHub Release。
- 本地打包默认使用固定身份签名；没有签名材料时回退 ad-hoc（`--adhoc` 可强制）。
- 本地打包不得写入 `output/`。该目录是历史遗留的临时目录，已废弃。
- 需要正式 DMG 时使用 `bash scripts/build.sh`；需要发布时使用
  `bash scripts/release.sh`。签名、密钥与首次安装的完整说明见
  [`docs/signing-and-release.md`](signing-and-release.md)。

---

## 历史版本参考

| 版本 | 标题 | 副标题 |
|------|------|--------|
| v1.3.3 | NewsBar v1.3.3 | 安全加固 & 架构优化 |
| v1.3.2 | NewsBar v1.3.2 | 自动刷新正文消失修复 |
| v1.3.1 | NewsBar v1.3.1 | AI 摘要模板框架 & 引用编号源链接 |
| v1.3.0 | NewsBar v1.3.0 | Dark Mode Fix & UI Polish |
| v1.2.1 | NewsBar v1.2.1 | Keychain stability & API key privacy |
