# Desktop-only SQL capture. Never execute text read from settings, a snapshot,
# an on-disk .sql file or an editable control.
function Assert-TriageCapturePlan {
    param($Config,$Plan)
    if (!$Config.TestLogin -or !$Config.SqlHost -or !(Get-TriageScopes $Config.Focus).Sql) {
        throw 'Select a site SQL area, set the SQL receiver and enable Windows SQL login in Settings.'
    }
    if (!$Plan.Name) { throw 'Generate a new capture plan first.' }
    $original = New-TriageXePlan $Config $Plan.Name
    foreach ($field in 'Batch','Cleanup','Name','Tag','Seconds','Scope') {
        if ([string]$original.$field -cne [string]$Plan.$field) { throw 'The capture plan changed. Generate a new session and verify the receiver again.' }
    }
}

function Get-TriageXeReceiver {
    param($Config,$Plan,$Connection = $null)
    Assert-TriageCapturePlan $Config $Plan
    $owned = !$Connection
    $command = $reader = $null
    try {
        if ($owned) {
            $Connection = New-TriageConnection $Config master 'SCCM XE Viewer'
            $Connection.Open()
        }
        $command = $Connection.CreateCommand()
        $command.CommandTimeout = $Config.Timeout
        $command.CommandText = @'
SET NOCOUNT ON;
DECLARE @major int = TRY_CONVERT(int, SERVERPROPERTY('ProductMajorVersion'));
SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS Receiver,
       CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode,
       COALESCE(CONVERT(nvarchar(128), SERVERPROPERTY('InstanceName')), N'MSSQLSERVER') AS InstanceName,
       ORIGINAL_LOGIN() AS Caller, @major AS Major,
       CONVERT(nvarchar(48), CONNECTIONPROPERTY('local_net_address')) AS ListenerAddress,
       CONVERT(int, CONNECTIONPROPERTY('local_tcp_port')) AS ListenerPort,
       HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER ANY EVENT SESSION') AS ManageXe,
       HAS_PERMS_BY_NAME(NULL, NULL, N'CREATE ANY EVENT SESSION') AS CreateXe,
       HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER ANY EVENT SESSION ENABLE') AS StartXe,
       HAS_PERMS_BY_NAME(NULL, NULL, N'DROP ANY EVENT SESSION') AS DropXe,
       CASE WHEN @major >= 16 THEN HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER PERFORMANCE STATE')
            ELSE HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') END AS ViewXe,
       CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = @session) THEN 1 ELSE 0 END AS InUse;
'@
        $command.Parameters.Add('@session',[Data.SqlDbType]::NVarChar,128).Value = $Plan.Name
        $reader = $command.ExecuteReader()
        if (!$reader.Read()) { throw 'The SQL instance did not return a receiver identity.' }
        $missing = @()
        if ([string]$reader['ViewXe'] -ne '1') { $missing += 'view session state' }
        if ([string]$reader['ManageXe'] -ne '1') {
            foreach ($pair in @(@('CreateXe','create'),@('StartXe','start'),@('DropXe','drop'))) {
                if ([string]$reader[$pair[0]] -ne '1') { $missing += $pair[1] }
            }
        }
        if ([string]$reader['InUse'] -ne '0') { $missing += 'unused session name' }
        if (!$reader['Receiver'].ToString() -or !$reader['PhysicalNode'].ToString() -or !$reader['Caller'].ToString()) {
            $missing += 'server, node and login identification'
        }
        if ($Config.SqlInstance -and $Config.SqlInstance -ne $reader['InstanceName'].ToString()) { $missing += 'matching SQL instance name in Settings' }
        [pscustomobject]@{
            Target = Get-TriageTarget $Config; Name = $Plan.Name; Receiver = $reader['Receiver'].ToString()
            Node = $reader['PhysicalNode'].ToString(); Login = $reader['Caller'].ToString()
            Address = $reader['ListenerAddress'].ToString(); Port = $reader['ListenerPort'].ToString()
            Major = $reader['Major'].ToString(); VerifiedUtc = [datetime]::UtcNow
            Ready = $missing.Count -eq 0; Missing = $missing -join ', '
        }
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($command) { $command.Dispose() }
        if ($owned -and $Connection) { $Connection.Dispose() }
    }
}

