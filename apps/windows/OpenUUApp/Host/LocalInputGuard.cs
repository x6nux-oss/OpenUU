using System.Runtime.InteropServices;

namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// 被控端本地物理输入屏蔽。只安装 WH_KEYBOARD_LL / WH_MOUSE_LL 用户态低级钩子，
/// 不放行任何本机物理事件，但始终放行带 INJECTED 标志的注入事件，
/// 因此远端 InputInjector 的 SendInput 不会被误伤。
///
/// 安全约束：
/// - 系统安全注意序列由 winlogon 在钩子链之前处理，本类不会也不应拦截；不安装键盘过滤驱动。
/// - 本地操作者随时可按 <see cref="HostSessionEscape.HotkeyLabel"/> 触发恢复，立即解除屏蔽。
/// - <see cref="Stop"/> / <see cref="Dispose"/> 无论处于何种状态都会卸载钩子。
/// </summary>
public sealed class LocalInputGuard : IDisposable
{
    private const int WH_KEYBOARD_LL = 13;
    private const int WH_MOUSE_LL = 14;
    private const uint WM_QUIT = 0x0012;
    private const uint WM_KEYDOWN = 0x0100;
    private const uint WM_KEYUP = 0x0101;
    private const uint WM_SYSKEYDOWN = 0x0104;
    private const uint WM_SYSKEYUP = 0x0105;
    private const uint PM_NOREMOVE = 0x0000;
    private const uint LLKHF_INJECTED = 0x10;
    private const uint LLMHF_INJECTED = 0x01;
    private const int VK_SHIFT = 0x10;
    private const int VK_CONTROL = 0x11;
    private const int VK_ALT = 0x12;
    private const int VK_LSHIFT = 0xA0;
    private const int VK_RSHIFT = 0xA1;
    private const int VK_LCONTROL = 0xA2;
    private const int VK_RCONTROL = 0xA3;
    private const int VK_LALT = 0xA4;
    private const int VK_RALT = 0xA5;
    private const int VK_U = 0x55;

