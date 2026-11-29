#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Build','Status','Deploy')] [string] $Action = 'Status',
    [string] $RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string] $StateRoot,
    [string] $JsonPath,
    [string[]] $ExternalPlugin = @(),
    [switch] $Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'skills-common.ps1')
. (Join-Path $PSScriptRoot 'pinned-tool.ps1')
. (Join-Path $PSScriptRoot 'repo-common.ps1')
$script:AgStateRoot = $null

function Assert-AgPlainPath {
    param([string] $Path)
    Assert-PlainPathNoReparse -Path $Path -AllowMissing -MessagePrefix 'Plugin paths cannot contain reparse points'
}

function Get-AgTextHash {
    param([string] $Text)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

function Get-AgMapDigest {
    param([System.Collections.IDictionary] $Files)
    $rows = @($Files.Keys | Sort-Object -CaseSensitive | ForEach-Object { $_ + ':' + $Files[$_] })
    return Get-AgTextHash ($rows -join [char]10)
}

function Write-AgJsonFile {
    param([string] $Path, [object] $Value)
    Assert-AgPlainPath $Path
    [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 30) + [char]10, [Text.UTF8Encoding]::new($false))
}

function Read-AgJsonFile {
    param([string] $Path)
    Assert-AgPlainPath $Path
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
}

function Get-AgDefaultStateRoot {
    $base = [Environment]::GetFolderPath('LocalApplicationData')
    if ([string]::IsNullOrWhiteSpace($base) -and $env:LOCALAPPDATA) { $base = $env:LOCALAPPDATA }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'AppData\Local' }
    return (Join-Path $base 'ai-agent-dotfiles.deploy\antigravity')
}

