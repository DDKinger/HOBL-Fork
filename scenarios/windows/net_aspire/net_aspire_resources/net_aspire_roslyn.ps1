# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [Parameter(Mandatory)][ValidateSet('A', 'B', 'C', 'Recover')][string]$Variant,
    [ValidateRange(1, 2147483647)][int]$Loops = 1,
    [string]$StartTime = (Get-Date).ToString('o'),
    [switch]$Binlog,
    [switch]$RoslynLog,
    [switch]$FourShards,
    [switch]$NewILLink,
    [ValidateSet('new', 'control', 'valueset')][string]$ILLinkFlavor = 'new',
    [ValidateSet('off', 'timing', 'diagnostic', 'profile')][string]$Factorial = 'off',
    [switch]$CpuAccount,
    [switch]$WprCpu,
    [ValidateSet('off', '0', '65536')][string]$MSBuildBatch = 'off',
    [switch]$IpcCounts,
    [switch]$DefenderExclusion,
    [switch]$MSBuildWindowsThreadPool,
    [string]$WorkloadDrive = "",
    [ValidateSet('off', 'roslyn_base', 'roslyn_opt', 'sdk_base', 'sdk_opt', 'all_base', 'all_opt')]
    [string]$ProtoOverlay = 'off'
)

$ErrorActionPreference = 'Stop'
$scriptDrive = Split-Path -Qualifier $PSScriptRoot
$pending = "$scriptDrive\hobl_bin\net_aspire_roslyn.pending"
$patchHash = '51BF168831E815D277402B6BBF7EB4C6E7544DFB66D99ABE7B1142BD63C6E065'
$mainHash = '0B1CDDC0F43A8C82CB5A56364FF9B020CB47D53909740ADF0E210CEB896B5428'
$stockHashes = @(
    '34FBEC0FE27FB2A42A25072CE6F411C1304209A2314760259DE6A786F1ECCDD0' # ARM64
    'BD75CA5C3D4248E48DDBADCE0F1B3C1DB516DC14B65009330CA2DFE4F70903FE' # x64
)

function Get-Hash($file) {
    (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
}

function Get-CompilerServerProcesses($server) {
    Get-CimInstance Win32_Process -Filter "Name='VBCSCompiler.exe' OR Name='dotnet.exe'" | Where-Object {
        $_.ExecutablePath -eq [IO.Path]::ChangeExtension($server, 'exe') -or
            ($_.Name -eq 'dotnet.exe' -and $_.CommandLine -and $_.CommandLine.Contains($server, [StringComparison]::OrdinalIgnoreCase))
    }
}

function Stop-CompilerServer($server) {
    & $dotnet $server -shutdown
    if ($LASTEXITCODE) { throw " ERROR - Could not shut down compiler server: $server" }
    if ($factorialActive) {
        $deadline = (Get-Date).AddSeconds(15)
        while (Get-CompilerServerProcesses $server) {
            if ((Get-Date) -gt $deadline) { throw ' ERROR - Compiler server still running.' }
            Start-Sleep -Milliseconds 250
        }
    }
}

function Restore-CompilerServer {
    if (!(Test-Path -LiteralPath $pending)) { return }
    $record = Get-Content -LiteralPath $pending -Raw | ConvertFrom-Json
    if ($record.path -ne $stock -or $record.hash -notin $stockHashes) {
        throw " ERROR - Pending SDK recovery does not match $stock. Check $pending."
    }
    $current = Get-Hash $stock
    if ($current -eq $patchHash) {
        if ((Get-Hash $backup) -ne $record.hash) { throw " ERROR - Invalid backup: $backup" }
        Stop-CompilerServer $stock
        # Roslyn can release its server mutex before Windows releases the mapped DLL.
        for ($attempt = 1; ; $attempt++) {
            try {
                [IO.File]::Move($backup, $stock, $true)
                break
            } catch [UnauthorizedAccessException], [IO.IOException] {
                if ($attempt -ge 10 -or (Get-Hash $stock) -ne $patchHash -or (Get-Hash $backup) -ne $record.hash) {
                    throw
                }
                Write-Warning "SDK DLL still in use; retrying restore in one second (attempt $attempt)."
                Start-Sleep -Seconds 1
            }
        }
    }
    if ((Get-Hash $stock) -ne $record.hash) {
        throw " ERROR - SDK changed unexpectedly. Retaining recovery information at $pending."
    }
    Remove-Item -LiteralPath $pending
    Write-Host "-- Verified original SDK compiler server: $stock"
}

function Install-CompilerServer {
    $source = Join-Path $PSScriptRoot 'VBCSCompiler.dll'
    if ((Get-Hash $source) -ne $patchHash) { throw " ERROR - Invalid compiler patch: $source" }
    if (Test-Path -LiteralPath $backup) { throw " ERROR - Existing SDK backup: $backup" }
    Stop-CompilerServer $stock
    # Replace on the SDK volume so the backup and the swap are one operation.
    $stage = "$stock.$([Guid]::NewGuid()).tmp"
    try {
        [IO.File]::Copy($source, $stage)
        if ((Get-Hash $stage) -ne $patchHash -or (Get-Hash $stock) -ne $original) {
            throw ' ERROR - SDK or patch changed during staging.'
        }
        @{path=$stock; hash=$original} | ConvertTo-Json | Set-Content -LiteralPath $pending
        [IO.File]::Replace($stage, $stock, $backup)
        if ((Get-Hash $backup) -ne $original) { throw " ERROR - SDK backup mismatch: $backup" }
    } finally {
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage }
    }
}

