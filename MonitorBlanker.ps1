#Requires -Version 5.1
<#
  Monitor Blanker
  Blanks (black screen or a dim drifting clock) any monitor you haven't used for a while.
  "Used" = the mouse pointer is on it, or the active window is on it.
  Blanking pauses while any app on your "don't blank" list is running.
  Monitors set to "turn off" are removed from the Windows desktop instead, all together once every one of them
  is idle, so they sleep and the GPU can idle. The exact layout is saved and put back, so their order never changes.
  Bring them back with Ctrl+Alt+M, the tray icon, pushing the mouse against their edge, or a listed app starting.
  Right-click the tray icon to choose which monitors, the delay, the style and the app list.
  Settings: %APPDATA%\MonitorBlanker\config.json
#>

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show(
        "Windows is running PowerShell in restricted mode on this PC (App Control / Constrained Language), so Monitor Blanker can't start.",
        'Monitor Blanker') | Out-Null
    return
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$csharp = @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace MonitorBlanker
{
    public static class Native
    {
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
        [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder name, int max);

        [StructLayout(LayoutKind.Sequential)] public struct PT { public int X; public int Y; }
        [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(PT pt, uint flags);

        // Live check (not cached): is this point on any monitor that's part of the desktop?
        public static bool IsOnDesktop(int x, int y)
        {
            var p = new PT();
            p.X = x; p.Y = y;
            return MonitorFromPoint(p, 0 /* MONITOR_DEFAULTTONULL */) != IntPtr.Zero;
        }

        public static string ClassOf(IntPtr hWnd)
        {
            var sb = new StringBuilder(256);
            GetClassName(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        public static uint ProcessOf(IntPtr hWnd)
        {
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            return pid;
        }

        // ---- Monitor friendly names via the DisplayConfig API ----
        [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint LowPart; public int HighPart; }

        [StructLayout(LayoutKind.Sequential)]
        public struct PATH_SOURCE_INFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }

        [StructLayout(LayoutKind.Sequential)] public struct RATIONAL { public uint Numerator; public uint Denominator; }

        [StructLayout(LayoutKind.Sequential)]
        public struct PATH_TARGET_INFO
        {
            public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology;
            public uint rotation; public uint scaling; public RATIONAL refreshRate; public uint scanLineOrdering;
            public int targetAvailable; public uint statusFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct PATH_INFO { public PATH_SOURCE_INFO sourceInfo; public PATH_TARGET_INFO targetInfo; public uint flags; }

        [StructLayout(LayoutKind.Explicit, Size = 64)]
        public struct MODE_INFO
        {
            [FieldOffset(0)] public uint infoType;
            [FieldOffset(4)] public uint id;
            [FieldOffset(8)] public LUID adapterId;
            // The rest of the 64-byte union, declared so copies keep every byte.
            [FieldOffset(16)] public uint u0; [FieldOffset(20)] public uint u1; [FieldOffset(24)] public uint u2; [FieldOffset(28)] public uint u3;
            [FieldOffset(32)] public uint u4; [FieldOffset(36)] public uint u5; [FieldOffset(40)] public uint u6; [FieldOffset(44)] public uint u7;
            [FieldOffset(48)] public uint u8; [FieldOffset(52)] public uint u9; [FieldOffset(56)] public uint u10; [FieldOffset(60)] public uint u11;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct DEVICE_INFO_HEADER { public uint type; public uint size; public LUID adapterId; public uint id; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct TARGET_DEVICE_NAME
        {
            public DEVICE_INFO_HEADER header;
            public uint flags; public uint outputTechnology; public ushort edidManufactureId; public ushort edidProductCodeId;
            public uint connectorInstance;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct SOURCE_DEVICE_NAME
        {
            public DEVICE_INFO_HEADER header;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string viewGdiDeviceName;
        }

        [DllImport("user32.dll")] public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);
        [DllImport("user32.dll")] public static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] PATH_INFO[] paths, ref uint numModes, [Out] MODE_INFO[] modes, IntPtr topology);
        [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref TARGET_DEVICE_NAME info);
        [DllImport("user32.dll")] public static extern int DisplayConfigGetDeviceInfo(ref SOURCE_DEVICE_NAME info);

        // "\\.\DISPLAY3"-style name for a display source, or "" if unknown.
        public static string SourceNameOf(LUID adapterId, uint sourceId)
        {
            var src = new SOURCE_DEVICE_NAME();
            src.header.type = 1; // GET_SOURCE_NAME
            src.header.size = (uint)Marshal.SizeOf(typeof(SOURCE_DEVICE_NAME));
            src.header.adapterId = adapterId;
            src.header.id = sourceId;
            if (DisplayConfigGetDeviceInfo(ref src) != 0 || src.viewGdiDeviceName == null) return "";
            return src.viewGdiDeviceName;
        }

        // Returns e.g. "\\.\DISPLAY1" -> "AW3423DWF". Empty if anything fails.
        public static Dictionary<string, string> GetMonitorNames()
        {
            var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                const uint QDC_ONLY_ACTIVE_PATHS = 2;
                uint np, nm;
                if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out np, out nm) != 0) return result;
                var paths = new PATH_INFO[np];
                var modes = new MODE_INFO[nm];
                if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref np, paths, ref nm, modes, IntPtr.Zero) != 0) return result;
                for (int i = 0; i < np; i++)
                {
                    var src = new SOURCE_DEVICE_NAME();
                    src.header.type = 1; // GET_SOURCE_NAME
                    src.header.size = (uint)Marshal.SizeOf(typeof(SOURCE_DEVICE_NAME));
                    src.header.adapterId = paths[i].sourceInfo.adapterId;
                    src.header.id = paths[i].sourceInfo.id;
                    if (DisplayConfigGetDeviceInfo(ref src) != 0) continue;

                    var tgt = new TARGET_DEVICE_NAME();
                    tgt.header.type = 2; // GET_TARGET_NAME
                    tgt.header.size = (uint)Marshal.SizeOf(typeof(TARGET_DEVICE_NAME));
                    tgt.header.adapterId = paths[i].targetInfo.adapterId;
                    tgt.header.id = paths[i].targetInfo.id;
                    if (DisplayConfigGetDeviceInfo(ref tgt) != 0) continue;

                    if (!string.IsNullOrEmpty(src.viewGdiDeviceName) && !result.ContainsKey(src.viewGdiDeviceName))
                        result[src.viewGdiDeviceName] = tgt.monitorFriendlyDeviceName;
                }
            }
            catch { }
            return result;
        }
    }

    // Turns monitors off by applying Windows' display layout without them, and back on by re-applying
    // the exact saved layout. The layout is tied to the physical monitors and connectors, so position
    // and order come back exactly, even though Windows may renumber DISPLAY1/2/3 meanwhile.
    public static class Topology
    {
        [DllImport("user32.dll")]
        static extern int SetDisplayConfig(uint numPaths, [In] Native.PATH_INFO[] paths, uint numModes, [In] Native.MODE_INFO[] modes, uint flags);

        const uint QDC_ONLY_ACTIVE_PATHS = 0x2;
        const uint SDC_TOPOLOGY_EXTEND = 0x4, SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x20, SDC_APPLY = 0x80;
        const uint SDC_SAVE_TO_DATABASE = 0x200, SDC_ALLOW_CHANGES = 0x400;
        const uint INVALID_INDEX = 0xFFFFFFFF;

        static Native.PATH_INFO[] savedPaths;
        static Native.MODE_INFO[] savedModes;

        public static bool HasSaved { get { return savedPaths != null; } }

        static bool Query(out Native.PATH_INFO[] paths, out Native.MODE_INFO[] modes)
        {
            paths = null; modes = null;
            uint np, nm;
            if (Native.GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out np, out nm) != 0) return false;
            var p = new Native.PATH_INFO[np];
            var m = new Native.MODE_INFO[nm];
            if (Native.QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref np, p, ref nm, m, IntPtr.Zero) != 0) return false;
            Array.Resize(ref p, (int)np);
            Array.Resize(ref m, (int)nm);
            paths = p; modes = m;
            return true;
        }

        static uint Remap(uint oldIndex, Native.MODE_INFO[] modes, List<Native.MODE_INFO> kept, Dictionary<uint, uint> map)
        {
            if (oldIndex == INVALID_INDEX || oldIndex >= modes.Length) return oldIndex;
            uint ni;
            if (!map.TryGetValue(oldIndex, out ni))
            {
                ni = (uint)kept.Count;
                kept.Add(modes[oldIndex]);
                map[oldIndex] = ni;
            }
            return ni;
        }

        // Returns 0 on success; -1 if none of the names are on the desktop; -2 if the layout can't be read.
        public static int TurnOff(string[] gdiNames)
        {
            Native.PATH_INFO[] paths; Native.MODE_INFO[] modes;
            if (!Query(out paths, out modes)) return -2;

            var off = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            foreach (var n in gdiNames) off[n] = true;
            var keptPaths = new List<Native.PATH_INFO>();
            var keptModes = new List<Native.MODE_INFO>();
            var map = new Dictionary<uint, uint>();
            foreach (var path in paths)
            {
                if (off.ContainsKey(Native.SourceNameOf(path.sourceInfo.adapterId, path.sourceInfo.id))) continue;
                var p = path;
                p.sourceInfo.modeInfoIdx = Remap(p.sourceInfo.modeInfoIdx, modes, keptModes, map);
                p.targetInfo.modeInfoIdx = Remap(p.targetInfo.modeInfoIdx, modes, keptModes, map);
                keptPaths.Add(p);
            }
            if (keptPaths.Count == paths.Length || keptPaths.Count == 0) return -1;

            if (savedPaths == null) { savedPaths = paths; savedModes = modes; }
            return SetDisplayConfig((uint)keptPaths.Count, keptPaths.ToArray(), (uint)keptModes.Count, keptModes.ToArray(),
                SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
        }

        // Puts back the exact saved layout. If that fails (e.g. after a reboot), falls back to
        // Windows' own "Extend" layout, as Win+P would. Returns 0 if either worked.
        public static int Restore()
        {
            int rc = -2;
            if (savedPaths != null)
            {
                rc = SetDisplayConfig((uint)savedPaths.Length, savedPaths, (uint)savedModes.Length, savedModes,
                    SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE);
            }
            if (rc != 0) rc = ExtendAll();
            if (rc == 0) { savedPaths = null; savedModes = null; }
            return rc;
        }

        public static int ExtendAll()
        {
            return SetDisplayConfig(0, null, 0, null, SDC_APPLY | SDC_TOPOLOGY_EXTEND);
        }

        // Saved layout as text, so it survives a crash of this tool.
        public static string SavedAsText()
        {
            if (savedPaths == null) return "";
            return Convert.ToBase64String(ToBytes(savedPaths)) + "|" + Convert.ToBase64String(ToBytes(savedModes));
        }

        public static void LoadSaved(string text)
        {
            try
            {
                if (string.IsNullOrEmpty(text)) return;
                var parts = text.Split('|');
                if (parts.Length != 2) return;
                savedPaths = FromBytes<Native.PATH_INFO>(Convert.FromBase64String(parts[0]));
                savedModes = FromBytes<Native.MODE_INFO>(Convert.FromBase64String(parts[1]));
            }
            catch { savedPaths = null; savedModes = null; }
        }

        static byte[] ToBytes<T>(T[] items) where T : struct
        {
            int size = Marshal.SizeOf(typeof(T));
            var buf = new byte[size * items.Length];
            IntPtr p = Marshal.AllocHGlobal(size);
            try
            {
                for (int i = 0; i < items.Length; i++)
                {
                    Marshal.StructureToPtr(items[i], p, false);
                    Marshal.Copy(p, buf, i * size, size);
                }
            }
            finally { Marshal.FreeHGlobal(p); }
            return buf;
        }

        static T[] FromBytes<T>(byte[] buf) where T : struct
        {
            int size = Marshal.SizeOf(typeof(T));
            var items = new T[buf.Length / size];
            IntPtr p = Marshal.AllocHGlobal(size);
            try
            {
                for (int i = 0; i < items.Length; i++)
                {
                    Marshal.Copy(buf, i * size, p, size);
                    items[i] = (T)Marshal.PtrToStructure(p, typeof(T));
                }
            }
            finally { Marshal.FreeHGlobal(p); }
            return items;
        }
    }

    // Receives a global hotkey (e.g. Ctrl+Alt+M).
    public class HotkeyWindow : NativeWindow, IDisposable
    {
        [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);
        [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);

        public event EventHandler Pressed;
        private bool registered;

        public HotkeyWindow() { CreateHandle(new CreateParams()); }

        public bool Register(uint modifiers, uint key)
        {
            registered = RegisterHotKey(Handle, 1, modifiers, key);
            return registered;
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x0312) // WM_HOTKEY
            {
                var handler = Pressed;
                if (handler != null) handler(this, EventArgs.Empty);
            }
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (registered) { UnregisterHotKey(Handle, 1); registered = false; }
            DestroyHandle();
        }
    }

    // A borderless black window covering one monitor. It never takes focus.
    public class Overlay : Form
    {
        private readonly Label clock;
        private readonly Timer tick;
        private readonly Random rng = new Random();
        private readonly Rectangle target;
        private int seconds;
        private bool showClock = true;

        public Overlay(Rectangle bounds)
        {
            target = bounds;
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            ShowInTaskbar = false;
            BackColor = Color.Black;
            AutoScaleMode = AutoScaleMode.None;
            Text = "Monitor Blanker";
            Bounds = bounds;

            clock = new Label();
            clock.AutoSize = true;
            clock.ForeColor = Color.FromArgb(55, 55, 55);
            clock.BackColor = Color.Black;
            clock.Font = new Font("Segoe UI Light", 72f, FontStyle.Regular, GraphicsUnit.Pixel);
            Controls.Add(clock);

            tick = new Timer();
            tick.Interval = 1000;
            tick.Tick += delegate { UpdateClock(false); };
        }

        protected override bool ShowWithoutActivation { get { return true; } }

        protected override CreateParams CreateParams
        {
            get
            {
                var cp = base.CreateParams;
                cp.ExStyle |= 0x08000000 /* WS_EX_NOACTIVATE */ | 0x00000080 /* WS_EX_TOOLWINDOW */ | 0x00000008 /* WS_EX_TOPMOST */;
                return cp;
            }
        }

        public bool ShowClock
        {
            get { return showClock; }
            set { showClock = value; clock.Visible = value; if (value && Visible) UpdateClock(true); }
        }

        public bool IsBlanked { get { return Visible; } }

        public void Blank()
        {
            if (Visible) return;
            seconds = 0;
            clock.Visible = showClock;
            Show();
            Bounds = target; // re-apply after showing, in case Windows rescaled it for DPI
            UpdateClock(true);
            tick.Start();
        }

        public void Unblank()
        {
            if (!Visible) return;
            tick.Stop();
            Hide();
        }

        private void UpdateClock(bool move)
        {
            if (!showClock) return;
            clock.Text = DateTime.Now.ToString("h:mm");
            seconds++;
            if (move || seconds % 20 == 0) // drift around so nothing burns in
            {
                int maxX = Math.Max(0, ClientSize.Width - clock.Width);
                int maxY = Math.Max(0, ClientSize.Height - clock.Height);
                clock.Location = new Point(rng.Next(maxX + 1), rng.Next(maxY + 1));
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) { tick.Dispose(); }
            base.Dispose(disposing);
        }
    }
}
"@
if (-not ('MonitorBlanker.Overlay' -as [type])) {
    Add-Type -TypeDefinition $csharp -ReferencedAssemblies System.Windows.Forms, System.Drawing
}

