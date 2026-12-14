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
    # Comma-separated <target>:<configProperty>=<value> runtime settings for one kind of build process, written into the
    # active SDK's runtimeconfig.json: msbuild = MSBuild.runtimeconfig.json (MSBuild server and worker nodes), vbcs =
    # Roslyn\bincore\VBCSCompiler.runtimeconfig.json (compiler servers). Empty = the SDK's original files.
    [ValidatePattern('^((msbuild|vbcs):[A-Za-z][A-Za-z0-9_.]*=[A-Za-z0-9_.-]+(,(msbuild|vbcs):[A-Za-z][A-Za-z0-9_.]*=[A-Za-z0-9_.-]+)*)?$')]
    [string]$sdkRuntimeConfig = "",
    [ValidateSet("", "perf", "pcore")]
    [string]$powerPolicy = "",
    [switch]$shutdownBuildServers,
    [switch]$vbcsPatch,
    [ValidateSet("buffered", "pooled", "rebuilt", "fsopt", "fsopta")]
    [string]$vbcsPatchVariant = "buffered",
    # Priority classes set during the timed build: VBCSCompiler (compiler server), MSBuild (MSBuild server, worker nodes
    # and the dotnet build process). Empty = unchanged.
    [ValidateSet("", "Idle", "BelowNormal", "Normal", "AboveNormal", "High")]
    [string]$vbcsPriority = "",
    [ValidateSet("", "Idle", "BelowNormal", "Normal", "AboveNormal", "High")]
    [string]$msbuildPriority = "",
    # Csc yields its MSBuild node while compiling: attribute (stock Csc task) or task (HoblYieldingCsc). Empty = SDK original.
    [ValidateSet("", "attribute", "task")]
    [string]$cscYield = "",
    [switch]$roslynLog,
    # After the build, replay the file-system operations of its compilations from the Roslyn logs (needs -roslynLog).
    [switch]$srvopsBench,
    # During the timed build, set the ETW sampled-profile interval again every 2 s (meant to keep CPU sampling alive on
    # this DUT; tested: it does not).
    [switch]$etwRearmSampling,
    # Record an ETW trace of the timed build only (WPR profile file or built-in profile name) to hobl_data\net_aspire_build.etl.
    [string]$etwBuildTrace = "",
    # Loop number for the CPU time by process role during the timed build (hobl_data\cpu_account\loop<N>); 0 = off.
    [int]$cpuAccountLoop = 0,
    [switch]$codegenRelease,
    [switch]$catalogSkip,
    # ILLink Roslyn analyzers (trim, AOT, single file): off = not run, new = swapped for a build with the upstream fixes.
    [ValidateSet("", "off", "new")]
    [string]$illinkAnalyzers = "",
    # Drive letter of a Dev Drive for the compilation inputs (targeting packs, NuGet cache). Empty = unchanged.
    [ValidatePattern('^[A-Za-z]?$')]
    [string]$devDriveInputs = "",
    # Drive letter whose <drive>:\hobl_devdrive (copies made by -devDriveInputs) is removed before the run. Empty = keep.
    [ValidatePattern('^[A-Za-z]?$')]
    [string]$devDriveCleanup = "",
    [switch]$cpuBench,
    [string]$ossBench = "",
    [int]$ossBenchPerBlock = 2,
    # <A>:<B> compiler servers for -ossBench: orig (the SDK's own) or a vbcs_patch variant (buffered, pooled, rebuilt).
    [ValidatePattern('^(orig|buffered|pooled|rebuilt|fsopt|fsopta):(orig|buffered|pooled|rebuilt|fsopt|fsopta)$')]
    [string]$ossBenchVariants = "orig:pooled",
    # -ossBench: CPU time by process role during every measured build (cpu_account\cpu-account.dll, Invoke-OssBench -CpuAccount).
    [switch]$ossBenchCpuAccount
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
# fsopt = pooled plus fewer file-system calls per compilation: one attribute query per reference, reference timestamps under
# packs and the NuGet cache cached across compilations (RoslynServerReferenceTimestampCache=0 disables it), analyzer MVIDs
# cached by path + timestamp + length; fsopta = pooled plus only the single attribute query per reference.
$vbcsPatchFiles = @{ buffered = 'VBCSCompiler.dll'; pooled = 'VBCSCompiler.pooled.dll'; rebuilt = 'VBCSCompiler.rebuilt.dll'; fsopt = 'VBCSCompiler.fsopt.dll'; fsopta = 'VBCSCompiler.fsopta.dll' }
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

function shutdownBuildServers {
    # The MSBuild server, MSBuild nodes and VBCSCompiler outlive a build (and MSBuild keeps imported targets cached).
    dotnet build-server shutdown 2>&1 | ForEach-Object { "   $_" | log }
    stopCompilerServers
}

# -sdkRuntimeConfig: runtime settings for one kind of build process. DOTNET_* variables (build_env) reach every .NET process of
# the build, while a runtimeconfig.json is read only by the processes of its app. Each entry <target>:<configProperty>=<value>
# is set in runtimeOptions.configProperties of the active SDK's file for that target (all other content is kept):
#   msbuild: sdk\<version>\MSBuild.runtimeconfig.json, read at startup by MSBuild.exe (the apphost of MSBuild.dll), i.e. the
#            MSBuild server (/nodemode:8: the scheduler and the in-proc node) and the worker nodes (/nodemode:1). Not by the
#            dotnet CLI process (dotnet.runtimeconfig.json), which is only the server's client.
#   vbcs:    sdk\<version>\Roslyn\bincore\VBCSCompiler.runtimeconfig.json, read by every compiler server (VBCSCompiler.exe,
#            one per -vbcsShards pipe name). Not by csc.exe fallbacks (csc.runtimeconfig.json).
# The original file is backed up to hobl_bin and "<file>`t<original sha256>`t<written sha256>`t<written UTC>" is recorded in
# a state file per target, so that the next run without an entry for that file and the teardown script restore it
# (hash-checked). A process reads its runtimeconfig.json only at startup, so the build servers and the MSBuild.exe processes
# of the SDK are stopped whenever a file changes, and the run fails if a process that ran the timed build started before its
# file was last written.
function getSdkRuntimeConfigRelativePath {
    param([string]$label)
    if ($label -eq "msbuild") { return "MSBuild.runtimeconfig.json" }
    return "Roslyn\bincore\VBCSCompiler.runtimeconfig.json"
}

function getSdkRuntimeConfigPath {
    param([string]$sdkDir, [string]$label)
    return Join-Path $sdkDir (getSdkRuntimeConfigRelativePath $label)
}

# Returns the -sdkRuntimeConfig entries: Target, Name, Value and Json (the JSON literal written). true/false become booleans (the
# runtime compares runtimeconfig booleans with "true"), integers numbers, anything else a string. Exits on a duplicate, or on a
# number with a leading zero (the thread pool parses such a string as octal, the GC as decimal).
function getSdkRuntimeConfigEntries {
    $entries = @()
    foreach ($item in @($sdkRuntimeConfig -split ',' | Where-Object { $_ })) {
        if ($item -notmatch '^(msbuild|vbcs):([A-Za-z][A-Za-z0-9_.]*)=([A-Za-z0-9_.-]+)$') {
            " ERROR - -sdkRuntimeConfig entries must be <msbuild|vbcs>:<configProperty>=<value>, got: $item" | log
            Exit 1
        }
        $entry = [pscustomobject]@{ Target = $Matches[1].ToLowerInvariant(); Name = $Matches[2]; Value = $Matches[3]; Json = $null }
        if (@($entries | Where-Object { $_.Target -eq $entry.Target -and $_.Name -eq $entry.Name }).Count -gt 0) {
            " ERROR - -sdkRuntimeConfig sets $($entry.Target):$($entry.Name) twice" | log
            Exit 1
        }
        if ($entry.Value -in "true", "false") {
            $entry.Json = $entry.Value.ToLowerInvariant()
        } elseif ($entry.Value -match '^-?(0|[1-9][0-9]*)$') {
            $entry.Json = $entry.Value
        } elseif ($entry.Value -match '^-?0[0-9]') {
            " ERROR - -sdkRuntimeConfig value with a leading zero is ambiguous (octal or decimal): $item" | log
            Exit 1
        } else {
            $entry.Json = "`"$($entry.Value)`""
        }
        $entries += $entry
    }
    return $entries
}

# Environment variables (DOTNET_ or COMPlus_ prefix) that the runtime reads before a configProperty, so that they would override
# it in every process: GC settings System.GC.<X> <-> GC<X> (gcconfig.h; CLRConfig is checked before the runtimeconfig knob) and
# thread pool settings System.Threading.ThreadPool.<X> <-> ThreadPool_<X> (System.Private.CoreLib; the variable is read first).
function getSdkRuntimeConfigOverrides {
    param([string]$name)
    $knob = switch -Regex ($name) {
        '^System\.GC\.HighMemoryPercent$' { "GCHighMemPercent"; break }
        '^System\.GC\.UOHWaitBGCSizeIncPercent$' { "UOHWaitBGCSizeIncPercent"; break }
        '^System\.GC\.(\w+)$' { "GC$($Matches[1])"; break }
        '^System\.Threading\.ThreadPool\.MinThreads$' { "ThreadPool_ForceMinWorkerThreads"; break }
        '^System\.Threading\.ThreadPool\.MaxThreads$' { "ThreadPool_ForceMaxWorkerThreads"; break }
        '^System\.Threading\.ThreadPool\.HillClimbing\.(\w+)$' { "HillClimbing_$($Matches[1])"; break }
        '^System\.Threading\.ThreadPool\.(?:Blocking\.)?(\w+)$' { "ThreadPool_$($Matches[1])"; break }
    }
    if (-not $knob) { return @() }
    return @("DOTNET_$knob", "COMPlus_$knob")
}

# Returns the runtimeconfig.json text with the entries set in runtimeOptions.configProperties (indented, newlines as in the input;
# without entries: the input in that form). Throws if the text is not a runtimeconfig.json.
function getSdkRuntimeConfigText {
    param([string]$text, [object[]]$entries)
    $documentOptions = [System.Text.Json.JsonDocumentOptions]@{ CommentHandling = "Skip"; AllowTrailingCommas = $true }
    # JsonObject is enumerable: keep it out of the pipeline (plain assignments only).
    $root = [System.Text.Json.Nodes.JsonNode]::Parse($text, $null, $documentOptions)
    $runtimeOptions = $null
    if ($root -is [System.Text.Json.Nodes.JsonObject]) { $runtimeOptions = $root["runtimeOptions"] }
    if ($runtimeOptions -isnot [System.Text.Json.Nodes.JsonObject]) { throw "it has no runtimeOptions object" }
    $properties = $runtimeOptions["configProperties"]
    if ($null -eq $properties) {
        $properties = [System.Text.Json.Nodes.JsonObject]::new()
        $runtimeOptions["configProperties"] = $properties
    } elseif ($properties -isnot [System.Text.Json.Nodes.JsonObject]) {
        throw "runtimeOptions.configProperties is not an object"
    }
    foreach ($entry in $entries) { $properties[$entry.Name] = [System.Text.Json.Nodes.JsonNode]::Parse($entry.Json) }
    $serializerOptions = [System.Text.Json.JsonSerializerOptions]@{ WriteIndented = $true; Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping }
    $json = $root.ToJsonString($serializerOptions).Replace("`r`n", "`n")
    if ($text.Contains("`r`n")) { $json = $json.Replace("`n", "`r`n") }
    return $json
}

# Stops the processes that read the SDK's runtimeconfig.json files, so that the next build starts them with the current files:
# build-server shutdown and any VBCSCompiler left (shutdownBuildServers), then the MSBuild.exe processes of this SDK that do not
# exit (nodes that missed the shutdown request) and dotnet.exe processes running its MSBuild.dll as a node.
function stopSdkBuildProcesses {
    param([string]$sdkDir)
    shutdownBuildServers
    $msbuildExe = Join-Path $sdkDir "MSBuild.exe"
    $msbuildDll = Join-Path $sdkDir "MSBuild.dll"
    $processes = @(Get-Process -Name MSBuild -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $msbuildExe })
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='dotnet.exe'" -ErrorAction SilentlyContinue)) {
        if ("$($p.CommandLine)".Contains($msbuildDll) -and "$($p.CommandLine)" -match '/nodemode:') {
            $processes += @(Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue)
        }
    }
    $deadline = (Get-Date).AddSeconds(5)
    foreach ($p in $processes) { $p.WaitForExit([int][math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)) | Out-Null }
    $left = @($processes | Where-Object { -not $_.HasExited })
    if ($left.Count -gt 0) {
        "   Stopping $($left.Count) remaining MSBuild process(es) of this SDK (PID $($left.Id -join ' '))" | log
        $left | Stop-Process -Force -ErrorAction SilentlyContinue
        foreach ($p in $left) { $p.WaitForExit(10000) | Out-Null }
        $left = @($left | Where-Object { -not $_.HasExited })
        if ($left.Count -gt 0) {
            " ERROR - MSBuild process(es) of this SDK still running: PID $($left.Id -join ' ')" | log
            Exit 1
        }
    }
}

