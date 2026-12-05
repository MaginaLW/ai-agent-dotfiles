---
name: ds-flash-trim-cot
description: 清理代码注释、docstring、文档与 PR 说明中的思维链泄漏与写作会话痕迹，使每句话在当前 HEAD 自洽成立。Strip CoT and authoring-session leakage (dead decision numbers, draft section refs, "used to / previously", review debates, filler prose) from comments, docstrings, docs, and PR notes so every statement resolves cleanly at HEAD.
---

# 思维链泄漏清理与 HEAD 自洽表达（Trim CoT Leakage）

把“仅在写代码那场对话里才看得懂的临时痕迹”从注释、docstring、Markdown 文档与提交/PR 说明中彻底剔除，确保任何新读者仅凭当前 `HEAD` 快照即可无歧义读懂每一句话。

## 核心准则：`HEAD` 唯一真源原则

- **只描述现在是什么以及现在为什么这样设计（What / Why now）**；代码是怎样从旧方案改过来的，属于 Git 历史，不写进正文注释或文档。
- **零外部会话依赖**：正文里出现的每一个章节引用、编号、配置键、命令或文件路径，都必须能直接在当前文件或当前仓库 `HEAD` 中解析。
- **保留高价值 `Why` 注释**：清理过程废话时，**绝不误删**解释并发不变量、外部协议怪癖、安全边界、性能权衡或兼容期限的真正技术说明。

## 六类必须清理的泄漏模式

| 类别 | 典型泄漏写法 | 处理原则 |
|---|---|---|
| 1. 失效决策/方案编号 | `按 Decision 3`、`采用 Option B`、`阶段 2.1`、`参见 §4.2`（本文件并无对应标题） | 替换为真实概念名或当前文件内真实存在的章节/符号名 |
| 2. 前任实现对照 | `Previously used X`、`以前这里是异步的，后来改回同步`、`不再像旧版那样……` | 直接删去历史对比，只写当前行为与不变量（例：`此处保持同步执行以确保……`） |
| 3. 思维过程与评审辩论 | `我最初尝试 A，但考虑……`、`经过 review 我们决定……`、`暂时先这样处理` | 删除第一人称思考和审稿对话痕迹；若确有已知限制，客观写明触发边界与条件 |
| 4. 空洞修饰与元话语 | `值得注意的是`、`显而易见`、`本质上来说`、`本节旨在全面阐述……` | 直接删除套话，首句即给结论或规则 |
| 5. 逐行复述代码的注释 | `i += 1  # i 加 1`、`返回 result  # 返回结果` | 删除；仅在存在非显而易见的动机（Why）时保留注释 |
| 6. 失效路径与断链 | 已改名的旧文件路径、已废弃的 CLI 参数、指向草稿箱或私人目录的链接 | 校验每个相对路径与符号在当前仓库真实存在，失效即修正或移除 |

## 执行步骤

### 1. 划定清理范围

- 优先审计本次 `git diff` 新增或修改的注释、docstring、文档段落、提交信息与 PR 说明。
- 若明确受命全量润色某篇文档或模块，先核实该范围内引用到的真实符号和文件，不越界修改无关模块的有效注释。

### 2. 逐句做 `HEAD` 自洽性审计

对每一段说明依次执行三问检验：
1. **能否独立解析？** 把“以前/刚才/上方方案二/Decision 1”遮住后，这句话还完整吗？
2. **是否有信息增量？** 去掉“值得注意的是/为了解决刚才的问题”等套话后，核心技术事实是什么？
3. **是否只属于 Git log？** 如果内容只是“本次把 A 重构为 B”，则移入 commit message 摘要（面向代码变更本身）或直接从源码注释删除。

### 3. 精准改写（不丢真信息）

- 将**时间对比句**改写为**当下不变量**：
  - 差：`# Previously we returned None here, now raise ValueError after issue #12`
  - 好：`# Raise ValueError on empty key so callers fail fast instead of masking missing config.`
- 将**会话编号**改写为**当前结构名称**：
  - 差：`See Step 2.3 / Option B in the plan above.`
  - 好：`See "Retry Backoff Policy" in README.md.`（并核实该标题确实存在）
- 将**自我辩解**改写为**明确约束**：
  - 差：`We thought about caching this, maybe later; for now just recompute.`
  - 好：`Recomputed per request because payload varies by tenant; cache only if profiling shows contention.`

### 4. 校验并输出

1. 检查改写后无破坏代码块语法、无误删 API 文档必需字段（参数、返回值、异常）。
2. 运行 `git diff --check`（及文档/链接/语法检查，若目标项目有配置），确保零拖尾空格、零断链。
3. 简述清理了哪几类泄漏（编号/历史对比/自语/废话），以及保留了哪些关键技术 `Why` 注释。

> 完整的 Before/After 改写样本库与合法历史注释边界见 `references/leakage-patterns.md`。