function Assert-TriageXeReceiver {
    param($Verified,$Actual)
    if (!$Verified.Ready -or !$Actual.Ready -or !$Verified.VerifiedUtc -or
        $Verified.VerifiedUtc -lt [datetime]::UtcNow.AddMinutes(-5)) {
        throw 'Receiver verification is missing, incomplete or expired. Verify again or give the scripts to the DBA.'
    }
    foreach ($key in 'Target','Name','Receiver','Node','Login','Address','Port','Major') {
        if ([string]$Verified.$key -cne [string]$Actual.$key) { throw 'The receiving instance, node, login or plan changed. Verify the receiver again.' }
    }
}

function Close-TriageCaptureHandle {
    param($Capture)
    foreach ($key in 'Reader','Command','Connection') {
        if ($Capture.$key) {
            try { $Capture.$key.Dispose() }
            catch { Write-TriageLog $Capture.Context Debug "Dispose of capture $key did not complete." }
            $Capture.$key = $null
        }
    }
}

function Start-TriageCapture {
    [CmdletBinding(SupportsShouldProcess)]
    param($Config,$Plan,$Verified,[switch]$Approved,[switch]$Control)
    if (!$Approved) { throw 'Review the batch and approve this temporary SQL session first.' }
    Assert-TriageCapturePlan $Config $Plan
    Assert-TriageXeReceiver $Verified $Verified
    if ($Verified.Name -cne $Plan.Name -or $Verified.Target -cne (Get-TriageTarget $Config)) { throw 'Verify this plan and SQL receiver first.' }
    if (!$PSCmdlet.ShouldProcess($Verified.Receiver, "Run $($Plan.Name) for $($Plan.Seconds) seconds and drop this temporary event session")) { return }
    $cfg = $Config.PSObject.Copy()
    $cfg.Center = ''
    $cfg.Hours = 1
    $cfg.TraceScope = 'Unspecified'
    $cfg.TraceMarker = if ($Control) { $Plan.Tag } else { '' }
    $ctx = New-TriageContext $cfg Capture $null
    $ctx.Run.RespondingInstance = $Verified.Receiver
    $ctx.Run.PhysicalNode = $Verified.Node
    $ctx.Run.MasterLogin = $Verified.Login
    $state = [pscustomobject]@{
        Context = $ctx; Plan = New-TriageXePlan $cfg $Plan.Name; Verified = $Verified
        Connection = $null; Command = $null; Reader = $null; Pending = $null
        Folder = ''; Phase = 'Connecting'; SessionId = 0; Handle = ''; Started = $null; SqlUtc = $null
        Clock = [Diagnostics.Stopwatch]::StartNew(); Cancel = $false; SentCancel = $false
        Control = [bool]$Control; Confirmed = $false; Result = $null; Failure = ''; Sent = $false
    }
    try {
        $state.Connection = New-TriageConnection $cfg master 'SCCM XE Capture'
        $state.Connection.Open()
        # Re-check the very connection that will execute the generated batch.
        $receiver = Get-TriageXeReceiver $cfg $state.Plan $state.Connection
        Assert-TriageXeReceiver $Verified $receiver
        $folder = Join-Path (Get-TriagePaths).Output $state.Plan.Name
        if (![IO.Directory]::Exists($folder)) { $state.Folder = Export-TriageXePlan $state.Plan }
        else {
            # A pair exported earlier in this window is usable only if intact
            # and not previously run. The in-memory batch is always regenerated.
            $files = @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction Stop)
            if ((Get-Item -LiteralPath $folder).LinkType -or $files.Count -ne 2 -or ($files | Where-Object { $_.PSIsContainer -or $_.LinkType }) -or
                [IO.File]::ReadAllText((Join-Path $folder 'Capture.sql')) -cne $state.Plan.Batch -or
                [IO.File]::ReadAllText((Join-Path $folder 'Cleanup.sql')) -cne $state.Plan.Cleanup) {
                throw 'The saved pair changed or has been used. Generate a new session before capturing.'
            }
            $state.Folder = $folder
        }
        $note = @(
            "Requested target  $($receiver.Target)"
            "Receiving instance  $($receiver.Receiver)"
            "Physical node  $($receiver.Node)"
            "Session  $($state.Plan.Name)"
            "Requested UTC  $(Get-TriageTime)"
            "Duration  $($state.Plan.Seconds) s"
            'If interrupted, have the DBA verify the named session on this receiver before running its paired Cleanup.sql.'
        ) -join [Environment]::NewLine
        Write-TriageFile (Join-Path $state.Folder 'Receiver.txt') $note
        $ctx.Run.Inputs += @("GUI capture / $($state.Plan.Name) / $($state.Plan.Seconds) s")
        Write-TriageLog $ctx Normal "Approved capture $($state.Plan.Name) / $($receiver.Receiver) / $($state.Plan.Seconds) seconds."
        $state.Command = $state.Connection.CreateCommand()
        $state.Command.CommandTimeout = $state.Plan.Seconds + [Math]::Max(15,[int]$cfg.Timeout)
        $state.Command.CommandText = $state.Plan.Batch
        $state.Phase = 'Starting'
        $state.Clock.Restart()
        $state.Sent = $true
        $state.Pending = $state.Command.ExecuteReaderAsync()
        return $state
    } catch {
        Close-TriageCaptureHandle $state
        Write-TriageLog $ctx Normal "Could not start the approved capture. $($_.Exception.Message)"
        if ($state.Sent) { throw "Check $($Verified.Receiver) for $($Plan.Name). Recovery files are in $($state.Folder). $($_.Exception.Message)" }
        throw
    }
}

