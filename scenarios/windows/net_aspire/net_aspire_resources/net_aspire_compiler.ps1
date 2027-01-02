# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$shardPending = "$scriptDrive\hobl_bin\net_aspire_shards.pending"
$previewAnalyzerHash = 'EEB28504B425AA435ECFB0B9486C487F9E8C38F7D7BFC730E06790797092DA6E'

function Enable-AspireShards {
    $targets = Join-Path $PSScriptRoot 'vbcs_shards.targets'
    if ($env:CustomAfterMicrosoftCommonTargets -or !(Test-Path -LiteralPath $targets -PathType Leaf)) {
        throw " ERROR - Missing or conflicting MSBuild shard targets: $targets"
    }
    $tag = [guid]::NewGuid().ToString('N')
    Set-Content -LiteralPath $shardPending -Value $tag
    $env:NET_ASPIRE_VBCS_TAG = "$tag-"
    $env:NET_ASPIRE_VBCS_SHARDS = '4'
    $env:CustomAfterMicrosoftCommonTargets = $targets
    Write-Host "-- Compiler shards: 4, task=$tag"
}

function Stop-AspireShards {
    if (!(Test-Path -LiteralPath $shardPending)) { return }
    $tag = (Get-Content -LiteralPath $shardPending -Raw).Trim()
    if ($tag -notmatch '^[0-9a-f]{32}$') { throw " ERROR - Invalid recovery tag: $shardPending" }
    foreach ($i in 0..3) {
        & $dotnet $stock "-pipename:net-aspire-vbcs-$tag-$i" -shutdown
        if ($LASTEXITCODE) { throw " ERROR - Failed to shut down compiler shard $i." }
    }
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $remaining = Get-CimInstance Win32_Process -Filter "Name='VBCSCompiler.exe' OR Name='dotnet.exe'" |
            Where-Object { $_.CommandLine -like "*net-aspire-vbcs-$tag-*" }
        if (!$remaining) { break }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    if ($remaining) { throw ' ERROR - Compiler shard still active.' }
    Remove-Item -LiteralPath $shardPending
    Write-Host '-- Verified shutdown of 4 compiler shards'
}

function Test-AspireShards($Processes, $Previous) {
    $ids = foreach ($i in 0..3) {
        $pipe = "net-aspire-vbcs-$env:NET_ASPIRE_VBCS_TAG$i"
        $shard = @($Processes | Where-Object { $_.CommandLine -match "-pipename:$pipe(?!\w)" })
        if ($shard.Count -ne 1) { throw " ERROR - Expected exactly one compiler for $pipe." }
        $proc = Get-Process -Id $shard[0].ProcessId
        if ($proc.CPU -le $Previous[$proc.Id]) { throw " ERROR - No activity on compiler shard $pipe." }
        $Previous[$proc.Id] = $proc.CPU
        $proc.Id
    }
    Write-Host "-- Verified 4 compiler shards PID=$($ids -join ',')"
}

function Enable-AspireILLink {
    $targets = Join-Path $PSScriptRoot 'illink_analyzers_new.targets'
    if (!$WorkloadDrive -or $env:CustomAfterDirectoryBuildTargets -or !(Test-Path -LiteralPath $targets -PathType Leaf)) {
        throw ' ERROR - ILLink needs an explicit workload drive and an unused CustomAfterDirectoryBuildTargets.'
    }
    $flavors = @{
        'new' = @{
            tag = '61ec26b1'; folder = 'illink_analyzer'
            analyzer = 'EEB28504B425AA435ECFB0B9486C487F9E8C38F7D7BFC730E06790797092DA6E'
            codefix  = '7FEFE2006F60DD8DF32CC5BC65F44D7B3C86FCF9BF31D428A3795EBE21B5D265'
        }
        'control' = @{
            tag = '9cf426f9'; folder = 'illink_control'
            analyzer = '9CF426F9A293493E185A2B297568A885340C9551344F6DE46C7283A5A3B115EA'
            codefix  = 'D05ACFB88B2D08ED7720D61CB0B4A073A98D244BE7AB54468DB745A3E42465C4'
        }
        'valueset' = @{
            tag = '2c753791'; folder = 'illink_valueset'
            analyzer = '2C7537911C3881D5E96366F16F74AD230FF1DB25D092E264D4FF586F77DBF513'
            codefix  = 'D05ACFB88B2D08ED7720D61CB0B4A073A98D244BE7AB54468DB745A3E42465C4'
        }
    }
    $cfg = $flavors[$ILLinkFlavor]
    if (!$cfg) { throw " ERROR - Unknown ILLink flavor: $ILLinkFlavor" }
    $script:previewAnalyzerHash = $cfg.analyzer
    $dir = Join-Path $layout.Packages ".hobl-illink-$($cfg.tag)"
    if (!(Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw " ERROR - Redirected ILLink directory: $dir"
    }
    $files = @{
        'ILLink.RoslynAnalyzer.dll'  = $cfg.analyzer
        'ILLink.CodeFixProvider.dll' = $cfg.codefix
    }
    foreach ($name in $files.Keys) {
        $dest = Join-Path $dir $name
        if (!(Test-Path -LiteralPath $dest)) { [IO.File]::Copy("$PSScriptRoot\$($cfg.folder)\$name", $dest) }
        if ((Get-Hash $dest) -ne $files[$name]) { throw " ERROR - Unexpected ILLink file: $dest" }
    }
    $env:NET_ASPIRE_ILLINK_DIR = $dir
    $env:CustomAfterDirectoryBuildTargets = $targets
    Write-Host "-- ILLink flavor=$ILLinkFlavor, verified hashes in $dir"
}

function Test-AspireILLink {
    $build = [IO.File]::ReadAllText("$scriptDrive\hobl_data\net_aspire_build.log")
    $analyzer = "$env:NET_ASPIRE_ILLINK_DIR\ILLink.RoslynAnalyzer.dll"
    if ($build -match 'warning CS(8032|9057).*ILLink' -or
        $build -notmatch "HOBL ILLink [^\r\n]*$([regex]::Escape($analyzer))") {
        throw ' ERROR - Missing or incompatible ILLink analyzer in the timed build.'
    }
    Write-Host "-- Verified ILLink analyzer: $analyzer"
}
