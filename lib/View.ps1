function Set-TriageStatus {
    param($Ui, [string]$Text, [switch]$Problem)
    $Ui.Status.Text = $Text
    $Ui.Status.ToolTip = $Text
    $Ui.Status.Foreground = if ($Problem) { '#A32439' } else { '#486375' }
}

function New-TriageRow {
    param([string]$Badge, [string]$Title, [string]$Detail, [string]$Hint = '', [string]$Next = '', [string]$Tone = '')
    if (!$Tone) {
        $Tone = switch ($Badge) {
            Passed { 'good' }; Observed { 'good' }; Ready { 'good' }; Failed { 'bad' }
            Warning { 'warn' }; Open { 'warn' }; Test { 'warn' }; Unknown { 'unknown' }
            default { 'plain' }
        }
    }
    [pscustomobject]@{ Badge = $Badge; Title = $Title; Detail = $Detail; Hint = $Hint; Next = $Next; Tone = $Tone }
}

function Set-TriageMetrics {
    param($Ui, [string[]]$Labels, [string[]]$Values)
    foreach ($i in 1..4) {
        $Ui["Key$i"].Text = $Labels[$i - 1]
        $value = $Values[$i - 1]
        if (!$value) { $value = 'Not detected' }
        $Ui["Value$i"].Text = $value
    }
}

function Set-TriageSummary {
    param($Ui, [string]$Heading, [string]$Subheading, [string]$Headline, [string]$Detail, [string]$Accent)
    $Ui.Heading.Text = $Heading
    $Ui.Heading.ToolTip = $Heading
    $Ui.Subheading.Text = $Subheading
    $Ui.Subheading.ToolTip = $Subheading
    $Ui.Headline.Text = $Headline
    $Ui.Summary.Text = $Detail
    $Ui.Summary.ToolTip = $Detail
    $Ui.Accent.Background = $Accent
    $Ui.LevelLabel.Text = $Ui.Config.LogLevel
    $Ui.Results.SelectedIndex = 0
    $Ui.Filter.Text = ''
}

function Set-TriageGuide {
    param($Ui, [string]$Focus)
    $books = Get-TriagePlaybooks
    $ordered = @($books | Where-Object Name -eq $Focus) + @($books | Where-Object Name -ne $Focus)
    $Ui.GuideList.ItemsSource = @(foreach ($book in $ordered) {
        New-TriageRow 'Guide' $book.Name ($book.Start + ' ' + $book.Isolate) $book.Question ('Recovery: ' + $book.Verify) good
    })
}

function Set-TriageTimelineFilter {
    param($Ui)
    $term = $Ui.Filter.Text.Trim()
    $shown = $Ui.Timeline
    if ($term) {
        $shown = @($Ui.Timeline | Where-Object {
            ($_.Badge + ' ' + $_.Title + ' ' + $_.Hint + ' ' + $_.Detail + ' ' + $_.Next).IndexOf($term,[StringComparison]::OrdinalIgnoreCase) -ge 0
        })
    }
    $Ui.TimelineList.ItemsSource = $shown
    $Ui.FilterCount.Text = "$($shown.Count) of $($Ui.Timeline.Count)"
}

function Set-TriageReportState {
    param($Ui)
    $hasRun = $null -ne $Ui.Run
    $canCompare = $hasRun -and $Ui.Run.Mode -eq 'Live' -and !$Ui.Run.ServiceMatch -and $Ui.Run.Target -and $Ui.Run.Database
    $canPair = $hasRun -and $Ui.Run.Mode -eq 'Live' -and $Ui.Run.Topology.LocalSite -and $Ui.Run.Focus -in 'Site server HA','All areas'
    $Ui.PairButton.Visibility = if ($canPair) { 'Visible' } else { 'Collapsed' }
    $Ui.Commands.Pair.IsEnabled = $canPair
    $Ui.Commands.ShowXe.IsEnabled = (Get-TriageScopes $Ui.Config.Focus).Sql
    $Ui.Commands.WatchVm.IsEnabled = $Ui.Commands.ShowXe.IsEnabled
    $canLink = $hasRun -and $Ui.Run.Mode -eq 'Capture' -and [object]::ReferenceEquals($Ui.Run,$Ui.LocalCapture.Run)
    $Ui.Commands.LinkXe.IsEnabled = $canLink
    $Ui.CaptureLink.Visibility = if ($canLink) { 'Visible' } else { 'Collapsed' }
    $Ui.Commands.PrepareSupport.IsEnabled = $hasRun
    $Ui.Commands.CopyTag.IsEnabled = $hasRun -and $Ui.Run.ProbeTag -cmatch '\ASCCM SQL Triage [a-f0-9]{8}\z' -and $Ui.Run.Checks.Id -contains 'ProbeTag'
    $Ui.CompareButton.IsEnabled = $canCompare
    $Ui.Commands.Compare.IsEnabled = $canCompare
    $Ui.GenerateButton.IsEnabled = $hasRun
    $Ui.Commands.Generate.IsEnabled = $hasRun
    $Ui.Commands.OpenReport.IsEnabled = [bool]$Ui.ReportPath
    $Ui.OpenHtmlButton.Visibility = if ($Ui.ReportPath) { 'Visible' } else { 'Collapsed' }
}

