# Pass the isolated vCenter connection to every PowerCLI command. Statistics
# availability depends on the object, historical interval and vCenter settings.
function Read-TriageStatSet {
    param($Context,$Server,$Entity,[string]$Kind,[string]$Role,[string]$Vm,
        [ValidateSet('History','Real-time')][string]$Origin,[string]$Placement)
    $cfg = $Context.Config
    $name = [string]$Entity.Name
    if (!$name -or (Test-TriageSameHost $name $cfg.DpServer)) { return }
    $key = "$Kind|$name|$Origin"
    $label = "$Role $Kind / $Origin"
    $history = $Origin -eq 'History'
    $max = if ($history) { [Math]::Min(300,[int]$cfg.EventLimit) } else { 16 }
    $from = if ($history) { $Context.Window.Start } else { [datetime]::UtcNow.AddMinutes(-10) }
    $to = if ($history) { $Context.Window.End } else { [datetime]::UtcNow }
    $query = @{ Entity = $Entity; Server = $Server; ErrorAction = 'Stop'; WarningAction = 'SilentlyContinue' }
    if ($history) {
        $query.Start = $from.ToLocalTime()
        $query.Finish = $to.ToLocalTime()
    } else { $query.Realtime = $true }
    $cpus = 0
    if ($Kind -eq 'VM') { $cpus = [int]$Entity.NumCpu }
    if (!$Context.PerfTypes.ContainsKey($key)) {
        try { $available = @(Invoke-TriagePowerCli $Context 'Get-StatType' $query) }
        catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            Add-TriagePerfIssue $Context "$key.discovery" "$label counter discovery failed. Check Get-StatType and read access."
            return
        }
        $wanted = @('cpu.usage.average','mem.usage.average','disk.maxTotalLatency.latest','mem.vmmemctl.average',
            'mem.swapinRate.average','mem.swapoutRate.average','net.droppedRx.summation','net.droppedTx.summation')
        if ($Kind -eq 'VM') { $wanted += 'cpu.ready.summation' }
        $selected = @($wanted | Where-Object { $_ -in $available })
        $missing = @($wanted | Where-Object { $_ -notin $available })
        if ($missing.Count) {
            Add-TriagePerfIssue $Context "$key.missing" "$label unavailable counters $($missing -join ', ')."
        }
        $Context.PerfTypes[$key] = $selected
    }
    $metrics = $Context.PerfTypes[$key]
    if (!$metrics.Count) { return }
    $query.MaxSamples = $max
    $used = @{}
    # One request for aggregate counters, one for per-adapter drop counts.
    foreach ($network in @($false,$true)) {
        $selected = @($metrics | Where-Object { ($_ -like 'net.*') -eq $network })
        if (!$selected.Count) { continue }
        $query.Stat = $selected
        if ($network) { $query.Remove('Instance') }
        else { $query.Instance = [string[]]@('') }
        $cap = $max * $selected.Count
        if ($network) { $cap *= 8 }
        try {
            $points = @(Invoke-TriagePowerCli $Context 'Get-Stat' $query ($cap + 1))
        } catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            Add-TriagePerfIssue $Context "$key.query.$network" "$label failed to read $($selected -join ', ')."
            continue
        }
        if ($points.Count -gt $cap) { Add-TriagePerfIssue $Context "$key.devices" "$label reached the bounded device sample limit." }
        $read = 0
        foreach ($p in $points) {
            if (++$read -gt $cap) { break }
            $metric = [string]$p.MetricId
            if ($metric -notin $selected -or (!$network -and $p.Instance) -or ($network -and ![string]$p.Instance)) { continue }
            if ($null -eq $p.Value -or [string]$p.IntervalSecs -notmatch '^\d{1,5}$' -or [int]$p.IntervalSecs -lt 1 -or !$p.Timestamp) { continue }
            try {
                $value = [double]$p.Value
                if ($value -lt 0 -or [double]::IsNaN($value) -or [double]::IsInfinity($value)) { continue }
                if ($p.Timestamp -is [datetimeoffset]) { $time = $p.Timestamp.UtcDateTime }
                else {
                    $stamp = [datetime]$p.Timestamp
                    if ($stamp.Kind -eq 'Unspecified' -and ([TimeZoneInfo]::Local.IsAmbiguousTime($stamp) -or [TimeZoneInfo]::Local.IsInvalidTime($stamp))) { continue }
                    $time = $stamp.ToUniversalTime()
                }
                if ($time -lt $from -or $time -gt $to) { continue }
                Add-TriagePerformancePoint $Context $Role $Kind $name $Vm $Origin $Placement $metric $time ([int]$p.IntervalSecs) $value $cpus
                $used[$metric] = 1 + [int]$used[$metric]
            } catch {
                Add-TriagePerfIssue $Context "$key.value" "$label discarded invalid performance samples."
            }
        }
    }
    $empty = @($metrics | Where-Object { !$used.ContainsKey($_) })
    if ($empty.Count) { Add-TriagePerfIssue $Context "$key.empty" "$label no usable samples for $($empty -join ', ')." }
    if ($history -and @($used.Keys | Where-Object { $_ -notlike 'net.*' -and $used[$_] -ge $max }).Count) {
        Add-TriagePerfIssue $Context "$key.limit" "$label reached $max samples per counter. Older intervals may be missing."
    }
}

