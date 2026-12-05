#requires -Version 7.0
<#
.SYNOPSIS
    Shared deployment-history receipt helpers. Dot-source only.

.DESCRIPTION
    Writes, updates, and reads machine-private deployment receipts under
    <StateRoot>/history. Receipts are additive audit records; they never authorize
    a deploy, prune, or restore. Backup locations are stored relative to the state
    root so receipt JSON remains free of absolute machine paths.

    Callers must dot-source scripts/repo-common.ps1 first; Assert-PlainPathNoReparse
    and the live-root helpers are owned there.
#>
Set-StrictMode -Version Latest

function Test-DeployHistoryId {
    param([string] $Id)
    return $Id -is [string] -and $Id -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}\z'
}

function New-DeployHistoryId {
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    return "$stamp-$suffix"
}

function Get-DeployHistoryTimestamp {
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Get-DeployRepoHead {
    param([Parameter(Mandatory)] [string] $RepoRoot)
    $savedExitCode = if (Test-Path variable:LASTEXITCODE) { $LASTEXITCODE } else { $null }
    try {
        $head = & git -C $RepoRoot rev-parse HEAD 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        $text = ([string] $head).Trim()
        if ($text -match '^[0-9a-f]{40}\z') { return $text }
        return $null
    }
    catch {
        return $null
    }
    finally {
        if ($null -ne $savedExitCode) { $global:LASTEXITCODE = $savedExitCode }
    }
}

function ConvertTo-DeployHistorySafeText {
    param(
        [string] $Text,
        [string] $RepoRoot,
        [string] $HomeRoot,
        [string] $StateRoot
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $out = $Text
    $replacements = @(
        @{ Value = $StateRoot; Label = '<state>' },
        @{ Value = $RepoRoot; Label = '<repo>' },
        @{ Value = $HomeRoot; Label = '~' }
    )
    foreach ($item in $replacements) {
        $value = [string] $item.Value
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        foreach ($variant in @($value, $value.Replace('\', '/'), $value.Replace('/', '\'))) {
            if ([string]::IsNullOrWhiteSpace($variant)) { continue }
            $out = [regex]::Replace(
                $out,
                [regex]::Escape($variant),
                [string] $item.Label,
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
            )
        }
    }
    if ($out.Length -gt 2000) { $out = $out.Substring(0, 2000) + '...' }
    return $out
}

function Get-DeployHistoryDirectory {
    param([Parameter(Mandatory)] [string] $StateRoot)
    return (Join-Path $StateRoot 'history')
}

function Assert-DeployHistoryRoot {
    param([Parameter(Mandatory)] [string] $StateRoot)
    if ([string]::IsNullOrWhiteSpace($StateRoot)) { throw 'StateRoot is required for deployment history.' }
    if (Test-Path -LiteralPath $StateRoot -PathType Leaf) { throw 'state-root-not-directory' }
    Assert-PlainPathNoReparse -Path $StateRoot -AllowMissing
    $historyRoot = Get-DeployHistoryDirectory $StateRoot
    if (Test-Path -LiteralPath $historyRoot -PathType Leaf) { throw 'history-path-is-file' }
    Assert-PlainPathNoReparse -Path $historyRoot -AllowMissing
    return $historyRoot
}

function Write-DeployHistoryRecord {
    param(
        [Parameter(Mandatory)] [string] $StateRoot,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Record
    )
    $id = [string] $Record['ReceiptId']
    if (-not (Test-DeployHistoryId $id)) { throw 'invalid deployment history receipt id' }
    $historyRoot = Assert-DeployHistoryRoot $StateRoot
    [IO.Directory]::CreateDirectory($historyRoot) | Out-Null
    $path = Join-Path $historyRoot ($id + '.json')
    Assert-PlainPathNoReparse -Path $path -AllowMissing
    $temp = Join-Path $historyRoot ('.' + $id + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    Assert-PlainPathNoReparse -Path $temp -AllowMissing
    $json = ConvertTo-Json -InputObject $Record -Depth 12
    try {
        [IO.File]::WriteAllText($temp, $json + "`n", [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) {
            [IO.File]::Replace($temp, $path, [NullString]::Value)
        }
        else {
            [IO.File]::Move($temp, $path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
    return $path
}

function Update-DeployHistoryRecord {
    param(
        [Parameter(Mandatory)] [string] $StateRoot,
        [Parameter(Mandatory)] [string] $ReceiptId,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Patch
    )
    if (-not (Test-DeployHistoryId $ReceiptId)) { throw 'invalid deployment history receipt id' }
    $historyRoot = Assert-DeployHistoryRoot $StateRoot
    $path = Join-Path $historyRoot ($ReceiptId + '.json')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'deployment history receipt not found' }
    Assert-PlainPathNoReparse -Path $path -AllowMissing
    $raw = [IO.File]::ReadAllText($path)
    $record = ConvertFrom-Json -InputObject $raw -AsHashtable -ErrorAction Stop
    if ($record -isnot [System.Collections.IDictionary] -or $record['SchemaVersion'] -ne 1 -or ([string] $record['ReceiptId']) -cne $ReceiptId) {
        throw 'deployment history receipt is invalid'
    }
    foreach ($key in $Patch.Keys) { $record[$key] = $Patch[$key] }
    return Write-DeployHistoryRecord -StateRoot $StateRoot -Record $record
}

function Test-DeployHistoryRecord {
    param(
        [Parameter(Mandatory)] [string] $StateRoot,
        [Parameter(Mandatory)] [string] $ReceiptId
    )
    if (-not (Test-DeployHistoryId $ReceiptId)) { return $false }
    $path = Join-Path (Get-DeployHistoryDirectory $StateRoot) ($ReceiptId + '.json')
    return Test-Path -LiteralPath $path -PathType Leaf
}

function Get-DeployHistoryRecords {
    param(
        [Parameter(Mandatory)] [string] $StateRoot,
        [int] $Limit = 20,
        [string] $ReceiptId
    )
    if ($Limit -lt 1 -or $Limit -gt 100) { throw 'history limit must be between 1 and 100' }
    $historyRoot = Get-DeployHistoryDirectory $StateRoot
    $result = [ordered]@{
        Available    = $true
        Reason       = $null
        InvalidCount = 0
        Receipts     = @()
    }
    if (Test-Path -LiteralPath $StateRoot -PathType Leaf) {
        $result.Available = $false
        $result.Reason = 'state-root-not-directory'
        return [pscustomobject] $result
    }
    try {
        Assert-PlainPathNoReparse -Path $StateRoot -AllowMissing
        Assert-PlainPathNoReparse -Path $historyRoot -AllowMissing
    }
    catch {
        $result.Available = $false
        $result.Reason = 'history-unavailable'
        return [pscustomobject] $result
    }
    if (Test-Path -LiteralPath $historyRoot -PathType Leaf) {
        $result.Available = $false
        $result.Reason = 'history-path-is-file'
        return [pscustomobject] $result
    }
    if (-not (Test-Path -LiteralPath $historyRoot -PathType Container)) {
        return [pscustomobject] $result
    }

    $files = @(Get-ChildItem -LiteralPath $historyRoot -File -Filter '*.json' -ErrorAction Stop | Sort-Object Name -Descending)
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { $result.InvalidCount++; continue }
        if ($file.Length -gt 262144) { $result.InvalidCount++; continue }
        if ($file.BaseName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,95}\z') { $result.InvalidCount++; continue }
        if (-not [string]::IsNullOrWhiteSpace($ReceiptId) -and $file.BaseName -cne $ReceiptId) { continue }
        try {
            $raw = [IO.File]::ReadAllText($file.FullName)
            $record = ConvertFrom-Json -InputObject $raw -AsHashtable -ErrorAction Stop
        }
        catch {
            $result.InvalidCount++
            continue
        }
        if ($record -isnot [System.Collections.IDictionary] -or
            $record['SchemaVersion'] -ne 1 -or
            ([string] $record['ReceiptId']) -cne $file.BaseName -or
            ([string] $record['Mode']) -notin @('skills', 'combined') -or
            ([string] $record['Status']) -notin @('running', 'success', 'partial', 'failed') -or
            [string]::IsNullOrWhiteSpace([string] $record['StartedAt'])) {
            $result.InvalidCount++
            continue
        }
        $records.Add($record)
    }

    $ordered = @($records | Sort-Object -Property @(
        @{ Expression = { [string] $_['StartedAt'] }; Descending = $true },
        @{ Expression = { [string] $_['ReceiptId'] }; Descending = $true }
    ))
    $result.Receipts = @($ordered | Select-Object -First $Limit)
    return [pscustomobject] $result
}
