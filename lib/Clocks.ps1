# Offset estimates use the request midpoint. Whole-second CIM timestamps have a
# one-second interval. Include that uncertainty when comparing any two readings.
function New-TriageClockSample {
    param([string]$Role, [string]$Computer, [datetime]$Utc, [datetime]$Start, [double]$Seconds,
        [double]$Resolution = 0, [int]$Tolerance = 5)
    $middle = $Start.AddSeconds($Seconds / 2)
    $delta = ($Utc.AddSeconds($Resolution / 2) - $middle).TotalSeconds
    $margin = ($Seconds + $Resolution) / 2
    $status = 'Passed'
    if ([math]::Abs($delta) - $margin -gt $Tolerance) { $status = 'Warning' }
    elseif ([math]::Abs($delta) + $margin -gt $Tolerance) { $status = 'Unknown' }
    [pscustomobject]@{
        Role = $Role; Computer = $Computer; Utc = Get-TriageTime $Utc; Measured = Get-TriageTime $middle
        Delta = [math]::Round($delta,4); Margin = [math]::Ceiling($margin * 10000) / 10000
        LatencyMs = [math]::Round($Seconds * 1000,1); Status = $status
    }
}

function Add-TriageClockSample {
    param($Context, $Sample)
    $Context.Run.Topology.Clocks += @($Sample)
    $detail = "$($Sample.Computer) / UTC offset from collector $($Sample.Delta) s ± $($Sample.Margin) s / round trip $($Sample.LatencyMs) ms."
    if ($Sample.Role -eq 'Collector') { $detail = "$($Sample.Computer) / local UTC reference. No independent time source verified." }
    Add-TriageCheck $Context ("Time." + $Sample.Role) ("Clock / " + $Sample.Role) $Sample.Status $detail 'Positive means ahead. Check time sources and Windows Time Service events. A long query can make the result inconclusive.' Clock
}

function Compare-TriageClockSamples {
    param([object[]]$Samples, [int]$Tolerance)
    $maxLower = $maxUpper = 0.0
    $pair = $maybe = ''
    for ($i = 0; $i -lt $Samples.Count; $i++) {
        for ($j = 0; $j -lt $i; $j++) {
            $a = $Samples[$i]
            $b = $Samples[$j]
            $distance = [math]::Abs($a.Delta - $b.Delta)
            $jitter = $a.Margin + $b.Margin
            if ($distance - $jitter -gt $maxLower) {
                $maxLower = $distance - $jitter
                $pair = "$($a.Role) / $($b.Role)"
            }
            if ($distance + $jitter -gt $maxUpper) {
                $maxUpper = $distance + $jitter
                $maybe = "$($a.Role) / $($b.Role)"
            }
        }
    }
    if ($Samples.Count -lt 2) { return }
    $status = 'Passed'
    $detail = "All measured pairs within $Tolerance s including sampling uncertainty."
    if ($maxLower -gt $Tolerance) {
        $status = 'Warning'
        $detail = "$pair differ by at least $([math]::Round($maxLower,2)) s. Tolerance $Tolerance s."
    } elseif ($maxUpper -gt $Tolerance) {
        $status = 'Unknown'
        $detail = "$maybe may exceed $Tolerance s due to sampling delay. Repeat with a quicker connection."
    }
    [pscustomobject]@{ Status = $status; Detail = $detail }
}

function Get-TriageClockHealth {
    param($Context)
    $cfg = $Context.Config
    $top = $Context.Run.Topology
    $nodes = [ordered]@{}
    if ($Context.SiteScope) { $nodes['Site'] = $cfg.SiteServer }
    if ($Context.HaScope -and $cfg.PeerSite) { $nodes['Peer'] = $cfg.PeerSite }
    if ($Context.SqlScope -and $Context.Node) { $nodes['SQL host'] = $Context.Node }
    if ($Context.DistributionScope -and $cfg.DpServer) { $nodes['DP'] = $cfg.DpServer }
    if (!$nodes.Count -and !$top.Clocks.Count) { return }
    $now = [datetime]::UtcNow
    $roles = @('Collector')
    foreach ($key in $nodes.Keys) { if (Test-TriageLocalHost $nodes[$key]) { $roles += $key } }
    $sample = New-TriageClockSample 'Collector' $Context.Run.Computer $now $now 0
    $sample.Status = 'Info'
    Add-TriageClockSample $Context $sample
    if ($roles.Count -gt 1) {
        Add-TriageCheck $Context TimeLocal 'Local clock roles' Info ($roles -join ', ') 'These roles share the same Windows clock on this computer.' Clock
    }
    $seen = @{}
    $gaps = 0
    foreach ($role in $nodes.Keys) {
        $node = $nodes[$role]
        if ((Test-TriageLocalHost $node) -or $seen[$node]) { continue }
        $seen[$node] = $true
        try {
            Set-TriageProgress $Context 43 "Reading Windows UTC / $role"
            $start = [datetime]::UtcNow
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $clock = Get-CimInstance -ClassName Win32_UTCTime -Property Year,Month,Day,Hour,Minute,Second -ComputerName $node -OperationTimeoutSec $cfg.Timeout -ErrorAction Stop
            $watch.Stop()
            $utc = [datetime]::new($clock.Year,$clock.Month,$clock.Day,$clock.Hour,$clock.Minute,$clock.Second,[DateTimeKind]::Utc)
            Add-TriageClockSample $Context (New-TriageClockSample $role $node $utc $start $watch.Elapsed.TotalSeconds 1 $cfg.ClockTolerance)
        } catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            $gaps++
            Add-TriageCheck $Context "Time.$role" "Clock / $role" Unknown "$node / Windows UTC unavailable. $($_.Exception.Message)" 'Confirm existing CIM access and select the physical SQL node for OS checks. A listener may not expose a Windows clock.' Clock
        }
    }
    if ($Context.SqlScope -and $cfg.SqlHost -and !@($top.Clocks | Where-Object Role -eq 'SQL instance').Count) {
        $gaps++
        Add-TriageCheck $Context TimeSQL 'Clock / SQL instance' Skipped 'No usable SQL session time sample.' 'Confirm the SQL login test and the responding instance. Windows and SQL checks are independent.' Clock
    }
    $comparison = Compare-TriageClockSamples $top.Clocks $cfg.ClockTolerance
    if ($comparison) {
        $detail = $comparison.Detail
        $status = $comparison.Status
        if ($gaps) {
            if ($status -eq 'Passed') { $status = 'Unknown' }
            $detail += " $gaps missing clock sample(s)."
        }
        Add-TriageCheck $Context TimeSpread 'Clock agreement' $status $detail 'Only measured clocks are compared. These current samples cannot establish clock alignment during an earlier incident. Time zone settings affect imported log interpretation separately.' Clock
    } elseif ($gaps) {
        Add-TriageCheck $Context TimeSpread 'Clock agreement' Unknown 'Only the collector clock was available.' 'Check CIM visibility, the configured peer, the physical SQL host and the responding SQL session.' Clock
    }
}