# Puts back the SDK's original file recorded for label (msbuild or vbcs), hash-checked, after stopping the processes that read
# it. Exits if that is not possible. -force: also over content that net_aspire did not write (a failed write of its own).
function restoreSdkRuntimeConfig {
    param([string]$label, [switch]$force)
    $stateFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_$label.txt"
    $backupFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_${label}_original.json"
    if (-not (Test-Path $stateFile)) { return }
    $target, $originalHash, $writtenHash, $null = (Get-Content $stateFile -Raw).Trim() -split "`t"
    $relative = getSdkRuntimeConfigRelativePath $label
    if (-not $originalHash -or -not $target.EndsWith("\$relative", [StringComparison]::OrdinalIgnoreCase)) {
        " ERROR - Unexpected content in $stateFile" | log
        Exit 1
    }
    "-- Restoring the SDK's original $relative (restarting build servers): $target" | log
    if (-not (Test-Path (Split-Path $target -Parent))) {
        "   The SDK is no longer installed; nothing to restore" | log
        Remove-Item $stateFile, $backupFile -Force -ErrorAction SilentlyContinue
        return
    }
    if (-not (Test-Path $backupFile) -or (Get-FileHash $backupFile -Algorithm SHA256).Hash -ne $originalHash) {
        " ERROR - The backup $backupFile is missing or does not match the original sha256 $originalHash" | log
        Exit 1
    }
    $currentHash = if (Test-Path $target) { (Get-FileHash $target -Algorithm SHA256).Hash } else { "" }
    if (-not $force -and $currentHash -and $currentHash -ne $originalHash -and $currentHash -ne $writtenHash) {
        " ERROR - $target changed since net_aspire wrote it (SDK repaired or updated?); not restoring the stale backup $backupFile" | log
        Exit 1
    }
    stopSdkBuildProcesses -sdkDir $target.Substring(0, $target.Length - $relative.Length - 1)
    if ($currentHash -ne $originalHash) {
        try {
            [IO.File]::WriteAllBytes($target, [IO.File]::ReadAllBytes($backupFile))
        } catch {
            " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
            Exit 1
        }
        if ((Get-FileHash $target -Algorithm SHA256).Hash -ne $originalHash) {
            " ERROR - Restored $target does not match the original sha256 $originalHash" | log
            Exit 1
        }
    }
    Remove-Item $stateFile, $backupFile -Force
}

# Makes the SDK's file for label (msbuild or vbcs) carry the entries: the original with the entries set, or the original itself
# if there are none or they change nothing. Stops the build processes whenever the file changes; exits on any inconsistency.
function syncSdkRuntimeConfigFile {
    param([string]$label, [string]$sdkDir, [object[]]$entries)
    $target = getSdkRuntimeConfigPath $sdkDir $label
    $stateFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_$label.txt"
    $backupFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_${label}_original.json"
    if ($entries.Count -eq 0 -or ((Test-Path $stateFile) -and ((Get-Content $stateFile -Raw).Trim() -split "`t")[0] -ne $target)) {
        # No entry for this file, or written into another SDK: put the original back.
        restoreSdkRuntimeConfig -label $label
        if ($entries.Count -eq 0) { return }
    }
    if (-not (Test-Path $target)) {
        " ERROR - $(getSdkRuntimeConfigRelativePath $label) not found in the SDK: $target" | log
        Exit 1
    }
    $originalHash = $writtenHash = $null
    if (Test-Path $stateFile) {
        $null, $originalHash, $writtenHash, $null = (Get-Content $stateFile -Raw).Trim() -split "`t"
        if (-not $originalHash -or -not (Test-Path $backupFile) -or (Get-FileHash $backupFile -Algorithm SHA256).Hash -ne $originalHash) {
            " ERROR - The backup $backupFile is missing or does not match the original sha256 recorded in $stateFile" | log
            Exit 1
        }
    }
    $original = if ($originalHash) { $backupFile } else { $target }
    try {
        $bytes = [IO.File]::ReadAllBytes($original)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $text = [IO.File]::ReadAllText($original)
        $unchanged = getSdkRuntimeConfigText $text @()
        $patched = getSdkRuntimeConfigText $text $entries
    } catch {
        " ERROR - -sdkRuntimeConfig cannot change $original : $($_.Exception.GetBaseException().Message)" | log
        Exit 1
    }
    if ($patched -ceq $unchanged) {
        "-- SDK runtimeconfig ${label}: the SDK's original already has $(($entries | ForEach-Object { "$($_.Name)=$($_.Json)" }) -join ', ')" | log
        restoreSdkRuntimeConfig -label $label
        return
    }
    $encoding = [Text.UTF8Encoding]::new($bom)
    [byte[]]$patchedBytes = @($encoding.GetPreamble()) + @($encoding.GetBytes($patched))
    $patchedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($patchedBytes))
    $currentHash = (Get-FileHash $target -Algorithm SHA256).Hash
    if ($originalHash) {
        if ($currentHash -eq $patchedHash) {
            # Written by an earlier loop, which restarted the build processes (or by a run interrupted right after writing).
            if ($writtenHash -ne $patchedHash) { Set-Content -Path $stateFile -Value "$target`t$originalHash`t$patchedHash`t$((Get-Item $target).LastWriteTimeUtc.ToString('o'))" -Encoding utf8 -NoNewline }
            return
        }
        if ($currentHash -ne $originalHash -and $currentHash -ne $writtenHash) {
            " ERROR - $target changed since net_aspire wrote it (SDK repaired or updated?); not using the stale backup $backupFile" | log
            Exit 1
        }
    } else {
        $originalHash = $currentHash
        try {
            Copy-Item $target $backupFile -Force -ErrorAction Stop
        } catch {
            " ERROR - Failed to back up $target : $($_.Exception.Message)" | log
            Exit 1
        }
        # Record before changing the file so an interrupted run can still be restored.
        Set-Content -Path $stateFile -Value "$target`t$originalHash`t" -Encoding utf8 -NoNewline
    }
    "-- SDK runtimeconfig ${label}: setting $(($entries | ForEach-Object { "$($_.Name)=$($_.Json)" }) -join ', ') in $target (restarting build servers)" | log
    stopSdkBuildProcesses -sdkDir $sdkDir
    try {
        [IO.File]::WriteAllBytes($target, $patchedBytes)
    } catch {
        " ERROR - Failed to write $target : $($_.Exception.Message)" | log
        restoreSdkRuntimeConfig -label $label -force
        Exit 1
    }
    if ((Get-FileHash $target -Algorithm SHA256).Hash -ne $patchedHash) {
        " ERROR - $target does not have the content written" | log
        restoreSdkRuntimeConfig -label $label -force
        Exit 1
    }
    # The write time is kept as well: other software may reset the file's timestamps later (seen once on a test VM).
    Set-Content -Path $stateFile -Value "$target`t$originalHash`t$patchedHash`t$([DateTime]::UtcNow.ToString('o'))" -Encoding utf8 -NoNewline
}

# Applies -sdkRuntimeConfig at the start of every run (or restores what an earlier run changed) and logs the state and the
# effective configProperties of both files, one line each.
function syncSdkRuntimeConfig {
    param([string]$sdkDir)
    $entries = @(getSdkRuntimeConfigEntries)
    if ($entries.Count -gt 0 -and -not ("System.Text.Json.Nodes.JsonNode" -as [type])) {
        " ERROR - -sdkRuntimeConfig needs System.Text.Json.Nodes (PowerShell 7.2 or later); this is PowerShell $($PSVersionTable.PSVersion)" | log
        Exit 1
    }
    $buildEnvNames = @($buildEnv -split ',' | Where-Object { $_ } | ForEach-Object { ($_ -split '=', 2)[0] })
    foreach ($entry in $entries) {
        foreach ($name in @(getSdkRuntimeConfigOverrides $entry.Name)) {
            if ($buildEnvNames -contains $name -or $null -ne [Environment]::GetEnvironmentVariable($name)) {
                " ERROR - $name (build_env or the environment) would override $($entry.Target):$($entry.Name) in every process; remove one of them" | log
                Exit 1
            }
        }
    }
    foreach ($label in "msbuild", "vbcs") {
        syncSdkRuntimeConfigFile -label $label -sdkDir $sdkDir -entries @($entries | Where-Object { $_.Target -eq $label })
    }
    foreach ($label in "msbuild", "vbcs") {
        $target = getSdkRuntimeConfigPath $sdkDir $label
        if (-not (Test-Path $target)) {
            "-- SDK runtimeconfig ${label}: $target not found" | log
            continue
        }
        $state = if (Test-Path "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_$label.txt") { "written by sdk_runtimeconfig" } else { "SDK original" }
        try {
            $properties = (Get-Content $target -Raw | ConvertFrom-Json).runtimeOptions.configProperties | ConvertTo-Json -Compress -Depth 5
        } catch {
            $properties = "unreadable"
        }
        "-- SDK runtimeconfig ${label}: $state, $target sha256=$((Get-FileHash $target -Algorithm SHA256).Hash) last written $((Get-Item $target).LastWriteTimeUtc.ToString('o')); configProperties=$(if ($properties) { $properties } else { '{}' })" | log
    }
}

# MSBuild.exe and VBCSCompiler.exe processes of the SDK (Id, Name, StartUtc), taken just before the timed build for the check that
# every process that ran it started after the runtimeconfig.json it read was last written.
function getSdkBuildProcessStarts {
    param([string]$sdkDir)
    $images = @((Join-Path $sdkDir "MSBuild.exe"), (Join-Path $sdkDir "Roslyn\bincore\VBCSCompiler.exe"))
    $result = @()
    foreach ($p in @(Get-Process -Name MSBuild, VBCSCompiler -ErrorAction SilentlyContinue)) {
        try {
            if ($images -contains $p.Path) { $result += [pscustomobject]@{ Id = $p.Id; Name = $p.ProcessName; StartUtc = $p.StartTime.ToUniversalTime() } }
        } catch {
            # exited
        }
    }
    return $result
}

