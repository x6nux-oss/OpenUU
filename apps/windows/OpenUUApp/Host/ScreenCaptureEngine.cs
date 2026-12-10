using System.Diagnostics;
using System.Runtime.InteropServices;

namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// Captures a single Windows <c>HWND</c> (via DWM composition surface <c>PrintWindow(PW_RENDERFULLCONTENT)</c>)
/// or the primary monitor (via DXGI <c>IDXGIOutputDuplication</c> with GDI fallback), skips unchanged idle frames,
/// and encodes into low-latency Annex-B H.264 / HEVC via <c>openuu_win_media.dll</c>.
/// </summary>
public sealed record ClientStreamQualityConfig(
    uint Mode = 0, // 0=Auto, 1=High, 2=Balanced, 3=Smooth, 4=Low
    int MaxLongEdge = 0,
    int MaxFps = 0,
    int MaxBitrateKbps = 0,
    bool PreferHevc = false,
    bool HevcUnsupported = false,
    uint PreferredCodec = 0,
    bool SupportsVp9 = false,
    bool SupportsVp8 = false,
    bool SupportsAv1 = false,
    bool Prefer444 = false
);

public enum HostVideoQuality
{
    Auto,
    Standard,
    Hd,
    SuperHd,
    BluRay,
    Original
}

public static class HostVideoQualityExtensions
{
    public const int MaxBitrateLimitMbps = 120;

    public static int? MaxLongEdge(this HostVideoQuality quality) => quality switch
    {
        HostVideoQuality.Standard => 960,
        HostVideoQuality.Hd => 1280,
        HostVideoQuality.SuperHd => 1920,
        HostVideoQuality.BluRay => 2560,
        _ => null
    };

    public static int BitrateLimitMbps(this HostVideoQuality quality) => quality switch
    {
        HostVideoQuality.Standard => 2,
        HostVideoQuality.Hd => 3,
        HostVideoQuality.SuperHd => 6,
        HostVideoQuality.BluRay => 10,
        _ => 0
    };
}

internal static class SoftwareVideoEncoderNative
{
    [DllImport("openuu_win_vp9", CallingConvention = CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.I1)]
    internal static extern bool openuu_video_encoder_set_bitrate(IntPtr encoder, int bitrateKbps);
}

public sealed unsafe class ScreenCaptureEngine : IDisposable
{
    public delegate void EncodedFrameHandler(
        byte codec,
        byte flags,
        uint windowId,
        ulong ptsUs,
        ushort reportedWidth,
        ushort reportedHeight,
        ReadOnlySpan<byte> annexBData
    );

    public EncodedFrameHandler? OnEncodedFrame { get; set; }
    public Action? OnSecureDesktopBlocked { get; set; }

    /// <summary>
    /// 当前桌面采集路径能否排除本进程的隐私遮挡层：
    /// DXGI 桌面复制会遵守 WDA_EXCLUDEFROMCAPTURE；GDI BitBlt（非主屏）无法保证。
    /// </summary>
    public bool CanExcludeCaptureOverlay => _isFullDesktop && _useDesktopDxgi;
    public volatile bool PrivacyCaptureActive;

    private readonly object _sync = new();
    private CancellationTokenSource? _cts;
    private Task? _loopTask;

    private IntPtr _targetHwnd;
    private uint _targetWindowId;
    private bool _isFullDesktop;
    private bool _isFloatingPopover;
    private WindowsDisplayTarget? _desktopTarget;
    private bool _useDesktopDxgi = true;

    private float _logicalWidth;
    private float _logicalHeight;
    private int _physicalWidth;
    private int _physicalHeight;
    private volatile int _baseFps = 45;
    private int _hostVideoQuality;
    private int _hostBitrateLimitMbps;
    private volatile bool _dynamicResolutionEnabled = true;
    private StreamNetworkTier _networkTier = StreamNetworkTier.Lan;
    private volatile uint _linkRttMs;
    private ClientStreamQualityConfig _clientQuality = new();
    private volatile int _congestionLevel;
    private long _lastCongestionTickMs;
    private volatile bool _forceKeyframe = true;
    private int _reconfigRequested;

    private void RequestReconfigure() => Interlocked.Exchange(ref _reconfigRequested, 1);

    public uint LinkRttMs
    {
        get => _linkRttMs;
        set
        {
            uint prevBucket = _linkRttMs >= 140 ? 2u : (_linkRttMs >= 65 ? 1u : 0u);
            uint nextBucket = value >= 140 ? 2u : (value >= 65 ? 1u : 0u);
            _linkRttMs = value;
            if (prevBucket != nextBucket)
                RequestReconfigure();
        }
    }

