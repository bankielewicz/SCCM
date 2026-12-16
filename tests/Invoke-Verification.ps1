#requires -Version 5.1
# Run from an STA host. Uses temporary, synthetic fixtures only.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if ($env:OS -ne 'Windows_NT' -or [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Launch Windows PowerShell or PowerShell 7 on Windows with -STA.'
}
& (Join-Path $root 'build\New-TriageLauncher.ps1') -Check
Import-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -ErrorAction Stop
$config = New-PesterConfiguration
$config.Run.Path = $PSScriptRoot
$config.Run.PassThru = $true
$config.TestRegistry.Enabled = $false
$config.Output.Verbosity = 'Normal'
$result = Invoke-Pester -Configuration $config
if ($result.Result -ne 'Passed' -or !$result.PassedCount -or $result.SkippedCount -or $result.NotRunCount -or $result.InconclusiveCount) {
    throw 'One or more desktop or collector tests failed or did not run.'
}
