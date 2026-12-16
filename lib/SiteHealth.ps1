# No installers, permission changes, promotions or write tests.
function Get-TriageDriverVersion {
    param([string]$Provider = 'ODBC Driver 18 for SQL Server')
    $path = Get-TriageRegistryValue "SOFTWARE\ODBC\ODBCINST.INI\$Provider" 'Driver'
    if (!$path -or $path -notmatch '^[A-Za-z]:\\' -or ![IO.File]::Exists($path)) { return '' }
    try {
        # FileVersion may encode the year and build rather than the product release.
        $versionText = [Diagnostics.FileVersionInfo]::GetVersionInfo($path).ProductVersion
        if ($versionText -match '^\s*(\d+\.\d+\.\d+\.\d+)\b') { return $Matches[1] }
    } catch { return '' }
    return ''
}

function Get-TriageDriverRule {
    param([string]$Version, [string]$Release)
    $status = 'Info'
    $next = 'Confirm the ConfigMgr release and driver product version on each node. Compare ConfigMgrPrereq.log and the current Microsoft prerequisite list.'
    $reason = 'The release or product version is unknown. No compatibility conclusion.'
    $minimum = ''
    $known = $Release -in '2309','2403','2409','2503','2509','2603','2609'
    if ($known -and [int]$Release -ge 2609) { $minimum = '18.6.2.1' }
    elseif ($known -and [int]$Release -ge 2503) { $minimum = '18.4.1.1' }
    if (!$Version -or $Version -notmatch '^18\.\d+\.\d+\.\d+$') {
        $status = 'Unknown'
        $reason = 'Could not verify a registered 64-bit ODBC 18 product version.'
    } elseif ($Version -eq '18.6.1.1') {
        $status = 'Warning'
        $reason = 'Microsoft identifies this driver as a possible site configuration blocker for all releases.'
    } elseif ($Version -eq '18.7.1.1' -and (!$known -or [int]$Release -le 2603)) {
        $status = 'Warning'
        $reason = 'Microsoft identifies this driver as a possible site configuration blocker through 2603. Supported from 2609. Verify the site release.'
    } elseif ($minimum -and [version]$Version -lt [version]$minimum) {
        $status = 'Warning'
        $reason = "Below the documented installation or upgrade minimum $minimum."
    } elseif ($minimum) {
        $reason = "Meets the $minimum version floor. This check cannot certify compatibility or identify the loaded driver."
    } elseif ($known) {
        $reason = 'ODBC is required for installation or update. Confirm this driver against the specific release.'
    }
    [pscustomobject]@{ Status = $status; Detail = $reason; Next = $next }
}

