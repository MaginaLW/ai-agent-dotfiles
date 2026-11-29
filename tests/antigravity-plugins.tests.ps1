#requires -Version 7.0
[CmdletBinding()]
param([string] $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$suiteRepo = (Resolve-Path -LiteralPath $RepoRoot).Path
. (Join-Path $PSScriptRoot 'helpers/test-common.ps1')
. (Join-Path $suiteRepo 'scripts/antigravity-plugins.ps1')
$script:AgRealInventory = ${function:Get-AgInventory}
$suiteWork = Join-Path $suiteRepo ('tmp/tests/antigravity-plugins/' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($suiteWork) | Out-Null
$script:AgTestAssertions = 0

function Assert-PluginTest([bool] $Condition, [string] $Message) {
    Assert-TestCondition -Condition $Condition -Message $Message
    $script:AgTestAssertions++
}
function Assert-PluginThrows([scriptblock] $Operation, [string] $Pattern, [string] $Message) {
    $failure = $null
    try { $null = & $Operation } catch { $failure = $_.Exception.Message }
    Assert-PluginTest ($null -ne $failure -and $failure -match $Pattern) $Message
}

# Exercise the actual native inventory parser, substituting only the approved
# fixture root after parsing. Never change HOME, USERPROFILE or native config.
function Get-AgInventory {
    $inventory = & $script:AgRealInventory
    $inventory.ConfigRoot = $script:AgTestNativeRoot
    return $inventory
}
function Invoke-SecretScanGate {
    param([string] $RepoRoot)
    $script:AgTestCanonicalScans++
    if ($script:AgTestFailScan -eq 'canonical') { throw 'fixture canonical scan failed' }
}
function Invoke-AgPackageScan {
    param([string] $Root)
    $script:AgTestPackageScans++
    if ($script:AgTestFailScan -eq 'package') { throw 'fixture package scan failed' }
}
function Invoke-AgNativeCommand {
    param([string[]] $Arguments)
    $script:AgTestTrace.Add(($Arguments -join ' '))
    if ($Arguments.Count -eq 1 -and $Arguments[0] -ceq '--version') {
        return @{ Code=0; Out=$script:AgTestVersion; Error='' }
    }
    if (($Arguments -join ' ') -ceq 'plugin list --json') {
        if ($script:AgTestFailList) { return @{ Code=1; Out=''; Error='fixture list unavailable' } }
        $json = if ($null -ne $script:AgTestListJson) { $script:AgTestListJson } else { ConvertTo-Json -InputObject @($script:AgTestPlugins) -Depth 20 -Compress }
        return @{ Code=0; Out=$json; Error='' }
    }
    if ($Arguments.Count -eq 5 -and $Arguments[0] -ceq 'plugin' -and $Arguments[1] -ceq 'validate' -and
        $Arguments[3] -ceq '--strict' -and $Arguments[4] -ceq '--json') {
        Assert-AgPlainPath $Arguments[2]
        if ($script:AgTestValidationHook) { & $script:AgTestValidationHook }
        return @{ Code=0; Out=(ConvertTo-Json -InputObject $script:AgTestValidation -Depth 20 -Compress); Error='' }
    }
    if ($Arguments.Count -eq 3 -and $Arguments[0] -ceq 'plugin' -and $Arguments[1] -ceq 'uninstall') {
        $script:AgTestUninstallCalls++
        $targetName = $Arguments[2]
        if ($script:AgTestUninstallMode -eq 'nonzero') { return @{ Code=1; Out=''; Error='fixture uninstall failed' } }
        if ($script:AgTestUninstallMode -eq 'throw') { throw 'fixture uninstall transport exception' }
        $matching = @($script:AgTestPlugins | Where-Object name -EQ $targetName)
        if ($matching.Count -gt 0) {
            $targetDir = $matching[0].path
            if (Test-Path -LiteralPath $targetDir) { Remove-Item -LiteralPath $targetDir -Recurse -Force }
            $script:AgTestPlugins = @($script:AgTestPlugins | Where-Object name -NE $targetName)
        }
        Set-TestFile -Path (Join-Path $script:AgTestNativeRoot 'config.json') -Content '{"plugins":{}}'
        return @{ Code=0; Out="Uninstalled plugin `"$targetName`""; Error='' }
    }
    if ($Arguments.Count -eq 3 -and $Arguments[0] -ceq 'plugin' -and $Arguments[1] -ceq 'install') {
        $script:AgTestInstallCalls++
        if ($Arguments[2] -match '^([a-z0-9-]+)@([a-z0-9-]+)$') {
            $extName = $Matches[1]; $extSource = $Matches[2]
            $extTarget = Join-Path $script:AgTestNativeRoot ("plugins/$extName")
            [IO.Directory]::CreateDirectory((Split-Path -Parent $extTarget)) | Out-Null
            if ($script:AgTestExternalMode -eq 'nonzero') { return @{ Code=1; Out=''; Error='Access is denied' } }
            if ($script:AgTestExternalMode -eq 'throw') { throw 'fixture external transport exception' }
            if ($script:AgTestExternalMode -eq 'wrong-source') { $extSource = 'unexpected-marketplace' }
            Set-TestFile -Path (Join-Path $extTarget 'plugin.json') -Content "{`"name`":`"$extName`",`"version`":`"0.1.9-beta`"}"
            if ($script:AgTestExternalMode -ne 'missing-after') {
                $script:AgTestPlugins += @{ name=$extName; path=$extTarget; enabled=$true; version='0.1.9-beta'; source=$extSource }
            }
            if ($script:AgTestExternalMode -eq 'readback-fails') { $script:AgTestFailList=$true }
            return @{ Code=0; Out="Installed plugin `"$extName`" from $extSource"; Error='' }
        }
        $target = Join-Path $script:AgTestNativeRoot 'plugins/ai-agent-dotfiles'
        if ($script:AgTestInstallMode -eq 'wrong-path') { $target = Join-Path $script:AgTestNativeRoot 'unexpected/ai-agent-dotfiles' }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
        if ($script:AgTestInstallMode -in @('partial-nonzero','partial-throw')) {
            [IO.Directory]::CreateDirectory($target) | Out-Null
            Copy-Item -LiteralPath (Join-Path $Arguments[2] 'plugin.json') -Destination $target
            if ($script:AgTestInstallMode -eq 'partial-throw') { throw 'fixture install transport exception' }
            return @{ Code=1; Out=''; Error='fixture partial write' }
        }
        Copy-SkillTree -SourceRoot $Arguments[2] -DestinationRoot $target
        $script:AgTestPlugins += @{ name='ai-agent-dotfiles'; path=$target; enabled=$true; version=$script:AgConfig.ManagedPlugin.Version }
        Set-TestFile -Path (Join-Path $script:AgTestNativeRoot 'config.json') -Content '{"plugins":{"ai-agent-dotfiles":{"enabled":true}}}'
        if ($script:AgTestInstallMode -eq 'extra-metadata') { Set-TestFile -Path (Join-Path $target 'native-generated.json') -Content '{}' }
        if ($script:AgTestInstallMode -eq 'unrelated-change') { $script:AgTestPlugins[0].enabled = -not $script:AgTestPlugins[0].enabled }
        if ($script:AgTestInstallMode -eq 'reorder-external') {
            $reordered = [Collections.Generic.List[object]]::new()
            $others = @($script:AgTestPlugins | Where-Object { $_.name -cne 'ai-agent-dotfiles' })
            [Array]::Reverse($others)
            foreach ($o in $others) {
                $copy = [ordered]@{}
                foreach ($k in @($o.Keys | Sort-Object -Descending)) { $copy[$k] = $o[$k] }
                $reordered.Add($copy)
            }
            $reordered.Add(@($script:AgTestPlugins | Where-Object { $_.name -ceq 'ai-agent-dotfiles' })[0])
            $script:AgTestPlugins = $reordered.ToArray()
        }
        if ($script:AgTestInstallMode -eq 'readback-fails') { $script:AgTestFailList=$true }
        return @{ Code=0; Out='fixture installed'; Error='' }
    }
    throw 'Unexpected native command: the fixture permits only version/list/strict validate/install/uninstall.'
}
$script:MinimalPluginTemplate = $null
function New-PluginFixture([string] $Name, [switch] $FullSelection) {
    $root = Join-Path $suiteWork $Name
    if ($FullSelection) {
        [IO.Directory]::CreateDirectory($root) | Out-Null
        foreach ($path in @('.gitleaks.toml','tools/gitleaks/gitleaks.lock.json','harness-source/antigravity/plugins.psd1')) {
            $destination = Join-Path $root $path
            [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
            Copy-Item -LiteralPath (Join-Path $suiteRepo $path) -Destination $destination
        }
        [IO.Directory]::CreateDirectory((Join-Path $root 'skills-source/shared')) | Out-Null
        $configured = Import-PowerShellDataFile -LiteralPath (Join-Path $suiteRepo 'harness-source/antigravity/plugins.psd1')
        $selectedSkills = @($configured.ManagedPlugin.Skills)
        foreach ($skillName in $selectedSkills) {
            Copy-SkillTree -SourceRoot (Join-Path $suiteRepo ('skills-source/shared/' + $skillName)) -DestinationRoot (Join-Path $root ('skills-source/shared/' + $skillName))
        }
        Set-TestFile -Path (Join-Path $root 'skills-source/shared/git-review/CREATION-LOG.md') -Content 'source only'
        Set-TestFile -Path (Join-Path $root 'skills-source/shared/unselected/SKILL.md') -Content 'unselected'
        $script:AgTestNativeRoot = Join-Path $root 'native-config'
        [IO.Directory]::CreateDirectory($script:AgTestNativeRoot) | Out-Null
        Set-TestFile -Path (Join-Path $script:AgTestNativeRoot 'config.json') -Content '{"plugins":{}}'
    }
    else {
        $selectedSkills = @('git-review')
        if ($null -eq $script:MinimalPluginTemplate) {
            $tpl = Join-Path $suiteWork '_template-minimal'
            [IO.Directory]::CreateDirectory($tpl) | Out-Null
            foreach ($path in @('.gitleaks.toml','tools/gitleaks/gitleaks.lock.json','harness-source/antigravity/plugins.psd1')) {
                $destination = Join-Path $tpl $path
                [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
                Copy-Item -LiteralPath (Join-Path $suiteRepo $path) -Destination $destination
            }
            $tplConfigPath = Join-Path $tpl 'harness-source/antigravity/plugins.psd1'
            Set-TestFile -Path $tplConfigPath -Content ([regex]::Replace([IO.File]::ReadAllText($tplConfigPath), 'Skills\s*=\s*@\([\s\S]*?\)', "Skills = @('git-review')"))
            [IO.Directory]::CreateDirectory((Join-Path $tpl 'skills-source/shared')) | Out-Null
            Copy-SkillTree -SourceRoot (Join-Path $suiteRepo 'skills-source/shared/git-review') -DestinationRoot (Join-Path $tpl 'skills-source/shared/git-review')
            Set-TestFile -Path (Join-Path $tpl 'skills-source/shared/git-review/CREATION-LOG.md') -Content 'source only'
            Set-TestFile -Path (Join-Path $tpl 'skills-source/shared/unselected/SKILL.md') -Content 'unselected'
            Set-TestFile -Path (Join-Path $tpl 'native-config/config.json') -Content '{"plugins":{}}'
            $script:MinimalPluginTemplate = $tpl
        }
        Copy-Item -LiteralPath $script:MinimalPluginTemplate -Destination $root -Recurse -Force
        $script:AgTestNativeRoot = Join-Path $root 'native-config'
    }
    $state = Join-Path $root 'state'
    [IO.Directory]::CreateDirectory($state) | Out-Null
    $script:AgTestVersion='1.5.8'
    $script:AgTestPlugins=@()
    $script:AgTestListJson=$null
    $script:AgTestFailList=$false
    $script:AgTestInstallMode='success'
    $script:AgTestExternalMode='success'
    $script:AgTestInstallCalls=0
    $script:AgTestUninstallCalls=0
    $script:AgTestUninstallMode='success'
    $script:AgTestCanonicalScans=0
    $script:AgTestPackageScans=0
    $script:AgTestFailScan=''
    $script:AgTestTrace=[Collections.Generic.List[string]]::new()
    $script:AgTestValidationHook=$null
    $script:AgTestValidation=@{ dir='fixture'; components=@{agents=0;hooks=0;mcpServers=0;rules=0;sidecars=0;skills=$selectedSkills.Count}; findings=@(); agentPluginsSpec=$false }
    Initialize-AgPluginContext -Root $root -StateRoot $state
    $script:AgNative='fixture-only'
    return $root
}
function Add-ExternalFixture {
    $path = Join-Path $script:AgTestNativeRoot 'plugins/unrelated'
    Set-TestFile -Path (Join-Path $path 'plugin.json') -Content '{"name":"unrelated","version":"2.0.0"}'
    $script:AgTestPlugins += @{ name='unrelated'; path=$path; enabled=$false; version='2.0.0'; source='https://example.org/plugin' }
    return $path
}
function Get-OnlyAttemptResult {
    $attempts = @(Get-ChildItem -LiteralPath $script:AgStateRoot -Directory -Filter 'attempt-*')
    Assert-PluginTest ($attempts.Count -eq 1) 'exactly one attempt is retained without retry'
    return Read-AgJsonFile (Join-Path $attempts[0].FullName 'result.json')
}
function Get-NextPluginVersion([string] $Version) {
    $parsed = [version]$Version
    return "$($parsed.Major).$($parsed.Minor + 1).0"
}

try {
    Write-Host 'Antigravity: reproducible package and read-only planning'
    $root = New-PluginFixture 'package' -FullSelection
    $missing = Get-AgPluginPlan
    Assert-PluginTest ($missing.Action -eq 'blocked' -and $missing.Reason -eq 'candidate-missing' -and -not (Test-Path $script:AgWork)) 'missing candidate status does not build or create management state'
    $first = New-AgPluginBuild
    $firstFiles = Get-AgTreeFiles $script:AgPackage
    $second = New-AgPluginBuild
    Assert-PluginTest ($first.Digest -ceq $second.Digest -and (Get-AgMapDigest $firstFiles) -ceq (Get-AgMapDigest (Get-AgTreeFiles $script:AgPackage))) 'identical inputs produce identical package files and digest'
    $skillDirs = @(Get-ChildItem (Join-Path $script:AgPackage 'skills') -Directory | Sort-Object Name | ForEach-Object Name)
    $expectedSkills = @($script:AgConfig.ManagedPlugin.Skills | Sort-Object) -join ','
    Assert-PluginTest (($skillDirs -join ',') -ceq $expectedSkills) 'only the reviewed canonical shared skills are packaged'
    Assert-PluginTest (-not (Test-Path (Join-Path $script:AgPackage 'skills/git-review/CREATION-LOG.md')) -and -not (Test-Path (Join-Path $script:AgPackage 'skills/systematic-debugging/CREATION-LOG.md')) -and (Test-Path (Join-Path $script:AgPackage 'skills/git-review/SKILL.md')) -and (Test-Path (Join-Path $script:AgPackage 'skills/systematic-debugging/root-cause-tracing.md')) -and (Test-Path (Join-Path $script:AgPackage 'skills/verification-before-completion/SKILL.md'))) 'source-only creation log is excluded and skill assets are preserved'
    $manifest = Read-AgJsonFile (Join-Path $script:AgPackage 'plugin.json')
    Assert-PluginTest (($manifest.Keys | Sort-Object) -join ',' -ceq '$schema,description,displayName,name,version') 'manifest contains only the reviewed metadata without extra components'
    Assert-PluginTest ($script:AgTestCanonicalScans -eq 2 -and $script:AgTestPackageScans -eq 2 -and $second.NativeValidation -eq 'PASS') 'both canonical inputs and final package pass gates on each build'
    Assert-PluginTest (-not (Test-Path (Join-Path $root 'claude')) -and -not (Test-Path (Join-Path $root 'codex')) -and -not (Test-Path (Join-Path $root 'manifests'))) 'plugin build does not create legacy outputs or change environment selections'
    $before = Get-AgMapDigest (Get-AgTreeFiles $root)
    $plan = Invoke-AgPluginDeploy
    Assert-PluginTest ($plan.Action -eq 'install' -and $plan.Changes.Added.Count -eq $firstFiles.Count -and $plan.Changes.Removed.Count -eq 0 -and $plan.NativeAction[1] -eq 'install') 'dry run describes first install and relative file additions'
    Assert-PluginTest ((Get-AgMapDigest (Get-AgTreeFiles $root)) -ceq $before -and $script:AgTestInstallCalls -eq 0) 'status and deployment preview make no fixture live or management-state changes'
    $script:AgTestVersion='1.5.9'
    Assert-PluginTest ((Get-AgPluginPlan).Reason -eq 'build-gates-incomplete-or-native-version-changed') 'native version changes invalidate the reviewed build'

    foreach ($gate in @('canonical','package')) {
        $null = New-PluginFixture ('scan-' + $gate)
        $script:AgTestFailScan=$gate
        Assert-PluginThrows { New-AgPluginBuild } 'scan failed' "$gate scan failure blocks publishing a candidate"
        Assert-PluginTest (-not (Test-Path $script:AgBuildReceipt) -and -not (Test-Path $script:AgPackage)) 'failed build writes no trusted build receipt or published package'
    }
    $null = New-PluginFixture 'native-unavailable'
    $script:AgNative=$null
    $build = New-AgPluginBuild
    Assert-PluginTest ($build.NativeValidation -eq 'UNKNOWN' -and (Get-AgPluginPlan).Action -eq 'blocked') 'build without agy remains unvalidated and cannot deploy'

    Write-Host 'Antigravity: reject unsafe selection, links and incompatible native data'
    $root = New-PluginFixture 'selection-invalid'
    $baseSelectionConfig = Get-Content $script:AgConfigPath -Raw
    foreach ($replacement in @("Skills = @('../git-review', 'git-review')", "Skills = @('git-review', 'git-review')", "Skills = @()")) {
        $updated = [regex]::Replace($baseSelectionConfig, 'Skills\s*=\s*@\([\s\S]*?\)', $replacement)
        Set-TestFile -Path $script:AgConfigPath -Content $updated
        Assert-PluginThrows { Initialize-AgPluginContext $root } 'Invalid managed plugin skill selection' 'traversal, empty and duplicate skill selections are rejected'
    }
    $root = New-PluginFixture 'missing-skill'
    $config = Get-Content $script:AgConfigPath -Raw
    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace($config, 'Skills\s*=\s*@\([\s\S]*?\)', "Skills = @('missing-skill')"))
    Assert-PluginThrows { Initialize-AgPluginContext $root } 'missing SKILL\.md' 'missing selected skill source is rejected'
    $envRoot = New-PluginFixture 'env-overrides'
    $envState = Join-Path $envRoot 'state'
    $agEnvNames = @('ANTIGRAVITY_GEMINI_DIR','ANTIGRAVITY_CONFIG_REL_DIR','ANTIGRAVITY_APP_DATA_DIR','JETSKI_APP_DATA_DIR')
    $savedAgEnv = @{}
    foreach ($name in $agEnvNames) { $savedAgEnv[$name] = [Environment]::GetEnvironmentVariable($name) }
    $savedCurrentDir = [Environment]::CurrentDirectory
    try {
        $userProfile = [Environment]::GetFolderPath('UserProfile')
        $profileDrive = $userProfile.Substring(0, 2)
        $defaultGeminiDir = [IO.Path]::GetFullPath((Join-Path $userProfile '.gemini')).TrimEnd('\','/')
        $defaultAppDataDir = [IO.Path]::GetFullPath((Join-Path $userProfile '.gemini/antigravity')).TrimEnd('\','/')
        $defaultGeminiForward = $defaultGeminiDir.Replace('\','/')
        $defaultAppDataForward = $defaultAppDataDir.Replace('\','/')
        $zwsp = [char]0x200B
        $shy = [char]0x00AD
        $bom = [char]0xFEFF
        $fiLigature = [char]0xFB01

        # All four host-injected defaults together must succeed cleanly.
        [Environment]::SetEnvironmentVariable('ANTIGRAVITY_GEMINI_DIR', $defaultGeminiDir)
        [Environment]::SetEnvironmentVariable('ANTIGRAVITY_CONFIG_REL_DIR', 'config')
        [Environment]::SetEnvironmentVariable('ANTIGRAVITY_APP_DATA_DIR', $defaultAppDataForward)
        [Environment]::SetEnvironmentVariable('JETSKI_APP_DATA_DIR', 'antigravity')
        Initialize-AgPluginContext -Root $envRoot -StateRoot $envState
        Assert-PluginTest ($script:AgRepo -eq $envRoot) 'all four host-injected default env vars are accepted together'

        $envCases = @(
            @{
                Name = 'ANTIGRAVITY_GEMINI_DIR'
                Allow = @($defaultGeminiDir, "$defaultGeminiForward/", ($defaultGeminiDir.ToLowerInvariant() + '\'), "$defaultGeminiDir\.")
                Reject = @(
                    (Join-Path $suiteWork 'custom-gemini'), '.gemini', '\.gemini', "${profileDrive}.gemini",
                    "\\?\$defaultGeminiDir", '\\localhost\share\.gemini',
                    (Join-Path $userProfile 'other\..\.gemini'), "$defaultGeminiDir ", "$defaultGeminiDir.", '   ',
                    (Join-Path $userProfile "${zwsp}.gemini"), (Join-Path $userProfile ".ge${shy}mini"), "$defaultGeminiDir\${zwsp}."
                )
            }
            @{
                Name = 'ANTIGRAVITY_CONFIG_REL_DIR'
                Allow = @('config', 'CONFIG', 'config/', 'config\', './config', '.\config/', './config/.')
                Reject = @(
                    'custom-config', 'config/sub', '../config', 'foo/../config', '/config', '\config', "${profileDrive}config",
                    (Join-Path $defaultGeminiDir 'config'), 'config.', 'config ', '.', '   ',
                    "con${fiLigature}g", "config$zwsp", "con${shy}fig", "${bom}config", "config/${zwsp}."
                )
            }
            @{
                Name = 'ANTIGRAVITY_APP_DATA_DIR'
                Allow = @($defaultAppDataForward, $defaultAppDataDir, "$defaultAppDataForward/", ($defaultAppDataDir.ToLowerInvariant() + '\'), "$defaultAppDataDir\.")
                Reject = @(
                    (Join-Path $suiteWork 'custom-appdata'), '.gemini/antigravity', 'antigravity', "${profileDrive}.gemini\antigravity",
                    "\\?\$defaultAppDataDir", '\\localhost\share\.gemini\antigravity',
                    (Join-Path $defaultGeminiDir 'other\..\antigravity'), "$defaultAppDataDir ", "$defaultAppDataDir.", '   ',
                    (Join-Path $defaultGeminiDir "${zwsp}antigravity"), (Join-Path $defaultGeminiDir "anti${shy}gravity"), "$defaultAppDataDir\${zwsp}."
                )
            }
            @{
                Name = 'JETSKI_APP_DATA_DIR'
                Allow = @('antigravity', 'ANTIGRAVITY', 'antigravity/', 'antigravity\', './antigravity', '.\antigravity/', './antigravity/.')
                Reject = @(
                    'custom-jetski', 'antigravity/sub', '../antigravity', 'foo/../antigravity', '/antigravity', '\antigravity', "${profileDrive}antigravity",
                    $defaultAppDataDir, 'antigravity.', 'antigravity ', '.', '   ',
                    "antigravity$zwsp", "anti${shy}gravity", "${bom}antigravity", "antigravity/${zwsp}."
                )
            }
        )
        foreach ($case in $envCases) {
            foreach ($name in $agEnvNames) { [Environment]::SetEnvironmentVariable($name, $null) }
            foreach ($val in $case.Allow) {
                [Environment]::SetEnvironmentVariable($case.Name, $val)
                Initialize-AgPluginContext -Root $envRoot -StateRoot $envState
                Assert-PluginTest ($script:AgRepo -eq $envRoot) "default-equivalent $($case.Name) value '$val' is accepted"
            }
            foreach ($val in $case.Reject) {
                [Environment]::SetEnvironmentVariable($case.Name, $val)
                Assert-PluginThrows { Initialize-AgPluginContext -Root $envRoot -StateRoot $envState } 'Native configuration overrides' "non-default $($case.Name) value '$val' is rejected"
            }
            # One non-default override still fails closed even when the other three are host defaults.
            [Environment]::SetEnvironmentVariable('ANTIGRAVITY_GEMINI_DIR', $defaultGeminiDir)
            [Environment]::SetEnvironmentVariable('ANTIGRAVITY_CONFIG_REL_DIR', 'config')
            [Environment]::SetEnvironmentVariable('ANTIGRAVITY_APP_DATA_DIR', $defaultAppDataForward)
            [Environment]::SetEnvironmentVariable('JETSKI_APP_DATA_DIR', 'antigravity')
            [Environment]::SetEnvironmentVariable($case.Name, $case.Reject[0])
            Assert-PluginThrows { Initialize-AgPluginContext -Root $envRoot -StateRoot $envState } 'Native configuration overrides' "non-default $($case.Name) fails closed alongside other defaults"
        }

        # Relative and drive-relative paths for absolute variables must still fail closed even if CWD is UserProfile.
        foreach ($name in $agEnvNames) { [Environment]::SetEnvironmentVariable($name, $null) }
        [Environment]::CurrentDirectory = $userProfile
        foreach ($relGemini in @('.gemini', "${profileDrive}.gemini")) {
            [Environment]::SetEnvironmentVariable('ANTIGRAVITY_GEMINI_DIR', $relGemini)
            Assert-PluginThrows { Initialize-AgPluginContext -Root $envRoot -StateRoot $envState } 'Native configuration overrides' "relative ANTIGRAVITY_GEMINI_DIR '$relGemini' is rejected even when CWD is UserProfile"
        }
        [Environment]::SetEnvironmentVariable('ANTIGRAVITY_GEMINI_DIR', $null)
        foreach ($relAppData in @('.gemini/antigravity', "${profileDrive}.gemini\antigravity")) {
            [Environment]::SetEnvironmentVariable('ANTIGRAVITY_APP_DATA_DIR', $relAppData)
            Assert-PluginThrows { Initialize-AgPluginContext -Root $envRoot -StateRoot $envState } 'Native configuration overrides' "relative ANTIGRAVITY_APP_DATA_DIR '$relAppData' is rejected even when CWD is UserProfile"
        }
    }
    finally {
        [Environment]::CurrentDirectory = $savedCurrentDir
        foreach ($name in $agEnvNames) { [Environment]::SetEnvironmentVariable($name, $savedAgEnv[$name]) }
    }
    $root = New-PluginFixture 'components'
    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), "Version = '[^']+'", "Version = '0.3.0'; Hooks = @()"))
    Assert-PluginThrows { Initialize-AgPluginContext $root } 'unsupported components' 'unreviewed component configuration is rejected'
    $root = New-PluginFixture 'reparse'
    $link = Join-Path $root 'skills-source/shared/git-review/linked'
    New-Item -ItemType Junction -Path $link -Target $script:AgTestNativeRoot | Out-Null
    try { Assert-PluginThrows { Initialize-AgPluginContext $root } 'reparse' 'source junctions are rejected before copying' }
    finally { Remove-Item -LiteralPath $link -Force }
    $null = New-PluginFixture 'inventory-malformed'
    foreach ($badJson in @('{}','[{"name":"bad","path":"relative","enabled":true}]','[{"name":"bad","path":"C:/fixture","enabled":"true"}]')) {
        $script:AgTestListJson=$badJson
        Assert-PluginThrows { Get-AgPluginPlan } 'native.*schema' 'malformed native inventory fails closed'
    }
    $script:AgTestListJson = $null
    $null = New-PluginFixture 'validate-schema'
    foreach ($issue in @('warning','extra-component','missing-field','wrong-type')) {
        $script:AgTestValidation=@{ dir='fixture'; components=@{agents=0;hooks=0;mcpServers=0;rules=0;sidecars=0;skills=1}; findings=@(); agentPluginsSpec=$false }
        switch ($issue) {
            wrong-type { $script:AgTestValidation.agentPluginsSpec='unknown' }
            warning { $script:AgTestValidation.findings=@(@{severity='warning'}) }
            extra-component { $script:AgTestValidation.components.rules=1 }
            missing-field { $script:AgTestValidation.components.Remove('skills') }
        }
        Assert-PluginThrows { Get-AgNativeValidation $script:AgRepo } 'Native validation|native component|native validation schema' 'strict native validation rejects warnings, extra components and unknown schema'
    }

    Write-Host 'Antigravity: identity, ownership and lifecycle limits'
    $null = New-PluginFixture 'success'
    $externalPath = Add-ExternalFixture
    $externalHash = Get-AgMapDigest (Get-AgTreeFiles $externalPath)
    $null = New-AgPluginBuild
    $installed = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($installed.Action -eq 'unchanged' -and $installed.Enabled -and $script:AgTestInstallCalls -eq 1) 'first Apply verifies installed identity, version and content then converges to unchanged'
    Assert-PluginTest ((Get-AgMapDigest (Get-AgTreeFiles $externalPath)) -ceq $externalHash -and $installed.External.Count -eq 1 -and -not $installed.External[0].Enabled) 'unrelated disabled plugins remain unchanged and are reported as external'
    $script:AgTestPlugins[1].enabled=$false
    $disabled = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($disabled.Action -eq 'unchanged' -and -not $disabled.Enabled -and $script:AgTestInstallCalls -eq 1) 'unchanged disabled plugin is never reinstalled or enabled'
    Set-TestFile -Path (Join-Path $installed.InstalledPath 'skills/git-review/SKILL.md') -Content 'local drift'
    Assert-PluginTest ((Get-AgPluginPlan).Reason -eq 'installed-content-drift') 'local installed-content drift is blocked'

    $null = New-PluginFixture 'unknown-owner'
    $null = New-AgPluginBuild
    $unknownPath = Join-Path $script:AgTestNativeRoot 'plugins/alias'
    Copy-SkillTree -SourceRoot $script:AgPackage -DestinationRoot $unknownPath
    $script:AgTestPlugins=@(@{name='alias';path=$unknownPath;enabled=$true})
    Assert-PluginTest ((Get-AgPluginPlan).Reason -eq 'same-name-unknown-owner') 'manifest name detects same-name conflict despite a different directory and list name'
    $script:AgTestPlugins += @{name='ai-agent-dotfiles';path=$unknownPath;enabled=$true}
    Assert-PluginTest ((Get-AgPluginPlan).Reason -eq 'ambiguous-native-identity') 'multiple native identities are blocked without takeover'

    foreach ($version in @('same','0.1.0')) {
        $root = New-PluginFixture ('version-' + $version)
        $null = New-AgPluginBuild
        $null = Invoke-AgPluginDeploy -DoApply
        if ($version -eq 'same') {
            Add-Content -LiteralPath (Join-Path $root 'skills-source/shared/git-review/SKILL.md') -Value 'changed source content'
            $reason='same-version-different-content'
        }
        else {
            Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), "Version = '[^']+'", "Version = '$version'"))
            Initialize-AgPluginContext -Root $root -StateRoot (Join-Path $root 'state')
            $script:AgNative='fixture-only'
            $reason='downgrade-or-version-reuse'
        }
        $null = New-AgPluginBuild
        Assert-PluginTest ((Get-AgPluginPlan).Action -eq 'blocked' -and (Get-AgPluginPlan).Reason -eq $reason -and $script:AgTestInstallCalls -eq 1) 'same-version replacement and downgrade never mutate the installed plugin'
    }

    Write-Host 'Antigravity: controlled update workflow, backup and readback verification'
    $root = New-PluginFixture 'version-update-preview'
    $externalPath = Add-ExternalFixture
    $null = New-AgPluginBuild
    $baseline = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($script:AgTestInstallCalls -eq 1 -and $script:AgTestUninstallCalls -eq 0) 'baseline installed'
    $nextVersion = Get-NextPluginVersion $baseline.Version

    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), "Version = '[^']+'", "Version = '$nextVersion'"))
    Initialize-AgPluginContext -Root $root -StateRoot (Join-Path $root 'state')
    $script:AgNative = 'fixture-only'

    # The baseline candidate is stale after the target version changes.
    $stalePlan = Get-AgPluginPlan
    Assert-PluginTest ($stalePlan.Action -eq 'update' -and $stalePlan.Reason -eq 'version-upgrade' -and $stalePlan.NativeAction[1] -eq 'uninstall' -and $stalePlan.NativeAction[5] -eq 'install') 'stale status accurately plans update without changing it to blocked'
    Assert-PluginTest ($stalePlan.ApplyRequirement -ceq 'build-with-current-agy-before-apply') 'stale update status leads with the current-agy build requirement'
    $stalePreview = Invoke-AgPluginDeploy
    Assert-PluginTest ($stalePreview.Action -eq 'update' -and $stalePreview.ApplyRequirement -ceq 'build-with-current-agy-before-apply' -and $stalePreview.NextStep -match 'antigravity build.*deploy -DryRun') 'stale update preview gives the build and preview commands'
    Assert-PluginTest ($stalePlan.Changes.Changed.Contains('plugin.json')) 'version bump reports plugin.json changed'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'Rebuild the target plugin.*antigravity build' 'a stale candidate cannot be used to apply an update'
    Assert-PluginTest ($script:AgTestUninstallCalls -eq 0 -and $script:AgTestInstallCalls -eq 1) 'the installed plugin survives a rejected candidate'

    # A target-version candidate that was never built reports the same guardrail.
    Remove-Item -LiteralPath $script:AgPackage -Recurse -Force
    Remove-Item -LiteralPath $script:AgBuildReceipt -Force
    $unbuiltPlan = Get-AgPluginPlan
    Assert-PluginTest ($unbuiltPlan.Action -eq 'update' -and $unbuiltPlan.Reason -eq 'version-upgrade' -and $unbuiltPlan.ApplyRequirement -ceq 'build-with-current-agy-before-apply') 'unbuilt target status remains an update and requires a current-agy build'
    Assert-PluginTest ((Invoke-AgPluginDeploy).ApplyRequirement -ceq 'build-with-current-agy-before-apply') 'unbuilt target preview requires a current-agy build'

    # Built update preview
    $null = New-AgPluginBuild
    $builtPlan = Get-AgPluginPlan
    Assert-PluginTest ($builtPlan.Action -eq 'update' -and $builtPlan.Reason -eq 'version-upgrade' -and $builtPlan.ApplyRequirement -ceq 'none') 'built update plan is a ready update without rebuild guidance'
    $dryPlan = Invoke-AgPluginDeploy
    Assert-PluginTest ($dryPlan.Action -eq 'update' -and $dryPlan.ApplyRequirement -ceq 'none' -and $script:AgTestInstallCalls -eq 1 -and $script:AgTestUninstallCalls -eq 0) 'ready update dry run does not mutate native state or request a rebuild'
    $originalNativeVersion = $script:AgTestVersion
    $script:AgTestVersion = '1.5.9'
    Assert-PluginTest ((Invoke-AgPluginDeploy).ApplyRequirement -ceq 'build-with-current-agy-before-apply') 'a changed native CLI preview requires a current-agy rebuild'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'Rebuild the target plugin' 'a changed native CLI invalidates the update build'
    $script:AgTestVersion = $originalNativeVersion

    # Update Apply
    $appliedUpdate = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($appliedUpdate.Action -eq 'unchanged' -and $appliedUpdate.Version -eq $nextVersion -and $script:AgTestUninstallCalls -eq 1 -and $script:AgTestInstallCalls -eq 2) 'update apply uninstalls then installs and converges to unchanged'
    $receipt = Read-AgJsonFile $script:AgInstallReceipt
    Assert-PluginTest ($receipt.Version -eq $nextVersion -and $receipt.PreviousVersion -eq $baseline.Version) 'update receipt records target version and previous version'
    $attemptDir = $receipt.Attempt
    Assert-PluginTest (Test-Path -LiteralPath (Join-Path $attemptDir 'backup/plugin.json')) 'pre-write backup is preserved in attempt folder'
    $backupReceipt = Read-AgJsonFile (Join-Path $attemptDir 'backup/plugin.json')
    Assert-PluginTest ($backupReceipt.version -eq $baseline.Version) 'pre-write backup contains the original version'
    Assert-PluginTest (-not (Test-Path -LiteralPath (Join-Path $script:AgStateRoot 'pending-install.json'))) 'pending install marker removed on successful convergence'
    Assert-PluginTest ($appliedUpdate.External.Count -eq 1 -and $appliedUpdate.External[0].Name -eq 'unrelated') 'unrelated external plugins remain invariant across update'

    # Uninstall failure halts before install
    $root = New-PluginFixture 'version-update-uninstall-fails'
    $null = New-AgPluginBuild
    $originalInstall = Invoke-AgPluginDeploy -DoApply
    $uninstallTargetVersion = Get-NextPluginVersion $originalInstall.Version
    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), "Version = '[^']+'", "Version = '$uninstallTargetVersion'"))
    Initialize-AgPluginContext -Root $root -StateRoot (Join-Path $root 'state')
    $script:AgNative = 'fixture-only'
    $null = New-AgPluginBuild
    $script:AgTestUninstallMode = 'nonzero'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'failed|uncertain' 'uninstall failure stops write chain'
    Assert-PluginTest ($script:AgTestUninstallCalls -eq 1 -and $script:AgTestInstallCalls -eq 1) 'install is NEVER called when uninstall fails'
    $markerPath = Join-Path $script:AgStateRoot 'pending-install.json'
    $failedAttempt = (Read-AgJsonFile $markerPath).Attempt
    $status = Get-AgPluginPlan
    $preview = Invoke-AgPluginDeploy
    foreach ($plan in @($status, $preview)) {
        Assert-PluginTest ($plan.Action -eq 'blocked' -and $plan.Reason -eq 'previous-install-needs-readback-review') 'status and preview report the pending upgrade'
    }
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'previous-install-needs-readback-review' 'pending upgrade blocks another apply'
    Assert-PluginTest ($script:AgTestUninstallCalls -eq 1 -and $script:AgTestInstallCalls -eq 1) 'retry never invokes native uninstall or install'
    Assert-PluginTest ((Read-AgJsonFile $markerPath).Attempt -ceq $failedAttempt) 'marker still identifies the original failed attempt'
    Assert-PluginTest ((Read-AgJsonFile (Join-Path $failedAttempt 'backup/plugin.json')).version -eq $originalInstall.Version) 'original pre-write backup remains readable'

    # Install failure after uninstall retains backup
    $root = New-PluginFixture 'version-update-install-fails'
    $null = New-AgPluginBuild
    $installBaseline = Invoke-AgPluginDeploy -DoApply
    $installTargetVersion = Get-NextPluginVersion $installBaseline.Version
    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), "Version = '[^']+'", "Version = '$installTargetVersion'"))
    Initialize-AgPluginContext -Root $root -StateRoot (Join-Path $root 'state')
    $script:AgNative = 'fixture-only'
    $null = New-AgPluginBuild
    $script:AgTestUninstallMode = 'success'
    $script:AgTestInstallMode = 'partial-nonzero'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'failed|uncertain' 'install failure after uninstall stops write chain'
    Assert-PluginTest ($script:AgTestUninstallCalls -eq 1 -and $script:AgTestInstallCalls -eq 2) 'both uninstall and install were invoked'
    Assert-PluginTest (Test-Path -LiteralPath (Join-Path $script:AgStateRoot 'pending-install.json')) 'pending marker retained after install failure'
    $attempts = @(Get-ChildItem -LiteralPath $script:AgStateRoot -Directory -Filter 'attempt-*' | Sort-Object CreationTime -Descending)
    Assert-PluginTest (Test-Path -LiteralPath (Join-Path $attempts[0].FullName 'backup/plugin.json')) 'pre-write backup intact after install failure'

    Write-Host 'Antigravity: decoupled status and state relocation'
    $root = New-PluginFixture 'decoupled-status'
    $null = New-AgPluginBuild
    $null = Invoke-AgPluginDeploy -DoApply
    Remove-Item -LiteralPath $script:AgWork -Recurse -Force
    Assert-PluginTest (-not (Test-Path -LiteralPath $script:AgWork)) 'build candidate package and receipt removed from worktree'
    $decoupledPlan = Get-AgPluginPlan
    Assert-PluginTest ($decoupledPlan.Action -eq 'unchanged' -and $decoupledPlan.Reason -eq 'identity-version-and-content-match') 'status reports unchanged even when tmp/antigravity is clean'
    Assert-PluginTest ($decoupledPlan.Changes.Added.Count -eq 0 -and $decoupledPlan.Changes.Changed.Count -eq 0 -and $decoupledPlan.Changes.Removed.Count -eq 0) 'no false Added files when tmp/antigravity is clean'
    Add-Content -LiteralPath (Join-Path $root '.gitleaks.toml') -Value '# comment changed gate'
    $gateChangedPlan = Get-AgPluginPlan
    Assert-PluginTest ($gateChangedPlan.Action -eq 'unchanged' -and $gateChangedPlan.Reason -eq 'identity-version-and-content-match') 'gate fingerprint change does not block status of unchanged plugin'

    $root = New-PluginFixture 'state-relocation'
    $null = New-AgPluginBuild
    $null = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest (Test-Path -LiteralPath (Join-Path $script:AgStateRoot 'installed.json')) 'installed.json resides in dedicated state root'
    Assert-PluginTest (-not (Test-Path -LiteralPath (Join-Path $script:AgWork 'installed.json'))) 'installed.json is NOT in workspace tmp/antigravity'
    $defaultRoot = Get-AgDefaultStateRoot
    Assert-PluginTest ($defaultRoot -like '*ai-agent-dotfiles.deploy*antigravity*') 'default state root resolves to local appdata deploy path'

    $root = New-PluginFixture 'external-expectations'
    $null = Add-ExternalFixture
    $expectation = "ExternalPlugins = @(@{ Name='unrelated'; Source='https://example.org/plugin'; Version='2.0.0'; Enabled=`$false })"
    Set-TestFile -Path $script:AgConfigPath -Content ([regex]::Replace((Get-Content $script:AgConfigPath -Raw), 'ExternalPlugins\s*=\s*@\([\s\S]*?\n\s*\)', $expectation))
    Initialize-AgPluginContext -Root $root -StateRoot (Join-Path $root 'state')
    $script:AgNative='fixture-only'
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'unchanged') 'third-party exact source, version and enabled expectations are compared read-only'
    $script:AgTestPlugins[0].version='2.1.0'
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'different') 'third-party drift is reported without changing the external plugin'
    $script:AgTestPlugins[0].Remove('source')
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'UNKNOWN' -and $script:AgTestInstallCalls -eq 0) 'unavailable third-party provenance stays UNKNOWN without automatic repair'

    Write-Host 'Antigravity: marketplace external plugin expectations and explicit install'
    $null = New-PluginFixture 'external-marketplace'
    $null = New-AgPluginBuild
    $planMissing = Get-AgPluginPlan
    Assert-PluginTest ($planMissing.ExternalExpectations.Count -eq 1 -and $planMissing.ExternalExpectations[0].Name -eq 'unity' -and $planMissing.ExternalExpectations[0].State -eq 'missing' -and $planMissing.ExternalExpectations[0].Action -eq 'install' -and $planMissing.ExternalExpectations[0].InstallTarget -eq 'unity@antigravity-plugins-partners') 'missing marketplace expectation plans install target'
    $managedOnly = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($managedOnly.Action -eq 'unchanged' -and $script:AgTestInstallCalls -eq 1 -and $managedOnly.ExternalExpectations[0].State -eq 'missing') 'default Apply installs only managed plugin and leaves missing external plugin untouched'
    $extDry = Invoke-AgPluginDeploy -ExternalNames @('unity')
    Assert-PluginTest ($script:AgTestInstallCalls -eq 1 -and $extDry.ExternalExpectations[0].State -eq 'missing') 'external dry-run does not mutate native inventory'
    $previewJson = $extDry | ConvertTo-Json -Depth 30
    $selected = ($previewJson | ConvertFrom-Json).SelectedExternalPlugins
    Assert-PluginTest ($previewJson -match '^\s*\{\s*"SelectedExternalPlugins"' -and $selected.Count -eq 1 -and $selected[0].Name -eq 'unity' -and $selected[0].Action -eq 'install' -and $selected[0].Reason -eq 'missing-marketplace-plugin') 'external preview leads with the requested name, action and reason'
    Assert-PluginTest (-not $planMissing.Contains('SelectedExternalPlugins') -and -not (Invoke-AgPluginDeploy).Contains('SelectedExternalPlugins')) 'status and the default preview keep the managed plugin report'
    $extApplied = Invoke-AgPluginDeploy -DoApply -ExternalNames @('unity')
    Assert-PluginTest ($script:AgTestInstallCalls -eq 2 -and $extApplied.ExternalExpectations[0].State -eq 'unchanged' -and $extApplied.Action -eq 'unchanged') 'explicit ExternalPlugin Apply installs unity and converges to unchanged'
    $extIdempotent = Invoke-AgPluginDeploy -DoApply -ExternalNames @('unity')
    Assert-PluginTest ($script:AgTestInstallCalls -eq 2 -and $extIdempotent.ExternalExpectations[0].State -eq 'unchanged') 'repeat ExternalPlugin Apply skips agy install once matched'
    Set-TestFile (Join-Path $script:AgStateRoot 'pending-install.json') '{}'
    $script:AgConfig.ExternalPlugins += @{ Name='second'; Source='fixture-marketplace'; Version='ANY'; Enabled=$true }
    $externalPreview = Invoke-AgPluginDeploy -ExternalNames @('second','unity')
    $targets = $externalPreview.SelectedExternalPlugins
    Assert-PluginTest ($externalPreview.Action -eq 'blocked' -and ($targets.Name -join ',') -eq 'second,unity' -and $targets[1].Action -eq 'unchanged' -and $targets[1].Reason -eq 'identity-source-and-enabled-match') 'a blocked managed plan preserves independent external actions in request order'
    Assert-PluginTest ($externalPreview.ExternalExpectations.Count -eq 2 -and $script:AgTestInstallCalls -eq 2 -and $script:AgTestUninstallCalls -eq 0) 'targeted preview retains the inventory without native mutations'
    $script:AgTestPlugins[1].version = '0.2.0'
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'unchanged') 'Version=ANY accepts upstream marketplace version updates'
    $script:AgTestPlugins[1].enabled = $false
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'different' -and (Get-AgPluginPlan).ExternalExpectations[0].Action -eq 'blocked') 'external enabled drift is reported as different and blocked'
    $selected = (Invoke-AgPluginDeploy -ExternalNames @('unity')).SelectedExternalPlugins
    Assert-PluginTest ($selected.Count -eq 1 -and $selected[0].Action -eq 'blocked' -and $selected[0].Reason -eq 'external-drift-or-update-blocked') 'single-plugin preview excludes the unrequested target from its summary'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply -ExternalNames @('unity') } 'External plugin deployment blocked' 'external drift is never automatically reinstalled'
    Assert-PluginTest ($script:AgTestInstallCalls -eq 2) 'blocked external drift invokes no native install'

    $null = New-PluginFixture 'external-unregistered'
    [IO.Directory]::CreateDirectory((Join-Path $script:AgTestNativeRoot 'plugins/unity')) | Out-Null
    Assert-PluginTest ((Get-AgPluginPlan).ExternalExpectations[0].State -eq 'blocked' -and (Get-AgPluginPlan).ExternalExpectations[0].Reason -eq 'unregistered-target-directory') 'unregistered external target directory blocks install'

    $null = New-PluginFixture 'external-failure'
    $script:AgTestExternalMode = 'nonzero'
    Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply -ExternalNames @('unity') } 'External plugin install failed' 'nonzero external install stops write chain'
    Assert-PluginTest ((Test-Path (Join-Path $script:AgStateRoot 'pending-external-unity.json')) -and (Get-AgPluginPlan).ExternalExpectations[0].State -eq 'blocked' -and $script:AgTestInstallCalls -eq 1) 'failed external install retains pending marker and blocks retry'

    Write-Host 'Antigravity: failed writes always read back without automatic retry'
    foreach ($mode in @('partial-nonzero','partial-throw','readback-fails','wrong-path','extra-metadata','unrelated-change')) {
        $null = New-PluginFixture ('failure-' + $mode)
        if ($mode -eq 'unrelated-change') { $null = Add-ExternalFixture }
        $null = New-AgPluginBuild
        $script:AgTestInstallMode=$mode
        Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'failed|uncertain|outside|metadata|inventory changed' "native $mode stops the write chain"
        $result = Get-OnlyAttemptResult
        Assert-PluginTest ($script:AgTestInstallCalls -eq 1 -and -not (Test-Path $script:AgInstallReceipt) -and (Test-Path (Join-Path $script:AgStateRoot 'pending-install.json'))) 'failed or unverified install retains pending state and never claims ownership'
        Assert-PluginTest (@($result.Targets).Count -ge 1 -and ($result.Targets[0].Present -or $mode -eq 'wrong-path')) 'failure receipt includes best-effort target filesystem readback'
        $installIndex = $script:AgTestTrace.FindIndex([Predicate[string]]{ param($line) $line.StartsWith('plugin install ') })
        Assert-PluginTest (@($script:AgTestTrace | Select-Object -Skip ($installIndex + 1) | Where-Object { $_ -eq 'plugin list --json' }).Count -eq 1) 'native inventory is read after each install result, including exceptions'
        $script:AgTestFailList=$false
        $again = Invoke-AgPluginDeploy
        Assert-PluginTest ($again.Action -eq 'blocked' -and $script:AgTestInstallCalls -eq 1) 'subsequent preview remains blocked and does not retry an uncertain install'
    }

    Write-Host 'Antigravity: changes during validation stop before native install'
    foreach ($change in @('source','package','gates','inventory','registration','target')) {
        $null = New-PluginFixture ('race-' + $change)
        if ($change -eq 'inventory') { $null = Add-ExternalFixture }
        $null = New-AgPluginBuild
        $script:AgTestValidationHook = switch ($change) {
            source { { Add-Content -LiteralPath (Join-Path $script:AgRepo 'skills-source/shared/git-review/SKILL.md') -Value 'raced source' } }
            package { { Add-Content -LiteralPath (Join-Path $script:AgPackage 'skills/git-review/SKILL.md') -Value 'raced package' } }
            gates { { Add-Content -LiteralPath (Join-Path $script:AgRepo '.gitleaks.toml') -Value '# changed scan input' } }
            inventory { { $script:AgTestPlugins[0].enabled = -not $script:AgTestPlugins[0].enabled } }
            registration { { Set-TestFile -Path (Join-Path $script:AgTestNativeRoot 'config.json') -Content '{"changed":true}' } }
            target { { [IO.Directory]::CreateDirectory((Join-Path $script:AgTestNativeRoot 'plugins/ai-agent-dotfiles')) | Out-Null } }
        }
        Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'changed|Inputs changed' "$change race invalidates the plan before mutation"
        Assert-PluginTest ($script:AgTestInstallCalls -eq 0 -and -not (Test-Path (Join-Path $script:AgStateRoot 'pending-install.json'))) 'race detection never reaches native install or pending marker'
    }
    $null = New-PluginFixture 'writer-lock'
    $null = New-AgPluginBuild
    $writer = Enter-AgPluginLock
    try { Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'used by another process|being used' 'existing managed writer lock blocks a second Apply' }
    finally { $writer.Dispose() }
    Assert-PluginTest ($script:AgTestInstallCalls -eq 0) 'writer collision invokes no native mutation'

    Write-Host 'Antigravity: native target mutex spans independent writers'
    $null = New-PluginFixture 'native-target-lock'
    $null = New-AgPluginBuild
    $holderScript = Join-Path $suiteWork 'mutex-holder.ps1'
    Set-TestFile -Path $holderScript -Content (@(
        'param([string] $Name, [string] $ReadyPath, [string] $ReleasePath)',
        '$mutex = [Threading.Mutex]::new($false,$Name)',
        'try {',
        '    if (-not $mutex.WaitOne(0)) { throw "fixture mutex unavailable" }',
        '    [IO.File]::WriteAllText($ReadyPath,"ready")',
        '    $deadline = [DateTime]::UtcNow.AddSeconds(15)',
        '    while (-not (Test-Path -LiteralPath $ReleasePath)) { if ([DateTime]::UtcNow -gt $deadline) { throw "fixture release timed out" }; Start-Sleep -Milliseconds 20 }',
        '} finally { $mutex.ReleaseMutex(); $mutex.Dispose() }'
    ) -join "`n")
    $mutexName = 'Local\ai-agent-dotfiles-antigravity-' + (Get-AgTextHash ([IO.Path]::GetFullPath($script:AgTestNativeRoot).ToLowerInvariant()))
    $readyPath = Join-Path $suiteWork 'mutex-ready'
    $releasePath = Join-Path $suiteWork 'mutex-release'
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh -CommandType Application | Select-Object -First 1).Source)
    foreach ($argument in @('-NoProfile','-File',$holderScript,$mutexName,$readyPath,$releasePath)) { $info.ArgumentList.Add($argument) }
    $info.WorkingDirectory=$suiteWork
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $info.Environment['TEMP']=$suiteWork
    $info.Environment['TMP']=$suiteWork
    $holder = [Diagnostics.Process]::Start($info)
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(5)
        while (-not (Test-Path -LiteralPath $readyPath) -and -not $holder.HasExited -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
        Assert-PluginTest (Test-Path -LiteralPath $readyPath) 'independent fixture writer holds the native target mutex'
        Assert-PluginThrows { Invoke-AgPluginDeploy -DoApply } 'Another managed plugin deployment' 'same native target is locked even with independent writer state'
        Assert-PluginTest ($script:AgTestInstallCalls -eq 0) 'native target collision invokes no mutation'
    }
    finally {
        [IO.File]::WriteAllText($releasePath,'release')
        if (-not $holder.WaitForExit(5000)) { $holder.Kill($true); $holder.WaitForExit() }
        $holder.Dispose()
    }

    Write-Host 'Antigravity: regression checks (git rev-parse ordering, list order jitter, normalized path, corrupt external json)'
    $root = New-PluginFixture 'regression-git-revparse'
    $baselineBuild = New-AgPluginBuild
    $savedGitDir = $env:GIT_DIR
    try {
        $env:GIT_DIR = Join-Path $suiteWork 'missing-git-dir'
        Assert-PluginThrows { New-AgPluginBuild } 'Cannot identify source revision' 'failed git rev-parse HEAD aborts before deleting existing package'
    }
    finally {
        if ($null -eq $savedGitDir) { Remove-Item Env:GIT_DIR -ErrorAction SilentlyContinue } else { $env:GIT_DIR = $savedGitDir }
    }
    Assert-PluginTest ((Test-Path -LiteralPath $script:AgPackage) -and (Get-AgMapDigest (Get-AgTreeFiles $script:AgPackage)) -ceq $baselineBuild.Digest) 'existing package survives failed git rev-parse HEAD'
    Assert-PluginTest (@(Get-ChildItem -LiteralPath $script:AgWork -Directory -Filter 'build-*').Count -eq 0) 'failed build cleans up unmoved stage directory in finally'

    $root = New-PluginFixture 'regression-external-jitter'
    $ext1 = Join-Path $script:AgTestNativeRoot 'plugins/ext-one'
    $ext2 = Join-Path $script:AgTestNativeRoot 'plugins/ext-two'
    Set-TestFile -Path (Join-Path $ext1 'plugin.json') -Content '{"name":"ext-one","version":"1.0.0"}'
    Set-TestFile -Path (Join-Path $ext2 'plugin.json') -Content '{corrupt json'
    $script:AgTestPlugins = @(
        @{ name='ext-one'; path=$ext1; enabled=$true; version='1.0.0'; source='https://example.org/1' },
        @{ name='ext-two'; path=$ext2; enabled=$false; version='1.0.0'; source='https://example.org/2' }
    )
    $null = New-AgPluginBuild
    $script:AgTestInstallMode = 'reorder-external'
    $jitterDeploy = Invoke-AgPluginDeploy -DoApply
    Assert-PluginTest ($jitterDeploy.Action -eq 'unchanged' -and $jitterDeploy.External.Count -eq 2) 'external plugin list order/key jitter and corrupt unrelated plugin.json do not block managed deploy'

    $receiptObj = Read-AgJsonFile $script:AgInstallReceipt
    $receiptObj['Path'] = ([string]$receiptObj['Path']).ToLowerInvariant() + '\.'
    Write-AgJsonFile $script:AgInstallReceipt $receiptObj
    $casePlan = Get-AgPluginPlan
    Assert-PluginTest ($casePlan.Action -eq 'unchanged' -and $casePlan.Reason -eq 'identity-version-and-content-match') 'installed receipt Path comparison normalizes case and trailing dot'

    Write-Host ("Antigravity plugin tests: {0} assertions passed; native and scan operations used isolated stubs." -f $script:AgTestAssertions)
    $resolvedWork = [IO.Path]::GetFullPath($suiteWork)
    $expectedBase = [IO.Path]::GetFullPath((Join-Path $suiteRepo 'tmp/tests/antigravity-plugins'))
    if (-not (Test-SameOrDescendant -Path $resolvedWork -Root $expectedBase) -or $resolvedWork -eq $expectedBase) { throw 'Refuse cleanup outside exact owned test run.' }
    Remove-Item -LiteralPath $resolvedWork -Recurse -Force
}
catch {
    Write-Host "Fixture retained for diagnosis: $suiteWork"
    throw
}
