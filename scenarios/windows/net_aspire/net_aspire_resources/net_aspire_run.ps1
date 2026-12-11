# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [string]$logFile = "",
    [string]$startTime = (Get-Date).ToString("o"),
    [string]$WorkloadDrive = "",
    [switch]$binlog,
    [switch]$defenderExclusion,
    [switch]$defenderProcessExclusion,
    [int]$vbcsShards = 0,
    [switch]$skipPlaywrightBrowserInstall,
    [int]$maxCpuCount = 0,
    [string]$buildEnv = "",
    [ValidateSet("", "perf", "pcore")]
    [string]$powerPolicy = "",
    [switch]$shutdownBuildServers,
    [switch]$vbcsPatch,
    [ValidateSet("buffered", "pooled", "rebuilt")]
    [string]$vbcsPatchVariant = "buffered",
    [switch]$cpuBench,
    [string]$ossBench = "",
    [int]$ossBenchPerBlock = 2,
    # <A>:<B> compiler servers for -ossBench: orig (the SDK's own) or a vbcs_patch variant (buffered, pooled, rebuilt).
    [ValidatePattern('^(orig|buffered|pooled|rebuilt):(orig|buffered|pooled|rebuilt)$')]
    [string]$ossBenchVariants = "orig:pooled"
)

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
        [HoblRunPhaseProvider]::Log.Phase($Marker, "net_aspire")
    } catch {
    }
}

# Configuration
$scriptDrive = Split-Path -Qualifier $PSScriptRoot

# Refresh PATH from Machine+User environment so dotnet (installed via winget during prep)
# is visible to this session. The HOBL RPC service started before prep ran, so the inherited
# PATH is stale and does not include C:\Program Files\dotnet without this refresh.
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

# Fallback: ensure the default dotnet install directory is on PATH even if the env var
# was not updated (e.g. dotnet installed by a non-winget installer that did not update PATH).
$dotnetDir = "C:\Program Files\dotnet"
if ((Test-Path "$dotnetDir\dotnet.exe") -and (";$env:Path;" -notlike "*;$dotnetDir;*")) {
    $env:Path = "$dotnetDir;$env:Path"
}

if (-not (Test-Path "$scriptDrive\hobl_data")) {
    Write-Host " ERROR - Required directory not found: $scriptDrive\hobl_data" -ForegroundColor Red
    Exit 1
}
if (-not (Test-Path "$scriptDrive\hobl_bin")) {
    Write-Host " ERROR - Required directory not found: $scriptDrive\hobl_bin" -ForegroundColor Red
    Exit 1
}

if (-not $logFile) { $logFile = "$scriptDrive\hobl_data\net_aspire_run.log" }
$metricsFile = "$scriptDrive\hobl_data\net_aspire_results.csv"
$traceFile = "$scriptDrive\hobl_data\net_aspire_results.trace"

# Ensure log directory exists
$logDir = Split-Path $logFile -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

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

function check {
    param($code)
    if ($code -ne 0) {
        " ERROR - Last command failed." | log
        removeDefenderExclusions
        restorePowerSettings
        Exit 1
    }
}

# Defender exclusions added by -defenderExclusion are recorded here so they can still be
# removed if a run is interrupted (the next run and the teardown script also check it).
# One entry per line: a path exclusion, or "process<TAB><image path>" for a process exclusion.
$defenderExclusionStateFile = "$scriptDrive\hobl_bin\net_aspire_defender_exclusions.txt"