    private delegate IntPtr LowLevelProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct KbdLlHookStruct
    {
        public uint VkCode;
        public uint ScanCode;
        public uint Flags;
        public uint Time;
        public IntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MsLlHookStruct
    {
        public int X;
        public int Y;
        public uint MouseData;
        public uint Flags;
        public uint Time;
        public IntPtr ExtraInfo;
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

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelProc lpfn, IntPtr hMod, uint dwThreadId);

    [DllImport("user32.dll")]
    private static extern bool UnhookWindowsHookEx(IntPtr hhk);

    [DllImport("user32.dll")]
    private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandle(string? lpModuleName);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    private static extern bool PeekMessage(out Msg lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [DllImport("user32.dll")]
    private static extern int GetMessage(out Msg lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref Msg lpMsg);

    [DllImport("user32.dll")]
    private static extern IntPtr DispatchMessage(ref Msg lpMsg);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool PostThreadMessage(uint idThread, uint msg, IntPtr wParam, IntPtr lParam);

    private readonly object _sync = new();
    private readonly ManualResetEventSlim _ready = new(false);
    private readonly LowLevelProc _keyboardProc;
    private readonly LowLevelProc _mouseProc;
    private readonly HashSet<int> _physicalDown = new();

    private Thread? _thread;
    private uint _threadId;
    private IntPtr _keyboardHook;
    private IntPtr _mouseHook;
    private volatile bool _stopRequested;
    private bool _releasing;
    private int _startResult;
    private int _active;
    private int _disposed;

    public LocalInputGuard()
    {
        _keyboardProc = KeyboardProc;
        _mouseProc = MouseProc;
        HostSessionEscape.Triggered += Stop;
    }

    /// <summary>Windows 用户态低级钩子始终可用；实际安装结果以 <see cref="Start"/> 返回值为准。</summary>
    public static bool IsSupported => OperatingSystem.IsWindows();

    public bool IsActive => Volatile.Read(ref _active) == 1;

    /// <summary>状态变化回调；可能在钩子线程或线程池线程触发，调用方需自行切回 UI 线程。</summary>
    public Action<bool>? OnStateChanged { get; set; }

    public bool Start()
    {
        if (Volatile.Read(ref _disposed) != 0)
            return false;

        lock (_sync)
        {
            if (_thread != null)
                return IsActive;

            _stopRequested = false;
            _releasing = false;
            Volatile.Write(ref _startResult, 0);
            _ready.Reset();
            _thread = new Thread(HookThread)
            {
                IsBackground = true,
                Name = "OpenUU-LocalInputBlock"
            };
            _thread.Start();
        }

        try { _ready.Wait(TimeSpan.FromSeconds(2)); }
        catch (ObjectDisposedException) { return false; }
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
                thread.Join(TimeSpan.FromMilliseconds(1200));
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

    private void HookThread()
    {
        // 先创建线程消息队列，保证 Stop() 可以随时 PostThreadMessage(WM_QUIT) 唤醒。
        PeekMessage(out _, IntPtr.Zero, 0, 0, PM_NOREMOVE);
        lock (_sync)
        {
            _threadId = GetCurrentThreadId();
        }

        IntPtr module = GetModuleHandle(null);
        _keyboardHook = SetWindowsHookEx(WH_KEYBOARD_LL, _keyboardProc, module, 0);
        _mouseHook = SetWindowsHookEx(WH_MOUSE_LL, _mouseProc, module, 0);
        if (_keyboardHook == IntPtr.Zero || _mouseHook == IntPtr.Zero)
        {
            OpenUULogger.Shared.Error("INPUT", "LocalInputGuard hook install failed");
            Unhook();
            Volatile.Write(ref _startResult, -1);
            MarkReady();
            return;
        }

        Volatile.Write(ref _startResult, 1);
        MarkReady();
        OpenUULogger.Shared.Info("INPUT", $"Local input blocked; press {HostSessionEscape.HotkeyLabel} locally to restore");

        try
        {
            while (!_stopRequested && GetMessage(out Msg msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
        }
        finally
        {
            Unhook();
            PublishState(false);
        }
    }

    private void Unhook()
    {
        if (_keyboardHook != IntPtr.Zero)
        {
            UnhookWindowsHookEx(_keyboardHook);
            _keyboardHook = IntPtr.Zero;
        }
        if (_mouseHook != IntPtr.Zero)
        {
            UnhookWindowsHookEx(_mouseHook);
            _mouseHook = IntPtr.Zero;
        }
        _physicalDown.Clear();
    }

    private void MarkReady()
    {
        try { _ready.Set(); }
        catch (ObjectDisposedException) { }
    }

    private IntPtr KeyboardProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0)
            return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);

        var info = Marshal.PtrToStructure<KbdLlHookStruct>(lParam);
        if ((info.Flags & LLKHF_INJECTED) != 0)
            return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);

        if (_releasing)
            return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);

        uint msg = unchecked((uint)wParam.ToInt64());
        int vk = unchecked((int)info.VkCode);

        if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN)
        {
            _physicalDown.Add(vk);
            if (IsEscapeChordDown())
                TriggerEscape();
        }
        else if (msg == WM_KEYUP || msg == WM_SYSKEYUP)
        {
            _physicalDown.Remove(vk);
        }

        // 屏蔽本机物理键盘（包括对系统热键的本地触发）；系统安全注意序列不会进入此钩子。
        return new IntPtr(1);
    }

    private IntPtr MouseProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0)
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);

        var info = Marshal.PtrToStructure<MsLlHookStruct>(lParam);
        if ((info.Flags & LLMHF_INJECTED) != 0 || _releasing)
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);

        return new IntPtr(1);
    }

    private bool IsEscapeChordDown()
    {
        if (!_physicalDown.Contains(VK_U))
            return false;

        bool ctrl = _physicalDown.Contains(VK_CONTROL) ||
                    _physicalDown.Contains(VK_LCONTROL) ||
                    _physicalDown.Contains(VK_RCONTROL);
        bool alt = _physicalDown.Contains(VK_ALT) ||
                   _physicalDown.Contains(VK_LALT) ||
                   _physicalDown.Contains(VK_RALT);
        bool shift = _physicalDown.Contains(VK_SHIFT) ||
                     _physicalDown.Contains(VK_LSHIFT) ||
                     _physicalDown.Contains(VK_RSHIFT);
        return ctrl && alt && shift;
    }

    private void TriggerEscape()
    {
        _releasing = true;
        OpenUULogger.Shared.Info("INPUT", $"Local {HostSessionEscape.HotkeyLabel} pressed; restoring local input");
        PublishState(false);
        ThreadPool.QueueUserWorkItem(_ => HostSessionEscape.Raise());
    }

    private void PublishState(bool active)
    {
        int next = active ? 1 : 0;
        if (Interlocked.Exchange(ref _active, next) == next)
            return;

        try { OnStateChanged?.Invoke(active); }
        catch { }
    }
}