function Use-RoslynMain {
    $zip = Join-Path $PSScriptRoot 'roslyn-main.zip'
    if ((Get-Hash $zip) -ne 'E82DA457DDD346C1FAEF022C60447CFB6AA3713782CD34186FCBDBBAEB70E157') {
        throw " ERROR - Unexpected Roslyn main toolset: $zip"
    }
    # MSBuild workers can keep task assemblies open across loops and resource uploads.
    $tools = "$scriptDrive\hobl_bin\net_aspire_roslyn_643def47"
    if (!(Test-Path -LiteralPath $tools)) {
        $staging = "$tools.$([Guid]::NewGuid())"
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $staging)
        foreach ($name in 'VBCSCompiler', 'csc', 'vbc') {
            Copy-Item -LiteralPath "$bin\$name.runtimeconfig.json" -Destination "$staging\bincore" -Force
        }
        [IO.Directory]::Move($staging, $tools)
    }
    if ((Get-Item -LiteralPath $tools).LinkType -or (Get-Item -LiteralPath "$tools\bincore").LinkType -or
        (Get-Hash "$tools\Microsoft.Build.Tasks.CodeAnalysis.dll") -ne '29CFD1359DBBB0F4D215BA60F42D0B8F82EDE5D71B2E45B5A4F53A2351477BFE' -or
        (Get-Hash "$tools\bincore\VBCSCompiler.dll") -ne $mainHash) {
        throw " ERROR - Unexpected private Roslyn toolset: $tools"
    }
    $env:RoslynCompilerType = 'Custom'
    $env:RoslynTasksAssembly = "$tools\Microsoft.Build.Tasks.CodeAnalysis.dll"
    $env:RoslynCoreAssembliesPath = "$tools\bincore\"
    $env:RoslynAssembliesPath = $env:RoslynCoreAssembliesPath
    $env:CSharpCoreTargetsPath = "$tools\Microsoft.CSharp.Core.targets"
    $env:VisualBasicCoreTargetsPath = "$tools\Microsoft.VisualBasic.Core.targets"
    $env:MSBUILDNODEHANDSHAKESALT = 'net_aspire_roslyn_643def47'
    return "$tools\bincore\VBCSCompiler.dll"
}

