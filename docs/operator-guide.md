# SCCM SQL Triage operator guide

[Quick start](../README.md) · [Compare identities](#compare-identities) · [Files and privacy](#files-and-privacy) · [Read a result](#read-a-result)

## Start an investigation

Put the approved `Start-SccmSqlTriage.ps1` in a writable, access-controlled Windows folder. It contains the GUI and report templates. For the endpoint helper or optional background mode, extract the whole project to a dedicated local folder. Run the following from a PowerShell prompt there.

```powershell
.\Start-SccmSqlTriage.ps1
```

Use Windows PowerShell 5.1 or PowerShell 7 with a desktop session. The launcher switches to an STA session if necessary. Follow your organization's script execution and signing policy. The GUI uses Windows Presentation Foundation, built-in Windows cmdlets and .NET SqlClient. Blender, the ConfigMgr console, SQLPS, SSMS and a separate SQL module are unnecessary.

- **SQL retry example** opens a synthetic offline case for practice. A private installation can show a local screenshot case in that position.
- **Run live checks** uses the selected area, current Windows identity and saved settings. Use the affected site server for site diagnostics or the affected endpoint for client checks.
- **Review files** reads only configured log folders and exported EVTX files. To work entirely offline, use local folders. A UNC path still requires file access over the network.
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

## Compare identities

The GUI tests the Windows identity of the process. It reads the service start account from `Win32_Service` and marks service-context testing as skipped unless it can verify a match **on the local site server**. [LocalSystem](https://learn.microsoft.com/en-us/windows/win32/services/localsystem-account) normally presents the machine account to a remote server. Validate the [ConfigMgr account requirements](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/accounts) with the DBA.

1. Run the GUI under an authorized user on the site server. Capture **Run live checks** and keep this result open.
2. Use a protected copy of the tool on that site server. Only trusted administrators should be able to change the code, target file or its parent folders. Use your organization's existing approved execution channel under the service identity to run `Invoke-SccmEndpointCheck.ps1` with no arguments. The helper never creates a task, changes identity, prompts for a secret or reads another process's credentials.
3. By default, the helper detects the local site's SQL target again. If an override is necessary, first save the GUI settings. Use **Investigation → Export endpoint settings**. Review `output\endpoint-target.json` and place the reviewed copy next to the protected helper. It accepts only SQL host, instance, port, database, site code, multi-subnet flag, timeout and logging level. The service context ignores ordinary GUI settings.
4. Choose **Compare endpoint** in the user result and select the helper's `output\<run-id>\evidence.json`. Both results must refer to the same site computer and SQL target. Conflicting known service accounts, site codes or responding instances stop comparison. Different collection computers or a separation over 15 minutes trigger a warning.
5. Check both original SQL logins and the observed server. Treat imported evidence as operator-supplied. The comparison does not cryptographically authenticate files. It saves a separate result and retains the original runs.

The helper returns **0** when the database and site view both succeed, **1** for an incomplete or failed probe and **2** for an unverified service identity. It prints the snapshot path when collected. If the service context is unavailable, use the service's own retry logs with DBA-side evidence and keep the endpoint test open.

## Evidence locations

**Settings → Detect again** refreshes the form from local defaults. **Cancel** discards edits. **Save settings** validates and persists the next run's options. A site server change does not redirect file paths or run SQL probes on a remote host.

| Area | Evidence to follow |
|---|---|
| Site and SQL | `sitecomp`, `smsexec`, `smsdbmon`, `SMSProv`, `sitectrl`, setup and SQL logs, site services, DNS, TCP, SQL and Windows events |
| Setup and servicing | `ConfigMgrSetup`, `ConfigMgrPrereq`, `ConfigMgrSetupWizard` on the system drive, plus `CMUpdate`, `hman` and site initialization |
| Site roles and replication | `mpcontrol`, `compmon`, `rcmctrl`, `replmgr`, `sender`, `despooler` and site status |
| Client health and policy | SMS Agent Host, local client WMI, site assignment, `ccmsetup`, `CcmEval`, `ClientIDManagerStartup`, `LocationServices`, `CcmMessaging` and policy logs |
| Applications and content | `AppDiscovery`, `AppIntentEval`, `AppEnforce`, `execmgr`, `CAS`, transfer logs, `distmgr` and `PkgXferMgr` |
| Software updates | `WCM`, `WSUSCtrl`, `wsyncmgr`, `ScanAgent`, `WUAHandler`, deployment and restart logs |
| OS deployment | `smsts` in the current phase's log folder, `SMSPXE` and distribution logs |
| All areas | Combines these collectors. Start with a focused area on busy systems. |

Consult the [Microsoft log file reference](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/hierarchy/log-files) for which computer owns each file. Put copied logs in the corresponding folder in Settings. Active `.log` and previous `.lo_` files are recognized. Select a copied task sequence directory if `smsts.log` is still in WinPE or staging. Other timestamped archives require a working copy under a recognized file name. Preserve the original.

Use `ERRORLOG`, `ERRORLOG.1` and later numbered archives in the SQL folder. For EVTX, use `Application.evtx` and `System.evtx`, optionally prefixed by `Site-`, `SQL-` or `Client-`. The live event reader selects relevant critical, error and warning events, with a limit per channel before provider filtering. A lack of matches does not rule out informational events or earlier entries.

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
| `output\settings.json` | GUI preferences for this copy |
| `output\<run-id>\evidence.json` | Reopenable snapshot of checks, selected records and analysis |
| `logs\<run-id>.log` | Script diagnostics, unless logging is off |
| `logs\ui-*.log` | GUI errors when logging is enabled |
| `reports\<run-id>.html` | Self-contained report with filters, printable worksheet and references |

A report is regenerated under its run ID. Printing includes all retained timeline rows. The report makes no network requests by itself. Reference links open external documentation when selected.

Restrict access to all three directories. Files can contain host names, IP addresses, Windows and SQL identity names, paths and event excerpts. The tool removes common password and token fields on collection. Inspect evidence before sharing, especially command lines, imported snapshots and task sequence logs. Keep real output out of source control and apply your retention policy.
