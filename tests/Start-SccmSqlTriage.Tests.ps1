# Offline Pester 5 tests. No live collectors or external SQL instance are required.
BeforeAll {
    $script:Project = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:Project 'lib\Load.ps1')
    function New-TestConfig {
        $c = Get-TriageDefaults
        $c.SiteZone = $c.SqlZone = 'UTC'
        $c.SiteServer = 'site.example'
        $c.SqlHost = 'sql.example'
        $c.SiteCode = 'LAB'
        $c.Database = 'CM_LAB'
        $c.Center = '2025-01-02 15:30:00'
        $c.SiteLogs = $c.SetupLogs = $c.SqlLogs = $c.ClientLogs = $c.ClientSetup = $c.TaskLogs = $script:TriageHome
        $c.EventFiles = ''
        $c
    }
    function Write-TestLog {
        param([string]$Name, [string[]]$Lines, [switch]$Unicode)
        $enc = [Text.Encoding]::UTF8
        if ($Unicode) { $enc = [Text.Encoding]::Unicode }
        [IO.File]::WriteAllLines((Join-Path $script:TriageHome $Name),$Lines,$enc)
    }
}

Describe 'SCCM SQL Triage' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($script:TriageHome)
        Mock Get-TriageRegistryValue { return '' }
    }

    Context 'Launch and settings' {
        It 'exposes no launcher or helper parameters and saves scripts as UTF-8 BOM' {
            foreach ($name in 'Start-SccmSqlTriage.ps1','Invoke-SccmEndpointCheck.ps1') {
                $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Project $name),[ref]$null,[ref]$null)
                $ast.ParamBlock | Should -BeNullOrEmpty
            }
            $files = @(Get-ChildItem $script:Project -File -Filter *.ps1) + @(Get-ChildItem (Join-Path $script:Project 'lib') -File -Filter *.ps1)
            foreach ($file in $files) { ([IO.File]::ReadAllBytes($file.FullName)[0..2] -join ',') | Should -Be '239,187,191' }
        }
        It 'does not guess a SQL host when site metadata is absent' {
            $c = Get-TriageDefaults
            $c.SqlHost | Should -BeNullOrEmpty
            $c.Port | Should -Be '1433'
            $c.LogLevel | Should -Be 'Normal'
            $c.SiteServer | Should -Be ([Environment]::MachineName)
            Assert-TriageSettings $c
        }
        It 'detects instance, port, site and database from allowlisted values' {
            Mock Get-TriageRegistryValue {
                param($Key,$Name)
                if ($Name -eq 'Site Code') { return 'LAB' }
                if ($Name -eq 'Server') { return 'sql.example\QA,1500' }
                if ($Name -eq 'Database Name') { return 'QA\CM_LAB' }
                return ''
            }
            $c = Get-TriageDefaults
            $c.SqlHost | Should -Be 'sql.example'
            $c.SiteCode | Should -Be 'LAB'
            $c.SqlInstance | Should -Be 'QA'
            $c.Database | Should -Be 'CM_LAB'
            (Get-TriageTarget $c) | Should -Be 'tcp:sql.example,1500'
            $c.Port = ''
            (Get-TriageTarget $c) | Should -Be 'tcp:sql.example\QA'
        }
        It 'rejects invalid <Field> settings' -ForEach @(
            @{ Field = 'SqlHost'; Value = 'host;other' }, @{ Field = 'Port'; Value = '65536' },
            @{ Field = 'Database'; Value = '<<UPDATE>>' }, @{ Field = 'SiteCode'; Value = 'ABCD' },
            @{ Field = 'ClientLogs'; Value = '..\elsewhere' }, @{ Field = 'Hours'; Value = '0' },
            @{ Field = 'LogLevel'; Value = 'Full' }, @{ Field = 'Timeout'; Value = '-1' },
            @{ Field = 'SiteZone'; Value = 'NotAZone' }, @{ Field = 'Center'; Value = 'tomorrow' },
            @{ Field = 'ReadSqlLog'; Value = 'false' }, @{ Field = 'SqlInstance'; Value = 'QA\other' }
        ) {
            $c = New-TestConfig
            $c.$Field = $Value
            { Assert-TriageSettings $c } | Should -Throw
        }
        It 'round trips settings, filtering extra keys and preserving booleans' {
            $c = New-TestConfig
            $c.TestLogin = $false
            $path = (Get-TriagePaths).Settings
            $c | Add-Member -NotePropertyName 'UnknownKey' -NotePropertyValue 'Ignore'
            Write-TriageFile $path ($c | ConvertTo-Json)
            $loaded = Read-TriageSettings (Get-TriageDefaults) $path
            $loaded.PSObject.Properties.Name | Should -Not -Contain 'UnknownKey'
            $loaded.TestLogin | Should -BeFalse
            $loaded.SqlHost | Should -Be 'sql.example'
        }
        It 'uses only the launcher directory even after the working directory changes' {
            Push-Location $env:WINDIR
            try {
                $result = Invoke-TriageRun (New-TestConfig) Example
                $report = Export-TriageReport $result.Run
                $id = $result.Run.Id
                $result.LogFile | Should -Be (Join-Path $script:TriageHome "logs\$id.log")
                $report | Should -Be (Join-Path $script:TriageHome "reports\$id.html")
                $result.Snapshot | Should -Be (Join-Path $script:TriageHome "output\$id\evidence.json")
            } finally { Pop-Location }
        }
        It 'keeps logging level <Level> separate from evidence and HTML' -ForEach @(
            @{Level='Off'; VerboseLog=$false; DebugLog=$false},
            @{Level='Normal'; VerboseLog=$false; DebugLog=$false},
            @{Level='Verbose'; VerboseLog=$true; DebugLog=$false},
            @{Level='Debug'; VerboseLog=$true; DebugLog=$true}
        ) {
            $c = New-TestConfig
            $c.LogLevel = $Level
            $result = Invoke-TriageRun $c Example
            $report = Export-TriageReport $result.Run $Level
            [IO.File]::Exists($report) | Should -BeTrue
            [IO.File]::Exists($result.Snapshot) | Should -BeTrue
            if ($Level -eq 'Off') { [IO.File]::Exists($result.LogFile) | Should -BeFalse }
            else {
                $log = [IO.File]::ReadAllText($result.LogFile)
                $log | Should -Match '\[Normal\]'
                ($log -match '\[Verbose\]') | Should -Be $VerboseLog
                ($log -match '\[Debug\]') | Should -Be $DebugLog
            }
        }
    }

    Context 'Log interpretation and coverage' {
        It 'uses signed minute bias in legacy and bracketed formats' {
            $legacy = 'SQL failure $$<SMS_SITE_COMPONENT_MANAGER><01-02-2025 10:30:00.123+300><thread=42 (0x2A)>'
            $line = ConvertFrom-TriageLogLine $legacy ([TimeZoneInfo]::Utc)
            $line.Thread | Should -Be '42'
            (Get-TriageTime $line.Utc) | Should -Be '2025-01-02T15:30:00.123Z'
            $modern = '<![LOG[Test message]LOG]!><time="17:30:00.123-120" date="01-02-2025" component="Test" type="3" thread="43" file="">'
            $line = ConvertFrom-TriageLogLine $modern ([TimeZoneInfo]::Utc)
            $line.Message | Should -Be 'Test message'
            $line.Flagged | Should -BeTrue
            (Get-TriageTime $line.Utc) | Should -Be '2025-01-02T15:30:00.123Z'
        }
        It 'distinguishes cleanup and a completion marker from database errors' {
            Get-TriageSignal 'ERROR: Failed to delete program group old group with error 2' 'ConfigMgrSetup.log' | Should -Be 'Setup housekeeping'
            Get-TriageSignal 'Completed Configuration Manager Site Server Setup - Installation' 'ConfigMgrSetup.log' | Should -Be 'Setup marker'
            Get-TriageSignal 'Failed to connect to the SQL Server, connection type: SMS ACCESS.' 'sitecomp.log' | Should -Be 'SMS ACCESS'
            Get-TriageSignal 'Unknown SQL Error!' 'sitecomp.log' | Should -Be 'Unknown SQL'
        }
        It 'reads UTF-16 SQL files, site log rotations and dated setup evidence in one window' {
            Write-TestLog 'sitecomp.lo_' @(
                'CSiteControlEx::GetSCF: Failed to read site information from database, retry in 5 seconds $$<Site><01-02-2025 15:29:00.000+000><thread=42>'
                'Unknown SQL Error! $$<Site><01-01-2025 15:30:00.000+000><thread=42>'
            )
            Write-TestLog 'sitecomp.log' @(
                'Failed to connect to the SQL Server, connection type: SMS ACCESS. $$<Site><01-02-2025 15:29:05.000+000><thread=42>'
                'Undated failed message'
            )
            Write-TestLog 'ConfigMgrSetup.log' @('2025-01-02 15:18:01 ERROR: Failed to delete program group Example with error 2')
            Write-TestLog 'ERRORLOG.1' @('2025-01-02 15:29:00.22 Logon Error: 18456, Severity: 14, State: 38.',"2025-01-02 15:29:00.22 Logon Login failed for user 'example'.") -Unicode
            $result = Invoke-TriageRun (New-TestConfig) Files
            $run = Read-TriageSnapshot $result.Snapshot
            $run.Records.Count | Should -Be 5
            $run.Records[0].Signal | Should -Be 'Setup housekeeping'
            $run.Records[-1].Reference | Should -Match 'thread 42'
            $run.Records.Signal | Should -Not -Contain 'Unknown SQL'
            $run.Analysis.Title | Should -Match 'could not connect'
            ($run.Analysis.Observations -join ' ') | Should -Match '2 retained clues'
            ($run.Analysis.Observations -join ' ') | Should -Match 'Nearby server state.+State: 38'
            ($run.Checks | Where-Object Name -eq 'SQL file / unavailable').Detail | Should -Match 'unreadable: ERRORLOG$'
            ($run.Checks | Where-Object Name -eq 'Site/sitecomp.log').Detail | Should -Match 'no usable time'
            $run.Analysis.Whys.Count | Should -Be 5
            $run.Analysis.State | Should -Be 'Open'
            Should -Invoke Get-TriageRegistryValue -Times 0 -Exactly -ParameterFilter { $Name -like '*Password*' }
        }
        It 'reports retained site successes either side of a failure without claiming recovery' {
            Write-TestLog 'sitecomp.log' @(
                '2025-01-02 15:28:18 Normal operations'
                '2025-01-02 15:28:20 Successfully read site information'
                '2025-01-02 15:30:01 Failed to connect to the SQL Server, connection type: SMS ACCESS.'
                '2025-01-02 15:31:01 The certificate chain was issued by an authority that is not trusted'
                '2025-01-02 15:32:45 Successfully read site information'
            )
            $run = (Invoke-TriageRun (New-TestConfig) Files).Run
            $notes = $run.Analysis.Observations -join ' '
            $notes | Should -Match 'Last earlier success clue.+15:28:20'
            $notes | Should -Match 'First later success clue.+15:32:45'
            $run.Records.Signal | Should -Contain 'TLS or handshake'
            $run.Analysis.State | Should -Be 'Open'
        }
        It 'tracks directory creation progress separately from cleanup and setup completion' {
            Write-TestLog 'ConfigMgrSetup.log' @(
                '2025-01-02 15:29:01 ERROR: Failed to delete program group Example with error 2'
                '2025-01-02 15:29:02 INFO: CreateDirectory for new program group returned: 0'
                '2025-01-02 15:29:04 Completed Configuration Manager Site Server Setup'
            )
            $r = (Invoke-TriageRun (New-TestConfig) Files).Run
            $r.Records.Signal | Should -Contain 'Setup progress'
            $r.Analysis.Title | Should -Match 'Setup housekeeping'
            ($r.Analysis.Observations -join ' ') | Should -Match 'completion marker'
        }
        It 'does not contact a live server during offline file review' {
            Mock Get-TriageWindowsHealth { throw 'unwanted' }
            Mock Test-TriageTransport { throw 'unwanted' }
            Mock Invoke-TriageSql { throw 'unwanted' }
            Mock Get-WinEvent { throw 'unwanted' }
            $result = Invoke-TriageRun (New-TestConfig) Files
            $result.Run.Records.Count | Should -Be 0
            $result.Run.Analysis.Gaps | Should -BeGreaterThan 0
            foreach ($functionName in 'Get-TriageWindowsHealth','Test-TriageTransport','Invoke-TriageSql','Get-WinEvent') {
                Should -Invoke $functionName -Times 0 -Exactly
            }
        }
        It 'retains the start and end of a retry storm and flags sample limits' {
            $c = New-TestConfig
            $c.MatchLimit = 10
            Write-TestLog 'sitecomp.log' @(0..19 | ForEach-Object { '2025-01-02 15:30:{0:00} Unknown SQL Error!' -f $_ })
            $r = (Invoke-TriageRun $c Files).Run
            $r.Records.Count | Should -Be 10
            $r.Records[0].Time | Should -Match '15:30:00'
            $r.Records[-1].Time | Should -Match '15:30:19'
            $r.Analysis.Title | Should -Match 'SQL error needs more context'
            ($r.Checks | Where-Object Name -eq 'Site/sitecomp.log').Status | Should -Be 'Warning'
        }
        It 'keeps a single middle TLS failure amid repeated SQL retries' {
            $c = New-TestConfig
            $c.MatchLimit = 10
            Write-TestLog 'sitecomp.log' @(0..35 | ForEach-Object {
                $message = 'Unknown SQL Error!'
                if ($_ -eq 18) { $message = 'SSL Provider: certificate chain not trusted' }
                '2025-01-02 15:30:{0:00} {1}' -f $_,$message
            })
            $r = (Invoke-TriageRun $c Files).Run
            $r.Records.Count | Should -Be 10
            $r.Records.Signal | Should -Contain 'TLS or handshake'
            $r.Records[0].Time | Should -Match '15:30:00'
            $r.Records[-1].Time | Should -Match '15:30:35'
        }
        It 'detects a truncated file and drops the initial partial line' {
            $c = New-TestConfig
            $c.TailMB = 1
            Write-TestLog 'sitecomp.log' @(('x' * 1100000),'2025-01-02 15:32:01 Unknown SQL Error!')
            $r = (Invoke-TriageRun $c Files).Run
            $r.Records.Count | Should -Be 1
            ($r.Checks | Where-Object Name -eq 'Site/sitecomp.log').Detail | Should -Match 'Read limit'
        }
        It 'rejects a missing or ambiguous DST wall time' {
            $c = New-TestConfig
            $c.SiteZone = 'Eastern Standard Time'
            $c.Center = '2025-11-02 01:30:00'
            { Get-TriageWindow $c } | Should -Throw
            $c.Center = '2025-03-09 02:30:00'
            { Get-TriageWindow $c } | Should -Throw
        }
        It 'does not elevate a different client login into a matched identity' {
            $run = [pscustomobject]@{ ExpectedNetwork = ([guid]::NewGuid().ToString('N') + '$'); Records = @(
                [pscustomobject]@{ Utc = '2025-01-02T15:30:03Z'; Source='SQL/ERRORLOG'; Signal='Login rejected'; Detail="Login failed for user 'other'."; Time='15:30:03' }
            ) }
            $retry = [pscustomobject]@{ Utc = '2025-01-02T15:30:00Z' }
            $near = Get-TriageCorrelation $run @($retry)
            $near.Near | Should -Be 1
            $near.MatchingName | Should -Be 0
            $run.Records[0].Detail = "Login failed for user '$($run.ExpectedNetwork)'."
            (Get-TriageCorrelation $run @($retry)).MatchingName | Should -Be 1
            (Get-TriageCorrelation $run @($retry)).NamedLogin | Should -Match 'Login failed for user'
            $run.Records[0].Utc = '2025-01-02T15:32:01Z'
            (Get-TriageCorrelation $run @($retry)).Near | Should -Be 0
        }
    }
}
