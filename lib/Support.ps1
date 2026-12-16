# Shared, non-interactive helpers. No dependency on the ConfigMgr console, SMO or SQLPS.
$script:TriageHome = Split-Path -Parent $PSScriptRoot
$script:TriageVersion = '1.2.0'

function Get-TriageAsset {
    param([string]$Name)
    if ($script:TriageResources -and $script:TriageResources.ContainsKey($Name)) {
        return $script:TriageResources[$Name]
    }
    [IO.File]::ReadAllText((Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'assets') $Name))
}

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

function Read-TriageSettings {
    param($Defaults, [string]$Path)
    $cfg = $Defaults.PSObject.Copy()
    if ([IO.File]::Exists($Path)) {
        if ([IO.FileInfo]::new($Path).Length -gt 65536) { throw 'The saved settings file is too large.' }
        $saved = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $cfg.PSObject.Properties) {
            if ($saved.PSObject.Properties[$p.Name]) { $p.Value = $saved.($p.Name) }
        }
    }
    Assert-TriageSettings $cfg
    return $cfg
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
