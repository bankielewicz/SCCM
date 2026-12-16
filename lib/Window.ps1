function Set-TriageBusy {
    param($Ui, [bool]$Busy)
    $Ui.MenuBar.IsEnabled = !$Busy -and $Ui.Preferences.Visibility -ne 'Visible'
    $Ui.Navigation.IsEnabled = !$Busy
    $Ui.ActionBar.IsEnabled = !$Busy
    $Ui.Progress.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    $Ui.StopButton.Visibility = $Ui.Progress.Visibility
    $Ui.StopButton.IsEnabled = $Busy
}

function Show-TriageExecution {
    param($Ui, [string]$Problem = '')
    if ($Ui.Preferences.Visibility -ne 'Visible') { Set-TriageEditing $Ui $true }
    $Ui.SettingsTabs.SelectedItem = $Ui.RuntimeTab
    $Ui.RuntimeInfo.Text = Get-TriageExecutionInfo
    $Ui.RuntimeProblem.Text = $Problem
}

function Write-TriageUiError {
    param($Ui, $Record)
    $failure = Get-TriageErrorInfo $Record $Ui.Worker
    $problem = $failure.Detail
    $log = [pscustomobject]@{ Level = $Ui.Config.LogLevel; LogFile = $Ui.UiLog; LogProblem = '' }
    Write-TriageLog $log Normal "$($failure.Stage) | $problem"
    Write-TriageLog $log Debug $Record.ScriptStackTrace
    if ($failure.Authorization) {
        Show-TriageExecution $Ui "PowerShell authorization failed during $($failure.Stage). $problem"
        Write-TriageLog $log Normal $Ui.RuntimeInfo.Text
        $problem = 'PowerShell authorization failed. Review the PowerShell tab with the Windows administrator.'
    }
    Set-TriageStatus $Ui $problem -Problem
    if ($Ui.Preferences.Visibility -eq 'Visible') { $Ui.Validation.Text = $problem }
    if ($log.LogProblem) { Set-TriageStatus $Ui "$problem  /  Log unavailable: $($log.LogProblem)" -Problem }
}

function Show-TriageReply {
    param($Ui, [string]$Task, [object[]]$Items)
    if ($Items.Count -ne 1) { throw "Unexpected collector response count: $($Items.Count)." }
    if ($Task -eq 'Report') {
        $Ui.ReportPath = [string]$Items[0]
        Set-TriageReportState $Ui
        Set-TriageStatus $Ui "Saved $($Ui.ReportPath)"
    } else {
        Show-TriageResult $Ui $Items[0].Run
        if ($Items[0].LogProblem) { Set-TriageStatus $Ui "Script logging unavailable: $($Items[0].LogProblem)" -Problem }
    }
}

function Update-TriageWindowProgress {
    param([int]$Percent, [string]$Message)
    $state = $script:TriageUI
    if (!$state.Worker) { return }
    if ($state.Worker.Task -eq 'Monitor') { Show-TriageWatchFrame $state }
    $state.Progress.Value = $Percent
    if (!$state.Worker.Cancelled) { Set-TriageStatus $state $Message }
    if ($state.Window.IsLoaded) {
        # Process pending WPF input and rendering between bounded calls.
        $null = $state.Window.Dispatcher.Invoke([action]{},[Windows.Threading.DispatcherPriority]::Background)
    }
    if ($state.Worker.Cancelled) { throw [OperationCanceledException]::new('Cancelled by operator.') }
}

