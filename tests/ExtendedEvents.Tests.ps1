BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
}
Describe 'SQL Extended Events review' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        Mock Get-TriageRegistryValue { '' }
        $cfg = Get-TriageDefaults
        $cfg.SiteServer = 'site.example.test'
        $cfg.PeerSite = 'peer.example.test'
        $cfg.SqlHost = 'sql.example.test'
        $cfg.SiteZone = $cfg.SqlZone = 'UTC'
        $cfg.Center = '2025-01-02 12:00:00'
        $cfg.LogLevel = 'Off'
        $cfg.Focus = 'Site server HA'
        $script:Config = $cfg
    }
    It 'creates separate DBA files for the same session without opening any SQL connection' {
        Mock New-TriageConnection { throw 'Should not connect' }
        $plan = New-TriageXePlan $script:Config
        $folder = Export-TriageXePlan $plan
        $plan.Name | Should -Match '^SccmTriage_[a-f0-9]{16}$'
        $plan.Batch | Should -Match 'client_hostname.*peer\.example\.test'
        $plan.Batch | Should -Match 'sqlserver\.login'
        $plan.Batch | Should -Match 'sqlserver\.error_reported'
        $plan.Batch | Should -Match 'WAITFOR DELAY ''00:02:00'''
        $plan.Batch | Should -Match 'max_memory=\(1024\)'
        $plan.Batch | Should -Match 'MAX_DURATION=180'
        $plan.Batch | Should -Match 'STARTUP_STATE=OFF'
        $plan.Batch | Should -Not -Match 'sqlserver.sql_text|event_file|ALTER LOGIN|GRANT |DROP LOGIN'
        $plan.Batch | Should -Match 'QUOTENAME\(@session\)'
        $plan.Cleanup | Should -Match $plan.Name
        $plan.Cleanup | Should -Match 'IF EXISTS'
        [IO.File]::ReadAllText((Join-Path $folder 'Cleanup.sql')) | Should -BeExactly $plan.Cleanup
        [IO.File]::ReadAllText((Join-Path $folder 'Capture.sql')) | Should -BeExactly $plan.Batch
        Split-Path $folder | Should -Be (Get-TriagePaths).Output
        { Export-TriageXePlan $plan } | Should -Throw
        Should -Invoke New-TriageConnection -Times 0
    }
    It 'includes all clients only on opt-in, with a bounded duration and no account predicate' {
        $script:Config.XeAllHosts = $true
        $script:Config.XeSeconds = 30
        $plan = New-TriageXePlan $script:Config
        $plan.Batch | Should -Not -Match 'client_hostname\]='
        $plan.Batch | Should -Match "WAITFOR DELAY '00:00:30'"
        $script:Config.XeSeconds = 301
        { New-TriageXePlan $script:Config } | Should -Throw
        $script:Config.XeSeconds = 120
        $script:Config.SiteServer = "invalid'host"
        { New-TriageXePlan $script:Config } | Should -Throw
    }
    It 'rejects arbitrary sessions and disabled login tests before connecting' {
        Mock New-TriageConnection { throw 'Should not connect' }
        $ctx = New-TriageContext $script:Config Capture $null
        { Read-TriageXeSession $ctx 'system_health' } | Should -Throw
        { Read-TriageXeSession $ctx 'SccmTriage_0000000000000000 ]' } | Should -Throw
        $ctx.Config.TestLogin = $false
        { Read-TriageXeSession $ctx 'SccmTriage_0000000000000000' } | Should -Throw
        Should -Invoke New-TriageConnection -Times 0
        $query = (Get-TriageXeReadQuery) + (Get-TriageXeProjection)
        $query | Should -Match 's.name = @session'
        $query | Should -Not -Match 'DROP EVENT|ALTER EVENT|CREATE EVENT|sp_executesql|sql_text'
    }
    It 'reports dropped events, retains the control, excludes the reader login and separates catalog errors' {
        $path = Join-Path $script:TriageHome 'reviewed.csv'
        [IO.File]::WriteAllText($path,@'
timestamp_utc,event_name,client_hostname,server_principal_name,client_app_name,error_number,error_state,capture_partial,receiving_instance
2025-01-02T12:02:00Z,capture_summary,,,,,,1,instance.example.test
2025-01-02T12:00:01Z,login,site,,SCCM SQL Triage 00aabb99,,,1,instance.example.test
2025-01-02T12:00:02Z,login,site,,SCCM XE Viewer,,,1,instance.example.test
2025-01-02T12:00:03Z,error_reported,site,,client,4060,2,1,instance.example.test
2025-01-02T12:00:04Z,error_reported,NULL,,client,18456,11,1,instance.example.test
'@)
        Mock New-TriageConnection { throw 'Unexpected connection for an export' }
        $existing = [pscustomobject]@{ ProbeTag = 'SCCM SQL Triage 00aabb99' }
        $result = Invoke-TriageOperation $script:Config OpenXe @{} $existing $path
        $run = Read-TriageSnapshot $result.Snapshot
        $run.Mode | Should -Be 'Capture'
        $run.Topology.Trace.Selected | Should -Be 1
        $run.Topology.Trace.Site | Should -Be 1
        $run.Topology.Trace.Unattributed | Should -Be 1
        $run.RespondingInstance | Should -Be 'instance.example.test'
        ($run.Checks | Where-Object Id -eq 'XeTarget').Status | Should -Be Warning
        $run.Records.Count | Should -Be 2
        $run.Records.Signal | Should -Contain 'Probe observed'
        $run.Records.Signal | Should -Contain 'Database access'
        $run.Analysis.Whys.Count | Should -Be 5
        [IO.File]::ReadAllText((Export-TriageReport $run Off)) | Should -Match 'SQL Extended Events'
        $support = New-TriageSupportPreview $run
        $support.Text | Should -Not -Match 'example.test|00aabb99'
        ($support.Files['support-evidence.json'] | ConvertFrom-Json).LoginEvents.Selected | Should -Be 1
        Should -Invoke New-TriageConnection -Times 0
    }
    It 'keeps empty captures inconclusive' {
        $path = Join-Path $script:TriageHome 'empty.csv'
        [IO.File]::WriteAllText($path,"timestamp_utc,event_name,capture_partial`n2025-01-02T12:02:00Z,capture_summary,0")
        $r = (Invoke-TriageCaptureReview $script:Config $null -Path $path).Run
        $r.Analysis.Title | Should -Match 'No confirmed'
        $r.Topology.Trace.InWindow | Should -Be 0
        $r.Analysis.State | Should -Be Open
    }
    It 'keeps SQL identity verification separate from the GUI caller' {
        $script:Config.SiteServer = [Environment]::MachineName
        Mock Get-TriageService {
            $who = [Security.Principal.WindowsIdentity]::GetCurrent()
            try { [pscustomobject]@{ StartName=$who.Name } } finally { $who.Dispose() }
        }
        Mock Test-TriageTransport {}
        Mock Invoke-TriageSql {
            $Context.Run.SqlLogin = 'observed'
            Add-TriageCheck $Context Database 'Site database' Passed 'Observed login' '' SQL
        }
        $r = (Invoke-TriageEndpointRun $script:Config).Run
        $r.ServiceMatch | Should -BeTrue
        $r.SqlLogin | Should -Be 'observed'
        Should -Invoke Test-TriageTransport -Times 1 -Exactly
        Should -Invoke Invoke-TriageSql -Times 1 -Exactly
    }
}
