# New Windows Machine Onboarding

Set up one Windows machine for the daily Codex, Antigravity, and Hermes workflow (skills, global agreements, plugins, and managed MCP servers).
The `work` environment selects ten skills from `codex/skills/` for Codex. Bootstrap builds `codex/skills/` from `skills-source/`.
Use PowerShell 7+. Start only after the owner names the machine.

## 1. Clone and bootstrap

Check that PowerShell 7 or later and Git are available in the terminal you will use.

```powershell
pwsh -v
git --version
```

If either command is missing, install that tool and reopen the terminal before cloning.

```powershell
$RepoRoot = '<repo-root>'
git clone <repo-url> $RepoRoot
Set-Location $RepoRoot
pwsh -NoProfile -File .\bootstrap.ps1
pwsh -NoProfile -File .\scripts\doctor.ps1 -RepoRoot $RepoRoot
```

Bootstrap installs and verifies the pinned gitleaks, builds the generated skills and prints the
combined deploy dry-run command. It never changes a live skills directory or config. Use a URL without
embedded credentials. Resolve any doctor FAIL or listed deployment blocker before continuing.

## 2. Review the dry run

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env deploy work -DryRun
```

Check the target skills directory and the changes in both stages. Review the config changes
and confirm that every planned `prune` is intended. Continue when both stages succeed.
`install` and `update` are selected Codex skills. `unknown` lines are unselected
live directories absent from deploy state and `-Retire`; they may be local skills, come from
another tool or an older setup, or have been deployed here before state was lost. The current
plan leaves them untouched. Codex `.system` is never listed. To keep a local skill in the
repository instead, review it and add it to `skills-source/` first
([docs/README.md §6](README.md#6-新增-skill-的流程)).

Skill install/update entries also list added, changed and removed relative files. The plan shows
the recorded previous environment and the target environment; a recorded environment is not a
live-content check. Prunes distinguish deselection from explicit retirement. Review filenames
for private information before sharing the output.

## 3. Apply with the owner's OK

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 env deploy work -Apply
```