$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
$dotnet = (Get-Command dotnet.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$bin = Join-Path (Split-Path $dotnet) 'sdk\11.0.100\Roslyn\bincore'
$stock = Join-Path $bin 'VBCSCompiler.dll'
$backup = "$stock.hobl-original"
Write-Host "-- Roslyn variant $Variant, dotnet: $dotnet"
. "$PSScriptRoot\net_aspire_workload.ps1"
. "$PSScriptRoot\net_aspire_ipc.ps1"
. "$PSScriptRoot\net_aspire_conditions.ps1"
. "$PSScriptRoot\net_aspire_compiler.ps1"

$factorialActive = $false
$ipcActive = $MSBuildBatch -ne 'off'
if ($ProtoOverlay -ne 'off' -and (!$ipcActive -or $Variant -ne 'A')) {
    throw ' ERROR - Prototype overlays require variant A and a private IPC budget.'
}
$privateHost = ''
$ipcReady = $false
$lock = [Threading.Mutex]::new($false, 'Global\HOBL_net_aspire_roslyn')
try {
    try { $acquired = $lock.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $acquired = $true }
    if (!$acquired) { throw ' ERROR - Another Roslyn experiment is running.' }
    if ($ipcActive) {
        if (($ProtoOverlay -eq 'off' -and $Variant -ne 'B') -or !$NewILLink -or $Binlog -or
            ($WprCpu -and !$CpuAccount) -or $Loops -lt 2 -or
            $Factorial -notin 'profile','timing' -or ($IpcCounts -and $CpuAccount) -or
            (($IpcCounts -or $CpuAccount) -ne ($Factorial -eq 'profile'))) {
            throw ' ERROR - IPC requires B or A with a prototype overlay, pinned ILLink and separate packet, timing or CPU-only rows.'
        }
        foreach ($file in $pending, $pathsPending, $msbuildPending, $shardPending) {
            if (Test-Path -LiteralPath $file) { throw " ERROR - Pending recovery before IPC: $file" }
        }
    } else {
        if ($IpcCounts) { throw ' ERROR - IPC counts require a private batch budget.' }
        Restore-AspireStudy
    }
    if ($Variant -eq 'Recover') { return }
    if (($CpuAccount -and $Factorial -ne 'profile') -or ($WprCpu -and (!$CpuAccount -or $Loops -lt 2)) -or
        ($Factorial -eq 'profile' -and !$CpuAccount -and !$Binlog -and !$IpcCounts)) {
        throw ' ERROR - Invalid profile options: request CPU accounting and/or binlogs; WPR needs CPU accounting and a warm loop.'
    }
    if ($Factorial -ne 'off') {
        . "$PSScriptRoot\net_aspire_factorial.ps1"
        if (!$WorkloadDrive -or $Variant -notin 'A', 'B' -or
            $FourShards -or $RoslynLog -or $MSBuildWindowsThreadPool -or
            ($Binlog -and $Factorial -eq 'timing')) {
            throw ' ERROR - Invalid factorial settings. Use an explicit workload drive, A/B and default pool.'
        }
    }
    $layout = Initialize-AspireWorkload $WorkloadDrive
    if ($ipcActive) {
        $privateHost = Use-AspireIpcSdk $layout $dotnet $MSBuildBatch -Create -ProtoOverlay $ProtoOverlay
        $dotnet = $privateHost
        $sdkDir = Join-Path (Split-Path $dotnet) 'sdk\11.0.100'
        $config = "$sdkDir\MSBuild.runtimeconfig.json"
        $stock = "$sdkDir\Roslyn\bincore\VBCSCompiler.dll"
        if ($IpcCounts) { $env:HOBL_MSBUILD_IPC_COUNTS = '1' }
        $ipcReady = $true
    }
    Set-Location -LiteralPath $layout.Source
    $revision = git rev-parse HEAD
    if ($LASTEXITCODE -or $revision -ne $aspireCommit) {
        throw " ERROR - Unexpected Aspire checkout: $revision"
    }
    Write-Host "-- Aspire commit: $revision"
    $version = & $dotnet --version
    if ($LASTEXITCODE -or $version -ne '11.0.100') { throw " ERROR - Expected .NET SDK 11.0.100, found $version." }
    $original = Get-Hash $stock
    if (!$ipcActive -and $original -notin $stockHashes) { throw " ERROR - Unexpected SDK compiler server: $stock" }
    if (($FourShards -or $NewILLink) -and ($RoslynLog -or $Variant -eq 'C')) {
        throw ' ERROR - Sharding and ILLink studies require stock or server-only Roslyn without logging.'
    }
    if ($Factorial -ne 'off') {
        Assert-FactorialDefaults
        Stop-AspireMSBuild
        $factorialActive = $true
        $block = @{ identity = $null }
    }
    if ($NewILLink) { Enable-AspireILLink }
    if ($FourShards) {
        Enable-AspireShards
        $shardCpu = @{}
    }
    if ($RoslynLog) {
        if ($Variant -eq 'C') { throw ' ERROR - Request logging requires the stock or server-only toolchain.' }
        $logDir = "$scriptDrive\hobl_data\roslynlog"
        if ((Test-Path -LiteralPath $logDir) -and (Get-ChildItem -LiteralPath $logDir -Force)) {
            throw " ERROR - Refusing to mix existing logs in $logDir."
        }
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        Stop-AspireMSBuild
    }
    if ($MSBuildWindowsThreadPool) { Enable-MSBuildWindowsPool }
    if ($ipcActive) {
        $server = $stock
        $expected = (Get-AspireIpcFiles $ProtoOverlay)[$ipcCompilerPath].hash
        Stop-CompilerServer $server
    } elseif ($Variant -eq 'B') {
        $server = $stock
        $expected = $patchHash
        Install-CompilerServer
    } elseif ($Variant -eq 'C') {
        $server = Use-RoslynMain
        $expected = $mainHash
        Stop-CompilerServer $server
    } else {
        $server = $stock
        $expected = $original
        Stop-CompilerServer $server
    }
    if ((Get-Hash $server) -ne $expected) { throw " ERROR - Wrong compiler server: $server" }
    Write-Host "-- Roslyn $Variant server: $server SHA256=$expected"
    if ($factorialActive) { $block.start = [datetime]::UtcNow }
    if ($RoslynLog) {
        # Both the MSBuild clients and the compiler server take this setting at startup.
        $env:RoslynCommandLineLogFile = $logDir
        Write-Host "-- RoslynCommandLineLogFile=$logDir"
    }
    $lastCpu = 0
    foreach ($round in 1..$Loops) {
        Write-Host "-- Running loop $round"
        $diagnosticLoop = if ($RoslynLog -or $CpuAccount) { $round } else { 0 }
        $ipcLoop = if ($IpcCounts) { $round } else { 0 }
        try {
            if ($DefenderExclusion) { Add-AspirePaths }
            & "$PSScriptRoot\net_aspire_run.ps1" -startTime $StartTime -binlog:$Binlog -WorkloadDrive $WorkloadDrive `
                -DiagnosticLoop $diagnosticLoop -Factorial $Factorial -WprCpu:($WprCpu -and $round -eq $Loops) `
                -PrivateHost $privateHost -IpcLoop $ipcLoop
            if ($LASTEXITCODE) { throw " ERROR - Aspire run failed at loop $round." }
        } finally {
            if ($DefenderExclusion) { Restore-AspirePaths }
        }
        if ($MSBuildWindowsThreadPool) {
            $workers = @(Get-AspireMSBuild)
            $written = (Get-Item -LiteralPath $config).LastWriteTimeUtc
            if (!$workers.Count -or ($workers | Where-Object { $_.CreationDate.ToUniversalTime() -lt $written }) -or
                (Get-Hash $config) -ne (Get-Content -LiteralPath $msbuildPending -Raw).Trim()) {
                throw ' ERROR - Cannot verify new MSBuild worker configuration.'
            }
            Write-Host "-- Verified $($workers.Count) MSBuild processes started after the runtime config change."
        }
        $processes = @(Get-CompilerServerProcesses $server)
        if ($NewILLink -and !$factorialActive) { Test-AspireILLink }
        if ($FourShards) {
            Test-AspireShards $processes $shardCpu
            continue
        }
        if ($processes.Count -ne 1) { throw " ERROR - Expected one compiler server for $server." }
        $proc = Get-Process -Id $processes[0].ProcessId
        if ($RoslynLog -and !(Test-Path -LiteralPath "$logDir\server.$($proc.Id).log")) {
            throw " ERROR - Missing Roslyn server log for PID $($proc.Id)."
        }
        $cpu = $proc.CPU
        if ($factorialActive) { Write-FactorialEvidence $block $proc $round }
        if ($ipcActive) {
            $nodes = @(Get-AspireMSBuild)
            $workers = @($nodes | Where-Object { $_.CommandLine -match '/nodemode:1\b' })
            if ($workers.Count -ne 19 -or @($nodes | Where-Object { $_.CommandLine -match '/nodemode:8\b' }).Count -ne 1) {
                throw ' ERROR - IPC experiment requires 19 private N1X workers and one server.'
            }
            Write-AspireIpcEvidence $workers.ProcessId $round $MSBuildBatch $IpcCounts
        }
        if ($cpu -le $lastCpu) { throw " ERROR - No compiler server activity at loop $round." }
        Write-Host "-- Roslyn $Variant PID=$($proc.Id) CPU seconds=$([math]::Round($cpu - $lastCpu, 2))"
        $lastCpu = $cpu
    }
} finally {
    try {
        try {
            if ($factorialActive) {
                # B shuts down the server in Restore-CompilerServer before restoring the SDK.
                try { Stop-AspireMSBuild }
                finally { if ($Variant -eq 'A' -and !$ipcActive) { Stop-CompilerServer $stock } }
            }
            if ($acquired -and $RoslynLog -and $logDir -and $env:RoslynCommandLineLogFile -eq $logDir) {
                Remove-Item Env:RoslynCommandLineLogFile
                # Release open log files before HOBL uploads the task directory.
                if ($Variant -eq 'A') { Stop-CompilerServer $server }
                Stop-AspireMSBuild
            }
        } finally {
            if ($acquired -and !$ipcActive) { Restore-AspireStudy }
            if ($acquired -and $ipcReady) { Stop-CompilerServer $stock }
            if ($acquired -and $Variant -eq 'C' -and $server) { Stop-CompilerServer $server }
        }
    } finally {
        if ($acquired) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}
