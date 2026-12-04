# Planning and resuming a run

The manifest, event directories and read-only board belong to the sibling swarm skill. The plan is a UTF-8 JSON file held by the lead. It stores task definitions only. The same file works before any workers exist, during a live run and alongside a board archive.

## Import an existing GSD phase

From the installed teamwork directory, point to one existing phase directory and a local copy of the official GSD tool. PowerShell 7 example:

```powershell
python -B scripts/import_gsd.py <phase-directory> --gsd-tools <path-to-gsd-tools.cjs> --run export-format > plan.json
python -B scripts/waves.py plan.json
```

Choose a new output filename. Check the import exit status before consuming it. The converter calls Node and GSD’s `frontmatter get` against temporary copies. The resulting plan works with Python alone. Each GSD `*-PLAN.md` becomes a teamwork task, preserving its ID, declared write paths and intra-phase dependencies. Its `verify` text contains the source’s observable truths and explicit verification sections in a JSON array string that preserves multiline checks. Graph validation rejects unresolved external prerequisites and conflicting writes. A GSD plan with a human checkpoint needs an explicit gate and owner in a manually prepared plan. Previous GSD summaries supply handoff evidence; progress in this run follows swarm receipts.

## Native plan format

```json
{
  "run": "export-format",
  "plan_review": "plan",
  "tasks": [
    {"id": "plan", "verify": "Trace both format requirements to a consumer check", "requires_review": true, "review_mode": "peer"},
    {"id": "writer", "depends_on": ["plan"], "files_modified": ["src/writer.py"], "verify": "Export two rows and check quoting", "review_mode": "self"},
    {"id": "reader", "depends_on": ["plan"], "files_modified": ["src/reader.py"], "verify": "Read quoted fields through the public entry point", "review_mode": "self"},
    {"id": "integration", "depends_on": ["writer", "reader"], "verify": "Round-trip a quoted field through both public entries", "requires_review": true, "review_mode": "peer"},
    {"id": "milestone", "depends_on": ["integration"], "verify": "Reconcile both requirements against the round-trip evidence", "review_mode": "readonly"}
  ]
}
```

The required fields are the swarm run name, a nonempty task list, and each task’s unique `id` and `verify` text. Supply `depends_on` for inputs and `files_modified` for write ownership. Paths are literal repository-relative files or directory trees. The checker treats Windows path case and separators alike. Omitting either array means empty.

### Review configuration (`requires_review` and `review_mode`)

Each task supports an optional `review_mode`: `"peer" | "readonly" | "self"`:

- `"peer"` (with `requires_review: true`): an independent writable peer actor with its own outbox signs `approve`/`changes` on the board before Lead releases. Setting `review_mode: "peer"` without `requires_review: true` emits a non-blocking warning.
- `"readonly"` (omit `requires_review` or keep it `false`): independent review runs through a read-only host worker (`desktop_run_task(..., role: "review", workspaceMode: "readonly")`) that cannot write an outbox; Lead records the external task ID, reviewed digest, verdict, and evidence in `release --text` and the verification report (Lead never impersonates a reviewer).
- `"self"` (omit `requires_review` or keep it `false`): focused executor self-review suffices for routine leaf tasks or explicitly waived gates.
- Combining `review_mode: "readonly"` or `"self"` with `requires_review: true` is invalid and raises a schema error (exit 2).
- Set `plan_review` only if the plan itself needs versioned board-signed review. Every other task in that case must descend from the named root gate.

### Token-aware task slicing

Keep wave graphs lean to avoid extra handoff and coordination overhead:

- **Merge tightly coupled high-overlap pairs:** If a producer and consumer edit tightly coupled symbols or share heavy context with little real parallelism, keep them in one task/owner instead of splitting across waves.
- **Freeze a 10–15 line contract slice first:** When two parallel tasks must agree on a schema, CLI signature, or API shape, freeze a tiny 10–15 line contract file/digest upfront (or in Wave 1) and pass `--contracts FILE` to `run.py brief` rather than creating oversized multi-wave coordination chains.

## Validation, warnings, and mid-run plan discipline

Run from the installed teamwork directory:

```text
python -B scripts/waves.py plan.json
python -B scripts/waves.py plan.json --manifest manifest.json
```

Preflight checks unknown/duplicate identifiers, cycles, invalid `review_mode` values/combinations, and unordered writers of overlapping paths, even if they sit at different depths. It cannot infer undeclared paths or interfaces; the lead checks what workers will really touch. A malformed plan/manifest exits 2. A valid query exits 0 and produces JSON—including a non-blocking `"warnings"` array and `complete`—even when some work is blocked; consumers must inspect `warnings`, the task statuses, and `complete`.

Declare `files_modified` for every writable task so `waves.py` can detect write overlaps. `waves.py` emits non-blocking `warnings` (deterministically across live and archived manifests) when:

