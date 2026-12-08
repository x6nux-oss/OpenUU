using System.Runtime.InteropServices;
using System.Text;

namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// Enumerates connected Windows monitors and only exposes display modes reported by the driver.
/// Windows scaling is a desktop DPI setting, not a switchable HiDPI display mode, so SetHiDpi stays false.
/// </summary>
internal sealed record WindowsDisplayTarget(
    uint Id,
    string Name,
    string DeviceName,
    int Left,
    int Top,
    int Width,
    int Height,
    double DpiScale,
    bool IsPrimary,
    uint RefreshHz)
{
    public int Right => Left + Width;
    public int Bottom => Top + Height;
    public uint LogicalWidth => (uint)Math.Max(1, Math.Round(Width / DpiScale));
    public uint LogicalHeight => (uint)Math.Max(1, Math.Round(Height / DpiScale));

    /// <summary>是否为本机多显示器合成的虚拟桌面（非单个物理显示器）。</summary>
    public bool IsAllDisplays => Id == WindowsDisplayCatalog.AllDisplaysId;
}

internal sealed record WindowsDisplaySnapshot(
    RemoteDisplayTopology Topology,
    IReadOnlyDictionary<uint, WindowsDisplayTarget> Targets)
{
    public WindowsDisplayTarget? Selected =>
        Targets.TryGetValue(Topology.SelectedId, out var target) ? target : Targets.Values.FirstOrDefault();
}

internal sealed record WindowsDisplaySelection(
    RemoteDisplaySelectionResult Result,
    WindowsDisplayTarget? Target);

internal static class WindowsDisplayCatalog
{
    /// <summary>多显示器聚合为一块虚拟桌面时使用的合成显示器 ID。</summary>
    public const uint AllDisplaysId = 0xFFFF_FFFE;

    private const int SmXVirtualScreen = 76;
    private const int SmYVirtualScreen = 77;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;
    private const int MonitorInfoPrimary = 0x00000001;
    private const int EnumCurrentSettings = -1;
    private const uint CdsUpdateRegistry = 0x00000001;
    private const uint DmBitsPerPel = 0x00040000;
    private const uint DmPelsWidth = 0x00080000;
    private const uint DmPelsHeight = 0x00100000;
    private const uint DmDisplayFrequency = 0x00400000;