function Show-TriagePlan {
    param($Ui)
    $Ui.Run = $null
    $Ui.ReportPath = ''
    $cfg = $Ui.Config
    $focus = $cfg.Focus
    $profiles = @(Get-TriageProfiles $focus)
    $scopes = Get-TriageScopes $focus
    $site = $scopes.Site
    $client = $scopes.Client
    $period = "Last $($cfg.Hours) hours"
    if ($cfg.Center) { $period = "$($cfg.Center) ± $($cfg.Minutes) min" }
    $target = Get-TriageTarget $cfg
    $headline = $profiles[0].Question
    $summary = $profiles[0].Start
    $color = '#007B70'
    if ($focus -eq 'All areas') { $headline = 'Review site, SQL and client health'; $summary = 'Use Settings to confirm the source computers and log folders. Client checks run locally. SQL tests use the configured site database.' }
    if ($site -and (!$target -or !$cfg.Database)) {
        $headline = 'Confirm the site database in Settings'
        $summary = 'SQL configuration is incomplete on this computer. You can still review local files or open the offline case. A live run skips checks that have no target.'
        $color = '#CE851C'
    }
    Set-TriageSummary $Ui $focus "$period  ·  $($cfg.SiteZone)" $headline $summary $color
    if ($site) {
        Set-TriageMetrics $Ui @('SITE SERVER','SQL TARGET','DATABASE','SQL PROBE USER') @($cfg.SiteServer,$target,$cfg.Database,$Ui.Account)
    } elseif ($scopes.Distribution) {
        Set-TriageMetrics $Ui @('DISTRIBUTION POINT','CONTENT ID','WINDOWS EVENTS','WINDOWS IDENTITY') @($cfg.DpServer,$cfg.ContentId,$cfg.ReadEvents.ToString(),$Ui.Account)
    } else {
        Set-TriageMetrics $Ui @('LOCAL CLIENT','CLIENT LOGS','WINDOWS EVENTS','WINDOWS IDENTITY') @([Environment]::MachineName,$cfg.ClientLogs,$cfg.ReadEvents.ToString(),$Ui.Account)
    }
    $plan = @(
        if ($scopes.Ha) {
            New-TriageRow 'HA' 'Confirm the installation stage' 'Select the role, peer and latest console status in Settings → Site HA.' 'Active and passive' 'Run on both nodes. Open one live result, then choose Compare HA nodes and select the peer evidence.json.'
        }
        if ($scopes.Distribution) {
            New-TriageRow 'DP' 'Trace one distribution job' 'Select the distribution point, log folder and optional content ID in Settings → Distribution.' 'Windows and IIS' 'Check IIS, free space, transfer and validation. Distribution points are excluded from VMware checks.'
        }
        if ($site -and $cfg.VmwareEnabled) {
            New-TriageRow 'VM' 'Compare virtual hosts and guests' "Performance mode $($cfg.VmMetricMode). Review exact VM names in Settings → VMware." 'Optional' 'Choose Watch ESXi live for an interactive watch. Review files accepts VmEvents.csv and VmPerformance.csv without PowerCLI.'
        }
        if ($site) {
            New-TriageRow '01' 'Site services' 'Check Site Component Manager and SMS Executive, including service identity and state.' 'Windows' 'Compare the actual service account with the Windows login used for SQL.'
            New-TriageRow '02' 'SQL uses the current Windows identity' 'The GUI connects as the account running PowerShell. After the run, open SQL identity to compare the service and actual SQL login.' 'Integrated security' 'Use an approved service-context run on the site server to test that account separately.'
        }
        if ($client) {
            New-TriageRow 'Client' 'Local endpoint' 'Check SMS Agent Host, BITS, client WMI, assigned site, disk space and restart indicators.' 'Windows' 'Run this profile on the affected client or review exported log files.'
        }
        $names = ((@($profiles.Site) + @($profiles.Client)) -join ' ').Trim() -replace ' +',', '
        if ($scopes.Distribution) { $names += ', smsdpprov, SMSdpmon, PullDP, DataTransferService, SMSPXE' }
        if ($profiles.Name -contains 'Setup and servicing' -or $scopes.Ha) { $names = 'ConfigMgrSetup, ConfigMgrPrereq, ConfigMgrSetupWizard, ' + $names }
        if ($profiles.Name -contains 'Client health and policy') { $names = 'ccmsetup, ' + $names }
        New-TriageRow 'Logs' 'ConfigMgr evidence' $names 'Active and rotated' 'Settings → Log folders controls where files are read.'
        New-TriageRow 'Events' 'Application and System' 'Correlate relevant warning and error events using the incident window and source time zones.' 'Event Viewer' 'Review files reads exported EVTX, CSV and text logs.'
        New-TriageRow 'Report' 'Guided investigation' 'Review next steps and five whys. Generate an offline report when the run finishes.' 'HTML and JSON' 'Use Report to open evidence, script logs or generated reports.'
    )
    $Ui.CheckTools.Visibility = 'Collapsed'
    $Ui.ClocksTab.Visibility = 'Collapsed'
    $Ui.CaptureTab.Visibility = 'Collapsed'
    $Ui.IdentityTab.Visibility = 'Collapsed'
    Set-TriagePerfView $Ui @()
    $Ui.ChecksTab.Header = 'Collection plan'
    $Ui.ChecksList.ItemsSource = $plan
    $Ui.Timeline = @()
    Set-TriageTimelineFilter $Ui
    $Ui.TimelineTab.Header = 'Timeline'
    $Ui.TimelineTab.IsEnabled = $false
    $Ui.StepsTab.IsEnabled = $false
    $Ui.WhysTab.IsEnabled = $false
    Set-TriageGuide $Ui $focus
    Set-TriageReportState $Ui
    Set-TriageStatus $Ui 'Ready. Review settings or choose a saved investigation.'
}

