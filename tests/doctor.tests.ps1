#requires -Version 7.0
[CmdletBinding()]
param([string] $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$doctor = Join-Path $RepoRoot 'scripts/doctor.ps1'

$work = Join-Path ([System.IO.Path]::GetTempPath()) "ai-agent-dotfiles-doctor-$([Guid]::NewGuid().ToString('N'))"
$fakeHome = Join-Path $work 'home'
$systemRoot = Join-Path $fakeHome '.codex/skills/.system'
[System.IO.Directory]::CreateDirectory($systemRoot) | Out-Null
[System.IO.Directory]::CreateDirectory((Join-Path $fakeHome '.agents/skills')) | Out-Null
$child = Join-Path $systemRoot '.codex-system-skills.marker'
[System.IO.File]::WriteAllText($child, 'do-not-open', [System.Text.UTF8Encoding]::new($false))
$beforeHash = (Get-FileHash -LiteralPath $child -Algorithm SHA256).Hash

try {
    # An exclusive lock on the .system child makes any attempt to open it fail the run.
    $lock = [System.IO.File]::Open($child,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,[System.IO.FileShare]::None)
    try { $output = & pwsh -NoProfile -File $doctor -RepoRoot $RepoRoot -HomeRoot $fakeHome -SkipSecretsScan 2>&1 | Out-String; $code=$LASTEXITCODE }
    finally { $lock.Dispose() }
    if ($code -ne 0) { throw "doctor failed: $output" }
    if ($output -notmatch 'root entry detected with no content traversal') { throw 'doctor did not report the no-follow .system root marker' }
    if ((Get-FileHash -LiteralPath $child -Algorithm SHA256).Hash -ne $beforeHash) { throw 'doctor changed the protected .system child' }
    if ($output -notmatch 'Codex live root is ambiguous') { throw 'doctor did not flag both Codex roots as ambiguous' }
    if ($output -notmatch 'Deploy blockers: 1' -or $output -notmatch 'Inspect both roots and decide' -or $output -notmatch 'Doctor result: PASS with warnings') { throw 'doctor did not distinguish a deployment blocker while preserving the warning/exit contract' }
    if ($output -match 'Zcode live root') { throw 'doctor still probed retired Zcode live root' }
    $coreScripts = @(
        'agent-dotfiles.ps1', 'antigravity-plugins.ps1', 'hermes-common.ps1', 'hermes-skills.ps1', 'hermes-plugins.ps1', 'mcp-sync.ps1',
        'config-status.ps1', 'config-pull.ps1', 'config-push.ps1',
        'deploy.ps1', 'deploy-skills.ps1', 'build-skills.ps1', 'dashboard.ps1', 'scan-secrets.ps1'
    )
    foreach ($s in $coreScripts) {
        if ($output -notmatch [regex]::Escape("scripts\$s exists")) {
            throw "doctor did not check scripts/$s"
        }
    }
    foreach ($p in @('dashboard\server.py', 'dashboard\index.html')) {
        if ($output -notmatch [regex]::Escape("$p exists")) {
            throw "doctor did not check $p"
        }
    }
    if ($output -notmatch 'Secrets scan skipped') { throw 'doctor did not record the skipped secret scan' }
    if ($output -match 'status\\archived|Live safety protocol|runner-review-required|Approved runner hash') { throw 'doctor still reports retired engine diagnostics' }

    $reparseHome = Join-Path $work 'reparse-home'
    $outside = Join-Path $work 'outside-system'
    [System.IO.Directory]::CreateDirectory((Join-Path $reparseHome '.codex/skills')) | Out-Null
    [System.IO.Directory]::CreateDirectory($outside) | Out-Null
    $outsideChild = Join-Path $outside 'sentinel.txt'; [System.IO.File]::WriteAllText($outsideChild,'outside',[System.Text.UTF8Encoding]::new($false))
    $outsideBefore = (Get-FileHash -LiteralPath $outsideChild -Algorithm SHA256).Hash
    New-Item -ItemType Junction -Path (Join-Path $reparseHome '.codex/skills/.system') -Target $outside | Out-Null
    $outsideLock = [System.IO.File]::Open($outsideChild,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,[System.IO.FileShare]::None)
    try { $reparseOutput = & pwsh -NoProfile -File $doctor -RepoRoot $RepoRoot -HomeRoot $reparseHome -SkipSecretsScan 2>&1 | Out-String; $reparseCode=$LASTEXITCODE }
    finally { $outsideLock.Dispose() }
    if ($reparseCode -ne 0 -or $reparseOutput -notmatch 'root entry is a reparse point') { throw 'doctor did not classify a .system reparse root without traversal' }
    if ($reparseOutput -notmatch 'Codex live root: ~/\.codex/skills\.') { throw 'doctor did not report the preferred Codex root' }
    if ((Get-FileHash -LiteralPath $outsideChild -Algorithm SHA256).Hash -ne $outsideBefore) { throw 'outside sentinel changed' }

    $retiredHome = Join-Path $work 'retired-home'
    [System.IO.Directory]::CreateDirectory((Join-Path $retiredHome '.zcode/skills')) | Out-Null
    $retiredOutput = & pwsh -NoProfile -File $doctor -RepoRoot $RepoRoot -HomeRoot $retiredHome -SkipSecretsScan 2>&1 | Out-String; $retiredCode=$LASTEXITCODE
    if ($retiredOutput -match 'Claude live root|Zcode live root') { throw 'doctor probed a retired platform' }
    if ($retiredCode -ne 0) { throw "doctor failed on retired home: $retiredOutput" }
    if ($retiredOutput -notmatch 'Deploy blockers: none detected by these checks' -or $retiredOutput -match 'deployment cannot proceed') { throw 'ordinary warnings were incorrectly reported as deployment blockers' }

    $cleanRepo = Join-Path $work 'clean-repo'
    New-Item -ItemType Directory -Path $cleanRepo -Force | Out-Null
    & git -C $cleanRepo init -q
    & git -C $cleanRepo config user.email "test@example.com"
    & git -C $cleanRepo config user.name "Test"

    foreach ($dir in 'docs', 'scripts', 'skills-source', 'status/active', 'tools/gitleaks', 'dashboard') {
        New-Item -ItemType Directory -Path (Join-Path $cleanRepo $dir) -Force | Out-Null
    }
    foreach ($file in 'AGENTS.md', 'STATUS.md') {
        [System.IO.File]::WriteAllText((Join-Path $cleanRepo $file), "# $file`n", [System.Text.UTF8Encoding]::new($false))
    }
    [System.IO.File]::WriteAllText((Join-Path $cleanRepo 'dashboard/server.py'), "# stub`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $cleanRepo 'dashboard/index.html'), "<!doctype html>`n", [System.Text.UTF8Encoding]::new($false))
    Copy-Item -LiteralPath $doctor -Destination (Join-Path $cleanRepo 'scripts/doctor.ps1')
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'scripts/repo-common.ps1') -Destination (Join-Path $cleanRepo 'scripts/repo-common.ps1')
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'scripts/hermes-common.ps1') -Destination (Join-Path $cleanRepo 'scripts/hermes-common.ps1')

    $dummyScripts = @(
        'agent-dotfiles.ps1', 'antigravity-plugins.ps1', 'hermes-skills.ps1', 'hermes-plugins.ps1', 'mcp-sync.ps1',
        'config-status.ps1', 'config-pull.ps1', 'config-push.ps1',
        'deploy.ps1', 'deploy-skills.ps1', 'build-skills.ps1', 'dashboard.ps1'
    )
    foreach ($s in $dummyScripts) {
        [System.IO.File]::WriteAllText((Join-Path $cleanRepo "scripts/$s"), "# $s`n", [System.Text.UTF8Encoding]::new($false))
    }
    [System.IO.File]::WriteAllText((Join-Path $cleanRepo 'scripts/scan-secrets.ps1'), "exit 0`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $cleanRepo 'scripts/pinned-tool.ps1'), "function Get-PinnedToolExecutable { [pscustomobject]@{ Lock = [pscustomobject]@{ Version = '1.0' } } }`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $cleanRepo 'tools/gitleaks/gitleaks.lock.json'), "{}`n", [System.Text.UTF8Encoding]::new($false))

    & git -C $cleanRepo config core.autocrlf false
    & git -C $cleanRepo add .
    & git -C $cleanRepo commit -q -m "initial commit"

    $cleanHome = Join-Path $work 'clean-home'
    New-Item -ItemType Directory -Path (Join-Path $cleanHome '.codex/skills') -Force | Out-Null

    $cleanOutput = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $cleanHome 2>&1 | Out-String; $cleanCode=$LASTEXITCODE
    if ($cleanCode -ne 0) { throw "clean fixture doctor failed with exit code $($cleanCode): $cleanOutput" }
    if ($cleanOutput -notmatch 'Doctor result: PASS\r?\n?$') { throw "clean fixture did not report Doctor result: PASS: $cleanOutput" }
    if ($cleanOutput -match 'Doctor result: PASS with warnings') { throw "clean fixture unexpectedly reported warnings: $cleanOutput" }
    if ($cleanOutput -notmatch 'WARN=0') { throw "clean fixture had WARN count > 0: $cleanOutput" }
    if ($cleanOutput -notmatch '\[INFO\] Hermes default home not found \(not installed\)\.') { throw "absent Hermes did not emit INFO line: $cleanOutput" }

    New-Item -ItemType Directory -Path (Join-Path $cleanHome 'AppData/Local/hermes') -Force | Out-Null
    $presentHermesOutput = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $cleanHome 2>&1 | Out-String; $presentHermesCode=$LASTEXITCODE
    if ($presentHermesCode -ne 0) { throw "present Hermes doctor failed: $presentHermesOutput" }
    if ($presentHermesOutput -notmatch '\[PASS\] Hermes live root: %LOCALAPPDATA%/hermes \(default profile\)\.') { throw "present Hermes did not report PASS: $presentHermesOutput" }
    if ($presentHermesOutput -notmatch 'WARN=0' -or $presentHermesOutput -notmatch 'Doctor result: PASS\r?\n?$') { throw "present clean Hermes unexpectedly warned: $presentHermesOutput" }

    $hermesReparseHome = Join-Path $work 'hermes-reparse-home'
    $hermesReparseTarget = Join-Path $work 'hermes-reparse-target'
    New-Item -ItemType Directory -Path (Join-Path $hermesReparseHome 'AppData/Local') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $hermesReparseHome '.codex/skills') -Force | Out-Null
    New-Item -ItemType Directory -Path $hermesReparseTarget -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $hermesReparseHome 'AppData/Local/hermes') -Target $hermesReparseTarget | Out-Null
    $hermesReparseOutput = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $hermesReparseHome -SkipSecretsScan 2>&1 | Out-String; $hermesReparseCode=$LASTEXITCODE
    if ($hermesReparseCode -ne 0) { throw "reparse Hermes doctor failed: $hermesReparseOutput" }
    if ($hermesReparseOutput -notmatch '\[WARN\] Hermes default home or an ancestor is a reparse point' -or $hermesReparseOutput -notmatch 'Doctor result: PASS with warnings') { throw "reparse Hermes home did not emit WARN: $hermesReparseOutput" }

    # Hermes multi-profile doctor checks
    $profileHome = Join-Path $work 'hermes-profile-home'
    New-Item -ItemType Directory -Path (Join-Path $profileHome '.codex/skills') -Force | Out-Null
    $pHermesRoot = Join-Path $profileHome 'AppData/Local/hermes'
    $pWorkDir = Join-Path $pHermesRoot 'profiles/work'
    $pGhostDir = Join-Path $pHermesRoot 'profiles/ghost'
    $pDeletedDir = Join-Path $pHermesRoot 'profiles/.deleted'
    New-Item -ItemType Directory -Path $pWorkDir -Force | Out-Null
    New-Item -ItemType Directory -Path $pGhostDir -Force | Out-Null
    New-Item -ItemType Directory -Path $pDeletedDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $pWorkDir 'config.yaml'), "model: test`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $pGhostDir 'notes.txt'), "no identity`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $pDeletedDir 'oldprof'), "deleted`n", [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $pHermesRoot 'active_profile'), "work`n", [System.Text.UTF8Encoding]::new($false))

    # Omitted -HermesProfile blocks when active_profile != default
    $pOmittedOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome 2>&1 | Out-String; $pOmittedCode=$LASTEXITCODE
    if ($pOmittedCode -ne 0 -or $pOmittedOut -notmatch "\[WARN\] Hermes active_profile is set to 'work'" -or $pOmittedOut -notmatch 'Doctor result: PASS with warnings') { throw "omitted -HermesProfile did not warn on non-default active_profile: $pOmittedOut" }

    # Explicit -HermesProfile work overrides active_profile and passes cleanly
    $pWorkOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile work 2>&1 | Out-String; $pWorkCode=$LASTEXITCODE
    if ($pWorkCode -ne 0 -or $pWorkOut -notmatch "\[PASS\] Hermes live root: %LOCALAPPDATA%/hermes/profiles/work \(profile 'work'\)\." -or $pWorkOut -notmatch '\[INFO\] Hermes installed profiles: default, work\.' -or $pWorkOut -notmatch 'WARN=0') { throw "explicit -HermesProfile work did not pass cleanly: $pWorkOut" }

    # Explicit -HermesProfile default overrides sticky active_profile='work'
    $pDefOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile default 2>&1 | Out-String; $pDefCode=$LASTEXITCODE
    if ($pDefCode -ne 0 -or $pDefOut -notmatch '\[PASS\] Hermes live root: %LOCALAPPDATA%/hermes \(default profile\)\.' -or $pDefOut -notmatch 'WARN=0') { throw "explicit -HermesProfile default did not override active_profile cleanly: $pDefOut" }

    # Missing, tombstoned, ghost, and reparse named profiles warn
    $pMissingOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile missing_one -SkipSecretsScan 2>&1 | Out-String; $pMissingCode=$LASTEXITCODE
    if ($pMissingCode -ne 0 -or $pMissingOut -notmatch 'hermes-profile-not-found') { throw "missing named profile did not warn: $pMissingOut" }

    $pDelOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile oldprof -SkipSecretsScan 2>&1 | Out-String; $pDelCode=$LASTEXITCODE
    if ($pDelCode -ne 0 -or $pDelOut -notmatch 'hermes-profile-deleted') { throw "tombstoned named profile did not warn: $pDelOut" }

    $pGhostOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile ghost -SkipSecretsScan 2>&1 | Out-String; $pGhostCode=$LASTEXITCODE
    if ($pGhostCode -ne 0 -or $pGhostOut -notmatch 'hermes-profile-no-identity') { throw "ghost named profile did not warn: $pGhostOut" }

    New-Item -ItemType Junction -Path (Join-Path $pHermesRoot 'profiles/juncprof') -Target $hermesReparseTarget | Out-Null
    $pJuncOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile juncprof -SkipSecretsScan 2>&1 | Out-String; $pJuncCode=$LASTEXITCODE
    if ($pJuncCode -ne 0 -or $pJuncOut -notmatch 'reparse point') { throw "reparse named profile did not warn: $pJuncOut" }

    # Reserved / invalid profile names fail closed with non-zero exit
    $pBadOut = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $profileHome -HermesProfile root -SkipSecretsScan 2>&1 | Out-String; $pBadCode=$LASTEXITCODE
    if ($pBadCode -eq 0 -or $pBadOut -notmatch 'hermes-profile-name-invalid') { throw "reserved -HermesProfile root was not rejected: $pBadOut" }

    Remove-Item -LiteralPath (Join-Path $cleanRepo 'scripts/mcp-sync.ps1') -Force
    $missingOutput = & pwsh -NoProfile -File (Join-Path $cleanRepo 'scripts/doctor.ps1') -RepoRoot $cleanRepo -HomeRoot $cleanHome -SkipSecretsScan 2>&1 | Out-String; $missingCode=$LASTEXITCODE
    if ($missingCode -ne 1) { throw "missing script did not exit 1 (got $($missingCode)): $missingOutput" }
    if ($missingOutput -notmatch '\[FAIL\] scripts\\mcp-sync\.ps1 is missing\.') { throw "missing script FAIL line missing: $missingOutput" }
    if ($missingOutput -notmatch 'Doctor result: FAIL') { throw "missing script did not report Doctor result: FAIL: $missingOutput" }

    Write-Host 'doctor tests: PASS'
}
finally {
    if (Test-Path -LiteralPath $work) {
        Get-ChildItem -LiteralPath $work -Recurse -Force -Attributes ReparsePoint | ForEach-Object { $_.Delete() }
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
