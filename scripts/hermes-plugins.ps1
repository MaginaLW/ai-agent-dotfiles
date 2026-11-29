#requires -Version 7.0
<#
.SYNOPSIS
    Read-only inventory and drift tracking for non-bundled Hermes plugins.

.DESCRIPTION
    Inspects non-bundled plugins under %LOCALAPPDATA%\hermes\plugins (or a named profile
    under %LOCALAPPDATA%\hermes\profiles\<profile>\plugins) using pure read-only filesystem
    inspection without invoking the Hermes CLI or writing to the Hermes home directory.
    Compares live plugins against harness-source/hermes/plugins.psd1, classifies provenance
    from .install-metadata.json / .hermes-catalog.json / .git, and extracts only
    plugins.enabled and plugins.disabled from config.yaml.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status')]
    [string] $Action = 'Status',
    [string] $Profile,
    [string] $RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string] $HomeRoot = [Environment]::GetFolderPath('UserProfile'),
    [switch] $Json,
    [string] $JsonPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'repo-common.ps1')

$script:HermesPluginIdentityMarkers = @('config.yaml', '.env', 'SOUL.md', 'profile.yaml', 'auth.json', 'state.db')
$script:HermesPluginManifestNames = @('plugin.yaml', 'plugin.yml', 'plugin.json')

$script:HermesPluginReservedProfileSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('hermes', 'test', 'tmp', 'root', 'sudo'), [System.StringComparer]::Ordinal)
$script:HermesPluginAllowedDeclaredKeySet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Name', 'Enabled', 'Key', 'Kind', 'Source', 'Provenance', 'Version', 'Revision'), [System.StringComparer]::Ordinal)
$script:HermesPluginAllowedProvenanceSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('ANY', 'catalog', 'git', 'self-cloned', 'manual'), [System.StringComparer]::Ordinal)
$script:HermesPluginSkippedDirSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('node_modules', 'venv', 'dist', 'build'), [System.StringComparer]::OrdinalIgnoreCase)

function Test-HermesPluginOrdinalEquals {
    param(
        [AllowNull()] [AllowEmptyString()] [string] $Left,
        [AllowNull()] [AllowEmptyString()] [string] $Right
    )
    return [string]::Equals($Left, $Right, [System.StringComparison]::Ordinal)
}

function Test-HermesPluginProfileName {
    param(
        [AllowNull()] [AllowEmptyString()] [string] $Name,
        [switch] $AllowDefault
    )

    if ([string]::IsNullOrEmpty($Name)) { return $false }
    if (Test-HermesPluginOrdinalEquals $Name 'default') { return [bool]$AllowDefault }
    if ($Name -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,63}\z') { return $false }
    return (-not $script:HermesPluginReservedProfileSet.Contains($Name))
}

function Format-HermesPluginRootLabel {
    param([Parameter(Mandatory)] [string] $ProfileName)

    if (Test-HermesPluginOrdinalEquals $ProfileName 'default') {
        return '%LOCALAPPDATA%/hermes/plugins'
    }
    return "%LOCALAPPDATA%/hermes/profiles/$ProfileName/plugins"
}

