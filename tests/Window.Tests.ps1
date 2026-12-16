# WPF controls are exercised offscreen. The test cannot launch live probes.
Describe 'SCCM desktop workflow' -Skip:($env:OS -ne 'Windows_NT' -or [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    BeforeAll {
        $project = Split-Path -Parent $PSScriptRoot
        . (Join-Path $project 'Start-SccmSqlTriage.ps1')
        function Invoke-TestButton {
            param($Button)
            $Button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent,$Button))
        }
        function Wait-TestWindow {
            param($Ui)
            $Ui.Worker.Async.AsyncWaitHandle.WaitOne(25000) | Should -BeTrue
            Update-TriageWorker $Ui
            $Ui.Worker | Should -BeNullOrEmpty
            $Ui.ActionBar.IsEnabled | Should -BeTrue
        }
    }
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        foreach ($name in 'Start-SccmSqlTriage.ps1','assets','lib') {
            Copy-Item -LiteralPath (Join-Path $project $name) -Destination $script:TriageHome -Recurse
        }
        Mock Get-TriageRegistryValue { '' }
        $script:Ui = New-TriageWindow
        # Exercise the optional worker in its own fixtures. The standalone test verifies the default.
        $script:Ui.Config.RunInWindow = $false
    }
    AfterEach {
        if ($script:Ui.Worker) { Stop-TriageWorker $script:Ui; Wait-TestWindow $script:Ui }
        $script:Ui.Window.Close()
    }
    It 'runs the self-contained launcher alone with no background library or external template' {
        $lone = Join-Path $TestDrive 'single launcher'
        [void][IO.Directory]::CreateDirectory($lone)
        Copy-Item -LiteralPath (Join-Path $project 'Start-SccmSqlTriage.ps1') -Destination $lone
        . (Join-Path $lone 'Start-SccmSqlTriage.ps1')
        $app = New-TriageWindow
        try {
            $app.Config.RunInWindow | Should -BeTrue
            $app.EditRunInWindow.IsEnabled | Should -BeFalse
            Invoke-TestButton $app.ScreenshotButton
            $app.Run.Mode | Should -Be 'Example'
            $app.Worker | Should -BeNullOrEmpty
            Invoke-TestButton $app.GenerateButton
            [IO.File]::Exists($app.ReportPath) | Should -BeTrue
            (Split-Path $app.ReportPath) | Should -Be (Join-Path $lone 'reports')
            [IO.Directory]::Exists((Join-Path $lone 'lib')) | Should -BeFalse
        } finally { $app.Window.Close() }
    }
    It 'warns when the background library step takes unusually long' {
        $ui = $script:Ui
        $ui.Worker = [pscustomobject]@{
            Task='Example'; Pipe=$true; Cancelled=$false; DelayLogged=$false
            Async=@{ IsCompleted = $false }; Started=[datetime]::UtcNow.AddSeconds(-15)
            Progress=@{ Message = 'Authorizing the background libraries'; Percent = 0 }
        }
        try {
            Update-TriageWorker $ui
            $ui.Status.Text | Should -Match 'Check the console'
            $ui.Worker.DelayLogged | Should -BeTrue
        } finally { $ui.Worker = $null }
    }
    It 'launches idle and exposes every setting' {
        $script:Ui.Worker | Should -BeNullOrEmpty
        $script:Ui.Areas.Items.Count | Should -Be 10
        $script:Ui.GenerateButton.IsEnabled | Should -BeFalse
        Invoke-TestButton $script:Ui.SettingsButton
        $script:Ui.Preferences.Visibility.ToString() | Should -Be 'Visible'
        foreach ($field in $script:Ui.Config.PSObject.Properties.Name) { $script:Ui.ContainsKey("Edit$field") | Should -BeTrue }
        $script:Ui.EditPort.Text = '65536'
        Invoke-TestButton $script:Ui.SaveSettings
        $script:Ui.Validation.Text | Should -Match '65535'
        Invoke-TestButton $script:Ui.CancelSettings
        $script:Ui.Config.Port | Should -Be '1433'
    }
    It 'runs the example, filters the timeline, displays 5 Whys and generates the menu report' {
        $ui = $script:Ui
        Invoke-TestButton $ui.ScreenshotButton
        Wait-TestWindow $ui
        $ui.Run.Mode | Should -Be 'Example'
        $ui.ChecksList.Items.Count | Should -Be 4
        $ui.WhysList.Items.Count | Should -Be 5
        $ui.Filter.Text = 'SMS ACCESS'
        $ui.TimelineList.Items.Count | Should -Be 2
        $menu = $ui.Commands.Generate
        $menu.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.MenuItem]::ClickEvent,$menu))
        Wait-TestWindow $ui
        [IO.File]::Exists($ui.ReportPath) | Should -BeTrue
        [IO.File]::ReadAllText($ui.ReportPath) | Should -Match 'Root cause analysis'
        $ui.OpenHtmlButton.Visibility.ToString() | Should -Be 'Visible'
    }
    It 'rewraps rows after shrinking the desktop window' {
        $ui = $script:Ui
        $view = $ui.Window.Content
        foreach ($width in 1214,949) {
            $view.Measure([Windows.Size]::new($width,600))
            $view.Arrange([Windows.Rect]::new(0,0,$width,600))
            $view.UpdateLayout()
            $row = $ui.ChecksList.ItemContainerGenerator.ContainerFromIndex(0)
            $row.ActualWidth | Should -BeGreaterThan 500
            $row.ActualWidth | Should -BeLessOrEqual $ui.ChecksList.ActualWidth
        }
    }
    It 'identifies nested authorization failures, shows the failed phase and never retries automatically' {
        $ui = $script:Ui
        $ui.Config.LogLevel = 'Normal'
        $failure = [Management.Automation.PSSecurityException]::new('AuthorizationManager check failed.')
        $outer = [InvalidOperationException]::new('Exception calling EndInvoke',$failure)
        $record = [Management.Automation.ErrorRecord]::new($outer,'WorkerFailed','SecurityError',$null)
        $ui.Worker = [pscustomobject]@{ Task = 'Example'; Pipe = $null; Progress = @{ Message = 'Authorizing the background libraries' } }
        try { Write-TriageUiError $ui $record } finally { $ui.Worker = $null }
        $ui.SettingsTabs.SelectedItem | Should -Be $ui.RuntimeTab
        $ui.Preferences.Visibility.ToString() | Should -Be 'Visible'
        $ui.RuntimeProblem.Text | Should -Match 'AuthorizationManager'
        $ui.RuntimeProblem.Text | Should -Match 'background libraries'
        $ui.RuntimeInfo.Text | Should -Match 'Effective policy'
        [IO.File]::ReadAllText($ui.UiLog) | Should -Match 'AuthorizationManager'
        $ui.Config.RunInWindow | Should -BeFalse
        $ui.Run | Should -BeNullOrEmpty
    }
    It 'keeps a real asynchronous authorization exception out of the SQL diagnosis' {
        $ui = $script:Ui
        # Isolated fixture only. Reproduce a terminating security exception inside the worker.
        $fixture = Join-Path $script:TriageHome 'lib\Load.ps1'
        [IO.File]::WriteAllText($fixture,"throw [System.Management.Automation.PSSecurityException]::new('AuthorizationManager check failed.')")
        Invoke-TestButton $ui.ScreenshotButton
        Wait-TestWindow $ui
        $ui.Run | Should -BeNullOrEmpty
        $ui.Worker | Should -BeNullOrEmpty
        $ui.RuntimeProblem.Text | Should -Match 'Authorizing the background libraries'
        $ui.Status.Text | Should -Match 'PowerShell authorization failed'
        $ui.MenuBar.IsEnabled | Should -BeFalse
        Invoke-TestButton $ui.CancelSettings
        $ui.MenuBar.IsEnabled | Should -BeTrue
    }
    It 'executes an approved in-window example and report without starting a background host' {
        $ui = $script:Ui
        Invoke-TriageUiAction $ui Runtime
        $ui.EditRunInWindow.IsChecked = $true
        Invoke-TestButton $ui.SaveSettings
        $ui.Config.RunInWindow | Should -BeTrue
        Invoke-TestButton $ui.ScreenshotButton
        $ui.Worker | Should -BeNullOrEmpty
        $ui.Run.Mode | Should -Be 'Example'
        Invoke-TestButton $ui.GenerateButton
        [IO.File]::Exists($ui.ReportPath) | Should -BeTrue
        $ui.RunButton.IsEnabled | Should -BeTrue
        $ui.MenuBar.IsEnabled | Should -BeTrue
    }

    It 'restores new HA preferences, validates roles and keeps connection settings out of the snapshot' {
        $ui = $script:Ui
        $ui.Areas.SelectedItem = 'Site server HA'
        Invoke-TestButton $ui.SettingsButton
        $ui.SettingsTabs.SelectedItem | Should -Be $ui.HaTab
        $ui.EditSiteRole.SelectedItem = 'Passive candidate'
        $ui.EditPeerSite.Text = 'peer.example.test'
        $ui.EditInstallState.SelectedItem = 'Installation completed / Post Installation not started'
        $ui.EditNodeState.SelectedItem = 'Installing'
        $ui.EditClockTolerance.Text = '9'
        $ui.EditConfigMgrRelease.Text = '2603'
        $ui.EditTraceScope.SelectedItem = 'Login filter returned no rows'
        $ui.EditRightsReview.SelectedItem = 'Verified by DBA'
        $ui.EditTestOdbc.IsChecked = $true
        Invoke-TestButton $ui.SaveSettings
        $cfg = Read-TriageSettings (Get-TriageDefaults) $ui.Paths.Settings
        $cfg.ClockTolerance | Should -Be 9
        $cfg.SiteRole | Should -Be 'Passive candidate'
        $cfg.InstallState | Should -Match 'not started'
        $cfg.TestOdbc | Should -BeTrue
        $cfg.ConfigMgrRelease | Should -Be '2603'
        $cfg.RightsReview | Should -Be 'Verified by DBA'
        $cfg.PSObject.Properties.Name | Should -Not -Contain 'VmPassword'
        $cfg.PSObject.Properties.Name | Should -Not -Contain 'VmUser'
        $ui.Areas.SelectedItem = 'Distribution point'
        Invoke-TestButton $ui.SettingsButton
        $ui.SettingsTabs.SelectedItem | Should -Be $ui.DpTab
    }
    It 'allows only a reviewed support ZIP and remembers the selected result' {
        $ui = $script:Ui
        $ui.Config.RunInWindow = $true
        $ui.Commands.PrepareSupport.IsEnabled | Should -BeFalse
        Invoke-TestButton $ui.ScreenshotButton
        $ui.Commands.PrepareSupport.IsEnabled | Should -BeTrue
        $ui.CheckFilter.Text = 'Site database read'
        $ui.ChecksList.Items.Count | Should -Be 1
        $ui.CheckFilter.Clear()
        $ui.AttentionOnly.IsChecked = $true
        Set-TriageCheckFilter $ui
        $ui.ChecksList.Items.Count | Should -Be 3
        Invoke-TriageUiAction $ui PrepareSupport
        $ui.Sharing.Visibility.ToString() | Should -Be 'Visible'
        $ui.SupportTabs.Items.Count | Should -Be 3
        $ui.SaveSupport.IsEnabled | Should -BeFalse
        $ui.ShareConsent.IsChecked = $true
        $ui.SaveSupport.IsEnabled | Should -BeTrue
        Invoke-TestButton $ui.SaveSupport
        $ui.Status.Text | Should -Match 'Saved locally'
        $ui.Sharing.Visibility.ToString() | Should -Be 'Collapsed'
        $ui.Run.Mode | Should -Be 'Example'
        $files = Get-ChildItem -LiteralPath (Get-TriagePaths $ui.Run.Id).Directory -Filter 'support-*.zip'
        @($files).Count | Should -Be 1
        Invoke-TriageUiAction $ui PrepareSupport
        $ui.SaveSupport.IsEnabled | Should -BeFalse
        Invoke-TestButton $ui.CloseSupport
        $ui.SupportPreview | Should -BeNullOrEmpty
    }
    It 'opens sign-in only on explicit live opt-in and clears it on cancel' {
        $ui = $script:Ui
        Mock Get-TriagePowerCliState { [pscustomobject]@{ Ready=$true; Detail='Fixture' } }
        $ui.Config.VCenter = 'vc.example.test'
        $ui.Config.SiteServer = 'site.example.test'
        Show-TriageVmSignIn $ui | Should -BeFalse
        $ui.Config.VmwareEnabled = $true
        $ui.Config.Focus = 'Distribution point'
        Show-TriageVmSignIn $ui | Should -BeFalse
        $ui.Config.Focus = 'Site server HA'
        Show-TriageVmSignIn $ui | Should -BeTrue
        $ui.VmDestination.Text | Should -Match 'vc.example.test'
        $ui.VmUser.Text = 'example'
        Invoke-TestButton $ui.CancelVm
        $ui.VmUser.Text | Should -BeNullOrEmpty
        $ui.VmPassword.SecurePassword.Length | Should -Be 0
        $ui.MenuBar.IsEnabled | Should -BeTrue
        $ui.Worker | Should -BeNullOrEmpty
    }
    It 'previews matching XE scripts, restores the plan and displays imported SQL activity' {
        $ui = $script:Ui
        $ui.Config.RunInWindow = $true
        $ui.Config.SiteServer = 'site.example.test'
        Invoke-TriageUiAction $ui ShowXe
        $ui.XeReview.Visibility.ToString() | Should -Be 'Visible'
        $id = $ui.XeSession.Text
        $ui.XeBatch.Text | Should -Match $id
        $ui.XeCleanup.Text | Should -Match $id
        Invoke-TestButton $ui.SaveXe
        $ui.SaveXe.IsEnabled | Should -BeFalse
        Invoke-TestButton $ui.CloseXe
        Invoke-TriageUiAction $ui ShowXe
        $ui.XeSession.Text | Should -Be $id
        Invoke-TestButton $ui.NewXe
        $ui.XeSession.Text | Should -Not -Be $id
        Invoke-TestButton $ui.CloseXe
        $file = Join-Path $script:TriageHome 'capture.csv'
        $time = Get-TriageTime ([datetime]::UtcNow.AddMinutes(-1))
        [IO.File]::WriteAllText($file,"timestamp_utc,event_name,client_hostname`n$time,login,site")
        Start-TriageWorker $ui OpenXe $file
        $ui.Run.Mode | Should -Be Capture
        $ui.Results.SelectedItem | Should -Be $ui.CaptureTab
        $ui.CaptureList.Items.Count | Should -BeGreaterThan 1
        $ui.Run.Records[0].Signal | Should -Be 'Login observed'
    }
    It 'separates process, master, catalog and service identity rows' {
        $ui = $script:Ui
        $ctx = New-TriageContext $ui.Config Live $null
        $ctx.Run.MasterLogin = 'first'
        $ctx.Run.SqlLogin = 'second'
        $ctx.Run.ServiceAccount = 'service'
        Add-TriageCheck $ctx Identity 'Endpoint identity' Skipped 'Synthetic check' '' Identity
        Show-TriageResult $ui (Complete-TriageRun $ctx).Run
        $ui.IdentityTab.Visibility.ToString() | Should -Be Visible
        $ui.IdentityList.Items.Count | Should -Be 5
        $ui.IdentityList.Items[1].Detail | Should -Match 'second'
        $ui.IdentityList.Items[1].Next | Should -Match 'first'
        $ui.IdentityList.Items[2].Detail | Should -Match 'service'
    }
    It 'shows a separate clock view and enables only appropriate commands' {
        $ui = $script:Ui
        $ui.Config.Focus = 'Site server HA'
        $ctx = New-TriageContext $ui.Config Live $null
        Add-TriageCheck $ctx TimeSpread 'Clock agreement' Warning 'Sample divergence' 'Review time services.' Clock
        Add-TriageCheck $ctx ProbeTag 'Capture marker' Info 'Tag' 'Use the marker' Trace
        Show-TriageResult $ui (Complete-TriageRun $ctx).Run
        $ui.ClocksList.Items.Count | Should -Be 1
        $ui.ClocksTab.Visibility.ToString() | Should -Be Visible
        $ui.Commands.Pair.IsEnabled | Should -BeTrue
        $ui.Commands.CopyTag.IsEnabled | Should -BeTrue
        $ui.Run.ProbeTag = 'Arbitrary value'
        Set-TriageReportState $ui
        $ui.Commands.CopyTag.IsEnabled | Should -BeFalse
    }
    It 'recovers from cancellation without replacing a previous result' {
        $ui = $script:Ui
        Invoke-TestButton $ui.ScreenshotButton
        Wait-TestWindow $ui
        $previous = $ui.Run.Id
        Invoke-TestButton $ui.ScreenshotButton
        Invoke-TestButton $ui.StopButton
        Wait-TestWindow $ui
        $ui.Run.Id | Should -Be $previous
        $ui.Status.Text | Should -Match 'Cancelled'
    }
}
