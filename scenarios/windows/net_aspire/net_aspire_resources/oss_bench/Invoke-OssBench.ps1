<#
.SYNOPSIS
A/B benchmark of full builds of open-source .NET repositories with Roslyn's original compiler server
(sdk\<ver>\Roslyn\bincore\VBCSCompiler.dll) and a patched one, swapped inside one private copy of the .NET SDK.

.DESCRIPTION
One SDK copy is used for both variants, as HOBL does on the DUT. Two copies side by side do not work: in SDK 11 the
MSBuild worker nodes are MSBuild.exe processes that a build host finds by process name, so each host also probes the
other copy's nodes (handshake failures, 0 ms connect timeouts) and one of the copies keeps launching cold nodes.

Per repository (repos.json):
  1. Shallow-fetch the pinned commit (idempotent).
  2. Rewrite the "sdk" section of every global.json between the solution folder and the repo root to the copy's SDK
     version (other sections such as msbuild-sdks are kept), so that the private SDK is selected.
  3. Restore once (NuGet audit off).
  4. Shut down the copy's build servers, then for each block of -Blocks (default orig,patched,patched,orig): stop the
     copy's compiler servers, switch VBCSCompiler.dll, one warm-up build (dropped), -PerBlock measured builds. MSBuild
     nodes and the MSBuild server stay warm across blocks. Every build is `dotnet clean` (untimed) +
     `dotnet build --no-restore` (timed), as in the HOBL net_aspire scenario.
The original DLL is put back at the end.

Writes <Root>\results\<RunId>.ndjson (one line per build), <Root>\results\<RunId>.meta.json, logs under
<Root>\logs\<RunId>\, and prints a per-repo summary (also with -SummaryOnly -RunId <id>).

With -CpuAccount, cpu-account.dll (analysis/cpu-account) runs around every measured build (not the burn-in and warm-up
builds): started after the untimed `dotnet clean`, just before the timed build, and stopped right after it. Its files
(<repo>_b<block>_<variant>_measure<n>.json/.csv/_processes.csv/_samples.csv/.log) go to <Root>\results\<RunId>_cpu\; the
build's record gets the whole machine's busy/user/kernel CPU-s over that window and the CPU-s of the compiler servers
(cpu_vbcs), the MSBuild worker nodes + MSBuild server (cpu_msbuild), everything else (cpu_other = busy - both) and all
processes of the build (cpu_build: also dotnet build, dotnet exec tools and build children; no Defender, kernel or
background processes), and the summary compares them like the wall time.

.EXAMPLE
pwsh -NoProfile -File Invoke-OssBench.ps1 -Repos Polly,jellyfin -PerBlock 2
pwsh -NoProfile -File Invoke-OssBench.ps1 -Repos eShop -PerBlock 2 -CpuAccount
#>
[CmdletBinding()]
param(
    [string]$Root = 'C:\oss-bench',
    [string]$SdkSource = "$env:TEMP\sdk110x64",
    # Copy only this SDK version (sdk\<ver>) when -SdkSource has several, e.g. C:\Program Files\dotnet on a DUT.
    [string]$SdkVersion,
    [string]$PatchedDll = "$PSScriptRoot\..\analysis\roslyn\vbcs-patch\bin\Release\net10.0\VBCSCompiler.dll",
    [string]$PatchedName = 'pooled',
    # The A side; default = the SDK's shipped VBCSCompiler.dll. E.g. an unpatched rebuild (vbcs-patch\bin\rebuilt) to
    # separate the source change from the rebuild itself (IL-only instead of ReadyToRun, different compiler).
    [string]$BaseDll,
    [string]$BaseName = 'orig',
    [string[]]$Repos,
    # Block order; 'orig' (or 'base') stands for -BaseName, 'patched' for -PatchedName. ABBA cancels linear drift.
    [string[]]$Blocks = @('orig', 'patched', 'patched', 'orig'),
    [int]$PerBlock = 2,
    # Untimed builds with the first block's variant before block 0. One warm-up per block is not enough at the start
    # of a repo (file cache, MSBuild node JIT), which otherwise inflates the first block and biases ABBA towards B.
    [int]$BurnIn = 1,
    # Networks that block api.nuget.org: nuget.org URLs in the clones' nuget.config files are replaced by this mirror
    # (source keys are kept, so packageSourceMapping still applies). 'auto' = only if api.nuget.org is unreachable.
    [string]$NuGetMirror,
    [switch]$PrepareOnly,
    [switch]$SummaryOnly,
    # Optional key,value CSV (HOBL metrics): <repo>_<variant>,<mean s> for measured builds, and scenario_runtime; with
    # -CpuAccount also <repo>_<variant>_<busy|vbcs|msbuild>_cpu_s.
    [string]$MetricsCsv,
    # CPU time of the whole machine by process role during every measured build (see .DESCRIPTION).
    [switch]$CpuAccount,
    # cpu-account.dll; default: ..\cpu_account\cpu-account.dll (HOBL resources layout), else the Release build in
    # ..\analysis\cpu-account (this repository).
    [string]$CpuAccountDll,
    [string]$RunId = (Get-Date -Format 'yyyyMMdd_HHmmss')
)
$ErrorActionPreference = 'Stop'
$resultsDir = Join-Path $Root 'results'
$logDir = Join-Path $Root "logs\$RunId"
$resultsFile = Join-Path $resultsDir "$RunId.ndjson"
New-Item -ItemType Directory -Force $resultsDir, $logDir | Out-Null
$script:logFile = Join-Path $logDir 'bench.log'

