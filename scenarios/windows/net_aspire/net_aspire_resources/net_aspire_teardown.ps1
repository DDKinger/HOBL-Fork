# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [string]$logFile = "",
    [string]$WorkloadDrive = ""
)

$scriptDrive = Split-Path -Qualifier $PSScriptRoot
if (-not $logFile) { $logFile = "$scriptDrive\hobl_data\net_aspire_teardown.log" }

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Refresh PATH from Machine+User environment so dotnet (installed via winget during prep)
# is visible to this session. The HOBL RPC service started before prep ran, so the inherited
# PATH is stale and does not include C:\Program Files\dotnet without this refresh.
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
$dotnetDir = "C:\Program Files\dotnet"
if ((Test-Path "$dotnetDir\dotnet.exe") -and (";$env:Path;" -notlike "*;$dotnetDir;*")) {
    $env:Path = "$dotnetDir;$env:Path"
}

# Determine processor architecture for log file naming
$osInfo = Get-CimInstance Win32_OperatingSystem
$arch = $osInfo.OSArchitecture
$processorArch = $env:PROCESSOR_ARCHITECTURE

if ($arch -eq "64-bit" -and $processorArch -eq "AMD64") {
    $logSuffix = "x64"
} elseif ($arch -match "ARM" -or $processorArch -match "ARM") {
    $logSuffix = "ARM64"
} else {
    Write-Host " ERROR - Unsupported architecture: $arch (Processor: $processorArch)" -ForegroundColor Red
    Exit 1
}

# Update log file name to include architecture
$logFile = $logFile -replace "\.log$", "_$($logSuffix.ToLower()).log"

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

Set-Content -Path $logFile -encoding utf8 "-- net_aspire teardown started ($logSuffix version)"

# Safety net: remove Defender exclusions left by an interrupted net_aspire_run.ps1 -defenderExclusion run.
$defenderExclusionStateFile = "$scriptDrive\hobl_bin\net_aspire_defender_exclusions.txt"
if (Test-Path $defenderExclusionStateFile) {
    # One entry per line: a path exclusion, or "process<TAB><image path>" for a process exclusion.
    $entries = @(Get-Content $defenderExclusionStateFile | Where-Object { $_ })
    $paths = @($entries | Where-Object { $_ -notmatch "^process`t" })
    $processes = @($entries | Where-Object { $_ -match "^process`t" } | ForEach-Object { ($_ -split "`t", 2)[1] })
    "-- Removing leftover Defender exclusions: $(($paths + $processes) -join '; ')" | log
    try {
        if ($paths.Count -gt 0) { Remove-MpPreference -ExclusionPath $paths -ErrorAction Stop }
        if ($processes.Count -gt 0) { Remove-MpPreference -ExclusionProcess $processes -ErrorAction Stop }
        Remove-Item $defenderExclusionStateFile -Force
    } catch {
        " ERROR - Failed to remove Defender exclusions: $($_.Exception.Message)" | log
    }
}

# Safety net: restore processor power settings left by an interrupted net_aspire_run.ps1 -powerPolicy run.
$powerStateFile = "$scriptDrive\hobl_bin\net_aspire_power_settings.txt"
if (Test-Path $powerStateFile) {
    "-- Restoring leftover processor power settings" | log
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

# Safety net: restore the SDK runtimeconfig.json files changed by a net_aspire_run.ps1 -sdkRuntimeConfig run
# (MSBuild.runtimeconfig.json, Roslyn\bincore\VBCSCompiler.runtimeconfig.json; state file
# "<file>`t<original sha256>`t<written sha256>`t<written UTC>"), hash-checked, after stopping the processes that read them at
# startup (the compiler servers and the SDK's MSBuild.exe).
function restoreSdkRuntimeConfigs {
    foreach ($label in "msbuild", "vbcs") {
        $stateFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_$label.txt"
        $backupFile = "$scriptDrive\hobl_bin\net_aspire_sdk_runtimeconfig_${label}_original.json"
        if (-not (Test-Path $stateFile)) { continue }
        $target, $originalHash, $writtenHash, $null = (Get-Content $stateFile -Raw).Trim() -split "`t"
        "-- Restoring the SDK's original $(Split-Path $target -Leaf): $target" | log
        if (-not (Test-Path (Split-Path $target -Parent))) {
            "   The SDK is no longer installed; nothing to restore" | log
            Remove-Item $stateFile, $backupFile -Force -ErrorAction SilentlyContinue
            continue
        }
        if (-not $originalHash -or -not (Test-Path $backupFile) -or (Get-FileHash $backupFile -Algorithm SHA256).Hash -ne $originalHash) {
            " ERROR - The backup $backupFile is missing or does not match the original sha256 recorded in $stateFile" | log
            continue
        }
        $currentHash = if (Test-Path $target) { (Get-FileHash $target -Algorithm SHA256).Hash } else { "" }
        if ($currentHash -and $currentHash -ne $originalHash -and $currentHash -ne $writtenHash) {
            " ERROR - $target changed since net_aspire wrote it (SDK repaired or updated?); not restoring the stale backup $backupFile" | log
            continue
        }
        dotnet build-server shutdown 2>&1 | Out-Null
        # Compiler servers started for -vbcsShards pipe names and MSBuild nodes that missed the shutdown request keep running.
        $sdkDir = if ($label -eq "msbuild") { Split-Path $target -Parent } else { $target -replace '\\Roslyn\\bincore\\[^\\]+$', '' }
        $msbuildExe = Join-Path $sdkDir "MSBuild.exe"
        $processes = @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue) +
            @(Get-Process -Name MSBuild -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $msbuildExe })
        if ($processes.Count -gt 0) {
            "   Stopping $($processes.Count) remaining VBCSCompiler/MSBuild process(es)" | log
            $processes | Stop-Process -Force -ErrorAction SilentlyContinue
            $processes | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
        }
        try {
            if ($currentHash -ne $originalHash) { [IO.File]::WriteAllBytes($target, [IO.File]::ReadAllBytes($backupFile)) }
            if ((Get-FileHash $target -Algorithm SHA256).Hash -eq $originalHash) {
                Remove-Item $stateFile, $backupFile -Force
            } else {
                " ERROR - Restored $target does not match the original sha256 $originalHash" | log
            }
        } catch {
            " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
        }
    }
}
restoreSdkRuntimeConfigs