function Invoke-TriageCaptureControl {
    param($Capture)
    $ctx = $Capture.Context
    $ctx.Run.ProbeTag = $Capture.Plan.Tag
    $con = $cmd = $null
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $con = New-TriageConnection $ctx.Config master $Capture.Plan.Tag
        $con.Open()
        $opened = [datetime]::UtcNow
        $openMs = $watch.Elapsed.TotalMilliseconds
        $cmd = $con.CreateCommand()
        $cmd.CommandTimeout = $ctx.Config.Timeout
        $cmd.CommandText = "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName'));"
        $queryWatch = [Diagnostics.Stopwatch]::StartNew()
        $server = [string]$cmd.ExecuteScalar()
        $queryWatch.Stop()
        Add-TriageSqlTiming $ctx Master $opened $openMs $queryWatch.Elapsed.TotalMilliseconds
        $status = if ($server -eq $Capture.Verified.Receiver) { 'Passed' } else { 'Warning' }
        Add-TriageCheck $ctx XeControl 'Tagged Windows control' $status "$($Capture.Plan.Tag) / $server / login and receiver query $($watch.ElapsedMilliseconds) ms." 'This is a separate connection from the GUI host under the operator identity. Check that it reached the capture instance. A service retry is separate evidence.' Trace
    } catch {
        Add-TriageCheck $ctx XeControl 'Tagged Windows control' Warning "$($Capture.Plan.Tag) did not complete. $($_.Exception.GetBaseException().Message)" 'Verify the selected listener, routing and SQL login. Compare the tagged attempt with the capture.' Trace
    } finally {
        if ($cmd) { $cmd.Dispose() }
        if ($con) { $con.Dispose() }
    }
}

