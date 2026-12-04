---
description: 按依赖批次规划、评审并集成交付
---

使用已安装的 $teamwork 推进用户随命令附带的里程碑或计划。

先区分轻量与完整看板边界：仅当包含 `>= 2` 个含可写交付物的依赖波次、SHA-256 输入钉选、可写同行 `requires_review: true` 门禁、跨回合 Goal 续跑或用户明确要求看板时，才启用完整 `plan.json` + `swarm` 看板；单波次只读审查或单一负责人串行任务直接精简执行，无需建看板。

只要进入执行或交付（非纯规划、非 Plan Mode 且用户未显式说明不用 Goal），先调用 `get_goal`：有匹配的未完成 Goal 则直接续接（若已有 UI 设定的 Goal 目标较宽泛，因 `update_goal` 仅能改 `status`，直接在 `plan.json` 绑定具体交付范围与验收检查，不要另建冲突 Goal）；存在冲突的未完成 Goal 则先询问；无未完成 Goal 时按用户请求的完整计划或里程碑自动调用 `create_goal`（未指定预算时不设 `token_budget`）。启用完整看板时，先在前台 PTY 启动或复用 `coordination.py --manifest ... --reuse`（不用 `Start-Process`），拿到回环 URL 后再调用 `mcp__codex_app__open_in_codex`（省略 `tabId`）打开 Codex 桌面版右侧面板，并核实 `panelLoaded: true`（`uiGets >= 1 && statePolls >= 1`；若面板打开器不可用则输出看板 URL 供手动打开）。禁止把 Goal 缩窄为首批子集提前结案；后续波次或可询问的门禁/提交推送授权未处理完前不标记 `complete`。

未附带任务时，优先沿用当前计划、manifest 与匹配的原生 Codex Goal；若已有运行中看板则直接复用，没有计划时先确认里程碑再规划批次。