function removeDefenderExclusions {
    if (-not (Test-Path $defenderExclusionStateFile)) { return }
    $entries = @(Get-Content $defenderExclusionStateFile | Where-Object { $_ })
    $paths = @($entries | Where-Object { $_ -notmatch "^process`t" })
    $processes = @($entries | Where-Object { $_ -match "^process`t" } | ForEach-Object { ($_ -split "`t", 2)[1] })
    if ($entries.Count -gt 0) {
        "-- Removing Defender exclusions added by net_aspire: $(($paths + $processes) -join '; ')" | log
        try {
            if ($paths.Count -gt 0) { Remove-MpPreference -ExclusionPath $paths -ErrorAction Stop }
            if ($processes.Count -gt 0) { Remove-MpPreference -ExclusionProcess $processes -ErrorAction Stop }
        } catch {
            " ERROR - Failed to remove Defender exclusions: $($_.Exception.Message)" | log
            return
        }
    }
    Remove-Item $defenderExclusionStateFile -Force
}

function addDefenderExclusions {
    param([string[]]$paths, [string[]]$processes = @())
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        " ERROR - -defenderExclusion requires an elevated (administrator) session." | log
        Exit 1
    }
    try {
        $status = Get-MpComputerStatus -ErrorAction Stop
        $preference = Get-MpPreference -ErrorAction Stop
        $existing = @($preference.ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') })
        $existingProcesses = @($preference.ExclusionProcess | Where-Object { $_ })
    } catch {
        " ERROR - Microsoft Defender is not available: $($_.Exception.Message)" | log
        Exit 1
    }
    "-- Defender: AMRunningMode=$($status.AMRunningMode), RealTimeProtectionEnabled=$($status.RealTimeProtectionEnabled), IsTamperProtected=$($status.IsTamperProtected)" | log

    # Only add (and later remove) exclusions that do not exist yet, so existing lab exclusions are preserved.
    $paths | Where-Object { $existing -contains $_ } | ForEach-Object { "   Already excluded, left unchanged: $_" | log }
    $processes | Where-Object { $existingProcesses -contains $_ } | ForEach-Object { "   Process already excluded, left unchanged: $_" | log }
    $toAdd = @($paths | Where-Object { $existing -notcontains $_ })
    $processesToAdd = @($processes | Where-Object { $existingProcesses -notcontains $_ })
    if ($toAdd.Count + $processesToAdd.Count -gt 0) {
        # Record before adding so an interrupted run can still be cleaned up.
        Set-Content -Path $defenderExclusionStateFile -Value (@($toAdd) + @($processesToAdd | ForEach-Object { "process`t$_" })) -Encoding utf8
        try {
            if ($toAdd.Count -gt 0) { Add-MpPreference -ExclusionPath $toAdd -ErrorAction Stop }
            if ($processesToAdd.Count -gt 0) { Add-MpPreference -ExclusionProcess $processesToAdd -ErrorAction Stop }
        } catch {
            " ERROR - Failed to add Defender exclusions: $($_.Exception.Message)" | log
            removeDefenderExclusions
            Exit 1
        }
    }

    $preference = Get-MpPreference
    $effective = @($preference.ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') })
    $effectiveProcesses = @($preference.ExclusionProcess | Where-Object { $_ })
    $missing = @($paths | Where-Object { $effective -notcontains $_ }) + @($processes | Where-Object { $effectiveProcesses -notcontains $_ })
    if ($missing.Count -gt 0) {
        " ERROR - Defender exclusions not in effect (blocked by policy?): $($missing -join '; ')" | log
        removeDefenderExclusions
        Exit 1
    }
    "-- Defender exclusions in effect: $($paths -join '; ')" | log
    if ($processes.Count -gt 0) { "-- Defender process exclusions in effect: $($processes -join '; ')" | log }
}

# Processor power settings changed by -powerPolicy are recorded here ("<scheme> <alias> <original AC index>")
# so they can be restored if a run is interrupted (the next run and the teardown script also check it).
$powerStateFile = "$scriptDrive\hobl_bin\net_aspire_power_settings.txt"
$powerSchemes = @("SCHEME_CURRENT", "OVERLAY_SCHEME_CURRENT")
$powerAliases = @("PERFEPP", "PERFEPP1", "PROCTHROTTLEMIN", "PROCTHROTTLEMIN1", "PROCTHROTTLEMAX", "PROCTHROTTLEMAX1",
    "CPMINCORES", "CPMINCORES1", "SCHEDPOLICY", "SHORTSCHEDPOLICY", "HETEROPOLICY", "PERFBOOSTMODE")

# Returns the AC index of a processor power setting, or $null if the scheme does not define it.
function getPowerAcIndex {
    param([string]$scheme, [string]$alias)
    $match = powercfg /qh $scheme SUB_PROCESSOR $alias 2>$null | Select-String -Pattern 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)' | Select-Object -First 1
    if ($match) { return [convert]::ToInt32($match.Matches[0].Groups[1].Value, 16) }
    return $null
}

