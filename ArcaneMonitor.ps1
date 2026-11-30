<#
.SYNOPSIS
    Arcane Monitor - a mystical always-on-top hardware stats widget for Windows 10/11.

.DESCRIPTION
    Shows CPU, memory, every GPU (utilisation, VRAM, temperature), temperatures,
    disk read/write and network traffic as glowing arcane gauges.
    Pure PowerShell 5.1 + WPF: nothing to install.

    Every sample is also written to  %LOCALAPPDATA%\ArcaneMonitor\stats.json
    so scripts (or Claude) can read live stats while the widget runs.

.PARAMETER Snapshot
    Take one sample, print it as JSON and exit (no window).

.PARAMETER InstallStartup / UninstallStartup
    Add / remove a shortcut in the Startup folder so the widget opens at sign-in.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\ArcaneMonitor.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File .\ArcaneMonitor.ps1 -Snapshot
#>
[CmdletBinding()]
param(
    [switch]$Snapshot,
    [switch]$InstallStartup,
    [switch]$UninstallStartup,
    [ValidateRange(-1, 5)][int]$Mysticism = -1,  # 0 Mundane, 1 Veiled, 2 Arcane, 3 Eldritch, 4 Fey, 5 Wild Magic (-1 = last used)
    [switch]$Horizontal,                         # start in the wide layout (omit = last used; the menu toggles it)
    [switch]$Abstract,                           # start with gauges morphing between chart types (omit = last used)
    [switch]$Solid                               # opaque window: much faster to draw (esp. dual-GPU laptops), no outer glow
)

$ErrorActionPreference = 'Stop'
$AppDir       = Join-Path $env:LOCALAPPDATA 'ArcaneMonitor'
$StatsPath    = Join-Path $AppDir 'stats.json'
$SettingsPath = Join-Path $AppDir 'settings.json'
$StartupLink  = Join-Path ([Environment]::GetFolderPath('Startup')) 'Arcane Monitor.lnk'
New-Item -ItemType Directory -Force -Path $AppDir | Out-Null

# ---------------------------------------------------------------- startup shortcut
function Set-Startup([bool]$Enabled) {
    if ($Enabled) {
        $ws = New-Object -ComObject WScript.Shell
        $s = $ws.CreateShortcut($StartupLink)
        $s.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
        $s.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
        $s.WorkingDirectory = $PSScriptRoot
        $s.Description = 'Arcane Monitor hardware widget'
        $s.Save()
    } elseif (Test-Path $StartupLink) {
        Remove-Item $StartupLink -Force
    }
}
if ($InstallStartup)   { Set-Startup $true;  "Startup shortcut created: $StartupLink"; return }
if ($UninstallStartup) { Set-Startup $false; "Startup shortcut removed."; return }

# ---------------------------------------------------------------- GPU discovery (DXGI)
# DXGI gives each adapter's name, dedicated VRAM and LUID. The LUID is what the
# "GPU Engine" / "GPU Adapter Memory" performance counters use, so this is how
# usage is matched to the right card when there are several.
$DxgiSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class ArcaneGpu { public string Name; public string Luid; public ulong VramBytes; public uint VendorId; }

public static class ArcaneDxgi {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId; public uint DeviceId; public uint SubSysId; public uint Revision;
        public UIntPtr DedicatedVideoMemory; public UIntPtr DedicatedSystemMemory; public UIntPtr SharedSystemMemory;
        public uint LuidLow; public int LuidHigh; public uint Flags;
    }
    [ComImport, Guid("29038f61-3839-4626-91fd-086879011a05"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDXGIAdapter1 {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        void EnumOutputs(); void GetDesc(); void CheckInterfaceSupport();
        [PreserveSig] int GetDesc1(out DXGI_ADAPTER_DESC1 desc);
    }
    [ComImport, Guid("770aae78-f26f-4dba-a829-253c83d1b387"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDXGIFactory1 {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        void EnumAdapters(); void MakeWindowAssociation(); void GetWindowAssociation(); void CreateSwapChain(); void CreateSoftwareAdapter();
        [PreserveSig] int EnumAdapters1(uint index, out IDXGIAdapter1 adapter);
    }
    [DllImport("dxgi.dll")]
    static extern int CreateDXGIFactory1(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object factory);

    public static ArcaneGpu[] List() {
        var result = new List<ArcaneGpu>();
        Guid iid = typeof(IDXGIFactory1).GUID;
        object f;
        if (CreateDXGIFactory1(ref iid, out f) != 0 || f == null) return result.ToArray();
        var factory = (IDXGIFactory1)f;
        for (uint i = 0; i < 16; i++) {
            IDXGIAdapter1 a;
            if (factory.EnumAdapters1(i, out a) != 0 || a == null) break;
            DXGI_ADAPTER_DESC1 d;
            // skip software adapters (flag 2) and Microsoft Basic Render Driver (vendor 0x1414)
            if (a.GetDesc1(out d) == 0 && (d.Flags & 2) == 0 && d.VendorId != 0x1414) {
                result.Add(new ArcaneGpu {
                    Name = (d.Description ?? "").Trim(),
                    Luid = string.Format("0x{0:x8}_0x{1:x8}", (uint)d.LuidHigh, d.LuidLow),
                    VramBytes = (ulong)d.DedicatedVideoMemory,
                    VendorId = d.VendorId });
            }
            Marshal.ReleaseComObject(a);
        }
        Marshal.ReleaseComObject(factory);
        return result.ToArray();
    }
}
'@

function Get-GpuList {
    try {
        if (-not ('ArcaneDxgi' -as [type])) { Add-Type -TypeDefinition $DxgiSource -Language CSharp }
        return @([ArcaneDxgi]::List() | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Luid = $_.Luid; VramBytes = [double]$_.VramBytes }
        })
    } catch {
        Write-Verbose "DXGI enumeration failed: $_"
        return @()
    }
}

# ---------------------------------------------------------------- collector
# Runs in a background runspace (widget) or once (-Snapshot). Each pass takes ~1 s.
$Collector = {
    param($Sync, $Gpus, $StatsPath, [bool]$Once)
    $ErrorActionPreference = 'SilentlyContinue'
    $inv = [Globalization.CultureInfo]::InvariantCulture

    function ConvertTo-Num($x) {
        $d = 0.0
        if ([double]::TryParse(([string]$x).Trim(), [Globalization.NumberStyles]::Float, $inv, [ref]$d)) { $d } else { $null }
    }
    function Get-Norm([string]$s) { ($s.ToLowerInvariant() -replace '\(r\)|\(tm\)', '') -replace '[^a-z0-9]', '' }
    function Find-Match([string]$name, $list) {
        $n = Get-Norm $name
        if (-not $n) { return $null }
        foreach ($x in $list) {
            if ($x.Used) { continue }
            $m = Get-Norm $x.Name
            if ($m -and ($m.Contains($n) -or $n.Contains($m))) { $x.Used = $true; return $x }
        }
        $null
    }
    function Get-LhmTemps($node) {
        foreach ($c in @($node.Children)) {
            if ($c.Children -and @($c.Children).Count) { Get-LhmTemps $c }
            elseif (($c.Type -eq 'Temperature' -or $c.Value -match '.C\s*$') -and $c.Value -match '(-?\d+(?:[\.,]\d+)?)') {
                [pscustomobject]@{ Text = $c.Text; C = [double]($Matches[1] -replace ',', '.') }
            }
        }
    }
    function R1($v) { if ($null -eq $v) { $null } else { [math]::Round([double]$v, 1) } }

    $paths = @(
        '\Processor Information(_Total)\% Processor Utility',   # matches Task Manager
        '\Processor(_Total)\% Processor Time',                   # fallback
        '\Memory\Available Bytes',
        '\PhysicalDisk(_Total)\Disk Read Bytes/sec',
        '\PhysicalDisk(_Total)\Disk Write Bytes/sec',
        '\Network Interface(*)\Bytes Received/sec',
        '\Network Interface(*)\Bytes Sent/sec',
        '\GPU Adapter Memory(*)\Dedicated Usage',
        '\Thermal Zone Information(*)\Temperature'
    )
    $totalMem = [double](Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $cpuName  = ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name -replace '\s+', ' ').Trim()
    $threads  = [Environment]::ProcessorCount

    $smi = $null
    foreach ($cand in @((Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue).Source,
                        "$env:WINDIR\System32\nvidia-smi.exe",
                        "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) {
        if ($cand -and (Test-Path $cand)) { $smi = $cand; break }
    }
    # "GPU Engine" has one instance per process per engine (hundreds); Get-Counter takes
    # ~7 s on it, so read the raw category directly and diff against the previous pass.
    $gpuCat = $null; $gpuPrev = $null
    try { $gpuCat = New-Object Diagnostics.PerformanceCounterCategory 'GPU Engine'; $gpuPrev = $gpuCat.ReadCategory()['utilization percentage'] } catch { $gpuCat = $null }

    $smiData = @(); $lhm = $null; $lhmNext = [DateTime]::MinValue; $tick = 0; $stats = $null

    while ($true) {
        try {
            $tick++
            $samples = @((Get-Counter -Counter $paths -SampleInterval 1 -MaxSamples 1 -ErrorAction SilentlyContinue).CounterSamples)
            $cpuU = $null; $cpuT = $null; $avail = $null; $dr = 0.0; $dw = 0.0; $nr = 0.0; $ns = 0.0
            $eng = @{}; $mem = @{}; $tz = New-Object System.Collections.Generic.List[double]

            foreach ($s in $samples) {
                if ($null -eq $s -or $s.Status -gt 1) { continue }
                $v = [double]$s.CookedValue; $inst = $s.InstanceName
                switch -Wildcard ($s.Path) {
                    '*\% processor utility'    { $cpuU = $v }
                    '*\% processor time'       { $cpuT = $v }
                    '*\memory\available bytes' { $avail = $v }
                    '*\disk read bytes/sec'    { $dr = $v }
                    '*\disk write bytes/sec'   { $dw = $v }
                    '*\bytes received/sec'     { $nr += $v }
                    '*\bytes sent/sec'         { $ns += $v }
                    '*\dedicated usage' {
                        if ($inst -match 'luid_(0x[0-9a-f]+_0x[0-9a-f]+)') { $k = $Matches[1].ToLowerInvariant(); $mem[$k] = [double]$mem[$k] + $v }
                    }
                    '*\temperature' { if ($v -gt 200) { $tz.Add([math]::Round($v - 273.15, 1)) } }   # Kelvin
                }
            }

            if ($gpuCat) {
                $gpuNow = $gpuCat.ReadCategory()['utilization percentage']
                if ($gpuNow -and $gpuPrev) {
                    foreach ($inst in $gpuNow.Keys) {
                        $old = $gpuPrev[$inst]
                        if (-not $old -or $inst -notmatch 'luid_(0x[0-9a-f]+_0x[0-9a-f]+).*engtype_(.+)$') { continue }
                        $v = [Diagnostics.CounterSample]::Calculate($old.Sample, $gpuNow[$inst].Sample)
                        $k = $Matches[1].ToLowerInvariant() + '|' + $Matches[2].ToLowerInvariant()
                        $eng[$k] = [double]$eng[$k] + $v
                    }
                }
                $gpuPrev = $gpuNow
            }

            # GPU % per adapter = busiest engine type (same rule Task Manager uses)
            $gpuUtil = @{}
            foreach ($k in $eng.Keys) {
                $l = ($k -split '\|', 2)[0]
                if (-not $gpuUtil.ContainsKey($l) -or $eng[$k] -gt $gpuUtil[$l]) { $gpuUtil[$l] = $eng[$k] }
            }

            # NVIDIA: temperature / power via nvidia-smi (every other pass)
            if ($smi -and ($tick % 2 -eq 1)) {
                $smiData = @(& $smi --query-gpu=name,utilization.gpu,temperature.gpu,memory.used,memory.total,power.draw --format=csv,noheader,nounits 2>$null |
                    Where-Object { $_ } | ForEach-Object {
                        $f = $_ -split '\s*,\s*'
                        [pscustomobject]@{ Name = $f[0]; Util = ConvertTo-Num $f[1]; Temp = ConvertTo-Num $f[2]
                                           MemUsedMB = ConvertTo-Num $f[3]; MemTotalMB = ConvertTo-Num $f[4]; PowerW = ConvertTo-Num $f[5]; Used = $false }
                    })
            }

            # Optional: LibreHardwareMonitor's web server gives true CPU / AMD GPU temps
            if ([DateTime]::Now -ge $lhmNext) {
                try { $lhm = Invoke-RestMethod -Uri 'http://localhost:8085/data.json' -TimeoutSec 1 -ErrorAction Stop } catch { $lhm = $null }
                $lhmNext = [DateTime]::Now.AddSeconds($(if ($lhm) { 2 } else { 30 }))
            }
            $lhmCpu = $null; $lhmList = @()
            if ($lhm) {
                foreach ($machine in @($lhm.Children)) {
                    foreach ($hw in @($machine.Children)) {
                        $ts = @(Get-LhmTemps $hw)
                        if (-not $ts.Count) { continue }
                        if ($hw.ImageURL -like '*cpu*') {
                            $pick = $ts | Where-Object { $_.Text -match 'Package|Tctl|Tdie|Core Max|Core Average' } | Select-Object -First 1
                            if (-not $pick) { $pick = $ts[0] }
                            if ($null -eq $lhmCpu) { $lhmCpu = $pick.C }
                        } else {
                            $pick = $ts | Where-Object { $_.Text -match 'GPU Core|Edge|Core' } | Select-Object -First 1
                            if (-not $pick) { $pick = $ts[0] }
                            $lhmList += [pscustomobject]@{ Name = $hw.Text; C = $pick.C; Used = $false }
                        }
                    }
                }
            }
            foreach ($x in $smiData) { $x.Used = $false }

            $gpuSrc = @($Gpus)
            if (-not $gpuSrc.Count) {   # DXGI failed: fall back to whatever the counters reveal
                $i = 0; $gpuSrc = @($gpuUtil.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ Name = "GPU $i"; Luid = $_; VramBytes = $null }; $i++ })
            }
            $gpuOut = @(foreach ($g in $gpuSrc) {
                $l = $g.Luid.ToLowerInvariant()
                $util = if ($gpuUtil.ContainsKey($l)) { [math]::Min(100, $gpuUtil[$l]) } else { $null }
                $used = if ($mem.ContainsKey($l)) { $mem[$l] } else { $null }
                $temp = $null; $tsrc = $null; $power = $null
                $sm = Find-Match $g.Name $smiData
                if ($sm) {
                    if ($null -ne $sm.Temp) { $temp = $sm.Temp; $tsrc = 'nvidia-smi' }
                    $power = $sm.PowerW
                    if ($null -eq $util) { $util = $sm.Util }
                }
                $lh = Find-Match $g.Name $lhmList
                if ($null -eq $temp -and $lh) { $temp = $lh.C; $tsrc = 'LibreHardwareMonitor' }
                [ordered]@{
                    name = $g.Name; luid = $g.Luid
                    usagePct = R1 $util
                    vramUsedBytes = $used; vramTotalBytes = $g.VramBytes
                    tempC = R1 $temp; tempSource = $tsrc; powerW = R1 $power
                }
            })

            $cpuTemp = $null; $cpuTempSrc = $null
            # Windows exposes no real CPU temperature without a driver; ACPI thermal zones
            # (thermalZonesC) are motherboard readings, so they are reported separately.
            if ($null -ne $lhmCpu) { $cpuTemp = $lhmCpu; $cpuTempSrc = 'LibreHardwareMonitor' }

            $cpu = if ($null -ne $cpuU) { $cpuU } else { $cpuT }
            $memUsed = if ($null -ne $avail) { $totalMem - $avail } else { $null }

            $stats = [ordered]@{
                timestamp = (Get-Date).ToString('o')
                computer  = $env:COMPUTERNAME
                cpu       = [ordered]@{ name = $cpuName; threads = $threads; usagePct = R1 ([math]::Min(100, [double]$cpu)); tempC = R1 $cpuTemp; tempSource = $cpuTempSrc }
                memory    = [ordered]@{ usedBytes = $memUsed; totalBytes = $totalMem; usagePct = R1 ($(if ($memUsed) { $memUsed / $totalMem * 100 })) }
                disk      = [ordered]@{ readBytesPerSec = [math]::Round($dr); writeBytesPerSec = [math]::Round($dw) }
                network   = [ordered]@{ recvBytesPerSec = [math]::Round($nr); sentBytesPerSec = [math]::Round($ns) }
                gpus      = $gpuOut
                thermalZonesC = @($tz)
                sources   = [ordered]@{ nvidiaSmi = [bool]$smi; libreHardwareMonitor = [bool]$lhm }
            }
            $Sync.Stats = $stats
            $Sync.Error = $null
            try { [IO.File]::WriteAllText($StatsPath, ($stats | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false)) } catch {}
        } catch {
            $Sync.Error = "$_"
            Start-Sleep -Milliseconds 800
        }
        if ($Once -or $Sync.Stop) { break }
    }
    if ($Once) { return $stats }
}

