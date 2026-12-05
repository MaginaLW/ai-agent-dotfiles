#requires -Version 5.1
<#
.SYNOPSIS
    Packages the deepseek-flash-1017 skill pack into a cross-platform offline .zip archive.
.DESCRIPTION
    Includes only the 6 canonical ds-flash-* skills and pack root files under deepseek-flash-1017/.
    Supports PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
    [string] $OutputPath,
    [string] $PackRoot,
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$CanonicalSkills = @(
    'ds-flash-guardrails',
    'ds-flash-impact-check',
    'ds-flash-code-review',
    'ds-flash-scoped-checks',
    'ds-flash-simplify',
    'ds-flash-trim-cot'
)

$RootIncludeFiles = @(
    'README.md',
    'AGENTS-SNIPPET.md',
    'EVALS.md',
    'install.ps1',
    'install.sh',
    'package-offline.ps1'
)

$ExcludedNames = @(
    '.git',
    'tmp',
    '__pycache__',
    '.DS_Store',
    'Thumbs.db'
)

function Get-ResolvedFullPath {
    param([Parameter(Mandatory)] [string] $RawPath)
    $provider = $null
    $drive = $null
    $unresolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RawPath, [ref]$provider, [ref]$drive)
    return [System.IO.Path]::GetFullPath($unresolved)
}

function Get-RelativeForwardPath {
    param(
        [Parameter(Mandatory)] [string] $BaseDir,
        [Parameter(Mandatory)] [string] $FullPath
    )
    $prefix = [System.IO.Path]::GetFullPath($BaseDir)
    $sep = [string][System.IO.Path]::DirectorySeparatorChar
    $altSep = [string][System.IO.Path]::AltDirectorySeparatorChar
    if ((-not $prefix.EndsWith($sep)) -and (-not $prefix.EndsWith($altSep))) {
        $prefix = $prefix + $sep
    }
    $full = [System.IO.Path]::GetFullPath($FullPath)
    return $full.Substring($prefix.Length).Replace('\', '/')
}

function Test-IsExcludedRelativePath {
    param([Parameter(Mandatory)] [string] $RelativePath)
    $segments = $RelativePath -split '/'
    foreach ($segment in $segments) {
        foreach ($excluded in $ExcludedNames) {
            if ($segment -ieq $excluded) {
                return $true
            }
        }
    }
    if ([System.IO.Path]::GetExtension($RelativePath) -ieq '.zip') {
        return $true
    }
    return $false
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
if (-not (Test-Path -LiteralPath $packFull -PathType Container)) {
    throw "PackRoot directory not found: $packFull"
}
$packItem = Get-Item -LiteralPath $packFull -Force
if ($packItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
    throw "Refusing reparse point or symlink PackRoot: $packFull"
}

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $packParent = Split-Path -Parent $packFull
    $parentLeaf = Split-Path -Leaf $packParent
    $insideRepo = $false
    if ($parentLeaf -ieq 'packs') {
        $repoCandidate = Split-Path -Parent $packParent
        if (-not [string]::IsNullOrWhiteSpace($repoCandidate)) {
            $hasGit = Test-Path -LiteralPath (Join-Path $repoCandidate '.git')
            $hasScripts = Test-Path -LiteralPath (Join-Path $repoCandidate 'scripts')
            if ($hasGit -or $hasScripts) {
                $insideRepo = $true
                $OutputPath = Join-Path (Join-Path $repoCandidate 'tmp') 'deepseek-flash-1017-offline.zip'
            }
        }
    }
    if (-not $insideRepo) {
        $OutputPath = Join-Path $packParent 'deepseek-flash-1017-offline.zip'
    }
}

$outFull = Get-ResolvedFullPath -RawPath $OutputPath
if (Test-Path -LiteralPath $outFull) {
    if (-not $Force) {
        throw "Output zip already exists (pass -Force to overwrite): $outFull"
    }
    $outItem = Get-Item -LiteralPath $outFull -Force
    if ($outItem.PSIsContainer -or ($outItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to overwrite non-file or reparse-point OutputPath: $outFull"
    }
}

$filesToArchive = New-Object System.Collections.Generic.List[object]

foreach ($fileName in $RootIncludeFiles) {
    $fullFile = Join-Path $packFull $fileName
    if (-not (Test-Path -LiteralPath $fullFile -PathType Leaf)) {
        throw "Missing required pack file: $fullFile"
    }
    $item = Get-Item -LiteralPath $fullFile -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing reparse point or symlink file: $fullFile"
    }
    $null = $filesToArchive.Add((New-Object PSObject -Property @{
        SourcePath = $fullFile
        EntryName  = 'deepseek-flash-1017/' + $fileName
    }))
}

$skillsRoot = Join-Path $packFull 'skills'
if (-not (Test-Path -LiteralPath $skillsRoot -PathType Container)) {
    throw "Missing pack skills directory: $skillsRoot"
}

foreach ($skillName in $CanonicalSkills) {
    $skillDir = Join-Path $skillsRoot $skillName
    $skillMd = Join-Path $skillDir 'SKILL.md'
    if (-not (Test-Path -LiteralPath $skillMd -PathType Leaf)) {
        throw "Missing canonical skill file: $skillMd"
    }
    $skillDirItem = Get-Item -LiteralPath $skillDir -Force
    if ($skillDirItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing reparse point or symlink skill directory: $skillDir"
    }

    $entries = @(Get-ChildItem -LiteralPath $skillDir -Recurse -Force | Sort-Object FullName)
    foreach ($entry in $entries) {
        if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw "Refusing reparse point or symlink inside skill directory: $($entry.FullName)"
        }
        if ($entry.PSIsContainer) { continue }
        $rel = Get-RelativeForwardPath -BaseDir $skillDir -FullPath $entry.FullName
        if (Test-IsExcludedRelativePath -RelativePath $rel) { continue }
        $entryName = 'deepseek-flash-1017/skills/' + $skillName + '/' + $rel
        $null = $filesToArchive.Add((New-Object PSObject -Property @{
            SourcePath = $entry.FullName
            EntryName  = $entryName
        }))
    }
}

$outParent = Split-Path -Parent $outFull
if (-not (Test-Path -LiteralPath $outParent)) {
    New-Item -ItemType Directory -Path $outParent -Force | Out-Null
}

$tempZip = Join-Path $outParent ('.tmp-deepseek-flash-1017-' + [guid]::NewGuid().ToString('N') + '.zip')
$archive = $null
try {
    $archive = [System.IO.Compression.ZipFile]::Open($tempZip, [System.IO.Compression.ZipArchiveMode]::Create)
    foreach ($fileSpec in $filesToArchive) {
        $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $archive,
            $fileSpec.SourcePath,
            $fileSpec.EntryName,
            [System.IO.Compression.CompressionLevel]::Optimal
        )
    }
    $archive.Dispose()
    $archive = $null

    if (Test-Path -LiteralPath $outFull) {
        Remove-Item -LiteralPath $outFull -Force
    }
    Move-Item -LiteralPath $tempZip -Destination $outFull
}
finally {
    if ($null -ne $archive) {
        $archive.Dispose()
    }
    if (Test-Path -LiteralPath $tempZip) {
        Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("Packaged {0} files into {1}" -f $filesToArchive.Count, $outFull)
