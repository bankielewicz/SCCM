BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
    function New-NodeFixture {
        param([string]$Name,[string]$Peer,[string]$Role)
        $cfg = $script:Config.PSObject.Copy()
        $cfg.PeerSite = $Peer
        $cfg.SiteServer = $Name
        $cfg.SiteRole = $Role
        $run = (New-TriageContext $cfg Live $null).Run
        $run.Computer = $Name
        $run.Topology.LocalSite = $true
        $run.Topology.SqlAddresses = @('192.0.2.9','192.0.2.10')
        $run.Topology.Build = '5.00.9146.1000'
        $run.Topology.Driver = '18.6.2.1'
        $run.Topology.Domain = 'example.test'
        $run.RespondingInstance = 'sql.example.test'
        $run
    }
}
Describe 'HA installation and platform checks' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        Mock Get-TriageRegistryValue { '' }
        $script:Config = Get-TriageDefaults
        $script:Config.SiteServer = 'site.example.test'
        $script:Config.SqlHost = 'sql.example.test'
        $script:Config.SiteCode = 'LAB'
        $script:Config.Database = 'CM_LAB'
        $script:Config.SiteZone = $script:Config.SqlZone = 'UTC'
        $script:Config.Center = '2025-01-02 12:00:00'
        $script:Config.LogLevel = 'Off'
        $script:Config.Focus = 'Site server HA'
        foreach ($setting in 'SiteLogs','SetupLogs','SqlLogs','CsvFolder','DpLogs') { $script:Config.$setting = $script:TriageHome }
    }
    It 'maps a known build and leaves unrecognized builds blank' {
        Get-TriageRelease '5.00.9146.1000' | Should -Be '2603'
        Get-TriageRelease '5.0.9152.1000' | Should -Be '2609'
        Get-TriageRelease '5.00.9999.1' | Should -BeNullOrEmpty
        $script:Config.ConfigMgrRelease | Should -BeNullOrEmpty
    }
    It 'applies conditional rules to <Driver> with release <Release>' -ForEach @(
        @{ Driver='18.7.1.1'; Release='2603'; Expected='Warning' }
        @{ Driver='18.7.1.1'; Release='2609'; Expected='Info' }
        @{ Driver='18.7.1.1'; Release=''; Expected='Warning' }
        @{ Driver='18.6.1.1'; Release='2609'; Expected='Warning' }
        @{ Driver='18.6.1.1'; Release=''; Expected='Warning' }
        @{ Driver='18.4.1.1'; Release='2503'; Expected='Info' }
        @{ Driver='18.3.1.1'; Release='2509'; Expected='Warning' }
        @{ Driver='18.4.1.1'; Release='2609'; Expected='Warning' }
        @{ Driver=''; Release='2609'; Expected='Unknown' }
    ) {
        (Get-TriageDriverRule $Driver $Release).Status | Should -Be $Expected
    }
    It 'keeps registry detection and a user override distinct' {
        Mock Get-TriageSiteBuild { '5.0.9146.1000' }
        Mock Get-TriageDriverVersion { '18.7.1.1' }
        $script:Config.ConfigMgrRelease = '2609'
        $ctx = New-TriageContext $script:Config Live $null
        Get-TriageLocalDrivers $ctx
        ($ctx.Checks | Where-Object Id -eq 'SiteBuild').Status | Should -Be Warning
        $ctx.Run.Topology.Release | Should -Be '2609'
        ($ctx.Checks | Where-Object Id -eq 'Provider').Next | Should -Match 'OLE DB'
    }
    It 'uses the selected site database and certificate validation for ODBC' {
        $cn = New-TriageOdbcConnection $script:Config 'SCCM SQL Triage abcdef01'
        try {
            $cs = [Data.Odbc.OdbcConnectionStringBuilder]::new($cn.ConnectionString)
            $cs['Server'] | Should -Be 'tcp:sql.example.test,1433'
            $cs['APP'] | Should -Be 'SCCM SQL Triage abcdef01 ODBC'
            $cs['Database'] | Should -Be 'CM_LAB'
            $cs['Trusted_Connection'] | Should -Be 'Yes'
            $cs['Encrypt'] | Should -Be 'Yes'
            $cs['TrustServerCertificate'] | Should -Be 'No'
            $cn.ConnectionTimeout | Should -Be $script:Config.Timeout
        } finally { $cn.Dispose() }
    }
    It 'skips the optional ODBC connection when the user login check is off' {
        Mock New-TriageOdbcConnection { throw 'Unexpected probe' }
        $script:Config.TestLogin = $false
        $script:Config.TestOdbc = $true
        $ctx = New-TriageContext $script:Config Live $null
        Invoke-TriageSql $ctx
        Should -Invoke New-TriageOdbcConnection -Times 0
    }
    It 'prioritizes passive handoff, preserves the reported DBA review and leaves the cause open' {
        $script:Config.InstallState = 'Installation completed / Post Installation not started'
        $script:Config.RightsReview = 'Verified by DBA'
        $script:Config.TraceScope = 'Login filter returned no rows'
        [IO.File]::WriteAllText((Join-Path $script:TriageHome sitecomp.log),'2025-01-02 12:01:10 Failed to connect to the SQL Server, connection type: SMS ACCESS.')
        [IO.File]::WriteAllText((Join-Path $script:TriageHome FailoverMgr.log),'2025-01-02 12:01:05 Passive mode post-installation failed')
        $run = (Invoke-TriageRun $script:Config Files).Run
        $run.Records.Signal | Should -Contain 'HA transition'
        $run.Analysis.Actions[0].Title | Should -Match 'post-installation'
        $run.Analysis.Actions[1].Title | Should -Match 'control'
        $run.Analysis.Whys.Count | Should -Be 5
        $run.Analysis.Whys[3].Answer | Should -Match 'Setup'
        $run.Analysis.State | Should -Be Open
        $run.Analysis.Observations -join ' ' | Should -Match 'DBA reports'
        $html = [IO.File]::ReadAllText((Export-TriageReport $run Off))
        $html | Should -Match 'post-installation'
        $html | Should -Match 'passive-site-server-flowchart'
    }
    It 'compares two local HA runs independently of DNS answer order and flags different drivers' {
        $first = New-NodeFixture nodeA nodeB 'Active site server'
        $second = New-NodeFixture nodeB nodeA 'Passive candidate'
        $second.Topology.Driver = '18.7.1.1'
        [array]::Reverse($second.Topology.SqlAddresses)
        $result = Merge-TriageSites $first $second $script:Config
        $pair = Read-TriageSnapshot $result.Snapshot
        $pair.Mode | Should -Be Pair
        $pair.Pair.Computer | Should -Be nodeB
        ($pair.Checks | Where-Object Id -eq 'Pair.ODBC 18').Status | Should -Be Warning
        ($pair.Checks | Where-Object Id -eq 'Pair.DNS answers').Status | Should -Be Passed
        $first.Mode | Should -Be Live
        [IO.File]::ReadAllText((Export-TriageReport $pair Off)) | Should -Match 'HA node comparison'
    }
    It 'rejects unrelated, same node and remote-only comparisons' {
        $first = New-NodeFixture nodeA nodeB 'Active site server'
        $second = New-NodeFixture nodeB nodeA 'Passive candidate'
        { Merge-TriageSites $first $first $script:Config } | Should -Throw
        $second.SiteCode = 'XXX'
        { Merge-TriageSites $first $second $script:Config } | Should -Throw
        $second.SiteCode = $first.SiteCode
        $second.Topology.LocalSite = $false
        { Merge-TriageSites $first $second $script:Config } | Should -Throw
    }
    It 'compares clocks pairwise even when each site is close to its collector' {
        $now = [datetime]::UtcNow
        $a = New-TriageClockSample Site site $now.AddSeconds(-4) $now 0.01
        $b = New-TriageClockSample Peer peer $now.AddSeconds(4) $now 0.01
        $a.Status | Should -Be Passed
        $b.Status | Should -Be Passed
        (Compare-TriageClockSamples @($a,$b) 5).Status | Should -Be Warning
        (Compare-TriageClockSamples @($a,$b) 10).Status | Should -Be Passed
    }
    It 'accounts for network delay, time resolution and indeterminate results' {
        $now = [datetime]::UtcNow
        $sample = New-TriageClockSample Site site $now.AddSeconds(2) $now 5 1
        $sample.Delta | Should -Be 0
        $sample.Margin | Should -Be 3
        $sample.Status | Should -Be Passed
        (New-TriageClockSample Site site $now.AddSeconds(11) $now 12 1).Status | Should -Be Unknown
        (New-TriageClockSample Site site $now.AddSeconds(15) $now 0.1 1).Status | Should -Be Warning
    }
    It 'reports missing clock coverage without changing clocks' {
        Mock Get-CimInstance { throw 'Unavailable' }
        $script:Config.PeerSite = 'peer.example.test'
        $ctx = New-TriageContext $script:Config Live $null
        Get-TriageClockHealth $ctx
        Should -Invoke Get-CimInstance -Times 3 -Exactly -ParameterFilter { $ClassName -eq 'Win32_UTCTime' }
        @($ctx.Checks | Where-Object Status -eq 'Passed').Count | Should -Be 0
        $ctx.Checks.Id | Should -Contain TimeSQL
        ($ctx.Checks | Where-Object Id -eq 'Time.Peer').Status | Should -Be Unknown
    }
    It 'avoids SQL, VMware and unrelated targets in the DP-only profile' {
        Mock Get-TriageService { }
        Mock Test-TriageName { }
        Mock Get-CimInstance { [pscustomobject]@{ DeviceID='X:'; Size=12GB; FreeSpace=1GB } }
        Mock Read-TriageVmware { throw 'Unexpected VMware' }
        Mock Test-TriageCatalog { throw 'Unexpected SQL' }
        Mock Read-TriageEvents { }
        $script:Config.Focus = 'Distribution point'
        $script:Config.DpServer = 'dp.example.test'
        $script:Config.VmwareEnabled = $true
        $script:Config.ContentId = 'LAB00003'
        $script:Config.CheckClocks = $false
        [IO.File]::WriteAllLines((Join-Path $script:TriageHome smsdpprov.log),[string[]]@(
            '2025-01-02 12:00:02 LAB00003 being processed'
            '2025-01-02 12:00:03 content validation failed hash mismatch 0x80091007'
            '2025-01-02 12:00:04 LAB00003 distribution succeeded'
        ))
        $r = (Invoke-TriageRun $script:Config Live).Run
        Should -Invoke Read-TriageVmware -Times 0
        Should -Invoke Test-TriageCatalog -Times 0
        Should -Invoke Get-TriageService -Times 4 -Exactly -ParameterFilter { $Computer -eq 'dp.example.test' }
        $r.Records.Signal | Should -Contain 'Content match'
        $r.Records.Signal | Should -Contain 'DP validation'
        $r.Records.Signal | Should -Contain 'DP success clue'
        ($r.Checks | Where-Object Id -eq ContentFilter).Detail | Should -Match '^2 lines'
        ($r.Checks | Where-Object Id -eq 'DpDisk.X:').Status | Should -Be Warning
    }
    It 'rejects out-of-range clock tolerance, unrecognized selections and wildcard targets' {
        foreach ($entry in @(@('ClockTolerance',0),@('ClockTolerance',301),@('TraceScope','unexpected'),@('SiteVm','*'),@('TraceMarker','bad marker'),@('ConfigMgrRelease','xxxx'))) {
            $cfg = $script:Config.PSObject.Copy()
            $cfg.($entry[0]) = $entry[1]
            { Assert-TriageSettings $cfg } | Should -Throw
        }
    }
}
