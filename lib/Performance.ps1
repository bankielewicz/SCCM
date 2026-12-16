# Counter values returned by Get-Stat are already in display units. Keep UTC
# samples and their actual rollup intervals. Never mix history with recent data.
function Get-TriageCounterMap {
    param($Config)
    @{
        'cpu.usage.average' = @('CPU usage','%',$Config.VmCpuPct,'Compare guest demand with host CPU and VM ready time.')
        'cpu.ready.summation' = @('CPU ready per vCPU','%',$Config.VmReadyPct,'Estimated from aggregate milliseconds, actual interval and vCPU count. Verify the vCPU count at the incident and inspect individual processors.')
        'mem.usage.average' = @('Memory usage','%',0,'Usage alone does not establish memory pressure. Compare ballooning, swap rates and guest paging.')
        'mem.vmmemctl.average' = @('Balloon memory','KiB',0,'Memory reclaimed by the balloon driver. Compare host contention and guest available memory.')
        'mem.swapinRate.average' = @('Swap in','KiB/s',0.001,'Check ESXi memory contention and guest paging at this time.')
        'mem.swapoutRate.average' = @('Swap out','KiB/s',0.001,'Check ESXi memory contention and guest paging at this time.')
        'disk.maxTotalLatency.latest' = @('Highest disk latency','ms',$Config.VmDiskMs,'The highest device latency can be on an unrelated disk. Compare VM disk counters, datastore, snapshot and SQL file latency.')
        'net.droppedRx.summation' = @('Receive drops','packets',1,'Highest adapter drop count per interval. Compare the virtual switch, physical uplink and Windows counters.')
        'net.droppedTx.summation' = @('Transmit drops','packets',1,'Highest adapter drop count per interval. Compare uplink and guest network counters.')
        'site.sql.ms' = @('Site SQL duration','ms',$Config.SqlSlowMs,'Elapsed time reported by the component. Compare the same operation in a healthy period. Identify the actual database and query plan with the DBA.')
        'sql.open.ms' = @('SQL connection','ms',$Config.SqlSlowMs,'New Windows connection from the diagnostic host. Includes connection setup, TLS and login.')
        'sql.query.ms' = @('SQL response','ms',$Config.SqlSlowMs,'Round trip of a small read from this computer. Compare SQL waits and the guest workload before inferring cause.')
    }
}

function Add-TriagePerfIssue {
    param($Context,[string]$Key,[string]$Detail)
    if (!$Context.PerfIssues.ContainsKey($Key) -and $Context.PerfIssues.Count -lt 32) {
        $Context.PerfIssues[$Key] = $Detail
    }
}

function Add-TriagePerformancePoint {
    param($Context,[string]$Role,[string]$Kind,[string]$Entity,[string]$Vm,[string]$Origin,[string]$Placement,
        [string]$Metric,[datetime]$Utc,[int]$Seconds,[double]$Value,[int]$Cpus = 0)
    if (!$Context.PerfTypes.ContainsKey('Map')) { $Context.PerfTypes.Map = Get-TriageCounterMap $Context.Config }
    $rule = $Context.PerfTypes.Map[$Metric]
    if (!$rule -or $Value -lt 0 -or $Value -gt 1e15 -or [double]::IsNaN($Value) -or
        $Seconds -lt 1 -or $Seconds -gt 86400 -or !$Entity -or $Entity.Length -gt 253) { return }
    $reading = $Value
    if ($Metric -eq 'cpu.ready.summation') {
        if ($Kind -ne 'VM' -or $Cpus -lt 1 -or $Cpus -gt 4096) {
            Add-TriagePerfIssue $Context "$Role.ready" "$Role CPU ready needs the aggregate sample, interval and a positive vCPU count."
            return
        }
        $reading = $Value / (10.0 * $Seconds * $Cpus)
    }
    if ($rule[1] -eq '%' -and $reading -gt 100.01) { return }
    $key = "$Origin|$Kind|$Role|$Entity|$Metric"
    if (!$Context.Perf.ContainsKey($key)) {
        if ($Context.Perf.Count -ge 180) {
            Add-TriagePerfIssue $Context 'Series' 'Reached the performance series limit. Choose a narrower set of hosts.'
            return
        }
        $Context.Perf[$key] = [pscustomobject]@{
            Role = $Role; Kind = $Kind; Entity = $Entity; Vm = $Vm; Origin = $Origin; Placement = $Placement
            Metric = $Metric; Label = $rule[0]; Unit = $rule[1]; Limit = [double]$rule[2]; Hint = $rule[3]
            Samples = @{}
        }
    }
    $series = $Context.Perf[$key]
    $stamp = Get-TriageTime $Utc
    $prior = $series.Samples[$stamp]
    if (!$prior -and $series.Samples.Count -ge 360) {
        Add-TriagePerfIssue $Context "$Role.limit" "$Role reached the per-series cap. Narrow the time interval."
        return
    }
    # Repeated live reads overlap. For network devices keep the busiest single
    # adapter, never add an aggregate to its child instances.
    if ($prior -and $prior.Value -ge $reading) { return }
    $series.Samples[$stamp] = [pscustomobject]@{
        Utc = $stamp; Seconds = $Seconds; Value = [math]::Round($reading,3)
        Raw = $Value; Cpus = $Cpus
    }
}

