function Get-TriageAdvice {
    param([string]$Signal)
    switch -Regex ($Signal) {
        '^HA transition' { return 'Refresh Site Server Status and review FailoverMgr on both servers. On the passive server follow setup into SiteComp and FailoverMgr. Attach the first native error and exact step.' }
        '^DP validation' { return 'Match the package, revision and hash at the source and distribution point. Check SMSdpmon and smsdpprov before planning any redistribution.' }
        '^DP transfer|DP web service' { return 'Compare distmgr and PkgXferMgr with the selected distribution point logs, free space, IIS events and HTTP status. Identify the first failed transfer and its job ID.' }
        '^VM ' { return 'Ask the virtualization owner to verify the event time, affected VM, historical ESXi placement and any guest impact. Compare Windows and SQL events before linking it to the incident.' }
        'SQL driver' { return 'Verify the installed product version against the site release and the bitness of the consuming component. Try the optional validated ODBC comparison from the same node.' }
        'Probe rejected' { return 'The tool login failed. Confirm the probe marker, receiving instance, time and SQL ERRORLOG state separately from native site activity.' }
        'Login rejected|Windows authentication' { return 'Match the exact account and client with the SQL ERRORLOG reason and state. Check clock alignment, domain reachability and the service principal for the listener with the DBA and AD team. Avoid speculative permission changes.' }
        'TLS or handshake' { return 'Compare the SQL certificate name, expiry and trust chain on the affected computer with the requested listener. Check Schannel on both hosts and the driver version. Keep TLS validation enabled.' }
        'Name mismatch' { return 'Identify whether the provider reports TLS or Kerberos. Verify the listener against the certificate names and registered SQL service principal.' }
        'Transport|Name resolution|SQL client' { return 'Validate the configured FQDN and static port against the actual listener. Compare DNS, TCP and SQL results from the same computer. Review service transitions and network changes at the failure time.' }
        'Database access|SQL transition|View access' { return 'Check the catalog name, state, user access, writable primary and the login effective at the time. Compare SQL startup or failover times to the first failed request.' }
        'Setup' { return 'Find the first actionable failure or rollback before the setup summary. Separate old shortcut cleanup from database configuration. Confirm the final exit status and installed site version.' }
        'Client WMI|Client or MP' { return 'Confirm the assigned site, management point, SMS Agent Host and root\ccm. Compare registration and policy evidence with one healthy client in the same boundary group.' }
        'Content delivery|Detection|Application' { return 'Trace one deployment type and content ID from detection to distribution point selection, transfer, execution and post-install detection. Match the installer exit code with its own log.' }
        'Update' { return 'Identify the failing phase. Compare site sync, software update point selection, scan, applicability, enforcement, maintenance window and reboot evidence for one update.' }
        'Replication' { return 'Compare the same link and backlog at both sites. Check database replication status and rcmctrl.log separately from file transfer status.' }
        'Task sequence' { return 'Find the first failed step in smsts.log and preserve the preceding command result, phase and content ID. Redact sensitive arguments before sharing.' }
        'Disk space' { return 'Compare free space on the affected source and destination volumes with package size, cache and staging requirements.' }
        'Access denied' { return 'Identify the caller, resource and operation. Compare effective access with a known-good peer before proposing any permissions change.' }
        'Service' { return 'Check Service Control Manager events and the component log for the first exit code and any immediately preceding dependency failure.' }
        default { return 'Look up the first specific error in the original source. Compare the same operation and time with a working peer.' }
    }
}

