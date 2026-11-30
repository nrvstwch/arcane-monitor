# Notes for Claude

This is the Arcane Monitor hardware widget. README.md has the full layout and gotchas.

- To answer "how is my hardware doing", read `%LOCALAPPDATA%\ArcaneMonitor\stats.json` if the widget
  is running (check its `timestamp` is fresh). Otherwise run `ArcaneMonitor.ps1 -Snapshot` (~5 s).
- After editing `ArcaneMonitor.ps1`, re-save it as UTF-8 **with BOM**:
  `$t=[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8); [IO.File]::WriteAllText($p,$t,(New-Object Text.UTF8Encoding $true))`
- To test: kill the running copy (powershell.exe whose CommandLine contains `ArcaneMonitor.ps1`), relaunch
  with `Start-ArcaneMonitor.cmd`. UI errors are logged to `%LOCALAPPDATA%\ArcaneMonitor\error.log`
  and shown in the widget footer.
- FPS uses an ETW session named `ArcaneMonitorFps` (C# class `ArcaneFps`); it needs admin or Performance Log Users,
  otherwise the gauge shows `locked`. It counts DXGI Present_Start (event 42/55) for the process that owns the
  foreground window, like PresentMon-based overlays (Legion Space's lower-left counter on the laptop).
  Electron apps (e.g. Claude) present from a helper process, so they read near 0. The see-through WPF widget
  presents nothing countable. Verified with an elevated trace (2026-11-30); not yet compared against a real game.
  chris was added to Performance Log Users on 2026-11-30; until a fresh sign-in the widget must run elevated for FPS,
  and an elevated copy can't be killed from a non-elevated shell. `-FpsDemo` sweeps the gauge to test the overclock visuals without a game.
  The real-trace path has only been compile-tested so far (no permission on this account yet).
- Written and tested on a Windows 10 PC with one GTX 1650. The two-GPU layout (two gauges side by side,
  "The Twin Eyes") is meant for the Windows 11 PC and hasn't been seen on real hardware yet.
