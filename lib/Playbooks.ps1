# A profile chooses the collectors and supplies a checklist even on a machine without SCCM.
function Get-TriagePlaybooks {
    @(
        [pscustomobject]@{
            Name = 'Site and SQL'
            Site = 'sitecomp smsexec smsdbmon SMSProv sitectrl'
            Client = ''
            Question = 'Can Site Component Manager read the site database?'
            Start = 'Find the last successful site read and first SMS ACCESS retry in sitecomp.log. Match the site clock to SQL ERRORLOG, including rotated files. Record the database, login, client address, reason and state.'
            Isolate = 'From the site server, compare the configured listener and static port with the actual SQL instance. Separate TCP, validated TLS, Windows login, database access and a site view read. Compare the operator and service results.'
            Verify = 'Verify a successful site read after the failure and watch several retry intervals. Check Component Status for new errors. A user connection alone cannot close this incident.'
        }
        [pscustomobject]@{
            Name = 'Site server HA'
            Site = 'sitecomp smsexec smsdbmon SMSProv hman FailOverMgr schedule sender CMUpdate'
            Client = ''
            Question = 'Can the proposed passive site server reach the same site database?'
            Start = 'Refresh Monitoring > Site Server Status and check Sites > Nodes. Track FailoverMgr on the active server, ConfigMgrSetup on the passive server, then SiteComp and FailoverMgr on the passive server. A completed SQL prerequisite describes the Setup user.'
            Isolate = 'Collect on each node. Compare site code, release, SQL target, resolved addresses, certificate path, driver, original login and the shared remote content library. Separate passive site setup from SQL availability group failover.'
            Verify = 'Confirm both nodes show OK in Site Server Status. Verify the passive server reads the expected site database, the active node still processes work, and content distribution succeeds. Do not promote a server as a diagnostic test.'
        }
        [pscustomobject]@{
            Name = 'Distribution point'
            Site = 'distmgr PkgXferMgr'
            Client = ''
            Question = 'Where did content delivery to this distribution point stop?'
            Start = 'Choose the DP and log folder in Settings. Follow one package and version through Distribution Status, distmgr and PkgXferMgr on the site, then smsdpprov, SMSdpmon or PullDP at the DP.'
            Isolate = 'Check the role installation account, IIS, disk space, transfer errors, content validation and DP group membership. Compare a healthy DP for the same package. A client location issue can occur even after distribution succeeds.'
            Verify = 'Confirm a successful distribution for the same content version, a healthy DP status, then a fresh client location and download from the intended DP. Keep the original failed job details.'
        }
        [pscustomobject]@{
            Name = 'Setup and servicing'
            Site = 'CMUpdate hman sitecomp smsexec'
            Client = ''
            Question = 'Did setup fail, or did a later component fail?'
            Start = 'Read ConfigMgrSetup.log, ConfigMgrPrereq.log and ConfigMgrSetupWizard.log from the system drive. Find the operation, first prerequisite failure, exit status, rollback and final completion markers. Check Updates and Servicing Status for an in-console update.'
            Isolate = 'Separate Start Menu cleanup, console detection and skipped icons from database setup errors. Match any SQL name, port, driver or certificate change to the first failed read. Look for successful reads in between.'
            Verify = 'Confirm the expected build in the console and site status, review CMUpdate.log and hman.log, then check component initialization and site database access. Never rerun setup solely for a shortcut warning.'
        }
        [pscustomobject]@{
            Name = 'Site roles and replication'
            Site = 'sitecomp smsexec compmon mpcontrol rcmctrl replmgr sender despooler hman sitestat'
            Client = ''
            Question = 'Is the failure local to a role or spreading between sites?'
            Start = 'Compare Monitoring > System Status > Site Status and Component Status. Identify the first failing role, site code and time. Compare mpcontrol.log availability checks with sitecomp.log and smsexec.log.'
            Isolate = 'For a hierarchy, check Monitoring > Database Replication and rcmctrl.log for the affected link. For file replication, compare sender.log and despooler.log across the same transfer. Distinguish replication from SQL client connectivity.'
            Verify = 'Confirm fresh successful role checks, advancing replication and a falling backlog on the same link. Record the healthy peer and the time of recovery.'
        }
        [pscustomobject]@{
            Name = 'Client health and policy'
            Site = 'mpcontrol'
            Client = 'CcmExec ClientIDManagerStartup LocationServices CcmMessaging PolicyAgent PolicyEvaluator CcmEval'
            Question = 'Is this client registered, assigned and receiving policy?'
            Start = 'On the affected endpoint confirm SMS Agent Host, the client WMI namespace, assigned site and client version. Review ccmsetup.log, CcmEval.log and ClientIDManagerStartup.log before considering a reinstall.'
            Isolate = 'Compare the management point and boundary group with a healthy peer. Match LocationServices.log to CcmMessaging.log for certificate or HTTP errors, then follow the same assignment through PolicyAgent and PolicyEvaluator.'
            Verify = 'Confirm that registration succeeded, the intended management point answered and a newer policy revision was evaluated. Confirm the client reports current activity in the console.'
        }
        [pscustomobject]@{
            Name = 'Applications and content'
            Site = 'distmgr PkgXferMgr'
            Client = 'AppDiscovery AppIntentEval AppEnforce execmgr CAS LocationServices ContentTransferManager DataTransferService'
            Question = 'Did deployment stop at detection, download or execution?'
            Start = 'Identify the deployment type, revision, content ID and user or device context. Follow AppIntentEval and AppDiscovery, then check CAS and LocationServices for the selected distribution point.'
            Isolate = 'Trace the same job through ContentTransferManager and DataTransferService. Check distribution status, distmgr and PkgXferMgr. If content arrived, compare AppEnforce or execmgr exit code with the configured success and reboot codes and installer log.'
            Verify = 'Verify content on the intended distribution point and a successful detection evaluation in the correct context. Compare a healthy client with the same deployment revision.'
        }
        [pscustomobject]@{
            Name = 'Software updates'
            Site = 'WCM WSUSCtrl wsyncmgr ruleengine'
            Client = 'LocationServices ScanAgent WUAHandler UpdatesDeployment UpdatesHandler RebootCoordinator'
            Question = 'Is the update missing at sync, scan, applicability or install?'
            Start = 'Identify the update and deployment deadline. Check WCM, WSUSCtrl and wsyncmgr on the site, then match the assigned software update point in LocationServices to ScanAgent and WUAHandler on the client.'
            Isolate = 'Compare the last successful sync and scan. Follow applicable updates through UpdatesDeployment and UpdatesHandler. Correlate WindowsUpdateClient events, available space, maintenance windows and pending restart indicators.'
            Verify = 'Confirm a fresh scan, correct applicability and installed or compliant state after any approved restart. Check that status reaches the site.'
        }
        [pscustomobject]@{
            Name = 'OS deployment'
            Site = 'SMSPXE distmgr'
            Client = 'smsts CAS LocationServices DataTransferService'
            Question = 'Which task sequence step first failed?'
            Start = 'Preserve smsts.log from the active phase, including WinPE or the staged task sequence folder. Set the task sequence folder in Settings to the directory containing that file. Record step, package, phase and exit code.'
            Isolate = 'Start at the first failed action before the final wrapper error. For boot failures compare SMSPXE with device eligibility. For download failures check network initialization, drivers and distribution point content. For install failures check the step log.'
            Verify = 'Confirm the same step completes on an approved test device, subsequent steps advance and the device checks in. Do not reimage an endpoint just to gather evidence.'
        }
    )
}

