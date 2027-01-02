# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [string]$logFile = "",
    [ValidateSet('off', '0', '65536')][string]$MSBuildBatch = 'off',
    [string]$WorkloadDrive = "",
    [ValidateSet('off', 'roslyn_base', 'roslyn_opt', 'sdk_base', 'sdk_opt', 'all_base', 'all_opt')]
    [string]$ProtoOverlay = 'off'
)

if ($ProtoOverlay -ne 'off' -and (!$WorkloadDrive -or $MSBuildBatch -eq 'off')) {
    throw ' ERROR - Prototype teardown requires a workload drive and a private IPC budget.'
}

$scriptDrive = Split-Path -Qualifier $PSScriptRoot
if (-not $logFile) { $logFile = "$scriptDrive\hobl_data\net_aspire_teardown.log" }

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Refresh PATH from Machine+User environment so dotnet (installed via winget during prep)
# is visible to this session. The HOBL RPC service started before prep ran, so the inherited
# PATH is stale and does not include C:\Program Files\dotnet without this refresh.
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
$dotnetDir = Join-Path $env:ProgramFiles 'dotnet'
if (!(Get-Command dotnet.exe -CommandType Application -ErrorAction SilentlyContinue) -and (Test-Path "$dotnetDir\dotnet.exe")) {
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

if ($WorkloadDrive) {
    . "$PSScriptRoot\net_aspire_workload.ps1"
    $nodeArgs = @()
    if ($MSBuildBatch -ne 'off') {
        $layout = Initialize-AspireWorkload $WorkloadDrive -Teardown
        . "$PSScriptRoot\net_aspire_ipc.ps1"
        $systemHost = (Get-Command dotnet.exe -CommandType Application | Select-Object -First 1).Source
        $privateHost = Use-AspireIpcSdk $layout $systemHost $MSBuildBatch -ProtoOverlay $ProtoOverlay
        if ((Get-Command dotnet.exe -CommandType Application | Select-Object -First 1).Source -ne $privateHost) {
            throw ' ERROR - Private IPC teardown host was not selected.'
        }
        $nodeArgs = @('-mt:false')
    }
    try {
        if ($MSBuildBatch -eq 'off') { $layout = Initialize-AspireWorkload $WorkloadDrive -Teardown }
        Set-Location -LiteralPath $layout.Source -ErrorAction Stop
        $env:DOTNET_INSTALL_DIR = Split-Path (Get-Command dotnet.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        "-- Cleaning $($layout.Source)" | log
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $cleanLog = "$logFile.clean$attempt"
            dotnet clean Aspire.slnx @nodeArgs > $cleanLog 2>&1
            $code = $LASTEXITCODE
            if (!$code) {
                "-- Teardown clean succeeded on attempt $attempt" | log
                break
            }
            # The normal result upload precedes teardown, so preserve errors in the host log too.
            Write-Warning "Teardown clean attempt $attempt failed ($code)."
            Get-Content -LiteralPath $cleanLog -Tail 25 | ForEach-Object { Write-Host $_ }
            if ($attempt -eq 2) { throw " ERROR - dotnet clean failed: $code" }
            dotnet build-server shutdown 2>&1 | log
            if ($LASTEXITCODE) { throw " ERROR - Build server shutdown failed: $LASTEXITCODE" }
            Start-Sleep -Seconds 2
        }
    } finally {
        dotnet build-server shutdown 2>&1 | log
        if ($LASTEXITCODE) { throw " ERROR - Build server shutdown failed: $LASTEXITCODE" }
    }
    "-- net_aspire teardown completed ($logSuffix version)" | log
    exit 0
}

if (Test-Path "$scriptDrive\aspire") {
    "-- Cleaning Aspire build artifacts" | log
    Set-Location $scriptDrive\aspire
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