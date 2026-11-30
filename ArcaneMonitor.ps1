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
    [switch]$UninstallStartup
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

$Runes = 'ᚠᚢᚦᚨᚱᚲᚷᚹᚺᚾᛁᛃᛇᛈᛉᛊᛏᛒᛖᛗᛚᛜᛞᛟ'
$Serif = 'Palatino Linotype, Georgia, Times New Roman'
$Mono  = 'Cascadia Mono, Consolas'
$RuneFont = 'Segoe UI Historic, Segoe UI Symbol, Segoe UI'

[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Arcane Monitor" Width="320" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="$Serif"/>
      <Setter Property="FontSize" Value="10.5"/>
      <Setter Property="Foreground" Value="#B9A6F0"/>
      <Setter Property="Margin" Value="0,10,0,3"/>
    </Style>
  </Window.Resources>
  <Grid x:Name="Root" Margin="14">
    <Border CornerRadius="20" BorderThickness="1.5">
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
    <StackPanel Margin="18,14,18,12">
      <Grid Margin="0,0,0,6">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <Grid x:Name="Sigil" Width="38" Height="38" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" Margin="11,0,0,0" VerticalAlignment="Center">
          <TextBlock Text="A R C A N E   M O N I T O R" FontFamily="$Serif" FontSize="14" Foreground="#EFE4FF">
            <TextBlock.Effect><DropShadowEffect Color="#B48CFF" BlurRadius="12" ShadowDepth="0" Opacity="0.95"/></TextBlock.Effect>
          </TextBlock>
          <TextBlock x:Name="Subtitle" FontFamily="$RuneFont" FontSize="10" Foreground="#8C7FB8" Margin="1,3,0,0"/>
        </StackPanel>
      </Grid>
      <UniformGrid x:Name="CoreRow" Columns="2"/>
      <TextBlock x:Name="GpuHeader" Style="{StaticResource Section}"/>
      <UniformGrid x:Name="GpuRow" Columns="2"/>
      <TextBlock Text="&#x2727;  EMBERS  &#xB7;  temperature" Style="{StaticResource Section}"/>
      <WrapPanel x:Name="TempPanel"/>
      <TextBlock Text="&#x2727;  FLUX  &#xB7;  disk" Style="{StaticResource Section}"/>
      <Canvas x:Name="DiskSpark" Width="256" Height="28" HorizontalAlignment="Left"/>
      <Grid Margin="0,3,0,0">
        <TextBlock x:Name="DiskA" FontFamily="$Mono" FontSize="11" Foreground="#5FF2E0" HorizontalAlignment="Left"/>
        <TextBlock x:Name="DiskB" FontFamily="$Mono" FontSize="11" Foreground="#B79BFF" HorizontalAlignment="Right"/>
      </Grid>
      <TextBlock Text="&#x2727;  ETHER  &#xB7;  network" Style="{StaticResource Section}"/>
      <Canvas x:Name="NetSpark" Width="256" Height="28" HorizontalAlignment="Left"/>
      <Grid Margin="0,3,0,0">
        <TextBlock x:Name="NetA" FontFamily="$Mono" FontSize="11" Foreground="#5FF2E0" HorizontalAlignment="Left"/>
        <TextBlock x:Name="NetB" FontFamily="$Mono" FontSize="11" Foreground="#B79BFF" HorizontalAlignment="Right"/>
      </Grid>
      <TextBlock x:Name="Status" FontFamily="$Serif" FontSize="9" Foreground="#625886" Margin="0,10,0,0"
                 HorizontalAlignment="Center" Text="summoning the spirits&#x2026;"/>
    </StackPanel>
  </Grid>
</Window>
"@

$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'Root', 'Stars', 'Sigil', 'Subtitle', 'CoreRow', 'GpuHeader', 'GpuRow', 'TempPanel',
               'DiskSpark', 'DiskA', 'DiskB', 'NetSpark', 'NetA', 'NetB', 'Status') { $ui[$n] = $win.FindName($n) }

