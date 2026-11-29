#requires -Version 7.0
# Behavior tests for scripts/hermes-plugins.ps1 and harness-source/hermes/plugins.psd1.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'helpers/test-common.ps1')

$pluginsScript = Join-Path $RepoRoot 'scripts\hermes-plugins.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) ('hermes-plugins-tests-' + [guid]::NewGuid().ToString('N'))

$savedHermesHome = [Environment]::GetEnvironmentVariable('HERMES_HOME')
$savedHermesSuffix = [Environment]::GetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX')

function Invoke-HermesPluginsProcess {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $HomeDir,
        [string[]] $Extra = @()
    )
    $argsList = @('-RepoRoot', $Repo, '-HomeRoot', $HomeDir) + $Extra
    return Invoke-TestProcess -ScriptPath $pluginsScript -Arguments $argsList
}

function Invoke-HermesPluginsInProcess {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $HomeDir,
        [hashtable] $Params = @{}
    )
    $invArgs = @{
        RepoRoot = $Repo
        HomeRoot = $HomeDir
    }
    foreach ($k in $Params.Keys) {
        $invArgs[$k] = $Params[$k]
    }
    try {
        $out = @(& $pluginsScript @invArgs *>&1 | ForEach-Object { [string]$_ })
        return [pscustomobject]@{ Code = 0; Out = ($out -join "`n") }
    }
    catch {
        return [pscustomobject]@{ Code = 1; Out = $_.Exception.Message }
    }
}

function Set-FixturePluginsManifest {
    param(
        [Parameter(Mandatory)] [string] $Repo,
        [Parameter(Mandatory)] [string] $Body
    )
    Set-TestFile (Join-Path $Repo 'harness-source\hermes\plugins.psd1') $Body
}