function Log([string]$m) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m
    Write-Host $line
    Add-Content -Path $script:logFile -Value $line
}

function Get-Stats([double[]]$x) {
    $mean = ($x | Measure-Object -Average).Average
    $sd = if ($x.Count -gt 1) { [math]::Sqrt((($x | ForEach-Object { ($_ - $mean) * ($_ - $mean) }) | Measure-Object -Sum).Sum / ($x.Count - 1)) } else { 0 }
    [pscustomobject]@{ Mean = $mean; Sd = $sd; N = $x.Count }
}

function Show-Summary {
    if (-not (Test-Path $resultsFile)) { Log "No results in $resultsFile"; return }
    $rows = @(Get-Content $resultsFile | ForEach-Object { $_ | ConvertFrom-Json })
    $metaFile = Join-Path $resultsDir "$RunId.meta.json"
    $base = 'orig'
    if (Test-Path $metaFile) { $mb = (Get-Content $metaFile -Raw | ConvertFrom-Json).baseName; if ($mb) { $base = $mb } }
    Log "Summary of $resultsFile (measured builds only; warm-ups dropped; A = $base)"
    foreach ($g in ($rows | Group-Object repo)) {
        $m = @($g.Group | Where-Object { $_.kind -eq 'measure' })
        $bad = @($m | Where-Object { $_.exit -ne 0 })
        $a = @($m | Where-Object { $_.variant -eq $base -and $_.exit -eq 0 })
        $b = @($m | Where-Object { $_.variant -ne $base -and $_.exit -eq 0 })
        if (-not $a -or -not $b) { Log ('{0,-16} incomplete ({1} {2}, {3} other, {4} failed)' -f $g.Name, $a.Count, $base, $b.Count, $bad.Count); continue }
        $sa = Get-Stats ([double[]]$a.secs); $sb = Get-Stats ([double[]]$b.secs)
        $blocks = ($m | Where-Object { $_.exit -eq 0 } | Group-Object block | Sort-Object { [int]$_.Name } | ForEach-Object {
                '{0}:{1:N1}' -f $_.Group[0].variant.Substring(0, 1).ToUpper(), ($_.Group | Measure-Object secs -Average).Average }) -join ' '
        Log ('{0,-16} {1} {2,7:N2}s (sd {3:N2}, n {4})  {5} {6,7:N2}s (sd {7:N2}, n {8})  delta {9,6:N2}s ({10,5:N1}%)  blocks [{11}]{12}' -f $g.Name,
            $base, $sa.Mean, $sa.Sd, $sa.N, $b[0].variant, $sb.Mean, $sb.Sd, $sb.N, ($sb.Mean - $sa.Mean), (($sb.Mean - $sa.Mean) / $sa.Mean * 100), $blocks,
            $(if ($bad) { "  ($($bad.Count) failed builds excluded)" } else { '' }))
        Show-CpuSummary $a $b $base
    }
}