# Per-monitor DPI awareness so window positions line up on mixed-scaling setups.
try { [void][MonitorBlanker.Native]::SetProcessDpiAwarenessContext([IntPtr]::new(-4)) }
catch { try { [void][MonitorBlanker.Native]::SetProcessDPIAware() } catch {} }

[System.Windows.Forms.Application]::EnableVisualStyles()
# Must be set before any window exists: keep running (and log) if an event handler throws.
try { [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException) } catch {}

# ---- single instance -------------------------------------------------------
$created = $false
$script:Mutex = New-Object System.Threading.Mutex($true, 'Local\MonitorBlanker_SingleInstance', [ref]$created)
if (-not $created) {
    [System.Windows.Forms.MessageBox]::Show('Monitor Blanker is already running. Look for its icon in the system tray.', 'Monitor Blanker') | Out-Null
    return
}

# ---- settings ----------------------------------------------------------------
$script:ConfigDir  = Join-Path $env:APPDATA 'MonitorBlanker'
$script:ConfigPath = Join-Path $script:ConfigDir 'config.json'
$script:Config = [ordered]@{ timeoutSec = 120; style = 'Clock'; disabled = @(); pauseApps = @(); disconnect = @() }

function Load-Config {
    if (Test-Path $script:ConfigPath) {
        try {
            $j = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
            if ($j.timeoutSec -gt 0) { $script:Config.timeoutSec = [int]$j.timeoutSec }
            if ($j.style)            { $script:Config.style = [string]$j.style }
            if ($null -ne $j.disabled) { $script:Config.disabled = @($j.disabled | ForEach-Object { [string]$_ }) }
            if ($null -ne $j.pauseApps) { $script:Config.pauseApps = @($j.pauseApps | ForEach-Object { [string]$_ }) }
            if ($null -ne $j.disconnect) { $script:Config.disconnect = @($j.disconnect | ForEach-Object { [string]$_ }) }
        } catch {}
    }
}