function Get-TriageLocalDrivers {
    param($Context)
    $cfg = $Context.Config
    $top = $Context.Run.Topology
    $top.Build = Get-TriageSiteBuild
    $found = Get-TriageRelease $top.Build
    if (!$top.Release) { $top.Release = $found }
    $status = if ($top.Release) { 'Info' } else { 'Unknown' }
    if ($found -and $top.Release -ne $found) { $status = 'Warning' }
    $build = if ($top.Build) { $top.Build } else { 'not detected' }
    $release = if ($top.Release) { $top.Release } else { 'unknown' }
    Add-TriageCheck $Context SiteBuild 'ConfigMgr site release' $status "Registry build $build / release used for checks $release." 'Validate the release in the console. On a new candidate use the source site release in Settings. An agent version cannot establish the site version.' Setup
    $top.Driver = Get-TriageDriverVersion
    $rule = Get-TriageDriverRule $top.Driver $top.Release
    Add-TriageCheck $Context Driver 'ODBC 18 prerequisite' $rule.Status "64-bit product $($top.Driver) / ConfigMgr $release. $($rule.Detail)" $rule.Next Driver
    $native = Get-TriageDriverVersion 'SQL Server Native Client 11.0'
    $ole = @('MSOLEDBSQL19','MSOLEDBSQL' | Where-Object { Get-TriageRegistryValue "SOFTWARE\Classes\$_\CLSID" '' })
    $detail = "Native Client 11 product $native / OLE DB registration $($ole -join ', ')."
    $status = 'Info'
    if ($top.Release -eq '2609') {
        if (!$ole.Count) { $status = 'Unknown' }
        $next = 'From 2609, verify Microsoft OLE DB setup. Native Client is no longer a site server prerequisite.'
    } elseif ($top.Release -in '2309','2403','2409','2503','2509','2603') {
        if (!$native) { $status = 'Warning' }
        $next = 'Through 2603, confirm SQL Server Native Client on the site server. Missing Native Client can cause a misleading SQL permission error in HA setup.'
    } else {
        $next = 'Confirm the site release first. Check Native Client through 2603 and OLE DB from 2609. Registration alone does not prove a driver works.'
    }
    Add-TriageCheck $Context Provider 'SQL provider inventory' $status $detail $next Driver
    if (!$cfg.SqlHost) { return }
    $keys = @($cfg.SqlHost)
    if ($cfg.SqlInstance) { $keys += "$($cfg.SqlHost)\$($cfg.SqlInstance)" }
    $aliases = @(
        foreach ($view in 'SOFTWARE','SOFTWARE\WOW6432Node') {
            foreach ($name in $keys) {
                $value = Get-TriageRegistryValue "$view\Microsoft\MSSQLServer\Client\ConnectTo" $name
                if ($value) { "$view / $name → $(Protect-TriageText $value 140)" }
            }
        }
    )
    $top.ListenerAlias = $aliases -join ' | '
    if ($aliases.Count) {
        Add-TriageCheck $Context Alias 'Matching SQL client aliases' Info $top.ListenerAlias 'Check the actual provider and its architecture. Confirm the destination of the application and SQL probe independently.' Target
    }
}

