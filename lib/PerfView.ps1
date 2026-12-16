function Show-TriagePerfPlot {
    param($Ui)
    $s = $Ui.PerfPicker.SelectedItem.Series
    $grid = $Ui.PerfChart
    $grid.Children.Clear()
    if (!$s) { return }
    $plot = Get-TriagePerfPlot $s
    $Ui.PerfHeadline.Text = "$($s.Entity)  ·  $($s.Label)"
    $Ui.PerfHeadline.ToolTip = $Ui.PerfHeadline.Text
    $Ui.PerfFlag.Text = if ($s.Overlap) { "$($s.Overlap) overlaps  ·  vertical lines" } elseif ($s.Alerts) { "$($s.Alerts) flagged samples" } else { 'Measured' }
    $Ui.PerfFlag.Foreground = if ($s.Alerts) { '#A14A12' } else { '#096F65' }
    $stat = "Latest $($s.Latest) $($s.Unit)    /    Peak $($s.Peak) $($s.Unit)    /    $($s.Count) samples"
    if ($s.Kind -notin 'SQL client','SCCM log') { $stat += "    /    Last interval $($s.Interval) s" }
    if ($s.Limit) { $stat += "    /    Review at $($s.Limit) $($s.Unit)" }
    $Ui.PerfNumbers.Text = $stat
    $Ui.PerfBegin.Text = ([datetimeoffset]::Parse($s.Points[0].Utc)).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
    $Ui.PerfEnd.Text = ([datetimeoffset]::Parse($s.Points[-1].Utc)).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
    $Ui.PerfEvidence.Text = "Peak at $($s.PeakUtc)  ·  $($s.Placement)"
    $Ui.PerfWhy.Text = $s.Hint
    if ($s.Overlap) { $Ui.PerfWhy.Text += " A site symptom or slow SQL probe overlaps the sample ending $($s.FirstOverlap). Verify cause independently." }
    foreach ($level in 7,50,93,$plot.Level) {
        if ($level -lt 0) { continue }
        $axis = [Windows.Shapes.Line]::new()
        $axis.X1 = 3; $axis.X2 = 817; $axis.Y1 = $level; $axis.Y2 = $level
        $axis.Stroke = '#D6E5EA'
        if ($level -eq $plot.Level) { $axis.Stroke = '#CB8339'; $axis.StrokeDashArray = '5,4' }
        $null = $grid.Children.Add($axis)
    }
    $path = $null
    foreach ($p in $plot.Points) {
        if (!$path -or $p.Break) {
            $path = [Windows.Shapes.Polyline]::new()
            $path.Stroke = '#007D75'
            $path.StrokeThickness = 2.6
            $path.StrokeLineJoin = 'Round'
            $null = $grid.Children.Add($path)
        }
        if ($p.Coincident) {
            $marker = [Windows.Shapes.Line]::new()
            $marker.X1 = $marker.X2 = $p.X
            $marker.Y1 = 2; $marker.Y2 = 98
            $marker.Stroke = '#A43D51'; $marker.StrokeThickness = 1.4
            $marker.StrokeDashArray = '2,3'
            $marker.ToolTip = "Site symptom or slow probe in interval ending $($p.Label)"
            $null = $grid.Children.Add($marker)
        }
        $path.Points.Add([Windows.Point]::new($p.X,$p.Y))
        $size = if ($p.Hot) { 7 } elseif ($plot.Points.Count -gt 65) { 3 } else { 5 }
        $dot = [Windows.Shapes.Ellipse]::new()
        $dot.Width = $dot.Height = $size
        $dot.Fill = if ($p.Hot) { '#BE5516' } else { '#007D75' }
        $dot.ToolTip = $p.Label
        [Windows.Controls.Canvas]::SetLeft($dot,($p.X - $size / 2.0))
        [Windows.Controls.Canvas]::SetTop($dot,($p.Y - $size / 2.0))
        $null = $grid.Children.Add($dot)
    }
}

function Set-TriagePerfView {
    param($Ui,[object[]]$Series,[switch]$Choose)
    if (!$Series.Count) {
        $Ui.PerfTab.Visibility = 'Collapsed'
        $Ui.PerfPicker.ItemsSource = $null
        return
    }
    $old = $Ui.PerfPicker.SelectedItem.Key
    $rows = @(foreach ($s in $Series) {
        $notice = if ($s.Overlap) { 'Overlap   ' } elseif ($s.Alerts) { 'Review   ' } else { '' }
        [pscustomobject]@{
            Series = $s; Key = "$($s.Origin)|$($s.Role)|$($s.Kind)|$($s.Entity)|$($s.Metric)"
            Display = "$notice$($s.Origin)    /    $($s.Role) $($s.Kind)    /    $($s.Label)    /    $($s.Entity)"
        }
    })
    $Ui.PerfCount.Text = "$($rows.Count) series"
    $Ui.PerfTab.Visibility = 'Visible'
    $Ui.PerfPicker.ItemsSource = $rows
    $same = @($rows | Where-Object Key -eq $old)
    if ($same.Count) { $Ui.PerfPicker.SelectedItem = $same[0] } else { $Ui.PerfPicker.SelectedIndex = 0 }
    if ($Choose) { $Ui.Results.SelectedItem = $Ui.PerfTab }
}

function Show-TriageWatchFrame {
    param($Ui)
    $data = $Ui.Worker.Progress
    if (!$data.Refresh -or $data.Refresh -eq $Ui.DisplayedRefresh) { return }
    $Ui.DisplayedRefresh = $data.Refresh
    $rows = @($data.Frame)
    $Ui.Heading.Text = 'ESXi live watch'
    $Ui.Subheading.Text = "Refresh $($data.Refresh)  ·  $(Get-TriageTime)"
    $Ui.Headline.Text = 'Comparing the latest available VM and host counters'
    $Ui.Summary.Text = 'Choose a series to inspect peaks and sample times. Cancel to stop and retain the collected samples.'
    $Ui.ActivityLabel.Text = 'LIVE WATCH'
    $high = @($rows | Where-Object Alerts -gt 0).Count
    $hosts = @($rows | Where-Object Kind -eq 'ESXi' | Select-Object -ExpandProperty Entity -Unique).Count
    Set-TriageMetrics $Ui @('REFRESH','ESXi HOSTS','SERIES','FLAGGED') @([string]$data.Refresh,[string]$hosts,[string]$rows.Count,[string]$high)
    Set-TriagePerfView $Ui $rows -Choose:($data.Refresh -eq 1 -or $Ui.PerfTab.Visibility -ne 'Visible')
    if (!$rows.Count) { $Ui.Summary.Text = 'No usable counters yet. Check collection coverage at the end of this watch.' }
}

function Show-TriageWatch {
    param($Ui)
    if ($Ui.Worker) { return }
    if (!(Get-TriageScopes $Ui.Config.Focus).Virtualization) { throw 'Select a site SQL area to watch VMware.' }
    if (!(Show-TriageVmSignIn $Ui -Monitor)) {
        Set-TriageEditing $Ui $true
        $Ui.SettingsTabs.SelectedItem = $Ui.VmTab
        $Ui.PowerCliState.Text = (Get-TriagePowerCliState).Detail
        $Ui.Validation.Text = 'Enable VMware, confirm vCenter and an exact guest, then check PowerCLI. Use Performance for the watch duration.'
        Set-TriageStatus $Ui 'VMware settings required. No connection was attempted.'
    }
}