function Save-Config {
    try {
        if (-not (Test-Path $script:ConfigDir)) { New-Item -ItemType Directory -Path $script:ConfigDir | Out-Null }
        ($script:Config | ConvertTo-Json) | Set-Content -Path $script:ConfigPath -Encoding UTF8
    } catch {}
}

function Test-Enabled([string]$name) { -not ($script:Config.disabled -contains $name) }

$script:LogPath = Join-Path $script:ConfigDir 'log.txt'
function Write-Log([string]$msg) {
    try {
        if (-not (Test-Path $script:ConfigDir)) { New-Item -ItemType Directory -Path $script:ConfigDir | Out-Null }
        if ((Test-Path $script:LogPath) -and (Get-Item $script:LogPath).Length -gt 1MB) { Remove-Item $script:LogPath }
        Add-Content -Path $script:LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg)
    } catch {}
}

# ---- monitors ----------------------------------------------------------------
$script:Screens = New-Object System.Collections.ArrayList
$script:Signature = ''

function Get-ScreenSignature {
    (([System.Windows.Forms.Screen]::AllScreens | ForEach-Object { '{0}|{1}' -f $_.DeviceName, $_.Bounds }) -join ';')
}

function Initialize-Screens {
    foreach ($s in $script:Screens) { try { $s.Overlay.Close(); $s.Overlay.Dispose() } catch {} }
    $script:Screens.Clear()

    $names = $null
    try { $names = [MonitorBlanker.Native]::GetMonitorNames() } catch {}

    $i = 0
    foreach ($scr in ([System.Windows.Forms.Screen]::AllScreens | Sort-Object { $_.Bounds.X }, { $_.Bounds.Y })) {
        if ($script:Detached.ContainsKey($scr.DeviceName)) { continue }
        $i++
        $friendly = $null
        if ($names -and $names.ContainsKey($scr.DeviceName)) { $friendly = $names[$scr.DeviceName] }
        if ([string]::IsNullOrWhiteSpace($friendly)) { $friendly = 'Monitor' }
        $main = ''
        if ($scr.Primary) { $main = ', main' }
        $label = '{0}: {1}  ({2}x{3}{4})' -f $i, $friendly, $scr.Bounds.Width, $scr.Bounds.Height, $main

        $ov = New-Object MonitorBlanker.Overlay($scr.Bounds)
        $ov.ShowClock = ($script:Config.style -eq 'Clock')
        [void]$script:Screens.Add([pscustomobject]@{
            Index = $i; Name = $scr.DeviceName; Label = $label; Bounds = $scr.Bounds
            Overlay = $ov; LastActive = Get-Date; Primary = $scr.Primary
        })
    }
    $script:Signature = Get-ScreenSignature
    Write-Log ('Monitors: ' + (($script:Screens | ForEach-Object { '{0} [{1}]' -f $_.Label, $_.Name }) -join ' | '))
}

