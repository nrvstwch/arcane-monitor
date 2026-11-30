# Arcane Monitor

A mystical, always-on-top hardware stats widget for **Windows 10 and Windows 11**.
Pure PowerShell 5.1 + WPF, so there's nothing to install.

Shows:
- **Mind · cpu**: usage % (same counter as Task Manager), plus temperature if a sensor source is available
- **Well · memory**: usage %, used / total GB
- **The Eye(s) · gpu**: one gauge per graphics card (1, 2 or more) with usage % and VRAM used / total
- **Embers · temperature**: CPU, each GPU, and the ACPI motherboard zone (`~`)
- **Flux · disk**: read / write rate with a 60-second sparkline
- **Ether · network**: down / up rate with a 60-second sparkline

## Run it

Double-click `Start-ArcaneMonitor.cmd`, or:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\ArcaneMonitor.ps1
```

- **Mysticism levels:** right-click → *Mysticism*, or **double-click** the widget to cycle. Your choice is remembered.
  - **Mundane**: plain labels, no glow or animation
  - **Veiled**: dim glow, static runes, faint stars
  - **Arcane**: the original look, with spinning rune rings, glows and twinkling stars
  - **Eldritch**: adds a rotating hexagram seal, rising rune embers, motes that orbit faster the harder each part works,
    breathing glows, a circling border and an oracle line that comments on the machine's state
  - **Fey**: whimsical. Pastel sparkles twirl upward, shooting stars cross, ripples pulse out of the gauges, gauges gently bob,
    labels become "The Dreaming Mind" and "The Wishing Well", and the oracle adds fairy-tale omens
  - **Wild Magic**: extreme. Glyph confetti flies in every direction (a third of it *over* the numbers), sparkle bursts go off,
    meteors and ripples are everywhere, gauges wobble and cycle through the rainbow, the frame and text colour-cycle, and the
    oracle babbles nonsense every few seconds. Uses about one CPU core, so pick a lower level while gaming.
  - Set it from the command line with `-Mysticism 0..5`.
- **Horizontal layout** (right-click toggle, or `-Horizontal`): the same information as a wide strip, with the header across the top
  and three columns underneath: CPU and memory, GPUs, then temperatures, disk and network.
- **Abstract** (right-click toggle, or `-Abstract`): every gauge shape-shifts every 6–12 s, spinning and swelling into a different
  chart: **ring**, **bar chart** of the last 14 readings, **pie**, **liquid orb** that fills up and sloshes, or **sunburst** of
  24 rays that light up. The number always stays in the centre. Works with every mysticism level.
- **Solid window** (right-click toggle, or `-Solid`; the widget restarts itself): draws a normal opaque window
  (rounded corners on Windows 11) instead of a see-through one. A see-through window is copied back from the GPU
  on every frame, which can be very slow, especially on dual-GPU laptops. Solid mode is much faster; the only loss
  is the soft outer glow. Try it if the widget stutters.
- **Performance readout:** at Eldritch and above the footer shows the widget's frame rate. Every second the widget writes
  `%LOCALAPPDATA%\ArcaneMonitor\widget.json` with its level, fps, rendering tier (0 = software only, 2 = full GPU),
  particle count and layout settings.
- **Resize** by dragging any edge or corner. Everything scales together and keeps its proportions.
  Right-click → *Reset size* restores the default. The size is remembered.
- **Drag** anywhere to move it. The position is remembered.
- **Right-click** for: Always on top, Start with Windows, Open stats folder, Close.
- Only one copy runs at a time.
- Start at sign-in from the command line: `.\ArcaneMonitor.ps1 -InstallStartup` (undo with `-UninstallStartup`).

## Temperatures

Windows has no built-in way to read the real CPU temperature; that needs a kernel driver.
- **NVIDIA GPUs**: read automatically through `nvidia-smi` (installed with the driver).
- **CPU and AMD/Intel GPUs**: run [LibreHardwareMonitor](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor),
  then turn on *Options → Remote Web Server → Run* (port 8085). The widget detects it within 30 s.
- The `zone ~NN°` chip is the ACPI thermal zone. It's a motherboard reading, not the CPU.

## Live data for scripts / Claude

While the widget runs, every sample (~1 s) is written to:

```
%LOCALAPPDATA%\ArcaneMonitor\stats.json
```

To get one sample without the window (takes ~5 s):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\ArcaneMonitor.ps1 -Snapshot
```

JSON shape: `cpu{name,threads,usagePct,tempC,tempSource}`, `memory{usedBytes,totalBytes,usagePct}`,
`disk{readBytesPerSec,writeBytesPerSec}`, `network{recvBytesPerSec,sentBytesPerSec}`,
`gpus[{name,luid,usagePct,vramUsedBytes,vramTotalBytes,tempC,tempSource,powerW}]`, `thermalZonesC[]`, `sources{}`.

## How it works (for editing)

All the code is in `ArcaneMonitor.ps1`, in this order:
1. **DXGI (C# via Add-Type)** lists the real GPUs with name, VRAM and **LUID**. Performance
   counters identify GPUs only by LUID, which is how usage is matched to the right card
   when there are two.
2. **`$Collector`** runs in a background runspace and loops about once a second:
   - `Get-Counter` for CPU, memory, disk, network, GPU memory and thermal zones
   - `GPU Engine` is read with `PerformanceCounterCategory.ReadCategory()` and diffed between passes.
     It has hundreds of per-process instances, and `Get-Counter` takes about 7 s on it.
     GPU % = the busiest engine type per adapter, the same rule Task Manager uses.
   - `nvidia-smi` and the optional LibreHardwareMonitor `data.json` for temperatures, matched to GPUs by name
3. **WPF window** (XAML + code-built gauges). One timer applies new stats; a 25 fps timer eases the arcs.

Gotchas: the file must stay **UTF-8 with BOM** (it contains runes and `°`, and PowerShell 5.1
misreads UTF-8 without a BOM). PowerShell variable names are case-insensitive, so don't use `$g` and `$G`
for different things. Counter names are the English ones; on a non-English Windows install they would need translating.
