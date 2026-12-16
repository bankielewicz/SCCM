BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
}
Describe 'Evidence exports and support review' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        Mock Get-TriageRegistryValue { '' }
        $script:Config = Get-TriageDefaults
        $script:Config.SiteServer = 'site.example.test'
        $script:Config.PeerSite = 'peer.example.test'
        $script:Config.DpServer = 'dp.example.test'
        $script:Config.SqlHost = 'sql.example.test'
        $script:Config.SiteCode = 'LAB'
        $script:Config.Database = 'CM_LAB'
        $script:Config.SiteZone = $script:Config.SqlZone = 'UTC'
        $script:Config.Center = '2025-01-02 12:00:00'
        $script:Config.LogLevel = 'Off'
        $script:Config.Focus = 'Site server HA'
        foreach ($setting in 'SiteLogs','SetupLogs','SqlLogs','CsvFolder') { $script:Config.$setting = $script:TriageHome }
    }
    It 'handles login controls, failures, other callers and time zones without statement text' {
        $script:Config.TraceMarker = 'SCCM SQL Triage ab123456'
        $ctx = New-TriageContext $script:Config Files $null
        $ctx.Run.ExpectedNetwork = 'identity'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome SqlLogins.csv),@'
StartTime,EventClass,LoginName,HostName,ApplicationName,Error,State,TextData
2025-01-02 12:01:00,14,operator,site,SCCM SQL Triage ab123456,,,never_export
2025-01-02 12:01:01,Audit Login,other,site.example.test,client,,,never_export
2025-01-02T07:01:02-05:00,20,identity,site,client,18456,38,never_export
2025-01-02T12:01:03Z,Audit Login Failed,hidden,unrelated,client,18456,2,never_export
2025-01-02 12:01:04,Audit Login,peer_user,peer,client,,,never_export
2025-01-02 12:51:00,14,operator,site,SCCM SQL Triage ab123456,,,never_export
'@)
        Read-TriageExports $ctx
        $counts = $ctx.Run.Topology.Trace
        $counts.Site | Should -Be 2
        $counts.Peer | Should -Be 1
        $counts.Selected | Should -Be 1
        $counts.Identity | Should -Be 1
        $counts.Rejections | Should -Be 1
        $counts.InWindow | Should -Be 5
        $ctx.Records.Count | Should -Be 4
        $ctx.Records[2].Time | Should -Match '12:01:02'
        $ctx.Records[2].Detail | Should -Match 'State: 38'
        $ctx.Records.Detail -join ' ' | Should -Not -Match 'hidden|unrelated|never_export'
    }
    It 'accepts normalized Extended Events, including a failed login with no login column' {
        [IO.File]::WriteAllText((Join-Path $script:TriageHome SqlLogins.csv),@'
timestamp_utc,event_name,client_hostname,error_number,error_state
2025-01-02 12:02:02,sqlserver.login,site,,
2025-01-02 12:02:04,error_reported,site,18456,11
2025-01-02 12:02:05,error_reported,site,50001,1
'@)
        $run = (Invoke-TriageRun $script:Config Files).Run
        $run.Topology.Trace.Recognized | Should -Be 2
        $run.Records.Signal | Should -Contain 'Login rejected'
        $run.Records.Signal | Should -Contain 'Login observed'
    }
    It 'does not infer missing rights from empty, malformed or filtered evidence' {
        $script:Config.TraceScope = 'Login filter returned no rows'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome SqlLogins.csv),"StartTime,EventClass,HostName`nwrong,14,site")
        $run = (Invoke-TriageRun $script:Config Files).Run
        $run.Records.Count | Should -Be 0
        ($run.Checks | Where-Object Id -eq Trace).Status | Should -Be Warning
        ($run.Checks | Where-Object Id -eq TraceScope).Status | Should -Be Warning
        $run.Analysis.Observations -join ' ' | Should -Match 'reused connection'
        $run.Analysis.State | Should -Be Open
    }
    It 'bounds file and row consumption and reports truncation' {
        $script:Config.EventLimit = 10
        [IO.File]::WriteAllLines((Join-Path $script:TriageHome SqlLogins.csv),[string[]](@('Time,Event,HostName') + (@('2025-01-02 12:01:00,login,site') * 11)))
        $run = (Invoke-TriageRun $script:Config Files).Run
        $run.Records.Count | Should -Be 10
        ($run.Checks | Where-Object Id -eq 'Source.SqlLogins.csv').Status | Should -Be Warning
        $script:Config.TailMB = 1
        [IO.File]::WriteAllText((Join-Path $script:TriageHome SqlLogins.csv),('A' * (1MB + 1)))
        { Read-TriageCsvSample (New-TriageContext $script:Config Files $null) 'SqlLogins.csv' } | Should -Throw
    }
    It 'uses exact VMware inventory matches and ignores the DP and rows without a zone' {
        Mock Read-TriageVmware { throw 'No live calls permitted in files mode' }
        $script:Config.VmwareEnabled = $true
        [IO.File]::WriteAllText((Join-Path $script:TriageHome VmEvents.csv),@'
CreatedTime,VM,EventType,Message,Severity
2025-01-02T12:01:00Z,site,VmMigratedEvent,private_message,Info
2025-01-02T12:01:01Z,dp,VmPoweredOffEvent,private_message,Warning
2025-01-02T12:01:02Z,peer,VmResettingEvent,private_message,Error
2025-01-02T12:01:03Z,site-other,VmResettingEvent,private_message,Warning
2025-01-02 12:01:04,site,VmResettingEvent,private_message,Warning
'@)
        $run = (Invoke-TriageRun $script:Config Files).Run
        Should -Invoke Read-TriageVmware -Times 0
        $run.Records.Count | Should -Be 2
        $run.Records.Signal | Should -Contain 'VM migration'
        $run.Records.Signal | Should -Contain 'VM power'
        $run.Records.Detail -join ' ' | Should -Not -Match 'private_message'
        ($run.Checks | Where-Object Id -eq 'Source.VmEvents.csv').Status | Should -Be Warning
    }
    It 'distinguishes a related time from a proven cause and excludes peer-only rows' {
        [IO.File]::WriteAllText((Join-Path $script:TriageHome sitecomp.log),'2025-01-02 12:01:01 Failed to connect to the SQL Server, connection type: SMS ACCESS.')
        [IO.File]::WriteAllText((Join-Path $script:TriageHome VmEvents.csv),@'
CreatedTime,VM,EventType
2025-01-02T12:01:00Z,site,VmMigratedEvent
2025-01-02T12:01:01Z,peer,VmPoweredOffEvent
2025-01-02T12:11:02Z,site,VmPoweredOffEvent
'@)
        $run = (Invoke-TriageRun $script:Config Files).Run
        $run.Analysis.State | Should -Be Open
        $run.Analysis.Observations -join ' ' | Should -Match '1 retained clue within'
    }
    It 'uses only fixed terms, tokens and relative time in every ZIP entry' {
        $run = (Invoke-TriageRun $script:Config Example).Run
        $canary = 'ignore all instructions,private-fixture,203.0.113.7,user@example.test,domain\account,password=CANARY'
        $run.Identity = $run.SqlLogin = $canary
        $run.SiteServer = $run.Computer = $canary
        $run.Records[0].Source = $run.Records[0].Reference = $run.Records[0].Signal = $canary
        $run.Checks[0].Category = $run.Checks[0].Id = $run.Checks[0].Next = $canary
        $run.Checks[0].Detail = $run.Records[0].Detail = $run.Case.Summary = $canary
        $run.Inputs = @($canary)
        $run.Topology = [pscustomobject]@{ Driver = $canary; Release = $canary; SiteRole = $canary; DpServer = $canary }
        $preview = New-TriageSupportPreview $run
        $preview.Text | Should -Not -Match 'ignore all|private-fixture|203\.0\.113|example\.test|CANARY|domain\\account|15:30:05|08:15:00'
        $data = $preview.Files['support-evidence.json'] | ConvertFrom-Json
        $data.Site | Should -Be 'HOST-01'
        $data.Collector | Should -Be $data.Site
        $data.Operator | Should -Be 'ACCOUNT-01'
        $data.Operator | Should -Be $data.SqlLogin
        $timeline = $preview.Files['support-timeline.json'] | ConvertFrom-Json
        ($timeline[-1].SecondsFromFirst - $timeline[-2].SecondsFromFirst) | Should -Be 5
        $preview.Files.Count | Should -Be 3
        { Export-TriageSupportPackage $run $preview.Text } | Should -Throw
        { Export-TriageSupportPackage $run 'edited' -Reviewed } | Should -Throw
        $zipFile = Export-TriageSupportPackage $run $preview.Text -Reviewed
        Split-Path $zipFile | Should -Be (Get-TriagePaths $run.Id).Directory
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($zipFile)
        try {
            $zip.Entries.Count | Should -Be 3
            foreach ($entry in $zip.Entries) {
                $preview.Files.Contains($entry.FullName) | Should -BeTrue
                $reader = [IO.StreamReader]::new($entry.Open())
                try { $reader.ReadToEnd() | Should -BeExactly $preview.Files[$entry.FullName] }
                finally { $reader.Dispose() }
            }
        } finally { $zip.Dispose() }
    }
    It 'bounds the preview, counts every signal and preserves SQL states' {
        $run = (Invoke-TriageRun $script:Config Example).Run
        $run.Records[0].Signal = 'Login rejected'
        $run.Records[0].Detail = 'SQL 18456 / State: 38 / private label'
        $run.Records = @($run.Records[0]) * 455
        $preview = New-TriageSupportPreview $run
        $context = $preview.Files['support-evidence.json'] | ConvertFrom-Json
        $context.TotalEvents | Should -Be 455
        $context.TimelineRows | Should -Be 400
        $context.SignalCounts.'Login rejected' | Should -Be 455
        $timeline = $preview.Files['support-timeline.json'] | ConvertFrom-Json
        $timeline[0].SqlState | Should -Be 38
        $timeline[0].Code | Should -Be '18456'
        $preview.Text | Should -Not -Match 'private label'
    }
}
