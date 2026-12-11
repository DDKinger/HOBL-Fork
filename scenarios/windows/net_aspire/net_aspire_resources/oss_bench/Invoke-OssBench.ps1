<#
.SYNOPSIS
A/B benchmark of full builds of open-source .NET repositories with two copies of the same .NET SDK that differ only
in Roslyn's compiler server (sdk\<ver>\Roslyn\bincore\VBCSCompiler.dll): the shipped one ("orig") and a patched one.

.DESCRIPTION
Each SDK copy gets its own compiler-server pipe and its own MSBuild node pool (both are derived from the install
path), so the two variants never share a warm server and can be interleaved without restarting anything.

Per repository (repos.json):
  1. Shallow-fetch the pinned commit (idempotent).
  2. Rewrite the "sdk" section of every global.json between the solution folder and the repo root to the copies' SDK
     version (other sections such as msbuild-sdks are kept), so that the private SDK is selected.
  3. Restore once with the orig copy (NuGet audit off).
  4. Shut down both copies' build servers, one warm-up build per variant (dropped), then -Pairs pairs in ABBA order.
     Every build is `dotnet clean` (untimed) + `dotnet build --no-restore` (timed), as in the HOBL net_aspire scenario.

Writes <Root>\results\<RunId>.ndjson (one line per build), <Root>\results\<RunId>.meta.json, logs under
<Root>\logs\<RunId>\, and prints a per-repo summary (also with -SummaryOnly -RunId <id>).

.EXAMPLE
pwsh -NoProfile -File Invoke-OssBench.ps1 -Repos Polly,jellyfin -Pairs 3
#>
[CmdletBinding()]
param(
    [string]$Root = 'C:\oss-bench',
    [string]$SdkSource = "$env:TEMP\sdk110x64",
    # Copy only this SDK version (sdk\<ver>) when -SdkSource has several, e.g. C:\Program Files\dotnet on a DUT.
    [string]$SdkVersion,
    [string]$PatchedDll = "$PSScriptRoot\..\analysis\roslyn\vbcs-patch\bin\Release\net10.0\VBCSCompiler.dll",
    [string]$PatchedName = 'pooled',
    [string[]]$Repos,
    [int]$Pairs = 3,
    # Networks that block api.nuget.org: nuget.org URLs in the clones' nuget.config files are replaced by this mirror
    # (source keys are kept, so packageSourceMapping still applies).
    [string]$NuGetMirror,
    [switch]$PrepareOnly,
    [switch]$SummaryOnly,
    # Optional key,value CSV (HOBL metrics): <repo>_<variant>,<mean s> for measured builds, and scenario_runtime.
    [string]$MetricsCsv,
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

function Show-Summary {
    if (-not (Test-Path $resultsFile)) { Log "No results in $resultsFile"; return }
    $rows = @(Get-Content $resultsFile | ForEach-Object { $_ | ConvertFrom-Json })
    Log "Summary of $resultsFile (measured builds only; warm-ups dropped)"
    foreach ($g in ($rows | Group-Object repo)) {
        $m = @($g.Group | Where-Object { $_.kind -eq 'measure' })
        $bad = @($m | Where-Object { $_.exit -ne 0 })
        $a = @($m | Where-Object { $_.variant -eq 'orig' -and $_.exit -eq 0 })
        $b = @($m | Where-Object { $_.variant -ne 'orig' -and $_.exit -eq 0 })
        if (-not $a -or -not $b) { Log ('{0,-16} incomplete ({1} orig, {2} patched, {3} failed)' -f $g.Name, $a.Count, $b.Count, $bad.Count); continue }
        $ma = ($a | Measure-Object secs -Average).Average
        $mb = ($b | Measure-Object secs -Average).Average
        $diffs = foreach ($n in ($a.n | Sort-Object -Unique)) {
            $x = $a | Where-Object n -eq $n; $y = $b | Where-Object n -eq $n
            if ($x -and $y) { $y.secs - $x.secs }
        }
        $sd = if ($diffs.Count -gt 1) { $mean = ($diffs | Measure-Object -Average).Average; [math]::Sqrt((($diffs | ForEach-Object { ($_ - $mean) * ($_ - $mean) }) | Measure-Object -Sum).Sum / ($diffs.Count - 1)) } else { 0 }
        Log ('{0,-16} orig {1,7:N2}s [{2}]  {3} {4,7:N2}s [{5}]  delta {6,6:N2}s ({7,5:N1}%)  pair diffs [{8}] sd {9:N2}{10}' -f $g.Name, $ma,
            (($a | ForEach-Object { '{0:N1}' -f $_.secs }) -join ' '), $b[0].variant, $mb, (($b | ForEach-Object { '{0:N1}' -f $_.secs }) -join ' '),
            ($mb - $ma), (($mb - $ma) / $ma * 100), (($diffs | ForEach-Object { '{0:+0.0;-0.0}' -f $_ }) -join ' '), $sd,
            $(if ($bad) { "  ($($bad.Count) failed builds excluded)" } else { '' }))
    }
}
if ($SummaryOnly) { Show-Summary; return }

foreach ($k in 'DOTNET_CLI_TELEMETRY_OPTOUT', 'DOTNET_NOLOGO', 'DOTNET_SKIP_FIRST_TIME_EXPERIENCE', 'DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE') { Set-Item "env:$k" '1' }
$env:DOTNET_MULTILEVEL_LOOKUP = '0'
$env:DOTNET_GENERATE_ASPNET_CERTIFICATE = 'false'
foreach ($k in 'MSBuildSDKsPath', 'MSBUILD_EXE_PATH', 'MSBuildExtensionsPath', 'DOTNET_HOST_PATH') { Remove-Item "env:$k" -ErrorAction SilentlyContinue }
$basePath = $env:PATH

function Use-Sdk($sdk) {
    $env:DOTNET_ROOT = $sdk.Root
    $env:PATH = "$($sdk.Root);$basePath"
}

function New-SdkCopy([string]$name, [string]$dll) {
    $dest = Join-Path $Root "sdk\$name"
    if (-not (Test-Path "$dest\dotnet.exe") -or ($SdkVersion -and -not (Test-Path "$dest\sdk\$SdkVersion"))) {
        $skip = @()
        if ($SdkVersion) {
            if (-not (Test-Path "$SdkSource\sdk\$SdkVersion")) { throw "SDK $SdkVersion not found in $SdkSource" }
            $skip = @(Get-ChildItem "$SdkSource\sdk" -Directory | Where-Object Name -ne $SdkVersion | ForEach-Object FullName)
        }
        Log "Copying $SdkSource -> $dest$(if ($skip) { " (without $($skip.Count) other SDK folders)" })"
        robocopy $SdkSource $dest /E /NFL /NDL /NJH /NJS /NP /MT:16 $(if ($skip) { '/XD'; $skip }) | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE)" }
    }
    $ver = @(Get-ChildItem "$dest\sdk" -Directory)
    if ($ver.Count -ne 1) { throw "Expected exactly one SDK in $dest\sdk" }
    $target = "$dest\sdk\$($ver[0].Name)\Roslyn\bincore\VBCSCompiler.dll"
    $src = if ($dll) { $dll } else { "$SdkSource\sdk\$($ver[0].Name)\Roslyn\bincore\VBCSCompiler.dll" }
    if ((Get-FileHash $target).Hash -ne (Get-FileHash $src).Hash) { Copy-Item $src $target -Force }
    [pscustomobject]@{ Name = $name; Root = $dest; SdkVersion = $ver[0].Name; Dll = $target
        Hash = (Get-FileHash $target).Hash; Version = (Get-Item $target).VersionInfo.ProductVersion }
}

