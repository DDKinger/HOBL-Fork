# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [string]$logFile = "",
    [string]$startTime = (Get-Date).ToString("o"),
    [ValidateSet('prepare', 'build', 'clean')][string]$AlignedAction,
    [ValidateRange(1, 64)][int]$Jobs = 8,
    [int]$Loop = 1,
    [switch]$ProfileBuild,
    [string]$WorkloadDrive = "",
    [switch]$DefenderExclusion
)

$scriptDrive = Split-Path -Qualifier $PSScriptRoot

if (-not (Test-Path "$scriptDrive\hobl_data")) {
    Write-Host " ERROR - Required directory not found: $scriptDrive\hobl_data" -ForegroundColor Red
    Exit 1
}
if (-not (Test-Path "$scriptDrive\hobl_bin")) {
    Write-Host " ERROR - Required directory not found: $scriptDrive\hobl_bin" -ForegroundColor Red
    Exit 1
}

if (-not $logFile) { $logFile = "$scriptDrive\hobl_data\nodejs_run.log" }

# Simple standalone Node.js build script

# Require PowerShell > 7
$required = [version]"7.0"
if (-not $PSVersionTable.PSVersion) {
    Write-Host "Cannot determine PowerShell version; aborting." -ForegroundColor Red
    Exit 1
}
if ([version]$PSVersionTable.PSVersion -le $required) {
    Write-Host "This script requires PowerShell greater than $required. Current: $($PSVersionTable.PSVersion)" -ForegroundColor Yellow
    Write-Host "Please install PowerShell 7 or later from https://aka.ms/powershell" -ForegroundColor Yellow
    Exit 1
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# 9F0F6E2E-8D06-4D2F-B8F5-6F1F2D5A1C01 is a custom provider we use to emit phase markers from the scenario script (optional, may not be present)
if (-not ('HoblRunPhaseProvider' -as [type])) {
    Add-Type -TypeDefinition @"
using System.Diagnostics.Tracing;

[EventSource(Name = "HOBL-Scenario-Phases", Guid = "9f0f6e2e-8d06-4d2f-b8f5-6f1f2d5a1c01")]
public sealed class HoblRunPhaseProvider : EventSource
{
    public static readonly HoblRunPhaseProvider Log = new HoblRunPhaseProvider();

    [Event(1, Level = EventLevel.Informational)]
    public void Phase(string marker, string scenario)
    {
        WriteEvent(1, marker, scenario);
    }
}
"@
}

function Write-RunPhaseMarker {
    param([string]$Marker)

    try {
        [HoblRunPhaseProvider]::Log.Phase($Marker, "nodejs")
    } catch {
    }
}

# Determine processor architecture and set appropriate Python version
$osInfo = Get-CimInstance Win32_OperatingSystem
$arch = $osInfo.OSArchitecture
$processorArch = $env:PROCESSOR_ARCHITECTURE

if ($arch -eq "64-bit" -and $processorArch -eq "AMD64") {
    $pythonVersion = "3.12.10"
    $arch_version = "x64"
    $vsProduct = "BuildTools"
    $vsArchParam = "x64"
    $vsHostArchParam = "x64"
} elseif ($arch -match "ARM" -or $processorArch -match "ARM") {
    $pythonVersion = "3.12.10-arm"
    $arch_version = "arm64"
    $vsProduct = "Community"
    $vsArchParam = "arm64"
    $vsHostArchParam = "arm64"
} else {
    Write-Host " ERROR - Unsupported architecture: $arch (Processor: $processorArch)" -ForegroundColor Red
    Exit 1
}
Write-RunPhaseMarker "phase.run_prep.start"

function log {
    [CmdletBinding()] Param([Parameter(ValueFromPipeline)] $msg)
    process {
        if ($msg -Match " ERROR - ") {
            Write-Host $msg -ForegroundColor Red
        } else {
            Write-Host $msg
        }
        Add-Content -Path $logFile -encoding utf8 "$msg"
    }
}

# Store original environment for restoration
$originalPath = $env:PATH
$originalPython = $env:PYTHON
$originalPythonHome = $env:PYTHONHOME

# --- Discover Visual Studio via vswhere and initialize developer environment ---
function getVSVersion {
    param([string]$product)

    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) {
        $vswhere = "${env:ProgramFiles}\Microsoft Visual Studio\Installer\vswhere.exe"
        if (-not (Test-Path $vswhere)) {
            return $null
        }
    }

    try {
        $productFilter = if ($product -eq "BuildTools") { "Microsoft.VisualStudio.Product.BuildTools" } else { "Microsoft.VisualStudio.Product.Community" }
        $filters = @()
        if ($AlignedAction) {
            $filters = @('-version', '[17.6,18.0)', '-requires', 'Microsoft.VisualStudio.Component.VC.Llvm.ClangToolset')
        }
        $instances = & $vswhere -products $productFilter @filters -format json | ConvertFrom-Json

        if ($instances) {
            $instance = $instances | Select-Object -First 1
            return @{
                Version = $instance.installationVersion
                Path = $instance.installationPath
            }
        }
    } catch {
        return $null
    }

    return $null
}

