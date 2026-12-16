function Set-TriageBusy {
    param($Ui, [bool]$Busy)
    $Ui.MenuBar.IsEnabled = !$Busy
    $Ui.Navigation.IsEnabled = !$Busy
    $Ui.ActionBar.IsEnabled = !$Busy
    $Ui.Progress.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    $Ui.StopButton.Visibility = $Ui.Progress.Visibility
    $Ui.StopButton.IsEnabled = $Busy
}

function Write-TriageUiError {
    param($Ui, $Record)
    $problem = Protect-TriageText $Record.Exception.Message
    Set-TriageStatus $Ui $problem -Problem
    if ($Ui.Preferences.Visibility -eq 'Visible') { $Ui.Validation.Text = $problem }
    $log = [pscustomobject]@{ Level = $Ui.Config.LogLevel; LogFile = $Ui.UiLog; LogProblem = '' }
    Write-TriageLog $log Normal $problem
    Write-TriageLog $log Debug $Record.ScriptStackTrace
    if ($log.LogProblem) { Set-TriageStatus $Ui "$problem  /  Log unavailable: $($log.LogProblem)" -Problem }
}

function Start-TriageWorker {
    param($Ui, [string]$Task, [string]$InputPath = '')
    if ($Ui.Worker) { return }
    $progress = [hashtable]::Synchronized(@{ Percent = 0; Message = 'Starting…' })
    $work = {
        param($HomeFolder, $Settings, $Operation, $State, $Existing, $File)
        $ErrorActionPreference = 'Stop'
        . (Join-Path $HomeFolder 'lib\Load.ps1')
        switch ($Operation) {
            'Report' {
                $State.Message = 'Generating the offline HTML report…'
                $State.Percent = 45
                Export-TriageReport $Existing $Settings.LogLevel
            }
            'Open' {
                $State.Message = 'Reading saved evidence…'
                $State.Percent = 35
                [pscustomobject]@{ Run = Read-TriageSnapshot $File }
            }
            'Compare' {
                $State.Message = 'Checking both identities and SQL targets…'
                $State.Percent = 30
                Merge-TriageEndpoint $Existing (Read-TriageSnapshot $File) $Settings
            }
            default { Invoke-TriageRun $Settings $Operation $State }
        }
    }
    $pipe = [powershell]::Create()
    try {
        $null = $pipe.AddScript($work.ToString()).AddArgument($script:TriageHome).AddArgument($Ui.Config.PSObject.Copy()).AddArgument($Task).AddArgument($progress).AddArgument($Ui.Run).AddArgument($InputPath)
        $Ui.Worker = [pscustomobject]@{
            Pipe = $pipe; Async = $pipe.BeginInvoke(); Progress = $progress; Task = $Task; Cancelled = $false
        }
        Set-TriageBusy $Ui $true
        $Ui.Progress.Value = 0
        Set-TriageStatus $Ui 'Starting…'
        $Ui.Timer.Start()
    } catch {
        $pipe.Dispose()
        $Ui.Worker = $null
        Set-TriageBusy $Ui $false
        throw
    }
}

function Stop-TriageWorker {
    param($Ui)
    if (!$Ui.Worker -or $Ui.Worker.Cancelled) { return }
    $Ui.Worker.Cancelled = $true
    $Ui.StopButton.IsEnabled = $false
    Set-TriageStatus $Ui 'Cancelling after the current Windows or SQL call returns…'
    $null = $Ui.Worker.Pipe.BeginStop($null,$null)
}

function Update-TriageWorker {
    param($Ui)
    $job = $Ui.Worker
    if (!$job) { return }
    if (!$job.Async.IsCompleted) {
        $Ui.Progress.Value = $job.Progress.Percent
        if (!$job.Cancelled) { Set-TriageStatus $Ui $job.Progress.Message }
        return
    }
    $Ui.Timer.Stop()
    try {
        if ($job.Cancelled) {
            Set-TriageStatus $Ui 'Cancelled. Previous results remain available. Partial logs may remain.'
        } else {
            $items = @($job.Pipe.EndInvoke($job.Async))
            if ($job.Pipe.HadErrors) { throw $job.Pipe.Streams.Error[0] }
            if ($items.Count -ne 1) { throw "Unexpected collector response count: $($items.Count)." }
            if ($job.Task -eq 'Report') {
                $Ui.ReportPath = [string]$items[0]
                Set-TriageReportState $Ui
                Set-TriageStatus $Ui "Saved $($Ui.ReportPath)"
            } else {
                Show-TriageResult $Ui $items[0].Run
                if ($items[0].LogProblem) { Set-TriageStatus $Ui "Script logging unavailable: $($items[0].LogProblem)" -Problem }
            }
        }
    } catch { Write-TriageUiError $Ui $_ }
    finally {
        $job.Pipe.Dispose()
        $Ui.Worker = $null
        Set-TriageBusy $Ui $false
        if ($Ui.ClosePending) { $Ui.Window.Close() }
    }
}

