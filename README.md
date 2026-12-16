# SCCM SQL Triage

Follow a Configuration Manager retry from the site server to SQL and its ESXi host. Compare HA nodes, investigate clients or trace content to a distribution point.

[**Download the single script**](https://github.com/bankielewicz/SCCM/raw/refs/heads/main/Start-SccmSqlTriage.ps1) · [Full ZIP](https://github.com/bankielewicz/SCCM/archive/refs/heads/main.zip) · [Operator guide](docs/operator-guide.md)

## What's new in v1.2.0

Did a storage spike coincide with a site retry? [Explore SQL capture and ESXi charts →](docs/whats-new.md)

![Blender preview of the SCCM investigation window with a synthetic SQL retry case](design/investigation.png)

## Start here

Save your approved copy in a writable Windows folder. Open Windows PowerShell 5.1 or PowerShell 7 there and run it without arguments.

```powershell
.\Start-SccmSqlTriage.ps1
```

1. Try **Investigation → ESXi latency example** offline or confirm detected values in **Settings**.
2. Choose **Run live checks** or **Review files**. Both are read-only. [SQL capture](docs/operator-guide.md#extended-events) requires separate approval.
3. Open **Report** for a searchable timeline, recommended next steps, five whys or a masked AI support ZIP.

<details>
<summary>Site HA, SQL identities, Extended Events and clocks</summary>

![Passive site server installation settings](design/site-ha.png)

![User and service-context checks](design/identity.png)

![Verify the receiving SQL instance before running the capture](design/extended-events.png)

![SQL login capture and driver comparison](design/sql-trace.png)

![Comparing current UTC clock readings](design/clocks.png)

</details>

<details>
<summary>VMware performance and AI support</summary>

![A synthetic SCCM retry marked on the ESXi disk latency chart](design/performance.png)

![Optional VMware checks with PowerCLI guidance](design/vmware.png)

![Editable incident and live performance settings](design/performance-settings.png)

![Reviewing the prompt and two masked support files](design/support.png)

</details>

<details>
<summary>Settings, PowerShell and five whys</summary>

![Editable site and SQL settings](design/settings.png)

![PowerShell diagnostics and foreground mode](design/powershell.png)

![Five whys with open questions](design/five-whys.png)

</details>

Keep `logs\`, `output\` and `reports\` private. All three sit beside the launcher.

[HA checklist](docs/operator-guide.md#passive-site-server) · [Service helper](Invoke-SccmEndpointCheck.ps1) · [Compare identities](docs/operator-guide.md#compare-identities) · [Startup help](docs/operator-guide.md#powershell-authorization-or-endinvoke-errors) · [Testing and Blender](docs/development.md)