function logPowerSettings {
    param([string]$label)
    foreach ($scheme in $powerSchemes) {
        $values = foreach ($alias in $powerAliases) {
            $v = getPowerAcIndex $scheme $alias
            "$alias=$(if ($null -eq $v) { 'n/a' } else { $v })"
        }
        "-- Processor power settings ($label, $scheme, AC): $($values -join ' ')" | log
    }
}

function restorePowerSettings {
    if (-not (Test-Path $powerStateFile)) { return }
    "-- Restoring processor power settings changed by net_aspire" | log
    $failed = $false
    foreach ($line in @(Get-Content $powerStateFile | Where-Object { $_ })) {
        $scheme, $alias, $value = $line -split '\s+'
        powercfg /setacvalueindex $scheme SUB_PROCESSOR $alias $value 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            " ERROR - Failed to restore processor power setting $scheme $alias=$value" | log
            $failed = $true
        }
    }
    powercfg /setactive SCHEME_CURRENT 2>&1 | Out-Null
    if (-not $failed) { Remove-Item $powerStateFile -Force }
}

function applyPowerPolicy {
    param([string]$policy)
    $targets = [ordered]@{ PERFEPP = 0; PERFEPP1 = 0; PROCTHROTTLEMIN = 100; PROCTHROTTLEMIN1 = 100; CPMINCORES = 100; CPMINCORES1 = 100 }
    if ($policy -eq "pcore") {
        # Heterogeneous scheduling policy 1 = performant processors only.
        $targets.SCHEDPOLICY = 1
        $targets.SHORTSCHEDPOLICY = 1
    }
    $changes = @()
    foreach ($scheme in $powerSchemes) {
        foreach ($alias in $targets.Keys) {
            $original = getPowerAcIndex $scheme $alias
            if ($null -eq $original) {
                if ($scheme -eq "SCHEME_CURRENT") {
                    " ERROR - Processor power setting $alias is not available on this device." | log
                    Exit 1
                }
                # The overlay does not define this setting, so the active scheme's value applies.
                continue
            }
            $changes += [pscustomobject]@{ Scheme = $scheme; Alias = $alias; Original = $original; Value = $targets[$alias] }
        }
    }
    # Record before changing so an interrupted run can still be restored.
    Set-Content -Path $powerStateFile -Value ($changes | ForEach-Object { "$($_.Scheme) $($_.Alias) $($_.Original)" }) -Encoding utf8
    foreach ($c in $changes) {
        powercfg /setacvalueindex $c.Scheme SUB_PROCESSOR $c.Alias $c.Value 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            " ERROR - Failed to set processor power setting $($c.Scheme) $($c.Alias)=$($c.Value)" | log
            restorePowerSettings
            Exit 1
        }
    }
    powercfg /setactive SCHEME_CURRENT 2>&1 | Out-Null
    logPowerSettings "power_policy=$policy applied"
    $notApplied = @($changes | Where-Object { (getPowerAcIndex $_.Scheme $_.Alias) -ne $_.Value })
    if ($notApplied.Count -gt 0) {
        " ERROR - Processor power settings not in effect: $(($notApplied | ForEach-Object { "$($_.Scheme) $($_.Alias)" }) -join ', ')" | log
        restorePowerSettings
        Exit 1
    }
}