"-- Initializing Visual Studio Developer Command environment" | log
$Env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

# Verify required commands are findable on PATH after refresh.
# Fail fast with a clear diagnostic instead of a chain of "term not recognized" errors.
# pyenv check is done before we prepend pyenv paths below; pyenv must be installed by prep.
foreach ($cmd in @('pyenv')) {
    $resolved = Get-Command $cmd -ErrorAction SilentlyContinue
    if (-not $resolved) {
        " ERROR - Required command '$cmd' not found on PATH after refresh." | log
        " ERROR - Prep may not have completed, or the RPC service has a stale PATH." | log
        " ERROR - PATH: $env:Path" | log
        Exit 1
    }
    "Found ${cmd}: $($resolved.Source)" | log
}

$vsInfo = getVSVersion -product $vsProduct
if (-not $vsInfo -or -not $vsInfo.Path) {
    " ERROR - Visual Studio $vsProduct installation not found via vswhere" | log
    Exit 1
}
"Found Visual Studio at: $($vsInfo.Path)" | log

$vsDevCmd = Join-Path $vsInfo.Path "Common7\Tools\VsDevCmd.bat"
if (-not (Test-Path $vsDevCmd)) {
    " ERROR - VsDevCmd.bat not found at: $vsDevCmd" | log
    Exit 1
}
"Using VsDevCmd.bat: $vsDevCmd" | log