function Start-TriageWorker {
    param($Ui, [string]$Task, [string]$InputPath = '', [pscredential]$VmCredential = $null)
    if ($Ui.Worker) { return }
    $progress = [hashtable]::Synchronized(@{ Percent = 0; Message = 'Starting…'; Failure = '' })
    if ($Ui.Config.RunInWindow -or $Task -eq 'Monitor') {
        if ($Task -eq 'Monitor') { $Ui.DisplayedRefresh = 0 }
        # Use the functions already loaded by the authorized launcher. No retry after a denial.
        $progress.Pump = { param($Percent,$Message) Update-TriageWindowProgress $Percent $Message }
        $Ui.Worker = [pscustomobject]@{ Task = $Task; Progress = $progress; Pipe = $null; Cancelled = $false }
        Set-TriageBusy $Ui $true
        $Ui.Progress.Value = 0
        try {
            $progress.Message = 'Running in the main window'
            Update-TriageWindowProgress 2 'Working in this window…'
            $items = @(Invoke-TriageOperation $Ui.Config.PSObject.Copy() $Task $progress $Ui.Run $InputPath $VmCredential)
            Show-TriageReply $Ui $Task $items
        } catch {
            if ($Ui.Worker.Cancelled) { Set-TriageStatus $Ui 'Cancelled. Previous results remain available. Partial files may remain.' }
            else { Write-TriageUiError $Ui $_ }
        } finally {
            if ($Task -eq 'Monitor') { $Ui.ActivityLabel.Text = 'DIAGNOSTICS' }
            $Ui.Worker = $null
            Set-TriageBusy $Ui $false
            if ($Ui.ClosePending) { $Ui.Window.Close() }
        }
        return
    }
    $work = {
        param($HomeFolder, $Settings, $Operation, $State, $Existing, $File, [pscredential]$VmCredential)
        $ErrorActionPreference = 'Stop'
        try {
            $State.Message = 'Authorizing the background libraries'
            . (Join-Path $HomeFolder 'lib\Load.ps1')
            $State.Message = 'Starting the operation'
            Invoke-TriageOperation $Settings $Operation $State $Existing $File $VmCredential
        } catch {
            $State.Failure = "$($_.FullyQualifiedErrorId) / $([IO.Path]::GetFileName($_.InvocationInfo.ScriptName)) / line $($_.InvocationInfo.ScriptLineNumber)"
            throw
        }
    }
    $pipe = [powershell]::Create()
    $space = $null
    try {
        # Keep the interactive PowerShell host and normal authorization checks.
        $space = [runspacefactory]::CreateRunspace($Host)
        $space.ApartmentState = 'STA'
        $space.ThreadOptions = 'ReuseThread'
        $space.Open()
        $pipe.Runspace = $space
        $null = $pipe.AddScript($work.ToString()).AddArgument($script:TriageHome).AddArgument($Ui.Config.PSObject.Copy()).AddArgument($Task).AddArgument($progress).AddArgument($Ui.Run).AddArgument($InputPath).AddArgument($VmCredential)
        $Ui.Worker = [pscustomobject]@{
            Pipe = $pipe; Space = $space; Async = $pipe.BeginInvoke(); Progress = $progress; Task = $Task; Cancelled = $false
            Started = [datetime]::UtcNow; DelayLogged = $false
        }
        Set-TriageBusy $Ui $true
        $Ui.Progress.Value = 0
        Set-TriageStatus $Ui 'Starting…'
        $Ui.Timer.Start()
    } catch {
        $pipe.Dispose()
        if ($space) { $space.Dispose() }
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
    if ($Ui.Worker.Task -eq 'Capture') {
        Set-TriageStatus $Ui 'Cancelling SQL capture and checking cleanup…'
        Stop-TriageCapture $Ui.Worker.Capture
        return
    }
    Set-TriageStatus $Ui 'Cancelling after the current Windows or SQL call returns…'
    if ($Ui.Worker.Pipe) { $null = $Ui.Worker.Pipe.BeginStop($null,$null) }
}

function Update-TriageWorker {
    param($Ui)
    $job = $Ui.Worker
    if ($job.Task -eq 'Capture') {
        try { Update-TriageXeWindow $Ui } catch { Write-TriageUiError $Ui $_ }
        return
    }
    if (!$job -or !$job.Pipe) { return }
    if (!$job.Async.IsCompleted) {
        $Ui.Progress.Value = $job.Progress.Percent
        $elapsed = [int]([datetime]::UtcNow - $job.Started).TotalSeconds
        if ($job.Progress.Message -in 'Starting…','Authorizing the background libraries' -and $elapsed -ge 8) {
            $notice = "PowerShell startup delayed ($elapsed s). Check the console. Cancel and review Settings → PowerShell → Run in this window."
            if ($job.Cancelled) { $notice = 'Waiting for PowerShell to release the worker. Check the host console for a pending prompt. No automatic retry.' }
            Set-TriageStatus $Ui $notice -Problem
            if (!$job.DelayLogged) {
                $job.DelayLogged = $true
                $log = [pscustomobject]@{ Level = $Ui.Config.LogLevel; LogFile = $Ui.UiLog; LogProblem = '' }
                Write-TriageLog $log Normal "$($job.Task) / $($job.Progress.Message) / $notice"
            }
        } elseif (!$job.Cancelled) { Set-TriageStatus $Ui "$($job.Progress.Message)  ·  $elapsed s" }
        return
    }
    $Ui.Timer.Stop()
    try {
        if ($job.Cancelled) {
            Set-TriageStatus $Ui 'Cancelled. Previous results remain available. Partial logs may remain.'
        } else {
            $items = @($job.Pipe.EndInvoke($job.Async))
            if ($job.Pipe.HadErrors) { throw $job.Pipe.Streams.Error[0] }
            Show-TriageReply $Ui $job.Task $items
        }
    } catch { Write-TriageUiError $Ui $_ }
    finally {
        $job.Pipe.Dispose()
        $job.Space.Dispose()
        $Ui.Worker = $null
        Set-TriageBusy $Ui $false
        if ($Ui.ClosePending) { $Ui.Window.Close() }
    }
}

function Open-TriageEvidence {
    param($Ui, [string]$Action)
    $picker = [Microsoft.Win32.OpenFileDialog]::new()
    $picker.Title = if ($Action -eq 'Compare') { 'Choose an endpoint evidence.json' } else { 'Open saved SCCM evidence' }
    if ($Action -eq 'Pair') { $picker.Title = 'Select the other site server''s local HA evidence.json' }
    $picker.Filter = 'Evidence snapshots (*.json)|*.json'
    $picker.InitialDirectory = $Ui.Paths.Output
    $picker.CheckFileExists = $true
    if ($picker.ShowDialog($Ui.Window)) { Start-TriageWorker $Ui $Action $picker.FileName }
}

function Invoke-TriageUiAction {
    param($Ui, [string]$Action)
    try {
        switch ($Action) {
            WatchVm { Show-TriageWatch $Ui }
            PerfExample { Start-TriageWorker $Ui PerfExample }
            RunLive {
                if (!(Show-TriageVmSignIn $Ui)) { Start-TriageWorker $Ui Live }
            }
            CancelVm { Close-TriageVmSignIn $Ui; Set-TriageStatus $Ui 'Run cancelled.' }
            SkipVm { Close-TriageVmSignIn $Ui; Start-TriageWorker $Ui Live }
            ConnectVm {
                $secure = $Ui.VmPassword.SecurePassword
                if (!$Ui.VmUser.Text.Trim() -or !$secure.Length) {
                    $secure.Dispose()
                    Set-TriageStatus $Ui 'Enter both sign-in fields or cancel.' -Problem
                    return
                }
                $credential = [pscredential]::new($Ui.VmUser.Text.Trim(),$secure)
                Close-TriageVmSignIn $Ui
                Start-TriageWorker $Ui $Ui.VmTask -VmCredential $credential
            }
            RefreshPowerCli { $Ui.PowerCliState.Text = (Get-TriagePowerCliState).Detail }
            CopyPowerCli {
                [Windows.Clipboard]::SetText($Ui.InstallPowerCli.Text)
                Set-TriageStatus $Ui 'Install command copied. Review with your VMware administrator before use.'
            }
            PrepareSupport { if ($Ui.Run) { Show-TriageSharing $Ui } }
            CloseSupport { Close-TriageSharing $Ui; Set-TriageStatus $Ui 'Back to the investigation.' }
            SaveSupport {
                $file = Export-TriageSupportPackage $Ui.Run $Ui.SupportPreview.Text -Reviewed:([bool]$Ui.ShareConsent.IsChecked)
                Close-TriageSharing $Ui
                Set-TriageStatus $Ui "Saved locally in $file"
            }
            CopyPrompt {
                if ($Ui.SupportPreview) {
                    [Windows.Clipboard]::SetText($Ui.SupportPreview.Prompt)
                    Set-TriageStatus $Ui 'Copied the prompt only. No evidence was sent.'
                }
            }
            CopyTag {
                if ($Ui.Run.ProbeTag -cmatch '\ASCCM SQL Triage [a-f0-9]{8}\z') {
                    [Windows.Clipboard]::SetText([string]$Ui.Run.ProbeTag)
                    Set-TriageStatus $Ui "Copied application marker $($Ui.Run.ProbeTag) for the DBA or SQL trace settings."
                }
            }
            Pair { Open-TriageEvidence $Ui Pair }
            ShowXe { Show-TriageXeView $Ui }
            VerifyXe { Show-TriageXeReceiver $Ui }
            RunXe { Start-TriageXeWindow $Ui }
            LinkXe { Show-TriageCaptureWindow $Ui }
            NewXe { Show-TriageXeView $Ui -NewPlan }
            CloseXe { Close-TriageXeView $Ui }
            SaveXe {
                $path = Export-TriageXePlan $Ui.XePlan
                $Ui.SaveXe.IsEnabled = $false
                Set-TriageStatus $Ui "Saved both SQL files in $path. Review with the DBA."
            }
            LiveXe {
                $sessionName = $Ui.XeSession.Text.Trim()
                if ($sessionName -cnotmatch '\ASccmTriage_[a-f0-9]{16}\z') { throw 'Enter the exact session name produced by this tool.' }
                if (!$Ui.Config.SqlHost -or !$Ui.Config.TestLogin) { throw 'Confirm the SQL target and enable Windows SQL login in Settings first.' }
                Close-TriageXeView $Ui
                Start-TriageWorker $Ui ReadXe $sessionName
            }
            FileXe {
                $picker = [Microsoft.Win32.OpenFileDialog]::new()
                $picker.Title = 'Open the exported login grid with column headers'
                $picker.Filter = 'UTF-8 login CSV (*.csv)|*.csv'
                if ($Ui.Config.CsvFolder) { $picker.InitialDirectory = $Ui.Config.CsvFolder }
                if ($picker.ShowDialog($Ui.Window)) {
                    Close-TriageXeView $Ui
                    Start-TriageWorker $Ui OpenXe $picker.FileName
                }
            }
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
            Runtime { Show-TriageExecution $Ui }
            RefreshRuntime { $Ui.RuntimeInfo.Text = Get-TriageExecutionInfo }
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
    $theme = [Windows.Markup.XamlReader]::Parse((Get-TriageAsset 'Theme.xaml'))
    foreach ($file in 'Main','Settings') {
        $markup = Get-TriageAsset "$file.xaml"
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
    if (![IO.File]::Exists((Join-Path $script:TriageHome 'lib\Load.ps1'))) {
        $ui.Config.RunInWindow = $true
        $ui.EditRunInWindow.IsEnabled = $false
        $ui.EditRunInWindow.ToolTip = 'The standalone launcher runs all checks in the current window.'
    }
    $ui.RuntimeTab.Add_GotFocus({
        if (!$script:TriageUI.RuntimeInfo.Text) { $script:TriageUI.RuntimeInfo.Text = Get-TriageExecutionInfo }
    })
    foreach ($field in 'SiteRole','InstallState','NodeState','TraceScope','RightsReview','VmMetricMode') {
        $ui["Edit$field"].ItemsSource = @(Get-TriageChoices $field)
    }
    $ui.SettingsTabs.Add_SelectionChanged({
        param($sender,$eventArgs)
        $state = $script:TriageUI
        if ($eventArgs.OriginalSource -eq $sender -and $sender.SelectedItem -eq $state.VmTab -and !$state.PowerCliState.Text) {
            $state.PowerCliState.Text = (Get-TriagePowerCliState).Detail
        }
    })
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
        PairButton='Pair'; CompareButton='Compare'; GenerateButton='Generate'; OutputButton='Output'; LogButton='Logs'
        OpenHtmlButton='OpenReport'; SettingsButton='Settings'; GuideButton='Guide'; StopButton='Stop'
    }
    foreach ($button in 'CancelSettings','SaveSettings','Redetect','RefreshRuntime','Rolling','SqlPreset','SetupPreset','SpanPreset',
        'PickContentShare','PickDpLogs','PickCsvFolder','RefreshPowerCli','CopyPowerCli','CancelVm','SkipVm','ConnectVm',
        'NewXe','SaveXe','LiveXe','FileXe','CloseXe','VerifyXe','RunXe','LinkXe',
        'CloseSupport','SaveSupport','CopyPrompt','PickSiteLogs','PickSetupLogs','PickSqlLogs','PickClientLogs','PickClientSetup','PickTaskLogs','PickEventFiles') {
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
    $ui.PerfPicker.Add_SelectionChanged({ Show-TriagePerfPlot $script:TriageUI })
    $ui.XeConsent.Add_Checked({
        $state = $script:TriageUI
        $state.RunXe.IsEnabled = [bool]($state.XeVerified.Ready -and !$state.Worker -and !$state.XeUsed)
    })
    $ui.XeConsent.Add_Unchecked({ $script:TriageUI.RunXe.IsEnabled = $false })
    $ui.ShareConsent.Add_Checked({ $script:TriageUI.SaveSupport.IsEnabled = $true })
    $ui.ShareConsent.Add_Unchecked({ $script:TriageUI.SaveSupport.IsEnabled = $false })
    $ui.CheckFilter.Add_TextChanged({ Set-TriageCheckFilter $script:TriageUI })
    $ui.AttentionOnly.Add_Click({ Set-TriageCheckFilter $script:TriageUI })
    $ui.Filter.Add_TextChanged({ Set-TriageTimelineFilter $script:TriageUI })
    $ui.Window.Add_Closing({
        param($sender,$eventArgs)
        if ($script:TriageUI.Worker) {
            $eventArgs.Cancel = $true
            $script:TriageUI.ClosePending = $true
            Stop-TriageWorker $script:TriageUI
        } else {
            $script:TriageUI.VmPassword.Clear()
            $script:TriageUI.Timer.Stop()
        }
    })
    $ui.Suppress = $false
    Show-TriagePlan $ui
    if ($startupError) { Write-TriageUiError $ui $startupError }
    return $ui
}