function Show-TriageResult {
    param($Ui, $Run)
    $Ui.Run = $Run
    $Ui.Suppress = $true
    $Ui.Config.Focus = $Run.Focus
    $Ui.Areas.SelectedItem = $Run.Focus
    $Ui.Suppress = $false
    $Ui.ReportPath = ''
    $a = $Run.Analysis
    $color = '#007A70'
    if ($a.Gaps -or $Run.Records.Count) { $color = '#D58A14' }
    if ($a.Failures) { $color = '#BE334B' }
    $heading = $Run.Focus
    $subheading = "$($Run.Mode)  ·  $($Run.Window)"
    if ($Run.Mode -in 'Screenshots','Example') {
        $heading = $Run.Case.Title
        $subheading = $Run.Window
        $sources = if ($Run.Topology.InstallState) { '2 logs + console' } else { '2 logs' }
        Set-TriageMetrics $Ui @('EVIDENCE','SOURCES','TIMELINE','ROOT CAUSE') @($Run.Mode,$sources,"$($Run.Records.Count) rows",'Open')
        if ($Run.Mode -eq 'Example' -and $Run.Topology.Performance.Count) {
            Set-TriageMetrics $Ui @('EVIDENCE','ROLLUP','SERIES','ROOT CAUSE') @('Example','300 seconds','4 counters','Open')
        }
    } elseif ($Run.Mode -eq 'Monitor') {
        $heading = 'ESXi watch results'
        $series = $Run.Topology.Performance
        $hot = @($series | Where-Object Alerts -gt 0).Count
        Set-TriageMetrics $Ui @('GUESTS','SERIES','FLAGGED','COVERAGE GAPS') @([string]$Run.Topology.VmFacts.Count,[string]$series.Count,[string]$hot,[string]$a.Gaps)
    } elseif ($Run.Mode -eq 'Capture') {
        $heading = 'SQL Extended Events'
        $stats = $Run.Topology.Trace
        Set-TriageMetrics $Ui @('LOGINS IN WINDOW','SITE HOST','RELATED REJECTIONS','TOOL EVENTS') @([string]$stats.InWindow,[string]$stats.Site,[string]$stats.Rejections,[string]$stats.Probes)
    } elseif ($Run.Mode -eq 'Files') {
        Set-TriageMetrics $Ui @('EVIDENCE','SOURCE TIME','TIMELINE','COVERAGE GAPS') @('Files only',$Run.SiteZone,"$($Run.Records.Count) rows","$($a.Gaps)")
    } elseif ($Run.Mode -eq 'Pair') {
        Set-TriageMetrics $Ui @('FIRST SERVER','PEER SERVER','DATABASE','COVERAGE GAPS') @($Run.Computer,$Run.Pair.Computer,$Run.Database,"$($a.Gaps)")
    } elseif ($Run.Focus -eq 'Distribution point') {
        Set-TriageMetrics $Ui @('DISTRIBUTION POINT','TIMELINE','COVERAGE GAPS','WINDOWS IDENTITY') @($Run.Topology.DpServer,"$($Run.Records.Count) rows","$($a.Gaps)",$Run.Identity)
    } elseif ($Run.Focus -in 'Client health and policy','Applications and content','Software updates','OS deployment') {
        Set-TriageMetrics $Ui @('LOCAL CLIENT','TIMELINE','COVERAGE GAPS','WINDOWS IDENTITY') @($Run.Computer,"$($Run.Records.Count) rows","$($a.Gaps)",$Run.Identity)
    } else {
        Set-TriageMetrics $Ui @('SITE SERVER','SQL TARGET','DATABASE','PROBE IDENTITY') @($Run.SiteServer,$Run.Target,$Run.Database,$Run.Identity)
    }
    Set-TriageSummary $Ui $heading $subheading $a.Title $a.Summary $color
    $Ui.ChecksTab.Header = "Checks  $($Run.Checks.Count)"
    $Ui.CheckRows = @(foreach ($item in $Run.Checks) {
        New-TriageRow $item.Status $item.Name $item.Detail $item.Category $item.Next
    })
    $Ui.CheckTools.Visibility = 'Visible'
    $Ui.CheckFilter.Clear()
    $Ui.AttentionOnly.IsChecked = $false
    Set-TriageCheckFilter $Ui
    $Ui.CaptureTab.Visibility = 'Collapsed'
    if ($Run.Topology.Trace) {
        $Ui.CaptureList.ItemsSource = @(
            foreach ($check in $Run.Checks) {
                if ($check.Id -in 'Trace','TraceScope','XeTarget','XeControl','XeMarker','XeLifecycle','Source.SqlLogins.csv','Source.SQL/XE') {
                    New-TriageRow $check.Status $check.Name $check.Detail $check.Category $check.Next
                }
            }
            foreach ($entry in $Run.Records) {
                if ($entry.Source -in 'SQL/XE','SqlLogins.csv') {
                    $tone = if ($entry.Signal -match 'rejected|Database access') { 'warn' } else { 'plain' }
                    New-TriageRow $entry.Signal $entry.Time $entry.Detail $entry.Source $entry.Reference $tone
                }
            }
        )
        $Ui.CaptureTab.Visibility = 'Visible'
        if ($Run.Mode -eq 'Capture') { $Ui.Results.SelectedItem = $Ui.CaptureTab }
    }
    Set-TriagePerfView $Ui $Run.Topology.Performance -Choose:($Run.Mode -in 'Monitor','Example')
    $Ui.IdentityTab.Visibility = 'Collapsed'
    if ($Run.Mode -in 'Live','Endpoint','Comparison','Pair' -and ($Run.Checks.Id -contains 'Identity' -or $Run.Checks.Id -contains 'Database')) {
        Set-TriageIdentityRows $Ui $Run
        $Ui.IdentityTab.Visibility = 'Visible'
    }
    $clockRows = @($Ui.CheckRows | Where-Object Hint -eq 'Clock')
    $Ui.ClocksList.ItemsSource = $clockRows
    $Ui.ClocksTab.Visibility = if ($clockRows.Count) { 'Visible' } else { 'Collapsed' }
    $Ui.Timeline = @(foreach ($record in $Run.Records) {
        $tone = 'plain'
        if ($record.Signal -match 'retry|SMS ACCESS|Site connection|rejected|access|failure') { $tone = 'warn' }
        New-TriageRow $record.Signal $record.Time $record.Detail $record.Source $record.Reference $tone
    })
    $Ui.TimelineTab.Header = "Timeline  $($Ui.Timeline.Count)"
    $Ui.TimelineTab.IsEnabled = $Ui.Timeline.Count -gt 0
    Set-TriageTimelineFilter $Ui
    $Ui.StepsTab.IsEnabled = $true
    $Ui.StepsList.ItemsSource = @(
        New-TriageRow 'Scope' 'Identity and coverage' $a.Scope
        foreach ($observation in $a.Observations) { New-TriageRow 'Evidence' 'Investigation note' $observation }
        $i = 0
        foreach ($step in $a.Actions) { $i++; New-TriageRow "Step $i" $step.Title $step.Detail $step.Owner '' good }
    )
    $Ui.WhysTab.IsEnabled = $true
    $i = 0
    $Ui.WhysList.ItemsSource = @(foreach ($why in $a.Whys) {
        $i++
        New-TriageRow $why.State $why.Question $why.Answer "Why $i"
    })
    Set-TriageGuide $Ui $Run.Focus
    Set-TriageReportState $Ui
    Set-TriageStatus $Ui "$($Run.Mode)  ·  $($Run.Id)  ·  $($a.Gaps) coverage gaps. Live checks use current Settings."
}

