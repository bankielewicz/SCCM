# Testing and Blender previews

[Quick start](../README.md) · [Operator guide](operator-guide.md)

## Build the portable GUI

Both entry points are generated source. Edit `lib`, `assets`, `build/Launcher.template` or `build/Endpoint.template`, then run the build before testing or signing. The build embeds literal WPF and report resources and the project functions in a reviewable script. It uses no network connection. The standalone endpoint helper includes only its selected shared functions. Only the GUI's optional background mode needs the library folder at runtime.

```powershell
.\build\New-TriageLauncher.ps1
.\build\New-TriageLauncher.ps1 -Check
```

Verify or sign the finished script under your organization's policy. Rebuilding changes its bytes.

## Run the tests

Use a clean Windows checkout with a desktop session. Install Pester 5.5 or newer in the 5.x series for each PowerShell edition you test. From the project root, open `powershell.exe -NoProfile -STA` and `pwsh.exe -NoProfile -STA` in turn. Run this block in each.

```powershell
Import-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99
$result = Invoke-Pester -Path .\tests -Output Detailed -PassThru
if ($result.Result -ne 'Passed' -or $result.SkippedCount -or !$result.PassedCount) {
    throw 'Review failed or skipped tests.'
}
```

The tests use synthetic logs, temporary files, simulated server responses and offscreen WPF controls. The desktop tests require Windows and STA. The suite checks parsing, bounded sampling, incident windows, guidance, identity comparison, HTML escaping, logging, cancellation and the report menu. It does not need a site or a SQL login.

For a field check, use an authorized lab. Verify the discovered site and SQL target, confirm source time zones, and follow [Compare identities](operator-guide.md#compare-identities). Confirm the database, observed login, server clock and view result independently. Test a missing log and a user without SQL log access. The report should mark these gaps and still present the other results.

The shorter equivalent is `.\tests\Invoke-Verification.ps1`. GitHub Actions runs this command on Windows under both editions on pull requests and pushes to main. It stages Pester 5.7.1 on the temporary runner, checks launcher parity and fails if tests are skipped. There is no DLL, signing certificate, server connection or production data in the build.

Tests cover driver rules, clock uncertainty, service-context and HA comparisons, scoped DP checks, SQL and VMware CSVs, simulated PowerCLI calls and reviewed ZIP contents. For live acceptance use a lab vCenter with a valid certificate and read-only account. Verify the selected objects, host events, disconnect, an inaccessible guest and an unrelated DP. Independently validate the measured clocks and native ConfigMgr errors.

### Receiver and performance checks

The offline suite exercises plan changes, consent, receiver mismatches, missing controls, cancellation, CSV limits, VM movement, CPU ready normalization, interval boundaries, support data and chart rendering. It never creates a production event session.

In a disposable SQL lab, verify the instance and identity on the **Run capture** tab. Test a 30-second capture with the tagged control, an early cancellation and closing the window mid-capture. Confirm removal of the newly named session in SQL after each test. Verify a mismatched receiver prevents execution. Compare the control with an independent login and review the exported CSV. During development a SQL Server 2025 LocalDB fixture returned the tagged login. A SQL Server 2019 LocalDB fixture missed even unfiltered login events. Recheck on the intended SQL Server build and transport. An absent control is inconclusive.

For vCenter, compare a known UTC interval and current samples with the same metrics and rollup in vSphere. Include a recently migrated VM. Test the optional host override, a missing counter, a stopped watch and a watch with SQL timings disabled. Reopen the snapshot and compare the chart and report with the recorded samples.

## Rebuild the README images

Use PowerShell on Windows with Segoe UI and Blender 5.x. These are design-time dependencies. The commands below use Blender 5.3 and replace the thirteen PNGs in `design`.

```powershell
pwsh.exe -NoProfile -STA -File .\design\Export-Preview.ps1
if ($LASTEXITCODE) { throw 'WPF frame export failed.' }
$blender = Join-Path $env:ProgramFiles 'Blender Foundation\Blender 5.3\blender.exe'
& $blender --background --factory-startup --disable-autoexec --python-exit-code 2 --python .\design\render_previews.py
if ($LASTEXITCODE) { throw 'Blender render failed.' }
```

The exporter lays out the real WPF controls with a synthetic case. Blender builds a separate scene for each view, including a window frame, lighting and an orthographic camera. Inspect all thirteen PNGs at README width.

Publish only reviewed PNGs and source. The exporter omits Blender's path and timing metadata from the published PNGs. Raw frames, full renders and the editable Blender file remain under `output\previews`. These local files can retain machine-specific paths. Never commit exported runs, private settings, account names, real screenshots or reports.

## Code map

- `Start-SccmSqlTriage.ps1` and `Invoke-SccmEndpointCheck.ps1` are the two entry points.
- `lib\Load.ps1` loads the shared functions. `Investigation.ps1` manages each run. `Windows.ps1`, `Connectivity.ps1`, `SqlDiagnostics.ps1` and `Evidence.ps1` collect evidence.
- `Topology.ps1` and `SiteHealth.ps1` manage role scope, driver and HA prerequisites. `Clocks.ps1` estimates UTC offsets. `Trace.ps1` and `Virtualization.ps1` add bounded evidence. `ExtendedEvents.ps1` generates the reviewed SQL and read query. `Capture.ps1` verifies the receiver, runs the approved batch and confirms cleanup. `SupportPackage.ps1` builds the reviewed projection separately from private reports.
- `PerfCollector.ps1` reads VMware counters and times optional watch probes. `Performance.ps1` normalizes measurements and matches them to site symptoms. `PerfView.ps1` draws the desktop charts.
- `Playbooks.ps1` classifies observations. `Analysis.ps1` builds recommendations and open questions. `Report.ps1` renders a self-contained report.
- `assets`, `lib\View.ps1` and `lib\Window.ps1` define the desktop workflow. Keep PowerShell files UTF-8 with BOM for Windows PowerShell 5.1.
