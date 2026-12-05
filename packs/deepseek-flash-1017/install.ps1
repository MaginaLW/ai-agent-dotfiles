#requires -Version 5.1
<#
.SYNOPSIS
    Installs or updates the deepseek-flash-1017 offline skill pack into a target skills root.
.DESCRIPTION
    Defaults to DryRun (zero writes). Pass -Apply to write changes.
    Supports PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
    [string] $Target,
    [string] $Preset,
    [switch] $Apply,
    [string] $PackRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$CanonicalSkills = @(
    'ds-flash-guardrails',
    'ds-flash-impact-check',
    'ds-flash-code-review',
    'ds-flash-scoped-checks',
    'ds-flash-simplify',
    'ds-flash-trim-cot'
)

function Get-ResolvedFullPath {
    param([Parameter(Mandatory)] [string] $RawPath)
    $provider = $null
    $drive = $null
    $unresolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RawPath, [ref]$provider, [ref]$drive)
    return [System.IO.Path]::GetFullPath($unresolved)
}

function Assert-NoReparseAncestors {
    param([Parameter(Mandatory)] [string] $FullPath)
    $current = $FullPath.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    while (-not [string]::IsNullOrEmpty($current)) {
        $root = [System.IO.Path]::GetPathRoot($current)
        if ($current -eq $root) { break }
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw "Refusing reparse point or symlink in path: $current"
            }
        }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
}

function Assert-DirectoryTreeSafe {
    param([Parameter(Mandatory)] [string] $DirPath)
    Assert-NoReparseAncestors -FullPath $DirPath
    if (-not (Test-Path -LiteralPath $DirPath)) { return }
    $rootItem = Get-Item -LiteralPath $DirPath -Force
    if ($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing reparse point or symlink directory: $DirPath"
    }
    if (-not $rootItem.PSIsContainer) {
        throw "Expected directory but found file: $DirPath"
    }
    foreach ($entry in @(Get-ChildItem -LiteralPath $DirPath -Recurse -Force)) {
        if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw "Refusing reparse point or symlink inside tree: $($entry.FullName)"
        }
    }
}

function Test-ContainsSystemSegment {
    param([Parameter(Mandatory)] [string] $FullPath)
    $segments = $FullPath -split '[\\/]+'
    foreach ($segment in $segments) {
        if ($segment -ieq '.system') {
            return $true
        }
    }
    return $false
}

