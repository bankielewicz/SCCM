# Testing and Blender previews

[Quick start](../README.md) · [Operator guide](operator-guide.md)

## Build the portable GUI

The root launcher is generated source. Edit `lib`, `assets` or `build/Launcher.template`, then run the build before testing or signing. The build embeds literal WPF and report resources and the project functions in a reviewable script. It uses no network connection. Only the separate endpoint helper and optional background mode need the library folder at runtime.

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

## Rebuild the README images

Use PowerShell on Windows with Segoe UI and Blender 5.x. These are design-time dependencies. The commands below use Blender 5.3 and replace the four PNGs in `design`.

```powershell
pwsh.exe -NoProfile -STA -File .\design\Export-Preview.ps1
if ($LASTEXITCODE) { throw 'WPF frame export failed.' }
$blender = Join-Path $env:ProgramFiles 'Blender Foundation\Blender 5.3\blender.exe'
& $blender --background --factory-startup --disable-autoexec --python-exit-code 2 --python .\design\render_previews.py
if ($LASTEXITCODE) { throw 'Blender render failed.' }
```

The exporter lays out the real WPF controls with a synthetic case. Blender builds a separate scene for each view, including a window frame, lighting and an orthographic camera. Inspect the investigation, settings, PowerShell and five-whys PNGs at README width.

Publish only reviewed PNGs and source. The exporter omits Blender's path and timing metadata from the published PNGs. Raw frames, full renders and the editable Blender file remain under `output\previews`. These local files can retain machine-specific paths. Never commit exported runs, private settings, account names, real screenshots or reports.

## Code map

- `Start-SccmSqlTriage.ps1` and `Invoke-SccmEndpointCheck.ps1` are the two entry points.
- `lib\Load.ps1` loads the shared functions. `Investigation.ps1` manages each run. `Windows.ps1`, `Connectivity.ps1`, `SqlDiagnostics.ps1` and `Evidence.ps1` collect evidence.
- `Playbooks.ps1` classifies observations. `Analysis.ps1` builds recommendations and open questions. `Report.ps1` renders a self-contained report.
- `assets`, `lib\View.ps1` and `lib\Window.ps1` define the desktop workflow. Keep PowerShell files UTF-8 with BOM for Windows PowerShell 5.1.