function Test-HermesPluginDefaultHomeMatch {
    param(
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $ExpectedDefault
    )

    if ([string]::IsNullOrEmpty($Candidate)) { return $false }
    if (-not (Test-HermesPluginOrdinalEquals $Candidate $Candidate.Trim())) { return $false }
    if ($Candidate -match '[\p{Cc}\p{Cf}]') { return $false }
    if (-not [IO.Path]::IsPathFullyQualified($Candidate)) { return $false }
    if ($Candidate.StartsWith('\\') -or $Candidate.StartsWith('//')) { return $false }

    $trimmed = $Candidate.TrimEnd('\', '/')
    $root = [IO.Path]::GetPathRoot($trimmed)
    if ([string]::IsNullOrEmpty($root) -or $trimmed.Length -le $root.Length) { return $false }
    $remainder = $trimmed.Substring($root.Length).TrimStart('\', '/')
    if ([string]::IsNullOrEmpty($remainder)) { return $false }

    foreach ($segment in ($remainder -split '[\\/]')) {
        if ([string]::IsNullOrEmpty($segment)) { return $false }
        if ((Test-HermesPluginOrdinalEquals $segment '.') -or (Test-HermesPluginOrdinalEquals $segment '..')) { return $false }
        if ($segment -cmatch '\A\s' -or $segment -cmatch '[\s\.]\z') { return $false }
    }

    try {
        $expectedFull = [IO.Path]::GetFullPath($ExpectedDefault).TrimEnd('\', '/')
        $actualFull = [IO.Path]::GetFullPath($trimmed).TrimEnd('\', '/')
        return [string]::Equals($actualFull, $expectedFull, [System.StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

function Assert-HermesPluginSafeScalar {
    param(
        [Parameter(Mandatory)] [string] $Value,
        [Parameter(Mandatory)] [string] $Context
    )

    if ($Value -match '[\p{Cc}\p{Cf}]') {
        throw "Invalid control or format character in $Context."
    }
    if ($Value -match $script:DriveAbsolutePathPattern -or
        $Value -match $script:UncPathPattern -or
        $Value -match '(?i)\Afile:' -or
        $Value.StartsWith('/') -or
        $Value.StartsWith('\') -or
        $Value.StartsWith('~/') -or
        $Value.StartsWith('~\')) {
        throw "Machine-private path is not allowed in $Context."
    }
    if ($Value -match '://[^/@\s]+@' -or $Value -match '\A[^/@\s]+:[^/@\s]+@') {
        throw "Embedded URL or SCP credentials are not allowed in $Context."
    }
    if ($Value -match '://[^\s]+\?') {
        throw "URL query parameters are not allowed in $Context."
    }
}

function Format-HermesPluginSafeSource {
    param([AllowNull()] [AllowEmptyString()] [string] $RawSource)

    if ([string]::IsNullOrWhiteSpace($RawSource)) { return $null }
    $trimmed = $RawSource.Trim()
    if ($trimmed -match '[\p{Cc}\p{Cf}]') { return 'redacted-source' }
    if ($trimmed -match $script:DriveAbsolutePathPattern -or
        $trimmed -match $script:UncPathPattern -or
        $trimmed -match '(?i)\Afile:' -or
        $trimmed.StartsWith('/') -or
        $trimmed.StartsWith('\') -or
        $trimmed.StartsWith('~/') -or
        $trimmed.StartsWith('~\')) {
        return 'local-path'
    }

    # Standard URL: strip userinfo (both user:pass@ and token@) plus ?query/#fragment.
    if ($trimmed -cmatch '\A[A-Za-z][A-Za-z0-9+.-]*://') {
        $sanitized = [regex]::Replace($trimmed, '\A([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s]+@', '$1')
        $sanitized = [regex]::Replace($sanitized, '[?#].*\z', '')
        return $sanitized
    }

    # SCP-like git remote (e.g. git@host:org/repo.git or user:pass@host:org/repo.git).
    if ($trimmed -cmatch '\A([^/@\s]+)@([A-Za-z0-9._-]+:[^\s]+)\z') {
        $scpUser = $Matches[1]
        $scpTarget = [regex]::Replace($Matches[2], '[?#].*\z', '')
        if (Test-HermesPluginOrdinalEquals $scpUser 'git') {
            return "git@$scpTarget"
        }
        return $scpTarget
    }

    return ([regex]::Replace($trimmed, '[?#].*\z', ''))
}

function Format-HermesPluginSafeTier {
    param([AllowNull()] [AllowEmptyString()] [string] $RawTier)

    if ([string]::IsNullOrWhiteSpace($RawTier)) { return $null }
    $normalized = $RawTier.Trim().ToLowerInvariant()
    if ($normalized -cmatch '\A[a-z0-9][a-z0-9_-]{0,63}\z') {
        return $normalized
    }
    return $null
}

function Get-HermesPluginsManifest {
    param([Parameter(Mandatory)] [string] $RepoRoot)

    $manifestPath = Join-Path $RepoRoot 'harness-source\hermes\plugins.psd1'
    Assert-PlainPathNoReparse -Path $manifestPath -AllowMissing
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "Hermes plugins manifest not found: $manifestPath"
    }

    $data = Import-PowerShellDataFile -LiteralPath $manifestPath
    if ($data -isnot [hashtable]) {
        throw 'Hermes plugins manifest must be a hashtable.'
    }
    $topKeys = @($data.Keys | Sort-Object -CaseSensitive) -join ','
    if (-not (Test-HermesPluginOrdinalEquals $topKeys 'Plugins,SchemaVersion')) {
        throw 'Hermes plugins manifest must declare exact keys Plugins, SchemaVersion.'
    }
    if (($data['SchemaVersion'] -isnot [int] -and $data['SchemaVersion'] -isnot [long]) -or $data['SchemaVersion'] -ne 1) {
        throw 'Hermes plugins manifest must declare SchemaVersion = 1.'
    }
    if ($data['Plugins'] -isnot [array]) {
        throw 'Hermes plugins manifest must declare Plugins as an array.'
    }

    $seenNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($rawEntry in @($data['Plugins'])) {
        if ($rawEntry -isnot [hashtable]) {
            throw 'Each Hermes plugins manifest entry must be a hashtable.'
        }
        foreach ($key in @($rawEntry.Keys)) {
            if ($key -isnot [string] -or (-not $script:HermesPluginAllowedDeclaredKeySet.Contains($key))) {
                throw "Unsupported key '$key' in Hermes plugins manifest entry."
            }
        }
        if (-not $rawEntry.ContainsKey('Name') -or -not $rawEntry.ContainsKey('Enabled')) {
            throw 'Hermes plugins manifest entry must declare required keys Name and Enabled.'
        }

        $name = $rawEntry['Name']
        if ($name -isnot [string] -or $name -cnotmatch '\A[a-z0-9][a-z0-9._-]{0,63}\z') {
            throw "Invalid plugin Name '$name' in Hermes plugins manifest."
        }
        if (-not $seenNames.Add($name)) {
            throw "Duplicate plugin Name '$name' in Hermes plugins manifest."
        }
        if ($rawEntry['Enabled'] -isnot [bool]) {
            throw "Plugin '$name' Enabled must be a boolean."
        }

        $normalized = [ordered]@{ Name = $name; Enabled = [bool]$rawEntry['Enabled'] }

        if ($rawEntry.ContainsKey('Key')) {
            $entryKey = $rawEntry['Key']
            if ($entryKey -isnot [string] -or $entryKey -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}(?:/[A-Za-z0-9][A-Za-z0-9._-]{0,63})?\z') {
                throw "Invalid Key '$entryKey' for plugin '$name'."
            }
            foreach ($seg in ($entryKey -split '/')) {
                if ((Test-HermesPluginOrdinalEquals $seg '.') -or (Test-HermesPluginOrdinalEquals $seg '..')) {
                    throw "Invalid Key segment '$seg' for plugin '$name'."
                }
            }
            $normalized['Key'] = $entryKey
        }

        if ($rawEntry.ContainsKey('Kind')) {
            $entryKind = $rawEntry['Kind']
            if ($entryKind -isnot [string] -or ((-not (Test-HermesPluginOrdinalEquals $entryKind 'ANY')) -and $entryKind -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,63}\z')) {
                throw "Invalid Kind '$entryKind' for plugin '$name'."
            }
            $normalized['Kind'] = $entryKind
        }

        if ($rawEntry.ContainsKey('Source')) {
            $entrySource = $rawEntry['Source']
            if ($entrySource -isnot [string] -or [string]::IsNullOrWhiteSpace($entrySource)) {
                throw "Invalid Source for plugin '$name'."
            }
            Assert-HermesPluginSafeScalar -Value $entrySource -Context "Plugins[$name].Source"
            $normalized['Source'] = $entrySource.Trim()
        }

        if ($rawEntry.ContainsKey('Provenance')) {
            $entryProv = $rawEntry['Provenance']
            if ($entryProv -isnot [string] -or (-not $script:HermesPluginAllowedProvenanceSet.Contains($entryProv))) {
                throw "Invalid Provenance '$entryProv' for plugin '$name'."
            }
            $normalized['Provenance'] = $entryProv
        }

        if ($rawEntry.ContainsKey('Version')) {
            $entryVer = $rawEntry['Version']
            if ($entryVer -isnot [string] -or [string]::IsNullOrWhiteSpace($entryVer)) {
                throw "Invalid Version for plugin '$name'."
            }
            Assert-HermesPluginSafeScalar -Value $entryVer -Context "Plugins[$name].Version"
            $normalized['Version'] = $entryVer.Trim()
        }

        if ($rawEntry.ContainsKey('Revision')) {
            $entryRev = $rawEntry['Revision']
            if ($entryRev -isnot [string] -or ((-not (Test-HermesPluginOrdinalEquals $entryRev 'ANY')) -and $entryRev -cnotmatch '\A[0-9a-fA-F]{7,40}\z')) {
                throw "Invalid Revision '$entryRev' for plugin '$name'."
            }
            $normalized['Revision'] = if (Test-HermesPluginOrdinalEquals $entryRev 'ANY') { 'ANY' } else { $entryRev.ToLowerInvariant() }
        }

        $entries.Add($normalized)
    }

    return [pscustomobject]@{ SchemaVersion = 1; Plugins = $entries.ToArray() }
}

function Test-HermesPluginProfileHasIdentity {
    param([Parameter(Mandatory)] [string] $ProfileRoot)

    $hasMarker = $false
    foreach ($marker in $script:HermesPluginIdentityMarkers) {
        $markerPath = Join-Path $ProfileRoot $marker
        if (-not (Test-Path -LiteralPath $markerPath)) { continue }
        $item = Get-Item -LiteralPath $markerPath -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            return [pscustomobject]@{ HasIdentity = $false; Reparse = $true }
        }
        if (-not $item.PSIsContainer) { $hasMarker = $true }
    }
    return [pscustomobject]@{ HasIdentity = $hasMarker; Reparse = $false }
}

function Get-HermesPluginAvailableProfiles {
    param([Parameter(Mandatory)] [string] $DefaultHermesRoot)

    $available = [System.Collections.Generic.List[string]]::new()
    $available.Add('default')

    $profilesDir = Join-Path $DefaultHermesRoot 'profiles'
    try { Assert-PlainPathNoReparse -Path $profilesDir -AllowMissing }
    catch { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Profiles = @(); ProfilesNotDirectory = $false } }

    if (-not (Test-Path -LiteralPath $profilesDir)) {
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Profiles = $available.ToArray(); ProfilesNotDirectory = $false }
    }
    if (-not (Get-Item -LiteralPath $profilesDir -Force).PSIsContainer) {
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Profiles = $available.ToArray(); ProfilesNotDirectory = $true }
    }

    $deletedDir = Join-Path $profilesDir '.deleted'
    try { Assert-PlainPathNoReparse -Path $deletedDir -AllowMissing }
    catch { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Profiles = @(); ProfilesNotDirectory = $false } }

    $hasDeletedDir = $false
    if (Test-Path -LiteralPath $deletedDir) {
        if (-not (Get-Item -LiteralPath $deletedDir -Force).PSIsContainer) {
            return [pscustomobject]@{ Blocked = $true; Reason = 'hermes-profiles-deleted-not-directory'; Profiles = @(); ProfilesNotDirectory = $false }
        }
        $hasDeletedDir = $true
    }

    $named = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @(Get-ChildItem -LiteralPath $profilesDir -Force | Sort-Object Name)) {
        if (-not $entry.PSIsContainer -or $entry.Name.StartsWith('.')) { continue }
        if (-not (Test-HermesPluginProfileName -Name $entry.Name)) { continue }
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($hasDeletedDir -and (Test-Path -LiteralPath (Join-Path $deletedDir $entry.Name))) { continue }
        $idCheck = Test-HermesPluginProfileHasIdentity -ProfileRoot $entry.FullName
        if ($idCheck.Reparse -or (-not $idCheck.HasIdentity)) { continue }
        $named.Add($entry.Name)
    }

    foreach ($n in @($named | Sort-Object -CaseSensitive)) { $available.Add($n) }
    return [pscustomobject]@{ Blocked = $false; Reason = $null; Profiles = $available.ToArray(); ProfilesNotDirectory = $false }
}

function New-HermesPluginProfileContext {
    param(
        [Parameter(Mandatory)] [string] $State,
        [AllowNull()] [object] $Reason = $null,
        [Parameter(Mandatory)] [string] $Profile,
        [AllowNull()] [object] $ActiveProfile = $null,
        [AllowEmptyCollection()] [string[]] $AvailableProfiles = @(),
        [AllowNull()] [object] $ProfileRoot = $null,
        [AllowNull()] [object] $PluginsRoot = $null,
        [Parameter(Mandatory)] [string] $PluginsRootLabel
    )

    return [pscustomobject]@{
        State             = $State
        Reason            = $Reason
        Profile           = $Profile
        ActiveProfile     = $ActiveProfile
        AvailableProfiles = @($AvailableProfiles)
        ProfileRoot       = $ProfileRoot
        PluginsRoot       = $PluginsRoot
        PluginsRootLabel  = $PluginsRootLabel
    }
}

function Resolve-HermesPluginProfileContext {
    param(
        [Parameter(Mandatory)] [string] $HomeRoot,
        [AllowNull()] [AllowEmptyString()] [string] $RequestedProfile = '',
        [switch] $ProfileExplicit
    )

    $targetProfile = if ($ProfileExplicit) { $RequestedProfile } else { 'default' }
    if ($ProfileExplicit -and (-not (Test-HermesPluginProfileName -Name $targetProfile -AllowDefault))) {
        throw "Invalid Hermes profile name '$targetProfile'."
    }

    $defaultHermesRoot = Join-Path $HomeRoot 'AppData\Local\hermes'
    $label = Format-HermesPluginRootLabel -ProfileName $targetProfile

    $hermesHomeEnv = [Environment]::GetEnvironmentVariable('HERMES_HOME')
    if (-not [string]::IsNullOrEmpty($hermesHomeEnv)) {
        if (-not (Test-HermesPluginDefaultHomeMatch -Candidate $hermesHomeEnv -ExpectedDefault $defaultHermesRoot)) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-home-override-unsupported' -Profile $targetProfile -PluginsRootLabel $label
        }
    }

    if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX'))) {
        return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-data-dir-suffix-unsupported' -Profile $targetProfile -PluginsRootLabel $label
    }

    try { Assert-PlainPathNoReparse -Path $defaultHermesRoot -AllowMissing }
    catch { return New-HermesPluginProfileContext -State 'blocked' -Reason 'reparse-point-refused' -Profile $targetProfile -PluginsRootLabel $label }

    if (-not (Test-Path -LiteralPath $defaultHermesRoot)) {
        return New-HermesPluginProfileContext -State 'not-installed' -Reason 'hermes-home-missing' -Profile $targetProfile -PluginsRootLabel $label
    }
    if (-not (Get-Item -LiteralPath $defaultHermesRoot -Force).PSIsContainer) {
        return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-home-not-directory' -Profile $targetProfile -PluginsRootLabel $label
    }

    $activeProfile = 'default'
    $activeProfileError = $null
    $activeProfilePath = Join-Path $defaultHermesRoot 'active_profile'
    if (Test-Path -LiteralPath $activeProfilePath) {
        try { Assert-PlainPathNoReparse -Path $activeProfilePath }
        catch { return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-active-profile-reparse' -Profile $targetProfile -PluginsRootLabel $label }

        if ((Get-Item -LiteralPath $activeProfilePath -Force).PSIsContainer) {
            $activeProfile = $null
            $activeProfileError = 'hermes-active-profile-invalid'
        }
        else {
            $rawActive = $null
            try { $rawActive = Get-Content -Raw -LiteralPath $activeProfilePath -ErrorAction Stop } catch { $rawActive = $null }
            $trimmedActive = if ($null -ne $rawActive) { $rawActive.Trim() } else { '' }
            if (-not (Test-HermesPluginProfileName -Name $trimmedActive -AllowDefault)) {
                $activeProfile = $null
                $activeProfileError = 'hermes-active-profile-invalid'
            }
            else {
                $activeProfile = $trimmedActive
            }
        }
    }

    $availProbe = Get-HermesPluginAvailableProfiles -DefaultHermesRoot $defaultHermesRoot
    if ($availProbe.Blocked) {
        return New-HermesPluginProfileContext -State 'blocked' -Reason $availProbe.Reason -Profile $targetProfile -ActiveProfile $activeProfile -PluginsRootLabel $label
    }
    $avail = @($availProbe.Profiles)

    if (-not $ProfileExplicit) {
        if ($null -ne $activeProfileError) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason $activeProfileError -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label
        }
        if (-not (Test-HermesPluginOrdinalEquals $activeProfile 'default')) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-non-default-active-profile' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label
        }
    }

    $profileRoot = $defaultHermesRoot
    if (-not (Test-HermesPluginOrdinalEquals $targetProfile 'default')) {
        $profilesDir = Join-Path $defaultHermesRoot 'profiles'
        if ($availProbe.ProfilesNotDirectory) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-profiles-dir-not-directory' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label
        }

        $deletedDir = Join-Path $profilesDir '.deleted'
        if (Test-Path -LiteralPath $deletedDir -PathType Container) {
            $tombstonePath = Join-Path $deletedDir $targetProfile
            try { Assert-PlainPathNoReparse -Path $tombstonePath -AllowMissing }
            catch { return New-HermesPluginProfileContext -State 'blocked' -Reason 'reparse-point-refused' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label }
            if (Test-Path -LiteralPath $tombstonePath) {
                return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-profile-deleted' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label
            }
        }

        $profileRoot = Join-Path $profilesDir $targetProfile
        try { Assert-PlainPathNoReparse -Path $profileRoot -AllowMissing }
        catch { return New-HermesPluginProfileContext -State 'blocked' -Reason 'reparse-point-refused' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -PluginsRootLabel $label }

        if (-not (Test-Path -LiteralPath $profileRoot)) {
            return New-HermesPluginProfileContext -State 'not-installed' -Reason 'hermes-profile-not-found' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRoot (Join-Path $profileRoot 'plugins') -PluginsRootLabel $label
        }
        if (-not (Get-Item -LiteralPath $profileRoot -Force).PSIsContainer) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-profile-not-directory' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRootLabel $label
        }

        $identity = Test-HermesPluginProfileHasIdentity -ProfileRoot $profileRoot
        if ($identity.Reparse) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'reparse-point-refused' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRootLabel $label
        }
        if (-not $identity.HasIdentity) {
            return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-profile-no-identity' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRootLabel $label
        }
    }

    $pluginsRoot = Join-Path $profileRoot 'plugins'
    try { Assert-PlainPathNoReparse -Path $pluginsRoot -AllowMissing }
    catch { return New-HermesPluginProfileContext -State 'blocked' -Reason 'reparse-point-refused' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRoot $pluginsRoot -PluginsRootLabel $label }

    if ((Test-Path -LiteralPath $pluginsRoot) -and (-not (Get-Item -LiteralPath $pluginsRoot -Force).PSIsContainer)) {
        return New-HermesPluginProfileContext -State 'blocked' -Reason 'hermes-plugins-dir-not-directory' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRoot $pluginsRoot -PluginsRootLabel $label
    }

    return New-HermesPluginProfileContext -State 'checked' -Profile $targetProfile -ActiveProfile $activeProfile -AvailableProfiles $avail -ProfileRoot $profileRoot -PluginsRoot $pluginsRoot -PluginsRootLabel $label
}

