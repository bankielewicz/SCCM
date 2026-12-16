# The optional collector has an explicit target list. Never infer a VM from a SQL
# listener or send a distribution point to vCenter.
function Get-TriagePowerCliState {
    $core = Get-Module -ListAvailable -Name VMware.VimAutomation.Core -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    $bundle = Get-Module -ListAvailable -Name VCF.PowerCLI,VMware.PowerCLI -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    $supported = $PSVersionTable.PSVersion -ge [version]'7.4'
    $label = 'VMware.VimAutomation.Core not found.'
    if ($core) { $label = "VMware.VimAutomation.Core $($core.Version)." }
    if ($bundle) { $label += " $($bundle.Name) $($bundle.Version)." }
    if (!$supported) { $label += ' Use PowerShell 7.4+ for live collection.' }
    [pscustomobject]@{ Ready = [bool]($core -and $supported); Detail = $label; Version = [string]$core.Version }
}

function Get-TriageVmTargets {
    param($Config)
    $scopes = Get-TriageScopes $Config.Focus
    if (!$scopes.Virtualization) { return }
    $names = [ordered]@{ Site = $Config.SiteVm }
    if (!$names.Site) { $names.Site = Get-TriageHostKey $Config.SiteServer }
    if ($scopes.Ha -and ($Config.PeerSite -or $Config.PeerVm)) {
        $names['Peer'] = if ($Config.PeerVm) { $Config.PeerVm } else { Get-TriageHostKey $Config.PeerSite }
    }
    if ($Config.SqlVm) { $names['SQL'] = $Config.SqlVm }
    foreach ($entry in $names.GetEnumerator()) {
        $name = [string]$entry.Value
        if (!$name -or (Test-TriageSameHost $name $Config.DpServer)) { continue }
        if (($entry.Key -eq 'Site' -and (Test-TriageSameHost $Config.SiteServer $Config.DpServer)) -or
            ($entry.Key -eq 'Peer' -and (Test-TriageSameHost $Config.PeerSite $Config.DpServer))) { continue }
        [pscustomobject]@{ Role = $entry.Key; Name = $name }
    }
}

function Get-TriageVmSignal {
    param([string]$Text,[string]$Severity,[switch]$HostOnly)
    if ($HostOnly -and $Text -notmatch '^(?:Host|DasHost|Datastore|Cluster|Vim\.Host|esx\.|com\.vmware\.vob\.)') { return '' }
    switch -Regex ($Text) {
        'storage|datastore|path.?down|lost access to volume|disk latency|all paths down|permanent device loss' { return 'VM storage' }
        'network|nic.?fail|link.?down|uplink|connectivity lost' { return 'VM network' }
        'migrat|vMotion|relocat' { return 'VM migration' }
        'snapshot|consolidat|quiesc|stunn?ed' { return 'VM snapshot' }
        'restart|reset|reboot|powered.?off|powered.?on|suspend|shutdown|dasvm|failover' { return 'VM power' }
        'heartbeat|tools.*(?:stop|not running|fail|lost)' { return 'VM heartbeat' }
        'disconnect|not.?responding|isolation|crash|failed|failure|unavailable' { return 'VM availability' }
    }
    if ($Severity -match 'error|warning|critical') { return 'VM alert' }
    return ''
}

function Read-TriageVmCsv {
    param($Context,$Sample)
    $targets = @(Get-TriageVmTargets $Context.Config)
    $bucket = New-TriageBucket 'VmEvents.csv' $Context.Config.MatchLimit
    $bucket.Partial = $Sample.Partial
    $found = 0
    foreach ($row in $Sample.Rows) {
        if ($bucket.Read -ge $Context.Config.EventLimit) { break }
        $bucket.Read++
        $objectName = Get-TriageColumn $row @('VM','VMName','Object','Entity','Target')
        $match = @($targets | Where-Object Name -eq $objectName)
        if ($match.Count -ne 1) { continue }
        $found++
        $stamp = Get-TriageColumn $row @('CreatedTime','Time','Timestamp','TimeUtc')
        $time = ConvertTo-TriageExportTime $stamp $null -AssumeUtc:([bool]$row.TimeUtc -and $stamp -eq $row.TimeUtc)
        if (!$time) { $bucket.Undated++; continue }
        $kind = Get-TriageColumn $row @('EventType','Type','EventTypeId')
        $msg = Get-TriageColumn $row @('Message','FullFormattedMessage','Description')
        $level = Get-TriageColumn $row @('Severity','Level')
        $signal = Get-TriageVmSignal "$kind $msg" $level
        if ($signal) { Add-TriageRecord $Context $bucket $time $signal "$($match[0].Role) VM / $signal" "CSV row $($bucket.Read)" }
    }
    Complete-TriageBucket $Context $bucket 'Exact selected VM names only. Use ISO 8601 timestamps with offsets. Event descriptions are omitted.'
    if (!$found) { Add-TriageCheck $Context VmCsv 'VM event export' Unknown 'No exact selected VM name in the sampled rows.' 'Check inventory names in Settings and the input header. Exclude distribution points.' Coverage }
}

