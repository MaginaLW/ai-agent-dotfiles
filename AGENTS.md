# AGENTS.md

<!-- BEGIN AI-AGENT-DOTFILES: antigravity/AGENTS.md -->
Open this repository at its root. Keep project commands and approval conditions here so clients
that load only the workspace entry can follow them. Open linked guides for the operation at hand.

## Start of a task

- Start a new Codex task after changing its project instructions.
- Read [STATUS.md](STATUS.md) for the current state. Status entries and older task records are
  evidence. They are not authorization to start or repeat roadmap work.
- One writer on the primary checkout. Before editing, committing, stashing, checking out,
  resetting or making any other write, confirm this working tree is the one this task owns; if
  the primary tree is dirty or `status/active/` already names another task, continue in a
  throwaway worktree or a separate checkout (or stop and ask). Read-only use of the primary
  stays allowed. A task holding the primary leaves a record under `status/active/` and deletes
  it when done.
- Parallel write work uses its own branch in a throwaway worktree or a separate checkout. Stash,
  checkout, reset and clean only the tree this task created. Integrate back into the primary
  serially, one agent, in small commits. Merge still needs the owner's authorization.
  Remove the throwaway tree when the task ends. A local branch created for this task may be deleted
  without further authorization after its recorded full tip SHA is proven integrated:
  `git merge-base --is-ancestor <full-sha> main` exits 0, or, when the commits were copied by
  rebase or cherry-pick, `git cherry -v main <full-sha>` prints one `-` line per commit counted
  by `git rev-list --count main..<full-sha>` (at least one, no `+` line, no merge commit in that
  range, and never an empty output). Immediately before deletion, verify that no worktree uses the
  branch, and delete its ref only if it still points to that recorded SHA. If the proof fails or
  the owner asked to keep the branch, keep it and report it. Never delete `main` or `origin/main`.
  A remote branch needs its own explicit authorization, separate from any push or merge approval,
  with its pull request merged or closed first.
- Run only one full local `run-tests.ps1` or `run-repository-validation.ps1` on the machine at a
  time. Live Applies write shared home paths and never overlap either. Each Apply must be
  covered by explicit owner authorization, including the standing grant in Skill rules 10.
  An authorized finite task chain or matching standing grant does not need a repeated question at
  every stage or task.
- Windows and PowerShell 7+ only. Run repository scripts as
  `pwsh -NoProfile -File scripts/<name>.ps1`. The unified CLI is `scripts/agent-dotfiles.ps1`.
- Commit reviewed changes and push them normally after validation, verifying the target remote
  and branch first. Force pushes still need the owner's explicit authorization.
- Merge, live Apply, destructive actions, credential export and additional paid model calls need
  explicit owner authorization covering their actual scope. Reuse an existing task grant that explicitly includes the action
  and finite recovery; do not infer it from a plan, score or ordinary implementation permission.
  New scope, revoked permission or unknown side effects pause only the affected action.
  Proven-integrated local task branch deletion follows the exception above.
- Finish authorized, recoverable work through validation without asking again whether to
  continue. Ask only when a decision that changes direction is missing or an approval is required.
- Make small commits that contain only reviewed changes from the current task, and report which
  checks actually ran.
- Templates in `harness-source/`, `codex/`, `antigravity/`, and `hermes/` carry no model or reasoning-effort
  defaults. Use the user's selection or the runtime default. When deploying config, preserve the
  user's personal overrides.

## Where to make a change