- two or more unordered tasks both leave `files_modified` empty;
- `len(waves) >= 2` with fan-in join tasks (`len(depends_on) >= 2`) while zero tasks in the plan set `requires_review: true` and none of those join tasks declare `review_mode` (linear chains without `len(depends_on) >= 2` do not warn);
- a task declares `review_mode: "peer"` without `requires_review: true`;
- with `--manifest`, unordered tasks share the same `owner` concurrently (either both are currently non-released or their assign-to-release lifetimes overlap in `board["events"]`; serial `assign -> release -> assign` to the same actor does not warn);
- with `--manifest`, `plan.json` `depends_on` edges are missing from board `depends` events;
- with `--manifest`, a board task assigns a `reviewer` while `plan.json` omits `requires_review: true`; or
- with `--manifest`, `board["tasks"]` contains task ID(s) absent from `plan.json` (avoid deleting or renaming started tasks mid-run).

### Mid-run plan discipline and thin-coordinator boundaries

- **Never jump ahead:** Lead acts as a thin coordinator during active waves—never pre-edit `blocked` downstream `files_modified` or undeclared shared files while active workers are running.
- **Never mutate released tasks:** Do **not** mutate, delete, or rename already-`released` tasks in `plan.json`; revise released deliverables via an upstream `v2` resubmission, which triggers automatic downstream `rework`.
- **Refining unstarted tasks:** If an unreleased, not-yet-started task's `files_modified` or `verify` is refined mid-run:
  1. Immediately re-run `python -B scripts/waves.py plan.json --manifest manifest.json` to verify zero conflicts and zero `warnings` (including any board-task-absent-from-plan warning).
  2. If `depends_on` changed, re-run `run.py publish --manifest MANIFEST sync-depends --plan plan.json` from Lead's outbox and record the returned `plan_sha256`.
  3. Note the new `plan_sha256` and reason in the next `release --text` or board message.
- **Continuous verification cadence:** Run `waves.py` + `run.py status --manifest MANIFEST --compact --plan plan.json` whenever a worker submits or finishes, and run `run.py audit --plan plan.json --manifest MANIFEST --root REPO_ROOT` at wave boundaries to catch `blockedOrUnstarted`, `undeclared` edits, or receipt drift before releasing or dispatching the next wave.

## Live execution, pins, and resume states

Create one swarm run with the same `run` value. Use distinct actors for concurrent unordered tasks (only reuse an actor serially after its earlier task has been `released`), and keep `spawn_agent` `task_name == board member` 1:1. Mirror the plan’s `depends_on` edges via Lead’s `run.py publish --manifest MANIFEST sync-depends --plan plan.json` or batch-dispatch a wave with `run.py publish --manifest MANIFEST assign-wave --plan plan.json [--wave N]`. Generate compact self-contained worker briefs with `run.py brief --manifest MANIFEST --plan plan.json (--task T | --ready) [--root REPO_ROOT] [--receipt-dir DIR] [--contracts FILE]`. A recorded `depends` edge outside the plan conflicts with the affected task. Every acceptance query uses the plan’s entire dependency set.

For a task with inputs, take the `inputs` object emitted for that task (automatically injected by `run.py brief`). Attach it to its swarm `submit` event as `--input UP=SHA256` (producing a top-level `inputs` object mapping each direct upstream task ID to its current released SHA-256). Use the released artifacts matching those digests. The submission’s own `version` hashes the submitted artifact bytes (or the deterministic `swarm-delivery-manifest/v1` receipt created by `run.py pack` / `publish submit --files`). For an integration, review or milestone report, include the input digests, actual checks and findings **in the artifact** as well. If the deliverable consists of multiple files, use `run.py pack` or `publish submit --files PATH ... --root REPO_ROOT --receipt-out RECEIPT.json [--plan plan.json]` so Lead can verify every file digest via `release --verify-root REPO_ROOT [--strict-verify]`. A plan gate submits the exact bytes of `plan.json`, which must hash to the printed `plan_sha256`.

| Status | Action |
| --- | --- |
| `ready` | Assign the unowned task if host policy allows (via `assign-wave` or `assign`). |
| `assigned` | Reconnect to its owner and inspect the existing workspace. |
| `review` / `release` | Inspect the submitted version/receipt or its completed review. Lead releases after checking the evidence (and `--verify-root` for multi-file manifests). |
| `blocked` | Wait for the listed prerequisites. Continue independent eligible tasks without pre-editing downstream files. |
| `conflict` | Inspect the specified conflicting event, edge or reviewer assignment. Preserve the run evidence. If an immutable assignment was wrong, use a corrected run. |
| `rework` | Owner addresses the review or rechecks the current inputs, then submits the corrected artifact and pins. Include renewed verification evidence in a report when the deliverable bytes alone would be identical. |
| `released` | Current submission passed the board’s applicable review/release sequence and its pinned inputs qualify. Retire its worker. |

Resume uses the swarm reducer’s effective submission and release event IDs. A downstream submission must follow the effective releases of all pinned prerequisites. A stale, premature or unpinned submission cannot unlock a join, even when its own board row reads released. On a changed upstream digest, follow rework through the affected descendants. If the output digest stays the same but its input map changes, submit the new map and obtain a fresh review for the new submission ID. Pass that ID as `--submission` for swarm `approve` or `changes`; the review receipt refers to it in `replyTo`. Lead’s release must also reference that effective submission when a digest has been reused with different inputs. Repeating an identical digest and map is idempotent. Preserve the original plan beside the swarm archive and reopen both to compare results.
