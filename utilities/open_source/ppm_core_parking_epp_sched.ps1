# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [Parameter(Mandatory)][ValidateSet('Apply', 'Restore')][string]$Action,
    [ValidateRange(0, 100)][int]$CpMinCores = 100,
    [ValidateRange(0, 100)][int]$Epp = 0,
    [ValidateRange(0, 5)][int]$SchedPolicy = 2
)

$ErrorActionPreference = 'Stop'

$scriptDrive = Split-Path -Qualifier $PSScriptRoot
$dataDir = Join-Path "$scriptDrive\hobl_data" 'ppm_core_parking_epp_sched'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
$stateFile = Join-Path $PSScriptRoot 'ppm_core_parking_epp_sched.pending'

$subProc = '54533251-82be-4824-96c1-47b60b740d00'
$bestPerfOverlay = 'ded574b5-45a0-4f42-8737-46345c09c238'

$targets = @(
    @{ Name = 'CPMINCORES';       Guid = '0cc5b647-c1df-4637-891a-dec35c318583'; Value = $CpMinCores  },
    @{ Name = 'CPMINCORES1';      Guid = '0cc5b647-c1df-4637-891a-dec35c318584'; Value = $CpMinCores  },
    @{ Name = 'PERFEPP';          Guid = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'; Value = $Epp         },
    @{ Name = 'PERFEPP1';         Guid = '36687f9e-e3a5-4dbf-b1dc-15eb381c6864'; Value = $Epp         },
    @{ Name = 'SCHEDPOLICY';      Guid = '93b8b6dc-0698-4d1c-9ee4-0644e900c85d'; Value = $SchedPolicy },
    @{ Name = 'SHORTSCHEDPOLICY'; Guid = 'bae08b81-2d5e-4688-ad6a-13243356654b'; Value = $SchedPolicy }
)

if (-not ('HoblCpuSetProbe' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class HoblCpuSetProbe {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemCpuSetInformation(IntPtr info, uint bufLen, out uint retLen, IntPtr proc, uint flags);

    [DllImport("kernel32.dll")]
    private static extern bool GetSystemPowerStatus([Out] byte[] status);

    public static bool IsOnAC() {
        byte[] status = new byte[12];
        return GetSystemPowerStatus(status) && status[0] == 1;
    }

    public static string DumpParked() {
        uint len = 0;
        GetSystemCpuSetInformation(IntPtr.Zero, 0, out len, IntPtr.Zero, 0);
        if (len == 0) return " ERROR - GetSystemCpuSetInformation returned len=0";
        IntPtr buf = Marshal.AllocHGlobal((int)len);
        try {
            if (!GetSystemCpuSetInformation(buf, len, out len, IntPtr.Zero, 0)) {
                return " ERROR - GetSystemCpuSetInformation failed";
            }
            var lines = new List<string>();
            int parkedCount = 0, total = 0;
            uint off = 0;
            while (off < len) {
                uint size = (uint)Marshal.ReadInt32(buf, (int)off);
                uint type = (uint)Marshal.ReadInt32(buf, (int)off + 4);
                if (type == 0) {
                    byte cpu   = Marshal.ReadByte(buf, (int)off + 14);
                    byte llc   = Marshal.ReadByte(buf, (int)off + 16);
                    byte eff   = Marshal.ReadByte(buf, (int)off + 18);
                    byte flags = Marshal.ReadByte(buf, (int)off + 19);
                    byte sched = Marshal.ReadByte(buf, (int)off + 20);
                    int parked = flags & 1;
                    if (parked != 0) parkedCount++;
                    total++;
                    lines.Add(string.Format("cpu={0:D2} eff={1} sched={2} llc={3:D2} parked={4}", cpu, eff, sched, llc, parked));
                }
                if (size == 0) break;
                off += size;
            }
            lines.Insert(0, string.Format("SUMMARY: total={0} parked={1} awake={2}", total, parkedCount, total - parkedCount));
            return string.Join("\n", lines);
        } finally {
            Marshal.FreeHGlobal(buf);
        }
    }
}
"@
}

function Invoke-PowerCfg([string[]]$PowerCfgArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & powercfg @PowerCfgArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{ ExitCode = $code; Output = $out }
}

function Get-HiddenAcValue([string]$scheme, [string]$settingGuid) {
    $res = Invoke-PowerCfg @('/qh', $scheme, $subProc, $settingGuid)
    if ($res.ExitCode -ne 0) { throw " ERROR - Cannot read $scheme / $settingGuid." }
    $line = $res.Output | Select-String 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)' | Select-Object -First 1
    if ($line) { return [Convert]::ToInt32($line.Matches[0].Groups[1].Value, 16) }
    if ($scheme -eq $bestPerfOverlay -and (($res.Output -join "`n") -match 'Current AC Power Setting Index:\s*None' -or
        ($res.Output -join "`n") -notmatch $settingGuid)) { return $null }
    throw " ERROR - Cannot identify AC value for $scheme / $settingGuid."
}

function Set-StudyValues($state, [switch]$Restore) {
    $errors = @()
    foreach ($entry in $state.entries) {
        $value = if ($Restore) { $entry.original } else { $entry.requested }
        if ($null -eq $entry.original -or $entry.original -eq $entry.requested) { continue }
        $res = Invoke-PowerCfg @('/setacvalueindex', $entry.scheme, $subProc, $entry.guid, "$value")
        if ($res.ExitCode -ne 0) { $errors += "write $($entry.scheme) / $($entry.name)" }
    }
    if ((Invoke-PowerCfg @('/setactive', $state.schemeGuid)).ExitCode -ne 0) { $errors += 'activate scheme' }
    Start-Sleep -Seconds 2
    foreach ($entry in $state.entries) {
        $expected = if ($Restore -or $null -eq $entry.original) { $entry.original } else { $entry.requested }
        $actual = Get-HiddenAcValue $entry.scheme $entry.guid
        if ($actual -ne $expected) { $errors += "verify $($entry.scheme) / $($entry.name): $actual vs $expected" }
    }
    if ($errors.Count) { throw " ERROR - PPM policy: $($errors -join '; ')" }
}

function Restore-StudyValues {
    $saved = Get-Content -Raw -LiteralPath $stateFile | ConvertFrom-Json
    if ($saved.schemeGuid -notmatch '^[a-fA-F0-9-]{36}$' -or $saved.entries.Count -ne 2 * $targets.Count) {
        throw " ERROR - Invalid PPM recovery state: $stateFile"
    }
    foreach ($entry in $saved.entries) {
        if ($entry.scheme -notin @($saved.schemeGuid, $bestPerfOverlay) -or $entry.guid -notin $targets.Guid) {
            throw " ERROR - Unexpected PPM recovery key in $stateFile."
        }
    }
    Set-StudyValues $saved -Restore
    Remove-Item -LiteralPath $stateFile -Force
    Write-Host 'PPM RESTORE VERIFIED: original scheme and overlay AC values'
}

if ($Action -eq 'Apply') {
    if (Test-Path -LiteralPath $stateFile) { throw " ERROR - Recover $stateFile before applying another policy." }
    if (![HoblCpuSetProbe]::IsOnAC()) { throw ' ERROR - PPM study requires AC power.' }
    $activeRes = Invoke-PowerCfg @('/getactivescheme')
    if ($activeRes.ExitCode -ne 0) {
        Write-Host " ERROR - powercfg /getactivescheme failed."
        exit 1
    }
    $activeLine = ($activeRes.Output | Out-String)
    if ($activeLine -notmatch '([0-9a-fA-F-]{36})') { throw ' ERROR - Missing active scheme ID.' }
    $schemeGuid = $Matches[1]

    (Invoke-PowerCfg @('/qh', $schemeGuid, $subProc)).Output | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'ppm_before.txt')
    $parkBefore = [HoblCpuSetProbe]::DumpParked()
    $parkBefore | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'parked_before.txt')
    Write-Host "PPM BEFORE ($schemeGuid): $($parkBefore.Split("`n")[0])"

    # An unset overlay key inherits the scheme value; do not create a persistent override.
    $entries = foreach ($scheme in @($schemeGuid, $bestPerfOverlay)) {
        foreach ($t in $targets) {
            $orig = Get-HiddenAcValue $scheme $t.Guid
            @{ scheme=$scheme; name=$t.Name; guid=$t.Guid; original=$orig; requested=$t.Value }
        }
    }
    $saved = @{ schemeGuid=$schemeGuid; entries=$entries }
    $saved | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 -LiteralPath $stateFile
    Copy-Item -LiteralPath $stateFile -Destination (Join-Path $dataDir 'saved_state.json')
    try {
        Set-StudyValues $saved
        Write-Host "PPM VERIFIED: AC cp_min_cores=$CpMinCores epp=$Epp sched_policy=$SchedPolicy"
        (Invoke-PowerCfg @('/qh', $schemeGuid, $subProc)).Output | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'ppm_after.txt')
        $parkFinal = [HoblCpuSetProbe]::DumpParked()
        $parkFinal | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'parked_after.txt')
        Write-Host "PPM FINAL: $($parkFinal.Split("`n")[0])"
    } catch {
        Restore-StudyValues
        throw
    }
} elseif ($Action -eq 'Restore') {
    if (-not (Test-Path -LiteralPath $stateFile)) {
        Write-Host "No saved PPM state to restore."
        return
    }
    $schemeGuid = (Get-Content -Raw -LiteralPath $stateFile | ConvertFrom-Json).schemeGuid
    Restore-StudyValues

    (Invoke-PowerCfg @('/qh', $schemeGuid, $subProc)).Output | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'ppm_restored.txt')
    $parkRestored = [HoblCpuSetProbe]::DumpParked()
    $parkRestored | Set-Content -Encoding utf8 -LiteralPath (Join-Path $dataDir 'parked_restored.txt')
    Write-Host "PPM RESTORED: $($parkRestored.Split("`n")[0])"
}
