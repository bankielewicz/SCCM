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

function Invoke-TriageRun {
    param($Config, [ValidateSet('Live','Files','Example','Endpoint')][string]$Mode, $Progress = $null, [pscredential]$VmCredential = $null)
    $ErrorActionPreference = 'Stop'
    if ($Mode -eq 'Endpoint') { return Invoke-TriageEndpointRun $Config $Progress }
    $ctx = New-TriageContext $Config $Mode $Progress
    try {
        if ($Mode -eq 'Example') {
            Set-TriageProgress $ctx 15 'Loading the offline SQL retry example'
            Add-TriageExample $ctx
        } else {
            if ($Mode -eq 'Live') {
                Invoke-TriageStage $ctx 8 'Checking Windows services, identity and local health' { param($c) Get-TriageWindowsHealth $c }
                if ($ctx.DistributionScope) {
                    Invoke-TriageStage $ctx 13 'Checking the selected distribution point' { param($c) Get-TriageDistributionHealth $c }
                }
                if ($ctx.SqlScope) {
                    Invoke-TriageStage $ctx 17 'Verifying site build, drivers and HA prerequisites' { param($c) Get-TriageSiteHealth $c }
                }
                Invoke-TriageStage $ctx 22 'Checking names and the configured SQL port' { param($c) Test-TriageTransport $c }
                Invoke-TriageStage $ctx 35 'Checking Windows login, database and SQL ERRORLOG' { param($c) Invoke-TriageSql $c }
                if ($Config.CheckClocks) {
                    Invoke-TriageStage $ctx 42 'Comparing UTC on the selected servers and SQL instance' { param($c) Get-TriageClockHealth $c }
                }
            } else {
                Add-TriageCheck $ctx FilesOnly 'Files only' Info 'Reading configured logs, CSV exports and exported EVTX only. No live service, DNS, SQL or Event Viewer probes.' 'Confirm the copied logs come from the affected hosts and select the source time zones.' Coverage
            }
            if ($ctx.SqlScope -and $Mode -eq 'Live' -and $Config.VmwareEnabled) {
                Invoke-TriageStage $ctx 47 'Reviewing selected virtual machines in vCenter' { param($c) Read-TriageVmware $c $VmCredential }
            }
            $VmCredential = $null
            Invoke-TriageStage $ctx 56 'Reading ConfigMgr logs, rotations and SQL files' { param($c) Read-TriageFiles $c }
            if ($ctx.SqlScope) {
                Invoke-TriageStage $ctx 70 'Reviewing SQL logins, VMware events and performance exports' { param($c) Read-TriageExports $c }
            }
            Invoke-TriageStage $ctx 78 'Reviewing Application and System events' { param($c) Read-TriageEvents $c }
        }
        Complete-TriageRun $ctx
    } catch {
        Write-TriageLog $ctx Normal "Run failed: $($_.Exception.Message)"
        Write-TriageLog $ctx Debug $_.ScriptStackTrace
        throw
    }
}

function Read-TriageSnapshot {
    param([string]$Path)
    $file = [IO.FileInfo]::new($Path)
    if (!$file.Exists -or $file.Length -gt 48MB) { throw 'Select a valid evidence.json snapshot up to 48 MiB.' }
    $opts = @{ ErrorAction = 'Stop' }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $opts.DateKind = 'String' }
    $run = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json @opts
    if ($run.Schema -cne 'SccmSqlTriage/1' -or $run.Mode -notin 'Live','Files','Screenshots','Example','Endpoint','Comparison','Pair','Capture','Monitor' -or
        $run.Id -notmatch '^\d{8}-\d{6}Z-[A-Za-z]+-[a-f0-9]{8}$' -or $run.Checks -isnot [array] -or
        $run.Records -isnot [array] -or $run.Checks.Count -gt 600 -or $run.Records.Count -gt 100000 -or
        $run.ServiceMatch -isnot [bool] -or $run.Focus -notin (@((Get-TriagePlaybooks).Name) + 'All areas')) {
        throw 'This is not a supported SCCM SQL Triage snapshot.'
    }
    $null = Get-TriagePaths $run.Id
    foreach ($row in $run.Checks) {
        if (!$row.Name -or !$row.Id -or $row.Status -notin 'Passed','Failed','Warning','Unknown','Skipped','Info') { throw 'Invalid check in snapshot.' }
    }
    foreach ($record in $run.Records) {
        if (!$record.Source -or !$record.Signal -or !$record.Time) { throw 'Invalid timeline record in snapshot.' }
    }
    Assert-TriagePerformanceSnapshot $run
    # Only read data. Never use an imported file's paths, settings, actions, or precomputed guidance.
    $run.Analysis = Get-TriageAnalysis $run
    return $run
}

