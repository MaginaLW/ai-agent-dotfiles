# 目标项目动态探测矩阵（Project Probe Matrix）

本参考表用于在任意未知仓库中快速定位可用的构建、测试与卫生检查命令。核心流程见同级 `SKILL.md`。

## 1. 常见技术栈探测映射

| 探测文件 | 读取字段 / 关注点 | 常见局部检查映射 |
|---|---|---|
| `.flash-checks.md` | 路径规则、命令表、豁免说明 | 最高优先级，按文件约定执行 |
| `AGENTS.md` / `CONTRIBUTING.md` | 验证章节、禁止并发提示 | 按项目显式验收命令执行 |
| `.github/workflows/*.yml` | `run:` 步骤、`if:` 条件 | 识别合并前必过门禁（lint/typecheck/test/build） |
| `package.json` | `scripts` (`test`, `lint`, `typecheck`, `build`)、包管理器锁文件 | `pnpm test -- <file>` / `npm run typecheck` / `vitest run <path>` |
| `pyproject.toml` / `setup.cfg` | `[tool.pytest]`, `[tool.ruff]`, `[tool.mypy]` | `pytest <test_path>` / `ruff check <paths>` / `mypy <paths>` |
| `Cargo.toml` | `[workspace]`, `members` | `cargo check -p <crate>` / `cargo test -p <crate>` / `cargo clippy` |
| `go.mod` | module 路径、子包布局 | `go test ./<pkg>/...` / `go vet ./<pkg>/...` |
| `Makefile` / `justfile` | `test`, `lint`, `check`, `fmt` targets | `make <target>` / `just <target>`（先读 target 定义再跑） |
| `*.sln` / `*.csproj` | 目标框架、测试项目后缀 | `dotnet test <test.csproj> --filter <Filter>` |
| 仓库根/脚本目录 `*.ps1` / `*.sh` | 语法检查、单套件参数 | 先读脚本参数说明，按单套件/局部参数执行 |

## 2. 可选覆盖文件 `.flash-checks.md` 推荐格式

目标仓库如需为不同目录指定精确的局部验证与豁免边界，可在仓库根目录放置 `.flash-checks.md`（纯 Markdown，人工与 Agent 均易读）：

```markdown
# .flash-checks.md

## Path Rules
- `docs/**`, `*.md`: `git diff --check`
- `src/api/**`: `npm run typecheck` && `npm test -- tests/api`
- `src/core/**` (shared core): `npm run typecheck` && `npm test`

## Always Before Commit
- `git diff --check`

## Heavy / CI-Only (Do Not Run Locally Unless Requested)
- `npm run test:e2e` (requires browser & seeded DB)
```

## 3. 输出汇报模板

```markdown
### 变更范围与风险判定
- 变更文件：<列表>
- 风险级别：<纯文档 | 局部模块 | 共享核心/契约 | 构建/CI>
- 探测依据：<命中的 .flash-checks.md / AGENTS.md / CI / 清单>

### 已执行检查
| 命令 | 退出码 | 观测摘要 |
|---|---:|---|
| `git diff --check` | 0 | 无空白/冲突标记 |
| `<scoped-command>` | 0 | `<X passed, 0 failed>` |

### 未覆盖边界与说明
- `<未运行的套件或环境>`：<原因，如“仅改独立工具函数，未跑全量浏览器 E2E，由 CI 覆盖”>
```
