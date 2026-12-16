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
    $site = $focus -in 'Site and SQL','Setup and servicing','Site roles and replication','All areas'
    $client = $focus -in 'Client health and policy','Applications and content','Software updates','OS deployment','All areas'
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
        Set-TriageMetrics $Ui @('SITE SERVER','SQL TARGET','DATABASE','WINDOWS IDENTITY') @($cfg.SiteServer,$target,$cfg.Database,$Ui.Account)
    } else {
        Set-TriageMetrics $Ui @('LOCAL CLIENT','CLIENT LOGS','WINDOWS EVENTS','WINDOWS IDENTITY') @([Environment]::MachineName,$cfg.ClientLogs,$cfg.ReadEvents.ToString(),$Ui.Account)
    }
    $plan = @(
        if ($site) {
            New-TriageRow '01' 'Site services' 'Check Site Component Manager and SMS Executive, including service identity and state.' 'Windows' 'Compare the actual service account with the Windows login used for SQL.'
            New-TriageRow '02' 'SQL connection' 'Resolve the configured names, test the SQL port and verify the database and site view.' 'Integrated security' 'A record of each test will show whether it passed, failed or could not be performed.'
        }
        if ($client) {
            New-TriageRow 'Client' 'Local endpoint' 'Check SMS Agent Host, BITS, client WMI, assigned site, disk space and restart indicators.' 'Windows' 'Run this profile on the affected client or review exported log files.'
        }
        $names = ((@($profiles.Site) + @($profiles.Client)) -join ' ').Trim() -replace ' +',', '
        if ($profiles.Name -contains 'Setup and servicing') { $names = 'ConfigMgrSetup, ConfigMgrPrereq, ConfigMgrSetupWizard, ' + $names }
        if ($profiles.Name -contains 'Client health and policy') { $names = 'ccmsetup, ' + $names }
        New-TriageRow 'Logs' 'ConfigMgr evidence' $names 'Active and rotated' 'Settings → Log folders controls where files are read.'
        New-TriageRow 'Events' 'Application and System' 'Correlate relevant warning and error events using the incident window and source time zones.' 'Event Viewer' 'Review files uses exported EVTX and text logs only.'
        New-TriageRow 'Report' 'Guided investigation' 'Review next steps and five whys. Generate an offline report when the run finishes.' 'HTML and JSON' 'Use Report to open evidence, script logs or generated reports.'
    )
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
        Set-TriageMetrics $Ui @('EVIDENCE','SOURCE FILES','TIMELINE','ROOT CAUSE') @($Run.Mode,'2 logs',"$($Run.Records.Count) rows",'Open')
    } elseif ($Run.Mode -eq 'Files') {
        Set-TriageMetrics $Ui @('EVIDENCE','SOURCE TIME','TIMELINE','COVERAGE GAPS') @('Files only',$Run.SiteZone,"$($Run.Records.Count) rows","$($a.Gaps)")
    } elseif ($Run.Focus -in 'Client health and policy','Applications and content','Software updates','OS deployment') {
        Set-TriageMetrics $Ui @('LOCAL CLIENT','TIMELINE','COVERAGE GAPS','WINDOWS IDENTITY') @($Run.Computer,"$($Run.Records.Count) rows","$($a.Gaps)",$Run.Identity)
    } else {
        Set-TriageMetrics $Ui @('SITE SERVER','SQL TARGET','DATABASE','WINDOWS IDENTITY') @($Run.SiteServer,$Run.Target,$Run.Database,$Run.Identity)
    }
    Set-TriageSummary $Ui $heading $subheading $a.Title $a.Summary $color
    $Ui.ChecksTab.Header = "Checks  $($Run.Checks.Count)"
    $Ui.ChecksList.ItemsSource = @(foreach ($item in $Run.Checks) {
        New-TriageRow $item.Status $item.Name $item.Detail $item.Category $item.Next
    })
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
        Set-TriageStatus $Ui 'Settings stay beside this launcher. No passwords are stored.'
    } else { Set-TriageStatus $Ui 'Ready.' }
}
