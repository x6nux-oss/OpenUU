using System.Runtime.InteropServices;

namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// 被控端隐私屏：在本机所有显示器上覆盖一层鼠标穿透、不可激活的黑色遮挡窗口，
/// 并通过 <c>SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)</c> 让该遮挡层不进入远端画面。
///
/// 能力边界（不伪造能力）：
/// - 仅当系统为 Windows 10 2004 (build 19041) 或更高、且当前采集路径支持排除遮挡层时才可启用。
/// - 覆盖窗口创建后会实测 WDA 亲和性；失败立即关闭遮挡层并返回 false。
/// - 本机操作者可随时按 <see cref="HostSessionEscape.HotkeyLabel"/> 恢复；<see cref="Stop"/> / <see cref="Dispose"/> 会关闭窗口。
/// </summary>
public sealed class PrivacyShield : IDisposable
{
    private const uint WDA_EXCLUDEFROMCAPTURE = 0x00000011;
    private const uint WS_EX_LAYERED = 0x00080000;
    private const uint WS_EX_TRANSPARENT = 0x00000020;
    private const uint WS_EX_TOOLWINDOW = 0x00000080;
    private const uint WS_EX_TOPMOST = 0x00000008;
    private const uint WS_EX_NOACTIVATE = 0x08000000;
    private const uint WS_POPUP = 0x80000000;
    private const uint WS_VISIBLE = 0x10000000;
    private const int SW_SHOWNOACTIVATE = 4;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_SHOWWINDOW = 0x0040;
    private const uint LWA_ALPHA = 0x00000002;
    private const uint PM_NOREMOVE = 0x0000;
    private const uint WM_QUIT = 0x0012;
    private const uint WM_PAINT = 0x000F;
    private const uint WM_ERASEBKGND = 0x0014;
    private const uint WM_DESTROY = 0x0002;
    private const uint WM_DISPLAYCHANGE = 0x007E;
    private const uint WM_NCHITTEST = 0x0084;
    private const uint WM_TIMER = 0x0113;
    private const uint WM_HOTKEY = 0x0312;
    private const int HTTRANSPARENT = -1;
    private const uint MOD_ALT = 0x0001;
    private const uint MOD_CONTROL = 0x0002;
    private const uint MOD_SHIFT = 0x0004;
    private const uint MOD_NOREPEAT = 0x4000;
    private const int VK_U = 0x55;
    private const int HotkeyId = 0x4F55;
    private const int RepositionTimerId = 1;
    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;
    private const uint DT_CENTER = 0x0001;
    private const uint DT_VCENTER = 0x0004;
    private const uint DT_WORDBREAK = 0x0010;
    private const int BLACK_BRUSH = 4;
    private const int DEFAULT_GUI_FONT = 17;
    private const int TRANSPARENT_BK = 1;
    private static readonly IntPtr HWND_TOPMOST = new(-1);
    private static readonly Lazy<bool> LazySupport = new(ProbeSupport, LazyThreadSafetyMode.ExecutionAndPublication);
    private static readonly WndProcDelegate DefProc = DefWindowProc;

    private delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WndClassEx
    {
        public uint cbSize;
        public uint style;
        public IntPtr lpfnWndProc;
        public int cbClsExtra;
        public int cbWndExtra;
        public IntPtr hInstance;
        public IntPtr hIcon;
        public IntPtr hCursor;
        public IntPtr hbrBackground;
        public string? lpszMenuName;
        public string lpszClassName;
        public IntPtr hIconSm;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Msg
    {
        public IntPtr Hwnd;
        public uint Message;
        public IntPtr WParam;
        public IntPtr LParam;
        public uint Time;
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PaintStruct
    {
        public IntPtr Hdc;
        public bool Erase;
        public Rect PaintRect;
        public bool Restore;
        public bool IncUpdate;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 32)]
        public byte[] Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct OsVersionInfoEx
    {
        public uint Size;
        public uint MajorVersion;
        public uint MinorVersion;
        public uint BuildNumber;
        public uint PlatformId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string ServicePack;
        public ushort ServicePackMajor;
        public ushort ServicePackMinor;
        public ushort SuiteMask;
        public byte ProductType;
        public byte Reserved;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern ushort RegisterClassEx(ref WndClassEx lpwcx);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool UnregisterClass(string className, IntPtr hInstance);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowEx(
        uint exStyle, string className, string windowName, uint style,
        int x, int y, int width, int height,
        IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr DefWindowProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint affinity);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowDisplayAffinity(IntPtr hWnd, out uint affinity);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);

    [DllImport("user32.dll")]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll")]
    private static extern bool SetLayeredWindowAttributes(IntPtr hWnd, uint colorKey, byte alpha, uint flags);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int cmd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr hWnd, IntPtr insertAfter, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll")]
    private static extern IntPtr SetTimer(IntPtr hWnd, IntPtr id, uint intervalMs, IntPtr callback);

    [DllImport("user32.dll")]
    private static extern bool KillTimer(IntPtr hWnd, IntPtr id);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hWnd, out Rect rect);