function Get-TriageCorrelation {
    param($Run, [object[]]$Retries)
    if (!$Retries.Count -or !$Retries[0].Utc) { return }
    $times = @($Retries | ForEach-Object { [datetimeoffset]::Parse($_.Utc).UtcDateTime })
    $pointer = 0
    $peer = [string]$Run.Topology.PeerSite
    $peerOnly = $peer -and !(Test-TriageSameHost $peer $Run.SqlNode)
    $near = 0
    $nameHits = 0
    $example = ''
    $native = ''
    $nameDetail = ''
    # Both lists are sorted in UTC. Do not associate the nearest login by time alone.
    foreach ($row in $Run.Records) {
        if (!$row.Utc -or $row.Signal -notin 'Login rejected','Windows authentication','Database access','TLS or handshake','SQL transition','Transport or timeout','Name resolution','SQL driver','HA transition','VM storage','VM network','VM power','VM availability','VM migration','VM snapshot','VM heartbeat','VM guest','Login observed') { continue }
        if ($row.Source -match '^VMware/Peer|^Peer-' -or ($row.Source -match 'VmEvents\.csv|SqlLogins\.csv' -and $row.Detail -match '^Peer VM|selected host False / peer True')) { continue }
        if ($row.Source -notmatch 'VmEvents\.csv|VMware/|SqlLogins\.csv|FailoverMgr\.|ERRORLOG|/(?:Application|System)|\.evtx$|sitecomp\.|smsexec\.' ) { continue }
        if ($row.Source -match '^Export/(?:Peer|DP)-' -or
            ($peerOnly -and $row.Source -match '^([^/]+)/(?:Application|System)$' -and (Test-TriageSameHost $Matches[1] $peer))) { continue }
        $when = [datetimeoffset]::Parse($row.Utc).UtcDateTime
        while ($pointer -lt $times.Count -and $times[$pointer] -lt $when.AddSeconds(-120)) { $pointer++ }
        if ($pointer -ge $times.Count -or $times[$pointer] -gt $when.AddSeconds(120)) { continue }
        $near++
        if (!$example) { $example = "$($row.Time) / $($row.Source) / $($row.Signal)" }
        if (!$native -and $row.Source -match 'ERRORLOG' -and $row.Signal -eq 'Login rejected' -and $row.Detail -match '\bState\s*:\s*\d+') {
            $native = "$($row.Time) / $($row.Source) / $(Protect-TriageText $row.Detail 220)"
        }
        if ($Run.ExpectedNetwork -and $row.Signal -eq 'Login rejected' -and
            $row.Detail -match ("(?i)(?:['""\\])" + [regex]::Escape($Run.ExpectedNetwork) + "['""]")) {
            $nameHits++
            if (!$nameDetail) {
                $example = "$($row.Time) / $($row.Source) / $($row.Signal)"
                $nameDetail = "$($row.Time) / $($row.Source) / $(Protect-TriageText $row.Detail 300)"
            }
        }
    }
    [pscustomobject]@{ Near = $near; MatchingName = $nameHits; Example = $example; Native = $native; NamedLogin = $nameDetail }
}

function New-TriageAction {
    param([string]$Owner, [string]$Title, [string]$Detail)
    [pscustomobject]@{ Owner = $Owner; Title = $Title; Detail = $Detail }
}

function New-TriageWhy {
    param([string]$State, [string]$Question, [string]$Answer)
    [pscustomobject]@{ State = $State; Question = $Question; Answer = $Answer }
}

