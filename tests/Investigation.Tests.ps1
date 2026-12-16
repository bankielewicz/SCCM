# Tests use reserved DNS names and temporary files. Live collectors are replaced with fixtures.
BeforeAll {
    $script:Project = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Project 'lib\Load.ps1')
    function New-ExampleRun {
        param([string]$Mode, [string]$Status)
        $ctx = New-TriageContext $script:Config $Mode $null
        $ctx.Run.Computer = 'site'
        $ctx.Run.ServiceAccount = 'LocalSystem'
        $ctx.Run.ServiceMatch = $Mode -eq 'Endpoint'
        $ctx.Run.Identity = $Mode
        $ctx.Run.RespondingInstance = 'sql.example'
        Add-TriageCheck $ctx Database 'Site database login' $Status 'Synthetic result' 'Verify with the owner.' SQL
        (Complete-TriageRun $ctx).Run
    }
}
Describe 'SCCM investigations' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        Mock Get-TriageRegistryValue { '' }
        $script:Config = Get-TriageDefaults
        $script:Config.SiteServer = 'site.example'
        $script:Config.SqlHost = 'sql.example'
        $script:Config.SiteCode = 'LAB'
        $script:Config.Database = 'CM_LAB'
        $script:Config.SiteZone = $script:Config.SqlZone = 'UTC'
        $script:Config.Center = '2025-01-02 12:00:00'
        $script:Config.LogLevel = 'Off'
        foreach ($folderSetting in 'SiteLogs','SetupLogs','SqlLogs','ClientLogs','ClientSetup','TaskLogs') { $script:Config.$folderSetting = $script:TriageHome }
    }

    It 'investigates <Area> using the appropriate files and actions' -ForEach @(
        @{ Area = 'Client health and policy'; Name = 'CcmMessaging.log'; Message = 'Failed to contact management point'; Signal = 'Client or MP' }
        @{ Area = 'Applications and content'; Name = 'AppDiscovery.log'; Message = '0x87D00324 installation failed'; Signal = 'Detection' }
        @{ Area = 'Applications and content'; Name = 'CAS.log'; Message = 'Failed to download content'; Signal = 'Content delivery' }
        @{ Area = 'Software updates'; Name = 'WUAHandler.log'; Message = 'Update scan failed 0x80244022'; Signal = 'Update scan' }
        @{ Area = 'OS deployment'; Name = 'smsts.log'; Message = 'Failed to run the action'; Signal = 'Task sequence' }
        @{ Area = 'Setup and servicing'; Name = 'ConfigMgrPrereq.log'; Message = 'Prerequisite failed'; Signal = 'Setup failure' }
        @{ Area = 'Site roles and replication'; Name = 'rcmctrl.log'; Message = 'Failed to replicate'; Signal = 'Replication' }
        @{ Area = 'All areas'; Name = 'PolicyAgent.log'; Message = 'Failed to retrieve policy'; Signal = 'Client or MP' }
    ) {
        $script:Config.Focus = $Area
        [IO.File]::WriteAllText((Join-Path $script:TriageHome $Name),"2025-01-02 12:01:01 $Message")
        $r = (Invoke-TriageRun $script:Config Files).Run
        $r.Records.Signal | Should -Contain $Signal
        $r.Analysis.Actions.Count | Should -BeGreaterThan 1
        $r.Analysis.Whys.Count | Should -Be 5
        $r.Analysis.Title | Should -Not -Match 'Site Component Manager could not connect'
    }

    It 'classifies <Reason> as <Category>' -ForEach @(
        @{Reason='18456 Login failed for user'; Category='Login rejected'}
        @{Reason='Cannot open database requested by login. 4060, 18456'; Category='Database access'}
        @{Reason='Cannot generate SSPI context'; Category='Windows authentication'}
        @{Reason='SSL Provider certificate not trusted'; Category='TLS or handshake'}
        @{Reason='SSL Provider: The target principal name is incorrect'; Category='TLS or handshake'}
        @{Reason='The target principal name is incorrect'; Category='Name mismatch'}
        @{Reason='No such host is known'; Category='Name resolution'}
        @{Reason='SQL -2 timeout expired'; Category='Transport or timeout'}
        @{Reason='SQL 229 permission denied'; Category='View access'}
    ) {
        (Get-TriageSqlError ([Exception]::new($Reason))).Category | Should -Be $Category
    }

    It 'uses encrypted Windows integrated connections without a certificate bypass or credentials' {
        $conn = New-TriageConnection $script:Config 'CM_LAB'
        try {
            $b = [Data.SqlClient.SqlConnectionStringBuilder]::new($conn.ConnectionString)
            $b.IntegratedSecurity | Should -BeTrue
            $b.Encrypt | Should -BeTrue
            $b.TrustServerCertificate | Should -BeFalse
            $b.UserID | Should -BeNullOrEmpty
            $b.Password | Should -BeNullOrEmpty
            $b.ConnectRetryCount | Should -Be 0
            $b.DataSource | Should -Be 'tcp:sql.example,1433'
            $b.InitialCatalog | Should -Be 'CM_LAB'
        } finally { $conn.Dispose() }
    }

    It 'separates unavailable SQL log permission from database login' {
        $ctx = New-TriageContext $script:Config Live $null
        $fake = [pscustomobject]@{}
        $fake | Add-Member -MemberType ScriptMethod -Name CreateCommand -Value {
            $cmd = [pscustomobject]@{ CommandTimeout=0; CommandText=''; Parameters=[Data.SqlClient.SqlCommand]::new().Parameters }
            $cmd | Add-Member -MemberType ScriptMethod -Name ExecuteReader -Value { throw 'No error log permission' }
            $cmd | Add-Member -MemberType ScriptMethod -Name Dispose -Value { return }
            $cmd
        }
        Read-TriageSqlLog $ctx $fake
        $ctx.Checks.Count | Should -Be 1
        $ctx.Checks[0].Status | Should -Be 'Unknown'
        $ctx.Checks[0].Detail | Should -Match 'No error log permission'
    }

    It 'streams the sp_readerrorlog row shape and preserves state, reason and archive reference' {
        $ctx = New-TriageContext $script:Config Live $null
        $fake = [pscustomobject]@{}
        $fake | Add-Member -MemberType ScriptMethod -Name CreateCommand -Value {
            $cmd = [pscustomobject]@{ CommandTimeout=0; CommandText=''; Parameters=[Data.SqlClient.SqlCommand]::new().Parameters }
            $cmd | Add-Member -MemberType ScriptMethod -Name ExecuteReader -Value {
                if ($this.CommandText -notmatch 'sys.sp_readerrorlog') { throw 'Unexpected statement' }
                $dt = [Data.DataTable]::new()
                $null = $dt.Columns.Add('LogDate',[datetime])
                $null = $dt.Columns.Add('ProcessInfo',[string])
                $null = $dt.Columns.Add('Text',[string])
                if ($this.Parameters['@archive'].Value -eq 1) {
                    $null = $dt.Rows.Add([datetime]'2025-01-02T12:01:10','Logon','Error: 18456, Severity: 14, State: 38.')
                    $null = $dt.Rows.Add([datetime]'2025-01-02T12:01:10','Logon','Login failed for user. Reason: Failed to open the explicitly specified database.')
                    $null = $dt.Rows.Add([datetime]'2025-01-02T12:55:00','Logon','Error: 18456 outside time window')
                }
                return ,$dt.CreateDataReader()
            }
            $cmd | Add-Member -MemberType ScriptMethod -Name Dispose -Value { return }
            $cmd
        }
        Read-TriageSqlLog $ctx $fake
        $ctx.Records.Count | Should -Be 2
        $ctx.Records[0].Source | Should -Be 'SQL/ERRORLOG.1'
        $ctx.Records[0].Detail | Should -Match 'State: 38'
        $ctx.Records[1].Detail | Should -Match 'Reason'
    }

    It 'skips SQL and transport when the local service identity cannot be verified' {
        Mock Get-TriageService { return $null }
        Mock Test-TriageTransport { throw 'unexpected call' }
        Mock Invoke-TriageSql { throw 'unexpected call' }
        $run = (Invoke-TriageRun $script:Config Endpoint).Run
        $run.ServiceMatch | Should -BeFalse
        $run.Analysis.Title | Should -Match 'not performed'
        Should -Invoke Test-TriageTransport -Times 0 -Exactly
        Should -Invoke Invoke-TriageSql -Times 0 -Exactly
    }

    It 'only matches an equivalent local Windows identity' {
        $computer = [Environment]::MachineName
        Test-TriageServiceIdentity LocalSystem $computer 'S-1-5-18' '' | Should -BeTrue
        Test-TriageServiceIdentity LocalSystem $computer 'S-1-5-20' '' | Should -BeFalse
        Test-TriageServiceIdentity LocalSystem 'other.example' 'S-1-5-18' '' | Should -BeFalse
        Test-TriageServiceIdentity 'NT AUTHORITY\NetworkService' $computer 'S-1-5-20' '' | Should -BeTrue
    }

    It 'compares distinct accounts without overwriting evidence' {
        $a = New-ExampleRun 'Live' 'Passed'
        $b = New-ExampleRun 'Endpoint' 'Failed'
        $merged = Merge-TriageEndpoint $a $b $script:Config
        $merged.Run.Mode | Should -Be 'Comparison'
        $merged.Run.Analysis.Title | Should -Be 'User connected, endpoint check failed'
        $a.Mode | Should -Be 'Live'
        $a.Checks.Count | Should -Be 1
        $b.Mode | Should -Be 'Endpoint'
        (Read-TriageSnapshot $merged.Snapshot).Analysis.Whys.Count | Should -Be 5
    }

    It 'rejects comparison with a different <_>' -ForEach @('Target','Database','SiteCode','SqlInstance','Computer','RespondingInstance','ServiceAccount') {
        $field = $_
        $a = New-ExampleRun Live Passed
        $b = New-ExampleRun Endpoint Passed
        $b.$field = 'different'
        { Merge-TriageEndpoint $a $b $script:Config } | Should -Throw
    }

    It 'restricts exported endpoint settings to the target and excludes local identity and folders' {
        $path = Export-TriageEndpointSettings $script:Config
        $data = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        $data.PSObject.Properties.Name.Count | Should -Be 9
        $data.PSObject.Properties.Name | Should -Not -Contain 'Identity'
        $data.PSObject.Properties.Name | Should -Not -Contain 'SiteLogs'
        (Get-TriageEndpointConfig).SqlHost | Should -BeNullOrEmpty
        [IO.File]::Copy($path,(Join-Path $script:TriageHome 'endpoint-target.json'))
        (Get-TriageEndpointConfig).SqlHost | Should -Be 'sql.example'
    }

    It 'removes common sensitive fields and encodes HTML in untrusted text' {
        $line = '2025-01-02 12:00:01 Failed to connect to the SQL Server, connection type: SMS ACCESS. <b>example</b> Password="do not retain";other=field'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome 'sitecomp.log'),$line)
        $script:Config.LogLevel = 'Debug'
        $result = Invoke-TriageRun $script:Config Files
        $report = Export-TriageReport $result.Run Debug
        $html = [IO.File]::ReadAllText($report)
        $html | Should -Match '&lt;b&gt;example&lt;/b&gt;'
        $html | Should -Not -Match '<b>example</b>'
        $html | Should -Match 'Content-Security-Policy'
        foreach ($file in $result.Snapshot,$result.LogFile,$report) {
            [IO.File]::ReadAllText($file) | Should -Not -Match 'do not retain'
        }
        Protect-TriageText 'Authorization: Bearer fake-content' | Should -Not -Match 'fake-content'
    }

    It 'rejects invalid snapshot paths and resets untrusted guidance on import' {
        { Get-TriagePaths '..\outside' } | Should -Throw
        $result = Invoke-TriageRun $script:Config Example
        $result.Run.Analysis.Title = 'Imported title'
        $copy = Join-Path $script:TriageHome 'copy.json'
        Write-TriageFile $copy ($result.Run | ConvertTo-Json -Depth 12)
        (Read-TriageSnapshot $copy).Analysis.Title | Should -Not -Be 'Imported title'
        [IO.File]::WriteAllText($copy,'{}')
        { Read-TriageSnapshot $copy } | Should -Throw
    }

    It 'does not claim a SQL connection failure when only a site read retry is known' {
        $line = '2025-01-02 12:00:09 CSiteControlEx::GetSCF: Failed to read site information from database, retry in 5 seconds'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome 'sitecomp.log'),$line)
        $analysis = (Invoke-TriageRun $script:Config Files).Run.Analysis
        $analysis.Title | Should -Match 'could not read site information'
        $analysis.Whys[0].Answer | Should -Match 'does not establish'
        $analysis.Whys[1].Answer | Should -Match 'five seconds'
        $analysis.Whys[2].State | Should -Be 'Open'
        $analysis.Whys[2].Question | Should -Be 'Did SQL accept the connection?'
    }

    It 'prioritizes stopped service warnings and keeps the existing recovery advice' {
        $ctx = New-TriageContext $script:Config Live $null
        Add-TriageCheck $ctx Status 'Required service' Warning 'Stopped' 'Check service events.' Service
        $analysis = (Complete-TriageRun $ctx).Run.Analysis
        $analysis.Title | Should -Match 'Required service'
        $analysis.Actions.Detail | Should -Contain 'Check service events.'
        $analysis.Actions[-1].Title | Should -Be 'Prove recovery'
    }

    It 'uses a client-specific recovery test in an all areas review with a policy error' {
        $script:Config.Focus = 'All areas'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome 'PolicyAgent.log'),'2025-01-02 12:00:11 Failed to retrieve policy')
        $analysis = (Invoke-TriageRun $script:Config Files).Run.Analysis
        $analysis.Actions[-1].Detail | Should -Match 'policy revision'
    }

    It 'keeps unrelated update events out of the site SQL profile' {
        $ctx = New-TriageContext $script:Config Live $null
        Mock Get-WinEvent {
            [pscustomobject]@{ Id=20; RecordId=1; ProviderName='Microsoft-Windows-WindowsUpdateClient'; TimeCreated=[datetime]'2025-01-02T12:00:01Z'; Message='Update failed' }
            [pscustomobject]@{ Id=18456; RecordId=2; ProviderName='MSSQLSERVER'; TimeCreated=[datetime]'2025-01-02T12:00:02Z'; Message='Login failed for user' }
        }
        Read-TriageEventLog $ctx 'localhost' 'Application' 'test/Application' ''
        $ctx.Records.Count | Should -Be 1
        $ctx.Records[0].Reference | Should -Match '18456'
    }
}