function Assert-NoLeakedPathsOrSecrets {
    param(
        [Parameter(Mandatory)] [string] $Text,
        [Parameter(Mandatory)] [string] $HomeDir,
        [string[]] $Secrets = @(),
        [Parameter(Mandatory)] [string] $Label
    )
    $homeFwd = $HomeDir.Replace('\', '/')
    $ok = ($Text -notmatch [regex]::Escape($HomeDir)) -and ($Text -notmatch [regex]::Escape($homeFwd))
    foreach ($s in $Secrets) {
        if ($Text -match [regex]::Escape($s)) { $ok = $false }
    }
    Assert-TestCondition $ok "$Label omits HomeRoot paths and secrets"
}

function Assert-JsonArrayProperty {
    param(
        [Parameter(Mandatory)] [string] $JsonText,
        [Parameter(Mandatory)] [string] $PropertyName,
        [Parameter(Mandatory)] [int] $ExpectedCount,
        [Parameter(Mandatory)] [string] $Label
    )
    $doc = [System.Text.Json.JsonDocument]::Parse($JsonText)
    try {
        $prop = $doc.RootElement.GetProperty($PropertyName)
        $isArray = ($prop.ValueKind -eq [System.Text.Json.JsonValueKind]::Array)
        $count = if ($isArray) { $prop.GetArrayLength() } else { -1 }
        Assert-TestCondition ($isArray -and ($count -eq $ExpectedCount)) "$Label ($PropertyName is JSON array of length $ExpectedCount)"
    }
    finally {
        $doc.Dispose()
    }
}

function Get-TreeSnapshot {
    param([Parameter(Mandatory)] [string] $Root)
    if (-not (Test-Path -LiteralPath $Root)) { return '' }
    $rows = @(Get-ChildItem -LiteralPath $Root -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $rel = [IO.Path]::GetRelativePath($Root, $_.FullName).Replace('\', '/')
        if ($_.PSIsContainer) {
            "D:$rel"
        }
        else {
            $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            "F:$rel`:$hash`:$($_.LastWriteTimeUtc.Ticks)"
        }
    })
    return ($rows -join "`n")
}

try {
    [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $null)
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    # -------------------------------------------------------------------------
    # 1. Real manifest, CLI parameter guards, and schema validation
    # -------------------------------------------------------------------------
    Write-Host '[real manifest and CLI parameter guards]'
    $missingHome = Join-Path $work 'missing-home'
    $r = Invoke-HermesPluginsProcess -Repo $RepoRoot -HomeDir $missingHome -Extra @('-Action', 'Status', '-Json')
    Assert-TestCondition ($r.Code -eq 0) 'real manifest Status -Json on absent Hermes home exits 0'
    $doc = [System.Text.Json.JsonDocument]::Parse($r.Out)
    try {
        $topKeys = @($doc.RootElement.EnumerateObject() | ForEach-Object Name | Sort-Object -CaseSensitive) -join ','
        Assert-TestCondition ($topKeys -ceq 'Action,ActiveProfile,AvailableProfiles,Items,PluginsRoot,Profile,Reason,SchemaVersion,State,Summary') 'frozen top-level JSON schema keys match exactly'
        $summaryKeys = @($doc.RootElement.GetProperty('Summary').EnumerateObject() | ForEach-Object Name | Sort-Object -CaseSensitive) -join ','
        Assert-TestCondition ($summaryKeys -ceq 'blocked,different,missing,unchanged,untracked') 'frozen Summary JSON keys match exactly'
    }
    finally {
        $doc.Dispose()
    }
    $missingObj = $r.Out | ConvertFrom-Json
    Assert-TestCondition ($missingObj.SchemaVersion -eq 1 -and $missingObj.Action -ceq 'Status' -and $missingObj.State -ceq 'not-installed' -and $missingObj.Reason -ceq 'hermes-home-missing' -and $missingObj.Profile -ceq 'default' -and $missingObj.PluginsRoot -ceq '%LOCALAPPDATA%/hermes/plugins') 'absent Hermes home returns not-installed with normalized PluginsRoot'
    Assert-JsonArrayProperty -JsonText $r.Out -PropertyName 'AvailableProfiles' -ExpectedCount 0 -Label 'not-installed AvailableProfiles'
    Assert-JsonArrayProperty -JsonText $r.Out -PropertyName 'Items' -ExpectedCount 0 -Label 'not-installed Items'
    Assert-NoLeakedPathsOrSecrets -Text $r.Out -HomeDir $missingHome -Label 'not-installed Status JSON'
    Assert-TestCondition (-not (Test-Path -LiteralPath $missingHome)) 'Status creates no home directories'

    # Reject mutating switches and invalid actions/profile names
    foreach ($badArgs in @(
        @{ Args = @('-DryRun'); Label = '-DryRun rejected (read-only script)' },
        @{ Args = @('-Apply'); Label = '-Apply rejected (read-only script)' },
        @{ Args = @('-Action', 'Deploy'); Label = 'non-Status -Action rejected' },
        @{ Args = @('-Profile', ''); Label = 'empty -Profile rejected' },
        @{ Args = @('-Profile', '   '); Label = 'whitespace -Profile rejected' },
        @{ Args = @('-Profile', 'Work'); Label = 'uppercase -Profile rejected' },
        @{ Args = @('-Profile', '../escape'); Label = 'path traversal -Profile rejected' },
        @{ Args = @('-Profile', 'a/b'); Label = 'slash in -Profile rejected' },
        @{ Args = @('-Profile', 'hermes'); Label = 'reserved profile hermes rejected' },
        @{ Args = @('-Profile', 'test'); Label = 'reserved profile test rejected' },
        @{ Args = @('-Profile', 'tmp'); Label = 'reserved profile tmp rejected' },
        @{ Args = @('-Profile', 'root'); Label = 'reserved profile root rejected' },
        @{ Args = @('-Profile', 'sudo'); Label = 'reserved profile sudo rejected' }
    )) {
        $res = Invoke-HermesPluginsProcess -Repo $RepoRoot -HomeDir $missingHome -Extra $badArgs.Args
        Assert-TestCondition ($res.Code -ne 0) $badArgs.Label
    }

    # Malformed manifest rejections
    Write-Host '[malformed plugins.psd1 rejections]'
    $badRepo = Join-Path $work 'bad-manifest-repo'
    New-Item -ItemType Directory -Path $badRepo -Force | Out-Null
    $r = Invoke-HermesPluginsInProcess -Repo $badRepo -HomeDir $missingHome -Params @{ Action = 'Status' }
    Assert-TestCondition ($r.Code -ne 0 -and $r.Out -match 'manifest not found') 'missing plugins.psd1 rejected'

    foreach ($bm in @(
        @{ Content = '@{ SchemaVersion = 2; Plugins = @() }'; Label = 'wrong SchemaVersion rejected' },
        @{ Content = '@{ SchemaVersion = 1; Plugins = @(); Extra = 1 }'; Label = 'extra top-level key rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = 'bad' }"; Label = 'non-array Plugins rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @('not-a-hashtable') }"; Label = 'non-hashtable entry rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok' }) }"; Label = 'entry missing Enabled rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'BadUpper'; Enabled = `$true }) }"; Label = 'uppercase plugin Name rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'dup'; Enabled = `$true }, @{ Name = 'dup'; Enabled = `$false }) }"; Label = 'duplicate plugin Name rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Unknown = 1 }) }"; Label = 'unknown entry key rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Source = 'C:\private\path' }) }"; Label = 'drive path in Source rejected' },
        @{ Content = ("@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Source = 'https://" + 'sampleuser' + ':' + 'sampleval' + "@example.com/repo' }) }"); Label = 'credentials in Source rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Provenance = 'drift' }) }"; Label = 'drift not allowed as declared Provenance' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Revision = 'not-hex!' }) }"; Label = 'non-hex Revision rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Key = 'a/../b' }) }"; Label = 'path traversal Key rejected' }
    )) {
        Set-FixturePluginsManifest -Repo $badRepo -Body $bm.Content
        $r = Invoke-HermesPluginsInProcess -Repo $badRepo -HomeDir $missingHome -Params @{ Action = 'Status' }
        Assert-TestCondition ($r.Code -ne 0) $bm.Label
    }

    # -------------------------------------------------------------------------
    # 2. Empty manifest: untracked flat + category plugins, skipped dirs,
    #    provenance (catalog/git/self-cloned/manual/drift), read-only invariance
    # -------------------------------------------------------------------------
    Write-Host '[empty manifest discovery, provenance, skipped dirs, read-only invariance]'
    $emptyRepo = Join-Path $work 'empty-manifest-repo'
    Set-FixturePluginsManifest -Repo $emptyRepo -Body '@{ SchemaVersion = 1; Plugins = @() }'

    $home1 = Join-Path $work 'home-untracked'
    $hermes1 = Join-Path $home1 'AppData\Local\hermes'
    $plugins1 = Join-Path $hermes1 'plugins'
    $shaA = '610da681bc9d1ce86b7ce600ace33d3e614d09c9'
    $shaB = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $shaC = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    $shaD = 'cccccccccccccccccccccccccccccccccccccccc'
    $shaE = 'dddddddddddddddddddddddddddddddddddddddd'
    $privateSentinel = 'PRIVATE-CONFIG-SENTINEL-9999'

    # config.yaml with unrelated private values that must never leak
    Set-TestFile (Join-Path $hermes1 'config.yaml') @"
model:
  default: some-test-model
provider_settings:
  private_value: "$privateSentinel"
plugins:
  enabled:
    - advanced-delegation
    - git-tracked
    - drifted-git
  disabled:
    - disabled-provider
  settings:
    private_note: "$privateSentinel"
"@

    # 1) Flat catalog plugin with matching .hermes-catalog.json and nested subdirs that must NOT be re-scanned
    Set-TestFile (Join-Path $plugins1 'advanced-delegation\plugin.yaml') @"
name: advanced-delegation
kind: standalone
version: 1.2.0
description: >
  Multi-line description with colon: value that must be ignored
  version: 9.9.9
"@
    Set-TestFile (Join-Path $plugins1 'advanced-delegation\.hermes-catalog.json') (@{
        catalog_name = 'advanced-delegation'
        repo         = 'https://github.com/NousResearch/hermes-official-plugins'
        sha          = $shaA
        tier         = 'official'
    } | ConvertTo-Json)
    Set-TestFile (Join-Path $plugins1 'advanced-delegation\dashboard\plugin.json') '{"name":"nested-inside-flat","version":"0.1.0"}'

    # 2) Depth-2 model-provider plugin (manual, auto-enabled)
    Set-TestFile (Join-Path $plugins1 'model-providers\commandcode-zdr\plugin.yaml') @"
