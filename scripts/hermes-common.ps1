#requires -Version 7.0
<#
.SYNOPSIS
    Shared fail-closed Hermes profile validation and resolution helpers. Dot-source only.

.DESCRIPTION
    Single source of truth for Hermes v0.23.5 profile naming, reserved-name rejection,
    identity-marker liveness checks, tombstone refusal, reparse-point checks, and
    default vs named profile resolution. Strictly read-only: never creates or modifies
    any Hermes directory or file.

.NOTES
    Keep exactly one definition of each helper in the repository: the syntax gate's
    unknown-parameter pass skips names defined in more than one script.
#>

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'repo-common.ps1')

$script:HermesProfileNameRegex = '\A[a-z0-9][a-z0-9_-]{0,63}\z'
$script:HermesReservedProfileNames = @('hermes', 'default', 'test', 'tmp', 'root', 'sudo')
$script:HermesProfileIdentityMarkers = @('config.yaml', '.env', 'SOUL.md', 'profile.yaml', 'auth.json', 'state.db')

function Test-HermesProfileName {
    <#
    .SYNOPSIS
        Validates a Hermes profile identifier against the Hermes v0.23.5 naming contract.
        Rejects reserved names (hermes, default, test, tmp, root, sudo) as named profiles.
        Pass -AllowDefault to also accept the literal 'default' selector.
    #>
    param(
        [AllowNull()] [AllowEmptyString()] [object] $Name,
        [switch] $AllowDefault
    )

    if ($Name -isnot [string] -or [string]::IsNullOrEmpty($Name)) {
        return $false
    }
    if ($AllowDefault -and [string]::Equals($Name, 'default', [System.StringComparison]::Ordinal)) {
        return $true
    }
    if ($Name -cnotmatch $script:HermesProfileNameRegex) {
        return $false
    }
    foreach ($reserved in $script:HermesReservedProfileNames) {
        if ([string]::Equals($Name, $reserved, [System.StringComparison]::Ordinal)) {
            return $false
        }
    }
    return $true
}

function Assert-HermesProfileSelector {
    param(
        [AllowNull()] [AllowEmptyString()] [string] $Profile
    )

    if (Test-HermesProfileName -Name $Profile -AllowDefault) {
        return
    }
    if (-not [string]::IsNullOrEmpty($Profile)) {
        foreach ($reserved in $script:HermesReservedProfileNames) {
            if ([string]::Equals($Profile, $reserved, [System.StringComparison]::Ordinal) -and (-not [string]::Equals($Profile, 'default', [System.StringComparison]::Ordinal))) {
                throw "hermes-profile-name-invalid: '$Profile' is a reserved Hermes profile name."
            }
        }
    }
    throw "hermes-profile-name-invalid: invalid Hermes profile name '$Profile'. Expected 'default' or a named profile matching ^[a-z0-9][a-z0-9_-]{0,63}$."
}