function Add-TriageRoleAdvice {
    param($Run,$Checks,$Actions,$Observations,[object[]]$Retries)
    $top = $Run.Topology
    $ha = $Run.Focus -eq 'Site server HA' -or ($Run.Focus -eq 'All areas' -and
        ($top.SiteRole -in 'Active site server','Passive site server','Passive candidate' -or $top.PeerSite))
    if ($top.RightsReview -eq 'Verified by DBA') {
        $Observations.Add('The DBA reports adequate SQL rights. Preserve this result and confirm the same principal and instance were reviewed. No grant is recommended from this evidence.')
    }
    if ($top.TraceScope -in 'Login filter returned no rows','Login-filtered capture') {
        $Observations.Add('A login-name filter limits this capture. A different caller, a reused connection, the wrong instance, capture timing or a failure before login can leave it empty.')
    }
    if ($top.Trace -or $top.TraceScope -in 'Login filter returned no rows','Login-filtered capture' -or ($ha -and $Retries.Count)) {
        $Actions.Insert(0,(New-TriageAction 'DBA' 'Validate the SQL capture with a control' 'On the instance behind the configured name and port, use a short approved login capture with success and failure events and no login-name filter. Start before a fresh probe. Match the tool marker, source and time. Then isolate the native SCCM retry. Check active sessions for connection reuse.'))
        $Actions.Insert(1,(New-TriageAction 'SCCM + DBA' 'Locate the first failing layer' 'If the control is missing, verify capture coverage, listener routing, DNS, aliases and port. If only native attempts are missing, verify the emitting host, service, loaded driver, TLS and SSPI. For a rejection, recover SQL ERRORLOG state and client. For a successful login, check site catalog and read results.'))
        if ($top.Trace.Selected -gt 0) {
            $Observations.Add('The selected diagnostic marker was seen. It identifies this probe only. Confirm host and instance before correlating other traffic.')
        }
    }
    if ($ha) {
        $Observations.Add('The SQL prerequisite concerns the Setup user. The site service can use another identity, driver, route or catalog. A passive server must be able to read the shared site database.')
        if ($top.InstallState -in 'Installation completed / Post Installation not started','Post Installation in progress','Post Installation failed') {
            $Observations.Add("Reported installation phase $($top.InstallState). Refreshed nodes $($top.NodeState). Verify progress at the post-installation handoff. Promotion is a separate manual operation.")
        }
        $Actions.Insert(0,(New-TriageAction 'SCCM admin' 'Verify passive post-installation' 'Refresh Monitoring → Site Server Status. Verify both servers show OK and confirm roles on Sites → Nodes. On the passive server follow ConfigMgrSetup.log into SiteComp.log and FailoverMgr.log from installation completion through the retry. Compare FailoverMgr.log on the active server. Confirm which host produced each error. Do not promote as a test.'))
        $Actions.Add((New-TriageAction 'Site owner' 'Compare both nodes' 'Run Site server HA locally on each server. Compare HA nodes for release, ODBC product, domain, listener, resolved addresses, SQL destination and site database. Check the remote library and service connection point placement. Confirm setup source matches the active build.'))
    }
    if ($Checks['OdbcProbe'].Status -eq 'Failed' -and $Checks['Database'].Status -eq 'Passed') {
        $Actions.Insert(0,(New-TriageAction 'Site owner' 'Investigate the driver difference' 'The .NET database check passed but the ODBC comparison failed. Match the driver, provider error, effective target and certificate name before changing SQL permissions.'))
    }
    if ($Checks['TimeSpread'].Status -in 'Warning','Unknown') {
        $Actions.Insert(0,(New-TriageAction 'Windows admin' 'Verify clock alignment' 'Review Clocks for offsets and uncertainty. Compare Windows Time Service events at the incident and the time zones used to read each source before ordering retries. Do not adjust clocks from a single measurement.'))
    }
    if ($Run.Records.Signal -match '^VM ') {
        $Observations.Add('VMware events are time-correlated leads. Confirm which guest or host was affected, including migrations, before assigning cause.')
        $Actions.Add((New-TriageAction 'VMware admin' 'Correlate VM and guest history' (Get-TriageAdvice 'VM availability')))
    }
    if ($Run.Focus -eq 'Distribution point') {
        $Observations.Add('The DP profile uses Windows and content evidence. Use the timeline filter for selected content and verify the exact revision, DP and job ID.')
    }
}

