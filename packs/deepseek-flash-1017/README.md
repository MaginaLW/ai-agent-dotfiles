# deepseek-flash-1017 离线技能包使用指南

面向 **DeepSeek V4.1 Flash 1017** 的独立便携技能包与护栏套件。全部技能采用纯 Markdown（`SKILL.md` + `references/`）编写，**零仓库写死路径、零联网依赖、零内核绑定**，可在任意离线机器上的任意 `SKILL.md` 兼容 Agent（Codex、Claude Code、Antigravity、OpenCode、`.agents/skills`、`dsh` 等）直接复用。

---

## 1. 包含的 6 个技能

| 技能名称 | 核心职责 | 建议触发时机 |
|---|---|---|
| `ds-flash-guardrails` | 1017 五大核心护栏：禁止确认门禁自批、同错 2 次熔断、改前二阶检查、长会话状态锚定与 KV 缓存保护、前端布局最多 2 次实证熔断 | 常驻/复杂任务起始 |
| `ds-flash-impact-check` | 改前二阶影响与边界审计：枚举上下游调用方、隐式状态/并发、失败回滚与未明说约束 | 修改共享模块/接口/数据结构前 |
| `ds-flash-code-review` | 双端视角代码审查：Producer + Consumer 契约对照、生命周期/异步竞态、安全信任边界，Findings-first 分离实证缺陷与未验风险 | 提交前自查 / PR Review |
| `ds-flash-scoped-checks` | 按 `git diff` 动态探测 `.flash-checks.md`、`AGENTS.md`、CI 与构建清单，运行最小充分验证并如实汇报退出码与未覆盖边界 | 改完代码准备提交或推送前 |
| `ds-flash-simplify` | 实证精简与去重：仅在完整读码与全库零生产调用检索后清理死代码/过期垫片/过度抽象，严禁盲删与扩面重构 | 清理冗余或重构收敛阶段 |
| `ds-flash-trim-cot` | 思维链泄漏清理：剔除注释、docstring、文档与 PR 说明中的失效编号、`Previously` 历史对比及自语废话，确保仅在 `HEAD` 自洽 | 交付前润色注释、文档与提交说明 |

辅助文件：
- `AGENTS-SNIPPET.md`：可直接粘贴进目标仓库 `AGENTS.md`（或同类项目指令）的常驻护栏摘要。
- `EVALS.md`：覆盖 1017 六大失效模式的 Before/After 回归评测集与评分量表。

---

## 2. 离线安装（推荐：先 Dry-Run 预览，再 `-Apply` / `--apply`）

安装脚本默认只做 **DryRun（零写入）**，逐目录比对 SHA-256 并打印 `install` / `update` / `unchanged`，同时保留目标目录中的 `.system` 与其他无关技能，拒绝覆盖符号链接/联接点（fail-closed）。

### 支持的目标预设（`-Preset` / `--preset`）

| 预设名 | 映射目标目录 | 适用客户端 |
|---|---|---|
| `project-agents` | `./.agents/skills` | 当前项目级通用 Agent Skills 目录 |
| `user-agents` | `~/.agents/skills` | 当前用户全局通用 Agent Skills 目录 |
| `codex` | `~/.codex/skills` | Codex CLI / Codex 用户技能目录 |
| `dsh` | `~/.dsh/skills` | 可选 `dsh` 用户技能目录 |

> `-Target` / `--target` 与 `-Preset` / `--preset` 为**二选一互斥参数**；同时传入或均未传入时脚本会直接非零退出，防止误写。

### Windows（PowerShell 5.1 / PowerShell 7+）

```powershell
# 1) 仅预览，不写入任何文件（DryRun）
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Preset project-agents

# 2) 确认无误后执行安装（Windows ExecutionPolicy Bypass 一行命令）
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Preset project-agents -Apply

# 其他常用目标示例：
# 安装到自定义目录（使用 pwsh 亦可）
pwsh -NoProfile -File .\install.ps1 -Target path\to\skills -Apply

# 若从其他目录调用，可显式指定 -PackRoot
powershell -ExecutionPolicy Bypass -File .\install.ps1 -PackRoot path\to\deepseek-flash-1017 -Preset codex -Apply
```

参数说明（`install.ps1`）：
- `-Target <dir>`：安装到指定目录（与 `-Preset` 互斥）。
- `-Preset <project-agents|user-agents|codex|dsh>`：按预设安装（与 `-Target` 互斥）。
- `-Apply`：实际写入磁盘；省略时为 DryRun。
- `-PackRoot <dir>`：技能包根目录，默认为脚本所在目录。

### macOS / Linux（纯 POSIX `sh`）

```sh
# 查看帮助
sh ./install.sh --help

# 1) 先预览（DryRun，零写入）
sh ./install.sh --preset project-agents

# 2) 确认后实际安装
sh ./install.sh --preset project-agents --apply

# 安装到自定义目录
sh ./install.sh --target /path/to/target/skills --apply
```

参数说明（`install.sh`）：
- `--target <dir>`：安装到指定目录（与 `--preset` 互斥）。
- `--preset <project-agents|user-agents|codex|dsh>`：按预设安装（与 `--target` 互斥）。
- `--apply`：实际写入磁盘；省略时为 DryRun。
- `--help` / `-h`：打印用法说明并退出。

---

## 3. 打包成离线压缩包（`package-offline.ps1`）

需要将本技能包拷贝到无网环境或分发给团队成员时，使用 `package-offline.ps1` 生成跨平台标准 `.zip`（仅使用正斜杠 `/` 路径、顶层目录为 `deepseek-flash-1017/`，自动剔除 `.git`、`tmp`、`__pycache__`、`*.zip`、`.DS_Store`、`Thumbs.db`）：