function Read-TriageSqlDuration {
    param($Context,[string]$Source,[string]$Message,[datetime]$Utc)
    if (!$Context.SqlScope -or $Source -notmatch '(?i)^Site/(?:SMSProv|sitecomp|smsexec|smsdbmon|FailoverMgr|hman|sitectrl)\.') { return }
    # Require an explicit operation, elapsed value and unit. Retry delays,
    # timeout settings, SQL text and future wait instructions are not timings.
    $pattern = '(?i)\bSQL(?:\s+Server)?(?:\s+(?:query|command|connection|response|execution|operation|request|call)){1,3}\s+(?:took|completed in|finished in|elapsed(?: time)?|duration|time)\s*[:=]?\s*(\d{1,7}(?:\.\d{1,6})?)\s*(ms|msec|milliseconds?|s|sec|seconds?)\b'
    $m = [regex]::Match($Message,$pattern)
    if (!$m.Success) { return }
    $duration = [double]::Parse($m.Groups[1].Value,[cultureinfo]::InvariantCulture)
    if ($m.Groups[2].Value -match '^s') { $duration *= 1000 }
    if ($duration -gt 86400000) { return }
    $interval = [Math]::Max(1,[int][Math]::Ceiling($duration/1000))
    Add-TriagePerformancePoint $Context Site 'SCCM log' $Source '' 'Incident log' 'Explicit SQL duration in a site component log' 'site.sql.ms' $Utc $interval $duration
    if ($duration -ge $Context.Config.SqlSlowMs) { return [Math]::Round($duration,3) }
}

function Add-TriageSqlTiming {
    param($Context,[string]$Role,[datetime]$At,[double]$OpenMs,[double]$QueryMs)
    $target = Get-TriageTarget $Context.Config
    $origin = if ($Context.Mode -eq 'Monitor') { 'Real-time' } else { 'Probe now' }
    $where = 'Current operator on this computer'
    Add-TriagePerformancePoint $Context $Role 'SQL client' $target '' $origin $where 'sql.open.ms' $At ([Math]::Max(1,[int][math]::Ceiling($OpenMs/1000))) $OpenMs
    Add-TriagePerformancePoint $Context $Role 'SQL client' $target '' $origin $where 'sql.query.ms' $At.AddMilliseconds($QueryMs) ([Math]::Max(1,[int][math]::Ceiling($QueryMs/1000))) $QueryMs
}

function Get-TriagePerfSignals {
    param($Context)
    $times = [Collections.Generic.List[long]]::new()
    foreach ($symptom in $Context.Records) {
        if ($symptom.Source -match '^(?:Peer-|Export/(?:DP|Peer)-|VMware/)' -or
            $symptom.Signal -notin 'SMS ACCESS','Site connection','Site read retry','Transport or timeout','SQL timeout','SQL latency','Database access') { continue }
        $time = ConvertTo-TriageExportTime $symptom.Utc $null -AssumeUtc
        if ($time) { $times.Add($time.Ticks) }
    }
    foreach ($series in $Context.Perf.Values) {
        if ($series.Kind -notin 'SQL client','SCCM log') { continue }
        foreach ($point in $series.Samples.Values) {
            if ($point.Value -ge $series.Limit) { $times.Add(([datetimeoffset]::Parse($point.Utc)).UtcTicks) }
        }
    }
    $times.Sort()
    return ,$times
}

