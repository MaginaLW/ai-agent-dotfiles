# Implementer / Executor Brief Template

Prefer `python -B SWARM/scripts/run.py brief --manifest MANIFEST --plan plan.json --task T --root REPO_ROOT --receipt-dir DIR` to generate this brief automatically. When writing a brief manually for Codex workers (`desktop_run_task` or `spawn_agent` with `fork_turns: "none"` and `task_name == board member`), include only the facts needed for the current stage:

```text
You are executing Task [ID/Name]: [one-line outcome].

## Scope and Non-Goals
- Deliverable: [exact file(s) / files_modified]
- Out of scope: [what NOT to touch; never edit other tasks' files_modified]
- Confirmed constraints & contract digest: [only verified invariants / 10-15 line contract or --contracts path]

## Inputs and Acceptance
- Entry points / pointers: [exact paths, line ranges, symbols, or commands]
- Dependencies / inputs: [upstream task IDs + released SHA-256 digests, if any]
- Write ownership & workspace: [allowed paths; worktree/shared/readonly boundary]
- Acceptance check: [exact command(s) or observable truth to verify]

## Swarm Board (include only when using a shared board)
- Manifest: [ABS_MANIFEST_PATH]
- Member & outbox cwd: [MEMBER_NAME] at [ABS_OUTBOX_DIR]
- Recipients: [named peers, e.g. Lead, B]
- Submit on completion (from outbox cwd):
  python -B [ABS_RUN_PY] publish --manifest [ABS_MANIFEST_PATH] submit --task [TASK] --id [TASK]-v1 --files [PATH ...] --root [ABS_REPO_ROOT] --receipt-out [ABS_RECEIPT_JSON] --plan [ABS_PLAN_JSON] --check "[CMD -> RESULT]" --text "[SUMMARY]" [--input UP=SHA256]
  (Or use --artifact [FILE] for single-file artifacts; --text is always required.)
- Messaging: On native-messaging hosts (send_message / host return), do NOT poll empty member_mailbox.py inbox; reserve member_mailbox.py for durable cross-restart blockers/decisions or polling-only hosts.

## Rules & Windows Hygiene
- Context hygiene: `AGENTS.md` is already in context—do NOT re-read it, and do NOT read `swarm/SKILL.md` or `coordination.md` when this brief gives your exact commands.
- Segmented reads & CLI size limit: Read files in targeted slices (`rg -n` + bounded line ranges); never dump huge files with `Get-Content -Raw`. Never exceed ~32 KB in one inline command (`os error 206`)—write a scratch script or pipe via stdin instead.
- Worktree sandbox: If your worktree lies outside the root sandbox, use `attach_worktree` if available and batch file writes, targeted tests, and `submit` cleanly.
- Escalate with `NEEDS_CONTEXT` or `BLOCKED` instead of guessing if a decisive input, file, or permission is missing.
- Self-review diff/output and run the acceptance check before reporting back; do not commit unless explicitly authorized.

## Report Format
- **Status:** DONE | DONE_WITH_CONCERNS | BLOCKED | NEEDS_CONTEXT
- **Summary & files:** what changed or was produced (paths + SHA-256/receipt/event ID if submitted)
- **Verification:** exact commands/checks run and observed results
- **Concerns / gaps:** anything unresolved or outside scope
```