function Split-HermesPluginYamlComment {
    param([AllowEmptyString()] [string] $Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $inSingle = $false
    $inDouble = $false
    $len = $Text.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $Text[$i]
        if ($inSingle) {
            if ($ch -eq [char]"'") {
                if (($i + 1) -lt $len -and $Text[$i + 1] -eq [char]"'") { $i++ } else { $inSingle = $false }
            }
            continue
        }
        if ($inDouble) {
            if ($ch -eq [char]'\') { $i++ } elseif ($ch -eq [char]'"') { $inDouble = $false }
            continue
        }
        if ($ch -eq [char]"'") { $inSingle = $true; continue }
        if ($ch -eq [char]'"') { $inDouble = $true; continue }
        if ($ch -eq [char]'#' -and ($i -eq 0 -or $Text[$i - 1] -eq [char]' ' -or $Text[$i - 1] -eq [char]"`t")) {
            return $Text.Substring(0, $i)
        }
    }
    return $Text
}

function ConvertFrom-HermesPluginYamlScalar {
    param([AllowEmptyString()] [string] $Raw)

    $noComment = (Split-HermesPluginYamlComment -Text $Raw).Trim()
    if ([string]::IsNullOrEmpty($noComment)) { return $null }
    if ($noComment.StartsWith('"')) {
        if ($noComment.Length -lt 2 -or (-not $noComment.EndsWith('"'))) { throw 'Unterminated double-quoted YAML scalar.' }
        try { return [string](ConvertFrom-Json -InputObject $noComment -ErrorAction Stop) }
        catch { throw 'Invalid double-quoted YAML scalar.' }
    }
    if ($noComment.StartsWith("'")) {
        if ($noComment.Length -lt 2 -or (-not $noComment.EndsWith("'"))) { throw 'Unterminated single-quoted YAML scalar.' }
        return $noComment.Substring(1, $noComment.Length - 2).Replace("''", "'")
    }
    if ($noComment -cmatch '\A(?:null|Null|NULL|~)\z') { return $null }
    return $noComment
}

function Split-HermesPluginYamlFlowItems {
    param([AllowEmptyString()] [string] $InnerText)

    $items = [System.Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($InnerText)) { return $items.ToArray() }
    $inSingle = $false
    $inDouble = $false
    $bracketDepth = 0
    $braceDepth = 0
    $start = 0
    $len = $InnerText.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $InnerText[$i]
        if ($inSingle) {
            if ($ch -eq [char]"'") {
                if (($i + 1) -lt $len -and $InnerText[$i + 1] -eq [char]"'") { $i++ } else { $inSingle = $false }
            }
            continue
        }
        if ($inDouble) {
            if ($ch -eq [char]'\') { $i++ } elseif ($ch -eq [char]'"') { $inDouble = $false }
            continue
        }
        if ($ch -eq [char]"'") { $inSingle = $true; continue }
        if ($ch -eq [char]'"') { $inDouble = $true; continue }
        if ($ch -eq [char]'[') { $bracketDepth++; continue }
        if ($ch -eq [char]']') { $bracketDepth--; continue }
        if ($ch -eq [char]'{') { $braceDepth++; continue }
        if ($ch -eq [char]'}') { $braceDepth--; continue }
        if ($ch -eq [char]',' -and $bracketDepth -eq 0 -and $braceDepth -eq 0) {
            $tok = $InnerText.Substring($start, $i - $start).Trim()
            if ([string]::IsNullOrEmpty($tok)) { throw 'Empty element in YAML flow collection.' }
            $items.Add($tok)
            $start = $i + 1
        }
    }
    if ($inSingle -or $inDouble -or $bracketDepth -ne 0 -or $braceDepth -ne 0) { throw 'Malformed YAML flow collection.' }
    $last = $InnerText.Substring($start).Trim()
    if ([string]::IsNullOrEmpty($last)) { throw 'Trailing comma or empty element in YAML flow collection.' }
    $items.Add($last)
    return $items.ToArray()
}

function ConvertFrom-HermesPluginYamlFlowStringList {
    param([Parameter(Mandatory)] [string] $FlowText)

    $trimmed = $FlowText.Trim()
    if (-not ($trimmed.StartsWith('[') -and $trimmed.EndsWith(']'))) { throw 'Expected YAML flow sequence.' }
    $values = [System.Collections.Generic.List[string]]::new()
    foreach ($tok in @(Split-HermesPluginYamlFlowItems -InnerText $trimmed.Substring(1, $trimmed.Length - 2))) {
        $t = $tok.Trim()
        if ($t.StartsWith('[') -or $t.StartsWith('{')) { throw 'Nested collection not allowed in plugins list.' }
        $scalar = ConvertFrom-HermesPluginYamlScalar -Raw $t
        if ([string]::IsNullOrWhiteSpace($scalar)) { throw 'Empty or null item in plugins list.' }
        $values.Add($scalar)
    }
    return $values.ToArray()
}

function Read-HermesPluginYamlFlowBracketed {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Lines,
        [Parameter(Mandatory)] [int] $StartIndex,
        [Parameter(Mandatory)] [string] $InitialText,
        [Parameter(Mandatory)] [char] $OpenChar,
        [Parameter(Mandatory)] [char] $CloseChar
    )

    $sb = [System.Text.StringBuilder]::new()
    $inSingle = $false
    $inDouble = $false
    $depth = 0
    $idx = $StartIndex
    $fragment = $InitialText.TrimStart()

    while ($true) {
        if ($idx -gt $StartIndex) { $fragment = $Lines[$idx] }
        $len = $fragment.Length
        for ($i = 0; $i -lt $len; $i++) {
            $ch = $fragment[$i]
            if ($inSingle) {
                [void]$sb.Append($ch)
                if ($ch -eq [char]"'") {
                    if (($i + 1) -lt $len -and $fragment[$i + 1] -eq [char]"'") { [void]$sb.Append("'"); $i++ } else { $inSingle = $false }
                }
                continue
            }
            if ($inDouble) {
                [void]$sb.Append($ch)
                if ($ch -eq [char]'\') {
                    if (($i + 1) -lt $len) { $i++; [void]$sb.Append($fragment[$i]) }
                }
                elseif ($ch -eq [char]'"') { $inDouble = $false }
                continue
            }
            if ($ch -eq [char]"'") { $inSingle = $true; [void]$sb.Append($ch); continue }
            if ($ch -eq [char]'"') { $inDouble = $true; [void]$sb.Append($ch); continue }
            if ($ch -eq [char]'#' -and ($i -eq 0 -or $fragment[$i - 1] -eq [char]' ' -or $fragment[$i - 1] -eq [char]"`t")) { break }
            [void]$sb.Append($ch)
            if ($ch -eq $OpenChar) { $depth++ }
            elseif ($ch -eq $CloseChar) {
                $depth--
                if ($depth -eq 0) {
                    if (-not [string]::IsNullOrEmpty((Split-HermesPluginYamlComment -Text $fragment.Substring($i + 1)).Trim())) {
                        throw 'Unexpected trailing content after YAML flow collection.'
                    }
                    return [pscustomobject]@{ FlowText = $sb.ToString(); NextIndex = ($idx + 1) }
                }
            }
        }
        [void]$sb.Append(' ')
        $idx++
        if ($idx -ge $Lines.Count) { throw 'Unterminated YAML flow collection.' }
    }
}

function Get-HermesPluginYamlIndent {
    param([AllowEmptyString()] [string] $Line)

    $count = 0
    while ($count -lt $Line.Length -and $Line[$count] -eq [char]' ') { $count++ }
    if ($count -lt $Line.Length -and $Line[$count] -eq [char]"`t") { throw 'Tab indentation is not supported in YAML.' }
    return $count
}

