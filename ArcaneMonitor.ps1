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
    [switch]$FpsDemo                             # start with the FPS gauge sweeping 0-200 to preview the overclock laps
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
                fps       = $Sync.Fps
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

# Cap WPF animations at 24 fps. A transparent window is redrawn whole on every frame,
# so the default 60 fps costs a lot of CPU for no visible gain on slow-moving runes.
[Windows.Media.Animation.Timeline]::DesiredFrameRateProperty.OverrideMetadata([Windows.Media.Animation.Timeline],
    (New-Object Windows.FrameworkPropertyMetadata -ArgumentList ([object]24)))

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

# Game FPS: counts Present calls (DXGI + D3D9) per process from a real-time ETW session and
# reports the rate for the process that owns the foreground window. Starting an ETW session
# needs admin or membership of "Performance Log Users"; Start() returns the reason if not.
$FpsSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
public static class ArcaneFps {
    const string SessionName = "ArcaneMonitorFps";
    const int PropsSize = 120, NameBytes = 1024;
    const ulong InvalidHandle = 0xFFFFFFFFFFFFFFFF;
    static readonly Guid DxgiGuid = new Guid("CA11C036-0102-4A2D-A6AD-F03CFED5D3C9");
    static readonly Guid D3d9Guid = new Guid("783ACA0A-790E-4D7F-8451-AA850511C6B9");
    static readonly Guid DxgKrnlGuid = new Guid("802EC45A-1E99-4B83-9920-87C98277BA9D");
    static ulong Session; static bool Wide;
    static Dictionary<int, long> Flips = new Dictionary<int, long>();
    static Dictionary<int, double> FlipRates = new Dictionary<int, double>();
    public static long FlipEvents;

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate void RecordCallback(IntPtr record);
    [StructLayout(LayoutKind.Sequential)] struct EVENT_TRACE_HEADER { public ushort Size, FieldTypeFlags; public uint Version, ThreadId, ProcessId; public long TimeStamp; public Guid Guid; public uint KernelTime, UserTime; }
    [StructLayout(LayoutKind.Sequential)] struct EVENT_TRACE { public EVENT_TRACE_HEADER Header; public uint InstanceId, ParentInstanceId; public Guid ParentGuid; public IntPtr MofData; public uint MofLength, ClientContext; }
    [StructLayout(LayoutKind.Sequential)] struct SYSTEMTIME { public ushort A, B, C, D, E, F, G, H; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct TIME_ZONE_INFORMATION {
        public int Bias; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string StandardName; public SYSTEMTIME StandardDate; public int StandardBias;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DaylightName; public SYSTEMTIME DaylightDate; public int DaylightBias; }
    [StructLayout(LayoutKind.Sequential)] struct TRACE_LOGFILE_HEADER {
        public uint BufferSize, Version, ProviderVersion, NumberOfProcessors; public long EndTime;
        public uint TimerResolution, MaximumFileSize, LogFileMode, BuffersWritten; public Guid LogInstanceGuid;
        public IntPtr LoggerName, LogFileName; public TIME_ZONE_INFORMATION TimeZone;
        public long BootTime, PerfFreq, StartTime; public uint ReservedFlags, BuffersLost; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct EVENT_TRACE_LOGFILE {
        [MarshalAs(UnmanagedType.LPWStr)] public string LogFileName; [MarshalAs(UnmanagedType.LPWStr)] public string LoggerName;
        public long CurrentTime; public uint BuffersRead, ProcessTraceMode; public EVENT_TRACE CurrentEvent; public TRACE_LOGFILE_HEADER LogfileHeader;
        public IntPtr BufferCallback; public uint BufferSize, Filled, EventsLost; public RecordCallback EventRecordCallback;
        public uint IsKernelTrace; public IntPtr Context; }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint StartTraceW(out ulong handle, string name, IntPtr props);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint ControlTraceW(ulong handle, string name, IntPtr props, uint code);
    [DllImport("advapi32.dll")] static extern uint EnableTraceEx2(ulong handle, ref Guid provider, uint control, byte level, ulong any, ulong all, uint timeout, IntPtr p);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern ulong OpenTraceW(ref EVENT_TRACE_LOGFILE log);
    [DllImport("advapi32.dll")] static extern uint ProcessTrace(ulong[] handles, uint count, IntPtr start, IntPtr end);
    [DllImport("advapi32.dll")] static extern uint CloseTrace(ulong handle);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);

    static readonly object Gate = new object();
    static readonly RecordCallback Callback = OnEvent;     // kept alive for the native side
    static Dictionary<int, long> Counts = new Dictionary<int, long>();
    static Dictionary<int, double> Rates = new Dictionary<int, double>();
    static Stopwatch Watch = Stopwatch.StartNew();
    static double LastT;
    static ulong Consumer = InvalidHandle;
    public static bool Running;
    public static long Presents;

    static void Fill(IntPtr p) {
        Marshal.Copy(new byte[PropsSize + NameBytes], 0, p, PropsSize + NameBytes);
        Marshal.WriteInt32(p, 0, PropsSize + NameBytes);   // Wnode.BufferSize
        Marshal.WriteInt32(p, 40, 1);                       // Wnode.ClientContext = QPC clock
        Marshal.WriteInt32(p, 44, 0x00020000);              // WNODE_FLAG_TRACED_GUID
        Marshal.WriteInt32(p, 48, 64);                      // BufferSize (KB)
        Marshal.WriteInt32(p, 52, 4);                       // MinimumBuffers
        Marshal.WriteInt32(p, 56, 16);                      // MaximumBuffers
        Marshal.WriteInt32(p, 64, 0x100 | 0x10);            // EVENT_TRACE_REAL_TIME_MODE | USE_MS_FLUSH_TIMER
        Marshal.WriteInt32(p, 68, 100);                     // FlushTimer: deliver events every 100 ms (not in 1 s bursts)
        Marshal.WriteInt32(p, 116, PropsSize);              // LoggerNameOffset
    }
    static string Describe(uint err) {
        if (err == 5) return "access denied (needs admin or the Performance Log Users group)";
        return "ETW error " + err;
    }
    public static string Start() {
        if (Running) return null;
        IntPtr p = Marshal.AllocHGlobal(PropsSize + NameBytes);
        ulong session = 0; uint err = 0;
        try {
            for (int attempt = 0; attempt < 2; attempt++) {
                Fill(p);
                err = StartTraceW(out session, SessionName, p);
                if (err == 183) { Fill(p); ControlTraceW(0, SessionName, p, 1); continue; }   // left over from a killed copy
                break;
            }
            if (err != 0) return Describe(err);
            Guid g = DxgiGuid;
            err = EnableTraceEx2(session, ref g, 1, 4, ulong.MaxValue, 0, 0, IntPtr.Zero);
            if (err != 0) { Stop(); return "could not enable DXGI events: " + Describe(err); }
            g = D3d9Guid;
            EnableTraceEx2(session, ref g, 1, 4, ulong.MaxValue, 0, 0, IntPtr.Zero);
            // kernel flips: DWM's screen redraws (Flip_Info 168, FlipMultiPlaneOverlay_Info 252).
            // Try the narrow Base|Present keywords first; Sample() widens to all keywords if no flips arrive.
            g = DxgKrnlGuid;
            EnableTraceEx2(session, ref g, 1, 4, 0x8000001UL, 0, 0, IntPtr.Zero);
            Session = session; Wide = false;
        } finally { Marshal.FreeHGlobal(p); }

        var log = new EVENT_TRACE_LOGFILE();
        log.LoggerName = SessionName;
        log.ProcessTraceMode = 0x100 | 0x10000000;          // REAL_TIME | EVENT_RECORD
        log.EventRecordCallback = Callback;
        Consumer = OpenTraceW(ref log);
        if (Consumer == InvalidHandle) { int e = Marshal.GetLastWin32Error(); Stop(); return "could not open the trace: " + Describe((uint)e); }
        var th = new Thread(() => { try { ProcessTrace(new ulong[] { Consumer }, 1, IntPtr.Zero, IntPtr.Zero); } catch { } Running = false; });
        th.IsBackground = true; th.Name = "ArcaneFps";
        Running = true;
        th.Start();
        return null;
    }
    public static void Stop() {
        if (Consumer != InvalidHandle) { CloseTrace(Consumer); Consumer = InvalidHandle; }
        Session = 0;
        IntPtr p = Marshal.AllocHGlobal(PropsSize + NameBytes);
        try { Fill(p); ControlTraceW(0, SessionName, p, 1); } finally { Marshal.FreeHGlobal(p); }
        Running = false;
    }
    static void OnEvent(IntPtr rec) {
        // EVENT_RECORD.EventHeader: ProcessId @12, ProviderId @24, EventDescriptor.Id @40
        int d1 = Marshal.ReadInt32(rec, 24);
        int id = (ushort)Marshal.ReadInt16(rec, 40);
        if (d1 == unchecked((int)0x802EC45A)) {
            if (id != 168 && id != 252) return;
            int fp = Marshal.ReadInt32(rec, 12);
            lock (Gate) { long c; Flips.TryGetValue(fp, out c); Flips[fp] = c + 1; FlipEvents++; }
            return;
        }
        bool present = (d1 == unchecked((int)0xCA11C036) && (id == 42 || id == 55))    // DXGI Present_Start / PresentMPO_Start
                    || (d1 == 0x783ACA0A && id == 1);                                  // D3D9 Present_Start
        if (!present) return;
        int pid = Marshal.ReadInt32(rec, 12);
        lock (Gate) { long c; Counts.TryGetValue(pid, out c); Counts[pid] = c + 1; Presents++; }
    }
    // Call about once a second: turns the counts since the last call into per-process rates.
    public static void Sample() {
        lock (Gate) {
            double t = Watch.Elapsed.TotalSeconds, dt = t - LastT;
            if (dt < 0.25) return;
            LastT = t;
            // rate over the last two samples (~2 s) so a late batch of events can't make it jump
            Rates = Combine(PrevCounts, Counts, PrevDt + dt);
            FlipRates = Combine(PrevFlips, Flips, PrevDt + dt);
            PrevCounts = Counts; Counts = new Dictionary<int, long>();
            PrevFlips = Flips; Flips = new Dictionary<int, long>();
            PrevDt = dt;
            Samples++;
        }
        // narrow kernel keywords gave no flips after a few seconds: listen to all of them instead
        if (!Wide && Samples >= 4 && FlipEvents == 0 && Session != 0) {
            Guid g = DxgKrnlGuid;
            EnableTraceEx2(Session, ref g, 1, 4, ulong.MaxValue, 0, 0, IntPtr.Zero);
            Wide = true;
        }
    }
    static int Samples;
    static Dictionary<int, long> PrevCounts = new Dictionary<int, long>(), PrevFlips = new Dictionary<int, long>();
    static double PrevDt;
    static Dictionary<int, double> Combine(Dictionary<int, long> a, Dictionary<int, long> b, double secs) {
        var r = new Dictionary<int, double>();
        foreach (var kv in a) r[kv.Key] = kv.Value / secs;
        foreach (var kv in b) { double v; r.TryGetValue(kv.Key, out v); r[kv.Key] = v + kv.Value / secs; }
        return r;
    }
    public static bool WideKernel { get { return Wide; } }
    // screen redraws per second: flips issued by DWM (the desktop compositor)
    public static double FlipRateOf(int pid) { lock (Gate) { double r; return FlipRates.TryGetValue(pid, out r) ? r : 0; } }
    // busiest presenters as "pid=rate" pairs (for the stats file, to compare against other overlays)
    public static string[] Top(int n) {
        lock (Gate) {
            var list = new List<KeyValuePair<int, double>>(Rates);
            list.Sort((a, b) => b.Value.CompareTo(a.Value));
            var r = new List<string>();
            for (int i = 0; i < list.Count && i < n; i++) if (list[i].Value >= 1) r.Add(list[i].Key + "=" + list[i].Value.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture));
            return r.ToArray();
        }
    }
    public static double RateOf(int pid) { lock (Gate) { double r; return Rates.TryGetValue(pid, out r) ? r : 0; } }
    public static int ForegroundPid() { uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid); return (int)pid; }
}
'@
if (-not ('ArcaneFps' -as [type])) { Add-Type -TypeDefinition $FpsSource -Language CSharp }


