# GSD plan, integration and milestone review

Use the levels the deliverable needs. A small package can finish at task acceptance. A multi-component milestone can make downstream reviews executable by including them as tasks in its dependency graph.

## Risk-tiered independent review policy

Choose each task's review tier explicitly in `plan.json` (especially on fan-in join tasks where `len(depends_on) >= 2`, since `waves.py` warns if a multi-wave plan has fan-in joins with zero `requires_review: true` or `review_mode`):

1. **Writable peer gate (`"requires_review": true`, `"review_mode": "peer"`):** Use for high-risk contracts, `plan_review`, schema/security gates, or critical multi-component joins. Assign a distinct writable peer actor (`--reviewer`) with its own outbox so it independently verifies the artifact/receipt and signs `approve` or `changes` on the board before Lead can release.
2. **Read-only subscription review (`"review_mode": "readonly"`, no `requires_review`):** Use when independent review runs through a read-only host worker (`desktop_run_task(..., role: "review", workspaceMode: "readonly")`) that cannot write an outbox. Collect the verdict through the host and record the external task ID, reviewed SHA-256 digest, verdict, and evidence in Lead's `release --text` and verification report (Lead never impersonates a reviewer).
3. **Leaf self-review (`"review_mode": "self"`, no `requires_review`):** Use for low-risk leaf/isolated deliverables where executor self-review plus an explicit acceptance check suffices, or on a fan-in join only when independent review is deliberately waived.

When releasing multi-file `swarm-delivery-manifest/v1` submissions, pass `--verify-root REPO_ROOT [--strict-verify]` on `run.py publish ... release` to catch any post-submit file drift before closing the task.

## Review convergence, rework bounds, and outbox hygiene

- **Board `--artifact` rule:** `{approve|changes}` `--artifact` MUST be the submitted deliverable/receipt matching the submission's SHA-256 `version`, never a newly written review report JSON (cite any separate review report path in `--text`).
- **Re-review convergence (`r2+`):** Focus re-reviews on verifying prior blockers and real regressions on changed behavior; do not invent new synthetic contradictory mocks outside the contract each round. Record non-blocking or low-impact edge items under `Non-blocking advisories`.
- **2-round rework cap:** If a task receives `changes` twice (heading into `v3`) without converging, stop automatic rework loops and escalate to Lead to adjudicate scope, split the task, or record advisories; avoid multi-round `followup_task` loops on heavy (>300K) contexts (spawn a fresh `fork_turns: "none"` worker with concise blocker context if re-scoped).
- **Outbox hygiene:** Keep actor outboxes (`members/<actor>/`) limited to board event JSONs and explicit delivery/review artifacts; do not leave temporary probe scripts (`probe_*.js`) or dumps in actor outboxes.

## Before releasing a plan

Start at the requested observable result. For each requirement, identify its producing task, its consuming task or user, the actual interface between them, and the verification that would catch a broken link. Check that a worker has the needed inputs before its task becomes ready. For example, if an exporter and an importer both expect the other team to define quoting rules, give the format decision an owner and make both tasks depend on its release. Check scope against the user’s constraints, including deferred decisions.

For a blocking finding, return the affected requirement/task, the exact missing action, contract or check, the consequence and a concrete repair. An always-successful check cannot demonstrate a user outcome. When the plan is an approval gate, its independent reviewer inspects the submitted plan bytes and requests changes or approves that version; release belongs to Lead.

## From a component to an integrated milestone

- **Component verification.** Work backward from a must-have. Observe the behavior through its supported entry point, inspect the produced artifact and check the connection to its real consumer. Record the version, evidence location and any unavailable check.
- **Phase handoff.** Reuse the project’s summary for the milestone audit. When the team needs a handoff format, fill the [upstream GSD phase summary](../assets/summary-minimal.md) with the provided contracts, affected consumers, artifacts, decisions and readiness. Cite commit IDs only for actual commits; a file bundle can be identified by the board’s artifact digest. Associate the claimed requirement IDs with the accomplishments.
- **Integration review.** Build a map from each producer’s released export to the actual consuming entry point. Identify unused exports, missing consumers and mismatched contracts. Exercise the complete flow, including a representative failure path when material. Report the first broken step and its affected requirement. In the example plan, the integration owner tests the exact writer and reader releases. The reviewer inspects the round-trip evidence before Lead releases the integration report.
- **Milestone audit.** Cross-reference the requirements inventory, owners’ completion summaries, and independently verified evidence including the integration report. A checked box plus a summary cannot fill a verification gap. Flag a scoped requirement missing from every verification report. Record partial or unsatisfied requirements, unresolved human checks and the first missing piece of evidence. Submit the completed [verification report](../assets/verification-report.md) with its direct input digests.

Use the GSD milestone audit’s decision table when the three records disagree:

| Verification | Owner’s summary | Requirements inventory | Outcome |
| --- | --- | --- | --- |
| Passed | Listed | Checked or open | Satisfied; reconcile an open entry with verified evidence. |
| Passed | Missing | Either | Partial pending manual reconciliation. |
| Gaps found | Either | Either | Unsatisfied. |
| Missing for this task | Listed | Either | Partial pending verification; a requirement missing from every verification is orphaned and unsatisfied. |
| Missing | Missing | Either | Unsatisfied. |

For a single-pass writable peer review on a deliverable, set `requires_review: true` (`review_mode: "peer"`) on that deliverable task itself and assign a distinct writable peer actor as `--reviewer` (`approve`/`changes` happen on the deliverable task before Lead releases it). For serial independent reviews of one deliverable that each produce their own persisted review report, give each gate a separate task. For example, `component → spec-review → integration-review` routes the second reviewer to an immutable first report. Add a direct dependency on `component` as well if the integration reviewer consumes its bytes. Assign the report owner and its reviewer to different actors. A review task’s artifact records the inspected artifact digest, inspection and disposition. Never release a failing report as a passing gate. Return it for correction, or keep it open with the recorded blocker. Approval of one digest cannot approve a revised artifact. When `component` is revised after a failing review (`v2` resubmitted and released by Lead), do not splice new ad-hoc tasks mid-run into `plan.json`—the downstream review task (`spec-review`) automatically transitions to `rework` because its pinned `component` input digest or release order changed, so its owner re-verifies the new `component` release and submits a fresh report.

## Upstream

Adapted under MIT from [Get Shit Done at bdcaab2](https://github.com/gsd-build/get-shit-done/tree/bdcaab2c752d9a33a1a1ca9acf3a3c81fb991815). The dependency wave grouping follows `get-shit-done/bin/lib/phase.cjs` (phase-plan-index). The review procedures adapt `agents/gsd-plan-checker.md`, `agents/gsd-integration-checker.md` and the three-source reconciliation in `get-shit-done/workflows/audit-milestone.md`. The phase handoff is the upstream `get-shit-done/templates/summary-minimal.md` file. The verification report adapts the observable truths, artifact, key-link and requirements tables of `get-shit-done/templates/verification-report.md`. The local planner uses Python’s standard topological sorter and swarm receipts. [MIT license](../LICENSE-GSD)
