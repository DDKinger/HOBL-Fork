# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$pathsPending = "$scriptDrive\hobl_bin\net_aspire_paths.pending"
$msbuildPending = "$scriptDrive\hobl_bin\net_aspire_msbuild.pending"
$sdkDir = Join-Path (Split-Path $dotnet) 'sdk\11.0.100'
$config = Join-Path $sdkDir 'MSBuild.runtimeconfig.json'
$configBackup = "$config.hobl-original"
$configHash = '34ECBF0B164D02FB1A219B3D8C20E0EBBE3853D310DCE44D842F2861354A11DB'
$poolKey = 'System.Threading.ThreadPool.UseWindowsThreadPool'

function Get-DefenderPaths {
    (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
}

function Restore-AspirePaths {
    if (!(Test-Path -LiteralPath $pathsPending)) { return }
    $added = @(Get-Content -LiteralPath $pathsPending)
    # Recovery can run before the next task selects its volume, even if that volume is missing.
    $allowed = @("$scriptDrive\aspire", (Join-Path $env:USERPROFILE '.nuget\packages'), (Split-Path $dotnet))
    foreach ($entry in $added) {
        if ($entry -match '^([A-Za-z]:)\\hobl_workloads\\net_aspire\\') {
            $previous = Get-AspireLayout $Matches[1]
            $allowed += $previous.Source, $previous.Packages, $previous.Temp, (Join-Path $previous.Root 'ipc-dotnet-07751a59')
            foreach ($overlay in $ipcOverlays.Keys) {
                $allowed += Join-Path $previous.Root "ipc-dotnet-$overlay"
            }
        }
    }
    if (!$added.Count -or ($added | Where-Object { $_ -notin $allowed })) {
        throw " ERROR - Unexpected paths in $pathsPending. Check the study's recovery state."
    }
    $current = @(Get-DefenderPaths)
    $remove = @($added | Where-Object { $_ -in $current })
    if ($remove.Count) { Remove-MpPreference -ExclusionPath $remove -ErrorAction Stop }
    $remaining = @(Get-DefenderPaths)
    if ($added | Where-Object { $_ -in $remaining }) {
        throw " ERROR - Could not remove temporary exclusions. Check $pathsPending."
    }
    Remove-Item -LiteralPath $pathsPending
    Write-Host "-- Verified removal of temporary Defender exclusions: $($added -join '; ')"
}

function Add-AspirePaths {
    $status = Get-MpComputerStatus -ErrorAction Stop
    if (!$status.RealTimeProtectionEnabled) { throw ' ERROR - Defender real-time protection is not active.' }
    $nuget = (& $dotnet nuget locals global-packages --list) -join "`n"
    if ($LASTEXITCODE -or $nuget -notmatch '(?m)^global-packages:\s*(.+?)\s*$') {
        throw " ERROR - Cannot resolve NuGet packages: $nuget"
    }
    $path = [IO.Path]::GetFullPath($Matches[1]).TrimEnd('\')
    if ($path -ne $layout.Packages) {
        throw " ERROR - Unexpected NuGet path for this study: $path"
    }
    $paths = @($layout.Source, $path, (Split-Path $dotnet))
    if ($layout.Temp) { $paths += $layout.Temp }
    $paths = @($paths | Sort-Object -Unique)
    foreach ($dir in $paths) {
        if (!(Test-Path -LiteralPath $dir -PathType Container) -or (Get-Item -LiteralPath $dir).LinkType) {
            throw " ERROR - Missing or redirected workload directory: $dir"
        }
    }
    $existing = @(Get-DefenderPaths)
    $added = @($paths | Where-Object { $_ -notin $existing })
    if ($added.Count) {
        Set-Content -LiteralPath $pathsPending -Value $added
        Add-MpPreference -ExclusionPath $added -ErrorAction Stop
    }
    $effective = @(Get-DefenderPaths)
    if ($paths | Where-Object { $_ -notin $effective }) {
        throw ' ERROR - Requested path exclusions were not applied.'
    }
    Write-Host "-- Defender exclusions in effect: $($paths -join '; ')"
}

function Get-AspireMSBuild {
    # The SDK can start a node via the apphost or via dotnet MSBuild.dll.
    Get-CimInstance Win32_Process -Filter "Name='MSBuild.exe' OR Name='dotnet.exe'" | Where-Object {
        $_.ExecutablePath -eq "$sdkDir\MSBuild.exe" -or
            ($_.ExecutablePath -eq $dotnet -and $_.CommandLine -match '/nodemode:' -and
             $_.CommandLine.Contains("$sdkDir\MSBuild.dll", [StringComparison]::OrdinalIgnoreCase))
    }
}

function Stop-AspireMSBuild {
    & $dotnet build-server shutdown --msbuild
    if ($LASTEXITCODE) { throw ' ERROR - MSBuild shutdown failed.' }
    $deadline = (Get-Date).AddSeconds(15)
    while (Get-AspireMSBuild) {
        if ((Get-Date) -gt $deadline) { throw ' ERROR - MSBuild workers still running.' }
        Start-Sleep -Milliseconds 250
    }
}

function Enable-MSBuildWindowsPool {
    if ((Get-Hash $config) -ne $configHash -or (Test-Path -LiteralPath $configBackup)) {
        throw " ERROR - Unexpected MSBuild runtime configuration or pending backup: $config"
    }
    if ($env:DOTNET_ThreadPool_UseWindowsThreadPool -or $env:COMPlus_ThreadPool_UseWindowsThreadPool) {
        throw ' ERROR - Thread pool is already overridden in the environment.'
    }
    Stop-AspireMSBuild
    $settings = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json -AsHashtable
    $settings.runtimeOptions.configProperties[$poolKey] = $true
    $stage = "$config.$([guid]::NewGuid()).tmp"
    try {
        $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $stage -Encoding utf8NoBOM -NoNewline
        $newHash = Get-Hash $stage
        Set-Content -LiteralPath $msbuildPending -Value $newHash
        [IO.File]::Replace($stage, $config, $configBackup)
        if ((Get-Hash $config) -ne $newHash -or (Get-Hash $configBackup) -ne $configHash) {
            throw ' ERROR - MSBuild runtime configuration verification failed.'
        }
        Write-Host "-- MSBuild only: $poolKey=true; path=$config SHA256=$newHash"
    } finally {
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage }
    }
}

function Restore-MSBuildConfig {
    if (!(Test-Path -LiteralPath $msbuildPending)) { return }
    $current = Get-Hash $config
    if ($current -ne $configHash) {
        if ($current -ne (Get-Content -LiteralPath $msbuildPending -Raw).Trim() -or (Get-Hash $configBackup) -ne $configHash) {
            throw " ERROR - MSBuild configuration changed unexpectedly. Check $msbuildPending."
        }
        [IO.File]::Move($configBackup, $config, $true)
    }
    if ((Get-Hash $config) -ne $configHash) { throw ' ERROR - Original MSBuild config not restored.' }
    Stop-AspireMSBuild
    Remove-Item -LiteralPath $msbuildPending
    Write-Host "-- Verified original MSBuild runtime configuration: $config"
}

function Restore-AspireStudy {
    try { Restore-AspirePaths }
    finally {
        try { Stop-AspireShards }
        finally {
            try { Restore-MSBuildConfig }
            finally { Restore-CompilerServer }
        }
    }
}
