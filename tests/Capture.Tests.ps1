BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
}
Describe 'Explicit desktop SQL capture' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock Get-TriageRegistryValue { '' }
        Mock New-TriageConnection { throw 'Live connections are prohibited in this fixture.' }
        $cfg = Get-TriageDefaults
        $cfg.SqlHost = 'listener.example.test'
        $cfg.SiteServer = 'site.example.test'
        $cfg.PeerSite = 'peer.example.test'
        $cfg.SiteZone = $cfg.SqlZone = 'UTC'
        $cfg.Center = '2020-01-01 11:02:03'
        $cfg.LogLevel = 'Off'
        $cfg.Focus = 'Site server HA'
        $script:TestConfig = $cfg
        $script:Plan = New-TriageXePlan $cfg
        $script:Receiver = [pscustomobject]@{
            Target = Get-TriageTarget $cfg; Name=$script:Plan.Name; Ready=$true; Receiver='receiver.test'
            Node='node.test'; Login='fixture'; Address=''; Port=1433; Major='16'; VerifiedUtc=[datetime]::UtcNow
        }
    }
    It 'requires active approval and a recent check before any server changes' {
        { Start-TriageCapture $script:TestConfig $script:Plan $script:Receiver } | Should -Throw '*approve*'
        Start-TriageCapture $script:TestConfig $script:Plan $script:Receiver -Approved -WhatIf | Should -BeNullOrEmpty
        $script:Receiver.Ready = $false
        { Start-TriageCapture $script:TestConfig $script:Plan $script:Receiver -Approved } | Should -Throw '*verification*'
        $script:Receiver.Ready = $true
        $script:Receiver.VerifiedUtc = [datetime]::UtcNow.AddMinutes(-6)
        { Start-TriageCapture $script:TestConfig $script:Plan $script:Receiver -Approved } | Should -Throw '*expired*'
        Should -Invoke New-TriageConnection -Exactly -Times 0
    }
    It 'blocks a changed destination, server identity or scope and never executes supplied batch text' {
        foreach ($name in 'Target','Name','Receiver','Node','Address','Login','Port','Major') {
            $other = $script:Receiver.PSObject.Copy()
            $other.$name = 'different'
            { Assert-TriageXeReceiver $script:Receiver $other } | Should -Throw '*changed*'
        }
        foreach ($field in 'Batch','Cleanup','Tag','Name','Scope','Seconds') {
            $modified = $script:Plan.PSObject.Copy()
            $modified.$field = 'tampered'
            { Start-TriageCapture $script:TestConfig $modified $script:Receiver -Approved } | Should -Throw
        }
        $script:TestConfig.XeAllHosts = $true
        { Start-TriageCapture $script:TestConfig $script:Plan $script:Receiver -Approved } | Should -Throw '*changed*'
        Should -Invoke New-TriageConnection -Exactly -Times 0
    }
    It 'keeps capture out of unrelated profiles, regular live checks and the service helper' {
        $cfg = $script:TestConfig
        $cfg.Focus = 'Distribution point'
        { Get-TriageXeReceiver $cfg $script:Plan } | Should -Throw
        $cfg.Focus = 'Site server HA'
        $cfg.TestLogin = $false
        { Get-TriageXeReceiver $cfg $script:Plan } | Should -Throw
        (Get-Command Invoke-TriageRun).Definition | Should -Not -Match 'Start-TriageCapture'
        (Get-Command Invoke-TriageOperation).Definition | Should -Not -Match 'Start-TriageCapture'
        [IO.File]::ReadAllText((Join-Path (Split-Path $PSScriptRoot) 'Invoke-SccmEndpointCheck.ps1')) | Should -Not -Match 'CREATE EVENT SESSION|Start-TriageCapture|Connect-VIServer'
        Should -Invoke New-TriageConnection -Exactly -Times 0
    }
    It 'includes only the tagged control in addition to selected hosts and verifies ownership before removal' {
        $script:Plan.Tag | Should -Match '^SCCM SQL Triage [a-f0-9]{8}$'
        $script:Plan.Batch | Should -Match ([regex]::Escape($script:Plan.Tag))
        $script:Plan.Batch | Should -Match 'APP_NAME\(\)'
        $script:Plan.Batch | Should -Match 'event_session_id = @owned'
        $script:Plan.Batch | Should -Match 'address = @handle'
        $script:Plan.Batch | Should -Not -Match 'sql_text|sql_statement|sql_batch|GRANT |ALTER LOGIN'
        $cmd = (Get-Command Confirm-TriageCaptureClosed).Definition
        $cmd | Should -Match 'ORIGINAL_LOGIN\(\) <> @caller'
        $cmd | Should -Match 'de.address = TRY_CONVERT'
        $cmd | Should -Match 'event_session_id = @owned'
        $cmd | Should -Match 'QUOTENAME\(@session\)'
        $other = [pscustomobject]@{ Context = @{ Config = $script:TestConfig }; Plan = @{ Name='unrelated' } }
        Confirm-TriageCaptureClosed $other | Should -BeFalse
        Should -Invoke New-TriageConnection -Exactly -Times 0
    }
    It 'sends cancel only after receipt and only once' {
        $cmd = [pscustomobject]@{ Calls=0 }
        $cmd | Add-Member ScriptMethod Cancel { $this.Calls++ }
        $state = [pscustomobject]@{ Phase='Starting'; Cancel=$false; SessionId=0; Pending=@{ IsCompleted=$false }; SentCancel=$false; Command=$cmd }
        Stop-TriageCapture $state
        $state.Cancel | Should -BeTrue
        $cmd.Calls | Should -Be 0
        $state.SessionId = 2
        $state.Phase = 'Running'
        Stop-TriageCapture $state
        Stop-TriageCapture $state
        $cmd.Calls | Should -Be 1
    }
    It 'uses SQL UTC, writes a private CSV and warns if the control did not reach the event buffer' {
        $cfg = $script:TestConfig
        $ctx = New-TriageContext $cfg Capture $null
        $folder = Export-TriageXePlan $script:Plan
        $cap = [pscustomobject]@{
            Context=$ctx; Plan=$script:Plan; Verified=$script:Receiver; Control=$true; Folder=$folder
            SqlUtc=[datetime]::new(2025,1,2,12,0,0,[DateTimeKind]::Utc)
        }
        $rows = @(
            [pscustomobject]@{timestamp_utc='2025-01-02T12:00:31Z'; event_name='capture_summary'; receiving_instance='receiver.test'; capture_partial='False'; client_hostname=''; client_app_name=''}
            [pscustomobject]@{timestamp_utc='2025-01-02T12:00:03Z'; event_name='login'; receiving_instance='receiver.test'; capture_partial='False'; client_hostname='site'; client_app_name='client'}
        )
        $result = Save-TriageCaptureResult $cap $rows
        $run = Read-TriageSnapshot $result.Snapshot
        $run.Window | Should -Match 'SQL UTC'
        $run.Topology.Trace.Site | Should -Be 1
        $run.Checks.Id | Should -Contain XeMarker
        $run.Analysis.Title | Should -Match 'control login is missing'
        $run.Analysis.Summary | Should -Match 'inconclusive'
        $run.Checks.Id | Should -Contain XeLifecycle
        (Import-Csv -LiteralPath (Join-Path $folder 'SqlLogins.csv')).Count | Should -Be 2
        $rows[0].receiving_instance = 'elsewhere'
        { Save-TriageCaptureResult $cap $rows } | Should -Throw '*receiver*'
    }
    It 'distinguishes a tagged rejection from a successful login control' {
        $cfg = $script:TestConfig
        $cfg.TraceMarker = $script:Plan.Tag
        $cfg.Center = '2025-01-02 12:00:00'
        $ctx = New-TriageContext $cfg Capture $null
        $row = [pscustomobject]@{
            timestamp_utc='2025-01-02T12:00:05Z'; event_name='error_reported'
            error_number='18456'; client_hostname='desktop'; client_app_name=$script:Plan.Tag
        }
        Read-TriageLoginCsv $ctx @{ Rows=@($row); Partial=$false; Source='SQL/XE' }
        $ctx.Run.Topology.Trace.Selected | Should -Be 1
        $ctx.Run.Topology.Trace.AcceptedControls | Should -Be 0
        $ctx.Records.Signal | Should -Contain 'Probe rejected'
        $row.event_name = 'login'
        $row.error_number = ''
        $ctx = New-TriageContext $cfg Capture $null
        Read-TriageLoginCsv $ctx @{ Rows=@($row); Partial=$false; Source='SQL/XE' }
        $ctx.Run.Topology.Trace.AcceptedControls | Should -Be 1
    }
    It 'preserves the local cleanup pair when an interrupted capture cannot establish removal' {
        $cfg = $script:TestConfig
        $ctx = New-TriageContext $cfg Capture $null
        $folder = Export-TriageXePlan $script:Plan
        $cap = [pscustomobject]@{
            Context=$ctx; Plan=$script:Plan; Verified=$script:Receiver; Folder=$folder
            Pending=[Threading.Tasks.Task]::FromException([Exception]::new('Interrupted test'))
            Phase='Starting'; Failure=''; Cancel=$false; Confirmed=$false; Connection=$null; Command=$null; Reader=$null
        }
        Mock Confirm-TriageCaptureClosed { $false }
        Update-TriageCapture $cap
        $cap.Phase | Should -Be 'Failed'
        $cap.Confirmed | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $folder 'Outcome.txt')) | Should -Match 'Removal unconfirmed'
        [IO.File]::Exists((Join-Path $folder 'Cleanup.sql')) | Should -BeTrue
        Should -Invoke Confirm-TriageCaptureClosed -Times 1 -Exactly
    }
}