function Split-HermesPluginYamlKeyValue {
    param([Parameter(Mandatory)] [string] $Text)

    $inSingle = $false
    $inDouble = $false
    $justClosed = $false
    $len = $Text.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $Text[$i]
        if ($inSingle) {
            if ($ch -eq [char]"'") {
                if (($i + 1) -lt $len -and $Text[$i + 1] -eq [char]"'") { $i++ } else { $inSingle = $false; $justClosed = $true }
            }
            continue
        }
        if ($inDouble) {
            if ($ch -eq [char]'\') { $i++ } elseif ($ch -eq [char]'"') { $inDouble = $false; $justClosed = $true }
            continue
        }
        if ($ch -eq [char]"'") { $inSingle = $true; $justClosed = $false; continue }
        if ($ch -eq [char]'"') { $inDouble = $true; $justClosed = $false; continue }
        if ($ch -eq [char]':') {
            $atEnd = ($i + 1 -eq $len)
            $nextWs = (-not $atEnd) -and ($Text[$i + 1] -eq [char]' ' -or $Text[$i + 1] -eq [char]"`t")
            if ($atEnd -or $nextWs -or $justClosed) {
                $keyRaw = $Text.Substring(0, $i).Trim()
                if ([string]::IsNullOrEmpty($keyRaw)) { throw 'Empty YAML key.' }
                $key = ConvertFrom-HermesPluginYamlScalar -Raw $keyRaw
                if ([string]::IsNullOrEmpty($key)) { throw 'Invalid YAML key.' }
                return [pscustomobject]@{ Found = $true; Key = [string]$key; ValueRaw = $Text.Substring($i + 1) }
            }
        }
        if ($ch -ne [char]' ' -and $ch -ne [char]"`t") { $justClosed = $false }
    }
    return [pscustomobject]@{ Found = $false; Key = $null; ValueRaw = $null }
}

function Read-HermesPluginConfigLists {
    param([Parameter(Mandatory)] [string] $ProfileRoot)

    $enabled = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $disabled = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $configPath = Join-Path $ProfileRoot 'config.yaml'

    try { Assert-PlainPathNoReparse -Path $configPath -AllowMissing }
    catch { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Enabled = $enabled; Disabled = $disabled } }

    if (-not (Test-Path -LiteralPath $configPath)) {
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Enabled = $enabled; Disabled = $disabled }
    }
    if ((Get-Item -LiteralPath $configPath -Force).PSIsContainer) {
        return [pscustomobject]@{ Blocked = $true; Reason = 'hermes-plugins-config-invalid'; Enabled = $enabled; Disabled = $disabled }
    }

    try {
        $lines = [IO.File]::ReadAllLines($configPath)
        if ($lines.Length -gt 0) { $lines[0] = $lines[0].TrimStart([char]0xFEFF) }

        $pluginsHeaderIndexes = [System.Collections.Generic.List[int]]::new()
        for ($i = 0; $i -lt $lines.Length; $i++) {
            $line = $lines[$i]
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line[0] -eq [char]' ' -or $line[0] -eq [char]"`t" -or $line[0] -eq [char]'#') { continue }
            $trimDoc = $line.Trim()
            if ((Test-HermesPluginOrdinalEquals $trimDoc '---') -or (Test-HermesPluginOrdinalEquals $trimDoc '...')) { continue }
            if ($line -cmatch '\A(?:plugins|"plugins"|''plugins'')\s*:(?:\s|\z|#)') { $pluginsHeaderIndexes.Add($i) }
        }

        if ($pluginsHeaderIndexes.Count -eq 0) {
            return [pscustomobject]@{ Blocked = $false; Reason = $null; Enabled = $enabled; Disabled = $disabled }
        }
        if ($pluginsHeaderIndexes.Count -gt 1) { throw 'Duplicate top-level plugins key.' }

        $headerIdx = $pluginsHeaderIndexes[0]
        $headerKv = Split-HermesPluginYamlKeyValue -Text $lines[$headerIdx]
        if (-not $headerKv.Found -or (-not (Test-HermesPluginOrdinalEquals $headerKv.Key 'plugins'))) {
            throw 'Invalid plugins section header.'
        }

        $headerVal = (Split-HermesPluginYamlComment -Text $headerKv.ValueRaw).Trim()
        if ($headerVal.StartsWith('{')) {
            $flow = Read-HermesPluginYamlFlowBracketed -Lines $lines -StartIndex $headerIdx -InitialText $headerKv.ValueRaw -OpenChar ([char]'{') -CloseChar ([char]'}')
            $inner = $flow.FlowText.Trim()
            $seenSubKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($pair in @(Split-HermesPluginYamlFlowItems -InnerText $inner.Substring(1, $inner.Length - 2))) {
                $subKv = Split-HermesPluginYamlKeyValue -Text $pair
                if (-not $subKv.Found) { throw 'Invalid flow mapping entry in plugins.' }
                if (-not $seenSubKeys.Add($subKv.Key)) { throw 'Duplicate key in plugins flow mapping.' }
                $isEn = Test-HermesPluginOrdinalEquals $subKv.Key 'enabled'
                $isDis = Test-HermesPluginOrdinalEquals $subKv.Key 'disabled'
                if (-not $isEn -and (-not $isDis)) { continue }
                $subVal = $subKv.ValueRaw.Trim()
                if ([string]::IsNullOrEmpty($subVal) -or $subVal -cmatch '\A(?:null|Null|NULL|~)\z') { continue }
                if ($isEn) { $targetSet = $enabled } else { $targetSet = $disabled }
                foreach ($itemName in @(ConvertFrom-HermesPluginYamlFlowStringList -FlowText $subVal)) { $null = $targetSet.Add($itemName) }
            }
            return [pscustomobject]@{ Blocked = $false; Reason = $null; Enabled = $enabled; Disabled = $disabled }
        }

        if (-not [string]::IsNullOrEmpty($headerVal) -and $headerVal -cnotmatch '\A(?:null|Null|NULL|~)\z') {
            throw 'Unsupported non-mapping value for plugins.'
        }

        $endIdx = $lines.Length
        for ($j = $headerIdx + 1; $j -lt $lines.Length; $j++) {
            $rawLine = $lines[$j]
            if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine.TrimStart().StartsWith('#')) { continue }
            if ($rawLine[0] -ne [char]' ' -and $rawLine[0] -ne [char]"`t") { $endIdx = $j; break }
        }

        $sectionIndent = $null
        for ($j = $headerIdx + 1; $j -lt $endIdx; $j++) {
            $rawLine = $lines[$j]
            if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine.TrimStart().StartsWith('#')) { continue }
            $sectionIndent = Get-HermesPluginYamlIndent -Line $rawLine
            break
        }
        if ($null -eq $sectionIndent) {
            return [pscustomobject]@{ Blocked = $false; Reason = $null; Enabled = $enabled; Disabled = $disabled }
        }

        $seenSectionKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $cursor = $headerIdx + 1
        while ($cursor -lt $endIdx) {
            $rawLine = $lines[$cursor]
            if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine.TrimStart().StartsWith('#')) { $cursor++; continue }
            $indent = Get-HermesPluginYamlIndent -Line $rawLine
            if ($indent -lt $sectionIndent) { throw 'Invalid indentation inside plugins section.' }
            if ($indent -gt $sectionIndent) { $cursor++; continue }

            $kv = Split-HermesPluginYamlKeyValue -Text $rawLine.Substring($indent)
            if (-not $kv.Found) { throw 'Expected mapping key inside plugins section.' }
            if (-not $seenSectionKeys.Add($kv.Key)) { throw 'Duplicate key inside plugins section.' }

            $isEn = Test-HermesPluginOrdinalEquals $kv.Key 'enabled'
            $isDis = Test-HermesPluginOrdinalEquals $kv.Key 'disabled'
            if (-not $isEn -and (-not $isDis)) {
                $cursor++
                while ($cursor -lt $endIdx) {
                    $skipLine = $lines[$cursor]
                    if ([string]::IsNullOrWhiteSpace($skipLine) -or $skipLine.TrimStart().StartsWith('#')) { $cursor++; continue }
                    if ((Get-HermesPluginYamlIndent -Line $skipLine) -le $sectionIndent) { break }
                    $cursor++
                }
                continue
            }

            if ($isEn) { $targetSet = $enabled } else { $targetSet = $disabled }
            $valCode = (Split-HermesPluginYamlComment -Text $kv.ValueRaw).Trim()

            if ($valCode.StartsWith('[')) {
                $flowList = Read-HermesPluginYamlFlowBracketed -Lines $lines -StartIndex $cursor -InitialText $kv.ValueRaw -OpenChar ([char]'[') -CloseChar ([char]']')
                foreach ($itemName in @(ConvertFrom-HermesPluginYamlFlowStringList -FlowText $flowList.FlowText)) { $null = $targetSet.Add($itemName) }
                $cursor = $flowList.NextIndex
                continue
            }
            if (-not [string]::IsNullOrEmpty($valCode)) {
                if ($valCode -cmatch '\A(?:null|Null|NULL|~)\z') { $cursor++; continue }
                throw 'plugins.enabled/disabled must be a sequence.'
            }

            $cursor++
            $listIndent = $null
            while ($cursor -lt $endIdx) {
                $itemLine = $lines[$cursor]
                if ([string]::IsNullOrWhiteSpace($itemLine) -or $itemLine.TrimStart().StartsWith('#')) { $cursor++; continue }
                $itemIndent = Get-HermesPluginYamlIndent -Line $itemLine
                $itemContent = $itemLine.Substring($itemIndent)
                if ($itemIndent -lt $sectionIndent) { throw 'Invalid indentation in plugins list.' }
                if ($itemIndent -eq $sectionIndent -and $itemContent -cnotmatch '\A-(?:\s|\z)') { break }
                if ($null -eq $listIndent) { $listIndent = $itemIndent } elseif ($itemIndent -ne $listIndent) { throw 'Inconsistent sequence indentation.' }
                if ($itemContent -cnotmatch '\A-(?:\s+(.*))?\z') { throw 'Expected sequence item.' }
                $itemRaw = if ($Matches.Count -gt 1 -and $null -ne $Matches[1]) { $Matches[1] } else { '' }
                $itemTrimmed = (Split-HermesPluginYamlComment -Text $itemRaw).Trim()
                if ([string]::IsNullOrEmpty($itemTrimmed) -or $itemTrimmed.StartsWith('[') -or $itemTrimmed.StartsWith('{')) { throw 'Invalid sequence entry.' }
                $scalar = ConvertFrom-HermesPluginYamlScalar -Raw $itemRaw
                if ([string]::IsNullOrWhiteSpace($scalar)) { throw 'Empty plugin entry.' }
                $null = $targetSet.Add($scalar)
                $cursor++
            }
        }

        return [pscustomobject]@{ Blocked = $false; Reason = $null; Enabled = $enabled; Disabled = $disabled }
    }
    catch {
        # Never echo config.yaml lines or values into errors.
        return [pscustomobject]@{ Blocked = $true; Reason = 'hermes-plugins-config-invalid'; Enabled = $enabled; Disabled = $disabled }
    }
}