function Get-TriageAnalysis {
    param($Run)
    $profiles = @(Get-TriageProfiles $Run.Focus)
    $primary = $profiles[0]
    $checks = @{}
    foreach ($check in $Run.Checks) { $checks[$check.Id] = $check }
    $failures = @($Run.Checks | Where-Object { $_.Status -eq 'Failed' })
    $warnings = @($Run.Checks | Where-Object { $_.Status -eq 'Warning' -and $_.Category -notin 'Coverage','SMS ACCESS' })
    $gaps = @($Run.Checks | Where-Object { $_.Status -in 'Skipped','Unknown' -or ($_.Status -eq 'Warning' -and $_.Category -eq 'Coverage') })
    $retries = @($Run.Records | Where-Object { $_.Source -match 'sitecomp\.' -and $_.Signal -in 'SMS ACCESS','Site connection','Site read retry' })
    $setup = @($Run.Records | Where-Object { $_.Signal -eq 'Setup housekeeping' })
    $marker = @($Run.Records | Where-Object { $_.Signal -eq 'Setup marker' })
    $errors = @($Run.Records | Where-Object { $_.Signal -notin 'Setup housekeeping','Setup marker','Setup progress','SQL success clue','HA activity','DP success clue','Content match','Probe observed','Login observed','VM migration','VM snapshot','SMS ACCESS','Site connection','Site read retry','Unknown SQL' })
    $direct = @($retries | Where-Object { $_.Signal -in 'SMS ACCESS','Site connection' })
    $sqlGuide = (Get-TriagePlaybooks)[0]
    if ($retries.Count -and $Run.Focus -ne 'Site server HA') { $primary = $sqlGuide }
    elseif ($Run.Focus -eq 'All areas' -and $errors.Count) {
        $areaName = switch -Regex ($errors[0].Signal) {
            '^HA ' { 'Site server HA'; break }
            '^DP ' { 'Distribution point'; break }
            'Client|WMI' { 'Client health and policy'; break }
            'Application|Detection|Content' { 'Applications and content'; break }
            'Update' { 'Software updates'; break }
            'Setup' { 'Setup and servicing'; break }
            'Task sequence' { 'OS deployment'; break }
            'Replication' { 'Site roles and replication'; break }
            default { 'Site and SQL' }
        }
        $primary = ($profiles | Where-Object Name -eq $areaName)[0]
    }
    $correlation = Get-TriageCorrelation $Run $retries
    $actions = [Collections.Generic.List[object]]::new()
    $whys = [Collections.Generic.List[object]]::new()
    $observations = [Collections.Generic.List[string]]::new()
    $title = 'No decisive failure in this sample'
    $summary = 'Check coverage, timestamps and role selection. A quiet sample cannot establish service recovery.'
    $state = 'Open'
    $scope = 'No direct service-account database test in this result.'
    $db = $checks['Database']
    $endpoint = $checks['Endpoint.Database']
    if ($Run.ServiceMatch) { $endpoint = $db; $db = $null }
    if ($endpoint) { $scope = "Endpoint database test: $($endpoint.Status). $($endpoint.Detail)" }
    if ($db) { $scope += " User database test: $($db.Status)." }
    if ($Run.Mode -eq 'Example') { $scope = 'Training example only. No live probes or real incident data.' }
    elseif ($Run.Mode -eq 'Screenshots') { $scope = 'Screenshot evidence only. No live probes. Clock alignment and time zones have not been independently verified.' }
    elseif ($Run.Mode -eq 'Capture') { $scope = 'SQL Extended Events review. Host and application values come from the client. Match the receiving instance, time and login before assigning cause.' }
    elseif ($Run.Mode -eq 'Files') { $scope = 'Files only. All times depend on source timestamps and selected time zones. No live probes.' }
    elseif (!$checks.ContainsKey('Database') -and !$Run.ServiceMatch -and !$checks.ContainsKey('Identity')) { $scope = 'Local endpoint checks and selected logs. SQL is outside this investigation profile.' }

    if ($retries.Count) {
        $first = $retries[0].Time
        $last = $retries[-1].Time
        $title = 'Site Component Manager could not connect to SQL'
        if (!$direct.Count) { $title = 'Site Component Manager could not read site information' }
        $summary = "Site connection or read failures appear from $first to $last. The incident may extend beyond this sample."
        if ($Run.Case.Summary) { $summary = $Run.Case.Summary }
        $observations.Add("Site evidence: $($retries.Count) retained messages across connection, SMS ACCESS and site-read steps. Several messages can describe one attempt.")
        if ($correlation -and $correlation.Near) {
            $clueLabel = if ($correlation.Near -eq 1) { 'clue' } else { 'clues' }
            $observations.Add("$($correlation.Near) retained $clueLabel within two minutes of a retry. $($correlation.MatchingName) login messages contain the expected account name. Example: $($correlation.Example). Verify domain, client and reason. Timing alone cannot identify the caller.")
            if ($correlation.Native) { $observations.Add("Nearby server state · $($correlation.Native) Verify its adjacent reason and client in the original file. Concurrent connections can produce unrelated states.") }
            if ($correlation.NamedLogin) { $observations.Add("Expected name in a login message · $($correlation.NamedLogin) Verify the full domain and source address.") }
        } elseif (!$Run.Case) {
            $observations.Add('No corroborating SQL or Windows clue was retained within two minutes. Check clock offsets, permissions, rollover and sampling limits.')
        }
        $actions.Add((New-TriageAction 'DBA' 'Recover the native SQL reason' 'Align both clocks. Preserve current and rotated SQL ERRORLOG, plus Application and System events on both hosts. Match the site client address and account. For 18456 capture the adjacent state and reason. With no matching SQL entry, check coverage and the pre-login path.'))
        $actions.Add((New-TriageAction 'SCCM admin' 'Bound the incident' 'Locate the last good database read before the first failed request and the first confirmed success afterward. Inspect sitecomp.log and sitecomp.lo_, smsexec.log, smsdbmon.log and SMSProv.log. Check Component Status for related failures.'))
        if ($Run.Case.Timing) { $observations.Add([string]$Run.Case.Timing) }
        if ($retries[0].Utc -and $retries[-1].Utc) {
            $successes = @($Run.Records | Where-Object { $_.Signal -eq 'SQL success clue' -and $_.Source -match 'sitecomp\.' -and $_.Utc })
            $before = $successes | Where-Object { $_.Utc -lt $retries[0].Utc } | Select-Object -Last 1
            $after = $successes | Where-Object { $_.Utc -gt $retries[-1].Utc } | Select-Object -First 1
            if ($before) { $observations.Add("Last earlier success clue · $($before.Time) / $($before.Source). Verify that it concerns this site and operation.") }
            if ($after) { $observations.Add("First later success clue · $($after.Time) / $($after.Source). Check sustained successful site reads and Component Status before declaring recovery.") }
        }
    } elseif (!$errors.Count -and $Run.Records.Signal -contains 'Unknown SQL') {
        $title = 'A SQL error needs more context'
        $summary = 'The retained message has no native SQL reason. Check surrounding lines and matching SQL or Windows events.'
        $actions.Add((New-TriageAction 'DBA' 'Find the original error' 'Preserve the active and previous SQL ERRORLOG. Compare the first failed operation, exact time, database, client and login before proposing a cause.'))
    }
    if ($setup.Count) {
        $text = 'Setup housekeeping is a separate lead.'
        if ($setup.Detail -match 'delete program group.+error 2\b') {
            $text += ' Win32 error 2 means file not found. Removing a missing old program group does not explain the SQL connection failure.'
        }
        if ($marker.Count) { $text += ' A setup completion marker also appears. Verify the full exit status.' }
        $observations.Add($text)
        if (!$retries.Count -and !$errors.Count -and !$failures.Count -and $Run.Records.Signal -notcontains 'Unknown SQL') {
            $title = 'Setup housekeeping needs context'
            $summary = 'Check the full setup outcome and any later component failures before attributing an outage to console or shortcut messages.'
        }
    }
    if ($Run.Mode -eq 'Capture' -and $Run.Topology.Trace) {
        $trace = $Run.Topology.Trace
        $Observations.Add("Capture includes $($trace.InWindow) events in the review window, $($trace.Probes) tagged diagnostic events and $($trace.Site) non-tool events naming the selected site host. A client-supplied host name alone cannot identify SCCM.")
        if (!$errors.Count -and $checks.ContainsKey('XeMarker')) {
            $title = 'The control login is missing from the capture'
            $summary = 'Check the tagged connection, receiving node, filter and dropped events. An empty site result is inconclusive until the control appears.'
        } elseif (!$errors.Count -and !$trace.Site) {
            $title = 'No confirmed site activity in this capture'
            $summary = 'Check the instance, time range, host filter and marker. Reused connections and failures before login can leave no matching login event.'
        } elseif (!$errors.Count) {
            $title = 'Login activity from the selected host'
            $summary = 'Verify the application and actual login against the site retry. Confirm the target catalog and a successful site read separately.'
        }
    }
    if ($Run.Case.Gap) { $observations.Add([string]$Run.Case.Gap) }
    if ($failures.Count) {
        $lead = $failures[0]
        if (!$retries.Count) { $title = "Current check failed: $($lead.Name)"; $summary = $lead.Detail }
        $observations.Add("At collection time: $($lead.Name) — $($lead.Detail) A current failure may have a different cause from a past outage.")
        foreach ($item in ($failures | Select-Object -First 3)) {
            $actions.Add((New-TriageAction 'Operator' ("Verify " + $item.Name) $item.Next))
        }
    }
    if ($warnings.Count) {
        if (!$retries.Count -and !$failures.Count -and !$errors.Count -and $Run.Mode -ne 'Capture') {
            $title = 'Review ' + $warnings[0].Name
            $summary = $warnings[0].Detail
        }
        foreach ($warning in ($warnings | Select-Object -First 3)) {
            $observations.Add("Current check · $($warning.Name) — $($warning.Detail)")
            if ($warning.Next) { $actions.Add((New-TriageAction 'Operator' ("Review " + $warning.Name) $warning.Next)) }
        }
    }
    if ($errors.Count) {
        $clue = $errors[0]
        if (!$retries.Count -and !$failures.Count) {
            $title = "Investigate $($clue.Signal.ToLowerInvariant())"
            if ($clue.Signal -eq 'Review') { $title = 'Review the first unclassified log entry' }
            $summary = "First retained clue: $($clue.Time) / $($clue.Source). $($clue.Detail)"
        }
        $observations.Add("Other retained signals: " + ((@($errors.Signal | Select-Object -Unique -First 6)) -join ', ') + '. Check the source before assigning cause.')
        foreach ($kind in ($errors.Signal | Select-Object -Unique -First 3)) {
            $actions.Add((New-TriageAction 'Investigator' "Review $kind" (Get-TriageAdvice $kind)))
        }
    }
    if ($db.Status -eq 'Passed' -and $endpoint.Status -eq 'Failed') {
        $title = 'User connected, endpoint check failed'
        $summary = 'The same database was reachable for the user. Compare the service login result, client host, time, driver, authentication scheme and server-side reason.'
        $actions.Insert(0,(New-TriageAction 'DBA + SCCM' 'Isolate the identity difference' 'Confirm both attempts reached the same instance from the same host. Match the endpoint failure to its server-side reason. Validate the documented site account requirements with the DBA. Do not infer a missing grant solely from a user success.'))
    } elseif ($endpoint.Status -eq 'Passed') {
        $observations.Add('The service-context database connection succeeded at collection time. Verify that the real SCCM component recovered and its driver can perform the required operation.')
    }
    if ($checks.ContainsKey('EndpointGuard')) {
        $title = 'Endpoint test was not performed'
        $summary = $checks['EndpointGuard'].Detail
    }
    if ($retries.Count -or $checks.ContainsKey('Database') -or $checks.ContainsKey('EndpointGuard')) {
        if ($retries.Count -or $primary.Name -ne 'Site and SQL') {
            $actions.Add((New-TriageAction 'SCCM + DBA' 'Compare connection paths' $sqlGuide.Isolate))
        }
        if (!$endpoint -or $endpoint.Status -ne 'Passed') {
            $actions.Add((New-TriageAction 'Site owner' 'Verify the endpoint account' 'Check the service Log On account. LocalSystem normally presents the site computer account to remote SQL. Use an authorized run under the existing identity on the site server, then compare with a user run. Inspect SQL original login and the requested database.'))
        }
    }
    if ($setup.Count -or $Run.Focus -eq 'Setup and servicing') {
        $actions.Add((New-TriageAction 'Change owner' 'Check setup independently' 'Check the first failed prerequisite, rollback, final result and any change to database target, static port, SQL driver or trust. Compare with a known good read after setup. Do not reinstall or roll back based on Start Menu errors.'))
    }
    if (!$retries.Count) {
        $actions.Add((New-TriageAction 'Operator' $primary.Question $primary.Start))
        $actions.Add((New-TriageAction 'Investigator' 'Isolate the failing stage' $primary.Isolate))
    }
    Add-TriageRoleAdvice $Run $checks $actions $observations $retries
    $performance = $Run.Topology.Performance
    $hot = @($performance | Where-Object Alerts -gt 0)
    if ($performance.Count) {
        $observations.Add("Performance series measured $($performance.Count). Series reaching a review threshold $($hot.Count). Current SQL probe times describe this computer only.")
        if ($hot.Count) {
            $peak = $hot[0]
            $observations.Add("$($peak.Role) $($peak.Kind) / $($peak.Label) peaked at $($peak.Peak) $($peak.Unit) at $($peak.PeakUtc). $($peak.Placement).")
            $actions.Add((New-TriageAction 'Performance owner' 'Investigate the measured peak' "$($peak.Hint) Compare a known healthy window and identify which layer slowed first."))
        }
        $overlap = @($performance | Where-Object Overlap -gt 0)
        if ($overlap.Count) {
            $observations.Add("A site symptom or slow SQL probe occurred in a flagged VMware sample interval ending $($overlap[0].FirstOverlap). A rollup can hide short spikes. Check clocks and the VM location before drawing conclusions.")
            $actions.Add((New-TriageAction 'VMware and SCCM' 'Validate the time overlap' 'Confirm where the VM ran, including vMotion, and compare the same interval with guest counters, SQL timing, storage events and adjacent healthy samples.'))
        }
    }
    if ($Run.Mode -eq 'Example' -and $performance.Count) {
        $title = 'Disk latency peaked during the site retry'
        $summary = 'The guest and host both show higher latency. Confirm the VM location and the affected disk before attributing cause.'
    }
    if ($Run.Mode -eq 'Monitor') {
        $title = if (!$performance.Count) { 'No usable performance samples' } elseif ($hot.Count) { 'Review the flagged performance intervals' } else { 'Review the live performance samples' }
        $summary = 'The watch measures recent counters for selected guests and hosts. Check sample age, current placement and data gaps before attributing SCCM latency.'
        $scope = 'Real-time VMware watch. Optional SQL timings use the current Windows identity on the GUI computer. No Extended Events session or SCCM service test is started.'
        $actions.Insert(0,(New-TriageAction 'VMware owner' 'Confirm collection and placement' 'Inspect Performance for the sample window, compare the selected guest with its ESXi host, and review any gaps. Use Site and SQL for incident logs and historical counter collection.'))
    }
    if ($gaps.Count) { $observations.Add("$($gaps.Count) incomplete, unavailable or skipped checks. See collection details for the limits of this result.") }
    $actions.Add((New-TriageAction 'Incident owner' 'Prove recovery' $primary.Verify))

    if ($retries.Count) {
        $explanation = 'The site read failed. The retained excerpt does not establish whether the connection opened.'
        if ($direct.Count) { $explanation = 'Site Component Manager logged a failed SQL connection while retrieving site information. The impact beyond this component is unknown.' }
        $whys.Add((New-TriageWhy 'Observed' 'Why did the site read fail?' $explanation))
        if ($Run.Records.Signal -contains 'Site read retry') {
            $answer = 'GetSCF could not read site information. Check the retry message for the requested delay.'
            if ($retries.Detail -match 'retry in 5 seconds') { $answer = 'GetSCF could not read site information and scheduled another attempt in five seconds. Retrying is a symptom.' }
            $whys.Add((New-TriageWhy 'Observed' 'Why did the messages repeat?' $answer))
        } else {
            $whys.Add((New-TriageWhy 'Open' 'Did the next attempt recover?' 'Find the next site operation and compare the last success with the first failure.'))
        }
        $question = 'Why did the SQL connection fail?'
        if (!$direct.Count) { $question = 'Did SQL accept the connection?' }
        $answer = 'The site message alone cannot distinguish a listener failure, TLS, Windows authentication or database availability. Obtain a matching native error and source address.'
        if ($correlation -and $correlation.Near) { $answer = "Lead: $($correlation.Example). Check exact login, client address and server state before assigning cause." }
        $whys.Add((New-TriageWhy 'Open' $question $answer))
        if ($Run.Focus -eq 'Site server HA') {
            $whys.Add((New-TriageWhy 'Test' 'How could Setup pass while the site service retries?' 'The prerequisite checks the user running Setup. Match the later Site Component Manager process, original SQL login, driver, actual destination and first post-installation error. A green check cannot prove later service access.'))
        } else {
            $whys.Add((New-TriageWhy 'Test' 'Why did it happen at that time?' 'Compare the last healthy read with SQL restart or failover, DNS, certificate, service identity and setup history. Look for successful site reads after any proposed change.'))
        }
    } elseif ($Run.Mode -eq 'Monitor') {
        $whys.Add((New-TriageWhy 'Evidence' 'What did the watch measure?' "$title. Review the actual sample interval and UTC time."))
        $whys.Add((New-TriageWhy 'Open' 'Why was SCCM slow?' 'Match an affected SCCM operation to SQL connection and response timings on the affected server.'))
        $whys.Add((New-TriageWhy 'Test' 'Could host contention explain it?' 'Compare CPU ready, swap rates, disk latency and drops on the guest and host at that time.'))
        $whys.Add((New-TriageWhy 'Open' 'Why did performance change?' 'Check historical placement, other workloads, snapshots, storage and network changes against a known healthy baseline.'))
    } else {
        $whys.Add((New-TriageWhy 'Evidence' 'Why was this case opened?' "$title. $summary"))
        $whys.Add((New-TriageWhy 'Test' 'Why did this stage fail?' $primary.Start))
        $whys.Add((New-TriageWhy 'Open' 'Why was this endpoint or role affected?' $primary.Isolate))
        $whys.Add((New-TriageWhy 'Test' 'Why did the behavior change?' 'Compare the last known good operation and a healthy peer with the first failing operation. Match the revision, policy, account, timestamps and maintenance history.'))
    }
    $whys.Add((New-TriageWhy 'Open' 'Why might the issue recur?' 'Review monitoring and change history for a missed warning. Document the verified cause, corrective action, owner and a repeatable recovery test. Leave unverified links open.'))
    [pscustomobject]@{
        Title = $title; Summary = $summary; State = $state; Scope = $scope; Gaps = $gaps.Count; Failures = $failures.Count
        Observations = $observations.ToArray(); Actions = $actions.ToArray(); Whys = $whys.ToArray()
    }
}
