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

        [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);
        [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] PATH_INFO[] paths, ref uint numModes, [Out] MODE_INFO[] modes, IntPtr topology);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TARGET_DEVICE_NAME info);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref SOURCE_DEVICE_NAME info);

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

    // Disconnects a monitor from the Windows desktop (it then gets no signal and sleeps) and reconnects it.
    public static class DisplayCtl
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct DEVMODE
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
            public ushort dmSpecVersion; public ushort dmDriverVersion; public ushort dmSize; public ushort dmDriverExtra;
            public uint dmFields;
            public int dmPositionX; public int dmPositionY;
            public uint dmDisplayOrientation; public uint dmDisplayFixedOutput;
            public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
            public ushort dmLogPixels;
            public uint dmBitsPerPel; public uint dmPelsWidth; public uint dmPelsHeight; public uint dmDisplayFlags;
            public uint dmDisplayFrequency; public uint dmICMMethod; public uint dmICMIntent; public uint dmMediaType;
            public uint dmDitherType; public uint dmReserved1; public uint dmReserved2; public uint dmPanningWidth; public uint dmPanningHeight;
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string deviceName, ref DEVMODE devMode, IntPtr hwnd, uint flags, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string deviceName, IntPtr devMode, IntPtr hwnd, uint flags, IntPtr lParam);

        const int ENUM_CURRENT_SETTINGS = -1;
        const uint DM_POSITION = 0x20, DM_BITSPERPEL = 0x40000, DM_PELSWIDTH = 0x80000, DM_PELSHEIGHT = 0x100000, DM_DISPLAYFREQUENCY = 0x400000;
        const uint CDS_UPDATEREGISTRY = 0x1, CDS_NORESET = 0x10000000;

        static DEVMODE NewMode()
        {
            var dm = new DEVMODE();
            dm.dmDeviceName = "";
            dm.dmFormName = "";
            dm.dmSize = (ushort)Marshal.SizeOf(typeof(DEVMODE));
            return dm;
        }

        // x, y, width, height, refresh rate, bits per pixel - or null if the monitor isn't on the desktop.
        public static int[] GetMode(string device)
        {
            var dm = NewMode();
            if (!EnumDisplaySettings(device, ENUM_CURRENT_SETTINGS, ref dm) || dm.dmPelsWidth == 0) return null;
            return new int[] { dm.dmPositionX, dm.dmPositionY, (int)dm.dmPelsWidth, (int)dm.dmPelsHeight, (int)dm.dmDisplayFrequency, (int)dm.dmBitsPerPel };
        }

        // Stage = record the change; Apply() then makes all staged changes at once (one flicker, not several).
        public static int StageDetach(string device)
        {
            var dm = NewMode();
            dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
            return ChangeDisplaySettingsEx(device, ref dm, IntPtr.Zero, CDS_UPDATEREGISTRY | CDS_NORESET, IntPtr.Zero);
        }

        public static int StageAttach(string device, int x, int y, int width, int height, int frequency, int bits)
        {
            var dm = NewMode();
            dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
            dm.dmPositionX = x; dm.dmPositionY = y;
            dm.dmPelsWidth = (uint)width; dm.dmPelsHeight = (uint)height;
            if (frequency > 1) { dm.dmFields |= DM_DISPLAYFREQUENCY; dm.dmDisplayFrequency = (uint)frequency; }
            if (bits > 0) { dm.dmFields |= DM_BITSPERPEL; dm.dmBitsPerPel = (uint)bits; }
            return ChangeDisplaySettingsEx(device, ref dm, IntPtr.Zero, CDS_UPDATEREGISTRY | CDS_NORESET, IntPtr.Zero);
        }

        public static int Apply()
        {
            return ChangeDisplaySettingsEx(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero);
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