function Test-HermesEnvHomeMatchesDefault {
    param(
        [Parameter(Mandatory)] [string] $DefaultRoot,
        [Parameter(Mandatory)] [string] $HermesHomeOverride
    )

    try {
        if ([string]::IsNullOrEmpty($HermesHomeOverride)) {
            return $false
        }
        if (-not [string]::Equals($HermesHomeOverride.Trim(), $HermesHomeOverride, [System.StringComparison]::Ordinal)) {
            return $false
        }
        if ($HermesHomeOverride -match '[\p{Cc}\p{Cf}]') {
            return $false
        }
        if ($HermesHomeOverride.StartsWith('\\', [System.StringComparison]::Ordinal) -or $HermesHomeOverride.StartsWith('//', [System.StringComparison]::Ordinal)) {
            return $false
        }
        if (-not [IO.Path]::IsPathFullyQualified($HermesHomeOverride)) {
            return $false
        }

        $candidateRaw = $HermesHomeOverride
        if ($candidateRaw.Length -gt 3 -and ($candidateRaw.EndsWith('\', [System.StringComparison]::Ordinal) -or $candidateRaw.EndsWith('/', [System.StringComparison]::Ordinal))) {
            $candidateRaw = $candidateRaw.Substring(0, $candidateRaw.Length - 1)
        }
        if ($candidateRaw.EndsWith('\', [System.StringComparison]::Ordinal) -or $candidateRaw.EndsWith('/', [System.StringComparison]::Ordinal)) {
            return $false
        }
        if ($candidateRaw -cnotmatch '\A[A-Za-z]:[\\/]') {
            return $false
        }
        $remainder = $candidateRaw.Substring(3)
        if ([string]::IsNullOrEmpty($remainder)) {
            return $false
        }
        foreach ($seg in ($remainder -split '[\\/]')) {
            if ([string]::IsNullOrEmpty($seg)) {
                return $false
            }
            if ([string]::Equals($seg, '.', [System.StringComparison]::Ordinal) -or [string]::Equals($seg, '..', [System.StringComparison]::Ordinal)) {
                return $false
            }
            if ($seg -match '\A\s' -or $seg -match '[\s\.]\z') {
                return $false
            }
        }

        $provider = $null
        $drive = $null
        $resolvedDefault = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DefaultRoot, [ref]$provider, [ref]$drive)
        $defaultProvider = $provider
        $provider = $null
        $drive = $null
        $resolvedOverride = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($HermesHomeOverride, [ref]$provider, [ref]$drive)
        if ($null -ne $defaultProvider -and [string]::Equals($defaultProvider.Name, 'FileSystem', [System.StringComparison]::Ordinal) -and
            $null -ne $provider -and [string]::Equals($provider.Name, 'FileSystem', [System.StringComparison]::Ordinal)) {
            $normDefault = [IO.Path]::GetFullPath($resolvedDefault).TrimEnd('\', '/')
            $normOverride = [IO.Path]::GetFullPath($resolvedOverride).TrimEnd('\', '/')
            return [string]::Equals($normOverride, $normDefault, [System.StringComparison]::OrdinalIgnoreCase)
        }
    }
    catch {
        return $false
    }
    return $false
}

function Test-HermesProfileHasIdentity {
    <#
    .SYNOPSIS
        Returns $true iff a named profile directory carries at least one plain
        (non-reparse, regular-file) Hermes identity marker.
    #>
    param([Parameter(Mandatory)] [string] $ProfileRoot)

    foreach ($marker in $script:HermesProfileIdentityMarkers) {
        $markerPath = Join-Path $ProfileRoot $marker
        $item = Get-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and (-not $item.PSIsContainer) -and (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            return $true
        }
    }
    return $false
}

function Get-HermesInstalledProfilesFromDefaultRoot {
    param([Parameter(Mandatory)] [string] $DefaultRoot)

    $profiles = [System.Collections.Generic.List[string]]::new()
    $profiles.Add('default')

    $profilesDir = Join-Path $DefaultRoot 'profiles'
    $profilesItem = Get-Item -LiteralPath $profilesDir -Force -ErrorAction SilentlyContinue
    if ($null -eq $profilesItem -or (-not $profilesItem.PSIsContainer) -or ($profilesItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return $profiles.ToArray()
    }

    $tombstones = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $deletedDir = Join-Path $profilesDir '.deleted'
    $deletedItem = Get-Item -LiteralPath $deletedDir -Force -ErrorAction SilentlyContinue
    if ($null -ne $deletedItem) {
        if ((-not $deletedItem.PSIsContainer) -or ($deletedItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return $profiles.ToArray()
        }
        foreach ($tomb in @(Get-ChildItem -LiteralPath $deletedDir -Force)) {
            $null = $tombstones.Add($tomb.Name)
        }
    }

    $named = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @(Get-ChildItem -LiteralPath $profilesDir -Force | Sort-Object Name)) {
        if ($entry.Name.StartsWith('.', [System.StringComparison]::Ordinal)) { continue }
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if (-not $entry.PSIsContainer) { continue }
        if (-not (Test-HermesProfileName -Name $entry.Name)) { continue }
        if ($tombstones.Contains($entry.Name)) { continue }
        if (-not (Test-HermesProfileHasIdentity -ProfileRoot $entry.FullName)) { continue }
        $named.Add($entry.Name)
    }

    foreach ($name in @($named | Sort-Object -CaseSensitive)) {
        $profiles.Add($name)
    }
    return $profiles.ToArray()
}

function Get-HermesInstalledProfiles {
    <#
    .SYNOPSIS
        Lists live Hermes profiles ('default' plus valid, non-tombstoned, identity-bearing
        named profiles under %LOCALAPPDATA%/hermes/profiles). Returns @() when Hermes is
        absent or env/root guards fail.
    #>
    param([Parameter(Mandatory)] [string] $HomeRoot)

    $defaultRoot = Join-Path $HomeRoot 'AppData\Local\hermes'
    $suffixEnv = [Environment]::GetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX')
    if (-not [string]::IsNullOrEmpty($suffixEnv)) {
        return @()
    }
    $hermesHomeEnv = [Environment]::GetEnvironmentVariable('HERMES_HOME')
    if (-not [string]::IsNullOrEmpty($hermesHomeEnv)) {
        if (-not (Test-HermesEnvHomeMatchesDefault -DefaultRoot $defaultRoot -HermesHomeOverride $hermesHomeEnv)) {
            return @()
        }
    }

    try {
        Assert-PlainPathNoReparse -Path $defaultRoot -AllowMissing
    }
    catch {
        return @()
    }

    $rootItem = Get-Item -LiteralPath $defaultRoot -Force -ErrorAction SilentlyContinue
    if ($null -eq $rootItem -or (-not $rootItem.PSIsContainer)) {
        return @()
    }

    return @(Get-HermesInstalledProfilesFromDefaultRoot -DefaultRoot $defaultRoot)
}

function Read-HermesActiveProfileState {
    param([Parameter(Mandatory)] [string] $DefaultRoot)

    $activeProfilePath = Join-Path $DefaultRoot 'active_profile'
    try {
        Assert-PlainPathNoReparse -Path $activeProfilePath -AllowMissing
    }
    catch {
        return [pscustomobject]@{
            Valid         = $false
            Reparse       = $true
            ActiveProfile = $null
            Reason        = 'hermes-active-profile-reparse'
        }
    }

    $item = Get-Item -LiteralPath $activeProfilePath -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return [pscustomobject]@{
            Valid         = $true
            Reparse       = $false
            ActiveProfile = 'default'
            Reason        = $null
        }
    }
    if ($item.PSIsContainer) {
        return [pscustomobject]@{
            Valid         = $false
            Reparse       = $false
            ActiveProfile = $null
            Reason        = 'hermes-active-profile-invalid'
        }
    }

    $rawText = $null
    try {
        $rawText = [IO.File]::ReadAllText($activeProfilePath)
    }
    catch {
        return [pscustomobject]@{
            Valid         = $false
            Reparse       = $false
            ActiveProfile = $null
            Reason        = 'hermes-active-profile-invalid'
        }
    }

    $trimmed = $rawText.Trim()
    if ([string]::IsNullOrEmpty($trimmed)) {
        return [pscustomobject]@{
            Valid         = $false
            Reparse       = $false
            ActiveProfile = $null
            Reason        = 'hermes-active-profile-invalid'
        }
    }
    if ([string]::Equals($trimmed, 'default', [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{
            Valid         = $true
            Reparse       = $false
            ActiveProfile = 'default'
            Reason        = $null
        }
    }
    if (Test-HermesProfileName -Name $trimmed) {
        return [pscustomobject]@{
            Valid         = $true
            Reparse       = $false
            ActiveProfile = $trimmed
            Reason        = $null
        }
    }
    return [pscustomobject]@{
        Valid         = $false
        Reparse       = $false
        ActiveProfile = $null
        Reason        = 'hermes-non-default-active-profile'
    }
}

function Resolve-HermesProfileContext {
    <#
    .SYNOPSIS
        Validates and resolves the target Hermes profile root under %LOCALAPPDATA%/hermes.
        When -Profile is omitted, enforces Phase 1 default-only semantics (blocking if
        active_profile is non-default). When -Profile is explicitly supplied, overrides
        sticky active_profile while failing closed on env overrides, reparse points,
        missing profiles, tombstones, and ghost directories lacking identity markers.
    #>
    param(
        [Parameter(Mandatory)] [string] $HomeRoot,
        [AllowNull()] [AllowEmptyString()] [string] $Profile,
        [switch] $ExplicitProfile
    )

    $isExplicit = $ExplicitProfile.IsPresent -or (-not [string]::IsNullOrEmpty($Profile))
    $targetProfile = 'default'
    if ($isExplicit) {
        Assert-HermesProfileSelector -Profile $Profile
        $targetProfile = $Profile
    }

    $isDefault = ($targetProfile -ceq 'default')
    $defaultRoot = Join-Path $HomeRoot 'AppData\Local\hermes'
    $profilesDir = Join-Path $defaultRoot 'profiles'
    $deletedDir = Join-Path $profilesDir '.deleted'
    $profileRoot = if ($isDefault) { $defaultRoot } else { Join-Path $profilesDir $targetProfile }
    $relativeRootLabel = if ($isDefault) { '%LOCALAPPDATA%/hermes' } else { "%LOCALAPPDATA%/hermes/profiles/$targetProfile" }

    $buildResult = {
        param(
            [string] $State,
            [AllowNull()] [object] $Reason,
            [bool] $Installed,
            [bool] $Blocked,
            [AllowNull()] [object] $ActiveProfile,
            [AllowEmptyCollection()] [string[]] $AvailableProfiles
        )
        return [pscustomobject]@{
            State             = $State
            Reason            = if ($null -eq $Reason) { $null } else { [string] $Reason }
            Installed         = $Installed
            Blocked           = $Blocked
            Profile           = $targetProfile
            IsDefault         = $isDefault
            ProfileExplicit   = $isExplicit
            ActiveProfile     = if ($null -eq $ActiveProfile) { $null } else { [string] $ActiveProfile }
            AvailableProfiles = @($AvailableProfiles)
            DefaultRoot       = $defaultRoot
            ProfileRoot       = $profileRoot
            RelativeRootLabel = $relativeRootLabel
        }
    }

    $hermesHomeEnv = [Environment]::GetEnvironmentVariable('HERMES_HOME')
    if (-not [string]::IsNullOrEmpty($hermesHomeEnv)) {
        if (-not (Test-HermesEnvHomeMatchesDefault -DefaultRoot $defaultRoot -HermesHomeOverride $hermesHomeEnv)) {
            return (& $buildResult 'blocked' 'hermes-home-override-unsupported' $false $true $null @())
        }
    }

    $suffixEnv = [Environment]::GetEnvironmentVariable('HERMES_DATA_DIR_SUFFIX')
    if (-not [string]::IsNullOrEmpty($suffixEnv)) {
        return (& $buildResult 'blocked' 'hermes-data-dir-suffix-unsupported' $false $true $null @())
    }

    try {
        Assert-PlainPathNoReparse -Path $defaultRoot -AllowMissing
    }
    catch {
        return (& $buildResult 'blocked' 'reparse-point-refused' $false $true $null @())
    }

    $rootItem = Get-Item -LiteralPath $defaultRoot -Force -ErrorAction SilentlyContinue
    if ($null -eq $rootItem) {
        return (& $buildResult 'not-installed' 'hermes-home-missing' $false $false $null @())
    }
    if (-not $rootItem.PSIsContainer) {
        return (& $buildResult 'blocked' 'hermes-home-not-directory' $false $true $null @())
    }

    $availableProfiles = @(Get-HermesInstalledProfilesFromDefaultRoot -DefaultRoot $defaultRoot)

    $activeState = Read-HermesActiveProfileState -DefaultRoot $defaultRoot
    if ($activeState.Reparse) {
        return (& $buildResult 'blocked' $activeState.Reason $false $true $null $availableProfiles)
    }

    if (-not $isExplicit) {
        if (-not $activeState.Valid) {
            return (& $buildResult 'blocked' $activeState.Reason $false $true $activeState.ActiveProfile $availableProfiles)
        }
        if ($activeState.ActiveProfile -cne 'default') {
            return (& $buildResult 'blocked' 'hermes-non-default-active-profile' $false $true $activeState.ActiveProfile $availableProfiles)
        }
    }

    if ($isDefault) {
        return (& $buildResult 'checked' $null $true $false $activeState.ActiveProfile $availableProfiles)
    }

    try {
        Assert-PlainPathNoReparse -Path $profilesDir -AllowMissing
    }
    catch {
        return (& $buildResult 'blocked' 'reparse-point-refused' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    $profilesItem = Get-Item -LiteralPath $profilesDir -Force -ErrorAction SilentlyContinue
    if ($null -eq $profilesItem) {
        return (& $buildResult 'not-installed' 'hermes-profile-not-found' $false $false $activeState.ActiveProfile $availableProfiles)
    }
    if (-not $profilesItem.PSIsContainer) {
        return (& $buildResult 'blocked' 'hermes-profiles-dir-not-directory' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    try {
        Assert-PlainPathNoReparse -Path $deletedDir -AllowMissing
    }
    catch {
        return (& $buildResult 'blocked' 'reparse-point-refused' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    $deletedItem = Get-Item -LiteralPath $deletedDir -Force -ErrorAction SilentlyContinue
    if ($null -ne $deletedItem) {
        if (-not $deletedItem.PSIsContainer) {
            return (& $buildResult 'blocked' 'hermes-deleted-dir-not-directory' $false $true $activeState.ActiveProfile $availableProfiles)
        }
        $tombstonePath = Join-Path $deletedDir $targetProfile
        try {
            Assert-PlainPathNoReparse -Path $tombstonePath -AllowMissing
        }
        catch {
            return (& $buildResult 'blocked' 'reparse-point-refused' $false $true $activeState.ActiveProfile $availableProfiles)
        }
        $tombstoneItem = Get-Item -LiteralPath $tombstonePath -Force -ErrorAction SilentlyContinue
        if ($null -ne $tombstoneItem) {
            return (& $buildResult 'blocked' 'hermes-profile-deleted' $false $true $activeState.ActiveProfile $availableProfiles)
        }
    }

    try {
        Assert-PlainPathNoReparse -Path $profileRoot -AllowMissing
    }
    catch {
        return (& $buildResult 'blocked' 'reparse-point-refused' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    $profileItem = Get-Item -LiteralPath $profileRoot -Force -ErrorAction SilentlyContinue
    if ($null -eq $profileItem) {
        return (& $buildResult 'not-installed' 'hermes-profile-not-found' $false $false $activeState.ActiveProfile $availableProfiles)
    }
    if (-not $profileItem.PSIsContainer) {
        return (& $buildResult 'blocked' 'hermes-profile-not-directory' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    if (-not (Test-HermesProfileHasIdentity -ProfileRoot $profileRoot)) {
        return (& $buildResult 'blocked' 'hermes-profile-no-identity' $false $true $activeState.ActiveProfile $availableProfiles)
    }

    return (& $buildResult 'checked' $null $true $false $activeState.ActiveProfile $availableProfiles)
}
