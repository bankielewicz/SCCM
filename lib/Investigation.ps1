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
        SqlNode = $node; RespondingInstance = ''; PhysicalNode = ''; SqlLogin = ''
        Window = "$from – $to"; FromUtc = Get-TriageTime $window.Start; ToUtc = Get-TriageTime $window.End
        SiteZone = $zone.Id; SqlZone = $sqlZone.Id; Inputs = @(); Checks = @(); Records = @()
        Endpoint = $null; Case = $null; Analysis = $null
    }
    $sqlScope = $Config.Focus -in 'Site and SQL','Setup and servicing','Site roles and replication','All areas'
    $clientScope = $Config.Focus -in 'Client health and policy','Applications and content','Software updates','OS deployment','All areas'
    $context = [pscustomobject]@{
        Config = $Config; Mode = $Mode; Directory = $directory; Level = $Config.LogLevel; Progress = $Progress
        LogFile = $paths.LogFile; LogProblem = ''; Clock = [Diagnostics.Stopwatch]::StartNew()
        Window = $window; SiteZone = $zone; SqlZone = $sqlZone; Node = $node; Run = $run; Sid = $sid
        SqlScope = $sqlScope; SiteScope = $sqlScope; ClientScope = $clientScope; LogQueried = $false
        Checks = [Collections.Generic.List[object]]::new(); Records = [Collections.Generic.List[object]]::new()
    }
    Write-TriageLog $context Normal "SCCM SQL Triage $script:TriageVersion | $id | PowerShell $($PSVersionTable.PSVersion)"
    Write-TriageLog $context Debug "Started $Mode | $($Config.Focus) | timeout $($Config.Timeout) s | per-source limit $($Config.MatchLimit)"
    return $context
}

function Complete-TriageRun {
    param($Context)
    Set-TriageProgress $Context 93 'Connecting the evidence and preparing guidance'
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
    param($Config, [ValidateSet('Live','Files','Example','Endpoint')][string]$Mode, $Progress = $null)
    $ErrorActionPreference = 'Stop'
    $ctx = New-TriageContext $Config $Mode $Progress
    try {
        if ($Mode -eq 'Example') {
            Set-TriageProgress $ctx 15 'Loading the offline SQL retry example'
            Add-TriageExample $ctx
        } elseif ($Mode -eq 'Endpoint') {
            Set-TriageProgress $ctx 10 'Checking the local Site Component Manager identity'
            Get-TriageSiteIdentity $ctx
            if ($ctx.Run.ServiceMatch) {
                Invoke-TriageStage $ctx 25 'Checking the site and configured SQL port' { param($c) Test-TriageTransport $c }
                Invoke-TriageStage $ctx 55 'Testing SQL with the current service identity' { param($c) Invoke-TriageSql $c }
            } else {
                Add-TriageCheck $ctx EndpointGuard 'Endpoint check' Skipped 'The local Windows identity did not match the site service or was unverifiable. No SQL connection attempted.' 'Use your approved execution system on the site server under the existing service account.' Identity
            }
        } else {
            if ($Mode -eq 'Live') {
                Invoke-TriageStage $ctx 8 'Checking Windows services, identity and local health' { param($c) Get-TriageWindowsHealth $c }
                Invoke-TriageStage $ctx 22 'Checking names and the configured SQL port' { param($c) Test-TriageTransport $c }
                Invoke-TriageStage $ctx 35 'Checking Windows login, database and SQL ERRORLOG' { param($c) Invoke-TriageSql $c }
            } else {
                Add-TriageCheck $ctx FilesOnly 'Files only' Info 'Reading configured log folders and exported EVTX only. No live service, DNS, SQL or Event Viewer probes.' 'Confirm the copied logs come from the affected hosts and select the source time zones.' Coverage
            }
            Invoke-TriageStage $ctx 56 'Reading ConfigMgr logs, rotations and SQL files' { param($c) Read-TriageFiles $c }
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
    if ($run.Schema -cne 'SccmSqlTriage/1' -or $run.Mode -notin 'Live','Files','Screenshots','Example','Endpoint','Comparison' -or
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
    $run.Endpoint = $Endpoint | Select-Object Id,CollectedUtc,Computer,Identity,ServiceAccount,ExpectedNetwork,SqlLogin,RespondingInstance
    foreach ($check in $Operator.Checks) { $ctx.Checks.Add($check) }
    foreach ($row in $Operator.Records) { $ctx.Records.Add($row.PSObject.Copy()) }
    foreach ($check in $Endpoint.Checks) {
        if ($check.Id -in 'Identity','Master','DbState','Database','SiteView','RemoteIdentity','SqlClock','Tcp','Dns.SQL','Instance') {
            Add-TriageCheck $ctx ("Endpoint." + $check.Id) ("Endpoint / " + $check.Name) $check.Status $check.Detail $check.Next $check.Category
        }
    }
    $gap = [math]::Abs(([datetimeoffset]::Parse($Operator.CollectedUtc) - [datetimeoffset]::Parse($Endpoint.CollectedUtc)).TotalMinutes)
    $status = 'Info'
    if ($gap -gt 15 -or $Operator.Computer -ne $Endpoint.Computer) { $status = 'Warning' }
    Add-TriageCheck $ctx Comparison 'Comparison limits' $status "Probes ran $([math]::Round($gap,1)) minutes apart on $($Operator.Computer) and $($Endpoint.Computer)." 'Prefer the same host and a short interval. Driver, route and time can affect results independently of identity. Imported evidence is operator supplied.' Identity
    Complete-TriageRun $ctx
}