[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Arcane Monitor" Width="320" Height="700" SizeToContent="Manual"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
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
  <Grid x:Name="Root" Margin="14">
    <Border x:Name="Shell" CornerRadius="20" BorderThickness="1.5">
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
        <Grid x:Name="FpsRow" Margin="0,4,0,0"/>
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
      <StackPanel x:Name="StatusBlock" Margin="0,10,0,0">
        <!-- shown while the FPS gauge is overclocked (past 60), crackling above the normal status -->
        <TextBlock x:Name="Zap" FontFamily="Segoe UI Symbol, $Serif" FontSize="11" FontWeight="Bold" Foreground="#9FF4FF"
                   HorizontalAlignment="Center" Margin="0,0,0,3" Visibility="Collapsed">
          <TextBlock.Effect><DropShadowEffect Color="#55E6FF" BlurRadius="12" ShadowDepth="0" Opacity="1"/></TextBlock.Effect>
          <TextBlock.RenderTransform><TranslateTransform/></TextBlock.RenderTransform>
        </TextBlock>
        <TextBlock x:Name="Status" FontFamily="$Serif" FontSize="9" Foreground="#625886"
                   HorizontalAlignment="Center" TextTrimming="CharacterEllipsis" Text="summoning the spirits&#x2026;"/>
      </StackPanel>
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
               'SecTemp', 'TempPanel', 'SecDisk', 'DiskSpark', 'DiskA', 'DiskB', 'SecNet', 'NetSpark', 'NetA', 'NetB', 'Status',
               'FpsRow', 'StatusBlock', 'Zap') { $ui[$n] = $win.FindName($n) }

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
    New-Object Windows.Media.Animation.DoubleAnimation -ArgumentList $from, $to, (New-Object Windows.Duration ([TimeSpan]::FromSeconds($seconds)))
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
                              Disp = 0.0; Target = 0.0; HasValue = $false; Kind = '' }
    [void]$script:Gauges.Add($obj)
    $obj
}
# value -> 0..100 for the charts (the FPS gauge counts one ring per 60 fps)
function Get-GaugePct($gauge, [double]$v) { if ($gauge.Kind -eq 'fps') { $v / 60 * 100 } else { $v } }

