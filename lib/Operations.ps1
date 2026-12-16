# Both hosts call the same operations. No command text or arguments come from a snapshot.
function Invoke-TriageOperation {
    param($Settings, [string]$Operation, $State, $Existing, [string]$File, [pscredential]$VmCredential = $null)
    $ErrorActionPreference = 'Stop'
    if ($Operation -in 'ReadXe','OpenXe' -and !$Settings.TraceMarker -and $Existing.ProbeTag -cmatch '\ASCCM SQL Triage [a-f0-9]{8}\z') {
        $Settings.TraceMarker = $Existing.ProbeTag
    }
    switch ($Operation) {
        'PerfExample' { New-TriagePerfExample $Settings $State }
        'Monitor' { Invoke-TriageVmMonitor $Settings $State $VmCredential }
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
        'ReadXe' {
            $State.Message = 'Reading the selected SQL Extended Events session…'
            Invoke-TriageCaptureReview $Settings $State -SessionName $File
        }
        'OpenXe' {
            $State.Message = 'Reading the selected SQL login CSV…'
            Invoke-TriageCaptureReview $Settings $State -Path $File
        }
        'Pair' {
            $State.Message = 'Comparing active and passive site server evidence…'
            $State.Percent = 35
            Merge-TriageSites $Existing (Read-TriageSnapshot $File) $Settings
        }
        default {
            try { Invoke-TriageRun $Settings $Operation $State $VmCredential }
            finally { if ($VmCredential) { $VmCredential.Password.Dispose() } }
        }
    }
}

function Get-TriageExecutionInfo {
    $policy = 'unavailable'
    $scopes = 'unavailable'
    try {
        $policy = [string](Get-ExecutionPolicy -ErrorAction Stop)
        $scopes = @(Get-ExecutionPolicy -List -ErrorAction Stop | ForEach-Object { "$($_.Scope)=$($_.ExecutionPolicy)" }) -join ', '
    } catch { $scopes = 'Policy details unavailable to this process' }
    $marked = 0
    $scripts = @(Join-Path $script:TriageHome 'Start-SccmSqlTriage.ps1')
    if ([IO.Directory]::Exists((Join-Path $script:TriageHome 'lib'))) {
        $scripts += @(Get-ChildItem -LiteralPath (Join-Path $script:TriageHome 'lib') -File -Filter '*.ps1' -ErrorAction SilentlyContinue | ForEach-Object FullName)
    }
    foreach ($item in $scripts) {
        try {
            # Only count zone markers. Never record referrer URLs or download links.
            $zone = Get-Content -LiteralPath $item -Stream Zone.Identifier -TotalCount 10 -ErrorAction Stop
            if ($zone -match '^\s*ZoneId\s*=\s*[34]\s*$') { $marked++ }
        } catch { continue }
    }
    $type = Get-TriageRegistryValue 'SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'InstallationType'
    if (!$type) { $type = 'unavailable' }
    $mode = $ExecutionContext.SessionState.LanguageMode
    @(
        "PowerShell $($PSVersionTable.PSVersion)   |   $($Host.Name)   |   $mode   |   Windows installation $type"
        "Effective policy $policy   |   $scopes"
        "Visible Internet or restricted zone markers on $marked of $($scripts.Count) scripts. Missing or unreadable markers cannot establish trust."
    ) -join [Environment]::NewLine
}

function Get-TriageErrorInfo {
    param($Record, $Worker)
    $parts = [Collections.Generic.List[string]]::new()
    $exception = $Record.Exception
    $auth = $false
    for ($depth = 0; $exception -and $depth -lt 8; $depth++) {
        if ($exception -is [System.Management.Automation.PSSecurityException]) { $auth = $true }
        $note = Protect-TriageText $exception.Message 420
        if ($note -and !$parts.Contains($note)) { $parts.Add($note) }
        $exception = $exception.InnerException
    }
    $operation = 'GUI'
    if ($Worker) {
        $operation = "$($Worker.Task) / $($Worker.Progress.Message)"
        if ($Worker.Pipe -and $Worker.Pipe.Streams.Error.Count) {
            $other = $Worker.Pipe.Streams.Error[0]
            $parts.Add((Protect-TriageText "$($other.FullyQualifiedErrorId) / $($other.Exception.Message)" 420))
        }
        if ($Worker.Progress.Failure) { $parts.Add((Protect-TriageText $Worker.Progress.Failure 420)) }
    }
    $chain = $parts -join ' → '
    $auth = $auth -or $chain -match 'AuthorizationManager|PSSecurityException|not digitally signed|running scripts is disabled|not authorized to run|cannot be loaded because'
    [pscustomobject]@{ Authorization = $auth; Stage = $operation; Detail = $chain }
}