function Read-HermesPluginManifestFile {
    param(
        [Parameter(Mandatory)] [string] $ManifestPath,
        [Parameter(Mandatory)] [string] $FallbackName,
        [AllowNull()] [string] $Category
    )

    $defaultKind = if (Test-HermesPluginOrdinalEquals $Category 'model-providers') { 'model-provider' } else { 'standalone' }
    $ext = [IO.Path]::GetExtension($ManifestPath).ToLowerInvariant()

    try {
        $nameVal = $null
        $versionVal = $null
        $kindVal = $null
        $keyCount = 0

        if (Test-HermesPluginOrdinalEquals $ext '.json') {
            $parsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($ManifestPath)) -AsHashtable -NoEnumerate -ErrorAction Stop
            if ($parsed -isnot [System.Collections.IDictionary] -or $parsed.Count -eq 0) { throw 'JSON plugin manifest must be a non-empty object.' }
            $keyCount = $parsed.Count
            if ($parsed.Contains('name') -and $null -ne $parsed['name']) {
                if ($parsed['name'] -isnot [string]) { throw 'Plugin name must be a string.' }
                $nameVal = $parsed['name'].Trim()
            }
            if ($parsed.Contains('version') -and $null -ne $parsed['version']) {
                if ($parsed['version'] -is [System.Collections.IDictionary] -or $parsed['version'] -is [array]) { throw 'Plugin version must be scalar.' }
                $versionVal = ([string]$parsed['version']).Trim()
            }
            if ($parsed.Contains('kind') -and $null -ne $parsed['kind']) {
                if ($parsed['kind'] -isnot [string]) { throw 'Plugin kind must be a string.' }
                $kindVal = $parsed['kind'].Trim().ToLowerInvariant()
            }
        }
        else {
            $lines = [IO.File]::ReadAllLines($ManifestPath)
            if ($lines.Length -gt 0) { $lines[0] = $lines[0].TrimStart([char]0xFEFF) }
            $seenFields = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $firstContentSeen = $false
            for ($i = 0; $i -lt $lines.Length; $i++) {
                $line = $lines[$i]
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $trimmed = $line.Trim()
                if ($trimmed.StartsWith('#') -or (Test-HermesPluginOrdinalEquals $trimmed '---') -or (Test-HermesPluginOrdinalEquals $trimmed '...')) { continue }

                if (-not $firstContentSeen) {
                    $firstContentSeen = $true
                    if ($trimmed.StartsWith('[') -or $trimmed -cmatch '\A-(?:\s|\z)') { throw 'YAML plugin manifest must be a mapping.' }
                    if ($trimmed.StartsWith('{')) {
                        $flow = Read-HermesPluginYamlFlowBracketed -Lines $lines -StartIndex $i -InitialText $line -OpenChar ([char]'{') -CloseChar ([char]'}')
                        $inner = $flow.FlowText.Trim()
                        foreach ($pair in @(Split-HermesPluginYamlFlowItems -InnerText $inner.Substring(1, $inner.Length - 2))) {
                            $fkv = Split-HermesPluginYamlKeyValue -Text $pair
                            if (-not $fkv.Found) { throw 'Invalid YAML flow entry.' }
                            $keyCount++
                            if ((Test-HermesPluginOrdinalEquals $fkv.Key 'name') -or (Test-HermesPluginOrdinalEquals $fkv.Key 'version') -or (Test-HermesPluginOrdinalEquals $fkv.Key 'kind')) {
                                if (-not $seenFields.Add($fkv.Key)) { throw 'Duplicate manifest field.' }
                                $fv = ConvertFrom-HermesPluginYamlScalar -Raw $fkv.ValueRaw
                                if (Test-HermesPluginOrdinalEquals $fkv.Key 'name') { if ($null -ne $fv) { $nameVal = $fv.Trim() } }
                                elseif (Test-HermesPluginOrdinalEquals $fkv.Key 'version') { if ($null -ne $fv) { $versionVal = $fv.Trim() } }
                                else { if ($null -ne $fv) { $kindVal = $fv.Trim().ToLowerInvariant() } }
                            }
                        }
                        break
                    }
                }

                if ($line[0] -eq [char]"`t") { throw 'Tab indentation is not supported in plugin manifest.' }
                if ($line[0] -eq [char]' ') { continue }

                $kv = Split-HermesPluginYamlKeyValue -Text $line
                if (-not $kv.Found) { throw 'Invalid top-level line in YAML plugin manifest.' }
                $keyCount++
                if ((Test-HermesPluginOrdinalEquals $kv.Key 'name') -or (Test-HermesPluginOrdinalEquals $kv.Key 'version') -or (Test-HermesPluginOrdinalEquals $kv.Key 'kind')) {
                    if (-not $seenFields.Add($kv.Key)) { throw 'Duplicate manifest field.' }
                    $rawCode = (Split-HermesPluginYamlComment -Text $kv.ValueRaw).Trim()
                    if ($rawCode.StartsWith('[') -or $rawCode.StartsWith('{') -or $rawCode -cmatch '\A[|>]') { throw 'Plugin metadata field must be a scalar.' }
                    $scalar = ConvertFrom-HermesPluginYamlScalar -Raw $kv.ValueRaw
                    if (Test-HermesPluginOrdinalEquals $kv.Key 'name') { if ($null -ne $scalar) { $nameVal = $scalar.Trim() } }
                    elseif (Test-HermesPluginOrdinalEquals $kv.Key 'version') { if ($null -ne $scalar) { $versionVal = $scalar.Trim() } }
                    else { if ($null -ne $scalar) { $kindVal = $scalar.Trim().ToLowerInvariant() } }
                }
            }
        }

        if ($keyCount -eq 0) { throw 'Empty plugin manifest.' }
        $resolvedName = if (-not [string]::IsNullOrWhiteSpace($nameVal)) { $nameVal } else { $FallbackName }
        if ($resolvedName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z') { throw 'Invalid plugin name.' }

        $resolvedKind = if (-not [string]::IsNullOrWhiteSpace($kindVal)) { $kindVal } else { $defaultKind }
        if ($resolvedKind -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,63}\z') { throw 'Invalid plugin kind.' }

        $resolvedVersion = $null
        if (-not [string]::IsNullOrWhiteSpace($versionVal)) {
            if ($versionVal -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\z') { throw 'Invalid plugin version.' }
            $resolvedVersion = $versionVal
        }

        return [pscustomobject]@{ Valid = $true; Name = $resolvedName; Kind = $resolvedKind; Version = $resolvedVersion }
    }
    catch {
        return [pscustomobject]@{ Valid = $false; Name = $FallbackName; Kind = $defaultKind; Version = $null }
    }
}

function Read-HermesPluginInstallMetadata {
    param([Parameter(Mandatory)] [string] $PluginsRoot)

    $metaPath = Join-Path $PluginsRoot '.install-metadata.json'
    try { Assert-PlainPathNoReparse -Path $metaPath -AllowMissing }
    catch { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Entries = @{} } }

    if (-not (Test-Path -LiteralPath $metaPath)) {
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Entries = @{} }
    }
    if ((Get-Item -LiteralPath $metaPath -Force).PSIsContainer) {
        return [pscustomobject]@{ Blocked = $true; Reason = 'hermes-plugins-metadata-invalid'; Entries = @{} }
    }
    try {
        $parsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($metaPath)) -AsHashtable -NoEnumerate -ErrorAction Stop
        if ($parsed -isnot [System.Collections.IDictionary]) { throw 'Metadata must be a JSON object.' }
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Entries = $parsed }
    }
    catch {
        return [pscustomobject]@{ Blocked = $true; Reason = 'hermes-plugins-metadata-invalid'; Entries = @{} }
    }
}

function Read-HermesPluginCatalogStamp {
    param([Parameter(Mandatory)] [string] $PluginDir)

    $stampPath = Join-Path $PluginDir '.hermes-catalog.json'
    try { Assert-PlainPathNoReparse -Path $stampPath -AllowMissing }
    catch { return [pscustomobject]@{ Present = $true; Reparse = $true; Invalid = $false; Data = $null } }

    if (-not (Test-Path -LiteralPath $stampPath)) {
        return [pscustomobject]@{ Present = $false; Reparse = $false; Invalid = $false; Data = $null }
    }
    if ((Get-Item -LiteralPath $stampPath -Force).PSIsContainer) {
        return [pscustomobject]@{ Present = $true; Reparse = $false; Invalid = $true; Data = $null }
    }
    try {
        $parsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($stampPath)) -AsHashtable -NoEnumerate -ErrorAction Stop
        if ($parsed -isnot [System.Collections.IDictionary]) {
            return [pscustomobject]@{ Present = $true; Reparse = $false; Invalid = $true; Data = $null }
        }
        return [pscustomobject]@{ Present = $true; Reparse = $false; Invalid = $false; Data = $parsed }
    }
    catch {
        return [pscustomobject]@{ Present = $true; Reparse = $false; Invalid = $true; Data = $null }
    }
}