$Gpus = Get-GpuList

if ($Snapshot) {
    $sync = @{ Stop = $false; Stats = $null; Error = $null }
    $s = & $Collector $sync $Gpus $StatsPath $true
    $s | ConvertTo-Json -Depth 6
    return
}

# ================================================================= the widget
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`""
    return
}

$createdNew = $false
$mutex = New-Object Threading.Mutex($true, 'Local\ArcaneMonitorWidget', [ref]$createdNew)
if (-not $createdNew) { return }   # already running

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# Animation frame rate per level: a transparent window is redrawn whole on every frame, so the calm
# levels run at 30 fps to save CPU; Eldritch and up run at 60 for smooth motion.
$script:Fps = 30

$Runes = 'ᚠᚢᚦᚨᚱᚲᚷᚹᚺᚾᛁᛃᛇᛈᛉᛊᛏᛒᛖᛗᛚᛜᛞᛟ'
$FeySet  = '✦✧★☆✶✷✸✹❋❀✿❁☾☽✺❂⋆'
$WildSet = $FeySet + '☄♦♥♠♣✪✫✬✭✮✯☀☼♫♪' + $Runes
$Serif = 'Palatino Linotype, Georgia, Times New Roman'
$Mono  = 'Cascadia Mono, Consolas'
$RuneFont  = 'Segoe UI Historic, Segoe UI Symbol, Segoe UI'
$GlyphFont = 'Segoe UI Historic, Segoe UI Symbol, Segoe UI'

# Levels of mysticism. Every effect is built once and switched on/off by Set-Mysticism.
$LevelNames = @('Mundane', 'Veiled', 'Arcane', 'Eldritch', 'Fey', 'Wild Magic')
$LevelHints = @('plain stats, no magic', 'a faint glimmer', 'the classic enchantment', 'the veil grows thin',
                'whimsy and sparkle', 'utter magical pandemonium')
$MaxLevel = $LevelNames.Count - 1

# Keeps the window's proportions while an edge is dragged (WM_SIZING), so the scaled
# content always fills it exactly.
$AspectSource = @'
using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
public static class ArcaneAspect {
    public static double Ratio = 2.0;
    public static int MinWidth = 180;
    public static int MaxWidth = 2400;
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    static HwndSourceHook _hook = Hook;
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    // Windows 11: ask DWM for rounded corners (attribute 33 = DWMWA_WINDOW_CORNER_PREFERENCE, 2 = round). No-op on Windows 10.
    public static void RoundCorners(Window w) {
        int pref = 2;
        try { DwmSetWindowAttribute(new WindowInteropHelper(w).Handle, 33, ref pref, 4); } catch { }
    }
    public static void Attach(Window w) {
        var src = HwndSource.FromHwnd(new WindowInteropHelper(w).Handle);
        if (src != null) src.AddHook(_hook);
    }
    static IntPtr Hook(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) {
        if (msg != 0x0214 || Ratio <= 0) return IntPtr.Zero;      // WM_SIZING
        var r = (RECT)Marshal.PtrToStructure(lParam, typeof(RECT));
        int edge = wParam.ToInt32();                              // 1 L, 2 R, 3 T, 4 TL, 5 TR, 6 B, 7 BL, 8 BR
        int w = r.Right - r.Left, h = r.Bottom - r.Top;
        if (edge == 3 || edge == 6) w = (int)Math.Round(h / Ratio);
        w = Math.Max(MinWidth, Math.Min(MaxWidth, w));
        h = (int)Math.Round(w * Ratio);
        if (edge == 1 || edge == 4 || edge == 7) r.Left = r.Right - w; else r.Right = r.Left + w;
        if (edge == 3 || edge == 4 || edge == 5) r.Top = r.Bottom - h; else r.Bottom = r.Top + h;
        Marshal.StructureToPtr(r, lParam, false);
        handled = true;
        return new IntPtr(1);
    }
}
'@
if (-not ('ArcaneAspect' -as [type])) {
    Add-Type -TypeDefinition $AspectSource -ReferencedAssemblies ([Windows.Window].Assembly.Location), ([Windows.Media.Visual].Assembly.Location),
                                                              ([Windows.DependencyObject].Assembly.Location), ([System.Xaml.XamlReader].Assembly.Location)
}

# Solid window: a transparent (layered) window is copied back from the GPU on every frame, which is
# very slow on some machines (notably dual-GPU laptops). Solid mode draws a normal opaque window instead.
# It can't change while the window is open, so toggling it restarts the widget.
$preSettings = $null
try { if (Test-Path $SettingsPath) { $preSettings = Get-Content $SettingsPath -Raw | ConvertFrom-Json } } catch {}
$SolidMode = $preSettings -and [bool]$preSettings.Solid
if ($PSBoundParameters.ContainsKey('Solid')) { $SolidMode = [bool]$Solid }
$Pad      = if ($SolidMode) { 0 } else { 14 }          # transparent margin that holds the outer glow
$AllowT   = if ($SolidMode) { 'False' } else { 'True' }
$WinBg    = if ($SolidMode) { '#FF0B0816' } else { 'Transparent' }
$Corner   = if ($SolidMode) { 0 } else { 20 }

[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Arcane Monitor" Width="320" Height="700" SizeToContent="Manual"
        WindowStyle="None" AllowsTransparency="$AllowT" Background="$WinBg"
        Topmost="True" ShowInTaskbar="False" ResizeMode="CanResize">
  <Window.Resources>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="$Serif"/>
      <Setter Property="FontSize" Value="10.5"/>
      <Setter Property="Foreground" Value="#B9A6F0"/>
      <Setter Property="Margin" Value="0,10,0,3"/>
    </Style>
  </Window.Resources>
  <Viewbox x:Name="Scaler" Stretch="Uniform">
  <Grid x:Name="Frame" Width="320" Background="#01000000">
  <Grid x:Name="Root" Margin="$Pad">
    <Border x:Name="Shell" CornerRadius="$Corner" BorderThickness="1.5">
      <Border.Effect><DropShadowEffect Color="#8A5CFF" BlurRadius="26" ShadowDepth="0" Opacity="0.6"/></Border.Effect>
      <Border.BorderBrush>
        <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
          <GradientStop Color="#D7B8FF" Offset="0"/><GradientStop Color="#3A2A6A" Offset="0.5"/><GradientStop Color="#5FF2E0" Offset="1"/>
        </LinearGradientBrush>
      </Border.BorderBrush>
      <Border.Background>
        <RadialGradientBrush GradientOrigin="0.5,0" Center="0.5,0.15" RadiusX="1.1" RadiusY="0.9">
          <GradientStop Color="#F2231545" Offset="0"/><GradientStop Color="#F20B0816" Offset="1"/>
        </RadialGradientBrush>
      </Border.Background>
    </Border>
    <Canvas x:Name="Stars" IsHitTestVisible="False"/>
    <Canvas x:Name="Arcana" Width="270" Height="270" HorizontalAlignment="Center" VerticalAlignment="Top"
            Margin="0,58,0,0" IsHitTestVisible="False" Opacity="0.15"/>
    <Canvas x:Name="Embers" IsHitTestVisible="False"/>
    <!-- Body: blocks are re-placed in this grid by Set-Layout (vertical stack or wide strip) -->
    <Grid x:Name="Body" Margin="18,14,18,12">
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <StackPanel x:Name="HeadBlock">
      <Grid Margin="0,0,0,6">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <Grid x:Name="Sigil" Width="38" Height="38" Margin="0,0,11,0" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" VerticalAlignment="Center">
          <TextBlock x:Name="Title" FontFamily="$Serif" FontSize="14" Foreground="#EFE4FF">
            <TextBlock.Effect><DropShadowEffect Color="#B48CFF" BlurRadius="12" ShadowDepth="0" Opacity="0.95"/></TextBlock.Effect>
          </TextBlock>
          <TextBlock x:Name="Subtitle" FontFamily="$RuneFont" FontSize="10" Foreground="#8C7FB8" Margin="1,3,0,0"/>
        </StackPanel>
      </Grid>
      <TextBlock x:Name="Omen" FontFamily="$Serif" FontStyle="Italic" FontSize="10.5" Foreground="#D9C6FF"
                 TextWrapping="Wrap" TextAlignment="Center" Margin="0,0,0,4" Height="28" TextTrimming="WordEllipsis">
        <TextBlock.Effect><DropShadowEffect Color="#B48CFF" BlurRadius="10" ShadowDepth="0" Opacity="0.9"/></TextBlock.Effect>
      </TextBlock>
      </StackPanel>
      <StackPanel x:Name="CoreBlock" Width="256">
        <TextBlock x:Name="CoreHeader" Style="{StaticResource Section}" Visibility="Collapsed"/>
        <UniformGrid x:Name="CoreRow" Columns="2"/>
      </StackPanel>
      <StackPanel x:Name="GpuBlock" Width="256">
        <TextBlock x:Name="GpuHeader" Style="{StaticResource Section}"/>
        <UniformGrid x:Name="GpuRow" Columns="2"/>
      </StackPanel>
      <StackPanel x:Name="InfoBlock" Width="256">
      <TextBlock x:Name="SecTemp" Style="{StaticResource Section}"/>
      <WrapPanel x:Name="TempPanel"/>
      <TextBlock x:Name="SecDisk" Style="{StaticResource Section}"/>
      <Canvas x:Name="DiskSpark" Width="256" Height="28" HorizontalAlignment="Left"/>
      <Grid Margin="0,3,0,0">
        <TextBlock x:Name="DiskA" FontFamily="$Mono" FontSize="11" Foreground="#5FF2E0" HorizontalAlignment="Left"/>
        <TextBlock x:Name="DiskB" FontFamily="$Mono" FontSize="11" Foreground="#B79BFF" HorizontalAlignment="Right"/>
      </Grid>
      <TextBlock x:Name="SecNet" Style="{StaticResource Section}"/>
      <Canvas x:Name="NetSpark" Width="256" Height="28" HorizontalAlignment="Left"/>
      <Grid Margin="0,3,0,0">
        <TextBlock x:Name="NetA" FontFamily="$Mono" FontSize="11" Foreground="#5FF2E0" HorizontalAlignment="Left"/>
        <TextBlock x:Name="NetB" FontFamily="$Mono" FontSize="11" Foreground="#B79BFF" HorizontalAlignment="Right"/>
      </Grid>
      </StackPanel>
      <TextBlock x:Name="Status" FontFamily="$Serif" FontSize="9" Foreground="#625886" Margin="0,10,0,0"
                 HorizontalAlignment="Center" TextTrimming="CharacterEllipsis" Text="summoning the spirits&#x2026;"/>
    </Grid>
    <Canvas x:Name="Chaos" IsHitTestVisible="False"/>
  </Grid>
  </Grid>
  </Viewbox>
</Window>
"@

$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'Scaler', 'Frame', 'Root', 'Shell', 'Stars', 'Arcana', 'Embers', 'Chaos', 'Sigil', 'Title', 'Subtitle', 'Omen', 'CoreRow', 'GpuHeader', 'GpuRow',
               'Body', 'HeadBlock', 'CoreBlock', 'CoreHeader', 'GpuBlock', 'InfoBlock',
               'SecTemp', 'TempPanel', 'SecDisk', 'DiskSpark', 'DiskA', 'DiskB', 'SecNet', 'NetSpark', 'NetA', 'NetB', 'Status') { $ui[$n] = $win.FindName($n) }

# borderless but resizable from every edge
$chrome = New-Object System.Windows.Shell.WindowChrome
$chrome.CaptionHeight = 0
$chrome.ResizeBorderThickness = New-Object Windows.Thickness 10
$chrome.GlassFrameThickness = New-Object Windows.Thickness 0
$chrome.CornerRadius = New-Object Windows.CornerRadius 0
$chrome.UseAeroCaptionButtons = $false
[System.Windows.Shell.WindowChrome]::SetWindowChrome($win, $chrome)

# ---------------------------------------------------------------- visual helpers
function New-Color([string]$hex) { [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString($hex) }
function New-Brush([string]$hex) { New-Object Windows.Media.SolidColorBrush (New-Color $hex) }
function New-Glow([string]$hex, [double]$blur = 12, [double]$opacity = 0.9) {
    $e = New-Object Windows.Media.Effects.DropShadowEffect
    $e.Color = New-Color $hex; $e.BlurRadius = $blur; $e.ShadowDepth = 0; $e.Opacity = $opacity
    $e
}
function Get-HueColor([double]$h, [double]$s = 0.6, [double]$v = 1.0, [int]$a = 255) {
    $h = (($h % 360) + 360) % 360
    $c = $v * $s; $x = $c * (1 - [math]::Abs((($h / 60) % 2) - 1)); $m = $v - $c
    switch ([int][math]::Floor($h / 60)) {
        0 { $rr = $c; $gg = $x; $bb = 0 }  1 { $rr = $x; $gg = $c; $bb = 0 }  2 { $rr = 0; $gg = $c; $bb = $x }
        3 { $rr = 0; $gg = $x; $bb = $c }  4 { $rr = $x; $gg = 0; $bb = $c }  default { $rr = $c; $gg = 0; $bb = $x }
    }
    [Windows.Media.Color]::FromArgb([byte]$a, [byte](($rr + $m) * 255), [byte](($gg + $m) * 255), [byte](($bb + $m) * 255))
}
function New-Anim([double]$from, [double]$to, [double]$seconds) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation -ArgumentList $from, $to, (New-Object Windows.Duration ([TimeSpan]::FromSeconds($seconds)))
    [Windows.Media.Animation.Timeline]::SetDesiredFrameRate($a, [Nullable[int]]$script:Fps)
    $a
}
function Start-Spin($el, [double]$seconds, [bool]$reverse = $false) {
    $rt = New-Object Windows.Media.RotateTransform
    $el.RenderTransformOrigin = New-Object Windows.Point 0.5, 0.5
    $el.RenderTransform = $rt
    $a = if ($reverse) { New-Anim 360 0 $seconds } else { New-Anim 0 360 $seconds }
    $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $rt.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $a)
}
function Start-Pulse($el, [double]$from, [double]$to, [double]$seconds, [double]$delay = 0) {
    $a = New-Anim $from $to $seconds
    $a.AutoReverse = $true
    $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $a.BeginTime = [TimeSpan]::FromSeconds($delay)
    $a.EasingFunction = New-Object Windows.Media.Animation.SineEase
    $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $a)
}

# registries used by Set-Mysticism
$script:Spinners = New-Object System.Collections.ArrayList   # @{El; Secs; Rev; Min}
$script:Labeled  = New-Object System.Collections.ArrayList   # @{El; T = text per level (last entry repeats)}
function Register-Spin($el, [double]$secs, [bool]$rev, [int]$min) { [void]$script:Spinners.Add(@{ El = $el; Secs = $secs; Rev = $rev; Min = $min }) }
function Register-Label($el, [string[]]$texts) { $el.Text = $texts[[math]::Min(2, $texts.Count - 1)]; [void]$script:Labeled.Add(@{ El = $el; T = $texts }) }

# load colour: teal (calm) -> violet -> magenta -> crimson (strained)
$script:Stops = @(
    @{ P = 0;   C = (New-Color '#5FF2E0') },
    @{ P = 50;  C = (New-Color '#9D7BFF') },
    @{ P = 80;  C = (New-Color '#FF6AC1') },
    @{ P = 100; C = (New-Color '#FF4560') }
)
function Get-LoadColor([double]$p) {
    $p = [math]::Max(0, [math]::Min(100, $p))
    for ($i = 1; $i -lt $script:Stops.Count; $i++) {
        $a = $script:Stops[$i - 1]; $b = $script:Stops[$i]
        if ($p -le $b.P) {
            $t = ($p - $a.P) / ($b.P - $a.P)
            return [Windows.Media.Color]::FromRgb([byte]($a.C.R + ($b.C.R - $a.C.R) * $t),
                                                 [byte]($a.C.G + ($b.C.G - $a.C.G) * $t),
                                                 [byte]($a.C.B + ($b.C.B - $a.C.B) * $t))
        }
    }
    $script:Stops[-1].C
}
function Get-TempColor([double]$c) { Get-LoadColor (($c - 35) / (90 - 35) * 100) }

$Inv = [Globalization.CultureInfo]::InvariantCulture
function Get-ArcGeometry([double]$c, [double]$r, [double]$pct) {
    $pct = [math]::Max(0, [math]::Min(99.95, $pct))
    if ($pct -lt 0.3) { return [Windows.Media.Geometry]::Empty }
    $ang = $pct / 100 * 2 * [math]::PI
    $x = $c + $r * [math]::Sin($ang); $y = $c - $r * [math]::Cos($ang)
    $large = if ($pct -gt 50) { 1 } else { 0 }
    [Windows.Media.Geometry]::Parse([string]::Format($Inv, 'M {0},{1} A {2},{2} 0 {3} 1 {4},{5}', $c, ($c - $r), $r, $large, $x, $y))
}

function New-Text([string]$text, [string]$font, [double]$size, [string]$color) {
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $text; $t.FontFamily = $font; $t.FontSize = $size; $t.Foreground = New-Brush $color
    $t
}
function Add-RuneRing($canvas, [double]$c, [double]$radius, [int]$count, [double]$fontSize, [string]$color, [int]$offset = 0) {
    for ($i = 0; $i -lt $count; $i++) {
        $tb = New-Text ([string]$Runes[($i + $offset) % $Runes.Length]) $RuneFont $fontSize $color
        $a = $i / $count * 2 * [math]::PI
        [Windows.Controls.Canvas]::SetLeft($tb, $c + $radius * [math]::Sin($a) - $fontSize * 0.42)
        [Windows.Controls.Canvas]::SetTop($tb,  $c - $radius * [math]::Cos($a) - $fontSize * 0.8)
        [void]$canvas.Children.Add($tb)
    }
}

# A gauge: dotted outer ring, rotating rune circle, glowing arc, orbiting motes, value in the centre.
$script:Gauges = New-Object System.Collections.ArrayList
function New-Gauge([string[]]$Labels, [double]$Size = 116, [int]$RuneOffset = 0) {
    $c = $Size / 2; $r = $c - 9; $rr = $r - 13
    $root = New-Object Windows.Controls.StackPanel
    $root.HorizontalAlignment = 'Center'; $root.Margin = New-Object Windows.Thickness 0, 2, 0, 2

    $grid = New-Object Windows.Controls.Grid
    $grid.Width = $Size; $grid.Height = $Size
    # wobble transforms for the whimsical levels
    $scaleT = New-Object Windows.Media.ScaleTransform; $rotT = New-Object Windows.Media.RotateTransform; $transT = New-Object Windows.Media.TranslateTransform
    $tg = New-Object Windows.Media.TransformGroup
    $tg.Children.Add($scaleT); $tg.Children.Add($rotT); $tg.Children.Add($transT)
    $grid.RenderTransformOrigin = New-Object Windows.Point 0.5, 0.5
    $grid.RenderTransform = $tg

    # ---- form 0: the ring (everything that makes up the classic gauge)
    $ring = New-Object Windows.Controls.Grid
    $ring.Width = $Size; $ring.Height = $Size

    $outer = New-Object Windows.Shapes.Ellipse
    $outer.Width = $Size - 2; $outer.Height = $Size - 2
    $outer.Stroke = New-Brush '#70B48CFF'; $outer.StrokeThickness = 1
    $outer.StrokeDashArray = New-Object Windows.Media.DoubleCollection (,[double[]](1, 5))
    Register-Spin $outer 60 $false 2
    [void]$ring.Children.Add($outer)

    $track = New-Object Windows.Shapes.Ellipse
    $track.Width = 2 * $r; $track.Height = 2 * $r
    $track.Stroke = New-Brush '#1CFFFFFF'; $track.StrokeThickness = 6
    [void]$ring.Children.Add($track)

    $runeCanvas = New-Object Windows.Controls.Canvas
    $runeCanvas.Width = $Size; $runeCanvas.Height = $Size
    Add-RuneRing $runeCanvas $c $rr 12 ([math]::Max(7, $Size / 14.5)) '#58B48CFF' $RuneOffset
    Register-Spin $runeCanvas 120 $true 2
    [void]$ring.Children.Add($runeCanvas)

    $brush = New-Object Windows.Media.SolidColorBrush (Get-LoadColor 0)
    $dim = New-Brush '#24FFFFFF'
    $glow = New-Glow '#5FF2E0' 14 0.95
    $arc = New-Object Windows.Shapes.Path
    $arc.Width = $Size; $arc.Height = $Size
    $arc.Stroke = $brush; $arc.StrokeThickness = 6
    $arc.StrokeStartLineCap = 'Round'; $arc.StrokeEndLineCap = 'Round'
    $arc.Effect = $glow
    [void]$ring.Children.Add($arc)

    # Eldritch+: two motes circle the gauge, faster the harder the part works
    $motes = New-Object Windows.Controls.Canvas
    $motes.Width = $Size; $motes.Height = $Size; $motes.IsHitTestVisible = $false
    $m1 = New-Object Windows.Shapes.Ellipse; $m1.Width = 5; $m1.Height = 5; $m1.Fill = New-Brush '#FFF8F2FF'
    $moteGlow = New-Glow '#5FF2E0' 10 1; $m1.Effect = $moteGlow
    $m2 = New-Object Windows.Shapes.Ellipse; $m2.Width = 3; $m2.Height = 3; $m2.Fill = New-Brush '#FFD7B8FF'
    $m2.Effect = New-Glow '#B48CFF' 6 1
    [void]$motes.Children.Add($m1); [void]$motes.Children.Add($m2)
    [void]$ring.Children.Add($motes)

    # ---- abstract forms: 1 bar chart of recent history, 2 pie, 3 liquid orb, 4 sunburst
    $mkCanvas = { $cv = New-Object Windows.Controls.Canvas; $cv.Width = $Size; $cv.Height = $Size; $cv.Opacity = 0; $cv }
    $bars = & $mkCanvas
    $nb = 14; $bw = ($r * 1.6) / $nb; $bx0 = $c - $r * 0.8; $bBase = $c + $r * 0.66
    $bl = New-Object Windows.Shapes.Line; $bl.X1 = $bx0 - 2; $bl.X2 = $bx0 + $r * 1.6 + 2; $bl.Y1 = $bBase + 1; $bl.Y2 = $bBase + 1
    $bl.Stroke = $dim; $bl.StrokeThickness = 1; [void]$bars.Children.Add($bl)
    $barRects = @(for ($k = 0; $k -lt $nb; $k++) {
        $rc = New-Object Windows.Shapes.Rectangle
        $rc.Width = [math]::Max(1, $bw - 1.4); $rc.Height = 1; $rc.Fill = $brush; $rc.RadiusX = 1; $rc.RadiusY = 1
        $rc.Opacity = 0.3 + 0.7 * $k / ($nb - 1)
        [Windows.Controls.Canvas]::SetLeft($rc, $bx0 + $k * $bw); [Windows.Controls.Canvas]::SetTop($rc, $bBase - 1)
        [void]$bars.Children.Add($rc); $rc
    })

    $pieC = & $mkCanvas
    $pieRim = New-Object Windows.Shapes.Ellipse; $pieRim.Width = 2 * $r; $pieRim.Height = 2 * $r; $pieRim.Stroke = $brush; $pieRim.StrokeThickness = 1.5; $pieRim.Opacity = 0.6
    [Windows.Controls.Canvas]::SetLeft($pieRim, $c - $r); [Windows.Controls.Canvas]::SetTop($pieRim, $c - $r)
    $pie = New-Object Windows.Shapes.Path; $pie.Fill = $brush; $pie.Opacity = 0.5
    [void]$pieC.Children.Add($pieRim); [void]$pieC.Children.Add($pie)

    $orbC = & $mkCanvas
    $ro = $r - 2
    $orbFill = New-Object Windows.Shapes.Path; $orbFill.Fill = $brush; $orbFill.Opacity = 0.5
    $orbFill.Clip = New-Object Windows.Media.EllipseGeometry -ArgumentList (New-Object Windows.Point $c, $c), ([double]$ro), ([double]$ro)
    $orbRim = New-Object Windows.Shapes.Ellipse; $orbRim.Width = 2 * $ro; $orbRim.Height = 2 * $ro; $orbRim.Stroke = $brush; $orbRim.StrokeThickness = 2
    [Windows.Controls.Canvas]::SetLeft($orbRim, $c - $ro); [Windows.Controls.Canvas]::SetTop($orbRim, $c - $ro)
    $shine = New-Object Windows.Shapes.Ellipse; $shine.Width = $ro * 0.5; $shine.Height = $ro * 0.3; $shine.Fill = New-Brush '#40FFFFFF'
    [Windows.Controls.Canvas]::SetLeft($shine, $c - $ro * 0.6); [Windows.Controls.Canvas]::SetTop($shine, $c - $ro * 0.75)
    foreach ($el in $orbFill, $orbRim, $shine) { [void]$orbC.Children.Add($el) }

    $sunC = & $mkCanvas
    $sunLines = @(for ($k = 0; $k -lt 24; $k++) {
        $a = $k / 24 * 2 * [math]::PI
        $ln = New-Object Windows.Shapes.Line
        $ln.X1 = $c + $r * 0.66 * [math]::Sin($a); $ln.Y1 = $c - $r * 0.66 * [math]::Cos($a)
        $ln.X2 = $c + $r * 1.0 * [math]::Sin($a);  $ln.Y2 = $c - $r * 1.0 * [math]::Cos($a)
        $ln.Stroke = $dim; $ln.StrokeThickness = 3.2; $ln.StrokeStartLineCap = 'Round'; $ln.StrokeEndLineCap = 'Round'
        [void]$sunC.Children.Add($ln); $ln
    })

    # every form sits in the same box; morphing cross-fades, scales and spins between them
    $layers = @($ring, $bars, $pieC, $orbC, $sunC)
    $altGlows = @()
    $layerScale = @(); $layerRot = @()
    foreach ($ly in $layers) {
        $st = New-Object Windows.Media.ScaleTransform; $rtf = New-Object Windows.Media.RotateTransform
        $grp = New-Object Windows.Media.TransformGroup; $grp.Children.Add($st); $grp.Children.Add($rtf)
        $ly.RenderTransformOrigin = New-Object Windows.Point 0.5, 0.5; $ly.RenderTransform = $grp
        $layerScale += $st; $layerRot += $rtf
        if ($ly -ne $ring) { $ag = New-Glow '#5FF2E0' 10 0.9; $ly.Effect = $ag; $altGlows += $ag }
        [void]$grid.Children.Add($ly)
    }

    $center = New-Object Windows.Controls.StackPanel
    $center.VerticalAlignment = 'Center'; $center.HorizontalAlignment = 'Center'
    $value = New-Text '—' $Mono ([math]::Round($Size / 5.6)) '#F5EEFF'
    $value.HorizontalAlignment = 'Center'
    $valueGlow = New-Glow '#B48CFF' 10 0.8
    $value.Effect = $valueGlow
    $sub = New-Text '' $Mono ([math]::Max(8, $Size / 13)) '#A398CC'
    $sub.HorizontalAlignment = 'Center'
    [void]$center.Children.Add($value); [void]$center.Children.Add($sub)
    [void]$grid.Children.Add($center)

    [void]$root.Children.Add($grid)
    $lbl = New-Text '' $Serif 10 '#CDBDF7'
    $lbl.HorizontalAlignment = 'Center'; $lbl.TextTrimming = 'CharacterEllipsis'
    $lbl.MaxWidth = $Size + 10; $lbl.Margin = New-Object Windows.Thickness 0, 3, 0, 0
    Register-Label $lbl $Labels
    [void]$root.Children.Add($lbl)

    $obj = [pscustomobject]@{ Root = $root; Grid = $grid; Arc = $arc; Brush = $brush; Glow = $glow; Value = $value; ValueGlow = $valueGlow; Sub = $sub
                              Label = $lbl; Outer = $outer; Runes = $runeCanvas; Motes = $motes; Mote1 = $m1; Mote2 = $m2; MoteGlow = $moteGlow
                              ScaleT = $scaleT; RotT = $rotT; TransT = $transT; Phase = [double]($script:Gauges.Count * 1.7)
                              Layers = $layers; LayerScale = $layerScale; LayerRot = $layerRot; AltGlows = $altGlows; Form = 0; NextMorph = 0.0
                              BarRects = $barRects; BarBase = $bBase; BarMax = $r * 1.3; Pie = $pie; OrbFill = $orbFill; RO = $ro
                              SunLines = $sunLines; Lit = -1; Dim = $dim; Hist = (New-Object System.Collections.Generic.List[double])
                              C = $c; R = $r; RR = $rr; A1 = [double](Get-Random -Maximum 360); A2 = [double](Get-Random -Maximum 360)
                              Disp = 0.0; Target = 0.0; HasValue = $false }
    [void]$script:Gauges.Add($obj)
    $obj
}
function Update-GaugeVisual($gauge) {
    $gauge.Arc.Data = Get-ArcGeometry $gauge.C $gauge.R $gauge.Disp
    $col = Get-LoadColor $gauge.Disp
    $gauge.Brush.Color = $col; $gauge.Glow.Color = $col
    $gauge.Value.Text = if ($gauge.HasValue) { '{0:0}%' -f $gauge.Disp } else { '—' }
}

# ---- abstract mode: morphing between forms
$FormNames = @('ring', 'bars', 'pie', 'orb', 'sunburst')
function Get-PieGeometry([double]$c, [double]$r, [double]$pct) {
    $pct = [math]::Max(0, [math]::Min(99.95, $pct))
    if ($pct -lt 0.3) { return [Windows.Media.Geometry]::Empty }
    $ang = $pct / 100 * 2 * [math]::PI
    $x = $c + $r * [math]::Sin($ang); $y = $c - $r * [math]::Cos($ang)
    $large = if ($pct -gt 50) { 1 } else { 0 }
    [Windows.Media.Geometry]::Parse([string]::Format($Inv, 'M {0},{0} L {0},{1} A {2},{2} 0 {3} 1 {4},{5} Z', $c, ($c - $r), $r, $large, $x, $y))
}
function Set-Form($gauge, [int]$form, [bool]$instant = $false) {
    if ($gauge.Form -eq $form) { return }
    $old = $gauge.Form; $gauge.Form = $form
    $dur = if ($instant) { 0.01 } else { 1.1 }
    $ease = New-Object Windows.Media.Animation.CubicEase; $ease.EasingMode = 'EaseOut'
    $op = [Windows.UIElement]::OpacityProperty
    $sx = [Windows.Media.ScaleTransform]::ScaleXProperty; $sy = [Windows.Media.ScaleTransform]::ScaleYProperty
    $ang = [Windows.Media.RotateTransform]::AngleProperty
    for ($k = 0; $k -lt $gauge.Layers.Count; $k++) {
        $ly = $gauge.Layers[$k]; $st = $gauge.LayerScale[$k]; $rt = $gauge.LayerRot[$k]
        if ($k -eq $form) {          # incoming: grows out of a spin
            $a = New-Anim $ly.Opacity 1 $dur; $ly.BeginAnimation($op, $a)
            $s = New-Anim 0.35 1 $dur; $s.EasingFunction = $ease; $st.BeginAnimation($sx, $s); $st.BeginAnimation($sy, $s)
            $r = New-Anim -120 0 $dur; $r.EasingFunction = $ease; $rt.BeginAnimation($ang, $r)
        } elseif ($k -eq $old -or $ly.Opacity -gt 0) {   # outgoing: swells and spins away
            $a = New-Anim $ly.Opacity 0 ($dur * 0.8); $ly.BeginAnimation($op, $a)
            $s = New-Anim 1 1.4 $dur; $st.BeginAnimation($sx, $s); $st.BeginAnimation($sy, $s)
            $r = New-Anim 0 90 $dur; $rt.BeginAnimation($ang, $r)
        }
    }
}
function Update-Bars($gauge) {
    $n = $gauge.BarRects.Count; $h = $gauge.Hist; $cnt = $h.Count
    for ($k = 0; $k -lt $n; $k++) {
        $idx = $cnt - $n + $k
        $v = if ($idx -ge 0) { [math]::Max(0, [math]::Min(100, $h[$idx])) } else { 0 }
        $bh = [math]::Max(1.5, $v / 100 * $gauge.BarMax)
        $gauge.BarRects[$k].Height = $bh
        [Windows.Controls.Canvas]::SetTop($gauge.BarRects[$k], $gauge.BarBase - $bh)
    }
}
function Push-History($gauge, [double]$v) {
    $gauge.Hist.Add($v)
    while ($gauge.Hist.Count -gt $gauge.BarRects.Count) { $gauge.Hist.RemoveAt(0) }
    Update-Bars $gauge
}
function Update-AltForms($gauge, [double]$t) {
    $p = [math]::Max(0, [math]::Min(100, $gauge.Disp)); $c = $gauge.C
    if ($gauge.Form -eq 2 -or $gauge.Layers[2].Opacity -gt 0) { $gauge.Pie.Data = Get-PieGeometry $c $gauge.R $p }
    if ($gauge.Form -eq 3 -or $gauge.Layers[3].Opacity -gt 0) {
        $ro = $gauge.RO; $y0 = $c + $ro - 2 * $ro * $p / 100
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append([string]::Format($Inv, 'M {0:0.0},{1:0.0}', ($c - $ro), ($c + $ro)))
        for ($k = 0; $k -le 12; $k++) {
            $x = $c - $ro + $k * $ro / 6
            [void]$sb.Append([string]::Format($Inv, ' L {0:0.0},{1:0.0}', $x, ($y0 + 2.6 * [math]::Sin($x * 0.11 + $t * 3.2))))
        }
        [void]$sb.Append([string]::Format($Inv, ' L {0:0.0},{1:0.0} Z', ($c + $ro), ($c + $ro)))
        $gauge.OrbFill.Data = [Windows.Media.Geometry]::Parse($sb.ToString())
    }
    $lit = [int][math]::Round($p / 100 * $gauge.SunLines.Count)
    if ($lit -ne $gauge.Lit) {
        for ($k = 0; $k -lt $gauge.SunLines.Count; $k++) { $gauge.SunLines[$k].Stroke = if ($k -lt $lit) { $gauge.Brush } else { $gauge.Dim } }
        $gauge.Lit = $lit
    }
    foreach ($ag in $gauge.AltGlows) { $ag.Color = $gauge.Brush.Color }
}

# Sparkline: two glowing traces with a soft fill (sqrt scale so small flows still show)
function New-Spark($canvas) {
    $mk = {
        param($hex, $fillHex)
        $line = New-Object Windows.Shapes.Polyline
        $line.Stroke = New-Brush $hex; $line.StrokeThickness = 1.4
        $line.StrokeLineJoin = 'Round'
        $gl = New-Glow $hex 6 0.9; $line.Effect = $gl
        $fill = New-Object Windows.Shapes.Polygon
        $fill.Fill = New-Brush $fillHex
        [void]$canvas.Children.Add($fill); [void]$canvas.Children.Add($line)
        @($line, $fill, $gl)
    }
    $base = New-Object Windows.Shapes.Line
    $base.X1 = 0; $base.X2 = $canvas.Width; $base.Y1 = $canvas.Height - 0.5; $base.Y2 = $canvas.Height - 0.5
    $base.Stroke = New-Brush '#22B48CFF'; $base.StrokeThickness = 1
    [void]$canvas.Children.Add($base)
    $a = & $mk '#5FF2E0' '#185FF2E0'
    $b = & $mk '#B79BFF' '#18B79BFF'
    [pscustomobject]@{ Canvas = $canvas; LineA = $a[0]; FillA = $a[1]; GlowA = $a[2]; LineB = $b[0]; FillB = $b[1]; GlowB = $b[2]
                       A = (New-Object System.Collections.Generic.List[double]); B = (New-Object System.Collections.Generic.List[double]); N = 60 }
}
function Update-Spark($sp, [double]$va, [double]$vb) {
    $sp.A.Add($va); $sp.B.Add($vb)
    while ($sp.A.Count -gt $sp.N) { $sp.A.RemoveAt(0); $sp.B.RemoveAt(0) }
    $max = 64KB
    foreach ($v in $sp.A) { if ($v -gt $max) { $max = $v } }
    foreach ($v in $sp.B) { if ($v -gt $max) { $max = $v } }
    $w = $sp.Canvas.Width; $h = $sp.Canvas.Height; $step = $w / ($sp.N - 1); $cnt = $sp.A.Count
    foreach ($set in @(@($sp.LineA, $sp.FillA, $sp.A), @($sp.LineB, $sp.FillB, $sp.B))) {
        $pts = New-Object Windows.Media.PointCollection
        $data = $set[2]
        for ($i = 0; $i -lt $cnt; $i++) {
            $x = $w - ($cnt - 1 - $i) * $step
            $y = $h - 1 - [math]::Sqrt([math]::Max(0, $data[$i]) / $max) * ($h - 4)
            $pts.Add((New-Object Windows.Point $x, $y))
        }
        $set[0].Points = $pts
        $fp = $pts.Clone()
        if ($cnt) { $fp.Add((New-Object Windows.Point $w, $h)); $fp.Add((New-Object Windows.Point ($w - ($cnt - 1) * $step), $h)) }
        $set[1].Points = $fp
    }
}

function Format-Rate([double]$b) {
    if ($b -ge 1GB) { '{0:0.0} GB/s' -f ($b / 1GB) }
    elseif ($b -ge 1MB) { '{0:0.0} MB/s' -f ($b / 1MB) }
    elseif ($b -ge 1KB) { '{0:0} KB/s' -f ($b / 1KB) }
    else { '{0:0} B/s' -f $b }
}
function Format-GB($bytes) { if ($null -eq $bytes) { '?' } else { '{0:0.#}' -f ($bytes / 1GB) } }
function Get-ShortGpuName([string]$n) {
    ($n -replace '\(R\)|\(TM\)', '' -replace '^(NVIDIA\s+)?(GeForce\s+)?', '' -replace '^AMD\s+', '' -replace '^Intel\s+', '' -replace '\s+', ' ').Trim()
}

# ---------------------------------------------------------------- build the layout
$cn = $env:COMPUTERNAME
Register-Label $ui.Title @('S Y S T E M   M O N I T O R', 'A R C A N E   M O N I T O R', 'A R C A N E   M O N I T O R', 'A R C A N E   O R A C L E',
                           'W H I M S Y   O R A C L E', '~ W I L D   M A G I C ~')
Register-Label $ui.Subtitle @($cn, "ᛟ  $cn  ᛟ", "ᛟ  $cn  ᛟ", "ᛟ ᚨ  $cn  ᚨ ᛟ", "✿  $cn  ✿", "✺ ✹ ★  $cn  ★ ✹ ✺")
Register-Label $ui.CoreHeader @('CPU & Memory', '✧  MIND & WELL  ·  cpu, memory', '✧  MIND & WELL  ·  cpu, memory', '✧  THE MIND AND THE WELL',
                                '☾  DREAMS AND WISHES', '★  BRAIN JUICE  ★')
Register-Label $ui.SecTemp @('Temperature', '✧  EMBERS  ·  temperature', '✧  EMBERS  ·  temperature', '✧  EMBERS OF THE FORGE',
                             '☾  FAERIE EMBERS  ·  temperature', '★  HOT HOT HOT  ★  temperature')
Register-Label $ui.SecDisk @('Disk', '✧  FLUX  ·  disk', '✧  FLUX  ·  disk', '✧  FLUX OF THE STONES',
                             '☾  RIVER OF STONES  ·  disk', '★  ROCK TORNADO  ★  disk')
Register-Label $ui.SecNet  @('Network', '✧  ETHER  ·  network', '✧  ETHER  ·  network', '✧  WHISPERS OF THE ETHER',
                             '☾  PIXIE WHISPERS  ·  network', '★  ETHER STORM  ★  network')

$sigilRing = New-Object Windows.Shapes.Ellipse
$sigilRing.Width = 38; $sigilRing.Height = 38; $sigilRing.Stroke = New-Brush '#B0D7B8FF'; $sigilRing.StrokeThickness = 1.2
$sigilRing.StrokeDashArray = New-Object Windows.Media.DoubleCollection (,[double[]](3, 2, 1, 2))
Register-Spin $sigilRing 24 $false 2
$sigilInner = New-Object Windows.Shapes.Ellipse
$sigilInner.Width = 26; $sigilInner.Height = 26; $sigilInner.Stroke = New-Brush '#805FF2E0'; $sigilInner.StrokeThickness = 1
$sigilStar = New-Text ([string][char]0x2726) 'Segoe UI Symbol' 15 '#F2E8FF'
$sigilStar.HorizontalAlignment = 'Center'; $sigilStar.VerticalAlignment = 'Center'
$sigilStar.Effect = New-Glow '#C9A2FF' 14 1
Register-Spin $sigilStar 40 $true 4
foreach ($el in $sigilRing, $sigilInner, $sigilStar) { [void]$ui.Sigil.Children.Add($el) }

# Eldritch+: a great hexagram seal turning slowly behind the gauges
$ac = 135
foreach ($spec in @(@(128, 1.0, $null), @(112, 0.8, (,[double[]](2, 4))), @(62, 0.8, $null))) {
    $el = New-Object Windows.Shapes.Ellipse
    $el.Width = 2 * $spec[0]; $el.Height = 2 * $spec[0]; $el.Stroke = New-Brush '#FFC9A2FF'; $el.StrokeThickness = $spec[1]
    if ($spec[2]) { $el.StrokeDashArray = New-Object Windows.Media.DoubleCollection $spec[2] }
    [Windows.Controls.Canvas]::SetLeft($el, $ac - $spec[0]); [Windows.Controls.Canvas]::SetTop($el, $ac - $spec[0])
    [void]$ui.Arcana.Children.Add($el)
}
foreach ($startDeg in 0, 180) {
    $tri = New-Object Windows.Shapes.Polygon
    $tri.Stroke = New-Brush '#FFC9A2FF'; $tri.StrokeThickness = 1
    $pc = New-Object Windows.Media.PointCollection
    foreach ($k in 0, 1, 2) {
        $a = ($startDeg + $k * 120) * [math]::PI / 180
        $pc.Add((New-Object Windows.Point ($ac + 112 * [math]::Sin($a)), ($ac - 112 * [math]::Cos($a))))
    }
    $tri.Points = $pc
    [void]$ui.Arcana.Children.Add($tri)
}
Add-RuneRing $ui.Arcana $ac 120 24 9 '#FFE6D8FF'
Register-Spin $ui.Arcana 240 $false 3

$ui.Shell.BorderBrush.RelativeTransform = New-Object Windows.Media.RotateTransform -Property @{ CenterX = 0.5; CenterY = 0.5 }
$script:OrigBorder = @($ui.Shell.BorderBrush.GradientStops | ForEach-Object { $_.Color })
$script:OrigBg     = $ui.Shell.Background.GradientStops[0].Color
$script:OrigShell  = $ui.Shell.Effect.Color

$Dials = @{}
$Dials.Cpu = New-Gauge @('CPU', 'MIND  ·  cpu', 'MIND  ·  cpu', 'THE MIND', 'THE DREAMING MIND', 'MIND!!') 116 0
$Dials.Mem = New-Gauge @('Memory', 'WELL  ·  memory', 'WELL  ·  memory', 'THE WELL', 'THE WISHING WELL', 'WELL!!') 116 6
[void]$ui.CoreRow.Children.Add($Dials.Cpu.Root)
[void]$ui.CoreRow.Children.Add($Dials.Mem.Root)

$gpuCount = [math]::Max(1, @($Gpus).Count)
$eyes = if ($gpuCount -eq 2) { 'THE TWIN EYES' } elseif ($gpuCount -gt 2) { 'THE MANY EYES' } else { 'THE EYE' }
Register-Label $ui.GpuHeader @($(if ($gpuCount -gt 1) { 'GPUs' } else { 'GPU' }), "✧  $eyes  ·  gpu", "✧  $eyes  ·  gpu", "✧  $eyes OF SEEING",
                               "☾  $eyes, TWINKLING", "★  ALL-SEEING EYES  ★")
$ui.GpuRow.Columns = [math]::Min(3, $gpuCount)
$gpuSize = if ($gpuCount -le 2) { 116 } else { 80 }
$Dials.Gpu = @()
for ($i = 0; $i -lt $gpuCount; $i++) {
    $name = if (@($Gpus).Count -gt $i) { Get-ShortGpuName $Gpus[$i].Name } else { "GPU $i" }
    $gg = New-Gauge @($name) $gpuSize (3 + $i * 5)
    if ($Gpus.Count -gt $i) { $gg.Label.ToolTip = $Gpus[$i].Name }
    [void]$ui.GpuRow.Children.Add($gg.Root)
    $Dials.Gpu += $gg
}

# temperature chips
$script:AllChips = New-Object System.Collections.ArrayList
function New-Chip([string[]]$labels) {
    $b = New-Object Windows.Controls.Border
    $b.CornerRadius = New-Object Windows.CornerRadius 9
    $b.Background = New-Brush '#16FFFFFF'; $b.BorderBrush = New-Brush '#33B48CFF'; $b.BorderThickness = New-Object Windows.Thickness 1
    $b.Padding = New-Object Windows.Thickness 8, 2, 8, 3; $b.Margin = New-Object Windows.Thickness 0, 0, 6, 5
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
    $l = New-Text '' $Serif 10 '#9E93C8'; $l.VerticalAlignment = 'Center'
    Register-Label $l @($labels | ForEach-Object { "$_ " })
    $v = New-Text '—' $Mono 11.5 '#F5EEFF'; $v.VerticalAlignment = 'Center'
    $brush = New-Brush '#5FF2E0'; $v.Foreground = $brush
    $glow = New-Glow '#5FF2E0' 8 0.8; $v.Effect = $glow
    [void]$sp.Children.Add($l); [void]$sp.Children.Add($v); $b.Child = $sp
    [void]$ui.TempPanel.Children.Add($b)
    $chip = [pscustomobject]@{ Border = $b; Value = $v; Brush = $brush; Glow = $glow }
    [void]$script:AllChips.Add($chip)
    $chip
}
$Chips = @{ Cpu = New-Chip @('cpu', 'mind', 'mind', 'mind'); Gpu = @() }
for ($i = 0; $i -lt $gpuCount; $i++) { $n = $i + 1; $Chips.Gpu += New-Chip @("gpu $n", "eye $n", "eye $n", "eye $n") }
$Chips.Zone = New-Chip @('board', 'zone', 'zone', 'zone')
$Chips.Zone.Border.Visibility = 'Collapsed'
function Set-Chip($chip, $temp, [string]$source, [string]$prefix = '') {
    if ($null -eq $temp) { $chip.Value.Text = '—'; $chip.Border.ToolTip = 'no sensor reading: Windows has no built-in CPU temperature. Run LibreHardwareMonitor with its web server on (see README).'; return }
    $chip.Value.Text = ('{0}{1:0}°' -f $prefix, $temp)
    $col = Get-TempColor $temp
    $chip.Brush.Color = $col; $chip.Glow.Color = $col
    $chip.Border.ToolTip = "source: $source"
}

$Spark = @{ Disk = (New-Spark $ui.DiskSpark); Net = (New-Spark $ui.NetSpark) }

# Wild Magic: these text elements cycle through the rainbow
$script:Rainbow = New-Object Windows.Media.SolidColorBrush (New-Color '#FFFFFF')
$script:RainbowTargets = @(foreach ($el in @($ui.Title, $ui.Omen, $ui.CoreHeader, $ui.GpuHeader, $ui.SecTemp, $ui.SecDisk, $ui.SecNet) + @($script:Gauges | ForEach-Object { $_.Label })) {
    @{ El = $el; Orig = $el.Foreground }
})

# star field behind everything (and clipping for the particle layers)
$script:StarsW = 0.0
$ui.Stars.Add_SizeChanged({
    $w = $ui.Stars.ActualWidth; $h = $ui.Stars.ActualHeight
    foreach ($cv in $ui.Stars, $ui.Embers, $ui.Chaos) {
        $cv.Clip = New-Object Windows.Media.RectangleGeometry -ArgumentList (New-Object Windows.Rect 0, 0, $w, $h), ([double]20), ([double]20)
    }
    if ($w -lt 50 -or [math]::Abs($w - $script:StarsW) -lt 40) { return }   # (re)scatter when the layout changes shape
    $script:StarsW = $w
    $ui.Stars.Children.Clear()
    $rnd = New-Object Random
    for ($i = 0; $i -lt [int](30 * $w / 290); $i++) {
        $s = New-Object Windows.Shapes.Ellipse
        $d = 0.8 + $rnd.NextDouble() * 1.8
        $s.Width = $d; $s.Height = $d
        $s.Fill = New-Brush $(if ($rnd.Next(3) -eq 0) { '#FF7FF5E8' } else { '#FFE6D8FF' })
        [Windows.Controls.Canvas]::SetLeft($s, $rnd.NextDouble() * $w)
        [Windows.Controls.Canvas]::SetTop($s, $rnd.NextDouble() * $h)
        $s.Opacity = 0.1
        [void]$ui.Stars.Children.Add($s)
        Start-Pulse $s 0.05 (0.4 + $rnd.NextDouble() * 0.5) (1.5 + $rnd.NextDouble() * 3.5) ($rnd.NextDouble() * 3)
    }
})

# ---------------------------------------------------------------- per-frame effects engine (Eldritch and up)
# Everything that moves every frame (motes, breathing glows, wobble, rainbow, particles) runs here
# in compiled C#, driven by CompositionTarget.Rendering, so motion is synced to the screen's
# redraws instead of a PowerShell timer. It's only hooked at Eldritch and above, so the lower
# levels don't force continuous redraws.
$FxSource = @'
using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;

public class FxGauge {
    public FrameworkElement Grid; public ScaleTransform ScaleT; public RotateTransform RotT; public TranslateTransform TransT;
    public UIElement Mote1, Mote2; public DropShadowEffect MoteGlow, Glow; public SolidColorBrush Brush;
    public double C, R, RR, Phase, A1, A2, Disp;
}

public static class ArcaneFx {
    class P {
        public int Kind; public FrameworkElement El; public Canvas Cv; public RotateTransform RT;
        public double X, Y, Vx, Vy, Life, Span, MaxOp, Vr, Rot, Sway, Ph, R0, R1;
    }
    public static List<FxGauge> Gauges = new List<FxGauge>();
    public static Canvas Embers, Chaos;
    public static SolidColorBrush Rainbow;
    public static GradientStopCollection BorderStops; public static GradientStop BgStop; public static DropShadowEffect ShellGlow;
    public static string Runes = "", FeySet = "", WildSet = "";
    public static FontFamily GlyphFont;
    public static int Level;
    public static double Fps;                 // measured redraw rate (only while hooked, i.e. Eldritch and up)
    public static bool ParticleGlow = false;  // per-particle blur is very expensive in a transparent window

    static double fpsT = -1; static int frames;
    static Color[] origBorder; static Color origBg, origShell;
    static readonly List<P> ps = new List<P>();
    static readonly Random rnd = new Random();
    static double lastT = -1, nGlyph, nStreak, nRipple, nBurst, glyphAcc;
    static bool inited, hooked;

    static double Rd() { return rnd.NextDouble(); }

    public static void Init() {
        if (inited) return; inited = true;
        origBorder = new Color[BorderStops.Count];
        for (int i = 0; i < BorderStops.Count; i++) origBorder[i] = BorderStops[i].Color;
        origBg = BgStop.Color; origShell = ShellGlow.Color;
    }

    public static void SetLevel(int lvl) {
        Init();
        Level = lvl; Clear();
        nGlyph = nStreak = nRipple = nBurst = 0; glyphAcc = 0; lastT = -1;
        for (int i = 0; i < BorderStops.Count; i++) BorderStops[i].Color = origBorder[i];
        BgStop.Color = origBg; ShellGlow.Color = origShell;
        foreach (var g in Gauges) {
            g.ScaleT.ScaleX = 1; g.ScaleT.ScaleY = 1; g.RotT.Angle = 0; g.TransT.X = 0; g.TransT.Y = 0; g.Glow.BlurRadius = 14;
        }
        Fps = 0; fpsT = -1; frames = 0;
        bool want = lvl >= 3;
        if (want && !hooked) { CompositionTarget.Rendering += OnRendering; hooked = true; }
        else if (!want && hooked) { CompositionTarget.Rendering -= OnRendering; hooked = false; }
    }

    public static void Clear() {
        foreach (var p in ps) p.Cv.Children.Remove(p.El);
        ps.Clear();
    }

    public static Color Hue(double h, double s, double v, byte a) {
        h = ((h % 360) + 360) % 360;
        double c = v * s, x = c * (1 - Math.Abs((h / 60) % 2 - 1)), m = v - c, r, g, b;
        switch ((int)(h / 60)) {
            case 0: r = c; g = x; b = 0; break;  case 1: r = x; g = c; b = 0; break;
            case 2: r = 0; g = c; b = x; break;  case 3: r = 0; g = x; b = c; break;
            case 4: r = x; g = 0; b = c; break;  default: r = c; g = 0; b = x; break;
        }
        return Color.FromArgb(a, (byte)((r + m) * 255), (byte)((g + m) * 255), (byte)((b + m) * 255));
    }
    static Color Hue(double h, double s, double v) { return Hue(h, s, v, 255); }

    static void OnRendering(object sender, EventArgs e) {
        var re = e as RenderingEventArgs;
        double t = re != null ? re.RenderingTime.TotalSeconds : Environment.TickCount / 1000.0;
        if (lastT < 0) { lastT = t; return; }
        double dt = t - lastT;
        if (dt <= 0) return;                 // Rendering can fire twice for the same frame
        lastT = t; if (dt > 0.1) dt = 0.1;
        frames++;
        if (fpsT < 0) fpsT = t;
        if (t - fpsT >= 1) { Fps = frames / (t - fpsT); frames = 0; fpsT = t; }
        try { Step(t, dt, Level); } catch { }
    }

    static void Step(double t, double dt, int lvl) {
        double mfac = lvl == 3 ? 1 : lvl == 4 ? 1.8 : 5;
        foreach (var g in Gauges) {
            g.A1 += dt * (25 + g.Disp * 3.2) * mfac;      // degrees/s, faster under load
            g.A2 -= dt * (12 + g.Disp * 1.2) * mfac;
            double r1 = g.A1 * Math.PI / 180, r2 = g.A2 * Math.PI / 180;
            Canvas.SetLeft(g.Mote1, g.C + g.R * Math.Sin(r1) - 2.5); Canvas.SetTop(g.Mote1, g.C - g.R * Math.Cos(r1) - 2.5);
            Canvas.SetLeft(g.Mote2, g.C + g.RR * Math.Sin(r2) - 1.5); Canvas.SetTop(g.Mote2, g.C - g.RR * Math.Cos(r2) - 1.5);
            g.Glow.BlurRadius = 12 + 7 * (1 + Math.Sin(t * (1.2 + g.Disp / 18) * Math.Max(1, mfac / 2)));
            if (lvl >= 4) {
                double ph = g.Phase, sc;
                if (lvl == 4) {
                    g.TransT.X = 0; g.TransT.Y = 3 * Math.Sin(t * 1.6 + ph);
                    g.RotT.Angle = 2 * Math.Sin(t * 1.1 + ph);
                    sc = 1 + 0.02 * Math.Sin(t * 2 + ph);
                } else {
                    g.TransT.X = 5 * Math.Sin(t * 1.7 + ph); g.TransT.Y = 5 * Math.Cos(t * 2.2 + ph);
                    g.RotT.Angle = 10 * Math.Sin(t * 2.3 + ph);
                    sc = 1 + 0.08 * Math.Sin(t * 3.1 + ph);
                    var col = Hue(t * 140 + ph * 57 + g.Disp * 2, 0.65, 1);
                    g.Brush.Color = col; g.Glow.Color = col;
                }
                g.ScaleT.ScaleX = sc; g.ScaleT.ScaleY = sc;
            }
            g.MoteGlow.Color = g.Brush.Color;
        }
        if (lvl == 5) {
            Rainbow.Color = Hue(t * 90, 0.45, 1);
            if (BorderStops.Count >= 3) {
                BorderStops[0].Color = Hue(t * 160, 0.7, 1); BorderStops[1].Color = Hue(t * 160 + 120, 0.7, 0.6); BorderStops[2].Color = Hue(t * 160 + 240, 0.7, 1);
            }
            BgStop.Color = Hue(t * 35, 0.75, 0.32, 242);
            ShellGlow.Color = Hue(t * 160 + 60, 0.8, 1);
        }
        Particles(t, dt, lvl);
    }

    // ---- particles: 0 glyph, 1 streak (shooting star), 2 ripple
    static void AddGlyph(Canvas cv, string set, double x, double y, double vx, double vy, double size, Color col,
                         double span, double maxOp, double vr, bool glow, double sway) {
        if (string.IsNullOrEmpty(set)) return;
        var tb = new TextBlock();
        tb.Text = set[rnd.Next(set.Length)].ToString();
        tb.FontFamily = GlyphFont; tb.FontSize = size;
        tb.Foreground = new SolidColorBrush(col);
        if (glow && ParticleGlow) tb.Effect = new DropShadowEffect { Color = col, BlurRadius = 8, ShadowDepth = 0 };
        tb.Opacity = 0; tb.IsHitTestVisible = false;
        RotateTransform rt = null;
        if (vr != 0) { rt = new RotateTransform(); tb.RenderTransformOrigin = new Point(0.5, 0.5); tb.RenderTransform = rt; }
        Canvas.SetLeft(tb, x); Canvas.SetTop(tb, y);
        cv.Children.Add(tb);
        ps.Add(new P { Kind = 0, El = tb, Cv = cv, RT = rt, X = x, Y = y, Vx = vx, Vy = vy, Span = span, MaxOp = maxOp, Vr = vr, Sway = sway, Ph = Rd() * 6.28 });
    }
    static void AddStreak(Canvas cv) {
        double w = cv.ActualWidth, h = cv.ActualHeight;
        bool fromLeft = rnd.Next(2) == 0;
        double x = fromLeft ? Rd() * w * 0.6 : w * 0.4 + Rd() * w * 0.6, y = Rd() * h * 0.5;
        double speed = 220 + Rd() * 220, vx = fromLeft ? speed : -speed, vy = speed * (0.35 + Rd() * 0.35);
        var lg = new LinearGradientBrush();
        lg.GradientStops.Add(new GradientStop(Color.FromArgb(0, 255, 255, 255), 0));
        lg.GradientStops.Add(new GradientStop(Color.FromArgb(255, 255, 255, 255), 1));
        lg.StartPoint = fromLeft ? new Point(0, 0) : new Point(1, 0);
        lg.EndPoint = fromLeft ? new Point(1, 1) : new Point(0, 1);
        var ln = new Line { Stroke = lg, StrokeThickness = 1.8, StrokeEndLineCap = PenLineCap.Round, IsHitTestVisible = false };
        if (ParticleGlow) ln.Effect = new DropShadowEffect { Color = Colors.White, BlurRadius = 6, ShadowDepth = 0, Opacity = 0.9 };
        cv.Children.Add(ln);
        ps.Add(new P { Kind = 1, El = ln, Cv = cv, X = x, Y = y, Vx = vx, Vy = vy, Span = 0.7 + Rd() * 0.5, MaxOp = 1 });
    }
    static void AddRipple(Canvas cv, FxGauge g, double growth, Color col, double span, double maxOp) {
        Point pt = g.Grid.TranslatePoint(new Point(g.C, g.C), cv);
        var el = new Ellipse { Stroke = new SolidColorBrush(col), StrokeThickness = 1.5, Opacity = 0, IsHitTestVisible = false };
        cv.Children.Add(el);
        ps.Add(new P { Kind = 2, El = el, Cv = cv, X = pt.X, Y = pt.Y, Span = span, MaxOp = maxOp, R0 = g.R * 0.95, R1 = g.R * growth });
    }

    static void Particles(double t, double dt, int lvl) {
        if (Embers == null) return;
        double w = Embers.ActualWidth, h = Embers.ActualHeight;
        if (w < 50) return;
        int gc = Gauges.Count;

        if (lvl == 3) {            // runes rise like embers
            if (t >= nGlyph && ps.Count < 14) {
                nGlyph = t + 0.35 + Rd() * 0.6;
                var col = rnd.Next(3) == 0 ? Color.FromRgb(0x7F, 0xF5, 0xE8) : Color.FromRgb(0xD7, 0xB8, 0xFF);
                AddGlyph(Embers, Runes, 12 + Rd() * (w - 24), h - 12, 0, -(14 + Rd() * 18), 9 + rnd.Next(6), col, 4 + Rd() * 3, 0.6, 0, true, 6);
            }
        } else if (lvl == 4) {     // pastel sparkles twirl upward; shooting stars; ripples from the gauges
            if (t >= nGlyph && ps.Count < 45) {
                nGlyph = t + 0.07 + Rd() * 0.12;
                AddGlyph(Embers, FeySet + FeySet + Runes, 10 + Rd() * (w - 20), h - 10 - Rd() * h * 0.4,
                         (Rd() - 0.5) * 16, -(12 + Rd() * 24), 8 + Rd() * 8, Hue(Rd() * 360, 0.35, 1),
                         3 + Rd() * 3, 0.75, (Rd() - 0.5) * 80, rnd.Next(3) == 0, 8);
            }
            if (t >= nStreak) { nStreak = t + 2 + Rd() * 2.5; AddStreak(Embers); }
            if (t >= nRipple && gc > 0) { nRipple = t + 1.2 + Rd() * 1.4; AddRipple(Embers, Gauges[rnd.Next(gc)], 1.9, Hue(Rd() * 360, 0.45, 1), 1.8, 0.6); }
        } else if (lvl == 5) {     // everything, everywhere, all at once; a third of it on top of the numbers
            glyphAcc += 80 * dt;
            while (glyphAcc >= 1) {
                glyphAcc -= 1;
                if (ps.Count >= 130) { glyphAcc = 0; break; }
                double ang = Rd() * 2 * Math.PI, spd = 20 + Rd() * 80;
                bool onTop = Rd() < 0.33;
                AddGlyph(onTop ? Chaos : Embers, WildSet, Rd() * w, Rd() * h, Math.Cos(ang) * spd, Math.Sin(ang) * spd,
                         8 + Rd() * 16, Hue(Rd() * 360, 0.6, 1), 1.5 + Rd() * 2, onTop ? 0.5 : 0.9, (Rd() - 0.5) * 600, rnd.Next(5) == 0, 0);
            }
            if (t >= nStreak) { nStreak = t + 0.25 + Rd() * 0.45; AddStreak(rnd.Next(2) == 0 ? Chaos : Embers); }
            if (t >= nRipple && gc > 0) { nRipple = t + 0.2 + Rd() * 0.25; AddRipple(Chaos, Gauges[rnd.Next(gc)], 2.6, Hue(Rd() * 360, 0.6, 1), 1.4, 0.45); }
            if (t >= nBurst) {     // sparkle burst: a ring of glyphs explodes from a random point
                nBurst = t + 1.2 + Rd() * 1.3;
                double bx = 30 + Rd() * (w - 60), by = 30 + Rd() * (h - 60), hue = Rd() * 360;
                var cv = rnd.Next(2) == 0 ? Chaos : Embers;
                for (int k = 0; k < 14; k++) {
                    double ang = k / 14.0 * 2 * Math.PI, spd = 90 + Rd() * 60;
                    AddGlyph(cv, FeySet, bx, by, Math.Cos(ang) * spd, Math.Sin(ang) * spd, 10 + Rd() * 6, Hue(hue + k * 25, 0.6, 1), 1.2, 0.85, 360, false, 0);
                }
            }
        }

        for (int i = ps.Count - 1; i >= 0; i--) {
            var p = ps[i];
            p.Life += dt;
            if (p.Life >= p.Span) { p.Cv.Children.Remove(p.El); ps.RemoveAt(i); continue; }
            double f = p.Life / p.Span;
            switch (p.Kind) {
                case 0:
                    p.X += p.Vx * dt; p.Y += p.Vy * dt;
                    Canvas.SetLeft(p.El, p.X + p.Sway * Math.Sin(t * 1.3 + p.Ph)); Canvas.SetTop(p.El, p.Y);
                    if (p.RT != null) { p.Rot += p.Vr * dt; p.RT.Angle = p.Rot; }
                    p.El.Opacity = p.MaxOp * Math.Sin(Math.PI * f);
                    break;
                case 1:
                    p.X += p.Vx * dt; p.Y += p.Vy * dt;
                    var ln = (Line)p.El;
                    ln.X1 = p.X - p.Vx * 0.13; ln.Y1 = p.Y - p.Vy * 0.13; ln.X2 = p.X; ln.Y2 = p.Y;
                    ln.Opacity = p.MaxOp * (1 - f);
                    break;
                case 2:
                    double r = p.R0 + (p.R1 - p.R0) * f;
                    p.El.Width = 2 * r; p.El.Height = 2 * r;
                    Canvas.SetLeft(p.El, p.X - r); Canvas.SetTop(p.El, p.Y - r);
                    p.El.Opacity = p.MaxOp * (1 - f);
                    break;
            }
        }
    }
}
'@
if (-not ('ArcaneFx' -as [type])) {
    Add-Type -TypeDefinition $FxSource -ReferencedAssemblies ([Windows.Window].Assembly.Location), ([Windows.Media.Visual].Assembly.Location),
                                                          ([Windows.DependencyObject].Assembly.Location), ([System.Xaml.XamlReader].Assembly.Location)
}
$rndE = New-Object Random
[ArcaneFx]::Embers = $ui.Embers; [ArcaneFx]::Chaos = $ui.Chaos; [ArcaneFx]::Rainbow = $script:Rainbow
[ArcaneFx]::BorderStops = $ui.Shell.BorderBrush.GradientStops
[ArcaneFx]::BgStop = $ui.Shell.Background.GradientStops[0]
[ArcaneFx]::ShellGlow = $ui.Shell.Effect
[ArcaneFx]::Runes = $Runes; [ArcaneFx]::FeySet = $FeySet; [ArcaneFx]::WildSet = $WildSet
[ArcaneFx]::GlyphFont = New-Object Windows.Media.FontFamily $GlyphFont
foreach ($gauge in $script:Gauges) {
    $fg = New-Object FxGauge
    $fg.Grid = $gauge.Grid; $fg.ScaleT = $gauge.ScaleT; $fg.RotT = $gauge.RotT; $fg.TransT = $gauge.TransT
    $fg.Mote1 = $gauge.Mote1; $fg.Mote2 = $gauge.Mote2; $fg.MoteGlow = $gauge.MoteGlow; $fg.Glow = $gauge.Glow; $fg.Brush = $gauge.Brush
    $fg.C = $gauge.C; $fg.R = $gauge.R; $fg.RR = $gauge.RR; $fg.Phase = $gauge.Phase; $fg.A1 = $gauge.A1; $fg.A2 = $gauge.A2
    [ArcaneFx]::Gauges.Add($fg)
    $gauge | Add-Member -NotePropertyName Fx -NotePropertyValue $fg
    # rotating-but-unchanging layers are drawn once to a bitmap; turning a bitmap is cheap
    foreach ($el in $gauge.Outer, $gauge.Runes) { $el.CacheMode = New-Object Windows.Media.BitmapCache -ArgumentList ([double]2) }
}
foreach ($el in $ui.Arcana, $sigilRing) { $el.CacheMode = New-Object Windows.Media.BitmapCache -ArgumentList ([double]2) }

# 0 = software rendering (no GPU help), 2 = full hardware acceleration
$RenderTier = [Windows.Media.RenderCapability]::Tier -shr 16
$WidgetInfoPath = Join-Path $AppDir 'widget.json'

# ---------------------------------------------------------------- oracle (Eldritch and up)
$script:LastOmen = ''; $script:NextOmen = [DateTime]::MinValue
$FeyOmens = @(
    'A tiny dragon naps upon the processor.', 'The pixies are counting your bytes.', 'Somewhere, a cauldron bubbles approvingly.',
    'The moon winks at your graphics card.', 'A wizard sneezed; three packets scattered.', 'Faeries dance in the cooling fans.',
    'A unicorn has been spotted near the RAM.', 'The stars hum a lullaby to your drives.'
)
$WildOmens = @(
    'THE COSMOS HICCUPS!', 'Seventeen owls now manage your RAM.', 'The CPU has learned to sing. It will not stop.',
    'Reality.dll has stopped responding (it is fine).', 'A comet is borrowing your bandwidth!', 'The disk spins widdershins!',
    'Gremlins! Benevolent ones, mostly.', 'THE EYES HAVE ASCENDED.', 'Your fans are now powered by giggling sprites.',
    'A goose of pure starlight honks at your packets!', 'Time is a flat circle. So is this gauge.', 'MAGIC MISSILE HITS THE CACHE!',
    'The frogs of fortune croak in binary.', 'Do not look directly at the sparkles.', 'A wild mana surge appears!'
)
function Get-Omen($s) {
    $o = New-Object System.Collections.Generic.List[string]
    $cpu = [double]$s.cpu.usagePct
    if ($cpu -lt 15) { $o.Add('The mind slumbers in still waters.') }
    elseif ($cpu -lt 50) { $o.Add('Thought flows like a quiet river.') }
    elseif ($cpu -lt 80) { $o.Add('The mind stirs; many voices speak at once.') }
    else { $o.Add('The mind burns with a thousand fevers!') }
    $mem = [double]$s.memory.usagePct
    if ($mem -lt 50) { $o.Add('The well runs deep and clear.') }
    elseif ($mem -lt 80) { $o.Add('The waters of the well are rising.') }
    else { $o.Add('The well overflows its ancient stones!') }
    $gmax = 0.0; foreach ($gpu in @($s.gpus)) { if ([double]$gpu.usagePct -gt $gmax) { $gmax = [double]$gpu.usagePct } }
    if ($gmax -lt 10) { $o.Add('The eyes are closed, dreaming.') }
    elseif ($gmax -lt 60) { $o.Add('The eyes gaze upon distant worlds.') }
    else { $o.Add('The eyes blaze, conjuring whole worlds!') }
    $hot = 0.0; foreach ($gpu in @($s.gpus)) { if ([double]$gpu.tempC -gt $hot) { $hot = [double]$gpu.tempC } }
    if ([double]$s.cpu.tempC -gt $hot) { $hot = [double]$s.cpu.tempC }
    if ($hot -ge 80) { $o.Add('The forge roars. Beware the heat.') } elseif ($hot -gt 0 -and $hot -lt 50) { $o.Add('The embers glow softly.') }
    if ([double]$s.network.recvBytesPerSec -gt 1MB) { $o.Add('Great whispers ride the ether.') } else { $o.Add('The ether hums, barely audible.') }
    if (([double]$s.disk.readBytesPerSec + [double]$s.disk.writeBytesPerSec) -gt 20MB) { $o.Add('The flux surges through the stones.') }
    if ($script:Level -eq 4 -and $rndE.Next(2) -eq 0) { $o.Clear(); foreach ($x in $FeyOmens) { $o.Add($x) } }
    if ($script:Level -eq 5 -and $rndE.Next(3) -ne 0) { $o.Clear(); foreach ($x in $WildOmens) { $o.Add($x) } }
    $pick = $o[$rndE.Next($o.Count)]
    if ($pick -eq $script:LastOmen -and $o.Count -gt 1) { $pick = $o[($o.IndexOf($pick) + 1) % $o.Count] }
    $script:LastOmen = $pick
    $pick
}

# ---------------------------------------------------------------- mysticism switch
$script:Level = 2
$script:LevelItems = @()
function Set-Mysticism([int]$lvl) {
    $lvl = [math]::Max(0, [math]::Min($MaxLevel, $lvl)); $script:Level = $lvl
    $script:Fps = if ($lvl -ge 3) { 60 } else { 30 }
    $vis = { param($b) if ($b) { [Windows.Visibility]::Visible } else { [Windows.Visibility]::Collapsed } }

    foreach ($x in $script:Labeled) { $x.El.Text = $x.T[[math]::Min($lvl, $x.T.Count - 1)] }
    $spinSpeed = @(1, 1, 1, 1, 2.5, 7)[$lvl]
    foreach ($sp in $script:Spinners) {
        if ($lvl -ge $sp.Min) { Start-Spin $sp.El ($sp.Secs / $spinSpeed) $sp.Rev } else { $sp.El.RenderTransform = $null }
    }
    $ui.Sigil.Visibility = & $vis ($lvl -ge 1)
    if ($lvl -ge 2) { Start-Pulse $sigilStar 0.45 1.0 (1.8 / [math]::Max(1, $spinSpeed / 2)) } else { $sigilStar.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $sigilStar.Opacity = 1 }
    $ui.Stars.Visibility  = & $vis ($lvl -ge 1); $ui.Stars.Opacity = @(0, 0.45, 1, 1, 1, 1)[$lvl]
    $ui.Arcana.Visibility = & $vis ($lvl -ge 3); $ui.Arcana.Opacity = @(0, 0, 0, 0.15, 0.22, 0.38)[$lvl]
    $ui.Embers.Visibility = & $vis ($lvl -ge 3)
    $ui.Chaos.Visibility  = & $vis ($lvl -eq 5)
    $ui.Omen.Visibility   = & $vis ($lvl -ge 3)
    [ArcaneFx]::SetLevel($lvl)    # clears particles, restores Wild Magic recolouring, (un)hooks the frame engine
    foreach ($rt in $script:RainbowTargets) { $rt.El.Foreground = if ($lvl -eq 5) { $script:Rainbow } else { $rt.Orig } }

    $ui.Shell.Effect.Opacity = if ($SolidMode) { 0 } else { @(0.12, 0.35, 0.6, 0.9, 1, 1)[$lvl] }
    $ui.Title.Effect.Opacity = @(0, 0.5, 0.95, 1, 1, 1)[$lvl]

    $bt = $ui.Shell.BorderBrush.RelativeTransform    # border colours circle the frame from Eldritch up
    if ($lvl -ge 3) {
        $a = New-Anim 0 360 (@(0, 0, 0, 14, 6, 1.6)[$lvl]); $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
        $bt.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $a)
    } else { $bt.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null); $bt.Angle = 0 }

    foreach ($gauge in $script:Gauges) {
        $gauge.Outer.Visibility = & $vis ($lvl -ge 1)
        $gauge.Runes.Visibility = & $vis ($lvl -ge 1)
        $gauge.Runes.Opacity = @(0, 0.55, 1, 1, 1, 1)[$lvl]
        $gauge.Arc.Effect = if ($lvl -ge 1) { $gauge.Glow } else { $null }
        $gauge.Glow.Opacity = @(0, 0.55, 0.95, 1, 1, 1)[$lvl]; $gauge.Glow.BlurRadius = 14
        $gauge.Value.Effect = if ($lvl -ge 1) { $gauge.ValueGlow } else { $null }
        for ($k = 1; $k -lt $gauge.Layers.Count; $k++) { $gauge.Layers[$k].Effect = if ($lvl -ge 1) { $gauge.AltGlows[$k - 1] } else { $null } }
        $gauge.Motes.Visibility = & $vis ($lvl -ge 3)
        $gauge.ScaleT.ScaleX = 1; $gauge.ScaleT.ScaleY = 1; $gauge.RotT.Angle = 0; $gauge.TransT.X = 0; $gauge.TransT.Y = 0
        Update-GaugeVisual $gauge
    }
    foreach ($sk in $Spark.Values) {
        $sk.LineA.Effect = if ($lvl -ge 1) { $sk.GlowA } else { $null }
        $sk.LineB.Effect = if ($lvl -ge 1) { $sk.GlowB } else { $null }
    }
    foreach ($c in $script:AllChips) { $c.Value.Effect = if ($lvl -ge 1) { $c.Glow } else { $null } }

    $script:NextOmen = [DateTime]::MinValue
    if ($lvl -ge 3 -and $sync.Stats) { $ui.Omen.Text = Get-Omen $sync.Stats; $script:NextOmen = [DateTime]::Now.AddSeconds(4) }
    $ui.Status.Text = "mysticism: $($LevelNames[$lvl])  ·  $($LevelHints[$lvl])"
    foreach ($mi in $script:LevelItems) { $mi.IsChecked = ([int]$mi.Tag -eq $lvl) }
}

# ---------------------------------------------------------------- layout + abstract toggles
$VerticalWidth = 292 + 2 * $Pad; $HorizontalWidth = 848 + 2 * $Pad
$script:IsHorizontal = $false; $script:IsAbstract = $false
function Set-Layout([bool]$h) {
    $script:IsHorizontal = $h
    $script:ClampNext = $true
    $place = {
        param($el, [int]$row, [int]$col, [int]$span, [double]$left, [double]$top)
        [Windows.Controls.Grid]::SetRow($el, $row); [Windows.Controls.Grid]::SetColumn($el, $col); [Windows.Controls.Grid]::SetColumnSpan($el, $span)
        $el.Margin = New-Object Windows.Thickness $left, $top, 0, 0
    }
    if ($h) {   # header across the top; core | gpus | temps+disk+net side by side
        & $place $ui.HeadBlock 0 0 3 0 0
        & $place $ui.CoreBlock 1 0 1 0 0
        & $place $ui.GpuBlock  1 1 1 22 0
        & $place $ui.InfoBlock 1 2 1 22 0
        & $place $ui.Status    2 0 3 0 10
        $ui.CoreHeader.Visibility = 'Visible'
        $ui.Frame.Width = $HorizontalWidth
    } else {
        & $place $ui.HeadBlock 0 0 3 0 0
        & $place $ui.CoreBlock 1 0 3 0 0
        & $place $ui.GpuBlock  2 0 3 0 0
        & $place $ui.InfoBlock 3 0 3 0 0
        & $place $ui.Status    4 0 3 0 10
        $ui.CoreHeader.Visibility = 'Collapsed'
        $ui.Frame.Width = $VerticalWidth
    }
    if ($miHoriz) { $miHoriz.IsChecked = $h }
}
function Set-Abstract([bool]$on) {
    $script:IsAbstract = $on
    $t = $script:Clock.Elapsed.TotalSeconds; $i = 0
    foreach ($gauge in $script:Gauges) {
        if ($on) { $gauge.NextMorph = $t + 2.5 + $i * 2.2 } else { Set-Form $gauge 0 }
        $i++
    }
    if ($miAbs) { $miAbs.IsChecked = $on }
}

# ---------------------------------------------------------------- settings / window behaviour
$settings = $null
try { if (Test-Path $SettingsPath) { $settings = Get-Content $SettingsPath -Raw | ConvertFrom-Json } } catch {}
$script:Scale = 1.0
if ($settings -and $settings.Scale -ge 0.3 -and $settings.Scale -le 6) { $script:Scale = [double]$settings.Scale }
elseif ($settings -and $settings.Width -ge 180 -and $settings.Width -le 2400) { $script:Scale = [double]$settings.Width / $VerticalWidth }
$startH = $settings -and [bool]$settings.Horizontal
if ($PSBoundParameters.ContainsKey('Horizontal')) { $startH = [bool]$Horizontal }
$startAbs = $settings -and [bool]$settings.Abstract
if ($PSBoundParameters.ContainsKey('Abstract')) { $startAbs = [bool]$Abstract }
$natW = if ($startH) { $HorizontalWidth } else { $VerticalWidth }
$win.Width = $natW * $script:Scale
$vs = @{ L = [Windows.SystemParameters]::VirtualScreenLeft; T = [Windows.SystemParameters]::VirtualScreenTop
         W = [Windows.SystemParameters]::VirtualScreenWidth; H = [Windows.SystemParameters]::VirtualScreenHeight }
if ($settings -and $settings.Left -ge $vs.L -and $settings.Left -lt ($vs.L + $vs.W - 60) -and $settings.Top -ge $vs.T -and $settings.Top -lt ($vs.T + $vs.H - 60)) {
    $win.WindowStartupLocation = 'Manual'; $win.Left = $settings.Left; $win.Top = $settings.Top
    if ($null -ne $settings.Topmost) { $win.Topmost = [bool]$settings.Topmost }
} else {
    $wa = [Windows.SystemParameters]::WorkArea
    $win.WindowStartupLocation = 'Manual'; $win.Left = $wa.Right - $win.Width - 20; $win.Top = $wa.Top + 10
}
$startLevel = 2
if ($settings -and $null -ne $settings.Mysticism) { $startLevel = [int]$settings.Mysticism }
if ($Mysticism -ge 0) { $startLevel = $Mysticism }

# The content is drawn at its natural size and scaled by the Viewbox; the window is
# natural size x Scale, so its proportions always match (WM_SIZING keeps them while dragging).
function Update-Aspect {
    $fw = $ui.Frame.ActualWidth; $fh = $ui.Frame.ActualHeight
    if ($fw -le 0 -or $fh -le 0) {
        $inf = [double]::PositiveInfinity
        $ui.Frame.Measure((New-Object Windows.Size $inf, $inf)); $fw = $ui.Frame.DesiredSize.Width; $fh = $ui.Frame.DesiredSize.Height
    }
    if ($fw -gt 0 -and $fh -gt 0) { [ArcaneAspect]::Ratio = $fh / $fw; $win.Width = $script:Scale * $fw; $win.Height = $script:Scale * $fh }
}
$ui.Frame.Add_SizeChanged({ Update-Aspect })
# the user dragged an edge: remember the new scale
$win.Add_SizeChanged({
    if ($ui.Frame.ActualWidth -gt 0) { $script:Scale = $win.ActualWidth / $ui.Frame.ActualWidth }
    # after a layout switch, slide back on-screen if the wider/taller window now overhangs an edge
    if ($script:ClampNext) {
        $script:ClampNext = $false
        $right = $vs.L + $vs.W; $bottom = $vs.T + $vs.H
        if ($win.Left + $win.ActualWidth -gt $right) { $win.Left = [math]::Max($vs.L, $right - $win.ActualWidth) }
        if ($win.Top + $win.ActualHeight -gt $bottom) { $win.Top = [math]::Max($vs.T, $bottom - $win.ActualHeight) }
    }
})
$win.Add_SourceInitialized({
    try { [ArcaneAspect]::Attach($win); if ($SolidMode) { [ArcaneAspect]::RoundCorners($win) } } catch { Write-UiError $_ }
})
if ($SolidMode) { $ui.Shell.Effect.BlurRadius = 0 }

# drag to move; double-click to cycle the mysticism level
$win.Add_MouseLeftButtonDown({
    param($sender, $e)
    if ($e.ClickCount -ge 2) { Set-Mysticism (($script:Level + 1) % ($MaxLevel + 1)) }
    else { try { $win.DragMove() } catch {} }
})

$menu = New-Object Windows.Controls.ContextMenu
$miMyst = New-Object Windows.Controls.MenuItem; $miMyst.Header = 'Mysticism'
for ($i = 0; $i -le $MaxLevel; $i++) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Header = "$($LevelNames[$i])  -  $($LevelHints[$i])"; $mi.IsCheckable = $true; $mi.Tag = $i
    $mi.Add_Click({ param($sender, $e) Set-Mysticism ([int]$sender.Tag) })
    [void]$miMyst.Items.Add($mi)
    $script:LevelItems += $mi
}
[void]$miMyst.Items.Add((New-Object Windows.Controls.Separator))
$miHint = New-Object Windows.Controls.MenuItem; $miHint.Header = '(double-click the widget to cycle)'; $miHint.IsEnabled = $false
[void]$miMyst.Items.Add($miHint)
$miHoriz = New-Object Windows.Controls.MenuItem; $miHoriz.Header = 'Horizontal layout'; $miHoriz.IsCheckable = $true
$miHoriz.Add_Click({ Set-Layout $miHoriz.IsChecked })
$miAbs = New-Object Windows.Controls.MenuItem; $miAbs.Header = 'Abstract (gauges shape-shift)'; $miAbs.IsCheckable = $true
$miAbs.Add_Click({ Set-Abstract $miAbs.IsChecked })
$script:Relaunch = $false; $script:SolidNext = $SolidMode
$miSolid = New-Object Windows.Controls.MenuItem; $miSolid.Header = 'Solid window (smoother on laptops; restarts)'; $miSolid.IsCheckable = $true; $miSolid.IsChecked = $SolidMode
$miSolid.Add_Click({ $script:SolidNext = $miSolid.IsChecked; $script:Relaunch = $true; $win.Close() })
$miSize = New-Object Windows.Controls.MenuItem; $miSize.Header = 'Reset size'
$miSize.Add_Click({ $script:Scale = 1.0; Update-Aspect })
$miTop = New-Object Windows.Controls.MenuItem; $miTop.Header = 'Always on top'; $miTop.IsCheckable = $true; $miTop.IsChecked = $win.Topmost
$miTop.Add_Click({ $win.Topmost = $miTop.IsChecked })
$miStart = New-Object Windows.Controls.MenuItem; $miStart.Header = 'Start with Windows'; $miStart.IsCheckable = $true; $miStart.IsChecked = (Test-Path $StartupLink)
$miStart.Add_Click({ try { Set-Startup $miStart.IsChecked } catch { $miStart.IsChecked = (Test-Path $StartupLink) } })
$miData = New-Object Windows.Controls.MenuItem; $miData.Header = 'Open stats folder'
$miData.Add_Click({ Start-Process explorer.exe $AppDir })
$miClose = New-Object Windows.Controls.MenuItem; $miClose.Header = 'Dismiss the spirits (close)'
$miClose.Add_Click({ $win.Close() })
foreach ($m in $miMyst, $miHoriz, $miAbs, $miSolid, $miSize, $miTop, $miStart, $miData) { [void]$menu.Items.Add($m) }
[void]$menu.Items.Add((New-Object Windows.Controls.Separator))
[void]$menu.Items.Add($miClose)
$win.ContextMenu = $menu

# ---------------------------------------------------------------- start the collector
$sync = [hashtable]::Synchronized(@{ Stop = $false; Stats = $null; Error = $null })
$rs = [runspacefactory]::CreateRunspace(); $rs.Open()
$ps = [powershell]::Create(); $ps.Runspace = $rs
[void]$ps.AddScript($Collector.ToString()).AddArgument($sync).AddArgument(@($Gpus)).AddArgument($StatsPath).AddArgument($false)
$null = $ps.BeginInvoke()

# ---------------------------------------------------------------- timers
function Write-UiError($err) {
    $ui.Status.Text = "render error: $err"
    try { "$(Get-Date -f s) $err`n$($err.InvocationInfo.PositionMessage)" | Add-Content (Join-Path $AppDir 'error.log') } catch {}
}