function Merge-TriageEndpoint {
    param($Operator, $Endpoint, $Config)
    if ($Operator.Mode -ne 'Live' -or $Operator.ServiceMatch) { throw 'Open a live user run first. This comparison requires separate user and endpoint results.' }
    if ($Endpoint.Mode -notin 'Endpoint','Live' -or !$Endpoint.ServiceMatch -or !$Endpoint.ServiceAccount) {
        throw 'The selected result did not verify a local service account match.'
    }
    if (!$Operator.Target -or !$Operator.Database -or $Endpoint.Target -ne $Operator.Target -or
        $Endpoint.Database -ne $Operator.Database -or $Endpoint.SqlInstance -ne $Operator.SqlInstance -or
        $Operator.SiteServer.Split('.')[0] -ne $Endpoint.Computer -or
        ($Operator.SiteCode -and $Endpoint.SiteCode -and $Operator.SiteCode -ne $Endpoint.SiteCode)) {
        throw 'Site computer, site code, SQL target, instance or catalog differs. Collect both runs for the same target.'
    }
    if ($Operator.ServiceAccount -and $Endpoint.ServiceAccount -ne $Operator.ServiceAccount) {
        throw 'The two runs report different service identities. Check service configuration and collect again.'
    }
    if ($Operator.RespondingInstance -and $Endpoint.RespondingInstance -and $Operator.RespondingInstance -ne $Endpoint.RespondingInstance) {
        throw 'The runs reached different SQL instances. Check listener routing or failover history before comparing identities.'
    }
    $ctx = New-TriageContext $Config Comparison $null
    $run = $Operator.PSObject.Copy()
    $run.Id = $ctx.Run.Id
    $ctx.Run = $run
    $run.Mode = 'Comparison'
    $run.Inputs = @("User: $($Operator.Id) / $($Operator.CollectedUtc)", "Endpoint: $($Endpoint.Id) / $($Endpoint.CollectedUtc)")
    $run.Endpoint = $Endpoint | Select-Object Id,CollectedUtc,Computer,Identity,ServiceAccount,ExpectedNetwork,SqlLogin,MasterLogin,RespondingInstance,ProbeTag
    foreach ($check in $Operator.Checks) { $ctx.Checks.Add($check) }
    foreach ($row in $Operator.Records) { $ctx.Records.Add($row.PSObject.Copy()) }
    foreach ($check in $Endpoint.Checks) {
        if ($check.Id -in 'Identity','Master','DbState','Database','SiteView','RemoteIdentity','SqlClock','Tcp','Dns.SQL','Instance','SqlRoute','OdbcProbe','ServerRole','ProbeTag') {
            Add-TriageCheck $ctx ("Endpoint." + $check.Id) ("Endpoint / " + $check.Name) $check.Status $check.Detail $check.Next $check.Category
        }
    }
    $gap = [math]::Abs(([datetimeoffset]::Parse($Operator.CollectedUtc) - [datetimeoffset]::Parse($Endpoint.CollectedUtc)).TotalMinutes)
    $status = 'Info'
    if ($gap -gt 15 -or $Operator.Computer -ne $Endpoint.Computer) { $status = 'Warning' }
    Add-TriageCheck $ctx Comparison 'Comparison limits' $status "Probes ran $([math]::Round($gap,1)) minutes apart on $($Operator.Computer) and $($Endpoint.Computer)." 'Prefer the same host and a short interval. Driver, route and time can affect results independently of identity. Imported evidence is operator supplied.' Identity
    Complete-TriageRun $ctx
}