# The SDK's VBCSCompiler.dll replaced by -vbcsPatch is backed up here, and "<target>`t<original sha256>" is recorded in
# the state file so it can be restored by the next run without -vbcsPatch or by the teardown script.
$vbcsStateFile = "$scriptDrive\hobl_bin\net_aspire_vbcs_patch.txt"
$vbcsBackupFile = "$scriptDrive\hobl_bin\net_aspire_vbcs_original.dll"
# buffered = the request is read into new byte[length]; pooled = the same with a buffer rented from ArrayPool<byte>.Shared;
# rebuilt = control: the same sources and build without the fix (IL-only like the others; the SDK's original is ReadyToRun).
$vbcsPatchFiles = @{ buffered = 'VBCSCompiler.dll'; pooled = 'VBCSCompiler.pooled.dll'; rebuilt = 'VBCSCompiler.rebuilt.dll' }
$vbcsPatchFile = "$PSScriptRoot\vbcs_patch\$($vbcsPatchFiles[$vbcsPatchVariant])"
$vbcsPatchRoslynVersion = "5.12.0-1.26529.118+297acf930fb0f5c07fd4e51d78e521b4ad2e5d1f"

function stopCompilerServers {
    # dotnet build-server shutdown only reaches the compiler server on the default pipe name; servers started for
    # -vbcsShards pipe names keep running (and keep VBCSCompiler.dll open), so stop any that are left.
    dotnet build-server shutdown 2>&1 | Out-Null
    $servers = @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue)
    if ($servers.Count -gt 0) {
        "   Stopping $($servers.Count) remaining VBCSCompiler process(es)" | log
        $servers | Stop-Process -Force -ErrorAction SilentlyContinue
        $servers | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
    }
}

function restoreVbcs {
    if (-not (Test-Path $vbcsStateFile)) { return }
    $target, $originalHash = (Get-Content $vbcsStateFile -Raw).Trim() -split "`t"
    "-- Restoring the SDK's original VBCSCompiler.dll: $target" | log
    stopCompilerServers
    try {
        Copy-Item $vbcsBackupFile $target -Force -ErrorAction Stop
    } catch {
        " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
        return
    }
    if ((Get-FileHash $target -Algorithm SHA256).Hash -ne $originalHash) {
        " ERROR - Restored VBCSCompiler.dll does not match the original hash: $target" | log
        return
    }
    Remove-Item $vbcsStateFile, $vbcsBackupFile -Force
}

function applyVbcsPatch {
    param([string]$roslynDir)
    $target = Join-Path $roslynDir "VBCSCompiler.dll"
    if (-not (Test-Path $vbcsPatchFile)) {
        " ERROR - Patched VBCSCompiler.dll not found: $vbcsPatchFile" | log
        Exit 1
    }
    if (-not (Test-Path $target)) {
        " ERROR - VBCSCompiler.dll not found in the SDK: $target" | log
        Exit 1
    }
    $patchHash = (Get-FileHash $vbcsPatchFile -Algorithm SHA256).Hash
    if ((Get-FileHash $target -Algorithm SHA256).Hash -eq $patchHash) { return }
    if (Test-Path $vbcsStateFile) {
        # Another patch variant is in place and the SDK's original is already backed up: only swap the variant.
        $recordedTarget = ((Get-Content $vbcsStateFile -Raw).Trim() -split "`t")[0]
        if ($recordedTarget -ne $target) {
            " ERROR - A patched VBCSCompiler.dll is recorded for another SDK: $recordedTarget" | log
            Exit 1
        }
        "-- Switching patched VBCSCompiler.dll to the $vbcsPatchVariant variant: $target" | log
        stopCompilerServers
        try {
            Copy-Item $vbcsPatchFile $target -Force -ErrorAction Stop
        } catch {
            " ERROR - Failed to apply patched VBCSCompiler.dll: $($_.Exception.Message)" | log
            restoreVbcs
            Exit 1
        }
        return
    }
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($target).ProductVersion
    if ($version -ne $vbcsPatchRoslynVersion) {
        " ERROR - -vbcsPatch only matches Roslyn $vbcsPatchRoslynVersion (SDK 11.0.100); found $version at $target" | log
        Exit 1
    }
    "-- Applying patched VBCSCompiler.dll ($vbcsPatchVariant) to $target" | log
    stopCompilerServers
    # Record before replacing so an interrupted run can still be restored.
    Copy-Item $target $vbcsBackupFile -Force
    Set-Content -Path $vbcsStateFile -Value "$target`t$((Get-FileHash $target -Algorithm SHA256).Hash)" -Encoding utf8 -NoNewline
    try {
        Copy-Item $vbcsPatchFile $target -Force -ErrorAction Stop
    } catch {
        " ERROR - Failed to apply patched VBCSCompiler.dll: $($_.Exception.Message)" | log
        restoreVbcs
        Exit 1
    }
}

