# The viewer only uses a parameterized query. Explicit, verified GUI captures and
# the SSMS fallback use the same generated batch. No SQL text action or event files.
function Get-TriageXeReadQuery {
    @'
SET NOCOUNT ON;
DECLARE @snapshot xml, @dropped bigint, @partial bit = 0, @sampled datetime2(3) = SYSUTCDATETIME();
SELECT @snapshot = TRY_CONVERT(xml, t.target_data),
       @dropped = s.dropped_event_count + s.dropped_buffer_count
FROM sys.dm_xe_sessions AS s
JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
WHERE s.name = @session AND t.target_name = N'ring_buffer';
IF @snapshot IS NULL THROW 50002, 'No readable running ring buffer. Verify the instance, session name, collection window and viewing permission.', 1;
IF COALESCE(@dropped, 0) > 0
   OR @snapshot.exist('/RingBufferTarget[@truncated="1" or @droppedCount > 0]') = 1
   OR @snapshot.value('(/RingBufferTarget/@totalEventsProcessed)[1]', 'bigint') > @snapshot.value('(/RingBufferTarget/@eventCount)[1]', 'bigint')
   SET @partial = 1;
'@
}

function Get-TriageXeProjection {
    @'
-- Return only login metadata and numeric failure information.
-- A summary row also carries loss flags when no login was retained.
SELECT timestamp_utc, event_name, client_hostname, server_principal_name,
       client_app_name, error_number, error_state, capture_partial, receiving_instance
FROM (
    SELECT 0 AS seq, CONVERT(nvarchar(40), @sampled, 126) + N'Z' AS timestamp_utc,
           N'capture_summary' AS event_name, N'' AS client_hostname, N'' AS server_principal_name,
           N'' AS client_app_name, NULL AS error_number, NULL AS error_state,
           @partial AS capture_partial, CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS receiving_instance
    UNION ALL
    SELECT 1, e.x.value('(@timestamp)[1]', 'nvarchar(40)'),
           e.x.value('(@name)[1]', 'nvarchar(64)'),
           e.x.value('(action[@name="client_hostname"]/value/text())[1]', 'nvarchar(256)'),
           COALESCE(e.x.value('(action[@name="server_principal_name"]/value/text())[1]', 'nvarchar(256)'),
                    e.x.value('(action[@name="nt_username"]/value/text())[1]', 'nvarchar(256)')),
           e.x.value('(action[@name="client_app_name"]/value/text())[1]', 'nvarchar(256)'),
           e.x.value('(data[@name="error_number"]/value/text())[1]', 'int'),
           e.x.value('(data[@name="state"]/value/text())[1]', 'int'),
           @partial, CONVERT(nvarchar(128), SERVERPROPERTY('ServerName'))
    FROM @snapshot.nodes('/RingBufferTarget/event') AS e(x)
    WHERE e.x.value('(@name)[1]', 'nvarchar(64)') IN (N'login', N'error_reported')
) AS records
ORDER BY seq, timestamp_utc;
'@
}

