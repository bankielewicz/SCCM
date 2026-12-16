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