function addThreadSummaryType {
    if ("HoblThreadSummary" -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class HoblThreadSummary
{
    [StructLayout(LayoutKind.Sequential)]
    struct GROUP_AFFINITY { public UIntPtr Mask; public ushort Group, Reserved0, Reserved1, Reserved2; }

    const int THREAD_QUERY_LIMITED_INFORMATION = 0x0800;
    [DllImport("kernel32.dll")] static extern IntPtr OpenThread(int access, bool inherit, int threadId);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")] static extern int GetThreadDescription(IntPtr thread, out IntPtr description);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("kernel32.dll")] static extern bool GetThreadGroupAffinity(IntPtr thread, out GROUP_AFFINITY affinity);

    // Per thread description that starts with ".NET " (threads named by the .NET runtime): { threads, threads bound to a single
    // CPU }; "*" = all threads of the process. Null if the process is gone.
    public static Dictionary<string, int[]> Get(int pid)
    {
        var result = new Dictionary<string, int[]>(StringComparer.Ordinal);
        try
        {
            using (Process process = Process.GetProcessById(pid))
            {
                foreach (ProcessThread thread in process.Threads)
                {
                    string name = null;
                    bool oneCpu = false;
                    IntPtr handle = OpenThread(THREAD_QUERY_LIMITED_INFORMATION, false, thread.Id);
                    if (handle != IntPtr.Zero)
                    {
                        IntPtr description;
                        if (GetThreadDescription(handle, out description) >= 0 && description != IntPtr.Zero)
                        {
                            name = Marshal.PtrToStringUni(description);
                            LocalFree(description);
                        }
                        GROUP_AFFINITY affinity;
                        if (GetThreadGroupAffinity(handle, out affinity))
                        {
                            ulong mask = affinity.Mask.ToUInt64();
                            oneCpu = mask != 0 && (mask & (mask - 1)) == 0;
                        }
                        CloseHandle(handle);
                    }
                    Count(result, "*", oneCpu);
                    if (name != null && name.StartsWith(".NET ", StringComparison.Ordinal)) Count(result, name, oneCpu);
                }
            }
        }
        catch (ArgumentException) { return null; }
        catch (InvalidOperationException) { return null; }
        return result;
    }

    static void Count(Dictionary<string, int[]> counts, string key, bool oneCpu)
    {
        int[] value;
        if (!counts.TryGetValue(key, out value)) counts[key] = value = new int[2];
        value[0]++;
        if (oneCpu) value[1]++;
    }
}
'@
}

# "threads <n>, <.NET thread name> <n> [<k> bound to one CPU], ..." for one process; for several the totals with the range per
# process. Only the GC and thread pool threads (.NET Server GC, .NET BGC, .NET TP *).
function formatThreadSummary {
    param([object[]]$summaries)
    $names = @($summaries | ForEach-Object { $_.Keys } | Where-Object { $_ -match '^\.NET (Server GC|BGC|TP )' } | Sort-Object -Unique)
    $parts = foreach ($name in @("*") + $names) {
        $counts = @($summaries | ForEach-Object { if ($_.ContainsKey($name)) { $_[$name][0] } else { 0 } })
        $bound = ($summaries | ForEach-Object { if ($_.ContainsKey($name)) { $_[$name][1] } else { 0 } } | Measure-Object -Sum).Sum
        $text = "$(if ($name -eq '*') { 'threads' } else { $name }) $(($counts | Measure-Object -Sum).Sum)"
        if ($summaries.Count -gt 1) { $text += " ($(($counts | Measure-Object -Minimum).Minimum)-$(($counts | Measure-Object -Maximum).Maximum) per process)" }
        if ($name -ne "*" -and $bound -gt 0) { $text += " [$bound bound to one CPU]" }
        $text
    }
    return $parts -join ", "
}

# After the timed build: logs which MSBuild and compiler server processes ran it, when they started compared with the last write
# of the runtimeconfig.json they read, and their .NET runtime threads by thread description (".NET Server GC" = one per server GC
# heap, bound to one CPU each unless System.GC.NoAffinitize; ".NET TP Worker" = portable thread pool workers, none with
# UseWindowsThreadPool). Returns $false if a process alive at the start or the end of the build started before its file was
# last written, i.e. may run with other settings.
function logSdkRuntimeConfigEvidence {
    param([string]$sdkDir, [object[]]$before)
    # Last write of each file: its timestamp, or the write time recorded in the state file if that is later.
    $written = @{}
    foreach ($label in "msbuild", "vbcs") {
        $file = getSdkRuntimeConfigPath $sdkDir $label
        $time = if (Test-Path $file) { (Get-Item $file).LastWriteTimeUtc } else { [DateTime]::MinValue }
        $stateFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_$label.txt"
        $recorded = if (Test-Path $stateFile) { ((Get-Content $stateFile -Raw).Trim() -split "`t")[3] } else { $null }
        $recordedUtc = [DateTime]::MinValue
        if ($recorded -and [DateTime]::TryParse($recorded, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$recordedUtc)) {
            $recordedUtc = $recordedUtc.ToUniversalTime()
            if ($recordedUtc -gt $time) { $time = $recordedUtc }
        }
        $written[$(if ($label -eq "msbuild") { "MSBuild" } else { "VBCSCompiler" })] = $time
    }
    $images = @((Join-Path $sdkDir "MSBuild.exe"), (Join-Path $sdkDir "Roslyn\bincore\VBCSCompiler.exe"))
    $after = @(Get-CimInstance Win32_Process -Filter "Name='MSBuild.exe' OR Name='VBCSCompiler.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $images -contains $_.ExecutablePath } | ForEach-Object {
            $role = if ($_.Name -eq "VBCSCompiler.exe") { "compiler server" } elseif ($_.CommandLine -match '/nodemode:8') { "MSBuild server" } elseif ($_.CommandLine -match '/nodemode:1\b') { "worker node" } else { "other MSBuild" }
            [pscustomobject]@{ Id = [int]$_.ProcessId; Name = $_.Name -replace '\.exe$', ''; Role = $role; StartUtc = $_.CreationDate.ToUniversalTime()
                Pipe = if ($_.CommandLine -match '-pipename:([^"\s]+)') { $Matches[1] } else { "" } }
        })
    $before = @($before | Where-Object { $_ })
    $all = @($after) + @($before | Where-Object { $_.Id -notin $after.Id })
    $late = @($all | Where-Object { $_.StartUtc -lt $written[$_.Name] })
    $ranges = @(foreach ($role in "MSBuild server", "worker node", "other MSBuild", "compiler server") {
        $group = @($after | Where-Object { $_.Role -eq $role } | Sort-Object StartUtc)
        if ($group.Count -gt 0) { "$($group.Count) $role(s) started $($group[0].StartUtc.ToString('HH:mm:ss.fff'))-$($group[-1].StartUtc.ToString('HH:mm:ss.fff'))Z" }
    })
    "-- sdk_runtimeconfig evidence: MSBuild.runtimeconfig.json last written $($written.MSBuild.ToString('o')), VBCSCompiler.runtimeconfig.json last written $($written.VBCSCompiler.ToString('o')); alive after the build: $(if ($ranges.Count -gt 0) { $ranges -join ', ' } else { 'none' }); alive at build start: $($before.Count); started before their runtimeconfig.json was last written: $($late.Count) of $($all.Count)" | log
    try {
        addThreadSummaryType
        foreach ($role in "MSBuild server", "worker node", "other MSBuild") {
            $group = @($after | Where-Object { $_.Role -eq $role })
            $summaries = @($group | ForEach-Object { [HoblThreadSummary]::Get($_.Id) } | Where-Object { $_ })
            if ($summaries.Count -gt 0) { "-- sdk_runtimeconfig threads: $($group.Count) $role(s) (PID $($group.Id -join ' ')): $(formatThreadSummary $summaries)" | log }
        }
        foreach ($p in @($after | Where-Object { $_.Role -eq "compiler server" })) {
            $summary = [HoblThreadSummary]::Get($p.Id)
            if ($summary) { "-- sdk_runtimeconfig threads: compiler server PID $($p.Id) ($($p.Pipe)): $(formatThreadSummary @($summary))" | log }
        }
    } catch {
        "-- sdk_runtimeconfig threads: not available ($($_.Exception.Message -replace 'Exception', 'error'))" | log
    }
    foreach ($p in $late) {
        " ERROR - $($p.Name) PID $($p.Id) started $($p.StartUtc.ToString('o')), before its runtimeconfig.json was last written ($($written[$p.Name].ToString('o')))" | log
    }
    return $late.Count -eq 0
}

# -cscYield patches the CoreCompile target in the SDK's Roslyn\Microsoft.CSharp.Core.targets so that the Csc task yields its
# MSBuild node while compiling and the node can build other projects meanwhile. SDK 11 defines
# $(YieldDuringToolExecution)=true in Microsoft.Common.CurrentVersion.targets, but no task passes it.
#   attribute: YieldDuringToolExecution="true" on the Csc task. ToolTask only yields while it waits for a tool process that
#              it started (HandleToolNotifications), so this yields for csc.exe fallback processes but not while a
#              compilation runs in the compiler server (VBCSCompiler), i.e. normally never.
#   task:      the same attribute on HoblYieldingCsc (csc_yield\HoblYieldingCsc.dll, copied next to the targets file), a Csc
#              subclass that yields around its whole ExecuteTool, including the compiler server request.
# The original file is backed up here, and "<target>`t<original sha256>" is recorded in the state file so it can be
# restored by the next run without -cscYield or by the teardown script.
$cscYieldStateFile = "$scriptDrive\hobl_bin\net_aspire_csc_yield.txt"
$cscYieldBackupFile = "$scriptDrive\hobl_bin\net_aspire_csc_yield_original.targets"
$cscYieldTaskFile = "$PSScriptRoot\csc_yield\HoblYieldingCsc.dll"