function Get-TriageProfiles {
    param([string]$Focus)
    $books = Get-TriagePlaybooks
    if ($Focus -eq 'All areas') { return $books }
    $books | Where-Object { $_.Name -eq $Focus -or ($Focus -eq 'Site and SQL' -and $_.Name -eq 'Setup and servicing') }
}

function Get-TriageSignal {
    param([string]$Message, [string]$Source, [bool]$Flagged = $false)
    if ($Source -match 'FailOverMgr|sms_failover_manager') {
        if ($Message -match 'fail(?:ed|ure)|\berror\b(?!\s*(?:code\s*)?[:=]?\s*(?:0x0+|0)\b)|denied|not available|timeout') { return 'HA transition' }
        if ($Message -match 'passive|promot|demot|active mode|post[ -]?install') { return 'HA activity' }
    }
    if ($Source -match 'smsdpmon|smsdpprov|smsdpusage|PullDP|DistMgr|PkgXferMgr|^DP/') {
        if ($Message -match '0x80070070|not enough (?:free )?space|disk is full|insufficient disk') { return 'Disk space' }
        if ($Message -match 'hash mismatch|0x80091007|content validation.+fail|corrupt(?:ed)? content') { return 'DP validation' }
        if ($Message -match '0x80070005|access (?:is )?denied|unauthorized|HTTP.+\b(?:401|403)\b') { return 'Access denied' }
        if ($Message -match 'successfully (?:processed|distributed|transferred|installed|validated)|(?:transfer|distribution|validation).+succeeded') { return 'DP success clue' }
        if ($Message -match 'failed|failure|error[: ]+[1-9]|0x[89a-f][0-9a-f]{7}|unavailable|timeout|not responding') { return 'DP transfer' }
    }
    # Source matters. Win32 error 2 while removing a shortcut is not a SQL connection error.
    if ($Source -match 'ConfigMgrSetup|ConfigMgrPrereq|CMUpdate') {
        switch -Regex ($Message) {
            'delete program group.+error 2\b|failed to connect to registry.+console is installed|exe path for icon|non-applicable adminconsole patch' { return 'Setup housekeeping' }
            'CreateDirectory.+returned:\s*0\b' { return 'Setup progress' }
            'Completed Configuration Manager (?:Site )?Server Setup|(?:setup|installation) (?:has )?completed successfully' { return 'Setup marker' }
            'rollback|rolling back|setup (?:has )?failed|prerequisite.+fail|fatal error' { return 'Setup failure' }
        }
    }
    switch -Regex ($Message) {
        'ODBC.+(?:not installed|could not be found|not found|unsupported|missing)|SQL Server Native Client.+(?:required|fail|missing)|data source name not found|\bIM002\b|\bIM003\b' { return 'SQL driver' }
        'failed to connect to (?:the )?SQL Server.*SMS ACCESS' { return 'SMS ACCESS' }
        'GetCurrentSiteInfo.*failed to get SQL connection' { return 'Site connection' }
        'GetSCF.*failed to read site information' { return 'Site read retry' }
        'unknown SQL error' { return 'Unknown SQL' }
        '(successfully (?:connected to (?:the )?SQL|read site information)|GetCurrentSiteInfo.*(?:succeeded|successful))' { return 'SQL success clue' }
        '\b(?:18456|18452|18470)\b|login failed for user|untrusted domain' { return 'Login rejected' }
        'cannot generate SSPI|SSPI handshake failed|kerberos.+(?:error|fail)' { return 'Windows authentication' }
        '\b(?:4060|4064|924|926|927|942|945|976|978)\b.*(?:severity|database)|cannot open database|failed to open the explicitly specified database|database.+(?:offline|suspect|recovery_pending|not accessible|restoring)' { return 'Database access' }
        'SSL Provider|certificate chain|certificate.+(?:expired|not trusted|mismatch|invalid)|(?:TLS|Schannel).*(?:failed|alert|error|fatal)|pre-login handshake' { return 'TLS or handshake' }
        'target principal name is incorrect' { return 'Name mismatch' }
        'name resolution.+(?:failed|timed out)|no such host|host is unknown|0x80072ee7' { return 'Name resolution' }
        'failover|availability group.+(?:role|state|unavailable)|SQL Server is (?:starting|terminating|now ready)|starting up database' { return 'SQL transition' }
        'TCP Provider|connection (?:refused|reset)|network-related|error locating server|10060|10061|timed out|timeout expired|0x80072ee2' { return 'Transport or timeout' }
        'failed to (?:get (?:a )?SQL connection|connect to (?:the )?SQL|read site information)|SQLSTATE|ODBC.+error' { return 'SQL client' }
        '0x80070005|access (?:is )?denied|unauthorized|HTTP.+\b(?:401|403)\b' { return 'Access denied' }
        '0x80070070|insufficient disk|not enough (?:free )?space|disk is full' { return 'Disk space' }
        '0x87d00324|detection.+fail' { return 'Detection' }
        '0x87d00607|0x80091007|hash mismatch|no (?:matching |valid )?(?:distribution point|content location)|failed to (?:download|locate content)' { return 'Content delivery' }
        '0x800410(?:0e|10)|invalid (?:namespace|class)' { return 'Client WMI' }
        '0x8024[0-9a-f]{4}|update scan.+fail' { return 'Update scan' }
        'failed to run the action|failed to execute (?:the )?(?:action|step)|task sequence.+failed' { return 'Task sequence' }
        'SMS_SITE_COMPONENT_MANAGER|SMS_EXECUTIVE|SMS Agent Host|MSSQLSERVER|SQL Server \(' {
            if ($Source -match '/System') { return 'Service event' }
        }
    }
    if ($Flagged -or $Message -match '\b(?:failed|failure|fatal|error|denied|unavailable|rollback)\b|0x[89a-f][0-9a-f]{7}\b|exit code [1-9]') {
        if (!$Flagged -and $Message -match '(?:error code|error|exit code|returned)[: =]+(?:0x0+|0|3010|1641)\b' -and $Message -notmatch 'failed|fatal') { return '' }
        if ($Source -match 'smsts|SMSPXE') { return 'Task sequence' }
        if ($Source -match 'AppEnforce|AppDiscovery|execmgr|AppIntentEval') { return 'Application' }
        if ($Source -match 'LocationServices|Policy|Ccm|ClientID|mpcontrol') { return 'Client or MP' }
        if ($Source -match 'WSUS|WCM|ScanAgent|Update|WUAHandler|wsyncmgr|ruleengine') { return 'Update or servicing' }
        if ($Source -match 'rcmctrl|replmgr|sender|despooler') { return 'Replication' }
        if ($Source -match 'ConfigMgr') { return 'Setup diagnostic' }
        return 'Review'
    }
    return ''
}