    private delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdc, IntPtr rect, IntPtr data);
    private static readonly MonitorEnumProc MonitorCallback = OnMonitor;

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MonitorInfoEx
    {
        public int Size;
        public NativeRect Monitor;
        public NativeRect Work;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DisplayDevice
    {
        public int Size;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceString;
        public uint StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceKey;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DevMode
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        public ushort SpecVersion;
        public ushort DriverVersion;
        public ushort Size;
        public ushort DriverExtra;
        public uint Fields;
        public int PositionX;
        public int PositionY;
        public uint DisplayOrientation;
        public uint DisplayFixedOutput;
        public short Color;
        public short Duplex;
        public short YResolution;
        public short TTOption;
        public short Collate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string FormName;
        public ushort LogPixels;
        public uint BitsPerPel;
        public uint PelsWidth;
        public uint PelsHeight;
        public uint DisplayFlags;
        public uint DisplayFrequency;
        public uint IcmMethod;
        public uint IcmIntent;
        public uint MediaType;
        public uint DitherType;
        public uint Reserved1;
        public uint Reserved2;
        public uint PanningWidth;
        public uint PanningHeight;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc callback, IntPtr data);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfoEx info);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool EnumDisplayDevices(string? device, uint index, ref DisplayDevice info, uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool EnumDisplaySettingsEx(string deviceName, int modeIndex, ref DevMode mode, uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int ChangeDisplaySettingsEx(
        string deviceName, ref DevMode mode, IntPtr hwnd, uint flags, IntPtr param);

    [DllImport("Shcore.dll")]
    private static extern int GetDpiForMonitor(IntPtr monitor, int dpiType, out uint dpiX, out uint dpiY);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

    public static WindowsDisplaySnapshot Snapshot(uint preferredDisplayId)
    {
        var realTargets = EnumerateTargets();
        var targets = new Dictionary<uint, WindowsDisplayTarget>(realTargets);

        // "所有显示器" 用一块物理坐标、DPI=1 的合成表面表示；只有 >=2 台真实显示器时才公布。
        var allDisplays = BuildAllDisplaysTarget(realTargets);
        if (allDisplays != null)
            targets[allDisplays.Id] = allDisplays;

        var displays = new List<RemoteDisplayInfo>(targets.Count);
        foreach (var target in realTargets.Values)
        {
            var modes = EnumerateModes(target);
            displays.Add(new RemoteDisplayInfo(
                Id: target.Id,
                Name: target.Name,
                Width: target.LogicalWidth,
                Height: target.LogicalHeight,
                Modes: modes.ToArray(),
                PixelWidth: (uint)target.Width,
                PixelHeight: (uint)target.Height,
                Scale: (float)target.DpiScale,
                RefreshHz: target.RefreshHz,
                IsMain: target.IsPrimary,
                IsVirtual: false));
        }
        if (allDisplays != null)
        {
            displays.Add(new RemoteDisplayInfo(
                Id: allDisplays.Id,
                Name: allDisplays.Name,
                Width: allDisplays.LogicalWidth,
                Height: allDisplays.LogicalHeight,
                Modes: Array.Empty<RemoteDisplayMode>(),
                PixelWidth: (uint)allDisplays.Width,
                PixelHeight: (uint)allDisplays.Height,
                Scale: (float)allDisplays.DpiScale,
                RefreshHz: 0,
                IsMain: false,
                IsVirtual: true));
        }

        uint selected = preferredDisplayId != 0 && targets.ContainsKey(preferredDisplayId)
            ? preferredDisplayId
            : realTargets.Values.FirstOrDefault(t => t.IsPrimary)?.Id ?? realTargets.Values.FirstOrDefault()?.Id ?? 0;
        var topology = new RemoteDisplayTopology(
            Displays: displays.ToArray(),
            SelectedId: selected,
            Capabilities: new RemoteDisplayCapabilities(
                SelectDisplay: true,
                SetResolution: displays.Any(d => d.Modes is { Length: > 0 }),
                ListDisplays: true,
                SetHiDpi: false));
        return new WindowsDisplaySnapshot(topology, targets);
    }

    public static WindowsDisplayTarget? ResolveTarget(uint displayId)
    {
        var snapshot = Snapshot(displayId);
        if (displayId != 0 && snapshot.Targets.TryGetValue(displayId, out var exact))
            return exact;
        return snapshot.Selected;
    }

    public static WindowsDisplaySelection Select(
        uint displayId,
        uint widthPt,
        uint heightPt,
        uint refreshHz,
        bool hiDpi)
    {
        if (displayId == AllDisplaysId)
        {
            var allSnapshot = Snapshot(displayId);
            if (!allSnapshot.Targets.TryGetValue(AllDisplaysId, out var allDisplays))
                return Failure("all displays requires at least two monitors", AllDisplaysId);
            if (hiDpi)
                return Failure("HiDPI display modes are not supported by this Windows Host", AllDisplaysId);
            if (widthPt != 0 || heightPt != 0 || refreshHz != 0)
                return Failure("display mode cannot be changed for all displays", AllDisplaysId);
            return Success(allDisplays);
        }

        var snapshot = Snapshot(displayId);
        if (snapshot.Selected is not { } target)
            return Failure("no active display is available", displayId);

        uint actualId = displayId == 0 || !snapshot.Targets.ContainsKey(displayId)
            ? snapshot.Topology.SelectedId
            : displayId;
        if (actualId == 0 || !snapshot.Targets.TryGetValue(actualId, out target))
            return Failure("display is no longer online", actualId);

        if (hiDpi)
            return Failure("HiDPI display modes are not supported by this Windows Host", actualId);

        if (widthPt == 0 && heightPt == 0 && refreshHz == 0)
            return Success(target);

        if (!TryFindMode(target, widthPt, heightPt, refreshHz, out var mode))
            return Failure("requested resolution is not a valid mode for this display", actualId);

        mode.BitsPerPel = 32;
        mode.Fields = DmBitsPerPel | DmPelsWidth | DmPelsHeight;
        if (mode.DisplayFrequency > 1)
            mode.Fields |= DmDisplayFrequency;
        mode.Size = (ushort)Marshal.SizeOf<DevMode>();

        int rc = ChangeDisplaySettingsEx(target.DeviceName, ref mode, IntPtr.Zero, CdsUpdateRegistry, IntPtr.Zero);
        if (rc != 0)
            return Failure($"ChangeDisplaySettingsEx failed ({rc})", actualId);

        // Display drivers apply the mode asynchronously; poll briefly so the capture engine is
        // rebuilt with the real post-change pixel dimensions instead of the stale mode.
        for (int attempt = 0; attempt < 12; attempt++)
        {
            if (EnumerateTargets().TryGetValue(actualId, out var updated) &&
                updated.Width == (int)mode.PelsWidth &&
                updated.Height == (int)mode.PelsHeight)
                return Success(updated);
            Thread.Sleep(80);
        }

        if (EnumerateTargets().TryGetValue(actualId, out var finalTarget))
            return Success(finalTarget);
        return Failure("display changed but could not be re-read", actualId);
    }

    private static WindowsDisplayTarget? BuildAllDisplaysTarget(
        IReadOnlyDictionary<uint, WindowsDisplayTarget> realTargets)
    {
        if (realTargets.Count < 2)
            return null;

        int left = GetSystemMetrics(SmXVirtualScreen);
        int top = GetSystemMetrics(SmYVirtualScreen);
        int width = GetSystemMetrics(SmCxVirtualScreen);
        int height = GetSystemMetrics(SmCyVirtualScreen);
        if (width <= 0 || height <= 0)
            return null;

        // 合成表面按物理像素直接映射：远端逻辑坐标 == 物理坐标，输入映射 DPI 固定为 1.0。
        return new WindowsDisplayTarget(
            Id: AllDisplaysId,
            Name: "All Displays",
            DeviceName: "",
            Left: left,
            Top: top,
            Width: width,
            Height: height,
            DpiScale: 1.0,
            IsPrimary: false,
            RefreshHz: 0);
    }

    private static Dictionary<uint, WindowsDisplayTarget> EnumerateTargets()
    {
        var discovered = new List<(IntPtr Monitor, MonitorInfoEx Info)>();
        EnumerationSink = discovered;
        try
        {
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, MonitorCallback, IntPtr.Zero);
        }
        finally
        {
            EnumerationSink = null;
        }

        var result = new Dictionary<uint, WindowsDisplayTarget>();
        foreach (var item in discovered)
        {
            var target = BuildTarget(item.Monitor, item.Info);
            if (target != null)
                result[target.Id] = target;
        }
        return result;
    }

    private static bool OnMonitor(IntPtr monitor, IntPtr hdc, IntPtr rect, IntPtr data)
    {
        var info = new MonitorInfoEx
        {
            Size = Marshal.SizeOf<MonitorInfoEx>(),
            DeviceName = "",
        };
        if (!GetMonitorInfo(monitor, ref info) || string.IsNullOrWhiteSpace(info.DeviceName))
            return true;

        EnumerationSink?.Add((monitor, info));
        return true;
    }

    [ThreadStatic]
    private static List<(IntPtr Monitor, MonitorInfoEx Info)>? EnumerationSink;

    private static WindowsDisplayTarget? BuildTarget(IntPtr monitor, MonitorInfoEx info)
    {
        var device = new DisplayDevice
        {
            Size = Marshal.SizeOf<DisplayDevice>(),
            DeviceName = "",
            DeviceString = "",
            DeviceId = "",
            DeviceKey = "",
        };
        string deviceName = info.DeviceName;
        EnumDisplayDevices(deviceName, 0, ref device, 0);
        string displayName = string.IsNullOrWhiteSpace(device.DeviceString) ? deviceName : device.DeviceString.Trim();

        double dpiScale = 1.0;
        if (GetDpiForMonitor(monitor, 0, out uint dpiX, out _) == 0 && dpiX >= 72)
            dpiScale = dpiX / 96.0;

        var current = new DevMode { DeviceName = "", FormName = "", Size = (ushort)Marshal.SizeOf<DevMode>() };
        if (!EnumDisplaySettingsEx(deviceName, EnumCurrentSettings, ref current, 0))
            return null;

        int width = (int)current.PelsWidth;
        int height = (int)current.PelsHeight;
        if (width <= 0 || height <= 0)
            return null;

        uint id = StableDisplayId(deviceName);
        return new WindowsDisplayTarget(
            Id: id,
            Name: displayName,
            DeviceName: deviceName,
            Left: info.Monitor.Left,
            Top: info.Monitor.Top,
            Width: width,
            Height: height,
            DpiScale: dpiScale,
            IsPrimary: (info.Flags & MonitorInfoPrimary) != 0,
            RefreshHz: current.DisplayFrequency > 1 ? current.DisplayFrequency : 0);
    }

    private static List<RemoteDisplayMode> EnumerateModes(WindowsDisplayTarget target)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var modes = new List<RemoteDisplayMode>();
        for (int index = 0; index < 4096; index++)
        {
            var dm = new DevMode { DeviceName = "", FormName = "", Size = (ushort)Marshal.SizeOf<DevMode>() };
            if (!EnumDisplaySettingsEx(target.DeviceName, index, ref dm, 0))
                break;
            uint pixelWidth = dm.PelsWidth;
            uint pixelHeight = dm.PelsHeight;
            if (pixelWidth < 640 || pixelHeight < 480 || pixelWidth > 16384 || pixelHeight > 16384)
                continue;
            if (dm.BitsPerPel != 0 && dm.BitsPerPel < 24)
                continue;

            uint widthPt = (uint)Math.Max(1, Math.Round(pixelWidth / target.DpiScale));
            uint heightPt = (uint)Math.Max(1, Math.Round(pixelHeight / target.DpiScale));
            uint hz = dm.DisplayFrequency > 1 ? dm.DisplayFrequency : 0;
            string key = $"{widthPt}x{heightPt}/{pixelWidth}x{pixelHeight}/{hz}";
            if (!seen.Add(key))
                continue;
            modes.Add(new RemoteDisplayMode(
                Width: widthPt,
                Height: heightPt,
                PixelWidth: pixelWidth,
                PixelHeight: pixelHeight,
                RefreshHz: hz,
                HiDpi: false));
        }
        return modes
            .OrderBy(m => (long)m.PixelWidth * m.PixelHeight)
            .ThenBy(m => m.RefreshHz)
            .ToList();
    }

    private static bool TryFindMode(
        WindowsDisplayTarget target,
        uint widthPt,
        uint heightPt,
        uint refreshHz,
        out DevMode selected)
    {
        selected = default;
        uint desiredWidthPt = widthPt > 0 ? widthPt : target.LogicalWidth;
        uint desiredHeightPt = heightPt > 0 ? heightPt : target.LogicalHeight;
        bool found = false;
        uint bestRefresh = 0;

        for (int index = 0; index < 4096; index++)
        {
            var dm = new DevMode { DeviceName = "", FormName = "", Size = (ushort)Marshal.SizeOf<DevMode>() };
            if (!EnumDisplaySettingsEx(target.DeviceName, index, ref dm, 0))
                break;
            if (dm.PelsWidth < 640 || dm.PelsHeight < 480)
                continue;
            uint modeWidthPt = (uint)Math.Max(1, Math.Round(dm.PelsWidth / target.DpiScale));
            uint modeHeightPt = (uint)Math.Max(1, Math.Round(dm.PelsHeight / target.DpiScale));
            bool sizeMatches = modeWidthPt == desiredWidthPt && modeHeightPt == desiredHeightPt;
            if (!sizeMatches && widthPt > 0 && heightPt > 0)
                sizeMatches = dm.PelsWidth == widthPt && dm.PelsHeight == heightPt;
            if (!sizeMatches)
                continue;

            uint modeHz = dm.DisplayFrequency > 1 ? dm.DisplayFrequency : 0;
            if (refreshHz > 0 && Math.Abs((int)modeHz - (int)refreshHz) > 1)
                continue;
            if (found && modeHz < bestRefresh)
                continue;

            found = true;
            bestRefresh = modeHz;
            selected = dm;
        }
        return found;
    }

    private static uint StableDisplayId(string deviceName)
    {
        uint hash = 2166136261;
        foreach (char ch in deviceName.Trim().ToUpperInvariant())
        {
            hash ^= ch;
            hash *= 16777619;
        }
        return hash == 0 ? 1u : hash;
    }

    private static WindowsDisplaySelection Success(WindowsDisplayTarget target)
    {
        var result = new RemoteDisplaySelectionResult(
            Ok: true,
            Error: "",
            DisplayId: target.Id,
            Width: target.LogicalWidth,
            Height: target.LogicalHeight,
            PixelWidth: (uint)target.Width,
            PixelHeight: (uint)target.Height,
            HiDpi: false);
        return new WindowsDisplaySelection(result, target);
    }

    private static WindowsDisplaySelection Failure(string error, uint displayId)
    {
        var result = new RemoteDisplaySelectionResult(Ok: false, Error: error, DisplayId: displayId);
        return new WindowsDisplaySelection(result, null);
    }
}
