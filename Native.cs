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
