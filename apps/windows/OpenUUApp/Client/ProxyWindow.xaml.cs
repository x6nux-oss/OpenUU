using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shell;
using System.Windows.Threading;

namespace OpenUU.Client;

using OpenUU.Host;
using OpenUU.Shared;

/// <summary>
/// Seamless Windows proxy window rendering a single remote application window, a floating popover (<c>kind=2</c>),
/// or a full remote desktop. Provides ungrouped per-app Taskbar icon + unread badge overlay, live resize sync,
/// local Windows Chinese IME composition, cursor shape sync, and bidirectional file drag-and-drop.
/// </summary>
public partial class ProxyWindow : Window
{
    private const int WmSizing = 0x0214;
    private const int WmExitSizeMove = 0x0232;

    public VideoDisplayRenderer Renderer { get; }
    private readonly OpenUUBridge _bridge;
    private readonly string _taskbarAppId;
    private readonly Action<string>? _onDebugLog;

    private IntPtr _hwnd;
    private uint _currentWindowId;
    private bool _hasAutoSized;
    private bool _isClosingProgrammatically;
    private bool _isApplyingProgrammaticSize;
    private System.Windows.Size? _interactiveResizeStart;
    private bool _isDebugHudEnabled;
    private DebugHudPosition _debugHudPlacement = DebugHudPosition.BottomLeft;
    private bool _isAudioMuted;
    private string? _lastBadgeText;
    private long _lastResizeSentMs;
    private (float Width, float Height) _lastResizeSent;
    private long _lastUserResizeMs;
    private long _lastHoverSentMs;
    private CancellationTokenSource? _settleAspectCts;
    private DispatcherTimer? _hudIdleTimer;
    private VideoStreamTelemetry? _lastTelemetry;
    private bool _isFullscreen;
    private bool _fitToWindow;
    private bool _isToolbarPinned;
    private bool _isDisplayMenuOpen;
    private bool _suppressResizeSync;
    private WindowState _preFullscreenState;
    private bool _preFullscreenTopmost;
    private Win32Interop.RECT _preFullscreenRect;

    private bool _isLeftMouseDown;
    private bool _didStartLocalDragOut;
    private readonly HashSet<MouseButton> _forwardedMouseButtons = new();
    private System.Windows.Point _lastMouseLocalPt;
    private readonly List<DragOutItemDescriptor> _pendingDragOutItems = new();
    private System.Windows.Input.Cursor _remoteCursor = System.Windows.Input.Cursors.Arrow;

    private (Rect ParentBounds, double RelX, double RelY, System.Windows.Size FallbackSize)? _popoverPlacement;

    public bool IsFloatingPopover { get; private set; }
    public bool IsOverlayPreview { get; private set; }
    public bool MapCtrlToMacCommand { get; set; } = true;
    private RemotePeerSession? _session;
    public RemotePeerSession? Session
    {
        get => _session;
        set
        {
            _session = value;
            RefreshSessionToolbar();
        }
    }
    public System.Windows.Size RemoteLogicalSize { get; private set; } = new(960, 640);
    internal bool UsesRemoteWindowSize => !IsFloatingPopover && _currentWindowId != 0 &&
                                          _currentWindowId != MultiWindowCaptureManager.FullDesktopWindowId;

    public Action<uint>? OnWindowClosedByUser { get; set; }
    public Action? OnWindowMovedByUser { get; set; }
    public Action? OnBeforePasteShortcut { get; set; }
    public Action? OnToggleAudioMute { get; set; }

