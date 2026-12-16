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
            Mode = 'Example'; Focus = ''; SiteServer = ''; SiteCode = ''; SqlHost = ''; Port = ''; SqlInstance = ''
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
    Export-TriageFrame $ui.Window 'investigation' 806
    $ui.Results.SelectedIndex = 3
    Export-TriageFrame $ui.Window 'five-whys' 966
    Set-TriageEditing $ui $true
    Export-TriageFrame $ui.Window 'settings' 864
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
