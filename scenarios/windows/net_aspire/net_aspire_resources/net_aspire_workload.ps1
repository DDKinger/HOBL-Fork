# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$aspireCommit = '23127cfd3d0233fb92c258e9cbbb441d6fa00364'

function Get-AspireLayout([string]$Drive) {
    if (!$Drive) {
        return @{
            Source = "$(Split-Path -Qualifier $PSScriptRoot)\aspire"
            Packages = Join-Path $env:USERPROFILE '.nuget\packages'
        }
    }
    if ($Drive -notmatch '\A[A-Za-z]:\z') { throw " ERROR - Invalid workload drive: $Drive" }
    $root = "$Drive\hobl_workloads\net_aspire"
    return @{
        Root = $root
        Source = "$root\aspire"
        Packages = "$root\cache\nuget-packages"
        Http = "$root\cache\nuget-http-cache"
        Temp = "$root\cache\tmp"
        Receipt = "$root\hobl.json"
    }
}

function Initialize-AspireWorkload([string]$Drive, [switch]$Prep, [switch]$Teardown) {
    $layout = Get-AspireLayout $Drive
    if (!$Drive) { return $layout }
    $ErrorActionPreference = 'Stop'
    $letter = $Drive[0]
    $marker = "$(Split-Path -Qualifier $PSScriptRoot)\hobl_bin\prep_status\net_aspire10_drive_$letter"
    try {
        if (!(Test-Path -LiteralPath "$Drive\")) { throw "Missing volume $Drive" }
        $vol = Get-Volume -DriveLetter $letter
        $disk = Get-Partition -DriveLetter $letter | Get-Disk
        $serial = (Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$Drive'").VolumeSerialNumber
        if (!$serial -or $vol.DriveType -ne 'Fixed' -or !$disk -or $disk.BusType -in 'USB','File Backed Virtual') {
            throw "Expected a local fixed volume: $Drive"
        }
        $expectedFS = if ($Drive -eq $env:SystemDrive) { 'NTFS' } else { 'ReFS' }
        if ($vol.FileSystem -ne $expectedFS) { throw "Expected $expectedFS on $Drive, found $($vol.FileSystem)" }
        if ($disk.IsReadOnly) { throw "Read-only disk: $Drive" }
        $minFree = if ($Prep) { 20GB } else { 5GB }
        if (!$Teardown -and $vol.SizeRemaining -lt $minFree) {
            throw "Insufficient space on $Drive ($($vol.SizeRemaining) bytes free, need $minFree)"
        }
        $query = (fsutil devdrv query $Drive 2>&1 | ForEach-Object { "$_".Trim() }) -join ' '
        $code = $LASTEXITCODE
        Write-Host "-- fsutil devdrv query $Drive (exit=$code): $query"
        $dev = if ($query -match 'not a (dev drive|developer volume)|not a dev volume') { 'no' }
               elseif ($code) { throw "fsutil devdrv query failed on $Drive (exit=$code): $query" }
               elseif ($query -match 'untrusted|not trusted') { 'untrusted' }
               elseif ($query -match 'trusted (developer volume|dev drive)') { 'trusted' }
               else { 'unknown' }
        $layout.Drive = $Drive
        $layout.FileSystem = $vol.FileSystem
        $layout.DevDrive = $dev
        $layout.Disk = $disk.Number
        Write-Host "-- Volume $Drive serial=$serial filesystem=$($vol.FileSystem) devdrive=$dev type=$($vol.DriveType) disk=$($disk.Number) bus=$($disk.BusType) size=$($vol.Size) free=$($vol.SizeRemaining) cluster=$($vol.AllocationUnitSize)"

        $root = $layout.Root
        foreach ($path in @("$Drive\hobl_workloads", $root, $layout.Receipt, $layout.Source, "$root\cache",
                            $layout.Packages, $layout.Http, $layout.Temp, "$($layout.Source)\artifacts")) {
            if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing redirected workload path: $path"
            }
        }
        if ($Prep -and !(Test-Path -LiteralPath $root)) {
            $created = New-Item -ItemType Directory -Path $root
            $receipt = @{ volume=$serial; commit=$aspireCommit; owner='HOBL.net_aspire' } | ConvertTo-Json
            New-Item -ItemType File -Path $created.FullName -Name 'hobl.json' -Value $receipt | Out-Null
        }
        if (!(Test-Path -LiteralPath $layout.Receipt -PathType Leaf)) {
            throw "Missing ownership receipt; do not adopt an existing directory. Check $root and remove stale marker $marker before re-prep."
        }
        $record = Get-Content -LiteralPath $layout.Receipt -Raw | ConvertFrom-Json
        if ($record.owner -ne 'HOBL.net_aspire' -or $record.volume -ne $serial -or $record.commit -ne $aspireCommit) {
            throw "Volume or checkout mismatch. Check $root and remove stale marker $marker before re-prep."
        }
        if (!$Prep) {
            if (!(Test-Path -LiteralPath "$($layout.Source)\Aspire.slnx" -PathType Leaf)) {
                throw "Missing Aspire checkout. Remove $marker and re-prep."
            }
            $head = git -C $layout.Source rev-parse HEAD
            if ($LASTEXITCODE -or $head -ne $aspireCommit) { throw "Unexpected Aspire commit $head. Check $root and re-prep using $marker." }
            Write-Host "-- Workload Aspire commit: $head"
        }
        foreach ($path in $layout.Packages, $layout.Http, $layout.Temp) {
            if ($Prep) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
            if (!(Test-Path -LiteralPath $path -PathType Container)) { throw "Missing $path. Remove $marker and re-prep." }
        }
        $probe = Join-Path $layout.Temp ([guid]::NewGuid().ToString())
        New-Item -ItemType File -Path $probe | Out-Null
        Remove-Item -LiteralPath $probe
        $env:NUGET_PACKAGES = $layout.Packages
        $env:NUGET_HTTP_CACHE_PATH = $layout.Http
        $env:TEMP = $env:TMP = $layout.Temp
        Write-Host "-- Source=$($layout.Source) NUGET_PACKAGES=$env:NUGET_PACKAGES NUGET_HTTP_CACHE_PATH=$env:NUGET_HTTP_CACHE_PATH TEMP=$env:TEMP TMP=$env:TMP"
        return $layout
    } catch {
        throw " ERROR - Aspire workload $Drive $($_.Exception.Message)"
    }
}
