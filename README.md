# SCCM SQL Triage

Investigate Configuration Manager failures in one read-only PowerShell window. Compare active and passive site servers, follow SQL retries, or trace content to a distribution point.

[**Download the single script**](https://github.com/bankielewicz/SCCM/raw/refs/heads/main/Start-SccmSqlTriage.ps1) · [Full ZIP](https://github.com/bankielewicz/SCCM/archive/refs/heads/main.zip) · [Operator guide](docs/operator-guide.md)

![Blender preview of the SCCM investigation window with a synthetic SQL retry case](design/investigation.png)

## Start here

Save your approved copy in a writable Windows folder. Open Windows PowerShell 5.1 or PowerShell 7 there and run it without arguments.

```powershell
.\Start-SccmSqlTriage.ps1
```

1. Try **SQL retry example** offline, or confirm detected values in **Settings**.
2. Choose an area and select **Run live checks** or **Review files**.
3. Open **Report** for a searchable HTML timeline, next steps, five whys or an optional AI support ZIP you review locally.

<details>
<summary>Site HA, SQL identities, Extended Events and clocks</summary>

![Passive site server installation settings](design/site-ha.png)

![User and service-context checks](design/identity.png)

![Extended Events capture preview and live reader](design/extended-events.png)

![SQL login capture and driver comparison](design/sql-trace.png)

![Comparing current UTC clock readings](design/clocks.png)

</details>

<details>
<summary>VMware and AI support</summary>

![Optional VMware checks with PowerCLI guidance](design/vmware.png)

![Reviewing the prompt and two masked support files](design/support.png)

</details>

<details>
<summary>Settings, PowerShell and five whys</summary>

![Editable site and SQL settings](design/settings.png)

![PowerShell diagnostics and foreground mode](design/powershell.png)

![Five whys with open questions](design/five-whys.png)

</details>

Keep `logs\`, `output\` and `reports\` private. All three sit beside the launcher.

[HA checklist](docs/operator-guide.md#passive-site-server) · [Extended Events](docs/operator-guide.md#extended-events) · [Service helper](Invoke-SccmEndpointCheck.ps1) · [Compare identities](docs/operator-guide.md#compare-identities) · [Startup help](docs/operator-guide.md#powershell-authorization-or-endinvoke-errors) · [Testing and Blender](docs/development.md)