"-- net_aspire run started" | log
Write-RunPhaseMarker "phase.run_prep.start"

# Remove exclusions and power settings left by an interrupted earlier run (no-op when none were recorded).
removeDefenderExclusions
restorePowerSettings

$aspireDir = & "$PSScriptRoot\net_aspire_workload.ps1" -WorkloadDrive $WorkloadDrive -ErrorAction Stop

# Change to aspire directory
if (-not (Test-Path $aspireDir)) {
    " ERROR - Aspire directory not found: $aspireDir" | log
    " ERROR - Please run net_aspire_prep.ps1 first" | log
    Exit 1
}
Set-Location $aspireDir
"Current directory: $(Get-Location)" | log

# Verify Aspire.slnx exists
if (-not (Test-Path ".\Aspire.slnx")) {
    " ERROR - Aspire.slnx not found in $aspireDir" | log
    Exit 1
}

# ARM64 workaround: Redirect the Arcade SDK's runtime bootstrap to the system SDK.
#
# The Aspire repo uses Microsoft's Arcade SDK, which includes an MSBuild task called
# InstallDotNetCore. This task runs DURING the build (not before it) and downloads
# additional .NET runtimes into a local .dotnet directory (e.g. C:\aspire_v17\.dotnet\).
# The problem: those downloaded runtimes are x64-only, which causes hostpolicy.dll
# load failures (HRESULT 0x800700C1 = bad image format) on ARM64 hosts.
#
# Setting DOTNET_INSTALL_DIR tells the Arcade SDK "the .NET install lives here" —
# so instead of creating C:\aspire_v17\.dotnet\ with x64 binaries, it points at
# C:\Program Files\dotnet where the correct ARM64 SDK and runtimes were installed
# during prep. The Arcade bootstrap sees the runtimes already exist and skips the
# x64 download entirely.
#
# This must be set in every process because HOBL launches run in a separate shell
# that doesn't inherit env vars set during prep.
$env:DOTNET_INSTALL_DIR = "C:\Program Files\dotnet"
"-- DOTNET_INSTALL_DIR set to '$($env:DOTNET_INSTALL_DIR)' (prevents Arcade SDK from downloading x64 runtimes)" | log
$dotnetCmd = Get-Command dotnet -ErrorAction SilentlyContinue
if (-not $dotnetCmd) {
    " ERROR - dotnet not found on PATH. Prep may not have completed, or PATH was not refreshed." | log
    " ERROR - PATH: $env:Path" | log
    Exit 1
}
"-- dotnet on PATH: $($dotnetCmd.Source)" | log
"-- Active SDK version: $(dotnet --version 2>&1)" | log
"-- All installed SDKs:" | log
dotnet --list-sdks 2>&1 | ForEach-Object { "   $_" | log }