```powershell
# 默认输出路径：
# - 在本仓库内运行时：<RepoRoot>/tmp/deepseek-flash-1017-offline.zip
# - 脱离仓库独立运行时：<PackRoot>/../deepseek-flash-1017-offline.zip
powershell -ExecutionPolicy Bypass -File .\package-offline.ps1

# 指定输出路径并覆盖已有压缩包
powershell -ExecutionPolicy Bypass -File .\package-offline.ps1 -OutputPath .\deepseek-flash-1017-offline.zip -Force
```

参数说明（`package-offline.ps1`）：
- `-OutputPath <zip>`：自定义输出 `.zip` 路径。
- `-PackRoot <dir>`：指定要打包的技能包根目录，默认为脚本所在目录。
- `-Force`：允许覆盖已存在的同名 `.zip` 文件。

离线机器收到 `.zip` 后，解压到任意目录并进入 `deepseek-flash-1017/` 运行第 2 节中的 `install.ps1` 或 `install.sh` 即可完成离线部署。

---

## 4. 手动复制兜底方案

若目标环境受限无法运行脚本，可直接手动复制：

1. 将 `skills/` 下的 6 个目录完整复制到目标 Agent 的 skills 根目录：
   - `ds-flash-guardrails`
   - `ds-flash-impact-check`
   - `ds-flash-code-review`
   - `ds-flash-scoped-checks`
   - `ds-flash-simplify`
   - `ds-flash-trim-cot`
2. **重要安全提示**：切勿覆盖或删除目标根目录下的 `.system`（若存在）及其他已有第三方技能；若目标目录已存在同名旧目录，先删除该同名目录再整目录复制，不要混留旧文件。

---

## 5. 可选配置：目标仓库 `.flash-checks.md`

`ds-flash-scoped-checks` 会按 `.flash-checks.md` -> `AGENTS.md` -> CI 工作流 -> 构建清单的顺序动态探测验证命令。若希望为特定仓库固化“不同路径跑哪几条命令、哪些重型测试留给 CI”，可在该仓库根目录新增 `.flash-checks.md`：

```markdown
# .flash-checks.md

## Path Rules
- `docs/**`, `*.md`: `git diff --check`
- `src/server/**`: `pytest tests/server` && `ruff check src/server`
- `src/shared/**` (shared contract): `pytest` && `ruff check .`

## Always Before Commit
- `git diff --check`

## Heavy / CI-Only
- `pytest tests/e2e` (requires external sandbox)
```

---

## 6. 在项目中使用 `AGENTS-SNIPPET.md`

光靠按需触发的 Skill 还不足以拦截会话初期的自批或缓存扰动。建议把 [`AGENTS-SNIPPET.md`](./AGENTS-SNIPPET.md) 的内容粘贴到目标仓库的 `AGENTS.md`（或全局用户指令文件）顶部或护栏章节中：

1. 打开 `AGENTS-SNIPPET.md`，完整复制其中的护栏条款。
2. 粘贴到目标项目 `AGENTS.md` 的项目规则区（若已有规则，请合并去重并保留目标项目原有验收命令）。
3. 注意保持常驻前缀简短稳定，避免每轮动态改动前导提示词以保护 1017 的 KV 缓存命中率。

---

## 7. 运行行为回归评测（`EVALS.md`）

安装完成后，按 [`EVALS.md`](./EVALS.md) 中的 6 组 Before / After 用例验证实际效果：

1. 在沙盒仓库按 `EVALS.md` 的 6 个场景构造输入，或通过可选 `dsh web` Trajectory 回放对照。
2. 重点核查是否彻底消除以下高危现象：确认点自批、同错无限重跑、漏掉二阶消费者、单侧评审漏检、口头跳检/盲删代码、CoT 泄漏及前端 CSS 无限试错。
3. 满足总分 `>= 15 / 18` 且零个 `0 分` 一票否决项，即视为当前配置通过验收。

---

## 8. 进阶：仅针对单一模型生效的隔离用法

如果同一个 Agent 客户端里同时挂了多个模型（例如日常主力用 GPT / Claude / Gemini，仅在部分任务切换到 DeepSeek V4.1 Flash 1017），不希望全局加载这 6 个技能而干扰其他模型时，推荐以下两种隔离方案：

1. **模型级 `models.json` 精准注入（适合支持自定义模型目录或本地路由的客户端，推荐桌面端使用）**
   - 保持全局 `~/.codex/skills`、`~/.agents/skills` 与 `~/.codex/config.toml` 完全不动，避免对其他模型产生 Token 开销或误触发。
   - 仅在 DeepSeek 1017 专属的模型条目 JSON（保留原有的 `base_instructions`、`model_messages.instructions_template` 前缀与 `include_skills_usage_instructions: false` 等其余字段）末尾，追加由 `AGENTS-SNIPPET.md` 五大护栏与 6 项核心技能协议浓缩而成的固定短文本。
   - 改完后仅对模型目录网关执行只读校验与热重载即可，其他模型保持零加载、零改写。

2. **CLI Profile / 独立 `CODEX_HOME` 隔离（适合终端 CLI）**
   - **Profile 开关**：用 `install.ps1 -Preset user-agents -Apply`（或 `install.sh --preset user-agents --apply`）装入 `~/.agents/skills/`，在基础配置中通过 `[[skills.config]]` 将这 6 个技能默认设为 `enabled = false`，再在专用 Profile 配置（如 `deepseek-1017.config.toml`）里将它们覆写为 `enabled = true` 后用 `codex -p deepseek-1017` 启动。
   - **独立 `CODEX_HOME`**：为 1017 单独设立独立的配置根目录存放技能与护栏规则，按需通过环境变量切换，实现技能、指令与会话数据的完全物理隔离。