    public ClientStreamQualityConfig ClientQuality
    {
        get => _clientQuality;
        set
        {
            if (_clientQuality != value)
            {
                _clientQuality = value;
                RequestReconfigure();
            }
        }
    }

    public HostVideoQuality HostVideoQuality
    {
        get => (HostVideoQuality)Volatile.Read(ref _hostVideoQuality);
        set
        {
            int next = (int)value;
            if (Interlocked.Exchange(ref _hostVideoQuality, next) != next)
                RequestReconfigure();
        }
    }

    public int HostBitrateLimitMbps
    {
        get => Volatile.Read(ref _hostBitrateLimitMbps);
        set
        {
            int next = Math.Clamp(value, 0, HostVideoQualityExtensions.MaxBitrateLimitMbps);
            Interlocked.Exchange(ref _hostBitrateLimitMbps, next);
        }
    }

    public void HandleCongestion()
    {
        if (!_isFloatingPopover && _congestionLevel < 2)
        {
            _congestionLevel = Math.Min(2, _congestionLevel + 1);
            RequestReconfigure();
        }
        Interlocked.Exchange(ref _lastCongestionTickMs, Environment.TickCount64);
        _forceKeyframe = true;
    }

    public bool DynamicResolutionEnabled
    {
        get => _dynamicResolutionEnabled;
        set
        {
            if (_dynamicResolutionEnabled != value)
            {
                _dynamicResolutionEnabled = value;
                RequestReconfigure();
            }
        }
    }

    public StreamNetworkTier NetworkTier
    {
        get => _networkTier;
        set
        {
            if (_networkTier != value)
            {
                _networkTier = value;
                RequestReconfigure();
            }
        }
    }

    public void SetTargetFps(int fps)
    {
        int clamped = fps == 0 ? 0 : Math.Clamp(fps, 20, 120);
        if (_baseFps != clamped)
        {
            _baseFps = clamped;
            RequestReconfigure();
        }
    }

    public void RequestKeyframe() => _forceKeyframe = true;

    public void UpdateWindowLogicalSize(float logicalW, float logicalH, int physicalW = 0, int physicalH = 0)
    {
        lock (_sync)
        {
            bool logChanged = MathF.Abs(logicalW - _logicalWidth) > 2f || MathF.Abs(logicalH - _logicalHeight) > 2f;
            bool physChanged = physicalW >= 48 && physicalH >= 32 &&
                               (Math.Abs(physicalW - _physicalWidth) > 2 || Math.Abs(physicalH - _physicalHeight) > 2);
            if (logChanged || physChanged)
            {
                _logicalWidth = MathF.Max(48f, logicalW);
                _logicalHeight = MathF.Max(32f, logicalH);
                if (physicalW >= 48 && physicalH >= 32)
                {
                    _physicalWidth = physicalW;
                    _physicalHeight = physicalH;
                }
                RequestReconfigure();
            }
        }
    }

    public void StartWindowCapture(ShareableWindowItem item, int fps)
    {
        Stop();
        lock (_sync)
        {
            _targetHwnd = item.Hwnd;
            _targetWindowId = item.WindowId;
            _isFullDesktop = false;
            _isFloatingPopover = item.IsPopup;
            _logicalWidth = MathF.Max(48f, item.LogicalWidth);
            _logicalHeight = MathF.Max(32f, item.LogicalHeight);
            _physicalWidth = Math.Max(64, item.PhysicalBounds.Width);
            _physicalHeight = Math.Max(48, item.PhysicalBounds.Height);
            _baseFps = fps == 0 ? 0 : Math.Clamp(fps, 20, 120);
            _forceKeyframe = true;
            Interlocked.Exchange(ref _reconfigRequested, 0);

            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            _loopTask = Task.Factory.StartNew(
                () => CaptureLoop(token),
                token,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default
            );
        }
    }

    public (int ScreenW, int ScreenH) StartDesktopCapture(uint windowId, int fps)
        => StartDesktopCapture(null, windowId, fps);