# -CpuAccount fields of the measured builds' records (CPU-s over each build's window), with their summary labels.
$cpuFields = [ordered]@{ cpu_busy = 'cpu busy'; cpu_user = '  user'; cpu_kernel = '  kernel'; cpu_vbcs = 'vbcscompiler'; cpu_msbuild = 'msbuild'
    cpu_other = 'other'; cpu_build = 'build procs' }

function Show-CpuSummary($a, $b, [string]$base) {
    $ca = @($a | Where-Object { $null -ne $_.PSObject.Properties['cpu_busy'] })
    $cb = @($b | Where-Object { $null -ne $_.PSObject.Properties['cpu_busy'] })
    if (-not $ca -or -not $cb) { return }
    foreach ($f in $cpuFields.Keys) {
        $va = @($ca | Where-Object { $null -ne $_.PSObject.Properties[$f] } | ForEach-Object $f)
        $vb = @($cb | Where-Object { $null -ne $_.PSObject.Properties[$f] } | ForEach-Object $f)
        if (-not $va -or -not $vb) { continue }
        $sa = Get-Stats ([double[]]$va); $sb = Get-Stats ([double[]]$vb)
        # Welch t of the difference (n per side is small: a rough guide, |t| > ~2.5-3 with 4 + 4 builds).
        $se = [math]::Sqrt($sa.Sd * $sa.Sd / $sa.N + $sb.Sd * $sb.Sd / $sb.N)
        $t = if ($se -gt 0) { '{0,5:N1}' -f (($sb.Mean - $sa.Mean) / $se) } else { '    -' }
        $blocks = if ($f -in 'cpu_busy', 'cpu_vbcs') {
            '  blocks [' + ((@($ca) + @($cb) | Group-Object block | Sort-Object { [int]$_.Name } | ForEach-Object {
                        '{0}:{1:N0}' -f $_.Group[0].variant.Substring(0, 1).ToUpper(), ($_.Group | Measure-Object $f -Average).Average }) -join ' ') + ']'
        } else { '' }
        Log ('  {0,-14} {1} {2,8:N1} (sd {3,5:N1}, n {4})  {5} {6,8:N1} (sd {7,5:N1}, n {8})  delta {9,7:N1} CPU-s ({10,5:N1}%)  t {11}{12}' -f $cpuFields[$f],
            $base, $sa.Mean, $sa.Sd, $sa.N, $cb[0].variant, $sb.Mean, $sb.Sd, $sb.N, ($sb.Mean - $sa.Mean),
            $(if ($sa.Mean) { ($sb.Mean - $sa.Mean) / $sa.Mean * 100 } else { 0 }), $t, $blocks)
    }
}
if ($SummaryOnly) { Show-Summary; return }

if ($CpuAccount) {
    if (-not $CpuAccountDll) {
        $CpuAccountDll = @("$PSScriptRoot\..\cpu_account\cpu-account.dll", "$PSScriptRoot\..\analysis\cpu-account\bin\Release\net11.0\cpu-account.dll") |
            Where-Object { Test-Path $_ } | Select-Object -First 1
    }
    if (-not $CpuAccountDll -or -not (Test-Path $CpuAccountDll)) { throw "-CpuAccount: cpu-account.dll not found ($CpuAccountDll); build analysis\cpu-account or pass -CpuAccountDll" }
    $CpuAccountDll = (Resolve-Path $CpuAccountDll).Path
    $cpuDir = Join-Path $resultsDir "${RunId}_cpu"
    New-Item -ItemType Directory -Force $cpuDir | Out-Null
}

foreach ($k in 'DOTNET_CLI_TELEMETRY_OPTOUT', 'DOTNET_NOLOGO', 'DOTNET_SKIP_FIRST_TIME_EXPERIENCE', 'DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE') { Set-Item "env:$k" '1' }
$env:DOTNET_MULTILEVEL_LOOKUP = '0'
$env:DOTNET_GENERATE_ASPNET_CERTIFICATE = 'false'
foreach ($k in 'MSBuildSDKsPath', 'MSBUILD_EXE_PATH', 'MSBuildExtensionsPath', 'DOTNET_HOST_PATH') { Remove-Item "env:$k" -ErrorAction SilentlyContinue }

