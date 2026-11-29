#requires -Version 7.0
# Behavior tests for scripts/hermes-skills.ps1 and harness-source/hermes/skills.psd1.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'helpers/test-common.ps1')

$hermesScript = Join-Path $RepoRoot 'scripts\hermes-skills.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) ('hermes-skills-tests-' + [guid]::NewGuid().ToString('N'))

$savedHermesHome = [Environment]::GetEnvironmentVariable('HERMES_HOME')
$savedHermesSuffix = [Environment]::GetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX')

function Invoke-Hermes {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $HomeDir,
        [Parameter(Mandatory)] [string] $StateDir,
        [string[]] $Extra = @(),
        [switch] $IncludeSkipScan
    )
    $argsList = @('-RepoRoot', $Repo, '-HomeRoot', $HomeDir, '-StateRoot', $StateDir)
    if ($IncludeSkipScan) {
        $argsList += '-SkipSecretScan'
    }
    $argsList += $Extra
    return Invoke-TestProcess -ScriptPath $hermesScript -Arguments $argsList
}

function Invoke-HermesInProcess {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $HomeDir,
        [Parameter(Mandatory)] [string] $StateDir,
        [hashtable] $Params = @{}
    )
    $invArgs = @{
        RepoRoot  = $Repo
        HomeRoot  = $HomeDir
        StateRoot = $StateDir
    }
    foreach ($k in $Params.Keys) {
        $invArgs[$k] = $Params[$k]
    }
    try {
        $out = @(& $hermesScript @invArgs *>&1 | ForEach-Object { [string] $_ })
        return [pscustomobject]@{ Code = 0; Out = ($out -join "`n") }
    }
    catch {
        return [pscustomobject]@{ Code = 1; Out = $_.Exception.Message }
    }
}

function Set-FixtureManifest {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [AllowEmptyCollection()] [string[]] $Skills
    )
    $list = ($Skills | ForEach-Object { "'$_'" }) -join ', '
    Set-TestFile (Join-Path $Repo 'harness-source\hermes\skills.psd1') "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @($list) }"
}

