# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

param(
    [Parameter(Mandatory)][int]$Jobs,
    [Parameter(Mandatory)][int]$Loop,
    [Parameter(Mandatory)][string]$DataDir,
    [switch]$AlignedProfile
)

$ErrorActionPreference = 'Stop'
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
. (Join-Path $PSScriptRoot 'llvm_toolchain.ps1')
$installDir = "$env:ProgramFiles\LLVM"
if (-not (Test-Path "$installDir\bin\clang-cl.exe")) {
    $installDir = Split-Path (Split-Path (Get-Command clang-cl.exe -CommandType Application).Source)
}
$compiler = Get-LlvmCompilerInfo -InstallDir $installDir -ExpectedVersion '21.1.8'
if ($compiler.Architecture -ne 'arm64') { throw ' ERROR - Aligned LLVM requires native ARM64.' }

$venv = Join-Path $PSScriptRoot '.venv'
if ($Loop -eq 0) {
    $basePython = pyenv which python
    if ($LASTEXITCODE -ne 0 -or -not $basePython -or -not (Test-Path -LiteralPath $basePython.Trim() -PathType Leaf)) {
        throw ' ERROR - Preinstalled pyenv Python required.'
    }
    & ($basePython.Trim()) -m venv --without-pip $venv
    if ($LASTEXITCODE -ne 0) { throw ' ERROR - Failed to create isolated LLVM venv.' }
}
$python = Join-Path $venv 'Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { throw ' ERROR - Missing LLVM venv.' }
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { $vswhere = "$env:ProgramFiles\Microsoft Visual Studio\Installer\vswhere.exe" }
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.ARM64 -property installationPath
if (-not $vs) { throw ' ERROR - Preinstalled Visual Studio ARM64 tools required.' }
$devCmd = Join-Path $vs 'Common7\Tools\VsDevCmd.bat'
if (-not (Test-Path -LiteralPath $devCmd)) { throw " ERROR - Missing $devCmd" }
Write-Host "LLVM: $($compiler.ClangCl); Python: $python; VS: $devCmd"
cmd /c "call `"$devCmd`" -arch=arm64 -host_arch=arm64 -no_logo && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') {
        [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
    }
}
if ($LASTEXITCODE -ne 0) { throw ' ERROR - VsDevCmd failed.' }
$env:Path = (Split-Path $compiler.ClangCl) + ';' + $env:Path
$profileArgs = @()
if ($AlignedProfile) { $profileArgs += '--profile' }
& $python (Join-Path $PSScriptRoot 'driver.py') $Jobs $Loop $DataDir $compiler.ClangCl $compiler.ClangClSha256 @profileArgs
exit $LASTEXITCODE
