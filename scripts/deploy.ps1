#requires -Version 7.0
<#
.SYNOPSIS
    Deploy one skills environment and the managed home config in one run.

.DESCRIPTION
    Runs scripts/deploy-skills.ps1 and then scripts/config-pull.ps1. Without -Apply
    both stages are dry runs. With -Apply, run both dry-run planners before any live
    writes, then perform each stage's reviewed writes. Preflight runs the skill
    build/scan; config reuses the preflight scan during Apply. The stages are not atomic:
    runtime failures can still leave completed skill changes in place.

    Config uses config-pull's Codex-only default.
    Use deploy-skills.ps1 or config-pull.ps1 directly when only one stage is intended.
#>
[CmdletBinding()]
param(
    [string] $Environment = 'work',
    [switch] $Apply,
    [string[]] $Retire = @(),
    [string] $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,
    [string] $HomeRoot = $env:USERPROFILE,
    [string] $StateRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ai-agent-dotfiles.deploy'),
    [string] $BackupRoot = (Join-Path $env:USERPROFILE '.ai-agent-dotfiles-backups'),
    [switch] $SkipBuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
. (Join-Path $PSScriptRoot 'repo-common.ps1')
. (Join-Path $PSScriptRoot 'deploy-history-common.ps1')
$pwshCommands = @(Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue)
if ($pwshCommands.Count -eq 0) { throw 'PowerShell 7 executable (pwsh) is not available on PATH.' }
$pwshPath = $pwshCommands[0].Source

function Invoke-DeployStage {
    param([string] $Name, [string] $ScriptName, [string[]] $Arguments)
    Write-Host "=== $Name ===" -ForegroundColor Cyan
    & $pwshPath -NoProfile -File (Join-Path $PSScriptRoot $ScriptName) @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Name failed with exit code $LASTEXITCODE" }
}

$skillArgs = @('-Environment', $Environment, '-RepoRoot', $RepoRoot, '-HomeRoot', $HomeRoot, '-StateRoot', $StateRoot)
if ($Retire.Count -gt 0) { $skillArgs += ('-Retire:' + ($Retire -join ',')) }
if ($SkipBuild) { $skillArgs += '-SkipBuild' }
$configArgs = @('-RepoRoot', $RepoRoot, '-HomeRoot', $HomeRoot, '-BackupRoot', $BackupRoot)
if ($Apply) {
    try {
        Invoke-DeployStage -Name 'skills preflight' -ScriptName 'deploy-skills.ps1' -Arguments $skillArgs
        Invoke-DeployStage -Name 'config preflight' -ScriptName 'config-pull.ps1' -Arguments $configArgs
    }
    catch { throw "Preflight failed; no live skills, config or deploy state written. $($_.Exception.Message)" }
    Write-Host 'Preflight passed. Runtime writes can still fail; the two stages are not atomic.' -ForegroundColor Cyan

    $combinedHistoryId = New-DeployHistoryId
    $configBackupLabel = $null
    if (-not [string]::IsNullOrWhiteSpace($BackupRoot)) {
        try {
            $configBackupRelative = [IO.Path]::GetRelativePath($HomeRoot, $BackupRoot)
            $configBackupLabel = if ($configBackupRelative.StartsWith('..')) { '<external>' } else { '~/' + $configBackupRelative.Replace('\', '/') }
        }
        catch {
            $configBackupLabel = '<external>'
        }
    }
    function Update-CombinedDeployReceipt {
        param([string] $Status, [string] $ConfigStatus, [string] $ErrorText)
        try {
            $safeError = ConvertTo-DeployHistorySafeText -Text $ErrorText -RepoRoot $RepoRoot -HomeRoot $HomeRoot -StateRoot $StateRoot
            $null = Update-DeployHistoryRecord -StateRoot $StateRoot -ReceiptId $combinedHistoryId -Patch ([ordered]@{
                Status     = $Status
                FinishedAt = Get-DeployHistoryTimestamp
                Config     = [ordered]@{
                    Status     = $ConfigStatus
                    BackupRoot = $configBackupLabel
                    Error      = $safeError
                }
                Error      = $safeError
            })
        }
        catch {
            $safeHistoryError = ConvertTo-DeployHistorySafeText -Text $_.Exception.Message -RepoRoot $RepoRoot -HomeRoot $HomeRoot -StateRoot $StateRoot
            Write-Warning "Deployment history receipt could not be updated: $safeHistoryError"
        }
    }
    try {
        $null = Write-DeployHistoryRecord -StateRoot $StateRoot -Record ([ordered]@{
            SchemaVersion       = 1
            ReceiptId           = $combinedHistoryId
            Mode                = 'combined'
            Status              = 'running'
            StartedAt           = Get-DeployHistoryTimestamp
            FinishedAt          = $null
            RepoHead            = Get-DeployRepoHead -RepoRoot $RepoRoot
            Environment         = [string] $Environment
            PreviousEnvironment = $null
            LiveRoot            = $null
            Skills              = [ordered]@{ Status = 'pending'; Summary = $null; Items = @(); BackupRelative = $null; Error = $null }
            Config              = [ordered]@{ Status = 'pending'; BackupRoot = $configBackupLabel; Error = $null }
            Error               = $null
        })
    }
    catch {
        $safeHistoryError = ConvertTo-DeployHistorySafeText -Text $_.Exception.Message -RepoRoot $RepoRoot -HomeRoot $HomeRoot -StateRoot $StateRoot
        Write-Warning "Deployment history receipt could not be written: $safeHistoryError"
    }

    $skillArgs += @('-HistoryId', $combinedHistoryId, '-HistoryMode', 'combined')
    $skillArgs += '-Apply'
    if (-not $SkipBuild) {
        $skillArgs += '-SkipBuild'
        $configArgs += '-SkipSecretScan'
    }
    $configArgs += '-Apply'
}
try {
    Invoke-DeployStage -Name 'skills' -ScriptName 'deploy-skills.ps1' -Arguments $skillArgs
}
catch {
    if ($Apply) {
        Update-CombinedDeployReceipt -Status 'failed' -ConfigStatus 'skipped' -ErrorText $_.Exception.Message
        throw "Skills Apply failed before the config stage. Check live skills, deployment state and backups before retrying. $($_.Exception.Message)"
    }
    throw "Skills preview failed before the config preview. No live skills, config or deploy state written. $($_.Exception.Message)"
}
try {
    Invoke-DeployStage -Name 'config' -ScriptName 'config-pull.ps1' -Arguments $configArgs
    if ($Apply) {
        Update-CombinedDeployReceipt -Status 'success' -ConfigStatus 'success' -ErrorText $null
    }
}
catch {
    if ($Apply) {
        Update-CombinedDeployReceipt -Status 'partial' -ConfigStatus 'failed' -ErrorText $_.Exception.Message
        throw "Skills stage completed; config stage failed. Check the config error and backups before retrying. $($_.Exception.Message)"
    }
    throw "Skills preview completed; config preview failed. No live skills, config or deploy state written. $($_.Exception.Message)"
}
