# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$ipcHash = '07751A59C48ABA2C317888FF57D660B4EDA819113E69AEBD14DA62D60426E82E'
$ipcMvid = '1a1e7161-cdf3-4725-bab9-47ed40b2e7f1'
$ipcCompilerHash = '51BF168831E815D277402B6BBF7EB4C6E7544DFB66D99ABE7B1142BD63C6E065'
$ipcStockCompilerHash = '34FBEC0FE27FB2A42A25072CE6F411C1304209A2314760259DE6A786F1ECCDD0'
$ipcCompilerPath = 'Roslyn\bincore\VBCSCompiler.dll'
$ipcBundles = @{
    roslyn_base = @{
        'Roslyn\bincore\Microsoft.CodeAnalysis.dll' = '202D11C3ED6AA743020A4D622A2C5ED6221F0FBD4570D969AA531DD434B3A3D2'
        $ipcCompilerPath = '3668D441EB95A4AFC979A1D3F754861F2AE1D32081C0AB74E439943A1CF5B414'
    }
    roslyn_opt = @{
        'Roslyn\bincore\Microsoft.CodeAnalysis.dll' = '158B2A3E383455A50E4EFEF1B270F28AF024C3458E409B135D2262086488D3E4'
        $ipcCompilerPath = '71818CD0063800A7815E66AD4D8C2E81A2776C3C0BBD5F48146788C4BC70C284'
    }
    sdk_base = @{
        'Microsoft.Build.Tasks.Core.dll' = 'AF144186F9C4B9C1A72F636208C0CDBFA34ECD26125A49B3314FB4194407B96D'
        'Microsoft.NET.HostModel.dll' = 'EAA2BA9C02BF8EF33E4279F6EB34A534715E49812BF0909F1D055C4F1FE87DB0'
    }
    sdk_opt = @{
        'Microsoft.Build.Tasks.Core.dll' = '1040A8AE8EB06322217C251C5017882FB664C2548689712269A36FBA5D5FADE1'
        'Microsoft.NET.HostModel.dll' = 'BF1A0E6AC5BC8C040208B0F4EFA262ADFC84A5A59723827D8236B8AA38100859'
    }
}
$ipcOverlays = @{
    roslyn_base = 'roslyn_base'
    roslyn_opt = 'roslyn_opt'
    sdk_base = 'sdk_base'
    sdk_opt = 'sdk_opt'
    all_base = 'roslyn_base', 'sdk_base'
    all_opt = 'roslyn_opt', 'sdk_opt'
}

function Get-AspireIpcFiles([string]$ProtoOverlay) {
    $files = @{
        'Microsoft.Build.dll' = @{ source = "$PSScriptRoot\ipc\Microsoft.Build.dll"; hash = $ipcHash }
        $ipcCompilerPath = @{ hash = $ipcStockCompilerHash }
    }
    if ($ProtoOverlay -eq 'off') {
        $files[$ipcCompilerPath] = @{ source = "$PSScriptRoot\VBCSCompiler.dll"; hash = $ipcCompilerHash }
    } else {
        if ($ProtoOverlay -cnotin $ipcOverlays.Keys) { throw " ERROR - Invalid prototype overlay: $ProtoOverlay" }
        foreach ($bundle in $ipcOverlays[$ProtoOverlay]) {
            foreach ($part in $ipcBundles[$bundle].Keys) {
                $files[$part] = @{
                    source = "$PSScriptRoot\proto\$bundle\$(Split-Path -Leaf $part)"
                    hash = $ipcBundles[$bundle][$part]
                }
            }
        }
    }
    return $files
}

function Assert-AspireIpcFiles($SdkDir, $Files) {
    foreach ($part in $Files.Keys) {
        $path = Join-Path $SdkDir $part
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $Files[$part].hash) {
            throw " ERROR - Private SDK identity mismatch: $path. Do not reuse this cache."
        }
    }
}

