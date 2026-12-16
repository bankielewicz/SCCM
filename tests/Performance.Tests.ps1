BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
}
Describe 'VMware performance and SQL timing' {
    BeforeEach {
        Mock Get-TriageRegistryValue { '' }
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $cfg = Get-TriageDefaults
        $cfg.SiteServer = 'site.example.test'
        $cfg.VCenter = 'vc.example.test'
        $cfg.SqlHost = 'db.example.test'
        $cfg.SiteZone = $cfg.SqlZone = 'UTC'
        $cfg.DpServer = 'dist.example.test'
        $cfg.VmwareEnabled = $true
        $cfg.Center = '2025-01-02 12:00:00'
        $cfg.Focus = 'Site server HA'
        $cfg.LogLevel = 'Off'
        $script:PerfCtx = New-TriageContext $cfg Live $null
        $script:At = [datetime]::new(2025,1,2,12,0,0,[DateTimeKind]::Utc)
        $script:Guest = [pscustomobject]@{ Name='site'; NumCpu=4; VMHost=[pscustomobject]@{ Name='host-1' } }
        Mock Invoke-TriagePowerCli {
            if ($Name -eq 'Get-VMHost') { return [pscustomobject]@{ Name = $Parameters.Name } }
            if ($Name -eq 'Get-StatType') { return 'cpu.ready.summation','cpu.usage.average','disk.maxTotalLatency.latest','net.droppedRx.summation' }
            if ($Name -ne 'Get-Stat') { throw 'Unexpected command' }
            $when = if ($Parameters.Realtime) { [datetime]::UtcNow.AddSeconds(-10) } else { $script:At }
            foreach ($metric in $Parameters.Stat) {
                if ($metric -eq 'net.droppedRx.summation') {
                    foreach ($n in '',0,1) {
                        [pscustomobject]@{ MetricId=$metric; Timestamp=$when; IntervalSecs=20; Value=if ([string]$n -eq '') { 50 } else { 2 + $n }; Instance=[string]$n }
                    }
                } else {
                    $value = if ($metric -eq 'cpu.ready.summation') { 4000 } else { 37 }
                    [pscustomobject]@{ MetricId=$metric; Timestamp=$when; IntervalSecs=20; Value=$value; Instance='' }
                    [pscustomobject]@{ MetricId=$metric; Timestamp=$when; IntervalSecs=20; Value=90; Instance='cpu0' }
                    [pscustomobject]@{ MetricId=$metric; Timestamp=$when.AddDays(-30); IntervalSecs=20; Value=99; Instance='' }
                    [pscustomobject]@{ MetricId=$metric; Timestamp=$when.AddSeconds(-1); IntervalSecs=20; Value=-1; Instance='' }
                }
            }
        }
    }
    It 'keeps historical bounds separate from recent data, queries only the supplied server and uses an actual interval' {
        Read-TriageVmPerformance $script:PerfCtx 'private-instance' $script:Guest 'Site'
        $series = @(Get-TriageOrderedSeries $script:PerfCtx)
        $series.Count | Should -Be 14
        $ready = @($series | Where-Object Metric -eq 'cpu.ready.summation')
        $ready.Count | Should -Be 2
        $ready[0].Peak | Should -Be 5
        $ready[0].Count | Should -Be 1
        $ready[0].Points[0].Cpus | Should -Be 4
        @($series | Where-Object { $_.Origin -eq 'Real-time' -and $_.Kind -eq 'ESXi' }).Count | Should -Be 3
        ($series | Where-Object Metric -eq 'net.droppedRx.summation' | Select-Object -First 1).Peak | Should -Be 3
        Should -Invoke Invoke-TriagePowerCli -Times 4 -Exactly -ParameterFilter {
            $Name -eq 'Get-Stat' -and $Parameters.Server -eq 'private-instance' -and $Parameters.Start -and $Parameters.Finish -and !$Parameters.Realtime
        }
        Should -Invoke Invoke-TriagePowerCli -Times 4 -Exactly -ParameterFilter {
            $Name -eq 'Get-Stat' -and $Parameters.Server -eq 'private-instance' -and $Parameters.Realtime -and !$Parameters.Start -and $Parameters.MaxSamples -eq 16
        }
    }
    It 'calculates a historical ready percentage without inventing a sampling interval or CPU count' {
        $ctx = $script:PerfCtx
        Add-TriagePerformancePoint $ctx Site VM site site History Guest 'cpu.ready.summation' $script:At 300 60000 4
        Add-TriagePerformancePoint $ctx Site VM site site History Guest 'cpu.ready.summation' $script:At.AddMinutes(5) 300 0 0
        Add-TriagePerformancePoint $ctx Site VM site site History Guest 'cpu.ready.summation' $script:At.AddMinutes(7) 0 4000 4
        Add-TriagePerformancePoint $ctx Site VM site site History Guest 'cpu.ready.summation' $script:At.AddMinutes(8) 20 ([double]::NaN) 4
        $s = Get-TriagePerfSeries $ctx
        $s.Peak | Should -Be 5
        $s.Count | Should -Be 1
        $ctx.PerfIssues.Count | Should -Be 1
    }
    It 'uses both hosts named in successful migration events and keeps failed migration text out' {
        $ctx = $script:PerfCtx
        $ctx.Config.VmMetricMode = 'Incident history'
        $moveEvent = [pscustomobject]@{ SourceHost = @{ Name='source' }; Host=@{ Name='destination' } }
        Add-TriageVmMove $ctx $moveEvent Site 'VmFailedMigrateEvent' $script:At
        $ctx.Run.Topology.Migrations.Count | Should -Be 0
        Add-TriageVmMove $ctx $moveEvent Site 'VmMigratedEvent' $script:At
        Read-TriageVmPerformance $ctx 'private-instance' $script:Guest Site
        $series = @(Get-TriagePerfSeries $ctx)
        $series.Entity | Should -Contain source
        $series.Entity | Should -Contain destination
        $series.Entity | Should -Not -Contain 'host-1'
        Should -Invoke Invoke-TriagePowerCli -Times 2 -Exactly -ParameterFilter { $Name -eq 'Get-VMHost' -and $Parameters.Server -eq 'private-instance' }
    }
    It 'prefers a manual incident host, never queries the DP, and labels current-only placement' {
        $ctx = $script:PerfCtx
        $current = Get-TriageHistoryHost $ctx fixture $script:Guest Site
        $current.Why | Should -Match 'unverified'
        $ctx.Config.SiteEsxi = 'old-host'
        (Get-TriageHistoryHost $ctx fixture $script:Guest Site).Object.Name | Should -Be 'old-host'
        $ctx.Config.SiteEsxi = 'dist'
        @(Get-TriageHistoryHost $ctx fixture $script:Guest Site).Count | Should -Be 0
        Should -Invoke Invoke-TriagePowerCli -Times 0 -ParameterFilter { $Name -eq 'Get-VMHost' -and $Parameters.Name -eq 'dist' }
        $ctx.Config.SiteEsxi = '*'
        { Assert-TriageSettings $ctx.Config } | Should -Throw
    }
    It 'skips ESXi queries when disabled and limits unavailable data to a coverage finding' {
        $ctx = $script:PerfCtx
        $ctx.Config.HostPerformance = $false
        Mock Invoke-TriagePowerCli { throw 'PRIVATE PROVIDER MESSAGE' }
        Read-TriageVmPerformance $ctx fixture $script:Guest Site
        $run = (Complete-TriageRun $ctx).Run
        $run.Checks.Id | Should -Contain 'PerfCoverage'
        $run.Topology.Performance.Count | Should -Be 0
        $run.Checks.Detail -join ' ' | Should -Not -Match 'PRIVATE PROVIDER'
        Should -Invoke Invoke-TriagePowerCli -Times 0 -ParameterFilter { $Parameters.Entity.Name -eq 'host-1' }
    }
    It 'does not correlate stale probes and deduplicates polling by UTC' {
        $ctx = $script:PerfCtx
        $ctx.Records.Add([pscustomobject]@{ Utc=Get-TriageTime $script:At.AddSeconds(-15); Time='11:59:45'; Signal='SMS ACCESS'; Source='sitecomp.log'; Detail='Example' })
        foreach ($i in 1..2) { Add-TriagePerformancePoint $ctx Site VM site site History Guest 'disk.maxTotalLatency.latest' $script:At 20 55 }
        Add-TriagePerformancePoint $ctx Site VM site site History Guest 'disk.maxTotalLatency.latest' $script:At.AddHours(1) 20 55
        Add-TriageSqlTiming $ctx Master $script:At.AddHours(2) 750 25
        $series = @(Get-TriageOrderedSeries $ctx)
        $series[0].Count | Should -Be 2
        $series[0].Overlap | Should -Be 1
        $series[0].FirstOverlap | Should -Match 'T12:00:00'
        (Get-TriagePerfPlot $series[0]).Points[1].Break | Should -BeTrue
        ($series | Where-Object Metric -eq 'sql.open.ms').Alerts | Should -Be 1
        ($series | Where-Object Metric -eq 'sql.query.ms').Alerts | Should -Be 0
    }
    It 'uses explicit SQL durations from site logs and ignores retry waits, timeout settings and out-of-window rows' {
        $ctx = $script:PerfCtx
        $path = Join-Path $script:TriageHome 'SMSProv.log'
        Write-TriageFile $path @'
<![LOG[SQL query completed in 2.5 seconds. Example statement]LOG]!><time="12:00:01.000+000" date="01-02-2025" component="SMSProv" type="1" thread="2" file="">
<![LOG[SQL connection took 42 ms]LOG]!><time="12:00:03.000+000" date="01-02-2025" component="SMSProv" type="1" thread="2" file="">
<![LOG[SQL connection retry in 5 seconds]LOG]!><time="12:00:05.000+000" date="01-02-2025" component="SMSProv" type="1" thread="2" file="">
<![LOG[SQL command timeout = 30 seconds]LOG]!><time="12:00:06.000+000" date="01-02-2025" component="SMSProv" type="1" thread="2" file="">
<![LOG[SQL command took 11.7 seconds]LOG]!><time="08:00:06.000+000" date="01-01-2025" component="SMSProv" type="1" thread="2" file="">
'@
        Read-TriageLog $ctx $path Site/SMSProv.log ([TimeZoneInfo]::Utc)
        $series = @(Get-TriagePerfSeries $ctx)
        $series.Count | Should -Be 1
        $series[0].Metric | Should -Be 'site.sql.ms'
        $series[0].Count | Should -Be 2
        $series[0].Peak | Should -Be 2500
        $series[0].Alerts | Should -Be 1
        $series[0].Overlap | Should -Be 0
        $slow = @($ctx.Records | Where-Object Signal -eq 'SQL latency')
        $slow.Count | Should -Be 1
        $slow[0].Detail | Should -Not -Match 'Example statement'
        Add-TriagePerformancePoint $ctx Site ESXi host site History Manual 'disk.maxTotalLatency.latest' $script:At.AddSeconds(20) 20 50
        $hostSeries = Get-TriagePerfSeries $ctx | Where-Object Kind -eq 'ESXi'
        $hostSeries.Overlap | Should -Be 1
        (Get-TriagePerfPlot $hostSeries).Points[0].Coincident | Should -BeTrue
    }
    It 'imports an exact selected guest with an offline UTC window and excludes unrelated assets' {
        $ctx = $script:PerfCtx
        $cfg = $ctx.Config
        $cfg.CsvFolder = $script:TriageHome
        $cfg.VmwareEnabled = $false
        Write-TriageFile (Join-Path $cfg.CsvFolder 'VmPerformance.csv') @'
TimeUtc,VM,EntityType,Entity,MetricId,Value,IntervalSecs,CpuCount,Source
2025-01-02T12:00:00Z,site,VM,site,cpu.ready.summation,60000,300,4,History
2025-01-02T12:00:00Z,site,ESXi,host-a,disk.maxTotalLatency.latest,38.5,300,0,History
2025-01-02T12:02:00Z,dist,VM,dist,cpu.usage.average,100,20,4,History
2025-01-02T12:01:00Z,site,ESXi,dist,mem.usage.average,100,20,0,History
2025-01-02T12:02:00Z,site,VM,site,mem.usage.average,NaN,20,0,History
2025-01-02T16:02:00Z,site,VM,site,mem.usage.average,32,20,0,History
'@
        Read-TriageExports $ctx
        $res = Complete-TriageRun $ctx
        $run = Read-TriageSnapshot $res.Snapshot
        $run.Topology.Performance.Count | Should -Be 2
        $run.Topology.Performance.Peak | Should -Contain 38.5
        $run.Topology.Performance.Peak | Should -Contain 5
        $run.Checks.Id | Should -Contain PerfCoverage
        $cfg.CsvFolder = $res.Directory
        $fresh = New-TriageContext $cfg Files $null
        Read-TriageExports $fresh
        @(Get-TriagePerfSeries $fresh).Count | Should -Be 2
        Should -Invoke Invoke-TriagePowerCli -Times 0
    }
    It 'reports performance with no raw host, account, free text or UTC timestamp in support files' {
        $result = New-TriagePerfExample $script:PerfCtx.Config $null
        $run = Read-TriageSnapshot $result.Snapshot
        $run.Analysis.Whys.Count | Should -Be 5
        $run.Topology.Performance[0].Overlap | Should -BeGreaterThan 0
        $run.Topology.Performance[0].Entity = '<script>PRIVATE</script>'
        $run.Topology.Performance[0].Hint = 'SECRET EXCERPT'
        $html = [IO.File]::ReadAllText((Export-TriageReport $run Off))
        $html | Should -Match 'id="performance"'
        $html | Should -Match '&lt;script&gt;PRIVATE'
        $html | Should -Not -Match '<script>PRIVATE'
        $preview = New-TriageSupportPreview $run
        $preview.Text | Should -Not -Match 'PRIVATE|SECRET EXCERPT|example\.test|2025-01'
        ($preview.Files['support-evidence.json'] | ConvertFrom-Json).Performance[0].Peak | Should -Be 58
        $run.Topology.Performance[0].Points[0].Utc = 'malformed'
        { Assert-TriagePerformanceSnapshot $run } | Should -Throw
    }
    It 'saves and reopens a cancelled monitor run with partial measurements' {
        $cfg = $script:PerfCtx.Config
        $cred = [pscredential]::new('fixture',[Security.SecureString]::new())
        Mock Read-TriageVmware {
            Add-TriagePerformancePoint $Context Site VM site site 'Real-time' 'Example' 'cpu.usage.average' ([datetime]::UtcNow) 20 82
            throw [OperationCanceledException]::new('Test cancellation')
        }
        $result = Invoke-TriageVmMonitor $cfg @{} $cred
        $run = Read-TriageSnapshot $result.Snapshot
        $run.Mode | Should -Be Monitor
        $run.Checks.Id | Should -Contain WatchStop
        $run.Topology.Performance.Count | Should -Be 1
        $run.Analysis.Whys.Count | Should -Be 5
        Test-Path -LiteralPath (Join-Path $result.Directory 'VmPerformance.csv') | Should -BeTrue
        [IO.File]::Exists((Export-TriageReport $run Off)) | Should -BeTrue
    }
    It 'rejects invalid modes, thresholds, watch limits and a non-VMware area' {
        $cfg = $script:PerfCtx.Config
        foreach ($name in 'VmReadyPct','VmCpuPct','VmDiskMs','SqlSlowMs','WatchSeconds','VmMetricMode') {
            $copy = $cfg.PSObject.Copy()
            $copy.$name = 0
            { Assert-TriageSettings $copy } | Should -Throw
        }
        $cfg.Focus = 'Distribution point'
        { Invoke-TriageVmMonitor $cfg $null $null } | Should -Throw
        Should -Invoke Invoke-TriagePowerCli -Times 0
    }
    It 'checks named guests and a shared host once per refresh, with no implicit SQL connection' {
        $ctx = $script:PerfCtx
        $ctx.Mode = 'Monitor'
        $ctx.Config.PeerSite = 'peer.example.test'
        Mock New-TriageConnection { throw 'unexpected SQL' }
        Mock Invoke-TriagePowerCli { [pscustomobject]@{ Name=$Parameters.Name; Id=$Parameters.Name; NumCpu=4; VMHost=[pscustomobject]@{ Name='shared-node' } } } -ParameterFilter { $Name -eq 'Get-VM' }
        Read-TriageWatchFrame $ctx 'private-instance' @(Get-TriageVmTargets $ctx.Config)
        Should -Invoke Invoke-TriagePowerCli -Times 2 -Exactly -ParameterFilter { $Name -eq 'Get-VM' }
        Should -Invoke Invoke-TriagePowerCli -Times 1 -Exactly -ParameterFilter { $Name -eq 'Get-StatType' -and $Parameters.Entity.Name -eq 'shared-node' }
        Should -Invoke New-TriageConnection -Times 0
        $ctx.Run.Topology.VmFacts.Count | Should -Be 2
    }
}