# ---- FPS gauge: 0-60 is the first lap; overclocking laps the ring again, each lap hotter, up to 300
$FpsLap = 60
# overclock laps 2-5: 61-120 yellow, 121-180 orange, 181-240 red, 241-300 hot purple
$OverLaps = @(
    @{ C = '#FFE14D'; Glow = '#FFF3A0'; Bolt = '#FFF8D0'; W = 4.2 },
    @{ C = '#FF9A2E'; Glow = '#FFC27A'; Bolt = '#FFE2B8'; W = 3.6 },
    @{ C = '#FF3B3B'; Glow = '#FF8A7A'; Bolt = '#FFD0C8'; W = 3.0 },
    @{ C = '#D94DFF'; Glow = '#F2A0FF'; Bolt = '#F8DDFF'; W = 2.4 }
)
$FpsMaxLap = 1 + $OverLaps.Count      # 5 laps = 300 fps
function Get-LapGeometry([double]$c, [double]$r, [double]$pct) {
    if ($pct -ge 99.95) { return New-Object Windows.Media.EllipseGeometry -ArgumentList (New-Object Windows.Point $c, $c), $r, $r }
    Get-ArcGeometry $c $r $pct
}
function Add-FpsParts($gauge) {
    $ring = $gauge.Layers[0]; $sz = $gauge.Grid.Width
    # each overclock lap is drawn over the last, a little thinner, so the earlier laps show at its edges
    $arcs = @(for ($k = 0; $k -lt $OverLaps.Count; $k++) {
        $spec = $OverLaps[$k]
        $p = New-Object Windows.Shapes.Path
        $p.Width = $sz; $p.Height = $sz; $p.Stroke = New-Brush $spec.C; $p.StrokeThickness = $spec.W
        $p.StrokeStartLineCap = 'Round'; $p.StrokeEndLineCap = 'Round'; $p.Effect = New-Glow $spec.Glow 12 1
        $ring.Children.Insert(4 + $k, $p)     # above lap 1, under the motes
        $p
    })
    $sparks = New-Object Windows.Controls.Canvas
    $sparks.Width = $sz; $sparks.Height = $sz; $sparks.IsHitTestVisible = $false
    $bolts = @(for ($k = 0; $k -lt 8; $k++) {
        $b = New-Object Windows.Shapes.Path
        $b.Stroke = New-Brush '#FFFFFF'; $b.StrokeThickness = 1.3; $b.StrokeLineJoin = 'Bevel'
        $b.Effect = New-Glow '#FFFFFF' 8 1; $b.Opacity = 0
        [void]$sparks.Children.Add($b); $b
    })
    # lightning lives on its own layer above every shape (not inside the ring), so it shows in abstract mode too
    $gauge.Grid.Children.Insert($gauge.Grid.Children.Count - 1, $sparks)    # under the number in the centre

    # abstract shapes get their own brushes: the current lap's colour, and the previous lap's for the vessel
    $alt = New-Object Windows.Media.SolidColorBrush (Get-LoadColor 0)
    $prevB = New-Object Windows.Media.SolidColorBrush (Get-LoadColor 0)
    $prevDim = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromArgb(90, 95, 242, 224))
    foreach ($rc in $gauge.BarRects) { $rc.Fill = $alt }
    $gauge.Pie.Fill = $alt; $gauge.OrbFill.Fill = $alt
    foreach ($el in @($gauge.Layers[2].Children) + @($gauge.Layers[3].Children)) {
        if ($el -is [Windows.Shapes.Ellipse] -and $el.Stroke -eq $gauge.Brush) { $el.Stroke = $prevB }    # pie rim, orb rim
    }
    $gauge | Add-Member -NotePropertyMembers @{ LapArcs = $arcs; Bolts = $bolts; Sparks = $sparks; AltBrush = $alt; PrevBrush = $prevB; PrevDim = $prevDim }
}
function Get-FpsLap([double]$f) { [int][math]::Min($FpsMaxLap, [math]::Floor([math]::Max(0, $f - 0.001) / $FpsLap) + 1) }
# lap number, how full the current lap is (0-100), its colour, and the colour of the lap before it
function Get-FpsLapInfo([double]$f) {
    $f = [math]::Max(0, $f)
    $lap = Get-FpsLap $f
    $pct = if ($f -ge $FpsMaxLap * $FpsLap) { 100 } else { [math]::Min(100, ($f - ($lap - 1) * $FpsLap) / $FpsLap * 100) }
    if ($lap -eq 1) { $col = Get-LoadColor (100 - $pct); $prev = $col }
    else {
        $col = New-Color $OverLaps[$lap - 2].C
        $prev = if ($lap -eq 2) { Get-LoadColor 0 } else { New-Color $OverLaps[$lap - 3].C }
    }
    @{ Lap = $lap; Pct = $pct; Color = $col; Prev = $prev }
}
function Update-FpsVisual($gauge) {
    $f = [math]::Max(0, $gauge.Disp)
    $p1 = [math]::Min(100, $f / $FpsLap * 100)
    $gauge.Arc.Data = Get-LapGeometry $gauge.C $gauge.R $p1
    for ($k = 0; $k -lt $gauge.LapArcs.Count; $k++) {
        $pk = [math]::Max(0, [math]::Min(100, ($f - ($k + 1) * $FpsLap) / $FpsLap * 100))
        $gauge.LapArcs[$k].Data = Get-LapGeometry $gauge.C $gauge.R $pk
    }
    $col = Get-LoadColor (100 - $p1)     # first lap: crimson at a crawl, calm teal at a full 60
    $gauge.Brush.Color = $col; $gauge.Glow.Color = $col
    $gauge.Value.Text = if ($gauge.HasValue) { '{0:0}' -f $f } else { '—' }
}
# a jagged lightning bolt leaping off the ring at angle $ang (radians)
function New-BoltGeometry([double]$c, [double]$r, [double]$ang, [double]$len) {
    $dir = if ($rndE.Next(3) -eq 0) { -1 } else { 1 }        # mostly outward, sometimes inward
    $sb = New-Object System.Text.StringBuilder
    $rad = $r; $a = $ang
    [void]$sb.Append([string]::Format($Inv, 'M {0:0.0},{1:0.0}', ($c + $rad * [math]::Sin($a)), ($c - $rad * [math]::Cos($a))))
    for ($k = 0; $k -lt 4; $k++) {
        $rad += $dir * $len / 4
        $a += ($rndE.NextDouble() - 0.5) * 0.22
        [void]$sb.Append([string]::Format($Inv, ' L {0:0.0},{1:0.0}', ($c + $rad * [math]::Sin($a)), ($c - $rad * [math]::Cos($a))))
    }
    [Windows.Media.Geometry]::Parse($sb.ToString())
}
# status text per mysticism level; {0} = lightning glyphs (more each lap), {1} = lap number
$ZapText = @('OVERCLOCK  x{1}', '{0} OVERCLOCKED {0}  x{1}', '{0} OVERCLOCKED {0}  x{1}', '{0} THE TEMPO IS OVERCHARGED {0}  x{1}',
             '{0} PIXIE LIGHTNING {0}  x{1}', '{0} MANA SURGE {0}  x{1}')