function Read-HermesPluginGitInfo {
    param([Parameter(Mandatory)] [string] $PluginDir)

    $gitPath = Join-Path $PluginDir '.git'
    if (-not (Test-Path -LiteralPath $gitPath)) {
        return [pscustomobject]@{ Present = $false; Reparse = $false; Revision = $null; RemoteUrl = $null }
    }

    $gitItem = Get-Item -LiteralPath $gitPath -Force
    if ($gitItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        return [pscustomobject]@{ Present = $true; Reparse = $true; Revision = $null; RemoteUrl = $null }
    }
    if (-not $gitItem.PSIsContainer) {
        return [pscustomobject]@{ Present = $true; Reparse = $false; Revision = $null; RemoteUrl = $null }
    }

    $revision = $null
    $remoteUrl = $null

    $headPath = Join-Path $gitPath 'HEAD'
    if (Test-Path -LiteralPath $headPath) {
        $headItem = Get-Item -LiteralPath $headPath -Force
        if ($headItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            return [pscustomobject]@{ Present = $true; Reparse = $true; Revision = $null; RemoteUrl = $null }
        }
        if (-not $headItem.PSIsContainer) {
            $headText = ([IO.File]::ReadAllText($headPath)).Trim()
            if ($headText -cmatch '\A([0-9a-fA-F]{40})\z') {
                $revision = $Matches[1].ToLowerInvariant()
            }
            elseif ($headText -cmatch '\Aref:\s*(refs/[A-Za-z0-9._/-]+)\z') {
                $refName = $Matches[1]
                $safeRef = -not $refName.EndsWith('/')
                if ($safeRef) {
                    foreach ($seg in ($refName -split '/')) {
                        if ([string]::IsNullOrEmpty($seg) -or (Test-HermesPluginOrdinalEquals $seg '.') -or (Test-HermesPluginOrdinalEquals $seg '..')) {
                            $safeRef = $false; break
                        }
                    }
                }
                if ($safeRef) {
                    $looseRefPath = Join-Path $gitPath ($refName.Replace('/', '\'))
                    try { Assert-PlainPathNoReparse -Path $looseRefPath -AllowMissing }
                    catch { return [pscustomobject]@{ Present = $true; Reparse = $true; Revision = $null; RemoteUrl = $null } }
                    if (Test-Path -LiteralPath $looseRefPath -PathType Leaf) {
                        $refVal = ([IO.File]::ReadAllText($looseRefPath)).Trim()
                        if ($refVal -cmatch '\A([0-9a-fA-F]{40})\z') { $revision = $Matches[1].ToLowerInvariant() }
                    }
                    if ($null -eq $revision) {
                        $packedPath = Join-Path $gitPath 'packed-refs'
                        if (Test-Path -LiteralPath $packedPath) {
                            $packedItem = Get-Item -LiteralPath $packedPath -Force
                            if ($packedItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                                return [pscustomobject]@{ Present = $true; Reparse = $true; Revision = $null; RemoteUrl = $null }
                            }
                            if (-not $packedItem.PSIsContainer) {
                                foreach ($pline in [IO.File]::ReadAllLines($packedPath)) {
                                    if ($pline -cmatch '\A([0-9a-fA-F]{40})\s+(.+)\z' -and (Test-HermesPluginOrdinalEquals $Matches[2].Trim() $refName)) {
                                        $revision = $Matches[1].ToLowerInvariant()
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    $gitConfigPath = Join-Path $gitPath 'config'
    if (Test-Path -LiteralPath $gitConfigPath) {
        $cfgItem = Get-Item -LiteralPath $gitConfigPath -Force
        if ($cfgItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            return [pscustomobject]@{ Present = $true; Reparse = $true; Revision = $null; RemoteUrl = $null }
        }
        if (-not $cfgItem.PSIsContainer) {
            $inOrigin = $false
            foreach ($cline in [IO.File]::ReadAllLines($gitConfigPath)) {
                $t = $cline.Trim()
                if ($t.StartsWith('[')) { $inOrigin = ($t -imatch '\A\[remote\s+"origin"\]\z'); continue }
                if ($inOrigin -and $t -imatch '\Aurl\s*=\s*(.+)\z') {
                    $remoteUrl = Format-HermesPluginSafeSource -RawSource $Matches[1]
                    break
                }
            }
        }
    }

    return [pscustomobject]@{ Present = $true; Reparse = $false; Revision = $revision; RemoteUrl = $remoteUrl }
}

function Resolve-HermesPluginProvenance {
    param(
        [Parameter(Mandatory)] [string] $PluginDir,
        [Parameter(Mandatory)] [string] $PluginName,
        [Parameter(Mandatory)] [string] $PluginKey,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary] $MetadataEntries
    )

    $gitInfo = Read-HermesPluginGitInfo -PluginDir $PluginDir
    if ($gitInfo.Reparse) { return [pscustomobject]@{ Reparse = $true; Source = $null; Provenance = $null; Revision = $null } }

    $catalogStamp = Read-HermesPluginCatalogStamp -PluginDir $PluginDir
    if ($catalogStamp.Reparse) { return [pscustomobject]@{ Reparse = $true; Source = $null; Provenance = $null; Revision = $null } }

    $metaEntry = $null
    if ($MetadataEntries.Contains($PluginKey) -and $MetadataEntries[$PluginKey] -is [System.Collections.IDictionary]) {
        $metaEntry = $MetadataEntries[$PluginKey]
    }
    elseif ($MetadataEntries.Contains($PluginName) -and $MetadataEntries[$PluginName] -is [System.Collections.IDictionary]) {
        $metaEntry = $MetadataEntries[$PluginName]
    }

    if ($null -ne $metaEntry) {
        $catalogBlock = $null
        if ($metaEntry.Contains('catalog') -and $metaEntry['catalog'] -is [System.Collections.IDictionary]) {
            $catalogBlock = $metaEntry['catalog']
        }

        $metaRevision = if ($metaEntry.Contains('revision') -and $metaEntry['revision'] -is [string] -and $metaEntry['revision'].Trim() -cmatch '\A[0-9a-fA-F]{7,40}\z') {
            $metaEntry['revision'].Trim().ToLowerInvariant()
        } else { $null }

        $catalogSha = $null
        if ($null -ne $catalogBlock) {
            foreach ($shaKey in @('sha', 'pin')) {
                if ($catalogBlock.Contains($shaKey) -and $catalogBlock[$shaKey] -is [string] -and $catalogBlock[$shaKey].Trim() -cmatch '\A[0-9a-fA-F]{7,40}\z') {
                    $catalogSha = $catalogBlock[$shaKey].Trim().ToLowerInvariant()
                    break
                }
            }
        }
        $expectedRevision = if ($null -ne $metaRevision) { $metaRevision } else { $catalogSha }

        $baseProvenance = if ($null -ne $catalogBlock) { 'catalog' } else { 'git' }
        $sourceLabel = $null
        $metaTier = $null
        if ($null -ne $catalogBlock) {
            $rawMetaTier = if ($catalogBlock.Contains('tier') -and $catalogBlock['tier'] -is [string]) { $catalogBlock['tier'] } else { $null }
            $metaTier = Format-HermesPluginSafeTier -RawTier $rawMetaTier
            $sourceLabel = if ($null -ne $metaTier) { "catalog:$metaTier" } else { 'catalog' }
        }
        else {
            $rawSrc = if ($metaEntry.Contains('source') -and $metaEntry['source'] -is [string]) { $metaEntry['source'] } else { $null }
            $sourceLabel = Format-HermesPluginSafeSource -RawSource $rawSrc
            if ([string]::IsNullOrWhiteSpace($sourceLabel)) {
                $sourceLabel = if ($null -ne $gitInfo.RemoteUrl) { $gitInfo.RemoteUrl } else { 'git' }
            }
        }

        $drifted = $false
        if ($null -ne $metaRevision -and $null -ne $catalogSha -and (-not (Test-HermesPluginOrdinalEquals $metaRevision $catalogSha))) {
            $drifted = $true
        }
        if ($catalogStamp.Present) {
            if ($catalogStamp.Invalid) {
                $drifted = $true
            }
            else {
                $stampSha = if ($catalogStamp.Data.Contains('sha') -and $catalogStamp.Data['sha'] -is [string]) { $catalogStamp.Data['sha'].Trim().ToLowerInvariant() } else { $null }
                if ($null -ne $stampSha -and $null -ne $expectedRevision -and (-not (Test-HermesPluginOrdinalEquals $stampSha $expectedRevision))) { $drifted = $true }
                if ($null -ne $catalogBlock -and $catalogStamp.Data.Contains('tier')) {
                    $stampTierVal = if ($catalogStamp.Data['tier'] -is [string]) { Format-HermesPluginSafeTier -RawTier $catalogStamp.Data['tier'] } else { $null }
                    if ($null -ne $metaTier -and (-not (Test-HermesPluginOrdinalEquals $metaTier $stampTierVal))) { $drifted = $true }
                }
            }
        }
        if ($gitInfo.Present -and $null -ne $gitInfo.Revision -and $null -ne $expectedRevision -and (-not (Test-HermesPluginOrdinalEquals $gitInfo.Revision $expectedRevision))) {
            $drifted = $true
        }

        $effectiveRevision = if ($drifted -and $gitInfo.Present -and $null -ne $gitInfo.Revision) { $gitInfo.Revision }
            elseif ($null -ne $expectedRevision) { $expectedRevision }
            else { $gitInfo.Revision }

        return [pscustomobject]@{
            Reparse    = $false
            Source     = $sourceLabel
            Provenance = if ($drifted) { 'drift' } else { $baseProvenance }
            Revision   = $effectiveRevision
        }
    }

    if ($catalogStamp.Present) {
        $stampSha = if ((-not $catalogStamp.Invalid) -and $catalogStamp.Data.Contains('sha') -and $catalogStamp.Data['sha'] -is [string] -and $catalogStamp.Data['sha'].Trim() -cmatch '\A[0-9a-fA-F]{7,40}\z') {
            $catalogStamp.Data['sha'].Trim().ToLowerInvariant()
        } else { $gitInfo.Revision }
        $safeTier = if ((-not $catalogStamp.Invalid) -and $catalogStamp.Data.Contains('tier') -and $catalogStamp.Data['tier'] -is [string]) {
            Format-HermesPluginSafeTier -RawTier $catalogStamp.Data['tier']
        } else { $null }
        return [pscustomobject]@{
            Reparse    = $false
            Source     = if ($null -ne $safeTier) { "catalog:$safeTier" } else { 'catalog' }
            Provenance = 'drift'
            Revision   = $stampSha
        }
    }

    if ($gitInfo.Present) {
        return [pscustomobject]@{
            Reparse    = $false
            Source     = if ($null -ne $gitInfo.RemoteUrl) { $gitInfo.RemoteUrl } else { 'git:local' }
            Provenance = 'self-cloned'
            Revision   = $gitInfo.Revision
        }
    }

    return [pscustomobject]@{ Reparse = $false; Source = 'user'; Provenance = 'manual'; Revision = $null }
}

function Test-HermesPluginSkippedDirName {
    param([Parameter(Mandatory)] [string] $Name)

    if ([string]::IsNullOrEmpty($Name) -or $Name.StartsWith('.')) { return $true }
    if ($Name -cmatch '\A__.*__\z') { return $true }
    if ($script:HermesPluginSkippedDirSet.Contains($Name)) { return $true }
    if ($Name -imatch '\A(?:cursor|codex|windsurf|antigravity|vscode|github|copilot|roo|cline|gemini)-plugin\z') { return $true }
    return $false
}

function Find-HermesPluginManifestInDir {
    param([Parameter(Mandatory)] [string] $DirectoryPath)

    $selected = $null
    foreach ($fileName in $script:HermesPluginManifestNames) {
        $candidate = Join-Path $DirectoryPath $fileName
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        $item = Get-Item -LiteralPath $candidate -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            return [pscustomobject]@{ Reparse = $true; Path = $null }
        }
        if ((-not $item.PSIsContainer) -and ($null -eq $selected)) { $selected = $item.FullName }
    }
    return [pscustomobject]@{ Reparse = $false; Path = $selected }
}

function Find-HermesLivePlugins {
    param(
        [Parameter(Mandatory)] [string] $PluginsRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary] $MetadataEntries
    )

    $discovered = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $PluginsRoot -PathType Container)) {
        return [pscustomobject]@{ Blocked = $false; Reason = $null; Plugins = @() }
    }

    foreach ($topEntry in @(Get-ChildItem -LiteralPath $PluginsRoot -Force | Sort-Object Name)) {
        if (Test-HermesPluginSkippedDirName -Name $topEntry.Name) { continue }
        if ($topEntry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() }
        }
        if (-not $topEntry.PSIsContainer) { continue }

        $flatManifest = Find-HermesPluginManifestInDir -DirectoryPath $topEntry.FullName
        if ($flatManifest.Reparse) { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() } }
        if ($null -ne $flatManifest.Path) {
            $meta = Read-HermesPluginManifestFile -ManifestPath $flatManifest.Path -FallbackName $topEntry.Name -Category $null
            $prov = Resolve-HermesPluginProvenance -PluginDir $topEntry.FullName -PluginName $meta.Name -PluginKey $topEntry.Name -MetadataEntries $MetadataEntries
            if ($prov.Reparse) { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() } }
            $discovered.Add([pscustomobject]@{
                Name = $meta.Name; Key = $topEntry.Name; Kind = $meta.Kind; Version = $meta.Version
                Source = $prov.Source; Provenance = $prov.Provenance; Revision = $prov.Revision; ManifestValid = $meta.Valid
            })
            continue
        }

        foreach ($childEntry in @(Get-ChildItem -LiteralPath $topEntry.FullName -Force | Sort-Object Name)) {
            if (Test-HermesPluginSkippedDirName -Name $childEntry.Name) { continue }
            if ($childEntry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() }
            }
            if (-not $childEntry.PSIsContainer) { continue }

            $nestedManifest = Find-HermesPluginManifestInDir -DirectoryPath $childEntry.FullName
            if ($nestedManifest.Reparse) { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() } }
            if ($null -eq $nestedManifest.Path) { continue }

            $pluginKey = "$($topEntry.Name)/$($childEntry.Name)"
            $meta = Read-HermesPluginManifestFile -ManifestPath $nestedManifest.Path -FallbackName $childEntry.Name -Category $topEntry.Name
            $prov = Resolve-HermesPluginProvenance -PluginDir $childEntry.FullName -PluginName $meta.Name -PluginKey $pluginKey -MetadataEntries $MetadataEntries
            if ($prov.Reparse) { return [pscustomobject]@{ Blocked = $true; Reason = 'reparse-point-refused'; Plugins = @() } }
            $discovered.Add([pscustomobject]@{
                Name = $meta.Name; Key = $pluginKey; Kind = $meta.Kind; Version = $meta.Version
                Source = $prov.Source; Provenance = $prov.Provenance; Revision = $prov.Revision; ManifestValid = $meta.Valid
            })
        }
    }

    return [pscustomobject]@{ Blocked = $false; Reason = $null; Plugins = $discovered.ToArray() }
}

function Resolve-HermesPluginEnableState {
    param(
        [Parameter(Mandatory)] [string] $PluginName,
        [AllowNull()] [string] $PluginKey,
        [AllowNull()] [string] $Kind,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]] $EnabledSet,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]] $DisabledSet
    )

    $inEnabled = $EnabledSet.Contains($PluginName) -or ((-not [string]::IsNullOrEmpty($PluginKey)) -and $EnabledSet.Contains($PluginKey))
    $inDisabled = $DisabledSet.Contains($PluginName) -or ((-not [string]::IsNullOrEmpty($PluginKey)) -and $DisabledSet.Contains($PluginKey))

    if ($inEnabled -and $inDisabled) { return [pscustomobject]@{ Conflict = $true; Enabled = $null } }
    if ($inDisabled) { return [pscustomobject]@{ Conflict = $false; Enabled = $false } }
    if ($inEnabled) { return [pscustomobject]@{ Conflict = $false; Enabled = $true } }
    if (Test-HermesPluginOrdinalEquals $Kind 'model-provider') { return [pscustomobject]@{ Conflict = $false; Enabled = $true } }
    return [pscustomobject]@{ Conflict = $false; Enabled = $false }
}