# Returns a hashtable: monitor device name -> reason it counts as in use.
function Get-ActiveScreens {
    $active = @{}
    $active[[System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).DeviceName] = 'mouse pointer is on it'

    $fg = [MonitorBlanker.Native]::GetForegroundWindow()
    if ($fg -ne [IntPtr]::Zero) {
        $fgPid = [MonitorBlanker.Native]::ProcessOf($fg)
        $cls = [MonitorBlanker.Native]::ClassOf($fg)
        if ($fgPid -ne $PID -and @('Progman', 'WorkerW', 'Shell_TrayWnd', 'Shell_SecondaryTrayWnd') -notcontains $cls) {
            $name = [System.Windows.Forms.Screen]::FromHandle($fg).DeviceName
            if (-not $active.ContainsKey($name)) {
                $pname = '?'
                try { $pname = (Get-Process -Id $fgPid -ErrorAction Stop).ProcessName } catch {}
                $active[$name] = "active window is on it: $pname ($cls)"
            }
        }
    }
    return $active
}

# ---- turning monitors off (disconnecting them) --------------------------------
$script:Detached = @{}      # device name -> saved position/mode, while disconnected
$script:StatePath = Join-Path $script:ConfigDir 'disconnected.json'
$script:RescanIn = 0        # ticks until the monitor list is re-read after a change
$script:EdgeTicks = 0
$script:TurnOffRetryAt = [datetime]::MinValue

function Test-Disconnect([string]$name) { $script:Config.disconnect -contains $name }

function Save-DetachedState {
    try {
        if ($script:Detached.Count -eq 0) { Remove-Item $script:StatePath -ErrorAction SilentlyContinue; return }
        if (-not (Test-Path $script:ConfigDir)) { New-Item -ItemType Directory -Path $script:ConfigDir | Out-Null }
        $state = [ordered]@{
            layout   = [MonitorBlanker.Topology]::SavedAsText()
            monitors = @($script:Detached.Values)
        }
        ConvertTo-Json -InputObject $state -Depth 4 | Set-Content -Path $script:StatePath -Encoding UTF8
    } catch {}
}