function Assert-NoLeakedPaths {
    param(
        [Parameter(Mandatory)] [string] $Text,
        [Parameter(Mandatory)] [string] $HomeDir,
        [Parameter(Mandatory)] [string] $StateDir,
        [Parameter(Mandatory)] [string] $Label
    )
    $homeFwd = $HomeDir.Replace('\', '/')
    $stateFwd = $StateDir.Replace('\', '/')
    $ok = ($Text -notmatch [regex]::Escape($HomeDir)) -and
          ($Text -notmatch [regex]::Escape($homeFwd)) -and
          ($Text -notmatch [regex]::Escape($StateDir)) -and
          ($Text -notmatch [regex]::Escape($stateFwd))
    Assert-TestCondition $ok "$Label omits HomeRoot and StateRoot absolute paths"
}

try {
    [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $null)
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    # -------------------------------------------------------------------------
    # 1. Real manifest validation + mode validation
    # -------------------------------------------------------------------------
    Write-Host '[real manifest and mode validation]'
    $missingHome = Join-Path $work 'missing-hermes-home'
    $missingState = Join-Path $work 'missing-hermes-state'
    $r = Invoke-Hermes -Repo $RepoRoot -HomeDir $missingHome -StateDir $missingState -Extra @('-Action', 'Status', '-Json')
    Assert-TestCondition ($r.Code -eq 0) "real manifest Status -Json on absent Hermes home exits 0 ($($r.Out))"
    $json = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($json.SchemaVersion -eq 1 -and $json.Action -ceq 'Status' -and $json.State -ceq 'not-installed' -and $json.Reason -ceq 'hermes-home-missing' -and $json.Category -ceq 'ai-agent-dotfiles' -and $json.LiveRoot -ceq '%LOCALAPPDATA%/hermes/skills/ai-agent-dotfiles') 'real manifest not-installed Status JSON matches schema'
    Assert-NoLeakedPaths -Text $r.Out -HomeDir $missingHome -StateDir $missingState -Label 'not-installed Status JSON'
    Assert-TestCondition ((-not (Test-Path -LiteralPath $missingHome)) -and (-not (Test-Path -LiteralPath $missingState))) 'Status creates no home or state directories'

    $r = Invoke-Hermes -Repo $RepoRoot -HomeDir $missingHome -StateDir $missingState -Extra @('-DryRun', '-Json')
    Assert-TestCondition ($r.Code -eq 0) 'DryRun implies Action=Deploy and exits 0 when Hermes home missing'
    $dryJson = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($dryJson.Action -ceq 'Deploy' -and $dryJson.State -ceq 'not-installed' -and $dryJson.Reason -ceq 'hermes-home-missing') 'DryRun JSON reports Action=Deploy and not-installed'
    Assert-TestCondition ((-not (Test-Path -LiteralPath $missingHome)) -and (-not (Test-Path -LiteralPath $missingState))) 'DryRun creates no home or state directories'

    $r = Invoke-Hermes -Repo $RepoRoot -HomeDir $missingHome -StateDir $missingState -IncludeSkipScan -Extra @('-Action', 'Deploy', '-Apply')
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'hermes-home-missing') 'Deploy -Apply refuses fail-closed when Hermes home is missing'
    Assert-TestCondition ((-not (Test-Path -LiteralPath $missingHome)) -and (-not (Test-Path -LiteralPath $missingState))) 'refused Deploy -Apply creates no directories'

    # Validate real manifest has exact 8 skills when Hermes home exists
    $realProbeHome = Join-Path $work 'real-probe-home'
    New-Item -ItemType Directory -Path (Join-Path $realProbeHome 'AppData\Local\hermes') -Force | Out-Null
    $r = Invoke-HermesInProcess -Repo $RepoRoot -HomeDir $realProbeHome -StateDir (Join-Path $work 'real-probe-state') -Params @{ Action = 'Status'; Json = $true }
    Assert-TestCondition ($r.Code -eq 0) 'real manifest against present Hermes home succeeds'
    $realPlan = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($realPlan.State -ceq 'checked' -and $realPlan.Summary.install -eq 8 -and (@($realPlan.Items).Count -eq 8)) 'real manifest selects exact 8 shared skills'

    # Mode validation rejections
    $modeRejectCases = @(
        @{ Params = @{ Apply = $true; DryRun = $true }; Label = '-Apply + -DryRun rejected' },
        @{ Params = @{ Apply = $true; Json = $true }; Label = '-Apply + -Json rejected' },
        @{ Params = @{ Action = 'Status'; Apply = $true }; Label = '-Action Status + -Apply rejected' },
        @{ Params = @{ Action = 'Status'; Retire = @('alpha') }; Label = '-Action Status + -Retire rejected' },
        @{ Params = @{ Action = 'Status'; SkipSecretScan = $true }; Label = '-Action Status + -SkipSecretScan rejected' },
        @{ Params = @{ Action = 'Status'; DryRun = $true }; Label = '-Action Status + -DryRun rejected' }
    )
    foreach ($case in $modeRejectCases) {
        $r = Invoke-HermesInProcess -Repo $RepoRoot -HomeDir $missingHome -StateDir $missingState -Params $case.Params
        Assert-TestCondition ($r.Code -ne 0) $case.Label
    }

    # Malformed manifest rejections
    Write-Host '[malformed manifest rejections]'
    $badRepo = Join-Path $work 'bad-manifest-repo'
    Set-TestFile (Join-Path $badRepo 'skills-source\shared\alpha\SKILL.md') "---`nname: alpha`n---`n# alpha`n"
    $r = Invoke-HermesInProcess -Repo $badRepo -HomeDir $missingHome -StateDir $missingState -Params @{ Action = 'Status' }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'manifest not found') 'missing manifest rejected'

    $badManifests = @(
        @{ Content = "@{ SchemaVersion = 2; Category = 'ai-agent-dotfiles'; Skills = @('alpha') }"; Label = 'wrong SchemaVersion rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'other'; Skills = @('alpha') }"; Label = 'wrong Category rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @('alpha'); Extra = 1 }"; Label = 'extra manifest key rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @() }"; Label = 'empty Skills rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = 'alpha' }"; Label = 'non-array Skills rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @('alpha.') }"; Label = 'invalid skill name rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @('alpha', 'alpha') }"; Label = 'duplicate skill name rejected' },
        @{ Content = "@{ SchemaVersion = 1; Category = 'ai-agent-dotfiles'; Skills = @('missing-skill') }"; Label = 'missing skill dir rejected' }
    )
    foreach ($bm in $badManifests) {
        Set-TestFile (Join-Path $badRepo 'harness-source\hermes\skills.psd1') $bm.Content
        $r = Invoke-HermesInProcess -Repo $badRepo -HomeDir $missingHome -StateDir $missingState -Params @{ Action = 'Status' }
        Assert-TestCondition ($r.Code -ne 0) $bm.Label
    }

    # Source skill without SKILL.md or with reparse point
    New-Item -ItemType Directory -Path (Join-Path $badRepo 'skills-source\shared\no-md') -Force | Out-Null
    Set-FixtureManifest -Repo $badRepo -Skills @('no-md')
    $r = Invoke-HermesInProcess -Repo $badRepo -HomeDir $missingHome -StateDir $missingState -Params @{ Action = 'Status' }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'missing SKILL.md') 'source skill without SKILL.md rejected'

    $outsideSource = Join-Path $work 'outside-source'
    Set-TestFile (Join-Path $outsideSource 'sentinel.txt') 'keep'
    New-Item -ItemType Directory -Path (Join-Path $badRepo 'skills-source\shared\junc-skill') -Force | Out-Null
    Set-TestFile (Join-Path $badRepo 'skills-source\shared\junc-skill\SKILL.md') "---`nname: junc-skill`n---`n"
    New-Item -ItemType Junction -Path (Join-Path $badRepo 'skills-source\shared\junc-skill\sub') -Target $outsideSource | Out-Null
    Set-FixtureManifest -Repo $badRepo -Skills @('junc-skill')
    $r = Invoke-HermesInProcess -Repo $badRepo -HomeDir $missingHome -StateDir $missingState -Params @{ Action = 'Status' }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'reparse') 'reparse point in source skill rejected'

    # -------------------------------------------------------------------------
    # 2. Fixture repo setup for Hermes home guard, collisions, lifecycle
    # -------------------------------------------------------------------------
    $repo = Join-Path $work 'repo'
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\SKILL.md') "---`nname: alpha`n---`n# alpha v1`n"
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\CREATION-LOG.md') 'do-not-deploy-or-hash-alpha'
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\refs\guide.md') 'secret-body-never-print'
    Set-TestFile (Join-Path $repo 'skills-source\shared\beta\SKILL.md') "---`nname: beta`n---`n# beta v1`n"
    Set-FixtureManifest -Repo $repo -Skills @('alpha', 'beta')

    Write-Host '[Hermes home guard blocked states]'
    $guardHome = Join-Path $work 'guard-home'
    $guardState = Join-Path $work 'guard-state'
    New-Item -ItemType Directory -Path (Join-Path $guardHome 'AppData\Local\hermes') -Force | Out-Null

    try {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $work 'other-hermes'))
        $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
        $g = $r.Out | ConvertFrom-Json
        Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'blocked' -and $g.Reason -ceq 'hermes-home-override-unsupported') 'non-default HERMES_HOME blocks Status'
        $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
        Assert-TestCondition ($rApply.Code -ne 0 -and $rApply.Out -match 'hermes-home-override-unsupported') 'non-default HERMES_HOME blocks Apply'

        # Exact default HERMES_HOME is allowed
        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $guardHome 'AppData\Local\hermes\'))
        $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
        $g = $r.Out | ConvertFrom-Json
        Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'checked') 'default HERMES_HOME is permitted'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    }

    try {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', '-canary')
        $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
        $g = $r.Out | ConvertFrom-Json
        Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'blocked' -and $g.Reason -ceq 'hermes-data-dir-suffix-unsupported') 'non-empty HERMES_DATA_DIR_SUFFIX blocks Status'
        $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
        Assert-TestCondition ($rApply.Code -ne 0) 'non-empty HERMES_DATA_DIR_SUFFIX blocks Apply'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $null)
    }

    # active_profile checks
    $activeProfilePath = Join-Path $guardHome 'AppData\Local\hermes\active_profile'
    Set-TestFile $activeProfilePath "work`n"
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    $g = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'blocked' -and $g.Reason -ceq 'hermes-non-default-active-profile') 'non-default active_profile blocks Status'
    $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rApply.Code -ne 0) 'non-default active_profile blocks Apply'

    Set-TestFile $activeProfilePath "   `n"
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    $g = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'blocked') 'blank/invalid active_profile blocks Status'

    Set-TestFile $activeProfilePath "default`n"
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $guardHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    $g = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'checked') 'default active_profile is permitted'
    Remove-Item -LiteralPath $activeProfilePath -Force

    # Regular file occupying hermes / skills / ai-agent-dotfiles
    $fileHermesHome = Join-Path $work 'file-hermes-home'
    Set-TestFile (Join-Path $fileHermesHome 'AppData\Local\hermes') 'regular-file'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $fileHermesHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    Assert-TestCondition ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).State -ceq 'blocked') 'file occupying AppData\Local\hermes blocks Status'
    $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $fileHermesHome -StateDir $guardState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rApply.Code -ne 0) 'file occupying AppData\Local\hermes blocks Apply'

    $fileSkillsHome = Join-Path $work 'file-skills-home'
    Set-TestFile (Join-Path $fileSkillsHome 'AppData\Local\hermes\skills') 'regular-file'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $fileSkillsHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    Assert-TestCondition ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).State -ceq 'blocked') 'file occupying skills dir blocks Status'

    $fileCatHome = Join-Path $work 'file-cat-home'
    Set-TestFile (Join-Path $fileCatHome 'AppData\Local\hermes\skills\ai-agent-dotfiles') 'regular-file'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $fileCatHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
    Assert-TestCondition ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).State -ceq 'blocked') 'file occupying ai-agent-dotfiles dir blocks Status'

    # Reparse points on hermes / skills / ai-agent-dotfiles
    $outsideGuard = Join-Path $work 'outside-guard'
    Set-TestFile (Join-Path $outsideGuard 'keep.txt') 'keep'
    foreach ($jRel in @('AppData\Local\hermes', 'AppData\Local\hermes\skills', 'AppData\Local\hermes\skills\ai-agent-dotfiles')) {
        $jHome = Join-Path $work ('junc-' + ($jRel -replace '[\\/:]', '_'))
        $jPath = Join-Path $jHome $jRel
        New-Item -ItemType Directory -Path (Split-Path -Parent $jPath) -Force | Out-Null
        New-Item -ItemType Junction -Path $jPath -Target $outsideGuard | Out-Null
        $r = Invoke-HermesInProcess -Repo $repo -HomeDir $jHome -StateDir $guardState -Params @{ Action = 'Status'; Json = $true }
        $g = $r.Out | ConvertFrom-Json
        Assert-TestCondition ($r.Code -eq 0 -and $g.State -ceq 'blocked' -and $g.Reason -ceq 'reparse-point-refused') "junction at $jRel blocks Status"
        $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $jHome -StateDir $guardState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
        Assert-TestCondition ($rApply.Code -ne 0) "junction at $jRel blocks Apply"
    }

    # -------------------------------------------------------------------------
    # 3. Same-tier sibling local skill collision detector
    # -------------------------------------------------------------------------
    Write-Host '[same-tier sibling collision detection]'
    $collHome = Join-Path $work 'collision-home'
    $collState = Join-Path $work 'collision-state'
    # Skipped directories should NOT trigger collisions
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\.hub\alpha\SKILL.md') "---`nname: alpha`n---`n"
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\.locks\beta\SKILL.md') "---`nname: beta`n---`n"
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\.archive\alpha\SKILL.md') "---`nname: alpha`n---`n"
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\.curator_backups\beta\SKILL.md') "---`nname: beta`n---`n"
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\.git\alpha\SKILL.md') "---`nname: alpha`n---`n"
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $collHome -StateDir $collState -Params @{ Action = 'Status'; Json = $true }
    $cJson = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and $cJson.State -ceq 'checked' -and $cJson.Summary.blocked -eq 0 -and $cJson.Summary.install -eq 2) 'skipped sibling dirs do not trigger collisions'

    # Frontmatter name collision + directory name fallback collision
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\custom-cat\my-alias\SKILL.md') "---`nname: `"alpha`"`ndescription: x`n---`n"
    Set-TestFile (Join-Path $collHome 'AppData\Local\hermes\skills\software-development\beta\SKILL.md') "# no frontmatter`n"
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $collHome -StateDir $collState -Params @{ Action = 'Deploy'; DryRun = $true; Json = $true }
    $cJson = $r.Out | ConvertFrom-Json
    $alphaItem = @($cJson.Items | Where-Object Name -ceq 'alpha')[0]
    $betaItem = @($cJson.Items | Where-Object Name -ceq 'beta')[0]
    Assert-TestCondition ($r.Code -eq 0 -and $cJson.State -ceq 'checked' -and $cJson.Summary.blocked -eq 2) 'both frontmatter and dir-fallback collisions mark items blocked'
    Assert-TestCondition ($alphaItem.Action -ceq 'blocked' -and $alphaItem.Reason -ceq 'hermes-local-skill-collision:custom-cat/my-alias/SKILL.md') 'frontmatter collision reports exact relative path'
    Assert-TestCondition ($betaItem.Action -ceq 'blocked' -and $betaItem.Reason -ceq 'hermes-local-skill-collision:software-development/beta/SKILL.md') 'directory-name fallback collision reports exact relative path'
    Assert-NoLeakedPaths -Text $r.Out -HomeDir $collHome -StateDir $collState -Label 'collision JSON'
    $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $collHome -StateDir $collState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rApply.Code -ne 0 -and (-not (Test-Path -LiteralPath (Join-Path $collHome 'AppData\Local\hermes\skills\ai-agent-dotfiles')))) 'collision refuses Apply without creating ai-agent-dotfiles'

    # Sibling reparse point is refused safely without descending into target
    $sibJuncHome = Join-Path $work 'sib-junc-home'
    $sibOutside = Join-Path $work 'sib-outside'
    Set-TestFile (Join-Path $sibOutside 'alpha\SKILL.md') "---`nname: alpha`n---`n"
    New-Item -ItemType Directory -Path (Join-Path $sibJuncHome 'AppData\Local\hermes\skills\custom') -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $sibJuncHome 'AppData\Local\hermes\skills\custom\link') -Target $sibOutside | Out-Null
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $sibJuncHome -StateDir $collState -Params @{ Action = 'Status'; Json = $true }
    $sj = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and $sj.State -ceq 'blocked' -and $sj.Reason -ceq 'reparse-point-refused') 'sibling reparse point fails closed without traversing target'

    # -------------------------------------------------------------------------
    # 4. Full lifecycle: install, unchanged, update+backup, prune+backup, unknown, -Retire, CREATION-LOG.md, bundled siblings
    # -------------------------------------------------------------------------
    Write-Host '[full lifecycle and sibling bundled files preservation]'
    $lifeHome = Join-Path $work 'life-home'
    $lifeState = Join-Path $work 'life-state'
    $hermesSkillsDir = Join-Path $lifeHome 'AppData\Local\hermes\skills'
    $liveCatDir = Join-Path $hermesSkillsDir 'ai-agent-dotfiles'

    # Seed Hermes bundled manifest, .hub, software-development, plus unknown skill and .deploying remnant
    Set-TestFile (Join-Path $hermesSkillsDir '.bundled_manifest') '{"bundled":true}'
    Set-TestFile (Join-Path $hermesSkillsDir '.hub\index.json') '{"hub":1}'
    Set-TestFile (Join-Path $hermesSkillsDir 'software-development\github\SKILL.md') "---`nname: github`n---`n# bundled github`n"
    Set-TestFile (Join-Path $liveCatDir 'hand-made\SKILL.md') 'custom manual skill'
    New-Item -ItemType Directory -Path (Join-Path $liveCatDir '.deploying-alpha') -Force | Out-Null
    Set-TestFile (Join-Path $liveCatDir '.deploying-alpha\stale.txt') 'stale remnant'

    $bundledHashBefore = (Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir '.bundled_manifest')).Hash
    $githubHashBefore = (Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir 'software-development\github\SKILL.md')).Hash

    # Dry-run JSON & JsonPath
    $previewJsonPath = Join-Path $work 'preview-report.json'
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-DryRun', '-Json', '-JsonPath', $previewJsonPath)
    Assert-TestCondition ($r.Code -eq 0) "lifecycle dry-run -Json exits 0 ($($r.Out))"
    Assert-NoLeakedPaths -Text $r.Out -HomeDir $lifeHome -StateDir $lifeState -Label 'lifecycle dry-run -Json'
    Assert-TestCondition ($r.Out -notmatch 'do-not-deploy-or-hash-alpha' -and $r.Out -notmatch 'secret-body-never-print') 'JSON omits file contents and CREATION-LOG.md'
    $pJson = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($pJson.Summary.install -eq 2 -and $pJson.Summary.unknown -eq 1 -and (@($pJson.InterruptedRemnants) -join ',') -ceq '.deploying-alpha') 'dry-run reports 2 installs, 1 unknown, and leaf InterruptedRemnants'
    $alphaPlan = @($pJson.Items | Where-Object Name -ceq 'alpha')[0]
    $alphaPaths = @($alphaPlan.FileChanges | ForEach-Object Path)
    Assert-TestCondition (($alphaPaths -contains 'SKILL.md') -and ($alphaPaths -contains 'refs/guide.md') -and ($alphaPaths -notcontains 'CREATION-LOG.md')) 'FileChanges lists relative paths and excludes CREATION-LOG.md'
    Assert-TestCondition ((Test-Path -LiteralPath $previewJsonPath) -and (-not (Test-Path -LiteralPath $lifeState))) '-JsonPath writes report while dry-run creates no state'

    # Apply first install (and write -JsonPath on Apply)
    $applyJsonPath = Join-Path $work 'apply-report.json'
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Action', 'Deploy', '-Apply', '-JsonPath', $applyJsonPath)
    Assert-TestCondition ($r.Code -eq 0) "first Apply exits 0 ($($r.Out))"
    Assert-TestCondition ((Get-Content -Raw (Join-Path $liveCatDir 'alpha\SKILL.md')) -ceq "---`nname: alpha`n---`n# alpha v1`n") 'alpha installed'
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $liveCatDir 'alpha\CREATION-LOG.md'))) 'CREATION-LOG.md excluded from installed alpha'
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $liveCatDir '.deploying-alpha'))) 'interrupted remnant cleaned on apply'
    Assert-TestCondition ((Get-Content -Raw (Join-Path $liveCatDir 'hand-made\SKILL.md')) -ceq 'custom manual skill') 'unknown skill preserved'
    Assert-TestCondition (((Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir '.bundled_manifest')).Hash -ceq $bundledHashBefore) -and ((Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir 'software-development\github\SKILL.md')).Hash -ceq $githubHashBefore)) 'sibling bundled Hermes files untouched'

    $stateObj = Get-Content -Raw (Join-Path $lifeState 'deployed-skills.json') | ConvertFrom-Json
    Assert-TestCondition ($stateObj.SchemaVersion -eq 1 -and $stateObj.Category -ceq 'ai-agent-dotfiles' -and ((@($stateObj.Skills) -join ',') -ceq 'alpha,beta')) 'deployed-skills.json written with valid schema and sorted Skills'
    $applyReport = Get-Content -Raw $applyJsonPath | ConvertFrom-Json
    Assert-TestCondition ($applyReport.Summary.unchanged -eq 2 -and $applyReport.Summary.unknown -eq 1) 'Apply -JsonPath reflects post-Apply readback convergence'
    Assert-NoLeakedPaths -Text (Get-Content -Raw $applyJsonPath) -HomeDir $lifeHome -StateDir $lifeState -Label 'Apply -JsonPath'

    # Second Apply is a clean no-op
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Apply')
    Assert-TestCondition ($r.Code -eq 0 -and $r.Out -match 'unchanged=2') 'second Apply is a no-op'

    # Update alpha (and modify only CREATION-LOG.md in beta to verify beta stays unchanged!)
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\SKILL.md') "---`nname: alpha`n---`n# alpha v2`n"
    Set-TestFile (Join-Path $repo 'skills-source\shared\beta\CREATION-LOG.md') 'beta-creation-log-ignored'
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Apply')
    Assert-TestCondition ($r.Code -eq 0) "update Apply exits 0 ($($r.Out))"
    Assert-TestCondition ((Get-Content -Raw (Join-Path $liveCatDir 'alpha\SKILL.md')) -ceq "---`nname: alpha`n---`n# alpha v2`n") 'alpha updated'
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $liveCatDir 'beta\CREATION-LOG.md'))) 'CREATION-LOG.md change does not deploy to beta'
    $alphaBackups = @(Get-ChildItem -LiteralPath (Join-Path $lifeState 'skill-backups') -Recurse -File -Filter 'SKILL.md' | Where-Object { $_.FullName -match 'Hermes[\\/]alpha[\\/]' })
    Assert-TestCondition ($alphaBackups.Count -eq 1 -and (Get-Content -Raw $alphaBackups[0].FullName) -ceq "---`nname: alpha`n---`n# alpha v1`n") 'previous alpha backed up under Hermes/alpha'

    # Prune beta by removing it from manifest
    Set-FixtureManifest -Repo $repo -Skills @('alpha')
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Apply')
    Assert-TestCondition ($r.Code -eq 0) "prune Apply exits 0 ($($r.Out))"
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $liveCatDir 'beta'))) 'deselected beta pruned'
    $betaBackups = @(Get-ChildItem -LiteralPath (Join-Path $lifeState 'skill-backups') -Recurse -File -Filter 'SKILL.md' | Where-Object { $_.FullName -match 'Hermes[\\/]beta[\\/]' })
    Assert-TestCondition ($betaBackups.Count -eq 1) 'pruned beta backed up under Hermes/beta'
    Assert-TestCondition (Test-Path -LiteralPath (Join-Path $liveCatDir 'hand-made\SKILL.md')) 'unknown skill still preserved after prune'
    $stateAfterPrune = Get-Content -Raw (Join-Path $lifeState 'deployed-skills.json') | ConvertFrom-Json
    Assert-TestCondition ((@($stateAfterPrune.Skills).Count -eq 1) -and (@($stateAfterPrune.Skills)[0] -ceq 'alpha')) 'state retains single-element array after prune'

    # Explicit -Retire selected skill rejected
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Retire', 'alpha', '-Apply')
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'retire-selected-skill' -and (Test-Path -LiteralPath (Join-Path $liveCatDir 'alpha\SKILL.md'))) 'retiring selected skill is rejected without modifying alpha'

    # Explicit -Retire unknown skill
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Retire', 'hand-made')
    Assert-TestCondition ($r.Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $liveCatDir 'hand-made\SKILL.md'))) 'dry-run -Retire preserves hand-made'
    $r = Invoke-Hermes -Repo $repo -HomeDir $lifeHome -StateDir $lifeState -IncludeSkipScan -Extra @('-Retire', 'hand-made', '-Apply')
    Assert-TestCondition ($r.Code -eq 0 -and (-not (Test-Path -LiteralPath (Join-Path $liveCatDir 'hand-made')))) 'apply -Retire removes hand-made'
    $retireBackups = @(Get-ChildItem -LiteralPath (Join-Path $lifeState 'skill-backups') -Recurse -File -Filter 'SKILL.md' | Where-Object { $_.FullName -match 'Hermes[\\/]hand-made[\\/]' })
    Assert-TestCondition ($retireBackups.Count -eq 1) 'retired skill backed up'
    Assert-TestCondition (((Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir '.bundled_manifest')).Hash -ceq $bundledHashBefore) -and ((Get-FileHash -LiteralPath (Join-Path $hermesSkillsDir 'software-development\github\SKILL.md')).Hash -ceq $githubHashBefore)) 'sibling bundled Hermes files still untouched after prune and retire'

    # Unrecorded update detection
    $unrecHome = Join-Path $work 'unrec-home'
    $unrecState = Join-Path $work 'unrec-state'
    Set-TestFile (Join-Path $unrecHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\alpha\SKILL.md') 'manual alpha'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $unrecHome -StateDir $unrecState -Params @{ Action = 'Status'; Json = $true }
    $uJson = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($r.Code -eq 0 -and (@($uJson.UnrecordedUpdates) -contains 'alpha')) 'unrecorded live difference is reported in UnrecordedUpdates'

    # -------------------------------------------------------------------------
    # 5. Target reparse, regular file target, and corrupt state fail-closed
    # -------------------------------------------------------------------------
    Write-Host '[target reparse, file target, and corrupt state fail-closed]'
    Set-FixtureManifest -Repo $repo -Skills @('alpha', 'beta')

    $targetJuncHome = Join-Path $work 'target-junc-home'
    $targetOutside = Join-Path $work 'target-outside'
    Set-TestFile (Join-Path $targetOutside 'sentinel.txt') 'keep-target'
    New-Item -ItemType Directory -Path (Join-Path $targetJuncHome 'AppData\Local\hermes\skills\ai-agent-dotfiles') -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $targetJuncHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\beta') -Target $targetOutside | Out-Null
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $targetJuncHome -StateDir (Join-Path $work 'tj-state') -Params @{ Action = 'Deploy'; DryRun = $true; Json = $true }
    $tj = $r.Out | ConvertFrom-Json
    $tjBeta = @($tj.Items | Where-Object Name -ceq 'beta')[0]
    Assert-TestCondition ($r.Code -eq 0 -and $tjBeta.Action -ceq 'blocked' -and $tjBeta.Reason -ceq 'reparse-point-refused') 'target junction marked blocked'
    $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $targetJuncHome -StateDir (Join-Path $work 'tj-state') -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rApply.Code -ne 0 -and ((Get-Content -Raw (Join-Path $targetOutside 'sentinel.txt')) -ceq 'keep-target') -and (-not (Test-Path -LiteralPath (Join-Path $targetJuncHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\alpha')))) 'target junction blocks entire Apply and leaves outside target untouched'

    $targetFileHome = Join-Path $work 'target-file-home'
    Set-TestFile (Join-Path $targetFileHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\beta') 'ordinary file'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $targetFileHome -StateDir (Join-Path $work 'tf-state') -Params @{ Action = 'Deploy'; DryRun = $true; Json = $true }
    $tf = $r.Out | ConvertFrom-Json
    $tfBeta = @($tf.Items | Where-Object Name -ceq 'beta')[0]
    Assert-TestCondition ($r.Code -eq 0 -and $tfBeta.Action -ceq 'blocked' -and $tfBeta.Reason -ceq 'live-skill-target-not-directory') 'ordinary file at target skill marked blocked'
    $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $targetFileHome -StateDir (Join-Path $work 'tf-state') -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rApply.Code -ne 0 -and ((Get-Content -Raw (Join-Path $targetFileHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\beta')) -ceq 'ordinary file') -and (-not (Test-Path -LiteralPath (Join-Path $targetFileHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\alpha')))) 'file at target skill blocks entire Apply and preserves file'

    # Corrupt state cases
    $corruptHome = Join-Path $work 'corrupt-home'
    Set-TestFile (Join-Path $corruptHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\stray\SKILL.md') 'live stray'
    $fileStateRoot = Join-Path $work 'file-state-root'
    Set-TestFile $fileStateRoot 'not a dir'
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $corruptHome -StateDir $fileStateRoot -Params @{ Action = 'Status' }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'state-root-not-directory') 'file at StateRoot fails closed'

    $dirStatePathRoot = Join-Path $work 'dir-state-path'
    New-Item -ItemType Directory -Path (Join-Path $dirStatePathRoot 'deployed-skills.json') -Force | Out-Null
    $r = Invoke-HermesInProcess -Repo $repo -HomeDir $corruptHome -StateDir $dirStatePathRoot -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'state-path-is-directory') 'directory at deployed-skills.json fails closed'

    $badStateRoot = Join-Path $work 'bad-state-root'
    $badStateFile = Join-Path $badStateRoot 'deployed-skills.json'
    $corruptPayloads = @(
        '{invalid-json',
        '[]',
        '{"SchemaVersion":2,"Category":"ai-agent-dotfiles","Skills":["stray"]}',
        '{"SchemaVersion":1,"Category":"wrong","Skills":["stray"]}',
        '{"SchemaVersion":1,"Category":"ai-agent-dotfiles","Skills":"stray"}',
        '{"SchemaVersion":1,"Category":"ai-agent-dotfiles","Skills":["bad/name"]}',
        '{"SchemaVersion":1,"Category":"ai-agent-dotfiles","Skills":["stray","stray"]}',
        '{"SchemaVersion":1,"Category":"ai-agent-dotfiles"}'
    )
    foreach ($payload in $corruptPayloads) {
        Set-TestFile $badStateFile $payload
        $rStatus = Invoke-HermesInProcess -Repo $repo -HomeDir $corruptHome -StateDir $badStateRoot -Params @{ Action = 'Status' }
        $rApply = Invoke-HermesInProcess -Repo $repo -HomeDir $corruptHome -StateDir $badStateRoot -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
        Assert-TestCondition ($rStatus.Code -ne 0 -and $rApply.Code -ne 0 -and (Test-Path -LiteralPath (Join-Path $corruptHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\stray\SKILL.md'))) "corrupt state fails closed without pruning: $payload"
    }

    # -------------------------------------------------------------------------
    # 6. Secret scan gate invoked when -SkipSecretScan is omitted
    # -------------------------------------------------------------------------
    Write-Host '[secret scan gate invoked on Apply]'
    $scanHome = Join-Path $work 'scan-home'
    $scanState = Join-Path $work 'scan-state'
    New-Item -ItemType Directory -Path (Join-Path $scanHome 'AppData\Local\hermes') -Force | Out-Null
    $scanHarness = Join-Path $work 'scan-harness.ps1'
    Set-TestFile $scanHarness @"
param([string] `$ScriptPath, [string] `$Repo, [string] `$HomeDir, [string] `$StateDir)
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
. `$ScriptPath
`$script:ScanCalls = 0
function Invoke-SecretScanGate {
    param([Parameter(Mandatory)] [string] `$RepoRoot)
    `$script:ScanCalls++
    throw 'sentinel-scan-gate-invoked'
}
try {
    `$null = Invoke-HermesSkillsDeploy -RepoRoot `$Repo -HomeRoot `$HomeDir -StateRoot `$StateDir -DoApply
    exit 2
}
catch {
    if (`$_.Exception.Message -eq 'sentinel-scan-gate-invoked' -and `$script:ScanCalls -eq 1) {
        Write-Output 'SCAN_GATE_OK'
        exit 0
    }
    Write-Output `$_.Exception.Message
    exit 1
}
"@
    $r = Invoke-TestProcess -ScriptPath $scanHarness -Arguments @($hermesScript, $repo, $scanHome, $scanState)
    Assert-TestCondition ($r.Code -eq 0 -and $r.Out -match 'SCAN_GATE_OK' -and (-not (Test-Path -LiteralPath (Join-Path $scanHome 'AppData\Local\hermes\skills\ai-agent-dotfiles')))) 'Invoke-SecretScanGate runs before Apply writes'

    # -------------------------------------------------------------------------
    # 7. Multi-profile contract, JSON array serialization, fail-closed guards,
    #    and state/backup isolation
    # -------------------------------------------------------------------------
    Write-Host '[multi-profile contract, fail-closed guards, and state/backup isolation]'
    . (Join-Path $RepoRoot 'scripts\hermes-common.ps1')

    # Test-HermesProfileName validation
    foreach ($validName in @('a', 'work', 'prod_2', 'team-alpha-1', ('a' * 64))) {
        Assert-TestCondition (Test-HermesProfileName -Name $validName) "Test-HermesProfileName accepts valid name '$validName'"
        Assert-TestCondition (Test-HermesProfileName -Name $validName -AllowDefault) "Test-HermesProfileName -AllowDefault accepts '$validName'"
    }
    Assert-TestCondition (-not (Test-HermesProfileName -Name 'default')) "Test-HermesProfileName rejects 'default' as a named profile"
    Assert-TestCondition (Test-HermesProfileName -Name 'default' -AllowDefault) "Test-HermesProfileName -AllowDefault accepts 'default'"
    foreach ($reservedName in @('hermes', 'test', 'tmp', 'root', 'sudo')) {
        Assert-TestCondition (-not (Test-HermesProfileName -Name $reservedName)) "Test-HermesProfileName rejects reserved '$reservedName'"
        Assert-TestCondition (-not (Test-HermesProfileName -Name $reservedName -AllowDefault)) "Test-HermesProfileName -AllowDefault rejects reserved '$reservedName'"
    }
    foreach ($badName in @('', '   ', '-dash', '_under', 'Work', 'DEFAULT', '../escape', 'a/b', 'a\b', 'a.b', ('a' * 65), "work`n", "default$([char]0x200B)", "work$([char]0x00AD)")) {
        Assert-TestCondition (-not (Test-HermesProfileName -Name $badName -AllowDefault)) "Test-HermesProfileName rejects invalid name '$($badName -replace "`n", '\n')'"
    }

    # Verify JSON array serialization for AvailableProfiles across 0, 1, and 2+ elements
    $rAbsent = Invoke-HermesInProcess -Repo $repo -HomeDir $missingHome -StateDir $missingState -Params @{ Action = 'Status'; Json = $true }
    $absentJson = $rAbsent.Out | ConvertFrom-Json
    Assert-TestCondition ($rAbsent.Code -eq 0 -and $absentJson.Profile -ceq 'default' -and $null -eq $absentJson.ActiveProfile -and ($rAbsent.Out -match '"AvailableProfiles"\s*:\s*\[\s*\]')) 'not-installed Status -Json emits Profile=default, ActiveProfile=null, AvailableProfiles=[]'

    $singleProfHome = Join-Path $work 'single-prof-home'
    New-Item -ItemType Directory -Path (Join-Path $singleProfHome 'AppData\Local\hermes') -Force | Out-Null
    $rSingle = Invoke-HermesInProcess -Repo $repo -HomeDir $singleProfHome -StateDir (Join-Path $work 'single-prof-state') -Params @{ Action = 'Status'; Json = $true }
    $singleJson = $rSingle.Out | ConvertFrom-Json
    Assert-TestCondition ($rSingle.Code -eq 0 -and $singleJson.Profile -ceq 'default' -and $singleJson.ActiveProfile -ceq 'default' -and ($rSingle.Out -match '"AvailableProfiles"\s*:\s*\[\s*"default"\s*\]')) 'single-profile Status -Json serializes 1-element AvailableProfiles as JSON array'

    # Multi-profile fixture with valid markers, ghost, tombstone, reserved dir, and active_profile='work'
    $mpHome = Join-Path $work 'mp-home'
    $mpState = Join-Path $work 'mp-state'
    $mpRoot = Join-Path $mpHome 'AppData\Local\hermes'
    $mpProfiles = Join-Path $mpRoot 'profiles'
    New-Item -ItemType Directory -Path $mpProfiles -Force | Out-Null
    Set-TestFile (Join-Path $mpProfiles 'work\profile.yaml') "name: work`n"
    Set-TestFile (Join-Path $mpProfiles 'staging\.env') "MODE=staging`n"
    Set-TestFile (Join-Path $mpProfiles 'ghost-only\notes.txt') "not an identity marker`n"
    Set-TestFile (Join-Path $mpProfiles 'tomb-both\config.yaml') "model: x`n"
    Set-TestFile (Join-Path $mpProfiles '.deleted\tomb-both') "deleted`n"
    Set-TestFile (Join-Path $mpProfiles '.deleted\tomb-only') "deleted`n"
    Set-TestFile (Join-Path $mpProfiles 'root\config.yaml') "reserved dir`n"
    Set-TestFile (Join-Path $mpProfiles 'stray-file') "not a dir`n"
    Set-TestFile (Join-Path $mpRoot 'active_profile') "work`n"

    $installedList = @(Get-HermesInstalledProfiles -HomeRoot $mpHome)
    Assert-TestCondition (($installedList -join ',') -ceq 'default,staging,work') "Get-HermesInstalledProfiles returns only valid non-tombstoned identity-bearing profiles (got: $($installedList -join ','))"

    # Test every identity marker individually
    $markerHome = Join-Path $work 'marker-home'
    $markerIdx = 0
    foreach ($marker in @('config.yaml', '.env', 'SOUL.md', 'profile.yaml', 'auth.json', 'state.db')) {
        $markerIdx++
        $pName = "m$markerIdx"
        Set-TestFile (Join-Path $markerHome "AppData\Local\hermes\profiles\$pName\$marker") "marker`n"
        $mCtx = Resolve-HermesProfileContext -HomeRoot $markerHome -Profile $pName
        Assert-TestCondition ($mCtx.State -ceq 'checked' -and $mCtx.Profile -ceq $pName) "identity marker '$marker' marks named profile live"
    }

    # Omitted -Profile blocks on non-default active_profile while still exposing ActiveProfile & AvailableProfiles
    $rOmit = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Json = $true }
    $omitJson = $rOmit.Out | ConvertFrom-Json
    Assert-TestCondition ($rOmit.Code -eq 0 -and $omitJson.State -ceq 'blocked' -and $omitJson.Reason -ceq 'hermes-non-default-active-profile' -and $omitJson.Profile -ceq 'default' -and $omitJson.ActiveProfile -ceq 'work' -and ((@($omitJson.AvailableProfiles) -join ',') -ceq 'default,staging,work')) 'omitted -Profile preserves Phase 1 active_profile block while reporting ActiveProfile and AvailableProfiles'
    $rOmitApply = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Deploy'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rOmitApply.Code -ne 0 -and $rOmitApply.Out -match 'hermes-non-default-active-profile') 'omitted -Profile blocks Deploy -Apply when active_profile != default'

    # Explicit -Profile default overrides sticky active_profile='work'
    $rExpDef = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'default'; Json = $true }
    $expDefJson = $rExpDef.Out | ConvertFrom-Json
    Assert-TestCondition ($rExpDef.Code -eq 0 -and $expDefJson.State -ceq 'checked' -and $expDefJson.Profile -ceq 'default' -and $expDefJson.ActiveProfile -ceq 'work' -and $expDefJson.LiveRoot -ceq '%LOCALAPPDATA%/hermes/skills/ai-agent-dotfiles') 'explicit -Profile default overrides sticky active_profile'

    # Explicit -Profile work overrides sticky active_profile and uses profile-scoped LiveRoot
    $rExpWork = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'work'; Json = $true }
    $expWorkJson = $rExpWork.Out | ConvertFrom-Json
    Assert-TestCondition ($rExpWork.Code -eq 0 -and $expWorkJson.State -ceq 'checked' -and $expWorkJson.Profile -ceq 'work' -and $expWorkJson.ActiveProfile -ceq 'work' -and $expWorkJson.LiveRoot -ceq '%LOCALAPPDATA%/hermes/profiles/work/skills/ai-agent-dotfiles') 'explicit -Profile work resolves profile-scoped LiveRoot'
    Assert-NoLeakedPaths -Text $rExpWork.Out -HomeDir $mpHome -StateDir $mpState -Label 'named profile Status -Json'

    # Invalid/reserved -Profile throws fail-closed
    foreach ($badProf in @('', '   ', 'hermes', 'test', 'tmp', 'root', 'sudo', 'Work', '../escape')) {
        $rBad = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = $badProf }
        Assert-TestCondition ($rBad.Code -ne 0 -and $rBad.Out -match 'hermes-profile-name-invalid') "invalid/reserved -Profile '$badProf' rejected"
    }

    # Missing named profile -> not-installed / hermes-profile-not-found, never auto-created
    $rMiss = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'nonexistent'; Json = $true }
    $missJson = $rMiss.Out | ConvertFrom-Json
    Assert-TestCondition ($rMiss.Code -eq 0 -and $missJson.State -ceq 'not-installed' -and $missJson.Reason -ceq 'hermes-profile-not-found' -and $missJson.Profile -ceq 'nonexistent') 'missing named profile reports not-installed / hermes-profile-not-found'
    $rMissApply = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Deploy'; Profile = 'nonexistent'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rMissApply.Code -ne 0 -and $rMissApply.Out -match 'hermes-profile-not-found' -and (-not (Test-Path -LiteralPath (Join-Path $mpProfiles 'nonexistent'))) -and (-not (Test-Path -LiteralPath (Join-Path $mpState 'profiles\nonexistent')))) 'missing named profile refuses Apply without auto-creating profile or state'

    # Tombstoned profiles -> blocked / hermes-profile-deleted
    foreach ($tombName in @('tomb-only', 'tomb-both')) {
        $rTomb = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = $tombName; Json = $true }
        $tombJson = $rTomb.Out | ConvertFrom-Json
        Assert-TestCondition ($rTomb.Code -eq 0 -and $tombJson.State -ceq 'blocked' -and $tombJson.Reason -ceq 'hermes-profile-deleted') "tombstoned profile '$tombName' reports blocked / hermes-profile-deleted"
        $rTombApply = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Deploy'; Profile = $tombName; Apply = $true; SkipSecretScan = $true }
        Assert-TestCondition ($rTombApply.Code -ne 0 -and $rTombApply.Out -match 'hermes-profile-deleted') "tombstoned profile '$tombName' refuses Apply"
    }

    # Ghost directory lacking identity markers -> blocked / hermes-profile-no-identity
    $rGhost = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'ghost-only'; Json = $true }
    $ghostJson = $rGhost.Out | ConvertFrom-Json
    Assert-TestCondition ($rGhost.Code -eq 0 -and $ghostJson.State -ceq 'blocked' -and $ghostJson.Reason -ceq 'hermes-profile-no-identity') 'ghost profile lacking identity markers reports blocked / hermes-profile-no-identity'
    $rGhostApply = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Deploy'; Profile = 'ghost-only'; Apply = $true; SkipSecretScan = $true }
    Assert-TestCondition ($rGhostApply.Code -ne 0 -and $rGhostApply.Out -match 'hermes-profile-no-identity') 'ghost profile refuses Apply'

    # Env overrides STILL block even when explicit -Profile work is passed, including whitespace-only and path-trick variants
    try {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', '-dev')
        $rEnvSuf = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'work'; Json = $true }
        Assert-TestCondition ($rEnvSuf.Code -eq 0 -and ($rEnvSuf.Out | ConvertFrom-Json).State -ceq 'blocked' -and ($rEnvSuf.Out | ConvertFrom-Json).Reason -ceq 'hermes-data-dir-suffix-unsupported') 'HERMES_DATA_DIR_SUFFIX still blocks explicit -Profile work'

        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', ' ')
        $wsSufMissing = Resolve-HermesProfileContext -HomeRoot $missingHome
        $wsSufWork = Resolve-HermesProfileContext -HomeRoot $mpHome -Profile 'work' -ExplicitProfile
        Assert-TestCondition ($wsSufMissing.State -ceq 'blocked' -and $wsSufMissing.Reason -ceq 'hermes-data-dir-suffix-unsupported' -and $wsSufWork.State -ceq 'blocked' -and $wsSufWork.Reason -ceq 'hermes-data-dir-suffix-unsupported') 'whitespace-only HERMES_DATA_DIR_SUFFIX fails closed as blocked on absent and present homes'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $null)
    }
    try {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $work 'other-mp-hermes'))
        $rEnvHome = Invoke-HermesInProcess -Repo $repo -HomeDir $mpHome -StateDir $mpState -Params @{ Action = 'Status'; Profile = 'work'; Json = $true }
        Assert-TestCondition ($rEnvHome.Code -eq 0 -and ($rEnvHome.Out | ConvertFrom-Json).State -ceq 'blocked' -and ($rEnvHome.Out | ConvertFrom-Json).Reason -ceq 'hermes-home-override-unsupported') 'mismatched HERMES_HOME still blocks explicit -Profile work'

        $mpDefFull = [IO.Path]::GetFullPath((Join-Path $mpHome 'AppData\Local\hermes')).TrimEnd('\', '/')
        $mpDrive = $mpDefFull.Substring(0, 2)
        $mpNoDrive = $mpDefFull.Substring(3)
        $badEnvHomes = @(
            ' ',
            "$mpDefFull.",
            "$mpDefFull..",
            (Join-Path $mpHome 'AppData\Local.\hermes'),
            (Join-Path $mpHome 'AppData\Local\.\hermes'),
            (Join-Path $mpHome 'AppData\Local\..\Local\hermes'),
            ((Join-Path $mpHome 'AppData') + '\\Local\hermes'),
            "$mpDefFull\\",
            "$mpDefFull$([char]0x200B)",
            "$mpDefFull$([char]0x00AD)",
            "\\?\$mpDefFull",
            "\\localhost\c`$\$mpNoDrive",
            "${mpDrive}$mpNoDrive"
        )
        foreach ($badHomeVal in $badEnvHomes) {
            [Environment]::SetEnvironmentVariable('HERMES_HOME', $badHomeVal)
            $bhCtx = Resolve-HermesProfileContext -HomeRoot $mpHome -Profile 'work' -ExplicitProfile
            Assert-TestCondition ($bhCtx.State -ceq 'blocked' -and $bhCtx.Reason -ceq 'hermes-home-override-unsupported') "malformed/tricky HERMES_HOME fails closed: '$badHomeVal'"
        }

        [Environment]::SetEnvironmentVariable('HERMES_HOME', ' ')
        $wsHomeMissing = Resolve-HermesProfileContext -HomeRoot $missingHome
        Assert-TestCondition ($wsHomeMissing.State -ceq 'blocked' -and $wsHomeMissing.Reason -ceq 'hermes-home-override-unsupported') 'whitespace-only HERMES_HOME fails closed as blocked on absent home'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    }

    # Uppercase DEFAULT in active_profile must fail closed when -Profile is omitted
    $upperDefHome = Join-Path $work 'upper-default-home'
    Set-TestFile (Join-Path $upperDefHome 'AppData\Local\hermes\active_profile') "DEFAULT`n"
    $upperDefCtx = Resolve-HermesProfileContext -HomeRoot $upperDefHome
    Assert-TestCondition ($upperDefCtx.State -ceq 'blocked' -and $upperDefCtx.Reason -ceq 'hermes-non-default-active-profile') 'uppercase DEFAULT in active_profile fails closed when profile omitted'

    # Reparse points on profiles, .deleted, and profiles/<p>
    $mpJuncTarget = Join-Path $work 'mp-junc-outside'
    Set-TestFile (Join-Path $mpJuncTarget 'config.yaml') "model: outside`n"
    foreach ($jCase in @(
        @{ Rel = 'AppData\Local\hermes\profiles'; Label = 'profiles dir junction' },
        @{ Rel = 'AppData\Local\hermes\profiles\.deleted'; Label = 'profiles/.deleted junction' },
        @{ Rel = 'AppData\Local\hermes\profiles\work'; Label = 'profiles/work junction' }
    )) {
        $jh = Join-Path $work ('mp-junc-' + ($jCase.Label -replace '[^a-zA-Z0-9]', '_'))
        $jp = Join-Path $jh $jCase.Rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $jp) -Force | Out-Null
        if ($jCase.Rel -eq 'AppData\Local\hermes\profiles\.deleted') {
            Set-TestFile (Join-Path $jh 'AppData\Local\hermes\profiles\work\config.yaml') "model: work`n"
        }
        New-Item -ItemType Junction -Path $jp -Target $mpJuncTarget | Out-Null
        $rJp = Invoke-HermesInProcess -Repo $repo -HomeDir $jh -StateDir (Join-Path $work 'mp-junc-state') -Params @{ Action = 'Status'; Profile = 'work'; Json = $true }
        $jpJson = $rJp.Out | ConvertFrom-Json
        Assert-TestCondition ($rJp.Code -eq 0 -and $jpJson.State -ceq 'blocked' -and $jpJson.Reason -ceq 'reparse-point-refused') "$($jCase.Label) blocks explicit -Profile work"
    }

    # State and backup isolation across 'work' and 'default'
    Set-FixtureManifest -Repo $repo -Skills @('alpha', 'beta')
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\SKILL.md') "---`nname: alpha`n---`n# alpha v1`n"
    $isoHome = Join-Path $work 'iso-home'
    $isoState = Join-Path $work 'iso-state'
    Set-TestFile (Join-Path $isoHome 'AppData\Local\hermes\profiles\work\config.yaml') "model: work`n"
    Set-TestFile (Join-Path $isoHome 'AppData\Local\hermes\active_profile') "work`n"

    # Install to 'work'
    $rWorkInstall = Invoke-Hermes -Repo $repo -HomeDir $isoHome -StateDir $isoState -IncludeSkipScan -Extra @('-Action', 'Deploy', '-Profile', 'work', '-Apply')
    Assert-TestCondition ($rWorkInstall.Code -eq 0) "named profile 'work' initial Apply exits 0 ($($rWorkInstall.Out))"
    Assert-TestCondition (Test-Path -LiteralPath (Join-Path $isoHome 'AppData\Local\hermes\profiles\work\skills\ai-agent-dotfiles\alpha\SKILL.md')) 'work profile receives alpha skill'
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $isoHome 'AppData\Local\hermes\skills\ai-agent-dotfiles'))) 'work Apply does not touch default profile live skills'
    Assert-TestCondition ((Test-Path -LiteralPath (Join-Path $isoState 'profiles\work\deployed-skills.json')) -and (-not (Test-Path -LiteralPath (Join-Path $isoState 'deployed-skills.json')))) 'work state isolated under <StateRoot>/profiles/work/deployed-skills.json without touching default state'

    # Update alpha in 'work' -> backup isolated under <StateRoot>/profiles/work/skill-backups/
    Set-TestFile (Join-Path $repo 'skills-source\shared\alpha\SKILL.md') "---`nname: alpha`n---`n# alpha v2`n"
    $rWorkUpd = Invoke-Hermes -Repo $repo -HomeDir $isoHome -StateDir $isoState -IncludeSkipScan -Extra @('-Action', 'Deploy', '-Profile', 'work', '-Apply')
    Assert-TestCondition ($rWorkUpd.Code -eq 0) "named profile 'work' update Apply exits 0 ($($rWorkUpd.Out))"
    $workBaks = @(Get-ChildItem -LiteralPath (Join-Path $isoState 'profiles\work\skill-backups') -Recurse -File -Filter 'SKILL.md' | Where-Object { $_.FullName -match 'Hermes[\\/]alpha[\\/]' })
    Assert-TestCondition ($workBaks.Count -eq 1 -and (-not (Test-Path -LiteralPath (Join-Path $isoState 'skill-backups')))) 'work backups isolated under <StateRoot>/profiles/work/skill-backups/<stamp>/'

    # Deploy to 'default' (explicit -Profile default overriding active_profile='work') -> uses top-level StateRoot
    $rDefInstall = Invoke-Hermes -Repo $repo -HomeDir $isoHome -StateDir $isoState -IncludeSkipScan -Extra @('-Action', 'Deploy', '-Profile', 'default', '-Apply')
    Assert-TestCondition ($rDefInstall.Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $isoState 'deployed-skills.json')) -and (Test-Path -LiteralPath (Join-Path $isoHome 'AppData\Local\hermes\skills\ai-agent-dotfiles\alpha\SKILL.md'))) 'explicit -Profile default deploys to default root and top-level deployed-skills.json'

    Write-Host 'hermes-skills tests: PASS'
}
finally {
    [Environment]::SetEnvironmentVariable('HERMES_HOME', $savedHermesHome)
    [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $savedHermesSuffix)
    if (Test-Path -LiteralPath $work) {
        Get-ChildItem -LiteralPath $work -Recurse -Force -Attributes ReparsePoint | ForEach-Object { $_.Delete() }
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