function Get-DirectoryManifest {
    param([Parameter(Mandatory)] [string] $DirPath)
    $prefix = [System.IO.Path]::GetFullPath($DirPath)
    $sep = [string][System.IO.Path]::DirectorySeparatorChar
    $altSep = [string][System.IO.Path]::AltDirectorySeparatorChar
    if ((-not $prefix.EndsWith($sep)) -and (-not $prefix.EndsWith($altSep))) {
        $prefix = $prefix + $sep
    }
    $entries = New-Object System.Collections.Generic.List[string]
    $files = @(Get-ChildItem -LiteralPath $DirPath -Recurse -Force | Where-Object { -not $_.PSIsContainer })
    foreach ($file in $files) {
        $fullFile = [System.IO.Path]::GetFullPath($file.FullName)
        $rel = $fullFile.Substring($prefix.Length).Replace('\', '/')
        $hash = (Get-FileHash -LiteralPath $fullFile -Algorithm SHA256).Hash.ToLowerInvariant()
        $null = $entries.Add(($rel + ':' + $hash))
    }
    $sorted = @($entries | Sort-Object)
    return ($sorted -join "`n")
}

$hasTarget = -not [string]::IsNullOrWhiteSpace($Target)
$hasPreset = -not [string]::IsNullOrWhiteSpace($Preset)
if ($hasTarget -and $hasPreset) {
    throw 'Pass either -Target or -Preset, not both.'
}
if ((-not $hasTarget) -and (-not $hasPreset)) {
    throw 'Missing destination: pass either -Target <dir> or -Preset <project-agents|user-agents|codex|dsh>.'
}

$resolvedRawTarget = $Target
if ($hasPreset) {
    $homeDir = $HOME
    if ([string]::IsNullOrWhiteSpace($homeDir)) {
        $homeDir = [Environment]::GetFolderPath('UserProfile')
    }
    switch ($Preset) {
        'project-agents' {
            $cwd = (Get-Location).Path
            $resolvedRawTarget = Join-Path $cwd (Join-Path '.agents' 'skills')
        }
        'user-agents' {
            if ([string]::IsNullOrWhiteSpace($homeDir)) { throw 'Unable to resolve user home directory for preset user-agents.' }
            $resolvedRawTarget = Join-Path $homeDir (Join-Path '.agents' 'skills')
        }
        'codex' {
            if ([string]::IsNullOrWhiteSpace($homeDir)) { throw 'Unable to resolve user home directory for preset codex.' }
            $resolvedRawTarget = Join-Path $homeDir (Join-Path '.codex' 'skills')
        }
        'dsh' {
            if ([string]::IsNullOrWhiteSpace($homeDir)) { throw 'Unable to resolve user home directory for preset dsh.' }
            $resolvedRawTarget = Join-Path $homeDir (Join-Path '.dsh' 'skills')
        }
        default {
            throw "Invalid -Preset '$Preset'. Expected one of: project-agents, user-agents, codex, dsh."
        }
    }
}

$targetFull = Get-ResolvedFullPath -RawPath $resolvedRawTarget
if (Test-ContainsSystemSegment -FullPath $targetFull) {
    throw "Refusing target path referencing '.system': $targetFull"
}
Assert-NoReparseAncestors -FullPath $targetFull
if (Test-Path -LiteralPath $targetFull) {
    $targetItem = Get-Item -LiteralPath $targetFull -Force
    if ($targetItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing reparse point or symlink target root: $targetFull"
    }
    if (-not $targetItem.PSIsContainer) {
        throw "Target path exists as a file, not a directory: $targetFull"
    }
}

if ([string]::IsNullOrWhiteSpace($PackRoot)) {
    $PackRoot = $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($PackRoot)) {
    $PackRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($PackRoot)) {
    throw 'Unable to determine PackRoot; pass -PackRoot explicitly.'
}

$packFull = Get-ResolvedFullPath -RawPath $PackRoot
Assert-NoReparseAncestors -FullPath $packFull
$skillsRoot = Join-Path $packFull 'skills'
if (-not (Test-Path -LiteralPath $skillsRoot -PathType Container)) {
    throw "Pack skills directory not found: $skillsRoot"
}

$plan = New-Object System.Collections.Generic.List[object]
$installCount = 0
$updateCount = 0
$unchangedCount = 0

foreach ($skillName in $CanonicalSkills) {
    $srcDir = Join-Path $skillsRoot $skillName
    $srcSkillMd = Join-Path $srcDir 'SKILL.md'
    if (-not (Test-Path -LiteralPath $srcSkillMd -PathType Leaf)) {
        throw "Missing canonical skill file: $srcSkillMd"
    }
    Assert-DirectoryTreeSafe -DirPath $srcDir
    $srcManifest = Get-DirectoryManifest -DirPath $srcDir

    $dstDir = Join-Path $targetFull $skillName
    Assert-DirectoryTreeSafe -DirPath $dstDir

    $action = 'install'
    if (Test-Path -LiteralPath $dstDir) {
        $dstManifest = Get-DirectoryManifest -DirPath $dstDir
        if ($srcManifest -ceq $dstManifest) {
            $action = 'unchanged'
            $unchangedCount++
        }
        else {
            $action = 'update'
            $updateCount++
        }
    }
    else {
        $installCount++
    }

    $null = $plan.Add((New-Object PSObject -Property @{
        Name        = $skillName
        Action      = $action
        SourceDir   = $srcDir
        TargetDir   = $dstDir
        SrcManifest = $srcManifest
    }))
}

$modeLabel = 'DryRun'
if ($Apply) { $modeLabel = 'Apply' }
Write-Host ("Mode: {0} | Target: {1}" -f $modeLabel, $targetFull)
foreach ($item in $plan) {
    Write-Host ("  {0,-9} {1}" -f $item.Action, $item.Name)
}

if (-not $Apply) {
    Write-Host ("Summary (DryRun): install={0} update={1} unchanged={2}" -f $installCount, $updateCount, $unchangedCount)
    Write-Host 'DryRun complete: no changes written. Re-run with -Apply to install or update.'
    return
}

if (-not (Test-Path -LiteralPath $targetFull)) {
    New-Item -ItemType Directory -Path $targetFull -Force | Out-Null
}

foreach ($item in $plan) {
    if ($item.Action -eq 'unchanged') { continue }

    $token = [guid]::NewGuid().ToString('N')
    $stageDir = Join-Path $targetFull ('.tmp-' + $item.Name + '-' + $token)
    $backupDir = Join-Path $targetFull ('.bak-' + $item.Name + '-' + $token)
    $movedBackup = $false
    try {
        Copy-Item -LiteralPath $item.SourceDir -Destination $stageDir -Recurse -Force
        $stageManifest = Get-DirectoryManifest -DirPath $stageDir
        if ($stageManifest -cne $item.SrcManifest) {
            throw "Staging verification failed for skill '$($item.Name)'."
        }
        if (Test-Path -LiteralPath $item.TargetDir) {
            Move-Item -LiteralPath $item.TargetDir -Destination $backupDir
            $movedBackup = $true
        }
        Move-Item -LiteralPath $stageDir -Destination $item.TargetDir
        if ($movedBackup -and (Test-Path -LiteralPath $backupDir)) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force
            $movedBackup = $false
        }
    }
    catch {
        if ($movedBackup -and (Test-Path -LiteralPath $backupDir) -and (-not (Test-Path -LiteralPath $item.TargetDir))) {
            Move-Item -LiteralPath $backupDir -Destination $item.TargetDir -ErrorAction SilentlyContinue
        }
        throw
    }
    finally {
        if (Test-Path -LiteralPath $stageDir) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ("Summary (Apply): install={0} update={1} unchanged={2}" -f $installCount, $updateCount, $unchangedCount)