function Disconnect-Screens($list, [string]$why) {
    $targets = @($list | Where-Object { -not $_.Primary -and -not $script:Detached.ContainsKey($_.Name) })
    if ($targets.Count -eq 0) { return }
    $labels = ($targets | ForEach-Object { $_.Label }) -join ', '

    $rc = [MonitorBlanker.Topology]::TurnOff([string[]]@($targets | ForEach-Object { $_.Name }))
    if ($rc -ne 0) {
        Write-Log "Windows refused to turn off $labels (code $rc); blanking instead, will retry in 10 minutes"
        $script:TurnOffRetryAt = (Get-Date).AddMinutes(10)
        foreach ($s in $targets) { if (-not $s.Overlay.IsBlanked) { Blank-Screen $s $why } }
        return
    }

    foreach ($s in $targets) {
        $script:Detached[$s.Name] = [pscustomobject]@{
            Name = $s.Name; Label = $s.Label; X = $s.Bounds.X; Y = $s.Bounds.Y; W = $s.Bounds.Width; H = $s.Bounds.Height
        }
        $s.Overlay.Unblank()
    }
    Save-DetachedState
    Write-Log "Turned off $labels$why"
    $script:RescanIn = 4
    $script:MenuDirty = $true
    Update-TrayText
}

function Connect-All([string]$why) {
    if ($script:Detached.Count -eq 0) { return }
    $labels = (@($script:Detached.Values) | ForEach-Object { $_.Label }) -join ', '
    $rc = [MonitorBlanker.Topology]::Restore()
    if ($rc -eq 0) { Write-Log "Turned back on $($labels): $why" }
    else { Write-Log "Couldn't turn $labels back on (code $rc). Press Win+P and choose Extend." }
    $script:Detached.Clear()
    Save-DetachedState
    $script:RescanIn = 8
    $script:MenuDirty = $true
    Update-TrayText
}

# Monitors left off by a crash or power cut come back when the tool starts.
function Restore-DetachedFromFile {
    if (-not (Test-Path $script:StatePath)) { return }
    try {
        $st = Get-Content $script:StatePath -Raw | ConvertFrom-Json
        $recs = $st.monitors
        if ($null -eq $recs) { $recs = $st }                      # file from an older version
        if ($st.layout) { [MonitorBlanker.Topology]::LoadSaved([string]$st.layout) }
        foreach ($r in $recs) { if ($r.Name) { $script:Detached[[string]$r.Name] = $r } }
        if ($script:Detached.Count -gt 0) { Connect-All 'left off last time' }
        else { Remove-Item $script:StatePath -ErrorAction SilentlyContinue }
    } catch { Write-Log "Couldn't read $($script:StatePath): $($_.Exception.Message)" }
}

# True when the mouse has been pushed against the desktop edge where a turned-off monitor sits.
function Test-EdgePush {
    if ($script:Detached.Count -eq 0) { $script:EdgeTicks = 0; return $false }
    $p = [System.Windows.Forms.Cursor]::Position
    $hit = $false
    foreach ($d in @(@(-3, 0), @(3, 0), @(0, -3), @(0, 3))) {
        $q = New-Object System.Drawing.Point(($p.X + $d[0]), ($p.Y + $d[1]))
        if ([MonitorBlanker.Native]::IsOnDesktop($q.X, $q.Y)) { continue }
        foreach ($r in $script:Detached.Values) {
            if ((New-Object System.Drawing.Rectangle([int]$r.X, [int]$r.Y, [int]$r.W, [int]$r.H)).Contains($q)) { $hit = $true }
        }
    }
    if ($hit) { $script:EdgeTicks++ } else { $script:EdgeTicks = 0 }
    return ($script:EdgeTicks -ge 3)   # held for about 0.75 s
}

function Blank-Screen($s, [string]$why) {
    $s.Overlay.Blank()
    Write-Log "$($s.Label): blanked$why"
}

function Wake-Screen($s, [string]$why) {
    $was = $s.Overlay.IsBlanked
    $s.Overlay.Unblank()
    if ($was -and $why) { Write-Log "Woke $($s.Label): $why" }
}

function Unblank-All([string]$why) {
    Connect-All $why
    foreach ($s in $script:Screens) { Wake-Screen $s ''; $s.LastActive = Get-Date }
}

function Toggle-Off {
    if ($script:Detached.Count -gt 0) { Connect-All 'Ctrl+Alt+M or tray icon' } else { Blank-IdleNow }
}


function Get-TurnOffGroup {
    @($script:Screens | Where-Object { (Test-Disconnect $_.Name) -and -not $_.Primary -and -not $script:Detached.ContainsKey($_.Name) })
}

function Blank-IdleNow {
    $active = Get-ActiveScreens
    $group = Get-TurnOffGroup
    $groupInUse = @($group | Where-Object { $active.ContainsKey($_.Name) }).Count -gt 0
    if ($group.Count -gt 0 -and -not $groupInUse) {
        Disconnect-Screens $group ' (manual)'
    }
    foreach ($s in $script:Screens) {
        if ($script:Detached.ContainsKey($s.Name) -or $active.ContainsKey($s.Name) -or $s.Overlay.IsBlanked) { continue }
        if ((Test-Enabled $s.Name) -or (Test-Disconnect $s.Name)) { Blank-Screen $s ' (manual)' }
    }
}

function Show-Identify {
    foreach ($s in $script:Screens) {
        $f = New-Object System.Windows.Forms.Form
        $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.TopMost = $true; $f.ShowInTaskbar = $false
        $f.AutoScaleMode = 'None'
        $f.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 32)
        $w = 520; $h = 280
        $rect = New-Object System.Drawing.Rectangle(($s.Bounds.X + [int](($s.Bounds.Width - $w) / 2)), ($s.Bounds.Y + [int](($s.Bounds.Height - $h) / 2)), $w, $h)
        $f.Bounds = $rect
        $l = New-Object System.Windows.Forms.Label
        $l.Dock = 'Fill'; $l.TextAlign = 'MiddleCenter'; $l.ForeColor = [System.Drawing.Color]::White
        $l.Text = "$($s.Index)`n`n$($s.Label.Substring($s.Label.IndexOf(':') + 1).Trim())"
        $l.Font = New-Object System.Drawing.Font('Segoe UI', 28, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        $f.Controls.Add($l)
        $t = New-Object System.Windows.Forms.Timer
        $t.Interval = 3000; $t.Tag = $f
        $t.Add_Tick({ param($sender, $e) $sender.Stop(); try { $sender.Tag.Close(); $sender.Tag.Dispose() } catch {}; $sender.Dispose() })
        $f.Show(); $f.Bounds = $rect
        $t.Start()
    }
}

