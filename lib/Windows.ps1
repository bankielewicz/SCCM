function Test-TriageServiceIdentity {
    param([string]$StartName, [string]$Computer, [string]$Sid, [string]$Account)
    if (!(Test-TriageLocalHost $Computer) -or !$StartName) { return $false }
    switch -Regex ($StartName) {
        '^(?:LocalSystem|NT AUTHORITY\\SYSTEM)$' { return $Sid -eq 'S-1-5-18' }
        '^(?:NT AUTHORITY\\)?Network\s?Service$' { return $Sid -eq 'S-1-5-20' }
        '^(?:NT AUTHORITY\\)?Local\s?Service$' { return $Sid -eq 'S-1-5-19' }
    }
    $expected = $StartName -replace '^\.\\',([Environment]::MachineName + '\')
    if ($expected -eq $Account) { return $true }
    try { return ([Security.Principal.NTAccount]::new($expected).Translate([Security.Principal.SecurityIdentifier]).Value -eq $Sid) }
    catch { return $false }
}

function Get-TriageService {
    param($Context, [string]$Computer, [string]$Name, [switch]$Optional)
    $query = @{
        ClassName = 'Win32_Service'; Filter = "Name='$Name'"; Property = @('Name','State','StartName','StartMode')
        OperationTimeoutSec = $Context.Config.Timeout; ErrorAction = 'Stop'
    }
    if (!(Test-TriageLocalHost $Computer)) { $query.ComputerName = $Computer }
    $hint = 'Confirm the host and installed role. Check Service Control Manager events for an exit or startup error before changing the service.'
    try {
        $service = Get-CimInstance @query
        if (!$service) {
            Add-TriageCheck $Context "Service.$Name" $Name Unknown "Service absent on $Computer." $hint Service
            return
        }
        $status = 'Passed'
        if ($service.State -ne 'Running') {
            $status = 'Warning'
            if ($Optional) { $status = 'Info'; $hint = 'A demand-start service may be idle. Check its events at the failure time.' }
        }
        Add-TriageCheck $Context "Service.$Name" $Name $status "$Computer / $($service.State) / $($service.StartMode) / $($service.StartName)" $hint Service
        return $service
    } catch {
        Add-TriageCheck $Context "Service.$Name" $Name Unknown "$Computer / $($_.Exception.Message)" 'Service inventory was unavailable. Check locally or verify existing CIM read access.' Coverage
    }
}

function Get-TriageSiteIdentity {
    param($Context)
    $computer = $Context.Config.SiteServer
    $svc = Get-TriageService $Context $computer 'SMS_SITE_COMPONENT_MANAGER'
    $run = $Context.Run
    if ($svc) {
        $run.ServiceAccount = [string]$svc.StartName
        $run.ServiceMatch = Test-TriageServiceIdentity $svc.StartName $computer $Context.Sid $run.Identity
        if ($svc.StartName -match '^(LocalSystem|NT AUTHORITY\\SYSTEM|(?:NT AUTHORITY\\)?Network\s?Service)$') {
            $shortName = $computer.Split('.')[0]
            if (Test-TriageLocalHost $computer) { $shortName = [Environment]::MachineName }
            $run.ExpectedNetwork = $shortName + '$'
        } else { $run.ExpectedNetwork = $run.ServiceAccount }
    }
    if ($run.ServiceMatch) {
        Add-TriageCheck $Context 'Identity' 'Endpoint identity' Info "Local service account matches this process ($($run.Identity)). The SQL probe will report the login SQL actually sees." 'Check the original login and authentication scheme returned by SQL. A separate client driver can behave differently.' Identity
    } else {
        $expected = 'The service identity could not be read.'
        if ($run.ExpectedNetwork) { $expected = "Service: $($run.ServiceAccount). Expected on remote SQL: $($run.ExpectedNetwork) (confirm domain)." }
        Add-TriageCheck $Context 'Identity' 'Endpoint identity' Skipped "$expected Running as $($run.Identity) on $($run.Computer)." 'Compare an endpoint snapshot from the site server under the established service identity. A user login tests only that user.' Identity
    }
}

function Get-TriageWindowsHealth {
    param($Context)
    $cfg = $Context.Config
    if ($Context.SiteScope) {
        Get-TriageSiteIdentity $Context
        $null = Get-TriageService $Context $cfg.SiteServer 'SMS_EXECUTIVE'
        if (Test-TriageLocalHost $cfg.SiteServer) {
            $drivers = foreach ($major in 18,17) {
                $name = "ODBC Driver $major for SQL Server"
                $path = Get-TriageRegistryValue "SOFTWARE\ODBC\ODBCINST.INI\$name" Driver
                if ($path -and [IO.File]::Exists($path)) { "$name $([Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileVersion)" }
            }
            if ($drivers) {
                Add-TriageCheck $Context Driver 'Site SQL drivers' Info ($drivers -join ' / ') 'Compare with the driver required by the installed ConfigMgr build. This tool uses .NET SqlClient.' Driver
            } else {
                Add-TriageCheck $Context Driver 'Site SQL drivers' Unknown 'No readable 64-bit Microsoft ODBC 17 or 18 registration detected.' 'Verify the supported driver and version for this ConfigMgr build, especially after setup.' Driver
            }
        }
    }
    if ($Context.SqlScope -and $Context.Node) {
        $service = 'MSSQLSERVER'
        if ($cfg.SqlInstance) { $service = 'MSSQL$' + $cfg.SqlInstance }
        $null = Get-TriageService $Context $Context.Node $service
    }
    if ($Context.ClientScope) {
        $local = [Environment]::MachineName
        $null = Get-TriageService $Context $local CcmExec
        $null = Get-TriageService $Context $local BITS -Optional
        if ($cfg.Focus -in 'Software updates','All areas') { $null = Get-TriageService $Context $local wuauserv -Optional }
        try {
            $ccm = Get-CimInstance -Namespace root\ccm -ClassName SMS_Client -OperationTimeoutSec $cfg.Timeout -ErrorAction Stop | Select-Object -First 1
            if (!$ccm) { throw 'No local SMS_Client instance was returned.' }
            $site = Get-TriageRegistryValue 'SOFTWARE\Microsoft\SMS\Mobile Client' 'AssignedSiteCode'
            if (!$site) { $site = 'unknown' }
            Add-TriageCheck $Context ClientWmi 'Client WMI' Passed "$local / SMS_Client $($ccm.ClientVersion) / assigned site $site" 'Confirm the site code against the intended boundary group and management point.' Client
        } catch {
            Add-TriageCheck $Context ClientWmi 'Client WMI' Unknown $_.Exception.Message 'Run on the affected client. Review ccmsetup and CcmEval before considering client repair.' Client
        }
    }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot([Environment]::SystemDirectory))
    $free = [math]::Round($drive.AvailableFreeSpace / 1GB,1)
    $percent = [math]::Round(100 * $drive.AvailableFreeSpace / $drive.TotalSize,1)
    $status = 'Info'
    if ($free -lt 5) { $status = 'Warning' }
    Add-TriageCheck $Context Space 'Local system drive' $status "$($Context.Run.Computer) / $($drive.Name) / $free GiB free ($percent%)" 'Compare space with the update, cache or setup requirement. The 5 GiB warning is a triage hint.' Storage
    $reboot = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    ) | Where-Object { Test-Path -LiteralPath $_ -ErrorAction SilentlyContinue }
    $detail = 'No visible CBS or Windows Update pending reboot key.'
    if ($reboot) { $detail = 'Review pending reboot marker: ' + ($reboot -join ', ') }
    Add-TriageCheck $Context Reboot 'Local restart indicators' Info $detail 'Check maintenance history before scheduling any restart. These two indicators are not exhaustive.' Windows
}

