function Get-TriageAdvice {
    param([string]$Signal)
    switch -Regex ($Signal) {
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
    $near = 0
    $nameHits = 0
    $example = ''
    $native = ''
    $nameDetail = ''
    # Both lists are sorted in UTC. Do not associate the nearest login by time alone.
    foreach ($row in $Run.Records) {
        if (!$row.Utc -or $row.Signal -notin 'Login rejected','Windows authentication','Database access','TLS or handshake','SQL transition','Transport or timeout','Name resolution') { continue }
        if ($row.Source -notmatch 'ERRORLOG|/(?:Application|System)|\.evtx$|sitecomp\.|smsexec\.' ) { continue }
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
    $errors = @($Run.Records | Where-Object { $_.Signal -notin 'Setup housekeeping','Setup marker','Setup progress','SQL success clue','SMS ACCESS','Site connection','Site read retry','Unknown SQL' })
    $direct = @($retries | Where-Object { $_.Signal -in 'SMS ACCESS','Site connection' })
    $sqlGuide = (Get-TriagePlaybooks)[0]
    if ($retries.Count) { $primary = $sqlGuide }
    elseif ($Run.Focus -eq 'All areas' -and $errors.Count) {
        $areaName = switch -Regex ($errors[0].Signal) {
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
    elseif ($Run.Mode -eq 'Screenshots') { $scope = 'Screenshot evidence only. No live probes. Source clocks and time zones are unverified.' }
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
            $observations.Add("$($correlation.Near) retained clues within two minutes of a retry. $($correlation.MatchingName) login messages contain the expected account name. Example: $($correlation.Example). Verify domain, client and reason. Timing alone cannot identify the caller.")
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
        if (!$retries.Count -and !$failures.Count -and !$errors.Count) {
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
        $whys.Add((New-TriageWhy 'Test' 'Why did it happen at that time?' 'Compare the last healthy read with SQL restart or failover, DNS, certificate, service identity and setup history. Look for successful site reads after any proposed change.'))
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
