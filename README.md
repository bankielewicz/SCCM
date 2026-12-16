# SCCM SQL Triage

Investigate Configuration Manager failures from one read-only PowerShell window. Trace a site database retry through DNS, TCP, Windows authentication, SQL access and the logs that can explain it.

![Blender preview of the SCCM investigation window showing a SQL retry example](design/investigation.png)

## Try it

[Download the ZIP](https://github.com/bankielewicz/SCCM/archive/refs/heads/main.zip), extract it to a writable folder, then open PowerShell there.

```powershell
.\Start-SccmSqlTriage.ps1
```

Requires a Windows desktop with Windows PowerShell 5.1 or PowerShell 7. No launch arguments or extra modules.

1. Open **SQL retry example** for an offline tour, or review detected values in **Settings**.
2. Choose an investigation area, then **Run live checks** or **Review files**.
3. Select **Report → Generate HTML report** for a searchable timeline, next steps and five whys.

<details>
<summary>Preview settings, PowerShell diagnostics and root cause analysis</summary>

![Blender preview of editable site and SQL settings with synthetic values](design/settings.png)

![Blender preview of the PowerShell tab with Run in this window selected](design/powershell.png)

![Blender preview showing the five whys with open questions and verification steps](design/five-whys.png)

</details>

Keep `logs\`, `output\` and `reports\` private. They sit beside the launcher.

[PowerShell startup help](docs/operator-guide.md#powershell-authorization-or-endinvoke-errors) · [Operator guide](docs/operator-guide.md) · [Compare endpoint and user results](docs/operator-guide.md#compare-identities) · [Testing and Blender previews](docs/development.md)
