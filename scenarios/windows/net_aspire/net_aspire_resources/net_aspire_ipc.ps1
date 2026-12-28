# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$ipcHash = '07751A59C48ABA2C317888FF57D660B4EDA819113E69AEBD14DA62D60426E82E'
$ipcMvid = '1a1e7161-cdf3-4725-bab9-47ed40b2e7f1'
$ipcCompilerHash = '51BF168831E815D277402B6BBF7EB4C6E7544DFB66D99ABE7B1142BD63C6E065'

function Use-AspireIpcSdk($Layout, $SystemHost, $Budget, [switch]$Create) {
    $ErrorActionPreference = 'Stop'
    $system = Split-Path $SystemHost
    $sdk = 'sdk\11.0.100'
    $root = Join-Path $Layout.Root 'ipc-dotnet-07751a59'
    $payload = "$PSScriptRoot\ipc\Microsoft.Build.dll"
    if ($Budget -notin '0','65536' -or $Layout.Drive -ne $env:SystemDrive -or
        $env:MSBUILDLOGPACKETBATCHSIZE -or $env:MSBUILDNODEHANDSHAKESALT -or
        $env:HOBL_MSBUILD_IPC -or $env:HOBL_MSBUILD_IPC_COUNTS -or
        $env:MSBUILD_EXE_PATH -or $env:MSBuildSDKsPath -or $env:MSBUILDFORCEMULTITHREADED -or
        $env:MSBUILDDISABLEFEATURESFROMVERSION -or $env:MSBUILDNODECONNECTIONBUFFERSIZE) {
        throw ' ERROR - Unexpected IPC budget, workload drive or inherited MSBuild override.'
    }
    if ((Get-FileHash $payload).Hash -ne $ipcHash -or
        (Get-FileHash "$PSScriptRoot\VBCSCompiler.dll").Hash -ne $ipcCompilerHash -or
        (Get-FileHash "$system\$sdk\Roslyn\bincore\VBCSCompiler.dll").Hash -ne '34FBEC0FE27FB2A42A25072CE6F411C1304209A2314760259DE6A786F1ECCDD0' -or
        (Get-FileHash "$system\$sdk\Microsoft.Build.dll").Hash -ne 'F3D1EDD8F9D58E3581C10B81724849CF088C18CB449E8C56867FAD1FE52B4DBB' -or
        (Get-FileHash "$system\$sdk\Microsoft.Build.Framework.dll").Hash -ne '4F6D5A46F6EE4AB59AB0898A33277B8F339377CDE2E2A4366BA18D899F0FC374') {
        throw ' ERROR - Expected the prepared ARM64 SDK and verified MSBuild and B payloads.'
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
        [IO.File]::Copy($payload, "$stage\$sdk\Microsoft.Build.dll", $true)
        [IO.File]::Copy("$PSScriptRoot\VBCSCompiler.dll", "$stage\$sdk\Roslyn\bincore\VBCSCompiler.dll", $true)
        [IO.File]::WriteAllText("$stage\hobl-ipc.sha256", $ipcHash)
        [IO.Directory]::Move($stage, $root)
    }
    foreach ($part in '', 'sdk', $sdk, "$sdk\Roslyn", "$sdk\Roslyn\bincore", 'host', 'shared') {
        if ((Get-Item -LiteralPath "$root\$part" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw " ERROR - Redirected private SDK path: $part"
        }
    }
    if ([IO.File]::ReadAllText("$root\hobl-ipc.sha256") -ne $ipcHash -or
        (Get-FileHash "$root\$sdk\Microsoft.Build.dll").Hash -ne $ipcHash -or
        (Get-FileHash "$root\$sdk\Roslyn\bincore\VBCSCompiler.dll").Hash -ne $ipcCompilerHash) {
        throw ' ERROR - Private SDK identity mismatch. Do not reuse this cache.'
    }
    foreach ($part in 'dotnet.exe', "$sdk\MSBuild.exe", "$sdk\MSBuild.dll", "$sdk\Microsoft.Build.Framework.dll", "$sdk\MSBuild.runtimeconfig.json") {
        if ((Get-FileHash "$root\$part").Hash -ne (Get-FileHash "$system\$part").Hash) {
            throw " ERROR - Private and installed SDK disagree: $part"
        }
    }
    $env:DOTNET_ROOT = $env:DOTNET_ROOT_ARM64 = $env:DOTNET_INSTALL_DIR = $root
    $env:DOTNET_HOST_PATH = "$root\dotnet.exe"
    $env:Path = "$root;$env:Path"
    $env:MSBUILDNODEHANDSHAKESALT = 'hobl-aspire-ipc-07751a59'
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
