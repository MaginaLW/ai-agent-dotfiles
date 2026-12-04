# Goal Execution and Continuation

Use the Lead chat's native Codex Goal to carry the full verified milestone outcome and approved scope across turns.

## When to create or reuse a Goal

- **Skip a Goal** for planning-only requests (including Plan Mode), lightweight single-wave `readonly` reviews, simple single-owner serial tasks that need no board, or when the user explicitly opts out of Goal tracking.
- **Check `get_goal` first** before dispatching or resuming `$teamwork` / `/teamwork` delivery:
  - **Matching unfinished Goal:** Continue using it. Because `update_goal` only changes `status`, if the UI-set `objective` is vague, keep that Goal and bind the concrete deliverable scope, verification checks, and acceptance criteria inside `plan.json` (and reference `plan.json` in board state).
  - **Conflicting unfinished Goal:** Do **not** call `create_goal`. Ask the user how to resolve the conflict before proceeding.
  - **No unfinished Goal (none, or prior Goal is `complete`):** Treat the user's `$teamwork` or `/teamwork` delivery request as explicit authorization to call `create_goal`. Omit `token_budget` unless the user explicitly requested one. Bind `objective` to the **full** requested plan or milestone and its verifiable acceptance outcome—never narrowed to only Wave 1 or already-completed prep tasks.

## Goal continuation loop

On each delivery turn or Goal continuation:

1. Re-run `python -B scripts/waves.py plan.json --manifest MANIFEST` and `python -B ../swarm/scripts/run.py status --manifest MANIFEST --compact --plan plan.json` using the run's actual paths. Check existing worker handles.
2. Verify delivered versions (`swarm-delivery-manifest/v1` receipts or artifacts) and required reviews, release accepted inputs (`publish release`—using `--verify-root REPO_ROOT [--strict-verify]` at boundaries), and run `run.py audit` at wave boundaries to confirm zero drift or out-of-scope edits.
3. Dispatch the next authorized `ready` wave/tasks via `assign-wave` + `brief --ready` using fresh `fork_turns: "none"` workers (`task_name == board member`).
4. Retire workers from `released` waves (never send cross-wave `followup_task` or `send_message` to released workers; call `desktop_task_stop` for retired subscription workers after retrieving accepted deliverables).
5. Continue independent authorized work while waiting on blocked branches. Diagnose recoverable failures before retrying, and proactively ask the user for missing decisions or authorizations (budget, commit/push, merge, or external gates) instead of stopping silently or shrinking scope.

## Waiting on async Asks and active-Goal cap

When waiting on an async Ask (`request_user_input_async`), keep the turn open so the card remains answerable, and **never** tight-poll with 60s `clock.sleep` loops:

- Use backed-off long sleep windows: `5m -> 15m -> 30m -> 60m` (each wakes immediately on new user input).
- Under an active Goal with no independent work left, enforce a bounded cap (~60m total, or 2–3 long windows). When the cap is reached with no reply, call `update_goal` with `status: "blocked"` and end the turn with a concise blocker audit summary (what is complete, what exact user decision/approval is pending, and how to resume).

## Closing the Goal

- Never narrow a Goal to a completed subset or call `update_goal` with `complete` while requested follow-on waves, required closeout (including requesting pending commit/push/merge approval when changes are ready), or resolvable authorization gates remain unaddressed.
- Call `update_goal` with `status: "complete"` only after the full requested milestone objective, integration checks, milestone acceptance, and agreed closeout are satisfied—or after the user explicitly narrows or waives remaining items.
- Remember: a board `release` unlocks downstream board tasks only; Git commit/push/merge, deployment, and other externally gated actions keep their own explicit authorization.