function Read-TriageVmEvents {
    param($Context,$Server,$Entity,[string]$Role,[switch]$HostOnly)
    $limit = $Context.Config.EventLimit
    $bucket = New-TriageBucket "VMware/$Role" $Context.Config.MatchLimit
    try {
        # PowerCLI ignores MaxSamples with both Start and Finish. Bound the
        # time interval before connecting and stop the pipeline at limit + 1.
        $items = @(Get-VIEvent -Server $Server -Entity $Entity -Start $Context.Window.Start -Finish $Context.Window.End -ErrorAction Stop | Select-Object -First ($limit + 1))
        foreach ($event in $items) {
            if ($bucket.Read -ge $limit) { $bucket.Partial = $true; break }
            $bucket.Read++
            $kind = $event.GetType().Name
            if ($event.EventTypeId) { $kind = $event.EventTypeId }
            if ($HostOnly -and $event.Vm) { continue }
            if (!$event.CreatedTime) { $bucket.Undated++; continue }
            $when = ([datetime]$event.CreatedTime).ToUniversalTime()
            $signal = Get-TriageVmSignal "$kind $($event.FullFormattedMessage)" $event.Severity -HostOnly:$HostOnly
            if (!$signal) { continue }
            $key = if ([string]$event.Key -match '^\d+$') { "Event $($event.Key)" } else { 'vCenter' }
            Add-TriageRecord $Context $bucket $when $signal "$Role / $signal" $key
        }
        Complete-TriageBucket $Context $bucket 'Time overlap is a lead only. Verify the task, affected guest and original event in vCenter.'
    } catch {
        Add-TriageCheck $Context "VmEvents.$Role" "$Role event history" Unknown 'PowerCLI could not read this event interval.' 'Review vCenter event access, clock, retention and the selected window. Use VmEvents.csv if needed.' Coverage
    }
}

function Get-TriageVmInventory {
    param($Context,$Server,$Target,$SeenHosts)
    $role = $Target.Role
    $rows = @(Get-VM -Name $Target.Name -Server $Server -ErrorAction Stop | Where-Object { $_.Name -eq $Target.Name })
    if ($rows.Count -ne 1) {
        Add-TriageCheck $Context "Vm.$role" "$role VM" Unknown "Found $($rows.Count) exact matches. No VM selected." 'Verify the vCenter inventory name and permissions. Duplicate inventory names are ambiguous.' Coverage
        return
    }
    $vm = $rows[0]
    $hostNode = $vm.VMHost
    $power = [string]$vm.PowerState
    $guest = $vm.ExtensionData.Guest
    $heartbeat = [string]$vm.ExtensionData.GuestHeartbeatStatus
    $toolsState = [string]$guest.ToolsRunningStatus
    $consolidate = $vm.ExtensionData.Runtime.ConsolidationNeeded
    $state = 'Info'
    if ($power -ne 'PoweredOn' -or $consolidate -or $heartbeat -in 'red','yellow' -or $toolsState -eq 'guestToolsNotRunning') { $state = 'Warning' }
    $Context.Run.Topology.VmFacts += @([pscustomobject]@{
        Role = $role; Name = $Target.Name; Host = $hostNode.Name; Power = $power
        Heartbeat = $heartbeat; Tools = $toolsState; Consolidation = $consolidate
    })
    Add-TriageCheck $Context "Vm.$role" "$role VM now" $state "$($Target.Name) / $($hostNode.Name) / $power / Tools $toolsState / heartbeat $heartbeat / consolidation needed $consolidate" 'Current placement and health can differ from the incident. Review historical events and confirm the guest name. No VM operations are performed.' VMware
    Read-TriageVmEvents $Context $Server $vm $role
    if ($Context.Config.HostEvents -and $hostNode -and $hostNode.Name -and !$SeenHosts[$hostNode.Name]) {
        $SeenHosts[$hostNode.Name] = $true
        Read-TriageVmEvents $Context $Server $hostNode "$role ESXi" -HostOnly
    }
}

