# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$DefenderExclusion,
    [string]$ExclusionRoot = '',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$WorkerArgs
)

$ErrorActionPreference = 'Stop'

function Get-OcDefenderPaths {
    (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
}

function Restore-OcDefenderPaths([string]$PendingFile) {
    if (-not (Test-Path -LiteralPath $PendingFile)) { return }
    $added = @(Get-Content -LiteralPath $PendingFile | Where-Object { $_ })
    foreach ($entry in $added) {
        if ($entry -notmatch '^[A-Za-z]:\\hobl_oc\\[^\\]+$') {
            throw " ERROR - Unexpected path in ${PendingFile}: $entry"
        }
    }
    $current = @(Get-OcDefenderPaths)
    $remove = @($added | Where-Object { $_ -in $current })
    if ($remove.Count) { Remove-MpPreference -ExclusionPath $remove -ErrorAction Stop }
    $remaining = @(Get-OcDefenderPaths)
    if ($added | Where-Object { $_ -in $remaining }) {
        throw " ERROR - Could not remove temporary OrchardCore Defender exclusions. Check $PendingFile."
    }
    Remove-Item -LiteralPath $PendingFile
    Write-Host "-- Verified removal of temporary OrchardCore Defender exclusions: $($added -join '; ')"
}

function Add-OcDefenderPaths([string]$PendingFile, [string]$TargetRoot) {
    $status = Get-MpComputerStatus -ErrorAction Stop
    if (-not $status.RealTimeProtectionEnabled) { throw ' ERROR - Defender real-time protection is not active.' }
    $norm = [IO.Path]::GetFullPath($TargetRoot).TrimEnd('\')
    if ($norm -notmatch '^[A-Za-z]:\\hobl_oc\\[^\\]+$' -or -not (Test-Path -LiteralPath $norm -PathType Container) -or (Get-Item -LiteralPath $norm).LinkType) {
        throw " ERROR - Missing or invalid OrchardCore exclusion root: $norm"
    }
    $existing = @(Get-OcDefenderPaths)
    $added = @($norm | Where-Object { $_ -notin $existing })
    if ($added.Count) {
        Set-Content -LiteralPath $PendingFile -Value $added
        Add-MpPreference -ExclusionPath $added -ErrorAction Stop
    }
    $effective = @(Get-OcDefenderPaths)
    if ($norm -notin $effective) {
        throw ' ERROR - Requested OrchardCore Defender path exclusion was not applied.'
    }
    Write-Host "-- OrchardCore Defender exclusion in effect: $norm"
}

$scriptDrive = Split-Path -Qualifier $PSScriptRoot
$pendingDefender = Join-Path $scriptDrive 'hobl_bin\orchardcore_paths.pending'
Restore-OcDefenderPaths -PendingFile $pendingDefender

$python = (pyenv which python | Select-Object -Last 1)
if ($LASTEXITCODE -or !$python -or !(Test-Path -LiteralPath $python.Trim() -PathType Leaf)) {
    throw ' ERROR - A working pyenv Python is required. No toolchain was installed or changed.'
}
$python = $python.Trim()
Write-Host "OrchardCore Python: $python"
$exitCode = 1
try {
    if ($DefenderExclusion) {
        Add-OcDefenderPaths -PendingFile $pendingDefender -TargetRoot $ExclusionRoot
    }
    & $python -I -B "$PSScriptRoot\orchardcore_worker.py" @WorkerArgs
    $exitCode = $LASTEXITCODE
} finally {
    if ($DefenderExclusion) {
        Restore-OcDefenderPaths -PendingFile $pendingDefender
    }
}
exit $exitCode
