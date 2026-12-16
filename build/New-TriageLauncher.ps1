#requires -Version 5.1
<#
.SYNOPSIS
    Rebuilds the self-contained desktop launcher from repository sources.
.DESCRIPTION
    Run in a source checkout before signing. This build uses literal, inspectable
    PowerShell declarations and UI resources. No installer or downloaded code.
    Use -Check to verify a clean build without writing any files.
#>
[CmdletBinding()]
param([switch]$Check)
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot

function Read-ProjectText {
    param([string]$Relative)
    [IO.File]::ReadAllText((Join-Path $project $Relative)).Replace("`r`n","`n").TrimEnd()
}

$launcher = Join-Path $project 'Start-SccmSqlTriage.ps1'
$template = Read-ProjectText 'build\Launcher.template'
$content = [Collections.Generic.List[string]]::new()
$content.Add('$script:TriageResources = @{')
foreach ($asset in 'Main.xaml','Theme.xaml','Settings.xaml','report.css','report.js') {
    $literal = Read-ProjectText "assets\$asset"
    if ($literal -match "(?m)^'@") { throw "Unexpected here-string boundary in $asset" }
    $content.Add("    '$asset' = @'`n$literal`n'@")
}
$content.Add('}')
$loader = Read-ProjectText 'lib\Load.ps1'
if ($loader -notmatch '(?m)^foreach \(\$component in ([A-Za-z'', ]+)\) \{') { throw 'Review the shared library list.' }
$modules = @($Matches[1].Replace("'",'').Replace(' ','').Split(',')) + @('View','Window')
foreach ($module in $modules) {
    if ($module -notmatch '^[A-Za-z]+$') { throw 'Invalid module name.' }
    $source = Read-ProjectText "lib\$module.ps1"
    if ($module -eq 'Support') {
        $rootLine = '$script:TriageHome = Split-Path -Parent $PSScriptRoot'
        if (!$source.Contains($rootLine)) { throw 'Review the launcher output location.' }
        $source = $source.Replace($rootLine,'$script:TriageHome = $PSScriptRoot')
    }
    $content.Add("#region $module`n$source`n#endregion")
}
if (!$template.Contains('# STATIC PROJECT CONTENT')) { throw 'Missing launcher placeholder.' }
$output = $template.Replace('# STATIC PROJECT CONTENT',($content -join "`n`n")) + "`n"
$parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($output,[ref]$null,[ref]$parseErrors)
if ($parseErrors) { throw "Generated PowerShell did not parse. $($parseErrors[0])" }
if ($Check) {
    if (![IO.File]::Exists($launcher) -or [IO.File]::ReadAllText($launcher).Replace("`r`n","`n") -cne $output) {
        throw 'Regenerate Start-SccmSqlTriage.ps1 with build\New-TriageLauncher.ps1.'
    }
} else {
    [IO.File]::WriteAllText($launcher,$output.Replace("`n","`r`n"),[Text.UTF8Encoding]::new($true))
}
"Verified desktop launcher with $($modules.Count) source files and five embedded assets."