# Safety net: restore the SDK's VBCSCompiler.dll replaced by a net_aspire_run.ps1 -vbcsPatch run.
$vbcsStateFile = "$scriptDrive\hobl_bin\net_aspire_vbcs_patch.txt"
$vbcsBackupFile = "$scriptDrive\hobl_bin\net_aspire_vbcs_original.dll"
if (Test-Path $vbcsStateFile) {
    $target, $originalHash = (Get-Content $vbcsStateFile -Raw).Trim() -split "`t"
    "-- Restoring the SDK's original VBCSCompiler.dll: $target" | log
    dotnet build-server shutdown 2>&1 | Out-Null
    # Compiler servers started for -vbcsShards pipe names are not reached by build-server shutdown and keep the DLL open.
    $servers = @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue)
    if ($servers.Count -gt 0) {
        "   Stopping $($servers.Count) remaining VBCSCompiler process(es)" | log
        $servers | Stop-Process -Force -ErrorAction SilentlyContinue
        $servers | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
    }
    try {
        Copy-Item $vbcsBackupFile $target -Force -ErrorAction Stop
        if ((Get-FileHash $target -Algorithm SHA256).Hash -eq $originalHash) {
            Remove-Item $vbcsStateFile, $vbcsBackupFile -Force
        } else {
            " ERROR - Restored VBCSCompiler.dll does not match the original hash: $target" | log
        }
    } catch {
        " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
    }
}

# Safety net: restore the SDK's Microsoft.CSharp.Core.targets patched by a net_aspire_run.ps1 -cscYield run, and remove
# the HoblYieldingCsc.dll that -cscYield task copies next to it.
$cscYieldStateFile = "$scriptDrive\hobl_bin\net_aspire_csc_yield.txt"
$cscYieldBackupFile = "$scriptDrive\hobl_bin\net_aspire_csc_yield_original.targets"
if (Test-Path $cscYieldStateFile) {
    $target, $originalHash = (Get-Content $cscYieldStateFile -Raw).Trim() -split "`t"
    "-- Restoring the SDK's original Microsoft.CSharp.Core.targets: $target" | log
    # The MSBuild server and nodes keep imported targets cached (and HoblYieldingCsc.dll loaded); stop them first.
    dotnet build-server shutdown 2>&1 | Out-Null
    try {
        Copy-Item $cscYieldBackupFile $target -Force -ErrorAction Stop
        $taskDll = Join-Path (Split-Path $target -Parent) "HoblYieldingCsc.dll"
        for ($i = 0; Test-Path $taskDll; $i++) {
            try {
                Remove-Item $taskDll -Force -ErrorAction Stop
            } catch {
                if ($i -ge 20) { throw }
                Start-Sleep -Milliseconds 500
            }
        }
        if ((Get-FileHash $target -Algorithm SHA256).Hash -eq $originalHash) {
            Remove-Item $cscYieldStateFile, $cscYieldBackupFile -Force
        } else {
            " ERROR - Restored Microsoft.CSharp.Core.targets does not match the original hash: $target" | log
        }
    } catch {
        " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
    }
}