# Optional: patched compiler server (experiment). Without -vbcsPatch, restore the original left by an earlier run.
$roslynDir = Join-Path (Split-Path $dotnetCmd.Source -Parent) "sdk\$((dotnet --version 2>&1 | Out-String).Trim())\Roslyn\bincore"
if ($vbcsPatch) {
    applyVbcsPatch -roslynDir $roslynDir
} else {
    restoreVbcs
}
$vbcsDll = Join-Path $roslynDir "VBCSCompiler.dll"
if (Test-Path $vbcsDll) {
    "-- VBCSCompiler.dll: $([Diagnostics.FileVersionInfo]::GetVersionInfo($vbcsDll).ProductVersion) sha256=$((Get-FileHash $vbcsDll -Algorithm SHA256).Hash)" | log
}

# ============================================================================
# Optional: CPU benchmark instead of clean/restore/build (experiment)
# ============================================================================
if ($cpuBench) {
    # Same IL and .NET runtime as on macOS; the roslyn kernel compiles in memory with this SDK's Roslyn.
    $benchDll = "$PSScriptRoot\cpu_bench\CpuBench.dll"
    if (-not (Test-Path $benchDll)) {
        " ERROR - CPU benchmark not found: $benchDll" | log
        Exit 1
    }
    "-- CPU benchmark: dotnet $benchDll --roslyn $roslynDir" | log
    Write-RunPhaseMarker "phase.run_prep.end"
    Write-RunPhaseMarker "phase.run_build.start"
    dotnet $benchDll --roslyn $roslynDir --csv $metricsFile 2>&1 | ForEach-Object { "$_" | log }
    $benchExit = $LASTEXITCODE
    Write-RunPhaseMarker "phase.run_build.end"
    if ($benchExit -ne 0) {
        " ERROR - CPU benchmark failed with exit code $benchExit" | log
        Exit 1
    }
    Exit 0
}

# ============================================================================
# Optional: A/B build of open-source repositories instead of Aspire (experiment)
# ============================================================================
if ($ossBench) {
    # A private copy of this dotnet install (active SDK only) in which Roslyn\bincore\VBCSCompiler.dll is switched between
    # the original and vbcs_patch\VBCSCompiler.pooled.dll in blocks orig,patched,patched,orig; the system install is never
    # modified. Each block: fresh compiler server, one warm-up build, -ossBenchPerBlock clean (untimed) + timed builds.
    $ossRoot = "$scriptDrive\hobl_bin\oss_bench"
    $ossRunId = Get-Date -Format 'yyyyMMdd_HHmmss'
    $ossSdkVersion = (dotnet --version 2>&1 | Out-String).Trim()
    $ossBase, $ossPatched = $ossBenchVariants -split ':'
    if ($ossBase -eq $ossPatched -or $ossPatched -eq 'orig') {
        " ERROR - -ossBenchVariants needs two different variants and B cannot be orig: $ossBenchVariants" | log
        Exit 1
    }
    $ossArgs = @{ PatchedDll = "$PSScriptRoot\vbcs_patch\$($vbcsPatchFiles[$ossPatched])"; PatchedName = $ossPatched }
    if ($ossBase -ne 'orig') { $ossArgs.BaseDll = "$PSScriptRoot\vbcs_patch\$($vbcsPatchFiles[$ossBase])"; $ossArgs.BaseName = $ossBase }
    "-- OSS bench: repos $ossBench, $ossBase vs $ossPatched, $ossBenchPerBlock builds per block, SDK $ossSdkVersion, root $ossRoot, run $ossRunId" | log
    Write-RunPhaseMarker "phase.run_prep.end"
    Write-RunPhaseMarker "phase.run_build.start"
    & "$PSScriptRoot\oss_bench\Invoke-OssBench.ps1" -Root $ossRoot -SdkSource (Split-Path $dotnetCmd.Source -Parent) `
        -SdkVersion $ossSdkVersion @ossArgs -Repos $ossBench `
        -PerBlock $ossBenchPerBlock -RunId $ossRunId -MetricsCsv $metricsFile -NuGetMirror auto *>&1 | ForEach-Object { "$_" | log }
    Write-RunPhaseMarker "phase.run_build.end"
    $ossOut = "$scriptDrive\hobl_data\oss_bench"
    New-Item -ItemType Directory -Force $ossOut | Out-Null
    Copy-Item "$ossRoot\results\$ossRunId.*" $ossOut -Force -ErrorAction SilentlyContinue
    Copy-Item "$ossRoot\logs\$ossRunId" (Join-Path $ossOut $ossRunId) -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path "$ossRoot\results\$ossRunId.ndjson")) {
        " ERROR - OSS bench produced no results" | log
        Exit 1
    }
    Exit 0
}