function Set-TriageEditor {
    param($Ui, $Config)
    foreach ($p in $Config.PSObject.Properties) {
        $control = $Ui["Edit$($p.Name)"]
        if ($control -is [Windows.Controls.CheckBox]) { $control.IsChecked = [bool]$p.Value }
        elseif ($control -is [Windows.Controls.ComboBox]) { $control.SelectedItem = [string]$p.Value }
        else { $control.Text = [string]$p.Value }
    }
    $Ui.Validation.Text = ''
}

function Get-TriageEditor {
    param($Ui)
    $cfg = $Ui.Config.PSObject.Copy()
    foreach ($p in $cfg.PSObject.Properties) {
        $control = $Ui["Edit$($p.Name)"]
        if ($control -is [Windows.Controls.CheckBox]) { $p.Value = [bool]$control.IsChecked }
        elseif ($control -is [Windows.Controls.ComboBox]) { $p.Value = [string]$control.SelectedItem }
        else { $p.Value = $control.Text.Trim() }
    }
    Assert-TriageSettings $cfg
    return $cfg
}

function Set-TriageEditing {
    param($Ui, [bool]$Editing)
    $Ui.MenuBar.IsEnabled = !$Editing
    $Ui.Workspace.Visibility = if ($Editing) { 'Collapsed' } else { 'Visible' }
    $Ui.Preferences.Visibility = if ($Editing) { 'Visible' } else { 'Collapsed' }
    if ($Editing) {
        Set-TriageEditor $Ui $Ui.Config
        $Ui.SettingsTabs.SelectedIndex = 0
        if ($Ui.Config.Focus -eq 'Distribution point') { $Ui.SettingsTabs.SelectedItem = $Ui.DpTab }
        if ($Ui.Config.Focus -eq 'Site server HA') { $Ui.SettingsTabs.SelectedItem = $Ui.HaTab }
        Set-TriageStatus $Ui 'Settings stay beside this launcher. No passwords are stored.'
    } else { Set-TriageStatus $Ui 'Ready.' }
}

