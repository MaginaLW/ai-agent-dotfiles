#requires -Version 7.0
# Behavior tests for scripts/deploy.ps1: one dry-run/apply entry point for skills and config.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'helpers/test-common.ps1')
$deploy = Join-Path $RepoRoot 'scripts/deploy.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) ('deploy-tests-' + [guid]::NewGuid().ToString('N'))

try {
    $repo = Join-Path $work 'repo'
    $homeDir = Join-Path $work 'home'
    New-Item -ItemType Directory -Path (Join-Path $repo 'harness-source/envs'), (Join-Path $repo 'manifests'), (Join-Path $repo 'scripts'), (Join-Path $repo 'tools/gitleaks') -Force | Out-Null
    foreach ($platform in @('codex')) {
        Set-TestFile (Join-Path $repo "$platform/skills/alpha/SKILL.md") "# alpha`n"
    }
    Set-TestFile (Join-Path $repo 'harness-source/envs/test.psd1') "@{ Skills = @{ Codex = @('alpha') } }"
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'manifests/whitelist.psd1') -Destination (Join-Path $repo 'manifests/whitelist.psd1') -Force
    foreach ($name in @('scan-secrets.ps1', 'pinned-tool.ps1', 'repo-common.ps1')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot "scripts/$name") -Destination (Join-Path $repo "scripts/$name") -Force
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'tools/gitleaks/gitleaks.lock.json') -Destination (Join-Path $repo 'tools/gitleaks/gitleaks.lock.json') -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot '.gitleaks.toml') -Destination $repo -Force
    Set-TestFile (Join-Path $repo 'codex/AGENTS.md') "# Managed`n"
    & git -C $repo init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Unable to initialize deploy fixture repository.' }

    $deployArgs = @('-Environment', 'test', '-RepoRoot', $repo, '-HomeRoot', $homeDir, '-StateRoot', (Join-Path $homeDir 'state'), '-BackupRoot', (Join-Path $homeDir 'backups'), '-SkipBuild')
    $dry = Invoke-TestProcess -ScriptPath $deploy -Arguments $deployArgs
    Assert-TestCondition ($dry.Code -eq 0) "dry run exits 0 ($($dry.Out))"
    Assert-TestCondition ($dry.Out -match "Dry run for environment 'test'" -and $dry.Out -match 'config-pull' -and $dry.Out -notmatch 'add\s+Claude/settings.json' -and $dry.Out -match 'add\s+Codex/AGENTS.md') 'dry run plans skills and Codex-only config'
    Assert-TestCondition (-not (Test-Path (Join-Path $homeDir '.codex/skills/alpha')) -and -not (Test-Path (Join-Path $homeDir '.codex/AGENTS.md')) -and -not (Test-Path (Join-Path $homeDir 'state'))) 'dry run writes no skills, config or state'

    $blockedHome = Join-Path $work 'blocked-home'
    $personalAgents = Join-Path $blockedHome '.codex/AGENTS.md'
    Set-TestFile $personalAgents '# Personal instructions without a managed block'
    $personalHash = (Get-FileHash -LiteralPath $personalAgents).Hash
    $blockedArgs = @('-Environment', 'test', '-RepoRoot', $repo, '-HomeRoot', $blockedHome, '-StateRoot', (Join-Path $blockedHome 'state'), '-BackupRoot', (Join-Path $blockedHome 'backups'), '-SkipBuild', '-Apply')
    $preview = Invoke-TestProcess -ScriptPath $deploy -Arguments @($blockedArgs | Where-Object { $_ -ne '-Apply' })
    Assert-TestCondition ($preview.Code -ne 0 -and $preview.Out -match 'Skills preview completed; config preview failed' -and $preview.Out -match 'No live skills, config or deploy state written' -and $preview.Out -notmatch 'Skills stage completed; config stage failed') 'config preview failure reports the read-only outcome'
    Assert-TestCondition ((Get-FileHash -LiteralPath $personalAgents).Hash -eq $personalHash -and -not (Test-Path (Join-Path $blockedHome '.codex/skills')) -and -not (Test-Path (Join-Path $blockedHome 'state'))) 'failed config preview leaves the fixture home and state untouched'
    $blocked = Invoke-TestProcess -ScriptPath $deploy -Arguments $blockedArgs
    Assert-TestCondition ($blocked.Code -ne 0 -and $blocked.Out -match 'Preflight failed; no live skills, config or deploy state written') 'config planning failure is reported before Apply'
    Assert-TestCondition ((Get-FileHash -LiteralPath $personalAgents).Hash -eq $personalHash -and -not (Test-Path (Join-Path $blockedHome '.zcode')) -and -not (Test-Path (Join-Path $blockedHome '.codex/skills')) -and -not (Test-Path (Join-Path $blockedHome 'state')) -and -not (Test-Path (Join-Path $blockedHome 'backups'))) 'config preflight failure preserves personal config and writes no skills, state or backups'

    $collisionHome = Join-Path $work 'collision-home'
    Set-TestFile (Join-Path $collisionHome '.codex/skills/alpha') 'preserve ordinary file'
    $collisionArgs = @('-Environment', 'test', '-RepoRoot', $repo, '-HomeRoot', $collisionHome, '-StateRoot', (Join-Path $collisionHome 'state'), '-BackupRoot', (Join-Path $collisionHome 'backups'), '-SkipBuild', '-Apply')
    $preview = Invoke-TestProcess -ScriptPath $deploy -Arguments @($collisionArgs | Where-Object { $_ -ne '-Apply' })
    Assert-TestCondition ($preview.Code -ne 0 -and $preview.Out -match 'Skills preview failed before the config preview' -and $preview.Out -notmatch '=== config ===') 'a skills preview failure identifies the unstarted config preview'
    $collision = Invoke-TestProcess -ScriptPath $deploy -Arguments $collisionArgs
    Assert-TestCondition ($collision.Code -ne 0 -and $collision.Out -match 'Preflight failed' -and (Get-Content -Raw (Join-Path $collisionHome '.codex/skills/alpha')) -eq 'preserve ordinary file' -and -not (Test-Path (Join-Path $collisionHome '.zcode')) -and -not (Test-Path (Join-Path $collisionHome '.codex/AGENTS.md')) -and -not (Test-Path (Join-Path $collisionHome 'state'))) 'skills planning failure stops before any config or skills write'

    $applied = Invoke-TestProcess -ScriptPath $deploy -Arguments ($deployArgs + @('-Apply'))
    Assert-TestCondition ($applied.Code -eq 0) "apply exits 0 ($($applied.Out))"
    Assert-TestCondition ($applied.Out.IndexOf('=== skills preflight ===') -lt $applied.Out.IndexOf('=== config preflight ===') -and $applied.Out.IndexOf('=== config preflight ===') -lt $applied.Out.IndexOf('=== skills ===') -and $applied.Out.IndexOf('=== skills ===') -lt $applied.Out.IndexOf('=== config ===')) 'both planners finish before either Apply stage'
    Assert-TestCondition ((Test-Path (Join-Path $homeDir '.codex/skills/alpha/SKILL.md')) -and -not (Test-Path (Join-Path $homeDir '.zcode'))) 'apply installs Codex skills without creating retired ZCode root'
    Assert-TestCondition ((-not (Test-Path (Join-Path $homeDir '.claude/settings.json'))) -and ((Get-Content -Raw (Join-Path $homeDir '.codex/AGENTS.md')) -match 'BEGIN AI-AGENT-DOTFILES: codex/AGENTS.md')) 'apply deploys Codex config without restoring Claude config'
    $state = Get-Content -Raw (Join-Path $homeDir 'state/deployed-skills.json') | ConvertFrom-Json
    Assert-TestCondition ($state.Environment -eq 'test' -and (@($state.Codex) -join ',') -eq 'alpha') 'apply records the skill environment'
    $combinedReceiptFile = Get-ChildItem -LiteralPath (Join-Path $homeDir 'state/history') -Filter '*.json' -File | Sort-Object Name -Descending | Select-Object -First 1
    $combinedReceipt = Get-Content -Raw -LiteralPath $combinedReceiptFile.FullName | ConvertFrom-Json
    Assert-TestCondition ($combinedReceipt.Mode -eq 'combined' -and $combinedReceipt.Status -eq 'success' -and $combinedReceipt.Skills.Status -eq 'success' -and $combinedReceipt.Config.Status -eq 'success') 'combined apply writes one successful receipt with both stages'

    $again = Invoke-TestProcess -ScriptPath $deploy -Arguments ($deployArgs + @('-Apply'))
    Assert-TestCondition ($again.Code -eq 0 -and $again.Out -match 'unchanged' -and $again.Out -match 'Nothing to deploy') 'second apply is idempotent'

    $lockedHome = Join-Path $work 'locked-state-home'
    $lockedStateRoot = Join-Path $lockedHome 'state'
    $lockedStatePath = Join-Path $lockedStateRoot 'deployed-skills.json'
    Set-TestFile $lockedStatePath '{"Environment":"previous","Codex":[]}'
    $stateLock = [IO.File]::Open($lockedStatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $partialSkills = Invoke-TestProcess -ScriptPath $deploy -Arguments @('-Environment', 'test', '-RepoRoot', $repo, '-HomeRoot', $lockedHome, '-StateRoot', $lockedStateRoot, '-BackupRoot', (Join-Path $lockedHome 'backups'), '-SkipBuild', '-Apply')
    }
    finally { $stateLock.Dispose() }
    Assert-TestCondition ($partialSkills.Code -ne 0 -and $partialSkills.Out -match 'Skills Apply failed before the config stage' -and $partialSkills.Out -notmatch '=== config ===') 'runtime skills failure identifies the unstarted config stage'
    Assert-TestCondition ((Test-Path (Join-Path $lockedHome '.codex/skills/alpha/SKILL.md')) -and -not (Test-Path (Join-Path $lockedHome '.codex/AGENTS.md'))) 'partial skills Apply can install a skill while config remains untouched'
    $skillsFailureReceiptFile = Get-ChildItem -LiteralPath (Join-Path $lockedHome 'state/history') -Filter '*.json' -File | Sort-Object Name -Descending | Select-Object -First 1
    $skillsFailureReceipt = Get-Content -Raw -LiteralPath $skillsFailureReceiptFile.FullName | ConvertFrom-Json
    Assert-TestCondition ($skillsFailureReceipt.Mode -eq 'combined' -and $skillsFailureReceipt.Status -eq 'failed' -and $skillsFailureReceipt.Skills.Status -eq 'failed' -and $skillsFailureReceipt.Config.Status -eq 'skipped') 'skills failure marks the combined receipt failed and config skipped'

    Set-TestFile (Join-Path $repo 'codex/skills/alpha/SKILL.md') "# alpha updated`n"
    Set-TestFile (Join-Path $repo 'codex/AGENTS.md') "# Managed updated`n"
    $liveAgents = Join-Path $homeDir '.codex/AGENTS.md'
    $beforeLockHash = (Get-FileHash -LiteralPath $liveAgents).Hash
    $readLock = [IO.File]::Open($liveAgents, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { $partial = Invoke-TestProcess -ScriptPath $deploy -Arguments ($deployArgs + @('-Apply')) }
    finally { $readLock.Dispose() }
    Assert-TestCondition ($partial.Code -ne 0 -and $partial.Out -match 'Preflight passed' -and $partial.Out -match 'Skills stage completed; config stage failed') 'runtime config write failure still reports partial completion after preflight'
    Assert-TestCondition ((Get-Content -Raw (Join-Path $homeDir '.codex/skills/alpha/SKILL.md')) -eq "# alpha updated`n" -and (Get-FileHash -LiteralPath $liveAgents).Hash -eq $beforeLockHash) 'completed skill update remains and locked config is preserved'
    $configFailureReceiptFile = Get-ChildItem -LiteralPath (Join-Path $homeDir 'state/history') -Filter '*.json' -File | Sort-Object Name -Descending | Select-Object -First 1
    $configFailureReceiptText = Get-Content -Raw -LiteralPath $configFailureReceiptFile.FullName
    $configFailureReceipt = $configFailureReceiptText | ConvertFrom-Json
    Assert-TestCondition ($configFailureReceipt.Mode -eq 'combined' -and $configFailureReceipt.Status -eq 'partial' -and $configFailureReceipt.Skills.Status -eq 'success' -and $configFailureReceipt.Config.Status -eq 'failed') 'config failure marks the combined receipt partial while skills stay successful'
    Assert-TestCondition ($configFailureReceiptText -notmatch [regex]::Escape($homeDir)) 'partial combined receipt contains no absolute home path'
    $recovered = Invoke-TestProcess -ScriptPath $deploy -Arguments ($deployArgs + @('-Apply'))
    Assert-TestCondition ($recovered.Code -eq 0 -and (Get-Content -Raw $liveAgents) -match '# Managed updated') 'normal reviewed Apply can complete after the lock is released'

    # Use the real daily selection in an isolated home: retired platforms are never recreated.
    $daily = Import-PowerShellDataFile -LiteralPath (Join-Path $RepoRoot 'harness-source/envs/work.psd1')
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'harness-source/envs/work.psd1') -Destination (Join-Path $repo 'harness-source/envs/work.psd1') -Force
    foreach ($name in @($daily.Skills.Codex) | Sort-Object -Unique) {
        Set-TestFile (Join-Path $repo "codex/skills/$name/SKILL.md") "# $name`n"
    }
    $retiredHome = Join-Path $work 'retired-platforms-home'
    $retiredArgs = @('-Environment', 'work', '-RepoRoot', $repo, '-HomeRoot', $retiredHome, '-StateRoot', (Join-Path $retiredHome 'state'), '-BackupRoot', (Join-Path $retiredHome 'backups'), '-SkipBuild', '-Apply')
    $retired = Invoke-TestProcess -ScriptPath $deploy -Arguments $retiredArgs
    Assert-TestCondition ($retired.Code -eq 0 -and -not $daily.Skills.ContainsKey('Claude') -and -not $daily.Skills.ContainsKey('Zcode') -and -not (Test-Path (Join-Path $retiredHome '.claude')) -and -not (Test-Path (Join-Path $retiredHome '.zcode'))) 'work Apply never recreates retired Claude or ZCode live roots'
    Assert-TestCondition ((Test-Path (Join-Path $retiredHome '.codex/AGENTS.md')) -and @(Get-ChildItem -LiteralPath (Join-Path $retiredHome '.codex/skills') -Directory).Count -eq @($daily.Skills.Codex).Count) 'work Apply preserves Codex config and every selected Codex skill'

    Set-TestFile (Join-Path $repo 'scripts/build-skills.ps1') "Write-Host 'Fixture build invocation'"
    Set-TestFile (Join-Path $repo 'codex/AGENTS.md') "# Managed next revision`n"
    $normalArgs = @($deployArgs | Where-Object { $_ -ne '-SkipBuild' }) + @('-Apply')
    $normal = Invoke-TestProcess -ScriptPath $deploy -Arguments $normalArgs
    Assert-TestCondition ($normal.Code -eq 0 -and ([regex]::Matches($normal.Out, 'Fixture build invocation')).Count -eq 1 -and ([regex]::Matches($normal.Out, 'Running pinned gitleaks')).Count -eq 1) 'Apply builds once and deduplicates the config secret scan after skills preflight'

    $multiRetireHome = Join-Path $work 'multi-retire-home'
    Set-TestFile (Join-Path $multiRetireHome '.codex/skills/old-one/SKILL.md') 'old1'
    Set-TestFile (Join-Path $multiRetireHome '.codex/skills/old-two/SKILL.md') 'old2'
    $multiRetire = Invoke-TestProcess -ScriptPath $deploy -Arguments @('-Environment', 'test', '-RepoRoot', $repo, '-HomeRoot', $multiRetireHome, '-StateRoot', (Join-Path $multiRetireHome 'state'), '-BackupRoot', (Join-Path $multiRetireHome 'backups'), '-Retire', 'old-one,old-two', '-SkipBuild', '-Apply')
    Assert-TestCondition ($multiRetire.Code -eq 0 -and -not (Test-Path (Join-Path $multiRetireHome '.codex/skills/old-one')) -and -not (Test-Path (Join-Path $multiRetireHome '.codex/skills/old-two'))) "multi-skill -Retire removes all named skills via deploy.ps1 CLI ($($multiRetire.Out))"
    Set-TestFile (Join-Path $multiRetireHome '.codex/skills/old-three/SKILL.md') 'old3'
    Set-TestFile (Join-Path $multiRetireHome '.codex/skills/old-four/SKILL.md') 'old4'
    & $deploy -Environment 'test' -RepoRoot $repo -HomeRoot $multiRetireHome -StateRoot (Join-Path $multiRetireHome 'state') -BackupRoot (Join-Path $multiRetireHome 'backups') -Retire @('old-three', 'old-four') -SkipBuild -Apply | Out-Null
    Assert-TestCondition ($LASTEXITCODE -eq 0 -and -not (Test-Path (Join-Path $multiRetireHome '.codex/skills/old-three')) -and -not (Test-Path (Join-Path $multiRetireHome '.codex/skills/old-four'))) 'multi-skill array -Retire @(...) removes all named skills via deploy.ps1'
}
finally {
    if (Test-Path -LiteralPath $work) {
        Get-ChildItem -LiteralPath $work -Recurse -Force -Attributes ReparsePoint | ForEach-Object { $_.Delete() }
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
Write-Host 'deploy tests: PASS'
