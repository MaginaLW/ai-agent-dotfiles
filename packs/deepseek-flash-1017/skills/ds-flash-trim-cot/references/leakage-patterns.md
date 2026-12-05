# CoT 泄漏模式与改写样本库（Leakage Patterns）

本参考文件汇总代码注释、文档与 PR 说明中的典型 CoT 泄漏样本与合法技术背景的边界判定。核心流程见同级 `SKILL.md`。

## 1. 代码注释与 Docstring 对照表

| 场景 | Before（含会话/CoT泄漏） | After（HEAD 自洽表达） |
|---|---|---|
| 修复遗留 Bug 后的注释 | `# Fixed! Previously this used a dict which caused race condition in turn 4.` | `# Use an immutable snapshot tuple here so concurrent readers never observe partial updates.` |
| 删掉旧逻辑后的留痕 | `# Removed legacy fallback (Decision 2). Keeping strict parser only.` | `# Strict parser only; invalid payloads fail immediately with ParseError.` |
| 犹豫与妥协腔 | `# Ideally we'd use streaming, but for now buffer in memory like we discussed.` | `# Buffered in memory (max payload capped at 4 MiB); switch to streaming if larger inputs are added.` |
| 复述代码 | `# Loop through items and append valid ones to output` | *(删除注释；或仅保留不明显的过滤规则动机)* |

## 2. 文档与 README 对照表

| 场景 | Before（泄漏/空话） | After（紧凑、可解析） |
|---|---|---|
| 失效章节编号 | `按照前文 3.2 节的 Option A，本工具在 Windows 下……` | `本工具在 Windows 下……`（或链接到当前文件中真实存在的章节锚点） |
| 炫耀/自我叙述 | `值得一提的是，经过深思熟虑，我们设计了一套极其简洁的插件架构，本文件将全面介绍它。` | `本指南说明插件目录结构、安装命令与校验方式。` |
| 历史沿革混入用法 | `以前需要手动复制 8 个文件，在 v2 重构后我们合并成了……现在请运行……` | `运行以下命令安装全部技能：` |

## 3. 提交信息 / PR 说明对照表

- **Before**：`按 Option B 修复了刚才 test 失败的问题，顺便把上面说的那几个 TODO 也改了，现在应该全绿了。`
- **After**：`fix(parser): reject empty payload before decoding header` + 列出改动点与实测命令及退出码。

## 4. 边界判定：哪些“历史/外部背景”允许保留？

并非所有提到“旧/历史/版本”的句子都是 CoT 泄漏。以下内容属于**有效生产约束**，应当保留（但需用客观契约口吻重写）：

1. **仍在生效的线协议/数据格式兼容窗口**：
   - 保留：`# Accept legacy v1 header alongside v2 until the 2027-Q2 deprecation window closes.`
2. **第三方库或 OS 已知缺陷规避（Workaround）**：
   - 保留：`# Normalize CRLF explicitly because older platform sh parsers treat trailing CR as part of the token.`
3. **安全/合规留痕原因**：
   - 保留：`# Keep constant-time comparison to prevent timing side-channel leaks.`

**一句话区分法则**：如果“旧状态”只存在于作者写代码前的脑海、草稿或上一次 commit 中，**删**；如果“旧数据/旧客户端/平台怪癖”今天仍在生产环境输入里真实存在，**保留并客观陈述边界**。