function Get-TriageHaPrerequisites {
    param($Context)
    $cfg = $Context.Config
    $top = $Context.Run.Topology
    Add-TriageCheck $Context HaRole 'Site server HA scope' Info "Selected role $($cfg.SiteRole) / peer $($cfg.PeerSite). Confirm the attempted operation and the active server in Site Server Status." 'Use the same site database and domain, a remote content library, and a separate service connection point. Confirm neither site server hosts a distribution point. Review permissions for both servers and the installation identity.' HA
    if ($top.InstallState -ne 'Unknown' -or $top.NodeState -ne 'Not checked') {
        $status = switch -Regex ($top.InstallState) {
            'failed|Post Installation not started' { 'Warning'; break }
            default { 'Info' }
        }
        if ($top.NodeState -eq 'Warning or error') { $status = 'Warning' }
        Add-TriageCheck $Context HaInstall 'Console status (operator)' $status "$($top.InstallState) / refreshed node status $($top.NodeState)." 'Setup prerequisite checks and later service access are separate. Check SiteComp and FailoverMgr on the passive node and refresh Site Server Status. Promotion is a separate manual operation.' HA
    }
    if ($cfg.PeerSite) {
        if (Test-TriageSameHost $cfg.SiteServer $cfg.PeerSite) {
            Add-TriageCheck $Context HaPeer 'HA peer' Warning 'The configured peer matches the selected site server.' 'Set the other site server or leave the peer blank.' HA
        } else { Test-TriageName $Context $cfg.PeerSite 'Peer' }
    }
    if ($cfg.DpServer -and ((Test-TriageSameHost $cfg.DpServer $cfg.SiteServer) -or (Test-TriageSameHost $cfg.DpServer $cfg.PeerSite))) {
        Add-TriageCheck $Context HaDP 'Distribution point placement' Warning 'A configured DP matches an HA node.' 'Verify actual role placement in the console before continuing setup.' HA
    }
    if (!$cfg.ContentShare) {
        Add-TriageCheck $Context Library 'Remote content library' Skipped 'No content share supplied.' 'Verify the actual remote content library path and full access for both site servers. Set the UNC path to test directory visibility.' HA
    } else {
        $node = $cfg.ContentShare.Split('\')[2]
        $status = 'Info'
        $visible = [IO.Directory]::Exists($cfg.ContentShare)
        if (!$visible -or (Test-TriageSameHost $node $cfg.SiteServer) -or (Test-TriageSameHost $node $cfg.PeerSite)) { $status = 'Warning' }
        Add-TriageCheck $Context Library 'Remote content library' $status "Share host $node / directory visible to the running identity $visible." 'Verify it is remote to both servers. Confirm share and NTFS full control separately for each site account. This check makes no writes and cannot establish effective rights.' HA
    }
    if ($top.RightsReview -ne 'Unverified') {
        Add-TriageCheck $Context RightsReview 'DBA permission review' Info "Operator report / $($top.RightsReview)." 'Confirm the same login, instance and database were reviewed. Preserve the DBA result. Seek a native error before proposing any grant.' Identity
    }
}

function Get-TriageSiteHealth {
    param($Context)
    $top = $Context.Run.Topology
    if ($top.LocalSite) {
        Get-TriageLocalDrivers $Context
        if ($Context.HaScope) {
            try {
                $system = Get-CimInstance -ClassName Win32_ComputerSystem -Property Domain,PartOfDomain,Model,Manufacturer -OperationTimeoutSec $Context.Config.Timeout -ErrorAction Stop
                if (!$system) { throw 'System inventory returned no results.' }
                $top.Domain = $system.Domain
                $top.DomainJoined = [bool]$system.PartOfDomain
                $top.Platform = "$($system.Manufacturer) / $($system.Model)"
                $status = if ($top.DomainJoined) { 'Info' } else { 'Warning' }
                Add-TriageCheck $Context HaNode 'Local site platform' $status "$($top.Platform) / domain joined $($top.DomainJoined) / $($top.Domain)" 'Use Compare HA nodes to compare both local collections. Verify both servers are in the same domain.' HA
            } catch { Add-TriageCheck $Context HaNode 'Local site platform' Unknown $_.Exception.Message 'Confirm domain membership on both site servers.' Coverage }
        }
    } else {
        Add-TriageCheck $Context Driver 'Site drivers and build' Skipped 'The collector is running on another host.' 'Run on each site server to capture its own provider versions, domain and aliases.' Driver
    }
    if ($Context.HaScope) { Get-TriageHaPrerequisites $Context }
}

function Get-TriageDistributionHealth {
    param($Context)
    $cfg = $Context.Config
    $dp = $cfg.DpServer
    if (!$dp) {
        Add-TriageCheck $Context DP 'Distribution point' Skipped 'No distribution point selected.' 'Set a DP host and DP log folder in Settings. Copied logs can be read without a live target.' Coverage
        return
    }
    Test-TriageName $Context $dp 'DP'
    foreach ($service in 'W3SVC','WAS','Winmgmt','BITS') {
        $null = Get-TriageService $Context $dp $service -Prefix 'DP.' -Optional:($service -eq 'BITS')
    }
    $query = @{ ClassName = 'Win32_LogicalDisk'; Filter = 'DriveType=3'; Property = @('DeviceID','Size','FreeSpace')
        OperationTimeoutSec = $cfg.Timeout; ErrorAction = 'Stop' }
    if (!(Test-TriageLocalHost $dp)) { $query.ComputerName = $dp }
    try {
        $drives = @(Get-CimInstance @query | Where-Object { $_.Size -gt 0 -and $null -ne $_.FreeSpace })
        if (!$drives.Count) { throw 'Fixed disk inventory returned no capacity values.' }
        foreach ($drive in $drives) {
            $size = [math]::Round($drive.FreeSpace / 1GB,1)
            $status = if ($size -lt 5) { 'Warning' } else { 'Info' }
            Add-TriageCheck $Context "DpDisk.$($drive.DeviceID)" "DP storage / $($drive.DeviceID)" $status "$dp / $size GiB free" 'Identify the actual content drive and compare free space with the pending package. The 5 GiB threshold is a triage hint.' Storage
        }
    } catch { Add-TriageCheck $Context DpDisk 'DP storage' Unknown $_.Exception.Message 'Check content drive capacity on the distribution point.' Coverage }
}
