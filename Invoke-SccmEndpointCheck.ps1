#requires -Version 5.1
<#
.SYNOPSIS
    Compare SQL connectivity from an existing, authorized site service context.
.DESCRIPTION
    Takes no parameters. Run a protected copy through the site's approved execution
    channel on the site server. No credential prompts, impersonation or elevation.
    The local service account must match before any connection is attempted.
    Exit 0 = database and site view read, 1 = failed/incomplete, 2 = identity unverified.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Load.ps1')
try {
    $endpointResult = Invoke-TriageRun (Get-TriageEndpointConfig) Endpoint
    Write-Output $endpointResult.Snapshot
    if (!$endpointResult.Run.ServiceMatch) { exit 2 }
    $passed = @($endpointResult.Run.Checks | Where-Object { $_.Id -in 'Database','SiteView' -and $_.Status -eq 'Passed' })
    if ($passed.Count -ne 2) { exit 1 }
    exit 0
} catch {
    [Console]::Error.WriteLine((Protect-TriageText $_.Exception.Message))
    exit 1
}