# Safety net: restore the ILLink analyzer files that a net_aspire_run.ps1 -illinkAnalyzers new run replaced in the NuGet
# global packages folder. One line per file: "<target>`t<original sha256>`t<backup>"; the package's .nupkg (kept by
# NuGet in the package folder) is the fallback source when a backup is missing.
$illinkStateFile = "$scriptDrive\hobl_bin\net_aspire_illink_analyzer.txt"
$illinkBackupDir = "$scriptDrive\hobl_bin\net_aspire_illink_analyzer"
if (Test-Path $illinkStateFile) {
    $entries = @(Get-Content $illinkStateFile | Where-Object { $_ })
    "-- Restoring $($entries.Count) original ILLink analyzer file(s)" | log
    # Compiler servers keep analyzer assemblies loaded; -vbcsShards servers are not reached by build-server shutdown.
    dotnet build-server shutdown 2>&1 | Out-Null
    $servers = @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue)
    if ($servers.Count -gt 0) {
        "   Stopping $($servers.Count) remaining VBCSCompiler process(es)" | log
        $servers | Stop-Process -Force -ErrorAction SilentlyContinue
        $servers | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
    }
    $failed = $false
    foreach ($entry in $entries) {
        $target, $originalHash, $backup = $entry -split "`t"
        try {
            if ((Test-Path $target) -and (Get-FileHash $target -Algorithm SHA256).Hash -eq $originalHash) { continue }
            $packageDir = [IO.Path]::GetFullPath([IO.Path]::Combine($target, "..\..\..\.."))
            if (-not (Test-Path (Join-Path $packageDir ".nupkg.metadata")) -and -not (Test-Path (Join-Path $packageDir "*.nupkg.sha512"))) {
                # The package was removed from the NuGet folder (e.g. a cleared cache); the next restore extracts the original.
                "   Package no longer installed, nothing to restore: $packageDir" | log
                continue
            }
            if ((Test-Path $backup) -and (Get-FileHash $backup -Algorithm SHA256).Hash -eq $originalHash) {
                Copy-Item $backup $target -Force -ErrorAction Stop
            } else {
                "   Backup missing or changed, extracting the original from the package's .nupkg: $target" | log
                $nupkg = @(Get-ChildItem -LiteralPath $packageDir -File -ErrorAction Stop | Where-Object { $_.Extension -eq ".nupkg" })
                if ($nupkg.Count -ne 1) { throw "no backup and no .nupkg in $packageDir" }
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $zip = [IO.Compression.ZipFile]::OpenRead($nupkg[0].FullName)
                try {
                    $zipEntry = $zip.GetEntry("analyzers/dotnet/cs/$([IO.Path]::GetFileName($target))")
                    if (-not $zipEntry) { throw "no backup and $($nupkg[0].Name) has no such file" }
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($zipEntry, $target, $true)
                } finally {
                    $zip.Dispose()
                }
            }
            if ((Get-FileHash $target -Algorithm SHA256).Hash -ne $originalHash) {
                " ERROR - Restored ILLink analyzer file does not match the original hash: $target" | log
                $failed = $true
            }
        } catch {
            " ERROR - Failed to restore $target : $($_.Exception.Message)" | log
            $failed = $true
        }
    }
    if (-not $failed) {
        Remove-Item $illinkStateFile -Force
        Remove-Item $illinkBackupDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Safety net: cancel the ETW build trace of an interrupted net_aspire_run.ps1 -etwBuildTrace run.
$etwBuildTraceStateFile = "$scriptDrive\hobl_bin\net_aspire_etw_build_trace.txt"
if (Test-Path $etwBuildTraceStateFile) {
    "-- Cancelling the ETW build trace left running by an interrupted run" | log
    & wpr.exe -cancel 2>&1 | Out-Null
    Remove-Item $etwBuildTraceStateFile -Force
}

$aspireDir = & "$PSScriptRoot\net_aspire_workload.ps1" -WorkloadDrive $WorkloadDrive -ErrorAction Stop
if (Test-Path $aspireDir) {
    "-- Cleaning Aspire build artifacts" | log
    Set-Location $aspireDir
    dotnet clean Aspire.slnx 2>&1 | Out-Null
    "   Clean completed" | log
} else {
    "-- Aspire directory not found, nothing to clean" | log
}

# Kill any lingering dotnet.exe processes
$dotnetProcs = Get-Process -Name "dotnet" -ErrorAction SilentlyContinue
if ($dotnetProcs) {
    "-- Stopping $($dotnetProcs.Count) dotnet.exe process(es)" | log
    $dotnetProcs | Stop-Process -Force -ErrorAction SilentlyContinue
    "   dotnet.exe processes stopped" | log
} else {
    "-- No dotnet.exe processes found" | log
}

"-- net_aspire teardown completed ($logSuffix version)" | log
Exit 0