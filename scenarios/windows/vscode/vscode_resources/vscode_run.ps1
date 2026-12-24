#requires -Version 7.0
param(
    [string]$LogFile = '',
    [ValidateRange(1, 2147483647)][int]$Loop = 1,
    [ValidateSet('clean', 'incremental')][string]$Mode = 'clean'
)

$ErrorActionPreference = 'Stop'
$drive = Split-Path -Qualifier $PSScriptRoot
$data = "$drive\hobl_data"
$helpers = "$PSScriptRoot\..\vscode_benchmark"
$arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
$prefix = "$data\vscode_${Loop}_${Mode}_${PID}"
if (!$LogFile) { $LogFile = "${prefix}_run.log" }
$metrics = "$data\vscode_results.csv"
$iterations = "$data\vscode_iterations.tsv"
$timestamp = [DateTime]::UtcNow.ToString('o')
$elapsed = $detail = ''
$code = 1
$edited = $false

function Log([string]$message) {
    Write-Host $message
    Add-Content -LiteralPath $LogFile -Value $message -Encoding utf8
}

function Check-Benchmark([string]$action) {
    & $node "$helpers\benchmark.cjs" $action $prefix $Mode $arch $npmVersion 2>&1 |
        ForEach-Object { Log "$_" }
    if ($LASTEXITCODE -ne 0) { throw "Benchmark $action failed; see $LogFile" }
}

function Write-RunPhaseMarker([string]$marker) {
    [HoblRunPhaseProvider]::Log.Phase($marker, 'vscode')
}

try {
    Log "loop=$Loop mode=$Mode timestamp=$timestamp"
    Set-Content -LiteralPath "${prefix}_build.log" -Value '' -NoNewline
    if (Test-Path -LiteralPath $metrics) { Remove-Item -LiteralPath $metrics }
    Add-Type -TypeDefinition @"
using System.Diagnostics.Tracing;
[EventSource(Name = "HOBL-Scenario-Phases", Guid = "9f0f6e2e-8d06-4d2f-b8f5-6f1f2d5a1c01")]
public sealed class HoblRunPhaseProvider : EventSource
{
    public static readonly HoblRunPhaseProvider Log = new HoblRunPhaseProvider();
    [Event(1, Level = EventLevel.Informational)]
    public void Phase(string marker, string scenario) { WriteEvent(1, marker, scenario); }
}
"@
    Write-RunPhaseMarker 'phase.run_prep.start'
    # Refresh the non-interactive RPC service's PATH after a marker-miss install.
    $env:PATH = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    $python = if ($arch -eq 'arm64') { '3.12.10-arm' } else { '3.12.10' }
    $env:PYTHONHOME = "$env:USERPROFILE\.pyenv\pyenv-win\versions\$python"
    $env:PYTHON = (Get-Item "$env:PYTHONHOME\python.exe").FullName
    $env:PATH = "$env:PYTHONHOME;$env:PATH"
    $node = (Get-Command node.exe -CommandType Application -TotalCount 1).Source
    $npm = (Get-Command npm.cmd -CommandType Application -TotalCount 1).Source
    $npmVersion = & $npm --version
    if ($LASTEXITCODE -ne 0) { throw 'npm --version failed' }
    Log "node=$node npm=$npm version=$npmVersion python=$env:PYTHON"
    if ($node -ne "$env:ProgramFiles\nodejs\node.exe" -or $npm -ne "$env:ProgramFiles\nodejs\npm.cmd") {
        throw 'Expected the Node.js MSI toolchain'
    }
    Set-Location -LiteralPath "$drive\vscode"
    Check-Benchmark prepare
    $env:npm_config_offline = 'true'
    $env:npm_config_update_notifier = 'false'
    $env:NODE_DISABLE_COMPILE_CACHE = '1'
    $env:TSX_DISABLE_CACHE = '1'
    # NODE_OPTIONS treats backslashes within double quotes as escape characters.
    $guard = (Resolve-Path "$helpers\offline.cjs").Path.Replace('\', '/')
    if ($Mode -eq 'incremental') {
        $env:HOBL_NETWORK_LOG = "${prefix}_seed_network.log"
        $env:NODE_OPTIONS = "--require=`"$guard`""
        & $npm run compile *> "${prefix}_seed.log"
        $seedCode = $LASTEXITCODE
        $env:NODE_OPTIONS = ''
        if ($seedCode -ne 0) { $code = $seedCode; throw "Untimed seed failed ($code)" }
        Check-Benchmark edit
        $edited = $true
    }

    $env:HOBL_NETWORK_LOG = "${prefix}_build_network.log"
    $env:NODE_OPTIONS = "--require=`"$guard`""
    Write-RunPhaseMarker 'phase.run_prep.end'
    Write-RunPhaseMarker 'phase.run_build.start'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & $npm run compile *> "${prefix}_build.log"
    $timer.Stop()
    $buildCode = $LASTEXITCODE
    Write-RunPhaseMarker 'phase.run_build.end'
    Write-RunPhaseMarker 'phase.run_results.start'
    $env:NODE_OPTIONS = ''
    $elapsed = $timer.Elapsed.TotalSeconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture)
    Log "Build exit=$buildCode wall=${elapsed}s"
    if ($buildCode -ne 0) { $code = $buildCode; throw "npm run compile failed ($code)" }
    if ($edited) {
        Check-Benchmark restore
        $edited = $false
    }
    Check-Benchmark verify
    $label = if ($arch -eq 'arm64') { 'ARM64' } else { 'x64' }
    @("scenario_runtime,$elapsed", "build_time,$elapsed", "architecture,$label") |
        Set-Content -LiteralPath $metrics -Encoding utf8
    Write-RunPhaseMarker 'phase.run_results.end'
    $code = 0
} catch {
    $detail = $_.Exception.Message -replace '[\r\n\t]', ' '
    Log "ERROR: $detail"
} finally {
    $env:NODE_OPTIONS = ''
    if ($edited) {
        try { Check-Benchmark restore } catch { $detail += '; source restore failed'; $code = 1 }
    }
    $status = if ($code -eq 0) { 'pass' } else { 'fail' }
    if (!(Test-Path -LiteralPath $iterations)) {
        "loop`tmode`tstatus`texit_code`twall_s`tuser_s`tsys_s`tcputime_s`ttimestamp_utc`tlog_prefix`terror" |
            Set-Content -LiteralPath $iterations -Encoding utf8
    }
    "$Loop`t$Mode`t$status`t$code`t$elapsed`t`t`t`t$timestamp`t$prefix`t$detail" |
        Add-Content -LiteralPath $iterations -Encoding utf8
}
exit $code