function Update-Electric([double]$t, [int]$lvl) {
    $g = $Dials.Fps
    $over = $g.HasValue -and $g.Disp -gt $FpsLap
    if (-not $over) {
        if ($ui.Zap.Visibility -ne 'Collapsed') {
            $ui.Zap.Visibility = 'Collapsed'
            foreach ($b in $g.Bolts) { $b.Opacity = 0 }
            foreach ($a in $g.LapArcs) { $a.Opacity = 1 }
        }
        return
    }
    $lap = Get-FpsLap $g.Disp
    $spec = $OverLaps[$lap - 2]
    $lapCol = New-Color $spec.C
    $txt = $ZapText[$lvl] -f ('⚡' * ($lap - 1)), $lap
    if ($ui.Zap.Text -ne $txt) { $ui.Zap.Text = $txt }
    $ui.Zap.Visibility = 'Visible'
    $ui.Zap.Effect.Color = $lapCol
    $zt = $ui.Zap.RenderTransform
    if ($lvl -eq 0) {     # Mundane: the status still shows in the lap colour, without the crackle
        $ui.Zap.Foreground.Color = $lapCol; $ui.Zap.Opacity = 1; $zt.X = 0; $ui.Zap.Effect.Opacity = 0
        foreach ($b in $g.Bolts) { $b.Opacity = 0 }
        return
    }
    # the status crackles: flickers, jitters, and flashes between the lap colour and white
    $ui.Zap.Effect.Opacity = 1
    $ui.Zap.Opacity = if ($rndE.NextDouble() -lt 0.08) { 0.25 } else { 0.7 + 0.3 * $rndE.NextDouble() }
    $zt.X = ($rndE.NextDouble() - 0.5) * 1.2 * ($lap - 1)
    $ui.Zap.Foreground.Color = if ($rndE.NextDouble() -lt 0.25) { [Windows.Media.Colors]::White } else { $lapCol }
    $ui.Zap.Effect.BlurRadius = 8 + 14 * $rndE.NextDouble()
    $top = $g.LapArcs[$lap - 2]
    $top.Opacity = 0.65 + 0.35 * $rndE.NextDouble()
    # lightning in the lap colour leaps off the ring; one bolt likes to ride the tip of the current lap
    $head = if ($g.Disp -ge $FpsMaxLap * $FpsLap) { $rndE.NextDouble() * 2 * [math]::PI } else { (($g.Disp % $FpsLap) / $FpsLap) * 2 * [math]::PI }
    $chance = [math]::Min(0.9, @(0, 0.12, 0.25, 0.35, 0.35, 0.6)[$lvl] * (0.6 + 0.4 * ($lap - 1)))
    for ($k = 0; $k -lt $g.Bolts.Count; $k++) {
        $b = $g.Bolts[$k]
        if ($k -lt 2 + 2 * ($lap - 1) -and $rndE.NextDouble() -lt $chance) {
            $ang = if ($k -eq 0) { $head } else { $rndE.NextDouble() * 2 * [math]::PI }
            $b.Data = New-BoltGeometry $g.C $g.R $ang (9 + $rndE.NextDouble() * 6 + 2.5 * $lap)
            $b.Stroke.Color = if ($rndE.Next(3) -eq 0) { [Windows.Media.Colors]::White } else { New-Color $spec.Bolt }
            $b.Effect.Color = $lapCol
            $b.Opacity = 1
        } else { $b.Opacity *= 0.5 }
    }
}