# Returns the targets text patched for mode "attribute" or "task"; throws unless it has exactly one <Csc> task.
function getCscYieldTargets {
    param([string]$text, [string]$mode)
    $cscTasks = [regex]::Matches($text, '<Csc\b').Count
    if ($cscTasks -ne 1) { throw "expected exactly one <Csc> task, found $cscTasks" }
    if ($text -match 'YieldDuringToolExecution|HoblYieldingCsc') { throw "it already contains YieldDuringToolExecution or HoblYieldingCsc" }
    if ($mode -eq "attribute") {
        return ([regex]'<Csc\b').Replace($text, '<Csc YieldDuringToolExecution="true"', 1)
    }
    $import = '<Import Project="Microsoft.Managed.Core.targets"/>'
    $at = $text.IndexOf($import)
    if ($at -lt 0 -or $text.IndexOf($import, $at + 1) -ge 0 -or [regex]::Matches($text, '</Csc>').Count -ne 1) {
        throw "expected one $import and one </Csc>"
    }
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $text = $text.Insert($at + $import.Length, "$newline  <UsingTask TaskName=`"Hobl.NetAspire.HoblYieldingCsc`" AssemblyFile=`"`$(MSBuildThisFileDirectory)HoblYieldingCsc.dll`" />")
    $text = ([regex]'<Csc\b').Replace($text, '<HoblYieldingCsc YieldDuringToolExecution="true"', 1)
    return $text.Replace('</Csc>', '</HoblYieldingCsc>')
}

# Returns the -cscYield mode in effect: "" (no patch), "attribute", "task", or "unknown" (changed in another way).
function getCscYieldMode {
    param([string]$target)
    $text = Get-Content $target -Raw
    $csc = [regex]::Matches($text, '<Csc\b').Count
    $yieldingCsc = [regex]::Matches($text, '<HoblYieldingCsc\b').Count
    $attribute = [regex]::Matches($text, 'YieldDuringToolExecution').Count
    $usingTask = [regex]::Matches($text, '<UsingTask TaskName="Hobl.NetAspire.HoblYieldingCsc"').Count
    if ($csc -eq 1 -and $yieldingCsc + $attribute + $usingTask -eq 0) { return "" }
    if ($csc -eq 1 -and $attribute -eq 1 -and $yieldingCsc + $usingTask -eq 0 -and $text.Contains('<Csc YieldDuringToolExecution="true"')) { return "attribute" }
    if ($csc -eq 0 -and $yieldingCsc -eq 1 -and $attribute -eq 1 -and $usingTask -eq 1 -and $text.Contains('<HoblYieldingCsc YieldDuringToolExecution="true"')) { return "task" }
    return "unknown"
}

function restoreCscYield {
    if (-not (Test-Path $cscYieldStateFile)) { return }
    $target, $originalHash = (Get-Content $cscYieldStateFile -Raw).Trim() -split "`t"
    "-- Restoring the SDK's original Microsoft.CSharp.Core.targets (restarting build servers): $target" | log
    shutdownBuildServers
    try {
        Copy-Item $cscYieldBackupFile $target -Force -ErrorAction Stop
    } catch {
        " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
        return
    }
    if ((Get-FileHash $target -Algorithm SHA256).Hash -ne $originalHash) {
        " ERROR - Restored Microsoft.CSharp.Core.targets does not match the original hash: $target" | log
        return
    }
    $taskDll = Join-Path (Split-Path $target -Parent) "HoblYieldingCsc.dll"
    for ($i = 0; Test-Path $taskDll; $i++) {
        # MSBuild processes that loaded it may still be exiting.
        try {
            Remove-Item $taskDll -Force -ErrorAction Stop
        } catch {
            if ($i -ge 20) {
                " ERROR - Failed to remove $taskDll : $($_.Exception.Message)" | log
                return
            }
            Start-Sleep -Milliseconds 500
        }
    }
    Remove-Item $cscYieldStateFile, $cscYieldBackupFile -Force
}

function applyCscYield {
    param([string]$target, [string]$mode)
    if (-not (Test-Path $target)) {
        " ERROR - Microsoft.CSharp.Core.targets not found in the SDK: $target" | log
        Exit 1
    }
    $taskDll = Join-Path (Split-Path $target -Parent) "HoblYieldingCsc.dll"
    if ($mode -eq "task" -and -not (Test-Path $cscYieldTaskFile)) {
        " ERROR - HoblYieldingCsc.dll not found: $cscYieldTaskFile" | log
        Exit 1
    }
    if (Test-Path $cscYieldStateFile) {
        $recordedTarget, $originalHash = (Get-Content $cscYieldStateFile -Raw).Trim() -split "`t"
        $current = if ($recordedTarget -eq $target) { getCscYieldMode $target } else { "other SDK" }
        if ($current -eq $mode -and ($mode -ne "task" -or ((Test-Path $taskDll) -and
                (Get-FileHash $taskDll -Algorithm SHA256).Hash -eq (Get-FileHash $cscYieldTaskFile -Algorithm SHA256).Hash))) {
            # Patched by an earlier loop, which restarted the build servers.
            return
        }
        if ($current -in "other SDK", "attribute", "task") {
            # Patched for another SDK or mode: put the original back first.
            restoreCscYield
        } elseif ((Get-FileHash $target -Algorithm SHA256).Hash -eq $originalHash) {
            # The original was put back outside of net_aspire: patch it again.
            Remove-Item $cscYieldStateFile, $cscYieldBackupFile -Force
        } else {
            " ERROR - $target changed since net_aspire patched it (SDK repaired or updated?); not restoring the stale backup $cscYieldBackupFile" | log
            Exit 1
        }
        if (Test-Path $cscYieldStateFile) {
            " ERROR - Could not restore the Microsoft.CSharp.Core.targets recorded in $cscYieldStateFile" | log
            Exit 1
        }
    }
    try {
        $patched = getCscYieldTargets ([IO.File]::ReadAllText($target)) $mode
    } catch {
        " ERROR - -cscYield cannot patch $target : $($_.Exception.Message)" | log
        Exit 1
    }
    "-- Patching the Csc task to yield its MSBuild node while compiling ($mode, restarting build servers): $target" | log
    shutdownBuildServers
    # Record before patching so an interrupted run can still be restored.
    try {
        Copy-Item $target $cscYieldBackupFile -Force -ErrorAction Stop
    } catch {
        " ERROR - Failed to back up $target : $($_.Exception.Message)" | log
        Exit 1
    }
    Set-Content -Path $cscYieldStateFile -Value "$target`t$((Get-FileHash $target -Algorithm SHA256).Hash)" -Encoding utf8 -NoNewline
    try {
        if ($mode -eq "task") {
            Copy-Item $cscYieldTaskFile $taskDll -Force -ErrorAction Stop
        }
        $bytes = [IO.File]::ReadAllBytes($target)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        [IO.File]::WriteAllText($target, $patched, [Text.UTF8Encoding]::new($bom))
        $xml = [xml](Get-Content $target -Raw)
        $taskName = if ($mode -eq "task") { "HoblYieldingCsc" } else { "Csc" }
        $tasks = @($xml.GetElementsByTagName($taskName))
        if ($tasks.Count -ne 1 -or $tasks[0].GetAttribute('YieldDuringToolExecution') -ne 'true' -or (getCscYieldMode $target) -ne $mode) {
            throw "the patched file has no <$taskName YieldDuringToolExecution=`"true`"> task"
        }
    } catch {
        " ERROR - Failed to patch $target : $($_.Exception.Message)" | log
        restoreCscYield
        Exit 1
    }
}

# -vbcsPriority / -msbuildPriority: while the timed build runs, a background thread polls the process list every 50 ms
# (EnumProcesses plus a look at new PIDs only: 1-2 ms per poll during a build, where one Get-Process call costs over 10 ms)
# and sets the priority class of each new matching process once. A priority class above Normal is not inherited by child
# processes, so the worker nodes that a raised MSBuild server starts are handled one by one. Only executables under the
# active dotnet install are matched.
function addPriorityWatcherType {
    if ('HoblPriorityWatcher' -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public sealed class HoblPriorityWatcher
{
    public sealed class Rule { public string Label, ImageName, Priority; public int ParentPid; }
    public sealed class Change { public string Label, Before, Error; public int Pid; }

    const int PROCESS_SET_INFORMATION = 0x0200, PROCESS_QUERY_LIMITED_INFORMATION = 0x1000, STILL_ACTIVE = 259;
    [DllImport("psapi.dll")] static extern bool EnumProcesses([Out] int[] ids, int size, out int needed);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageNameW(IntPtr handle, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr handle, out int code);
    [DllImport("kernel32.dll")] static extern int GetPriorityClass(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetPriorityClass(IntPtr handle, int priorityClass);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr handle, int infoClass, [Out] IntPtr[] info, int size, out int returned);

    static readonly string[] ClassNames = { "Idle", "BelowNormal", "Normal", "AboveNormal", "High", "RealTime" };
    static readonly int[] ClassValues = { 0x40, 0x4000, 0x20, 0x8000, 0x80, 0x100 };

    public readonly List<Rule> Rules = new List<Rule>();
    public int Polls;
    public double FirstPollMs, TotalPollMs, MaxPollMs;
    readonly string _pathPrefix;
    readonly int _intervalMs;
    readonly List<Change> _changes = new List<Change>();
    readonly HashSet<int> _seen = new HashSet<int>(), _current = new HashSet<int>();
    readonly ManualResetEvent _stop = new ManualResetEvent(false);
    int[] _ids = new int[4096];
    Thread _thread;

    public HoblPriorityWatcher(string pathPrefix, int intervalMs)
    {
        _pathPrefix = pathPrefix.TrimEnd('\\') + "\\";
        _intervalMs = intervalMs;
    }

    // parentPid != 0: only direct child processes of that process.
    public void AddRule(string label, string imageName, string priority, int parentPid)
    {
        ClassValue(priority);
        Rules.Add(new Rule { Label = label, ImageName = imageName, Priority = priority, ParentPid = parentPid });
    }

    public List<Change> Changes { get { lock (_changes) { return new List<Change>(_changes); } } }

    public void Start()
    {
        FirstPollMs = Poll(); // processes that already exist are handled before the build starts
        _thread = new Thread(() =>
        {
            while (!_stop.WaitOne(_intervalMs))
            {
                double ms = Poll();
                Polls++;
                TotalPollMs += ms;
                if (ms > MaxPollMs) MaxPollMs = ms;
            }
        });
        _thread.IsBackground = true;
        _thread.Priority = ThreadPriority.AboveNormal;
        _thread.Start();
    }

    public void Stop()
    {
        _stop.Set();
        if (_thread != null) _thread.Join();
    }

    // Priority class of a running process, or null if it has exited.
    public static string CurrentPriority(int pid)
    {
        IntPtr handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (handle == IntPtr.Zero) return null;
        try
        {
            int code;
            return GetExitCodeProcess(handle, out code) && code == STILL_ACTIVE ? ClassName(GetPriorityClass(handle)) : null;
        }
        finally { CloseHandle(handle); }
    }

    // Returns the time taken in ms.
    double Poll()
    {
        var watch = Stopwatch.StartNew();
        int needed;
        while (true)
        {
            if (!EnumProcesses(_ids, _ids.Length * 4, out needed)) return watch.Elapsed.TotalMilliseconds;
            if (needed < _ids.Length * 4) break;
            _ids = new int[_ids.Length * 2];
        }
        _current.Clear();
        for (int i = 0; i < needed / 4; i++)
        {
            _current.Add(_ids[i]);
            if (_seen.Add(_ids[i])) Check(_ids[i]);
        }
        _seen.IntersectWith(_current); // forget exited processes, so that a reused PID is checked again
        return watch.Elapsed.TotalMilliseconds;
    }

    void Check(int pid)
    {
        IntPtr handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (handle == IntPtr.Zero) return; // exited, or a system or other user's process
        try
        {
            var path = new StringBuilder(1024);
            int size = path.Capacity;
            if (!QueryFullProcessImageNameW(handle, 0, path, ref size)) return;
            string image = path.ToString();
            if (!image.StartsWith(_pathPrefix, StringComparison.OrdinalIgnoreCase)) return;
            string name = Path.GetFileName(image);
            foreach (var rule in Rules)
            {
                if (!string.Equals(name, rule.ImageName, StringComparison.OrdinalIgnoreCase)) continue;
                if (rule.ParentPid != 0 && ParentPid(handle) != rule.ParentPid) continue;
                Apply(rule, pid);
                return;
            }
        }
        finally { CloseHandle(handle); }
    }

    void Apply(Rule rule, int pid)
    {
        var change = new Change { Label = rule.Label, Pid = pid };
        IntPtr handle = OpenProcess(PROCESS_SET_INFORMATION | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (handle == IntPtr.Zero)
        {
            change.Error = "OpenProcess error " + Marshal.GetLastWin32Error();
        }
        else
        {
            change.Before = ClassName(GetPriorityClass(handle));
            if (!SetPriorityClass(handle, ClassValue(rule.Priority))) change.Error = "SetPriorityClass error " + Marshal.GetLastWin32Error();
            CloseHandle(handle);
        }
        lock (_changes) { _changes.Add(change); }
    }

    static int ParentPid(IntPtr handle)
    {
        var info = new IntPtr[6]; // PROCESS_BASIC_INFORMATION
        int returned;
        return NtQueryInformationProcess(handle, 0, info, IntPtr.Size * info.Length, out returned) == 0 ? (int)info[5].ToInt64() : -1;
    }

    static string ClassName(int value)
    {
        int i = Array.IndexOf(ClassValues, value);
        return i < 0 ? "0x" + value.ToString("x") : ClassNames[i];
    }

    static int ClassValue(string name)
    {
        int i = Array.FindIndex(ClassNames, n => string.Equals(n, name, StringComparison.OrdinalIgnoreCase));
        if (i < 0) throw new ArgumentException("Unknown priority class " + name);
        return ClassValues[i];
    }
}
'@
}

# rules: @{ Label; Image (e.g. MSBuild.exe); Priority (a ProcessPriorityClass name); ParentPid (optional) }
function startPriorityWatcher {
    param([hashtable[]]$rules, [string]$pathPrefix)
    try {
        addPriorityWatcherType
        $watcher = [HoblPriorityWatcher]::new($pathPrefix, 50)
        foreach ($rule in $rules) { $watcher.AddRule($rule.Label, $rule.Image, $rule.Priority, [int]$rule.ParentPid) }
        $watcher.Start()
    } catch {
        " ERROR - Could not start the process priority watcher: $($_.Exception.Message)" | log
        Exit 1
    }
    "-- Process priority watcher started (every 50 ms, executables under $pathPrefix): $(($rules | ForEach-Object { "$($_.Label) -> $($_.Priority)" }) -join ', ')" | log
    return $watcher
}

# Stops the watcher and logs one evidence line per rule.
function stopPriorityWatcher {
    param($watcher)
    $watcher.Stop()
    $changes = $watcher.Changes
    foreach ($rule in $watcher.Rules) {
        $handled = @($changes | Where-Object { $_.Label -eq $rule.Label -and -not $_.Error })
        $failed = @($changes | Where-Object { $_.Label -eq $rule.Label -and $_.Error })
        $line = "-- Process priority: $($rule.Label) -> $($rule.Priority) for $($handled.Count) process(es)"
        if ($handled.Count -gt 0) {
            $already = @($handled | Where-Object { $_.Before -eq $rule.Priority }).Count
            $running = @($handled | ForEach-Object { [HoblPriorityWatcher]::CurrentPriority($_.Pid) } | Where-Object { $_ })
            $line += " (PIDs $($handled.Pid -join ' '); $already already $($rule.Priority)); after build $($running.Count) still running"
            $line += ", $(@($running | Where-Object { $_ -eq $rule.Priority }).Count) of them at $($rule.Priority)"
        }
        if ($failed.Count -gt 0) { $line += "; failed for $(($failed | ForEach-Object { "$($_.Pid) ($($_.Error))" }) -join ', ')" }
        $line | log
    }
    "-- Process priority watcher stopped: first poll $([math]::Round($watcher.FirstPollMs, 1)) ms, then $($watcher.Polls) polls, avg $([math]::Round($watcher.TotalPollMs / [math]::Max(1, $watcher.Polls), 3)) ms, max $([math]::Round($watcher.MaxPollMs, 3)) ms" | log
}

# Puts processes of the active dotnet install that an earlier run left at another priority class back to Normal.
function resetProcessPriority {
    param([string]$name, [string]$pathPrefix)
    $reset = @()
    foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
        try {
            if ($p.PriorityClass -ne 'Normal' -and $p.Path -and $p.Path.StartsWith($pathPrefix.TrimEnd('\') + '\', 'OrdinalIgnoreCase')) {
                $before = $p.PriorityClass
                $p.PriorityClass = 'Normal'
                $reset += "$($p.Id) ($before)"
            }
        } catch {
            "   Could not check or reset the priority class of $name process $($p.Id): $($_.Exception.Message)" | log
        }
    }
    if ($reset.Count -gt 0) { "-- Process priority: reset $($reset.Count) $name process(es) left by an earlier run to Normal: $($reset -join ', ')" | log }
}

# CPU time of the whole machine during the timed build, by process role (-cpuAccountLoop): cpu_account\cpu-account.dll
# (same IL as on macOS) takes every process's CPU time at the start, once per second and at the end (MSBuild nodes and
# compiler servers reused from earlier loops count from the start), and the system-wide busy time from GetSystemTimes,
# which also covers processes that start and exit between two polls. Writes hobl_data\cpu_account\loop<N>.*.
function startCpuAccount {
    $dll = "$PSScriptRoot\cpu_account\cpu-account.dll"
    if (-not (Test-Path $dll)) {
        " ERROR - CPU accounting tool not found: $dll" | log
        check(1)
    }
    $outDir = "$scriptDrive\hobl_data\cpu_account"
    New-Item -ItemType Directory -Force $outDir | Out-Null
    $account = @{
        Prefix = "$outDir\loop$cpuAccountLoop"
        StopFile = "$scriptDrive\hobl_bin\net_aspire_cpu_account.stop"
        ReadyFile = "$scriptDrive\hobl_bin\net_aspire_cpu_account.ready"
    }
    Remove-Item $account.StopFile, $account.ReadyFile -Force -ErrorAction SilentlyContinue
    $toolArgs = @("`"$dll`"", "run", "`"$($account.Prefix)`"", "--stop-file", "`"$($account.StopFile)`"", "--ready-file",
        "`"$($account.ReadyFile)`"", "--parent-pid", $PID, "--loop", $cpuAccountLoop)
    $account.Process = Start-Process -FilePath $dotnetCmd.Source -ArgumentList $toolArgs -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$($account.Prefix).log" -RedirectStandardError "$($account.Prefix).err.log"
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path $account.ReadyFile) -and -not $account.Process.HasExited -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    if (-not (Test-Path $account.ReadyFile)) {
        " ERROR - CPU accounting did not start: $((Get-Content "$($account.Prefix).log", "$($account.Prefix).err.log" -ErrorAction SilentlyContinue) -join ' ')" | log
        Stop-Process -Id $account.Process.Id -Force -ErrorAction SilentlyContinue
        check(1)
    }
    "-- cpu_account: loop $cpuAccountLoop, CPU time by process role during the build (pid $($account.Process.Id))" | log
    return $account
}

# Returns $false if the tool wrote no results (the run fails after the build's own checks).
function stopCpuAccount {
    param($account)
    New-Item -ItemType File -Force $account.StopFile | Out-Null
    if (-not $account.Process.WaitForExit(120000)) {
        Stop-Process -Id $account.Process.Id -Force -ErrorAction SilentlyContinue
    }
    Remove-Item $account.StopFile, $account.ReadyFile -Force -ErrorAction SilentlyContinue
    "-- cpu_account: loop $cpuAccountLoop results in $($account.Prefix).json, .csv, _processes.csv, _samples.csv" | log
    Get-Content "$($account.Prefix).log", "$($account.Prefix).err.log" -ErrorAction SilentlyContinue | ForEach-Object { "   $_" | log }
    if (-not (Test-Path "$($account.Prefix).json")) {
        " ERROR - CPU accounting wrote no results" | log
        return $false
    }
    return $true
}

# -illinkAnalyzers: the ILLink Roslyn analyzers, i.e. the trim, AOT and single-file analyzers in ILLink.RoslynAnalyzer.dll
# (next to ILLink.CodeFixProvider.dll in analyzers\dotnet\cs of the Microsoft.NET.ILLink.Tasks package, which the SDK
# references implicitly in IsAotCompatible, IsTrimmable and PublishAot projects, one version per target framework: SDK
# 11.0.100 uses 11.0.0 for net11.0 and 10.0.15 for net10.0).
#   off: illink_analyzers_off.targets (CustomAfterDirectoryBuildTargets) removes them from the Analyzer items of every
#        project, so no compilation loads or runs them; restore and everything else stay unchanged.
#   new: after the restore, both files of every Microsoft.NET.ILLink.Tasks package in the build's assets files are replaced
#        in the NuGet global packages folder by illink_analyzer\ (an official .NET 12 build containing dotnet/runtime#134732
#        and #134594, see illink_analyzer\PROVENANCE.txt). Each original is backed up to hobl_bin\net_aspire_illink_analyzer\
#        and "<target>`t<original sha256>`t<backup>" is recorded in the state file before it is replaced, so the next run
#        without -illinkAnalyzers new and the teardown script restore it (hash-checked; the package's .nupkg, which NuGet
#        keeps in the package folder, is the fallback source).
# Compiler servers keep analyzer assemblies loaded, so the build servers are restarted whenever the files change.
$illinkStateFile = "$scriptDrive\hobl_bin\net_aspire_illink_analyzer.txt"
$illinkBackupDir = "$scriptDrive\hobl_bin\net_aspire_illink_analyzer"
$illinkNewDir = "$PSScriptRoot\illink_analyzer"
$illinkFiles = @("ILLink.RoslynAnalyzer.dll", "ILLink.CodeFixProvider.dll")
# Evidence project: IsAotCompatible via src\Components\Directory.Build.props, built for net10.0 and net11.0.
$illinkProbeProject = "src\Components\Aspire.Npgsql\Aspire.Npgsql.csproj"

function getIllinkState {
    if (-not (Test-Path $illinkStateFile)) { return @() }
    return @(Get-Content $illinkStateFile | Where-Object { $_ } | ForEach-Object {
        $target, $hash, $backup = $_ -split "`t"
        [pscustomobject]@{ Target = $target; Hash = $hash; Backup = $backup }
    })
}

# SHA256 of the package's own copy of an analyzer file (NuGet keeps <id>.<version>.nupkg in the package folder), extracted
# to $extractTo if given; $null if there is no .nupkg or no such entry.
function getIllinkPackageOriginal {
    param([string]$target, [string]$extractTo = "")
    $packageDir = [IO.Path]::GetFullPath([IO.Path]::Combine($target, "..\..\..\.."))
    $nupkg = @(Get-ChildItem -LiteralPath $packageDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq ".nupkg" })
    if ($nupkg.Count -ne 1) { return $null }
    $zip = $null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($nupkg[0].FullName)
        $entry = $zip.GetEntry("analyzers/dotnet/cs/$([IO.Path]::GetFileName($target))")
        if (-not $entry) { return $null }
        if ($extractTo) {
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $extractTo, $true)
            return (Get-FileHash -LiteralPath $extractTo -Algorithm SHA256).Hash
        }
        $stream = $entry.Open()
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace("-", "") } finally { $sha.Dispose(); $stream.Dispose() }
    } catch {
        return $null
    } finally {
        if ($zip) { $zip.Dispose() }
    }
}

