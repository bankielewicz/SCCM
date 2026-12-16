# These commands are local stand-ins. A real module and server are never used.
BeforeAll {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\Load.ps1')
    function Get-PowerCLIConfiguration { [CmdletBinding()]param() throw 'Missing mock' }
    function Connect-VIServer {
        [CmdletBinding()]param($Server,$Port,$Protocol,[pscredential]$Credential,[switch]$NotDefault)
        throw 'Missing mock'
    }
    function Disconnect-VIServer {
        [CmdletBinding(SupportsShouldProcess)]param($Server)
        if ($PSCmdlet.ShouldProcess('Fixture')) { throw 'Missing mock' }
    }
    function Get-VM { [CmdletBinding()]param($Server,$Name) throw 'Missing mock' }
    function Get-VMHost { [CmdletBinding()]param($Server,$Name) throw 'Missing mock' }
    function Get-VIEvent { [CmdletBinding()]param($Server,$Entity,$Start,$Finish) throw 'Missing mock' }
}
Describe 'Optional VMware evidence' {
    BeforeEach {
        $script:TriageHome = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock Get-TriageRegistryValue { '' }
        $cfg = Get-TriageDefaults
        $cfg.Focus = 'Site server HA'
        $cfg.SiteServer = 'site.example.test'
        $cfg.PeerSite = 'peer.example.test'
        $cfg.SqlHost = 'listener.example.test'
        $cfg.DpServer = 'dist.example.test'
        $cfg.VCenter = 'vc.example.test'
        $cfg.VmwareEnabled = $true
        $cfg.VmMetricMode = 'Events only'
        $cfg.LogLevel = 'Off'
        $cfg.SiteZone = 'UTC'
        $cfg.Center = '2025-01-02 12:00:00'
        $script:Context = New-TriageContext $cfg Live $null
        $script:FixtureCredential = [pscredential]::new('fixture',[Security.SecureString]::new())
        Mock Import-Module { } -ParameterFilter { $Name -eq 'VMware.VimAutomation.Core' }
        Mock Get-TriagePowerCliState { [pscustomobject]@{ Ready=$true; Detail='Fixture' } }
        Mock Get-PowerCLIConfiguration { [pscustomobject]@{ InvalidCertificateAction='Fail' } }
        Mock Connect-VIServer { [pscustomobject]@{ Name='FixtureConnection' } }
        Mock Disconnect-VIServer { }
        Mock Get-VM {
            [pscustomobject]@{
                Name=$Name; VMHost=[pscustomobject]@{ Name='ClusterNode' }; PowerState='PoweredOn'
                ExtensionData=[pscustomobject]@{
                    GuestHeartbeatStatus='green'; Guest=[pscustomobject]@{ ToolsRunningStatus='guestToolsRunning' }
                    Runtime=[pscustomobject]@{ ConsolidationNeeded=$false }
                }
            }
        }
        Mock Get-VIEvent {
            [pscustomobject]@{
                CreatedTime=[datetime]::new(2025,1,2,12,1,0,[DateTimeKind]::Utc)
                Key=1; EventTypeId='VmMigratedEvent'; FullFormattedMessage='private sample'
            }
        }
    }
    AfterEach { $script:FixtureCredential.Password.Dispose() }
    It 'omits a listener and any target that is also the DP' {
        $cfg = $script:Context.Config
        (Get-TriageVmTargets $cfg).Name -join ',' | Should -Be 'site,peer'
        $cfg.SqlVm = 'dist'
        (Get-TriageVmTargets $cfg).Name -join ',' | Should -Be 'site,peer'
        $cfg.SqlVm = 'named-database-guest'
        (Get-TriageVmTargets $cfg).Name | Should -Contain 'named-database-guest'
        $cfg.Focus = 'Distribution point'
        @(Get-TriageVmTargets $cfg).Count | Should -Be 0
    }
    It 'queries named guests and one shared host using a scoped connection, then disconnects' {
        Read-TriageVmware $script:Context $script:FixtureCredential
        Should -Invoke Connect-VIServer -Times 1 -Exactly -ParameterFilter { $Server -eq 'vc.example.test' -and $NotDefault -and $Protocol -eq 'https' }
        Should -Invoke Get-VM -Times 2 -Exactly -ParameterFilter { $Server.Name -eq 'FixtureConnection' -and $Name -in 'site','peer' }
        Should -Invoke Get-VIEvent -Times 3 -Exactly -ParameterFilter { $Server.Name -eq 'FixtureConnection' -and $Start -and $Finish }
        Should -Invoke Disconnect-VIServer -Times 1 -Exactly -ParameterFilter { $Server.Name -eq 'FixtureConnection' }
        $script:Context.Checks.Id | Should -Contain VmPlacement
        $script:Context.Records.Count | Should -Be 2
        $script:Context.Records.Detail -join ' ' | Should -Not -Match 'private sample'
    }
    It 'uses the same incident hosts for events and counters after a migration and skips the current host' {
        $ctx = $script:Context
        $ctx.Config.PeerSite = ''
        $ctx.Config.PeerVm = ''
        $ctx.Config.VmMetricMode = 'Incident history'
        Mock Get-VMHost { [pscustomobject]@{ Name=$Name } }
        Mock Get-VIEvent {
            if ($Entity.Name -eq 'site') {
                [pscustomobject]@{
                    CreatedTime=[datetime]::new(2025,1,2,12,1,0,[DateTimeKind]::Utc)
                    EventTypeId='DrsVmMigratedEvent'; Key=2
                    SourceHost=@{Name='source'}; Host=@{Name='destination'}
                }
            } elseif ($Entity.Name -eq 'source') {
                [pscustomobject]@{
                    CreatedTime=[datetime]::new(2025,1,2,12,0,0,[DateTimeKind]::Utc)
                    EventTypeId='HostStorageFailureEvent'; Key=3
                }
            }
        }
        Mock Read-TriageStatSet {}
        Read-TriageVmware $ctx $script:FixtureCredential
        $ctx.Records.Signal | Should -Contain 'VM storage'
        $ctx.Records.Signal | Should -Contain 'VM migration'
        Should -Invoke Get-VMHost -Times 2 -Exactly -ParameterFilter { $Server.Name -eq 'FixtureConnection' -and $Name -in 'source','destination' }
        Should -Invoke Get-VIEvent -Times 2 -Exactly -ParameterFilter { $Entity.Name -in 'source','destination' }
        Should -Invoke Get-VIEvent -Times 0 -ParameterFilter { $Entity.Name -eq 'ClusterNode' }
        Should -Invoke Read-TriageStatSet -Times 2 -Exactly -ParameterFilter { $Kind -eq 'ESXi' -and $Entity.Name -in 'source','destination' }
        Should -Invoke Disconnect-VIServer -Times 1 -Exactly
    }
    It 'does not load a provider without opt-in, credentials and a bounded window' {
        Read-TriageVmware $script:Context $null
        $script:Context.Config.VmwareEnabled = $false
        Read-TriageVmware $script:Context $script:FixtureCredential
        $script:Context.Config.VmwareEnabled = $true
        $script:Context.Window.Start = $script:Context.Window.End.AddHours(-25)
        Read-TriageVmware $script:Context $script:FixtureCredential
        Should -Invoke Import-Module -Times 0 -ParameterFilter { $Name -eq 'VMware.VimAutomation.Core' }
        Should -Invoke Connect-VIServer -Times 0
    }
    It 'reports missing modules without connecting' {
        Mock Get-TriagePowerCliState { [pscustomobject]@{ Ready=$false; Detail='Module missing' } }
        Read-TriageVmware $script:Context $script:FixtureCredential
        ($script:Context.Checks | Where-Object Id -eq PowerCLI).Status | Should -Be Skipped
        Should -Invoke Connect-VIServer -Times 0
    }
    It 'stops when the selected PowerCLI configuration could ignore certificate errors' {
        Mock Get-PowerCLIConfiguration { [pscustomobject]@{ InvalidCertificateAction='Ignore' } }
        Read-TriageVmware $script:Context $script:FixtureCredential
        ($script:Context.Checks | Where-Object Id -eq PowerCLI).Status | Should -Be Skipped
        Should -Invoke Connect-VIServer -Times 0
    }
    It 'does not pick an ambiguous VM or leak provider error text' {
        Mock Get-VM {
            if ($Name -eq 'site') { return @([pscustomobject]@{Name='site'},[pscustomobject]@{Name='site'}) }
            throw 'private sample'
        }
        Read-TriageVmware $script:Context $script:FixtureCredential
        Should -Invoke Get-VIEvent -Times 0
        Should -Invoke Disconnect-VIServer -Times 1 -Exactly
        $script:Context.Checks.Detail -join ' ' | Should -Not -Match 'private sample'
        $script:Context.Run.Topology.VmFacts.Count | Should -Be 0
    }
    It 'distinguishes host storage health and unrelated guest migrations' {
        Get-TriageVmSignal 'HostStorageConnectivityLostEvent' 'Warning' -HostOnly | Should -Be 'VM storage'
        Get-TriageVmSignal 'VmMigratedEvent' 'Warning' -HostOnly | Should -BeNullOrEmpty
        Get-TriageVmSignal 'VmGuestRebootEvent' 'Info' | Should -Be 'VM power'
    }
}