function Get-Servers($sdk) {
    @(Get-Process -Name VBCSCompiler -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($sdk.Root, 'OrdinalIgnoreCase') })
}

function Stop-BuildServers($sdk) {
    Use-Sdk $sdk
    & "$($sdk.Root)\dotnet.exe" build-server shutdown *> $null
    $s = Get-Servers $sdk
    if ($s) { $s | Stop-Process -Force -ErrorAction SilentlyContinue; $s | ForEach-Object { $_.WaitForExit(10000) | Out-Null } }
    # Leftover MSBuild nodes of this copy only (never touches dotnet processes of other installs).
    Get-CimInstance Win32_Process -Filter "Name='dotnet.exe'" |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($sdk.Root, 'OrdinalIgnoreCase') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Sync-Repo($r) {
    $dir = Join-Path $Root "src\$($r.name)"
    if (-not (Test-Path "$dir\.git")) {
        git init -q $dir
        git -C $dir remote add origin $r.url
    }
    git -C $dir config core.longpaths true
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

if ($NuGetMirror -eq 'auto') {
    # Use nuget.org when reachable, otherwise Microsoft's nuget.org mirror (corp networks that block nuget.org).
    $NuGetMirror = $null
    try { Invoke-WebRequest https://api.nuget.org/v3/index.json -UseBasicParsing -TimeoutSec 20 | Out-Null }
    catch { $NuGetMirror = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json'; Log "api.nuget.org unreachable ($($_.Exception.Message)); using $NuGetMirror" }
}

function Set-NuGetMirror([string]$repoDir) {
    if (-not $NuGetMirror) { return }
    foreach ($f in Get-ChildItem $repoDir -Recurse -File -Filter nuget.config -ErrorAction SilentlyContinue) {
        $t = Get-Content $f.FullName -Raw
        $n = $t -ireplace [regex]::Escape('https://api.nuget.org/v3/index.json'), $NuGetMirror
        if ($n -ne $t) { Set-Content $f.FullName $n -NoNewline -Encoding utf8; Log "  nuget.org -> mirror in $($f.FullName.Substring($repoDir.Length + 1))" }
    }
}

$common = @('-nologo', '-tl:off', '-p:NuGetAudit=false', '-p:TreatWarningsAsErrors=false',
    '-p:MSBuildTreatWarningsAsErrors=false', '-p:CodeAnalysisTreatWarningsAsErrors=false')

function Invoke-Build($r, [string]$slnFull, $sdk, [string]$kind, [int]$n) {
    Use-Sdk $sdk
    $log = Join-Path $logDir ('{0}_{1}_{2}{3:00}' -f $r.name, $sdk.Name, $kind, $n)
    & "$($sdk.Root)\dotnet.exe" clean $slnFull -v:q @common *> "$log.clean.log"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & "$($sdk.Root)\dotnet.exe" build $slnFull --no-restore -v:m @common *> "$log.build.log"
    $exit = $LASTEXITCODE
    $sw.Stop()
    $rec = [ordered]@{ run = $RunId; repo = $r.name; variant = $sdk.Name; kind = $kind; n = $n
        secs = [math]::Round($sw.Elapsed.TotalSeconds, 2); exit = $exit; servers = (Get-Servers $sdk).Count; at = (Get-Date -Format o) }
    ($rec | ConvertTo-Json -Compress) | Add-Content $resultsFile
    Log ('{0,-16} {1,-7} {2,-7} #{3}: {4,8:N2}s exit {5} servers {6}' -f $r.name, $sdk.Name, $kind, $n, $rec.secs, $exit, $rec.servers)
    $rec
}

$all = Get-Content "$PSScriptRoot\repos.json" -Raw | ConvertFrom-Json
# `pwsh -File x.ps1 -Repos a,b` passes one string, so accept comma-separated names too.
$Repos = @($Repos | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$sel = if ($Repos) { foreach ($n in $Repos) { $x = $all | Where-Object name -eq $n; if (-not $x) { throw "Unknown repo $n" }; $x } } else { $all }

$orig = New-SdkCopy 'orig' $null
$patched = New-SdkCopy $PatchedName (Resolve-Path $PatchedDll).Path
if ($orig.Hash -eq $patched.Hash) { throw 'orig and patched VBCSCompiler.dll are identical' }
$cpu = Get-CimInstance Win32_Processor
$meta = [ordered]@{ run = $RunId; machine = $env:COMPUTERNAME; cpu = ($cpu | Select-Object -First 1).Name
    cores = ($cpu | Measure-Object NumberOfCores -Sum).Sum; logical = ($cpu | Measure-Object NumberOfLogicalProcessors -Sum).Sum
    ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB); os = [Environment]::OSVersion.VersionString
    arch = $env:PROCESSOR_ARCHITECTURE; pairs = $Pairs; sdk = @($orig, $patched); repos = @($sel) }
$meta | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $resultsDir "$RunId.meta.json")
Log "Run $RunId on $($meta.cpu) ($($meta.logical) logical), SDK $($orig.SdkVersion): orig $($orig.Hash.Substring(0, 8)) vs $($patched.Name) $($patched.Hash.Substring(0, 8)) ($($patched.Version))"

foreach ($r in $sel) {
    try {
        $dir = Sync-Repo $r
        $slnFull = Join-Path $dir $r.sln
        if (-not (Test-Path $slnFull)) { throw "Solution not found: $slnFull" }
        Set-GlobalJson $dir $slnFull $orig.SdkVersion
        Set-NuGetMirror $dir
        Push-Location (Split-Path $slnFull -Parent)
        try {
            Use-Sdk $orig
            $restoreLog = Join-Path $logDir "$($r.name)_restore.log"
            $sw = [Diagnostics.Stopwatch]::StartNew()
            & "$($orig.Root)\dotnet.exe" restore $slnFull -v:m @common *> $restoreLog
            if ($LASTEXITCODE) { throw "restore failed ($LASTEXITCODE), see $restoreLog" }
            Log ('{0,-16} restored in {1:N0}s' -f $r.name, $sw.Elapsed.TotalSeconds)
            if ($PrepareOnly) { continue }

            Stop-BuildServers $orig
            Stop-BuildServers $patched
            $w1 = Invoke-Build $r $slnFull $orig 'warmup' 0
            $w2 = Invoke-Build $r $slnFull $patched 'warmup' 0
            if ($w1.exit -or $w2.exit) { Log "$($r.name): warm-up build failed, skipping (see logs)"; continue }
            for ($i = 1; $i -le $Pairs; $i++) {
                $order = if ($i % 2) { @($orig, $patched) } else { @($patched, $orig) }
                foreach ($s in $order) { Invoke-Build $r $slnFull $s 'measure' $i | Out-Null }
            }
        } finally {
            Pop-Location
        }
    } catch {
        Log "$($r.name): ERROR $($_.Exception.Message)"
    }
}
Stop-BuildServers $orig
Stop-BuildServers $patched
Show-Summary
if ($MetricsCsv -and (Test-Path $resultsFile)) {
    $m = @(Get-Content $resultsFile | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.kind -eq 'measure' -and $_.exit -eq 0 })
    $lines = foreach ($g in ($m | Group-Object repo, variant)) { '{0}_{1},{2:F2}' -f $g.Group[0].repo, $g.Group[0].variant, ($g.Group | Measure-Object secs -Average).Average }
    $lines += 'scenario_runtime,{0:F2}' -f ($m | Measure-Object secs -Sum).Sum
    Set-Content $MetricsCsv ($lines -join "`n") -NoNewline
}