function Open-TriageEvidence {
    param($Ui, [string]$Action)
    $picker = [Microsoft.Win32.OpenFileDialog]::new()
    $picker.Title = if ($Action -eq 'Compare') { 'Choose an endpoint evidence.json' } else { 'Open saved SCCM evidence' }
    $picker.Filter = 'Evidence snapshots (*.json)|*.json'
    $picker.InitialDirectory = $Ui.Paths.Output
    $picker.CheckFileExists = $true
    if ($picker.ShowDialog($Ui.Window)) { Start-TriageWorker $Ui $Action $picker.FileName }
}

function Invoke-TriageUiAction {
    param($Ui, [string]$Action)
    try {
        switch ($Action) {
            RunLive { Start-TriageWorker $Ui Live }
            ReviewFiles { Start-TriageWorker $Ui Files }
            Screenshots {
                if ($Ui.Reference) { Start-TriageWorker $Ui Open $Ui.ReferencePath }
                else { Start-TriageWorker $Ui Example }
            }
            Generate { if ($Ui.Run) { Start-TriageWorker $Ui Report } }
            OpenRun { Open-TriageEvidence $Ui Open }
            Compare { Open-TriageEvidence $Ui Compare }
            ExportTarget {
                $target = Export-TriageEndpointSettings $Ui.Config
                Set-TriageStatus $Ui "Review the target before deployment: $target"
            }
            Exit { $Ui.Window.Close() }
            Output { Start-Process -FilePath $Ui.Paths.Output -ErrorAction Stop }
            Reports { Start-Process -FilePath $Ui.Paths.Reports -ErrorAction Stop }
            Logs { Start-Process -FilePath $Ui.Paths.Logs -ErrorAction Stop }
            OpenReport {
                if ($Ui.ReportPath -and [IO.File]::Exists($Ui.ReportPath)) { Start-Process -FilePath $Ui.ReportPath -ErrorAction Stop }
                else { throw 'Generate a report for this result first.' }
            }
            Guide { $Ui.Results.SelectedItem = $Ui.GuideTab }
            Settings { Set-TriageEditing $Ui $true }
            Stop { Stop-TriageWorker $Ui }
            Redetect { Set-TriageEditor $Ui (Get-TriageDefaults) }
            CancelSettings { Set-TriageEditing $Ui $false }
            SaveSettings {
                $updated = Get-TriageEditor $Ui
                Write-TriageFile $Ui.Paths.Settings ($updated | ConvertTo-Json)
                $Ui.Config = $updated
                $Ui.Suppress = $true
                $Ui.Areas.SelectedItem = $updated.Focus
                $Ui.Suppress = $false
                Set-TriageEditing $Ui $false
                Show-TriagePlan $Ui
                Set-TriageStatus $Ui 'Settings saved. Previous runs are available from Open saved run.'
            }
            Rolling { $Ui.EditCenter.Clear() }
            SqlPreset { $Ui.EditCenter.Text = $Ui.Reference.SqlTime; $Ui.EditMinutes.Text = '15' }
            SetupPreset { $Ui.EditCenter.Text = $Ui.Reference.SetupTime; $Ui.EditMinutes.Text = '15' }
            SpanPreset { $Ui.EditCenter.Text = $Ui.Reference.SpanTime; $Ui.EditMinutes.Text = [string]$Ui.Reference.SpanMinutes }
            { $_ -like 'Pick*' } {
                $control = $Ui['Edit' + $Action.Substring(4)]
                $picker = [Windows.Forms.FolderBrowserDialog]::new()
                try {
                    $picker.Description = 'Select the folder containing the source logs'
                    $picker.ShowNewFolderButton = $false
                    $picker.SelectedPath = $control.Text
                    if ($picker.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { $control.Text = $picker.SelectedPath }
                } finally { $picker.Dispose() }
            }
        }
    } catch { Write-TriageUiError $Ui $_ }
}

function New-TriageWindow {
    $asset = Join-Path $script:TriageHome 'assets'
    $ui = @{ Suppress = $true; Paths = Get-TriagePaths; Commands = @{}; Timeline = @(); ClosePending = $false }
    $script:TriageUI = $ui
    $windows = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $ui.Account = $windows.Name } finally { $windows.Dispose() }
    $ui.UiLog = [IO.Path]::Combine($ui.Paths.Logs,('ui-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + "Z-$PID.log"))
    $ui.ReferencePath = [IO.Path]::Combine($ui.Paths.Output,'reference.json')
    Initialize-TriageFolders
    $defaults = Get-TriageDefaults
    $ui.Config = $defaults
    $startupError = $null
    try {
        $ui.Config = Read-TriageSettings $defaults $ui.Paths.Settings
    } catch { $startupError = $_ }
    if ([IO.File]::Exists($ui.ReferencePath)) {
        try {
            $ref = Read-TriageSnapshot $ui.ReferencePath
            if ($ref.Mode -eq 'Screenshots') { $ui.Reference = $ref.Case }
        } catch { $startupError = $_ }
    }
    $theme = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $asset 'Theme.xaml')))
    foreach ($file in 'Main','Settings') {
        $markup = [IO.File]::ReadAllText((Join-Path $asset "$file.xaml"))
        $view = [Windows.Markup.XamlReader]::Parse($markup)
        foreach ($match in [regex]::Matches($markup,'x:Name="(\w+)"')) {
            $name = $match.Groups[1].Value
            $ui[$name] = $view.FindName($name)
            if (!$ui[$name]) { throw "Missing GUI control: $name." }
        }
        if ($file -eq 'Main') {
            $ui.Window = $view
            $view.Resources.MergedDictionaries.Add($theme)
        } else { $ui.Preferences.Content = $view }
    }
    $area = [Windows.SystemParameters]::WorkArea
    if ($area.Width -lt $ui.Window.Width -or $area.Height -lt $ui.Window.Height) { $ui.Window.WindowState = 'Maximized' }
    $ui.EditLogLevel.ItemsSource = @('Off','Normal','Verbose','Debug')
    $ui.EditSiteZone.ItemsSource = @([TimeZoneInfo]::GetSystemTimeZones() | ForEach-Object Id)
    $ui.EditSqlZone.ItemsSource = $ui.EditSiteZone.ItemsSource
    $ui.Areas.ItemsSource = @((Get-TriagePlaybooks).Name) + 'All areas'
    $ui.EditFocus.ItemsSource = $ui.Areas.ItemsSource
    $ui.Areas.SelectedItem = $ui.Config.Focus
    $ui.FolderNote.Text = "Saved beside the launcher in logs, output and reports. Folder: $script:TriageHome"
    $ui.CurrentUser.Text = "This process: $($ui.Account) on $([Environment]::MachineName)"
    $ui.Timer = [Windows.Threading.DispatcherTimer]::new()
    $ui.Timer.Interval = [timespan]::FromMilliseconds(180)
    $ui.Timer.Add_Tick({ Update-TriageWorker $script:TriageUI })
    $clicked = { param($sender,$eventArgs) Invoke-TriageUiAction $script:TriageUI ([string]$sender.Tag) }
    $bindings = @{
        RunButton='RunLive'; FileButton='ReviewFiles'; ScreenshotButton='Screenshots'; LoadButton='OpenRun'
        CompareButton='Compare'; GenerateButton='Generate'; OutputButton='Output'; LogButton='Logs'
        OpenHtmlButton='OpenReport'; SettingsButton='Settings'; GuideButton='Guide'; StopButton='Stop'
    }
    foreach ($button in 'CancelSettings','SaveSettings','Redetect','Rolling','SqlPreset','SetupPreset','SpanPreset',
        'PickSiteLogs','PickSetupLogs','PickSqlLogs','PickClientLogs','PickClientSetup','PickTaskLogs','PickEventFiles') {
        $bindings[$button] = $button
    }
    foreach ($key in $bindings.Keys) { $ui[$key].Tag = $bindings[$key]; $ui[$key].Add_Click($clicked) }
    foreach ($menu in $ui.InvestigationMenu,$ui.ReportMenu) {
        $menu.Add_Click({
            param($sender,$eventArgs)
            $sender.ContextMenu.PlacementTarget = $sender
            $sender.ContextMenu.IsOpen = $true
        })
        foreach ($entry in $menu.ContextMenu.Items) {
            if ($entry -is [Windows.Controls.MenuItem]) {
                $ui.Commands[$entry.Tag] = $entry
                $entry.Add_Click($clicked)
            }
        }
    }
    if ($ui.Reference) {
        $ui.ScreenshotButton.Content = $ui.Reference.Title
        $ui.Commands.Screenshots.Header = 'Open local screenshot case'
        $ui.PresetHint.Text = 'Local screenshot presets use the displayed site time. Confirm the time zones on both hosts.'
    } else {
        foreach ($button in $ui.SqlPreset,$ui.SetupPreset,$ui.SpanPreset) { $button.Visibility = 'Collapsed' }
        $ui.PresetHint.Text = 'Use the event time on the source computer. A screenshot filename can have a different date.'
    }
    $ui.Areas.Add_SelectionChanged({
        $state = $script:TriageUI
        if (!$state.Suppress -and $state.Areas.SelectedItem) {
            $state.Config.Focus = [string]$state.Areas.SelectedItem
            Show-TriagePlan $state
        }
    })
    $ui.Filter.Add_TextChanged({ Set-TriageTimelineFilter $script:TriageUI })
    $ui.Window.Add_Closing({
        param($sender,$eventArgs)
        if ($script:TriageUI.Worker) {
            $eventArgs.Cancel = $true
            $script:TriageUI.ClosePending = $true
            Stop-TriageWorker $script:TriageUI
        } else { $script:TriageUI.Timer.Stop() }
    })
    $ui.Suppress = $false
    Show-TriagePlan $ui
    if ($startupError) { Write-TriageUiError $ui $startupError }
    return $ui
}
