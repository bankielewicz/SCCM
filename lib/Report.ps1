function ConvertTo-TriageHtml {
    param($Value)
    [Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-TriagePill {
    param([string]$Label)
    $style = ''
    if ($Label -in 'Passed','Failed','Unknown','Info','Skipped','Warning','Observed','Test','Open') { $style = $Label.ToLowerInvariant() }
    '<span class="pill {0}">{1}</span>' -f $style,(ConvertTo-TriageHtml $Label)
}

function Get-TriageStepHtml {
    param([object[]]$Items, [switch]$Why)
    $n = 0
    foreach ($item in $Items) {
        $n++
        if ($Why) { $name = $item.Question; $detail = $item.Answer; $label = $item.State }
        else { $name = $item.Title; $detail = $item.Detail; $label = $item.Owner }
        '<div class="step"><div class="num">{0}</div><div><div class="row"><h3>{1}</h3>{2}</div><p>{3}</p></div></div>' -f $n,
            (ConvertTo-TriageHtml $name),(Get-TriagePill $label),(ConvertTo-TriageHtml $detail)
    }
}

function Get-TriagePerfHtml {
    param($Run)
    $data = $Run.Topology.Performance
    if (!$data.Count) { return '' }
    $body = [Text.StringBuilder]::new()
    [void]$body.AppendLine('<div id="performance"><h3>Performance over time</h3><p class="note">Times are UTC. Orange dots meet a review threshold. Vertical lines mark overlap with a site symptom or a slow SQL probe. Gaps in the line indicate missing intervals. Select a series for the trend and its limits. Peaks and time overlap alone cannot establish a cause.</p>')
    foreach ($m in $Run.Topology.Migrations) {
        [void]$body.AppendLine(('<p class="scope">{0}</p>' -f (ConvertTo-TriageHtml "$($m.Role) migration at $($m.Utc) from $($m.From) to $($m.To). Check the placement at the exact incident time.")))
    }
    $index = 0
    foreach ($s in $data) {
        $index++
        $expand = if ($index -le 2) { ' open' } else { '' }
        $plot = Get-TriagePerfPlot $s
        $title = "$($s.Origin) / $($s.Role) $($s.Kind) / $($s.Label) / peak $($s.Peak) $($s.Unit)"
        $flags = if ($s.Overlap) { " / $($s.Overlap) overlapping intervals" } elseif ($s.Alerts) { " / $($s.Alerts) flagged" } else { '' }
        [void]$body.AppendLine(('<details class="metric"{0}><summary>{1}</summary>' -f $expand,(ConvertTo-TriageHtml "$title$flags")))
        $note = "$($s.Entity) / $($s.Count) samples / peak at $($s.PeakUtc). Latest $($s.Latest) $($s.Unit)."
        if ($s.Limit) { $note += " Review threshold $($s.Limit) $($s.Unit)." }
        if ($s.Kind -notin 'SQL client','SCCM log') { $note += " Last sample interval $($s.Interval) seconds." }
        [void]$body.AppendLine(('<p>{0}</p>' -f (ConvertTo-TriageHtml $note)))
        [void]$body.AppendLine(('<svg viewBox="0 0 820 100" role="img" aria-label="{0}">' -f (ConvertTo-TriageHtml $title)))
        [void]$body.AppendLine('<path d="M4 7H816M4 50H816M4 93H816" stroke="#d6e5ea" fill="none"/>')
        if ($plot.Level -ge 0) {
            [void]$body.AppendLine(('<path d="M4 {0}H816" stroke="#bf722a" stroke-dasharray="6 5" fill="none"/>' -f $plot.Level))
        }
        $line = [Text.StringBuilder]::new()
        foreach ($point in $plot.Points) {
            $verb = if ($point.Break) { 'M' } else { 'L' }
            [void]$line.Append(('{0}{1} {2}' -f $verb,$point.X,$point.Y))
        }
        [void]$body.AppendLine(('<path d="{0}" stroke="#00766d" stroke-linejoin="round" fill="none" stroke-width="2.5"/>' -f $line.ToString()))
        foreach ($point in $plot.Points) {
            if ($point.Coincident) {
                [void]$body.AppendLine(('<path d="M{0} 2V98" stroke="#a43d51" stroke-dasharray="3 3" fill="none"/>' -f $point.X))
            }
            $color = if ($point.Hot) { '#bf5518' } else { '#00766d' }
            $radius = if ($point.Hot) { '3.5' } elseif ($s.Count -gt 65) { '1.5' } else { '2.5' }
            [void]$body.AppendLine(('<circle cx="{0}" cy="{1}" r="{2}" fill="{3}"><title>{4}</title></circle>' -f $point.X,$point.Y,$radius,$color,(ConvertTo-TriageHtml $point.Label)))
        }
        [void]$body.AppendLine(('</svg><div class="metricTime"><span>{0}</span><span>{1}</span></div>' -f (ConvertTo-TriageHtml $s.Points[0].Utc),(ConvertTo-TriageHtml $s.LatestUtc)))
        $reason = "$($s.Placement). $($s.Hint)"
        if ($s.Overlap) { $reason += " A site symptom or slow SQL probe overlapped the interval ending $($s.FirstOverlap). Confirm timing and scope." }
        [void]$body.AppendLine(('<p class="note">{0}</p></details>' -f (ConvertTo-TriageHtml $reason)))
    }
    [void]$body.AppendLine('</div>')
    return $body.ToString()
}

function Export-TriageReport {
    param($Run, [string]$Level = 'Normal')
    $paths = Get-TriagePaths $Run.Id
    Initialize-TriageFolders
    $ErrorActionPreference = 'Stop'
    $log = [pscustomobject]@{ LogFile = $paths.LogFile; Level = $Level; LogProblem = '' }
    Write-TriageLog $log Normal 'Generating offline HTML report.'
    $style = Get-TriageAsset 'report.css'
    $javascript = (Get-TriageAsset 'report.js').Replace("`r`n","`n")
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $hash = [Convert]::ToBase64String($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($javascript))) }
    finally { $hasher.Dispose() }
    $a = $Run.Analysis
    $label = switch ($Run.Mode) {
        Screenshots { 'Screenshot review' }
        Example { 'Training example' }
        Files { 'Log files only' }
        Endpoint { 'Endpoint check' }
        Live { 'Live investigation' }
        Comparison { 'Identity comparison' }
        Pair { 'HA node comparison' }
        Capture { 'SQL Extended Events' }
        Monitor { 'ESXi live watch' }
    }
    $perfLink = if ($Run.Topology.Performance.Count) { '<a href="#performance">Performance</a>' } else { '' }
    $html = [Text.StringBuilder]::new()
    [void]$html.AppendLine(@"
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'sha256-$hash'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>SCCM SQL Triage · $(ConvertTo-TriageHtml $Run.Focus) · $(ConvertTo-TriageHtml $Run.Id)</title>
<style>$style</style></head><body>
<header><div>
<div class="brand"><svg class="mark" viewBox="0 0 36 36" aria-hidden="true" fill="none" stroke="#69dfd0" stroke-width="2.4" stroke-linejoin="round">
<rect x="2" y="5" width="10" height="9" rx="2"/><rect x="2" y="22" width="10" height="9" rx="2"/><path d="M12 10h5v16h-5M17 18h6"/>
<ellipse cx="28" cy="11" rx="6" ry="3"/><path d="M22 11v14c0 4 12 4 12 0V11M22 18c0 4 12 4 12 0"/></svg>SCCM SQL Triage
<span class="doc">$label &nbsp; / &nbsp; $(ConvertTo-TriageHtml $Run.CollectedUtc)</span></div>
<div class="tagline">$(ConvertTo-TriageHtml $Run.Focus)<span>Root cause open</span></div>
<h1>$(ConvertTo-TriageHtml $a.Title)</h1><p>$(ConvertTo-TriageHtml $a.Summary)</p>
</div></header>
<nav aria-label="Sections"><div><a href="#facts">Findings</a>$perfLink<a href="#actions">Next steps</a><a href="#why">5 Whys</a><a href="#checks">Checks</a><a href="#timeline">Timeline</a><a href="#guide">Field guide</a><button id="print">Print / Save PDF</button></div></nav>
<main><section id="facts"><h2><span>01</span>What the evidence shows</h2>
<p class="scope">$(ConvertTo-TriageHtml $a.Scope)</p>
"@)
    if ($Run.Mode -in 'Screenshots','Example') {
        [void]$html.AppendLine('<div class="trail">')
        $index = 0
        foreach ($stop in $Run.Case.Stops) {
            $index++
            [void]$html.AppendLine(('<div class="stop"><span>{0:00} &nbsp; {1}</span><strong>{2}</strong><p>{3}</p></div>' -f
                $index,(ConvertTo-TriageHtml $stop.Label),(ConvertTo-TriageHtml $stop.Period),(ConvertTo-TriageHtml $stop.Text)))
        }
        [void]$html.AppendLine('</div><p class="note">' + (ConvertTo-TriageHtml $Run.Case.Caption) + '</p>')
    } else {
        $facts = [ordered]@{
            'Collection computer' = $Run.Computer; 'Windows identity' = $Run.Identity; 'Site server' = $Run.SiteServer
            'Site code' = $Run.SiteCode; 'Configured SQL path' = $Run.Target; 'Requested database' = $Run.Database
            'SQL instance reached' = $Run.RespondingInstance; 'Physical SQL node' = $Run.PhysicalNode
            'SQL Windows log host' = $Run.SqlNode; 'Original master login' = $Run.MasterLogin
            'Expected network identity' = $Run.ExpectedNetwork; 'Original database login' = $Run.SqlLogin; 'Site service' = $Run.ServiceAccount
            'Site / client time zone' = $Run.SiteZone; 'SQL file time zone' = $Run.SqlZone
        }
        if ($Run.Mode -eq 'Files') {
            $facts = [ordered]@{ 'Time zone for site / client files' = $Run.SiteZone; 'Time zone for SQL files' = $Run.SqlZone }
        }
        if ($Run.Mode -eq 'Capture') {
            $facts = [ordered]@{
                'Reported instance' = $Run.RespondingInstance; 'Selected site host' = $Run.SiteServer
                'SQL file time zone' = $Run.SqlZone; 'Observed tool events' = [string]$Run.Topology.Trace.Probes
                'Matching tag' = [string]$Run.Topology.Trace.Selected; 'Site host events' = [string]$Run.Topology.Trace.Site
            }
        }
        if ($Run.Topology) {
            if ($Run.Focus -in 'Site server HA','All areas') {
                $facts['Selected role'] = $Run.Topology.SiteRole
                $facts['Peer'] = $Run.Topology.PeerSite
                $facts['Installation (reported)'] = $Run.Topology.InstallState
                $facts['Node status (reported)'] = $Run.Topology.NodeState
            }
            if ($Run.Focus -in 'Distribution point','All areas') { $facts['Distribution point'] = $Run.Topology.DpServer }
            $facts['ConfigMgr release'] = $Run.Topology.Release
            $facts['ODBC 18 product'] = $Run.Topology.Driver
            if ($Run.Checks.Id -contains 'ProbeTag') { $facts['SQL capture marker'] = $Run.ProbeTag }
            if ($Run.Topology.Clocks.Count) { $facts['Clock tolerance (seconds)'] = $Run.Topology.ClockTolerance }
        }
        if ($Run.Pair) {
            $facts['Compared server'] = $Run.Pair.Computer
            $facts['Compared server SQL target'] = $Run.Pair.Target
            $facts['Compared server collection time'] = $Run.Pair.CollectedUtc
        }
        if ($Run.Endpoint) {
            $facts['Compared endpoint'] = $Run.Endpoint.Computer
            $facts['Endpoint account'] = $Run.Endpoint.Identity
            $facts['Endpoint SQL login'] = $Run.Endpoint.SqlLogin
            $facts['Endpoint master login'] = $Run.Endpoint.MasterLogin
            $facts['Endpoint capture marker'] = $Run.Endpoint.ProbeTag
            $facts['Endpoint test time'] = $Run.Endpoint.CollectedUtc
        }
        [void]$html.AppendLine('<div class="stats">')
        foreach ($stat in @(@($Run.Checks.Count,'Checks recorded'),@($a.Failures,'Checks failed'),@($a.Gaps,'Coverage gaps'),@($Run.Records.Count,'Timeline rows'))) {
            [void]$html.AppendLine(('<div class="stat"><b>{0}</b><span>{1}</span></div>' -f $stat[0],$stat[1]))
        }
        [void]$html.AppendLine('</div><dl>')
        foreach ($entry in $facts.GetEnumerator()) {
            if ($entry.Value) { [void]$html.AppendLine(('<div><dt>{0}</dt><dd>{1}</dd></div>' -f $entry.Key,(ConvertTo-TriageHtml $entry.Value))) }
        }
        [void]$html.AppendLine('</dl><p class="note">Evidence window &nbsp; ' + (ConvertTo-TriageHtml $Run.Window) + '. Live checks measure the collection time only.</p>')
    }
    [void]$html.AppendLine('<ul>')
    foreach ($note in $a.Observations) { [void]$html.AppendLine('<li>' + (ConvertTo-TriageHtml $note) + '</li>') }
    [void]$html.AppendLine('</ul>')
    [void]$html.AppendLine((Get-TriagePerfHtml $Run))
    [void]$html.AppendLine('</section><section id="actions"><h2><span>02</span>Recommended next steps</h2>')
    foreach ($part in (Get-TriageStepHtml $a.Actions)) { [void]$html.AppendLine($part) }
    [void]$html.AppendLine('<p class="scope">Preserve the original logs and the last known good configuration. Avoid restarts, permission changes, certificate bypasses or reinstallations until there is evidence for a specific fix.</p></section>')
    [void]$html.AppendLine('<section id="why"><h2><span>03</span>Root cause analysis · 5 Whys</h2><p class="note">A working investigation. Treat each open answer as a question to verify.</p>')
    foreach ($part in (Get-TriageStepHtml $a.Whys -Why)) { [void]$html.AppendLine($part) }
    [void]$html.AppendLine(@'
<div class="notes" contenteditable="plaintext-only" role="textbox" aria-label="Incident notes" aria-multiline="true">Confirmed cause and supporting evidence —
Corrective action, owner and deadline —
Recovery evidence and recurrence check —</div>
<p class="note">Edit these notes in the browser, then print or save as PDF to keep them. The original HTML does not save edits.</p></section>
<section id="checks"><h2><span>04</span>Checks and collection limits</h2><p class="note">Unknown and skipped checks leave gaps. A successful user probe applies only to the identity and client used.</p>
<div class="grid"><table><colgroup><col style="width:21%"><col style="width:13%"><col></colgroup><thead><tr><th>Check</th><th>Result</th><th>Evidence and follow-up</th></tr></thead><tbody>
'@)
    foreach ($item in $Run.Checks) {
        [void]$html.AppendLine(('<tr><td><strong>{0}</strong></td><td>{1}</td><td>{2}<small>{3}</small></td></tr>' -f
            (ConvertTo-TriageHtml $item.Name),(Get-TriagePill $item.Status),(ConvertTo-TriageHtml $item.Detail),(ConvertTo-TriageHtml $item.Next)))
    }
    [void]$html.AppendLine('</tbody></table></div></section><section id="timeline"><h2><span>05</span>Evidence timeline</h2>')
    if ($Run.Records.Count) {
        [void]$html.AppendLine('<p class="note">Times shown in ' + (ConvertTo-TriageHtml $Run.SiteZone) + '. Multiple rows may refer to the same attempt. Printing includes all retained rows.</p>')
        [void]$html.AppendLine(@'
<div class="find"><input id="query" aria-label="Search timeline" placeholder="Search message, source or thread"><select id="kind" aria-label="Filter by signal"><option value="">All signals</option></select><small id="count" role="status"></small></div>
<div class="grid"><table id="records"><colgroup><col style="width:17%"><col style="width:19%"><col style="width:16%"><col></colgroup><thead><tr><th>Time</th><th>Source</th><th>Signal</th><th>Excerpt</th></tr></thead><tbody>
'@)
        foreach ($record in $Run.Records) {
            [void]$html.AppendLine(('<tr><td>{0}<small>{1}</small></td><td><strong>{2}</strong><small>{3}</small></td><td>{4}</td><td class="log">{5}</td></tr>' -f
                (ConvertTo-TriageHtml $record.Time),(ConvertTo-TriageHtml $record.Utc),(ConvertTo-TriageHtml $record.Source),
                (ConvertTo-TriageHtml $record.Reference),(ConvertTo-TriageHtml $record.Signal),(ConvertTo-TriageHtml $record.Detail)))
        }
        [void]$html.AppendLine('</tbody></table></div>')
    } else { [void]$html.AppendLine('<p class="note">No timeline records retained. Check source availability, scope, sample limits and the time window.</p>') }
    if ($Run.Inputs.Count) {
        [void]$html.AppendLine('<details open><summary>Source references</summary><ul>')
        foreach ($name in $Run.Inputs) { [void]$html.AppendLine('<li>' + (ConvertTo-TriageHtml $name) + '</li>') }
        [void]$html.AppendLine('</ul></details>')
    }
    [void]$html.AppendLine('</section><section id="guide"><h2><span>06</span>SCCM field guide</h2>')
    foreach ($book in (Get-TriagePlaybooks)) {
        $open = ''
        if ($book.Name -eq $Run.Focus) { $open = ' open' }
        $sources = (($book.Site + ' ' + $book.Client).Trim() -replace ' +',', ')
        if ($book.Name -eq 'Setup and servicing') { $sources = 'ConfigMgrSetup, ConfigMgrPrereq, ConfigMgrSetupWizard, ' + $sources }
        if ($book.Name -eq 'Client health and policy') { $sources = 'ccmsetup, ' + $sources }
        [void]$html.AppendLine(('<details{0}><summary>{1}</summary><p><strong>{2}</strong></p><p>{3}</p><p>{4}</p><p>{5}</p><p class="note">Log names · {6}</p></details>' -f
            $open,(ConvertTo-TriageHtml $book.Name),(ConvertTo-TriageHtml $book.Question),(ConvertTo-TriageHtml $book.Start),
            (ConvertTo-TriageHtml $book.Isolate),(ConvertTo-TriageHtml $book.Verify),(ConvertTo-TriageHtml $sources)))
    }
    [void]$html.AppendLine(@'
<div class="links">
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/log-files">ConfigMgr log reference</a>
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/accounts">Site accounts</a>
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/ports">Static SQL ports</a>
<a href="https://learn.microsoft.com/en-us/troubleshoot/sql/connect/resolving-connectivity-errors">SQL connectivity</a>
<a href="https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/mssqlserver-18456-database-engine-error">SQL 18456</a>
<a href="https://learn.microsoft.com/en-us/sql/relational-databases/extended-events/targets-for-extended-events-in-sql-server">Extended Events targets</a>
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/site-server-high-availability">Site server HA</a>
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/passive-site-server-flowchart">Passive setup steps</a>
<a href="https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/install/list-of-prerequisite-checks">Driver prerequisites</a>
<a href="https://developer.broadcom.com/powercli/installation-guide">PowerCLI setup</a>
<a href="https://learn.microsoft.com/en-us/windows/win32/debug/system-error-codes--0-499-">Win32 error 2</a></div></section></main>
'@)
    [void]$html.AppendLine(('<footer>Internal diagnostic evidence · Review names, paths and excerpts before sharing.<br>SCCM SQL Triage {0} · {1}</footer>' -f (ConvertTo-TriageHtml $Run.Version),(ConvertTo-TriageHtml $Run.Id)))
    [void]$html.AppendLine("<script>$javascript</script></body></html>")
    $path = $paths.Report
    Write-TriageFile $path $html.ToString()
    Write-TriageLog $log Normal "Saved $($Run.Id).html."
    return $path
}
