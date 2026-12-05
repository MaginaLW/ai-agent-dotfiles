# Dispatch and review

Follow the host's global delegation, privacy, subscription-routing (`desktop_run_task` vs `spawn_agent`), concurrency, and history-fork (`fork_turns`) rules. Apply the Swarm rules below to task slicing, handoff briefs, Windows execution resilience, continuous execution, and review.

## Before dispatch

Read the relevant plan or task breakdown once and reuse the existing tracker; do not require a separate planning artifact. Map sequential dependencies and ready independent work.

- **Token-aware slicing:** Divide by deliverable feature, module, or investigation question; assign diagnosis, implementation, focused tests, and verification for a package to the same executor. Merge tightly coupled high-overlap producer/consumer pairs rather than splitting across waves with little parallelism, yet keep each code worker cohesive (~1–4 related files; avoid piling 6+ multi-subsystem files into a 100-turn worker) and batch related edits/checks instead of single-line micro-turns. Freeze a tiny 10–15 line contract slice first and pass it via `--contracts FILE` in `run.py brief` when dependencies exist. Skip proactive `--help` or full-reference sweeps on routine runs.
- **1:1 naming & concurrency:** Enforce `spawn_agent` `task_name == board member` 1:1 (which matches `assign-wave`'s default `task_id` actor mapping). Respect host concurrent allowances, avoid overlapping writes or parallel heavy checks against shared resources, and obtain human approval before exceeding an authorized concurrent limit. Do not split trivial work to fill capacity.
- **Compact self-contained briefs (`run.py brief`):** Run `run.py brief --manifest MANIFEST --plan plan.json --ready [--root REPO_ROOT] [--receipt-dir DIR] [--contracts FILE]` and **paste each task's `Workdir`, `Submit command`, and `Hygiene` lines verbatim** into its `spawn_agent`/`desktop_run_task` prompt (never paraphrase as "use the brief command"). Add only task-specific constraints and non-goals, and instruct workers to return `NEEDS_CONTEXT` instead of guessing.
- **Anti-reread rule:** `AGENTS.md` is already injected into agent context—do not re-read `AGENTS.md`. Workers briefed via `run.py brief` already have exact instructions and commands, so they need not read `swarm/SKILL.md` or `coordination.md`.
- **Fresh workers per wave/task:** Reuse an instance only within the same un-released task while context stays light; spawn a fresh `fork_turns: "none"` instance for each new wave, new task, required independent review, or heavy/stale context. Never send cross-wave `followup_task` or `send_message` to released-wave workers; retire completed subscription workers with `desktop_task_stop` after retrieving accepted changes, and keep run/scratch files in a workspace-local gitignored directory (never `$env:TEMP` or `GetTempPath()`). Adapt [implementer-prompt.md](implementer-prompt.md) when authoring manual briefs.
  - **2-round `changes` rework cap:** Stop automatic rework loops after 2 `changes` rounds and escalate to Lead to adjudicate scope, split the task, or record advisories; avoid multi-round `followup_task` loops on heavy (>300K) contexts (spawn a fresh `fork_turns: "none"` worker with concise blocker context if re-scoped).
  - **Post-restart dormant agents:** `list_agents` may omit dormant subagents after a session restart while `/root/<name>` remains reserved; if `spawn_agent` returns `agent path '/root/<name>' already exists` for an unfinished task, resume it with `followup_task` rather than failing.

Distinguish owner/platform prohibitions from stage boundaries: a read-only preparation worker can be told "inspect only; do not edit in this stage" without inventing a task-wide ban. Missing authority pauses only the affected action.

## Windows execution resilience

- **Segmented file reads:** Read files in targeted line ranges or symbol slices (`rg -n` then bounded slices). Avoid giant `Get-Content -Raw` or full-file dumps on large files/logs.
- **Avoid >32 KB command-line overflow (`os error 206`):** Windows CreateProcess caps command lines around 32 KB. Never pass huge inline scripts, long JSON blobs, or giant multi-line prompts as CLI arguments—write a temporary script file in workspace scratch or pipe via stdin (`python -` / `pwsh -File`).
- **Worktree sandbox fallback (`attach_worktree`):** When a spawned worktree lies outside the root sandbox (or write permissions restrict inline interactive steps), use `attach_worktree` to bind the worker to that path and batch file writes, targeted tests, and `run.py publish submit --files ...` into clean, minimal turns.
- **Keep default PowerShell on Windows:** Never pass `shell: "bash"` to `exec_command` on Windows hosts (avoids `WindowsApps\bash.exe` MSIX launcher failures).

## Execute continuously (thin coordinator)

For a live Desktop team board, member mentions, or a visible review chain, follow [the coordination protocol](coordination.md). Project Orchestrator (`Lead`) acts as a thin coordinator:

- **Anti-jump-ahead discipline:** NEVER pre-edit `blocked` downstream `files_modified` or undeclared shared files during active waves.
- **Status & audit cadence:** Run `waves.py` + `run.py status --manifest MANIFEST --compact --plan plan.json` whenever a worker submits or finishes, and dispatch ready unassigned work. Run `run.py audit --plan plan.json --manifest MANIFEST --root REPO_ROOT` at wave boundaries to verify zero `blockedOrUnstarted`, `undeclared` edits, or receipt drift before releasing or advancing waves.
- **Native `send_message` vs `member_mailbox.py`:** On native-messaging hosts (`send_message` / host return), stop empty `member_mailbox.py inbox` polling; reserve `member_mailbox.py` for durable cross-restart decisions/blockers or polling-only hosts.
- **Flow control:** Continue independent work while agents run, starting successors from released results without waiting for unrelated branches. If investigations duplicate effort, shared writes conflict, or results accumulate faster than integration, pause the affected expansion and resolve the bottleneck. Inspect key changes and raw evidence from handoffs (`DONE`, `DONE_WITH_CONCERNS`, `NEEDS_CONTEXT`, `BLOCKED`) and never retry an unchanged failure mechanically.

## Risk-tiered dual-path review and integration

Check requirements and quality together at a delivery boundary using one combined review pass (adapt [reviewer-prompt.md](reviewer-prompt.md)), matching the task's `review_mode` in `plan.json`:

- **Writable peer review (`"requires_review": true`, `"review_mode": "peer"`):** Assign a different writable actor (`--reviewer`) with its own outbox so it signs `approve` or `changes` on the board before Lead releases. Best for high-risk contracts, `plan_review`, or critical multi-component joins. Lead never impersonates a reviewer.
- **Read-only subscription review (`"review_mode": "readonly"`):** Omit `requires_review: true`; dispatch `desktop_run_task(..., role: "review", workspaceMode: "readonly")`, collect the verdict through the host, and record the external task ID, reviewed SHA-256 digest, verdict, and key findings in Lead's `release --text` and verification report.
- **Leaf self-review (`"review_mode": "self"`):** Focused executor self-review plus explicit check for low-risk leaf tasks or explicitly waived joins.

Fix actual blockers and recheck only affected parts. Verify multi-file `swarm-delivery-manifest/v1` receipts with `release --verify-root REPO_ROOT [--strict-verify]`. Inspect final artifact state or `git diff`/`git status` before reporting.

## Boundaries and fallback

A success report alone is not proof. Keep commits, pushes, messages, publication, deletion, paid calls, credentials, production changes and live approvals within their actual boundaries. If delegation is unavailable or a single immediate operation would cost less inline than a handoff, execute inline with the same acceptance and review responsibilities; never spawn substitute processes solely to mimic agent roles.

**Subscription-route cooldown:** When `desktop_run_task` returns `subscription_route_unavailable`, stop retrying `desktop_run_task` on every subsequent wave in the same session; fall back cleanly to native `fork_turns: "none"` `spawn_agent` and retry subscription dispatch at most once after >= 30 minutes at a new phase boundary or upon explicit user confirmation that quota/routes recovered.