function Update-GaugeVisual($gauge) {
    if ($gauge.Kind -eq 'fps') { Update-FpsVisual $gauge; return }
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
    $isFps = $gauge.Kind -eq 'fps'
    for ($k = 0; $k -lt $n; $k++) {
        $idx = $cnt - $n + $k
        if ($isFps) {      # each bar refills per lap and wears the colour of the lap its reading was in
            $li = Get-FpsLapInfo $(if ($idx -ge 0) { $h[$idx] * $FpsLap / 100 } else { 0 })
            $v = $li.Pct
            $gauge.BarRects[$k].Fill = New-Object Windows.Media.SolidColorBrush $li.Color
        } else {
            $v = if ($idx -ge 0) { [math]::Max(0, [math]::Min(100, $h[$idx])) } else { 0 }
        }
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
    if ($gauge.Kind -eq 'fps') { Update-FpsAltForms $gauge $t; return }
    $p = [math]::Max(0, [math]::Min(100, (Get-GaugePct $gauge $gauge.Disp))); $c = $gauge.C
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
# FPS gauge in abstract mode: every shape refills from empty on each lap, in that lap's colour;
# the vessel (pie rim, orb rim, unlit rays) keeps the previous lap's colour so you can see it lapped
function Update-FpsAltForms($gauge, [double]$t) {
    $li = Get-FpsLapInfo $gauge.Disp; $p = $li.Pct; $c = $gauge.C
    $gauge.AltBrush.Color = $li.Color
    $gauge.PrevBrush.Color = $li.Prev
    if ($gauge.Form -eq 2 -or $gauge.Layers[2].Opacity -gt 0) { $gauge.Pie.Data = Get-PieGeometry $c $gauge.R $p }
    if ($gauge.Form -eq 3 -or $gauge.Layers[3].Opacity -gt 0) {
        $ro = $gauge.RO; $y0 = $c + $ro - 2 * $ro * $p / 100
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append([string]::Format($Inv, 'M {0:0.0},{1:0.0}', ($c - $ro), ($c + $ro)))
        for ($k = 0; $k -le 12; $k++) {
            $x = $c - $ro + $k * $ro / 6
            [void]$sb.Append([string]::Format($Inv, ' L {0:0.0},{1:0.0}', $x, ($y0 + 2.6 * [math]::Sin($x * 0.11 + $t * (3.2 + $li.Lap)))))
        }
        [void]$sb.Append([string]::Format($Inv, ' L {0:0.0},{1:0.0} Z', ($c + $ro), ($c + $ro)))
        $gauge.OrbFill.Data = [Windows.Media.Geometry]::Parse($sb.ToString())
    }
    $lit = [int][math]::Round($p / 100 * $gauge.SunLines.Count)
    $key = $lit + 100 * $li.Lap
    if ($key -ne $gauge.Lit) {
        $unlit = if ($li.Lap -gt 1) { $gauge.PrevDim } else { $gauge.Dim }
        $gauge.PrevDim.Color = [Windows.Media.Color]::FromArgb(90, $li.Prev.R, $li.Prev.G, $li.Prev.B)
        for ($k = 0; $k -lt $gauge.SunLines.Count; $k++) { $gauge.SunLines[$k].Stroke = if ($k -lt $lit) { $gauge.AltBrush } else { $unlit } }
        $gauge.Lit = $key
    }
    foreach ($ag in $gauge.AltGlows) { $ag.Color = $li.Color }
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

# FPS of the game / app in the foreground. With one GPU it sits beside it; with more it gets its own row.
$Dials.Fps = New-Gauge @('FPS', 'TEMPO  ·  fps', 'TEMPO  ·  fps', 'THE TEMPO', 'THE FAIRY WALTZ', 'ZOOM!!') 116 9
$Dials.Fps.Kind = 'fps'
Add-FpsParts $Dials.Fps
if ($gpuCount -eq 1) { $ui.GpuRow.Columns = 2; [void]$ui.GpuRow.Children.Add($Dials.Fps.Root) }
else { [void]$ui.FpsRow.Children.Add($Dials.Fps.Root) }
$ui.Zap.Foreground = New-Brush '#9FF4FF'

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

# ---------------------------------------------------------------- particles (Eldritch and up)
# Embers = layer behind the stats; Chaos = layer ON TOP of the stats (Wild Magic only).
$script:Particles = New-Object System.Collections.ArrayList
$script:Next = @{ Glyph = 0.0; Streak = 0.0; Ripple = 0.0; Burst = 0.0 }
$rndE = New-Object Random

function Add-Glyph($canvas, [string]$set, [double]$x, [double]$y, [double]$vx, [double]$vy, [double]$size, $color,
                   [double]$span, [double]$maxOp, [double]$vr, [bool]$glow, [double]$sway = 0) {
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = [string]$set[$rndE.Next($set.Length)]
    $tb.FontFamily = $GlyphFont; $tb.FontSize = $size
    $tb.Foreground = New-Object Windows.Media.SolidColorBrush $color
    if ($glow) { $e = New-Object Windows.Media.Effects.DropShadowEffect; $e.Color = $color; $e.BlurRadius = 8; $e.ShadowDepth = 0; $tb.Effect = $e }
    $tb.Opacity = 0
    $rt = $null
    if ($vr -ne 0) { $rt = New-Object Windows.Media.RotateTransform; $tb.RenderTransformOrigin = New-Object Windows.Point 0.5, 0.5; $tb.RenderTransform = $rt }
    [Windows.Controls.Canvas]::SetLeft($tb, $x); [Windows.Controls.Canvas]::SetTop($tb, $y)
    [void]$canvas.Children.Add($tb)
    [void]$script:Particles.Add([pscustomobject]@{ Kind = 'glyph'; El = $tb; Canvas = $canvas; X = $x; Y = $y; Vx = $vx; Vy = $vy; Life = 0.0; Span = $span
                                                   MaxOp = $maxOp; Vr = $vr; RT = $rt; Rot = 0.0; Sway = $sway; Ph = $rndE.NextDouble() * 6.28; R0 = 0.0; R1 = 0.0 })
}
function Add-Streak($canvas) {
    $w = $canvas.ActualWidth; $h = $canvas.ActualHeight
    $fromLeft = $rndE.Next(2) -eq 0
    $x = if ($fromLeft) { $rndE.NextDouble() * $w * 0.6 } else { $w * 0.4 + $rndE.NextDouble() * $w * 0.6 }
    $y = $rndE.NextDouble() * $h * 0.5
    $speed = 220 + $rndE.NextDouble() * 220
    $vx = if ($fromLeft) { $speed } else { -$speed }; $vy = $speed * (0.35 + $rndE.NextDouble() * 0.35)
    $lg = New-Object Windows.Media.LinearGradientBrush
    $lg.GradientStops.Add((New-Object Windows.Media.GradientStop ([Windows.Media.Color]::FromArgb(0, 255, 255, 255)), 0))
    $lg.GradientStops.Add((New-Object Windows.Media.GradientStop ([Windows.Media.Color]::FromArgb(255, 255, 255, 255)), 1))
    if ($fromLeft) { $lg.StartPoint = New-Object Windows.Point 0, 0; $lg.EndPoint = New-Object Windows.Point 1, 1 }
    else { $lg.StartPoint = New-Object Windows.Point 1, 0; $lg.EndPoint = New-Object Windows.Point 0, 1 }
    $ln = New-Object Windows.Shapes.Line
    $ln.Stroke = $lg; $ln.StrokeThickness = 1.8; $ln.StrokeEndLineCap = 'Round'
    $ln.Effect = New-Glow '#FFFFFF' 6 0.9
    [void]$canvas.Children.Add($ln)
    [void]$script:Particles.Add([pscustomobject]@{ Kind = 'streak'; El = $ln; Canvas = $canvas; X = $x; Y = $y; Vx = $vx; Vy = $vy; Life = 0.0
                                                   Span = 0.7 + $rndE.NextDouble() * 0.5; MaxOp = 1.0; Vr = 0; RT = $null; Rot = 0.0; Sway = 0; Ph = 0; R0 = 0.0; R1 = 0.0 })
}
function Add-Ripple($canvas, $gauge, [double]$growth, $color, [double]$span, [double]$maxOp) {
    $pt = $gauge.Grid.TranslatePoint((New-Object Windows.Point $gauge.C, $gauge.C), $canvas)
    $el = New-Object Windows.Shapes.Ellipse
    $el.Stroke = New-Object Windows.Media.SolidColorBrush $color; $el.StrokeThickness = 1.5
    $el.Opacity = 0
    [void]$canvas.Children.Add($el)
    [void]$script:Particles.Add([pscustomobject]@{ Kind = 'ripple'; El = $el; Canvas = $canvas; X = $pt.X; Y = $pt.Y; Vx = 0; Vy = 0; Life = 0.0
                                                   Span = $span; MaxOp = $maxOp; Vr = 0; RT = $null; Rot = 0.0; Sway = 0; Ph = 0
                                                   R0 = $gauge.R * 0.95; R1 = $gauge.R * $growth })
}
function Clear-Particles {
    foreach ($p in $script:Particles) { $p.Canvas.Children.Remove($p.El) }
    $script:Particles.Clear()
}

function Update-Particles([double]$t, [double]$dt) {
    $w = $ui.Embers.ActualWidth; $h = $ui.Embers.ActualHeight
    if ($w -lt 50) { return }
    $lvl = $script:Level; $nx = $script:Next; $cnt = $script:Particles.Count
    $gaugeCount = $script:Gauges.Count

    if ($lvl -eq 3) {
        # runes rise like embers
        if ($t -ge $nx.Glyph -and $cnt -lt 14) {
            $nx.Glyph = $t + 0.35 + $rndE.NextDouble() * 0.6
            $col = if ($rndE.Next(3) -eq 0) { New-Color '#FF7FF5E8' } else { New-Color '#FFD7B8FF' }
            Add-Glyph $ui.Embers $Runes (12 + $rndE.NextDouble() * ($w - 24)) ($h - 12) 0 (-(14 + $rndE.NextDouble() * 18)) (9 + $rndE.Next(6)) $col (4 + $rndE.NextDouble() * 3) 0.6 0 $true 6
        }
    }
    elseif ($lvl -eq 4) {
        # pastel sparkles drift up and twirl; the odd shooting star; ripples from the gauges
        if ($t -ge $nx.Glyph -and $cnt -lt 40) {
            $nx.Glyph = $t + 0.08 + $rndE.NextDouble() * 0.15
            Add-Glyph $ui.Embers ($FeySet + $FeySet + $Runes) (10 + $rndE.NextDouble() * ($w - 20)) ($h - 10 - $rndE.NextDouble() * $h * 0.4) `
                      (($rndE.NextDouble() - 0.5) * 16) (-(12 + $rndE.NextDouble() * 24)) (8 + $rndE.NextDouble() * 8) (Get-HueColor ($rndE.NextDouble() * 360) 0.35 1) `
                      (3 + $rndE.NextDouble() * 3) 0.75 (($rndE.NextDouble() - 0.5) * 80) ($rndE.Next(3) -eq 0) 8
        }
        if ($t -ge $nx.Streak) { $nx.Streak = $t + 2 + $rndE.NextDouble() * 2.5; Add-Streak $ui.Embers }
        if ($t -ge $nx.Ripple -and $gaugeCount) {
            $nx.Ripple = $t + 1.2 + $rndE.NextDouble() * 1.4
            Add-Ripple $ui.Embers $script:Gauges[$rndE.Next($gaugeCount)] 1.9 (Get-HueColor ($rndE.NextDouble() * 360) 0.45 1) 1.8 0.6
        }
    }
    elseif ($lvl -eq 5) {
        # everything, everywhere, all at once; a third of it on top of the numbers
        for ($k = 0; $k -lt 3 -and $script:Particles.Count -lt 95; $k++) {
            $ang = $rndE.NextDouble() * 2 * [math]::PI; $spd = 20 + $rndE.NextDouble() * 80
            $onTop = $rndE.NextDouble() -lt 0.33
            Add-Glyph $(if ($onTop) { $ui.Chaos } else { $ui.Embers }) $WildSet ($rndE.NextDouble() * $w) ($rndE.NextDouble() * $h) `
                      ([math]::Cos($ang) * $spd) ([math]::Sin($ang) * $spd) (8 + $rndE.NextDouble() * 16) (Get-HueColor ($rndE.NextDouble() * 360) 0.6 1) `
                      (1.5 + $rndE.NextDouble() * 2) $(if ($onTop) { 0.5 } else { 0.9 }) (($rndE.NextDouble() - 0.5) * 600) ($rndE.Next(5) -eq 0) 0
        }
        if ($t -ge $nx.Streak) { $nx.Streak = $t + 0.25 + $rndE.NextDouble() * 0.45; Add-Streak $(if ($rndE.Next(2) -eq 0) { $ui.Chaos } else { $ui.Embers }) }
        if ($t -ge $nx.Ripple -and $gaugeCount) {
            $nx.Ripple = $t + 0.2 + $rndE.NextDouble() * 0.25
            Add-Ripple $ui.Chaos $script:Gauges[$rndE.Next($gaugeCount)] 2.6 (Get-HueColor ($rndE.NextDouble() * 360) 0.6 1) 1.4 0.45
        }
        if ($t -ge $nx.Burst) {
            # sparkle burst: a ring of glyphs explodes from a random point
            $nx.Burst = $t + 1.2 + $rndE.NextDouble() * 1.3
            $bx = 30 + $rndE.NextDouble() * ($w - 60); $by = 30 + $rndE.NextDouble() * ($h - 60); $hue = $rndE.NextDouble() * 360
            $cv = if ($rndE.Next(2) -eq 0) { $ui.Chaos } else { $ui.Embers }
            for ($k = 0; $k -lt 14; $k++) {
                $ang = $k / 14 * 2 * [math]::PI; $spd = 90 + $rndE.NextDouble() * 60
                Add-Glyph $cv $FeySet $bx $by ([math]::Cos($ang) * $spd) ([math]::Sin($ang) * $spd) (10 + $rndE.NextDouble() * 6) (Get-HueColor ($hue + $k * 25) 0.6 1) 1.2 0.85 360 $false 0
            }
        }
    }

    for ($i = $script:Particles.Count - 1; $i -ge 0; $i--) {
        $p = $script:Particles[$i]; $p.Life += $dt
        if ($p.Life -ge $p.Span) { $p.Canvas.Children.Remove($p.El); $script:Particles.RemoveAt($i); continue }
        $f = $p.Life / $p.Span
        switch ($p.Kind) {
            'glyph' {
                $p.X += $p.Vx * $dt; $p.Y += $p.Vy * $dt
                [Windows.Controls.Canvas]::SetLeft($p.El, $p.X + $p.Sway * [math]::Sin($t * 1.3 + $p.Ph))
                [Windows.Controls.Canvas]::SetTop($p.El, $p.Y)
                if ($p.RT) { $p.Rot += $p.Vr * $dt; $p.RT.Angle = $p.Rot }
                $p.El.Opacity = $p.MaxOp * [math]::Sin([math]::PI * $f)
            }
            'streak' {
                $p.X += $p.Vx * $dt; $p.Y += $p.Vy * $dt
                $p.El.X1 = $p.X - $p.Vx * 0.13; $p.El.Y1 = $p.Y - $p.Vy * 0.13; $p.El.X2 = $p.X; $p.El.Y2 = $p.Y
                $p.El.Opacity = $p.MaxOp * (1 - $f)
            }
            'ripple' {
                $r = $p.R0 + ($p.R1 - $p.R0) * $f
                $p.El.Width = 2 * $r; $p.El.Height = 2 * $r
                [Windows.Controls.Canvas]::SetLeft($p.El, $p.X - $r); [Windows.Controls.Canvas]::SetTop($p.El, $p.Y - $r)
                $p.El.Opacity = $p.MaxOp * (1 - $f)
            }
        }
    }
}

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
    Clear-Particles
    $script:Next = @{ Glyph = 0.0; Streak = 0.0; Ripple = 0.0; Burst = 0.0 }

    # restore anything Wild Magic recolours
    $bs = $ui.Shell.BorderBrush.GradientStops
    for ($i = 0; $i -lt $bs.Count; $i++) { $bs[$i].Color = $script:OrigBorder[$i] }
    $ui.Shell.Background.GradientStops[0].Color = $script:OrigBg
    $ui.Shell.Effect.Color = $script:OrigShell
    foreach ($rt in $script:RainbowTargets) { $rt.El.Foreground = if ($lvl -eq 5) { $script:Rainbow } else { $rt.Orig } }

    $ui.Shell.Effect.Opacity = @(0.12, 0.35, 0.6, 0.9, 1, 1)[$lvl]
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
$VerticalWidth = 320; $HorizontalWidth = 876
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
        & $place $ui.StatusBlock 2 0 3 0 10
        $ui.CoreHeader.Visibility = 'Visible'
        $ui.Frame.Width = $HorizontalWidth
    } else {
        & $place $ui.HeadBlock 0 0 3 0 0
        & $place $ui.CoreBlock 1 0 3 0 0
        & $place $ui.GpuBlock  2 0 3 0 0
        & $place $ui.InfoBlock 3 0 3 0 0
        & $place $ui.StatusBlock 4 0 3 0 10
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
$win.Add_SourceInitialized({ try { [ArcaneAspect]::Attach($win) } catch { Write-UiError $_ } })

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
$miFps = New-Object Windows.Controls.MenuItem; $miFps.Header = 'Game FPS'
$miDemo = New-Object Windows.Controls.MenuItem; $miDemo.Header = 'Preview overclock (demo sweep 0-320)'; $miDemo.IsCheckable = $true
$miDemo.Add_Click({ $script:DemoOn = $miDemo.IsChecked; $script:DemoStart = $script:Clock.Elapsed.TotalSeconds })
$miUnlock = New-Object Windows.Controls.MenuItem; $miUnlock.Header = 'Unlock game FPS (asks for admin once, then sign out/in)'
$miUnlock.Add_Click({
    # adds this user to the built-in "Performance Log Users" group (SID S-1-5-32-559), which may start frame traces
    $cmd = "Add-LocalGroupMember -SID 'S-1-5-32-559' -Member '$env:USERDOMAIN\$env:USERNAME' -ErrorAction SilentlyContinue"
    try {
        Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', $cmd
        $ui.Status.Text = 'FPS unlock requested: sign out and back in, then reopen the widget'
    } catch { $ui.Status.Text = 'FPS unlock cancelled' }
})
$miFps.Add_SubmenuOpened({ $miUnlock.Visibility = if ($script:FpsError) { 'Visible' } else { 'Collapsed' } })
[void]$miFps.Items.Add($miDemo); [void]$miFps.Items.Add($miUnlock)
foreach ($m in $miMyst, $miHoriz, $miAbs, $miFps, $miSize, $miTop, $miStart, $miData) { [void]$menu.Items.Add($m) }
[void]$menu.Items.Add((New-Object Windows.Controls.Separator))
[void]$menu.Items.Add($miClose)
$win.ContextMenu = $menu

# ---------------------------------------------------------------- start the collector
$sync = [hashtable]::Synchronized(@{ Stop = $false; Stats = $null; Error = $null; Fps = $null })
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

    foreach ($gauge in $script:Gauges) { Push-History $gauge (Get-GaugePct $gauge $gauge.Target) }

    $lvl = $script:Level
    if ($lvl -ge 3 -and [DateTime]::Now -ge $script:NextOmen) {
        $ui.Omen.Text = Get-Omen $s
        $ui.Omen.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 (@(0, 0, 0, 1.6, 1.2, 0.4)[$lvl])))
        $script:NextOmen = [DateTime]::Now.AddSeconds(@(0, 0, 0, 9, 6, 2.5)[$lvl])
    }
    $prefix = @('updated', 'attuned', 'attuned', 'the veil is thin', 'the fey are near', 'REALITY IS OPTIONAL')[$lvl]
    $ui.Status.Text = $prefix + '  ·  ' + (Get-Date).ToString('HH:mm:ss') + '  ·  right-click for options'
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
        $lvl = $script:Level
        $mfac = @(0, 0, 0, 1, 1.8, 5)[$lvl]
        foreach ($gauge in $script:Gauges) {
            $d = $gauge.Target - $gauge.Disp
            if ([math]::Abs($d) -gt 0.05) { $gauge.Disp += $d * 0.14; Update-GaugeVisual $gauge }
            elseif (-not $gauge.Arc.Data) { Update-GaugeVisual $gauge }
            if ($lvl -ge 3) {
                $gauge.A1 += $dt * (25 + $gauge.Disp * 3.2) * $mfac     # degrees per second, faster under load
                $gauge.A2 -= $dt * (12 + $gauge.Disp * 1.2) * $mfac
                $r1 = $gauge.A1 * [math]::PI / 180; $r2 = $gauge.A2 * [math]::PI / 180
                [Windows.Controls.Canvas]::SetLeft($gauge.Mote1, $gauge.C + $gauge.R * [math]::Sin($r1) - 2.5)
                [Windows.Controls.Canvas]::SetTop($gauge.Mote1,  $gauge.C - $gauge.R * [math]::Cos($r1) - 2.5)
                [Windows.Controls.Canvas]::SetLeft($gauge.Mote2, $gauge.C + $gauge.RR * [math]::Sin($r2) - 1.5)
                [Windows.Controls.Canvas]::SetTop($gauge.Mote2,  $gauge.C - $gauge.RR * [math]::Cos($r2) - 1.5)
                $gauge.Glow.BlurRadius = 12 + 7 * (1 + [math]::Sin($t * (1.2 + $gauge.Disp / 18) * [math]::Max(1, $mfac / 2)))
            }
            if ($lvl -ge 4) {
                $ph = $gauge.Phase
                if ($lvl -eq 4) {
                    $gauge.TransT.X = 0; $gauge.TransT.Y = 3 * [math]::Sin($t * 1.6 + $ph)
                    $gauge.RotT.Angle = 2 * [math]::Sin($t * 1.1 + $ph)
                    $sc = 1 + 0.02 * [math]::Sin($t * 2 + $ph)
                } else {
                    $gauge.TransT.X = 5 * [math]::Sin($t * 1.7 + $ph); $gauge.TransT.Y = 5 * [math]::Cos($t * 2.2 + $ph)
                    $gauge.RotT.Angle = 10 * [math]::Sin($t * 2.3 + $ph)
                    $sc = 1 + 0.08 * [math]::Sin($t * 3.1 + $ph)
                    $col = Get-HueColor ($t * 140 + $ph * 57 + $gauge.Disp * 2) 0.65 1
                    $gauge.Brush.Color = $col; $gauge.Glow.Color = $col
                }
                $gauge.ScaleT.ScaleX = $sc; $gauge.ScaleT.ScaleY = $sc
                $gauge.MoteGlow.Color = $gauge.Brush.Color
            } elseif ($lvl -eq 3) { $gauge.MoteGlow.Color = $gauge.Brush.Color }
            if ($script:IsAbstract) {
                if ($t -ge $gauge.NextMorph) {     # shape-shift to a different random form
                    $next = $rndE.Next($gauge.Layers.Count - 1); if ($next -ge $gauge.Form) { $next++ }
                    Set-Form $gauge $next
                    $gauge.NextMorph = $t + 6 + $rndE.NextDouble() * 6
                }
                Update-AltForms $gauge $t
            }
        }
        if ($lvl -eq 5) {
            $script:Rainbow.Color = Get-HueColor ($t * 90) 0.45 1
            $bs = $ui.Shell.BorderBrush.GradientStops
            $bs[0].Color = Get-HueColor ($t * 160) 0.7 1; $bs[1].Color = Get-HueColor ($t * 160 + 120) 0.7 0.6; $bs[2].Color = Get-HueColor ($t * 160 + 240) 0.7 1
            $ui.Shell.Background.GradientStops[0].Color = Get-HueColor ($t * 35) 0.75 0.32 242
            $ui.Shell.Effect.Color = Get-HueColor ($t * 160 + 60) 0.8 1
        }
        if ($lvl -ge 3) { Update-Particles $t $dt }
        Update-Electric $t $lvl
    } catch { Write-UiError $_ }
})