    public ProxyWindow(
        OpenUUBridge bridge,
        VideoDisplayRenderer renderer,
        string title,
        string taskbarAppId,
        System.Windows.Point initialOrigin,
        ImageSource? taskbarIcon = null,
        Action<string>? onDebugLog = null
    )
    {
        _bridge = bridge;
        Renderer = renderer;
        _taskbarAppId = taskbarAppId;
        _onDebugLog = onDebugLog;

        InitializeComponent();
        ApplyDebugHudPlacement();
        HoverTitlebarPill.IsVisibleChanged += (_, _) => ApplyDebugHudPlacement();

        Left = initialOrigin.X;
        Top = initialOrigin.Y;
        UpdateWindowTitle(title);

        if (taskbarIcon != null)
            Icon = taskbarIcon;

        if (Renderer.CurrentBitmap != null)
        {
            VideoImage.Source = Renderer.CurrentBitmap;
            ConnectingPlaceholder.Visibility = Visibility.Collapsed;
        }

        Renderer.OnBitmapReplaced = bmp =>
        {
            VideoImage.Source = bmp;
            HevcNoticePanel.Visibility = Visibility.Collapsed;
            ConnectingPlaceholder.Visibility = Visibility.Collapsed;
        };
        Renderer.OnFrameSizePresented = UpdateVideoImageSize;
        Renderer.OnRequestKeyframe = wid => _bridge.RequestKeyframe(wid);
        Renderer.OnTelemetryUpdated = snap =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                _lastTelemetry = snap;
                if (_isDebugHudEnabled && !IsFloatingPopover)
                    UpdateHudDisplay(snap, isIdle: false);
            });
        };

        SourceInitialized += OnSourceInitialized;
        Loaded += (_, _) =>
        {
            UpdateDebugHudBounds();
            RefreshSessionToolbar();
            InteractiveSurface.Focus();
        };
        LocationChanged += (_, _) =>
        {
            if (!IsFloatingPopover)
                OnWindowMovedByUser?.Invoke();
        };
        SizeChanged += OnWindowSizeChanged;
        Closing += (_, _) =>
        {
            _hudIdleTimer?.Stop();
            _settleAspectCts?.Cancel();
            if (!_isClosingProgrammatically && _currentWindowId != 0)
                OnWindowClosedByUser?.Invoke(_currentWindowId);
        };

        InteractiveSurface.MouseMove += OnSurfaceMouseMove;
        InteractiveSurface.MouseLeave += OnSurfaceMouseLeave;
        InteractiveSurface.MouseDown += OnSurfaceMouseDown;
        InteractiveSurface.MouseUp += OnSurfaceMouseUp;
        InteractiveSurface.MouseWheel += OnSurfaceMouseWheel;
        InteractiveSurface.PreviewKeyDown += OnSurfacePreviewKeyDown;
        InteractiveSurface.PreviewKeyUp += OnSurfacePreviewKeyUp;
        TextCompositionManager.AddTextInputHandler(InteractiveSurface, OnSurfaceTextInput);

        DragEnter += OnWindowDragEnter;
        DragOver += OnWindowDragOver;
        DragLeave += OnWindowDragLeave;
        Drop += OnWindowDrop;
    }

    public void ShowHevcUnsupportedNotice()
    {
        if (VideoImage.Source != null && Renderer.TotalDecodedFrames > 0)
            return;
        SyncingText.Visibility = Visibility.Collapsed;
        HevcNoticePanel.Visibility = Visibility.Visible;
        ConnectingPlaceholder.Visibility = Visibility.Visible;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        _hwnd = new WindowInteropHelper(this).Handle;
        if (_hwnd == IntPtr.Zero) return;
        HwndSource.FromHwnd(_hwnd)?.AddHook(OnWindowMessage);

        // Enable Windows 11 hardware rounded corners and dark frame
        int roundPref = Win32Interop.DWMWCP_ROUND;
        Win32Interop.DwmSetWindowAttribute(_hwnd, Win32Interop.DWMWA_WINDOW_CORNER_PREFERENCE, ref roundPref, sizeof(int));
        int darkVal = 1;
        Win32Interop.DwmSetWindowAttribute(_hwnd, Win32Interop.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkVal, sizeof(int));

        // Give each normal remote window its own independent ungrouped Taskbar icon (like macOS DockProxyManager!)
        if (!IsFloatingPopover && !string.IsNullOrWhiteSpace(_taskbarAppId))
        {
            Win32Interop.SetWindowAppUserModelId(_hwnd, _taskbarAppId);
        }

        ApplyExStylesForPopover();
    }

    private IntPtr OnWindowMessage(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == WmSizing && UsesRemoteWindowSize && _hasAutoSized && !_isApplyingProgrammaticSize &&
            !_suppressResizeSync && !_isFullscreen && !_fitToWindow)
        {
            _interactiveResizeStart ??= new System.Windows.Size(ActualWidth, ActualHeight);
        }
        else if (message == WmExitSizeMove && _interactiveResizeStart is { } start)
        {
            _interactiveResizeStart = null;
            UpdateLayout();
            if (UsesRemoteWindowSize && !_suppressResizeSync && !_isFullscreen && !_fitToWindow &&
                (ActualWidth != start.Width || ActualHeight != start.Height || _lastResizeSent != default))
                SendRemoteWindowSize(((float)ActualWidth, (float)ActualHeight));
            _lastResizeSent = default;
        }
        return IntPtr.Zero;
    }

    public void RefreshLocalizedUi()
    {
        bool isDesktop = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId;
        CloseStreamBtn.ToolTip = L10n.T(isDesktop ? "proxy.exit_desktop" : "proxy.close_stream_tip");
        MuteAudioBtn.ToolTip = _isAudioMuted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
        RefreshSessionToolbar();
        if (!IsFloatingPopover)
            WindowTaskbarInfo.Description = string.IsNullOrWhiteSpace(_lastBadgeText) ? Title : L10n.F("proxy.unread_desc", Title, _lastBadgeText);
        if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null)
            UpdateHudDisplay(_lastTelemetry, IsTelemetryIdle(_lastTelemetry));
    }

    public void RefreshSessionToolbar()
    {
        var session = Session;
        DisplayBtn.IsEnabled = session != null;
        DisplayBtn.ToolTip = L10n.T("proxy.toolbar_display");
    }

    private static MenuItem DisplayMenuItem(
        string header, Action action, bool checkable = false, bool isChecked = false, bool enabled = true)
    {
        var item = new MenuItem
        {
            Header = header,
            IsCheckable = checkable,
            IsChecked = isChecked,
            IsEnabled = enabled,
        };
        item.Click += (_, _) => action();
        return item;
    }

    public void UpdateWindowTitle(string title)
    {
        string clean = string.IsNullOrWhiteSpace(title) ? L10n.T("proxy.default_title") : title.Trim();
        Title = clean;
        HoverTitleText.Text = clean;
    }

    public void UpdateTaskbarIcon(ImageSource? icon)
    {
        if (icon != null && !IsFloatingPopover)
            Icon = icon;
    }

    public void UpdateTaskbarBadge(string? badgeText)
    {
        _lastBadgeText = badgeText;
        if (IsFloatingPopover) return;
        WindowTaskbarInfo.Overlay = IconCompositor.CreateTaskbarBadgeOverlay(badgeText);
        WindowTaskbarInfo.Description = string.IsNullOrWhiteSpace(badgeText) ? Title : L10n.F("proxy.unread_desc", Title, badgeText);
    }

    public void CloseProgrammatically()
    {
        _isClosingProgrammatically = true;
        try { Close(); } catch { }
    }

    public void ConfigureFloatingPopover(bool isFloating, bool isOverlayPreview)
    {
        IsFloatingPopover = isFloating;
        IsOverlayPreview = isOverlayPreview;

        if (isFloating)
        {
            ShowInTaskbar = false;
            ShowActivated = false;
            Topmost = true;
            ResizeMode = ResizeMode.NoResize;
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
            DebugHudBox.Visibility = Visibility.Collapsed;
            WindowChrome.SetWindowChrome(this, new WindowChrome
            {
                CaptionHeight = 0,
                ResizeBorderThickness = new Thickness(0),
                GlassFrameThickness = new Thickness(1),
                CornerRadius = new CornerRadius(8)
            });
        }
        else
        {
            ShowInTaskbar = true;
            Topmost = false;
            ResizeMode = ResizeMode.CanResize;
            DebugHudBox.Visibility = _isDebugHudEnabled ? Visibility.Visible : Visibility.Collapsed;
        }

        ApplyExStylesForPopover();
        UpdateVideoImageSize();
    }

    private void ApplyExStylesForPopover()
    {
        if (_hwnd == IntPtr.Zero) return;
        uint ex = Win32Interop.GetWindowLong(_hwnd, Win32Interop.GWL_EXSTYLE);
        if (IsFloatingPopover)
        {
            ex |= Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE;
            if (IsOverlayPreview)
                ex |= Win32Interop.WS_EX_TRANSPARENT | Win32Interop.WS_EX_LAYERED;
            else
                ex &= ~Win32Interop.WS_EX_TRANSPARENT;
        }
        else
        {
            ex &= ~(Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE | Win32Interop.WS_EX_TRANSPARENT);
        }
        Win32Interop.SetWindowLong(_hwnd, Win32Interop.GWL_EXSTYLE, ex);
    }

    public void UpdatePopoverPlacement(Rect parentBounds, double relX, double relY, System.Windows.Size fallbackSize)
    {
        _popoverPlacement = (parentBounds, relX, relY, fallbackSize);
        if (!IsFloatingPopover) return;

        double targetW = _hasAutoSized ? RemoteLogicalSize.Width : Math.Max(50, fallbackSize.Width);
        double targetH = _hasAutoSized ? RemoteLogicalSize.Height : Math.Max(36, fallbackSize.Height);
        double newX = parentBounds.Left + relX;
        double newY = parentBounds.Top + relY;

        _isApplyingProgrammaticSize = true;
        Left = newX;
        Top = newY;
        Width = targetW;
        Height = targetH;
        _isApplyingProgrammaticSize = false;
    }

    public void SyncRemoteFrameSize(uint windowId, ushort reportedWidth, ushort reportedHeight)
    {
        _currentWindowId = windowId;
        bool isDesktop = windowId == MultiWindowCaptureManager.FullDesktopWindowId;
        CloseRemoteBtn.Visibility = isDesktop ? Visibility.Collapsed : Visibility.Visible;
        CloseStreamBtn.ToolTip = L10n.T(isDesktop ? "proxy.exit_desktop" : "proxy.close_stream_tip");

        double logW = Math.Max(50.0, reportedWidth / 2.0);
        double logH = Math.Max(36.0, reportedHeight / 2.0);
        bool sizeChanged = Math.Abs(RemoteLogicalSize.Width - logW) > 2.0 ||
                           Math.Abs(RemoteLogicalSize.Height - logH) > 2.0;
        RemoteLogicalSize = new System.Windows.Size(logW, logH);
        UpdateVideoImageSize();

        bool recentlyResizedByUser = (Environment.TickCount64 - _lastUserResizeMs) < 750;
        if (!_hasAutoSized || (!_isFullscreen && !_fitToWindow && !UsesRemoteWindowSize &&
                               sizeChanged && !recentlyResizedByUser))
        {
            _hasAutoSized = true;
            _isApplyingProgrammaticSize = true;
            try
            {
                if (IsFloatingPopover && _popoverPlacement is { } pl)
                {
                    Left = pl.ParentBounds.Left + pl.RelX;
                    Top = pl.ParentBounds.Top + pl.RelY;
                    Width = logW;
                    Height = logH;
                }
                else
                {
                    var work = SystemParameters.WorkArea;
                    double maxW = Math.Max(MinWidth, work.Width - 40);
                    double maxH = Math.Max(MinHeight, work.Height - 40);
                    double targetW = logW;
                    double targetH = logH;
                    if (UsesRemoteWindowSize)
                    {
                        targetW = Math.Clamp(targetW, MinWidth, maxW);
                        targetH = Math.Clamp(targetH, MinHeight, maxH);
                    }
                    else if (targetW > maxW || targetH > maxH)
                    {
                        double scale = Math.Min(maxW / targetW, maxH / targetH);
                        targetW = Math.Floor(targetW * scale);
                        targetH = Math.Floor(targetH * scale);
                    }
                    Left = Math.Clamp(Left, work.Left + 12, Math.Max(work.Left + 12, work.Right - targetW - 12));
                    Top = Math.Clamp(Top, work.Top + 12, Math.Max(work.Top + 12, work.Bottom - targetH - 12));
                    Width = targetW;
                    Height = targetH;
                }

                if (!IsVisible)
                {
                    Show();
                    if (!IsFloatingPopover)
                        Activate();
                }
                if (UsesRemoteWindowSize)
                    UpdateLayout();
            }
            finally
            {
                _isApplyingProgrammaticSize = false;
            }
        }
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateDebugHudBounds();
        if (IsFloatingPopover || _isApplyingProgrammaticSize || _suppressResizeSync ||
            _isFullscreen || _fitToWindow || !_hasAutoSized || _currentWindowId == 0)
            return;

        long now = Environment.TickCount64;

        if (UsesRemoteWindowSize)
        {
            if (_interactiveResizeStart != null && now - _lastResizeSentMs >= 75)
                SendRemoteWindowSize(((float)e.NewSize.Width, (float)e.NewSize.Height));
            return;
        }

        _lastUserResizeMs = now;
        // Aspect-ratio settle fallback if Host window hit max/min size or is non-resizable
        _settleAspectCts?.Cancel();
        var cts = new CancellationTokenSource();
        _settleAspectCts = cts;
        var ct = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(320, ct);
                Dispatcher.Invoke(() =>
                {
                    if (ct.IsCancellationRequested || _isFullscreen || _fitToWindow ||
                        RemoteLogicalSize.Width <= 10 || RemoteLogicalSize.Height <= 10)
                        return;
                    if (Math.Abs(ActualWidth - RemoteLogicalSize.Width) <= 8 &&
                        Math.Abs(ActualHeight - RemoteLogicalSize.Height) <= 8)
                    {
                        return;
                    }
                    double remoteAspect = RemoteLogicalSize.Width / RemoteLogicalSize.Height;
                    double localAspect = ActualWidth / Math.Max(1.0, ActualHeight);
                    if (Math.Abs(localAspect - remoteAspect) <= 0.02)
                        return;

                    var work = SystemParameters.WorkArea;
                    double fittedW = ActualWidth;
                    double fittedH = Math.Round(fittedW / remoteAspect);
                    if (fittedH > work.Height - 24)
                    {
                        fittedH = work.Height - 24;
                        fittedW = Math.Round(fittedH * remoteAspect);
                    }
                    _isApplyingProgrammaticSize = true;
                    Width = fittedW;
                    Height = fittedH;
                    _isApplyingProgrammaticSize = false;
                });
            }
            catch
            {
            }
        }, ct);
    }

    private void SendRemoteWindowSize((float Width, float Height) requestedSize)
    {
        if (requestedSize == _lastResizeSent)
            return;
        _lastResizeSent = requestedSize;
        _lastResizeSentMs = Environment.TickCount64;
        _bridge.SendResizeWindow(_currentWindowId, requestedSize.Width, requestedSize.Height);
    }

    private void UpdateVideoImageSize()
    {
        if (_isFullscreen || _fitToWindow)
        {
            VideoImage.Stretch = Stretch.Uniform;
            VideoImage.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
            VideoImage.VerticalAlignment = VerticalAlignment.Center;
            VideoImage.Width = double.NaN;
            VideoImage.Height = double.NaN;
            return;
        }
        VideoImage.Stretch = Stretch.Fill;
        var frame = Renderer.PresentedFrameSize;
        bool showAtRemoteSize = UsesRemoteWindowSize && frame.Width > 0 && frame.Height > 0;
        VideoImage.HorizontalAlignment = showAtRemoteSize ? System.Windows.HorizontalAlignment.Left : System.Windows.HorizontalAlignment.Stretch;
        VideoImage.VerticalAlignment = showAtRemoteSize ? VerticalAlignment.Top : VerticalAlignment.Stretch;
        VideoImage.Width = showAtRemoteSize ? Math.Max(50, frame.Width / 2.0) : double.NaN;
        VideoImage.Height = showAtRemoteSize ? Math.Max(36, frame.Height / 2.0) : double.NaN;
    }

    public void ApplyRemoteCursor(string kind)
    {
        _remoteCursor = kind switch
        {
            "ibeam" => System.Windows.Input.Cursors.IBeam,
            "pointing_hand" => System.Windows.Input.Cursors.Hand,
            "resize_lr" or "resize_left" or "resize_right" => System.Windows.Input.Cursors.SizeWE,
            "resize_ud" or "resize_up" or "resize_down" => System.Windows.Input.Cursors.SizeNS,
            "open_hand" or "closed_hand" => System.Windows.Input.Cursors.SizeAll,
            "crosshair" => System.Windows.Input.Cursors.Cross,
            _ => System.Windows.Input.Cursors.Arrow
        };
        InteractiveSurface.Cursor = _remoteCursor;
    }

    public void SetDebugHudVisible(bool visible)
    {
        _isDebugHudEnabled = visible;
        bool shouldShow = visible && !IsFloatingPopover;
        DebugHudBox.Visibility = shouldShow ? Visibility.Visible : Visibility.Collapsed;
        _hudIdleTimer?.Stop();
        _hudIdleTimer = null;

        if (shouldShow)
        {
            if (_lastTelemetry != null)
                UpdateHudDisplay(_lastTelemetry, IsTelemetryIdle(_lastTelemetry));

            _hudIdleTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
            _hudIdleTimer.Tick += (_, _) =>
            {
                if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null && IsTelemetryIdle(_lastTelemetry))
                    UpdateHudDisplay(_lastTelemetry, isIdle: true);
            };
            _hudIdleTimer.Start();
        }
    }

    public void SetDebugHudPlacement(DebugHudPosition position)
    {
        _debugHudPlacement = position;
        ApplyDebugHudPlacement();
    }

    private void ApplyDebugHudPlacement()
    {
        double topInset = HoverTitlebarPill.IsVisible ? HoverTitlebarPill.Height + 10 : 10;
        var (horizontal, vertical, margin) = _debugHudPlacement switch
        {
            DebugHudPosition.TopLeft => (System.Windows.HorizontalAlignment.Left, VerticalAlignment.Top, new Thickness(10, topInset, 0, 0)),
            DebugHudPosition.TopCenter => (System.Windows.HorizontalAlignment.Center, VerticalAlignment.Top, new Thickness(0, topInset, 0, 0)),
            DebugHudPosition.TopRight => (System.Windows.HorizontalAlignment.Right, VerticalAlignment.Top, new Thickness(0, topInset, 10, 0)),
            DebugHudPosition.BottomCenter => (System.Windows.HorizontalAlignment.Center, VerticalAlignment.Bottom, new Thickness(0, 0, 0, 10)),
            DebugHudPosition.BottomRight => (System.Windows.HorizontalAlignment.Right, VerticalAlignment.Bottom, new Thickness(0, 0, 10, 10)),
            _ => (System.Windows.HorizontalAlignment.Left, VerticalAlignment.Bottom, new Thickness(10, 0, 0, 10)),
        };
        DebugHudBox.HorizontalAlignment = horizontal;
        DebugHudBox.VerticalAlignment = vertical;
        DebugHudBox.Margin = margin;
    }

    private void UpdateDebugHudBounds()
    {
        double available = Math.Max(40, ActualWidth - 24);
        DebugHudBox.MaxWidth = available;
        DebugHudText.MaxWidth = Math.Max(20, available - 20);
    }

    private static bool IsTelemetryIdle(VideoStreamTelemetry s)
        => Stopwatch.GetElapsedTime(s.UpdatedAtTicks).TotalSeconds >= 0.65;

    private void UpdateHudDisplay(VideoStreamTelemetry s, bool isIdle)
    {
        string fpsText = isIdle ? L10n.T("proxy.hud_idle_fps") : $"{s.Fps}/{s.HostFps} FPS";
        string brText = isIdle ? "0.00 Mbps" : $"{s.BitrateMbps:F2} Mbps";
        string gapText = isIdle ? "-" : $"{s.MaxGapMs} ms";
        string stats = L10n.F("proxy.hud_single_line", fpsText, brText, gapText,
            s.CodecName, s.EncodedWidth, s.EncodedHeight, s.ScaleRatio, s.AvgDecodeMs);
        int frameKB = Math.Max(1, s.LastFrameBytes / 1024);
        string frameKind = s.IsLastKeyframe ? "I" : "P";
        DebugHudText.Text = $"{stats} · {s.LogicalWidth}×{s.LogicalHeight} pt · {frameKB} KB {frameKind}";
    }

    // ========================================================================
    // Mouse, Wheel, Keyboard & Local Windows Chinese IME Forwarding
    // ========================================================================

    private (float X, float Y) MapRemotePoint(System.Windows.Point localPt)
    {
        if (UsesRemoteWindowSize && !double.IsNaN(VideoImage.Width))
            return ((float)Math.Clamp(localPt.X, 0, VideoImage.Width), (float)Math.Clamp(localPt.Y, 0, VideoImage.Height));

        Rect content = RemoteVideoRect();
        double normX = Math.Clamp((localPt.X - content.Left) / Math.Max(1.0, content.Width), 0.0, 1.0);
        double normY = Math.Clamp((localPt.Y - content.Top) / Math.Max(1.0, content.Height), 0.0, 1.0);
        return ((float)(normX * RemoteLogicalSize.Width), (float)(normY * RemoteLogicalSize.Height));
    }

    private bool IsOverRemoteContent(System.Windows.Point point) =>
        _isFullscreen || _fitToWindow
            ? RemoteVideoRect().Contains(point)
            : !UsesRemoteWindowSize || (!double.IsNaN(VideoImage.Width) &&
                point.X >= 0 && point.X < VideoImage.Width && point.Y >= 0 && point.Y < VideoImage.Height);

    private Rect RemoteVideoRect()
    {
        double w = Math.Max(1.0, InteractiveSurface.ActualWidth);
        double h = Math.Max(1.0, InteractiveSurface.ActualHeight);
        if ((!_isFullscreen && !_fitToWindow) || VideoImage.ActualWidth <= 0 || VideoImage.ActualHeight <= 0)
            return new Rect(0, 0, w, h);
        var origin = VideoImage.TranslatePoint(new System.Windows.Point(0, 0), InteractiveSurface);
        return new Rect(origin.X, origin.Y, VideoImage.ActualWidth, VideoImage.ActualHeight);
    }

    private void UpdateImeCandidatePosition(System.Windows.Point localPt)
    {
        if (_hwnd == IntPtr.Zero) return;
        IntPtr hImc = Win32Interop.ImmGetContext(_hwnd);
        if (hImc == IntPtr.Zero) return;
        try
        {
            double dpi = Win32Interop.GetDpiScale(_hwnd);
            var cf = new Win32Interop.COMPOSITIONFORM
            {
                dwStyle = Win32Interop.CFS_POINT,
                ptCurrentPos = new Win32Interop.POINT
                {
                    X = (int)Math.Round(localPt.X * dpi),
                    Y = (int)Math.Round((localPt.Y + 16) * dpi)
                }
            };
            Win32Interop.ImmSetCompositionWindow(hImc, ref cf);
        }
        finally
        {
            Win32Interop.ImmReleaseContext(_hwnd, hImc);
        }
    }

    private void OnSurfaceMouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;

        if (!IsFloatingPopover)
        {
            bool nearTop = local.Y <= 44.0 && !_isLeftMouseDown;
            HoverTitlebarPill.Visibility = (_isToolbarPinned || _isDisplayMenuOpen || nearTop) ? Visibility.Visible : Visibility.Collapsed;
        }

        if (_currentWindowId == 0) return;

        if (e.LeftButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Left, local, 1);
        if (e.RightButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Right, local, 1);
        if (e.MiddleButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Middle, local, 1);

        bool rightDrag = _forwardedMouseButtons.Contains(MouseButton.Right) && e.RightButton == MouseButtonState.Pressed;
        bool middleDrag = _forwardedMouseButtons.Contains(MouseButton.Middle) && e.MiddleButton == MouseButtonState.Pressed;
        if ((_isLeftMouseDown && e.LeftButton == MouseButtonState.Pressed) || rightDrag || middleDrag)
        {
            if (_didStartLocalDragOut) return;

            // Hand off to local Windows Explorer Drag-Out as soon as Host notifies drag-out metadata and cursor nears border
            if (_pendingDragOutItems.Count > 0 && IsNearEdge(local))
            {
                BeginNativeWindowsDragOut();
                return;
            }

            uint btn = rightDrag ? 1u : (middleDrag ? 2u : 0u);
            var (rx, ry) = MapRemotePoint(local);
            uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
            _bridge.SendMouse(_currentWindowId, rx, ry, type: 3, button: btn, clickCount: 1, modifiers: mods);
            return;
        }

        long now = Environment.TickCount64;
        if (!IsOverRemoteContent(local)) return;
        if (now - _lastHoverSentMs < 32) return;
        _lastHoverSentMs = now;

        var (hx, hy) = MapRemotePoint(local);
        uint hMods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _bridge.SendMouse(_currentWindowId, hx, hy, type: 0, button: 0, clickCount: 0, modifiers: hMods);
    }

    private void OnSurfaceMouseLeave(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isToolbarPinned && !_isDisplayMenuOpen)
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
        if (_currentWindowId != 0 && !_isLeftMouseDown)
        {
            _bridge.SendMouse(_currentWindowId, 0, 0, type: 4, modifiers: 0);
        }
    }

    private void OnSurfaceMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (HoverTitlebarPill.IsMouseOver) return;

        InteractiveSurface.Focus();
        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;
        UpdateImeCandidatePosition(local);

        if (_currentWindowId == 0 || !IsOverRemoteContent(local)) return;
        _forwardedMouseButtons.Add(e.ChangedButton);

        uint btn = e.ChangedButton switch
        {
            MouseButton.Right => 1u,
            MouseButton.Middle => 2u,
            _ => 0u
        };

        if (btn == 0)
        {
            _isLeftMouseDown = true;
            _didStartLocalDragOut = false;
            _pendingDragOutItems.Clear();
            InteractiveSurface.CaptureMouse();
        }

        var (rx, ry) = MapRemotePoint(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _onDebugLog?.Invoke(L10n.F("proxy.log_click", rx, ry, _currentWindowId));
        _bridge.SendMouse(_currentWindowId, rx, ry, type: 1, button: btn, clickCount: (uint)Math.Max(1, e.ClickCount), modifiers: mods);
        e.Handled = true;
    }

    private void OnSurfaceMouseUp(object sender, MouseButtonEventArgs e)
    {
        if (ReleaseForwardedMouseButton(e.ChangedButton, e.GetPosition(InteractiveSurface), e.ClickCount))
            e.Handled = true;
    }

    private bool ReleaseForwardedMouseButton(MouseButton button, System.Windows.Point local, int clickCount)
    {
        if (!_forwardedMouseButtons.Remove(button)) return false;
        uint btn = button switch
        {
            MouseButton.Right => 1u,
            MouseButton.Middle => 2u,
            _ => 0u
        };

        if (btn == 0)
        {
            _isLeftMouseDown = false;
            if (InteractiveSurface.IsMouseCaptured)
                InteractiveSurface.ReleaseMouseCapture();

            if (_didStartLocalDragOut)
            {
                _didStartLocalDragOut = false;
                _pendingDragOutItems.Clear();
                return true;
            }

            if (_pendingDragOutItems.Count > 0)
            {
                var unclaimed = _pendingDragOutItems.ToArray();
                _pendingDragOutItems.Clear();
                foreach (var item in unclaimed)
                    DragOutTransferCoordinator.Shared.AbandonUnclaimedDragOut(item.BlobId);
            }
        }

        if (_currentWindowId != 0)
        {
            var (rx, ry) = MapRemotePoint(local);
            uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
            _bridge.SendMouse(_currentWindowId, rx, ry, type: 2, button: btn, clickCount: (uint)Math.Max(1, clickCount), modifiers: mods);
        }
        return true;
    }

    private void OnSurfaceMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (_currentWindowId == 0) return;
        var local = e.GetPosition(InteractiveSurface);
        if (!IsOverRemoteContent(local)) return;
        var (rx, ry) = MapRemotePoint(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        float dy = e.Delta / 120.0f * 3.0f;
        _bridge.SendScroll(_currentWindowId, rx, ry, deltaX: 0f, deltaY: dy, isContinuous: false, modifiers: mods);
        e.Handled = true;
    }

    private void OnSurfacePreviewKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        Key actualKey = e.Key == Key.System ? e.SystemKey : e.Key;
        if (actualKey == Key.F11)
        {
            ToggleFullscreen();
            e.Handled = true;
            return;
        }
        if (_currentWindowId == 0) return;

        // Let Windows Chinese/Japanese/Korean IME process composition keys unimpeded!
        if (actualKey == Key.ImeProcessed)
            return;

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out int vk))
            return;

        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        bool hasShortcutMod = (mods & (KeyCodeMapper.ModCmd | KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt)) != 0;
        bool isControlKey = KeyCodeMapper.IsNonTextControlVk(vk);

        if (hasShortcutMod || isControlKey)
        {
            if (KeyCodeMapper.IsPasteShortcut(vk, mods))
                OnBeforePasteShortcut?.Invoke();

            _bridge.SendKey(_currentWindowId, cgKey, isDown: true, isRepeat: e.IsRepeat, modifiers: mods);
            e.Handled = true;
        }
    }

    private void OnSurfacePreviewKeyUp(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (_currentWindowId == 0) return;
        Key actualKey = e.Key == Key.System ? e.SystemKey : e.Key;
        if (actualKey == Key.ImeProcessed) return;

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out int vk))
            return;

        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        bool hasShortcutMod = (mods & (KeyCodeMapper.ModCmd | KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt)) != 0;
        if (hasShortcutMod || KeyCodeMapper.IsNonTextControlVk(vk))
        {
            _bridge.SendKey(_currentWindowId, cgKey, isDown: false, isRepeat: false, modifiers: mods);
            e.Handled = true;
        }
    }

    private void OnSurfaceTextInput(object sender, TextCompositionEventArgs e)
    {
        if (_currentWindowId == 0 || string.IsNullOrEmpty(e.Text))
            return;

        // Filter raw control characters (< 0x20) already sent via PreviewKeyDown (Enter, Backspace, Tab, Esc)
        string printable = new string(e.Text.Where(ch => ch >= ' ').ToArray());
        if (!string.IsNullOrEmpty(printable))
        {
            _bridge.SendTextCommit(_currentWindowId, printable);
            e.Handled = true;
        }
    }

    // ========================================================================
    // Drag-In (Explorer -> Remote Window) & Drag-Out (Remote Window -> Explorer)
    // ========================================================================

    private void OnWindowDragEnter(object sender, System.Windows.DragEventArgs e)
    {
        // Never allow a drag-out initiated from this same proxy window to loop back into itself!
        if (_didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0 || !e.Data.GetDataPresent(System.Windows.DataFormats.FileDrop))
        {
            e.Effects = System.Windows.DragDropEffects.None;
            return;
        }
        var files = ExtractDroppedRegularFiles(e.Data);
        if (files.Count == 0)
        {
            e.Effects = System.Windows.DragDropEffects.None;
            return;
        }
        string trimmedTitle = (Title ?? "").Trim();
        string targetDesc = string.IsNullOrEmpty(trimmedTitle) ? L10n.T("proxy.drop_target_fallback") : $"「{trimmedTitle}」";
        FileDropLabel.Text = files.Count > 1 ? L10n.F("proxy.drop_multi", files.Count, targetDesc) : L10n.F("proxy.drop_single", targetDesc);
        FileDropOverlay.Visibility = Visibility.Visible;
        e.Effects = System.Windows.DragDropEffects.Copy;
        e.Handled = true;
    }

    private void OnWindowDragOver(object sender, System.Windows.DragEventArgs e)
    {
        if (_didStartLocalDragOut)
        {
            e.Effects = System.Windows.DragDropEffects.None;
            e.Handled = true;
            return;
        }
        if (FileDropOverlay.Visibility == Visibility.Visible)
        {
            e.Effects = System.Windows.DragDropEffects.Copy;
            e.Handled = true;
        }
    }

    private void OnWindowDragLeave(object sender, System.Windows.DragEventArgs e)
    {
        FileDropOverlay.Visibility = Visibility.Collapsed;
    }

    private void OnWindowDrop(object sender, System.Windows.DragEventArgs e)
    {
        FileDropOverlay.Visibility = Visibility.Collapsed;
        if (_didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0) return;

        var files = ExtractDroppedRegularFiles(e.Data);
        if (files.Count == 0) return;

        var local = e.GetPosition(InteractiveSurface);
        if (!IsOverRemoteContent(local)) return;
        var (rx, ry) = MapRemotePoint(local);

        const long maxBytes = 512L * 1024 * 1024;
        int sent = 0;
        foreach (var path in files)
        {
            var fi = new FileInfo(path);
            if (!fi.Exists || fi.Length <= 0 || fi.Length > maxBytes)
            {
                _onDebugLog?.Invoke(L10n.F("proxy.log_skip_file", fi.Name));
                continue;
            }
            _bridge.SendFileBlob(_currentWindowId, rx, ry, fi.FullName);
            sent++;
        }
        if (sent > 0)
            _onDebugLog?.Invoke(L10n.F("proxy.log_sending_files", sent));
    }

    private static List<string> ExtractDroppedRegularFiles(System.Windows.IDataObject data)
    {
        if (data.GetData(System.Windows.DataFormats.FileDrop) is not string[] raw)
            return new();
        return raw.Where(p => File.Exists(p) && !p.EndsWith(".downloading", StringComparison.OrdinalIgnoreCase)).ToList();
    }

    private bool IsNearEdge(System.Windows.Point pt)
    {
        double w = InteractiveSurface.ActualWidth;
        double h = InteractiveSurface.ActualHeight;
        return pt.X <= 6 || pt.Y <= 6 || pt.X >= w - 6 || pt.Y >= h - 6;
    }

    public bool DeliverDragOutItems(IReadOnlyList<DragOutItemDescriptor> items)
    {
        if (items.Count == 0 || !_isLeftMouseDown || _didStartLocalDragOut)
            return false;

        foreach (var item in items)
        {
            if (_pendingDragOutItems.All(x => x.BlobId != item.BlobId))
                _pendingDragOutItems.Add(item);
        }
        if (_pendingDragOutItems.Count > 0 && IsNearEdge(_lastMouseLocalPt))
        {
            BeginNativeWindowsDragOut();
        }
        return _pendingDragOutItems.Count > 0;
    }

    private void BeginNativeWindowsDragOut()
    {
        if (_didStartLocalDragOut || _pendingDragOutItems.Count == 0) return;

        var descriptors = _pendingDragOutItems.ToArray();
        var (dropPaths, allowedEffects, preparedItems) = DragOutTransferCoordinator.Shared.PrepareDragSession(descriptors);
        if (dropPaths.Length == 0) return;

        _didStartLocalDragOut = true;
        _forwardedMouseButtons.Remove(MouseButton.Left);
        _pendingDragOutItems.Clear();

        if (InteractiveSurface.IsMouseCaptured)
            InteractiveSurface.ReleaseMouseCapture();

        // Cancel remote Host-side drag safely: move remote drag cursor to the non-drop-target top-left corner (12, 12)
        // and send Esc BEFORE releasing leftMouseUp 45ms later so WeChat never drops the file back into the chat or opens a preview!
        if (_currentWindowId != 0)
        {
            uint winId = _currentWindowId;
            var b = _bridge;
            b.SendMouse(winId, 12f, 12f, type: 3, button: 0, clickCount: 0, modifiers: 0);
            b.SendKey(winId, 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0);
            b.SendKey(winId, 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0);
            _ = Task.Run(async () =>
            {
                await Task.Delay(45);
                b.SendKey(winId, 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0);
                b.SendKey(winId, 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0);
                b.SendMouse(winId, 12f, 12f, type: 2, button: 0, clickCount: 0, modifiers: 0);
            });
        }

        _onDebugLog?.Invoke(L10n.F("proxy.log_dragout", dropPaths.Length));
        var dataObj = new System.Windows.DataObject(System.Windows.DataFormats.FileDrop, dropPaths);
        System.Windows.DragDropEffects finalEffect = System.Windows.DragDropEffects.None;
        try
        {
            finalEffect = DragDrop.DoDragDrop(InteractiveSurface, dataObj, allowedEffects);
        }
        finally
        {
            _isLeftMouseDown = false;
            _didStartLocalDragOut = false;
            DragOutTransferCoordinator.Shared.CompleteDragSession(preparedItems, finalEffect);
        }
    }

    // ========================================================================
    // Hover Titlebar Capsule Actions
    // ========================================================================

    private void DisplayBtn_Click(object sender, RoutedEventArgs e)
    {
        if (Session is not { } session) return;
        var menu = new ContextMenu { PlacementTarget = DisplayBtn, Placement = PlacementMode.Bottom };

        menu.Items.Add(DisplayMenuItem(
            L10n.T(_isFullscreen ? "proxy.restore" : "proxy.fullscreen"),
            ToggleFullscreen));
        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.fit"),
            ToggleFitToWindow,
            checkable: true,
            isChecked: _fitToWindow || _isFullscreen,
            enabled: !IsFloatingPopover && !_isFullscreen));
        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.toolbar_pin"),
            () => SetToolbarPinned(!_isToolbarPinned),
            checkable: true,
            isChecked: _isToolbarPinned));
        menu.Items.Add(new Separator());

        var qualityMenu = new MenuItem { Header = L10n.T("session.video_quality") };
        foreach (var quality in (ClientStreamQualityMode[])
                 [
                     ClientStreamQualityMode.Auto,
                     ClientStreamQualityMode.Standard,
                     ClientStreamQualityMode.Hd,
                     ClientStreamQualityMode.SuperHd,
                     ClientStreamQualityMode.BluRay,
                     ClientStreamQualityMode.Original,
                 ])
        {
            qualityMenu.Items.Add(DisplayMenuItem(
                quality.GetLabel(),
                () => session.StreamQuality = quality,
                checkable: true,
                isChecked: session.StreamQuality == quality,
                enabled: session.IsConnected));
        }
        menu.Items.Add(qualityMenu);

        if (session.SupportsVp9)
        {
            menu.Items.Add(DisplayMenuItem(
                "VP9 4:4:4",
                () => session.SetPrefersChroma444(!session.PrefersChroma444),
                checkable: true,
                isChecked: session.PrefersChroma444,
                enabled: session.IsConnected));
        }

        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.toolbar_refresh"),
            RequestDisplayKeyframe,
            enabled: session.IsConnected && _currentWindowId != 0));
        menu.Items.Add(new Separator());

        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.toolbar_hud"),
            () => session.ShowDebugHud = !session.ShowDebugHud,
            checkable: true,
            isChecked: session.ShowDebugHud));

        var positionMenu = new MenuItem { Header = L10n.T("sec.hud_position") };
        foreach (var position in Enum.GetValues<DebugHudPosition>())
        {
            positionMenu.Items.Add(DisplayMenuItem(
                L10n.T($"hud.pos.{position.ToCode()}"),
                () =>
                {
                    session.DebugHudPlacement = position;
                    session.ShowDebugHud = true;
                },
                checkable: true,
                isChecked: session.DebugHudPlacement == position));
        }
        menu.Items.Add(positionMenu);
        menu.Closed += (_, _) =>
        {
            _isDisplayMenuOpen = false;
            bool nearTop = InteractiveSurface.IsMouseOver && Mouse.GetPosition(InteractiveSurface).Y <= 44.0;
            HoverTitlebarPill.Visibility = !IsFloatingPopover && (_isToolbarPinned || nearTop)
                ? Visibility.Visible : Visibility.Collapsed;
        };
        _isDisplayMenuOpen = true;
        menu.IsOpen = true;
    }

    private void RequestDisplayKeyframe()
    {
        if (_currentWindowId != 0)
            _bridge.RequestKeyframe(_currentWindowId);
    }

    private void ToggleFitToWindow()
    {
        if (IsFloatingPopover || _isFullscreen) return;
        _fitToWindow = !_fitToWindow;
        UpdateVideoImageSize();
    }

    private void SetToolbarPinned(bool pinned)
    {
        _isToolbarPinned = pinned;
        if (IsFloatingPopover) return;
        if (pinned)
            HoverTitlebarPill.Visibility = Visibility.Visible;
        else if (!_isDisplayMenuOpen && _lastMouseLocalPt.Y > 44.0)
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
    }

    private void ToggleFullscreen()
    {
        if (IsFloatingPopover) return;
        if (_isFullscreen)
        {
            ExitFullscreen();
            return;
        }
        _preFullscreenState = WindowState;
        _preFullscreenTopmost = Topmost;
        if (_hwnd != IntPtr.Zero)
            Win32Interop.GetWindowRect(_hwnd, out _preFullscreenRect);
        _isFullscreen = true;
        _suppressResizeSync = true;
        if (WindowState != WindowState.Normal)
            WindowState = WindowState.Normal;
        if (_hwnd != IntPtr.Zero)
        {
            var bounds = System.Windows.Forms.Screen.FromHandle(_hwnd).Bounds;
            Win32Interop.SetWindowPos(_hwnd, Win32Interop.HWND_TOPMOST,
                bounds.Left, bounds.Top, bounds.Width, bounds.Height, 0);
        }
        else
        {
            WindowState = WindowState.Maximized;
        }
        Topmost = true;
        UpdateVideoImageSize();
        RefreshSessionToolbar();
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            _suppressResizeSync = false;
            UpdateVideoImageSize();
        });
    }

    private void ExitFullscreen()
    {
        if (!_isFullscreen) return;
        _isFullscreen = false;
        _suppressResizeSync = true;
        WindowState = WindowState.Normal;
        if (_preFullscreenState == WindowState.Maximized)
        {
            WindowState = WindowState.Maximized;
        }
        else if (_hwnd != IntPtr.Zero && _preFullscreenRect.Width > 0)
        {
            Win32Interop.SetWindowPos(_hwnd,
                _preFullscreenTopmost ? Win32Interop.HWND_TOPMOST : Win32Interop.HWND_NOTOPMOST,
                _preFullscreenRect.Left, _preFullscreenRect.Top,
                _preFullscreenRect.Width, _preFullscreenRect.Height, 0);
        }
        Topmost = _preFullscreenTopmost;
        UpdateVideoImageSize();
        RefreshSessionToolbar();
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            _suppressResizeSync = false;
            UpdateVideoImageSize();
        });
    }

    private void HoverTitlebarPill_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton == MouseButton.Left && !_isFullscreen)
        {
            try { DragMove(); } catch { }
        }
    }

    private void CloseRemoteBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentWindowId == 0 || _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId)
            return;
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: true, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: false, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
    }

    public void SetAudioMuted(bool muted)
    {
        _isAudioMuted = muted;
        MuteAudioBtn.Content = muted ? "\uE74F" : "\uE767";
        MuteAudioBtn.Foreground = muted
            ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184))
            : new SolidColorBrush(System.Windows.Media.Color.FromRgb(74, 222, 128));
        MuteAudioBtn.ToolTip = muted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
    }

    private void MuteAudioBtn_Click(object sender, RoutedEventArgs e)
    {
        OnToggleAudioMute?.Invoke();
    }

    private void CloseStreamBtn_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }
}