function Set-TriageCheckFilter {
    param($Ui)
    if (!$Ui.Run) { return }
    $term = $Ui.CheckFilter.Text.Trim()
    $rows = @(foreach ($row in $Ui.CheckRows) {
        if ($Ui.AttentionOnly.IsChecked -and $row.Badge -notin 'Unknown','Warning','Failed','Skipped') { continue }
        $line = "$($row.Title) $($row.Detail) $($row.Next) $($row.Badge) $($row.Hint)"
        if (!$term -or $line.IndexOf($term,[StringComparison]::OrdinalIgnoreCase) -ge 0) { $row }
    })
    $Ui.ChecksList.ItemsSource = $rows
    $Ui.CheckCount.Text = "$($rows.Count) of $($Ui.CheckRows.Count)"
}

function Show-TriageSharing {
    param($Ui)
    $preview = New-TriageSupportPreview $Ui.Run
    $Ui.SupportPreview = $preview
    $Ui.SupportPrompt.Text = $preview.Prompt
    $Ui.SupportEvidence.Text = $preview.Files['support-evidence.json']
    $Ui.SupportTimeline.Text = $preview.Files['support-timeline.json']
    $Ui.ShareConsent.IsChecked = $false
    $Ui.SupportTabs.SelectedIndex = 0
    $Ui.MenuBar.IsEnabled = $false
    $Ui.Workspace.Visibility = 'Collapsed'
    $Ui.Sharing.Visibility = 'Visible'
    Set-TriageStatus $Ui 'Review each tab. Only these three files will be packaged.'
}

function Close-TriageSharing {
    param($Ui)
    $Ui.SupportPreview = $null
    $Ui.SupportPrompt.Clear()
    $Ui.SupportEvidence.Clear()
    $Ui.SupportTimeline.Clear()
    $Ui.ShareConsent.IsChecked = $false
    $Ui.Sharing.Visibility = 'Collapsed'
    $Ui.Workspace.Visibility = 'Visible'
    $Ui.MenuBar.IsEnabled = $true
}

function Show-TriageVmSignIn {
    param($Ui,[switch]$Monitor)
    $cfg = $Ui.Config
    if (!$cfg.VmwareEnabled -or !$cfg.VCenter -or !(Get-TriageScopes $cfg.Focus).Virtualization) { return $false }
    $window = Get-TriageWindow $cfg
    if ((!$Monitor -and ($window.End - $window.Start).TotalHours -gt 24) -or !(Get-TriagePowerCliState).Ready) { return $false }
    $targets = @(Get-TriageVmTargets $cfg)
    if (!$targets.Count) { return $false }
    $Ui.VmDestination.Text = "https://$($cfg.VCenter):$($cfg.VCenterPort)  ·  $($targets.Name -join ', ')"
    $Ui.VmTask = if ($Monitor) { 'Monitor' } else { 'Live' }
    $Ui.VmTitle.Text = if ($Monitor) { 'Watch ESXi live' } else { 'Optional vCenter sign-in' }
    $Ui.SkipVm.Visibility = if ($Monitor) { 'Collapsed' } else { 'Visible' }
    $Ui.ConnectVm.Content = if ($Monitor) { 'Start watch' } else { 'Connect and run' }
    if ($Monitor) {
        $sql = if ($cfg.WatchSql -and $cfg.TestLogin -and $cfg.SqlHost) { "Windows timing probe to $(Get-TriageTarget $cfg)" } else { 'SQL timing off' }
        $Ui.VmDestination.Text += "  ·  $($cfg.WatchSeconds) s  ·  $sql"
    }
    $Ui.VmPassword.Clear()
    $Ui.VmUser.Clear()
    $Ui.MenuBar.IsEnabled = $false
    $Ui.Workspace.Visibility = 'Collapsed'
    $Ui.VmLogin.Visibility = 'Visible'
    $null = $Ui.VmUser.Focus()
    if ($Monitor) { Set-TriageStatus $Ui 'One dedicated vCenter connection. Cancel at any time. Recent samples use UTC.' }
    else { Set-TriageStatus $Ui 'Sign in for one run or skip VMware and continue the SCCM checks.' }
    return $true
}