# Package folders of every Microsoft.NET.ILLink.Tasks version in the given project.assets.json files, located as
# ResolvePackageAssets locates them: the library's path under the first of the file's packageFolders that has it.
function getIllinkPackageDirs {
    param([string[]]$assetsFiles)
    Add-Type -AssemblyName System.Text.Json
    $dirs = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $assetsFiles) {
        $text = [IO.File]::ReadAllText($file)
        if ($text.IndexOf('"Microsoft.NET.ILLink.Tasks/', [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $doc = [Text.Json.JsonDocument]::Parse($text)
        try {
            $folders = @($doc.RootElement.GetProperty("packageFolders").EnumerateObject() | ForEach-Object { $_.Name })
            $libraries = $doc.RootElement.GetProperty("libraries")
            # Library keys are "<id>/<version>"; look them up directly instead of enumerating every library.
            $keys = @([regex]::Matches($text, '"(Microsoft\.NET\.ILLink\.Tasks/[^"]+)"\s*:', 'IgnoreCase') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            foreach ($key in $keys) {
                $path = $libraries.GetProperty($key).GetProperty("path").GetString() -replace '/', '\'
                $dir = $folders | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $_ $path)) } |
                    Where-Object { Test-Path (Join-Path $_ "analyzers\dotnet\cs\$($illinkFiles[0])") } | Select-Object -First 1
                if (-not $dir) { throw "$key of $file is not in its packageFolders ($($folders -join '; '))" }
                [void]$dirs.Add($dir)
            }
        } finally {
            $doc.Dispose()
        }
    }
    return @($dirs)
}

# Restores the original analyzer files recorded in the state file (hash-checked) and restarts the build servers first.
# Returns $false if any could not be restored; the state file then stays, so the next run or teardown tries again.
function restoreIllinkAnalyzers {
    $entries = @(getIllinkState)
    if ($entries.Count -eq 0) {
        Remove-Item $illinkStateFile -Force -ErrorAction SilentlyContinue
        return $true
    }
    "-- Restoring $($entries.Count) original ILLink analyzer file(s) (restarting build servers): $(($entries | ForEach-Object { $_.Target }) -join '; ')" | log
    shutdownBuildServers
    $failed = $false
    foreach ($e in $entries) {
        try {
            if ((Test-Path $e.Target) -and (Get-FileHash $e.Target -Algorithm SHA256).Hash -eq $e.Hash) { continue }
            $packageDir = [IO.Path]::GetFullPath([IO.Path]::Combine($e.Target, "..\..\..\.."))
            if (-not (Test-Path (Join-Path $packageDir ".nupkg.metadata")) -and -not (Test-Path (Join-Path $packageDir "*.nupkg.sha512"))) {
                # The package was removed from the NuGet folder (e.g. a cleared cache); the next restore extracts the original.
                "   Package no longer installed, nothing to restore: $packageDir" | log
                continue
            }
            if ((Test-Path $e.Backup) -and (Get-FileHash $e.Backup -Algorithm SHA256).Hash -eq $e.Hash) {
                Copy-Item $e.Backup $e.Target -Force -ErrorAction Stop
            } else {
                "   Backup missing or changed, extracting the original from the package's .nupkg: $($e.Target)" | log
                getIllinkPackageOriginal $e.Target $e.Target | Out-Null
            }
            if (-not (Test-Path $e.Target) -or (Get-FileHash $e.Target -Algorithm SHA256).Hash -ne $e.Hash) {
                " ERROR - Restored ILLink analyzer file does not match the original hash $($e.Hash): $($e.Target)" | log
                $failed = $true
            }
        } catch {
            " ERROR - Failed to restore $($e.Target) : $($_.Exception.Message)" | log
            $failed = $true
        }
    }
    if ($failed) { return $false }
    Remove-Item $illinkStateFile -Force
    Remove-Item $illinkBackupDir -Recurse -Force -ErrorAction SilentlyContinue
    return $true
}