# Increase Playwright browser download timeout (default is too short for slow CDN)
$env:PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT = "300000"
"-- Set PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT=300000 (5 minutes)" | log

# ============================================================================
# Optional: Microsoft Defender exclusions (experiment; removed after the build)
# ============================================================================
if ($defenderExclusion) {
    # Run from the repo so a NuGet.config globalPackagesFolder override is honored.
    $nugetLocals = (dotnet nuget locals global-packages --list 2>&1) -join "`n"
    if ($nugetLocals -match '(?m)global-packages:\s*(.+?)\s*$') {
        $nugetPackagesDir = $Matches[1]
    } else {
        " ERROR - Could not determine the NuGet global-packages folder: $nugetLocals" | log
        Exit 1
    }
    $exclusionPaths = @($aspireDir, $nugetPackagesDir, (Split-Path $dotnetCmd.Source -Parent)) | ForEach-Object { $_.TrimEnd('\') }
    foreach ($p in $exclusionPaths) {
        if (-not (Test-Path $p)) {
            " ERROR - Defender exclusion path not found: $p" | log
            Exit 1
        }
    }
    $exclusionProcesses = @()
    if ($defenderProcessExclusion) {
        # Build processes of the active SDK: dotnet host, MSBuild nodes, the compiler server and its csc fallback.
        $sdkDir = Join-Path (Split-Path $dotnetCmd.Source -Parent) "sdk\$((dotnet --version 2>&1 | Out-String).Trim())"
        $exclusionProcesses = @($dotnetCmd.Source, "$sdkDir\MSBuild.exe", "$sdkDir\Roslyn\bincore\VBCSCompiler.exe", "$sdkDir\Roslyn\bincore\csc.exe")
        foreach ($p in $exclusionProcesses) {
            if (-not (Test-Path $p)) {
                " ERROR - Defender process exclusion image not found: $p" | log
                Exit 1
            }
        }
    }
    addDefenderExclusions -paths $exclusionPaths -processes $exclusionProcesses
}

# ============================================================================
# Optional: build environment and build server restart (experiment)
# ============================================================================
if ($buildEnv) {
    foreach ($pair in $buildEnv -split ',') {
        $name, $value = $pair -split '=', 2
        Set-Item -Path "Env:$name" -Value $value
        "-- Build environment: $name=$value" | log
    }
}
if ($vbcsShards -gt 1) {
    $shardTargets = "$PSScriptRoot\vbcs_shards.targets"
    if (-not (Test-Path $shardTargets)) {
        " ERROR - Compiler server shard targets not found: $shardTargets" | log
        Exit 1
    }
    # vbcs_shards.targets sets SharedCompilationId (the compiler server pipe name) from a stable hash of the project
    # name, so compilations are spread over this many VBCSCompiler processes.
    $env:CustomAfterMicrosoftCommonTargets = $shardTargets
    $env:NET_ASPIRE_VBCS_SHARDS = "$vbcsShards"
    "-- Compiler server shards: $vbcsShards (CustomAfterMicrosoftCommonTargets=$shardTargets)" | log
}
if ($shutdownBuildServers) {
    # MSBuild nodes and VBCSCompiler outlive a build; restart them so they start with this run's environment.
    "-- Shutting down MSBuild nodes and compiler servers" | log
    dotnet build-server shutdown 2>&1 | ForEach-Object { "   $_" | log }
    stopCompilerServers
}

# ============================================================================
# Clean phase (not timed)
# ============================================================================
"-- net_aspire clean started" | log
dotnet clean Aspire.slnx > "$logDir\net_aspire_clean.log" 2>&1
check($lastexitcode)
"-- net_aspire clean completed" | log

# ============================================================================
# Restore phase (not timed)
# ============================================================================
"-- net_aspire restore started" | log
dotnet restore Aspire.slnx > "$logDir\net_aspire_restore.log" 2>&1
check($lastexitcode)
"-- net_aspire restore completed" | log

# ============================================================================
# Build phase (timed)
# ============================================================================
$buildArgs = @("build", "Aspire.slnx", "--no-restore")
if ($skipPlaywrightBrowserInstall) {
    # Aspire v17.0.0 installs Playwright browsers after building its Playwright test projects on
    # local Windows builds; microsoft/aspire#22815 (after v17.0.0) made this opt-in.
    $buildArgs += "-p:InstallBrowsersForPlaywright=false"
    "-- Playwright browser install skipped (matches microsoft/aspire#22815)" | log
}
if ($maxCpuCount -gt 0) {
    $buildArgs += "-maxcpucount:$maxCpuCount"
    "-- MSBuild worker nodes limited to $maxCpuCount" | log
}
if ($binlog) {
    $binlogFile = Join-Path "$scriptDrive\hobl_data" "net_aspire_build_$(Get-Date -Format 'yyyyMMdd_HHmmss_fffffff').binlog"
    $buildArgs += "-bl:$binlogFile"
    "-- Binary logging enabled (adds build overhead): $binlogFile" | log
}

if ($powerPolicy) {
    applyPowerPolicy -policy $powerPolicy
} else {
    logPowerSettings "default"
}

"-- Build command: dotnet $($buildArgs -join ' ')" | log
"-- net_aspire build started" | log
Write-RunPhaseMarker "phase.run_prep.end"
Write-RunPhaseMarker "phase.run_build.start"

$buildDuration = Measure-Command {
    dotnet @buildArgs > "$logDir\net_aspire_build.log" 2>&1
}
check($lastexitcode)
removeDefenderExclusions
restorePowerSettings
"-- VBCSCompiler processes after build: $(@(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue).Count)" | log

$buildTime = [math]::Round($buildDuration.TotalSeconds, 2)
"-- net_aspire build completed in ${buildTime}s" | log
Write-RunPhaseMarker "phase.run_build.end"
Write-RunPhaseMarker "phase.run_results.start"

# ============================================================================
# Calculate scenario_runtime and save metrics
# ============================================================================
$scenarioRuntime = $buildTime

"" | log
"========================================" | log
".NET Aspire Metrics Summary" | log
"========================================" | log
"Build Time:  ${buildTime}s" | log
"scenario_runtime (total): ${scenarioRuntime}s" | log
"========================================" | log

# Write metrics CSV file (key,value format)
$metricsContent = @"
scenario_runtime,$scenarioRuntime
build_time,$buildTime
"@

Set-Content -Path $metricsFile -Value $metricsContent -NoNewline
"Metrics saved to: $metricsFile" | log

# Append to .trace file for timeline correlation (key,value format)
if (-not (Test-Path $traceFile)) {
    "Creating trace file with header: $traceFile" | log
    Set-Content -Path $traceFile -Value "Timestamp,net_aspire_build_time" -Encoding UTF8
}

$elapsedTime = ((Get-Date) - [DateTime]$startTime).TotalSeconds
$traceContent = @"
$elapsedTime,$buildTime
"@

"Appending build time to trace file: $traceFile" | log  
Add-Content -Path $traceFile -Value $traceContent -Encoding UTF8

Write-RunPhaseMarker "phase.run_results.end"

Exit 0