function Get-TriagePerfSeries {
    param($Context)
    $times = Get-TriagePerfSignals $Context
    foreach ($entry in $Context.Perf.Values) {
        $samples = @($entry.Samples.Values | Sort-Object Utc)
        if (!$samples.Count) { continue }
        $peak = $samples[0]
        $alerts = 0
        $together = 0
        $firstOverlap = ''
        $hits = [Collections.Generic.List[string]]::new()
        $total = 0.0
        foreach ($p in $samples) {
            $total += $p.Value
            if ($p.Value -gt $peak.Value) { $peak = $p }
            if (!$entry.Limit -or $p.Value -lt $entry.Limit) { continue }
            $alerts++
            if (!$times.Count -or $entry.Kind -in 'SQL client','SCCM log') { continue }
            $end = [datetimeoffset]::Parse($p.Utc).UtcTicks
            $start = $end - ([long]$p.Seconds * [timespan]::TicksPerSecond)
            # Sample end times are inclusive. Do not count a boundary twice.
            $pos = $times.BinarySearch([long]($start + 1))
            if ($pos -lt 0) { $pos = -bnot $pos }
            if ($pos -lt $times.Count -and $times[$pos] -le $end) {
                $together++
                $hits.Add($p.Utc)
                if (!$firstOverlap) { $firstOverlap = $p.Utc }
            }
        }
        $latest = $samples[-1]
        [pscustomobject][ordered]@{
            Role = $entry.Role; Kind = $entry.Kind; Entity = $entry.Entity; Vm = $entry.Vm
            Origin = $entry.Origin; Placement = $entry.Placement; Metric = $entry.Metric
            Label = $entry.Label; Unit = $entry.Unit; Limit = $entry.Limit; Hint = $entry.Hint
            Peak = $peak.Value; PeakUtc = $peak.Utc; Average = [Math]::Round($total / $samples.Count,3)
            Latest = $latest.Value; LatestUtc = $latest.Utc; Interval = $latest.Seconds
            Count = $samples.Count; Alerts = $alerts; Overlap = $together; FirstOverlap = $firstOverlap
            OverlapEnds = $hits.ToArray(); Points = $samples
        }
    }
}

function Get-TriageOrderedSeries {
    param($Context)
    Get-TriagePerfSeries $Context | Sort-Object @{ Expression = 'Overlap'; Descending = $true },@{ Expression = 'Alerts'; Descending = $true },Origin,Role,Kind,Label,Entity
}

function Complete-TriagePerformance {
    param($Context)
    $series = @(Get-TriageOrderedSeries $Context)
    $Context.Run.Topology.Performance = $series
    if ($series.Count) {
        $hot = @($series | Where-Object Alerts -gt 0)
        $related = @($series | Where-Object Overlap -gt 0)
        $status = if ($hot.Count) { 'Warning' } else { 'Info' }
        $summary = "$($series.Count) measured series / $($hot.Count) at or above a review threshold / $($related.Count) overlapping site errors or slow SQL probes."
        if ($hot.Count) {
            $first = $hot[0]
            $summary += " $($first.Role) $($first.Kind) / $($first.Label) peak $($first.Peak) $($first.Unit) at $($first.PeakUtc)."
        }
        Add-TriageCheck $Context PerfSummary 'Performance and timing' $status $summary 'Open Performance for times and actual rollups. Compare current placement with migration events. Thresholds are editable investigation aids. Time overlap alone cannot establish cause.' Performance
        foreach ($s in @($hot | Select-Object -First 12)) {
            $note = "$($s.Origin) / $($s.Entity) / peak $($s.Peak) $($s.Unit) at $($s.PeakUtc) / $($s.Alerts) of $($s.Count) samples at or above $($s.Limit) $($s.Unit)."
            if ($s.Overlap) { $note += " Overlap in $($s.Overlap) intervals, first ending $($s.FirstOverlap)." }
            Add-TriageCheck $Context "Perf.$($s.Role).$($s.Kind).$($s.Metric).$($s.Origin)" "$($s.Role) $($s.Kind) / $($s.Label)" Warning $note "$($s.Placement). $($s.Hint)" Performance
        }
        $data = @(foreach ($s in $series) {
            if ($s.Kind -notin 'VM','ESXi') { continue }
            foreach ($point in $s.Points) {
                [pscustomobject][ordered]@{
                    TimeUtc = $point.Utc; VM = $s.Vm; EntityType = $s.Kind; Entity = $s.Entity
                    MetricId = $s.Metric; Value = $point.Raw.ToString('R',[cultureinfo]::InvariantCulture)
                    IntervalSecs = $point.Seconds; CpuCount = $point.Cpus; Source = $s.Origin
                }
            }
        })
        if ($data.Count) {
            try { Write-TriageFile (Join-Path $Context.Directory 'VmPerformance.csv') (($data | ConvertTo-Csv -NoTypeInformation) -join [Environment]::NewLine) }
            catch { Add-TriagePerfIssue $Context Csv 'Could not save the performance CSV. The snapshot still includes series and samples.' }
        }
    }
    if ($Context.PerfIssues.Count) {
        $issues = @($Context.PerfIssues.Values | Sort-Object -Unique)
        Add-TriageCheck $Context PerfCoverage 'Performance coverage' Unknown ($issues -join ' ') 'Check vCenter retention, statistics level, guest placement, inventory permissions and sample intervals. Missing data never implies healthy performance.' Coverage
    }
}