# Replaces the analyzer files in the given package folders by illink_analyzer\ (no-op where already done). Returns $false
# on failure, after putting back what it replaced.
function applyIllinkAnalyzers {
    param([string[]]$packageDirs)
    $newHashes = @{}
    foreach ($name in $illinkFiles) {
        $file = Join-Path $illinkNewDir $name
        if (-not (Test-Path $file)) {
            " ERROR - New ILLink analyzer file not found: $file" | log
            return $false
        }
        $newHashes[$name] = (Get-FileHash $file -Algorithm SHA256).Hash
    }
    $targets = @(foreach ($dir in $packageDirs) { foreach ($name in $illinkFiles) { Join-Path $dir "analyzers\dotnet\cs\$name" } })
    $state = @(getIllinkState)
    if (@($state | Where-Object { $targets -notcontains $_.Target }).Count -gt 0) {
        # Recorded by an earlier run for package folders that this build does not use (other NuGet folder or SDK).
        "-- ILLink analyzer files replaced by an earlier run are not used by this build; restoring them first" | log
        if (-not (restoreIllinkAnalyzers)) { return $false }
        $state = @()
    }
    $pending = @()
    foreach ($target in $targets) {
        if (-not (Test-Path $target)) {
            " ERROR - ILLink analyzer file not found: $target" | log
            return $false
        }
        $hash = (Get-FileHash $target -Algorithm SHA256).Hash
        $recorded = $state | Where-Object { $_.Target -eq $target } | Select-Object -First 1
        if ($hash -eq $newHashes[[IO.Path]::GetFileName($target)]) {
            if ($recorded) { continue }
            # Replaced but not recorded (state file lost): record the package's own copy as the original.
            $original = getIllinkPackageOriginal $target
            if (-not $original) {
                " ERROR - $target is already the new file, but neither the state file nor the package's .nupkg has the original" | log
                return $false
            }
            $pending += [pscustomobject]@{ Target = $target; Hash = $original; FromPackage = $true }
            continue
        }
        if ($recorded) {
            if ($hash -ne $recorded.Hash) {
                " ERROR - $target changed since net_aspire replaced it (neither the original nor the new file); not replacing it" | log
                return $false
            }
            # Put back outside of net_aspire (e.g. the package was extracted again): replace it again.
            $pending += [pscustomobject]@{ Target = $target; Hash = $hash; FromPackage = $false; Recorded = $true }
            continue
        }
        $original = getIllinkPackageOriginal $target
        if ($original -and $original -ne $hash) {
            " ERROR - $target differs from the package's own copy (changed outside net_aspire?); not replacing it" | log
            return $false
        }
        $pending += [pscustomobject]@{ Target = $target; Hash = $hash; FromPackage = $false }
    }
    if ($pending.Count -eq 0) { return $true }
    "-- Replacing $($pending.Count) ILLink analyzer file(s) by $illinkNewDir (restarting build servers)" | log
    shutdownBuildServers
    New-Item -ItemType Directory -Force $illinkBackupDir | Out-Null
    # Record before replacing so an interrupted run can still be restored.
    $index = $state.Count
    foreach ($p in @($pending | Where-Object { -not $_.Recorded })) {
        $index++
        $packageVersion = Split-Path ([IO.Path]::GetFullPath([IO.Path]::Combine($p.Target, "..\..\..\.."))) -Leaf
        $backup = Join-Path $illinkBackupDir ("{0}_{1}_{2}" -f $index, $packageVersion, (Split-Path $p.Target -Leaf))
        try {
            if ($p.FromPackage) { getIllinkPackageOriginal $p.Target $backup | Out-Null } else { Copy-Item $p.Target $backup -Force -ErrorAction Stop }
            if ((Get-FileHash $backup -Algorithm SHA256).Hash -ne $p.Hash) { throw "the backup does not match $($p.Hash)" }
        } catch {
            " ERROR - Failed to back up $($p.Target) : $($_.Exception.Message)" | log
            return $false
        }
        Add-Content -Path $illinkStateFile -Value "$($p.Target)`t$($p.Hash)`t$backup" -Encoding utf8
    }
    foreach ($p in $pending) {
        try {
            Copy-Item (Join-Path $illinkNewDir (Split-Path $p.Target -Leaf)) $p.Target -Force -ErrorAction Stop
        } catch {
            " ERROR - Failed to replace $($p.Target) : $($_.Exception.Message)" | log
            restoreIllinkAnalyzers | Out-Null
            return $false
        }
    }
    return $true
}

