# Live Desktop coordination

Use this workflow when the user requests live collaboration. The Project Orchestrator (`Lead`) assigns work, enforces thin-coordinator boundaries (never pre-editing `blocked` downstream `files_modified` or undeclared shared files during active waves), and owns final acceptance. Each online worker writes only to its own event directory and reads the other selected directories.

## Open a run

From the installed swarm skill directory, create a new run in a workspace-local gitignored scratch directory (never `$env:TEMP`, `GetTempPath()`, or Windows AppContainer sandbox `AC\Temp`, which are ephemeral or rejected by `run.py init`). `run.py init` automatically creates `Lead` as the coordinator—omit `--member Lead`, and never assign `Lead` as `--to` or `--reviewer`. Keep `spawn_agent` `task_name == board member` 1:1. For isolated workers, pass `--member A=ABSOLUTE_EXISTING_OUTBOX` to bind the directory that worker can write to in its own checkout.

```text
python -B scripts/run.py init RUN_DIRECTORY --name sprint --member A [--member B=ABS_OUTBOX]
python -B scripts/coordination.py --manifest RUN_DIRECTORY/manifest.json [--plan plan.json] --reuse
```

Run `coordination.py --manifest ... [--plan plan.json] --reuse` **first** in a foreground PTY (never via `Start-Process` or detached background wrappers) so the loopback server stays alive. Passing `--plan plan.json` lets the live board group tasks by Wave, show unassigned/blocked downstream tasks, render `已放行 R / T` progress, and automatically default `#mode` to `"workflow"` when communication edges are absent. `coordination.py` writes a sibling `board-server.json` next to `manifest.json` (never inside actor directories or archives) so `--reuse` returns the URL of an already healthy board server across turns or Goal continuations (opt out with `--no-server-info`). Only **after** the server prints its loopback URL, pass it to `open_in_codex` (and **omit `tabId`**):

```text
mcp__codex_app__open_in_codex({target: {type: "browser", url}, placement: "right"})
```

For dependency readiness, run `python -B scripts/waves.py plan.json --manifest MANIFEST` from the Teamwork skill directory using actual run paths. If the panel opener is unavailable, give the user the printed URL to open manually.

### Wait for a queued open

A `queued` result means the host accepted the open request. Keep that single request pending and wait for the current chat to be visible; ask the user to bring the chat forward if needed. Reserve `cua_repl` for a separate task that requires direct UI interaction.

Confirm loading via `python -B SWARM/scripts/run.py status --manifest MANIFEST --compact` or `GET <url>api/health`: check `server.running: true`, `server.panelLoaded: true` (`uiGets >= 1` and `statePolls >= 1`, and that `eventCount` / `lastStateAt` reflects newly written receipts). If local HTTP probing is unavailable, ask the user to confirm the panel is visible and check task state via `run.py status`.

## Inspect status, brief, and audit

Run from any directory (no actor outbox `cwd` required):

```text
python -B SWARM/scripts/run.py status --manifest MANIFEST [--compact] [--recent N] [--plan plan.json] [--task TASK] [--actor ACTOR] [--include-text]
python -B SWARM/scripts/run.py brief --manifest MANIFEST --plan plan.json (--task T | --ready) [--root REPO_ROOT] [--receipt-dir DIR] [--role implementer|reviewer] [--contracts FILE] [--format text|json]
python -B SWARM/scripts/run.py audit --plan plan.json --manifest MANIFEST --root REPO_ROOT [--receipt TASK=FILE ...]
```

- Run `waves.py` + `run.py status --compact` whenever a worker submits or finishes.
- Run `run.py audit` at wave boundaries to detect `blockedOrUnstarted` edits, `undeclared` working-tree modifications, or `swarm-delivery-manifest/v1` receipt drift.
- Use `run.py brief --ready` (or `--task T --role reviewer`) to generate compact implementer/reviewer briefs, and **paste each task's `Workdir`, `Submit/Review commands`, and `Hygiene` lines verbatim** into the worker prompt (never paraphrase as "use the brief command").
- `brief --role reviewer` auto-resolves the submitted artifact by SHA-256 across `--receipt-dir`, `run/receipts/`, and the owner's outbox (never expect `--receipt-dir <reviewer-outbox>` to point to the owner's receipt).

## Post, deliver, and receive

Run writer commands **from your assigned outbox** (if run from the wrong cwd, `run.py publish` hints the expected actor and outbox path). Use absolute paths for scripts, manifest, and artifacts. Choose a stable, task-scoped `--id` (such as `<task>-msg1`, `<task>-assign`, `<task>-v1`, `<task>-r1`, `<task>-release`) and reuse it only when retrying that exact operation.

### Native `send_message` vs `member_mailbox.py` boundary

