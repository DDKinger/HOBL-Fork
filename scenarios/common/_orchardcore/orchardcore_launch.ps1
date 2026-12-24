# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

$ErrorActionPreference = 'Stop'
$python = (pyenv which python | Select-Object -Last 1)
if ($LASTEXITCODE -or !$python -or !(Test-Path -LiteralPath $python.Trim() -PathType Leaf)) {
    throw ' ERROR - A working pyenv Python is required. No toolchain was installed or changed.'
}
$python = $python.Trim()
Write-Host "OrchardCore Python: $python"
& $python -I -B "$PSScriptRoot\orchardcore_worker.py" @args
exit $LASTEXITCODE
