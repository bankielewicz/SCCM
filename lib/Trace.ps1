function Get-TriageColumn {
    param($Row,[string[]]$Names)
    foreach ($key in $Names) {
        $item = $Row.PSObject.Properties[$key]
        if ($item -and $null -ne $item.Value -and ([string]$item.Value).Trim().Length) { return ([string]$item.Value).Trim() }
    }
    return ''
}

function ConvertTo-TriageExportTime {
    param([string]$Value, [TimeZoneInfo]$Zone, [switch]$AssumeUtc)
    if (!$Value -or $Value.Length -gt 60) { return }
    $culture = [cultureinfo]::InvariantCulture
    if ($Value -match '(?:Z|[+-]\d{2}:?\d{2})$') {
        $parsed = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($Value,$culture,'AllowWhiteSpaces',[ref]$parsed)) { return $parsed.UtcDateTime }
        return
    }
    $plain = [datetime]::MinValue
    if ($Value -notmatch '^(?:\d{4}-\d{1,2}-\d{1,2}|\d{1,2}/\d{1,2}/\d{4})[T ]\d{1,2}:\d{2}' -or
        ![datetime]::TryParse($Value,$culture,'AllowWhiteSpaces',[ref]$plain)) { return }
    $plain = [datetime]::SpecifyKind($plain,'Unspecified')
    if ($AssumeUtc) { return [datetime]::SpecifyKind($plain,'Utc') }
    if (!$Zone -or $Zone.IsAmbiguousTime($plain) -or $Zone.IsInvalidTime($plain)) { return }
    [TimeZoneInfo]::ConvertTimeToUtc($plain,$Zone)
}

function Read-TriageCsvSample {
    param($Context,[string]$Name)
    $path = [IO.Path]::Combine($Context.Config.CsvFolder,$Name)
    if (![IO.File]::Exists($path)) { return }
    if ([IO.FileInfo]::new($path).Length -gt $Context.Config.TailMB * 1MB) { throw "$Name exceeds the file size limit. Export a narrower window or adjust Tail MiB." }
    $cap = if ($Name -eq 'VmPerformance.csv') { 40000 } else { $Context.Config.EventLimit }
    $rows = @(Import-Csv -LiteralPath $path -Encoding UTF8 -ErrorAction Stop -WarningAction SilentlyContinue | Select-Object -First ($cap + 2))
    $Context.Run.Inputs += @("CSV / $Name")
    $metadata = if ($rows.Count -and $rows[0].event_name -eq 'capture_summary') { 1 } else { 0 }
    $partial = $rows.Count -gt ($cap + $metadata)
    if ($Name -eq 'VmPerformance.csv' -and $partial) { $rows = $rows[0..($cap-1)] }
    [pscustomobject]@{ Rows = $rows; Partial = $partial }
}