- **Native-messaging hosts (`send_message` / host task return):** Use native `send_message` or host returns for normal coordination, and **stop empty `member_mailbox.py inbox` polling**. Reserve `member_mailbox.py` for durable cross-restart decisions/blockers that must survive session restarts.
- **Polling-only hosts (or durable escalation):**

```text
python -B SWARM/scripts/member_mailbox.py --manifest MANIFEST send --to B --task build --id build-q1 --text "Ready to review?"
python -B SWARM/scripts/member_mailbox.py --manifest MANIFEST inbox --availability idle --wait-seconds 30
python -B SWARM/scripts/member_mailbox.py --manifest MANIFEST reply A/message/build-q1 --text "Reviewing it now"
python -B SWARM/scripts/member_mailbox.py --manifest MANIFEST status A/message/build-q1
```

### Receipts and board transitions

For multi-file deliverables, pack a deterministic `swarm-delivery-manifest/v1` receipt via `run.py pack` or one-shot `publish submit --files` (Lead can verify every file digest at release with `--verify-root REPO_ROOT [--strict-verify]`). Note that `assign` / `assign-wave` do **not** accept `--text`, while `submit`, `approve`, `changes`, and `release` all require `--text` (plus `--artifact` or `--files` on `submit`).

```text
# Lead outbox (`assign-wave` already syncs `plan.json` depends internally; use `sync-depends` standalone only without assigning):
python -B SWARM/scripts/run.py publish --manifest MANIFEST assign-wave --plan plan.json [--wave N] [--actor TASK=A ...] [--reviewer TASK=R ...]
python -B SWARM/scripts/run.py publish --manifest MANIFEST sync-depends --plan plan.json
python -B SWARM/scripts/run.py publish --manifest MANIFEST release --task build --id build-release --submission A/submit/build-v2 --artifact FILE --text "Accepted artifact and review" [--verify-root REPO_ROOT] [--strict-verify]

# Worker outbox (one-shot multi-file receipt + submit, or standalone pack + --artifact):
python -B SWARM/scripts/run.py pack --task build --root REPO_ROOT --out RECEIPT.json --file PATH [--file PATH ...] [--plan plan.json] [--check "CMD -> RESULT"] [--note "..."]
python -B SWARM/scripts/run.py publish --manifest MANIFEST submit --task build --id build-v1 --files PATH [PATH ...] --root REPO_ROOT --receipt-out RECEIPT.json [--plan plan.json] [--check "CMD -> RESULT"] --text "Evidence from normal entry point" [--input UP=SHA]

# Writable peer reviewer outbox:
python -B SWARM/scripts/run.py publish --manifest MANIFEST {approve|changes} --task build --id build-r1 --submission A/submit/build-v1 --artifact SUBMITTED_FILE --text "Independently repeated the check"
```

On `{approve|changes}`, `--artifact SUBMITTED_FILE` must be the submitted deliverable or receipt matching the submission's SHA-256 `version` (not a separate review report JSON; cite any separate report path in `--text`). Keep temporary probe scripts (`probe_*.js`) and dumps outside `members/` so actor outboxes contain only board event JSONs and explicit delivery/review artifacts.

| Type | Author and meaning |
| --- | --- |
| `assign` / `assign-wave` | Lead sets the executor in `to` (default `actor == task_id` in `assign-wave`). For independent board-signed review set `requires_review: true` (`review_mode: "peer"`) and name a different writable actor in `reviewer`. |
| `depends` | Lead records an explicit task dependency in `dependsOn` (`sync-depends` or `assign-wave`). |
| `message`, `reply`, `ack` | Durable mailbox entries addressed to `@B` (use `replyTo` for receipts). On native-messaging hosts, reserve for durable cross-restart blockers/decisions. |
| `submit` | Executor checks the deliverable and publishes its SHA-256 (or `swarm-delivery-manifest/v1` receipt via `--files`) plus required `--text` and upstream `--input UP=SHA` pins. |
| `changes`, `approve` | Assigned writable peer reviewer inspects that submission, records its digest, and references `--submission`. Executor fixes blockers and submits a fresh version. |
| `release` | Lead verifies the artifact/receipt (`--verify-root` for multi-file manifests) and required review, then records the current version. Marks board acceptance only; Git commit/push/merge keep their own authorization. |

Sentinel derives pending, returned and stale reviews during each refresh. For `review_mode: "readonly"` (subscription review), do not assign an unwritable board `reviewer`; collect findings via the host and record the external task ID, reviewed digest, verdict, and findings in Lead's `release --text` and verification report (Lead never impersonates a reviewer).

After the last receipt, run `python -B scripts/coordination.py --manifest <manifest.json> --archive <new-directory>` before disposing of worktrees. Reopen the archive's `manifest.json` with `coordination.py --manifest ...` to inspect the archived state and retain accepted artifacts separately.
