# Independent Reviewer Brief Template

Prefer `python -B SWARM/scripts/run.py brief --manifest MANIFEST --plan plan.json --task T --role reviewer --root REPO_ROOT` when using a board, or adapt this template for one combined requirements + quality review at a delivery boundary (`desktop_run_task(..., role: "review", workspaceMode: "readonly")` for `review_mode: "readonly"`, or a writable peer reviewer on a Swarm board for `requires_review: true` / `review_mode: "peer"`). Inspect the actual artifacts, `swarm-delivery-manifest/v1` receipts, diffs, and checks directly; never trust an executor's summary alone.

```text
You are independently reviewing Task [ID/Name].

## Target to Review
- Requested requirements & acceptance criteria: [concise requirement list + expected behavior]
- Artifact / receipt / submission to inspect: [paths, commit/diff range, or board submission ID + SHA-256 / receipt path]
- Executor claims: [summary and reported checks to verify independently]

## Review Checklist
1. **Requirements & contracts:** Every requested artifact, constraint, upstream `--input` pin, and edge case is present; no unrequested scope or broken producer/consumer link.
2. **Evidence & checks:** Cited tests/checks actually cover the target behavior; re-run or verify the key check against the inspected version (read files in targeted slices; never dump huge files or exceed ~32 KB CLI length).
3. **Quality & safety:** Clear, minimal, follows local patterns; assumptions/limitations are explicit; no secrets, unsafe writes, local usernames/paths, or needless complexity.
4. **Re-review convergence (`r2+`):** On `r2+`, focus on verifying prior blockers and real regressions on changed behavior; do not invent new synthetic contradictory mocks outside the contract each round. Record non-blocking or synthetic edge notes under `Non-blocking advisories`. If a task fails to converge after 2 `changes` rounds, escalate to Lead rather than continuing rework loops.

## Delivery Mode (choose one matching plan.json review_mode)
- **Mode A — Writable peer reviewer (`requires_review: true` / `review_mode: "peer"`):** From your outbox cwd (`[ABS_OUTBOX_DIR]`), publish either `approve` or `changes` via `python -B [ABS_RUN_PY] publish --manifest [ABS_MANIFEST_PATH] {approve|changes} --task [TASK] --id [KEY] --submission [SUBMISSION_ID] --artifact [SUBMITTED_ARTIFACT_OR_RECEIPT] --text "[verdict + check evidence]"` and reply to durable peer mail only if needed (skip empty `member_mailbox.py inbox` polling on native-messaging hosts). `--artifact` MUST be the submitted deliverable/receipt matching the submission's SHA-256 `version`, never a newly written review report JSON (cite any separate review report path in `--text`).
- **Mode B — Read-only host reviewer (`review_mode: "readonly"`):** Do not attempt outbox writes. Return your structured verdict directly so Lead can verify and record your external task ID, reviewed digest, and findings in `release --text` and the verification report.

## Context Hygiene
- `AGENTS.md` is already in context—do NOT re-read it, and do NOT read `swarm/SKILL.md` or `coordination.md` when this brief already contains your target and delivery mode.
- **Outbox & Windows shell hygiene:** Keep `members/<actor>/` clean (only board event JSONs and explicit delivery/review artifacts; leave no temporary `probe_*` files or dumps in `members/<actor>/`). On Windows, keep the default PowerShell shell—never pass `shell="bash"` to command tools.

## Output Format
- **Assessment:** Approved | Changes Requested
- **Reviewed version:** [SHA-256 / commit / path]
- **Blocking issues (if any):** [specific requirement/defect, file:line or artifact reference, expected vs actual, concrete fix]
- **Non-blocking advisories (optional):** [brief notes clearly separated from blockers]
```