function Read-TriageEventLog {
    param($Context, [string]$Computer, [string]$Channel, [string]$Label, [string]$Path)
    $bucket = New-TriageBucket $Label $Context.Config.MatchLimit
    $filter = @{ StartTime = $Context.Window.Start; EndTime = $Context.Window.End }
    $opts = @{ FilterHashtable = $filter; ErrorAction = 'Stop'; MaxEvents = $Context.Config.EventLimit }
    if ($Path) { $filter.Path = $Path }
    else {
        $filter.LogName = $Channel
        if (!(Test-TriageLocalHost $Computer)) { $opts.ComputerName = $Computer }
    }
    $filter.Level = @(1,2,3)
    try {
        Get-WinEvent @opts | ForEach-Object {
            $eventItem = $_
            $bucket.Read++
            $provider = [string]$eventItem.ProviderName
            if ($provider -match 'WindowsUpdateClient|BITS-Client' -and !$Context.ClientScope) { return }
            if ($provider -match '^MSSQL|^SQLAgent|^SQLSERVERAGENT|^SQLBrowser' -and !$Context.SqlScope) { return }
            if ($provider -match '^(?:MSSQL|SQLSERVERAGENT|SQLAgent|SQLBrowser|SMS|Configuration Manager|Ccm|Schannel|Service Control Manager|NETLOGON|LsaSrv|Kerberos|FailoverClustering|Microsoft-Windows-(?:Schannel|Security-Kerberos|DNS-Client|FailoverClustering|Time-Service|WindowsUpdateClient|BITS-Client|WMI-Activity)|MsiInstaller|IIS|WAS|Disk|Ntfs|StorPort|Application Error|\.NET Runtime)') {
                $message = [string]$eventItem.Message
                if ($provider -match '^(Service Control Manager|Application Error|\.NET Runtime)' -and $message -notmatch 'SMS_|CCM|Configuration Manager|SQL Server|MSSQL|WSUS|W3SVC|Windows Update|BITS|sitecomp|smsexec') { return }
                if (!$message) { $message = 'Provider message unavailable. Review the event on the source computer.' }
                if ($provider -match '^MsiInstaller' -and !$Context.ClientScope -and $message -notmatch 'SQL Server|Configuration Manager|ODBC|ConfigMgr') { return }
                $signal = Get-TriageSignal $message $Label $true
                if ($signal -eq 'Review' -and $provider -match 'WindowsUpdateClient') { $signal = 'Update or servicing' }
                if ($signal -eq 'Review' -and $provider -match 'BITS-Client') { $signal = 'Content delivery' }
                if ($provider -match '^MSSQL' -and $eventItem.Id -eq 18456) { $signal = 'Login rejected' }
                if ($provider -match 'Schannel') { $signal = 'TLS or handshake' }
                if ($provider -match 'DNS-Client') { $signal = 'Name resolution' }
                if ($eventItem.TimeCreated) {
                    Add-TriageRecord $Context $bucket $eventItem.TimeCreated.ToUniversalTime() $signal $message "$provider / ID $($eventItem.Id) / record $($eventItem.RecordId)"
                } else { $bucket.Undated++ }
            }
        }
        $bucket.Partial = $bucket.Read -ge $opts.MaxEvents
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
            Add-TriageCheck $Context "Source.$Label" $Label Unknown $_.Exception.Message 'Check Event Log read access and the physical node. Export EVTX files if remote access is unavailable.' Coverage
            return
        }
    }
    Complete-TriageBucket $Context $bucket 'Critical, error and warning events from relevant providers. Other events excluded.'
}

