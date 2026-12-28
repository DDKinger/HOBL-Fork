# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

function Start-AspireCpuAccount([string]$DotnetExe, [int]$Loop, [string]$LogDirectory) {
    $dll = Join-Path $PSScriptRoot 'cpu_account\cpu-account.dll'
    if ((Get-FileHash -LiteralPath $dll -ErrorAction Stop).Hash -ne '407694854E1C749B1E37A372D751706BA3582ECAF1B2F67A8C3EEF5F8FC7E7A2') {
        throw " ERROR - Unexpected CPU sampler: $dll"
    }
    $out = Join-Path $LogDirectory 'cpu_account'
    New-Item -ItemType Directory -Path $out -Force -ErrorAction Stop | Out-Null
    $prefix = "$out\loop$Loop"
    $account = @{ Prefix=$prefix; Stop="$prefix.stop"; Ready="$prefix.ready"; Loop=$Loop }
    if ((Test-Path -LiteralPath "$prefix.json") -or (Test-Path -LiteralPath $account.Stop) -or
        (Test-Path -LiteralPath $account.Ready)) {
        throw " ERROR - Existing CPU sample or control file at $prefix."
    }
    $toolArgs = @("`"$dll`"", 'run', "`"$prefix`"", '--stop-file', "`"$($account.Stop)`"",
                  '--ready-file', "`"$($account.Ready)`"", '--parent-pid', $PID, '--loop', $Loop)
    $account.Process = Start-Process -FilePath $DotnetExe -ArgumentList $toolArgs -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$prefix.log" -RedirectStandardError "$prefix.err.log" -ErrorAction Stop
    $deadline = (Get-Date).AddSeconds(60)
    while (!(Test-Path -LiteralPath $account.Ready) -and !$account.Process.HasExited -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    if ($account.Process.HasExited -or !(Test-Path -LiteralPath $account.Ready)) {
        if (!$account.Process.HasExited) { $account.Process.Kill() }
        throw " ERROR - CPU sampler did not start. Check $prefix.err.log."
    }
    return $account
}

function Stop-AspireCpuAccount($Account) {
    try {
        New-Item -ItemType File -Path $Account.Stop -ErrorAction Stop | Out-Null
        if (!$Account.Process.WaitForExit(120000)) {
            throw " ERROR - CPU sampler timed out: $($Account.Prefix)"
        }
    } finally {
        if (!$Account.Process.HasExited) { $Account.Process.Kill() }
    }
    if ($Account.Process.ExitCode -or !(Test-Path -LiteralPath "$($Account.Prefix).json")) {
        throw " ERROR - CPU sampler failed. Check $($Account.Prefix).err.log."
    }
    Remove-Item -LiteralPath $Account.Ready, $Account.Stop -ErrorAction Stop
    $sample = Get-Content -LiteralPath "$($Account.Prefix).json" -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($sample.loop -ne $Account.Loop -or $sample.stop_reason -ne 'stop file' -or $sample.window_s -le 0) {
        throw " ERROR - Incomplete CPU window: $($Account.Prefix)"
    }
    Write-Host "-- CPU sample: $($Account.Prefix).json"
    Get-Content -LiteralPath "$($Account.Prefix).log" -TotalCount 1 | Write-Host
}

function Start-AspireCpuTrace([string]$LogDirectory, [int]$Loop) {
    $profile = Join-Path $PSScriptRoot 'aspire_cpu.wprp'
    $file = Join-Path $LogDirectory "net_aspire_cpu_loop$Loop.etl"
    if ((Test-Path -LiteralPath $file) -or !(Test-Path -LiteralPath $profile -PathType Leaf)) {
        throw ' ERROR - Existing CPU trace or missing WPR profile.'
    }
    $instance = 'HoblAspire' + [guid]::NewGuid().ToString('N')
    Write-Host "-- WPR CPU loop $Loop instance=$instance"
    $result = & wpr.exe -start "$profile!AspireCpu" -filemode -instancename $instance 2>&1
    if ($LASTEXITCODE) { throw " ERROR - WPR start failed: $result" }
    return @{ Instance=$instance; File=$file }
}

function Stop-AspireCpuTrace($Trace) {
    try {
        $result = & wpr.exe -stop $Trace.File -compress -skipPdbGen -instancename $Trace.Instance 2>&1
        if ($LASTEXITCODE) { throw " ERROR - WPR stop failed: $result" }
    } catch {
        # Never cancel the default recorder or another study's session.
        & wpr.exe -cancel -instancename $Trace.Instance 2>&1 | Out-Null
        throw
    }
    if (!(Get-Item -LiteralPath $Trace.File -ErrorAction Stop).Length) { throw ' ERROR - Empty CPU trace.' }
    Write-Host "-- Saved WPR CPU trace: $($Trace.File)"
}