$script:LastStamp = $null
function Update-FromStats($s) {
    $Dials.Cpu.HasValue = $null -ne $s.cpu.usagePct; $Dials.Cpu.Target = [double]$s.cpu.usagePct
    $Dials.Cpu.Sub.Text = if ($null -ne $s.cpu.tempC) { '{0:0}°C' -f $s.cpu.tempC } else { "$($s.cpu.threads) threads" }
    $Dials.Cpu.Label.ToolTip = $s.cpu.name

    $Dials.Mem.HasValue = $null -ne $s.memory.usagePct; $Dials.Mem.Target = [double]$s.memory.usagePct
    $Dials.Mem.Sub.Text = '{0} / {1} GB' -f (Format-GB $s.memory.usedBytes), (Format-GB $s.memory.totalBytes)

    $gl = @($s.gpus)
    for ($i = 0; $i -lt $Dials.Gpu.Count; $i++) {
        $gg = $Dials.Gpu[$i]
        if ($i -lt $gl.Count) {
            $d = $gl[$i]
            $gg.HasValue = $null -ne $d.usagePct; $gg.Target = [double]$d.usagePct
            $gg.Sub.Text = if ($null -ne $d.vramUsedBytes) { '{0}/{1} GB' -f (Format-GB $d.vramUsedBytes), (Format-GB $d.vramTotalBytes) } else { '' }
            $tip = $d.name; if ($null -ne $d.powerW) { $tip += "`n{0:0} W" -f $d.powerW }
            $gg.Label.ToolTip = $tip
            Set-Chip $Chips.Gpu[$i] $d.tempC $d.tempSource
        }
    }
    Set-Chip $Chips.Cpu $s.cpu.tempC $s.cpu.tempSource
    $zones = @($s.thermalZonesC)
    if ($zones.Count) {
        $Chips.Zone.Border.Visibility = 'Visible'
        Set-Chip $Chips.Zone (($zones | Measure-Object -Maximum).Maximum) 'ACPI thermal zone (motherboard, approximate)' '~'
    }

    Update-Spark $Spark.Disk $s.disk.readBytesPerSec $s.disk.writeBytesPerSec
    $ui.DiskA.Text = 'read  ' + (Format-Rate $s.disk.readBytesPerSec)
    $ui.DiskB.Text = 'write  ' + (Format-Rate $s.disk.writeBytesPerSec)
    Update-Spark $Spark.Net $s.network.recvBytesPerSec $s.network.sentBytesPerSec
    $ui.NetA.Text = [char]0x2193 + ' ' + (Format-Rate $s.network.recvBytesPerSec)
    $ui.NetB.Text = [char]0x2191 + ' ' + (Format-Rate $s.network.sentBytesPerSec)

    foreach ($gauge in $script:Gauges) { Push-History $gauge $gauge.Target }

    $lvl = $script:Level
    if ($lvl -ge 3 -and [DateTime]::Now -ge $script:NextOmen) {
        $ui.Omen.Text = Get-Omen $s
        $ui.Omen.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 (@(0, 0, 0, 1.6, 1.2, 0.4)[$lvl])))
        $script:NextOmen = [DateTime]::Now.AddSeconds(@(0, 0, 0, 9, 6, 2.5)[$lvl])
    }
    $prefix = @('updated', 'attuned', 'attuned', 'the veil is thin', 'the fey are near', 'REALITY IS OPTIONAL')[$lvl]
    $fps = [ArcaneFx]::Fps
    $extra = ''
    if ($lvl -ge 3 -and $fps -gt 0) { $extra += '  ·  {0:0} fps' -f $fps }
    if ($RenderTier -eq 0) { $extra += '  ·  software rendering' }
    $ui.Status.Text = $prefix + '  ·  ' + (Get-Date).ToString('HH:mm:ss') + $extra + '  ·  right-click for options'

    # widget health for remote diagnosis (e.g. by another Claude session)
    try {
        $info = [ordered]@{ timestamp = (Get-Date).ToString('o'); level = $lvl; levelName = $LevelNames[$lvl]
                            fps = $(if ($lvl -ge 3) { [math]::Round($fps, 1) } else { $null }); renderTier = $RenderTier
                            horizontal = $script:IsHorizontal; abstract = $script:IsAbstract; scale = [math]::Round($script:Scale, 2)
                            particles = $ui.Embers.Children.Count + $ui.Chaos.Children.Count }
        [IO.File]::WriteAllText($WidgetInfoPath, ($info | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    } catch {}
}

$dataTimer = New-Object Windows.Threading.DispatcherTimer
$dataTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$dataTimer.Add_Tick({
    try {
        $s = $sync.Stats
        if ($s -and $s.timestamp -ne $script:LastStamp) { $script:LastStamp = $s.timestamp; Update-FromStats $s }
        elseif ($sync.Error) { $ui.Status.Text = 'the spirits falter: ' + $sync.Error }
    } catch { Write-UiError $_ }
})

# eases arcs toward their targets; higher levels add motes, breathing glows, wobble, rainbows and particles
$script:Clock = [Diagnostics.Stopwatch]::StartNew(); $script:LastT = 0.0
$animTimer = New-Object Windows.Threading.DispatcherTimer
$animTimer.Interval = [TimeSpan]::FromMilliseconds(40)
$animTimer.Add_Tick({
    try {
        $t = $script:Clock.Elapsed.TotalSeconds; $dt = [math]::Min(0.2, $t - $script:LastT); $script:LastT = $t
        # (motes, glows, wobble, rainbow and particles run in [ArcaneFx] on every screen frame)
        foreach ($gauge in $script:Gauges) {
            $d = $gauge.Target - $gauge.Disp
            if ([math]::Abs($d) -gt 0.05) { $gauge.Disp += $d * 0.14; Update-GaugeVisual $gauge }
            elseif (-not $gauge.Arc.Data) { Update-GaugeVisual $gauge }
            $gauge.Fx.Disp = $gauge.Disp
            if ($script:IsAbstract) {
                if ($t -ge $gauge.NextMorph) {     # shape-shift to a different random form
                    $next = $rndE.Next($gauge.Layers.Count - 1); if ($next -ge $gauge.Form) { $next++ }
                    Set-Form $gauge $next
                    $gauge.NextMorph = $t + 6 + $rndE.NextDouble() * 6
                }
                Update-AltForms $gauge $t
            }
        }
    } catch { Write-UiError $_ }
})

Set-Mysticism $startLevel
Set-Layout $startH
Set-Abstract $startAbs
Update-Aspect
$dataTimer.Start(); $animTimer.Start()

$win.Add_Closing({
    $sync.Stop = $true
    $dataTimer.Stop(); $animTimer.Stop()
    try { @{ Left = $win.Left; Top = $win.Top; Scale = $script:Scale; Topmost = $win.Topmost; Mysticism = $script:Level
                Horizontal = $script:IsHorizontal; Abstract = $script:IsAbstract; Solid = $script:SolidNext } | ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8 } catch {}
})

[void]$win.ShowDialog()
try { $null = $ps.BeginStop($null, $null) } catch {}
try { $mutex.ReleaseMutex(); $mutex.Dispose() } catch {}
if ($script:Relaunch) {   # Solid window toggled: start a fresh copy, which reads the saved settings
    Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`""
}
