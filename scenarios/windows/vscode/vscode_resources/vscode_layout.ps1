#requires -Version 7.0

$journal = "$env:SystemDrive\hobl_bin\vscode_p4.pending"

function Get-BuildPaths([string]$Letter) {
    if ($Letter -notin 'C', 'D') { throw 'Invalid P4 volume' }
    $root = "${Letter}:\vsc4"
    "$root\s", "$root\npm", "$root\tmp", "$env:ProgramFiles\nodejs"
}

function Get-ProtectionPaths {
    (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } |
        ForEach-Object { $_.TrimEnd('\') } | Sort-Object -Unique
}

function Restore-BuildPaths {
    if (!(Test-Path -LiteralPath $journal)) { return }
    $added = @(Get-Content -LiteralPath $journal -ErrorAction Stop)
    $allowed = @(Get-BuildPaths C) + @(Get-BuildPaths D)
    if (!$added.Count -or ($added | Where-Object { $_ -notin $allowed })) { throw 'Unexpected P4 journal contents' }
    $now = @(Get-ProtectionPaths)
    $remove = @($added | Where-Object { $_ -in $now })
    if ($remove.Count) { Remove-MpPreference -ExclusionPath $remove -ErrorAction Stop }
    $remaining = @(Get-ProtectionPaths)
    if ($added | Where-Object { $_ -in $remaining }) { throw 'P4 cleanup failed; journal retained' }
    Remove-Item -LiteralPath $journal -ErrorAction Stop
    Write-Host "Verified removal of $($added.Count) P4 paths"
}

function Test-BuildRecorder {
    $status = wpr -status 2>&1 | Out-String
    Log $status.Trim()
    if ($status -notmatch 'WPR is not recording') { throw 'Require idle WPR for timing' }
}

function Initialize-BuildLayout([string]$Letter) {
    Restore-BuildPaths
    Test-BuildRecorder
    $volume = Get-Volume -DriveLetter $Letter
    $disk = Get-Partition -DriveLetter $Letter | Get-Disk
    $expected = if ($Letter -eq 'C') { 'NTFS' } else { 'ReFS' }
    if ($volume.FileSystem -ne $expected -or $volume.DriveType -ne 'Fixed' -or
        $volume.SizeRemaining -lt 12GB -or $disk.Number -ne (Get-Partition -DriveLetter C | Get-Disk).Number) {
        throw "Expected a local $expected volume with available space on the OS disk"
    }
    Log "boot=$((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')) disk=$($disk.Number) filesystem=$expected"
    if ($Letter -ne 'C') {
        $query = fsutil devdrv query "${Letter}:" 2>&1 | Out-String
        Log $query.Trim()
        if ($LASTEXITCODE -or $query -notmatch 'a trusted (developer volume|dev drive)') { throw 'Expected trusted Dev Drive' }
    }
    $root = "${Letter}:\vsc4"
    $paths = @(Get-BuildPaths $Letter)
    $marker = "$root\hobl-p4.txt"
    foreach ($dir in @($root, $marker) + $paths) {
        if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Redirected workload path: $dir"
        }
    }
    $stamp = 'HOBL.vscode.P4:df53daabb18cd157bdb08c7f01c34df936cf12f4'
    if (!(Test-Path -LiteralPath $root)) {
        New-Item -Path $root -ItemType Directory | Out-Null
        New-Item -Path $paths[1], $paths[2] -ItemType Directory | Out-Null
        $source = "$env:SystemDrive\vscode"
        Log "Staging $source into $($paths[0])"
        robocopy $source $paths[0] /E /SL /SJ /MT:8 /R:1 /W:1 /NFL /NDL /NP *> "${prefix}_stage.log"
        if ($LASTEXITCODE -ge 8) { throw 'Staging failed' }
        & $node "$PSScriptRoot\links.cjs" $source $paths[0]
        if ($LASTEXITCODE) { throw 'Could not localize npm links' }
        Set-Content -LiteralPath $marker -Value $stamp
    }
    if ((Get-Content -LiteralPath $marker -Raw).Trim() -ne $stamp) { throw 'Unrecognized P4 directory' }
    foreach ($dir in $paths) {
        if (!(Test-Path -LiteralPath $dir -PathType Container)) { throw "Missing $dir" }
    }
    $env:npm_config_cache = $paths[1]
    $env:TEMP = $env:TMP = $paths[2]
    Set-Location -LiteralPath $paths[0]
    $cache = & $npm config get cache 2>$null
    if ($LASTEXITCODE -or $cache -ne $paths[1]) { throw "Unexpected npm cache: $cache" }
    Log "source=$pwd cache=$cache TEMP=$env:TEMP TMP=$env:TMP Node=$node"
}

function Enter-BuildProtection {
    if (!(Get-MpComputerStatus).RealTimeProtectionEnabled) { throw 'Require active real-time protection' }
    $script:baseline = @(Get-ProtectionPaths)
    $paths = @(Get-BuildPaths $Layout)
    $added = @($paths | Where-Object { $_ -notin $baseline })
    Log "Defender realtime=True baseline=$($baseline.Count) requested=$Exclusions performance=$((Get-MpPreference).PerformanceModeStatus)"
    if ($Exclusions -and $added.Count) {
        Set-Content -LiteralPath $journal -Value $added
        Add-MpPreference -ExclusionPath $added -ErrorAction Stop
    }
    $active = @(Get-ProtectionPaths)
    $covered = @($paths | Where-Object { $_ -in $active })
    Log "Workload exclusions: $($covered.Count) of $($paths.Count)"
    if ($covered.Count -ne ($Exclusions * $paths.Count)) { throw 'Unexpected path protection state' }
}

function Exit-BuildProtection {
    Restore-BuildPaths
    $final = @(Get-ProtectionPaths)
    if (($final -join "`n") -ne ($baseline -join "`n") -or !(Get-MpComputerStatus).RealTimeProtectionEnabled) {
        throw 'Defender state changed'
    }
    Log "Verified Defender path baseline restored count=$($final.Count) realtime=True"
    Test-BuildRecorder
}