| Task | Source or entry point |
|---|---|
| Cross-project preferences | `codex/AGENTS.md`, `antigravity/AGENTS.md`, `hermes/SOUL.md`. |
| Repeatable workflow | Edit one skill under `skills-source/`. Put the trigger in its description and load detailed references when needed. The environment selects skills per host. |
| Antigravity plugin package | `harness-source/antigravity/plugins.psd1` selects the skills the package ships. |
| Hermes shared skills selection | `harness-source/hermes/skills.psd1` selects the shared skills deployed under `%LOCALAPPDATA%/hermes/skills/ai-agent-dotfiles/` (or `profiles/<name>/skills/ai-agent-dotfiles/`). |
| Hermes non-bundled plugin tracking | `harness-source/hermes/plugins.psd1` declares read-only non-bundled plugin expectations checked by `scripts/hermes-plugins.ps1`. |
| External tools and data | `harness-source/mcp/servers.psd1` lists managed connections. Check live tool use from the named host. |

See the [operations manual](docs/README.md) for deployment, restore and profile commands.

## Skill rules

These rules apply when a task touches `skills-source/`, the generated roots, `manifests/`,
`harness-source/`, a live skills root or Codex `.system`, or the build, deploy,
skills, config-sync or profile scripts and their tests. Ordinary docs, code and Git work do not
need them.

1. **Single source.** `skills-source/` is the only source of truth. Put each skill in exactly one
   of `skills-source/shared/<name>/` or `skills-source/codex-only/<name>/`. The build rejects name conflicts.
2. **Generated output.** Never edit `codex/skills/`
   or `.agent-harness/generated/` directly. Regenerate them with `build-skills.ps1` or
   `build-harness-profile.ps1`. Antigravity packages are generated only by
   `scripts/antigravity-plugins.ps1` from the reviewed `skills-source/shared/` selection
   into `tmp/antigravity/`; never edit the generated package.
3. **Live roots only through deploy.** Change live skills roots only through
   `scripts/deploy-skills.ps1` or `scripts/deploy.ps1` (the `agent-dotfiles.ps1 sync` and
   `env deploy <name>` routes now use the combined entry point).
   Never copy into or delete from a live root by hand. The one exception is restoring a
   deploy-skills backup with the owner's authorization ([docs/README.md §8](docs/README.md#8-备份与恢复)).
   Run the dry run first (no `-Apply`) and review every install, update, prune and unknown line.
   Use `-Apply` only within explicit owner authorization for that reviewed scope. Reuse an
   existing grant covering this finite deployment; ask only for a missing or materially changed
   decision, not for the same authorization again.
   Antigravity plugin installation and controlled update use the separate
   `antigravity-plugins.ps1` entry to call official `agy plugin` commands; never write live
   plugin files or registration config by hand. Review its complete preview before Apply.
   Owner authorization must cover the exact plugin identity, previous/target versions, package,
   enablement effects and recovery scope. Controlled update performs a pre-write backup of the
   live plugin directory, followed by official `agy plugin uninstall` and `agy plugin install`,
   with readback verification of installed files and external plugin invariance. In case of
   failure, the pre-write backup is preserved in the attempt state and writes halt without
   blind retry. Preserve unknown plugins and built-in components. Downgrades and automatic
   rollback remain blocked; manual rollback or official restore requires explicit owner
   authorization. Skill rules 10 grants no Antigravity install, update, enable/disable,
   uninstall or config permission.
4. **Retiring a skill.** deploy-skills prunes only directories it deployed itself. A deleted
   skill that it never deployed stays in the live root as unknown and preserved. To remove it,
   pass `-Retire <name>` to both the dry run and the Apply. Never pass `.system` or a selected
   skill to `-Retire`.
5. **Adding a skill.** Put it into `skills-source/` by hand, or use `scripts/promote-skill.ps1
   -Path <dir> -Name <name> -Type <type>` (dry run first, then `-Apply`, which builds and scans).
   Review the source first: no secrets, tokens, machine-private paths, caches or runtime state.
6. **Environments.** `harness-source/envs/<name>.psd1` selects the Codex skills. `work`
   is the daily Codex set. Change a selection in a reviewed commit, not for one task.
7. **Fresh clone.** Run `bootstrap.ps1` once on a fresh clone. It installs and verifies the
   pinned gitleaks, builds the skills and prints the combined deploy dry-run command. It never
   changes a live root or config, and the repository installs no Git hooks.