# ---- apps that pause blanking -------------------------------------------------
$script:BlockingApp = $null
$script:MenuDirty = $false

function ConvertTo-ProcessName([string]$name) {
    $n = [System.IO.Path]::GetFileName($name.Trim())
    if ($n -match '\.exe$') { $n = $n.Substring(0, $n.Length - 4) }
    return $n
}

function Get-BlockingApp {
    if (@($script:Config.pauseApps).Count -eq 0) { return $null }
    $running = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
    foreach ($a in $script:Config.pauseApps) { if ($running -contains $a) { return $a } }
    return $null
}

function Add-PauseApps([string[]]$names) {
    $list = @($script:Config.pauseApps)
    foreach ($n in $names) {
        $p = ConvertTo-ProcessName $n
        if ($p -and ($list -notcontains $p)) { $list += $p }
    }
    $script:Config.pauseApps = @($list | Sort-Object)
    Save-Config
    $script:MenuDirty = $true
}

function Show-AddAppDialog {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = "Don't blank while these apps are running"
    $form.AutoScaleMode = 'None'
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.ClientSize = New-Object System.Drawing.Size(560, 470)
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)

    $info = New-Object System.Windows.Forms.Label
    $info.Text = 'Tick apps that are open now:'
    $info.SetBounds(12, 10, 536, 20)
    $form.Controls.Add($info)

    $list = New-Object System.Windows.Forms.CheckedListBox
    $list.SetBounds(12, 34, 536, 300)
    $list.CheckOnClick = $true
    $list.IntegralHeight = $false
    $procs = Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.Id -ne $PID } |
        Sort-Object ProcessName -Unique
    foreach ($p in $procs) {
        if ($script:Config.pauseApps -contains $p.ProcessName) { continue }
        $title = $p.MainWindowTitle
        if ($title.Length -gt 50) { $title = $title.Substring(0, 50) + '...' }
        [void]$list.Items.Add(('{0}   - {1}' -f $p.ProcessName, $title))
    }
    $form.Controls.Add($list)

    $info2 = New-Object System.Windows.Forms.Label
    $info2.Text = 'Or type program names (e.g. iRacingSim64DX11.exe), separated by commas:'
    $info2.SetBounds(12, 344, 536, 20)
    $form.Controls.Add($info2)

    $box = New-Object System.Windows.Forms.TextBox
    $box.SetBounds(12, 368, 536, 26)
    $form.Controls.Add($box)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Add'; $ok.SetBounds(356, 420, 92, 32); $ok.DialogResult = 'OK'
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.SetBounds(456, 420, 92, 32); $cancel.DialogResult = 'Cancel'
    $form.Controls.Add($ok); $form.Controls.Add($cancel)
    $form.AcceptButton = $ok; $form.CancelButton = $cancel

    if ($form.ShowDialog() -eq 'OK') {
        $names = @()
        foreach ($item in $list.CheckedItems) { $names += ([string]$item -split '   - ', 2)[0] }
        foreach ($t in ($box.Text -split ',')) { if ($t.Trim()) { $names += $t.Trim() } }
        if ($names.Count -gt 0) { Add-PauseApps $names }
    }
    $form.Dispose()
}

# ---- start with Windows ------------------------------------------------------
$script:StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Monitor Blanker.lnk'

function Set-Startup([bool]$on) {
    try {
        if ($on) {
            $sh = New-Object -ComObject WScript.Shell
            $lnk = $sh.CreateShortcut($script:StartupLnk)
            $lnk.TargetPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
            $lnk.WindowStyle = 7
            $lnk.Description = 'Monitor Blanker'
            $lnk.Save()
        } else {
            Remove-Item $script:StartupLnk -ErrorAction SilentlyContinue
        }
    } catch {}
}

# ---- tray icon & menu --------------------------------------------------------
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 3)
    $g.FillRectangle([System.Drawing.Brushes]::Black, 3, 5, 26, 17)
    $g.DrawRectangle($pen, 3, 5, 26, 17)
    $g.DrawLine($pen, 16, 22, 16, 27)
    $g.DrawLine($pen, 9, 27, 23, 27)
    $g.FillEllipse([System.Drawing.Brushes]::DeepSkyBlue, 18, 8, 8, 8)
    $g.Dispose(); $pen.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Paused = $false
$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = New-TrayIcon
$script:Tray.Text = 'Monitor Blanker'

function Update-TrayText {
    $t = 'Monitor Blanker'
    if ($script:Paused) { $t += ' (paused)' }
    elseif ($script:BlockingApp) { $t += " (off: $($script:BlockingApp) running)" }
    elseif ($script:Detached.Count -gt 0) { $t += " ($($script:Detached.Count) turned off)" }
    if ($t.Length -gt 63) { $t = $t.Substring(0, 60) + '...' }
    $script:Tray.Text = $t
}