# ---------------------------------------------------------------------------------------------------------------
# SDK copy and compiler-server variants
# ---------------------------------------------------------------------------------------------------------------
$sdkRoot = Join-Path $Root 'sdk\bench'
$variantDir = Join-Path $Root 'sdk\variants'
if (-not (Test-Path "$sdkRoot\dotnet.exe") -or ($SdkVersion -and -not (Test-Path "$sdkRoot\sdk\$SdkVersion"))) {
    $skip = @()
    if ($SdkVersion) {
        if (-not (Test-Path "$SdkSource\sdk\$SdkVersion")) { throw "SDK $SdkVersion not found in $SdkSource" }
        $skip = @(Get-ChildItem "$SdkSource\sdk" -Directory | Where-Object Name -ne $SdkVersion | ForEach-Object FullName)
    }
    Remove-Item $sdkRoot -Recurse -Force -ErrorAction SilentlyContinue
    Log "Copying $SdkSource -> $sdkRoot$(if ($skip) { " (without $($skip.Count) other SDK folders)" })"
    robocopy $SdkSource $sdkRoot /E /NFL /NDL /NJH /NJS /NP /MT:16 $(if ($skip) { '/XD'; $skip }) | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE)" }
}
$sdkVer = @(Get-ChildItem "$sdkRoot\sdk" -Directory)
if ($sdkVer.Count -ne 1) { throw "Expected exactly one SDK in $sdkRoot\sdk" }
$sdkVer = $sdkVer[0].Name
$vbcsDll = "$sdkRoot\sdk\$sdkVer\Roslyn\bincore\VBCSCompiler.dll"
New-Item -ItemType Directory -Force $variantDir | Out-Null
$sourceDll = "$SdkSource\sdk\$sdkVer\Roslyn\bincore\VBCSCompiler.dll"
if ($BaseName -eq $PatchedName) { throw '-BaseName and -PatchedName must differ' }
Copy-Item $sourceDll "$variantDir\shipped.dll" -Force
Copy-Item $(if ($BaseDll) { (Resolve-Path $BaseDll).Path } else { $sourceDll }) "$variantDir\$BaseName.dll" -Force
Copy-Item (Resolve-Path $PatchedDll).Path "$variantDir\$PatchedName.dll" -Force
$variants = [ordered]@{}
foreach ($n in $BaseName, $PatchedName) {
    $f = "$variantDir\$n.dll"
    $variants[$n] = [pscustomobject]@{ Name = $n; File = $f; Hash = (Get-FileHash $f).Hash; Version = (Get-Item $f).VersionInfo.ProductVersion }
}
if ($variants[$BaseName].Hash -eq $variants[$PatchedName].Hash) { throw "$BaseName and $PatchedName VBCSCompiler.dll are identical" }

$env:DOTNET_ROOT = $sdkRoot
$env:PATH = "$sdkRoot;$env:PATH"
$dotnet = "$sdkRoot\dotnet.exe"

function Get-CompilerServerIds {
    @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($sdkRoot, 'OrdinalIgnoreCase') } | ForEach-Object Id)
}

function Stop-CompilerServers {
    $ids = Get-CompilerServerIds
    if ($ids) {
        Stop-Process -Id $ids -Force -ErrorAction SilentlyContinue
        foreach ($id in $ids) { try { (Get-Process -Id $id -ErrorAction Stop).WaitForExit(10000) | Out-Null } catch { } }
    }
}

function Stop-BuildServers {
    # MSBuild server, MSBuild nodes (MSBuild.exe), compiler and Razor servers of this copy only.
    & $dotnet build-server shutdown *> $null
    Stop-CompilerServers
    $ids = @(Get-CimInstance Win32_Process -Filter "Name='MSBuild.exe' OR Name='dotnet.exe'" |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($sdkRoot, 'OrdinalIgnoreCase') } | ForEach-Object ProcessId)
    if ($ids) { Stop-Process -Id $ids -Force -ErrorAction SilentlyContinue }
}

