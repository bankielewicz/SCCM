#requires -Version 5.1
<#
.SYNOPSIS
    Opens the read-only SCCM SQL Triage desktop application, with no arguments.
.DESCRIPTION
    Keep the lib and assets folders adjacent to this file. Saved results, reports
    and script logs stay under output, reports and logs beside this launcher.
#>
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'SCCM SQL Triage requires Windows with a desktop session.' }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $engine = 'powershell.exe'
    if ($PSVersionTable.PSEdition -eq 'Core') { $engine = 'pwsh.exe' }
    & (Join-Path $PSHOME $engine) -NoProfile -STA -File $PSCommandPath
    return
}
Add-Type -AssemblyName WindowsBase,PresentationCore,PresentationFramework,System.Windows.Forms
try {
    . (Join-Path $PSScriptRoot 'lib\Load.ps1')
    . (Join-Path $PSScriptRoot 'lib\View.ps1')
    . (Join-Path $PSScriptRoot 'lib\Window.ps1')
    if ($MyInvocation.InvocationName -ne '.') {
        $windowState = New-TriageWindow
        $null = $windowState.Window.ShowDialog()
    }
} catch {
    if ($MyInvocation.InvocationName -eq '.') { throw }
    $description = $_.Exception.Message
    if ($description -match 'AuthorizationManager|digitally signed|running scripts is disabled|cannot be loaded because') {
        $description += [Environment]::NewLine + 'PowerShell could not authorize the complete installation. Ask your Windows administrator to review publisher trust, policy and the deployment source for all scripts.'
    }
    $null = [Windows.MessageBox]::Show($description,'SCCM SQL Triage • startup','OK','Error')
    exit 1
}