name: commandcode-zdr
kind: model-provider
version: 1.0.0
"@

    # 3) Depth-2 model-provider plugin with .yml & inferred kind, explicitly disabled in config.yaml
    Set-TestFile (Join-Path $plugins1 'model-providers\disabled-provider\plugin.yml') @"
name: disabled-provider
version: 0.9.0
"@

    # 4) Git-tracked plugin via .install-metadata.json (no catalog block) + matching .git loose ref
    Set-TestFile (Join-Path $plugins1 'git-tracked\plugin.json') '{"name":"git-tracked","version":"2.1.0","kind":"standalone"}'
    Set-TestFile (Join-Path $plugins1 'git-tracked\.git\HEAD') "ref: refs/heads/main`n"
    Set-TestFile (Join-Path $plugins1 'git-tracked\.git\refs\heads\main') "$shaB`n"
    Set-TestFile (Join-Path $plugins1 'git-tracked\.git\config') "[remote `"origin`"]`n`turl = https://github.com/example/git-tracked.git`n"

    # 5) Self-cloned plugin (no metadata entry, .git packed-refs + credential-bearing remote URL that must be sanitized)
    $fixtureCredUser = 'fixtureuser'
    $fixtureCredVal = 'fixturecred9999'
    $fixtureCredUrl = 'https://' + $fixtureCredUser + ':' + $fixtureCredVal + '@github.com/example/self-cloned.git'
    Set-TestFile (Join-Path $plugins1 'self-cloned-plug\plugin.yaml') "name: self-cloned-plug`nversion: 0.5.0`n"
    Set-TestFile (Join-Path $plugins1 'self-cloned-plug\.git\HEAD') "ref: refs/heads/release`n"
    Set-TestFile (Join-Path $plugins1 'self-cloned-plug\.git\packed-refs') "# pack-refs`n$shaC refs/heads/release`n"
    Set-TestFile (Join-Path $plugins1 'self-cloned-plug\.git\config') "[remote `"origin`"]`n`turl = $fixtureCredUrl`n"

    # 6) Drifted plugin (.install-metadata.json records shaD, live .git detached HEAD is shaE)
    Set-TestFile (Join-Path $plugins1 'drifted-git\plugin.yaml') "name: drifted-git`nversion: 1.1.0`n"
    Set-TestFile (Join-Path $plugins1 'drifted-git\.git\HEAD') "$shaE`n"

    # 7) Drifted catalog plugin (catalog stamp exists without metadata row)
    Set-TestFile (Join-Path $plugins1 'orphan-catalog\plugin.yaml') "name: orphan-catalog`nversion: 0.2.0`n"
    Set-TestFile (Join-Path $plugins1 'orphan-catalog\.hermes-catalog.json') (@{ sha = $shaD; tier = 'community' } | ConvertTo-Json)

    # Skipped directories: __*__ and foreign-harness dirs
    Set-TestFile (Join-Path $plugins1 '__pycache__\fake\plugin.yaml') "name: bad-pycache`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $plugins1 '.hidden-dir\plugin.yaml') "name: bad-hidden`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $plugins1 'foreign-repo\.cursor-plugin\plugin.json') '{"name":"bad-cursor","version":"1.0.0"}'
    Set-TestFile (Join-Path $plugins1 'foreign-repo\.codex-plugin\plugin.json') '{"name":"bad-codex","version":"1.0.0"}'
    Set-TestFile (Join-Path $plugins1 'cursor-plugin\plugin.yaml') "name: bad-non-dot-cursor`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $plugins1 'node_modules\some-pkg\plugin.json') '{"name":"bad-node","version":"1.0.0"}'

    Set-TestFile (Join-Path $plugins1 '.install-metadata.json') (@{
        'advanced-delegation' = @{
            catalog  = @{
                name = 'advanced-delegation'
                pin  = $shaA
                repo = 'https://github.com/NousResearch/hermes-official-plugins'
                sha  = $shaA
                tier = 'official'
            }
            pinned   = $true
            revision = $shaA
            source   = 'https://github.com/NousResearch/hermes-official-plugins#advanced-delegation'
        }
        'git-tracked'         = @{
            revision = $shaB
            source   = 'https://github.com/example/git-tracked.git'
        }
        'drifted-git'         = @{
            revision = $shaD
            source   = 'https://github.com/example/drifted-git.git'
        }
    } | ConvertTo-Json -Depth 6)

    $snapBefore = Get-TreeSnapshot -Root $home1
    $jsonOutFile = Join-Path $work 'reports\untracked-report.json'
    $rJson = Invoke-HermesPluginsProcess -Repo $emptyRepo -HomeDir $home1 -Extra @('-Json', '-JsonPath', $jsonOutFile)
    Assert-TestCondition ($rJson.Code -eq 0) 'empty manifest Status -Json exits 0'
    $rConsole = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $home1 -Params @{ Action = 'Status' }
    Assert-TestCondition ($rConsole.Code -eq 0) 'empty manifest console Status exits 0'
    $snapAfter = Get-TreeSnapshot -Root $home1
    Assert-TestCondition ($snapBefore -ceq $snapAfter) 'read-only invariance: zero files created or modified in mock Hermes home'

    Assert-NoLeakedPathsOrSecrets -Text $rJson.Out -HomeDir $home1 -Secrets @($privateSentinel, $fixtureCredVal, ($fixtureCredUser + ':')) -Label 'untracked Status JSON'
    Assert-NoLeakedPathsOrSecrets -Text $rConsole.Out -HomeDir $home1 -Secrets @($privateSentinel, $fixtureCredVal, ($fixtureCredUser + ':')) -Label 'untracked Status console'
    Assert-TestCondition (Test-Path -LiteralPath $jsonOutFile -PathType Leaf) '-JsonPath report written cleanly'
    Assert-JsonArrayProperty -JsonText $rJson.Out -PropertyName 'AvailableProfiles' -ExpectedCount 1 -Label 'default-only AvailableProfiles'
    Assert-JsonArrayProperty -JsonText $rJson.Out -PropertyName 'Items' -ExpectedCount 7 -Label '7 discovered non-bundled plugins'

    $parsed1 = $rJson.Out | ConvertFrom-Json
    Assert-TestCondition ($parsed1.State -ceq 'checked' -and $parsed1.Summary.untracked -eq 7 -and $parsed1.Summary.blocked -eq 0) 'all 7 live non-bundled plugins reported untracked; skipped/nested dirs excluded'

    # Verify frozen item schema keys on first item
    $doc1 = [System.Text.Json.JsonDocument]::Parse($rJson.Out)
    try {
        $itemKeys = @($doc1.RootElement.GetProperty('Items')[0].EnumerateObject() | ForEach-Object Name | Sort-Object -CaseSensitive) -join ','
        Assert-TestCondition ($itemKeys -ceq 'Action,Declared,Enabled,Key,Kind,Name,Provenance,Reason,Revision,Source,Version') 'frozen Item JSON keys match exactly'
    }
    finally {
        $doc1.Dispose()
    }

    $byName = @{}
    foreach ($it in @($parsed1.Items)) { $byName[$it.Name] = $it }
    Assert-TestCondition ($byName['advanced-delegation'].Key -ceq 'advanced-delegation' -and $byName['advanced-delegation'].Kind -ceq 'standalone' -and $byName['advanced-delegation'].Version -ceq '1.2.0' -and $byName['advanced-delegation'].Provenance -ceq 'catalog' -and $byName['advanced-delegation'].Source -ceq 'catalog:official' -and $byName['advanced-delegation'].Revision -ceq $shaA -and $byName['advanced-delegation'].Enabled -eq $true -and $byName['advanced-delegation'].Declared -eq $false) 'flat catalog plugin metadata, provenance, and enabled state match'
    Assert-TestCondition ($byName['commandcode-zdr'].Key -ceq 'model-providers/commandcode-zdr' -and $byName['commandcode-zdr'].Kind -ceq 'model-provider' -and $byName['commandcode-zdr'].Version -ceq '1.0.0' -and $byName['commandcode-zdr'].Provenance -ceq 'manual' -and $byName['commandcode-zdr'].Source -ceq 'user' -and $null -eq $byName['commandcode-zdr'].Revision -and $byName['commandcode-zdr'].Enabled -eq $true) 'depth-2 model-provider plugin auto-enabled with manual provenance'
    Assert-TestCondition ($byName['disabled-provider'].Kind -ceq 'model-provider' -and $byName['disabled-provider'].Enabled -eq $false) 'model-provider listed in plugins.disabled reports Enabled=$false'
    Assert-TestCondition ($byName['git-tracked'].Provenance -ceq 'git' -and $byName['git-tracked'].Source -ceq 'https://github.com/example/git-tracked.git' -and $byName['git-tracked'].Revision -ceq $shaB -and $byName['git-tracked'].Enabled -eq $true) 'git-tracked plugin via .install-metadata.json + plugin.json parsed accurately'
    Assert-TestCondition ($byName['self-cloned-plug'].Provenance -ceq 'self-cloned' -and $byName['self-cloned-plug'].Source -ceq 'https://github.com/example/self-cloned.git' -and $byName['self-cloned-plug'].Revision -ceq $shaC -and $byName['self-cloned-plug'].Enabled -eq $false) 'self-cloned plugin reads packed-refs, strips remote URL credentials, and defaults standalone Enabled=$false'
    Assert-TestCondition ($byName['drifted-git'].Provenance -ceq 'drift' -and $byName['drifted-git'].Revision -ceq $shaE -and $byName['drifted-git'].Reason -match 'provenance-drift') 'metadata/git HEAD divergence classified as drift'
    Assert-TestCondition ($byName['orphan-catalog'].Provenance -ceq 'drift' -and $byName['orphan-catalog'].Source -ceq 'catalog:community') 'catalog stamp without metadata row classified as drift'

    # -------------------------------------------------------------------------
    # 3. Single-item & zero-item JSON array serialization
    # -------------------------------------------------------------------------
    Write-Host '[JSON array serialization for 0 and 1 items]'
    $homeZero = Join-Path $work 'home-zero'
    New-Item -ItemType Directory -Path (Join-Path $homeZero 'AppData\Local\hermes') -Force | Out-Null
    $r0 = Invoke-HermesPluginsProcess -Repo $emptyRepo -HomeDir $homeZero -Extra @('-Json')
    Assert-TestCondition ($r0.Code -eq 0 -and ($r0.Out | ConvertFrom-Json).State -ceq 'checked') 'installed Hermes without plugins/ dir returns State=checked'
    Assert-JsonArrayProperty -JsonText $r0.Out -PropertyName 'Items' -ExpectedCount 0 -Label '0 live plugins'
    Assert-JsonArrayProperty -JsonText $r0.Out -PropertyName 'AvailableProfiles' -ExpectedCount 1 -Label '1 available profile'

    $homeOne = Join-Path $work 'home-one'
    Set-TestFile (Join-Path $homeOne 'AppData\Local\hermes\plugins\solo-plug\plugin.yaml') "name: solo-plug`nversion: 1.0.0`n"
    $r1 = Invoke-HermesPluginsProcess -Repo $emptyRepo -HomeDir $homeOne -Extra @('-Json')
    Assert-TestCondition ($r1.Code -eq 0) 'single-plugin Status -Json exits 0'
    Assert-JsonArrayProperty -JsonText $r1.Out -PropertyName 'Items' -ExpectedCount 1 -Label '1 live plugin serialized as JSON array'
    Assert-JsonArrayProperty -JsonText $r1.Out -PropertyName 'AvailableProfiles' -ExpectedCount 1 -Label '1 profile serialized as JSON array'

    # -------------------------------------------------------------------------
    # 4. config.yaml conflict -> blocked, flow syntax, invalid config/metadata
    # -------------------------------------------------------------------------
    Write-Host '[config.yaml enable/disable conflict and malformed config/metadata]'
    $homeConflict = Join-Path $work 'home-conflict'
    $hermesConflict = Join-Path $homeConflict 'AppData\Local\hermes'
    Set-TestFile (Join-Path $hermesConflict 'plugins\both-plug\plugin.yaml') "name: both-plug`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $hermesConflict 'plugins\flow-plug\plugin.yaml') "name: flow-plug`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $hermesConflict 'config.yaml') @"
plugins: { enabled: [both-plug, flow-plug, ghost-conflict], disabled: [both-plug, ghost-conflict] }
"@
    $rConf = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeConflict -Params @{ Json = $true }
    Assert-TestCondition ($rConf.Code -eq 0) 'config conflict returns structured JSON'
    $confObj = $rConf.Out | ConvertFrom-Json
    Assert-TestCondition ($confObj.State -ceq 'checked' -and $confObj.Summary.blocked -eq 2 -and $confObj.Summary.untracked -eq 1) 'conflicting enabled+disabled entries (live and ghost) marked blocked'
    $confMap = @{}
    foreach ($it in @($confObj.Items)) { $confMap[$it.Name] = $it }
    Assert-TestCondition ($confMap['both-plug'].Action -ceq 'blocked' -and $confMap['both-plug'].Reason -ceq 'hermes-plugin-enable-disable-conflict' -and $null -eq $confMap['both-plug'].Enabled) 'live conflict item blocked with null Enabled'
    Assert-TestCondition ($confMap['ghost-conflict'].Action -ceq 'blocked' -and $confMap['ghost-conflict'].Reason -ceq 'hermes-plugin-enable-disable-conflict') 'ghost conflict item surfaced as blocked'
    Assert-TestCondition ($confMap['flow-plug'].Action -ceq 'untracked' -and $confMap['flow-plug'].Enabled -eq $true) 'flow mapping config.yaml enables non-conflicting plugin'

    # Malformed config.yaml -> top-level blocked without leaking raw config content
    $homeBadCfg = Join-Path $work 'home-bad-config'
    Set-TestFile (Join-Path $homeBadCfg 'AppData\Local\hermes\config.yaml') "private_value: `"$privateSentinel`"`nplugins:`n  enabled: not-a-list`n"
    $rBadCfg = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeBadCfg -Params @{ Json = $true }
    $badCfgObj = $rBadCfg.Out | ConvertFrom-Json
    Assert-TestCondition ($rBadCfg.Code -eq 0 -and $badCfgObj.State -ceq 'blocked' -and $badCfgObj.Reason -ceq 'hermes-plugins-config-invalid') 'malformed config.yaml plugins section fails closed'
    Assert-NoLeakedPathsOrSecrets -Text $rBadCfg.Out -HomeDir $homeBadCfg -Secrets @($privateSentinel) -Label 'malformed config.yaml blocked JSON'

    # Malformed .install-metadata.json -> top-level blocked
    $homeBadMeta = Join-Path $work 'home-bad-meta'
    Set-TestFile (Join-Path $homeBadMeta 'AppData\Local\hermes\plugins\.install-metadata.json') '{ broken json'
    $rBadMeta = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeBadMeta -Params @{ Json = $true }
    $badMetaObj = $rBadMeta.Out | ConvertFrom-Json
    Assert-TestCondition ($rBadMeta.Code -eq 0 -and $badMetaObj.State -ceq 'blocked' -and $badMetaObj.Reason -ceq 'hermes-plugins-metadata-invalid') 'malformed .install-metadata.json fails closed'

    # -------------------------------------------------------------------------
    # 5. Declared plugins: unchanged, different, missing, duplicate/invalid blocked
    # -------------------------------------------------------------------------
    Write-Host '[declared plugin comparison: unchanged, different, missing, blocked]'
    $declRepo = Join-Path $work 'declared-repo'
    Set-FixturePluginsManifest -Repo $declRepo -Body @"
@{
    SchemaVersion = 1
    Plugins       = @(
        @{
            Name       = 'advanced-delegation'
            Key        = 'advanced-delegation'
            Kind       = 'standalone'
            Source     = 'catalog:official'
            Provenance = 'catalog'
            Version    = '1.2.0'
            Revision   = '610da681'
            Enabled    = `$true
        },
        @{
            Name       = 'version-drifted'
            Kind       = 'standalone'
            Version    = '2.0.0'
            Enabled    = `$true
        },
        @{
            Name       = 'missing-plug'
            Kind       = 'standalone'
            Source     = 'catalog:official'
            Enabled    = `$true
        },
        @{
            Name       = 'provenance-drifted'
            Provenance = 'catalog'
            Revision   = 'ANY'
            Enabled    = `$true
        }
    )
}
"@

    $homeDecl = Join-Path $work 'home-declared'
    $hermesDecl = Join-Path $homeDecl 'AppData\Local\hermes'
    $pluginsDecl = Join-Path $hermesDecl 'plugins'
    Set-TestFile (Join-Path $hermesDecl 'config.yaml') @"
plugins:
  enabled:
  - advanced-delegation
  - provenance-drifted
  disabled: []
"@
    Set-TestFile (Join-Path $pluginsDecl 'advanced-delegation\plugin.yaml') "name: advanced-delegation`nkind: standalone`nversion: 1.2.0`n"
    Set-TestFile (Join-Path $pluginsDecl 'version-drifted\plugin.yaml') "name: version-drifted`nkind: standalone`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsDecl 'provenance-drifted\plugin.yaml') "name: provenance-drifted`nkind: standalone`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsDecl 'provenance-drifted\.hermes-catalog.json') (@{ sha = $shaB; tier = 'official' } | ConvertTo-Json)
    Set-TestFile (Join-Path $pluginsDecl 'extra-untracked\plugin.yaml') "name: extra-untracked`nversion: 0.1.0`n"
    Set-TestFile (Join-Path $pluginsDecl 'broken-manifest\plugin.yaml') "not valid yaml without colon`n"
    Set-TestFile (Join-Path $pluginsDecl 'dup-a\plugin.yaml') "name: dup-name`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsDecl 'cat\dup-b\plugin.yaml') "name: dup-name`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsDecl '.install-metadata.json') (@{
        'advanced-delegation' = @{ catalog = @{ tier = 'official'; sha = $shaA }; revision = $shaA }
        'provenance-drifted'  = @{ catalog = @{ tier = 'official'; sha = $shaA }; revision = $shaA }
    } | ConvertTo-Json -Depth 6)

    $rDecl = Invoke-HermesPluginsInProcess -Repo $declRepo -HomeDir $homeDecl -Params @{ Json = $true }
    Assert-TestCondition ($rDecl.Code -eq 0) 'declared comparison Status -Json exits 0'
    $declObj = $rDecl.Out | ConvertFrom-Json
    Assert-TestCondition ($declObj.Summary.unchanged -eq 1 -and $declObj.Summary.different -eq 2 -and $declObj.Summary.missing -eq 1 -and $declObj.Summary.untracked -eq 1 -and $declObj.Summary.blocked -eq 3) 'declared summary counts match unchanged=1, different=2, missing=1, untracked=1, blocked=3'
    $declMap = @{}
    foreach ($it in @($declObj.Items)) {
        $k = if ($it.Key) { "$($it.Name)|$($it.Key)" } else { $it.Name }
        $declMap[$k] = $it
    }
    Assert-TestCondition ($declMap['advanced-delegation|advanced-delegation'].Action -ceq 'unchanged' -and $declMap['advanced-delegation|advanced-delegation'].Declared -eq $true -and $null -eq $declMap['advanced-delegation|advanced-delegation'].Reason) 'matching declared plugin (with short SHA prefix) is unchanged'
    Assert-TestCondition ($declMap['version-drifted|version-drifted'].Action -ceq 'different' -and $declMap['version-drifted|version-drifted'].Reason -match 'version-mismatch' -and $declMap['version-drifted|version-drifted'].Reason -match 'enabled-mismatch') 'version + enabled mismatch reports different'
    Assert-TestCondition ($declMap['provenance-drifted|provenance-drifted'].Action -ceq 'different' -and $declMap['provenance-drifted|provenance-drifted'].Reason -match 'provenance-drift' -and $declMap['provenance-drifted|provenance-drifted'].Provenance -ceq 'drift') 'catalog stamp vs metadata mismatch reports different with provenance-drift'
    Assert-TestCondition ($declMap['missing-plug'].Action -ceq 'missing' -and $declMap['missing-plug'].Declared -eq $true -and $null -eq $declMap['missing-plug'].Enabled) 'absent declared plugin reports missing'
    Assert-TestCondition ($declMap['broken-manifest|broken-manifest'].Action -ceq 'blocked' -and $declMap['broken-manifest|broken-manifest'].Reason -ceq 'hermes-plugin-manifest-invalid') 'malformed live plugin.yaml reports blocked'
    Assert-TestCondition ($declMap['dup-name|dup-a'].Action -ceq 'blocked' -and $declMap['dup-name|cat/dup-b'].Action -ceq 'blocked' -and $declMap['dup-name|dup-a'].Reason -ceq 'hermes-plugin-duplicate-name') 'duplicate live plugin names report blocked'

    # -------------------------------------------------------------------------
    # 6. Multi-profile contract: valid, missing, tombstone, ghost, active_profile
    # -------------------------------------------------------------------------
    Write-Host '[multi-profile contract and sticky active_profile guards]'
    $homeProf = Join-Path $work 'home-profiles'
    $hermesProf = Join-Path $homeProf 'AppData\Local\hermes'
    Set-TestFile (Join-Path $hermesProf 'plugins\default-only\plugin.yaml') "name: default-only`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $hermesProf 'profiles\work\config.yaml') "plugins:`n  enabled: [work-only]`n"
    Set-TestFile (Join-Path $hermesProf 'profiles\work\plugins\work-only\plugin.yaml') "name: work-only`nversion: 2.0.0`n"
    Set-TestFile (Join-Path $hermesProf 'profiles\dev\SOUL.md') "# dev profile`n"
    New-Item -ItemType Directory -Path (Join-Path $hermesProf 'profiles\ghost-dir') -Force | Out-Null
    Set-TestFile (Join-Path $hermesProf 'profiles\deleted-still-here\config.yaml') "plugins: {}`n"
    Set-TestFile (Join-Path $hermesProf 'profiles\.deleted\deleted-still-here') "tombstone`n"
    Set-TestFile (Join-Path $hermesProf 'profiles\.deleted\deleted-gone') "tombstone`n"

    # Explicit -Profile work
    $rWork = Invoke-HermesPluginsProcess -Repo $emptyRepo -HomeDir $homeProf -Extra @('-Profile', 'work', '-Json')
    Assert-TestCondition ($rWork.Code -eq 0) 'explicit -Profile work exits 0'
    $workObj = $rWork.Out | ConvertFrom-Json
    Assert-TestCondition ($workObj.State -ceq 'checked' -and $workObj.Profile -ceq 'work' -and $workObj.ActiveProfile -ceq 'default' -and $workObj.PluginsRoot -ceq '%LOCALAPPDATA%/hermes/profiles/work/plugins') 'named profile resolves profile-scoped PluginsRoot and ActiveProfile'
    Assert-JsonArrayProperty -JsonText $rWork.Out -PropertyName 'AvailableProfiles' -ExpectedCount 3 -Label 'live profiles exclude ghost and tombstoned'
    Assert-TestCondition ((@($workObj.AvailableProfiles) -join ',') -ceq 'default,dev,work') 'AvailableProfiles lists default,dev,work in sorted order'
    Assert-TestCondition ((@($workObj.Items).Count -eq 1) -and ($workObj.Items[0].Name -ceq 'work-only') -and ($workObj.Items[0].Enabled -eq $true)) 'named profile isolates its own plugins from default'
    Assert-NoLeakedPathsOrSecrets -Text $rWork.Out -HomeDir $homeProf -Label 'named profile JSON'

    # Sticky active_profile = work: omitted -Profile blocks, explicit -Profile default/work overrides
    Set-TestFile (Join-Path $hermesProf 'active_profile') "work`n"
    $rOmit = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Json = $true }
    $omitObj = $rOmit.Out | ConvertFrom-Json
    Assert-TestCondition ($rOmit.Code -eq 0 -and $omitObj.State -ceq 'blocked' -and $omitObj.Reason -ceq 'hermes-non-default-active-profile' -and $omitObj.Profile -ceq 'default' -and $omitObj.ActiveProfile -ceq 'work') 'omitted -Profile blocks when active_profile != default'

    $rExpDef = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'default'; Json = $true }
    $expDefObj = $rExpDef.Out | ConvertFrom-Json
    Assert-TestCondition ($rExpDef.Code -eq 0 -and $expDefObj.State -ceq 'checked' -and $expDefObj.Profile -ceq 'default' -and $expDefObj.ActiveProfile -ceq 'work' -and $expDefObj.Items[0].Name -ceq 'default-only') 'explicit -Profile default overrides sticky active_profile'

    $rExpWork = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
    $expWorkObj = $rExpWork.Out | ConvertFrom-Json
    Assert-TestCondition ($rExpWork.Code -eq 0 -and $expWorkObj.State -ceq 'checked' -and $expWorkObj.Profile -ceq 'work' -and $expWorkObj.ActiveProfile -ceq 'work') 'explicit -Profile work overrides sticky active_profile'
    Remove-Item -LiteralPath (Join-Path $hermesProf 'active_profile') -Force

    # Missing named profile -> not-installed
    $rMissProf = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'no-such-profile'; Json = $true }
    $missProfObj = $rMissProf.Out | ConvertFrom-Json
    Assert-TestCondition ($rMissProf.Code -eq 0 -and $missProfObj.State -ceq 'not-installed' -and $missProfObj.Reason -ceq 'hermes-profile-not-found') 'missing named profile returns not-installed'
    Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $hermesProf 'profiles\no-such-profile'))) 'missing named profile is never created'

    # Tombstone profile (both present and absent dir) -> blocked
    foreach ($delName in @('deleted-still-here', 'deleted-gone')) {
        $rDel = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = $delName; Json = $true }
        $delObj = $rDel.Out | ConvertFrom-Json
        Assert-TestCondition ($rDel.Code -eq 0 -and $delObj.State -ceq 'blocked' -and $delObj.Reason -ceq 'hermes-profile-deleted') "tombstoned profile '$delName' returns blocked"
    }

    # Ghost profile lacking identity markers -> blocked
    $rGhost = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'ghost-dir'; Json = $true }
    $ghostObj = $rGhost.Out | ConvertFrom-Json
    Assert-TestCondition ($rGhost.Code -eq 0 -and $ghostObj.State -ceq 'blocked' -and $ghostObj.Reason -ceq 'hermes-profile-no-identity') 'ghost profile lacking identity markers returns blocked'

    # -------------------------------------------------------------------------
    # 7. Environment overrides & reparse point fail-closed guards
    # -------------------------------------------------------------------------
    Write-Host '[env overrides and reparse point fail-closed guards]'
    try {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $work 'other-hermes'))
        $rEnv1 = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
        $e1 = $rEnv1.Out | ConvertFrom-Json
        Assert-TestCondition ($rEnv1.Code -eq 0 -and $e1.State -ceq 'blocked' -and $e1.Reason -ceq 'hermes-home-override-unsupported') 'mismatched HERMES_HOME blocks even with explicit -Profile'

        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $homeProf 'AppData\Local\..\Local\hermes'))
        $rEnvTrav = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
        $eTrav = $rEnvTrav.Out | ConvertFrom-Json
        Assert-TestCondition ($rEnvTrav.Code -eq 0 -and $eTrav.State -ceq 'blocked' -and $eTrav.Reason -ceq 'hermes-home-override-unsupported') 'traversal HERMES_HOME blocks fail-closed'

        [Environment]::SetEnvironmentVariable('HERMES_HOME', (Join-Path $homeProf 'AppData\Local\hermes\'))
        $rEnvOk = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
        Assert-TestCondition ($rEnvOk.Code -eq 0 -and ($rEnvOk.Out | ConvertFrom-Json).State -ceq 'checked') 'exact default HERMES_HOME is allowed'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    }

    try {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', '-canary')
        $rEnv2 = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
        $e2 = $rEnv2.Out | ConvertFrom-Json
        Assert-TestCondition ($rEnv2.Code -eq 0 -and $e2.State -ceq 'blocked' -and $e2.Reason -ceq 'hermes-data-dir-suffix-unsupported') 'non-empty HERMES_DATA_DIR_SUFFIX blocks even with explicit -Profile'
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $null)
    }

    # Reparse point tests (junctions on default root, profiles, .deleted, profiles/<p>, plugins, plugin dir, category dir, .git)
    $juncTarget = Join-Path $work 'junc-outside'
    Set-TestFile (Join-Path $juncTarget 'plugin.yaml') "name: outside`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $juncTarget 'config.yaml') "plugins: {}`n"

    $reparseCases = @(
        @{ Name = 'default-root'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'profiles-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\profiles') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'deleted-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes\profiles') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\profiles\.deleted') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'named-profile-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes\profiles') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\profiles\linked') -Target $juncTarget | Out-Null }; Params = @{ Profile = 'linked'; Json = $true } },
        @{ Name = 'plugins-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\plugins') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'flat-plugin-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes\plugins') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\plugins\junc-plug') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'depth2-plugin-dir'; Setup = { param($h) New-Item -ItemType Directory -Path (Join-Path $h 'AppData\Local\hermes\plugins\model-providers') -Force | Out-Null; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\plugins\model-providers\junc-prov') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } },
        @{ Name = 'plugin-git-dir'; Setup = { param($h) Set-TestFile (Join-Path $h 'AppData\Local\hermes\plugins\git-junc\plugin.yaml') "name: git-junc`nversion: 1.0.0`n"; New-Item -ItemType Junction -Path (Join-Path $h 'AppData\Local\hermes\plugins\git-junc\.git') -Target $juncTarget | Out-Null }; Params = @{ Json = $true } }
    )
    foreach ($rc in $reparseCases) {
        $rHome = Join-Path $work ("reparse-" + $rc.Name)
        & $rc.Setup $rHome
        $res = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $rHome -Params $rc.Params
        $robj = $res.Out | ConvertFrom-Json
        Assert-TestCondition ($res.Code -eq 0 -and $robj.State -ceq 'blocked' -and $robj.Reason -ceq 'reparse-point-refused') "reparse point at $($rc.Name) fails closed"
    }

    # -------------------------------------------------------------------------
    # 8. Security regressions: trailing-newline / collation bypass, HERMES_HOME
    #    segment edge cases, single-token / SCP / query / live-metadata sanitization
    # -------------------------------------------------------------------------
    Write-Host '[security regressions: regex anchoring, ordinal collation, HERMES_HOME, sanitization]'
    . $pluginsScript

    Assert-TestCondition (-not (Test-HermesPluginProfileName -Name "hermes`n")) 'trailing newline reserved profile hermes rejected'
    Assert-TestCondition (-not (Test-HermesPluginProfileName -Name "root`n")) 'trailing newline reserved profile root rejected'
    Assert-TestCondition (-not (Test-HermesPluginProfileName -Name "work`n")) 'trailing newline named profile work rejected'
    Assert-TestCondition (-not (Test-HermesPluginProfileName -Name ('default' + [char]0x200B) -AllowDefault)) 'zero-width char default profile rejected'
    Assert-TestCondition (-not (Test-HermesPluginProfileName -Name ('defa' + [char]0x00AD + 'ult') -AllowDefault)) 'soft-hyphen default profile rejected'

    # Declared manifest single-token URL auth, SCP creds, query params, and trailing newlines
    $singleAuthUrl = 'https://' + 'sampleval999' + '@github.com/example/repo.git'
    $scpCredUrl = 'sampleuser' + ':' + 'sampleval999' + '@github.com:example/repo.git'
    $queryUrl = 'https://github.com/example/repo.git?ref=main'
    foreach ($secCase in @(
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Source = '$singleAuthUrl' }) }"; Label = 'single-token URL auth in declared Source rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Source = '$scpCredUrl' }) }"; Label = 'SCP credentials in declared Source rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Source = '$queryUrl' }) }"; Label = 'URL query string in declared Source rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = `"ok`n`"; Enabled = `$true }) }"; Label = 'trailing newline in declared Name rejected' },
        @{ Content = "@{ SchemaVersion = 1; Plugins = @(@{ Name = 'ok'; Enabled = `$true; Revision = `"abcdef1`n`" }) }"; Label = 'trailing newline in declared Revision rejected' }
    )) {
        Set-FixturePluginsManifest -Repo $badRepo -Body $secCase.Content
        $rSec = Invoke-HermesPluginsInProcess -Repo $badRepo -HomeDir $missingHome -Params @{ Action = 'Status' }
        Assert-TestCondition ($rSec.Code -ne 0) $secCase.Label
    }

    # Format-HermesPluginSafeSource strips single-token URL auth, SCP creds, and ?query/#fragment
    Assert-TestCondition ((Format-HermesPluginSafeSource ($singleAuthUrl + '?x=1#frag')) -ceq 'https://github.com/example/repo.git') 'Format-HermesPluginSafeSource strips single-token auth, query, and fragment'
    Assert-TestCondition ((Format-HermesPluginSafeSource ($scpCredUrl + '?x=1')) -ceq 'github.com:example/repo.git') 'Format-HermesPluginSafeSource strips SCP credentials and query'
    Assert-TestCondition ((Format-HermesPluginSafeSource 'git@github.com:example/repo.git') -ceq 'git@github.com:example/repo.git') 'Format-HermesPluginSafeSource preserves clean git@ SCP remote'

    # HERMES_HOME bypass cases: interior dot segment, trailing dot, zero-width char, soft hyphen, relative, whitespace
    $zwsp = [string][char]0x200B
    $shy = [string][char]0x00AD
    try {
        foreach ($badHomeCase in @(
            @{ Val = (Join-Path $homeProf 'AppData\Local.\hermes'); Label = 'interior trailing-dot segment in HERMES_HOME blocks' },
            @{ Val = (Join-Path $homeProf 'AppData\Local\hermes.'); Label = 'final trailing-dot segment in HERMES_HOME blocks' },
            @{ Val = (Join-Path $homeProf ("AppData\Local\" + $zwsp + 'hermes')); Label = 'zero-width char in HERMES_HOME blocks' },
            @{ Val = (Join-Path $homeProf ("AppData\Local\her" + $shy + 'mes')); Label = 'soft hyphen in HERMES_HOME blocks' },
            @{ Val = 'AppData\Local\hermes'; Label = 'relative HERMES_HOME blocks' },
            @{ Val = ((Join-Path $homeProf 'AppData\Local\hermes') + ' '); Label = 'trailing whitespace in HERMES_HOME blocks' }
        )) {
            [Environment]::SetEnvironmentVariable('HERMES_HOME', $badHomeCase.Val)
            $rBadH = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeProf -Params @{ Profile = 'work'; Json = $true }
            $badHObj = $rBadH.Out | ConvertFrom-Json
            Assert-TestCondition ($rBadH.Code -eq 0 -and $badHObj.State -ceq 'blocked' -and $badHObj.Reason -ceq 'hermes-home-override-unsupported') $badHomeCase.Label
        }
    }
    finally {
        [Environment]::SetEnvironmentVariable('HERMES_HOME', $null)
    }

    # Untrusted live manifest version/kind and catalog tier sanitization
    $homeUntrusted = Join-Path $work 'home-untrusted-meta'
    $pluginsUntrusted = Join-Path $homeUntrusted 'AppData\Local\hermes\plugins'
    Set-TestFile (Join-Path $pluginsUntrusted 'bad-ver\plugin.yaml') "name: bad-ver`nversion: `"C:\\private\\leak`"`n"
    Set-TestFile (Join-Path $pluginsUntrusted 'bad-kind\plugin.yaml') "name: bad-kind`nkind: `"bad kind!`"`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsUntrusted 'bad-tier\plugin.yaml') "name: bad-tier`nversion: 1.0.0`n"
    Set-TestFile (Join-Path $pluginsUntrusted '.install-metadata.json') (@{
        'bad-tier' = @{
            catalog  = @{ tier = "official`nC:\private\leak"; sha = $shaA }
            revision = $shaA
        }
    } | ConvertTo-Json -Depth 6)
    $rUnt = Invoke-HermesPluginsInProcess -Repo $emptyRepo -HomeDir $homeUntrusted -Params @{ Json = $true }
    Assert-TestCondition ($rUnt.Code -eq 0) 'untrusted live metadata Status -Json exits 0'
    Assert-TestCondition ($rUnt.Out -notmatch 'C:\\\\private') 'untrusted live version/tier private paths are never echoed'
    $untObj = $rUnt.Out | ConvertFrom-Json
    $untMap = @{}
    foreach ($it in @($untObj.Items)) { $untMap[$it.Name] = $it }
    Assert-TestCondition ($untMap['bad-ver'].Action -ceq 'blocked' -and $untMap['bad-ver'].Reason -ceq 'hermes-plugin-manifest-invalid') 'unsafe live plugin version fails closed as blocked'
    Assert-TestCondition ($untMap['bad-kind'].Action -ceq 'blocked' -and $untMap['bad-kind'].Reason -ceq 'hermes-plugin-manifest-invalid') 'unsafe live plugin kind fails closed as blocked'
    Assert-TestCondition ($untMap['bad-tier'].Action -ceq 'untracked' -and $untMap['bad-tier'].Source -ceq 'catalog') 'unsafe catalog tier falls back cleanly to catalog'

    Write-Host 'hermes plugins tests: PASS'
}
finally {
    [Environment]::SetEnvironmentVariable('HERMES_HOME', $savedHermesHome)
    [Environment]::SetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX', $savedHermesSuffix)
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