function Add-TriageVmMove {
    param($Context,$VmEvent,[string]$Role,[string]$EventType,[datetime]$When)
    if ($EventType -notmatch '^(?:Drs)?VmMigratedEvent$' -or $When -lt $Context.Window.Start -or $When -gt $Context.Window.End) { return }
    $source = [string]$VmEvent.SourceHost.Name
    $destination = [string]$VmEvent.Host.Name
    if (!$source -or !$destination -or $source -eq $destination) { return }
    foreach ($name in $source,$destination) {
        if ($name -notmatch '\A[a-z0-9][a-z0-9._-]{0,252}\z' -or (Test-TriageSameHost $name $Context.Config.DpServer)) { return }
    }
    if ($Context.Run.Topology.Migrations.Count -ge 50) {
        Add-TriagePerfIssue $Context 'Migrations' 'Migration history limited to 50 records. Narrow the window and confirm placement.'
        return
    }
    $Context.Run.Topology.Migrations += @([pscustomobject]@{ Role = $Role; Utc = Get-TriageTime $When; From = $source; To = $destination })
}

function Get-TriageHistoryHost {
    param($Context,$Server,$Vm,[string]$Role)
    $field = $Role + 'Esxi'
    $specified = [string]$Context.Config.$field
    $nodes = [ordered]@{}
    if ($specified) { $nodes[$specified] = 'Historical host supplied in Settings' }
    else {
        $moves = @($Context.Run.Topology.Migrations | Where-Object Role -eq $Role | Sort-Object Utc)
        foreach ($move in $moves) {
            $nodes[$move.From] = 'Migration source in the window. Confirm the exact residence interval'
            $nodes[$move.To] = 'Migration destination in the window. Confirm the exact residence interval'
        }
        if (!$nodes.Count -and $Vm.VMHost.Name) {
            $nodes[$Vm.VMHost.Name] = 'Current host only. Historical placement unverified'
        }
    }
    if (!$nodes.Count) { Add-TriagePerfIssue $Context "$Role.host" "$Role historical ESXi placement unavailable." }
    if ($nodes.Count -gt 3) { Add-TriagePerfIssue $Context "$Role.moves" "$Role had multiple migrations. Only three host candidates are sampled." }
    foreach ($name in @($nodes.Keys | Select-Object -First 3)) {
        if (!$name -or $name -notmatch '\A[a-z0-9][a-z0-9._-]{0,252}\z' -or (Test-TriageSameHost $name $Context.Config.DpServer)) { continue }
        $node = $null
        if ($Vm.VMHost.Name -eq $name) { $node = $Vm.VMHost }
        else {
            try {
                $list = @(Invoke-TriagePowerCli $Context 'Get-VMHost' @{ Server=$Server; Name=$name } 3 | Where-Object Name -eq $name)
                if ($list.Count -eq 1) { $node = $list[0] }
            } catch {
                if ($_.Exception -is [OperationCanceledException]) { throw }
                $node = $null
            }
        }
        if (!$node) {
            Add-TriagePerfIssue $Context "$Role.host.$name" "$Role historical host was unavailable or ambiguous. Confirm inventory and access."
            continue
        }
        [pscustomobject]@{ Object = $node; Why = $nodes[$name] }
    }
}