function Use-AspireIpcSdk($Layout, $SystemHost, $Budget, [switch]$Create, [string]$ProtoOverlay = 'off') {
    $ErrorActionPreference = 'Stop'
    $system = Split-Path $SystemHost
    $sdk = 'sdk\11.0.100'
    $files = Get-AspireIpcFiles $ProtoOverlay
    $suffix = if ($ProtoOverlay -eq 'off') { '07751a59' } else { $ProtoOverlay }
    $root = Join-Path $Layout.Root "ipc-dotnet-$suffix"
    if ($Budget -notin '0','65536' -or !$Layout.Drive -or
        $env:MSBUILDLOGPACKETBATCHSIZE -or $env:MSBUILDNODEHANDSHAKESALT -or
        $env:HOBL_MSBUILD_IPC -or $env:HOBL_MSBUILD_IPC_COUNTS -or
        $env:MSBUILD_EXE_PATH -or $env:MSBuildSDKsPath -or $env:MSBUILDFORCEMULTITHREADED -or
        $env:MSBUILDDISABLEFEATURESFROMVERSION -or $env:MSBUILDNODECONNECTIONBUFFERSIZE) {
        throw ' ERROR - Unexpected IPC budget, workload drive or inherited MSBuild override.'
    }
    if ((Get-FileHash "$system\$sdk\$ipcCompilerPath").Hash -ne $ipcStockCompilerHash -or
        (Get-FileHash "$system\$sdk\Microsoft.Build.dll").Hash -ne 'F3D1EDD8F9D58E3581C10B81724849CF088C18CB449E8C56867FAD1FE52B4DBB' -or
        (Get-FileHash "$system\$sdk\Microsoft.Build.Framework.dll").Hash -ne '4F6D5A46F6EE4AB59AB0898A33277B8F339377CDE2E2A4366BA18D899F0FC374') {
        throw ' ERROR - Expected the prepared ARM64 SDK.'
    }
    foreach ($file in $files.Values) {
        if ($file.source -and (Get-FileHash -LiteralPath $file.source -Algorithm SHA256).Hash -ne $file.hash) {
            throw " ERROR - Invalid IPC payload: $($file.source)"
        }
    }

    # Copy once outside measurement. Never replace a file through a link to the installed SDK.
    if ($Create -and !(Test-Path -LiteralPath $root)) {
        $stage = (New-Item -ItemType Directory -Path "$root.$([guid]::NewGuid())").FullName
        [IO.File]::Copy($SystemHost, "$stage\dotnet.exe")
        foreach ($part in 'host','shared','packs','sdk-manifests','library-packs',$sdk) {
            if (!(Test-Path -LiteralPath "$system\$part")) { continue }
            & robocopy.exe "$system\$part" "$stage\$part" /E /XJ /R:1 /W:1 /NJH /NJS /NFL /NDL /NP | Out-Null
            if ($LASTEXITCODE -ge 8) { throw " ERROR - Failed to copy private dotnet component $part." }
        }
        foreach ($part in $files.Keys) {
            $file = $files[$part]
            if ($file.source) { [IO.File]::Copy($file.source, "$stage\$sdk\$part", $true) }
        }
        Assert-AspireIpcFiles "$stage\$sdk" $files
        [IO.File]::WriteAllText("$stage\hobl-ipc.sha256", $ipcHash)
        [IO.Directory]::Move($stage, $root)
    }
    foreach ($part in '', 'sdk', $sdk, "$sdk\Roslyn", "$sdk\Roslyn\bincore", 'host', 'shared') {
        if ((Get-Item -LiteralPath "$root\$part" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw " ERROR - Redirected private SDK path: $part"
        }
    }
    if ([IO.File]::ReadAllText("$root\hobl-ipc.sha256") -ne $ipcHash) {
        throw ' ERROR - Private SDK identity mismatch. Do not reuse this cache.'
    }
    Assert-AspireIpcFiles "$root\$sdk" $files
    if ($ProtoOverlay -ne 'off') {
        foreach ($part in 'Roslyn\bincore\Microsoft.CodeAnalysis.dll', 'Microsoft.Build.Tasks.Core.dll', 'Microsoft.NET.HostModel.dll') {
            if (!$files.ContainsKey($part) -and
                (Get-FileHash "$root\$sdk\$part").Hash -ne (Get-FileHash "$system\$sdk\$part").Hash) {
                throw " ERROR - Unexpected private SDK change: $part"
            }
        }
    }
    foreach ($part in 'dotnet.exe', "$sdk\MSBuild.exe", "$sdk\MSBuild.dll", "$sdk\Microsoft.Build.Framework.dll", "$sdk\MSBuild.runtimeconfig.json") {
        if ((Get-FileHash "$root\$part").Hash -ne (Get-FileHash "$system\$part").Hash) {
            throw " ERROR - Private and installed SDK disagree: $part"
        }
    }
    $env:DOTNET_ROOT = $env:DOTNET_ROOT_ARM64 = $env:DOTNET_INSTALL_DIR = $root
    $env:DOTNET_HOST_PATH = "$root\dotnet.exe"
    $env:Path = "$root;$env:Path"
    $env:MSBUILDNODEHANDSHAKESALT = if ($ProtoOverlay -eq 'off') { 'hobl-aspire-ipc-07751a59' } else { "hobl-aspire-$ProtoOverlay" }
    $env:MSBUILDLOGPACKETBATCHSIZE = $Budget
    if ($Create) {
        $env:HOBL_MSBUILD_IPC = (New-Item -ItemType Directory -Path "$scriptDrive\hobl_data\ipc").FullName
    }
    Write-Host "-- Private IPC root=$root budget=$Budget engine=$ipcHash"
    return $env:DOTNET_HOST_PATH
}

function Write-AspireIpcEvidence($Workers, $Round, $Budget, $Counts) {
    $dir = $env:HOBL_MSBUILD_IPC
    $ids = @($Workers | Sort-Object -Unique)
    if (!$ids.Count -or (Get-FileHash "$sdkDir\Microsoft.Build.dll").Hash -ne $ipcHash) {
        throw ' ERROR - Missing private workers or engine changed.'
    }
    foreach ($worker in $ids) {
        if ([IO.File]::ReadAllText("$dir\$worker.worker") -ne "$Budget,$ipcMvid") {
            throw " ERROR - Mismatched batch budget or module for worker $worker."
        }
    }
    $info = [ordered]@{
        loop = $Round; batch = [int]$Budget; engine = $ipcHash; mvid = $ipcMvid
        workers = $ids; counting = [bool]$Counts
    }
    if ($Counts) {
        $deadline = [datetime]::UtcNow.AddSeconds(10)
        do {
            $files = @(Get-ChildItem -LiteralPath $dir -File -Filter "$Round-*.counts")
            if ($files.Count -ge $ids.Count) { break }
            Start-Sleep -Milliseconds 100
        } while ([datetime]::UtcNow -lt $deadline)
        $seen = @()
        $total = [long[]]::new(7)
        foreach ($file in $files) {
            $worker = [int]($file.Name.Split('-')[1])
            $seen += $worker
            $row = [long[]]([IO.File]::ReadAllText($file.FullName).Split(','))
            $logs, $control, $bytes, $writes, $written, $logWrites, $shutdowns = $row
            if ($row.Count -ne 7 -or $shutdowns -ne 1 -or $bytes -le 0 -or $bytes -ne $written -or
                $control -lt 1 -or $logWrites -gt $logs -or $writes -ne $control + $logWrites -or
                ($logs -gt 0 -and $logWrites -lt 1) -or ($Budget -eq '0' -and $logWrites -ne $logs)) {
                throw " ERROR - Incomplete or inconsistent packet counts: $($file.Name)"
            }
            foreach ($i in 0..6) { $total[$i] += $row[$i] }
        }
        if (($ids -join ',') -ne (($seen | Sort-Object) -join ',')) {
            throw " ERROR - Missing, duplicate or foreign worker connection at loop $Round."
        }
        $info.logs, $info.controls, $info.frameBytes, $info.writes, $info.writtenBytes, $info.logWrites, $info.shutdowns = $total
        Write-Host "-- IPC loop=$Round logs=$($info.logs) controls=$($info.controls) writes=$($info.writes) bytes=$($info.writtenBytes)"
    }
    $info | ConvertTo-Json -Depth 4 -Compress | Add-Content -LiteralPath "$dir\summary.ndjson" -Encoding utf8
}