function Read-TriageEvents {
    param($Context)
    $cfg = $Context.Config
    if ($Context.Mode -eq 'Live' -and $cfg.ReadEvents) {
        $nodes = @()
        if ($Context.SiteScope) { $nodes += $cfg.SiteServer }
        if ($Context.SqlScope -and $Context.Node) { $nodes += $Context.Node }
        if ($Context.ClientScope) { $nodes += [Environment]::MachineName }
        foreach ($node in ($nodes | Select-Object -Unique)) {
            foreach ($channel in 'Application','System') {
                Read-TriageEventLog $Context $node $channel "$node/$channel" ''
            }
        }
    } else {
        Add-TriageCheck $Context LiveEvents 'Live Event Viewer' Skipped 'Live Windows events were not requested.' 'Use Settings to enable live events or point to exported EVTX files.' Coverage
    }
    if ($cfg.EventFiles) {
        $files = 0
        foreach ($role in 'Site-','SQL-','Client-','') {
            foreach ($channel in 'Application','System') {
                $name = "$role$channel.evtx"
                $path = [IO.Path]::Combine($cfg.EventFiles,$name)
                if (![IO.File]::Exists($path)) { continue }
                $files++
                Read-TriageEventLog $Context '' $channel "Export/$name" $path
            }
        }
        if (!$files) {
            Add-TriageCheck $Context EventFiles 'Exported events' Unknown 'No supported EVTX files were accessible.' 'Use Application.evtx or System.evtx, optionally prefixed by Site-, SQL- or Client-.' Coverage
        }
    }
}