function Read-TriageVmPerformance {
    param($Context,$Server,$Vm,[string]$Role,$HistoryHosts = $null)
    $cfg = $Context.Config
    $watching = $Context.Mode -eq 'Monitor'
    $mode = if ($watching) { 'Recent samples' } else { $cfg.VmMetricMode }
    if ($mode -eq 'Events only') { return }
    $name = [string]$Vm.Name
    $current = $Vm.VMHost
    if (!$watching -and $mode -in 'Incident history','History and recent') {
        Read-TriageStatSet $Context $Server $Vm VM $Role $name History 'Selected guest in the incident window'
        if ($cfg.HostPerformance) {
            if ($null -eq $HistoryHosts) { $HistoryHosts = @(Get-TriageHistoryHost $Context $Server $Vm $Role) }
            foreach ($item in $HistoryHosts) {
                $node = $item.Object
                $key = "History|$($node.Name)"
                if ($Context.PerfSeen[$key]) { continue }
                $Context.PerfSeen[$key] = $true
                Read-TriageStatSet $Context $Server $node ESXi $Role $name History $item.Why
            }
        }
    }
    if ($mode -in 'Recent samples','History and recent') {
        Read-TriageStatSet $Context $Server $Vm VM $Role $name 'Real-time' 'Recent samples for the selected VM'
        if ($cfg.HostPerformance -and $current.Name -and !(Test-TriageSameHost $current.Name $cfg.DpServer)) {
            $key = "Now|$($current.Name)"
            if (!$Context.PerfSeen[$key]) {
                $Context.PerfSeen[$key] = $true
                Read-TriageStatSet $Context $Server $current ESXi $Role $name 'Real-time' 'Host at collection time. Check vMotion for earlier samples'
            }
        } elseif ($cfg.HostPerformance) {
            Add-TriagePerfIssue $Context "$Role.current" "$Role current host unavailable or excluded."
        }
    }
}

function Measure-TriageWatchSql {
    param($Context)
    if (!$Context.Config.WatchSql -or !$Context.Config.TestLogin -or !$Context.Config.SqlHost) { return }
    $con = $cmd = $null
    try {
        $con = New-TriageConnection $Context.Config master $Context.Run.ProbeTag
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $con.Open()
        $opened = [datetime]::UtcNow
        $ms = $clock.Elapsed.TotalMilliseconds
        $cmd = $con.CreateCommand()
        $cmd.CommandTimeout = $Context.Config.Timeout
        $cmd.CommandText = "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName'));"
        $clock.Restart()
        $reply = [string]$cmd.ExecuteScalar()
        $roundTrip = $clock.Elapsed.TotalMilliseconds
        if (!$reply) { throw 'SQL identity unavailable.' }
        if (!$Context.Run.RespondingInstance) { $Context.Run.RespondingInstance = $reply }
        elseif ($Context.Run.RespondingInstance -ne $reply) {
            Add-TriagePerfIssue $Context Route 'The SQL receiver changed during the watch. Review routing and analyze the instances separately.'
            return
        }
        Add-TriageSqlTiming $Context Master $opened $ms $roundTrip
    } catch {
        Add-TriagePerfIssue $Context WatchSql 'The optional SQL timing probe failed. Run Site and SQL separately to check connectivity and login.'
    } finally {
        if ($cmd) { $cmd.Dispose() }
        if ($con) { $con.Dispose() }
    }
}

