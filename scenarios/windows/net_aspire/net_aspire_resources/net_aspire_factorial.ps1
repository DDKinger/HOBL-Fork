# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$factorialLog = "$scriptDrive\hobl_data\net_aspire_factorial.ndjson"

function Assert-FactorialDefaults {
    if (Test-Path -LiteralPath $factorialLog) { throw ' ERROR - Refusing to mix factorial rows.' }
    if ((Get-Hash $config) -ne $configHash -or $env:DOTNET_ThreadPool_UseWindowsThreadPool -or
        $env:COMPlus_ThreadPool_UseWindowsThreadPool -or $env:NET_ASPIRE_ILLINK_DIR -or
        $env:CustomAfterDirectoryBuildTargets -or $env:CustomAfterMicrosoftCommonTargets -or
        $env:SharedCompilationId -or $env:RoslynCommandLineLogFile -or $env:ReportAnalyzer) {
        throw ' ERROR - Unexpected MSBuild configuration or inherited factorial override.'
    }
    if (!(Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled) {
        throw ' ERROR - Factorial runs require Defender real-time protection.'
    }
    $preferences = Get-MpPreference -ErrorAction Stop
    if ($preferences.ExclusionProcess -match '(^|\\)(dotnet|MSBuild|VBCSCompiler|csc)\.exe$') {
        throw ' ERROR - Existing Defender exclusion for a build process.'
    }
    foreach ($path in $preferences.ExclusionPath) {
        if (!$path) { continue }
        $excluded = [Environment]::ExpandEnvironmentVariables($path).TrimEnd('\')
        foreach ($dir in $layout.Source, $layout.Packages, $layout.Http, $layout.Temp, $sdkDir) {
            if ($dir -like $excluded -or $dir -like "$excluded\*") {
                throw " ERROR - Existing Defender exclusion covers $dir."
            }
        }
    }
    Write-Host "-- Factorial $Factorial, Roslyn=$Variant newILLink=$NewILLink drive=$WorkloadDrive MSBuild SHA256=$configHash"
}

function Get-FactorialAnalyzerFiles {
    # The pinned SDK uses different packs for net10.0 and net11.0. Reject stale cache replacements.
    $inputs = if ($NewILLink) {
        @{ dir = $env:NET_ASPIRE_ILLINK_DIR; hash = $previewAnalyzerHash }
    } else {
        $root = Join-Path $layout.Packages 'microsoft.net.illink.tasks'
        @{ dir = "$root\10.0.15\analyzers\dotnet\cs"; hash = '43544DA53A0966E3F5F78A5D8232F742F3BB7012FEA4BDABB27D1FE7647EAA4C' }
        @{ dir = "$root\11.0.0\analyzers\dotnet\cs"; hash = '56EA642F3B0A675B26367B78D69424480F9205D201F9E05A34BEDC19FB7F50E5' }
    }
    foreach ($item in $inputs) {
        $file = Join-Path $item.dir 'ILLink.RoslynAnalyzer.dll'
        $digest = Get-Hash $file
        if ($digest -ne $item.hash) { throw " ERROR - Unexpected analyzer SHA256=$digest for $file." }
        [pscustomobject]@{
            version = [Reflection.AssemblyName]::GetAssemblyName($file).Version.ToString()
            sha256 = $digest
        }
    }
}

function Get-FactorialDiagnostics($BuildLog) {
    # Only compiler timing rows establish execution. Paths and assembly references are not load evidence.
    $report = '(^|\s)<?[\d.,]+\s+<?\d+\s+ILLink\.RoslynAnalyzer, Version=([\d.]+),'
    $diagnostic = '\b(?:warning|error)\s+[A-Z]+\d+\s*:'
    $versions = @{}
    $messages = [Collections.Generic.HashSet[string]]::new()
    $marker = $false
    $inputPath = "$env:NET_ASPIRE_ILLINK_DIR\ILLink.RoslynAnalyzer.dll"
    Select-String -LiteralPath $BuildLog -Pattern 'ILLink\.RoslynAnalyzer, Version=', 'HOBL ILLink ', $diagnostic |
        ForEach-Object {
            $line = $_.Line.Trim()
            if ($line -match $report) {
                $versions[$Matches[2]]++
            } elseif ($line -match $diagnostic) {
                [void]$messages.Add($line)
            } elseif ($line.Contains('HOBL ILLink ') -and $line.Contains($inputPath, [StringComparison]::OrdinalIgnoreCase)) {
                $marker = $true
            }
        }
    return @{ reported = $versions; diagnostics = @($messages | Sort-Object); redirected = $marker }
}

function Write-FactorialEvidence($Block, $Compiler, $Round) {
    $nodes = @(Get-AspireMSBuild | Sort-Object ProcessId | ForEach-Object {
        [pscustomobject]@{ pid = $_.ProcessId; start = $_.CreationDate.ToUniversalTime() }
    })
    $start = $Compiler.StartTime.ToUniversalTime()
    $identity = "$($Compiler.Id):$($start.Ticks);" + (($nodes | ForEach-Object { "$($_.pid):$($_.start.Ticks)" }) -join ';')
    $hash = Get-Hash $server
    $files = @(Get-FactorialAnalyzerFiles)
    $info = Get-FactorialDiagnostics "$scriptDrive\hobl_data\net_aspire_build.log"
    $evidence = [ordered]@{
        mode = $Factorial; loop = $Round; roslyn = $Variant; newILLink = [bool]$NewILLink
        drive = $WorkloadDrive; blockStart = $Block.start; msbuild = $nodes
        compilerPid = $Compiler.Id; compilerStart = $start; compilerSha256 = $hash
        analyzerFiles = $files; analyzerReports = $info.reported; diagnostics = $info.diagnostics
    }
    if ($ProtoOverlay -ne 'off') {
        $payloads = Get-AspireIpcFiles $ProtoOverlay
        Assert-AspireIpcFiles $sdkDir $payloads
        $evidence.protoOverlay = $ProtoOverlay
        $evidence.protoSha256 = @{}
        foreach ($part in $payloads.Keys) { $evidence.protoSha256[$part] = $payloads[$part].hash }
    }
    $evidence | ConvertTo-Json -Depth 5 -Compress | Add-Content -LiteralPath $factorialLog -Encoding utf8
    Write-Host "-- Factorial loop=$Round compiler=$($Compiler.Id) nodes=$($nodes.pid -join ',') reported ILLink=$($info.reported.Keys -join ',') diagnostics=$($info.diagnostics.Count)"
    if (!$nodes.Count -or $start -lt $Block.start -or ($nodes | Where-Object { $_.start -lt $Block.start }) -or
        ($Block.identity -and $identity -ne $Block.identity) -or $hash -ne $expected) {
        throw ' ERROR - Stale or changed compiler server, DLL or MSBuild node set in factorial row.'
    }
    $Block.identity = $identity
    if (($NewILLink -and !$info.redirected) -or ($info.diagnostics -match '\b(CS8032|CS8034|CS9057|AD0001)\b')) {
        throw ' ERROR - Missing ILLink redirect or analyzer failure in factorial build.'
    }
    if ($Factorial -eq 'diagnostic') {
        $observed = @($info.reported.Keys | Sort-Object)
        if (!$observed.Count -or ($observed -join ',') -ne (($files.version | Sort-Object -Unique) -join ',')) {
            throw ' ERROR - Compiler did not report exactly the expected ILLink analyzer versions.'
        }
    }
}