function New-TriageXePlan {
    param($Config, [string]$SessionName = '')
    Assert-TriageSettings $Config
    if (!$SessionName) { $SessionName = 'SccmTriage_' + [guid]::NewGuid().ToString('N').Substring(0,16) }
    if ($SessionName -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') { throw 'Invalid SQL capture name.' }
    $id = $SessionName
    $tag = 'SCCM SQL Triage ' + $id.Substring(11,8)
    $seconds = [int]$Config.XeSeconds
    $duration = [timespan]::FromSeconds($seconds).ToString('hh\:mm\:ss')
    $filter = ''
    $scope = 'Server-wide login and selected error metadata'
    if (!$Config.XeAllHosts) {
        $hosts = @($Config.SiteServer)
        if ($Config.Focus -in 'Site server HA','All areas' -and $Config.PeerSite) { $hosts += $Config.PeerSite }
        $names = @(@(foreach ($entry in $hosts) { $entry; Get-TriageHostKey $entry }) | Sort-Object -Unique)
        $tests = foreach ($name in $names) {
            if ($name -notmatch '\A[a-zA-Z0-9_.-]+\z') { throw 'Check the server names before creating a capture.' }
            "([sqlserver].[client_hostname]=N'$name')"
        }
        $filter = ' WHERE (' + ($tests -join ' OR ') + " OR ([sqlserver].[client_app_name]=N'$tag'))"
        $scope = "Client host filter for login and error events / $($names -join ', ')"
    }
    $actions = 'ACTION(sqlserver.client_hostname,sqlserver.client_app_name,sqlserver.server_principal_name,sqlserver.nt_username)'
    $errorTest = '([error_number]=(18456) OR [error_number]=(18452) OR [error_number]=(18470) OR [error_number]=(4060) OR [error_number]=(4064))'
    $errorFilter = if ($filter) { "$filter AND $errorTest" } else { " WHERE $errorTest" }
    $events = @"
 ON SERVER
ADD EVENT sqlserver.login(SET collect_options_text=(0) $actions$filter),
ADD EVENT sqlserver.error_reported($actions$errorFilter)
ADD TARGET package0.ring_buffer(SET max_memory=(1024), max_events_limit=(1000))
WITH (MAX_MEMORY=2048 KB, MAX_DISPATCH_LATENCY=1 SECONDS, EVENT_RETENTION_MODE=ALLOW_SINGLE_EVENT_LOSS, STARTUP_STATE=OFF
"@
    $events = $events.Replace("'","''")
    $cleanup = @"
-- DBA recovery only, on the same SQL instance. Verify this exact session before removal.
USE [master];
DECLARE @session sysname = N'$id';
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = @session)
BEGIN
    DECLARE @drop nvarchar(400) = CONCAT(N'DROP EVENT SESSION ', QUOTENAME(@session), N' ON SERVER;');
    EXEC sys.sp_executesql @drop;
END;
"@
    $read = Get-TriageXeReadQuery
    $project = Get-TriageXeProjection
    $batch = @"
-- Review the receiver and run this batch in the GUI or in one SSMS window.
-- Tool control $tag is also included in a filtered capture.
-- $scope. Window $seconds seconds. No login-name predicate.
-- Memory only. Errors can include sensitive messages in memory. Output omits messages and SQL text.
-- Save the result grid WITH headers as UTF-8 SqlLogins.csv. Keep the export private.
-- Keep this connection open. Cancellation or disconnection can leave the session running.
-- If interrupted, review and run the matching cleanup script on this same instance.
USE [master];
SET NOCOUNT ON;
DECLARE @session sysname = N'$id', @created bit = 0, @sql nvarchar(max);
DECLARE @owned int, @started datetime, @handle varbinary(8);
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = @session)
    THROW 50001, 'Session name already in use. Generate a new plan.', 1;
BEGIN TRY
    SET @sql = CONCAT(N'CREATE EVENT SESSION ', QUOTENAME(@session), N'$events',
        CASE WHEN TRY_CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) >= 17 THEN N', MAX_DURATION=$($seconds + 60) SECONDS' ELSE N'' END, N');');
    EXEC sys.sp_executesql @sql;
    SET @created = 1;
    SELECT @owned = event_session_id FROM sys.server_event_sessions WHERE name = @session;
    SET @sql = CONCAT(N'ALTER EVENT SESSION ', QUOTENAME(@session), N' ON SERVER STATE=START;');
    EXEC sys.sp_executesql @sql;
    SELECT @started = create_time, @handle = address FROM sys.dm_xe_sessions WHERE name = @session;
    IF @owned IS NULL OR @started IS NULL OR @handle IS NULL THROW 50003, 'Could not verify capture ownership.', 1;
    -- One acknowledgement for the desktop timer. SSMS receives just the final grid.
    IF APP_NAME() = N'SCCM XE Capture'
        SELECT @session AS capture_name, @owned AS capture_id, @started AS capture_started,
               CONVERT(varchar(18), @handle, 1) AS capture_handle, SYSUTCDATETIME() AS sql_utc;
    RAISERROR(N'Capture started. Run the control now, then observe the site retry.', 10, 1) WITH NOWAIT;
    WAITFOR DELAY '$duration';

    IF NOT EXISTS (SELECT 1 FROM sys.server_event_sessions AS e JOIN sys.dm_xe_sessions AS d ON d.name = e.name
                   WHERE e.name = @session AND e.event_session_id = @owned AND d.address = @handle
                     AND d.create_time BETWEEN DATEADD(second,-1,@started) AND DATEADD(second,1,@started))
        THROW 50004, 'The running session changed. Review it on this instance.', 1;
$read
    SET @sql = CONCAT(N'DROP EVENT SESSION ', QUOTENAME(@session), N' ON SERVER;');
    EXEC sys.sp_executesql @sql;
    SET @created = 0;

