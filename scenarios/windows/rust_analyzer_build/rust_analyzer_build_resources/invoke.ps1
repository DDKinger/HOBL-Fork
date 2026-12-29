# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root.
#Requires -Version 7.2
param(
    [Parameter(Mandatory)][ValidateSet('prep', 'run', 'teardown', 'kill')][string]$Phase,
    [Parameter(Mandatory)][ValidateSet('rust_analyzer_build')][string]$Workload,
    [Parameter(Mandatory)][string]$Scenario,
    [string]$WorkRoot = '',
    [string]$DataDir = '',
    [string]$PythonExe = '',
    [string]$Toolchain = '1.100.0',
    [string]$Repository = '',
    [int]$Jobs = 0,
    [int]$Sample = 1,
    [ValidateSet('wall', 'diagnostic')][string]$TimingMode = 'wall',
    [int]$Loops = 1,
    [switch]$DefenderExclusion,
    [ValidateSet('default', 'rust-lld')][string]$Linker = 'default'
)
$ErrorActionPreference = 'Stop'

function Get-RustDefenderPaths {
    (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
}

function Restore-RustDefenderPaths([string]$PendingFile, [string]$ScriptDrive, [string]$ScenarioName) {
    if (-not (Test-Path -LiteralPath $PendingFile)) { return }
    $added = @(Get-Content -LiteralPath $PendingFile | Where-Object { $_ })
    $tempNorm = if ($env:TEMP) { [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') } else { '' }
    $defaultWork = (Join-Path $ScriptDrive "hobl_bin\$ScenarioName-work").TrimEnd('\')
    $driveRegex = "^[A-Za-z]:\\hobl_workloads\\$([regex]::Escape($ScenarioName))-work$"
    foreach ($entry in $added) {
        if ($entry -ne $defaultWork -and $entry -notmatch $driveRegex -and (!$tempNorm -or $entry -ne $tempNorm)) {
            throw "Unexpected path in ${PendingFile}: $entry"
        }
    }
    $current = @(Get-RustDefenderPaths)
    $remove = @($added | Where-Object { $_ -in $current })
    if ($remove.Count) { Remove-MpPreference -ExclusionPath $remove -ErrorAction Stop }
    $remaining = @(Get-RustDefenderPaths)
    if ($added | Where-Object { $_ -in $remaining }) {
        throw "Could not remove temporary Rust Defender exclusions. Check $PendingFile."
    }
    Remove-Item -LiteralPath $PendingFile
    Write-Host "-- Verified removal of temporary Rust Defender exclusions: $($added -join '; ')"
}

function Add-RustDefenderPaths([string]$PendingFile, [string]$TargetWorkRoot) {
    $status = Get-MpComputerStatus -ErrorAction Stop
    if (-not $status.RealTimeProtectionEnabled) { throw 'Defender real-time protection is not active.' }
    $paths = @([IO.Path]::GetFullPath($TargetWorkRoot).TrimEnd('\'))
    if ($env:TEMP) { $paths += [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') }
    $paths = @($paths | Sort-Object -Unique)
    foreach ($dir in $paths) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container) -or (Get-Item -LiteralPath $dir).LinkType) {
            throw "Missing or redirected Rust Defender exclusion directory: $dir"
        }
    }
    $existing = @(Get-RustDefenderPaths)
    $added = @($paths | Where-Object { $_ -notin $existing })
    if ($added.Count) {
        Set-Content -LiteralPath $PendingFile -Value $added
        Add-MpPreference -ExclusionPath $added -ErrorAction Stop
    }
    $effective = @(Get-RustDefenderPaths)
    if ($paths | Where-Object { $_ -notin $effective }) {
        throw 'Requested Rust Defender path exclusions were not applied.'
    }
    Write-Host "-- Rust Defender exclusions in effect: $($paths -join '; ')"
}

try {
    if ($Scenario -cne 'rust_analyzer_build') {
        throw 'Invalid scenario name.'
    }
    $scriptDrive = Split-Path -Qualifier $PSScriptRoot
    $pendingDefender = Join-Path $scriptDrive 'hobl_bin\rust_analyzer_paths.pending'
    Restore-RustDefenderPaths -PendingFile $pendingDefender -ScriptDrive $scriptDrive -ScenarioName $Scenario
    if (-not $WorkRoot) { $WorkRoot = Join-Path $scriptDrive "hobl_bin\$Scenario-work" }
    if (-not $DataDir) { $DataDir = Join-Path $scriptDrive 'hobl_data' }
    $venv = Join-Path $PSScriptRoot ".venvs\$Scenario"
    $venvPython = Join-Path $venv 'Scripts\python.exe'
    if ($Phase -eq 'prep' -and -not (Test-Path -LiteralPath $venvPython)) {
        if (-not $PythonExe) {
            $executionPolicy = Get-ExecutionPolicy -Scope Process
            if ($executionPolicy -eq 'Restricted' -or $executionPolicy -eq 'Undefined') {
                Set-ExecutionPolicy -ExecutionPolicy Unrestricted -Scope Process -Force
            }
            if (-not (Get-Command pyenv -ErrorAction SilentlyContinue)) {
                throw 'Install HOBL pyenv first, or supply an explicit -PythonExe for standalone validation.'
            }
            $pythonVersion = if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') {
                '3.12.10-arm'
            } else { '3.12.10' }
            $versions = @(pyenv versions --bare) | ForEach-Object { $_.Trim() }
            if ($LASTEXITCODE -ne 0) { throw 'pyenv versions failed.' }
            if ($versions -notcontains $pythonVersion) {
                pyenv install $pythonVersion
                if ($LASTEXITCODE -ne 0) { throw 'pyenv install failed.' }
            }
            $env:PYENV_VERSION = $pythonVersion
            $PythonExe = (pyenv which python).Trim()
            if ($LASTEXITCODE -ne 0) { throw 'pyenv which python failed.' }
        }
        if (-not (Test-Path -LiteralPath $PythonExe -PathType Leaf)) {
            throw "Python executable not found: $PythonExe"
        }
        Write-Host "Python: $PythonExe"
        & $PythonExe -m venv --without-pip $venv
        if ($LASTEXITCODE -ne 0) { throw 'Creating the per-scenario Python environment failed.' }
    }
    if (-not (Test-Path -LiteralPath $venvPython)) { throw 'Scenario Python environment is missing; re-run prep.' }
    & $venvPython -c 'import json, subprocess, tomllib; import sys; assert sys.version_info >= (3, 11)'
    if ($LASTEXITCODE -ne 0) { throw 'Scenario Python environment is broken; re-run prep.' }
    $arguments = @(
        "$PSScriptRoot\build.py", $Phase, '--workload', $Workload, '--scenario', $Scenario,
        '--work-root', $WorkRoot, '--data-dir', $DataDir, '--toolchain', $Toolchain,
        '--jobs', "$Jobs", '--sample', "$Sample", '--linker', $Linker
        '--timing-mode', $TimingMode, '--loops', "$Loops"
    )
    if ($Repository) { $arguments += @('--repository', $Repository) }
    try {
        if ($Phase -eq 'run' -and $DefenderExclusion) {
            Add-RustDefenderPaths -PendingFile $pendingDefender -TargetWorkRoot $WorkRoot
        }
        & $venvPython @arguments
        if ($LASTEXITCODE -ne 0) { throw "Rust workload $Phase failed with exit code $LASTEXITCODE." }
    } finally {
        if ($Phase -eq 'run' -and $DefenderExclusion) {
            Restore-RustDefenderPaths -PendingFile $pendingDefender -ScriptDrive $scriptDrive -ScenarioName $Scenario
        }
    }
} catch {
    Write-Host " ERROR - $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