function Close-TriageVmSignIn {
    param($Ui)
    $Ui.VmPassword.Clear()
    $Ui.VmUser.Clear()
    $Ui.VmLogin.Visibility = 'Collapsed'
    $Ui.Workspace.Visibility = 'Visible'
    $Ui.MenuBar.IsEnabled = $true
}

function Set-TriageIdentityRows {
    param($Ui,$Run)
    $actual = if ($Run.SqlLogin) { $Run.SqlLogin } else { 'No confirmed login to the site database' }
    $master = if ($Run.MasterLogin) { $Run.MasterLogin } else { 'No confirmed login to master' }
    $service = if ($Run.ServiceAccount) { $Run.ServiceAccount } else { 'Unavailable' }
    $expected = if ($Run.ExpectedNetwork) { $Run.ExpectedNetwork } else { 'Unverified' }
    $mode = if ($Run.ServiceMatch) { 'Service' } else { 'Process' }
    $tag = if ($Run.Checks.Id -contains 'ProbeTag') { $Run.ProbeTag } else { 'No marker recorded' }
    $Ui.IdentityList.ItemsSource = @(
        New-TriageRow $mode 'Windows process' "$($Run.Identity) on $($Run.Computer)" 'Probe context' 'SQL uses integrated authentication. Comparing an account name never switches the running identity.'
        New-TriageRow 'SQL' 'Original login seen by SQL' "Site database / $actual" $Run.RespondingInstance "master / $master"
        New-TriageRow 'Service' 'Site Component Manager' "Configured service / $service" $Run.SiteServer "Expected on remote SQL / $expected. Verify domain and actual login."
        if ($Run.Endpoint) {
            $confirmed = if ($Run.Endpoint.SqlLogin) { $Run.Endpoint.SqlLogin } else { 'No confirmed login to the site database' }
            New-TriageRow 'Compared' 'Service-context result' "$confirmed / $($Run.Endpoint.Computer)" $Run.Endpoint.CollectedUtc "Endpoint capture marker / $($Run.Endpoint.ProbeTag)"
        } elseif (!$Run.ServiceMatch) {
            New-TriageRow 'Next' 'Compare the service' 'Use a protected Invoke-SccmEndpointCheck.ps1 on this site server under its existing authorized service identity.' 'Separate run' 'Open the user result first. Select Compare endpoint and choose the service evidence.json. The helper skips SQL if it cannot verify the identity.'
        }
        New-TriageRow 'Capture' 'Application marker' $tag 'Diagnostic client' 'Copy the marker from Investigation. Filtering only by the machine login can exclude an operator test.'
    )
}

function Show-TriageCaptureWindow {
    param($Ui)
    # Only a successful run in this window can supply a folder. Never follow a
    # path from an imported report, snapshot, SQL grid or CSV.
    $local = $Ui.LocalCapture
    if (!$local -or ![object]::ReferenceEquals($Ui.Run,$local.Run) -or $local.Name -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') {
        throw 'Complete a capture in this window first. For a saved file, choose its folder in Settings.'
    }
    $folder = Join-Path $Ui.Paths.Output $local.Name
    if (![IO.File]::Exists((Join-Path $folder 'SqlLogins.csv'))) { throw 'The private capture CSV is unavailable. Locate it in Settings.' }
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Ui.Config.SiteZone)
    $middle = $local.Start.AddTicks([long](($local.End - $local.Start).Ticks / 2))
    $wall = [TimeZoneInfo]::ConvertTimeFromUtc($middle,$zone)
    if ($zone.IsAmbiguousTime($wall)) {
        throw 'The capture spans a repeated local time. Choose a nearby unambiguous center and widen the window in Settings.'
    }
    Set-TriageEditing $Ui $true
    $Ui.EditCenter.Text = $wall.ToString('yyyy-MM-dd HH:mm:ss',[cultureinfo]::InvariantCulture)
    $Ui.EditMinutes.Text = '15'
    $Ui.EditCsvFolder.Text = $folder
    $Ui.EditTraceScope.SelectedItem = 'No login filter'
    $Ui.EditTraceMarker.Text = $local.Tag
    $Ui.SettingsTabs.SelectedItem = $Ui.TimeTab
    Set-TriageStatus $Ui 'Capture window and SQL trace filled in. Review logs and VMware, then save settings and choose Review files or Run live checks.'
}

