# Only the selected roles are contacted. Optional targets start empty.
function Get-TriageScopes {
    param([string]$Focus)
    $all = $Focus -eq 'All areas'
    $sql = $all -or $Focus -in 'Site and SQL','Site server HA','Setup and servicing','Site roles and replication'
    [pscustomobject]@{
        Site = $sql
        Sql = $sql
        Ha = $all -or $Focus -eq 'Site server HA'
        Client = $all -or $Focus -in 'Client health and policy','Applications and content','Software updates','OS deployment'
        Distribution = $all -or $Focus -eq 'Distribution point'
        Virtualization = $sql
    }
}

function Get-TriageSiteBuild {
    foreach ($field in 'Full Version','Version') {
        $value = Get-TriageRegistryValue 'SOFTWARE\Microsoft\SMS\Setup' $field
        if ($value -match '^\d+\.\d+\.\d+(?:\.\d+)?$') { return $value }
    }
    return ''
}

function Get-TriageRelease {
    param([string]$Build)
    # Map known builds only. Never infer the installer version from a client agent.
    if ($Build -match '^5\.0+\.(\d+)(?:\.\d+)?$') {
        $names = @{ '9122'='2309'; '9128'='2403'; '9132'='2409'; '9135'='2503'
            '9141'='2509'; '9146'='2603'; '9152'='2609' }
        if ($names.ContainsKey($Matches[1])) { return $names[$Matches[1]] }
    }
    return ''
}

function Get-TriageChoices {
    param([string]$Field)
    switch ($Field) {
        InstallState { 'Unknown','Prerequisite check failed','Preparation in progress','Installation in progress','Installation completed / Post Installation not started','Post Installation in progress','Post Installation failed','Post Installation completed' }
        NodeState { 'Not checked','Installing','Both OK','Warning or error' }
        VmMetricMode { 'Events only','Incident history','Recent samples','History and recent' }
        SiteRole { 'Unconfirmed','Passive candidate','Passive site server','Active site server' }
        TraceScope { 'Unspecified','Login filter returned no rows','Login-filtered capture','No login filter' }
        RightsReview { 'Unverified','Verified by DBA','Discrepancy reported' }
    }
}

function Assert-TriageTopology {
    param($Config)
    foreach ($field in 'SiteRole','TraceScope','RightsReview','InstallState','NodeState','VmMetricMode') {
        if ($Config.$field -cnotin @(Get-TriageChoices $field)) { throw "Select a listed value for $field." }
    }
    if ($Config.TraceMarker -and $Config.TraceMarker -notmatch '^SCCM SQL Triage [0-9a-f]{8}$') {
        throw 'Use the full SQL capture marker from a live run, or leave it blank.'
    }
    if ($Config.ConfigMgrRelease -and $Config.ConfigMgrRelease -notmatch '^[0-9]{2}(?:0[1-9]|1[012])$') {
        throw 'Enter a four-digit ConfigMgr release such as 2603, or leave it blank to mark it unknown.'
    }
    if ($Config.ContentShare -and $Config.ContentShare -notmatch '^\\\\[A-Za-z0-9_][A-Za-z0-9_.-]*\\[^\\]+') {
        throw 'The HA content library must use a full remote UNC share path. Leave it blank if unknown.'
    }
    if ($Config.ContentId -and $Config.ContentId -notmatch '^[a-z0-9][a-z0-9_.-]{2,79}$') {
        throw 'Use a package or content ID with 3 to 80 letters, digits, underscores, periods or hyphens.'
    }
    foreach ($field in 'SiteVm','PeerVm','SqlVm') {
        $value = [string]$Config.$field
        if ($value -and ($value.Length -gt 128 -or $value -match '[*?\[\]`/\\\x00-\x1f]' -or !$value.Trim())) {
            throw "$field needs one exact inventory name. Wildcards and inventory paths are not supported."
        }
    }
}

function Get-TriageHostKey {
    param([string]$Computer)
    if (!$Computer) { return '' }
    if ($Computer -in 'localhost','127.0.0.1') { return [Environment]::MachineName }
    if ($Computer -match '^\d+(?:\.\d+){3}$') { return $Computer }
    $Computer.TrimEnd('.').Split('.')[0]
}

function Test-TriageSameHost {
    param([string]$First,[string]$Second)
    if (!$First -or !$Second) { return $false }
    if ($First -eq $Second) { return $true }
    if ($First.Contains('.') -and $Second.Contains('.') -and $First -ne '127.0.0.1' -and $Second -ne '127.0.0.1') { return $false }
    return (Get-TriageHostKey $First) -eq (Get-TriageHostKey $Second)
}

function Get-TriageProbeTag {
    param([string]$Id)
    if ($Id -cmatch '-([0-9a-f]{8})$') { return "SCCM SQL Triage $($Matches[1])" }
    return 'SCCM SQL Triage'
}

function New-TriageTopology {
    param($Config)
    [pscustomobject][ordered]@{
        SiteRole = $Config.SiteRole; PeerSite = $Config.PeerSite; Release = $Config.ConfigMgrRelease
        RightsReview = $Config.RightsReview; TraceScope = $Config.TraceScope; DpServer = $Config.DpServer
        LocalSite = Test-TriageLocalHost $Config.SiteServer
        InstallState = $Config.InstallState; NodeState = $Config.NodeState
        ClockTolerance = $Config.ClockTolerance; Clocks = @()
        Build = ''; Domain = ''; DomainJoined = $null; Platform = ''; Driver = ''
        SqlAddresses = @(); SqlPort = ''; SqlAddress = ''; ClientAddress = ''; Authentication = ''
        ListenerAlias = ''; Trace = $null; VmwareRequested = $Config.VmwareEnabled; VmFacts = @(); Performance = @(); Migrations = @()
    }
}