function Read-TriageWatchFrame {
    param($Context,$Server,$Targets)
    $Context.PerfSeen = @{}
    $facts = @()
    foreach ($target in $Targets) {
        $role = $target.Role
        if (@($Targets | Where-Object Name -eq $target.Name).Count -ne 1) {
            Add-TriagePerfIssue $Context "$role.duplicate" "$role shares an inventory name. Use distinct VM names."
            continue
        }
        try {
            $matchesFound = @(Invoke-TriagePowerCli $Context 'Get-VM' @{ Server=$Server; Name=$target.Name } 3 | Where-Object Name -eq $target.Name)
            if ($matchesFound.Count -ne 1) { throw 'Unverified guest.' }
            $vm = $matchesFound[0]
            $hostName = [string]$vm.VMHost.Name
            $old = $Context.Placement[$role]
            if ($old.Id -and $vm.Id -ne $old.Id) { throw 'Changed guest ID.' }
            if ($old.Host -and $hostName -and $old.Host -ne $hostName) {
                Add-TriageCheck $Context "WatchMove.$role" "$role host changed during watch" Warning "$($old.Host) to $hostName at $(Get-TriageTime)." 'Confirm the move and timing with vCenter events. Compare the two hosts separately.' VMware
            }
            $Context.Placement[$role] = @{ Host = $hostName; Id = $vm.Id }
            $facts += @([pscustomobject]@{ Role = $role; Name = $target.Name; Host = $hostName; Power = [string]$vm.PowerState; Cpus = [int]$vm.NumCpu })
            Read-TriageVmPerformance $Context $Server $vm $role
        } catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            Add-TriagePerfIssue $Context "$role.watch" "$role could not be verified or sampled. Check the VM identity and vCenter permissions."
        }
    }
    $Context.Run.Topology.VmFacts = $facts
    Measure-TriageWatchSql $Context
}

function Start-TriageVmWatch {
    param($Context,$Server,$Targets)
    $duration = $Context.Config.WatchSeconds
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $round = 0
    do {
        $round++
        $next = $timer.Elapsed.TotalSeconds + 20
        $pct = 8 + 80 * [math]::Min(1.0,($timer.Elapsed.TotalSeconds / $duration))
        Set-TriageProgress $Context $pct "Reading real-time VM and ESXi samples, refresh $round"
        Read-TriageWatchFrame $Context $Server $Targets
        if ($Context.Progress) {
            $Context.Progress.Frame = @(Get-TriageOrderedSeries $Context)
            $Context.Progress.Refresh = $round
            if ($Context.Progress.Pump) { & $Context.Progress.Pump $pct "Updated guest and host counters  ·  refresh $round" }
        }
        if ($timer.Elapsed.TotalSeconds -ge $duration) { break }
        # Keep dispatching UI input between bounded reads, including Cancel.
        $until = [math]::Min([double]$duration,$next)
        while ($timer.Elapsed.TotalSeconds -lt $until) {
            if ($Context.Progress.Pump) {
                $pct = 8 + 80 * $timer.Elapsed.TotalSeconds / $duration
                $left = [int][math]::Ceiling($until - $timer.Elapsed.TotalSeconds)
                & $Context.Progress.Pump $pct "ESXi watch  ·  refresh $round  ·  next sample in $left s"
            }
            [Threading.Thread]::Sleep(150)
        }
    } while ($true)
    Add-TriageCheck $Context Watch 'Real-time ESXi watch' Info "$round refreshes. A refresh can return samples already seen or no new data." 'Review the latest UTC sample and interval. Live counters can arrive late. Use a historical window to investigate an earlier incident.' Performance
}

function Invoke-TriageVmMonitor {
    param($Config,$Progress,[pscredential]$Credential)
    try {
        if (!$Config.VmwareEnabled -or !(Get-TriageScopes $Config.Focus).Virtualization -or !$Config.VCenter -or !$Credential) {
            throw 'Enable VMware for a site SQL area and sign in for this watch.'
        }
        $cfg = $Config.PSObject.Copy()
        $cfg.Center = ''
        $cfg.Hours = 1
        $ctx = New-TriageContext $cfg Monitor $Progress
        $start = [datetime]::UtcNow
        $ctx.Window.Start = $start.AddMinutes(-10)
        try {
            Set-TriageProgress $ctx 3 'Connecting to the approved vCenter for this watch'
            Read-TriageVmware $ctx $Credential
        } catch [OperationCanceledException] {
            Add-TriageCheck $ctx WatchStop 'Watch stopped' Info 'Stopped by operator. Partial evidence retained.' 'Check the sample time and coverage before drawing conclusions.' Coverage
        }
        $ctx.Progress = $null
        $ctx.Run.FromUtc = Get-TriageTime $ctx.Window.Start
        $ctx.Run.ToUtc = Get-TriageTime
        $ctx.Run.Window = "Recent samples  ·  $($ctx.Run.FromUtc) to $($ctx.Run.ToUtc)"
        Complete-TriageRun $ctx
    } finally {
        if ($Credential) { $Credential.Password.Dispose() }
    }
}