function Reset-TriageXeApproval {
    param($Ui)
    $Ui.XeVerified = $null
    $Ui.XeConsent.IsChecked = $false
    $Ui.XeConsent.IsEnabled = $false
    $Ui.RunXe.IsEnabled = $false
    $Ui.XeNotice.Background = '#EFF4F7'
    $Ui.XeReceiver.Text = 'Verification reads the SQL server name, physical node, original login and effective permissions. It makes no changes.'
}

function Show-TriageXeView {
    param($Ui,[switch]$NewPlan)
    if ($Ui.Worker) { return }
    if (!(Get-TriageScopes $Ui.Config.Focus).Sql) { throw 'Choose a site and SQL investigation area first.' }
    $key = @($Ui.Config.SiteServer,$Ui.Config.PeerSite,$Ui.Config.Focus,$Ui.Config.XeSeconds,$Ui.Config.XeAllHosts,
        $Ui.Config.SqlHost,$Ui.Config.SqlInstance,$Ui.Config.Port,$Ui.Config.MultiSubnet,$Ui.Config.TestLogin) -join '|'
    if ($NewPlan -or !$Ui.XePlan -or $Ui.XeScopeKey -ne $key -or $Ui.XeUsed) {
        $Ui.XePlan = New-TriageXePlan $Ui.Config
        $Ui.XeScopeKey = $key
        $Ui.XeUsed = $false
        $Ui.XeBatch.Text = $Ui.XePlan.Batch
        $Ui.XeCleanup.Text = $Ui.XePlan.Cleanup
        $Ui.XeSession.Text = $Ui.XePlan.Name
        $Ui.SaveXe.IsEnabled = $true
    }
    Reset-TriageXeApproval $Ui
    $Ui.XeTabs.SelectedIndex = 0
    $where = Get-TriageTarget $Ui.Config
    if (!$where) { $where = 'SQL target not set' }
    $Ui.XeSummary.Text = "$where  ·  $($Ui.XePlan.Seconds) seconds  ·  $($Ui.XePlan.Scope)"
    $Ui.XeWho.Text = "$($Ui.Account)  ·  $($Ui.XePlan.Name)"
    $Ui.XeRunNote.Text = "Operator control  ·  $($Ui.XePlan.Tag). Keep this window open during capture."
    if ($Ui.Config.XeAllHosts) {
        $Ui.XeRunNote.Text = 'All client hosts selected. Unrelated login metadata may be saved in the private CSV.'
    }
    $Ui.VerifyXe.IsEnabled = $true
    $Ui.XeControl.IsEnabled = $true
    $Ui.Workspace.Visibility = 'Collapsed'
    $Ui.MenuBar.IsEnabled = $false
    $Ui.XeReview.Visibility = 'Visible'
    Set-TriageStatus $Ui 'Review the receiver and capture scope. Live checks never start a capture automatically.'
}

function Close-TriageXeView {
    param($Ui)
    if ($Ui.Worker) { return }
    Reset-TriageXeApproval $Ui
    $Ui.XeReview.Visibility = 'Collapsed'
    $Ui.Workspace.Visibility = 'Visible'
    $Ui.MenuBar.IsEnabled = $true
    Set-TriageStatus $Ui 'Back to checks. This session name remains available while the window is open.'
}

function Show-TriageXeReceiver {
    param($Ui)
    if ($Ui.Worker -or $Ui.XeUsed) { return }
    Reset-TriageXeApproval $Ui
    $Ui.XeTabs.SelectedIndex = 0
    $Ui.XeReceiver.Text = 'Verifying receiver…'
    Set-TriageStatus $Ui 'Checking SQL target and effective permissions with this Windows identity…'
    try {
        $verified = Get-TriageXeReceiver $Ui.Config $Ui.XePlan
        $Ui.XeVerified = $verified
        $route = $verified.Receiver
        if ($verified.Port) { $route += "  ·  $($verified.Address) port $($verified.Port)" }
        $message = "$route  ·  node $($verified.Node)  ·  login $($verified.Login)"
        if ($verified.Ready) {
            $Ui.XeNotice.Background = '#E0F3ED'
            $Ui.XeConsent.IsEnabled = $true
            $Ui.XeReceiver.Text = "$message`nVerified for five minutes. Permissions for create, start, read and drop were detected."
            Set-TriageStatus $Ui 'Receiver verified. Review both SQL tabs and authorize only this session.'
        } else {
            $Ui.XeNotice.Background = '#FFF1DA'
            $Ui.XeReceiver.Text = "$message`nCannot confirm $($verified.Missing). Review the target or use Save DBA scripts."
            Set-TriageStatus $Ui 'Verification incomplete. No capture started.' -Problem
        }
    } catch {
        $Ui.XeNotice.Background = '#FFF1DA'
        $Ui.XeReceiver.Text = "No capture started. $(Protect-TriageText $_.Exception.GetBaseException().Message 310)"
        throw
    }
}