function Read-TriagePerformanceCsv {
    param($Context,$Sample)
    $targets = @(Get-TriageVmTargets $Context.Config)
    $accepted = 0
    $skipped = 0
    $map = Get-TriageCounterMap $Context.Config
    $culture = [cultureinfo]::InvariantCulture
    foreach ($row in $Sample.Rows) {
        $vm = [string]$row.VM
        $target = @($targets | Where-Object Name -eq $vm)
        if ($target.Count -ne 1) { continue }
        $kind = [string]$row.EntityType
        $entity = [string]$row.Entity
        if ($kind -notin 'VM','ESXi' -or !$entity -or ($kind -eq 'VM' -and $entity -ne $vm) -or
            ($kind -eq 'ESXi' -and ($entity -notmatch '\A[a-z0-9][a-z0-9_.-]{0,252}\z' -or (Test-TriageSameHost $entity $Context.Config.DpServer)))) {
            $skipped++; continue
        }
        $when = ConvertTo-TriageExportTime $row.TimeUtc $null -AssumeUtc
        if (!$when) { $skipped++; continue }
        if ($when -lt $Context.Window.Start -or $when -gt $Context.Window.End) { continue }
        $metric = [string]$row.MetricId
        $raw = 0.0
        if (!$map.ContainsKey($metric) -or $metric -like 'sql.*' -or $metric -eq 'site.sql.ms' -or [string]$row.IntervalSecs -notmatch '^\d{1,5}$' -or
            [int]$row.IntervalSecs -lt 1 -or [int]$row.IntervalSecs -gt 86400 -or
            ![double]::TryParse([string]$row.Value,'Float',$culture,[ref]$raw) -or $raw -lt 0 -or $raw -gt 1e15 -or [double]::IsNaN($raw)) {
            $skipped++; continue
        }
        $cpus = if ([string]$row.CpuCount -match '^\d{1,4}$') { [int]$row.CpuCount } else { 0 }
        $origin = if ($row.Source -eq 'Real-time') { 'CSV recent' } else { 'CSV history' }
        $coverage = if ($kind -eq 'ESXi') { 'Imported host association. Verify placement' } else { 'Imported VM samples' }
        Add-TriagePerformancePoint $Context $target[0].Role $kind $entity $vm $origin $coverage $metric $when $row.IntervalSecs $raw $cpus
        $accepted++
    }
    if (!$accepted -or $skipped -or $Sample.Partial) {
        Add-TriagePerfIssue $Context Import "VmPerformance.csv / candidate samples $accepted / skipped $skipped / limited $($Sample.Partial). Confirm exact VM names, UTC window and columns."
    }
}

function Assert-TriagePerformanceSnapshot {
    param($Run)
    $series = $Run.Topology.Performance
    if ($null -eq $series) { return }
    if ($series -isnot [array] -or $series.Count -gt 180) { throw 'Invalid performance series count.' }
    $map = Get-TriageCounterMap $null
    foreach ($s in $series) {
        if (!$s.Metric -or !$map.ContainsKey([string]$s.Metric) -or $s.Kind -notin 'VM','ESXi','SQL client','SCCM log' -or
            $s.Points -isnot [array] -or $s.Points.Count -lt 1 -or $s.Points.Count -gt 360 -or
            [int]$s.Count -ne $s.Points.Count -or $s.Entity.Length -gt 253 -or [string]$s.Label -cne $map[$s.Metric][0]) {
            throw 'Invalid saved performance series.'
        }
        foreach ($p in $s.Points) {
            $n = [double]$p.Value
            if ($null -eq $p.Value -or [double]::IsNaN($n) -or $n -lt 0 -or $n -gt 1e15 -or
                [int]$p.Seconds -lt 1 -or [int]$p.Seconds -gt 86400 -or !$p.Utc) { throw 'Invalid saved performance sample.' }
            if ($p.Utc -is [datetime]) { $p.Utc = Get-TriageTime $p.Utc }
            if (!(ConvertTo-TriageExportTime $p.Utc $null -AssumeUtc)) { throw 'Invalid saved performance timestamp.' }
        }
        foreach ($prop in 'Peak','Latest','Limit','Alerts','Overlap') {
            $n = [double]$s.$prop
            if ([double]::IsNaN($n) -or $n -lt 0 -or $n -gt 1e15) { throw 'Invalid saved performance value.' }
        }
    }
}

