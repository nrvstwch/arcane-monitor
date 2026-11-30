# Notes for Claude

This is the Arcane Monitor hardware widget. README.md has the full layout and gotchas.

- To answer "how is my hardware doing", read `%LOCALAPPDATA%\ArcaneMonitor\stats.json` if the widget
  is running (check its `timestamp` is fresh). Otherwise run `ArcaneMonitor.ps1 -Snapshot` (~5 s).
- After editing `ArcaneMonitor.ps1`, re-save it as UTF-8 **with BOM**:
  `$t=[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8); [IO.File]::WriteAllText($p,$t,(New-Object Text.UTF8Encoding $true))`
- To test: kill the running copy (powershell.exe whose CommandLine contains `ArcaneMonitor.ps1`), relaunch
  with `Start-ArcaneMonitor.cmd`. UI errors are logged to `%LOCALAPPDATA%\ArcaneMonitor\error.log`
  and shown in the widget footer.
- Written and tested on a Windows 10 PC with one GTX 1650. The two-GPU layout (two gauges side by side,
  "The Twin Eyes") is meant for the Windows 11 PC and hasn't been seen on real hardware yet.