# FPS: once a second, read the present rate of whichever process owns the foreground window
$script:FpsError = $null; $script:DemoOn = $false; $script:FrameTick = 0; $script:DemoStart = 0.0; $script:PidNames = @{}
try { $script:FpsError = [ArcaneFps]::Start() } catch { $script:FpsError = "$_" }
function Get-PidName([int]$procId) {
    if (-not $script:PidNames.ContainsKey($procId)) {
        $n = "pid $procId"
        try { $n = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch {}
        if ($script:PidNames.Count -gt 200) { $script:PidNames.Clear() }
        $script:PidNames[$procId] = $n
    }
    $script:PidNames[$procId]
}
$fpsTimer = New-Object Windows.Threading.DispatcherTimer
$fpsTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
$fpsTimer.Add_Tick({
    try {
        $g = $Dials.Fps
        if ($script:DemoOn) {        # preview: sweep 0 -> 320 -> 0 over 30 s to show all five laps
            $fpsTimer.Interval = [TimeSpan]::FromMilliseconds(250)
            $ph = ($script:Clock.Elapsed.TotalSeconds - $script:DemoStart) % 30
            $g.HasValue = $true; $g.Target = if ($ph -lt 15) { $ph / 15 * 320 } else { (30 - $ph) / 15 * 320 }
            $g.Sub.Text = 'demo'; $g.Label.ToolTip = 'FPS preview sweep (right-click > Game FPS to stop)'
            return
        }
        $fpsTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
        if (-not $script:FpsError -and [ArcaneFps]::Running) {
            [ArcaneFps]::Sample()
            $fp = [ArcaneFps]::ForegroundPid()
            $name = Get-PidName $fp
            # A game (or any app that draws itself) in front: its own presents. Otherwise, like the Legion
            # overlay: how often the screen is actually redrawn (flips issued by DWM, the desktop compositor).
            $rate = [ArcaneFps]::RateOf($fp); $src = $fp; $kind = 'app'
            if ($rate -lt 1) {   # apps like Claude/Chrome draw from a helper process with the same name
                foreach ($pr in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
                    $r = [ArcaneFps]::RateOf($pr.Id); if ($r -gt $rate) { $rate = $r; $src = $pr.Id }
                }
            }
            if ($rate -lt 1) {
                if (-not $script:DwmPid -or -not (Get-Process -Id $script:DwmPid -ErrorAction SilentlyContinue)) {
                    $script:DwmPid = (Get-Process dwm -ErrorAction SilentlyContinue | Select-Object -First 1).Id
                }
                if ($script:DwmPid) { $rate = [ArcaneFps]::FlipRateOf($script:DwmPid); $src = $script:DwmPid; $kind = 'desktop' }
            }
            if (-not $script:DwmPid) { $script:DwmPid = (Get-Process dwm -ErrorAction SilentlyContinue | Select-Object -First 1).Id }
            $shown = if ($kind -eq 'desktop') { 'desktop' } elseif ($name.Length -gt 12) { $name.Substring(0, 12) } else { $name }
            $g.HasValue = $true; $g.Target = $rate; $g.Sub.Text = $shown
            $g.Label.ToolTip = "{0}: {1:0.0} frames per second ({2})`nlaps: 0-60, then yellow, orange, red, purple to 300" -f $shown, $rate, $(if ($kind -eq 'desktop') { "screen redraws; front window '$name' draws nothing itself" } else { "pid $src" })
            $sync.Fps = [ordered]@{ value = [math]::Round($rate, 1); kind = $kind; process = $name; pid = $src; source = 'ETW present/flip events'
                                     kernelWide = [ArcaneFps]::WideKernel; flipEvents = [ArcaneFps]::FlipEvents
                                     # every app's own draw rate and the screen's redraw rate, for comparing with other FPS overlays
                                     desktopFps = $(if ($script:DwmPid) { [math]::Round([ArcaneFps]::FlipRateOf($script:DwmPid), 1) } else { $null })
                                     topApps = @(foreach ($e in [ArcaneFps]::Top(6)) { $kv = $e -split '='; [ordered]@{ process = (Get-PidName ([int]$kv[0])); pid = [int]$kv[0]; fps = [double]$kv[1] } }) }
        } else {
            $why = if ($script:FpsError) { $script:FpsError } else { 'the frame trace stopped' }
            $g.HasValue = $false; $g.Target = 0; $g.Sub.Text = 'locked'
            $g.Label.ToolTip = "Game FPS unavailable: $why`nIf you already unlocked it, sign out and back in (or run the widget as administrator)."
            $sync.Fps = [ordered]@{ value = $null; error = $why }
            # retry every 15 s (e.g. the widget was restarted with more rights, or a stale trace was cleared)
            $script:FrameTick++
            if ($script:FrameTick % 15 -eq 0) { try { $script:FpsError = [ArcaneFps]::Start() } catch { $script:FpsError = "$_" } }
        }
    } catch { Write-UiError $_ }
})

Set-Mysticism $startLevel
Set-Layout $startH
Set-Abstract $startAbs
Update-Aspect
if ($FpsDemo) { $script:DemoOn = $true; $miDemo.IsChecked = $true }
$dataTimer.Start(); $animTimer.Start(); $fpsTimer.Start()

$win.Add_Closing({
    $sync.Stop = $true
    $dataTimer.Stop(); $animTimer.Stop(); $fpsTimer.Stop()
    try { [ArcaneFps]::Stop() } catch {}
    try { @{ Left = $win.Left; Top = $win.Top; Scale = $script:Scale; Topmost = $win.Topmost; Mysticism = $script:Level
                Horizontal = $script:IsHorizontal; Abstract = $script:IsAbstract } | ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8 } catch {}
})

[void]$win.ShowDialog()
try { $null = $ps.BeginStop($null, $null) } catch {}
try { $mutex.ReleaseMutex() } catch {}