function Build-Menu {
    $menu = New-Object System.Windows.Forms.ContextMenuStrip

    $title = New-Object System.Windows.Forms.ToolStripMenuItem('Blank these monitors when not in use:')
    $title.Enabled = $false
    [void]$menu.Items.Add($title)

    foreach ($s in $script:Screens) {
        $item = New-Object System.Windows.Forms.ToolStripMenuItem($s.Label)
        $item.CheckOnClick = $true
        $item.Checked = Test-Enabled $s.Name
        $item.Tag = $s.Name
        $item.Add_CheckedChanged({
            param($sender, $e)
            $name = [string]$sender.Tag
            if ($sender.Checked) {
                $script:Config.disabled = @($script:Config.disabled | Where-Object { $_ -ne $name })
            } else {
                $script:Config.disabled = @(@($script:Config.disabled) + $name | Select-Object -Unique)
                foreach ($x in $script:Screens) { if ($x.Name -eq $name) { Wake-Screen $x 'blanking turned off for it' } }
            }
            Save-Config
        })
        [void]$menu.Items.Add($item)
    }

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $offMenu = New-Object System.Windows.Forms.ToolStripMenuItem('Turn off instead of blanking')
    foreach ($txt in @('Ticked monitors turn off together once all of them are idle,', 'so they sleep and the GPU can idle. Their layout is kept.', 'Back on: Ctrl+Alt+M, tray icon, or push the mouse at their edge.')) {
        $h = New-Object System.Windows.Forms.ToolStripMenuItem($txt); $h.Enabled = $false
        [void]$offMenu.DropDownItems.Add($h)
    }
    [void]$offMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $entries = @()
    foreach ($s in $script:Screens) { $entries += [pscustomobject]@{ Name = $s.Name; Label = $s.Label; Primary = $s.Primary; IsOff = $false } }
    foreach ($r in $script:Detached.Values) { $entries += [pscustomobject]@{ Name = [string]$r.Name; Label = [string]$r.Label; Primary = $false; IsOff = $true } }
    foreach ($en in $entries) {
        $text = $en.Label
        if ($en.IsOff) { $text += '  - off now' }
        if ($en.Primary) { $text += '  - main monitor, always stays on' }
        $oi = New-Object System.Windows.Forms.ToolStripMenuItem($text)
        $oi.Tag = $en.Name
        if ($en.Primary) {
            $oi.Enabled = $false
        } else {
            $oi.CheckOnClick = $true
            $oi.Checked = Test-Disconnect $en.Name
            $oi.Add_CheckedChanged({
                param($sender, $e)
                $name = [string]$sender.Tag
                if ($sender.Checked) { $script:Config.disconnect = @(@($script:Config.disconnect) + $name | Select-Object -Unique) }
                else { $script:Config.disconnect = @($script:Config.disconnect | Where-Object { $_ -ne $name }) }
                Save-Config
            })
        }
        [void]$offMenu.DropDownItems.Add($oi)
    }
    [void]$menu.Items.Add($offMenu)

    $reconnect = New-Object System.Windows.Forms.ToolStripMenuItem('Turn monitors back on   (Ctrl+Alt+M)')
    $reconnect.Enabled = ($script:Detached.Count -gt 0)
    $reconnect.Add_Click({ Connect-All 'tray menu' })
    [void]$menu.Items.Add($reconnect)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $timeout = New-Object System.Windows.Forms.ToolStripMenuItem('Blank after')
    foreach ($opt in @(@(30, '30 seconds'), @(60, '1 minute'), @(120, '2 minutes'), @(300, '5 minutes'), @(600, '10 minutes'), @(1800, '30 minutes'))) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem($opt[1])
        $mi.Tag = [int]$opt[0]
        $mi.Checked = ($script:Config.timeoutSec -eq [int]$opt[0])
        $mi.Add_Click({
            param($sender, $e)
            $script:Config.timeoutSec = [int]$sender.Tag
            foreach ($x in $sender.Owner.Items) { $x.Checked = ($x -eq $sender) }
            Save-Config
        })
        [void]$timeout.DropDownItems.Add($mi)
    }
    [void]$menu.Items.Add($timeout)

    $style = New-Object System.Windows.Forms.ToolStripMenuItem('Style')
    foreach ($opt in @(@('Black', 'Black screen'), @('Clock', 'Dim clock (drifts, OLED-safe)'))) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem($opt[1])
        $mi.Tag = $opt[0]
        $mi.Checked = ($script:Config.style -eq $opt[0])
        $mi.Add_Click({
            param($sender, $e)
            $script:Config.style = [string]$sender.Tag
            foreach ($x in $sender.Owner.Items) { $x.Checked = ($x -eq $sender) }
            foreach ($s in $script:Screens) { $s.Overlay.ShowClock = ($script:Config.style -eq 'Clock') }
            Save-Config
        })
        [void]$style.DropDownItems.Add($mi)
    }
    [void]$menu.Items.Add($style)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $apps = New-Object System.Windows.Forms.ToolStripMenuItem("Don't blank while running")
    if (@($script:Config.pauseApps).Count -gt 0) {
        $hint = New-Object System.Windows.Forms.ToolStripMenuItem('Click an app to remove it:')
        $hint.Enabled = $false
        [void]$apps.DropDownItems.Add($hint)
        foreach ($a in $script:Config.pauseApps) {
            $ai = New-Object System.Windows.Forms.ToolStripMenuItem($a)
            $ai.Tag = $a
            $ai.Add_Click({
                param($sender, $e)
                $name = [string]$sender.Tag
                $script:Config.pauseApps = @($script:Config.pauseApps | Where-Object { $_ -ne $name })
                Save-Config
                $script:MenuDirty = $true
            })
            [void]$apps.DropDownItems.Add($ai)
        }
        [void]$apps.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    }
    $addApp = New-Object System.Windows.Forms.ToolStripMenuItem('Add an app...')
    $addApp.Add_Click({ Show-AddAppDialog })
    [void]$apps.DropDownItems.Add($addApp)
    [void]$menu.Items.Add($apps)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $now = New-Object System.Windows.Forms.ToolStripMenuItem('Blank other monitors now')
    $now.Add_Click({ Blank-IdleNow })
    [void]$menu.Items.Add($now)

    $openLog = New-Object System.Windows.Forms.ToolStripMenuItem('Open log')
    $openLog.Add_Click({ if (Test-Path $script:LogPath) { Start-Process notepad.exe -ArgumentList ('"{0}"' -f $script:LogPath) } })

    $ident = New-Object System.Windows.Forms.ToolStripMenuItem('Identify monitors')
    $ident.Add_Click({ Show-Identify })
    [void]$menu.Items.Add($ident)
    [void]$menu.Items.Add($openLog)

    $pause = New-Object System.Windows.Forms.ToolStripMenuItem('Pause')
    $pause.CheckOnClick = $true
    $pause.Checked = $script:Paused
    $pause.Add_CheckedChanged({
        param($sender, $e)
        $script:Paused = $sender.Checked
        if ($script:Paused) { Unblank-All 'paused' }
        Update-TrayText
    })
    [void]$menu.Items.Add($pause)

    $startup = New-Object System.Windows.Forms.ToolStripMenuItem('Start with Windows')
    $startup.CheckOnClick = $true
    $startup.Checked = Test-Path $script:StartupLnk
    $startup.Add_CheckedChanged({ param($sender, $e) Set-Startup $sender.Checked })
    [void]$menu.Items.Add($startup)

    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    $exit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
    $exit.Add_Click({
        $script:Timer.Stop()
        Connect-All 'exiting'
        foreach ($s in $script:Screens) { try { Wake-Screen $s ''; $s.Overlay.Close() } catch {} }
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        [System.Windows.Forms.Application]::Exit()
    })
    [void]$menu.Items.Add($exit)

    $old = $script:Tray.ContextMenuStrip
    $script:Tray.ContextMenuStrip = $menu
    if ($old) { $old.Dispose() }
}