function Merge-TriageSites {
    param($First,$Second,$Config)
    foreach ($node in $First,$Second) {
        if ($node.Mode -ne 'Live' -or $node.Focus -notin 'Site server HA','All areas' -or !$node.Topology.LocalSite -or
            !(Test-TriageSameHost $node.Computer $node.SiteServer)) {
            throw 'Collect a live Site server HA run locally on each node. Open one of those runs and choose the other evidence.json.'
        }
    }
    if ((Test-TriageSameHost $First.Computer $Second.Computer) -or
        ($First.Topology.PeerSite -and !(Test-TriageSameHost $First.Topology.PeerSite $Second.SiteServer)) -or
        ($Second.Topology.PeerSite -and !(Test-TriageSameHost $Second.Topology.PeerSite $First.SiteServer))) {
        throw 'Choose two different servers that match the configured peer names.'
    }
    if (($First.SiteCode -and $Second.SiteCode -and $First.SiteCode -ne $Second.SiteCode) -or
        (!($First.SiteCode -and $Second.SiteCode) -and !$First.Topology.PeerSite -and !$Second.Topology.PeerSite)) {
        throw 'The site codes must match. For a new server with no code, enter the peer name before collection.'
    }
    $ctx = New-TriageContext $Config Pair $null
    $result = $First.PSObject.Copy()
    $result.Id = $ctx.Run.Id
    $result.Mode = 'Pair'
    $result.Focus = 'Site server HA'
    $result.Inputs = @("Primary view / $($First.Computer) / $($First.Id)", "Peer / $($Second.Computer) / $($Second.Id)")
    $result.Pair = $Second | Select-Object Computer,SiteServer,SiteCode,Database,Target,CollectedUtc,RespondingInstance,PhysicalNode,ProbeTag
    $ctx.Run = $result
    foreach ($row in $First.Records) { $ctx.Records.Add($row.PSObject.Copy()) }
    foreach ($check in $First.Checks) { $ctx.Checks.Add($check) }
    $a = $First.Topology
    $b = $Second.Topology
    $status = 'Info'
    if ($a.SiteRole -eq 'Unconfirmed' -or $b.SiteRole -eq 'Unconfirmed') { $status = 'Unknown' }
    elseif (($a.SiteRole -eq 'Active site server') -eq ($b.SiteRole -eq 'Active site server')) { $status = 'Warning' }
    Add-TriageCheck $ctx Pair.Roles 'HA / selected roles' $status "$($First.Computer) / $($a.SiteRole) vs $($Second.Computer) / $($b.SiteRole)" 'These roles are operator selected. Verify one active and one passive site server in the console.' HA
    $pairs = [ordered]@{
        'Site code' = @($First.SiteCode,$Second.SiteCode)
        'Site build' = @($a.Build,$b.Build)
        'Release' = @($a.Release,$b.Release)
        'Domain' = @($a.Domain,$b.Domain)
        'ODBC 18' = @($a.Driver,$b.Driver)
        'SQL target' = @($First.Target,$Second.Target)
        'Catalog' = @($First.Database,$Second.Database)
        'DNS answers' = @((($a.SqlAddresses | Sort-Object -Unique) -join ', '), (($b.SqlAddresses | Sort-Object -Unique) -join ', '))
        'SQL instance' = @($First.RespondingInstance,$Second.RespondingInstance)
        'SQL port' = @($a.SqlPort,$b.SqlPort)
        'Authentication' = @($a.Authentication,$b.Authentication)
    }
    if ($First.SqlInstance -or $Second.SqlInstance) { $pairs.Instance = @($First.SqlInstance,$Second.SqlInstance) }
    if ($a.ListenerAlias -or $b.ListenerAlias) { $pairs.Alias = @($a.ListenerAlias,$b.ListenerAlias) }
    foreach ($field in $pairs.Keys) {
        $left,$right = $pairs[$field]
        $state = if (!$left -or !$right) { 'Unknown' } elseif ($left -eq $right) { 'Passed' } else { 'Warning' }
        if (!$left) { $left = '(unavailable)' }
        if (!$right) { $right = '(unavailable)' }
        Add-TriageCheck $ctx "Pair.$field" "HA / $field" $state "$left vs $right" 'Compare the two raw runs. Differences guide investigation and can reflect planned routing, failover or different collection times.' HA
    }
    foreach ($check in $Second.Checks) {
        if ($check.Id -in 'Master','Database','SiteView','Tcp','Dns.SQL','OdbcProbe','TimeSpread','HaInstall','Driver','Provider','Library','Identity','ServerRole') {
            Add-TriageCheck $ctx ("Peer." + $check.Id) ("Peer / " + $check.Name) $check.Status $check.Detail $check.Next $check.Category
        }
    }
    Add-TriageCheck $ctx Pair.Scope 'HA comparison scope' Info "First $($First.CollectedUtc) vs peer $($Second.CollectedUtc). The timeline belongs to $($First.Computer) only." 'Peer results are saved evidence. Review the peer timeline separately. User probes do not prove service access.' HA
    Complete-TriageRun $ctx
}