$vsDevCmdArgs = "-arch=$vsArchParam -host_arch=$vsHostArchParam -no_logo"
"Sourcing VsDevCmd.bat with args: $vsDevCmdArgs" | log
cmd /c "`"$vsDevCmd`" $vsDevCmdArgs && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') {
        [System.Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
    }
}
if ($AlignedAction -and $LASTEXITCODE -ne 0) {
    " ERROR - VsDevCmd failed with exit code $LASTEXITCODE" | log
    exit 1
}
"Visual Studio Developer Command environment initialized" | log

# Setup pyenv environment
$pyenvRoot = "$env:USERPROFILE\.pyenv"
$env:PATH = "$pyenvRoot\pyenv-win\bin;$pyenvRoot\pyenv-win\shims;$env:PATH"

if ($AlignedAction) {
    $ErrorActionPreference = 'Stop'
    $pendingDefender = "$scriptDrive\hobl_bin\nodejs_paths.pending"
    function Get-NodeDefenderPaths {
        (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    }
    function Restore-NodeDefenderPaths {
        if (-not (Test-Path -LiteralPath $pendingDefender)) { return }
        $added = @(Get-Content -LiteralPath $pendingDefender | Where-Object { $_ })
        $tempNorm = if ($env:TEMP) { [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') } else { '' }
        foreach ($entry in $added) {
            if ($entry -notmatch '^[A-Za-z]:\\(hobl_bin|hobl_workloads\\nodejs)\\node25-aligned-[0-9a-f]{10}$' -and (!$tempNorm -or $entry -ne $tempNorm)) {
                throw " ERROR - Unexpected path in ${pendingDefender}: $entry"
            }
        }
        $current = @(Get-NodeDefenderPaths)
        $remove = @($added | Where-Object { $_ -in $current })
        if ($remove.Count) { Remove-MpPreference -ExclusionPath $remove -ErrorAction Stop }
        $remaining = @(Get-NodeDefenderPaths)
        if ($added | Where-Object { $_ -in $remaining }) {
            throw " ERROR - Could not remove temporary Node.js Defender exclusions. Check $pendingDefender."
        }
        Remove-Item -LiteralPath $pendingDefender
        Write-Host "-- Verified removal of temporary Node.js Defender exclusions: $($added -join '; ')"
    }
    function Add-NodeDefenderPaths([string]$TargetRoot) {
        $status = Get-MpComputerStatus -ErrorAction Stop
        if (-not $status.RealTimeProtectionEnabled) { throw ' ERROR - Defender real-time protection is not active.' }
        $paths = @([IO.Path]::GetFullPath($TargetRoot).TrimEnd('\'))
        if ($env:TEMP) { $paths += [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') }
        $paths = @($paths | Sort-Object -Unique)
        foreach ($dir in $paths) {
            if (-not (Test-Path -LiteralPath $dir -PathType Container) -or (Get-Item -LiteralPath $dir).LinkType) {
                throw " ERROR - Missing or redirected Node.js Defender exclusion directory: $dir"
            }
        }
        $existing = @(Get-NodeDefenderPaths)
        $added = @($paths | Where-Object { $_ -notin $existing })
        if ($added.Count) {
            Set-Content -LiteralPath $pendingDefender -Value $added
            Add-MpPreference -ExclusionPath $added -ErrorAction Stop
        }
        $effective = @(Get-NodeDefenderPaths)
        if ($paths | Where-Object { $_ -notin $effective }) {
            throw ' ERROR - Requested Node.js Defender path exclusions were not applied.'
        }
        Write-Host "-- Node.js Defender exclusions in effect: $($paths -join '; ')"
    }

    Restore-NodeDefenderPaths
    $env:PYENV_VERSION = $pythonVersion
    $pythonPath = (pyenv which python).Trim()
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $pythonPath -PathType Leaf)) {
        throw " ERROR - Missing pyenv Python $pythonVersion"
    }
    $env:PYTHON = $pythonPath
    $env:PATH = "$(Split-Path $pythonPath -Parent);$env:PATH"
    $nodeRoot = if ($WorkloadDrive) { "$WorkloadDrive\hobl_workloads\nodejs\node25-aligned-0b3a10d4c8" } else { "$scriptDrive\hobl_bin\node25-aligned-0b3a10d4c8" }
    "Aligned Node.js: Python $pythonPath, VS $($vsInfo.Version), target $arch_version, root $nodeRoot, DE=$DefenderExclusion" | log
    $buildArgs = @($AlignedAction, '--jobs', $Jobs, '--loop', $Loop)
    if ($WorkloadDrive) { $buildArgs += @('--root', $nodeRoot) }
    if ($ProfileBuild) { $buildArgs += '--profile' }
    $exitCode = 1
    try {
        if ($AlignedAction -eq 'build' -and $DefenderExclusion) {
            Add-NodeDefenderPaths -TargetRoot $nodeRoot
        }
        & $pythonPath "$PSScriptRoot\nodejs_build.py" @buildArgs
        $exitCode = $LASTEXITCODE
    } finally {
        if ($AlignedAction -eq 'build' -and $DefenderExclusion) {
            Restore-NodeDefenderPaths
        }
    }
    exit $exitCode
}

# Navigate to nodejs build directory
cd "$scriptDrive\hobl_bin\nodejs\node-25.0.0"

# Set global Python version and get paths
pyenv global $pythonVersion

Write-Host "Current Python version:"
pyenv version

$pythonPath = & pyenv which python
$pythonDir = Split-Path $pythonPath -Parent

# Keep WindowsApps in PATH, but de-duplicate the explicit Python directory before prepending
$cleanPath = ($env:PATH -split ';' | Where-Object { $_ -and ($_ -ne $pythonDir) }) -join ';'
$env:PATH = "$pythonDir;$cleanPath"

# Set environment variables for vcbuild.bat
$env:PYTHON = $pythonPath
$env:PYTHONHOME = $pythonDir
"Finished settings environment variables" | log
"Cleaning exisiting nodejs build" | log

# Clean and build Node.js
.\vcbuild.bat clean $arch_version openssl-no-asm

# Remove build directories to ensure clean state
$dirs_to_remove = @("out", "Release", "Debug")
foreach ($dir in $dirs_to_remove) {
    if (Test-Path $dir) {
        Remove-Item -Recurse -Force $dir
        Write-Host "Removed directory: $dir"
    }
}

"Starting build of Node.js" | log
Write-RunPhaseMarker "phase.run_prep.end"
Write-RunPhaseMarker "phase.run_build.start"

$buildTimeLog = "$scriptDrive\hobl_data\nodejs_build_time.log"
$metricsFile = "$scriptDrive\hobl_data\nodejs_results.csv"
$traceFile = "$scriptDrive\hobl_data\nodejs_results.trace"

$buildTime = (Measure-Command {.\vcbuild.bat release $arch_version openssl-no-asm *> "$scriptDrive\hobl_data\nodejs_build.log"}).TotalSeconds
$buildTime = [math]::Round($buildTime, 2)
$scenarioRuntime = $buildTime
Write-RunPhaseMarker "phase.run_build.end"
Write-RunPhaseMarker "phase.run_results.start"

"Build completed in ${buildTime}s" | log

# Write build time to log file
Set-Content -Path $buildTimeLog -Value "build_time: ${buildTime}s"

# Write metrics CSV file (key,value format)
$metricsContent = @"
scenario_runtime,$scenarioRuntime
build_time,$buildTime
"@

Set-Content -Path $metricsFile -Value $metricsContent -NoNewline

# create .trace header if not exists
if (-not (Test-Path $traceFile)) {
    "Creating trace file with header: $traceFile" | log
    Set-Content -Path $traceFile -Value "Timestamp,node_build_time" -Encoding UTF8
}

$elapsedTime = ((Get-Date) - [DateTime]$startTime).TotalSeconds
# Append to .trace file for timeline correlation (key,value format)
$traceContent = @"
$elapsedTime,$buildTime
"@
"Appending build time to trace file: $traceFile" | log
Add-Content -Path $traceFile -Value $traceContent


"Completed build of Node.js, buildtime logged to $buildTimeLog" | log
"Metrics saved to: $metricsFile" | log

Write-Host ""
Write-Host "========================================"
Write-Host "Node.js Metrics Summary"
Write-Host "========================================"
Write-Host "Build Time:  ${buildTime}s"
Write-Host "scenario_runtime (total): ${scenarioRuntime}s"
Write-Host "========================================"

# Restore original environment to not affect other programs
$env:PATH = $originalPath
if ($originalPython) { $env:PYTHON = $originalPython } else { Remove-Item Env:PYTHON -ErrorAction SilentlyContinue }
if ($originalPythonHome) { $env:PYTHONHOME = $originalPythonHome } else { Remove-Item Env:PYTHONHOME -ErrorAction SilentlyContinue }

Write-Host "Environment restored - Python settings reverted to original state"
Write-RunPhaseMarker "phase.run_results.end"

Exit 0