# ---------------------------------------------------------------- visual helpers
function New-Color([string]$hex) { [Windows.Media.Color][Windows.Media.ColorConverter]::ConvertFromString($hex) }
function New-Brush([string]$hex) { New-Object Windows.Media.SolidColorBrush (New-Color $hex) }
function New-Glow([string]$hex, [double]$blur = 12, [double]$opacity = 0.9) {
    $e = New-Object Windows.Media.Effects.DropShadowEffect
    $e.Color = New-Color $hex; $e.BlurRadius = $blur; $e.ShadowDepth = 0; $e.Opacity = $opacity
    $e
}
function Start-Spin($el, [double]$seconds, [bool]$reverse = $false) {
    $rt = New-Object Windows.Media.RotateTransform
    $el.RenderTransformOrigin = New-Object Windows.Point 0.5, 0.5
    $el.RenderTransform = $rt
    $from = [double]0; $to = [double]360; if ($reverse) { $from = [double]360; $to = [double]0 }
    $a = New-Object Windows.Media.Animation.DoubleAnimation -ArgumentList $from, $to, (New-Object Windows.Duration ([TimeSpan]::FromSeconds($seconds)))
    $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $rt.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $a)
}
function Start-Pulse($el, [double]$from, [double]$to, [double]$seconds, [double]$delay = 0) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation -ArgumentList $from, $to, (New-Object Windows.Duration ([TimeSpan]::FromSeconds($seconds)))
    $a.AutoReverse = $true
    $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $a.BeginTime = [TimeSpan]::FromSeconds($delay)
    $a.EasingFunction = New-Object Windows.Media.Animation.SineEase
    $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $a)
}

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

# A gauge: dotted outer ring, rotating rune circle, glowing arc, value in the centre.
$script:Gauges = New-Object System.Collections.ArrayList
function New-Gauge([string]$Label, [double]$Size = 116, [int]$RuneOffset = 0) {
    $c = $Size / 2; $r = $c - 9
    $root = New-Object Windows.Controls.StackPanel
    $root.HorizontalAlignment = 'Center'; $root.Margin = New-Object Windows.Thickness 0, 2, 0, 2

    $g = New-Object Windows.Controls.Grid
    $g.Width = $Size; $g.Height = $Size

    $outer = New-Object Windows.Shapes.Ellipse
    $outer.Width = $Size - 2; $outer.Height = $Size - 2
    $outer.Stroke = New-Brush '#70B48CFF'; $outer.StrokeThickness = 1
    $outer.StrokeDashArray = New-Object Windows.Media.DoubleCollection (,[double[]](1, 5))
    Start-Spin $outer 60
    [void]$g.Children.Add($outer)

    $track = New-Object Windows.Shapes.Ellipse
    $track.Width = 2 * $r; $track.Height = 2 * $r
    $track.Stroke = New-Brush '#1CFFFFFF'; $track.StrokeThickness = 6
    [void]$g.Children.Add($track)

    $runeCanvas = New-Object Windows.Controls.Canvas
    $runeCanvas.Width = $Size; $runeCanvas.Height = $Size
    $rr = $r - 13
    for ($i = 0; $i -lt 12; $i++) {
        $ch = $Runes[($i + $RuneOffset) % $Runes.Length]
        $tb = New-Text ([string]$ch) $RuneFont ([math]::Max(7, $Size / 14.5)) '#58B48CFF'
        $a = $i / 12 * 2 * [math]::PI
        [Windows.Controls.Canvas]::SetLeft($tb, $c + $rr * [math]::Sin($a) - 3.5)
        [Windows.Controls.Canvas]::SetTop($tb,  $c - $rr * [math]::Cos($a) - 6.5)
        [void]$runeCanvas.Children.Add($tb)
    }
    Start-Spin $runeCanvas 120 $true
    [void]$g.Children.Add($runeCanvas)

    $brush = New-Object Windows.Media.SolidColorBrush (Get-LoadColor 0)
    $glow = New-Glow '#5FF2E0' 14 0.95
    $arc = New-Object Windows.Shapes.Path
    $arc.Width = $Size; $arc.Height = $Size
    $arc.Stroke = $brush; $arc.StrokeThickness = 6
    $arc.StrokeStartLineCap = 'Round'; $arc.StrokeEndLineCap = 'Round'
    $arc.Effect = $glow
    [void]$g.Children.Add($arc)

    $center = New-Object Windows.Controls.StackPanel
    $center.VerticalAlignment = 'Center'; $center.HorizontalAlignment = 'Center'
    $value = New-Text '—' $Mono ([math]::Round($Size / 5.6)) '#F5EEFF'
    $value.HorizontalAlignment = 'Center'
    $value.Effect = New-Glow '#B48CFF' 10 0.8
    $sub = New-Text '' $Mono ([math]::Max(8, $Size / 13)) '#A398CC'
    $sub.HorizontalAlignment = 'Center'
    [void]$center.Children.Add($value); [void]$center.Children.Add($sub)
    [void]$g.Children.Add($center)

    [void]$root.Children.Add($g)
    $lbl = New-Text $Label $Serif 10 '#CDBDF7'
    $lbl.HorizontalAlignment = 'Center'; $lbl.TextTrimming = 'CharacterEllipsis'
    $lbl.MaxWidth = $Size + 10; $lbl.Margin = New-Object Windows.Thickness 0, 3, 0, 0
    [void]$root.Children.Add($lbl)

    $obj = [pscustomobject]@{ Root = $root; Arc = $arc; Brush = $brush; Glow = $glow; Value = $value; Sub = $sub
                              Label = $lbl; C = $c; R = $r; Disp = 0.0; Target = 0.0; HasValue = $false }
    [void]$script:Gauges.Add($obj)
    $obj
}
function Update-GaugeVisual($g) {
    $g.Arc.Data = Get-ArcGeometry $g.C $g.R $g.Disp
    $col = Get-LoadColor $g.Disp
    $g.Brush.Color = $col; $g.Glow.Color = $col
    $g.Value.Text = if ($g.HasValue) { '{0:0}%' -f $g.Disp } else { '—' }
}