$project
END TRY
BEGIN CATCH
    IF @created = 1 AND EXISTS (SELECT 1 FROM sys.server_event_sessions AS e LEFT JOIN sys.dm_xe_sessions AS d ON d.name = e.name
                               WHERE e.name = @session AND e.event_session_id = @owned AND (@started IS NULL OR
                                     (d.address = @handle AND d.create_time BETWEEN DATEADD(second,-1,@started) AND DATEADD(second,1,@started))))
    BEGIN
        SET @sql = CONCAT(N'DROP EVENT SESSION ', QUOTENAME(@session), N' ON SERVER;');
        EXEC sys.sp_executesql @sql;
    END;
    THROW;
END CATCH;
"@
    [pscustomobject]@{ Name = $id; Seconds = $seconds; Scope = $scope; Batch = $batch; Cleanup = $cleanup; Tag = $tag }
}

function Export-TriageXePlan {
    param($Plan)
    if (!$Plan -or $Plan.Name -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') { throw 'Generate a capture plan first.' }
    $folder = [IO.Path]::Combine((Get-TriagePaths).Output,$Plan.Name)
    if ([IO.Directory]::Exists($folder)) { throw 'This plan was already saved. Choose New session to generate a distinct pair.' }
    [void][IO.Directory]::CreateDirectory($folder)
    Write-TriageFile ([IO.Path]::Combine($folder,'Capture.sql')) $Plan.Batch
    Write-TriageFile ([IO.Path]::Combine($folder,'Cleanup.sql')) $Plan.Cleanup
    return $folder
}

function Read-TriageXeSession {
    param($Context,[string]$SessionName)
    if ($SessionName -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') { throw 'Enter the session name generated for this tool.' }
    $cfg = $Context.Config
    if (!$cfg.TestLogin -or !$cfg.SqlHost) { throw 'Set the SQL host and enable the Windows SQL login in Settings first.' }
    $connection = $command = $reader = $null
    $rows = [Collections.Generic.List[object]]::new()
    try {
        $connection = New-TriageConnection $cfg 'master' 'SCCM XE Viewer'
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = (Get-TriageXeReadQuery) + [Environment]::NewLine + (Get-TriageXeProjection)
        $command.CommandTimeout = $cfg.Timeout
        $command.Parameters.Add('@session',[Data.SqlDbType]::NVarChar,128).Value = $SessionName
        $reader = $command.ExecuteReader()
        while ($reader.Read() -and $rows.Count -lt ($cfg.EventLimit + 2)) {
            $record = [ordered]@{}
            for ($i=0; $i -lt $reader.FieldCount; $i++) {
                if (!$reader.IsDBNull($i)) { $record[$reader.GetName($i)] = [string]$reader.GetValue($i) }
            }
            $rows.Add([pscustomobject]$record)
        }
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($command) { $command.Dispose() }
        if ($connection) { $connection.Dispose() }
    }
    $Context.Run.Inputs += @("Running XE session / $SessionName")
    [pscustomobject]@{ Rows = $rows.ToArray(); Partial = $rows.Count -gt ($cfg.EventLimit + 1); Source = 'SQL/XE' }
}

function Invoke-TriageCaptureReview {
    param($Config,$Progress,[string]$SessionName,[string]$Path)
    $cfg = $Config.PSObject.Copy()
    if ($cfg.Focus -notin 'Site server HA','Site and SQL','All areas') { $cfg.Focus = 'Site and SQL' }
    $cfg.TraceScope = 'Unspecified'
    if ($SessionName) {
        $cfg.Center = ''
        $cfg.Hours = 1
    }
    $ctx = New-TriageContext $cfg Capture $Progress
    try {
        if ($SessionName) {
            Set-TriageProgress $ctx 20 'Reading login metadata from the running session using your Windows identity'
            $sample = Read-TriageXeSession $ctx $SessionName
        } else {
            if (!$Path -or [IO.Path]::GetExtension($Path) -ne '.csv') { throw 'Choose a UTF-8 CSV with a header row.' }
            Set-TriageProgress $ctx 20 'Reviewing the selected login export offline'
            $ctx.Config.CsvFolder = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
            $sample = Read-TriageCsvSample $ctx ([IO.Path]::GetFileName($Path))
            if (!$sample) { throw 'Could not read the selected CSV file.' }
        }
        Set-TriageProgress $ctx 65 'Separating tool probes, service activity and coverage gaps'
        Read-TriageLoginCsv $ctx $sample
        Complete-TriageRun $ctx
    } catch {
        Write-TriageLog $ctx Normal "Extended Events review failed. $($_.Exception.Message)"
        throw
    }
}
