# SCCM SQL Triage operator guide

[Quick start](../README.md) · [Site HA](#passive-site-server) · [Extended Events](#extended-events) · [VMware](#vmware) · [AI package](#ai-support) · [Compare identities](#compare-identities) · [Files and privacy](#files-and-privacy) · [Read a result](#read-a-result)

## Start an investigation

Put the approved `Start-SccmSqlTriage.ps1` in a writable, access-controlled Windows folder. It contains the GUI and report templates. The separate service helper is also a single script. Extract the whole project for the optional background mode. Run the following from a PowerShell prompt there.

```powershell
.\Start-SccmSqlTriage.ps1
```

Use Windows PowerShell 5.1 or PowerShell 7 with a desktop session. The launcher switches to an STA session if necessary. Follow your organization's script execution and signing policy. The GUI uses Windows Presentation Foundation, built-in Windows cmdlets and .NET SqlClient. Blender, the ConfigMgr console, SQLPS, SSMS and a separate SQL module are unnecessary.

- **SQL retry example** opens a synthetic offline case for practice. A private installation can show a local screenshot case in that position.
- **Run live checks** uses the selected area, current Windows identity and saved settings. Use the affected site server for site diagnostics or the affected endpoint for client checks.
- **Review files** reads configured log folders, CSV exports and exported EVTX files. To work entirely offline, use local folders. A UNC path still requires file access over the network.
- **Open saved run** loads an `evidence.json` without rerunning collectors. Choose **Report → Generate HTML report**, then **Open report**. The report includes the five whys and a worksheet. Print to PDF to retain notes you enter.
- **Cancel run** requests a stop and leaves the previous result available. Windows or SQL calls already in progress may need to return first. An interrupted run can leave a partial log. If optional background startup takes longer than eight seconds, check the console for prompts.

Live checks never restart services, install software, change SQL permissions, modify the site database or alter certificate validation. Connections and read attempts can appear in normal server audit logs.

## PowerShell authorization or EndInvoke errors

If the window opens and a check later reports `AuthorizationManager check failed`, start with **Investigation → PowerShell diagnostics**. `EndInvoke` is where the window receives a background error. Its name alone does not tell you which step failed. Check the stage, policy and inner error in this tab and `logs\ui-*.log`. With logging off, read the window. A failure during library authorization occurs before the requested checks.

1. Verify the entire extracted package with your Windows team. Check [PowerShell execution policies and zone handling](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies), application control, publisher trust, the deployment source and the desktop session. Download markers are a clue. Their presence alone does not diagnose the error.
2. If the installation is approved and the GUI already opens, select **Settings → PowerShell → Run in this window** and save. Use **SQL retry example** and generate HTML. This uses the functions the launcher already loaded. This mode is the default for a new folder. The single-file launcher uses it exclusively when the optional library folder is absent. A saved setting from an earlier build may still select background mode in a full checkout. Cancel works between checks. In-flight calls may have to return first.
3. If the launcher or libraries are blocked, have the administrator provide a policy-compliant deployment, signed where required. The tool makes no trust or policy changes. Recheck the offline example before contacting a site.

## Site Component Manager cannot read site information

If `sitecomp.log` shows `SMS ACCESS`, `GetCurrentSiteInfo` or `GetSCF` retries, first establish the **site time** of the last good operation, earliest failure and first confirmed recovery. Several messages can describe one attempt. `SMS ACCESS` is a connection label. It does not identify the Windows account or SQL error state.

1. Preserve the active and rotated site logs and the current and previous SQL ERRORLOG. Set **Settings → Time and limits** to the incident center in site time. Start with 15 minutes on each side. Verify both host time zones.
2. Confirm the site code, SQL listener, port, instance and site catalog in **Settings → Site and SQL**. Prefer the configured FQDN. Confirm the [static database engine port](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/ports) with the DBA. A named instance may use a different port. The Service Broker port serves another purpose.
3. Run **Site and SQL**. Match the attempt to SQL ERRORLOG and the Windows Application and System logs on both hosts. Collect the native number, state, reason, client address and observed login. Check for a service stop, role change or certificate event in the same period.
4. Compare the actual service account with the operator result using the steps below. A successful user query leaves service access unresolved.
5. Confirm recovery with a successful site read and updated Component Status. Find the corresponding change record, assign follow-up ownership and record how you will catch recurrence.

| Observation | Next check |
|---|---|
| DNS or TCP fails | Confirm the name, listener ownership, static port and service state from the site server. Check the allowed path with the network team. |
| TCP opens but TLS fails | Compare the certificate name with the listener, the trust chain, validity dates, client driver and Schannel events. Do not bypass validation. |
| SSPI or login rejection | Correlate the exact caller and client address. Ask the DBA for the server-side [18456 state and reason](https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/mssqlserver-18456-database-engine-error). Include clock and domain events. |
| `master` opens but the site catalog fails | Check the catalog, online state, access mode, writable replica, explicit database error and effective user mapping. |
| Database opens but the site view fails | Verify the site code, database selection and view visibility for this login. Confirm that the real component can perform its operation. |
| Only a current user succeeds | Compare the endpoint result, observed SQL login, host, client provider and test times. A different SQL driver can behave differently. |
| Setup logged old program-group deletion error 2 | [Win32 code 2](https://learn.microsoft.com/en-us/windows/win32/debug/system-error-codes--0-499-) means file not found. Check the setup exit status, prerequisite results, rollback and any later successful SQL access before linking these messages. |
| No matching server entry | Verify retention, Windows permissions, log archive selection, time zones and sample limits. A pre-login failure may leave no rejected login. |

## Passive site server

1. Refresh **Monitoring → Site Server Status** and select **Show Status**. Confirm the roles in **Administration → Sites → Nodes**. Record the installation phase and refreshed status in **Settings → Site HA**. These fields are operator observations. Verify that both nodes reach **OK**. Promotion is a separate manual operation.
2. Follow [Microsoft's passive setup flow](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/passive-site-server-flowchart). Start with `FailoverMgr.log` on the active server. Review `ConfigMgrSetup.log` on the passive server, then its `SiteComp.log` and `FailoverMgr.log`. If installation completed and post-installation has yet to start, capture both the handoff and the next failing site read. Verify which server wrote each log.
3. The SQL prerequisite shown to the Setup operator concerns that user. Check the identity performing the later read and the actual receiving instance before changing access. [Microsoft's HA requirements](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/site-server-high-availability) cover separate site server account rights, a common database and domain, a remote content library, role placement and source version. Directory visibility tests the running user only. Verify share and NTFS rights separately.
4. Select **Site server HA**. Confirm the other host and run live checks **locally on each node**. Transfer one private `evidence.json` through approved channels. Open the other live result and choose **Investigation → Compare HA nodes**. Supply matching site codes or an explicit peer for a new node. The comparison keeps the first timeline and labels peer checks separately.

The tool detects known site builds from the local SMS setup key. Enter the four-digit site release if it is missing or stale. The driver check reads the 64-bit registered **product** version. Consult [ODBC prerequisites](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/install/list-of-prerequisite-checks) for version floors and specific releases that can block setup. [Site system requirements](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/configs/site-and-site-system-prerequisites) describe the transition from Native Client through 2603 to OLE DB from 2609. A warning is a lead to validate against the actual loaded driver.

## Login capture

An empty machine-login filter leaves several possibilities open. Verify the instance behind the listener, static port, aliases, client host, source clock and existing sessions. A connection can fail during driver load, DNS, TCP, TLS or Windows authentication before a login is visible.

1. Have the DBA start a short, approved capture on the receiving instance with [successful logins](https://learn.microsoft.com/en-us/sql/relational-databases/event-classes/audit-login-event-class) and [failed logins](https://learn.microsoft.com/en-us/sql/relational-databases/event-classes/audit-login-failed-event-class). Omit SQL statement text and the login-name predicate. Include client host, app name, login, time, error and state when available.
2. Run a fresh Windows login test from the site host. Optionally enable **Settings → SQL trace → Compare ODBC Driver 18**. Both clients require encryption and certificate validation. Use **Investigation → Copy SQL capture marker**. Confirm that the DBA sees this application name, including the ODBC suffix when used. A tagged control represents the diagnostic application only.
3. Inspect native site attempts separately. Verify login, source address, database and server-side reason. A login failure needs the native error state. A successful login can still precede a failed database read.
4. Save an optional UTF-8 comma-separated export named `SqlLogins.csv`. Set **Settings → SQL trace → CSV exports folder**, paste the marker, set the correct window, then **Review files**. Use the SQL clock for offset-free dates. Prefer ISO 8601 with a numeric offset or Z. Numeric event classes 14 and 20 and their event names are accepted. Normalized Extended Events columns include `timestamp_utc,event_name,client_hostname,server_principal_name,client_app_name,error_number,error_state`.

```csv
StartTime,EventClass,HostName,LoginName,ApplicationName,Error,State
2025-01-02T12:00:00Z,Audit Login,site.example,,SCCM SQL Triage a1b2c3d4,,
```

Both CSV readers use the configured file size, event count and retained match limits. Export a focused interval. Host and application labels come from the client. Validate them against independent evidence.

## Extended Events

Use this when a site retry appears in `sitecomp.log` and a trace filtered to one machine login shows nothing. The session looks for successful logins and selected SQL authentication and database errors without assuming which account reached SQL. It requests no query text. Messages in SQL memory can contain sensitive details. The report and CSV use selected metadata.

### Run from the GUI

1. Choose **Site and SQL** or **Site server HA**. Set the SQL host or listener, port, site server, optional peer and **Windows SQL login**. In **Settings → SQL trace**, choose 30–300 seconds. The default is 120. Site short names and FQDNs limit the capture, along with a unique diagnostic marker. **Include all client hosts** can collect unrelated login data. Use it only with approval.
2. Open **Investigation → SQL Extended Events**. Review the generated `Capture.sql` and `Cleanup.sql`. Choose **Verify receiver** and compare the returned instance, physical node, address, port and Windows login with the expected target. Verification checks [session permissions](https://learn.microsoft.com/en-us/sql/t-sql/statements/create-event-session-transact-sql) and [visibility](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-xe-session-targets-transact-sql). It expires after five minutes. If access is missing, use the DBA workflow below.
3. Leave the tagged control enabled. Select the authorization checkbox for this run and choose **Run Capture.sql**. The GUI checks the receiver again on the executing connection and runs its generated batch. It never runs an edited SQL file. The batch creates a uniquely named server session in memory. Wait for the running status, observe a real SCCM retry and keep the window open.
4. The control is a fresh connection to `master` from the GUI computer as the signed-in Windows operator. Its login and query times appear in **Performance**. A control proves only that diagnostic path. The [service helper](#compare-identities) can test the site identity separately.
5. On completion the batch drops the session. Inspect **SQL trace**, **Checks**, **Timeline** and the HTML report. Choose **Correlate this capture** on the SQL trace tab. It proposes the capture's midpoint in site time, 15 minutes either side, the CSV folder and the control marker. Review time zones, log paths and VMware options. Save settings, then choose **Review files** for local evidence or **Run live checks** to add vCenter history. For a saved capture, set the window and **Settings → SQL trace → CSV exports folder** manually. Clear the folder and select **Rolling window** to resume normal checks.

**If interrupted**, wait for cleanup status. If unconfirmed, or after a process or network failure, have the DBA check `Receiver.txt`, `Outcome.txt` if available, and the exact session on the same SQL instance. Review the paired `Cleanup.sql` before running it there. A new session name has a different cleanup script. On SQL Server 2025 and later [MAX_DURATION](https://learn.microsoft.com/en-us/sql/t-sql/statements/create-event-session-transact-sql) also stops collection after a grace period. The definition can still require removal.

### DBA workflow

**Save DBA scripts** writes the pair without executing it. In SSMS, run all of `Capture.sql` in one connection on the receiving instance. After the start message, observe the retry and run a fresh tagged probe. **Read running session** reads that named buffer using your Windows login. Save the final results with column headers as UTF-8 CSV. Use **Open capture CSV** or the `SqlLogins.csv` workflow above. Treat CSV contents as untrusted text.

### Interpret a missing login

A [ring buffer](https://learn.microsoft.com/en-us/sql/relational-databases/extended-events/targets-for-extended-events-in-sql-server) is volatile. This one retains up to 1,000 events within 1,024 KB. Check dispatch delay, truncation, dropped events and time coverage. If the tagged control is missing, treat silence as inconclusive. If the marker appears, check other login names, host aliases, reused SQL connections, listener routing, DNS, TCP and TLS. Client host and application names are supplied by the client. Match native SQL errors and a real site retry before attributing cause.

## Clock agreement

**Settings → Time and limits** enables UTC comparisons with an editable five-second default. A live run uses the collector as reference, [Windows UTC](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/wmitimepprov/win32-utctime) over existing CIM access on selected remote hosts and [the SQL instance clock](https://learn.microsoft.com/en-us/sql/t-sql/functions/sysutcdatetime-transact-sql) during a successful login. Set the physical SQL node separately for Windows checks. HA includes the peer. The DP profile can include the selected DP.

**Clocks** shows offsets and uncertainty from the round trip and whole-second Windows readings. A positive offset means ahead. The tool compares measured pairs, marks slow or missing samples inconclusive and flags log time-zone differences separately. The tolerance helps order events. It is unrelated to authentication policy. Confirm historical time-service events for an older incident. The tool never sets a clock.

## Distribution points

Choose **Distribution point** and enter one Windows host, its log folder and an optional package ID. Check disk and IIS service results. Filter the timeline for `selected content` and compare package version and job ID across site and DP logs. A successful transfer still needs a healthy validation result and client download. This profile never invokes SQL or vCenter.

## VMware

Live vCenter review is optional and off by default. Use PowerShell 7.4+ and **Settings → VMware** for module detection. Review the [Broadcom installation guide](https://developer.broadcom.com/powercli/installation-guide) with your VMware administrator first, especially with older VMware.PowerCLI installations. The suggested command for a new, approved installation is `Install-Module -Name VCF.PowerCLI -Scope CurrentUser -Repository PSGallery`. No install or trust setting changes run automatically.

### Match SCCM to its hosts

1. Choose **Site and SQL** or **Site server HA**. In **Settings → VMware**, enable review for one trusted vCenter. Use exact inventory names. Blank site and peer VM names default to the short server names. Map a virtual SQL server explicitly. Physical distribution points are excluded.
2. In **Time and limits**, select the incident and source time zones. Keep the window within 24 hours. In **Settings → Performance**, choose **History and recent**, **Incident history**, **Recent samples** or **Events only**. Enable host counters to compare guests and hosts. If you know where a VM ran during the incident, set its ESXi override.
3. Choose **Run live checks**. Use a read-only account at the visible sign-in step or choose **Skip VMware**. The tool requests a separate HTTPS connection and disconnects when finished. It reads inventory, [events](https://developer.broadcom.com/powercli/latest/vmware.vimautomation.core/commands/get-vievent) and available [performance counters](https://developer.broadcom.com/powercli/latest/vmware.vimautomation.core/commands/get-stat/). No remediation runs.
4. For a current slowdown, choose **Investigation → Watch ESXi live**. The default watch is 60 seconds, editable from 20 to 300. It polls about every 20 seconds and retains distinct sample timestamps. **Time a separate Windows login to SQL master** is optional and off by default. It measures connection and small-query round trips from this computer using your Windows identity at each refresh. **Stop** keeps partial results.

### Read the chart

- **Performance** and the HTML report separate incident history, recent samples, log durations and current probes. Vertical marks show a site symptom or slow SQL measurement within a flagged VMware interval. Align UTC clocks first. Review the previous and next intervals and a healthy window. Timing alone cannot identify a root cause.
- Check placement before attributing latency. Host events and historical counters use a specified incident host or up to three candidates from successful [migration events](https://developer.broadcom.com/xapis/vsphere-web-services-api/latest/vim.event.VmMigratedEvent.html). A current-host fallback is unverified for the past. Confirm dates and direction in vCenter, including any later moves.
- Adjustable review thresholds start at 5% CPU ready per vCPU, 90% CPU usage, 25 ms highest disk latency and 250 ms SQL time. Tune these to local baselines. [CPU ready](https://knowledge.broadcom.com/external/article/306576/converting-between-cpu-summation-and-cpu.html) uses aggregate milliseconds divided by interval seconds, vCPU count and 10. Verify the historical vCPU count. Compare ballooning and swap rates with guest paging, adapter drops with the physical uplink and disk peaks with the affected datastore and SQL files.
- History is limited to 300 samples per counter or the lower configured event limit. Recent data uses up to 16 samples from the last ten minutes. [Available counters](https://developer.broadcom.com/powercli/latest/vmware.vimautomation.core/commands/get-stattype/) depend on retention, rollup level and access. A missing counter is a gap. SQL durations in site logs require an explicit operation, elapsed amount and unit. Retry waits are excluded.

### Work offline

Try **Investigation → ESXi latency example**. For your own data, point **Settings → SQL trace → CSV exports folder** at a run with `VmPerformance.csv` or a folder with either file below. Select **Review files**. Use matching VM names and UTC or offset timestamps. Keep aggregate ready values in milliseconds with the actual interval and vCPU count. No PowerCLI sign-in is needed.

`VmPerformance.csv`

```csv
TimeUtc,VM,EntityType,Entity,MetricId,Value,IntervalSecs,CpuCount,Source
2025-01-02T12:00:00Z,site,VM,site,cpu.ready.summation,60000,300,4,History
2025-01-02T12:00:00Z,site,ESXi,host-a,disk.maxTotalLatency.latest,38.5,300,0,History
```

`VmEvents.csv`

```csv
CreatedTime,VM,EventType,Severity
2025-01-02T12:00:00Z,site,VmMigratedEvent,Info
```

## AI support

Choose **Report → Prepare AI support package** and read each tab. The package contains a fixed prompt, a structured evidence summary and up to 400 relative timeline entries. Only predefined labels, selected diagnostic codes, counts, relative times and temporary host and account tokens are retained. The mapping stays in memory. Raw messages, paths, credentials, SQL text, screenshots, reports and local settings stay out.

Timing and combinations of events can still be identifying. Only approve the ZIP after review. If your organization permits it, use **Copy prompt** in an approved business AI service such as Microsoft 365 Copilot. Attach only `support-evidence.json` and `support-timeline.json` **from inside the reviewed support ZIP**. The parent run's `evidence.json` contains private details. No data is sent by the tool. Check every recommendation against the original evidence.

## Compare identities

Open **SQL identity** after a live site check. The GUI connects as the Windows process identity. The original SQL login is reported separately for `master` and the site catalog. If the second connection fails, the first result still identifies its caller. It reads the service start account from `Win32_Service` and marks service-context testing as skipped unless it can verify a match **on the local site server**. [LocalSystem](https://learn.microsoft.com/en-us/windows/win32/services/localsystem-account) normally presents the machine account to a remote server. Validate the [ConfigMgr account requirements](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/accounts) with the DBA.

1. Run the GUI under an authorized user on the site server. Capture **Run live checks** and keep this result open.
2. Use a protected copy of the [standalone service helper](../Invoke-SccmEndpointCheck.ps1) on that site server. Only trusted administrators should be able to change the code, target file or its parent folders. Use your organization's existing approved execution channel under the service identity to run `Invoke-SccmEndpointCheck.ps1` with no arguments. The helper never creates a task, changes identity, prompts for a secret or reads another process's credentials.
3. By default, the helper detects the local site's SQL target again. If an override is necessary, first save the GUI settings. Use **Investigation → Export endpoint settings**. Review `output\endpoint-target.json` and place the reviewed copy next to the protected helper. It accepts only SQL host, instance, port, database, site code, multi-subnet flag, timeout, logging level and optional ODBC comparison flag. The service context ignores ordinary GUI settings.
4. Choose **Compare endpoint** in the user result and select the helper's `output\<run-id>\evidence.json`. Both results must refer to the same site computer and SQL target. Conflicting known service accounts, site codes or responding instances stop comparison. Different collection computers or a separation over 15 minutes trigger a warning.
5. Check both original SQL logins and the observed server. Treat imported evidence as operator-supplied. The comparison does not cryptographically authenticate files. It saves a separate result and retains the original runs.

The helper returns **0** when the database and site view both succeed, **1** for an incomplete or failed probe and **2** for an unverified service identity. It prints the snapshot path when collected. If the service context is unavailable, use the service's own retry logs with DBA-side evidence and keep the endpoint test open.

## Evidence locations

**Settings → Detect again** refreshes the form from local defaults. **Cancel** discards edits. **Save settings** validates and persists the next run's options. A site server change does not redirect file paths or run SQL probes on a remote host.

| Area | Evidence to follow |
|---|---|
| Site server HA | Prerequisites, `FailoverMgr`, `SiteComp`, `ConfigMgrSetup`, `schedule`, `sender`, service identity, drivers, clock alignment and node comparison |
| Distribution point | DP IIS and Windows services, storage, `distmgr`, `PkgXferMgr`, `smsdpprov`, `SMSdpmon`, `PullDP`, `DataTransferService` and `SMSPXE` |
| Site and SQL | `sitecomp`, `smsexec`, `smsdbmon`, `SMSProv`, `sitectrl`, setup and SQL logs, site services, DNS, TCP, SQL and Windows events |
| Setup and servicing | `ConfigMgrSetup`, `ConfigMgrPrereq`, `ConfigMgrSetupWizard` on the system drive, plus `CMUpdate`, `hman` and site initialization |
| Site roles and replication | `mpcontrol`, `compmon`, `rcmctrl`, `replmgr`, `sender`, `despooler` and site status |
| Client health and policy | SMS Agent Host, local client WMI, site assignment, `ccmsetup`, `CcmEval`, `ClientIDManagerStartup`, `LocationServices`, `CcmMessaging` and policy logs |
| Applications and content | `AppDiscovery`, `AppIntentEval`, `AppEnforce`, `execmgr`, `CAS`, transfer logs, `distmgr` and `PkgXferMgr` |
| Software updates | `WCM`, `WSUSCtrl`, `wsyncmgr`, `ScanAgent`, `WUAHandler`, deployment and restart logs |
| OS deployment | `smsts` in the current phase's log folder, `SMSPXE` and distribution logs |
| All areas | Combines these collectors. Start with a focused area on busy systems. |

Consult the [Microsoft log file reference](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/log-files) for which computer owns each file. Put copied logs in the corresponding folder in Settings. Active `.log` and previous `.lo_` files are recognized. Select a copied task sequence directory if `smsts.log` is still in WinPE or staging. Other timestamped archives require a working copy under a recognized file name. Preserve the original.

Use `ERRORLOG`, `ERRORLOG.1` and later numbered archives in the SQL folder. For EVTX, use `Application.evtx` and `System.evtx`, optionally prefixed by `Site-`, `Peer-`, `SQL-`, `DP-` or `Client-`. The live event reader selects relevant critical, error and warning events, with a limit per channel before provider filtering. A lack of matches does not rule out informational events or earlier entries.

## Read a result

The tool reads specific site registry values for targets, the installation folder and port. A missing site code or SQL host stays unknown. `CM_` plus the site code and TCP 1433 for a default instance are fallbacks to verify. An explicit port takes precedence over the instance name. With just a named instance, the SQL client resolves it and the standalone TCP probe is skipped. For a listener, set the actual Windows node separately when collecting services and events.

The SQL tests open `master` and the configured database separately, with integrated security, encryption and certificate validation. They check the original login, authentication scheme, instance, catalog state, `HAS_DBACCESS` and a parameterized read of [dbo.v_Site](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/sample-queries-site-administration-configuration-manager). The site view probe does not attempt SCCM's full transaction. SQL, service inventory, Windows event and file permissions are independent. Missing rights leave visible gaps. If [sys.sp_readerrorlog](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-readerrorlog-transact-sql) is unavailable, request an exported log from the DBA.

| Setting | Initial value and behavior |
|---|---|
| Lookback | Last 24 hours, up to 720 hours. An incident center in `yyyy-MM-dd HH:mm:ss` uses ±15 minutes by default and replaces the rolling range. |
| Time zones | Local Windows zone for site/client and SQL. ConfigMgr minute biases take precedence. UTC timestamps are retained where available. Ambiguous local timestamps are excluded. |
| Correlation | SQL or Windows clues within two minutes of a retained site retry are leads. The account check also looks for the expected name. Verify the full domain, source and timing. |
| Timeouts | 6 seconds for DNS, TCP, SQL connect, SQL command and CIM. File and Event Viewer access also depend on Windows timeouts. |
| File and event limits | Last 8 MiB per file, 500 candidate events per channel and 120 retained matches per source. Busy sources keep the first and last matches and reserve space for distinct signals such as a single TLS error. |
| SQL log limits | Current file plus one archive. Server reads stop at 50 times the event limit, up to 100,000 rows per file, or twice the probe timeout while streaming. Check the sampled interval. |
| Logging | **Off** creates no script log, **Normal** records stages and exceptions, **Verbose** adds individual checks, **Debug** adds timing and collector details. Logging does not change ConfigMgr logging. |

## Files and privacy

All output is relative to the launcher regardless of the current directory. Use separate protected copies for separate operators on shared machines.

| Path | Purpose |
|---|---|
| `output\<run-id>\support-*.zip` | Only the three reviewed AI support files, when requested |
| `output\settings.json` | GUI preferences for this copy |
| `output\<run-id>\evidence.json` | Reopenable snapshot of checks, selected records and analysis |
| `output\SccmTriage_…\` | Capture and cleanup scripts. GUI execution also saves receiver details, status and the completed `SqlLogins.csv` here |
| `output\<run-id>\VmPerformance.csv` | VMware measurements for offline review, when available |
| `logs\<run-id>.log` | Script diagnostics, unless logging is off |
| `logs\ui-*.log` | GUI errors when logging is enabled |
| `reports\<run-id>.html` | Self-contained report with filters, printable worksheet and references |

A report is regenerated under its run ID. Printing includes all retained timeline rows. The report makes no network requests by itself. Reference links open external documentation when selected.

Restrict access to all three directories. Files can contain host names, IP addresses, Windows and SQL identity names, paths and event excerpts. The tool removes common password and token fields on collection. Inspect evidence before sharing, especially command lines, imported snapshots and task sequence logs. Keep real output out of source control and apply your retention policy.