# Sparkline: two glowing traces with a soft fill (sqrt scale so small flows still show)
function New-Spark($canvas) {
    $mk = {
        param($hex, $fillHex)
        $line = New-Object Windows.Shapes.Polyline
        $line.Stroke = New-Brush $hex; $line.StrokeThickness = 1.4
        $line.StrokeLineJoin = 'Round'; $line.Effect = New-Glow $hex 6 0.9
        $fill = New-Object Windows.Shapes.Polygon
        $fill.Fill = New-Brush $fillHex
        [void]$canvas.Children.Add($fill); [void]$canvas.Children.Add($line)
        @($line, $fill)
    }
    $base = New-Object Windows.Shapes.Line
    $base.X1 = 0; $base.X2 = $canvas.Width; $base.Y1 = $canvas.Height - 0.5; $base.Y2 = $canvas.Height - 0.5
    $base.Stroke = New-Brush '#22B48CFF'; $base.StrokeThickness = 1
    [void]$canvas.Children.Add($base)
    $a = & $mk '#5FF2E0' '#185FF2E0'
    $b = & $mk '#B79BFF' '#18B79BFF'
    [pscustomobject]@{ Canvas = $canvas; LineA = $a[0]; FillA = $a[1]; LineB = $b[0]; FillB = $b[1]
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
$sigilRing = New-Object Windows.Shapes.Ellipse
$sigilRing.Width = 38; $sigilRing.Height = 38; $sigilRing.Stroke = New-Brush '#B0D7B8FF'; $sigilRing.StrokeThickness = 1.2
$sigilRing.StrokeDashArray = New-Object Windows.Media.DoubleCollection (,[double[]](3, 2, 1, 2))
Start-Spin $sigilRing 24
$sigilInner = New-Object Windows.Shapes.Ellipse
$sigilInner.Width = 26; $sigilInner.Height = 26; $sigilInner.Stroke = New-Brush '#805FF2E0'; $sigilInner.StrokeThickness = 1
$sigilStar = New-Text ([string][char]0x2726) 'Segoe UI Symbol' 15 '#F2E8FF'
$sigilStar.HorizontalAlignment = 'Center'; $sigilStar.VerticalAlignment = 'Center'
$sigilStar.Effect = New-Glow '#C9A2FF' 14 1
Start-Pulse $sigilStar 0.45 1.0 1.8
foreach ($e in $sigilRing, $sigilInner, $sigilStar) { [void]$ui.Sigil.Children.Add($e) }

$ui.Subtitle.Text = "ᛟ  $env:COMPUTERNAME  ᛟ"

$Dials = @{}
$Dials.Cpu = New-Gauge 'MIND  ·  cpu' 116 0
$Dials.Mem = New-Gauge 'WELL  ·  memory' 116 6
[void]$ui.CoreRow.Children.Add($Dials.Cpu.Root)
[void]$ui.CoreRow.Children.Add($Dials.Mem.Root)

$gpuCount = [math]::Max(1, @($Gpus).Count)
$ui.GpuHeader.Text = if ($gpuCount -eq 2) { [char]0x2727 + '  THE TWIN EYES  ·  gpu' } elseif ($gpuCount -gt 2) { [char]0x2727 + '  THE MANY EYES  ·  gpu' } else { [char]0x2727 + '  THE EYE  ·  gpu' }
$ui.GpuRow.Columns = [math]::Min(3, $gpuCount)
$gpuSize = if ($gpuCount -le 2) { 116 } else { 80 }
$Dials.Gpu = @()
for ($i = 0; $i -lt $gpuCount; $i++) {
    $name = if (@($Gpus).Count -gt $i) { Get-ShortGpuName $Gpus[$i].Name } else { "GPU $i" }
    $gg = New-Gauge $name $gpuSize (3 + $i * 5)
    if ($Gpus.Count -gt $i) { $gg.Label.ToolTip = $Gpus[$i].Name }
    [void]$ui.GpuRow.Children.Add($gg.Root)
    $Dials.Gpu += $gg
}

# temperature chips
function New-Chip([string]$label) {
    $b = New-Object Windows.Controls.Border
    $b.CornerRadius = New-Object Windows.CornerRadius 9
    $b.Background = New-Brush '#16FFFFFF'; $b.BorderBrush = New-Brush '#33B48CFF'; $b.BorderThickness = New-Object Windows.Thickness 1
    $b.Padding = New-Object Windows.Thickness 8, 2, 8, 3; $b.Margin = New-Object Windows.Thickness 0, 0, 6, 5
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
    $l = New-Text "$label " $Serif 10 '#9E93C8'; $l.VerticalAlignment = 'Center'
    $v = New-Text '—' $Mono 11.5 '#F5EEFF'; $v.VerticalAlignment = 'Center'
    $brush = New-Brush '#5FF2E0'; $v.Foreground = $brush
    $v.Effect = New-Glow '#5FF2E0' 8 0.8
    [void]$sp.Children.Add($l); [void]$sp.Children.Add($v); $b.Child = $sp
    [void]$ui.TempPanel.Children.Add($b)
    [pscustomobject]@{ Border = $b; Value = $v; Brush = $brush }
}
$Chips = @{ Cpu = New-Chip 'mind'; Gpu = @() }
for ($i = 0; $i -lt $gpuCount; $i++) { $Chips.Gpu += New-Chip ("eye " + ($i + 1)) }
$Chips.Zone = New-Chip 'zone'
$Chips.Zone.Border.Visibility = 'Collapsed'
function Set-Chip($chip, $temp, [string]$source, [string]$prefix = '') {
    if ($null -eq $temp) { $chip.Value.Text = '—'; $chip.Border.ToolTip = 'no sensor reading - run LibreHardwareMonitor with its web server on (see README)'; return }
    $chip.Value.Text = ('{0}{1:0}°' -f $prefix, $temp)
    $col = Get-TempColor $temp
    $chip.Brush.Color = $col; $chip.Value.Effect.Color = $col
    $chip.Border.ToolTip = "source: $source"
}

$Spark = @{ Disk = (New-Spark $ui.DiskSpark); Net = (New-Spark $ui.NetSpark) }

# star field behind everything
$script:StarsMade = $false
$ui.Stars.Add_SizeChanged({
    $w = $ui.Stars.ActualWidth; $h = $ui.Stars.ActualHeight
    $ui.Stars.Clip = New-Object Windows.Media.RectangleGeometry -ArgumentList (New-Object Windows.Rect 0, 0, $w, $h), ([double]20), ([double]20)
    if ($script:StarsMade -or $w -lt 50) { return }
    $script:StarsMade = $true
    $rnd = New-Object Random
    for ($i = 0; $i -lt 26; $i++) {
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

# ---------------------------------------------------------------- settings / window behaviour
$settings = $null
try { if (Test-Path $SettingsPath) { $settings = Get-Content $SettingsPath -Raw | ConvertFrom-Json } } catch {}
$vs = @{ L = [Windows.SystemParameters]::VirtualScreenLeft; T = [Windows.SystemParameters]::VirtualScreenTop
         W = [Windows.SystemParameters]::VirtualScreenWidth; H = [Windows.SystemParameters]::VirtualScreenHeight }
if ($settings -and $settings.Left -ge $vs.L -and $settings.Left -lt ($vs.L + $vs.W - 60) -and $settings.Top -ge $vs.T -and $settings.Top -lt ($vs.T + $vs.H - 60)) {
    $win.WindowStartupLocation = 'Manual'; $win.Left = $settings.Left; $win.Top = $settings.Top
    if ($null -ne $settings.Topmost) { $win.Topmost = [bool]$settings.Topmost }
} else {
    $wa = [Windows.SystemParameters]::WorkArea
    $win.WindowStartupLocation = 'Manual'; $win.Left = $wa.Right - 340; $win.Top = $wa.Top + 10
}

$win.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch {} })

$menu = New-Object Windows.Controls.ContextMenu
$miTop = New-Object Windows.Controls.MenuItem; $miTop.Header = 'Always on top'; $miTop.IsCheckable = $true; $miTop.IsChecked = $win.Topmost
$miTop.Add_Click({ $win.Topmost = $miTop.IsChecked })
$miStart = New-Object Windows.Controls.MenuItem; $miStart.Header = 'Start with Windows'; $miStart.IsCheckable = $true; $miStart.IsChecked = (Test-Path $StartupLink)
$miStart.Add_Click({ try { Set-Startup $miStart.IsChecked } catch { $miStart.IsChecked = (Test-Path $StartupLink) } })
$miData = New-Object Windows.Controls.MenuItem; $miData.Header = 'Open stats folder'
$miData.Add_Click({ Start-Process explorer.exe $AppDir })
$miClose = New-Object Windows.Controls.MenuItem; $miClose.Header = 'Dismiss the spirits (close)'
$miClose.Add_Click({ $win.Close() })
foreach ($m in $miTop, $miStart, $miData) { [void]$menu.Items.Add($m) }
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

    $ui.Status.Text = 'attuned  ·  ' + (Get-Date).ToString('HH:mm:ss') + '  ·  right-click for options'
}

$dataTimer = New-Object Windows.Threading.DispatcherTimer
$dataTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$dataTimer.Add_Tick({
    try {
        $s = $sync.Stats
        if ($s -and $s.timestamp -ne $script:LastStamp) { $script:LastStamp = $s.timestamp; Update-FromStats $s }
        elseif ($sync.Error) { $ui.Status.Text = 'the spirits falter: ' + $sync.Error }
    } catch {
        $ui.Status.Text = "render error: $_"
        try { "$(Get-Date -f s) $_`n$($_.InvocationInfo.PositionMessage)" | Add-Content (Join-Path $AppDir 'error.log') } catch {}
    }
})

# eases each arc toward its target so values flow instead of jumping
$animTimer = New-Object Windows.Threading.DispatcherTimer
$animTimer.Interval = [TimeSpan]::FromMilliseconds(40)
$animTimer.Add_Tick({
    foreach ($g in $script:Gauges) {
        $d = $g.Target - $g.Disp
        if ([math]::Abs($d) -gt 0.05) { $g.Disp += $d * 0.14; Update-GaugeVisual $g }
        elseif (-not $g.Arc.Data) { Update-GaugeVisual $g }
    }
})

foreach ($g in $script:Gauges) { Update-GaugeVisual $g }
$dataTimer.Start(); $animTimer.Start()

$win.Add_Closing({
    $sync.Stop = $true
    $dataTimer.Stop(); $animTimer.Stop()
    try { @{ Left = $win.Left; Top = $win.Top; Topmost = $win.Topmost } | ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8 } catch {}
})

[void]$win.ShowDialog()
try { $null = $ps.BeginStop($null, $null) } catch {}
try { $mutex.ReleaseMutex() } catch {}