function Test-HermesPluginRevisionMatch {
    param(
        [Parameter(Mandatory)] [string] $DeclaredRevision,
        [AllowNull()] [string] $LiveRevision
    )

    if (Test-HermesPluginOrdinalEquals $DeclaredRevision 'ANY') { return $true }
    if ([string]::IsNullOrWhiteSpace($LiveRevision)) { return $false }
    if ([string]::Equals($LiveRevision, $DeclaredRevision, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($DeclaredRevision -cmatch '\A[0-9a-fA-F]{7,39}\z' -and $LiveRevision.StartsWith($DeclaredRevision, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function New-HermesPluginsPlanResult {
    param(
        [Parameter(Mandatory)] [string] $State,
        [AllowNull()] [object] $Reason = $null,
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Summary,
        [AllowEmptyCollection()] [object[]] $Items = @()
    )

    return [pscustomobject]@{
        SchemaVersion     = 1
        Action            = 'Status'
        State             = $State
        Reason            = $Reason
        Profile           = $Context.Profile
        ActiveProfile     = $Context.ActiveProfile
        AvailableProfiles = @($Context.AvailableProfiles)
        PluginsRoot       = $Context.PluginsRootLabel
        Summary           = $Summary
        Items             = @($Items)
    }
}

function New-HermesPluginsItem {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [AllowNull()] [object] $Key = $null,
        [AllowNull()] [object] $Kind = $null,
        [AllowNull()] [object] $Version = $null,
        [Parameter(Mandatory)] [bool] $Declared,
        [Parameter(Mandatory)] [string] $Action,
        [AllowNull()] [object] $Reason = $null,
        [AllowNull()] [object] $Source = $null,
        [AllowNull()] [object] $Provenance = $null,
        [AllowNull()] [object] $Revision = $null,
        [AllowNull()] [object] $Enabled = $null
    )

    return [pscustomobject]@{
        Name = $Name; Key = $Key; Kind = $Kind; Version = $Version; Declared = $Declared
        Action = $Action; Reason = $Reason; Source = $Source; Provenance = $Provenance
        Revision = $Revision; Enabled = $Enabled
    }
}

function ConvertTo-HermesLivePluginItem {
    param(
        [Parameter(Mandatory)] [object] $Live,
        [AllowNull()] [System.Collections.IDictionary] $DeclaredEntry,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]] $EnabledSet,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]] $DisabledSet
    )

    $isDeclared = ($null -ne $DeclaredEntry)
    $enableState = Resolve-HermesPluginEnableState -PluginName $Live.Name -PluginKey $Live.Key -Kind $Live.Kind -EnabledSet $EnabledSet -DisabledSet $DisabledSet

    if (-not $Live.ManifestValid) {
        return New-HermesPluginsItem -Name $Live.Name -Key $Live.Key -Kind $Live.Kind -Version $Live.Version -Declared $isDeclared -Action 'blocked' -Reason 'hermes-plugin-manifest-invalid' -Source $Live.Source -Provenance $Live.Provenance -Revision $Live.Revision -Enabled $enableState.Enabled
    }
    if ($enableState.Conflict) {
        return New-HermesPluginsItem -Name $Live.Name -Key $Live.Key -Kind $Live.Kind -Version $Live.Version -Declared $isDeclared -Action 'blocked' -Reason 'hermes-plugin-enable-disable-conflict' -Source $Live.Source -Provenance $Live.Provenance -Revision $Live.Revision -Enabled $null
    }

    if (-not $isDeclared) {
        $reason = if (Test-HermesPluginOrdinalEquals $Live.Provenance 'drift') { 'undeclared-live-plugin,provenance-drift' } else { 'undeclared-live-plugin' }
        return New-HermesPluginsItem -Name $Live.Name -Key $Live.Key -Kind $Live.Kind -Version $Live.Version -Declared $false -Action 'untracked' -Reason $reason -Source $Live.Source -Provenance $Live.Provenance -Revision $Live.Revision -Enabled $enableState.Enabled
    }

    $diffs = [System.Collections.Generic.List[string]]::new()
    if (Test-HermesPluginOrdinalEquals $Live.Provenance 'drift') { $diffs.Add('provenance-drift') }
    if ($DeclaredEntry.Contains('Key') -and (-not (Test-HermesPluginOrdinalEquals $Live.Key ([string]$DeclaredEntry['Key'])))) { $diffs.Add('key-mismatch') }
    if ($DeclaredEntry.Contains('Kind') -and (-not (Test-HermesPluginOrdinalEquals ([string]$DeclaredEntry['Kind']) 'ANY')) -and (-not (Test-HermesPluginOrdinalEquals $Live.Kind ([string]$DeclaredEntry['Kind'])))) { $diffs.Add('kind-mismatch') }
    if ($DeclaredEntry.Contains('Source') -and (-not (Test-HermesPluginOrdinalEquals ([string]$DeclaredEntry['Source']) 'ANY')) -and (-not (Test-HermesPluginOrdinalEquals $Live.Source ([string]$DeclaredEntry['Source'])))) { $diffs.Add('source-mismatch') }
    if ($DeclaredEntry.Contains('Provenance') -and (-not (Test-HermesPluginOrdinalEquals ([string]$DeclaredEntry['Provenance']) 'ANY')) -and (-not (Test-HermesPluginOrdinalEquals $Live.Provenance 'drift')) -and (-not (Test-HermesPluginOrdinalEquals $Live.Provenance ([string]$DeclaredEntry['Provenance'])))) { $diffs.Add('provenance-mismatch') }
    if ($DeclaredEntry.Contains('Version') -and (-not (Test-HermesPluginOrdinalEquals ([string]$DeclaredEntry['Version']) 'ANY')) -and (-not (Test-HermesPluginOrdinalEquals $Live.Version ([string]$DeclaredEntry['Version'])))) { $diffs.Add('version-mismatch') }
    if ($DeclaredEntry.Contains('Revision') -and (-not (Test-HermesPluginRevisionMatch -DeclaredRevision ([string]$DeclaredEntry['Revision']) -LiveRevision $Live.Revision))) { $diffs.Add('revision-mismatch') }
    if ([bool]$enableState.Enabled -ne [bool]$DeclaredEntry['Enabled']) { $diffs.Add('enabled-mismatch') }

    $itemAction = if ($diffs.Count -gt 0) { 'different' } else { 'unchanged' }
    $itemReason = if ($diffs.Count -gt 0) { $diffs -join ',' } else { $null }
    return New-HermesPluginsItem -Name $Live.Name -Key $Live.Key -Kind $Live.Kind -Version $Live.Version -Declared $true -Action $itemAction -Reason $itemReason -Source $Live.Source -Provenance $Live.Provenance -Revision $Live.Revision -Enabled $enableState.Enabled
}

