#requires -Version 5.1
<#
.SYNOPSIS
    Compare SQL connectivity from an existing, authorized site service context.
.DESCRIPTION
    Standalone helper built from reviewed project sources. Takes no parameters. Run a protected copy through the site's approved execution
    channel on the site server. No credential prompts, impersonation or elevation.
    The local service account must match before any connection is attempted.
    Exit 0 = database and site view read, 1 = failed/incomplete, 2 = identity unverified.
#>
$ErrorActionPreference = 'Stop'
$script:TriageHome = $PSScriptRoot

$script:TriageVersion = '1.2.0'

function Get-TriageTime {
    param([datetime]$Date = [datetime]::UtcNow)
    $Date.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [cultureinfo]::InvariantCulture)
}

function Protect-TriageText {
    param([string]$Text, [int]$Length = 640)
    # Omit the remainder after a sensitive field, even with quotes, braces or embedded semicolons.
    $safe = $Text -replace '[\x00-\x1f\x7f]+',' '
    $safe = $safe -replace '(?i)(?:\b(?:pwd|password|passphrase|(?:client[_ -]?)?secret|(?:access[_ -]?|refresh[_ -]?|id[_ -]?)?token|api[_ -]?key|authorization|accountkey|sharedaccesssignature|sig)\b["'']?\s*[:=]|\bbearer\s+).*$', '[sensitive fields omitted]'
    $safe = $safe -replace '(?i)([a-z]+://)[^/\s@]+@','$1[omitted]@'
    if ($safe.Length -gt $Length) { return $safe.Substring(0,$Length) + ' …' }
    $safe.Trim()
}

function Get-TriageRegistryValue {
    param([string]$Key, [string]$Name)
    # Read only this value from the 64-bit view. Never enumerate account key contents.
    $base = $sub = $null
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
        $sub = $base.OpenSubKey($Key)
        if ($sub) { return ([string]$sub.GetValue($Name,'')).Trim() }
    } catch { return '' } finally {
        if ($sub) { $sub.Dispose() }
        if ($base) { $base.Dispose() }
    }
    return ''
}

function Get-TriagePaths {
    param([string]$Id)
    $root = [IO.Path]::GetFullPath($script:TriageHome)
    $output = [IO.Path]::Combine($root,'output')
    $reports = [IO.Path]::Combine($root,'reports')
    $logs = [IO.Path]::Combine($root,'logs')
    if ($Id -and $Id -cnotmatch '\A\d{8}-\d{6}Z-(?:Live|Files|Screenshots|Example|Endpoint|Comparison|Pair|Capture|Monitor)-[a-f0-9]{8}\z') {
        throw 'Invalid run ID. Only local run identifiers can be used as filenames.'
    }
    $directory = [IO.Path]::Combine($output,$Id)
    [pscustomobject]@{
        Output = $output; Logs = $logs; Reports = $reports; Directory = $directory
        Settings = [IO.Path]::Combine($output,'settings.json')
        Snapshot = [IO.Path]::Combine($directory,'evidence.json')
        LogFile = [IO.Path]::Combine($logs,"$Id.log")
        Report = [IO.Path]::Combine($reports,"$Id.html")
    }
}