function Test-AgDefaultAbsolutePath {
    param([string] $Value, [string] $ExpectedFullPath)
    if ([string]::IsNullOrWhiteSpace($Value) -or -not [string]::Equals($Value, $Value.Trim(), [StringComparison]::Ordinal)) { return $false }
    if (-not [IO.Path]::IsPathFullyQualified($Value)) { return $false }
    $segments = @($Value.Split([char[]]@('\','/')))
    if (@($segments | Where-Object { [string]::Equals($_, '..', [StringComparison]::Ordinal) }).Count -gt 0) { return $false }
    # Reject trailing spaces or dots on non-'.' segments, which Win32 GetFullPath strips.
    if (@($segments | Where-Object { $_.Length -gt 0 -and -not [string]::Equals($_, '.', [StringComparison]::Ordinal) -and ($_ -match '[\s\.]$') }).Count -gt 0) { return $false }
    try {
        return [string]::Equals([IO.Path]::GetFullPath($Value).TrimEnd('\','/'), $ExpectedFullPath.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase)
    }
    catch { return $false }
}

function Test-AgDefaultRelativeDir {
    param([string] $Value, [string] $ExpectedName)
    if ([string]::IsNullOrWhiteSpace($Value) -or -not [string]::Equals($Value, $Value.Trim(), [StringComparison]::Ordinal)) { return $false }
    if ([IO.Path]::IsPathRooted($Value)) { return $false }
    $segments = @($Value.Split([char[]]@('\','/')))
    if (@($segments | Where-Object { [string]::Equals($_, '..', [StringComparison]::Ordinal) }).Count -gt 0) { return $false }
    $significant = @($segments | Where-Object { $_.Length -gt 0 -and -not [string]::Equals($_, '.', [StringComparison]::Ordinal) })
    return ($significant.Count -eq 1 -and [string]::Equals($significant[0], $ExpectedName, [StringComparison]::OrdinalIgnoreCase))
}

function Initialize-AgPluginContext {
    param([string] $Root, [string] $StateRoot = '')
    $userProfile = [Environment]::GetFolderPath('UserProfile')
    $defaultGeminiDir = [IO.Path]::GetFullPath((Join-Path $userProfile '.gemini')).TrimEnd('\','/')
    $defaultAppDataDir = [IO.Path]::GetFullPath((Join-Path $userProfile '.gemini/antigravity')).TrimEnd('\','/')
    foreach ($variable in 'ANTIGRAVITY_GEMINI_DIR','ANTIGRAVITY_CONFIG_REL_DIR','ANTIGRAVITY_APP_DATA_DIR','JETSKI_APP_DATA_DIR') {
        $override = [Environment]::GetEnvironmentVariable($variable)
        if ([string]::IsNullOrEmpty($override)) { continue }
        $isDefault = switch -Exact -CaseSensitive ($variable) {
            'ANTIGRAVITY_GEMINI_DIR'     { Test-AgDefaultAbsolutePath -Value $override -ExpectedFullPath $defaultGeminiDir }
            'ANTIGRAVITY_CONFIG_REL_DIR' { Test-AgDefaultRelativeDir  -Value $override -ExpectedName 'config' }
            'ANTIGRAVITY_APP_DATA_DIR'   { Test-AgDefaultAbsolutePath -Value $override -ExpectedFullPath $defaultAppDataDir }
            'JETSKI_APP_DATA_DIR'        { Test-AgDefaultRelativeDir  -Value $override -ExpectedName 'antigravity' }
            default                      { $false }
        }
        if ($isDefault) { continue }
        throw 'Native configuration overrides are unsupported until their target contract is verified.'
    }
    $script:AgRepo = (Resolve-Path -LiteralPath $Root).Path
    Assert-AgPlainPath $script:AgRepo
    $script:AgWork = Join-Path $script:AgRepo 'tmp/antigravity'
    $script:AgPackage = Join-Path $script:AgWork 'plugins/ai-agent-dotfiles'
    $script:AgBuildReceipt = Join-Path $script:AgWork 'build.json'

    $resolvedStateRoot = if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        [IO.Path]::GetFullPath($StateRoot)
    } elseif ($script:AgStateRoot -and (Test-SameOrDescendant -Path $script:AgStateRoot -Root $script:AgRepo)) {
        $script:AgStateRoot
    } else {
        Get-AgDefaultStateRoot
    }
    $script:AgStateRoot = $resolvedStateRoot
    Assert-AgPlainPath $script:AgStateRoot
    $script:AgInstallReceipt = Join-Path $script:AgStateRoot 'installed.json'
    $script:AgConfigPath = Join-Path $script:AgRepo 'harness-source/antigravity/plugins.psd1'
    Assert-AgPlainPath $script:AgConfigPath
    $script:AgLoadedConfigHash = (Get-FileHash -LiteralPath $script:AgConfigPath -Algorithm SHA256).Hash
    $script:AgConfig = Import-PowerShellDataFile -LiteralPath $script:AgConfigPath
    if ((Get-FileHash -LiteralPath $script:AgConfigPath -Algorithm SHA256).Hash -cne $script:AgLoadedConfigHash) { throw 'Plugin configuration changed during loading.' }
    if (($script:AgConfig.Keys | Sort-Object) -join ',' -cne 'ExternalPlugins,ManagedPlugin,NativeValidationComponents,SchemaVersion' -or $script:AgConfig.SchemaVersion -ne 1) { throw 'Unsupported plugin configuration schema.' }
    $components = @($script:AgConfig.NativeValidationComponents)
    if ($components.Count -ne 6 -or @($components | Sort-Object -Unique).Count -ne 6 -or 'skills' -cnotin $components -or
        @($components | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '^[A-Za-z][A-Za-z0-9]*$' }).Count) { throw 'Invalid native validation component schema data.' }
    $managed = $script:AgConfig.ManagedPlugin
    if ($managed -isnot [hashtable] -or ($managed.Keys | Sort-Object) -join ',' -cne 'Description,DisplayName,Name,Skills,Version' -or
        $managed.Name -cne 'ai-agent-dotfiles' -or $managed.Version -cnotmatch '^\d+\.\d+\.\d+$' -or
        [string]::IsNullOrWhiteSpace($managed.DisplayName) -or [string]::IsNullOrWhiteSpace($managed.Description)) { throw 'Invalid managed plugin identity or unsupported components.' }
    $names = @($managed.Skills)
    if ($names.Count -lt 1 -or @($names | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '^[a-z0-9][a-z0-9-]*$' }).Count -or
        @($names | Sort-Object -Unique).Count -ne $names.Count) {
        throw 'Invalid managed plugin skill selection.'
    }
    foreach ($name in $names) {
        $source = Join-Path $script:AgRepo ('skills-source/shared/' + $name)
        Assert-AgPlainPath $source
        if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw 'Selected skill is missing SKILL.md.' }
        Assert-SkillTreeNoReparsePoint -Root $source
        if (-not (Test-Path -LiteralPath (Join-Path $source 'SKILL.md') -PathType Leaf)) { throw 'Selected skill is missing SKILL.md.' }
    }
    foreach ($external in @($script:AgConfig.ExternalPlugins)) {
        if ($external -isnot [hashtable] -or ($external.Keys | Sort-Object) -join ',' -cne 'Enabled,Name,Source,Version' -or
            $external.Name -cnotmatch '^[a-z0-9][a-z0-9-]*$' -or $external.Name -eq $managed.Name -or
            ($external.Source -cnotmatch '^https://[^\s]+$' -and $external.Source -cnotmatch '^[a-z0-9][a-z0-9-]*$') -or
            [string]::IsNullOrWhiteSpace($external.Version) -or $external.Enabled -isnot [bool]) { throw 'Invalid read-only external plugin expectation.' }
    }
    if (@($script:AgConfig.ExternalPlugins | ForEach-Object Name | Sort-Object -Unique).Count -ne @($script:AgConfig.ExternalPlugins).Count) { throw 'Duplicate external plugin identity.' }
    Assert-AgPlainPath $script:AgWork
    $script:AgNative = @(Get-Command agy -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    $script:AgNative = if ($script:AgNative.Count) { $script:AgNative[0].Source } else { $null }
}

function Get-AgManifestText {
    $managed = $script:AgConfig.ManagedPlugin
    $manifest = [ordered]@{
        '$schema' = 'https://antigravity.google/schemas/v1/plugin.json'
        name = $managed.Name
        displayName = $managed.DisplayName
        version = $managed.Version
        description = $managed.Description
    }
    return (ConvertTo-Json -InputObject $manifest) + [char]10
}

function Get-AgExpectedFiles {
    $files = [ordered]@{ 'plugin.json' = (Get-AgTextHash (Get-AgManifestText)) }
    foreach ($name in @($script:AgConfig.ManagedPlugin.Skills | Sort-Object)) {
        $root = Join-Path $script:AgRepo ('skills-source/shared/' + $name)
        Assert-AgPlainPath $root
        Assert-SkillTreeNoReparsePoint -Root $root
        foreach ($file in @(Get-ChildItem -LiteralPath $root -File -Recurse -Force | Sort-Object FullName)) {
            if ($file.Name -like 'CREATION-LOG.md') { continue }
            $relative = [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\','/')
            $files['skills/' + $name + '/' + $relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    return ,$files
}

function Get-AgTreeFiles {
    param([string] $Root)
    Assert-AgPlainPath $Root
    Assert-SkillTreeNoReparsePoint -Root $Root
    $files = [ordered]@{}
    foreach ($file in @(Get-ChildItem -LiteralPath $Root -File -Recurse -Force | Sort-Object FullName)) {
        $relative = [IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\','/')
        $files[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return ,$files
}

function Invoke-AgNativeCommand {
    param([string[]] $Arguments)
    if (-not $script:AgNative) { throw 'agy is unavailable; native validation remains incomplete.' }
    $res = Invoke-BoundedProcess -FilePath $script:AgNative -Arguments $Arguments -WorkingDirectory $script:AgRepo -TimeoutSeconds 120 -TimeoutMessage 'Native command timed out; mutating calls require readback before recovery.'
    return @{ Code = $res.ExitCode; Out = $res.StdOut; Error = $res.StdErr }
}

function Get-AgNativeValidation {
    param([string] $Root)
    $result = Invoke-AgNativeCommand @('plugin','validate',$Root,'--strict','--json')
    if ($result.Code -ne 0) { throw 'Native strict plugin validation failed.' }
    $data = ConvertFrom-Json -InputObject $result.Out -AsHashtable
    if ($data -isnot [hashtable]) { throw 'Unknown native validation schema.' }
    foreach ($key in 'dir','components','findings','agentPluginsSpec') { if (-not $data.ContainsKey($key)) { throw 'Unknown native validation schema.' } }
    if ($data.dir -isnot [string] -or $data.agentPluginsSpec -isnot [bool] -or $data.components -isnot [hashtable] -or $data.findings -isnot [array] -or
        @($data.Keys | Where-Object { $_ -notin @('dir','manifest','name','agentPluginsSpec','components','findings') }).Count) { throw 'Unknown native validation schema.' }
    # This package permits only skills. Check every other reported component is absent,
    # without adding handlers or dependencies for the native loader's other capabilities.
    if ((($data.components.Keys | Sort-Object -CaseSensitive) -join ',') -cne (($script:AgConfig.NativeValidationComponents | Sort-Object -CaseSensitive) -join ',')) { throw 'Unknown native component schema.' }
    foreach ($entry in $data.components.GetEnumerator()) {
        $expected = if ($entry.Key -ceq 'skills') { @($script:AgConfig.ManagedPlugin.Skills).Count } else { 0 }
        if (($entry.Value -isnot [int] -and $entry.Value -isnot [long]) -or $entry.Value -ne $expected) { throw 'Native validation found unexpected components.' }
    }
    foreach ($finding in @($data.findings)) {
        if (-not $finding.ContainsKey('severity') -or $finding.severity -notin @('note')) { throw 'Native validation has warnings, errors or unknown findings.' }
    }
    return $data
}

function Invoke-AgPackageScan {
    param([string] $Root)
    $tool = Get-PinnedToolExecutable -LockPath (Join-Path $script:AgRepo 'tools/gitleaks/gitleaks.lock.json')
    $res = Invoke-BoundedProcess -FilePath $tool.Executable -Arguments @('detect','--no-git','--source',$Root,'--redact','--config',(Join-Path $script:AgRepo '.gitleaks.toml')) -TimeoutSeconds 120 -TimeoutMessage 'Package secret scan timed out.'
    if ($res.ExitCode -ne 0) { throw 'Pinned package secret scan failed (redacted scanner output is not published).' }
}

function Get-AgGateFingerprint {
    if ((Get-FileHash -LiteralPath $script:AgConfigPath -Algorithm SHA256).Hash -cne $script:AgLoadedConfigHash) { throw 'Plugin configuration changed; reload context and review again.' }
    $paths = @('.gitleaks.toml','tools/gitleaks/gitleaks.lock.json','harness-source/antigravity/plugins.psd1')
    $map = [ordered]@{}
    foreach ($path in $paths) {
        Assert-AgPlainPath (Join-Path $script:AgRepo $path)
        $map[$path] = (Get-FileHash -LiteralPath (Join-Path $script:AgRepo $path) -Algorithm SHA256).Hash
    }
    return Get-AgMapDigest $map
}

function Enter-AgPluginLock {
    param([string] $LockRoot = $script:AgStateRoot)
    [IO.Directory]::CreateDirectory($LockRoot) | Out-Null
    Assert-AgPlainPath (Join-Path $LockRoot 'writer.lock')
    return [IO.File]::Open((Join-Path $LockRoot 'writer.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
}

function New-AgPluginBuild {
    $lock = Enter-AgPluginLock -LockRoot $script:AgWork
    $stage = Join-Path $script:AgWork ('build-' + [Guid]::NewGuid().ToString('N'))
    $old = $null
    try {
        $expected = Get-AgExpectedFiles
        $digest = Get-AgMapDigest $expected
        $gate = Get-AgGateFingerprint
        $version = $null
        if ($script:AgNative) {
            $versionProbe = Invoke-AgNativeCommand @('--version')
            if ($versionProbe.Code -ne 0) { throw 'Cannot identify agy version for the build.' }
            $version = $versionProbe.Out.Trim()
        }
        if (Test-Path -LiteralPath $script:AgPackage) {
            if (-not (Test-Path -LiteralPath $script:AgBuildReceipt)) { throw 'Unowned candidate directory; preserve it for review.' }
            $old = Read-AgJsonFile $script:AgBuildReceipt
            if ($old.Name -cne 'ai-agent-dotfiles' -or (Get-AgMapDigest (Get-AgTreeFiles $script:AgPackage)) -cne $old.Digest) { throw 'Candidate was modified outside the builder; preserve it for review.' }
        }
        [IO.Directory]::CreateDirectory((Join-Path $stage 'skills')) | Out-Null
        foreach ($name in $script:AgConfig.ManagedPlugin.Skills) {
            $destination = Join-Path $stage ('skills/' + $name)
            Copy-SkillTree -SourceRoot (Join-Path $script:AgRepo ('skills-source/shared/' + $name)) -DestinationRoot $destination
            foreach ($file in @(Get-ChildItem -LiteralPath $destination -File -Recurse -Force | Where-Object Name -Like 'CREATION-LOG.md')) { Remove-Item -LiteralPath $file.FullName -Force }
        }
        [IO.File]::WriteAllText((Join-Path $stage 'plugin.json'), (Get-AgManifestText), [Text.UTF8Encoding]::new($false))
        if ((Get-AgMapDigest (Get-AgTreeFiles $stage)) -cne $digest) { throw 'Source changed while copying the candidate.' }
        $scratch = Join-Path $script:AgWork 'temp'
        [IO.Directory]::CreateDirectory($scratch) | Out-Null
        $previousTemp = $env:TEMP
        $previousTmp = $env:TMP
        try {
            $env:TEMP = $scratch
            $env:TMP = $scratch
            Invoke-SecretScanGate -RepoRoot $script:AgRepo | Out-Host
        }
        finally { $env:TEMP = $previousTemp; $env:TMP = $previousTmp }
        Invoke-AgPackageScan $stage
        $validation = if ($script:AgNative) { Get-AgNativeValidation $stage } else { $null }
        if ((Get-AgMapDigest (Get-AgExpectedFiles)) -cne $digest -or (Get-AgMapDigest (Get-AgTreeFiles $stage)) -cne $digest) { throw 'Source or candidate changed during build gates.' }
        if ((Get-AgGateFingerprint) -cne $gate) { throw 'Build gate inputs changed during scanning.' }
        $revision = (& git -C $script:AgRepo rev-parse HEAD | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($revision)) { throw 'Cannot identify source revision.' }
        Assert-AgPlainPath $script:AgPackage
        if (Test-Path -LiteralPath $script:AgPackage) {
            if ((Get-AgMapDigest (Get-AgTreeFiles $script:AgPackage)) -cne $old.Digest) { throw 'Previous candidate changed during build gates; preserve it.' }
        }
        if (Test-Path -LiteralPath $script:AgPackage) { Remove-Item -LiteralPath $script:AgPackage -Recurse -Force }
        [IO.Directory]::CreateDirectory((Split-Path -Parent $script:AgPackage)) | Out-Null
        Move-Item -LiteralPath $stage -Destination $script:AgPackage
        $receipt = [ordered]@{
            SchemaVersion=1; Name='ai-agent-dotfiles'; Version=$script:AgConfig.ManagedPlugin.Version
            Digest=$digest; Files=$expected; SourceRevision=$revision; GateFingerprint=$gate
            CanonicalScan='PASS'; PackageScan='PASS'; NativeValidation=$(if ($validation) { 'PASS' } else { 'UNKNOWN' }); NativeVersion=$version
        }
        Write-AgJsonFile $script:AgBuildReceipt $receipt
        return $receipt
    }
    finally {
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        $lock.Dispose()
    }
}

function Get-AgRegistrationHash {
    param([string] $ConfigRoot)
    $path = Join-Path $ConfigRoot 'config.json'
    Assert-AgPlainPath $path
    if (-not (Test-Path -LiteralPath $path)) { return 'missing' }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}

function ConvertTo-AgCanonicalValue {
    param([object] $Value)
    if ($Value -is [System.Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($key in @($Value.Keys | Sort-Object -CaseSensitive)) {
            $ordered[$key] = ConvertTo-AgCanonicalValue $Value[$key]
        }
        return $ordered
    }
    if ($Value -is [System.Collections.IList]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) {
            $list.Add((ConvertTo-AgCanonicalValue $item))
        }
        return , $list.ToArray()
    }
    return $Value
}

function Get-AgCanonicalPluginListJson {
    param([AllowEmptyCollection()] [object[]] $Plugins)
    $sorted = @($Plugins | Sort-Object -Property @{ Expression = { [string]$_['name'] } }, @{ Expression = { [string]$_['path'] } } | ForEach-Object {
        ConvertTo-AgCanonicalValue $_
    })
    return (ConvertTo-Json -InputObject @($sorted) -Depth 30 -Compress)
}

function Get-AgInventoryToken {
    param([hashtable] $Inventory)
    $plugins = @($Inventory.Plugins | Sort-Object -Property @{ Expression = { [string]$_['name'] } }, @{ Expression = { [string]$_['path'] } } | ForEach-Object {
        ConvertTo-AgCanonicalValue $_
    })
    return Get-AgTextHash (ConvertTo-Json -InputObject @{ Version=$Inventory.Version; ConfigRoot=$Inventory.ConfigRoot; Plugins=$plugins } -Depth 30 -Compress)
}

function Enter-AgDeploymentMutex {
    param([string] $ConfigRoot)
    $name = 'Local\ai-agent-dotfiles-antigravity-' + (Get-AgTextHash ([IO.Path]::GetFullPath($ConfigRoot).ToLowerInvariant()))
    $mutex = [Threading.Mutex]::new($false,$name)
    try { if (-not $mutex.WaitOne(0)) { throw 'Another managed plugin deployment owns this native target.' } }
    catch { $mutex.Dispose(); throw }
    return $mutex
}

function Read-AgTargetSnapshot {
    param([string] $Path)
    $snapshot = @{ Path=$Path; Present=$false; Files=$null; Identity=$null; Error=$null }
    try {
        Assert-AgPlainPath $Path
        if (Test-Path -LiteralPath $Path) {
            $snapshot.Present=$true
            $snapshot.Files=Get-AgTreeFiles $Path
            if (Test-Path -LiteralPath (Join-Path $Path 'plugin.json')) {
                $manifest=Read-AgJsonFile (Join-Path $Path 'plugin.json')
                $snapshot.Identity=@{ Name=$manifest['name']; Version=$manifest['version'] }
            }
        }
    }
    catch { $snapshot.Error=$_.Exception.Message }
    return $snapshot
}

function Get-AgInventory {
    $version = Invoke-AgNativeCommand @('--version')
    if ($version.Code -ne 0) { throw 'Cannot identify agy version.' }
    $listing = Invoke-AgNativeCommand @('plugin','list','--json')
    if ($listing.Code -ne 0) { throw 'Cannot read native plugin inventory.' }
    $plugins = ConvertFrom-Json -InputObject $listing.Out -AsHashtable -NoEnumerate
    if ($plugins -isnot [array]) { throw 'Unknown native plugin inventory schema.' }
    foreach ($plugin in $plugins) {
        if ($plugin -isnot [hashtable] -or -not $plugin.ContainsKey('name') -or -not $plugin.ContainsKey('path') -or
            -not $plugin.ContainsKey('enabled') -or $plugin.name -isnot [string] -or $plugin.path -isnot [string] -or
            $plugin.enabled -isnot [bool] -or [string]::IsNullOrWhiteSpace($plugin.name) -or -not [IO.Path]::IsPathFullyQualified($plugin.path)) { throw 'Unknown native plugin entry schema.' }
    }
    return @{ Version=$version.Out.Trim(); Plugins=@($plugins); ConfigRoot=(Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini/config') }
}

function Get-AgFileChanges {
    param([System.Collections.IDictionary] $Before, [System.Collections.IDictionary] $After)
    return [ordered]@{
        Added=@($After.Keys | Where-Object { -not $Before.Contains($_) } | Sort-Object)
        Changed=@($After.Keys | Where-Object { $Before.Contains($_) -and $Before[$_] -cne $After[$_] } | Sort-Object)
        Removed=@($Before.Keys | Where-Object { -not $After.Contains($_) } | Sort-Object)
    }
}

function Get-AgInstalledFiles {
    param([string] $Root)
    # Native-generated metadata is handled explicitly after the installed contract is known.
    return Get-AgTreeFiles $Root
}

function Get-AgPluginPlan {
    $expected = Get-AgExpectedFiles
    $digest = Get-AgMapDigest $expected
    $inventory = Get-AgInventory
    $managed = $script:AgConfig.ManagedPlugin
    $plan = [ordered]@{
        SchemaVersion=1; Action='blocked'; Reason='candidate-missing'; NativeVersion=$inventory.Version
        ApplyRequirement='not-applicable'
        InventoryToken=(Get-AgInventoryToken $inventory); RegistrationHash=(Get-AgRegistrationHash $inventory.ConfigRoot)
        ConfigRoot=$inventory.ConfigRoot; Name=$managed.Name; Version=$managed.Version; Skills=@($managed.Skills)
        Package=$script:AgPackage; Digest=$digest; GateFingerprint=(Get-AgGateFingerprint); SourceRevision=$null; Enabled=$null; InstalledPath=$null
        Changes=(Get-AgFileChanges ([ordered]@{}) $expected); CanonicalScan='UNKNOWN'; PackageScan='UNKNOWN'; NativeValidation='UNKNOWN'
        NativeAction=$null; WriteScope=@(); External=@(); ExternalExpectations=@()
        Limitations=@('Native App is not locked by this script.','Downgrades and automatic rollback remain blocked.',"Installation may immediately enable the $(@($managed.Skills).Count) selected skills.")
    }
    if ((Test-Path -LiteralPath $script:AgPackage) -and (Test-Path -LiteralPath $script:AgBuildReceipt)) {
        $build = Read-AgJsonFile $script:AgBuildReceipt
        if ($build.Name -ceq $managed.Name -and $build.Version -ceq $managed.Version -and $build.Digest -ceq $digest) {
            $actual = Get-AgTreeFiles $script:AgPackage
            if ((Get-AgMapDigest $actual) -ceq $digest -and $build.GateFingerprint -ceq (Get-AgGateFingerprint)) {
                $plan.SourceRevision = $build.SourceRevision
                $plan.CanonicalScan = $build.CanonicalScan
                $plan.PackageScan = $build.PackageScan
                if ($build.NativeVersion -ceq $inventory.Version) { $plan.NativeValidation = $build.NativeValidation }
            }
        }
    }
    $targetMatches = [Collections.Generic.List[object]]::new()
    foreach ($plugin in @($inventory.Plugins)) {
        $isTarget = $plugin.name -ieq $managed.Name
        if (-not $isTarget) {
            $manifestPath = Join-Path $plugin.path 'plugin.json'
            try {
                if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
                    $manifest = Read-AgJsonFile $manifestPath
                    if ($manifest -is [hashtable] -and $manifest.ContainsKey('name') -and $manifest.name -ieq $managed.Name) {
                        $isTarget = $true
                    }
                }
            }
            catch {
                # Unrelated third-party plugin manifest read/parse errors must not abort managed plugin status.
            }
        }
        if ($isTarget) { $targetMatches.Add($plugin) }
        else {
            $plan.External += @{ Name=$plugin.name; Enabled=$plugin.enabled; Version=$(if ($plugin.ContainsKey('version')) { $plugin.version } else { 'UNKNOWN' }); Source=$(if ($plugin.ContainsKey('source')) { $plugin.source } else { 'UNKNOWN' }) }
        }
    }
    foreach ($expectation in @($script:AgConfig.ExternalPlugins)) {
        $found = @($plan.External | Where-Object Name -CEQ $expectation.Name)
        $isMarketplace = $expectation.Source -cmatch '^[a-z0-9][a-z0-9-]*$'
        $installTarget = if ($isMarketplace) { "$($expectation.Name)@$($expectation.Source)" } else { $null }
        $state = 'UNKNOWN'
        $extAction = 'blocked'
        $extReason = 'unavailable-external-provenance'
        if ($found.Count -gt 1) {
            $state = 'blocked'
            $extReason = 'ambiguous-native-identity'
        }
        elseif ($found.Count -eq 0) {
            $extTarget = Join-Path $inventory.ConfigRoot ('plugins/' + $expectation.Name)
            Assert-AgPlainPath $extTarget
            if (Test-Path -LiteralPath (Join-Path $script:AgStateRoot ("pending-external-$($expectation.Name).json"))) {
                $state = 'blocked'
                $extReason = 'previous-install-needs-readback-review'
            }
            elseif (Test-Path -LiteralPath $extTarget) {
                $state = 'blocked'
                $extReason = 'unregistered-target-directory'
            }
            else {
                $state = 'missing'
                if (-not $isMarketplace) { $extReason = 'non-marketplace-source-unmanaged' }
                elseif (-not $expectation.Enabled) { $extReason = 'install-would-enable' }
                else { $extAction = 'install'; $extReason = 'missing-marketplace-plugin' }
            }
        }
        elseif ($found[0].Version -ne 'UNKNOWN' -and $found[0].Source -ne 'UNKNOWN') {
            $versionMatch = ($expectation.Version -ceq 'ANY') -or ($found[0].Version -ceq $expectation.Version)
            if ($versionMatch -and $found[0].Source -ceq $expectation.Source -and $found[0].Enabled -eq $expectation.Enabled) {
                $state = 'unchanged'
                $extAction = 'unchanged'
                $extReason = 'identity-source-and-enabled-match'
            }
            else {
                $state = 'different'
                $extReason = 'external-drift-or-update-blocked'
            }
        }
        $plan.ExternalExpectations += [ordered]@{
            Name=$expectation.Name; State=$state; Action=$extAction; Reason=$extReason
            InstallTarget=$installTarget; Expected=$expectation
            Installed=$(if ($found.Count -eq 1) { $found[0] } else { $null })
        }
    }
    if (Test-Path -LiteralPath (Join-Path $script:AgStateRoot 'pending-install.json')) { $plan.Reason='previous-install-needs-readback-review'; return $plan }
    if ($targetMatches.Count -gt 1) { $plan.Reason='ambiguous-native-identity'; return $plan }
    if ($targetMatches.Count -eq 1) {
        $plan.InstalledPath = $targetMatches[0].path
        $plan.Enabled = $targetMatches[0].enabled
        $live = if (Test-Path -LiteralPath $plan.InstalledPath) { Get-AgInstalledFiles $plan.InstalledPath } else { [ordered]@{} }
        $plan.Changes = Get-AgFileChanges $live $expected

        $plan.Reason = 'same-name-unknown-owner'
        if (-not (Test-Path -LiteralPath $script:AgInstallReceipt)) { return $plan }
        $installed = Read-AgJsonFile $script:AgInstallReceipt
        if ($installed.Name -cne $managed.Name -or [string]::IsNullOrWhiteSpace([string]$installed.Path) -or ([IO.Path]::GetFullPath([string]$installed.Path) -ine [IO.Path]::GetFullPath($plan.InstalledPath)) -or $installed.SchemaVersion -ne 1) { return $plan }

        if ((Get-AgMapDigest $live) -cne $installed.Digest) { $plan.Reason='installed-content-drift'; return $plan }
        if ($installed.Version -ceq $managed.Version) {
            if ($installed.Digest -cne $digest) { $plan.Reason='same-version-different-content'; return $plan }
            $plan.Action = 'unchanged'; $plan.Reason = 'identity-version-and-content-match'; return $plan
        }
        if ([version]$managed.Version -le [version]$installed.Version) { $plan.Reason='downgrade-or-version-reuse'; return $plan }
        $plan.Action = 'update'
        $plan.Reason = 'version-upgrade'
        $plan.ApplyRequirement = if ($plan.CanonicalScan -ceq 'PASS' -and $plan.PackageScan -ceq 'PASS' -and $plan.NativeValidation -ceq 'PASS') { 'none' } else { 'build-with-current-agy-before-apply' }
        if ($plan.ApplyRequirement -ne 'none') {
            $plan.NextStep = 'Build with the current agy before Apply. Run pwsh -NoProfile -File scripts/agent-dotfiles.ps1 antigravity build, then repeat antigravity deploy -DryRun.'
        }
        $plan.NativeAction = @('plugin', 'uninstall', $managed.Name, '&&', 'plugin', 'install', $script:AgPackage)
        $plan.WriteScope = @($plan.InstalledPath, (Join-Path $inventory.ConfigRoot 'config.json'), 'Pre-update live backup retained; other plugins unchanged.')
        return $plan
    }
    $target = Join-Path $inventory.ConfigRoot 'plugins/ai-agent-dotfiles'
    Assert-AgPlainPath $target
    if (Test-Path -LiteralPath $target) { $plan.Reason='unregistered-target-directory'; return $plan }
    if (Test-Path -LiteralPath $script:AgInstallReceipt) { $plan.Reason='recorded-installation-missing'; return $plan }
    if (-not (Test-Path -LiteralPath $script:AgPackage) -or -not (Test-Path -LiteralPath $script:AgBuildReceipt)) { return $plan }
    $build = Read-AgJsonFile $script:AgBuildReceipt
    $plan.SourceRevision = $build.SourceRevision
    $actual = Get-AgTreeFiles $script:AgPackage
    if ($build.Name -cne $managed.Name -or $build.Version -cne $managed.Version -or $build.Digest -cne $digest -or
        (Get-AgMapDigest $actual) -cne $digest -or $build.GateFingerprint -cne (Get-AgGateFingerprint)) { $plan.Reason='source-candidate-or-gates-changed'; return $plan }
    $plan.CanonicalScan = $build.CanonicalScan
    $plan.PackageScan = $build.PackageScan
    $plan.NativeValidation = $build.NativeValidation
    if ($build.CanonicalScan -cne 'PASS' -or $build.PackageScan -cne 'PASS' -or $build.NativeValidation -cne 'PASS' -or $build.NativeVersion -cne $inventory.Version) { $plan.Reason='build-gates-incomplete-or-native-version-changed'; return $plan }
    $plan.Action = 'install'; $plan.Reason = 'first-install'
    $plan.NativeAction = @('plugin','install',$script:AgPackage)
    $plan.WriteScope = @($target,(Join-Path $inventory.ConfigRoot 'config.json'),'Native CLI logs and registration state; other plugins must remain unchanged.')
    return $plan
}

function Invoke-AgExternalPluginInstall {
    param([string[]] $Names)
    if (@($Names).Count -eq 0) { return ,@() }
    $clean = @($Names | ForEach-Object { $_ -split ',' })
    if ($clean.Count -eq 0 -or @($clean | Where-Object { $_ -cnotmatch '^[a-z0-9][a-z0-9-]*$' }).Count -gt 0 -or
        @($clean | Sort-Object -Unique).Count -ne $clean.Count) { throw 'Invalid external plugin target.' }
    $declared = @($script:AgConfig.ExternalPlugins | ForEach-Object Name)
    foreach ($name in $clean) {
        if ($name -cnotin $declared) { throw "Unknown external plugin expectation: $name" }
    }
    return ,$clean
}

function Invoke-AgPluginDeploy {
    param([switch] $DoApply, [string[]] $ExternalNames = @())
    $plan = Get-AgPluginPlan
    $targetsExternal = Invoke-AgExternalPluginInstall -Names $ExternalNames
    if ($targetsExternal.Count -gt 0) {
        if (-not $DoApply) {
            $selected = @(foreach ($name in $targetsExternal) {
                $expectation = @($plan.ExternalExpectations | Where-Object Name -CEQ $name)[0]
                [ordered]@{ Name = $expectation.Name; Action = $expectation.Action; Reason = $expectation.Reason }
            })
            $plan.Insert(0, 'SelectedExternalPlugins', $selected)
            return $plan
        }
        $pendingInstall = @()
        foreach ($name in $targetsExternal) {
            $exp = @($plan.ExternalExpectations | Where-Object Name -CEQ $name)[0]
            if ($exp.State -ceq 'unchanged') { continue }
            if ($exp.Action -cne 'install') { throw "External plugin deployment blocked ($name): $($exp.Reason)" }
            $pendingInstall += $name
        }
        if ($pendingInstall.Count -eq 0) { return $plan }
        $mutex = Enter-AgDeploymentMutex $plan.ConfigRoot
        $lock = $null
        try {
            $lock = Enter-AgPluginLock
            foreach ($name in $pendingInstall) {
                $current = Get-AgPluginPlan
                $exp = @($current.ExternalExpectations | Where-Object Name -CEQ $name)[0]
                if ($exp.State -ceq 'unchanged') { continue }
                if ($exp.Action -cne 'install') { throw "External plugin state changed before install ($name): $($exp.Reason)" }
                $before = Get-AgInventory
                if ((Get-AgInventoryToken $before) -cne $current.InventoryToken -or (Get-AgRegistrationHash $current.ConfigRoot) -cne $current.RegistrationHash) {
                    throw 'Native state changed before external plugin installation.'
                }
                $attempt = Join-Path $script:AgStateRoot ("attempt-ext-$name-" + [Guid]::NewGuid().ToString('N'))
                [IO.Directory]::CreateDirectory($attempt) | Out-Null
                Write-AgJsonFile (Join-Path $attempt 'pre-state.json') @{ Plan=$current; Inventory=$before; Target=$name }
                $pendingMarker = Join-Path $script:AgStateRoot "pending-external-$name.json"
                Write-AgJsonFile $pendingMarker @{ Attempt=$attempt; Name=$name; InstallTarget=$exp.InstallTarget }
                $native = $null
                $failure = $null
                try { $native = Invoke-AgNativeCommand @('plugin','install',$exp.InstallTarget) }
                catch { $failure = $_.Exception.Message }
                $after = $null
                try { $after = Get-AgInventory } catch { $failure = 'Native readback unavailable; external installation state UNKNOWN.' }
                $approvedPath = Join-Path $current.ConfigRoot ('plugins/' + $name)
                $snapshots = @((Read-AgTargetSnapshot $approvedPath))
                if ($after) {
                    foreach ($entry in @($after.Plugins | Where-Object name -IEQ $name)) {
                        if ([IO.Path]::GetFullPath($entry.path) -ine [IO.Path]::GetFullPath($approvedPath)) { $snapshots += Read-AgTargetSnapshot $entry.path }
                    }
                }
                Write-AgJsonFile (Join-Path $attempt 'result.json') @{ Native=$native; Failure=$failure; Inventory=$after; Targets=$snapshots }
                if ($failure -or -not $native -or $native.Code -ne 0 -or -not $after) {
                    throw "External plugin install failed or is uncertain ($name); inspect the retained attempt and do not blindly retry."
                }
                $installedMatches = @($after.Plugins | Where-Object name -CEQ $name)
                if ($installedMatches.Count -ne 1) { throw "External installation readback has unexpected count for $name." }
                $installedEntry = $installedMatches[0]
                if ([IO.Path]::GetFullPath($installedEntry.path) -ine [IO.Path]::GetFullPath($approvedPath)) {
                    throw "External installation used an unexpected path for $name."
                }
                if (-not $installedEntry.ContainsKey('source') -or $installedEntry.source -cne $exp.Expected.Source -or -not $installedEntry.enabled) {
                    throw "External installation metadata mismatch for $name."
                }
                if ($exp.Expected.Version -cne 'ANY' -and (-not $installedEntry.ContainsKey('version') -or $installedEntry.version -cne $exp.Expected.Version)) {
                    throw "External installation version mismatch for $name."
                }
                $oldOthers = @($before.Plugins | Where-Object name -CNE $name)
                $newOthers = @($after.Plugins | Where-Object name -CNE $name)
                if ((Get-AgCanonicalPluginListJson $oldOthers) -cne (Get-AgCanonicalPluginListJson $newOthers)) {
                    throw 'Other plugin inventory changed during external installation; stop.'
                }
                Remove-Item -LiteralPath $pendingMarker
                $readback = Get-AgPluginPlan
                $afterExp = @($readback.ExternalExpectations | Where-Object Name -CEQ $name)[0]
                if ($afterExp.State -cne 'unchanged') { throw "Post-install external preview did not converge to unchanged for $name." }
                $plan = $readback
            }
            return $plan
        }
        finally { if ($lock) { $lock.Dispose() }; $mutex.ReleaseMutex(); $mutex.Dispose() }
    }
    if (-not $DoApply -or $plan.Action -eq 'unchanged') { return $plan }
    if ($plan.Action -notin @('install', 'update')) { throw ('Plugin deployment blocked: ' + $plan.Reason) }
    if ($plan.Action -eq 'update' -and $plan.ApplyRequirement -cne 'none') {
        throw "Rebuild the target plugin. $($plan.NextStep)"
    }
    $mutex = Enter-AgDeploymentMutex $plan.ConfigRoot
    $lock = $null
    try {
        $lock = Enter-AgPluginLock
        $fresh = Get-AgPluginPlan
        if ((Get-AgTextHash ($plan | ConvertTo-Json -Depth 30 -Compress)) -cne (Get-AgTextHash ($fresh | ConvertTo-Json -Depth 30 -Compress))) { throw 'Source, package or live state changed after planning.' }
        $null = Get-AgNativeValidation $script:AgPackage
        $before = Get-AgInventory
        if ((Get-AgInventoryToken $before) -cne $plan.InventoryToken -or (Get-AgRegistrationHash $plan.ConfigRoot) -cne $plan.RegistrationHash) { throw 'Native state changed during pre-install validation.' }
        $attempt = Join-Path $script:AgStateRoot ('attempt-' + [Guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($attempt) | Out-Null
        Copy-SkillTree -SourceRoot $script:AgPackage -DestinationRoot (Join-Path $attempt 'package')

        $backupDir = $null
        $installed = $null
        if ($plan.Action -eq 'update') {
            $installed = Read-AgJsonFile $script:AgInstallReceipt
            $backupDir = Join-Path $attempt 'backup'
            Copy-SkillTree -SourceRoot $plan.InstalledPath -DestinationRoot $backupDir
            Assert-AgPlainPath $backupDir
            $backupFiles = Get-AgInstalledFiles $backupDir
            if ((Get-AgMapDigest $backupFiles) -cne $installed.Digest) {
                throw 'Pre-update backup verification failed: digest mismatch.'
            }
        }

        Write-AgJsonFile (Join-Path $attempt 'pre-state.json') @{ Plan=$plan; Inventory=$before; Backup=$backupDir }
        # Recheck immediately before the mutating command, including every unrelated plugin.
        $finalPlan = Get-AgPluginPlan
        if ((Get-AgTextHash ($plan | ConvertTo-Json -Depth 30 -Compress)) -cne (Get-AgTextHash ($finalPlan | ConvertTo-Json -Depth 30 -Compress))) { throw 'Inputs changed immediately before native installation.' }
        Write-AgJsonFile (Join-Path $script:AgStateRoot 'pending-install.json') @{ Attempt=$attempt; Digest=$plan.Digest; Action=$plan.Action }

        $native = $null
        $uninstallNative = $null
        $failure = $null
        if ($plan.Action -eq 'update') {
            try {
                $uninstallNative = Invoke-AgNativeCommand @('plugin', 'uninstall', $plan.Name)
                if ($uninstallNative.Code -ne 0) {
                    $failure = "Native uninstall failed with code $($uninstallNative.Code): $($uninstallNative.Error)"
                }
            }
            catch {
                $failure = $_.Exception.Message
            }
            if (-not $failure) {
                try {
                    $native = Invoke-AgNativeCommand @('plugin', 'install', $script:AgPackage)
                    if ($native.Code -ne 0) {
                        $failure = "Native install failed with code $($native.Code): $($native.Error)"
                    }
                }
                catch {
                    $failure = $_.Exception.Message
                }
            }
        }
        else {
            try {
                $native = Invoke-AgNativeCommand @('plugin', 'install', $script:AgPackage)
                if ($native.Code -ne 0) {
                    $failure = "Native install failed with code $($native.Code): $($native.Error)"
                }
            }
            catch {
                $failure = $_.Exception.Message
            }
        }

        # Always read back, even after timeout, nonzero exit or an exception. No automatic retry.
        $after = $null
        try { $after = Get-AgInventory } catch { if (-not $failure) { $failure = 'Native readback unavailable; installation state UNKNOWN.' } }
        $approvedPath = Join-Path $plan.ConfigRoot 'plugins/ai-agent-dotfiles'
        $snapshots = @((Read-AgTargetSnapshot $approvedPath))
        if ($after) {
            foreach ($entry in @($after.Plugins | Where-Object name -IEQ 'ai-agent-dotfiles')) {
                if ([IO.Path]::GetFullPath($entry.path) -ine [IO.Path]::GetFullPath($approvedPath)) { $snapshots += Read-AgTargetSnapshot $entry.path }
            }
        }
        Write-AgJsonFile (Join-Path $attempt 'result.json') @{ Native=$native; UninstallNative=$uninstallNative; Failure=$failure; Inventory=$after; Targets=$snapshots; Backup=$backupDir }
        if ($failure -or ($plan.Action -eq 'update' -and (-not $uninstallNative -or $uninstallNative.Code -ne 0)) -or -not $native -or $native.Code -ne 0 -or -not $after) {
            throw 'Native install failed or is uncertain; inspect the retained attempt and do not blindly retry.'
        }
        $targets = @($after.Plugins | Where-Object name -IEQ 'ai-agent-dotfiles')
        if ($targets.Count -ne 1) { throw 'Installation readback has an unexpected target identity; stop.' }
        $target = $targets[0]
        if ([IO.Path]::GetFullPath($target.path) -ine [IO.Path]::GetFullPath($approvedPath)) { throw 'Native installation used a path outside the reviewed target; state needs review.' }
        $manifest = Read-AgJsonFile (Join-Path $target.path 'plugin.json')
        if ($manifest.name -cne $plan.Name -or $manifest.version -cne $plan.Version) { throw 'Installed manifest does not match the approved identity and version.' }
        $files = Get-AgInstalledFiles $target.path
        if ((Get-AgMapDigest $files) -cne $plan.Digest) { throw 'Installed content or native metadata needs review; no ownership receipt was written.' }
        $oldExternal = @($before.Plugins | Where-Object name -INE 'ai-agent-dotfiles')
        $newExternal = @($after.Plugins | Where-Object name -INE 'ai-agent-dotfiles')
        if ((Get-AgCanonicalPluginListJson $oldExternal) -cne (Get-AgCanonicalPluginListJson $newExternal)) { throw 'Unrelated plugin inventory changed during installation; stop.' }

        $receipt = [ordered]@{
            SchemaVersion = 1
            Name = $plan.Name
            Version = $plan.Version
            Digest = $plan.Digest
            Path = $target.path
            Files = $files
            Attempt = $attempt
        }
        if ($installed -and $installed.ContainsKey('Version')) {
            $receipt['PreviousVersion'] = $installed.Version
        }
        Write-AgJsonFile $script:AgInstallReceipt $receipt
        Remove-Item -LiteralPath (Join-Path $script:AgStateRoot 'pending-install.json')
        $readback = Get-AgPluginPlan
        if ($readback.Action -ne 'unchanged') { throw 'Post-install preview did not converge to unchanged.' }
        return $readback
    }
    finally { if ($lock) { $lock.Dispose() }; $mutex.ReleaseMutex(); $mutex.Dispose() }
}

# Dot-sourcing exposes the same functions for isolated contract fixtures without live commands.
if ($MyInvocation.InvocationName -eq '.') { return }
if ($Apply -and $Action -ne 'Deploy') { throw '-Apply is supported only for Deploy.' }
if ($ExternalPlugin.Count -gt 0 -and $Action -ne 'Deploy') { throw '-ExternalPlugin is supported only for Deploy.' }
Initialize-AgPluginContext -Root $RepoRoot -StateRoot $StateRoot
$report = switch ($Action) {
    Build { New-AgPluginBuild }
    Status { Get-AgPluginPlan }
    Deploy { Invoke-AgPluginDeploy -DoApply:$Apply -ExternalNames $ExternalPlugin }
}
if ($JsonPath) { Write-AgJsonFile ([IO.Path]::GetFullPath($JsonPath)) $report }
$report | ConvertTo-Json -Depth 30