function Read-TriageVmware {
    param($Context,[pscredential]$Credential)
    $cfg = $Context.Config
    if (!$cfg.VmwareEnabled -or !$Context.SqlScope -or $Context.Mode -ne 'Live') { return }
    $state = Get-TriagePowerCliState
    $targets = @(Get-TriageVmTargets $cfg)
    $next = 'Review Settings > VMware. Use PowerShell 7.4+ and an approved PowerCLI installation or import VmEvents.csv without PowerCLI.'
    if (!$state.Ready -or !$cfg.VCenter -or !$targets.Count -or !$Credential -or ($Context.Window.End - $Context.Window.Start).TotalHours -gt 24) {
        Add-TriageCheck $Context PowerCLI 'Optional vCenter review' Skipped "$($state.Detail) A named vCenter, selected VM, window up to 24 hours and interactive sign-in are required." $next Coverage
        return
    }
    $server = $null
    try {
        Import-Module VMware.VimAutomation.Core -ErrorAction Stop -WarningAction SilentlyContinue
        $settings = @(Get-PowerCLIConfiguration -ErrorAction Stop)
        $unsafe = @($settings | Where-Object {
            !$_.PSObject.Properties['InvalidCertificateAction'] -or [string]$_.InvalidCertificateAction -notin '','Unset','Fail'
        })
        if (!$settings.Count -or $unsafe.Count) {
            Add-TriageCheck $Context PowerCLI 'PowerCLI trust settings' Skipped 'Could not confirm certificate errors fail closed at each PowerCLI scope.' 'Have the VMware team verify vCenter trust and the PowerCLI certificate policy. No settings were changed.' Coverage
            return
        }
        $server = Connect-VIServer -Server $cfg.VCenter -Port $cfg.VCenterPort -Protocol https -Credential $Credential -NotDefault -ErrorAction Stop -WarningAction SilentlyContinue
        if (!$server -or @($server).Count -ne 1) { throw 'Expected one vCenter connection.' }
        $seen = @{}
        foreach ($target in $targets) {
            if (@($targets | Where-Object Name -eq $target.Name).Count -gt 1) {
                Add-TriageCheck $Context ("Vm." + $target.Role) "$($target.Role) VM" Unknown 'Multiple selected roles share an inventory name.' 'Confirm whether the roles are colocated. Use distinct exact names or omit a duplicate entry before comparison.' Coverage
                continue
            }
            Set-TriageProgress $Context 50 "Reading $($target.Role) VM health and events"
            try { Get-TriageVmInventory $Context $server $target $seen }
            catch { Add-TriageCheck $Context ("Vm." + $target.Role) "$($target.Role) VM" Unknown 'Unable to read this specific VM.' 'Confirm exact inventory name and read access in vCenter.' Coverage }
        }
        $siteVm = $Context.Run.Topology.VmFacts | Where-Object Role -eq 'Site'
        $peerVm = $Context.Run.Topology.VmFacts | Where-Object Role -eq 'Peer'
        if ($siteVm.Host -and $peerVm -and $siteVm.Host -eq $peerVm.Host) {
            Add-TriageCheck $Context VmPlacement 'Shared ESXi host' Warning 'The two site VMs are currently on the same host.' 'Verify distinct VM mappings and review HA placement and failure domains. Shared placement alone cannot explain a SQL error.' VMware
        }
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        # Do not write provider exceptions containing credentials, URLs or session identifiers.
        Add-TriageCheck $Context PowerCLI 'Optional vCenter review' Unknown 'Unable to load PowerCLI or establish the selected vCenter connection.' "$next Check certificate trust, port, connectivity and authorized sign-in." Coverage
    } finally {
        if ($server) {
            try { $null = Disconnect-VIServer -Server $server -Confirm:$false -ErrorAction Stop }
            catch { Add-TriageCheck $Context VmDisconnect 'vCenter disconnect' Warning 'Could not confirm disconnection.' 'Close the dedicated PowerShell window when finished and review the session in vCenter.' VMware }
        }
        $Credential = $null
    }
}