function Start-TriageXeWindow {
    param($Ui)
    if ($Ui.Worker -or $Ui.XeUsed -or !$Ui.XeConsent.IsChecked -or !$Ui.XeVerified.Ready -or $Ui.XeReview.Visibility -ne 'Visible') {
        throw 'Verify and approve the current capture first.'
    }
    if ($Ui.XeSession.Text -cne $Ui.XePlan.Name) { throw 'The session to read is different from the plan. Use New session name before running.' }
    $job = $null
    try {
        $job = Start-TriageCapture $Ui.Config $Ui.XePlan $Ui.XeVerified -Approved -Control:([bool]$Ui.XeControl.IsChecked) -Confirm:$false
        if (!$job) { Set-TriageStatus $Ui 'Capture was not started.'; return }
    } catch {
        Reset-TriageXeApproval $Ui
        $Ui.XeNotice.Background = '#FFF1DA'
        $Ui.XeReceiver.Text = Protect-TriageText $_.Exception.GetBaseException().Message 400
        throw
    }
    $Ui.Worker = [pscustomobject]@{ Task = 'Capture'; Capture = $job; Cancelled = $false; Progress = @{ Message = 'Capture.sql' } }
    $Ui.XeUsed = $true
    $Ui.XeVerified = $null
    $Ui.XeTabs.SelectedIndex = 0
    foreach ($button in 'NewXe','RunXe','VerifyXe','XeConsent','XeControl','XeFooter','SaveXe') { $Ui[$button].IsEnabled = $false }
    Set-TriageBusy $Ui $true
    $Ui.ActivityLabel.Text = 'SQL CAPTURE'
    $Ui.StopButton.Content = 'Cancel and clean up'
    $Ui.Progress.Value = 0
    $Ui.XeRunNote.Text = "Starting capture on $($job.Verified.Receiver). Recovery files saved in $($job.Folder)"
    Set-TriageStatus $Ui 'Waiting for the SQL start receipt…'
    $Ui.Timer.Start()
}

function Update-TriageXeWindow {
    param($Ui)
    $job = $Ui.Worker.Capture
    if (!$job) { return }
    Update-TriageCapture $job
    if ($job.Phase -in 'Starting','Running') {
        $elapsed = [int][Math]::Floor($job.Clock.Elapsed.TotalSeconds)
        $Ui.Progress.Value = [Math]::Min(99,100.0 * $elapsed / $job.Plan.Seconds)
        $remaining = [Math]::Max(0,($job.Plan.Seconds - $elapsed))
        $message = "Waiting for SQL to start the session  ·  $elapsed s"
        if ($job.Phase -eq 'Running') {
            $message = "Capturing on $($job.Verified.Receiver)  ·  about $remaining s left. Observe the SCCM retry now."
        }
        if ($job.Cancel) { $message = 'Cancelling and verifying session removal. Keep this window open.' }
        $Ui.XeRunNote.Text = $message
        Set-TriageStatus $Ui $message
        return
    }
    $Ui.Timer.Stop()
    $Ui.Worker = $null
    Set-TriageBusy $Ui $false
    $Ui.MenuBar.IsEnabled = $false
    $Ui.ActivityLabel.Text = 'DIAGNOSTICS'
    $Ui.StopButton.Content = 'Cancel run'
    $Ui.XeFooter.IsEnabled = $true
    $Ui.NewXe.IsEnabled = $true
    Reset-TriageXeApproval $Ui
    if ($job.Phase -eq 'Finished') {
        Close-TriageXeView $Ui
        $Ui.LocalCapture = @{
            Run = $job.Result.Run; Name = $job.Plan.Name
            Start = $job.Context.Window.Start; End = $job.Context.Window.End
            Tag = if ($job.Control) { $job.Plan.Tag } else { '' }
        }
        Show-TriageReply $Ui 'Capture' @($job.Result)
        if (!$job.Result.LogProblem) {
            $message = if ($job.Result.Run.Checks.Id -contains 'XeMarker') { 'Control missing. Review capture coverage.' } else { 'Capture complete.' }
            Set-TriageStatus $Ui "$message Session removed. Private CSV under output\$($job.Plan.Name)."
        }
    } else {
        $Ui.XeTabs.SelectedIndex = 0
        $Ui.XeNotice.Background = '#FFF1DA'
        $outcome = 'Session removal confirmed.'
        if (!$job.Confirmed) {
            $outcome = "Removal unconfirmed. Have the DBA verify $($job.Plan.Name) on $($job.Verified.Receiver) and review its paired Cleanup.sql."
            $Ui.ClosePending = $false
        }
        $Ui.XeReceiver.Text = "$($job.Phase). $outcome"
        $Ui.XeRunNote.Text = "Files in $($job.Folder). Select New session name for another run."
        if ($job.Phase -eq 'Failed') { $Ui.XeRunNote.Text += " $($job.Failure)" }
        Set-TriageStatus $Ui "$($job.Phase). $outcome" -Problem:(!$job.Confirmed -or $job.Phase -eq 'Failed')
    }
    if ($Ui.ClosePending) { $Ui.Window.Close() }
}
