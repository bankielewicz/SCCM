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
    }
    AfterEach {
        if ($script:Ui.Worker) { Stop-TriageWorker $script:Ui; Wait-TestWindow $script:Ui }
        $script:Ui.Window.Close()
    }
    It 'launches idle and exposes every setting' {
        $script:Ui.Worker | Should -BeNullOrEmpty
        $script:Ui.Areas.Items.Count | Should -Be 8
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