function Get-HermesPluginsPlan {
    param(
        [Parameter(Mandatory)] [string] $RepoRoot,
        [Parameter(Mandatory)] [string] $HomeRoot,
        [AllowNull()] [AllowEmptyString()] [string] $RequestedProfile = '',
        [switch] $ProfileExplicit
    )

    $manifest = Get-HermesPluginsManifest -RepoRoot $RepoRoot
    $declaredList = @($manifest.Plugins)
    $summary = [ordered]@{ unchanged = 0; missing = 0; different = 0; blocked = 0; untracked = 0 }

    $ctx = Resolve-HermesPluginProfileContext -HomeRoot $HomeRoot -RequestedProfile $RequestedProfile -ProfileExplicit:$ProfileExplicit
    if (-not (Test-HermesPluginOrdinalEquals $ctx.State 'checked')) {
        return New-HermesPluginsPlanResult -State $ctx.State -Reason $ctx.Reason -Context $ctx -Summary $summary
    }

    $configLists = Read-HermesPluginConfigLists -ProfileRoot $ctx.ProfileRoot
    if ($configLists.Blocked) {
        return New-HermesPluginsPlanResult -State 'blocked' -Reason $configLists.Reason -Context $ctx -Summary $summary
    }

    $metadata = Read-HermesPluginInstallMetadata -PluginsRoot $ctx.PluginsRoot
    if ($metadata.Blocked) {
        return New-HermesPluginsPlanResult -State 'blocked' -Reason $metadata.Reason -Context $ctx -Summary $summary
    }

    $scan = Find-HermesLivePlugins -PluginsRoot $ctx.PluginsRoot -MetadataEntries $metadata.Entries
    if ($scan.Blocked) {
        return New-HermesPluginsPlanResult -State 'blocked' -Reason $scan.Reason -Context $ctx -Summary $summary
    }

    $liveByName = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($plugin in @($scan.Plugins)) {
        if (-not $liveByName.ContainsKey($plugin.Name)) {
            $liveByName[$plugin.Name] = [System.Collections.Generic.List[object]]::new()
        }
        $liveByName[$plugin.Name].Add($plugin)
    }

    $handledNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $handledConflictTokens = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $items = [System.Collections.Generic.List[object]]::new()

    foreach ($decl in $declaredList) {
        $declName = [string]$decl['Name']
        $declKey = if ($decl.Contains('Key')) { [string]$decl['Key'] } else { $null }
        $null = $handledNames.Add($declName)
        $null = $handledConflictTokens.Add($declName)
        if ($null -ne $declKey) { $null = $handledConflictTokens.Add($declKey) }

        if (-not $liveByName.ContainsKey($declName)) {
            $missingState = Resolve-HermesPluginEnableState -PluginName $declName -PluginKey $declKey -Kind $null -EnabledSet $configLists.Enabled -DisabledSet $configLists.Disabled
            $missingAction = if ($missingState.Conflict) { 'blocked' } else { 'missing' }
            $missingReason = if ($missingState.Conflict) { 'hermes-plugin-enable-disable-conflict' } else { 'declared-plugin-not-installed' }
            $declKind = if ($decl.Contains('Kind') -and (-not (Test-HermesPluginOrdinalEquals ([string]$decl['Kind']) 'ANY'))) { [string]$decl['Kind'] } else { $null }
            $declSource = if ($decl.Contains('Source') -and (-not (Test-HermesPluginOrdinalEquals ([string]$decl['Source']) 'ANY'))) { [string]$decl['Source'] } else { $null }
            $items.Add((New-HermesPluginsItem -Name $declName -Key $declKey -Kind $declKind -Declared $true -Action $missingAction -Reason $missingReason -Source $declSource))
            continue
        }

        $group = $liveByName[$declName]
        if ($group.Count -gt 1) {
            foreach ($dup in $group) {
                $null = $handledConflictTokens.Add($dup.Key)
                $items.Add((New-HermesPluginsItem -Name $dup.Name -Key $dup.Key -Kind $dup.Kind -Version $dup.Version -Declared $true -Action 'blocked' -Reason 'hermes-plugin-duplicate-name' -Source $dup.Source -Provenance $dup.Provenance -Revision $dup.Revision))
            }
            continue
        }

        $null = $handledConflictTokens.Add($group[0].Key)
        $items.Add((ConvertTo-HermesLivePluginItem -Live $group[0] -DeclaredEntry $decl -EnabledSet $configLists.Enabled -DisabledSet $configLists.Disabled))
    }

    foreach ($nameKey in @($liveByName.Keys | Sort-Object -CaseSensitive)) {
        if ($handledNames.Contains($nameKey)) { continue }
        $group = $liveByName[$nameKey]
        if ($group.Count -gt 1) {
            foreach ($dup in $group) {
                $null = $handledConflictTokens.Add($dup.Name)
                $null = $handledConflictTokens.Add($dup.Key)
                $items.Add((New-HermesPluginsItem -Name $dup.Name -Key $dup.Key -Kind $dup.Kind -Version $dup.Version -Declared $false -Action 'blocked' -Reason 'hermes-plugin-duplicate-name' -Source $dup.Source -Provenance $dup.Provenance -Revision $dup.Revision))
            }
            continue
        }
        $null = $handledConflictTokens.Add($group[0].Name)
        $null = $handledConflictTokens.Add($group[0].Key)
        $items.Add((ConvertTo-HermesLivePluginItem -Live $group[0] -DeclaredEntry $null -EnabledSet $configLists.Enabled -DisabledSet $configLists.Disabled))
    }

    # Surface any config.yaml enabled/disabled conflict for plugins not installed or declared.
    foreach ($token in @($configLists.Enabled | Sort-Object -CaseSensitive)) {
        if (-not $configLists.Disabled.Contains($token) -or $handledConflictTokens.Contains($token)) { continue }
        $null = $handledConflictTokens.Add($token)
        $items.Add((New-HermesPluginsItem -Name $token -Declared $false -Action 'blocked' -Reason 'hermes-plugin-enable-disable-conflict'))
    }

    $sortedItems = @($items | Sort-Object Name, Key)
    foreach ($item in $sortedItems) {
        if ($summary.Contains($item.Action)) { $summary[$item.Action]++ }
    }

    return New-HermesPluginsPlanResult -State 'checked' -Reason $null -Context $ctx -Summary $summary -Items $sortedItems
}

function ConvertTo-HermesPluginsReport {
    param([Parameter(Mandatory)] [object] $Plan)

    $availableProfiles = [System.Collections.Generic.List[string]]::new()
    foreach ($prof in @($Plan.AvailableProfiles)) { $availableProfiles.Add([string]$prof) }

    $projectedItems = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Plan.Items)) {
        $projectedItems.Add([ordered]@{
            Name       = [string]$item.Name
            Key        = $item.Key
            Kind       = $item.Kind
            Version    = $item.Version
            Declared   = [bool]$item.Declared
            Action     = [string]$item.Action
            Reason     = $item.Reason
            Source     = $item.Source
            Provenance = $item.Provenance
            Revision   = $item.Revision
            Enabled    = $item.Enabled
        })
    }

    return [ordered]@{
        SchemaVersion     = 1
        Action            = [string]$Plan.Action
        State             = [string]$Plan.State
        Reason            = $Plan.Reason
        Profile           = [string]$Plan.Profile
        ActiveProfile     = $Plan.ActiveProfile
        AvailableProfiles = $availableProfiles.ToArray()
        PluginsRoot       = [string]$Plan.PluginsRoot
        Summary           = [ordered]@{
            unchanged = [int]$Plan.Summary.unchanged
            missing   = [int]$Plan.Summary.missing
            different = [int]$Plan.Summary.different
            blocked   = [int]$Plan.Summary.blocked
            untracked = [int]$Plan.Summary.untracked
        }
        Items             = $projectedItems.ToArray()
    }
}

function Write-HermesPluginsJsonFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [object] $Value
    )

    Assert-PlainPathNoReparse -Path $Path -AllowMissing
    $parent = Split-Path -Parent $Path
    if ($parent) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 10) + "`n", [Text.UTF8Encoding]::new($false))
}

function Write-HermesPluginsConsoleReport {
    param([Parameter(Mandatory)] [object] $Plan)

    $activeDisplay = if ($null -ne $Plan.ActiveProfile) { $Plan.ActiveProfile } else { 'unknown' }
    Write-Host "Hermes plugins root: $($Plan.PluginsRoot) (Profile=$($Plan.Profile), ActiveProfile=$activeDisplay, State=$($Plan.State))"
    if (@($Plan.AvailableProfiles).Count -gt 0) {
        Write-Host ("Available profiles: {0}" -f (@($Plan.AvailableProfiles) -join ', '))
    }
    if ($Plan.Reason) { Write-Host "Reason: $($Plan.Reason)" }
    if (@($Plan.Items).Count -gt 0) {
        $Plan.Items | Select-Object Name, Kind, Version, Provenance, Enabled, Action, Reason | Format-Table Name, Kind, Version, Provenance, Enabled, Action, Reason -AutoSize | Out-String | Write-Host
    }
    $s = $Plan.Summary
    Write-Host ("Plugins summary: unchanged={0}  missing={1}  different={2}  blocked={3}  untracked={4}" -f $s.unchanged, $s.missing, $s.different, $s.blocked, $s.untracked)
    Write-Host "Mode: status (read-only; manage plugins via 'hermes plugins ...')"
}

if ($MyInvocation.InvocationName -eq '.') { return }

$profileExplicit = $PSBoundParameters.ContainsKey('Profile')
if ($profileExplicit -and [string]::IsNullOrWhiteSpace($Profile)) {
    throw 'Invalid Hermes profile name: profile cannot be empty.'
}
if ($profileExplicit -and (-not (Test-HermesPluginProfileName -Name $Profile -AllowDefault))) {
    throw "Invalid Hermes profile name '$Profile'."
}

$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
if ([string]::IsNullOrWhiteSpace($HomeRoot)) { throw 'HomeRoot could not be determined.' }

$planResult = Get-HermesPluginsPlan -RepoRoot $RepoRoot -HomeRoot $HomeRoot -RequestedProfile $Profile -ProfileExplicit:$profileExplicit
$report = ConvertTo-HermesPluginsReport -Plan $planResult

if ($JsonPath) { Write-HermesPluginsJsonFile -Path ([IO.Path]::GetFullPath($JsonPath)) -Value $report }
if ($Json) { ConvertTo-Json -InputObject $report -Depth 10 } else { Write-HermesPluginsConsoleReport -Plan $planResult }