    internal (int ScreenW, int ScreenH) StartDesktopCapture(WindowsDisplayTarget? target, uint windowId, int fps)
    {
        Stop();
        int screenW;
        int screenH;
        double dpiScale;
        if (target != null)
        {
            screenW = Math.Max(64, target.Width);
            screenH = Math.Max(64, target.Height);
            dpiScale = target.DpiScale;
        }
        else
        {
            screenW = Math.Max(640, Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN));
            screenH = Math.Max(480, Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN));
            dpiScale = Win32Interop.GetDpiScale(IntPtr.Zero);
        }
        if (dpiScale <= 0.1) dpiScale = 1.0;

        lock (_sync)
        {
            _targetHwnd = IntPtr.Zero;
            _targetWindowId = windowId;
            _isFullDesktop = true;
            _isFloatingPopover = false;
            _desktopTarget = target;
            _useDesktopDxgi = DesktopCaptureUsesDxgi(target);
            _physicalWidth = screenW;
            _physicalHeight = screenH;
            _logicalWidth = (float)(screenW / dpiScale);
            _logicalHeight = (float)(screenH / dpiScale);
            _baseFps = fps == 0 ? 0 : Math.Clamp(fps, 20, 120);
            _forceKeyframe = true;
            Interlocked.Exchange(ref _reconfigRequested, 0);

            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            _loopTask = Task.Factory.StartNew(
                () => CaptureLoop(token),
                token,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default
            );
        }

        return ((int)_logicalWidth, (int)_logicalHeight);
    }

    internal static bool DesktopCaptureUsesDxgi(WindowsDisplayTarget? target)
        // DXGI duplication only exposes the primary adapter output; the all-displays aggregate spans
        // multiple outputs and therefore must always use GDI.
        => target == null ||
           (!target.IsAllDisplays && target.IsPrimary && target.Left == 0 && target.Top == 0);

    public void Stop()
    {
        CancellationTokenSource? cts;
        Task? task;
        lock (_sync)
        {
            cts = _cts;
            task = _loopTask;
            _cts = null;
            _loopTask = null;
        }
        if (cts != null)
        {
            cts.Cancel();
            try { task?.Wait(TimeSpan.FromMilliseconds(800)); }
            catch { }
            cts.Dispose();
        }
    }

    public void Dispose() => Stop();

    private (int EncW, int EncH, ushort ReportedW, ushort ReportedH) ComputeDimensions(
        float logW,
        float logH,
        int physW,
        int physH,
        StreamNetworkTier tier,
        bool dynRes,
        uint rttMs,
        int congLevel,
        ClientStreamQualityConfig q,
        HostVideoQuality hostQuality
    )
    {
        int reportedW = Math.Max(2, ((int)MathF.Round(logW * 2.0f)) & ~1);
        int reportedH = Math.Max(2, ((int)MathF.Round(logH * 2.0f)) & ~1);

        int nativeW = Math.Max(64, (physW > 0 ? physW : (int)MathF.Round(logW)) & ~1);
        int nativeH = Math.Max(64, (physH > 0 ? physH : (int)MathF.Round(logH)) & ~1);

        int encW = nativeW;
        int encH = nativeH;

        if (_isFloatingPopover)
        {
            if (encW < 128 || encH < 128)
            {
                float popScale = MathF.Max(128f / encW, 128f / encH);
                encW = Math.Max(128, ((int)MathF.Ceiling(encW * popScale)) & ~1);
                encH = Math.Max(128, ((int)MathF.Ceiling(encH * popScale)) & ~1);
            }
        }
        else
        {
            float targetMaxPx = dynRes
                ? tier switch
                {
                    StreamNetworkTier.Lan => 3200f,
                    StreamNetworkTier.WanDirect => (rttMs >= 140 || congLevel >= 2) ? 1280f : ((rttMs >= 65 || congLevel == 1) ? 1600f : 2560f),
                    StreamNetworkTier.WanRelay => (rttMs >= 130 || congLevel >= 1) ? 1280f : 1920f,
                    _ => 2560f
                }
                : tier switch
                {
                    StreamNetworkTier.WanRelay => 2560f,
                    _ => 3840f
                };

            targetMaxPx = q.Mode switch
            {
                1 => MathF.Min(targetMaxPx, 2560f),
                2 => MathF.Min(targetMaxPx, 1920f),
                3 => MathF.Min(targetMaxPx, 1280f),
                4 => MathF.Min(targetMaxPx, 960f),
                _ => congLevel >= 2 ? MathF.Min(targetMaxPx, 1280f) : (congLevel == 1 ? MathF.Min(targetMaxPx, 1600f) : targetMaxPx)
            };

            if (q.MaxLongEdge > 0)
                targetMaxPx = MathF.Min(targetMaxPx, Math.Max(640, q.MaxLongEdge));

            if (hostQuality.MaxLongEdge() is int hostMaxEdge)
                targetMaxPx = MathF.Min(targetMaxPx, Math.Max(640, hostMaxEdge));

            float maxPhysEdge = MathF.Max(1f, Math.Max(nativeW, nativeH));
            if (maxPhysEdge > targetMaxPx)
            {
                float scale = targetMaxPx / maxPhysEdge;
                encW = Math.Max(64, ((int)MathF.Round(nativeW * scale)) & ~1);
                encH = Math.Max(64, ((int)MathF.Round(nativeH * scale)) & ~1);
            }
        }

        return (encW, encH, (ushort)Math.Min(65534, reportedW), (ushort)Math.Min(65534, reportedH));
    }

    private static int EffectiveFps(int baseFps, StreamNetworkTier tier, uint rttMs, int congLevel, ClientStreamQualityConfig q)
    {
        int requested = baseFps == 0 ? int.MaxValue : Math.Clamp(baseFps, 20, 120);
        int cap = tier switch
        {
            StreamNetworkTier.Lan => requested,
            StreamNetworkTier.WanDirect => Math.Min(requested, (rttMs >= 95 || congLevel >= 1) ? 30 : 45),
            StreamNetworkTier.WanRelay => Math.Min(30, requested),
            _ => 45
        };
        cap = q.Mode switch
        {
            1 => cap,
            2 => Math.Min(cap, 45),
            3 => Math.Min(cap, 30),
            4 => Math.Min(cap, 24),
            _ => congLevel >= 2 ? Math.Min(cap, 24) : cap
        };
        if (congLevel >= 2)
            cap = Math.Min(cap, 24);
        if (q.MaxFps > 0)
            cap = Math.Min(cap, Math.Max(15, q.MaxFps));
        return cap == int.MaxValue ? 0 : Math.Clamp(cap, 15, 120);
    }

    private static IEnumerable<int> EncoderFpsCandidates(int preferredFps)
    {
        int top = preferredFps == 0 ? 120 : Math.Clamp(preferredFps, 15, 120);
        yield return top;
        foreach (int candidate in new[] { 120, 90, 60, 45, 30, 24, 20, 15 })
        {
            if (candidate < top)
                yield return candidate;
        }
    }

    private static int ComputeBitrate(
        int width,
        int height,
        int fps,
        StreamNetworkTier tier,
        uint rttMs,
        int congLevel,
        ClientStreamQualityConfig q,
        HostVideoQuality hostQuality,
        int hostBitrateLimitMbps)
    {
        long pixels = (long)width * height;
        double fpsFactor = 0.25 + 0.75 * (Math.Clamp(fps, 20, 120) / 60.0);
        int manualMbps = Math.Clamp(hostBitrateLimitMbps, 0, HostVideoQualityExtensions.MaxBitrateLimitMbps);
        int lanCap = manualMbps > 0 ? manualMbps * 1_000_000 : 16_000_000;
        int bps = tier switch
        {
            StreamNetworkTier.Lan => Math.Max(4_000_000, (int)(Math.Min(lanCap, Math.Max(6_000_000L, (long)(pixels * 4.2))) * fpsFactor)),
            StreamNetworkTier.WanDirect => Math.Max(1_800_000, (int)(Math.Min(6_500_000L, Math.Max(2_400_000L, (long)(pixels * 2.1))) * fpsFactor)),
            StreamNetworkTier.WanRelay => (int)Math.Clamp((long)(pixels * 1.35), 1_000_000L, 3_000_000L),
            _ => 6_000_000
        };
        bps = q.Mode switch
        {
            1 => Math.Min(bps, 10_000_000),
            2 => Math.Min(bps, Math.Min(3_600_000, Math.Max(1_200_000, (int)(pixels * 1.85 * fpsFactor)))),
            3 => Math.Min(bps, Math.Min(1_750_000, Math.Max(750_000, (int)(pixels * 1.25 * fpsFactor)))),
            4 => Math.Min(bps, Math.Min(920_000, Math.Max(450_000, (int)(pixels * 0.90 * fpsFactor)))),
            _ => rttMs >= 140 ? Math.Min(bps, 1_300_000) : (rttMs >= 65 && tier != StreamNetworkTier.Lan ? Math.Min(bps, 2_200_000) : bps)
        };
        if (congLevel == 1) bps = (int)(bps * 0.72);
        else if (congLevel >= 2) bps = (int)(bps * 0.52);
        if (q.MaxBitrateKbps > 0)
            bps = Math.Min(bps, Math.Max(350_000, q.MaxBitrateKbps * 1000));
        int presetMbps = hostQuality.BitrateLimitMbps();
        if (presetMbps > 0)
            bps = Math.Min(bps, presetMbps * 1_000_000);
        if (manualMbps > 0)
            bps = Math.Min(bps, manualMbps * 1_000_000);
        return Math.Max(350_000, bps);
    }

    private void CaptureLoop(CancellationToken ct)
    {
        OpenUUNativeMethods.openuu_media_startup();

        IntPtr encoder = IntPtr.Zero;
        IntPtr dxgiCap = IntPtr.Zero;
        GdiDesktopCapturer? gdiCap = null;
        byte actualCodec = 1;
        int activeEncW = 0;
        int activeEncH = 0;
        int activeFps = 30;
        int activeCaptureFps = 30;
        int activeRequestedFps = 0;
        int activeBitrate = 0;
        ushort reportedW = 0;
        ushort reportedH = 0;

        byte[] bgraBuf = Array.Empty<byte>();
        byte[] annexBBuf = new byte[16 * 1024 * 1024];
        ulong lastHash = 0;
        long sentFramesAfterStart = 0;
        var sw = Stopwatch.StartNew();
        long lastSentTickMs = 0;
        long lastSecureDeskWarnMs = -60_000;
        bool wasCaptureBlocked = false;
        bool needsIdleRefine = false;
        bool softwareChroma444 = false;
        var failedSoftwareCodecs = new HashSet<byte>();

        try
        {
            if (_isFullDesktop)
            {
                if (_useDesktopDxgi)
                {
                    dxgiCap = OpenUUNativeMethods.openuu_dxgi_capturer_create(out int scrW, out int scrH);
                    if (scrW > 0 && scrH > 0)
                    {
                        double dpi = Win32Interop.GetDpiScale(IntPtr.Zero);
                        if (dpi <= 0.1) dpi = 1.0;
                        lock (_sync)
                        {
                            _physicalWidth = scrW;
                            _physicalHeight = scrH;
                            _logicalWidth = (float)(scrW / dpi);
                            _logicalHeight = (float)(scrH / dpi);
                        }
                    }
                }
                else if (_desktopTarget is { } desktopTarget)
                {
                    try
                    {
                        gdiCap = new GdiDesktopCapturer(desktopTarget);
                    }
                    catch (Exception ex)
                    {
                        OpenUULogger.Shared.Error("CAPTURE", $"GdiDesktopCapturer create failed win={_targetWindowId}: {ex.Message}");
                    }
                }
            }

            while (!ct.IsCancellationRequested)
            {
                long frameStartMs = sw.ElapsedMilliseconds;

                if (!_isFullDesktop && _targetHwnd != IntPtr.Zero)
                {
                    if (!Win32Interop.IsWindow(_targetHwnd))
                        break;

                    if (!Win32Interop.IsIconic(_targetHwnd))
                    {
                        var vis = Win32Interop.GetVisibleWindowBounds(_targetHwnd);
                        double scale = Win32Interop.GetDpiScale(_targetHwnd);
                        float curLogW = (float)(vis.Width / scale);
                        float curLogH = (float)(vis.Height / scale);
                        if (curLogW >= 44f && curLogH >= 28f && vis.Width >= 48 && vis.Height >= 32)
                        {
                            lock (_sync)
                            {
                                if (MathF.Abs(curLogW - _logicalWidth) > 2f ||
                                    MathF.Abs(curLogH - _logicalHeight) > 2f ||
                                    Math.Abs(vis.Width - _physicalWidth) > 2 ||
                                    Math.Abs(vis.Height - _physicalHeight) > 2)
                                {
                                    _logicalWidth = curLogW;
                                    _logicalHeight = curLogH;
                                    _physicalWidth = vis.Width;
                                    _physicalHeight = vis.Height;
                                    RequestReconfigure();
                                }
                            }
                        }
                    }
                }

                float snapLogW, snapLogH;
                int snapPhysW, snapPhysH;
                lock (_sync)
                {
                    snapLogW = _logicalWidth;
                    snapLogH = _logicalHeight;
                    snapPhysW = _physicalWidth;
                    snapPhysH = _physicalHeight;
                }
                if (_congestionLevel > 0 && Environment.TickCount64 - Interlocked.Read(ref _lastCongestionTickMs) >= 8000)
                {
                    _congestionLevel = Math.Max(0, _congestionLevel - 1);
                    Interlocked.Exchange(ref _lastCongestionTickMs, Environment.TickCount64);
                    RequestReconfigure();
                }

                bool reconfigRequested = Interlocked.Exchange(ref _reconfigRequested, 0) != 0;
                var tier = _networkTier;
                uint rtt = _linkRttMs;
                int cong = _congestionLevel;
                var q = _clientQuality;
                var hostQuality = HostVideoQuality;
                int hostBitrateLimit = HostBitrateLimitMbps;
                int effFps = EffectiveFps(_baseFps, tier, rtt, cong, q);
                var dims = ComputeDimensions(snapLogW, snapLogH, snapPhysW, snapPhysH, tier, _dynamicResolutionEnabled, rtt, cong, q, hostQuality);
                int liveBitrate = encoder == IntPtr.Zero
                    ? 0
                    : ComputeBitrate(activeEncW, activeEncH, activeFps, tier, rtt, cong, q, hostQuality, hostBitrateLimit);
                if (encoder == IntPtr.Zero || reconfigRequested ||
                    dims.EncW != activeEncW || dims.EncH != activeEncH ||
                    effFps != activeRequestedFps)
                {
                    if (encoder != IntPtr.Zero)
                    {
                        DestroyEncoder(encoder, actualCodec);
                        encoder = IntPtr.Zero;
                    }
                    activeEncW = dims.EncW;
                    activeEncH = dims.EncH;
                    activeRequestedFps = effFps;
                    reportedW = dims.ReportedW;
                    reportedH = dims.ReportedH;

                    int preferredEncoderFps = effFps == 0 ? 120 : effFps;
                    bool hevcAllowed = !q.HevcUnsupported && !_isFloatingPopover;
                    bool wantHevc = q.PreferredCodec switch
                    {
                        1 => false,
                        2 => hevcAllowed,
                        3 or 4 or 5 => false,
                        _ => hevcAllowed && (tier.PrefersHevc() || q.PreferHevc || q.Mode is 3 or 4)
                    };
                    byte preferredCodec = wantHevc ? (byte)2 : (byte)1;
                    byte softwareCodec = _isFloatingPopover ? (byte)0 : (byte)(q.PreferredCodec switch
                    {
                        3 when q.SupportsVp8 => 3,
                        4 when q.SupportsVp9 => 4,
                        5 when q.SupportsAv1 => 5,
                        0 when q.Prefer444 && q.SupportsVp9 => 4,
                        0 when q.Prefer444 && q.SupportsAv1 => 5,
                        _ => 0,
                    });
                    softwareChroma444 = softwareCodec != 3 && q.Prefer444;
                    bool softwareAttempted = softwareCodec != 0 &&
                        !failedSoftwareCodecs.Contains(softwareCodec) &&
                        SoftwareVideoCodecs.IsAvailable(softwareCodec);
                    int selectedFps = 0;
                    int selectedBitrate = 0;
                    bool softwareCreated = false;

                    foreach (int candidateFps in EncoderFpsCandidates(preferredEncoderFps))
                    {
                        int candidateBitrate = ComputeBitrate(
                            activeEncW, activeEncH, candidateFps, tier, rtt, cong, q, hostQuality, hostBitrateLimit);
                        if (softwareAttempted && !softwareCreated)
                        {
                            encoder = OpenUUNativeMethods.openuu_video_encoder_create(
                                softwareCodec, activeEncW, activeEncH, candidateFps,
                                Math.Clamp(candidateBitrate / 1000, 1, 120000), softwareChroma444);
                            if (encoder != IntPtr.Zero)
                            {
                                actualCodec = softwareCodec;
                                softwareCreated = true;
                                selectedFps = candidateFps;
                                selectedBitrate = candidateBitrate;
                                break;
                            }
                        }

                        encoder = OpenUUNativeMethods.openuu_encoder_create(
                            activeEncW, activeEncH, candidateFps, candidateBitrate,
                            preferredCodec, out actualCodec, out _);
                        if (encoder != IntPtr.Zero)
                        {
                            selectedFps = candidateFps;
                            selectedBitrate = candidateBitrate;
                            break;
                        }
                    }

                    if (softwareAttempted && !softwareCreated && encoder == IntPtr.Zero)
                        failedSoftwareCodecs.Add(softwareCodec);
                    if (encoder == IntPtr.Zero)
                    {
                        OpenUULogger.Shared.Warn(
                            "CAPTURE",
                            $"encoder_create failed win={_targetWindowId} {activeEncW}x{activeEncH}@{preferredEncoderFps} after FPS fallback");
                        Thread.Sleep(100);
                        continue;
                    }

                    softwareChroma444 = SoftwareVideoCodecs.IsSoftware(actualCodec) && softwareChroma444;
                    activeFps = selectedFps;
                    activeCaptureFps = effFps == 0 && selectedFps >= 120 ? 0 : selectedFps;
                    activeBitrate = selectedBitrate;
                    if (selectedFps != preferredEncoderFps)
                    {
                        OpenUULogger.Shared.Warn(
                            "CAPTURE",
                            $"encoder FPS fallback win={_targetWindowId} requested={preferredEncoderFps} actual={selectedFps}");
                    }

                    int neededBgra = activeEncW * activeEncH * 4;
                    if (bgraBuf.Length < neededBgra)
                        bgraBuf = new byte[neededBgra];

                    _forceKeyframe = true;
                    lastHash = 0;
                    sentFramesAfterStart = 0;
                }
                else if (liveBitrate != activeBitrate)
                {
                    int applyRc;
                    if (SoftwareVideoCodecs.IsSoftware(actualCodec))
                    {
                        applyRc = SoftwareVideoEncoderNative.openuu_video_encoder_set_bitrate(
                            encoder, Math.Clamp(liveBitrate / 1000, 1, 120000)) ? 0 : -1;
                    }
                    else
                    {
                        applyRc = OpenUUNativeMethods.openuu_encoder_set_bitrate(encoder, liveBitrate, activeFps);
                    }
                    activeBitrate = liveBitrate;
                    if (applyRc != 0)
                    {
                        RequestReconfigure();
                        OpenUULogger.Shared.Warn(
                            "CAPTURE",
                            $"live bitrate update failed win={_targetWindowId} rc={applyRc}; scheduling encoder reconfigure");
                    }
                }

                bool wantForceIdr = _forceKeyframe;
                if (wantForceIdr)
                    sentFramesAfterStart = 0;
                int capRc;
                ulong curHash = 0;

                fixed (byte* pBgra = bgraBuf)
                {
                    if (_isFullDesktop)
                    {
                        if (gdiCap != null)
                        {
                            capRc = gdiCap.Grab(activeEncW, activeEncH, pBgra, activeEncW * 4, out curHash);
                        }
                        else if (dxgiCap != IntPtr.Zero)
                        {
                            capRc = OpenUUNativeMethods.openuu_dxgi_capturer_grab_bgra_with_options(
                                dxgiCap,
                                activeEncW,
                                activeEncH,
                                pBgra,
                                activeEncW * 4,
                                out curHash,
                                PrivacyCaptureActive ? 0 : 1
                            );
                        }
                        else
                        {
                            capRc = -2;
                        }
                    }
                    else
                    {
                        capRc = OpenUUNativeMethods.openuu_capture_hwnd_bgra(
                            _targetHwnd,
                            activeEncW,
                            activeEncH,
                            pBgra,
                            activeEncW * 4,
                            out curHash
                        );
                    }
                }

                // Handle Secure Desktop (Winlogon / UAC) access denied cleanly when running without SYSTEM service:
                // never encode/transmit an all-black frame, and immediately recover once unlocked.
                if (capRc == -10)
                {
                    wasCaptureBlocked = true;
                    if (frameStartMs - lastSecureDeskWarnMs >= 8000)
                    {
                        lastSecureDeskWarnMs = frameStartMs;
                        OpenUULogger.Shared.Warn("CAPTURE", "Secure desktop (Winlogon/UAC) blocked desktop capture; install OpenUU Windows Service for lock-screen unlock support");
                        OnSecureDesktopBlocked?.Invoke();
                    }
                    ct.WaitHandle.WaitOne(120);
                    continue;
                }
                if (capRc < 0)
                {
                    wasCaptureBlocked = true;
                    ct.WaitHandle.WaitOne(50);
                    continue;
                }
                if (wasCaptureBlocked && capRc == 1)
                {
                    wasCaptureBlocked = false;
                    wantForceIdr = true;
                    lastHash = 0;
                }

                // Always emit an initial burst of 14 frames on stream start / keyframe request so any H.264/HEVC
                // decoder DPB flushes immediately even on static windows, followed by a fast 140ms post-scroll
                // quality refinement P-frame and lightweight 250ms keep-fresh (~30B).
                bool isSameContent = (capRc == 0 || (capRc == 1 && curHash != 0 && curHash == lastHash));
                bool isInitialWarmup = sentFramesAfterStart < 14;
                int idleHoldMs = needsIdleRefine ? 140 : 250;
                bool isUnchanged = !wantForceIdr &&
                                   !isInitialWarmup &&
                                   isSameContent &&
                                   (frameStartMs - lastSentTickMs < idleHoldMs);

                // Note: If DXGI AcquireNextFrame returned 0 (desktop unchanged) during initial warmup or keep-fresh,
                // bgraBuf already holds the latest valid desktop frame from Frame #0, so allow encoding that tiny skip P-frame!
                bool hasValidPixels = capRc == 1 || (capRc == 0 && sentFramesAfterStart > 0);
                if (hasValidPixels && !isUnchanged)
                {
                    if (wantForceIdr)
                    {
                        _forceKeyframe = false;
                        if (!SoftwareVideoCodecs.IsSoftware(actualCodec))
                            OpenUUNativeMethods.openuu_encoder_force_keyframe(encoder);
                    }

                    ulong ptsUs = (ulong)(sw.Elapsed.TotalMicroseconds);
                    int encodedBytes;
                    byte isKey;
                    fixed (byte* pBgra = bgraBuf)
                    fixed (byte* pOut = annexBBuf)
                    {
                        if (SoftwareVideoCodecs.IsSoftware(actualCodec))
                        {
                            bool encoded = OpenUUNativeMethods.openuu_video_encoder_encode_bgra(encoder, pBgra,
                                (nuint)(activeEncW * activeEncH * 4), (long)ptsUs, wantForceIdr,
                                out IntPtr output, out nuint outputLength, out bool keyframe);
                            encodedBytes = 0;
                            isKey = keyframe ? (byte)1 : (byte)0;
                            if (encoded && output != IntPtr.Zero && outputLength > 0 && outputLength <= (nuint)(annexBBuf.Length - 4))
                            {
                                annexBBuf[0] = (byte)(activeEncW >> 8);
                                annexBBuf[1] = (byte)activeEncW;
                                annexBBuf[2] = (byte)(activeEncH >> 8);
                                annexBBuf[3] = (byte)activeEncH;
                                new ReadOnlySpan<byte>((void*)output, (int)outputLength).CopyTo(annexBBuf.AsSpan(4));
                                encodedBytes = (int)outputLength + 4;
                            }
                            else if (!encoded || outputLength > (nuint)(annexBBuf.Length - 4))
                            {
                                failedSoftwareCodecs.Add(actualCodec);
                                RequestReconfigure();
                            }
                        }
                        else
                        {
                            encodedBytes = OpenUUNativeMethods.openuu_encoder_encode_bgra(
                                encoder, pBgra, activeEncW * 4, ptsUs, pOut, annexBBuf.Length, out isKey);
                        }
                    }

                    if (encodedBytes > 0)
                    {
                        if (isSameContent)
                        {
                            needsIdleRefine = false;
                        }
                        else
                        {
                            needsIdleRefine = true;
                            if (capRc == 1)
                                lastHash = curHash;
                        }
                        sentFramesAfterStart++;
                        if (sentFramesAfterStart == 1)
                        {
                            OpenUULogger.Shared.Debug("CAPTURE", $"first_frame win={_targetWindowId} {activeEncW}x{activeEncH} bytes={encodedBytes}");
                        }
                        lastSentTickMs = frameStartMs;
                        byte flags = isKey != 0 ? (byte)0x01 : (byte)0x00;
                        if (SoftwareVideoCodecs.IsSoftware(actualCodec) && softwareChroma444) flags |= 0x04;
                        OnEncodedFrame?.Invoke(
                            actualCodec,
                            flags,
                            _targetWindowId,
                            ptsUs,
                            reportedW,
                            reportedH,
                            annexBBuf.AsSpan(0, encodedBytes)
                        );
                    }
                }

                int intervalMs = activeCaptureFps == 0 ? (isSameContent ? 8 : 0) : 1000 / activeCaptureFps;
                int elapsedMs = (int)(sw.ElapsedMilliseconds - frameStartMs);
                int sleepMs = intervalMs - elapsedMs;
                if (sleepMs > 1)
                {
                    ct.WaitHandle.WaitOne(sleepMs);
                }
            }
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("CAPTURE", $"CaptureLoop exception win={_targetWindowId}: {ex}");
        }
        finally
        {
            if (encoder != IntPtr.Zero)
                DestroyEncoder(encoder, actualCodec);
            gdiCap?.Dispose();
            if (dxgiCap != IntPtr.Zero)
                OpenUUNativeMethods.openuu_dxgi_capturer_destroy(dxgiCap);
        }
    }

    private static void DestroyEncoder(IntPtr encoder, byte codec)
    {
        if (SoftwareVideoCodecs.IsSoftware(codec)) OpenUUNativeMethods.openuu_video_encoder_destroy(encoder);
        else OpenUUNativeMethods.openuu_encoder_destroy(encoder);
    }
}
