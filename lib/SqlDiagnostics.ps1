function Read-TriageSqlLog {
    param($Context, $Connection)
    $cfg = $Context.Config
    # A single pass per file preserves the SQL state line beside the following login reason.
    # Bound network reads, the result size, and the client's wall time on busy instances.
    $maxRows = [math]::Min(100000, [int]$cfg.EventLimit * 50)
    for ($archive = 0; $archive -le $cfg.Archives; $archive++) {
        $source = 'SQL/ERRORLOG'
        if ($archive) { $source += '.' + $archive }
        $bucket = New-TriageBucket $source $cfg.MatchLimit
        $cmd = $Connection.CreateCommand()
        $reader = $null
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try {
            $cmd.CommandTimeout = $cfg.Timeout
            $cmd.CommandText = 'EXEC master.sys.sp_readerrorlog @p1 = @archive, @p2 = 1;'
            $cmd.Parameters.Add('@archive',[Data.SqlDbType]::Int).Value = $archive
            $reader = $cmd.ExecuteReader()
            while ($reader.Read()) {
                if ($bucket.Read -ge $maxRows -or $timer.Elapsed.TotalSeconds -ge ($cfg.Timeout * 2)) {
                    $bucket.Partial = $true
                    $cmd.Cancel()
                    break
                }
                $bucket.Read++
                if ($reader.IsDBNull(0)) { $bucket.Undated++; continue }
                $wall = [datetime]::SpecifyKind([datetime]$reader.GetValue(0),'Unspecified')
                if ($Context.SqlZone.IsInvalidTime($wall) -or $Context.SqlZone.IsAmbiguousTime($wall)) { $bucket.Undated++; continue }
                $utc = [TimeZoneInfo]::ConvertTimeToUtc($wall,$Context.SqlZone)
                if (!$bucket.First) { $bucket.First = $utc }
                $bucket.Last = $utc
                if ($utc -lt $Context.Window.Start -or $utc -gt $Context.Window.End) { continue }
                $line = [string]$reader.GetValue(2)
                if ($line -notmatch 'error|failed|login|SSPI|certificate|availability group|failover|starting up database|SQL Server is (?:starting|terminating|now ready)|timeout|not accessible|TLS|18456|offline|suspect') { continue }
                $signal = Get-TriageSignal $line $source
                if ($signal) { Add-TriageRecord $Context $bucket $utc $signal $line ([string]$reader.GetValue(1)) }
            }
            Complete-TriageBucket $Context $bucket "sp_readerrorlog / archive $archive / max $maxRows rows."
        } catch {
            Add-TriageCheck $Context "Source.$source" $source Unknown $_.Exception.Message 'Ask the DBA for the bounded ERRORLOG excerpt and previous archive or point Settings to exported SQL files. No permissions were changed.' Coverage
            if (!$archive) { break }
        } finally {
            if ($reader) { $reader.Dispose() }
            $cmd.Dispose()
        }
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
            $connection = New-TriageConnection $cfg $catalog
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $connection.Open()
            $elapsed = $timer.ElapsedMilliseconds
        } catch {
            $failure = Get-TriageSqlError $_.Exception
            Add-TriageCheck $Context $Kind $title Failed "$catalog / $($failure.Detail)" $failure.Next $failure.Category
            return
        }
        try {
            $session = Get-TriageSqlSession $connection $cfg.Timeout
            if (!$session -or $session.Catalog -ne $catalog) { throw 'The requested database could not be verified.' }
            $identity = $session.LoginName
            $details = "$identity / $($session.Authentication) / $($session.InstanceName) / $catalog / $($session.Transport) $($session.LocalPort) / $elapsed ms"
            if ($identity -ne $session.EffectiveLogin) { $details += " / effective login $($session.EffectiveLogin)" }
            Add-TriageCheck $Context $Kind $title Passed $details 'Compare the observed login, instance and database with the intended SCCM connection.' SQL
            if ($Kind -eq 'Database') { $run.SqlLogin = [string]$identity }
            if (!$run.RespondingInstance) {
                $run.RespondingInstance = [string]$session.InstanceName
                $run.PhysicalNode = [string]$session.PhysicalNode
                $clock = [datetime]::SpecifyKind($session.ClockUtc,'Utc')
                $delta = [math]::Round(($clock - [datetime]::UtcNow).TotalSeconds,1)
                $offset = $Context.SqlZone.GetUtcOffset($clock).TotalMinutes
                $status = 'Info'
                if ([math]::Abs($delta) -gt 60 -or $offset -ne $session.UtcOffsetMinutes) { $status = 'Warning' }
                Add-TriageCheck $Context SqlClock 'SQL clock and node' $status "Node $($session.PhysicalNode) / SQL minus collector ≈ $delta s / SQL UTC offset $($session.UtcOffsetMinutes) min / configured $offset min." 'Check SQL time zone and clock alignment. A listener may use a different physical host for Windows events.' Clock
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
        # Test independently. Access to master and the site database can differ.
        Test-TriageCatalog $Context Master
        Test-TriageCatalog $Context Database
    }
    if ($Context.Mode -eq 'Live' -and !$Context.LogQueried) {
        Add-TriageCheck $Context SqlLog 'SQL ERRORLOG via SQL' Skipped 'No available SQL connection or SQL log read disabled.' 'Use a local copy of ERRORLOG and its archives if the connection cannot open.' Coverage
    }
}