function Initialize-TriageFolders {
    $paths = Get-TriagePaths
    foreach ($folder in $paths.Output,$paths.Logs,$paths.Reports) {
        try {
            [void][IO.Directory]::CreateDirectory($folder)
            $probe = [IO.Path]::Combine($folder,[guid]::NewGuid().ToString('N') + '.tmp')
            $stream = [IO.FileStream]::new($probe,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
            $stream.Dispose()
        } catch { throw "Cannot write beside the launcher in $folder. Copy the tool to a writable, access-controlled folder. $($_.Exception.Message)" }
    }
}

function Get-TriageDefaults {
    $sms = 'SOFTWARE\Microsoft\SMS'
    $sql = "$sms\SQL Server"
    $account = "$sql\Site System SQL Account"
    $site = Get-TriageRegistryValue "$sms\Identification" 'Site Code'
    if ($site -notmatch '^[a-zA-Z0-9]{3}$') { $site = '' }
    $server = Get-TriageRegistryValue $account 'Server'
    $db = Get-TriageRegistryValue $account 'Database Name'
    $port = Get-TriageRegistryValue $account 'Port'
    if (!$server) { $server = Get-TriageRegistryValue $sql 'Server' }
    if (!$db) { $db = Get-TriageRegistryValue $sql 'Database Name' }
    if (!$port) { $port = Get-TriageRegistryValue $sql 'Port' }
    $service = Get-TriageRegistryValue $sql 'Service Name'
    $instance = ''
    $server = $server -replace '^tcp:',''
    if ($server -match '^(.+),(\d+)$') { $server = $Matches[1]; $port = $Matches[2] }
    if ($server -match '^([^\\]+)\\(.+)$') { $server = $Matches[1]; $instance = $Matches[2] }
    if ($db -match '^([^\\]+)\\(.+)$') {
        if (!$instance) { $instance = $Matches[1] }
        $db = $Matches[2]
    }
    if (!$instance -and $service -match '^MSSQL\$(.+)$') { $instance = $Matches[1] }
    if ($instance -eq 'MSSQLSERVER') { $instance = '' }
    if (!$db -and $site) { $db = "CM_$site" }
    if ($port -eq '0') { $port = '' }
    if (!$port -and !$instance) { $port = '1433' }
    $install = Get-TriageRegistryValue "$sms\Setup" 'Installation Directory'
    if (!$install) { $install = Get-TriageRegistryValue "$sms\Setup" 'InstallationDirectory' }
    $logs = 'D:\Program Files\Microsoft Configuration Manager\Logs'
    $standard = [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'),'Microsoft Configuration Manager','Logs')
    if ($install) { $logs = [IO.Path]::Combine($install,'Logs') }
    elseif (![IO.Directory]::Exists($logs) -and [IO.Directory]::Exists($standard)) { $logs = $standard }

    $sqlLogs = ''
    if ($server -and (Test-TriageLocalHost $server)) {
        $key = 'SOFTWARE\Microsoft\Microsoft SQL Server'
        $inst = 'MSSQLSERVER'
        if ($instance) { $inst = $instance }
        $id = Get-TriageRegistryValue "$key\Instance Names\SQL" $inst
        if ($id) {
            foreach ($num in 0..9) {
                $arg = Get-TriageRegistryValue "$key\$id\MSSQLServer\Parameters" "SQLArg$num"
                if ($arg -match '^-e\s*"?([^"]+)"?$') { $sqlLogs = [IO.Path]::GetDirectoryName($Matches[1]); break }
            }
        }
    }
    $siteBuild = Get-TriageSiteBuild
    $dpServer = $dpLogs = ''
    $dpRoot = Get-TriageRegistryValue "$sms\DP" 'InstallDir'
    if ($dpRoot) {
        $dpServer = [Environment]::MachineName
        foreach ($relative in 'SMS\Logs','Logs') {
            $candidate = [IO.Path]::Combine($dpRoot,$relative)
            if ([IO.Directory]::Exists($candidate)) { $dpLogs = $candidate; break }
        }
    }
    [pscustomobject][ordered]@{
        Focus = 'Site and SQL'
        SiteServer = [Environment]::MachineName
        SiteCode = $site
        SqlHost = $server
        SqlInstance = $instance
        Port = $port
        Database = $db
        SqlNode = ''
        SiteRole = 'Unconfirmed'
        InstallState = 'Unknown'
        NodeState = 'Not checked'
        CheckClocks = $true
        ClockTolerance = 5
        PeerSite = ''
        ConfigMgrRelease = Get-TriageRelease $siteBuild
        ContentShare = ''
        TraceScope = 'Unspecified'
        TraceMarker = ''
        XeSeconds = 120
        XeAllHosts = $false
        RightsReview = 'Unverified'
        TestOdbc = $false
        CsvFolder = ''
        DpServer = $dpServer
        DpLogs = $dpLogs
        ContentId = ''
        VmwareEnabled = $false
        VCenter = ''
        VCenterPort = 443
        SiteVm = ''
        PeerVm = ''
        SqlVm = ''
        HostEvents = $true
        HostPerformance = $true
        VmMetricMode = 'History and recent'
        SiteEsxi = ''
        PeerEsxi = ''
        SqlEsxi = ''
        VmReadyPct = 5
        VmCpuPct = 90
        VmDiskMs = 25
        SqlSlowMs = 250
        WatchSeconds = 60
        WatchSql = $false
        SiteLogs = $logs
        SetupLogs = [IO.Path]::GetPathRoot([Environment]::SystemDirectory)
        ClientLogs = [IO.Path]::Combine($env:WINDIR,'CCM','Logs')
        ClientSetup = [IO.Path]::Combine($env:WINDIR,'ccmsetup','Logs')
        TaskLogs = [IO.Path]::Combine($env:WINDIR,'CCM','Logs','SMSTSLog')
        SqlLogs = $sqlLogs
        EventFiles = ''
        SiteZone = [TimeZoneInfo]::Local.Id
        SqlZone = [TimeZoneInfo]::Local.Id
        Center = ''
        Minutes = 15
        Hours = 24
        Timeout = 6
        TailMB = 8
        Archives = 1
        EventLimit = 500
        MatchLimit = 120
        LogLevel = 'Normal'
        RunInWindow = $true
        ReadEvents = $true
        ReadSqlLog = $true
        TestLogin = $true
        MultiSubnet = $false
    }
}

function Test-TriageLocalHost {
    param([string]$Computer)
    $fqdn = [Environment]::MachineName + '.' + [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName
    $Computer -in @([Environment]::MachineName,$fqdn,'localhost','127.0.0.1')
}

function Assert-TriageSettings {
    param($Config)
    if ($Config.Focus -notin (@((Get-TriagePlaybooks).Name) + 'All areas')) { throw 'Choose a listed investigation area.' }
    foreach ($name in 'SiteServer','SqlHost','SqlNode','PeerSite','DpServer','VCenter','SiteEsxi','PeerEsxi','SqlEsxi') {
        $value = [string]$Config.$name
        if ((!$value -and $name -eq 'SiteServer') -or ($value -and (
            $value.Length -gt 253 -or $value -notmatch '^[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?(?:\.[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?)*$'))) {
            throw "$name requires a single host, DNS name or IPv4 address. Use separate instance and port fields."
        }
    }
    if ($Config.SiteCode -and $Config.SiteCode -notmatch '^[A-Za-z0-9]{3}$') { throw 'Site code must be three letters or digits.' }
    if ($Config.SqlInstance -and $Config.SqlInstance -notmatch '^[A-Za-z0-9_$-]{1,16}$') { throw 'Check the SQL instance name. Enter only the name after the backslash.' }
    if ($Config.Database -and $Config.Database -notmatch '^[\p{L}\p{N}_][\p{L}\p{N}_. $-]{0,127}$') { throw 'Enter just the database name, such as CM_P01.' }
    if ($Config.Port -and ($Config.Port -notmatch '^\d{1,5}$' -or [int]$Config.Port -lt 1 -or [int]$Config.Port -gt 65535)) { throw 'The SQL TCP port must be 1 to 65535.' }
    if ($Config.SqlHost -and !$Config.Port -and !$Config.SqlInstance) { throw 'Specify the static SQL port or a named instance.' }
    Assert-TriageTopology $Config
    foreach ($field in 'SiteLogs','SetupLogs','ClientLogs','ClientSetup','TaskLogs','SqlLogs','EventFiles','CsvFolder','DpLogs','ContentShare') {
        $path = [string]$Config.$field
        if (!$path) { continue }
        if ($path -notmatch '^(?:[A-Za-z]:\\|\\\\[A-Za-z0-9._-]+\\[^\\]+)' -or $path -match '[<>|"?*\x00-\x1f]|^\\\\\.\\') {
            throw "$field needs a full Windows path. Use a local path or an approved UNC share."
        }
        $null = [IO.Path]::GetFullPath($path)
    }
    foreach ($number in @(
        @('Hours',1,720), @('Minutes',1,1440), @('Timeout',2,60), @('TailMB',1,64),
        @('VmReadyPct',1,100), @('VmCpuPct',1,100), @('VmDiskMs',1,5000), @('SqlSlowMs',1,60000), @('WatchSeconds',20,300),
        @('XeSeconds',30,300), @('ClockTolerance',1,300), @('VCenterPort',1,65535), @('Archives',0,6), @('EventLimit',10,5000), @('MatchLimit',10,500)
    )) {
        $name = $number[0]
        if ([string]$Config.$name -notmatch '^\d{1,5}$' -or [int]$Config.$name -lt $number[1] -or [int]$Config.$name -gt $number[2]) {
            throw "$name must be a whole number from $($number[1]) to $($number[2])."
        }
        $Config.$name = [int]$Config.$name
    }
    if ($Config.LogLevel -cnotin 'Off','Normal','Verbose','Debug') { throw 'Choose Off, Normal, Verbose or Debug for logging.' }
    foreach ($name in 'ReadEvents','ReadSqlLog','TestLogin','MultiSubnet','TestOdbc','VmwareEnabled','HostEvents','HostPerformance','WatchSql','RunInWindow','CheckClocks','XeAllHosts') {
        if ($Config.$name -isnot [bool]) { throw "Check the value for $name." }
    }
    foreach ($name in 'SiteZone','SqlZone') { $null = [TimeZoneInfo]::FindSystemTimeZoneById($Config.$name) }
    $null = Get-TriageWindow $Config
}

function Get-TriageWindow {
    param($Config, [datetime]$Now = [datetime]::UtcNow)
    if ($Config.Center) {
        try {
            $wall = [datetime]::ParseExact($Config.Center,'yyyy-MM-dd HH:mm:ss',[cultureinfo]::InvariantCulture)
        } catch { throw 'Enter site time as yyyy-MM-dd HH:mm:ss or clear it for a rolling window.' }
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Config.SiteZone)
        if ($zone.IsInvalidTime($wall) -or $zone.IsAmbiguousTime($wall)) { throw 'That site time is ambiguous or missing at a clock change. Choose a nearby time and widen the window.' }
        $center = [TimeZoneInfo]::ConvertTimeToUtc($wall,$zone)
        $start = $center.AddMinutes(-$Config.Minutes)
        $end = $center.AddMinutes($Config.Minutes)
    } else { $end = $Now.ToUniversalTime(); $start = $end.AddHours(-$Config.Hours) }
    [pscustomobject]@{ Start = $start; End = $end }
}

function Write-TriageFile {
    param([string]$Path, [string]$Text)
    $dest = [IO.Path]::GetFullPath($Path)
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
    $temp = $dest + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp,$Text,[Text.UTF8Encoding]::new($true))
        if ([IO.File]::Exists($dest)) { [IO.File]::Replace($temp,$dest,[NullString]::Value) }
        else { [IO.File]::Move($temp,$dest) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Write-TriageLog {
    param($Context, [string]$Level, [string]$Message)
    $levels = @('Off','Normal','Verbose','Debug')
    if (!$Context.LogFile -or $Context.Level -eq 'Off' -or $levels.IndexOf($Level) -gt $levels.IndexOf($Context.Level)) { return }
    try {
        $line = '{0} [{1}] {2}' -f (Get-TriageTime),$Level,(Protect-TriageText $Message 1500)
        [IO.File]::AppendAllText($Context.LogFile,$line + [Environment]::NewLine,[Text.UTF8Encoding]::new($true))
    } catch { $Context.LogProblem = Protect-TriageText $_.Exception.Message }
}

function Set-TriageProgress {
    param($Context, [int]$Percent, [string]$Message)
    if ($Context.Progress) {
        if ($Context.Progress.Pump) { & $Context.Progress.Pump $Percent $Message }
        $Context.Progress.Percent = $Percent
        $Context.Progress.Message = $Message
    }
    Write-TriageLog $Context Normal $Message
}

function Add-TriageCheck {
    param($Context, [string]$Id, [string]$Name,
        [ValidateSet('Passed','Failed','Warning','Unknown','Skipped','Info')][string]$Status,
        [string]$Detail, [string]$Next = '', [string]$Category = '')
    $check = [pscustomobject][ordered]@{
        Id = $Id; Name = $Name; Status = $Status; Detail = Protect-TriageText $Detail 950
        Next = Protect-TriageText $Next; Category = $Category
    }
    $Context.Checks.Add($check)
    $level = 'Verbose'
    if ($Status -in 'Failed','Unknown','Warning') { $level = 'Normal' }
    Write-TriageLog $Context $level "$Name | $Status | $($check.Detail)"
    Write-TriageLog $Context Debug "$Id | category=$Category | elapsed=$($Context.Clock.ElapsedMilliseconds) ms | $($check.Next)"
}

function Get-TriageTarget {
    param($Config)
    if (!$Config.SqlHost) { return '' }
    if ($Config.Port) { return "tcp:$($Config.SqlHost),$($Config.Port)" }
    return "tcp:$($Config.SqlHost)\$($Config.SqlInstance)"
}

function Get-TriageScopes {
    param([string]$Focus)
    $all = $Focus -eq 'All areas'
    $sql = $all -or $Focus -in 'Site and SQL','Site server HA','Setup and servicing','Site roles and replication'
    [pscustomobject]@{
        Site = $sql
        Sql = $sql
        Ha = $all -or $Focus -eq 'Site server HA'
        Client = $all -or $Focus -in 'Client health and policy','Applications and content','Software updates','OS deployment'
        Distribution = $all -or $Focus -eq 'Distribution point'
        Virtualization = $sql
    }
}

function Get-TriageSiteBuild {
    foreach ($field in 'Full Version','Version') {
        $value = Get-TriageRegistryValue 'SOFTWARE\Microsoft\SMS\Setup' $field
        if ($value -match '^\d+\.\d+\.\d+(?:\.\d+)?$') { return $value }
    }
    return ''
}

function Get-TriageRelease {
    param([string]$Build)
    # Map known builds only. Never infer the installer version from a client agent.
    if ($Build -match '^5\.0+\.(\d+)(?:\.\d+)?$') {
        $names = @{ '9122'='2309'; '9128'='2403'; '9132'='2409'; '9135'='2503'
            '9141'='2509'; '9146'='2603'; '9152'='2609' }
        if ($names.ContainsKey($Matches[1])) { return $names[$Matches[1]] }
    }
    return ''
}

function Get-TriageChoices {
    param([string]$Field)
    switch ($Field) {
        InstallState { 'Unknown','Prerequisite check failed','Preparation in progress','Installation in progress','Installation completed / Post Installation not started','Post Installation in progress','Post Installation failed','Post Installation completed' }
        NodeState { 'Not checked','Installing','Both OK','Warning or error' }
        VmMetricMode { 'Events only','Incident history','Recent samples','History and recent' }
        SiteRole { 'Unconfirmed','Passive candidate','Passive site server','Active site server' }
        TraceScope { 'Unspecified','Login filter returned no rows','Login-filtered capture','No login filter' }
        RightsReview { 'Unverified','Verified by DBA','Discrepancy reported' }
    }
}

function Assert-TriageTopology {
    param($Config)
    foreach ($field in 'SiteRole','TraceScope','RightsReview','InstallState','NodeState','VmMetricMode') {
        if ($Config.$field -cnotin @(Get-TriageChoices $field)) { throw "Select a listed value for $field." }
    }
    if ($Config.TraceMarker -and $Config.TraceMarker -notmatch '^SCCM SQL Triage [0-9a-f]{8}$') {
        throw 'Use the full SQL capture marker from a live run, or leave it blank.'
    }
    if ($Config.ConfigMgrRelease -and $Config.ConfigMgrRelease -notmatch '^[0-9]{2}(?:0[1-9]|1[012])$') {
        throw 'Enter a four-digit ConfigMgr release such as 2603, or leave it blank to mark it unknown.'
    }
    if ($Config.ContentShare -and $Config.ContentShare -notmatch '^\\\\[A-Za-z0-9_][A-Za-z0-9_.-]*\\[^\\]+') {
        throw 'The HA content library must use a full remote UNC share path. Leave it blank if unknown.'
    }
    if ($Config.ContentId -and $Config.ContentId -notmatch '^[a-z0-9][a-z0-9_.-]{2,79}$') {
        throw 'Use a package or content ID with 3 to 80 letters, digits, underscores, periods or hyphens.'
    }
    foreach ($field in 'SiteVm','PeerVm','SqlVm') {
        $value = [string]$Config.$field
        if ($value -and ($value.Length -gt 128 -or $value -match '[*?\[\]`/\\\x00-\x1f]' -or !$value.Trim())) {
            throw "$field needs one exact inventory name. Wildcards and inventory paths are not supported."
        }
    }
}

function Get-TriageHostKey {
    param([string]$Computer)
    if (!$Computer) { return '' }
    if ($Computer -in 'localhost','127.0.0.1') { return [Environment]::MachineName }
    if ($Computer -match '^\d+(?:\.\d+){3}$') { return $Computer }
    $Computer.TrimEnd('.').Split('.')[0]
}

function Test-TriageSameHost {
    param([string]$First,[string]$Second)
    if (!$First -or !$Second) { return $false }
    if ($First -eq $Second) { return $true }
    if ($First.Contains('.') -and $Second.Contains('.') -and $First -ne '127.0.0.1' -and $Second -ne '127.0.0.1') { return $false }
    return (Get-TriageHostKey $First) -eq (Get-TriageHostKey $Second)
}

function Get-TriageProbeTag {
    param([string]$Id)
    if ($Id -cmatch '-([0-9a-f]{8})$') { return "SCCM SQL Triage $($Matches[1])" }
    return 'SCCM SQL Triage'
}

function New-TriageTopology {
    param($Config)
    [pscustomobject][ordered]@{
        SiteRole = $Config.SiteRole; PeerSite = $Config.PeerSite; Release = $Config.ConfigMgrRelease
        RightsReview = $Config.RightsReview; TraceScope = $Config.TraceScope; DpServer = $Config.DpServer
        LocalSite = Test-TriageLocalHost $Config.SiteServer
        InstallState = $Config.InstallState; NodeState = $Config.NodeState
        ClockTolerance = $Config.ClockTolerance; Clocks = @()
        Build = ''; Domain = ''; DomainJoined = $null; Platform = ''; Driver = ''
        SqlAddresses = @(); SqlPort = ''; SqlAddress = ''; ClientAddress = ''; Authentication = ''
        ListenerAlias = ''; Trace = $null; VmwareRequested = $Config.VmwareEnabled; VmFacts = @(); Performance = @(); Migrations = @()
    }
}

function Get-TriagePlaybooks {
    @(
        [pscustomobject]@{
            Name = 'Site and SQL'
            Site = 'sitecomp smsexec smsdbmon SMSProv sitectrl'
            Client = ''
            Question = 'Can Site Component Manager read the site database?'
            Start = 'Find the last successful site read and first SMS ACCESS retry in sitecomp.log. Match the site clock to SQL ERRORLOG, including rotated files. Record the database, login, client address, reason and state.'
            Isolate = 'From the site server, compare the configured listener and static port with the actual SQL instance. Separate TCP, validated TLS, Windows login, database access and a site view read. Compare the operator and service results.'
            Verify = 'Verify a successful site read after the failure and watch several retry intervals. Check Component Status for new errors. A user connection alone cannot close this incident.'
        }
        [pscustomobject]@{
            Name = 'Site server HA'
            Site = 'sitecomp smsexec smsdbmon SMSProv hman FailOverMgr schedule sender CMUpdate'
            Client = ''
            Question = 'Can the proposed passive site server reach the same site database?'
            Start = 'Refresh Monitoring > Site Server Status and check Sites > Nodes. Track FailoverMgr on the active server, ConfigMgrSetup on the passive server, then SiteComp and FailoverMgr on the passive server. A completed SQL prerequisite describes the Setup user.'
            Isolate = 'Collect on each node. Compare site code, release, SQL target, resolved addresses, certificate path, driver, original login and the shared remote content library. Separate passive site setup from SQL availability group failover.'
            Verify = 'Confirm both nodes show OK in Site Server Status. Verify the passive server reads the expected site database, the active node still processes work, and content distribution succeeds. Do not promote a server as a diagnostic test.'
        }
        [pscustomobject]@{
            Name = 'Distribution point'
            Site = 'distmgr PkgXferMgr'
            Client = ''
            Question = 'Where did content delivery to this distribution point stop?'
            Start = 'Choose the DP and log folder in Settings. Follow one package and version through Distribution Status, distmgr and PkgXferMgr on the site, then smsdpprov, SMSdpmon or PullDP at the DP.'
            Isolate = 'Check the role installation account, IIS, disk space, transfer errors, content validation and DP group membership. Compare a healthy DP for the same package. A client location issue can occur even after distribution succeeds.'
            Verify = 'Confirm a successful distribution for the same content version, a healthy DP status, then a fresh client location and download from the intended DP. Keep the original failed job details.'
        }
        [pscustomobject]@{
            Name = 'Setup and servicing'
            Site = 'CMUpdate hman sitecomp smsexec'
            Client = ''
            Question = 'Did setup fail, or did a later component fail?'
            Start = 'Read ConfigMgrSetup.log, ConfigMgrPrereq.log and ConfigMgrSetupWizard.log from the system drive. Find the operation, first prerequisite failure, exit status, rollback and final completion markers. Check Updates and Servicing Status for an in-console update.'
            Isolate = 'Separate Start Menu cleanup, console detection and skipped icons from database setup errors. Match any SQL name, port, driver or certificate change to the first failed read. Look for successful reads in between.'
            Verify = 'Confirm the expected build in the console and site status, review CMUpdate.log and hman.log, then check component initialization and site database access. Never rerun setup solely for a shortcut warning.'
        }
        [pscustomobject]@{
            Name = 'Site roles and replication'
            Site = 'sitecomp smsexec compmon mpcontrol rcmctrl replmgr sender despooler hman sitestat'
            Client = ''
            Question = 'Is the failure local to a role or spreading between sites?'
            Start = 'Compare Monitoring > System Status > Site Status and Component Status. Identify the first failing role, site code and time. Compare mpcontrol.log availability checks with sitecomp.log and smsexec.log.'
            Isolate = 'For a hierarchy, check Monitoring > Database Replication and rcmctrl.log for the affected link. For file replication, compare sender.log and despooler.log across the same transfer. Distinguish replication from SQL client connectivity.'
            Verify = 'Confirm fresh successful role checks, advancing replication and a falling backlog on the same link. Record the healthy peer and the time of recovery.'
        }
        [pscustomobject]@{
            Name = 'Client health and policy'
            Site = 'mpcontrol'
            Client = 'CcmExec ClientIDManagerStartup LocationServices CcmMessaging PolicyAgent PolicyEvaluator CcmEval'
            Question = 'Is this client registered, assigned and receiving policy?'
            Start = 'On the affected endpoint confirm SMS Agent Host, the client WMI namespace, assigned site and client version. Review ccmsetup.log, CcmEval.log and ClientIDManagerStartup.log before considering a reinstall.'
            Isolate = 'Compare the management point and boundary group with a healthy peer. Match LocationServices.log to CcmMessaging.log for certificate or HTTP errors, then follow the same assignment through PolicyAgent and PolicyEvaluator.'
            Verify = 'Confirm that registration succeeded, the intended management point answered and a newer policy revision was evaluated. Confirm the client reports current activity in the console.'
        }
        [pscustomobject]@{
            Name = 'Applications and content'
            Site = 'distmgr PkgXferMgr'
            Client = 'AppDiscovery AppIntentEval AppEnforce execmgr CAS LocationServices ContentTransferManager DataTransferService'
            Question = 'Did deployment stop at detection, download or execution?'
            Start = 'Identify the deployment type, revision, content ID and user or device context. Follow AppIntentEval and AppDiscovery, then check CAS and LocationServices for the selected distribution point.'
            Isolate = 'Trace the same job through ContentTransferManager and DataTransferService. Check distribution status, distmgr and PkgXferMgr. If content arrived, compare AppEnforce or execmgr exit code with the configured success and reboot codes and installer log.'
            Verify = 'Verify content on the intended distribution point and a successful detection evaluation in the correct context. Compare a healthy client with the same deployment revision.'
        }
        [pscustomobject]@{
            Name = 'Software updates'
            Site = 'WCM WSUSCtrl wsyncmgr ruleengine'
            Client = 'LocationServices ScanAgent WUAHandler UpdatesDeployment UpdatesHandler RebootCoordinator'
            Question = 'Is the update missing at sync, scan, applicability or install?'
            Start = 'Identify the update and deployment deadline. Check WCM, WSUSCtrl and wsyncmgr on the site, then match the assigned software update point in LocationServices to ScanAgent and WUAHandler on the client.'
            Isolate = 'Compare the last successful sync and scan. Follow applicable updates through UpdatesDeployment and UpdatesHandler. Correlate WindowsUpdateClient events, available space, maintenance windows and pending restart indicators.'
            Verify = 'Confirm a fresh scan, correct applicability and installed or compliant state after any approved restart. Check that status reaches the site.'
        }
        [pscustomobject]@{
            Name = 'OS deployment'
            Site = 'SMSPXE distmgr'
            Client = 'smsts CAS LocationServices DataTransferService'
            Question = 'Which task sequence step first failed?'
            Start = 'Preserve smsts.log from the active phase, including WinPE or the staged task sequence folder. Set the task sequence folder in Settings to the directory containing that file. Record step, package, phase and exit code.'
            Isolate = 'Start at the first failed action before the final wrapper error. For boot failures compare SMSPXE with device eligibility. For download failures check network initialization, drivers and distribution point content. For install failures check the step log.'
            Verify = 'Confirm the same step completes on an approved test device, subsequent steps advance and the device checks in. Do not reimage an endpoint just to gather evidence.'
        }
    )
}

function Get-TriageProfiles {
    param([string]$Focus)
    $books = Get-TriagePlaybooks
    if ($Focus -eq 'All areas') { return $books }
    $books | Where-Object { $_.Name -eq $Focus -or ($Focus -eq 'Site and SQL' -and $_.Name -eq 'Setup and servicing') }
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
    param($Context, [string]$Computer, [string]$Name, [switch]$Optional, [string]$Prefix = '')
    $query = @{
        ClassName = 'Win32_Service'; Filter = "Name='$Name'"; Property = @('Name','State','StartName','StartMode')
        OperationTimeoutSec = $Context.Config.Timeout; ErrorAction = 'Stop'
    }
    if (!(Test-TriageLocalHost $Computer)) { $query.ComputerName = $Computer }
    $hint = 'Confirm the host and installed role. Check Service Control Manager events for an exit or startup error before changing the service.'
    try {
        $service = Get-CimInstance @query
        if (!$service) {
            Add-TriageCheck $Context "Service.$Prefix$Name" $Name Unknown "Service absent on $Computer." $hint Service
            return
        }
        $status = 'Passed'
        if ($service.State -ne 'Running') {
            $status = 'Warning'
            if ($Optional) { $status = 'Info'; $hint = 'A demand-start service may be idle. Check its events at the failure time.' }
        }
        Add-TriageCheck $Context "Service.$Prefix$Name" $Name $status "$Computer / $($service.State) / $($service.StartMode) / $($service.StartName)" $hint Service
        return $service
    } catch {
        Add-TriageCheck $Context "Service.$Prefix$Name" $Name Unknown "$Computer / $($_.Exception.Message)" 'Service inventory was unavailable. Check locally or verify existing CIM read access.' Coverage
    }
}

function Test-TriageName {
    param($Context, [string]$Computer, [string]$Role)
    try {
        $task = [Net.Dns]::GetHostAddressesAsync($Computer)
        if (!$task.Wait($Context.Config.Timeout * 1000)) { throw 'Name resolution timed out.' }
        $addresses = @($task.GetAwaiter().GetResult() | ForEach-Object { $_.IPAddressToString })
        if (!$addresses.Count) { throw 'No address was returned.' }
        if ($Role -eq 'SQL') { $Context.Run.Topology.SqlAddresses = $addresses }
        Add-TriageCheck $Context "Dns.$Role" "$Role name" Passed "$Computer → $($addresses -join ', ')" 'Compare the resolved addresses with the expected host or listener.' DNS
    } catch {
        Add-TriageCheck $Context "Dns.$Role" "$Role name" Failed "$Computer / $($_.Exception.GetBaseException().Message)" 'Verify the configured FQDN and DNS answer from the same computer as the affected component.' DNS
    }
}

function Test-TriageTransport {
    param($Context)
    $cfg = $Context.Config
    if ($Context.SiteScope) { Test-TriageName $Context $cfg.SiteServer 'Site' }
    if (!$Context.SqlScope) { return }
    if (!$cfg.SqlHost) {
        Add-TriageCheck $Context Target 'SQL target' Skipped 'No site SQL endpoint was detected. No SQL connection attempted.' 'Run on the site server or set the verified SQL listener, instance, static TCP port and database in Settings.' Target
        return
    }
    Test-TriageName $Context $cfg.SqlHost 'SQL'
    if (!$cfg.Port) {
        Add-TriageCheck $Context Tcp 'SQL TCP port' Skipped 'Named instance only. SqlClient will resolve the instance when login testing is enabled.' 'Set the configured static port to isolate listener reachability from instance discovery.' Transport
        return
    }
    $tcp = [Net.Sockets.TcpClient]::new()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        $attempt = $tcp.ConnectAsync([string]$cfg.SqlHost,[int]$cfg.Port)
        if (!$attempt.Wait($cfg.Timeout * 1000)) { throw 'TCP connect timed out.' }
        $null = $attempt.GetAwaiter().GetResult()
        Add-TriageCheck $Context Tcp 'SQL TCP port' Passed "$($tcp.Client.RemoteEndPoint) accepted TCP in $($clock.ElapsedMilliseconds) ms." 'A socket does not validate SQL, certificate trust, login or database access.' Transport
    } catch {
        Add-TriageCheck $Context Tcp 'SQL TCP port' Failed "$($Context.Run.Target) / $($_.Exception.GetBaseException().Message)" 'Confirm the actual static port in SQL ERRORLOG, listener ownership, service state and allowed network path from the site server.' Transport
    } finally { $tcp.Dispose() }
}

function New-TriageConnection {
    param($Config, [string]$Catalog, [string]$ProbeTag = 'SCCM SQL Triage')
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $builder['Data Source'] = Get-TriageTarget $Config
    $builder['Initial Catalog'] = $Catalog
    $builder['Integrated Security'] = $true
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $false
    $builder['Connect Timeout'] = [int]$Config.Timeout
    $builder['ConnectRetryCount'] = 0
    $builder['Pooling'] = $false
    $builder['MultiSubnetFailover'] = [bool]$Config.MultiSubnet
    $builder['Application Name'] = $ProbeTag
    [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
}

function Get-TriageSqlError {
    param([Exception]$Exception)
    $errorItem = $Exception
    while ($errorItem.InnerException -and $errorItem -isnot [System.Data.SqlClient.SqlException]) { $errorItem = $errorItem.InnerException }
    $message = [string]$errorItem.Message
    $numbers = @()
    if ($errorItem -is [System.Data.SqlClient.SqlException]) {
        $numbers = @($errorItem.Errors | ForEach-Object { $_.Number })
        $message = "SQL $($numbers -join ', ') / $message"
    }
    $category = 'SQL client'
    $next = 'Compare the full client error, SQL ERRORLOG and Application and System events at the same time.'
    switch -Regex ($message) {
        '4060|4064|database.+(?:offline|not accessible|restoring|suspect)|cannot open database|(?:SQL |, )(?:924|926|927|942|945|976|978)\b' {
            $category = 'Database access'
            $next = 'Verify the catalog, ONLINE state, user access, default database and writable primary. Check the explicit database failure reason in SQL ERRORLOG.'
            break
        }
        'IM002|IM003|data source name not found|specified driver could not be loaded' {
            $category = 'SQL driver'
            $next = 'Verify ODBC Driver 18, the application architecture and the ConfigMgr release. No login is expected if the client driver cannot load.'
            break
        }
        'SSPI|Kerberos|untrusted domain|18452' {
            $category = 'Windows authentication'
            $next = 'Correlate Kerberos, domain controller reachability, clocks and the SQL service identity for this listener with the Windows team.'
            break
        }
        'certificate|SSL Provider|TLS|handshake' {
            $category = 'TLS or handshake'
            $next = 'Check the SQL certificate SAN against the connection name, validity, issuing chain on this endpoint, driver and Schannel events. Keep validation enabled.'
            break
        }
        'target principal name is incorrect' {
            $category = 'Name mismatch'
            $next = 'Check the SQL certificate name and Kerberos service principal against the listener. Look for the provider in the original error.'
            break
        }
        '18456|18470|login failed' {
            $category = 'Login rejected'
            $next = 'Find the SQL ERRORLOG entry for this original login and client address. Capture the server-side 18456 state and reason before considering access changes.'
            break
        }
        '11001|host is unknown|no such host' {
            $category = 'Name resolution'
            $next = 'Check the configured listener spelling, DNS suffix and returned address from the site server.'
            break
        }
        'timeout|timed out|network-related|instance-specific|10060|10061|error locating|SQL -2\b' {
            $category = 'Transport or timeout'
            $next = 'Compare the configured instance and static port to the listener. Check name resolution, TCP outcome, server load and pre-login timing.'
            break
        }
        'permission|denied|SQL 229\b|SQL 208\b' {
            $category = 'View access'
            $next = 'Compare the database and the effective read permission for this specific view. A restricted view does not imply a failed login.'
            break
        }
    }
    [pscustomobject]@{ Category = $category; Next = $next; Detail = Protect-TriageText $message }
}

function Get-TriageSqlRow {
    param($Connection, [string]$Sql, [int]$Timeout, [hashtable]$Values = @{})
    $cmd = $Connection.CreateCommand()
    $reader = $null
    try {
        $cmd.CommandTimeout = $Timeout
        $cmd.CommandText = $Sql
        foreach ($key in $Values.Keys) {
            $p = $cmd.Parameters.Add($key,[Data.SqlDbType]::NVarChar,128)
            $p.Value = [string]$Values[$key]
        }
        $reader = $cmd.ExecuteReader([Data.CommandBehavior]::SingleRow)
        if (!$reader.Read()) { return }
        $valuesRead = [ordered]@{}
        for ($i = 0; $i -lt $reader.FieldCount; $i++) {
            $value = $null
            if (!$reader.IsDBNull($i)) { $value = $reader.GetValue($i) }
            $valuesRead[$reader.GetName($i)] = $value
        }
        [pscustomobject]$valuesRead
    } finally {
        if ($reader) { $reader.Dispose() }
        $cmd.Dispose()
    }
}

function Get-TriageSqlSession {
    param($Connection, [int]$Timeout)
    $sql = @'
SELECT ORIGINAL_LOGIN() AS LoginName, SUSER_SNAME() AS EffectiveLogin, DB_NAME() AS Catalog,
       CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS InstanceName,
       CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode,
       CONVERT(nvarchar(128), SERVERPROPERTY('InstanceName')) AS NamedInstance,
       CONVERT(nvarchar(40), CONNECTIONPROPERTY('auth_scheme')) AS Authentication,
       CONVERT(nvarchar(40), CONNECTIONPROPERTY('net_transport')) AS Transport,
       CONVERT(int, CONNECTIONPROPERTY('local_tcp_port')) AS LocalPort,
       CONVERT(nvarchar(64), CONNECTIONPROPERTY('client_net_address')) AS ClientAddress,
       CONVERT(nvarchar(64), CONNECTIONPROPERTY('local_net_address')) AS LocalAddress,
       IS_SRVROLEMEMBER(N'sysadmin') AS CurrentIsAdmin,
       DATEPART(TZOFFSET, SYSDATETIMEOFFSET()) AS UtcOffsetMinutes, SYSUTCDATETIME() AS ClockUtc;
'@
    Get-TriageSqlRow $Connection $sql $Timeout
}

function Get-TriageDatabaseState {
    param($Context, $Connection)
    $cfg = $Context.Config
    if (!$cfg.Database) { return }
    $sql = @'
SELECT state_desc AS DbState, user_access_desc AS AccessMode, is_read_only AS ReadOnlyFlag,
       HAS_DBACCESS(@db) AS CanAccess,
       CONVERT(nvarchar(60), DATABASEPROPERTYEX(@db, 'Updateability')) AS UpdateMode
FROM sys.databases WHERE name = @db;
'@
    try {
        $row = Get-TriageSqlRow $Connection $sql $cfg.Timeout @{ '@db' = $cfg.Database }
        if (!$row) { throw 'Database name was not visible in sys.databases. It may be absent or hidden by permissions.' }
        $status = 'Passed'
        if ($row.DbState -ne 'ONLINE' -or $row.ReadOnlyFlag -or $row.UpdateMode -eq 'READ_ONLY' -or $row.AccessMode -ne 'MULTI_USER') { $status = 'Warning' }
        if ($null -eq $row.CanAccess -or !$row.UpdateMode) { $status = 'Unknown' }
        if ($row.DbState -ne 'ONLINE' -or ($null -ne $row.CanAccess -and [int]$row.CanAccess -eq 0)) { $status = 'Failed' }
        Add-TriageCheck $Context DbState 'Database state' $status "$($cfg.Database) / $($row.DbState) / $($row.AccessMode) / $($row.UpdateMode) / HAS_DBACCESS=$($row.CanAccess)" 'Check access for this login and confirm the correct writable replica with the DBA.' 'Database access'
    } catch {
        Add-TriageCheck $Context DbState 'Database state' Unknown $_.Exception.Message 'Check catalog spelling, metadata visibility and the intended SQL replica.' Coverage
    }
}

function Test-TriageSiteView {
    param($Context, $Connection)
    $cfg = $Context.Config
    $sql = @'
SELECT TOP (1) SiteCode
FROM dbo.v_Site
WHERE @site = N'' OR SiteCode = @site
ORDER BY SiteCode;
'@
    try {
        $row = Get-TriageSqlRow $Connection $sql $cfg.Timeout @{ '@site' = $cfg.SiteCode }
        if (!$row) {
            Add-TriageCheck $Context SiteView 'Site view read' Warning 'dbo.v_Site returned no matching site.' 'Check the intended site code and catalog. Compare with the console.' 'View access'
        } else {
            Add-TriageCheck $Context SiteView 'Site view read' Passed "dbo.v_Site returned site $($row.SiteCode)." 'This read verifies view visibility for this login. Check sitecomp.log for the actual component operation.' 'View access'
        }
    } catch {
        $failure = Get-TriageSqlError $_.Exception
        Add-TriageCheck $Context SiteView 'Site view read' Failed $failure.Detail $failure.Next $failure.Category
    }
}

function Test-TriageCatalog {
    param($Context, [ValidateSet('Master','Database')][string]$Kind)
    $cfg = $Context.Config
    $run = $Context.Run
    $catalog = 'master'
    $title = 'SQL login to master'
    if ($Kind -eq 'Database') { $catalog = $cfg.Database; $title = 'Site database login' }
    if (!$catalog) {
        Add-TriageCheck $Context $Kind $title Skipped 'No site database configured.' 'Confirm the database name in site configuration, then set it in Settings.' Target
        return
    }
    $connection = $null
    try {
        try {
            $connection = New-TriageConnection $cfg $catalog $run.ProbeTag
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $connection.Open()
            $elapsed = $timer.ElapsedMilliseconds
        } catch {
            $failure = Get-TriageSqlError $_.Exception
            Add-TriageCheck $Context $Kind $title Failed "$catalog / $($failure.Detail)" $failure.Next $failure.Category
            return
        }
        try {
            $timeStart = [datetime]::UtcNow
            $timeWatch = [Diagnostics.Stopwatch]::StartNew()
            $session = Get-TriageSqlSession $connection $cfg.Timeout
            $timeWatch.Stop()
            if ($Context.Mode -eq 'Live') {
                Add-TriageSqlTiming $Context $Kind $timeStart $elapsed $timeWatch.Elapsed.TotalMilliseconds
            }
            if (!$session -or $session.Catalog -ne $catalog) { throw 'The requested database could not be verified.' }
            $identity = $session.LoginName
            $details = "$identity / $($session.Authentication) / $($session.InstanceName) / $catalog / $($session.Transport) $($session.LocalPort) / $elapsed ms"
            if ($identity -ne $session.EffectiveLogin) { $details += " / effective login $($session.EffectiveLogin)" }
            Add-TriageCheck $Context $Kind $title Passed $details 'Compare the observed login, instance and database with the intended SCCM connection.' SQL
            if ($Kind -eq 'Master') { $run.MasterLogin = [string]$identity }
            if ($Kind -eq 'Database') {
                $run.SqlLogin = [string]$identity
                if ($run.ServiceMatch) {
                    $roleStatus = 'Unknown'
                    if ($null -ne $session.CurrentIsAdmin) {
                        $roleStatus = if ([int]$session.CurrentIsAdmin -eq 1) { 'Passed' } else { 'Warning' }
                    }
                    Add-TriageCheck $Context ServerRole 'Current site service role' $roleStatus "SQL reports sysadmin=$($session.CurrentIsAdmin) for this service-context session." 'This applies only to the current SQL login and responding instance. Confirm the HA requirements with the DBA. No permissions were changed.' Identity
                }
            }
            if (!$run.RespondingInstance) {
                $run.RespondingInstance = [string]$session.InstanceName
                $run.PhysicalNode = [string]$session.PhysicalNode
                $run.Topology.SqlAddress = [string]$session.LocalAddress
                $run.Topology.SqlPort = [string]$session.LocalPort
                $run.Topology.ClientAddress = [string]$session.ClientAddress
                $run.Topology.Authentication = [string]$session.Authentication
                Add-TriageCheck $Context SqlRoute 'Route seen by SQL' Info "$($session.ClientAddress) → $($session.LocalAddress) port $($session.LocalPort) / $($session.InstanceName) / $($session.Authentication)" 'Compare the destination with the traced instance and the client address with the source server. An alias or listener can route differently.' SQL
                $clock = [datetime]::SpecifyKind($session.ClockUtc,'Utc')
                $offset = $Context.SqlZone.GetUtcOffset($clock).TotalMinutes
                $status = if ($offset -ne $session.UtcOffsetMinutes) { 'Warning' } else { 'Info' }
                Add-TriageCheck $Context SqlClock 'SQL time zone and node' $status "Node $($session.PhysicalNode) / SQL zone offset $($session.UtcOffsetMinutes) min / configured $offset min." 'Verify the ERRORLOG time zone separately from clock skew. A listener may use a different physical host for Windows events.' Clock
                if ($cfg.CheckClocks -and $Context.Mode -eq 'Live') {
                    Add-TriageClockSample $Context (New-TriageClockSample 'SQL instance' $session.InstanceName $clock $timeStart $timeWatch.Elapsed.TotalSeconds 0 $cfg.ClockTolerance)
                }
                if ($cfg.SqlInstance -and $cfg.SqlInstance -ne $session.NamedInstance) {
                    Add-TriageCheck $Context Instance 'Instance mismatch' Warning "Expected $($cfg.SqlInstance), reached $($session.InstanceName)." 'Explicit port determines the target. Verify the listener and named instance before interpreting results.' Target
                }
            }
            if ($run.ServiceMatch -and $run.ExpectedNetwork -and $Kind -eq 'Database' -and
                !(Test-TriageLocalHost $cfg.SqlHost) -and $identity -ne $run.ExpectedNetwork -and
                $identity.Split('\')[-1] -ne $run.ExpectedNetwork) {
                Add-TriageCheck $Context RemoteIdentity 'SQL identity differs' Warning "SQL observed $identity. Expected $($run.ExpectedNetwork)." 'Confirm the domain, site service configuration and connection route. Do not assume service equivalence.' Identity
            }
        } catch {
            Add-TriageCheck $Context $Kind $title Warning "$catalog opened, but session metadata failed: $($_.Exception.Message)" 'Confirm the original login and catalog with the DBA.' Coverage
        }
        if ($Kind -eq 'Master') { Get-TriageDatabaseState $Context $connection }
        else { Test-TriageSiteView $Context $connection }
        if ($cfg.ReadSqlLog -and $Context.Mode -eq 'Live' -and !$Context.LogQueried) {
            $Context.LogQueried = $true
            Read-TriageSqlLog $Context $connection
        }
    } finally { if ($connection) { $connection.Dispose() } }
}

function Invoke-TriageSql {
    param($Context)
    $cfg = $Context.Config
    if (!$Context.SqlScope) { return }
    if (!$cfg.SqlHost -or !$cfg.TestLogin) {
        Add-TriageCheck $Context Database 'Site database login' Skipped 'No SQL endpoint or Windows login test disabled.' 'Review the target and login test in Settings.' Target
    } else {
        Write-TriageLog $Context Verbose "Testing $($Context.Run.Target) with integrated authentication. Certificate validation enabled."
        Add-TriageCheck $Context ProbeTag 'SQL capture marker' Info "Application $($Context.Run.ProbeTag) / source $($Context.Run.Computer) / starting $(Get-TriageTime)" 'Start the approved login capture before running checks. Find this application tag on the receiving instance. It identifies the tool, not a native ConfigMgr retry.' Trace
        # Test independently. Access to master and the site database can differ.
        Test-TriageCatalog $Context Master
        Test-TriageCatalog $Context Database
        if ($cfg.TestOdbc) { Test-TriageOdbc $Context }
    }
    if ($Context.Mode -eq 'Live' -and !$Context.LogQueried) {
        Add-TriageCheck $Context SqlLog 'SQL ERRORLOG via SQL' Skipped 'No available SQL connection or SQL log read disabled.' 'Use a local copy of ERRORLOG and its archives if the connection cannot open.' Coverage
    }
}

function New-TriageOdbcConnection {
    param($Config,[string]$Tag)
    $builder = [System.Data.Odbc.OdbcConnectionStringBuilder]::new()
    $builder.Driver = 'ODBC Driver 18 for SQL Server'
    $builder['Server'] = Get-TriageTarget $Config
    $builder['Database'] = $Config.Database
    $builder['Trusted_Connection'] = 'Yes'
    $builder['Encrypt'] = 'Yes'
    $builder['TrustServerCertificate'] = 'No'
    $builder['APP'] = "$Tag ODBC"
    $builder['ConnectRetryCount'] = '0'
    if ($Config.MultiSubnet) { $builder['MultiSubnetFailover'] = 'Yes' }
    $db = [System.Data.Odbc.OdbcConnection]::new($builder.ConnectionString)
    $db.ConnectionTimeout = $Config.Timeout
    return $db
}

function Test-TriageOdbc {
    param($Context)
    $cfg = $Context.Config
    if (!$cfg.TestLogin -or !$cfg.TestOdbc -or !$cfg.SqlHost -or !$cfg.Database) {
        Add-TriageCheck $Context OdbcProbe 'ODBC 18 comparison' Skipped 'A site SQL target, database and enabled login test are required.' 'Verify the SQL target in Settings.' Target
        return
    }
    $db = $command = $reader = $null
    try {
        $db = New-TriageOdbcConnection $cfg $Context.Run.ProbeTag
        $db.Open()
        $command = $db.CreateCommand()
        $command.CommandTimeout = $cfg.Timeout
        $command.CommandText = "SELECT ORIGINAL_LOGIN(), DB_NAME(), CONVERT(nvarchar(128),SERVERPROPERTY('ServerName'))"
        $reader = $command.ExecuteReader()
        if (!$reader.Read() -or $reader.GetString(1) -ne $cfg.Database) { throw 'Site catalog could not be confirmed with ODBC.' }
        $status = 'Passed'
        if (($Context.Run.RespondingInstance -and $Context.Run.RespondingInstance -ne $reader.GetString(2)) -or
            ($Context.Run.SqlLogin -and $Context.Run.SqlLogin -ne $reader.GetString(0))) { $status = 'Warning' }
        Add-TriageCheck $Context OdbcProbe 'ODBC 18 comparison' $status "$($reader.GetString(0)) / $($reader.GetString(1)) / $($reader.GetString(2))" 'Compare with the .NET probe. This does not reproduce the application process, its complete configuration or its transaction.' SQL
    } catch {
        $failure = Get-TriageSqlError $_.Exception
        Add-TriageCheck $Context OdbcProbe 'ODBC 18 comparison' Failed $failure.Detail $failure.Next $failure.Category
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($command) { $command.Dispose() }
        if ($db) { $db.Dispose() }
    }
}

function Get-TriageAdvice {
    param([string]$Signal)
    switch -Regex ($Signal) {
        '^HA transition' { return 'Refresh Site Server Status and review FailoverMgr on both servers. On the passive server follow setup into SiteComp and FailoverMgr. Attach the first native error and exact step.' }
        '^DP validation' { return 'Match the package, revision and hash at the source and distribution point. Check SMSdpmon and smsdpprov before planning any redistribution.' }
        '^DP transfer|DP web service' { return 'Compare distmgr and PkgXferMgr with the selected distribution point logs, free space, IIS events and HTTP status. Identify the first failed transfer and its job ID.' }
        '^VM ' { return 'Ask the virtualization owner to verify the event time, affected VM, historical ESXi placement and any guest impact. Compare Windows and SQL events before linking it to the incident.' }
        'SQL driver' { return 'Verify the installed product version against the site release and the bitness of the consuming component. Try the optional validated ODBC comparison from the same node.' }
        'Probe rejected' { return 'The tool login failed. Confirm the probe marker, receiving instance, time and SQL ERRORLOG state separately from native site activity.' }
        'Login rejected|Windows authentication' { return 'Match the exact account and client with the SQL ERRORLOG reason and state. Check clock alignment, domain reachability and the service principal for the listener with the DBA and AD team. Avoid speculative permission changes.' }
        'TLS or handshake' { return 'Compare the SQL certificate name, expiry and trust chain on the affected computer with the requested listener. Check Schannel on both hosts and the driver version. Keep TLS validation enabled.' }
        'Name mismatch' { return 'Identify whether the provider reports TLS or Kerberos. Verify the listener against the certificate names and registered SQL service principal.' }
        'Transport|Name resolution|SQL client' { return 'Validate the configured FQDN and static port against the actual listener. Compare DNS, TCP and SQL results from the same computer. Review service transitions and network changes at the failure time.' }
        'Database access|SQL transition|View access' { return 'Check the catalog name, state, user access, writable primary and the login effective at the time. Compare SQL startup or failover times to the first failed request.' }
        'Setup' { return 'Find the first actionable failure or rollback before the setup summary. Separate old shortcut cleanup from database configuration. Confirm the final exit status and installed site version.' }
        'Client WMI|Client or MP' { return 'Confirm the assigned site, management point, SMS Agent Host and root\ccm. Compare registration and policy evidence with one healthy client in the same boundary group.' }
        'Content delivery|Detection|Application' { return 'Trace one deployment type and content ID from detection to distribution point selection, transfer, execution and post-install detection. Match the installer exit code with its own log.' }
        'Update' { return 'Identify the failing phase. Compare site sync, software update point selection, scan, applicability, enforcement, maintenance window and reboot evidence for one update.' }
        'Replication' { return 'Compare the same link and backlog at both sites. Check database replication status and rcmctrl.log separately from file transfer status.' }
        'Task sequence' { return 'Find the first failed step in smsts.log and preserve the preceding command result, phase and content ID. Redact sensitive arguments before sharing.' }
        'Disk space' { return 'Compare free space on the affected source and destination volumes with package size, cache and staging requirements.' }
        'Access denied' { return 'Identify the caller, resource and operation. Compare effective access with a known-good peer before proposing any permissions change.' }
        'Service' { return 'Check Service Control Manager events and the component log for the first exit code and any immediately preceding dependency failure.' }
        default { return 'Look up the first specific error in the original source. Compare the same operation and time with a working peer.' }
    }
}

function Get-TriageCorrelation {
    param($Run, [object[]]$Retries)
    if (!$Retries.Count -or !$Retries[0].Utc) { return }
    $times = @($Retries | ForEach-Object { [datetimeoffset]::Parse($_.Utc).UtcDateTime })
    $pointer = 0
    $peer = [string]$Run.Topology.PeerSite
    $peerOnly = $peer -and !(Test-TriageSameHost $peer $Run.SqlNode)
    $near = 0
    $nameHits = 0
    $example = ''
    $native = ''
    $nameDetail = ''
    # Both lists are sorted in UTC. Do not associate the nearest login by time alone.
    foreach ($row in $Run.Records) {
        if (!$row.Utc -or $row.Signal -notin 'Login rejected','Windows authentication','Database access','TLS or handshake','SQL transition','Transport or timeout','Name resolution','SQL driver','HA transition','VM storage','VM network','VM power','VM availability','VM migration','VM snapshot','VM heartbeat','VM guest','Login observed') { continue }
        if ($row.Source -match '^VMware/Peer|^Peer-' -or ($row.Source -match 'VmEvents\.csv|SqlLogins\.csv' -and $row.Detail -match '^Peer VM|selected host False / peer True')) { continue }
        if ($row.Source -notmatch 'VmEvents\.csv|VMware/|SqlLogins\.csv|FailoverMgr\.|ERRORLOG|/(?:Application|System)|\.evtx$|sitecomp\.|smsexec\.' ) { continue }
        if ($row.Source -match '^Export/(?:Peer|DP)-' -or
            ($peerOnly -and $row.Source -match '^([^/]+)/(?:Application|System)$' -and (Test-TriageSameHost $Matches[1] $peer))) { continue }
        $when = [datetimeoffset]::Parse($row.Utc).UtcDateTime
        while ($pointer -lt $times.Count -and $times[$pointer] -lt $when.AddSeconds(-120)) { $pointer++ }
        if ($pointer -ge $times.Count -or $times[$pointer] -gt $when.AddSeconds(120)) { continue }
        $near++
        if (!$example) { $example = "$($row.Time) / $($row.Source) / $($row.Signal)" }
        if (!$native -and $row.Source -match 'ERRORLOG' -and $row.Signal -eq 'Login rejected' -and $row.Detail -match '\bState\s*:\s*\d+') {
            $native = "$($row.Time) / $($row.Source) / $(Protect-TriageText $row.Detail 220)"
        }
        if ($Run.ExpectedNetwork -and $row.Signal -eq 'Login rejected' -and
            $row.Detail -match ("(?i)(?:['""\\])" + [regex]::Escape($Run.ExpectedNetwork) + "['""]")) {
            $nameHits++
            if (!$nameDetail) {
                $example = "$($row.Time) / $($row.Source) / $($row.Signal)"
                $nameDetail = "$($row.Time) / $($row.Source) / $(Protect-TriageText $row.Detail 300)"
            }
        }
    }
    [pscustomobject]@{ Near = $near; MatchingName = $nameHits; Example = $example; Native = $native; NamedLogin = $nameDetail }
}

function New-TriageAction {
    param([string]$Owner, [string]$Title, [string]$Detail)
    [pscustomobject]@{ Owner = $Owner; Title = $Title; Detail = $Detail }
}

function New-TriageWhy {
    param([string]$State, [string]$Question, [string]$Answer)
    [pscustomobject]@{ State = $State; Question = $Question; Answer = $Answer }
}

function Add-TriageRoleAdvice {
    param($Run,$Checks,$Actions,$Observations,[object[]]$Retries)
    $top = $Run.Topology
    $ha = $Run.Focus -eq 'Site server HA' -or ($Run.Focus -eq 'All areas' -and
        ($top.SiteRole -in 'Active site server','Passive site server','Passive candidate' -or $top.PeerSite))
    if ($top.RightsReview -eq 'Verified by DBA') {
        $Observations.Add('The DBA reports adequate SQL rights. Preserve this result and confirm the same principal and instance were reviewed. No grant is recommended from this evidence.')
    }
    if ($top.TraceScope -in 'Login filter returned no rows','Login-filtered capture') {
        $Observations.Add('A login-name filter limits this capture. A different caller, a reused connection, the wrong instance, capture timing or a failure before login can leave it empty.')
    }
    if ($top.Trace -or $top.TraceScope -in 'Login filter returned no rows','Login-filtered capture' -or ($ha -and $Retries.Count)) {
        $Actions.Insert(0,(New-TriageAction 'DBA' 'Validate the SQL capture with a control' 'On the instance behind the configured name and port, use a short approved login capture with success and failure events and no login-name filter. Start before a fresh probe. Match the tool marker, source and time. Then isolate the native SCCM retry. Check active sessions for connection reuse.'))
        $Actions.Insert(1,(New-TriageAction 'SCCM + DBA' 'Locate the first failing layer' 'If the control is missing, verify capture coverage, listener routing, DNS, aliases and port. If only native attempts are missing, verify the emitting host, service, loaded driver, TLS and SSPI. For a rejection, recover SQL ERRORLOG state and client. For a successful login, check site catalog and read results.'))
        if ($top.Trace.Selected -gt 0) {
            $Observations.Add('The selected diagnostic marker was seen. It identifies this probe only. Confirm host and instance before correlating other traffic.')
        }
    }
    if ($ha) {
        $Observations.Add('The SQL prerequisite concerns the Setup user. The site service can use another identity, driver, route or catalog. A passive server must be able to read the shared site database.')
        if ($top.InstallState -in 'Installation completed / Post Installation not started','Post Installation in progress','Post Installation failed') {
            $Observations.Add("Reported installation phase $($top.InstallState). Refreshed nodes $($top.NodeState). Verify progress at the post-installation handoff. Promotion is a separate manual operation.")
        }
        $Actions.Insert(0,(New-TriageAction 'SCCM admin' 'Verify passive post-installation' 'Refresh Monitoring → Site Server Status. Verify both servers show OK and confirm roles on Sites → Nodes. On the passive server follow ConfigMgrSetup.log into SiteComp.log and FailoverMgr.log from installation completion through the retry. Compare FailoverMgr.log on the active server. Confirm which host produced each error. Do not promote as a test.'))
        $Actions.Add((New-TriageAction 'Site owner' 'Compare both nodes' 'Run Site server HA locally on each server. Compare HA nodes for release, ODBC product, domain, listener, resolved addresses, SQL destination and site database. Check the remote library and service connection point placement. Confirm setup source matches the active build.'))
    }
    if ($Checks['OdbcProbe'].Status -eq 'Failed' -and $Checks['Database'].Status -eq 'Passed') {
        $Actions.Insert(0,(New-TriageAction 'Site owner' 'Investigate the driver difference' 'The .NET database check passed but the ODBC comparison failed. Match the driver, provider error, effective target and certificate name before changing SQL permissions.'))
    }
    if ($Checks['TimeSpread'].Status -in 'Warning','Unknown') {
        $Actions.Insert(0,(New-TriageAction 'Windows admin' 'Verify clock alignment' 'Review Clocks for offsets and uncertainty. Compare Windows Time Service events at the incident and the time zones used to read each source before ordering retries. Do not adjust clocks from a single measurement.'))
    }
    if ($Run.Records.Signal -match '^VM ') {
        $Observations.Add('VMware events are time-correlated leads. Confirm which guest or host was affected, including migrations, before assigning cause.')
        $Actions.Add((New-TriageAction 'VMware admin' 'Correlate VM and guest history' (Get-TriageAdvice 'VM availability')))
    }
    if ($Run.Focus -eq 'Distribution point') {
        $Observations.Add('The DP profile uses Windows and content evidence. Use the timeline filter for selected content and verify the exact revision, DP and job ID.')
    }
}

function Get-TriageAnalysis {
    param($Run)
    $profiles = @(Get-TriageProfiles $Run.Focus)
    $primary = $profiles[0]
    $checks = @{}
    foreach ($check in $Run.Checks) { $checks[$check.Id] = $check }
    $failures = @($Run.Checks | Where-Object { $_.Status -eq 'Failed' })
    $warnings = @($Run.Checks | Where-Object { $_.Status -eq 'Warning' -and $_.Category -notin 'Coverage','SMS ACCESS' })
    $gaps = @($Run.Checks | Where-Object { $_.Status -in 'Skipped','Unknown' -or ($_.Status -eq 'Warning' -and $_.Category -eq 'Coverage') })
    $retries = @($Run.Records | Where-Object { $_.Source -match 'sitecomp\.' -and $_.Signal -in 'SMS ACCESS','Site connection','Site read retry' })
    $setup = @($Run.Records | Where-Object { $_.Signal -eq 'Setup housekeeping' })
    $marker = @($Run.Records | Where-Object { $_.Signal -eq 'Setup marker' })
    $errors = @($Run.Records | Where-Object { $_.Signal -notin 'Setup housekeeping','Setup marker','Setup progress','SQL success clue','HA activity','DP success clue','Content match','Probe observed','Login observed','VM migration','VM snapshot','SMS ACCESS','Site connection','Site read retry','Unknown SQL' })
    $direct = @($retries | Where-Object { $_.Signal -in 'SMS ACCESS','Site connection' })
    $sqlGuide = (Get-TriagePlaybooks)[0]
    if ($retries.Count -and $Run.Focus -ne 'Site server HA') { $primary = $sqlGuide }
    elseif ($Run.Focus -eq 'All areas' -and $errors.Count) {
        $areaName = switch -Regex ($errors[0].Signal) {
            '^HA ' { 'Site server HA'; break }
            '^DP ' { 'Distribution point'; break }
            'Client|WMI' { 'Client health and policy'; break }
            'Application|Detection|Content' { 'Applications and content'; break }
            'Update' { 'Software updates'; break }
            'Setup' { 'Setup and servicing'; break }
            'Task sequence' { 'OS deployment'; break }
            'Replication' { 'Site roles and replication'; break }
            default { 'Site and SQL' }
        }
        $primary = ($profiles | Where-Object Name -eq $areaName)[0]
    }
    $correlation = Get-TriageCorrelation $Run $retries
    $actions = [Collections.Generic.List[object]]::new()
    $whys = [Collections.Generic.List[object]]::new()
    $observations = [Collections.Generic.List[string]]::new()
    $title = 'No decisive failure in this sample'
    $summary = 'Check coverage, timestamps and role selection. A quiet sample cannot establish service recovery.'
    $state = 'Open'
    $scope = 'No direct service-account database test in this result.'
    $db = $checks['Database']
    $endpoint = $checks['Endpoint.Database']
    if ($Run.ServiceMatch) { $endpoint = $db; $db = $null }
    if ($endpoint) { $scope = "Endpoint database test: $($endpoint.Status). $($endpoint.Detail)" }
    if ($db) { $scope += " User database test: $($db.Status)." }
    if ($Run.Mode -eq 'Example') { $scope = 'Training example only. No live probes or real incident data.' }
    elseif ($Run.Mode -eq 'Screenshots') { $scope = 'Screenshot evidence only. No live probes. Clock alignment and time zones have not been independently verified.' }
    elseif ($Run.Mode -eq 'Capture') { $scope = 'SQL Extended Events review. Host and application values come from the client. Match the receiving instance, time and login before assigning cause.' }
    elseif ($Run.Mode -eq 'Files') { $scope = 'Files only. All times depend on source timestamps and selected time zones. No live probes.' }
    elseif (!$checks.ContainsKey('Database') -and !$Run.ServiceMatch -and !$checks.ContainsKey('Identity')) { $scope = 'Local endpoint checks and selected logs. SQL is outside this investigation profile.' }

    if ($retries.Count) {
        $first = $retries[0].Time
        $last = $retries[-1].Time
        $title = 'Site Component Manager could not connect to SQL'
        if (!$direct.Count) { $title = 'Site Component Manager could not read site information' }
        $summary = "Site connection or read failures appear from $first to $last. The incident may extend beyond this sample."
        if ($Run.Case.Summary) { $summary = $Run.Case.Summary }
        $observations.Add("Site evidence: $($retries.Count) retained messages across connection, SMS ACCESS and site-read steps. Several messages can describe one attempt.")
        if ($correlation -and $correlation.Near) {
            $clueLabel = if ($correlation.Near -eq 1) { 'clue' } else { 'clues' }
            $observations.Add("$($correlation.Near) retained $clueLabel within two minutes of a retry. $($correlation.MatchingName) login messages contain the expected account name. Example: $($correlation.Example). Verify domain, client and reason. Timing alone cannot identify the caller.")
            if ($correlation.Native) { $observations.Add("Nearby server state · $($correlation.Native) Verify its adjacent reason and client in the original file. Concurrent connections can produce unrelated states.") }
            if ($correlation.NamedLogin) { $observations.Add("Expected name in a login message · $($correlation.NamedLogin) Verify the full domain and source address.") }
        } elseif (!$Run.Case) {
            $observations.Add('No corroborating SQL or Windows clue was retained within two minutes. Check clock offsets, permissions, rollover and sampling limits.')
        }
        $actions.Add((New-TriageAction 'DBA' 'Recover the native SQL reason' 'Align both clocks. Preserve current and rotated SQL ERRORLOG, plus Application and System events on both hosts. Match the site client address and account. For 18456 capture the adjacent state and reason. With no matching SQL entry, check coverage and the pre-login path.'))
        $actions.Add((New-TriageAction 'SCCM admin' 'Bound the incident' 'Locate the last good database read before the first failed request and the first confirmed success afterward. Inspect sitecomp.log and sitecomp.lo_, smsexec.log, smsdbmon.log and SMSProv.log. Check Component Status for related failures.'))
        if ($Run.Case.Timing) { $observations.Add([string]$Run.Case.Timing) }
        if ($retries[0].Utc -and $retries[-1].Utc) {
            $successes = @($Run.Records | Where-Object { $_.Signal -eq 'SQL success clue' -and $_.Source -match 'sitecomp\.' -and $_.Utc })
            $before = $successes | Where-Object { $_.Utc -lt $retries[0].Utc } | Select-Object -Last 1
            $after = $successes | Where-Object { $_.Utc -gt $retries[-1].Utc } | Select-Object -First 1
            if ($before) { $observations.Add("Last earlier success clue · $($before.Time) / $($before.Source). Verify that it concerns this site and operation.") }
            if ($after) { $observations.Add("First later success clue · $($after.Time) / $($after.Source). Check sustained successful site reads and Component Status before declaring recovery.") }
        }
    } elseif (!$errors.Count -and $Run.Records.Signal -contains 'Unknown SQL') {
        $title = 'A SQL error needs more context'
        $summary = 'The retained message has no native SQL reason. Check surrounding lines and matching SQL or Windows events.'
        $actions.Add((New-TriageAction 'DBA' 'Find the original error' 'Preserve the active and previous SQL ERRORLOG. Compare the first failed operation, exact time, database, client and login before proposing a cause.'))
    }
    if ($setup.Count) {
        $text = 'Setup housekeeping is a separate lead.'
        if ($setup.Detail -match 'delete program group.+error 2\b') {
            $text += ' Win32 error 2 means file not found. Removing a missing old program group does not explain the SQL connection failure.'
        }
        if ($marker.Count) { $text += ' A setup completion marker also appears. Verify the full exit status.' }
        $observations.Add($text)
        if (!$retries.Count -and !$errors.Count -and !$failures.Count -and $Run.Records.Signal -notcontains 'Unknown SQL') {
            $title = 'Setup housekeeping needs context'
            $summary = 'Check the full setup outcome and any later component failures before attributing an outage to console or shortcut messages.'
        }
    }
    if ($Run.Mode -eq 'Capture' -and $Run.Topology.Trace) {
        $trace = $Run.Topology.Trace
        $Observations.Add("Capture includes $($trace.InWindow) events in the review window, $($trace.Probes) tagged diagnostic events and $($trace.Site) non-tool events naming the selected site host. A client-supplied host name alone cannot identify SCCM.")
        if (!$errors.Count -and $checks.ContainsKey('XeMarker')) {
            $title = 'The control login is missing from the capture'
            $summary = 'Check the tagged connection, receiving node, filter and dropped events. An empty site result is inconclusive until the control appears.'
        } elseif (!$errors.Count -and !$trace.Site) {
            $title = 'No confirmed site activity in this capture'
            $summary = 'Check the instance, time range, host filter and marker. Reused connections and failures before login can leave no matching login event.'
        } elseif (!$errors.Count) {
            $title = 'Login activity from the selected host'
            $summary = 'Verify the application and actual login against the site retry. Confirm the target catalog and a successful site read separately.'
        }
    }
    if ($Run.Case.Gap) { $observations.Add([string]$Run.Case.Gap) }
    if ($failures.Count) {
        $lead = $failures[0]
        if (!$retries.Count) { $title = "Current check failed: $($lead.Name)"; $summary = $lead.Detail }
        $observations.Add("At collection time: $($lead.Name) — $($lead.Detail) A current failure may have a different cause from a past outage.")
        foreach ($item in ($failures | Select-Object -First 3)) {
            $actions.Add((New-TriageAction 'Operator' ("Verify " + $item.Name) $item.Next))
        }
    }
    if ($warnings.Count) {
        if (!$retries.Count -and !$failures.Count -and !$errors.Count -and $Run.Mode -ne 'Capture') {
            $title = 'Review ' + $warnings[0].Name
            $summary = $warnings[0].Detail
        }
        foreach ($warning in ($warnings | Select-Object -First 3)) {
            $observations.Add("Current check · $($warning.Name) — $($warning.Detail)")
            if ($warning.Next) { $actions.Add((New-TriageAction 'Operator' ("Review " + $warning.Name) $warning.Next)) }
        }
    }
    if ($errors.Count) {
        $clue = $errors[0]
        if (!$retries.Count -and !$failures.Count) {
            $title = "Investigate $($clue.Signal.ToLowerInvariant())"
            if ($clue.Signal -eq 'Review') { $title = 'Review the first unclassified log entry' }
            $summary = "First retained clue: $($clue.Time) / $($clue.Source). $($clue.Detail)"
        }
        $observations.Add("Other retained signals: " + ((@($errors.Signal | Select-Object -Unique -First 6)) -join ', ') + '. Check the source before assigning cause.')
        foreach ($kind in ($errors.Signal | Select-Object -Unique -First 3)) {
            $actions.Add((New-TriageAction 'Investigator' "Review $kind" (Get-TriageAdvice $kind)))
        }
    }
    if ($db.Status -eq 'Passed' -and $endpoint.Status -eq 'Failed') {
        $title = 'User connected, endpoint check failed'
        $summary = 'The same database was reachable for the user. Compare the service login result, client host, time, driver, authentication scheme and server-side reason.'
        $actions.Insert(0,(New-TriageAction 'DBA + SCCM' 'Isolate the identity difference' 'Confirm both attempts reached the same instance from the same host. Match the endpoint failure to its server-side reason. Validate the documented site account requirements with the DBA. Do not infer a missing grant solely from a user success.'))
    } elseif ($endpoint.Status -eq 'Passed') {
        $observations.Add('The service-context database connection succeeded at collection time. Verify that the real SCCM component recovered and its driver can perform the required operation.')
    }
    if ($checks.ContainsKey('EndpointGuard')) {
        $title = 'Endpoint test was not performed'
        $summary = $checks['EndpointGuard'].Detail
    }
    if ($retries.Count -or $checks.ContainsKey('Database') -or $checks.ContainsKey('EndpointGuard')) {
        if ($retries.Count -or $primary.Name -ne 'Site and SQL') {
            $actions.Add((New-TriageAction 'SCCM + DBA' 'Compare connection paths' $sqlGuide.Isolate))
        }
        if (!$endpoint -or $endpoint.Status -ne 'Passed') {
            $actions.Add((New-TriageAction 'Site owner' 'Verify the endpoint account' 'Check the service Log On account. LocalSystem normally presents the site computer account to remote SQL. Use an authorized run under the existing identity on the site server, then compare with a user run. Inspect SQL original login and the requested database.'))
        }
    }
    if ($setup.Count -or $Run.Focus -eq 'Setup and servicing') {
        $actions.Add((New-TriageAction 'Change owner' 'Check setup independently' 'Check the first failed prerequisite, rollback, final result and any change to database target, static port, SQL driver or trust. Compare with a known good read after setup. Do not reinstall or roll back based on Start Menu errors.'))
    }
    if (!$retries.Count) {
        $actions.Add((New-TriageAction 'Operator' $primary.Question $primary.Start))
        $actions.Add((New-TriageAction 'Investigator' 'Isolate the failing stage' $primary.Isolate))
    }
    Add-TriageRoleAdvice $Run $checks $actions $observations $retries
    $performance = $Run.Topology.Performance
    $hot = @($performance | Where-Object Alerts -gt 0)
    if ($performance.Count) {
        $observations.Add("Performance series measured $($performance.Count). Series reaching a review threshold $($hot.Count). Current SQL probe times describe this computer only.")
        if ($hot.Count) {
            $peak = $hot[0]
            $observations.Add("$($peak.Role) $($peak.Kind) / $($peak.Label) peaked at $($peak.Peak) $($peak.Unit) at $($peak.PeakUtc). $($peak.Placement).")
            $actions.Add((New-TriageAction 'Performance owner' 'Investigate the measured peak' "$($peak.Hint) Compare a known healthy window and identify which layer slowed first."))
        }
        $overlap = @($performance | Where-Object Overlap -gt 0)
        if ($overlap.Count) {
            $observations.Add("A site symptom or slow SQL probe occurred in a flagged VMware sample interval ending $($overlap[0].FirstOverlap). A rollup can hide short spikes. Check clocks and the VM location before drawing conclusions.")
            $actions.Add((New-TriageAction 'VMware and SCCM' 'Validate the time overlap' 'Confirm where the VM ran, including vMotion, and compare the same interval with guest counters, SQL timing, storage events and adjacent healthy samples.'))
        }
    }
    if ($Run.Mode -eq 'Example' -and $performance.Count) {
        $title = 'Disk latency peaked during the site retry'
        $summary = 'The guest and host both show higher latency. Confirm the VM location and the affected disk before attributing cause.'
    }
    if ($Run.Mode -eq 'Monitor') {
        $title = if (!$performance.Count) { 'No usable performance samples' } elseif ($hot.Count) { 'Review the flagged performance intervals' } else { 'Review the live performance samples' }
        $summary = 'The watch measures recent counters for selected guests and hosts. Check sample age, current placement and data gaps before attributing SCCM latency.'
        $scope = 'Real-time VMware watch. Optional SQL timings use the current Windows identity on the GUI computer. No Extended Events session or SCCM service test is started.'
        $actions.Insert(0,(New-TriageAction 'VMware owner' 'Confirm collection and placement' 'Inspect Performance for the sample window, compare the selected guest with its ESXi host, and review any gaps. Use Site and SQL for incident logs and historical counter collection.'))
    }
    if ($gaps.Count) { $observations.Add("$($gaps.Count) incomplete, unavailable or skipped checks. See collection details for the limits of this result.") }
    $actions.Add((New-TriageAction 'Incident owner' 'Prove recovery' $primary.Verify))

    if ($retries.Count) {
        $explanation = 'The site read failed. The retained excerpt does not establish whether the connection opened.'
        if ($direct.Count) { $explanation = 'Site Component Manager logged a failed SQL connection while retrieving site information. The impact beyond this component is unknown.' }
        $whys.Add((New-TriageWhy 'Observed' 'Why did the site read fail?' $explanation))
        if ($Run.Records.Signal -contains 'Site read retry') {
            $answer = 'GetSCF could not read site information. Check the retry message for the requested delay.'
            if ($retries.Detail -match 'retry in 5 seconds') { $answer = 'GetSCF could not read site information and scheduled another attempt in five seconds. Retrying is a symptom.' }
            $whys.Add((New-TriageWhy 'Observed' 'Why did the messages repeat?' $answer))
        } else {
            $whys.Add((New-TriageWhy 'Open' 'Did the next attempt recover?' 'Find the next site operation and compare the last success with the first failure.'))
        }
        $question = 'Why did the SQL connection fail?'
        if (!$direct.Count) { $question = 'Did SQL accept the connection?' }
        $answer = 'The site message alone cannot distinguish a listener failure, TLS, Windows authentication or database availability. Obtain a matching native error and source address.'
        if ($correlation -and $correlation.Near) { $answer = "Lead: $($correlation.Example). Check exact login, client address and server state before assigning cause." }
        $whys.Add((New-TriageWhy 'Open' $question $answer))
        if ($Run.Focus -eq 'Site server HA') {
            $whys.Add((New-TriageWhy 'Test' 'How could Setup pass while the site service retries?' 'The prerequisite checks the user running Setup. Match the later Site Component Manager process, original SQL login, driver, actual destination and first post-installation error. A green check cannot prove later service access.'))
        } else {
            $whys.Add((New-TriageWhy 'Test' 'Why did it happen at that time?' 'Compare the last healthy read with SQL restart or failover, DNS, certificate, service identity and setup history. Look for successful site reads after any proposed change.'))
        }
    } elseif ($Run.Mode -eq 'Monitor') {
        $whys.Add((New-TriageWhy 'Evidence' 'What did the watch measure?' "$title. Review the actual sample interval and UTC time."))
        $whys.Add((New-TriageWhy 'Open' 'Why was SCCM slow?' 'Match an affected SCCM operation to SQL connection and response timings on the affected server.'))
        $whys.Add((New-TriageWhy 'Test' 'Could host contention explain it?' 'Compare CPU ready, swap rates, disk latency and drops on the guest and host at that time.'))
        $whys.Add((New-TriageWhy 'Open' 'Why did performance change?' 'Check historical placement, other workloads, snapshots, storage and network changes against a known healthy baseline.'))
    } else {
        $whys.Add((New-TriageWhy 'Evidence' 'Why was this case opened?' "$title. $summary"))
        $whys.Add((New-TriageWhy 'Test' 'Why did this stage fail?' $primary.Start))
        $whys.Add((New-TriageWhy 'Open' 'Why was this endpoint or role affected?' $primary.Isolate))
        $whys.Add((New-TriageWhy 'Test' 'Why did the behavior change?' 'Compare the last known good operation and a healthy peer with the first failing operation. Match the revision, policy, account, timestamps and maintenance history.'))
    }
    $whys.Add((New-TriageWhy 'Open' 'Why might the issue recur?' 'Review monitoring and change history for a missed warning. Document the verified cause, corrective action, owner and a repeatable recovery test. Leave unverified links open.'))
    [pscustomobject]@{
        Title = $title; Summary = $summary; State = $state; Scope = $scope; Gaps = $gaps.Count; Failures = $failures.Count
        Observations = $observations.ToArray(); Actions = $actions.ToArray(); Whys = $whys.ToArray()
    }
}

function New-TriageContext {
    param($Config, [string]$Mode, $Progress)
    Assert-TriageSettings $Config
    $now = [datetime]::UtcNow
    $id = $now.ToString('yyyyMMdd-HHmmss') + 'Z-' + $Mode + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    Initialize-TriageFolders
    $paths = Get-TriagePaths $id
    $directory = $paths.Directory
    [void][IO.Directory]::CreateDirectory($directory)
    $window = Get-TriageWindow $Config $now
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Config.SiteZone)
    $sqlZone = [TimeZoneInfo]::FindSystemTimeZoneById($Config.SqlZone)
    $from = [TimeZoneInfo]::ConvertTimeFromUtc($window.Start,$zone).ToString('yyyy-MM-dd HH:mm:ss')
    $to = [TimeZoneInfo]::ConvertTimeFromUtc($window.End,$zone).ToString('yyyy-MM-dd HH:mm:ss')
    $node = $Config.SqlNode
    if (!$node) { $node = $Config.SqlHost }
    $windows = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $name = $windows.Name; $sid = $windows.User.Value } finally { $windows.Dispose() }
    $run = [pscustomobject][ordered]@{
        Schema = 'SccmSqlTriage/1'; Version = $script:TriageVersion; Id = $id; Mode = $Mode; Focus = $Config.Focus
        CollectedUtc = Get-TriageTime $now; CompletedUtc = ''; Computer = [Environment]::MachineName
        Identity = $name; ServiceAccount = ''; ServiceMatch = $false; ExpectedNetwork = ''
        SiteServer = $Config.SiteServer; SiteCode = $Config.SiteCode; Target = Get-TriageTarget $Config
        SqlHost = $Config.SqlHost; SqlInstance = $Config.SqlInstance; Port = $Config.Port; Database = $Config.Database
        SqlNode = $node; RespondingInstance = ''; PhysicalNode = ''; SqlLogin = ''; MasterLogin = ''
        Window = "$from – $to"; FromUtc = Get-TriageTime $window.Start; ToUtc = Get-TriageTime $window.End
        SiteZone = $zone.Id; SqlZone = $sqlZone.Id; Inputs = @(); Checks = @(); Records = @()
        Endpoint = $null; Case = $null; Analysis = $null; Pair = $null
        Topology = if ($Mode -notin 'Screenshots','Example') { New-TriageTopology $Config } else { $null }
        ProbeTag = if ($Mode -in 'Live','Endpoint','Monitor') { Get-TriageProbeTag $id } else { '' }
    }
    $scopes = Get-TriageScopes $Config.Focus
    $context = [pscustomobject]@{
        Config = $Config; Mode = $Mode; Directory = $directory; Level = $Config.LogLevel; Progress = $Progress
        LogFile = $paths.LogFile; LogProblem = ''; Clock = [Diagnostics.Stopwatch]::StartNew()
        Window = $window; SiteZone = $zone; SqlZone = $sqlZone; Node = $node; Run = $run; Sid = $sid
        SqlScope = $scopes.Sql; SiteScope = $scopes.Site; ClientScope = $scopes.Client; LogQueried = $false
        HaScope = $scopes.Ha; DistributionScope = $scopes.Distribution; ContentHits = 0
        PowerCliSpace = $null; Perf = @{}; PerfIssues = @{}; PerfTypes = @{}; PerfSeen = @{}; Placement = @{}
        Checks = [Collections.Generic.List[object]]::new(); Records = [Collections.Generic.List[object]]::new()
    }
    Write-TriageLog $context Normal "SCCM SQL Triage $script:TriageVersion | $id | PowerShell $($PSVersionTable.PSVersion)"
    Write-TriageLog $context Debug "Started $Mode | $($Config.Focus) | timeout $($Config.Timeout) s | per-source limit $($Config.MatchLimit)"
    return $context
}

function Complete-TriageRun {
    param($Context)
    Set-TriageProgress $Context 93 'Connecting the evidence and preparing guidance'
    if ($Context.Perf.Count -or $Context.PerfIssues.Count) { Complete-TriagePerformance $Context }
    if ($Context.LogProblem) {
        Add-TriageCheck $Context LogWriter 'Script logging' Warning $Context.LogProblem 'Verify output permissions and available space.' Coverage
    }
    $run = $Context.Run
    $run.Checks = $Context.Checks.ToArray()
    # Use a stable secondary index even under Windows PowerShell 5.1.
    $index = 0
    $records = $Context.Records.ToArray()
    foreach ($row in $records) {
        $row | Add-Member -NotePropertyName Sequence -NotePropertyValue (++$index) -Force
    }
    $run.Records = @($records | Sort-Object @{ Expression = { if ($_.Utc) { $_.Utc } else { $_.Time } } },Sequence)
    $run.Analysis = Get-TriageAnalysis $run
    $run.CompletedUtc = Get-TriageTime
    $path = [IO.Path]::Combine($Context.Directory,'evidence.json')
    Write-TriageFile $path ($run | ConvertTo-Json -Depth 12)
    Set-TriageProgress $Context 100 "Saved $($run.Checks.Count) checks and $($run.Records.Count) timeline rows in $($Context.Clock.ElapsedMilliseconds) ms."
    [pscustomobject]@{ Run = $run; Directory = $Context.Directory; Snapshot = $path; LogProblem = $Context.LogProblem; LogFile = $Context.LogFile }
}

function Invoke-TriageStage {
    param($Context, [int]$Percent, [string]$Title, [scriptblock]$Action)
    Set-TriageProgress $Context $Percent $Title
    try { & $Action $Context }
    catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        Add-TriageCheck $Context "Collector.$Percent" $Title Unknown $_.Exception.Message 'This collector was incomplete. Check the script log and continue with the other sources.' Coverage
        Write-TriageLog $Context Debug $_.ScriptStackTrace
    }
}

function Get-TriageEndpointFields {
    'SqlHost','SqlInstance','Port','Database','SiteCode','MultiSubnet','Timeout','LogLevel','TestOdbc'
}

function Get-TriageEndpointConfig {
    # Only read an optional, reviewed target beside the protected helper. Never consume a
    # user-writable GUI settings file in a service context. The computer stays local.
    $config = Get-TriageDefaults
    $path = Join-Path $script:TriageHome 'endpoint-target.json'
    if ([IO.File]::Exists($path)) {
        if ([IO.FileInfo]::new($path).Length -gt 8192) { throw 'Endpoint target is too large.' }
        $settings = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
        $allowed = Get-TriageEndpointFields
        foreach ($field in $settings.PSObject.Properties) {
            if ($field.Name -notin $allowed) { throw 'Unexpected endpoint setting. Export a new file from the GUI.' }
            $config.($field.Name) = $field.Value
        }
    }
    $config.ReadEvents = $false
    $config.ReadSqlLog = $false
    Assert-TriageSettings $config
    return $config
}

function Invoke-TriageEndpointRun {
    param($Config,$Progress = $null)
    $ErrorActionPreference = 'Stop'
    $ctx = New-TriageContext $Config Endpoint $Progress
    try {
        Set-TriageProgress $ctx 10 'Checking the local Site Component Manager identity'
        Get-TriageSiteIdentity $ctx
        if ($ctx.Run.ServiceMatch) {
            Invoke-TriageStage $ctx 25 'Checking the site and configured SQL port' { param($c) Test-TriageTransport $c }
            Invoke-TriageStage $ctx 55 'Testing SQL with the current service identity' { param($c) Invoke-TriageSql $c }
        } else {
            Add-TriageCheck $ctx EndpointGuard 'Endpoint check' Skipped 'The local Windows identity did not match the site service or was unverifiable. No SQL connection attempted.' 'Use your approved execution system on the site server under the existing service account.' Identity
        }
        Complete-TriageRun $ctx
    } catch {
        Write-TriageLog $ctx Normal "Endpoint check failed. $($_.Exception.Message)"
        Write-TriageLog $ctx Debug $_.ScriptStackTrace
        throw
    }
}
try {
    $endpointResult = Invoke-TriageEndpointRun (Get-TriageEndpointConfig)
    Write-Output $endpointResult.Snapshot
    if (!$endpointResult.Run.ServiceMatch) { exit 2 }
    $passed = @($endpointResult.Run.Checks | Where-Object { $_.Id -in 'Database','SiteView' -and $_.Status -eq 'Passed' })
    if ($passed.Count -ne 2) { exit 1 }
    exit 0
} catch {
    [Console]::Error.WriteLine((Protect-TriageText $_.Exception.Message))
    exit 1
}