    [DllImport("user32.dll")]
    private static extern IntPtr BeginPaint(IntPtr hWnd, out PaintStruct paint);

    [DllImport("user32.dll")]
    private static extern bool EndPaint(IntPtr hWnd, ref PaintStruct paint);

    [DllImport("user32.dll")]
    private static extern int FillRect(IntPtr hdc, ref Rect rect, IntPtr brush);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int DrawText(IntPtr hdc, string text, int length, ref Rect rect, uint format);

    [DllImport("user32.dll")]
    private static extern bool InvalidateRect(IntPtr hWnd, IntPtr rect, bool erase);

    [DllImport("user32.dll")]
    private static extern void PostQuitMessage(int exitCode);

    [DllImport("gdi32.dll")]
    private static extern IntPtr GetStockObject(int index);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);

    [DllImport("gdi32.dll")]
    private static extern int SetBkMode(IntPtr hdc, int mode);

    [DllImport("gdi32.dll")]
    private static extern uint SetTextColor(IntPtr hdc, uint color);

    [DllImport("user32.dll")]
    private static extern bool PeekMessage(out Msg msg, IntPtr hWnd, uint min, uint max, uint remove);

    [DllImport("user32.dll")]
    private static extern int GetMessage(out Msg msg, IntPtr hWnd, uint min, uint max);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref Msg msg);

    [DllImport("user32.dll")]
    private static extern IntPtr DispatchMessage(ref Msg msg);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool PostThreadMessage(uint threadId, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandle(string? moduleName);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("ntdll.dll")]
    private static extern int RtlGetVersion(ref OsVersionInfoEx info);

    private readonly object _sync = new();
    private readonly ManualResetEventSlim _ready = new(false);

    private Thread? _thread;
    private uint _threadId;
    private IntPtr _hwnd;
    private string _className = "";
    private WndProcDelegate? _windowProc;
    private volatile bool _stopRequested;
    private int _startResult;
    private int _active;
    private int _disposed;

    public PrivacyShield(Func<bool>? captureSupportsExclusion = null)
    {
        CaptureSupportsExclusion = captureSupportsExclusion;
        HostSessionEscape.Triggered += Stop;
    }

    /// <summary>Windows 10 2004+ 且 WDA_EXCLUDEFROMCAPTURE 实测可用。</summary>
    public static bool IsSupported => LazySupport.Value;

    /// <summary>协议层公布能力时必须同时满足系统能力与实际采集路径。</summary>
    public static bool IsSupportedForCapture(bool captureExcludesOverlay)
        => IsSupported && captureExcludesOverlay;

    public bool IsActive => Volatile.Read(ref _active) == 1;

    /// <summary>
    /// 由协议层注入的采集路径检查：当前是否使用能排除遮挡层的采集路径
    /// （Windows 桌面复制 + WDA_EXCLUDEFROMCAPTURE；GDI 非主屏采集或未知路径返回 false）。
    /// </summary>
    public Func<bool>? CaptureSupportsExclusion { get; set; }

    /// <summary>状态变化回调；可能在后台线程触发，调用方需自行切回 UI 线程。</summary>
    public Action<bool>? OnStateChanged { get; set; }

    /// <summary>失败原因回调；调用方可将文本作为 DesktopAction.Result 回给远端。</summary>
    public Action<string>? OnStatus { get; set; }

    public bool Start()
    {
        if (Volatile.Read(ref _disposed) != 0)
            return false;

        if (!IsSupported)
        {
            Fail("privacy screen requires Windows 10 2004 (build 19041) or newer");
            return false;
        }

        var captureGate = CaptureSupportsExclusion;
        if (captureGate != null && !captureGate())
        {
            Fail("current capture path cannot exclude the privacy overlay");
            return false;
        }

        lock (_sync)
        {
            if (_thread != null)
                return IsActive;

            _stopRequested = false;
            Volatile.Write(ref _startResult, 0);
            _ready.Reset();
            _thread = new Thread(OverlayThread)
            {
                IsBackground = true,
                Name = "OpenUU-PrivacyShield"
            };
            _thread.Start();
        }

        _ready.Wait(TimeSpan.FromSeconds(3));
        if (Volatile.Read(ref _startResult) == 1)
        {
            PublishState(true);
            return true;
        }

        Stop();
        return false;
    }

    public void Stop()
    {
        Thread? thread;
        uint threadId;
        lock (_sync)
        {
            thread = _thread;
            threadId = _threadId;
            _thread = null;
            _threadId = 0;
            _stopRequested = true;
        }

        if (thread != null)
        {
            if (threadId != 0)
                PostThreadMessage(threadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            if (GetCurrentThreadId() != threadId)
                thread.Join(TimeSpan.FromMilliseconds(1500));
        }

        PublishState(false);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        HostSessionEscape.Triggered -= Stop;
        Stop();
        _ready.Dispose();
    }

    private void OverlayThread()
    {
        PeekMessage(out _, IntPtr.Zero, 0, 0, PM_NOREMOVE);
        lock (_sync)
        {
            _threadId = GetCurrentThreadId();
        }

        IntPtr instance = GetModuleHandle(null);
        try
        {
            _className = "OpenUU.PrivacyShield." + Environment.ProcessId;
            _windowProc = WindowProc;
            var wc = new WndClassEx
            {
                cbSize = (uint)Marshal.SizeOf<WndClassEx>(),
                style = 0,
                lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_windowProc),
                hInstance = instance,
                hbrBackground = GetStockObject(BLACK_BRUSH),
                lpszClassName = _className
            };
            if (RegisterClassEx(ref wc) == 0)
            {
                Fail("RegisterClassEx failed");
                return;
            }

            GetVirtualScreen(out int x, out int y, out int width, out int height);
            _hwnd = CreateWindowEx(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
                _className,
                "OpenUU Privacy Screen",
                WS_POPUP | WS_VISIBLE,
                x, y, width, height,
                IntPtr.Zero, IntPtr.Zero, instance, IntPtr.Zero);
            if (_hwnd == IntPtr.Zero)
            {
                Fail("CreateWindowEx failed");
                return;
            }

            SetLayeredWindowAttributes(_hwnd, 0, 255, LWA_ALPHA);
            bool excluded = SetWindowDisplayAffinity(_hwnd, WDA_EXCLUDEFROMCAPTURE) &&
                            GetWindowDisplayAffinity(_hwnd, out uint affinity) &&
                            affinity == WDA_EXCLUDEFROMCAPTURE;
            if (!excluded)
            {
                Fail("capture exclusion (WDA_EXCLUDEFROMCAPTURE) is not available for the overlay");
                return;
            }

            if (!RegisterHotKey(_hwnd, HotkeyId, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_U))
            {
                Fail($"local restore hotkey {HostSessionEscape.HotkeyLabel} is already in use");
                return;
            }

            ShowWindow(_hwnd, SW_SHOWNOACTIVATE);
            SetWindowPos(_hwnd, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
            SetTimer(_hwnd, new IntPtr(RepositionTimerId), 1000, IntPtr.Zero);

            Volatile.Write(ref _startResult, 1);
            _ready.Set();
            OpenUULogger.Shared.Info("PRIVACY", "privacy screen enabled (overlay excluded from capture)");

            while (!_stopRequested && GetMessage(out Msg msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
        }
        catch (Exception ex)
        {
            Fail(ex.Message);
        }
        finally
        {
            if (_hwnd != IntPtr.Zero)
            {
                KillTimer(_hwnd, new IntPtr(RepositionTimerId));
                UnregisterHotKey(_hwnd, HotkeyId);
                DestroyWindow(_hwnd);
                _hwnd = IntPtr.Zero;
            }
            if (_className.Length > 0)
            {
                UnregisterClass(_className, instance);
                _className = "";
            }
            PublishState(false);
            OpenUULogger.Shared.Info("PRIVACY", "privacy screen stopped");
        }
    }

    private IntPtr WindowProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        switch (msg)
        {
            case WM_PAINT:
                Paint(hWnd);
                return IntPtr.Zero;
            case WM_ERASEBKGND:
                return new IntPtr(1);
            case WM_NCHITTEST:
                // 让远端注入的鼠标点击穿透到真正的目标窗口。
                return new IntPtr(HTTRANSPARENT);
            case WM_TIMER:
            case WM_DISPLAYCHANGE:
                Reposition(hWnd);
                return IntPtr.Zero;
            case WM_HOTKEY:
                if (wParam.ToInt32() == HotkeyId)
                    ThreadPool.QueueUserWorkItem(_ => HostSessionEscape.Raise());
                return IntPtr.Zero;
            case WM_DESTROY:
                PostQuitMessage(0);
                return IntPtr.Zero;
            default:
                return DefWindowProc(hWnd, msg, wParam, lParam);
        }
    }

    private static void Paint(IntPtr hWnd)
    {
        var paint = new PaintStruct { Reserved = new byte[32] };
        IntPtr dc = BeginPaint(hWnd, out paint);
        if (dc == IntPtr.Zero)
            return;

        try
        {
            GetClientRect(hWnd, out Rect rect);
            FillRect(dc, ref rect, GetStockObject(BLACK_BRUSH));

            SetBkMode(dc, TRANSPARENT_BK);
            SetTextColor(dc, 0x00B4B4B4);
            IntPtr font = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));

            var textRect = rect;
            int middle = (rect.Top + rect.Bottom) / 2;
            textRect.Top = Math.Max(rect.Top, middle - 70);
            textRect.Bottom = Math.Min(rect.Bottom, middle + 70);
            string text = "隐私屏已开启 / Privacy screen on\n\n" +
                          $"按 {HostSessionEscape.HotkeyLabel} 恢复 / Press {HostSessionEscape.HotkeyLabel} to restore";
            DrawText(dc, text, -1, ref textRect, DT_CENTER | DT_VCENTER | DT_WORDBREAK);

            if (font != IntPtr.Zero)
                SelectObject(dc, font);
        }
        finally
        {
            EndPaint(hWnd, ref paint);
        }
    }

    private static void Reposition(IntPtr hWnd)
    {
        GetVirtualScreen(out int x, out int y, out int width, out int height);
        SetWindowPos(hWnd, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        InvalidateRect(hWnd, IntPtr.Zero, true);
    }

    private static void GetVirtualScreen(out int x, out int y, out int width, out int height)
    {
        x = GetSystemMetrics(SM_XVIRTUALSCREEN);
        y = GetSystemMetrics(SM_YVIRTUALSCREEN);
        width = Math.Max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        height = Math.Max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
    }

    private void Fail(string message)
    {
        OpenUULogger.Shared.Warn("PRIVACY", "privacy screen unavailable: " + message);
        try { OnStatus?.Invoke(message); }
        catch { }
        Volatile.Write(ref _startResult, -1);
        _ready.Set();
    }

    private void PublishState(bool active)
    {
        int next = active ? 1 : 0;
        if (Interlocked.Exchange(ref _active, next) == next)
            return;

        try { OnStateChanged?.Invoke(active); }
        catch { }
    }

    private static bool ProbeSupport()
    {
        if (!OperatingSystem.IsWindows() || !IsOsBuildSupported())
            return false;

        bool supported = false;
        using var done = new ManualResetEventSlim(false);
        var thread = new Thread(() =>
        {
            try { supported = ProbeOnThread(); }
            catch { supported = false; }
            finally { done.Set(); }
        })
        {
            IsBackground = true,
            Name = "OpenUU-PrivacyProbe"
        };
        thread.Start();
        done.Wait(TimeSpan.FromMilliseconds(1500));
        return supported;
    }

    private static bool ProbeOnThread()
    {
        IntPtr instance = GetModuleHandle(null);
        string className = "OpenUU.PrivacyProbe." + Environment.ProcessId;
        var wc = new WndClassEx
        {
            cbSize = (uint)Marshal.SizeOf<WndClassEx>(),
            lpfnWndProc = Marshal.GetFunctionPointerForDelegate(DefProc),
            hInstance = instance,
            lpszClassName = className
        };
        if (RegisterClassEx(ref wc) == 0)
            return false;

        IntPtr hwnd = CreateWindowEx(
            WS_EX_TOOLWINDOW, className, "OpenUU Privacy Probe", WS_POPUP,
            -32000, -32000, 16, 16,
            IntPtr.Zero, IntPtr.Zero, instance, IntPtr.Zero);
        if (hwnd == IntPtr.Zero)
        {
            UnregisterClass(className, instance);
            return false;
        }

        try
        {
            return SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) &&
                   GetWindowDisplayAffinity(hwnd, out uint affinity) &&
                   affinity == WDA_EXCLUDEFROMCAPTURE;
        }
        finally
        {
            DestroyWindow(hwnd);
            UnregisterClass(className, instance);
        }
    }

    private static bool IsOsBuildSupported()
    {
        var info = new OsVersionInfoEx
        {
            Size = (uint)Marshal.SizeOf<OsVersionInfoEx>(),
            ServicePack = ""
        };
        if (RtlGetVersion(ref info) == 0)
            return info.BuildNumber >= 19041;
        return Environment.OSVersion.Version.Build >= 19041;
    }
}
