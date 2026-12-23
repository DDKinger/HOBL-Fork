# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

function Start-AspireCpuAccount([string]$DotnetExe, [int]$Loop) {
    $dll = Join-Path $PSScriptRoot 'cpu_account\cpu-account.dll'
    if (!(Test-Path -LiteralPath $dll -PathType Leaf)) { throw " ERROR - Missing CPU sampler: $dll" }
    $out = "$(Split-Path -Qualifier $PSScriptRoot)\hobl_data\cpu_account"
    New-Item -ItemType Directory -Path $out -Force -ErrorAction Stop | Out-Null
    $prefix = "$out\loop$Loop"
    $account = @{ Prefix=$prefix; Stop="$prefix.stop"; Ready="$prefix.ready" }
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
    New-Item -ItemType File -Path $Account.Stop -ErrorAction Stop | Out-Null
    if (!$Account.Process.WaitForExit(120000)) {
        $Account.Process.Kill()
        throw " ERROR - CPU sampler timed out: $($Account.Prefix)"
    }
    if ($Account.Process.ExitCode -or !(Test-Path -LiteralPath "$($Account.Prefix).json")) {
        throw " ERROR - CPU sampler failed. Check $($Account.Prefix).err.log."
    }
    Remove-Item -LiteralPath $Account.Ready, $Account.Stop -ErrorAction Stop
    Write-Host "-- CPU sample: $($Account.Prefix).json"
}