function Add-TriageLoginEvent {
    param($Context,$Item,$Bucket,$Stats)
    $class = Get-TriageColumn $Item @('EventClass','EventName','name','event_name','event')
    $number = Get-TriageColumn $Item @('Error','error_number','ErrorNumber')
    $catalogFailure = $number -in '4060','4064'
    $failed = $catalogFailure -or $class -match '^(?:20|Audit Login Failed|(?:sqlserver\.)?login_failed|failed_login)$' -or $number -in '18456','18452','18470'
    if (!$failed -and $class -notmatch '^(?:14|Audit Login|(?:sqlserver\.)?login|successful_login)$') { return }
    $Stats.Recognized++
    $timestamp = Get-TriageColumn $Item @('timestamp_utc','TimeUtc')
    if ($timestamp) { $time = ConvertTo-TriageExportTime $timestamp $null -AssumeUtc }
    else {
        $timestamp = Get-TriageColumn $Item @('StartTime','Time','timestamp','CreatedTime')
        $time = ConvertTo-TriageExportTime $timestamp $Context.SqlZone
    }
    if (!$time) { $Bucket.Undated++; return }
    if (!$Bucket.First -or $time -lt $Bucket.First) { $Bucket.First = $time }
    if (!$Bucket.Last -or $time -gt $Bucket.Last) { $Bucket.Last = $time }
    if ($time -lt $Context.Window.Start -or $time -gt $Context.Window.End) { return }
    $hostName = Get-TriageColumn $Item @('HostName','client_hostname','ClientHostName','ClientHost')
    $login = Get-TriageColumn $Item @('LoginName','server_principal_name','username','nt_username','Login')
    $appName = Get-TriageColumn $Item @('ApplicationName','client_app_name','application_name','AppName')
    if ($appName -eq 'SCCM XE Viewer') { return }
    $Stats.InWindow++
    if ($hostName -eq 'NULL') { $hostName = '' }
    $site = Test-TriageSameHost $Context.Config.SiteServer $hostName
    $peer = $Context.HaScope -and (Test-TriageSameHost $Context.Config.PeerSite $hostName)
    $match = $false
    $expected = $Context.Run.ExpectedNetwork
    if ($login -and $expected) {
        $match = $login -eq $expected -or (!$expected.Contains('\') -and $login.Split('\')[-1] -eq $expected)
    }
    $probe = $appName -match '^SCCM SQL Triage [0-9a-f]{8}(?: ODBC)?$'
    $tag = $appName -replace ' ODBC$',''
    $selected = $Context.Config.TraceMarker
    if (!$selected) { $selected = $Context.Run.ProbeTag }
    $signal = ''
    if ($probe) {
        $Stats.Probes++
        if ($selected -and $selected -eq $tag) {
            $Stats.Selected++
            if (!$failed) { $Stats.AcceptedControls++ }
        }
        if (!$site -and !$peer -and $tag -ne $selected) { return }
        $signal = if ($failed) { 'Probe rejected' } else { 'Probe observed' }
        $description = "Tool control / $appName"
    } elseif ($site -or $peer -or $match) {
        if ($site) { $Stats.Site++ }
        if ($peer) { $Stats.Peer++ }
        if ($match) { $Stats.Identity++ }
        if ($failed) { $Stats.Rejections++ }
        $signal = if ($catalogFailure) { 'Database access' } elseif ($failed) { 'Login rejected' } else { 'Login observed' }
        $description = "Selected host $site / peer $peer / expected login name $match"
    } else {
        if ($failed -and !$hostName) { $Stats.Unattributed++ }
        return
    }
    $state = Get-TriageColumn $Item @('State','error_state')
    if ($number -in '18456','18452','18470','4060','4064') { $description += " / SQL $number" }
    if ($failed -and $state -match '^\d{1,3}$') { $description += " / State: $state" }
    # Never retain query text or any details about unrelated logins.
    Add-TriageRecord $Context $Bucket $time $signal "$description / host '$hostName' / login '$login'" "CSV row $($Bucket.Read)"
}

function Read-TriageLoginCsv {
    param($Context,$Sample)
    $stats = [pscustomobject]@{ Unattributed = 0; Recognized = 0; InWindow = 0; Site = 0; Peer = 0; Identity = 0; Rejections = 0; Probes = 0; Selected = 0; AcceptedControls = 0 }
    $source = if ($Sample.Source -eq 'SQL/XE') { 'SQL/XE' } else { 'SqlLogins.csv' }
    $bucket = New-TriageBucket $source $Context.Config.MatchLimit
    $bucket.Partial = $Sample.Partial
    $Context.Run.Topology.Trace = $stats
    $hasSummary = $false
    foreach ($item in $Sample.Rows) {
        if ($item.event_name -eq 'capture_summary') {
            if ($hasSummary) { continue }
            $hasSummary = $true
            $partial = [string]$item.capture_partial -in '1','True'
            $status = if ($partial) { 'Warning' } else { 'Info' }
            $receiving = Protect-TriageText ([string]$item.receiving_instance) 130
            if ($Context.Mode -eq 'Capture') { $Context.Run.RespondingInstance = $receiving }
            Add-TriageCheck $Context XeTarget 'Extended Events source' $status "Receiving SQL instance $receiving / sample UTC $($item.timestamp_utc) / loss or truncation $partial." 'A live read is an interim sample. Review the final export. If events were lost, shorten the capture or narrow its host scope.' Coverage
            continue
        }
        if ($bucket.Read -ge $Context.Config.EventLimit) { break }
        $bucket.Read++
        Add-TriageLoginEvent $Context $item $bucket $stats
    }
    Complete-TriageBucket $Context $bucket 'Only login events for selected hosts, expected names or selected tool tags are retained.'
    $status = 'Info'
    if (!$stats.Recognized -or !$stats.InWindow -or (!$stats.Site -and !$stats.Identity) -or
        ($Context.Config.TraceMarker -and !$stats.AcceptedControls)) { $status = 'Warning' }
    $description = "Login events in window $($stats.InWindow) / selected host $($stats.Site) / peer $($stats.Peer) / expected name $($stats.Identity) / related rejections $($stats.Rejections) / tool events $($stats.Probes) / matching tag $($stats.Selected) / successful tagged logins $($stats.AcceptedControls)."
    if ($stats.Unattributed) { $description += " $($stats.Unattributed) rejected events lacked a client host and could not be attributed." }
    if (!$stats.Recognized) { $description += ' No recognized login events. Check CSV headers and event selection.' }
    Add-TriageCheck $Context Trace 'SQL login capture' $status $description 'Host and application names are client supplied. Counts can overlap. Confirm server, event coverage, connection reuse, capture clock, tag and source. A missing row cannot establish a permission failure.' Trace
}

function Read-TriageExports {
    param($Context)
    $cfg = $Context.Config
    if ($cfg.TraceScope -ne 'Unspecified') {
        $status = if ($cfg.TraceScope -eq 'No login filter') { 'Info' } else { 'Warning' }
        Add-TriageCheck $Context TraceScope 'Trace scope (operator)' $status $cfg.TraceScope 'Repeat a short, approved login-only capture on the actual receiving SQL instance without a login-name predicate. Include successes, failures and a tagged control from the affected host. Avoid SQL text.' Trace
    }
    if (!$cfg.CsvFolder) { return }
    $count = 0
    foreach ($file in 'SqlLogins.csv','VmEvents.csv','VmPerformance.csv') {
        try {
            $sample = Read-TriageCsvSample $Context $file
            if (!$sample) { continue }
            $count++
            if ($file -eq 'SqlLogins.csv') { Read-TriageLoginCsv $Context $sample }
            elseif ($file -eq 'VmPerformance.csv') { Read-TriagePerformanceCsv $Context $sample }
            else { Read-TriageVmCsv $Context $sample }
        } catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            Add-TriageCheck $Context "Input.$file" $file Unknown $_.Exception.Message 'Check the documented columns and file size. Use UTF-8 CSV.' Coverage
        }
    }
    if (!$count) {
        Add-TriageCheck $Context Exports 'CSV evidence' Unknown 'No readable SqlLogins.csv, VmEvents.csv or VmPerformance.csv in the selected folder.' 'Choose the directory containing the exports, or clear the CSV setting.' Coverage
    }
}
