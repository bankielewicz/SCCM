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
function Write-CheckedEntryPoint {
    param([string]$Path,[string]$Text)
    $parseErrors = $null
    $null = [Management.Automation.Language.Parser]::ParseInput($Text,[ref]$null,[ref]$parseErrors)
    if ($parseErrors) { throw "Generated PowerShell did not parse. $($parseErrors[0])" }
    if ($Check) {
        if (![IO.File]::Exists($Path) -or [IO.File]::ReadAllText($Path).Replace("`r`n","`n") -cne $Text) {
            throw 'Regenerate project entry points with build\New-TriageLauncher.ps1.'
        }
    } else {
        [IO.File]::WriteAllText($Path,$Text.Replace("`n","`r`n"),[Text.UTF8Encoding]::new($true))
    }
}
Write-CheckedEntryPoint $launcher $output
"Verified desktop launcher with $($modules.Count) source files and five embedded assets."

# Embed only the service helper's dependencies. It cannot start the interactive
# desktop, collect VMware events or prepare support bundles.
$endpoint = [Collections.Generic.List[string]]::new()
$endpoint.Add('$script:TriageHome = $PSScriptRoot')
$shared = Read-ProjectText 'lib\Support.ps1'
if ($shared -notmatch '(?m)^\$script:TriageVersion = ''\d+\.\d+\.\d+''$') { throw 'Missing version.' }
$endpoint.Add($Matches[0])
$parts = [ordered]@{
    Support = 'Get-TriageTime Protect-TriageText Get-TriageRegistryValue Get-TriagePaths Initialize-TriageFolders Get-TriageDefaults Test-TriageLocalHost Assert-TriageSettings Get-TriageWindow Write-TriageFile Write-TriageLog Set-TriageProgress Add-TriageCheck Get-TriageTarget'
    Topology = '*'
    Playbooks = 'Get-TriagePlaybooks Get-TriageProfiles'
    Windows = 'Get-TriageSiteIdentity Test-TriageServiceIdentity Get-TriageService'
    Connectivity = '*'
    SqlDiagnostics = 'Test-TriageCatalog Invoke-TriageSql New-TriageOdbcConnection Test-TriageOdbc'
    Analysis = '*'
    Investigation = 'New-TriageContext Complete-TriageRun Invoke-TriageStage'
    Endpoint = 'Get-TriageEndpointFields Get-TriageEndpointConfig Invoke-TriageEndpointRun'
}
foreach ($name in $parts.Keys) {
    $source = Read-ProjectText "lib\$name.ps1"
    $tree = [Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null)
    $definitions = @($tree.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] })
    $requested = $parts[$name].Split(' ')
    if ($parts[$name] -eq '*') { $requested = $definitions.Name }
    foreach ($fn in $requested) {
        $matchesFound = @($definitions | Where-Object Name -eq $fn)
        if ($matchesFound.Count -ne 1) { throw "Review endpoint dependency $fn in $name." }
        $endpoint.Add($matchesFound[0].Extent.Text)
    }
}
$stub = Read-ProjectText 'build\Endpoint.template'
if (!$stub.Contains('# STATIC ENDPOINT CONTENT')) { throw 'Missing endpoint placeholder.' }
$helper = $stub.Replace('# STATIC ENDPOINT CONTENT',($endpoint -join "`n`n")) + "`n"
Write-CheckedEntryPoint (Join-Path $project 'Invoke-SccmEndpointCheck.ps1') $helper
"Verified standalone endpoint helper with $($endpoint.Count - 2) shared functions."