Run it only after the owner authorizes this Apply for this machine. Old skill directories are
backed up first ([docs/README.md §8](README.md#8-备份与恢复)); config-pull backs up files it
overwrites. Run the dry run again: every selected skill should now be `unchanged`, and config
should report no pending changes.

Combined Apply runs both planners before live writes. `Preflight failed` leaves live skills,
config and deploy state untouched, although the skill build may regenerate repository output.
Preflight does not guarantee write access or prevent concurrent changes. A runtime config failure
can still leave skills completed; use the [recovery table](README.md#8-备份与恢复) before retrying.

## 4. Set up Antigravity (`AGENTS.md` and plugins)

Preview the managed block in `~/.gemini/config/AGENTS.md`.

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 config pull -Platform Antigravity -DryRun
```

Check the target and the planned change to the managed block. Once the owner approves that change, apply it and read back the result.

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 config pull -Platform Antigravity -Apply
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 config status -Platform Antigravity
```

Before building the plugin, check that the Antigravity CLI is available.

```powershell
agy --version
```

If that command fails, make the CLI available on `PATH` before continuing. Build and preview the managed plugin.

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 antigravity build
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 antigravity status
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 antigravity deploy -DryRun
```

Check the plugin name, installed and candidate versions, package, and enablement effects. Once the owner approves that scope, apply it.

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 antigravity deploy -Apply
```

For a missing external marketplace plugin such as `unity`, select it explicitly with `-ExternalPlugin unity` in both the preview and the separately authorized Apply. If file locks interfere, close Antigravity Desktop before installation. See [the plugin guide](README.md#15-antigravity-插件) for ownership and post-install readback.

## 4b. Set up Hermes (`SOUL.md`, shared skills, and read-only plugin status)

Install Hermes Agent separately. This repository targets the default Windows home `%LOCALAPPDATA%\hermes` or an existing profile under its `profiles\<name>` directory. Choose the target once from `hermes profile list`. Use `-Profile` for the dotfiles CLI `hermes` commands and `-HermesProfile` for its `config`, `mcp`, `status`, or `doctor` commands. The example explicitly selects `default`; replace it with the exact existing profile name if needed. Omitting the selection does not follow `active_profile`: a non-default active profile blocks the implicit target. Explicit selection does not override an unsupported home or suffix, a deleted or empty-shell profile, or reparse-point protection.

```powershell
$profile = 'default'
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status -Platform Hermes -HermesProfile $profile
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes status -Profile $profile
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes plugins -Profile $profile
```

If status reports `not-installed` or `blocked`, resolve the target first. The skills DryRun reports those states; `config pull` refuses to plan a write when the profile is missing or blocked. Neither command creates a Hermes home or profile. If status says the managed block is missing and the target `SOUL.md` contains personal text, keep that text **outside** the managed block. If markers need to be added, get approval for the local edit and append a separate pair on their own lines (`<!-- BEGIN AI-AGENT-DOTFILES: hermes/SOUL.md -->` and `<!-- END AI-AGENT-DOTFILES: hermes/SOUL.md -->`); do not wrap personal content. Then preview again:

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config pull -Platform Hermes -HermesProfile $profile -DryRun
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes deploy -Profile $profile -DryRun
```

Review both previews for the same profile. Apply only the reviewed commands that have changes and only after owner authorization for their exact scope; the Codex standing skills grant does not cover Hermes.

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config pull -Platform Hermes -HermesProfile $profile -Apply
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes deploy -Profile $profile -Apply
```

Read back the same target: the managed block should be `in-sync` and the eight skills in `harness-source/hermes/skills.psd1` should be `unchanged`. Native `hermes -p $profile skills list` checks visibility, not whether an existing session loaded the new skill body. `hermes plugins` in the dotfiles CLI only reports tracking status; missing or different plugins are not installed or enabled by these commands.

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 config status -Platform Hermes -HermesProfile $profile
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 hermes status -Profile $profile
hermes -p $profile skills list
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp status -Platform Hermes -HermesProfile $profile
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp deploy -Platform Hermes -HermesProfile $profile -DryRun
```

The last two commands check and preview **only** Hermes MCP entries. If the preview shows changes, review the exact entries and get separate owner authorization before running the Hermes-only Apply. Then read back the same target:

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp deploy -Platform Hermes -HermesProfile $profile -Apply
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 mcp status -Platform Hermes -HermesProfile $profile
```

See [the Hermes guide](README.md#18-hermes-共享技能多-profile-与非内置插件hermes-skills--hermes-plugins) for guard failures and profile-scoped backups.

## 5. Project managed MCP servers (`mcp-sync`)

This is a separate three-platform workflow, not a continuation of the Hermes-only commands in §4b. If it should target the Hermes profile chosen there, add `-HermesProfile $profile` to every command below. Ensure required runtimes/CLIs for declared servers (for example `uv` / `uvx` for `blender`, and `codex` on `PATH` for Codex projection) are installed. Preview across Antigravity, Codex, and Hermes, then run `-Apply` only after explicit owner authorization (Codex standing `work` skill grant does not cover MCP Apply):

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 mcp status
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 mcp deploy -DryRun
```

Review the server, client, and changed fields for each planned entry. After the owner approves these entries, apply them and check their status.

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 mcp deploy -Apply
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 mcp status
```

`unchanged` confirms that the client configuration matches the registry. To check the Blender connection:

1. Open Blender with the **MCP for Blender** add-on enabled. Use its regular windowed mode. The add-on needs the UI event loop.
2. In the 3D Viewport sidebar, select **MCP for Blender → Connect to MCP server**. The default endpoint is `localhost:9800` (set the Blender add-on listener port to match the `BLENDER_PORT` declared in `harness-source/mcp/servers.psd1`).
3. From the MCP client you want to check, call `get_addon_status`. Confirm that it returns a Blender version and that the reported protocol version matches the expected version. A connection refusal at the configured endpoint calls for checking the running Blender instance and confirming that its add-on listener port matches `BLENDER_PORT` first.

See [docs/README.md §16](README.md#16-受管-mcp-分发mcp-sync) for per-client projection targets, unmanaged-entry preservation, and backup recovery.

## 6. Verify status and optional local dashboard

Run a read-only status check. If you selected a Hermes profile in §4b, use the same `$profile`:

```powershell
pwsh -NoProfile -File scripts/agent-dotfiles.ps1 status -HermesProfile $profile
```

If you did not set up Hermes or want its implicit default guard, omit the profile:

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 status
```

Optionally, launch the loopback-only Chinese web monitoring console via `start-dashboard.cmd` or the CLI wrapper:

```powershell
pwsh -NoProfile -File .\scripts\agent-dotfiles.ps1 dashboard
```

## 7. Optional: remove skills an older setup left

If the skill dry run shows `unknown` directories that an older setup deployed and that are no
longer wanted, name them with `-Retire` in a skills-only dry run, review the `prune` lines, then
Apply with the owner's OK:

```powershell
pwsh -NoProfile -File .\scripts\deploy-skills.ps1 -Environment work -Retire <old-skill>
```

Confirm the `prune` line names the intended skill. After the owner approves its removal, use that same name in the Apply.

```powershell
pwsh -NoProfile -File .\scripts\deploy-skills.ps1 -Environment work -Retire <old-skill> -Apply
```

Record the result in [STATUS.md](../STATUS.md) without machine names or private paths.
