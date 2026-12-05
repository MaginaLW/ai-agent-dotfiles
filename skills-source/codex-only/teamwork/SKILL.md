---
name: teamwork
description: Plan and resume coordinated multi-person or multi-agent delivery in dependency waves. Use for cross-task prerequisites, version-bound review, integration, milestone acceptance, 依赖批次, 多阶段协作, 里程碑验收 or 团队交付.
---

# Teamwork

Treat invoked skill text + CLI cheatsheet as self-sufficient for normal runs—do **not** proactively read all `references/` or run `--help` probes unless hitting an edge case. On resume, check `get_goal`, run `python -B scripts/waves.py plan.json --manifest MANIFEST`, and open only needed references.

**Lightweight vs full-board boundary:** Use Teamwork + Swarm (`plan.json`, `waves.py`, `run.py`, `coordination.py`) for `>= 2` dependency waves with writable deliverables, SHA-256 pins, writable peer `requires_review: true` gates, multi-turn Goal resume, or explicit board requests. Skip board ceremony for single-wave `readonly` reviews or simple serial tasks.

1. **Plan, slice & review.** Declare `files_modified`, `verify`, and `depends_on` (code + tests share one owner). Merge tightly coupled high-overlap pairs rather than over-sharding, yet keep each code worker cohesive (~1–4 related files; don't pile 6+ multi-subsystem files into one 100-turn worker), or freeze a 10–15 line contract slice (`--contracts FILE` in `run.py brief`). Set join `review_mode`: `"peer"` + `requires_review: true` (writable reviewer signs `approve`/`changes`), `"readonly"` (host `desktop_run_task(..., role: "review", workspaceMode: "readonly")` verdict in `release --text`), or `"self"`. Never assign an unwritable reviewer to `requires_review: true`. [Plan format](references/waves.md) · [Review policy](references/review.md)
2. **Validate waves.** Run `python -B scripts/waves.py plan.json`. Fix exit-2 errors and inspect `warnings` (such as fan-in joins missing `requires_review: true`/`review_mode`, empty `files_modified`, or extra board tasks). [Warnings & mid-run rules](references/waves.md#validation-warnings-and-mid-run-plan-discipline)
3. **Native Goal.** Skip for planning/Plan Mode/lightweight work or opt-out. Call `get_goal` first: reuse matching unfinished Goal (bind vague UI `objective` in `plan.json`; `update_goal` only sets `status`), ask on conflict, or auto-call `create_goal` (omit `token_budget`) for the **full** milestone. For async Asks (`request_user_input_async`), never tight-poll 60s loops: use `5m -> 15m -> 30m -> 60m` backoff and a ~60m cap before `update_goal` `blocked`. [Goal lifecycle](references/goal-execution.md)
4. **Live board.** Start/reuse **first** in a foreground PTY (`coordination.py --manifest MANIFEST --plan plan.json --reuse`; never `Start-Process`), then call `mcp__codex_app__open_in_codex({target: {type: "browser", url}, placement: "right"})` without `tabId`. Keep `queued` pending while advancing independent work; verify `panelLoaded: true` (`uiGets >= 1`, `statePolls >= 1`). [Coordination](../swarm/references/coordination.md#open-a-run)
5. **Execute & retire cleanly.**
   - Init in a workspace-local gitignored scratch dir (never AppContainer temp/`$env:TEMP`); omit `--member Lead`. Use `assign-wave` (already runs `sync-depends` internally—skip redundant `sync-depends` beforehand; use standalone `sync-depends` only without assigning).
   - **Thin coordinator:** NEVER pre-edit `blocked` downstream `files_modified` or undeclared shared files during active waves. Run `waves.py` + `run.py status --compact` on worker submit/finish, and `run.py audit` at wave boundaries.
   - **Dispatch & messaging:** Enforce `spawn_agent` `task_name == board member` 1:1. Generate briefs with `run.py brief --ready` and **paste each task's `Workdir`, `Submit/Review commands`, and `Hygiene` lines verbatim** into the worker prompt (never paraphrase as "use the brief command"; briefed workers skip `swarm/SKILL.md`/`coordination.md` and `AGENTS.md` re-reads). On native `send_message` hosts, stop empty `member_mailbox.py inbox` polling; reserve it for durable cross-restart blockers or polling-only hosts.
   - **Fresh waves, rework cap & cooldown:** Spawn fresh `fork_turns: "none"` workers per wave/task; no cross-wave `followup_task`/`send_message` to released workers; call `desktop_task_stop` after retrieving deliverables. Cap rework at 2 `changes` rounds (escalate to Lead after 2 `changes` rounds rather than endless `v3`/`v4` loops). On `subscription_route_unavailable`, fall back to `spawn_agent` and retry subscription at most once after >= 30m at a new phase boundary or user confirmation.
   - **Mid-run edits:** Never mutate/delete `released` tasks (revise via `v2`). After refining unstarted tasks, re-run `waves.py` (and `sync-depends` if `depends_on` changed).
6. **Verify & close.** Reconcile deliverables, input pins, `release --verify-root --strict-verify`, and integration checks in [verification-report.md](assets/verification-report.md). Call `update_goal` `complete` only after full milestone + closeout (commit/push/merge keep separate approvals).

## Compact CLI cheatsheet (`../swarm/scripts/`)

```text
python -B scripts/waves.py plan.json [--manifest MANIFEST]
python -B ../swarm/scripts/run.py init RUN_DIR --name RUN --member A [--member B=ABS_OUTBOX]
python -B ../swarm/scripts/run.py publish --manifest MANIFEST assign-wave --plan plan.json [--wave N] [--actor TASK=A ...] [--reviewer TASK=R ...]   # also syncs depends
python -B ../swarm/scripts/run.py publish --manifest MANIFEST sync-depends --plan plan.json   # standalone only
python -B ../swarm/scripts/run.py brief --manifest MANIFEST --plan plan.json (--task T | --ready) [--root REPO_ROOT] [--receipt-dir DIR] [--role implementer|reviewer] [--contracts FILE] [--format text|json]
python -B ../swarm/scripts/run.py pack --task T --root REPO_ROOT --out RECEIPT.json --file PATH [--file PATH ...] [--plan PLAN] [--check "CMD -> RESULT"] [--note "..."]
python -B ../swarm/scripts/run.py publish --manifest MANIFEST submit --task T --id T-v1 --files PATH [PATH ...] --root REPO_ROOT --receipt-out RECEIPT.json [--plan PLAN] [--check "..."] --text "SUMMARY" [--input UP=SHA]
python -B ../swarm/scripts/run.py publish --manifest MANIFEST {approve|changes} --task T --id T-r1 --submission SUBMIT_ID --artifact SUBMITTED_FILE --text "VERDICT"
python -B ../swarm/scripts/run.py publish --manifest MANIFEST release --task T --id T-release --artifact FILE --text "EVIDENCE" [--submission SUBMIT_ID] [--verify-root REPO_ROOT] [--strict-verify]
python -B ../swarm/scripts/run.py audit --plan plan.json --manifest MANIFEST --root REPO_ROOT [--receipt TASK=FILE ...]
python -B ../swarm/scripts/run.py status --manifest MANIFEST [--compact] [--recent N] [--plan plan.json] [--task T] [--actor A] [--include-text]
python -B ../swarm/scripts/coordination.py --manifest MANIFEST [--plan plan.json] --reuse
```