# Evidence: the Analyzer items that the compiler gets for $project in each of its target frameworks, after the restore:
# dotnet msbuild -t:ResolveLockFileAnalyzers -getItem:Analyzer with the build's global properties (a static evaluation
# has no NuGet analyzers). The ResolvePackageAssets cache that this writes goes to a temporary file, so that the timed
# build does the same work as without the probe. Logs one line per target framework and returns one object per ILLink
# analyzer item (TargetFramework, Path, Hash), or $null if the probe failed.
function getIllinkAnalyzerEvidence {
    param([string]$project, [string[]]$properties)
    $probe = (dotnet msbuild $project -getProperty:TargetFrameworks -getProperty:TargetFramework -nologo @properties 2>&1) -join "`n"
    try { $props = ($probe | ConvertFrom-Json).Properties } catch { $props = $null }
    $tfms = @("$($props.TargetFrameworks);$($props.TargetFramework)" -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    if ($tfms.Count -eq 0) {
        " ERROR - ILLink analyzer evidence: could not evaluate $project : $probe" | log
        return $null
    }
    $found = @()
    foreach ($tfm in $tfms) {
        $cache = Join-Path ([IO.Path]::GetTempPath()) "net_aspire_illink_probe_$tfm.assets.cache"
        $probe = (dotnet msbuild $project "-p:TargetFramework=$tfm" "-p:ProjectAssetsCacheFile=$cache" -t:ResolveLockFileAnalyzers -getItem:Analyzer -nologo @properties 2>&1) -join "`n"
        $probeExit = $LASTEXITCODE
        Remove-Item $cache -Force -ErrorAction SilentlyContinue
        try { $items = @(($probe | ConvertFrom-Json).Items.Analyzer) } catch { $items = $null }
        if ($probeExit -ne 0 -or $null -eq $items) {
            " ERROR - ILLink analyzer evidence: dotnet msbuild $project ($tfm) -t:ResolveLockFileAnalyzers -getItem:Analyzer failed: $probe" | log
            return $null
        }
        $illink = @($items | Where-Object { $_.Filename -eq "ILLink.RoslynAnalyzer" })
        if ($illink.Count -eq 0) {
            "-- ILLink analyzer evidence: $project ($tfm): no ILLink analyzer among $($items.Count) Analyzer item(s)" | log
        }
        foreach ($item in $illink) {
            $path = $item.FullPath
            $info = if (Test-Path $path) { [Diagnostics.FileVersionInfo]::GetVersionInfo($path) } else { $null }
            $hash = if ($info) { (Get-FileHash $path -Algorithm SHA256).Hash } else { "missing" }
            "-- ILLink analyzer evidence: $project ($tfm): present: $path (package $($item.NuGetPackageVersion); file version $($info.FileVersion), $($info.ProductVersion); sha256=$hash)" | log
            $found += [pscustomobject]@{ TargetFramework = $tfm; Path = $path; Hash = $hash }
        }
    }
    return , $found
}

"-- net_aspire run started" | log
Write-RunPhaseMarker "phase.run_prep.start"

# Remove exclusions and power settings left by an interrupted earlier run (no-op when none were recorded).
removeDefenderExclusions
restorePowerSettings
if ($srvopsBench -and -not $roslynLog) {
    " ERROR - -srvopsBench replays the build from its Roslyn compiler-server logs and needs -roslynLog" | log
    Exit 1
}
$etwBuildTraceStateFile = "$scriptDrive\hobl_bin\net_aspire_etw_build_trace.txt"
if ($etwBuildTrace -like "*.wprp" -and -not (Test-Path $etwBuildTrace)) {
    " ERROR - WPR profile not found: $etwBuildTrace" | log
    Exit 1
}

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

# Optional: runtime settings for the MSBuild processes or the compiler servers only, in the SDK's runtimeconfig.json files
# (experiment). Before the build servers are restarted for loop 1 and before clean/restore start new ones; later loops keep the
# files and reuse the processes. Without -sdkRuntimeConfig, restore the originals left by an earlier run.
$sdkRuntimeConfigSdkDir = Split-Path (Split-Path $roslynDir -Parent) -Parent
syncSdkRuntimeConfig -sdkDir $sdkRuntimeConfigSdkDir

# Optional: Csc yields its MSBuild node while compiling (experiment). Without -cscYield, restore the original left by an earlier run.
$cscTargets = Join-Path (Split-Path $roslynDir -Parent) "Microsoft.CSharp.Core.targets"
if ($cscYield) {
    applyCscYield -target $cscTargets -mode $cscYield
} else {
    restoreCscYield
}
if (Test-Path $cscTargets) {
    $cscYieldMode = getCscYieldMode $cscTargets
    if ($cscYieldMode -ne $cscYield) {
        " ERROR - Microsoft.CSharp.Core.targets has csc yield patch '$cscYieldMode' instead of '$cscYield': $cscTargets" | log
        Exit 1
    }
    $cscYieldState = switch ($cscYieldMode) {
        "attribute" { 'Csc YieldDuringToolExecution="true" (csc_yield=1)' }
        "task" { "HoblYieldingCsc YieldDuringToolExecution=`"true`" (csc_yield=2, HoblYieldingCsc.dll sha256=$((Get-FileHash (Join-Path (Split-Path $cscTargets -Parent) 'HoblYieldingCsc.dll') -Algorithm SHA256).Hash))" }
        default { "SDK original" }
    }
    "-- Microsoft.CSharp.Core.targets: $cscYieldState sha256=$((Get-FileHash $cscTargets -Algorithm SHA256).Hash)" | log
}

# Optional: process priorities for the timed build (experiment). Without them, put back processes that an earlier run
# left changed (normally the first loop of each row restarts them anyway).
$dotnetRoot = Split-Path $dotnetCmd.Source -Parent
if (-not $vbcsPriority) { resetProcessPriority -name VBCSCompiler -pathPrefix $dotnetRoot }
if (-not $msbuildPriority) { resetProcessPriority -name MSBuild -pathPrefix $dotnetRoot }

# Optional: ILLink analyzers replaced by -illinkAnalyzers new (experiment, applied after the restore). Every other run
# puts back the original files left by an earlier run (no-op when none were recorded).
if ($illinkAnalyzers -ne "new" -and -not (restoreIllinkAnalyzers)) {
    " ERROR - Could not restore the original ILLink analyzer files recorded in $illinkStateFile" | log
    Exit 1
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
    if ($ossBenchCpuAccount) {
        # The tool of -cpuAccountLoop, run by Invoke-OssBench just before each measured build (not the burn-in and warm-up
        # builds) and stopped right after it; files in results\<run>_cpu, CPU-s in each build's record and the summary.
        $ossCpuAccountDll = "$PSScriptRoot\cpu_account\cpu-account.dll"
        if (-not (Test-Path $ossCpuAccountDll)) {
            " ERROR - CPU accounting tool not found: $ossCpuAccountDll" | log
            Exit 1
        }
        $ossArgs.CpuAccount = $true
        $ossArgs.CpuAccountDll = $ossCpuAccountDll
    }
    "-- OSS bench: repos $ossBench, $ossBase vs $ossPatched, $ossBenchPerBlock builds per block, SDK $ossSdkVersion, root $ossRoot, run $ossRunId$(if ($ossBenchCpuAccount) { ", CPU accounting of every measured build with $ossCpuAccountDll" })" | log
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
    if ($ossBenchCpuAccount) {
        $ossCpuDir = "$ossRoot\results\${ossRunId}_cpu"
        Copy-Item $ossCpuDir $ossOut -Recurse -Force -ErrorAction SilentlyContinue
        $ossCpuFiles = @(Get-ChildItem "$ossCpuDir\*.json" -ErrorAction SilentlyContinue).Count
        "-- OSS bench: CPU accounting of $ossCpuFiles measured build(s) in $ossOut\${ossRunId}_cpu" | log
        if ($ossCpuFiles -eq 0) {
            " ERROR - OSS bench CPU accounting wrote no results" | log
            Exit 1
        }
    }
    Exit 0
}

# ============================================================================
# Optional: compilation inputs on a Dev Drive (experiment)
# ============================================================================
$devDrivePacks = $null
if ($devDriveCleanup) {
    # Remove the copies made by -devDriveInputs (targeting packs and NuGet cache) to give the shared drive its space back.
    $cleanupRoot = "${devDriveCleanup}:\hobl_devdrive"
    $freeBefore = (Get-Volume -DriveLetter $devDriveCleanup -ErrorAction SilentlyContinue).SizeRemaining
    if (Test-Path $cleanupRoot) { Remove-Item $cleanupRoot -Recurse -Force -ErrorAction SilentlyContinue }
    $freeAfter = (Get-Volume -DriveLetter $devDriveCleanup -ErrorAction SilentlyContinue).SizeRemaining
    "-- Dev Drive cleanup: $cleanupRoot removed: $(-not (Test-Path $cleanupRoot)); ${devDriveCleanup}: free $([math]::Round($freeBefore / 1GB, 1)) -> $([math]::Round($freeAfter / 1GB, 1)) GB" | log
}
if ($devDriveInputs) {
    # Most references of every compilation are targeting-pack assemblies (dotnet\packs) or NuGet packages. Their copies
    # on a Dev Drive (ReFS, only allowed file-system filters attached) are used through NetCoreTargetingPackRoot and
    # NUGET_PACKAGES; the SDK itself (MSBuild, Roslyn, runtime) and the sources stay where they are.
    $volume = Get-Volume -DriveLetter $devDriveInputs -ErrorAction SilentlyContinue
    if (-not $volume) {
        " ERROR - Dev Drive ${devDriveInputs}: not found" | log
        Exit 1
    }
    "-- Dev Drive ${devDriveInputs}: $($volume.FileSystem), $([math]::Round($volume.Size / 1GB)) GB, $([math]::Round($volume.SizeRemaining / 1GB)) GB free" | log
    "-- fsutil devdrv query ${devDriveInputs}: $(((fsutil devdrv query "${devDriveInputs}:" 2>&1) | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join '; ')" | log
    $devDriveRoot = "${devDriveInputs}:\hobl_devdrive"
    $devDrivePacks = "$devDriveRoot\packs"
    $copyTime = Measure-Command { robocopy "$dotnetRoot\packs" $devDrivePacks /MIR /MT:16 /R:2 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
    $robocopyExit = $LASTEXITCODE
    if ($robocopyExit -ge 8) {
        " ERROR - Copying $dotnetRoot\packs to $devDrivePacks failed (robocopy exit $robocopyExit)" | log
        Exit 1
    }
    # The NuGet cache is filled by the (untimed) restore of the first loop, as on a developer machine.
    $env:NetCoreTargetingPackRoot = $devDrivePacks
    $env:NUGET_PACKAGES = "$devDriveRoot\nuget\packages"
    New-Item -ItemType Directory -Force $env:NUGET_PACKAGES | Out-Null
    "-- Dev Drive inputs: NetCoreTargetingPackRoot=$devDrivePacks (robocopy exit $robocopyExit, $([math]::Round($copyTime.TotalSeconds))s); NUGET_PACKAGES=$($env:NUGET_PACKAGES)" | log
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
    $exclusionPaths = @($aspireDir, $nugetPackagesDir, (Split-Path $dotnetCmd.Source -Parent), $devDrivePacks) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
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
# Experiments that change the repo's own targets are imported through CustomAfterDirectoryBuildTargets, the last import
# of Microsoft.Common.targets (after the project file, Directory.Build.targets and Arcade), so they override both.
$afterDbtTargets = @()
if ($codegenRelease) {
    # The repo builds its code generators in Debug and runs them with `dotnet exec`; codegen_release.targets compiles
    # them (and the projects they load) optimized and without DEBUG, keeping their Debug output paths.
    $afterDbtTargets += "$PSScriptRoot\codegen_release.targets"
    "-- Code generators compiled like Release (codegen_release.targets)" | log
}
if ($catalogSkip) {
    # Aspire.ProjectTemplates runs GenerateCatalogFiles (PowerShell + makecat.exe) on Windows only; its .cat is signed
    # only by the official build. catalog_skip.targets redefines the target empty, which also drops its AfterTargets hook.
    $afterDbtTargets += "$PSScriptRoot\catalog_skip.targets"
    "-- GenerateCatalogFiles skipped (catalog_skip.targets)" | log
}
if ($illinkAnalyzers -eq "off") {
    # illink_analyzers_off.targets removes the ILLink analyzers (trim, AOT, single file) from the Analyzer items of every
    # project; restore is unchanged.
    $afterDbtTargets += "$PSScriptRoot\illink_analyzers_off.targets"
    "-- ILLink analyzers not run (illink_analyzers_off.targets)" | log
}
foreach ($t in $afterDbtTargets) {
    if (-not (Test-Path $t)) {
        " ERROR - Targets file not found: $t" | log
        Exit 1
    }
}
if ($afterDbtTargets.Count -eq 1) {
    $env:CustomAfterDirectoryBuildTargets = $afterDbtTargets[0]
} elseif ($afterDbtTargets.Count -gt 1) {
    $combinedTargets = "$scriptDrive\hobl_bin\net_aspire_after_dbt.targets"
    $imports = ($afterDbtTargets | ForEach-Object { "  <Import Project=`"$_`" />" }) -join "`r`n"
    Set-Content -Path $combinedTargets -Value "<Project>`r`n$imports`r`n</Project>" -Encoding utf8
    $env:CustomAfterDirectoryBuildTargets = $combinedTargets
}
if ($afterDbtTargets.Count -gt 0) { "-- CustomAfterDirectoryBuildTargets=$($env:CustomAfterDirectoryBuildTargets)" | log }
if ($roslynLog) {
    # Roslyn's compiler-server client (Csc task) and server write timestamped per-request logs (server.<pid>.log) into the
    # existing directory named by RoslynCommandLineLogFile; the server reads it only at startup (restarted below on loop 1).
    # The server keeps its log open, and HOBL's result upload cannot read files open for writing, so the directory is
    # outside hobl_data and the logs are copied there after each build.
    $roslynLogDir = "$scriptDrive\hobl_bin\net_aspire_roslynlog"
    New-Item -ItemType Directory -Force $roslynLogDir | Out-Null
    $env:RoslynCommandLineLogFile = $roslynLogDir
    "-- Roslyn compiler-server logging: RoslynCommandLineLogFile=$roslynLogDir" | log
}
if ($shutdownBuildServers) {
    # MSBuild nodes and VBCSCompiler outlive a build; restart them so they start with this run's environment.
    "-- Shutting down MSBuild nodes and compiler servers" | log
    shutdownBuildServers
    if ($roslynLog) { Remove-Item "$roslynLogDir\*.log" -Force -ErrorAction SilentlyContinue }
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
if ($devDriveInputs) {
    # Evidence: the repo (Arcade, NuGet.config) must not override the Dev Drive locations.
    $probe = (dotnet msbuild src\Aspire.Hosting\Aspire.Hosting.csproj -getProperty:NetCoreTargetingPackRoot -getProperty:NuGetPackageRoot -nologo 2>&1) -join "`n"
    try { $props = ($probe | ConvertFrom-Json).Properties } catch { $props = $null }
    "-- Dev Drive evidence: NetCoreTargetingPackRoot=$($props.NetCoreTargetingPackRoot); NuGetPackageRoot=$($props.NuGetPackageRoot)" | log
    if (-not $props -or -not "$($props.NetCoreTargetingPackRoot)".StartsWith($devDrivePacks, [StringComparison]::OrdinalIgnoreCase) -or
        -not "$($props.NuGetPackageRoot)".StartsWith("${devDriveInputs}:\", [StringComparison]::OrdinalIgnoreCase)) {
        " ERROR - Compilation inputs are not on the Dev Drive: $probe" | log
        Exit 1
    }
}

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
if ($illinkAnalyzers) {
    $illinkNewHash = (Get-FileHash (Join-Path $illinkNewDir $illinkFiles[0]) -Algorithm SHA256 -ErrorAction SilentlyContinue).Hash
    if ($illinkAnalyzers -eq "new") {
        # The packages that this restore resolved (Arcade puts each project's assets file in artifacts\obj\<project>).
        $assetsFiles = @(Get-ChildItem "$aspireDir\artifacts\obj" -Filter project.assets.json -File -Recurse -Depth 1 -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        try {
            $illinkPackageDirs = @(getIllinkPackageDirs $assetsFiles)
        } catch {
            " ERROR - Could not read the Microsoft.NET.ILLink.Tasks packages of the build: $($_.Exception.Message)" | log
            check(1)
        }
        if ($illinkPackageDirs.Count -eq 0) {
            " ERROR - No Microsoft.NET.ILLink.Tasks package in the $($assetsFiles.Count) project.assets.json file(s) under $aspireDir\artifacts\obj" | log
            check(1)
        }
        if (-not (applyIllinkAnalyzers $illinkPackageDirs)) { check(1) }
        $illinkNewVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $illinkNewDir $illinkFiles[0])).ProductVersion
        "-- ILLink analyzers new: $($illinkFiles -join ' and ') of the $($illinkPackageDirs.Count) Microsoft.NET.ILLink.Tasks package(s) in $($assetsFiles.Count) assets files are $illinkNewVersion (ILLink.RoslynAnalyzer.dll sha256=$illinkNewHash): $($illinkPackageDirs -join '; ')" | log
    }
    # Evidence after the restore, with the build's global properties: is an ILLink analyzer an Analyzer item, which file.
    $illinkEvidence = getIllinkAnalyzerEvidence -project $illinkProbeProject -properties @($buildArgs | Where-Object { $_ -match '^-p:' })
    if ($null -eq $illinkEvidence) { check(1) }
    if ($illinkAnalyzers -eq "off" -and $illinkEvidence.Count -gt 0) {
        " ERROR - illink_analyzers=off: $illinkProbeProject still has the ILLink analyzer" | log
        check(1)
    }
    $illinkNotNew = @($illinkEvidence | Where-Object { $_.Hash -ne $illinkNewHash })
    if ($illinkAnalyzers -eq "new" -and ($illinkEvidence.Count -eq 0 -or $illinkNotNew.Count -gt 0)) {
        " ERROR - illink_analyzers=new: $illinkProbeProject does not use the new ILLink analyzer (sha256=$illinkNewHash) everywhere: $(($illinkNotNew | ForEach-Object { "$($_.TargetFramework) $($_.Path) $($_.Hash)" }) -join '; ')" | log
        check(1)
    }
}

if ($powerPolicy) {
    applyPowerPolicy -policy $powerPolicy
} else {
    logPowerSettings "default"
}

"-- Build command: dotnet $($buildArgs -join ' ')" | log
$priorityWatcher = $null
if ($vbcsPriority -or $msbuildPriority) {
    $priorityRules = @()
    if ($vbcsPriority) { $priorityRules += @{ Label = "VBCSCompiler"; Image = "VBCSCompiler.exe"; Priority = $vbcsPriority } }
    if ($msbuildPriority) {
        # SDK 11 `dotnet build` hands the build to the MSBuild server (MSBuild.exe /nodemode:8), which runs the scheduler and
        # the in-proc node 1 and starts the worker nodes (MSBuild.exe /nodemode:1). The dotnet process started here is then
        # only the server's client, but it runs the scheduler itself when the MSBuild server is not used. Note: MSBuild keeps
        # only Normal and BelowNormal worker nodes for reuse, so raised worker nodes exit after each build (the server stays).
        $priorityRules += @{ Label = "MSBuild"; Image = "MSBuild.exe"; Priority = $msbuildPriority }
        $priorityRules += @{ Label = "dotnet build"; Image = "dotnet.exe"; Priority = $msbuildPriority; ParentPid = $PID }
    }
    $priorityWatcher = startPriorityWatcher -rules $priorityRules -pathPrefix $dotnetRoot
}
$profIntRearm = $null
if ($etwRearmSampling) {
    # On this DUT a vendor display service occasionally binds a thread to every core in turn, after which the sampled
    # profile interrupt stops for good on each core it visited (ETW CPU samples end mid-trace). Setting the profile
    # interval again every 2 s re-programs the sampling source, so at most a few seconds of samples are lost.
    $profIntState = [hashtable]::Synchronized(@{ Stop = $false; Count = 0; Failed = 0; LastError = '' })
    $profIntPs = [powershell]::Create()
    [void]$profIntPs.AddScript({
        param($state)
        while (-not $state.Stop) {
            foreach ($interval in 10001, 10000) {
                $out = (& wpr.exe -setprofint $interval 2>&1) -join ' '
                if ($LASTEXITCODE -ne 0) { $state.Failed++; $state.LastError = $out.Trim() }
            }
            $state.Count++
            Start-Sleep -Milliseconds 2000
        }
    }).AddArgument($profIntState)
    $profIntRearm = @{ PowerShell = $profIntPs; Handle = $profIntPs.BeginInvoke(); State = $profIntState }
    "-- ETW sampling re-arm started (wpr -setprofint 10001, 10000 every 2 s); wpr -profint: $(((& wpr.exe -profint 2>&1) | Where-Object { "$_" -match '\d' } | Select-Object -Last 1))" | log
}
$etwBuildTraceFile = $null
if ($etwBuildTrace) {
    # Started here rather than by HOBL's etl_trace tool at test begin: on the N1X DUT a vendor display service binds a
    # thread to every core in turn once, 30-60 s into such a trace, and the sampled-profile interrupt then stops for good
    # on every core, so the timed builds got no CPU samples. net_aspire.py rejects rows that also use etl_trace, so a
    # running WPR session here can only be left over from an interrupted run.
    & wpr.exe -cancel 2>&1 | Out-Null
    $wprOut = (& wpr.exe -start $etwBuildTrace -filemode 2>&1) -join ' '
    $wprExit = $LASTEXITCODE
    if ($wprExit -ne 0) {
        " ERROR - wpr -start $etwBuildTrace -filemode failed with exit code ${wprExit}: $($wprOut.Trim())" | log
        check(1)
    }
    Set-Content -Path $etwBuildTraceStateFile -Value $etwBuildTrace
    $etwBuildTraceFile = "$scriptDrive\hobl_data\net_aspire_build.etl"
    & wpr.exe -marker "build_start" 2>&1 | Out-Null
    "-- ETW build trace started: wpr -start $etwBuildTrace -filemode" | log
}
$sdkRuntimeConfigBefore = getSdkBuildProcessStarts -sdkDir $sdkRuntimeConfigSdkDir
$cpuAccount = if ($cpuAccountLoop -gt 0) { startCpuAccount } else { $null }
"-- net_aspire build started" | log
Write-RunPhaseMarker "phase.run_prep.end"
Write-RunPhaseMarker "phase.run_build.start"
$buildStartUtc = (Get-Date).ToUniversalTime().ToString("o")

$buildDuration = Measure-Command {
    dotnet @buildArgs > "$logDir\net_aspire_build.log" 2>&1
}
$buildExitCode = $lastexitcode
$cpuAccountOk = if ($cpuAccount) { stopCpuAccount -account $cpuAccount } else { $true }
if ($priorityWatcher) { stopPriorityWatcher -watcher $priorityWatcher }
if ($profIntRearm) {
    $profIntRearm.State.Stop = $true
    [void]$profIntRearm.PowerShell.EndInvoke($profIntRearm.Handle)
    $profIntRearm.PowerShell.Dispose()
    $s = $profIntRearm.State
    "-- ETW sampling re-arm stopped: $($s.Count) re-arm(s), $($s.Failed) failure(s)$(if ($s.LastError) { " (last: $($s.LastError))" }); wpr -profint: $(((& wpr.exe -profint 2>&1) | Where-Object { "$_" -match '\d' } | Select-Object -Last 1))" | log
}
if ($etwBuildTraceFile) {
    & wpr.exe -marker "build_end" 2>&1 | Out-Null
    $wprStopTime = [Diagnostics.Stopwatch]::StartNew()
    $wprOut = (& wpr.exe -stop $etwBuildTraceFile -compress -skipPdbGen 2>&1) -join ' '
    $wprExit = $LASTEXITCODE
    $wprStopTime.Stop()
    if ($wprExit -ne 0 -or -not (Test-Path $etwBuildTraceFile)) {
        & wpr.exe -cancel 2>&1 | Out-Null
        Remove-Item $etwBuildTraceStateFile -Force -ErrorAction SilentlyContinue
        " ERROR - wpr -stop $etwBuildTraceFile failed with exit code ${wprExit}: $($wprOut.Trim())" | log
        check(1)
    }
    Remove-Item $etwBuildTraceStateFile -Force -ErrorAction SilentlyContinue
    "-- ETW build trace saved: $etwBuildTraceFile ($([math]::Round((Get-Item $etwBuildTraceFile).Length / 1GB, 2)) GB; wpr -stop took $([math]::Round($wprStopTime.Elapsed.TotalSeconds)) s)" | log
}
check($buildExitCode)
if (-not $cpuAccountOk) { check(1) }
# Evidence for -sdkRuntimeConfig (also without it, for comparison): the processes that ran the build read the current files.
if (-not (logSdkRuntimeConfigEvidence -sdkDir $sdkRuntimeConfigSdkDir -before $sdkRuntimeConfigBefore)) { check(1) }
if (-not $srvopsBench) {
    # With -srvopsBench they stay until the replay at the end, which runs under the build's conditions.
    removeDefenderExclusions
    restorePowerSettings
}
"-- VBCSCompiler processes after build: $(@(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue).Count)" | log
if ($codegenRelease) {
    $optimized = @(Select-String -Path "$logDir\net_aspire_build.log" -Pattern 'HOBL codegen_release: (\S+) \(\S*\) Optimize=true' |
        ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
    "-- Code generators compiled optimized: $($optimized.Count) project(s): $($optimized -join ', ')" | log
}
if ($catalogSkip) {
    # generate-catalog.ps1 prints "Generated catalog file: ..." (StandardOutputImportance=High) when the target runs.
    $catalogs = @(Select-String -Path "$logDir\net_aspire_build.log" -Pattern 'Generated catalog file:').Count
    "-- GenerateCatalogFiles skipped: $catalogs catalog file(s) generated in this build" | log
}
if ($illinkAnalyzers -eq "off") {
    # illink_analyzers_off.targets prints one line per project build (project and target framework) whose ILLink
    # analyzers it removed.
    $illinkRemoved = @(Select-String -Path "$logDir\net_aspire_build.log" -Pattern 'HOBL illink_analyzers=off: ')
    $illinkRemovedLate = @($illinkRemoved | Where-Object { $_.Line -match 'removed before CoreCompile' }).Count
    "-- ILLink analyzers off: removed in $($illinkRemoved.Count) project build(s) of this build ($illinkRemovedLate of them only before CoreCompile)" | log
    if ($illinkRemoved.Count -eq 0) {
        " ERROR - illink_analyzers=off: illink_analyzers_off.targets removed no ILLink analyzer in this build" | log
        check(1)
    }
}
if ($illinkAnalyzers -eq "new") {
    # The replaced files must still be in place, and no compilation may have failed to load them (CS8032, CS9057).
    $illinkReplaced = @(getIllinkState)
    $illinkChanged = @($illinkReplaced | Where-Object {
        (Get-FileHash $_.Target -Algorithm SHA256).Hash -ne (Get-FileHash (Join-Path $illinkNewDir (Split-Path $_.Target -Leaf)) -Algorithm SHA256).Hash })
    $illinkLoadErrors = @(Select-String -Path "$logDir\net_aspire_build.log" -Pattern '\b(CS8032|CS9057)\b.*ILLink')
    "-- ILLink analyzers new: $($illinkReplaced.Count) file(s) replaced, $($illinkChanged.Count) changed during the build; CS8032/CS9057 for ILLink in the build log: $($illinkLoadErrors.Count)" | log
    if ($illinkReplaced.Count -eq 0 -or $illinkChanged.Count -gt 0 -or $illinkLoadErrors.Count -gt 0) {
        " ERROR - illink_analyzers=new: the new ILLink analyzer was not in place or not loaded during the build" | log
        check(1)
    }
}
if ($roslynLog) {
    # Copy-Item can read logs that the compiler servers keep open; the logs of all loops so far accumulate in each file.
    $roslynLogCopy = "$scriptDrive\hobl_data\roslynlog"
    New-Item -ItemType Directory -Force $roslynLogCopy | Out-Null
    Copy-Item "$roslynLogDir\*.log" $roslynLogCopy -Force -ErrorAction SilentlyContinue
    "-- Roslyn compiler-server logs: $(@(Get-ChildItem $roslynLogCopy -Filter *.log).Count) file(s) copied to $roslynLogCopy" | log
}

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

# ============================================================================
# Optional: replay of the build's compiler-server file-system operations (diagnostics)
# ============================================================================
if ($srvopsBench) {
    # srvops_bench\srvops-bench.dll (same IL as on macOS) takes the compilations of the build above from this run's Roslyn
    # logs (--since its start) and replays, per compilation, the file-system operations of the warm compiler server with
    # the same .NET calls in the same order: per reference File.Exists and the metadata-cache timestamp, per analyzer the
    # consistency check (MVID read) and the type-map reads, analyzer config, source and key reads, metadata reads where
    # the server's metadata cache misses, and the outputs (real sizes, in a temporary directory next to them, deleted).
    # 1, 4 and 8 workers, 3 passes, also with one attribute query per reference instead of two.
    $srvopsDll = "$PSScriptRoot\srvops_bench\srvops-bench.dll"
    $srvopsOut = "$scriptDrive\hobl_data\srvops"
    if (-not (Test-Path $srvopsDll)) {
        " ERROR - srvops benchmark not found: $srvopsDll" | log
        check(1)
    }
    "-- srvops_bench: dotnet $srvopsDll replay $roslynLogDir $srvopsOut --since $buildStartUtc --all" | log
    dotnet $srvopsDll replay $roslynLogDir $srvopsOut --since $buildStartUtc --all --metrics-csv $metricsFile 2>&1 | ForEach-Object { "$_" | log }
    $srvopsExit = $LASTEXITCODE
    if ($srvopsExit -ne 0 -or -not (Test-Path "$srvopsOut\summary.md")) {
        " ERROR - srvops replay failed with exit code $srvopsExit" | log
        check(1)
    }
    "-- srvops_bench: replayed the build's compilations; results in $srvopsOut (summary.md, srvops-replay.json, ops.csv, requests.csv), srvops_* in $metricsFile" | log
    removeDefenderExclusions
    restorePowerSettings
}

Exit 0