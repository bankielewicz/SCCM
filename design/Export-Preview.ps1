#requires -Version 5.1
<#
.SYNOPSIS
    Render the actual WPF controls with synthetic text for the offline Blender scene.
    Run in an STA desktop PowerShell session from a clean checkout.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Start-SccmSqlTriage.ps1')
$destination = Join-Path (Get-TriagePaths).Output 'previews'
[void][IO.Directory]::CreateDirectory($destination)

function Export-TriageFrame {
    param($Window, [string]$Name, [int]$Height)
    $view = $Window.Content
    $width = 1192
    $view.Measure([Windows.Size]::new($width,$Height))
    $view.Arrange([Windows.Rect]::new(0,0,$width,$Height))
    $view.UpdateLayout()
    $frame = [Windows.Media.Imaging.RenderTargetBitmap]::new(2*$width,2*$Height,192,192,[Windows.Media.PixelFormats]::Pbgra32)
    $frame.Render($view)
    $png = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $png.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($frame))
    $path = Join-Path $destination "$Name.png"
    $stream = [IO.File]::Create($path)
    try { $png.Save($stream) } finally { $stream.Dispose() }
    Write-Output $path
}

$ui = New-TriageWindow
try {
    $cfg = Get-TriageDefaults
    $cfg.SiteServer = 'site.example'
    $cfg.SiteCode = 'LAB'
    $cfg.SqlHost = 'sql.example'
    $cfg.SqlInstance = ''
    $cfg.SqlNode = ''
    $cfg.Port = '1433'
    $cfg.Database = 'CM_LAB'
    $cfg.SiteLogs = $cfg.SqlLogs = $cfg.ClientLogs = $cfg.ClientSetup = $cfg.SetupLogs = $cfg.TaskLogs = ''
    $cfg.ConfigMgrRelease = ''
    $cfg.SiteRole = 'Passive candidate'
    $cfg.PeerSite = 'peer.example'
    $cfg.InstallState = 'Installation completed / Post Installation not started'
    $cfg.NodeState = 'Installing'
    $cfg.TraceScope = 'Login filter returned no rows'
    $cfg.RightsReview = 'Verified by DBA'
    $cfg.VCenter = 'vcenter.example'
    $cfg.SiteVm = 'Site'
    $cfg.PeerVm = 'Peer'
    $cfg.SqlVm = 'Database'
    $cfg.DpServer = 'dp.example'
    $cfg.DpLogs = $cfg.CsvFolder = $cfg.ContentShare = ''
    $cfg.SiteZone = $cfg.SqlZone = 'UTC'
    $cfg.LogLevel = 'Normal'
    $ui.Config = $cfg
    $ui.Account = 'Current Windows user'
    $ui.Reference = $null
    $ui.ScreenshotButton.Content = 'SQL retry example'
    $ui.FolderNote.Text = 'Logs, evidence and reports are saved next to the launcher.'
    $ui.CurrentUser.Text = 'Current Windows user'
    $ui.PresetHint.Text = 'Use the event time on the source computer.'
    $context = [pscustomobject]@{
        Run = [pscustomobject]@{
            Schema = 'SccmSqlTriage/1'; Mode = 'Example'; Focus = ''; SiteServer = ''; SiteCode = ''; SqlHost = ''; Port = ''; SqlInstance = ''
            Database = ''; Target = ''; Identity = ''; Computer = ''; SqlNode = ''; FromUtc = ''; ToUtc = ''
            SiteZone = ''; SqlZone = ''; Window = ''; Inputs = @(); Case = $null; Checks = @(); Records = @()
            Id = 'Offline example'; ServiceMatch = $false; Analysis = $null
        }
        Checks = [Collections.Generic.List[object]]::new(); Records = [Collections.Generic.List[object]]::new()
        Level = 'Off'; LogFile = ''; Clock = [Diagnostics.Stopwatch]::StartNew()
    }
    Add-TriageExample $context
    $context.Run.Checks = $context.Checks.ToArray()
    $context.Run.Records = $context.Records.ToArray()
    $context.Run.Analysis = Get-TriageAnalysis $context.Run
    Show-TriageResult $ui $context.Run
    Set-TriageStatus $ui 'Example  ·  Offline case  ·  2 coverage gaps. Live checks use current Settings.'
    Export-TriageFrame $ui.Window 'investigation' 886
    $ui.Results.SelectedIndex = 3
    Export-TriageFrame $ui.Window 'five-whys' 966
    Show-TriageSharing $ui
    Export-TriageFrame $ui.Window 'support' 854
    Close-TriageSharing $ui
    $context.Checks.Clear()
    foreach ($role in 'Site server','Peer','SQL host','SQL instance') {
        $offset = switch ($role) { Peer { '0.7 s ± 0.6 s' } 'SQL host' { '0.3 s ± 0.6 s' } 'SQL instance' { '0.1 s ± 0.02 s' } default { 'Local UTC reference' } }
        $status = if ($role -eq 'Site server') { 'Info' } else { 'Passed' }
        Add-TriageCheck $context "Time.$role" "Clock / $role" $status $offset 'Illustrative UTC offset from the collector.' Clock
    }
    Add-TriageCheck $context TimeSpread 'Clock agreement' Passed 'Measured pairs are within the five-second tolerance.' 'Verify clock history separately for past incidents.' Clock
    $context.Run.Checks = $context.Checks.ToArray()
    $context.Run.Focus = 'Site server HA'
    $context.Run.Case.Title = 'HA clock example'
    $context.Run.Window = 'Synthetic clock comparison'
    $context.Run.Analysis.Title = 'Clock agreement across both nodes and SQL'
    $context.Run.Analysis.Summary = 'The measured offsets are within tolerance. A current measurement cannot establish clock agreement during an earlier incident.'
    $context.Run.Records = @()
    Show-TriageResult $ui $context.Run
    Set-TriageMetrics $ui @('EVIDENCE','CLOCKS','TOLERANCE','AGREEMENT') @('Example','4 readings','5 seconds','Within tolerance')
    Set-TriageStatus $ui 'Example  ·  Fictional clock readings  ·  No live queries'
    $ui.Results.SelectedItem = $ui.ClocksTab
    Export-TriageFrame $ui.Window 'clocks' 894
    Show-TriageXeView $ui
    # Static illustration only. No receiver verification or SQL execution here.
    $ui.XeWho.Text = 'Current Windows user  ·  SccmTriage_0123456789abcdef'
    $ui.XeRunNote.Text = 'Operator control  ·  SCCM SQL Triage 01234567. Keep this window open during capture.'
    $ui.XeSession.Text = 'SccmTriage_0123456789abcdef'
    $ui.XeReceiver.Text = "sql.example  ·  port 1433  ·  node db.example  ·  login Current Windows user`nVerified for five minutes. Permissions for create, start, read and drop were detected."
    $ui.XeNotice.Background = '#E0F3ED'
    $ui.XeConsent.IsEnabled = $true
    $ui.XeConsent.IsChecked = $true
    $ui.RunXe.IsEnabled = $true
    Set-TriageStatus $ui 'Example  ·  Fictional receiver and permissions  ·  No SQL session created'
    Export-TriageFrame $ui.Window 'extended-events' 878
    Close-TriageXeView $ui
    $identityRun = [pscustomobject]@{
        Identity = 'Current Windows user'; Computer = 'site.example'; SiteServer = 'site.example'
        SqlLogin = 'Operator'; MasterLogin = 'Operator'; RespondingInstance = 'sql.example'
        ServiceAccount = 'LocalSystem'; ExpectedNetwork = 'Site computer identity'; ServiceMatch = $false
        Checks = @([pscustomobject]@{ Id='ProbeTag' }); ProbeTag = 'SCCM SQL Triage a1b2c3d4'
    }
    Set-TriageIdentityRows $ui $identityRun
    $ui.IdentityTab.Visibility = 'Visible'
    Set-TriageSummary $ui 'Site server HA' 'Synthetic identity comparison' 'Which account reached the site database?' 'The user login succeeded. A separate service-context result is still needed.' '#D58A14'
    Set-TriageMetrics $ui @('SITE SERVER','SQL TARGET','DATABASE','PROBE IDENTITY') @('site.example','sql.example','CM_LAB','Operator')
    $ui.Results.SelectedItem = $ui.IdentityTab
    Set-TriageStatus $ui 'Example  ·  Fictional identity labels  ·  No live queries'
    Export-TriageFrame $ui.Window 'identity' 957
    $practice = New-TriagePerfExample $cfg $null
    Show-TriageResult $ui $practice.Run
    Set-TriageStatus $ui 'Example  ·  Synthetic host and guest samples  ·  No vCenter connection'
    Export-TriageFrame $ui.Window 'performance' 900
    $ui.Config.Focus = 'Site and SQL'
    Set-TriageEditing $ui $true
    Export-TriageFrame $ui.Window 'settings' 864
    $ui.EditFocus.SelectedItem = 'Site server HA'
    $ui.SettingsTabs.SelectedItem = $ui.HaTab
    Export-TriageFrame $ui.Window 'site-ha' 822
    $ui.SettingsTabs.SelectedItem = $ui.TraceTab
    Export-TriageFrame $ui.Window 'sql-trace' 796
    $ui.PowerCliState.Text = 'Example · VMware.VimAutomation.Core not found.'
    $ui.SettingsTabs.SelectedItem = $ui.VmTab
    Export-TriageFrame $ui.Window 'vmware' 884
    $ui.SettingsTabs.SelectedItem = $ui.PerformanceSettings
    Export-TriageFrame $ui.Window 'performance-settings' 922
    $ui.RuntimeInfo.Text = @(
        'Example desktop   |   PowerShell 7   |   ConsoleHost   |   FullLanguage'
        'Effective policy RemoteSigned   |   Group Policy scopes undefined in this example'
        'Zone markers require review. Confirm the entire installation with the Windows team.'
    ) -join [Environment]::NewLine
    $ui.RuntimeProblem.Text = 'Example · AuthorizationManager check failed while loading a background library.'
    $ui.SettingsTabs.SelectedItem = $ui.RuntimeTab
    $ui.EditRunInWindow.IsChecked = $true
    Export-TriageFrame $ui.Window 'powershell' 804
} finally { $ui.Window.Close() }