8. **Config and profiles.**
   - `config-pull` and `config-push` run as dry runs unless `-Apply` is given.
   - `config-pull -Apply` defaults to Codex home config in `~/.codex`. Select Antigravity
     explicitly with `-Platform Antigravity`, or Hermes with `-Platform Hermes` (defaulting to
     the `%LOCALAPPDATA%/hermes/SOUL.md` managed block under `default` while failing closed on
     non-default `active_profile`, or targeting an explicit profile via `-HermesProfile <name>`
     under `%LOCALAPPDATA%/hermes/profiles/<name>/SOUL.md`; always failing closed on `HERMES_HOME`
     override, `HERMES_DATA_DIR_SUFFIX`, missing/deleted/ghost profile, or reparse points). Each
     host's `AGENTS.md` or `SOUL.md` updates only its marked block.
     Review the dry run and confirm the managed changes. Apply needs explicit owner authorization
     covering this config deployment. An existing finite task grant can satisfy it.
   - `apply-harness-profile.ps1 -Apply` writes only allowlisted files inside the target project.
     It never writes a home directory or a live root.
   - Hermes shared skills deployment uses the separate `scripts/hermes-skills.ps1` (or
     `agent-dotfiles.ps1 hermes status|deploy [-Profile <name>]`) entry, targeting
     `%LOCALAPPDATA%/hermes/skills/ai-agent-dotfiles/` (or `profiles/<name>/skills/ai-agent-dotfiles/`
     with per-profile state/backups when `-Profile` is given) for the 8 skills declared in
     `harness-source/hermes/skills.psd1` (`deploy.ps1` and Skill rules 10 remain Codex-only).
     Review the dry run before authorized Apply.
   - Hermes non-bundled plugin tracking uses the strictly read-only `scripts/hermes-plugins.ps1`
     (or `agent-dotfiles.ps1 hermes plugins [-Profile <name>]`) entry against
     `harness-source/hermes/plugins.psd1` via local filesystem inspection; it never runs `-Apply`,
     never invokes `hermes` CLI, and never installs or toggles third-party plugins.
9. **Retired full-environment exception.** The standing grant in Skill rules 10 applies only
   to matching `work` Codex updates.

10. **Owner-approved standing skills deployment grant.** Once the owner explicitly approves
    this clause, an authorized task that changes selected skill sources may complete the
    skills-only deployment to the last-recorded `work` environment without another owner
    confirmation. The grant covers Codex and subsequent tasks or chats in
    this project that read this current rule, until the owner revokes or narrows it.
    - Review the exact source diff; build, secret scan and diff checks must pass. Run and review
      the complete dry run for each changed version. The selection must be unchanged, and every
      selected directory must be `update` for a reviewed task change or `unchanged`; stop for any
      install, prune, unknown, unexpected change, staging residue, reparse point or other writer.
    - Use only `deploy-skills.ps1 -Environment work -Apply`. Verify the deployment readback and
      repeat the same dry run. Report the result in the original task. Recover startup or
      preparation failures only after proving no live side effect; do not blindly retry unknown
      or partially applied writes. Read back first. Recovery may restore only this task's
      verified pre-Apply backups of directories actually changed by this deployment; confirm
      backup provenance and current state before restoring, never touch `.system` or unrelated
      directories. Stop for a concrete decision when recovery falls outside this scope.
    - This permits writes to the selected Codex live root and the deployment script's normal
      backups/state. Risks include changed agent instructions and automated replacement of live
      skill files. Preserve backups; rollback is limited to the verified task-owned scope above.
      It does not authorize environment/selection changes, installs, retirement or pruning,
      config/global instructions, credentials, extra paid calls, merge, branch deletion or
      bypassing platform approval. Other actions retain their existing authorization rules.
    - Approval to adopt this exact clause also covers the reviewed current skills deployment.
      This clause cannot authorize its own adoption, expansion or reinstatement after revocation.
      Further tasks must verify the effective project rule and revocation state, not rely only
      on an old chat, private ledger or an unintegrated branch.

