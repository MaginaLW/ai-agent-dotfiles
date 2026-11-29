# AI Agent Dotfiles

在 Windows 上维护 Codex 的日常 skills 与受管配置，Antigravity 的全局规则、插件和受管 MCP 服务，以及 Hermes 的 `SOUL.md`、共享技能与受管 MCP 服务。
使用 PowerShell 7+；先预览，再按已授权范围执行 Apply。个人配置、凭据、会话和缓存不入库。

## 先选你的操作

| 想做什么 | 从这里开始 |
|---|---|
| 第一次在新电脑安装 | 下方“首次安装”及[新电脑接入说明](docs/ONBOARD_NEW_MACHINE.md) |
| 更新当前电脑 | 下方“日常更新” |
| 只检查，不部署 | 下方“查看状态与帮助” |
| 打开本地可视化监控台 | 下方“[可视化监控台](#可视化监控台)”及[手册 §17](docs/README.md#17-本地可视化监控台dashboard) |
| 部署失败或想恢复旧内容 | 下方“失败与恢复”及[手册 §8](docs/README.md#8-备份与恢复) |
| 使用 Antigravity 插件 | [手册 §15](docs/README.md#15-antigravity-插件) |
| 同步 Hermes 规则、技能与插件追踪 | 下方“[Hermes 同步](#hermes-同步)”及[手册 §18](docs/README.md#18-hermes-共享技能多-profile-与非内置插件hermes-skills--hermes-plugins) |
| 同步受管 MCP servers | 下方“受管 MCP 分发”及[手册 §16](docs/README.md#16-受管-mcp-分发mcp-sync) |
| 修改或新增 skill | [手册 §5–6](docs/README.md#5-修改已有-skill-的流程) |

## 首次安装

先在终端确认 `pwsh -v` 显示 7 或更高版本，且 `git --version` 能返回版本号，再克隆仓库并进入仓库根目录。

```powershell
$RepoRoot = '<repo-root>'
git clone <repo-url> $RepoRoot
Set-Location $RepoRoot
pwsh -NoProfile -File .\bootstrap.ps1
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 doctor
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env list
```

Bootstrap 安装并校验固定版本的 gitleaks，构建 skills，并打印下一步预览命令；不写 live skills 或 home 配置。
检查 doctor 的 FAIL 和 Deploy blockers，逐项查看 WARN 的原因。
环境 `work` 是日常集合，`full` 包含全部受管 skills，`minimal` 是最小验证样例。

首次安装日常环境时，在仓库根目录预览：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env deploy work -DryRun
```

核对目标 skills 目录、各项文件变更和配置计划，确认每个 `prune` 都符合预期。两阶段预览均成功且所有者已授权后，按[新电脑接入说明第 3 步](docs/ONBOARD_NEW_MACHINE.md#3-apply-with-the-owners-ok)执行并复核。

## 日常更新

在仓库根目录更新源码，明确本次使用的环境，再预览：

```powershell
git pull --ff-only
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env list
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env deploy work -DryRun
```

`work` 是示例，更新已有机器时沿用实际需要的环境；从 `full` 切到 `work` 可能移除此前部署的 skills。
逐项审查 install、update、prune、unknown 和配置计划。预览会重建仓库内可再生的输出，不写 live home 或部署状态。
仅更新 skills 时，使用 `scripts/deploy-skills.ps1 -Environment <name>`。

所有者授权本次部署范围后，执行对应 Apply：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env deploy work -Apply
```

源码、目标或状态变化时重新预览。Apply 不会停下来等确认；授权规则见 [AGENTS.md](AGENTS.md)。
联合 Apply 会先完成 skills 和 config 的规划预检，再开始写入；权限、锁或并发变化仍可能导致运行时失败。
指定 `-StateRoot` 时可使用已有目录或待创建的目录。若该路径已被普通文件占用，预览会报出冲突路径。
完成后按[部署后复核](docs/README.md#部署后的只读复核)检查：选中 skills 应为 unchanged，受管配置应无待更新项。
磁盘一致不代表旧聊天已加载新 skill，也不代表实际任务效果已经改善。

## 查看状态与帮助

以下命令只读；`env list` 显示的上次 Apply 环境只是记录，不验证 live 内容：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 status -Json
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 status -HermesProfile <name>
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 doctor
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env list
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status -Platform Antigravity
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status -Platform Hermes
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 antigravity status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes plugins
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 help config
```

`agent-dotfiles.ps1 status` 一站式只读汇总上次 Apply 环境、三端配置漂移（Codex、Antigravity、Hermes）、Antigravity 插件状态、Hermes 共享技能与非内置插件状态以及受管 MCP 状态；支持 `-Json` 输出纯净结构化对象，并可通过 `-HermesProfile <name>` 指定检查的 Hermes profile。
查询成功时退出码为 `0`，包括发现配置差异、插件动作受阻，或 Hermes 尚未安装/处于受阻保护状态的情况。子查询失败时仍输出可用分项，退出码为非零；自动化读取摘要前应检查退出码。
`config help` 与 `help config` 等价；`status`、`doctor`、`dashboard`、`env`、`profile`、`skills`、`antigravity`、`hermes`、`mcp` 也支持分组帮助。
`config pull` 是仓库 → 本机，`config push` 是本机 → 仓库的配置捕获，和 Git push 无关。
捕获的 diff 必须由人审查后才能提交。`env list -JsonPath <file>` 会写报告文件，属于只读列表的显式写出例外。

## 可视化监控台

双击仓库根目录的 `start-dashboard.cmd`（也可将其创建为桌面快捷方式一键启动，关闭任务栏中的对应窗口即可停止本地服务），或运行统一 CLI 启动本地中文监控台：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 dashboard
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 dashboard -NoBrowser -Offline
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 dashboard -Check
```

监控台仅监听本机回环 `127.0.0.1` 并启用会话 Token 校验；可查看工作区改动与 Diff、`STATUS.md` 待办、GitHub PR/CI、Swarm 看板与三端同步状态（Codex / Antigravity / Hermes，含 Hermes Profile 切换与非内置插件只读清单）。涉及本机写入的同步操作强制“先 `-DryRun` 预览 → 核对变更并勾选确认 → 再执行 `-Apply`”，高风险 Git 提交/推送、`config push`、`-Retire` 与 Hermes 第三方插件管理仍由 AI 对话或原生 CLI 把关，详见[手册 §17](docs/README.md#17-本地可视化监控台dashboard)。

## 失败与恢复

先读失败阶段、部署预览和备份提示，再按[手册 §8](docs/README.md#8-备份与恢复)处理。
`Skills preview failed` 或 `config preview failed` 表示预览失败，本次没有写入 live 或部署状态。`Preflight failed` 表示 Apply 停在写入前的预检。
`Skills Apply failed before the config stage` 表示配置阶段尚未开始，应核对已处理的 skills、状态与备份。`Skills stage completed; config stage failed` 表示 skills 已完成，应核对配置错误与备份。
联合部署的 skills 与 config 不构成原子事务；发生运行时失败时，已完成的 skills 可能仍然保留。
unknown 目录默认保留，不能据此认定是垃圾；恢复、退休旧 skill 或重新 Apply 都应先核对具体对象和授权范围。
不要手工清理 Codex `.system` 或整目录镜像 live skills。

## Antigravity 插件

Antigravity 使用独立入口，`ai-agent-dotfiles` 的目标版本由 `harness-source/antigravity/plugins.psd1` 指定（当前 `0.5.0`），包含 9 个跨端共享技能：`brainstorming`、`git-review`、`meng-cmame-writing`、`multimodal-generation`、`paper-polish`、`session-learnings`、`systematic-debugging`、`verification-before-completion` 与 `writing-plans`（`tool-scope` 面向 Codex Desktop 订阅委派，保留在 `skills-source/shared/` 但不打入 Antigravity 插件）：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 antigravity build
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 antigravity status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 antigravity deploy -DryRun
```

构建从 canonical 源生成到 `tmp/antigravity/plugins/ai-agent-dotfiles/`，不会安装；`status` 不构建或修复。
第三方插件（`ExternalPlugins`）目前声明 `unity`（`unity@antigravity-plugins-partners`）；未安装且获明确许可时仅可通过 `antigravity deploy -ExternalPlugin <name> -Apply` 安装缺失项，已安装项保持只读核对、不自动重装或变更版本。首次安装可能立即启用技能，
须先审阅预览并取得覆盖具体身份、版本和启用影响的许可；原生模型验收另须覆盖实际调用范围。
未证明的更新与回滚保持 blocked。安装、启用、加载和实际使用分别验收，详见[手册 §15](docs/README.md#15-antigravity-插件)。

## Hermes 同步

Hermes 使用独立入口与显式 `-Platform Hermes`，省略 profile 参数时默认针对 `%LOCALAPPDATA%\hermes` 与 `default` profile 运行（若 `active_profile` 非 `default` 则 fail closed 阻塞）；显式传入 `-Profile <name>`（`hermes` 入口）或 `-HermesProfile <name>`（`config` / `mcp` / `status` / `doctor`）可覆写粘性 `active_profile` 并定位至对应 profile（遇到非默认 `HERMES_HOME`、`HERMES_DATA_DIR_SUFFIX`、reparse point、缺失/墓碑/空壳 profile 或同级本地技能冲突时仍 fail closed；未安装时只读报告 `not-installed`，Apply 绝不创建假根目录或新 profile）：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status -Platform Hermes
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config pull -Platform Hermes -DryRun
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes status -Profile <name>
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes plugins
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes deploy -DryRun
```

- **全局规则**：`hermes/SOUL.md` 通过 `config-sync -Platform Hermes`（可选 `-HermesProfile <name>`）的受管块同步到对应 profile 的 `SOUL.md`，块外个人内容保留。
- **共享技能**：`harness-source/hermes/skills.psd1` 选择 8 个共享技能（`brainstorming`、`git-review`、`meng-cmame-writing`、`multimodal-generation`、`paper-polish`、`session-learnings`、`verification-before-completion`、`writing-plans`，排除 `systematic-debugging` 与 `tool-scope`），通过 `hermes deploy` 部署到对应 profile 的 `skills\ai-agent-dotfiles\`。
- **非内置插件只读追踪**：`harness-source/hermes/plugins.psd1` 与 `hermes plugins` 以纯本地只读方式盘点本机非内置插件与声明漂移（零网络请求、不自动安装或启停第三方插件）。
- **边界**：`sync` / `deploy.ps1` 与 `AGENTS.md` Skill rules 10 保持 Codex-only，不自动部署 Hermes；Hermes `config.yaml`、凭据、记忆与会话不纳入 `config-sync`，详见[手册 §18](docs/README.md#18-hermes-共享技能多-profile-与非内置插件hermes-skills--hermes-plugins)。

## 受管 MCP 分发

`harness-source/mcp/servers.psd1` 集中声明需要跨 Antigravity、Codex 和 Hermes 同步的受管 MCP servers（当前声明 `blender`），零明文凭据与私有路径：

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp status
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp status -HermesProfile <name>
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp deploy -DryRun
```

`mcp deploy` 独立于 `sync` 与 `env deploy`，按条目投影到 Antigravity（`~/.gemini/config/mcp_config.json`）、Codex（官方 `codex mcp` CLI）和 Hermes（`%LOCALAPPDATA%\hermes\config.yaml` 或 `-HermesProfile <name>` 对应 profile 的 `config.yaml` 中 `mcp_servers` 块），保留各端非托管条目与个人设置。授权前仅运行只读 `status` 或 `-DryRun`，`-Apply` 须获得明确授权（不继承 Codex `work` 持续技能授权），详见[手册 §16](docs/README.md#16-受管-mcp-分发mcp-sync)。

## 管理范围

- `skills-source/` 是 skills 唯一源。构建生成 `codex/skills/` 和 `manifests/managed-skills.codex.txt`。生成目录由 Git 忽略。
- 在 `harness-source/envs/` 中，`work` 为 Codex 选择 10 个技能，`full` 选择 20 个，`minimal` 选择 1 个；`harness-source/hermes/skills.psd1` 为 Hermes 选择 8 个共享技能。
- 部署逐个 skill 目录进行，只 prune 本工具记录过或显式 `-Retire` 点名的目录；未知目录保留，Codex `.system` 不受管。
- 配置 status/pull/push 及组合部署的配置阶段默认只处理 Codex。同步 Antigravity 全局协议时显式传入 `-Platform Antigravity`，同步 Hermes `SOUL.md` 时显式传入 `-Platform Hermes`。各端的 `AGENTS.md` / `SOUL.md` 只同步受管块。
- 项目 profile 仅生成 Codex 目标。Codex 同时存在 `~/.codex/skills` 与 `~/.agents/skills` 时拒绝部署，需先人工判断。
- 整份 Codex `config.toml`、Hermes `config.yaml`、私有 `.env`、凭据、会话或缓存永不同步；`harness-source/mcp/servers.psd1` 声明的受管 MCP 条目仅通过显式 `mcp deploy` 按条目投影，不并入默认 `sync`。

## 进一步阅读

- [使用手册](docs/README.md)：部署、恢复、配置、项目 profile、环境、CLI 与维护检查。
- [新电脑接入](docs/ONBOARD_NEW_MACHINE.md)。
- [当前状态与未完成事项](STATUS.md)、[进行中任务](status/active/)、[历史索引](docs/HISTORY.md)。
- [Agent 工作规则](AGENTS.md)：源文件、权限、部署、检查与提交边界。