# ---- main loop -------------------------------------------------------------
Load-Config
Restore-DetachedFromFile
Initialize-Screens
Build-Menu

$script:TickCount = 0
$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = 250
$script:Timer.Add_Tick({
    try {
        $script:TickCount++
        if ($script:TickCount % 20 -eq 0) {   # every ~5 s: monitors added, removed or rearranged?
            if ((Get-ScreenSignature) -ne $script:Signature) { Write-Log 'Display layout changed, resetting'; Initialize-Screens; Build-Menu; return }
        }
        if ($script:RescanIn -gt 0) {
            $script:RescanIn--
            if ($script:RescanIn -eq 0) { Initialize-Screens; Build-Menu; $script:MenuDirty = $false; return }
        }
        if ($script:MenuDirty) { $script:MenuDirty = $false; Build-Menu }
        if (Test-EdgePush) { $script:EdgeTicks = 0; Connect-All 'mouse pushed against its edge'; return }

        if ($script:TickCount % 8 -eq 1) {    # every ~2 s: is an app on the list running?
            $blocking = Get-BlockingApp
            if ($blocking -ne $script:BlockingApp) {
                $script:BlockingApp = $blocking
                if ($blocking) { Write-Log "Blanking off: $blocking is running" } else { Write-Log 'Blanking back on' }
                if ($blocking) { Unblank-All "$blocking started" }
                Update-TrayText
            }
        }

        $now = Get-Date
        if ($script:BlockingApp) {
            foreach ($s in $script:Screens) { $s.LastActive = $now }   # idle timer restarts when the app closes
            return
        }
        $active = Get-ActiveScreens
        foreach ($s in $script:Screens) {
            if ($script:Detached.ContainsKey($s.Name)) { continue }
            if ($active.ContainsKey($s.Name)) {
                $s.LastActive = $now
                if ($s.Overlay.IsBlanked) { Wake-Screen $s $active[$s.Name] }
                continue
            }
            if ($script:Paused -or $s.Overlay.IsBlanked -or -not ((Test-Enabled $s.Name) -or (Test-Disconnect $s.Name))) { continue }
            if (($now - $s.LastActive).TotalSeconds -ge $script:Config.timeoutSec) {
                Blank-Screen $s ''
            }
        }

        # Monitors ticked under "Turn off" go off together, once every one of them is idle.
        $group = Get-TurnOffGroup
        if (-not $script:Paused -and $group.Count -gt 0 -and $now -ge $script:TurnOffRetryAt) {
            $allIdle = $true
            foreach ($g in $group) {
                if ($active.ContainsKey($g.Name) -or ($now - $g.LastActive).TotalSeconds -lt $script:Config.timeoutSec) { $allIdle = $false }
            }
            if ($allIdle) { Disconnect-Screens $group '' }
        }
    } catch {}
})

$script:Tray.Add_DoubleClick({ Toggle-Off })

$script:Hotkey = New-Object MonitorBlanker.HotkeyWindow
if ($script:Hotkey.Register([uint32](0x0001 -bor 0x0002 -bor 0x4000), [uint32][System.Windows.Forms.Keys]::M)) {
    $script:Hotkey.Add_Pressed({ Toggle-Off })
} else {
    Write-Log 'Ctrl+Alt+M is already used by another program; use the tray icon instead'
}
$script:Tray.Visible = $true
$script:Tray.ShowBalloonTip(4000, 'Monitor Blanker is running',
    'Monitors you are not using will blank after a while. Right-click this icon for options.',
    [System.Windows.Forms.ToolTipIcon]::Info)

Write-Log 'Started'
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $e)
    Write-Log ("Error (kept running): " + $e.Exception.ToString())
})
$script:Timer.Start()
try {
    [System.Windows.Forms.Application]::Run((New-Object System.Windows.Forms.ApplicationContext))
    Write-Log 'Stopped (Exit chosen from the tray menu)'
} catch {
    Write-Log ("Crashed: " + $_.Exception.ToString())
} finally {
    try { Connect-All 'tool stopped' } catch {}
    try { $script:Hotkey.Dispose() } catch {}
    try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch {}
}

try { $script:Mutex.ReleaseMutex() } catch {}