## Hard rules

- Never delete, move, overwrite, or modify `~/.codex/skills/.system`.
- Never use `robocopy /MIR` or any other whole-directory mirror against a live skills root.
  Deployment works one skill directory at a time, and unknown live directories are preserved.
- Never weaken, bypass, or whitelist `scripts/scan-secrets.ps1` or `.gitleaks.toml` without
  explicit user approval.
- Never commit any of the following: generated output, backups, deploy state, live home files,
  or machine-private files.
- Never commit a `config-push` capture until a human has reviewed its `git diff`. The secret scan
  blocks tokens, not machine-private paths or personal content.
- Never put plaintext secrets, tokens, account info, machine names or machine-private paths in
  skills, tracked docs or commits.
- Machine-private configuration including whole Codex `config.toml`, Hermes `config.yaml` / `auth.json` /
  `vault/` / `memories/` / `sessions/`, private `.env` files, credentials, sessions and caches are never
  synced (`config-pull` and `config-push` continue to exclude Codex `config.toml` and Hermes `config.yaml`
  completely). Managed MCP server definitions declared under `harness-source/mcp/` (no secrets, tokens
  or machine-private paths) may be projected only per declared server entry — via the official `codex mcp`
  CLI for Codex, structured per-entry JSON merge for Antigravity (`~/.gemini/config/mcp_config.json`), and
  structured per-entry YAML merge under `mcp_servers` for Hermes (`%LOCALAPPDATA%/hermes/config.yaml`,
  or `%LOCALAPPDATA%/hermes/profiles/<name>/config.yaml` when `-HermesProfile <name>` is passed,
  under the default Hermes home only) — preserving all unmanaged servers and personal settings. Every
  MCP Apply requires dry-run review and explicit owner authorization (not covered by Skill rules 10).

## Checks and CI

- **Local checks.**
  - Every change needs `git diff --check` and `scan-secrets.ps1`.
  - Skill changes also need `build-skills.ps1`.
  - Script changes also need `check-powershell-syntax.ps1`, the affected suites (run each with
    `pwsh -NoProfile -File tests/<suite>.tests.ps1`) and, before merging, a full `run-tests.ps1`.
- **Read-only deployment rechecks.** Use the existing config-status and deploy-skills commands
  with the recorded environment; inspect their actual output and stop when the requested claims
  are covered. `-SkipBuild` requires a successful build and scan covering unchanged canonical
  sources, build inputs and generated output; otherwise perform the missing checks once.
  Do not repeat an equivalent source/live tree walk or an inspected delegated audit. Build owns
  runtime exclusions, including source-only `CREATION-LOG.md`; apply its comparison contract.
  See [the bounded recheck recipe](docs/README.md#部署后的只读复核).
- **CI.** One `Validate` job runs `scripts/run-repository-validation.ps1` on push to `main`, on
  pull requests and on manual dispatch: PowerShell syntax, Python syntax, gitleaks verification, build, secret
  scan, doctor, manifest parity, every test suite, dangerous tracked files and a clean tree.
  Before merging a change to `scripts/` or `tests/`, get a green run. Local checks do not stand
  in for CI.
- **Red runs.** Diagnose a red run from the failing step's log, not from the annotation. If the
  runner or a download failed, rerun without changing code. Rerun the same commit once to test
  for a flake; if it fails again, fix the test or its fixture. Never delete or weaken a suite,
  gate, timeout budget or the secret scan to get a green run.
- Review documentation changes for accuracy. `tests/repository-policy.tests.ps1` checks executable guard rails.
<!-- END AI-AGENT-DOTFILES: antigravity/AGENTS.md -->