function Get-TriagePerfPlot {
    param($Series)
    $points = $Series.Points
    if (!$points.Count) { return }
    $first = [datetimeoffset]::Parse($points[0].Utc).UtcTicks
    $last = [datetimeoffset]::Parse($points[-1].Utc).UtcTicks
    $scale = [math]::Max([double]$Series.Peak,[double]$Series.Limit)
    if (!$scale) { $scale = 1.0 }
    $prior = 0L
    $coords = @(foreach ($item in $points) {
        $tick = [datetimeoffset]::Parse($item.Utc).UtcTicks
        $x = if ($last -gt $first) { 6.0 + 808.0 * ($tick - $first) / ($last - $first) } else { 410.0 }
        $spacing = if ($Series.Kind -eq 'SQL client') { 40.0 } else { 1.6 * $item.Seconds }
        [pscustomobject]@{
            X = [int]$x; Y = [int](93 - 86 * ([double]$item.Value / $scale))
            Coincident = $Series.OverlapEnds -contains $item.Utc
            Hot = $Series.Limit -gt 0 -and $item.Value -ge $Series.Limit
            Break = !$prior -or ($tick - $prior) -gt ($spacing * [timespan]::TicksPerSecond)
            Label = "$($item.Utc)   $($item.Value) $($Series.Unit)   $($item.Seconds) s"
        }
        $prior = $tick
    })
    [pscustomobject]@{
        Points = $coords
        Level = if ($Series.Limit -gt 0) { [int](93 - 86 * ([double]$Series.Limit / $scale)) } else { -1 }
    }
}

function New-TriagePerfExample {
    param($Config,$Progress)
    $cfg = $Config.PSObject.Copy()
    $cfg.Focus = 'Site and SQL'
    $cfg.SiteZone = $cfg.SqlZone = 'UTC'
    $cfg.Center = '2025-01-02 15:30:00'
    $cfg.Minutes = 120
    $cfg.VmDiskMs = 25
    $cfg.VmReadyPct = 5
    $cfg.VmCpuPct = 90
    $ctx = New-TriageContext $cfg Example $Progress
    Add-TriageExample $ctx
    $run = $ctx.Run
    $run.Topology = [pscustomobject]@{ Performance = @(); Migrations = @(); VmFacts = @() }
    $run.Case.Title = 'ESXi latency example'
    $run.Case.Caption = 'Synthetic UTC samples and site retries. No live systems were queried.'
    $run.Case.Gap = 'A storage spike overlaps a site retry. The source of the delay and the historical VM placement still need independent evidence.'
    $run.Case.Summary = 'Compare the VM and host counters in Performance with the site retry in Timeline. Time overlap alone does not identify the cause.'
    $run.SiteZone = $run.SqlZone = 'UTC'
    $run.Window = 'Synthetic  ·  UTC  ·  five-minute samples'
    $run.Inputs += @('Synthetic vCenter samples for training')
    foreach ($row in $ctx.Records) { $row.Utc = "2025-01-02T$($row.Time).000Z" }
    $disk = @(4,7,5,3,8,7,10,6,5,9,12,8,14,22,37,58,46,18,8,9,7,5,7,4,6,9,7,8,5,6,4)
    $time = [datetime]::new(2025,1,2,14,15,0,[DateTimeKind]::Utc)
    for ($i = 0; $i -lt $disk.Count; $i++) {
        $at = $time.AddMinutes(5 * $i)
        $value = $disk[$i]
        Add-TriagePerformancePoint $ctx Site ESXi 'esxi-a.example.test' 'site.example.test' History 'Current host only. Historical placement unverified' 'disk.maxTotalLatency.latest' $at 300 $value
        Add-TriagePerformancePoint $ctx Site VM 'site.example.test' 'site.example.test' History 'Synthetic guest' 'disk.maxTotalLatency.latest' $at 300 ($value * 0.75)
        Add-TriagePerformancePoint $ctx Site VM 'site.example.test' 'site.example.test' History 'Synthetic guest' 'cpu.ready.summation' $at 300 ($value * 1400) 4
        Add-TriagePerformancePoint $ctx Site ESXi 'esxi-a.example.test' 'site.example.test' History 'Synthetic host' 'cpu.usage.average' $at 300 (26 + $value)
    }
    Complete-TriageRun $ctx
}