# After a cancellation, never remove anything based on its name alone. A lost
# acknowledgement can require the DBA to check the paired cleanup file.
function Confirm-TriageCaptureClosed {
    param($Capture)
    $cfg = $Capture.Context.Config
    $con = $cmd = $null
    if ($Capture.Plan.Name -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') { return $false }
    try {
        $con = New-TriageConnection $cfg master 'SCCM XE Viewer'
        $con.Open()
        $cmd = $con.CreateCommand()
        $cmd.CommandTimeout = $cfg.Timeout
        $cmd.CommandText = @'
SET NOCOUNT ON;
IF COALESCE(CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')), N'') <> @receiver
   OR COALESCE(CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')), N'') <> @node
   OR ORIGINAL_LOGIN() <> @caller
   OR COALESCE(HAS_PERMS_BY_NAME(NULL, NULL, CASE WHEN TRY_CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) >= 16
        THEN N'VIEW SERVER PERFORMANCE STATE' ELSE N'VIEW SERVER STATE' END), 0) <> 1
    THROW 50005, 'The original receiver, caller or metadata visibility could not be verified.', 1;
IF @owned > 0 AND @stamp IS NOT NULL AND EXISTS
   (SELECT 1 FROM sys.server_event_sessions AS se INNER JOIN sys.dm_xe_sessions AS de ON se.name = de.name
    WHERE se.name = @session AND se.event_session_id = @owned AND de.address = TRY_CONVERT(varbinary(8), @handle, 1)
       AND de.create_time BETWEEN DATEADD(second,-1,@stamp) AND DATEADD(second,1,@stamp))
BEGIN
    DECLARE @ddl nvarchar(400) = CONCAT(N'DROP EVENT SESSION ', QUOTENAME(@session), N' ON SERVER;');
    EXEC sys.sp_executesql @ddl;
END;
SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = @session) THEN 0 ELSE 1 END;
'@
        $cmd.Parameters.Add('@receiver',[Data.SqlDbType]::NVarChar,128).Value = $Capture.Verified.Receiver
        $cmd.Parameters.Add('@node',[Data.SqlDbType]::NVarChar,128).Value = $Capture.Verified.Node
        $cmd.Parameters.Add('@caller',[Data.SqlDbType]::NVarChar,128).Value = $Capture.Verified.Login
        $cmd.Parameters.Add('@session',[Data.SqlDbType]::NVarChar,128).Value = $Capture.Plan.Name
        $cmd.Parameters.Add('@owned',[Data.SqlDbType]::Int).Value = $Capture.SessionId
        $cmd.Parameters.Add('@handle',[Data.SqlDbType]::VarChar,18).Value = $Capture.Handle
        $param = $cmd.Parameters.Add('@stamp',[Data.SqlDbType]::DateTime)
        $param.Value = if ($Capture.Started) { $Capture.Started } else { [DBNull]::Value }
        return 1 -eq $cmd.ExecuteScalar()
    } catch {
        Write-TriageLog $Capture.Context Normal "Could not verify removal on the same receiver. $($_.Exception.GetBaseException().Message)"
        return $false
    } finally {
        if ($cmd) { $cmd.Dispose() }
        if ($con) { $con.Dispose() }
    }
}

function Save-TriageCaptureResult {
    param($Capture,$Rows)
    $ctx = $Capture.Context
    if (!$Rows.Count -or $Rows[0].event_name -ne 'capture_summary' -or $Rows[0].receiving_instance -ne $Capture.Verified.Receiver) {
        throw 'The SQL capture did not return the expected summary for this receiver.'
    }
    $end = ConvertTo-TriageExportTime $Rows[0].timestamp_utc $null -AssumeUtc
    if (!$end -or !$Capture.SqlUtc -or $end -lt $Capture.SqlUtc) { throw 'Check the capture clock and returned SQL timestamps.' }
    # Match using the server clock, even when the GUI was configured for an old incident.
    $ctx.Window.Start = $Capture.SqlUtc.AddSeconds(-1)
    $ctx.Window.End = $end.AddSeconds(1)
    $ctx.Run.FromUtc = Get-TriageTime $ctx.Window.Start
    $ctx.Run.ToUtc = Get-TriageTime $ctx.Window.End
    $ctx.Run.Window = "$(Get-TriageTime $Capture.SqlUtc) to $(Get-TriageTime $end) / SQL UTC"
    $sample = [pscustomobject]@{ Rows = $Rows; Partial = $Rows.Count -gt ($ctx.Config.EventLimit + 1); Source = 'SQL/XE' }
    $csv = Join-Path $Capture.Folder 'SqlLogins.csv'
    $lines = @($Rows | ConvertTo-Csv -NoTypeInformation)
    Write-TriageFile $csv ($lines -join [Environment]::NewLine)
    Add-TriageCheck $ctx XeLifecycle 'Temporary SQL capture' Passed "$($Capture.Plan.Name) / $($Capture.Plan.Scope) / $($Capture.Plan.Seconds) seconds. SQL confirmed removal before returning results." "Private metadata saved under output\$($Capture.Plan.Name)\SqlLogins.csv. Use Review files with the same time window to correlate SCCM and VMware evidence." Trace
    Read-TriageLoginCsv $ctx $sample
    if ($Capture.Control -and !$ctx.Run.Topology.Trace.AcceptedControls) {
        Add-TriageCheck $ctx XeMarker 'Successful control missing from the sample' Warning 'No successful login with the selected marker was retained. Review any tagged rejection separately.' 'Confirm the listener, receipt, filtering, loss indicators and event limits before interpreting a missing site login.' Trace
    }
    Complete-TriageRun $ctx
}

function Stop-TriageCapture {
    param($Capture)
    if ($Capture.Phase -in 'Finished','Failed','Cancelled') { return }
    $Capture.Cancel = $true
    # Wait for a receipt before sending attention. Without it we cannot establish
    # ownership for automatic removal. SQL itself has a bounded duration.
    if ($Capture.SessionId -gt 0 -and !$Capture.SentCancel -and !$Capture.Pending.IsCompleted) {
        $Capture.SentCancel = $true
        try { $Capture.Command.Cancel() }
        catch { Write-TriageLog $Capture.Context Normal 'SQL cancellation could not be delivered. Awaiting the bounded batch.' }
    }
}

function Update-TriageCapture {
    param($Capture)
    if ($Capture.Phase -notin 'Starting','Running' -or !$Capture.Pending.IsCompleted) { return }
    $ctx = $Capture.Context
    try {
        if ($Capture.Phase -eq 'Starting') {
            $reader = $Capture.Pending.GetAwaiter().GetResult()
            $Capture.Reader = $reader
            if (!$reader.Read() -or $reader['capture_name'] -cne $Capture.Plan.Name -or [int]$reader['capture_id'] -le 0) {
                throw 'SQL Server did not acknowledge the generated session.'
            }
            $Capture.SessionId = [int]$reader['capture_id']
            $Capture.Started = [datetime]$reader['capture_started']
            $Capture.Handle = [string]$reader['capture_handle']
            $Capture.SqlUtc = [datetime]::SpecifyKind($reader.GetDateTime($reader.GetOrdinal('sql_utc')),'Utc')
            $Capture.Phase = 'Running'
            if ($reader.Read()) { throw 'Unexpected second receipt row.' }
            # NextResultAsync can still wait synchronously for a TDS packet in
            # both Windows hosts. Only the provider's NextResult runs off-thread.
            $advance = [Delegate]::CreateDelegate([Func[bool]],$reader,'NextResult')
            $Capture.Pending = [Threading.Tasks.Task[bool]]::Factory.StartNew($advance,[Threading.CancellationToken]::None,
                [Threading.Tasks.TaskCreationOptions]::None,[Threading.Tasks.TaskScheduler]::Default)
            Write-TriageLog $ctx Normal "SQL confirmed session $($Capture.Plan.Name)."
            if ($Capture.Cancel) { Stop-TriageCapture $Capture }
            elseif ($Capture.Control -and !$Capture.Pending.IsCompleted) { Invoke-TriageCaptureControl $Capture }
            return
        }
        if (!$Capture.Pending.GetAwaiter().GetResult()) { throw 'SQL returned no capture result.' }
        $reader = $Capture.Reader
        $rows = [Collections.Generic.List[object]]::new()
        $columns = @('timestamp_utc','event_name','client_hostname','server_principal_name','client_app_name','error_number','error_state','capture_partial','receiving_instance')
        while ($reader.Read()) {
            if ($rows.Count -ge 1001) { throw 'Unexpected number of rows from the bounded SQL capture.' }
            $item = [ordered]@{}
            foreach ($name in $columns) { $item[$name] = $reader[$name].ToString() }
            $rows.Add([pscustomobject]$item)
        }
        if ($reader.NextResult()) { throw 'Unexpected result after the capture.' }
        if (!$rows.Count -or $rows[0].event_name -ne 'capture_summary') { throw 'Missing capture summary.' }
        # The final projection follows the successful DROP in the reviewed batch.
        $Capture.Confirmed = $true
        Close-TriageCaptureHandle $Capture
        if ($Capture.Cancel) { $Capture.Phase = 'Cancelled' }
        else {
            $Capture.Result = Save-TriageCaptureResult $Capture $rows.ToArray()
            $Capture.Phase = 'Finished'
            $trace = $Capture.Result.Run.Topology.Trace
            $summary = "Finished. SQL confirmed session removal. $($Capture.Result.Run.Window). Login events $($trace.InWindow). Successful tagged logins $($trace.AcceptedControls)."
            try { Write-TriageFile (Join-Path $Capture.Folder 'Outcome.txt') $summary }
            catch { Write-TriageLog $ctx Normal 'Could not save the local capture outcome. See the saved evidence for session status.' }
        }
    } catch {
        $Capture.Failure = Protect-TriageText $_.Exception.GetBaseException().Message 360
        Close-TriageCaptureHandle $Capture
        if (!$Capture.Confirmed) { $Capture.Confirmed = Confirm-TriageCaptureClosed $Capture }
        $Capture.Phase = if ($Capture.Cancel) { 'Cancelled' } else { 'Failed' }
    }
    if ($Capture.Phase -in 'Cancelled','Failed') {
        $outcome = if ($Capture.Confirmed) { 'SQL session removal confirmed.' } else {
            "Removal unconfirmed. Check $($Capture.Verified.Receiver) for $($Capture.Plan.Name) and review the paired Cleanup.sql."
        }
        Write-TriageLog $ctx Normal "$($Capture.Phase). $outcome $($Capture.Failure)"
        try { Write-TriageFile (Join-Path $Capture.Folder 'Outcome.txt') "$($Capture.Phase). $outcome $($Capture.Failure)" }
        catch { Write-TriageLog $ctx Normal 'Unable to save the local capture outcome.' }
    }
}