function Copy-ServerDll([string]$file, [string]$name) {
    $hash = (Get-FileHash $file).Hash
    Stop-CompilerServers
    if ((Get-FileHash $vbcsDll).Hash -eq $hash) { return }
    for ($i = 0; ; $i++) {
        try { Copy-Item $file $vbcsDll -Force -ErrorAction Stop; break }
        catch { if ($i -ge 10) { throw }; Start-Sleep -Milliseconds 500; Stop-CompilerServers }
    }
    if ((Get-FileHash $vbcsDll).Hash -ne $hash) { throw "Failed to switch VBCSCompiler.dll to $name" }
}

function Set-Variant([string]$name) { Copy-ServerDll $variants[$name].File $name }

# ---------------------------------------------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------------------------------------------
if ($NuGetMirror -eq 'auto') {
    $NuGetMirror = $null
    try { Invoke-WebRequest https://api.nuget.org/v3/index.json -UseBasicParsing -TimeoutSec 20 | Out-Null }
    catch { $NuGetMirror = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json'; Log "api.nuget.org unreachable ($($_.Exception.Message)); using $NuGetMirror" }
}

function Sync-Repo($r) {
    $dir = Join-Path $Root "src\$($r.name)"
    if (-not (Test-Path "$dir\.git")) {
        git init -q $dir
        git -C $dir remote add origin $r.url
    }
    git -C $dir config core.longpaths true
    # repos.json "sparse": gitignore-style patterns for a non-cone sparse checkout, e.g. to leave out test data that the
    # solution does not build and whose paths would exceed MAX_PATH under the longer lab root (no long-path support).
    if ($r.sparse) {
        git -C $dir sparse-checkout set --no-cone @($r.sparse)
        if ($LASTEXITCODE) { throw "git sparse-checkout failed for $($r.name)" }
    } elseif ((git -C $dir config --get core.sparseCheckout) -eq 'true') {
        git -C $dir sparse-checkout disable
    }
    $head = git -C $dir rev-parse HEAD 2>$null
    if ($head -ne $r.sha) {
        Log "Fetching $($r.name) @ $($r.sha.Substring(0, 12))"
        git -C $dir fetch -q --depth 1 origin $r.sha
        if ($LASTEXITCODE) { throw "git fetch failed for $($r.name)" }
        git -C $dir -c advice.detachedHead=false checkout -q --force FETCH_HEAD
        if ($LASTEXITCODE) { throw "git checkout failed for $($r.name)" }
    }
    $dir
}

function Set-GlobalJson([string]$repoDir, [string]$slnFull, [string]$ver) {
    $root = (Resolve-Path $repoDir).Path.TrimEnd('\')
    $d = Split-Path $slnFull -Parent
    while ($true) {
        $gj = Join-Path $d 'global.json'
        if (Test-Path $gj) {
            $j = Get-Content $gj -Raw | ConvertFrom-Json
            if (-not $j.PSObject.Properties['sdk']) { $j | Add-Member -NotePropertyName sdk -NotePropertyValue ([pscustomobject]@{}) }
            foreach ($p in 'version', 'rollForward', 'allowPrerelease', 'paths', 'errorMessage') {
                if ($j.sdk.PSObject.Properties[$p]) { $j.sdk.PSObject.Properties.Remove($p) }
            }
            $j.sdk | Add-Member -NotePropertyName version -NotePropertyValue $ver
            $j.sdk | Add-Member -NotePropertyName rollForward -NotePropertyValue 'latestFeature'
            $j.sdk | Add-Member -NotePropertyName allowPrerelease -NotePropertyValue $false
            $j | ConvertTo-Json -Depth 20 | Set-Content $gj -Encoding utf8
        }
        if ($d.TrimEnd('\') -eq $root) { break }
        $d = Split-Path $d -Parent
    }
}

function Set-Fixups($r, [string]$repoDir) {
    # repos.json "fixups": [{ "file": ..., "find": ..., "replace": ... }] - plain-text edits so a pinned commit builds
    # with this SDK (e.g. newer analyzers flag code that the repo's own config makes an error);
    # [{ "file": ..., "create": "<content>" }] creates the file if it does not exist.
    foreach ($f in @($r.fixups | Where-Object { $_ })) {
        $path = Join-Path $repoDir $f.file
        if ($null -ne $f.create) {
            if (-not (Test-Path $path)) {
                New-Item -ItemType Directory -Force (Split-Path $path -Parent) | Out-Null
                Set-Content $path $f.create -Encoding utf8
                Log "  fixup: created $($f.file)"
            }
            continue
        }
        $t = Get-Content $path -Raw
        if ($t.Contains($f.find)) { Set-Content $path $t.Replace($f.find, $f.replace) -NoNewline -Encoding utf8; Log "  fixup: $($f.file): '$($f.find)' -> '$($f.replace)'" }
    }
}

function Set-NuGetMirror([string]$repoDir) {
    if (-not $NuGetMirror) { return }
    foreach ($f in Get-ChildItem $repoDir -Recurse -File -Filter nuget.config -ErrorAction SilentlyContinue) {
        $t = Get-Content $f.FullName -Raw
        $n = $t -ireplace [regex]::Escape('https://api.nuget.org/v3/index.json'), $NuGetMirror
        if ($n -ne $t) { Set-Content $f.FullName $n -NoNewline -Encoding utf8; Log "  nuget.org -> mirror in $($f.FullName.Substring($repoDir.Length + 1))" }
    }
}

# ---------------------------------------------------------------------------------------------------------------
# Builds
# ---------------------------------------------------------------------------------------------------------------
$common = @('-nologo', '-tl:off', '-p:NuGetAudit=false', '-p:TreatWarningsAsErrors=false',
    '-p:MSBuildTreatWarningsAsErrors=false', '-p:CodeAnalysisTreatWarningsAsErrors=false')

# -CpuAccount: the same protocol as HOBL net_aspire_run.ps1 (startCpuAccount/stopCpuAccount). The tool runs on this SDK
# copy's dotnet (no other .NET 11 runtime needed) at AboveNormal priority, takes a snapshot of every process's CPU time
# and the system-wide counters at the start, once per second and when the stop file appears, and exits by itself if this
# script dies (--parent-pid). Returns $null (build measured without CPU data) if it does not start.
function Start-CpuAccount([string]$name, [string]$label, [int]$n) {
    $prefix = Join-Path $cpuDir $name
    $acct = [pscustomobject]@{ Prefix = $prefix; Stop = "$prefix.stop"; Ready = "$prefix.ready"; Process = $null }
    Remove-Item $acct.Stop, $acct.Ready -Force -ErrorAction SilentlyContinue
    $toolArgs = @("`"$CpuAccountDll`"", 'run', "`"$prefix`"", '--stop-file', "`"$($acct.Stop)`"", '--ready-file', "`"$($acct.Ready)`"",
        '--parent-pid', $PID, '--loop', $n, '--label', $label)
    $acct.Process = Start-Process -FilePath $dotnet -ArgumentList $toolArgs -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$prefix.log" -RedirectStandardError "$prefix.err.log"
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path $acct.Ready) -and -not $acct.Process.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path $acct.Ready)) {
        Stop-Process -Id $acct.Process.Id -Force -ErrorAction SilentlyContinue
        Log "  cpu-account did not start: $((Get-Content "$prefix.log", "$prefix.err.log" -ErrorAction SilentlyContinue) -join ' ')"
        return $null
    }
    $acct
}

# Stops the tool and returns the record fields: window, busy/user/kernel CPU-s of the whole machine, and the CPU-s of
# the compiler servers, of the MSBuild worker nodes + server and of everything else (busy - both: dotnet build client,
# build children, Defender, system, other users' and background processes, unattributed, ...). Measured values (not
# "est"): these roles are long-lived processes. cpu_build = all processes of the build (also dotnet build, dotnet exec
# tools, MSBuild task hosts and build children), i.e. busy without background noise, Defender and kernel/DPC time.
function Stop-CpuAccount($acct) {
    New-Item -ItemType File -Force $acct.Stop | Out-Null
    if (-not $acct.Process.WaitForExit(120000)) { Stop-Process -Id $acct.Process.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item $acct.Stop, $acct.Ready -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path "$($acct.Prefix).json")) {
        Log "  cpu-account wrote no results: $((Get-Content "$($acct.Prefix).log", "$($acct.Prefix).err.log" -ErrorAction SilentlyContinue) -join ' ')"
        return $null
    }
    $j = Get-Content "$($acct.Prefix).json" -Raw | ConvertFrom-Json
    foreach ($w in @($j.warnings)) { if ($w) { Log "  cpu-account warning: $w" } }
    $role = @{}
    foreach ($x in @($j.roles)) { $role[$x.role] = [double]$x.cpu_s }
    $vbcs = [double]$role['vbcscompiler']
    $msbuild = [double]$role['msbuild_node'] + [double]$role['msbuild_server']
    $build = [double](@($role.Keys | Where-Object { $_ -match '^(vbcscompiler|msbuild_.+|dotnet_build|csc|dotnet_exec:.+|build_child:.+)$' } |
                ForEach-Object { $role[$_] }) | Measure-Object -Sum).Sum
    [ordered]@{ cpu_window = [double]$j.window_s; cpu_busy = [double]$j.busy_cpu_s; cpu_user = [double]$j.user_cpu_s
        cpu_kernel = [double]$j.kernel_cpu_s; cpu_vbcs = [math]::Round($vbcs, 3); cpu_msbuild = [math]::Round($msbuild, 3)
        cpu_other = [math]::Round([double]$j.busy_cpu_s - $vbcs - $msbuild, 3); cpu_build = [math]::Round($build, 3) }
}

function Invoke-Build($r, [string]$slnFull, [string]$variant, [int]$block, [string]$kind, [int]$n) {
    $name = '{0}_b{1}_{2}_{3}{4}' -f $r.name, $block, $variant, $kind, $n
    $log = Join-Path $logDir $name
    & $dotnet clean $slnFull -v:q @common *> "$log.clean.log"
    $acct = if ($CpuAccount -and $kind -eq 'measure') { Start-CpuAccount $name "$($r.name)/b$block/$variant/$n" $n } else { $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $dotnet build $slnFull --no-restore -v:m @common *> "$log.build.log"
    $exit = $LASTEXITCODE
    $sw.Stop()
    $cpu = if ($acct) { Stop-CpuAccount $acct } else { $null }
    $rec = [ordered]@{ run = $RunId; repo = $r.name; variant = $variant; block = $block; kind = $kind; n = $n
        secs = [math]::Round($sw.Elapsed.TotalSeconds, 2); exit = $exit; servers = (Get-CompilerServerIds).Count
        dll = (Get-FileHash $vbcsDll).Hash.Substring(0, 8); at = (Get-Date -Format o) }
    if ($cpu) { foreach ($k in $cpu.Keys) { $rec[$k] = $cpu[$k] } }
    ($rec | ConvertTo-Json -Compress) | Add-Content $resultsFile
    Log (('{0,-16} b{1} {2,-7} {3,-7} #{4}: {5,8:N2}s exit {6} servers {7} dll {8}' -f $r.name, $block, $variant, $kind, $n, $rec.secs, $exit, $rec.servers, $rec.dll) +
        $(if ($cpu) { '  cpu busy {0:N1} (user {1:N1} kernel {2:N1}) vbcs {3:N1} msbuild {4:N1} other {5:N1} build {6:N1}' -f $cpu.cpu_busy, $cpu.cpu_user, $cpu.cpu_kernel, $cpu.cpu_vbcs, $cpu.cpu_msbuild, $cpu.cpu_other, $cpu.cpu_build } else { '' }))
    $rec
}

$all = Get-Content "$PSScriptRoot\repos.json" -Raw | ConvertFrom-Json
# `pwsh -File x.ps1 -Repos a,b` passes one string, so accept comma-separated names too.
$Repos = @($Repos | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Blocks = @($Blocks | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } |
        ForEach-Object { if ($_ -eq 'patched') { $PatchedName } elseif ($_ -in 'orig', 'base') { $BaseName } else { $_ } })
foreach ($b in $Blocks) { if (-not $variants.Contains($b)) { throw "Unknown block variant $b" } }
$sel = if ($Repos) { foreach ($n in $Repos) { $x = $all | Where-Object name -eq $n; if (-not $x) { throw "Unknown repo $n" }; $x } } else { $all }

$cpu = Get-CimInstance Win32_Processor
$meta = [ordered]@{ run = $RunId; machine = $env:COMPUTERNAME; cpu = ($cpu | Select-Object -First 1).Name
    cores = ($cpu | Measure-Object NumberOfCores -Sum).Sum; logical = ($cpu | Measure-Object NumberOfLogicalProcessors -Sum).Sum
    ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB); os = [Environment]::OSVersion.VersionString
    arch = $env:PROCESSOR_ARCHITECTURE; sdk = $sdkVer; sdkRoot = $sdkRoot; blocks = $Blocks; perBlock = $PerBlock
    baseName = $BaseName; variants = @($variants.Values); repos = @($sel) }
if ($CpuAccount) { $meta.cpuAccount = [ordered]@{ dll = $CpuAccountDll; hash = (Get-FileHash $CpuAccountDll).Hash; dir = $cpuDir } }
$meta | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $resultsDir "$RunId.meta.json")
Log ("Run $RunId on $($meta.cpu.Trim()) ($($meta.logical) logical), SDK $sdkVer in $sdkRoot; blocks $($Blocks -join ',') x $PerBlock; " +
    "$BaseName $($variants[$BaseName].Hash.Substring(0, 8)) ($($variants[$BaseName].Version)) vs $PatchedName $($variants[$PatchedName].Hash.Substring(0, 8)) ($($variants[$PatchedName].Version))")
if ($CpuAccount) { Log "CPU accounting of every measured build: $CpuAccountDll ($($meta.cpuAccount.hash.Substring(0, 8))) -> $cpuDir" }

try {
    foreach ($r in $sel) {
        try {
            $dir = Sync-Repo $r
            $slnFull = Join-Path $dir $r.sln
            if (-not (Test-Path $slnFull)) { throw "Solution not found: $slnFull" }
            Set-GlobalJson $dir $slnFull $sdkVer
            Set-NuGetMirror $dir
            Set-Fixups $r $dir
            Push-Location (Split-Path $slnFull -Parent)
            try {
                $restoreLog = Join-Path $logDir "$($r.name)_restore.log"
                $sw = [Diagnostics.Stopwatch]::StartNew()
                & $dotnet restore $slnFull -v:m @common *> $restoreLog
                if ($LASTEXITCODE) { throw "restore failed ($LASTEXITCODE), see $restoreLog" }
                Log ('{0,-16} restored in {1:N0}s' -f $r.name, $sw.Elapsed.TotalSeconds)
                if ($PrepareOnly) { continue }

                Stop-BuildServers
                for ($i = 1; $i -le $BurnIn; $i++) {
                    Set-Variant $Blocks[0]
                    Invoke-Build $r $slnFull $Blocks[0] -1 'burnin' $i | Out-Null
                }
                for ($b = 0; $b -lt $Blocks.Count; $b++) {
                    Set-Variant $Blocks[$b]
                    $w = Invoke-Build $r $slnFull $Blocks[$b] $b 'warmup' 0
                    if ($w.exit) { throw "warm-up build failed (see logs)" }
                    for ($i = 1; $i -le $PerBlock; $i++) { Invoke-Build $r $slnFull $Blocks[$b] $b 'measure' $i | Out-Null }
                }
            } finally {
                Pop-Location
            }
        } catch {
            Log "$($r.name): ERROR $($_.Exception.Message)"
        }
    }
} finally {
    Stop-BuildServers
    Copy-ServerDll "$variantDir\shipped.dll" 'shipped'
}
Show-Summary
if ($MetricsCsv -and (Test-Path $resultsFile)) {
    $m = @(Get-Content $resultsFile | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.kind -eq 'measure' -and $_.exit -eq 0 })
    $lines = @(foreach ($g in ($m | Group-Object repo, variant)) { '{0}_{1},{2:F2}' -f $g.Group[0].repo, $g.Group[0].variant, ($g.Group | Measure-Object secs -Average).Average })
    foreach ($g in ($m | Where-Object { $null -ne $_.PSObject.Properties['cpu_busy'] } | Group-Object repo, variant)) {
        foreach ($k in 'busy', 'vbcs', 'msbuild') {
            $lines += '{0}_{1}_{2}_cpu_s,{3:F1}' -f $g.Group[0].repo, $g.Group[0].variant, $k, ($g.Group | Measure-Object "cpu_$k" -Average).Average
        }
    }
    $lines += 'scenario_runtime,{0:F2}' -f ($m | Measure-Object secs -Sum).Sum
    Set-Content $MetricsCsv ($lines -join "`n") -NoNewline
}
