using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shell;
using System.Windows.Threading;
using Button = System.Windows.Controls.Button;
using Image = System.Windows.Controls.Image;
using MessageBox = System.Windows.MessageBox;
using OpenFileDialog = Microsoft.Win32.OpenFileDialog;
using Orientation = System.Windows.Controls.Orientation;
using SaveFileDialog = Microsoft.Win32.SaveFileDialog;
using TextBox = System.Windows.Controls.TextBox;

namespace OpenUU.Client;

using OpenUU.Host;
using OpenUU.Shared;

/// <summary>
/// Seamless Windows proxy window rendering a single remote application window, a floating popover (<c>kind=2</c>),
/// or a full remote desktop. Provides ungrouped per-app Taskbar icon + unread badge overlay, live resize sync,
/// local Windows Chinese IME composition, cursor shape sync, and bidirectional file drag-and-drop.
/// </summary>
public sealed record WindowScalePreference(string Mode, double Scale);

public partial class ProxyWindow : Window
{
    private const int WmSizing = 0x0214;
    private const int WmExitSizeMove = 0x0232;
    private static readonly System.Windows.Media.FontFamily DisplayMenuFont = new("Global User Interface");

    private enum LocalScaleMode
    {
        Original,
        Fit,
        Custom,
    }

    private double ToolbarHoverHeight =>
        HoverTitlebarPill.Height + Math.Max(HoverTitlebarPill.Margin.Top, HoverTitlebarPill.Margin.Bottom) + 5;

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
    private SessionRecorder? _recorder;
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
    private LocalScaleMode _scaleMode = LocalScaleMode.Original;
    private bool _scaleModeExplicit;
    private double _customScale = 1.0;
    private DispatcherTimer? _zoomResizeFallback;
    private bool _isToolbarPinned;
    private enum ToolbarEdge { Top, Bottom, Left, Right }
    private ToolbarEdge _toolbarEdge;
    private bool _isDisplayMenuOpen;
    private bool _isViewOnly;
    private bool _reverseMouseWheel;
    private bool _swapMouseButtons;
    private readonly HashSet<Key> _activeLocalShortcutKeys = new();
    private bool _suppressResizeSync;
    private WindowState _preFullscreenState;
    private bool _preFullscreenTopmost;
    private Win32Interop.RECT _preFullscreenRect;

    private bool _isLeftMouseDown;
    private bool _didStartLocalDragOut;
    private readonly Dictionary<MouseButton, MouseTarget> _forwardedMouseButtons = new();
    private readonly Dictionary<uint, EmbeddedPopover> _embeddedPopovers = new();
    private uint _hoveredWindowId;
    private uint _keyboardPopoverId;

    private readonly record struct MouseTarget(uint WindowId, Rect Bounds, System.Windows.Size LogicalSize)
    {
        public (float X, float Y) Map(System.Windows.Point point) => (
            (float)(Math.Clamp((point.X - Bounds.Left) / Math.Max(1, Bounds.Width), 0, 1) * LogicalSize.Width),
            (float)(Math.Clamp((point.Y - Bounds.Top) / Math.Max(1, Bounds.Height), 0, 1) * LogicalSize.Height));
    }

    private sealed class EmbeddedPopover(Image image, VideoDisplayRenderer renderer)
    {
        public Image Image { get; } = image;
        public VideoDisplayRenderer Renderer { get; } = renderer;
        public WindowTopologyItem Topology { get; set; } = null!;
        public Rect Bounds { get; set; }
        public bool PassThrough { get; set; }
    }
    private readonly Dictionary<uint, uint> _pressedRemoteKeys = new();
    private System.Windows.Point _lastMouseLocalPt;
    private System.Windows.Point? _lastImeClick;
    private Rect? _remoteTextCaret;
    private bool _isImeComposing;
    private readonly List<DragOutItemDescriptor> _pendingDragOutItems = new();
    private System.Windows.Input.Cursor _remoteCursor = System.Windows.Input.Cursors.Arrow;

    private (Rect ParentBounds, double RelX, double RelY, System.Windows.Size FallbackSize, double ScaleX, double ScaleY)? _popoverPlacement;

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
                                          !RemotePeerSession.IsDesktopWindowId(_currentWindowId);
    private bool CanResizeRemoteWindow => UsesRemoteWindowSize && !_isViewOnly && !_isFullscreen &&
                                          _scaleMode != LocalScaleMode.Fit;

    public Action<uint>? OnWindowClosedByUser { get; set; }
    public Action? OnWindowMovedByUser { get; set; }
    public Action? OnBeforePasteShortcut { get; set; }
    public Action? OnToggleAudioMute { get; set; }
    public Action<WindowScalePreference>? OnScaleChanged { get; set; }
    public string? ScalePreferenceKey { get; set; }

    public void RestoreWindowScale(WindowScalePreference? preference)
    {
        if (preference == null || !Enum.TryParse<LocalScaleMode>(preference.Mode, out var mode) ||
            !Enum.IsDefined(mode) || !double.IsFinite(preference.Scale) || preference.Scale is < 0.1 or > 8)
            return;
        _scaleMode = mode;
        _customScale = preference.Scale;
        _scaleModeExplicit = true;
        _fitToWindow = mode != LocalScaleMode.Original;
        if (_hasAutoSized && UsesRemoteWindowSize && mode == LocalScaleMode.Custom)
            SizeLocalWindowForCurrentScale();
    }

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
        ApplyToolbarPlacement();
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
            _recorder?.WriteVideo(bmp);
        };
        Renderer.OnFrameSizePresented = UpdateVideoImageSize;
        Renderer.OnRequestKeyframe = wid => _bridge.RequestKeyframe(wid);
        Renderer.OnTelemetryUpdated = snap =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                _lastTelemetry = snap;
                if (_isDebugHudEnabled && !IsFloatingPopover)
                    UpdateHudDisplay(snap);
            });
        };

        SourceInitialized += OnSourceInitialized;
        Loaded += (_, _) =>
        {
            UpdateDebugHudBounds();
            RefreshSessionToolbar();
            UpdateEnhancementViewport();
            ImeInputBox.Focus();
        };
        DpiChanged += (_, _) => UpdateEnhancementViewport();
        LocationChanged += (_, _) =>
        {
            if (!IsFloatingPopover)
                OnWindowMovedByUser?.Invoke();
        };
        SizeChanged += OnWindowSizeChanged;
        SizeChanged += (_, _) => { if (!IsFloatingPopover) OnWindowMovedByUser?.Invoke(); };
        InteractiveSurface.SizeChanged += (_, args) =>
        {
            PositionInputMethod();
            LayoutEmbeddedPopovers();
            if (_interactiveResizeStart != null && CanResizeRemoteWindow && !_suppressResizeSync &&
                !_isApplyingProgrammaticSize && Environment.TickCount64 - _lastResizeSentMs >= 75)
                SendRemoteWindowSize(args.NewSize);
        };
        Closing += (_, _) =>
        {
            ReleaseForwardedRemoteInput();
            foreach (var id in _embeddedPopovers.Keys.ToArray()) RemoveEmbeddedPopover(id);
            Renderer.OnBitmapReplaced = null;
            Renderer.OnFrameSizePresented = null;
            Renderer.OnTelemetryUpdated = null;
            Renderer.OnRequestKeyframe = null;
            CancelZoomResizeFallback();
            StopRecordingBlocking();
            _hudIdleTimer?.Stop();
            _settleAspectCts?.Cancel();
            if (!_isClosingProgrammatically && _currentWindowId != 0)
                OnWindowClosedByUser?.Invoke(_currentWindowId);
        };
        Deactivated += (_, _) => ReleaseForwardedRemoteInput();
        Activated += (_, _) => RestoreImeFocus();

        InteractiveSurface.MouseMove += OnSurfaceMouseMove;
        InteractiveSurface.MouseLeave += OnSurfaceMouseLeave;
        InteractiveSurface.MouseDown += OnSurfaceMouseDown;
        InteractiveSurface.MouseUp += OnSurfaceMouseUp;
        InteractiveSurface.MouseWheel += OnSurfaceMouseWheel;
        InteractiveSurface.PreviewKeyDown += OnSurfacePreviewKeyDown;
        InteractiveSurface.PreviewKeyUp += OnSurfacePreviewKeyUp;
        ImeInputBox.AddHandler(TextCompositionManager.TextInputEvent,
            new TextCompositionEventHandler(OnImeTextCommitted), handledEventsToo: true);
        ImeInputBox.LostKeyboardFocus += (_, _) =>
        {
            _isImeComposing = false;
            HideImePreedit();
        };
        TextCompositionManager.AddPreviewTextInputStartHandler(ImeInputBox,
            (_, e) => BeginImeComposition(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputUpdateHandler(ImeInputBox,
            (_, e) => UpdateImeComposition(e.TextComposition.CompositionText));
        VideoImage.SizeChanged += (_, _) =>
        {
            PositionInputMethod();
            UpdateEnhancementViewport();
            LayoutEmbeddedPopovers();
        };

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
        if (message == WmSizing && _interactiveResizeStart == null && CanResizeRemoteWindow &&
            _hasAutoSized && !_isApplyingProgrammaticSize && !_suppressResizeSync)
        {
            CancelZoomResizeFallback();
            _interactiveResizeStart = InteractiveSurface.RenderSize;
        }
        else if (message == WmExitSizeMove && _interactiveResizeStart is { } start)
        {
            _interactiveResizeStart = null;
            UpdateLayout();
            var size = InteractiveSurface.RenderSize;
            if (CanResizeRemoteWindow && !_suppressResizeSync && (size != start || _lastResizeSent != default))
                SendRemoteWindowSize(size);
            _lastResizeSent = default;
        }
        return IntPtr.Zero;
    }

    public void RefreshLocalizedUi()
    {
        bool isDesktop = RemotePeerSession.IsDesktopWindowId(_currentWindowId);
        CloseStreamBtn.ToolTip = L10n.T(isDesktop ? "proxy.exit_desktop" : "proxy.close_stream_tip");
        MuteAudioBtn.ToolTip = _isAudioMuted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
        RefreshSessionToolbar();
        if (!IsFloatingPopover)
            WindowTaskbarInfo.Description = string.IsNullOrWhiteSpace(_lastBadgeText) ? Title : L10n.F("proxy.unread_desc", Title, _lastBadgeText);
        if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null)
            UpdateHudDisplay(_lastTelemetry);
    }

    public void RefreshSessionToolbar()
    {
        var session = Session;
        DisplayBtn.IsEnabled = session != null;
        DisplayBtn.ToolTip = L10n.T("proxy.toolbar_display");
    }

    private static MenuItem DisplayMenuItem(
        string header, Action? action = null, bool checkable = false, bool isChecked = false, bool enabled = true)
    {
        var item = new MenuItem
        {
            Style = null,
            FontFamily = DisplayMenuFont,
            Header = header,
            IsCheckable = checkable,
            IsChecked = isChecked,
            IsEnabled = enabled,
        };
        if (action != null)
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
            MinWidth = 1;
            MinHeight = 1;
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
            MinWidth = 120;
            MinHeight = 80;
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

    public void UpdatePopoverPlacement(Rect parentBounds, double relX, double relY, System.Windows.Size fallbackSize,
                                       double scaleX = 1, double scaleY = 1)
    {
        _popoverPlacement = (parentBounds, relX, relY, fallbackSize, scaleX, scaleY);
        if (!IsFloatingPopover) return;

        double targetW = (_hasAutoSized ? RemoteLogicalSize.Width : Math.Max(1, fallbackSize.Width)) * scaleX;
        double targetH = (_hasAutoSized ? RemoteLogicalSize.Height : Math.Max(1, fallbackSize.Height)) * scaleY;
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
        bool isDesktop = RemotePeerSession.IsDesktopWindowId(windowId);
        CloseRemoteBtn.Visibility = isDesktop ? Visibility.Collapsed : Visibility.Visible;
        CloseStreamBtn.ToolTip = L10n.T(isDesktop ? "proxy.exit_desktop" : "proxy.close_stream_tip");

        double logW = Math.Max(IsFloatingPopover ? 1.0 : 50.0, reportedWidth / 2.0);
        double logH = Math.Max(IsFloatingPopover ? 1.0 : 36.0, reportedHeight / 2.0);
        bool sizeChanged = Math.Abs(RemoteLogicalSize.Width - logW) > 2.0 ||
                           Math.Abs(RemoteLogicalSize.Height - logH) > 2.0;
        RemoteLogicalSize = new System.Windows.Size(logW, logH);
        LayoutEmbeddedPopovers();
        if (isDesktop && !_scaleModeExplicit)
        {
            _scaleMode = LocalScaleMode.Fit;
            _fitToWindow = true;
        }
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
                    UpdatePopoverPlacement(pl.ParentBounds, pl.RelX, pl.RelY, pl.FallbackSize, pl.ScaleX, pl.ScaleY);
                }
                else
                {
                    var work = SystemParameters.WorkArea;
                    double maxW = Math.Max(MinWidth, work.Width - 40);
                    double maxH = Math.Max(MinHeight, work.Height - 40);
                    double initialScale = _scaleMode == LocalScaleMode.Custom ? _customScale : 1.0;
                    double targetW = logW * initialScale;
                    double targetH = logH * initialScale;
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
        if (IsFloatingPopover || _isApplyingProgrammaticSize || _suppressResizeSync || _isViewOnly ||
            _isFullscreen || _fitToWindow || !_hasAutoSized || _currentWindowId == 0)
            return;

        long now = Environment.TickCount64;

        if (UsesRemoteWindowSize) return;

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

    private (float Width, float Height) RemoteWindowSizeFor(System.Windows.Size localSize)
    {
        double scale = _scaleMode == LocalScaleMode.Custom ? _customScale : 1.0;
        return ((float)Math.Round(localSize.Width / scale), (float)Math.Round(localSize.Height / scale));
    }

    private void SendRemoteWindowSize(System.Windows.Size localSize)
    {
        if (localSize.Width <= 0 || localSize.Height <= 0) return;
        var requestedSize = RemoteWindowSizeFor(localSize);
        if (requestedSize != _lastResizeSent)
        {
            _lastResizeSent = requestedSize;
            _lastResizeSentMs = Environment.TickCount64;
            _bridge.SendResizeWindow(_currentWindowId, requestedSize.Width, requestedSize.Height);
        }
        if (_interactiveResizeStart == null && _scaleMode == LocalScaleMode.Custom)
            ScheduleZoomResizeFallback(requestedSize);
    }

    private void UpdateVideoImageSize()
    {
        if (_isFullscreen || _scaleMode == LocalScaleMode.Fit)
        {
            VideoImage.Stretch = Stretch.Uniform;
            VideoImage.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
            VideoImage.VerticalAlignment = VerticalAlignment.Center;
            VideoImage.Width = double.NaN;
            VideoImage.Height = double.NaN;
            return;
        }
        if (UsesRemoteWindowSize && (_scaleMode == LocalScaleMode.Custom || _zoomResizeFallback != null))
        {
            VideoImage.Stretch = Stretch.Fill;
            VideoImage.HorizontalAlignment = System.Windows.HorizontalAlignment.Stretch;
            VideoImage.VerticalAlignment = VerticalAlignment.Stretch;
            VideoImage.Width = double.NaN;
            VideoImage.Height = double.NaN;
            return;
        }
        if (_scaleMode == LocalScaleMode.Custom)
        {
            VideoImage.Stretch = Stretch.Fill;
            VideoImage.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
            VideoImage.VerticalAlignment = VerticalAlignment.Center;
            VideoImage.Width = Math.Max(1.0, RemoteLogicalSize.Width * _customScale);
            VideoImage.Height = Math.Max(1.0, RemoteLogicalSize.Height * _customScale);
            return;
        }
        VideoImage.Stretch = Stretch.Fill;
        var frame = Renderer.PresentedFrameSize;
        bool showAtOriginalSize = !IsFloatingPopover && frame.Width > 0 && frame.Height > 0;
        VideoImage.HorizontalAlignment = showAtOriginalSize
            ? System.Windows.HorizontalAlignment.Center
            : System.Windows.HorizontalAlignment.Stretch;
        VideoImage.VerticalAlignment = showAtOriginalSize ? VerticalAlignment.Center : VerticalAlignment.Stretch;
        VideoImage.Width = showAtOriginalSize ? Math.Max(50, frame.Width / 2.0) : double.NaN;
        VideoImage.Height = showAtOriginalSize ? Math.Max(36, frame.Height / 2.0) : double.NaN;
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
        if (!_isViewOnly)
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
                UpdateHudDisplay(_lastTelemetry);

            _hudIdleTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
            _hudIdleTimer.Tick += (_, _) =>
            {
                if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null)
                    UpdateHudDisplay(_lastTelemetry);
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
        bool toolbarVisible = HoverTitlebarPill.IsVisible;
        double topInset = toolbarVisible && _toolbarEdge == ToolbarEdge.Top ? ToolbarHoverHeight : 10;
        double bottomInset = toolbarVisible && _toolbarEdge == ToolbarEdge.Bottom ? ToolbarHoverHeight : 10;
        var (horizontal, vertical, margin) = _debugHudPlacement switch
        {
            DebugHudPosition.TopLeft => (System.Windows.HorizontalAlignment.Left, VerticalAlignment.Top, new Thickness(10, topInset, 0, 0)),
            DebugHudPosition.TopCenter => (System.Windows.HorizontalAlignment.Center, VerticalAlignment.Top, new Thickness(0, topInset, 0, 0)),
            DebugHudPosition.TopRight => (System.Windows.HorizontalAlignment.Right, VerticalAlignment.Top, new Thickness(0, topInset, 10, 0)),
            DebugHudPosition.BottomCenter => (System.Windows.HorizontalAlignment.Center, VerticalAlignment.Bottom, new Thickness(0, 0, 0, bottomInset)),
            DebugHudPosition.BottomRight => (System.Windows.HorizontalAlignment.Right, VerticalAlignment.Bottom, new Thickness(0, 0, 10, bottomInset)),
            _ => (System.Windows.HorizontalAlignment.Left, VerticalAlignment.Bottom, new Thickness(10, 0, 0, bottomInset)),
        };
        DebugHudBox.HorizontalAlignment = horizontal;
        DebugHudBox.VerticalAlignment = vertical;
        DebugHudBox.Margin = margin;
    }

    private void ApplyToolbarPlacement()
    {
        bool vertical = _toolbarEdge is ToolbarEdge.Left or ToolbarEdge.Right;
        HoverTitlebarPill.VerticalAlignment = vertical ? VerticalAlignment.Center :
            _toolbarEdge == ToolbarEdge.Bottom ? VerticalAlignment.Bottom : VerticalAlignment.Top;
        HoverTitlebarPill.HorizontalAlignment = _toolbarEdge switch
        {
            ToolbarEdge.Left => System.Windows.HorizontalAlignment.Left,
            ToolbarEdge.Right => System.Windows.HorizontalAlignment.Right,
            _ => System.Windows.HorizontalAlignment.Center,
        };
        HoverTitlebarPill.Margin = _toolbarEdge switch
        {
            ToolbarEdge.Left => new Thickness(7, 0, 0, 0),
            ToolbarEdge.Right => new Thickness(0, 0, 7, 0),
            ToolbarEdge.Bottom => new Thickness(0, 0, 0, 7),
            _ => new Thickness(0, 7, 0, 0),
        };
        HoverTitlebarPill.Height = vertical ? double.NaN : 40;
        HoverTitlebarPill.Width = vertical ? 40 : double.NaN;
        HoverTitleText.Visibility = vertical ? Visibility.Collapsed : Visibility.Visible;
        HoverToolbarLayout.ColumnDefinitions.Clear();
        HoverToolbarLayout.RowDefinitions.Clear();
        for (int index = 0; index < HoverToolbarLayout.Children.Count; index++)
        {
            var child = HoverToolbarLayout.Children[index];
            if (vertical) HoverToolbarLayout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            else HoverToolbarLayout.ColumnDefinitions.Add(new ColumnDefinition { Width = index == 2 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            Grid.SetRow(child, vertical ? index : 0);
            Grid.SetColumn(child, vertical ? 0 : index);
        }
        ApplyDebugHudPlacement();
    }

    private bool IsPointerNearToolbar(System.Windows.Point local)
    {
        return _toolbarEdge switch
        {
            ToolbarEdge.Left => local.X <= ToolbarHoverHeight,
            ToolbarEdge.Right => local.X >= Math.Max(0, InteractiveSurface.ActualWidth - ToolbarHoverHeight),
            ToolbarEdge.Bottom => local.Y >= Math.Max(0, InteractiveSurface.ActualHeight - ToolbarHoverHeight),
            _ => local.Y <= ToolbarHoverHeight,
        };
    }

    private void UpdateDebugHudBounds()
    {
        double available = Math.Max(40, ActualWidth - 24);
        DebugHudBox.MaxWidth = available;
        DebugHudText.MaxWidth = Math.Max(20, available - 20);
    }

    private void UpdateHudDisplay(VideoStreamTelemetry s)
    {
        bool pictureIsUpdating = Renderer.HasRecentPicture;
        string fpsText = pictureIsUpdating
            ? $"{s.Fps}/{s.HostFps} FPS"
            : L10n.T(Renderer.HasRecentInput ? "proxy.hud_waiting_picture" : "proxy.hud_no_new_frames");
        string brText = pictureIsUpdating ? $"{s.BitrateMbps:F2} Mbps" : "– Mbps";
        string gapText = pictureIsUpdating ? $"{s.MaxGapMs} ms" : "–";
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
        return MainMouseTarget.Map(localPt);
    }

    private MouseTarget MainMouseTarget => new(_currentWindowId, RemoteVideoRect(), RemoteLogicalSize);
    private uint KeyboardTargetId => _keyboardPopoverId == 0 ? _currentWindowId : _keyboardPopoverId;

    private MouseTarget MouseTargetAt(System.Windows.Point point)
    {
        foreach (var popup in _embeddedPopovers.Values.Reverse())
        {
            if (!popup.PassThrough && popup.Image.Source != null && popup.Bounds.Contains(point))
                return new MouseTarget(popup.Topology.WindowId, popup.Bounds,
                    new System.Windows.Size(popup.Topology.Width, popup.Topology.Height));
        }
        return MainMouseTarget;
    }

    internal void SetEmbeddedPopover(WindowTopologyItem item, VideoDisplayRenderer renderer, bool passThrough)
    {
        if (item.Width <= 0 || item.Height <= 0 || !float.IsFinite(item.Width) || !float.IsFinite(item.Height) ||
            !float.IsFinite(item.RelX) || !float.IsFinite(item.RelY))
            return;
        if (!_embeddedPopovers.TryGetValue(item.WindowId, out var popup))
        {
            var image = new Image { Source = renderer.CurrentBitmap, Stretch = Stretch.Fill };
            PopoverLayer.Children.Add(image);
            popup = new EmbeddedPopover(image, renderer);
            _embeddedPopovers.Add(item.WindowId, popup);
            renderer.OnBitmapReplaced = bitmap => image.Source = bitmap;
            renderer.OnRequestKeyframe = _bridge.RequestKeyframe;
        }
        popup.Topology = item;
        popup.PassThrough = passThrough;
        LayoutEmbeddedPopovers();
    }

    internal void RemoveEmbeddedPopover(uint windowId)
    {
        if (!_embeddedPopovers.Remove(windowId, out var popup)) return;
        if (_keyboardPopoverId == windowId)
        {
            ReleaseForwardedKeys(windowId);
            _keyboardPopoverId = 0;
        }
        foreach (var button in _forwardedMouseButtons.Where(item => item.Value.WindowId == windowId).Select(item => item.Key).ToArray())
            ReleaseForwardedMouseButton(button, _lastMouseLocalPt, 1);
        if (_hoveredWindowId == windowId)
        {
            _bridge.SendMouse(windowId, 0, 0, type: 4, modifiers: 0);
            _hoveredWindowId = 0;
        }
        popup.Renderer.OnBitmapReplaced = null;
        popup.Renderer.OnRequestKeyframe = null;
        popup.Image.Source = null;
        PopoverLayer.Children.Remove(popup.Image);
    }

    private void LayoutEmbeddedPopovers()
    {
        if (_embeddedPopovers.Count == 0 || RemoteLogicalSize.Width <= 0 || RemoteLogicalSize.Height <= 0) return;
        var video = RemoteVideoRect();
        var visible = Rect.Intersect(video, new Rect(InteractiveSurface.RenderSize));
        if (visible.IsEmpty || visible.Width <= 0 || visible.Height <= 0) return;
        double scaleX = video.Width / RemoteLogicalSize.Width;
        double scaleY = video.Height / RemoteLogicalSize.Height;
        foreach (var popup in _embeddedPopovers.Values)
        {
            var item = popup.Topology;
            double width = Math.Max(1, item.Width * scaleX);
            double height = Math.Max(1, item.Height * scaleY);
            double left = Math.Clamp(video.Left + item.RelX * scaleX, visible.Left, Math.Max(visible.Left, visible.Right - width));
            double top = Math.Clamp(video.Top + item.RelY * scaleY, visible.Top, Math.Max(visible.Top, visible.Bottom - height));
            popup.Bounds = new Rect(left, top, width, height);
            popup.Image.Width = width;
            popup.Image.Height = height;
            Canvas.SetLeft(popup.Image, left);
            Canvas.SetTop(popup.Image, top);
        }
    }

    private bool IsOverRemoteContent(System.Windows.Point point) => RemoteVideoRect().Contains(point);

    internal Rect RemoteContentBounds
    {
        get
        {
            Rect content = RemoteVideoRect();
            var origin = InteractiveSurface.TranslatePoint(new System.Windows.Point(), this);
            return new Rect(Left + origin.X + content.Left, Top + origin.Y + content.Top, content.Width, content.Height);
        }
    }

    private void UpdateEnhancementViewport(bool? enabled = null)
    {
        if (enabled == null && !Renderer.EnhancementEnabled) return;
        var area = RemoteVideoRect();
        var dpi = VisualTreeHelper.GetDpi(VideoImage);
        Renderer.SetEnhancement(enabled ?? Renderer.EnhancementEnabled, area.Width * dpi.DpiScaleX, area.Height * dpi.DpiScaleY);
    }

    private Rect RemoteVideoRect()
    {
        double w = Math.Max(1.0, InteractiveSurface.ActualWidth);
        double h = Math.Max(1.0, InteractiveSurface.ActualHeight);
        if (VideoImage.ActualWidth <= 0 || VideoImage.ActualHeight <= 0)
            return new Rect(0, 0, w, h);
        var origin = VideoImage.TranslatePoint(new System.Windows.Point(0, 0), InteractiveSurface);
        return new Rect(origin.X, origin.Y, VideoImage.ActualWidth, VideoImage.ActualHeight);
    }

    private void UpdateImeCandidatePosition(System.Windows.Point localPt)
    {
        _lastImeClick = localPt;
        _remoteTextCaret = null;
        PositionInputMethod();
    }

    public void UpdateTextCaret(Rect? rect)
    {
        _remoteTextCaret = rect;
        PositionInputMethod();
    }

    private void PositionInputMethod()
    {
        Rect video = RemoteVideoRect();
        double lineHeight = 20;
        var position = _lastImeClick ?? new System.Windows.Point(video.Left + 20, Math.Max(video.Top, video.Bottom - 30));
        if (_remoteTextCaret is { } caret && RemoteLogicalSize.Width > 0 && RemoteLogicalSize.Height > 0 &&
            double.IsFinite(caret.X) && double.IsFinite(caret.Y) && double.IsFinite(caret.Height) &&
            caret.Height > 0 && caret.Height <= RemoteLogicalSize.Height + 2 &&
            caret.X >= -2 && caret.Y >= -2 && caret.X <= RemoteLogicalSize.Width + 2 && caret.Y <= RemoteLogicalSize.Height + 2)
        {
            double scaleX = video.Width / RemoteLogicalSize.Width;
            double scaleY = video.Height / RemoteLogicalSize.Height;
            var mapped = new System.Windows.Point(video.Left + caret.X * scaleX, video.Top + caret.Y * scaleY);
            if (mapped.X >= 0 && mapped.Y >= 0 && mapped.X <= InteractiveSurface.ActualWidth && mapped.Y <= InteractiveSurface.ActualHeight)
            {
                position = mapped;
                lineHeight = Math.Clamp(caret.Height * scaleY, 1, Math.Max(1, InteractiveSurface.ActualHeight));
            }
        }
        double left = Math.Clamp(position.X, 0, Math.Max(0, InteractiveSurface.ActualWidth - 1));
        double top = Math.Clamp(position.Y, 0, Math.Max(0, InteractiveSurface.ActualHeight - lineHeight));
        Canvas.SetLeft(ImeInputBox, left);
        Canvas.SetTop(ImeInputBox, top);
        ImeInputBox.Height = Math.Max(1, lineHeight);
        ImeInputBox.FontSize = Math.Clamp(lineHeight * 0.8, 8, 40);
        PositionImePreedit();
        if (_hwnd == IntPtr.Zero) return;
        IntPtr hImc = Win32Interop.ImmGetContext(_hwnd);
        if (hImc == IntPtr.Zero) return;
        try
        {
            double dpi = Win32Interop.GetDpiScale(_hwnd);
            var clientPoint = InteractiveSurface.TranslatePoint(new System.Windows.Point(left, top), this);
            var cf = new Win32Interop.COMPOSITIONFORM
            {
                dwStyle = Win32Interop.CFS_POINT,
                ptCurrentPos = new Win32Interop.POINT
                {
                    X = (int)Math.Round(clientPoint.X * dpi),
                    Y = (int)Math.Round(clientPoint.Y * dpi)
                }
            };
            Win32Interop.ImmSetCompositionWindow(hImc, ref cf);
            var candidate = new Win32Interop.CANDIDATEFORM
            {
                dwStyle = 0x0080,
                ptCurrentPos = new Win32Interop.POINT { X = cf.ptCurrentPos.X, Y = (int)Math.Round((clientPoint.Y + lineHeight) * dpi) },
                rcArea = new Win32Interop.RECT
                {
                    Left = cf.ptCurrentPos.X, Top = cf.ptCurrentPos.Y,
                    Right = cf.ptCurrentPos.X + 1, Bottom = (int)Math.Round((clientPoint.Y + lineHeight) * dpi)
                }
            };
            Win32Interop.ImmSetCandidateWindow(hImc, ref candidate);
        }
        finally
        {
            Win32Interop.ImmReleaseContext(_hwnd, hImc);
        }
    }

    private void BeginImeComposition(string? text)
    {
        _isImeComposing = true;
        if (!_isViewOnly && !string.IsNullOrEmpty(text))
        {
            ShowImePreedit(text);
            return;
        }
        HideImePreedit();
    }

    private void UpdateImeComposition(string? text)
    {
        bool composing = !string.IsNullOrEmpty(text);
        _isImeComposing = composing;
        if (composing && !_isViewOnly)
        {
            ShowImePreedit(text ?? string.Empty);
            return;
        }
        HideImePreedit();
    }

    private void ShowImePreedit(string text)
    {
        ImePreeditText.Text = text;
        ImePreeditPanel.Visibility = Visibility.Visible;
        PositionImePreedit();
    }

    private void HideImePreedit()
    {
        ImePreeditPanel.Visibility = Visibility.Collapsed;
        ImePreeditText.Text = string.Empty;
    }

    private void PositionImePreedit()
    {
        if (ImePreeditPanel.Visibility != Visibility.Visible) return;
        double width = Math.Max(1, InteractiveSurface.ActualWidth);
        double height = Math.Max(1, InteractiveSurface.ActualHeight);
        double left = Canvas.GetLeft(ImeInputBox);
        double top = Canvas.GetTop(ImeInputBox);
        if (!double.IsFinite(left)) left = 0;
        if (!double.IsFinite(top)) top = 0;
        double lineHeight = Math.Max(12, ImeInputBox.Height);
        ImePreeditText.FontSize = Math.Clamp(lineHeight * 0.8, 8, 40);
        double availableWidth = Math.Max(20, width - 4);
        ImePreeditPanel.MaxWidth = availableWidth;
        ImePreeditPanel.Measure(new System.Windows.Size(availableWidth, height));
        var desired = ImePreeditPanel.DesiredSize;
        double panelWidth = Math.Min(Math.Max(1, desired.Width), availableWidth);
        double panelHeight = Math.Min(Math.Max(1, desired.Height), height);
        left = Math.Clamp(left, 0, Math.Max(0, width - panelWidth));
        Canvas.SetLeft(ImePreeditPanel, left);
        Canvas.SetTop(ImePreeditPanel,
            top + panelHeight <= height ? top : Math.Max(0, top - panelHeight));
    }

    private void RestoreImeFocus()
    {
        if (!IsActive || !IsVisible || IsFloatingPopover || IsOverlayPreview || _isViewOnly ||
            _isDisplayMenuOpen || _isClosingProgrammatically || _currentWindowId == 0)
            return;

        Dispatcher.BeginInvoke(DispatcherPriority.Input, new Action(() =>
        {
            if (!IsActive || !IsVisible || IsFloatingPopover || IsOverlayPreview || _isViewOnly ||
                _isDisplayMenuOpen || _isClosingProgrammatically || _currentWindowId == 0 ||
                ImeInputBox.IsKeyboardFocusWithin)
                return;

            ImeInputBox.Focus();
        }));
    }

    private void OnSurfaceMouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;

        if (!IsFloatingPopover)
        {
            bool nearToolbar = IsPointerNearToolbar(local) && !_isLeftMouseDown;
            HoverTitlebarPill.Visibility = (_isToolbarPinned || _isDisplayMenuOpen || nearToolbar) ? Visibility.Visible : Visibility.Collapsed;
        }

        if (_currentWindowId == 0) return;

        if (_isViewOnly) return;

        if (e.LeftButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Left, local, 1);
        if (e.RightButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Right, local, 1);
        if (e.MiddleButton == MouseButtonState.Released)
            ReleaseForwardedMouseButton(MouseButton.Middle, local, 1);

        MouseButton? pressedButton = null;
        if (_forwardedMouseButtons.ContainsKey(MouseButton.Left) && e.LeftButton == MouseButtonState.Pressed)
            pressedButton = MouseButton.Left;
        else if (_forwardedMouseButtons.ContainsKey(MouseButton.Right) && e.RightButton == MouseButtonState.Pressed)
            pressedButton = MouseButton.Right;
        else if (_forwardedMouseButtons.ContainsKey(MouseButton.Middle) && e.MiddleButton == MouseButtonState.Pressed)
            pressedButton = MouseButton.Middle;

        if (pressedButton is { } physicalButton)
        {
            var pressedTarget = _forwardedMouseButtons[physicalButton];
            if (_didStartLocalDragOut) return;

            // Hand off to local Windows Explorer Drag-Out as soon as Host notifies drag-out metadata and cursor nears border
            if (pressedTarget.WindowId == _currentWindowId && _pendingDragOutItems.Count > 0 && IsNearEdge(local))
            {
                BeginNativeWindowsDragOut();
                return;
            }

            uint btn = RemoteButtonCode(RemoteButtonFor(physicalButton));
            var (rx, ry) = pressedTarget.Map(local);
            uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
            _bridge.SendMouse(pressedTarget.WindowId, rx, ry, type: 3, button: btn, clickCount: 1, modifiers: mods);
            return;
        }

        long now = Environment.TickCount64;
        if (!IsOverRemoteContent(local)) return;
        if (now - _lastHoverSentMs < 32) return;
        _lastHoverSentMs = now;

        var hover = MouseTargetAt(local);
        if (_hoveredWindowId != 0 && _hoveredWindowId != hover.WindowId)
            _bridge.SendMouse(_hoveredWindowId, 0, 0, type: 4, modifiers: 0);
        _hoveredWindowId = hover.WindowId;
        var (hx, hy) = hover.Map(local);
        uint hMods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _bridge.SendMouse(hover.WindowId, hx, hy, type: 0, button: 0, clickCount: 0, modifiers: hMods);
    }

    private void OnSurfaceMouseLeave(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isToolbarPinned && !_isDisplayMenuOpen)
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
        if (!_isViewOnly && _currentWindowId != 0 && !_isLeftMouseDown)
        {
            if (_hoveredWindowId != 0)
                _bridge.SendMouse(_hoveredWindowId, 0, 0, type: 4, modifiers: 0);
            _hoveredWindowId = 0;
        }
    }

    private void OnSurfaceMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (HoverTitlebarPill.IsMouseOver) return;

        if (!_isViewOnly) ImeInputBox.Focus();
        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;
        UpdateImeCandidatePosition(local);

        if (_isViewOnly)
        {
            e.Handled = true;
            return;
        }
        if (_currentWindowId == 0 || !IsOverRemoteContent(local)) return;
        var target = MouseTargetAt(local);
        if (target.WindowId != KeyboardTargetId)
        {
            ReleaseForwardedKeys(KeyboardTargetId);
            _keyboardPopoverId = target.WindowId == _currentWindowId ? 0 : target.WindowId;
        }
        _forwardedMouseButtons[e.ChangedButton] = target;

        uint btn = RemoteButtonCode(RemoteButtonFor(e.ChangedButton));

        if (btn == 0)
        {
            _isLeftMouseDown = true;
            _didStartLocalDragOut = false;
            _pendingDragOutItems.Clear();
            InteractiveSurface.CaptureMouse();
        }

        var (rx, ry) = target.Map(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _onDebugLog?.Invoke(L10n.F("proxy.log_click", rx, ry, target.WindowId));
        _bridge.SendMouse(target.WindowId, rx, ry, type: 1, button: btn, clickCount: (uint)Math.Max(1, e.ClickCount), modifiers: mods);
        e.Handled = true;
    }

    private void OnSurfaceMouseUp(object sender, MouseButtonEventArgs e)
    {
        if (_isViewOnly)
        {
            e.Handled = true;
            return;
        }
        if (ReleaseForwardedMouseButton(e.ChangedButton, e.GetPosition(InteractiveSurface), e.ClickCount))
            e.Handled = true;
    }

    private bool ReleaseForwardedMouseButton(MouseButton button, System.Windows.Point local, int clickCount)
    {
        if (!_forwardedMouseButtons.Remove(button, out var target)) return false;
        uint btn = RemoteButtonCode(RemoteButtonFor(button));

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

        if (target.WindowId != 0)
        {
            var (rx, ry) = target.Map(local);
            uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
            _bridge.SendMouse(target.WindowId, rx, ry, type: 2, button: btn, clickCount: (uint)Math.Max(1, clickCount), modifiers: mods);
        }
        return true;
    }

    private MouseButton RemoteButtonFor(MouseButton physicalButton)
    {
        if (!_swapMouseButtons) return physicalButton;
        return physicalButton switch
        {
            MouseButton.Left => MouseButton.Right,
            MouseButton.Right => MouseButton.Left,
            _ => physicalButton,
        };
    }

    private static uint RemoteButtonCode(MouseButton button) => button switch
    {
        MouseButton.Right => 1u,
        MouseButton.Middle => 2u,
        _ => 0u,
    };

    private void OnSurfaceMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (_isViewOnly || _currentWindowId == 0)
        {
            if (_isViewOnly)
                e.Handled = true;
            return;
        }
        var local = e.GetPosition(InteractiveSurface);
        if (!IsOverRemoteContent(local)) return;
        var target = MouseTargetAt(local);
        var (rx, ry) = target.Map(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        float dy = e.Delta / 120.0f * 3.0f;
        if (_reverseMouseWheel) dy = -dy;
        _bridge.SendScroll(target.WindowId, rx, ry, deltaX: 0f, deltaY: dy, isContinuous: false, modifiers: mods);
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
        if (TryHandleLocalShortcut(actualKey, e))
            return;
        if (_isViewOnly)
        {
            e.Handled = true;
            return;
        }
        if (_currentWindowId == 0) return;

        if (actualKey == Key.ImeProcessed)
        {
            if (e.ImeProcessedKey != Key.Back) return;
            actualKey = Key.Back;
        }

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out int vk))
            return;

        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        bool hasShortcutMod = (mods & (KeyCodeMapper.ModCmd | KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt)) != 0;
        bool isControlKey = KeyCodeMapper.IsNonTextControlVk(vk);
        if (_isImeComposing && !hasShortcutMod && !_pressedRemoteKeys.ContainsKey(cgKey)) return;

        if (hasShortcutMod || isControlKey)
        {
            if (KeyCodeMapper.IsPasteShortcut(vk, mods))
                OnBeforePasteShortcut?.Invoke();

            var targetId = _pressedRemoteKeys.GetValueOrDefault(cgKey, KeyboardTargetId);
            _bridge.SendKey(targetId, cgKey, isDown: true, isRepeat: e.IsRepeat, modifiers: mods);
            _pressedRemoteKeys[cgKey] = targetId;
            e.Handled = true;
        }
    }

    private void OnSurfacePreviewKeyUp(object sender, System.Windows.Input.KeyEventArgs e)
    {
        Key actualKey = e.Key == Key.System ? e.SystemKey : e.Key;
        if (_activeLocalShortcutKeys.Remove(actualKey))
        {
            e.Handled = true;
            return;
        }
        if (_isViewOnly)
        {
            e.Handled = true;
            return;
        }
        if (_currentWindowId == 0) return;
        if (actualKey == Key.ImeProcessed)
            actualKey = e.ImeProcessedKey;

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out _))
            return;

        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        if (_pressedRemoteKeys.Remove(cgKey, out var targetId))
        {
            _bridge.SendKey(targetId, cgKey, isDown: false, isRepeat: false, modifiers: mods);
            e.Handled = true;
        }
    }

    private void OnImeTextCommitted(object sender, TextCompositionEventArgs e)
    {
        _isImeComposing = false;
        HideImePreedit();
        Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(() =>
        {
            if (!_isImeComposing && ImeInputBox.Text.Length > 0)
                ImeInputBox.Clear();
        }));
        if (_isViewOnly || _currentWindowId == 0 || string.IsNullOrEmpty(e.Text))
            return;

        // Filter raw control characters (< 0x20) already sent via PreviewKeyDown (Enter, Backspace, Tab, Esc)
        string printable = new string(e.Text.Where(ch => ch >= ' ').ToArray());
        if (!string.IsNullOrEmpty(printable))
            _bridge.SendTextCommit(KeyboardTargetId, printable);
    }

    // ========================================================================
    // Drag-In (Explorer -> Remote Window) & Drag-Out (Remote Window -> Explorer)
    // ========================================================================

    private void OnWindowDragEnter(object sender, System.Windows.DragEventArgs e)
    {
        // Never allow a drag-out initiated from this same proxy window to loop back into itself!
        if (_isViewOnly || _didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0 ||
            !e.Data.GetDataPresent(System.Windows.DataFormats.FileDrop))
        {
            FileDropOverlay.Visibility = Visibility.Collapsed;
            e.Effects = System.Windows.DragDropEffects.None;
            e.Handled = true;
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
        if (_isViewOnly || _didStartLocalDragOut)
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
        if (_isViewOnly || _didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0)
        {
            if (_isViewOnly)
                e.Handled = true;
            return;
        }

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
        if (_isViewOnly || items.Count == 0 || !_isLeftMouseDown || _didStartLocalDragOut)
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
        if (_isViewOnly || _didStartLocalDragOut || _pendingDragOutItems.Count == 0) return;

        var descriptors = _pendingDragOutItems.ToArray();
        var (dropPaths, allowedEffects, preparedItems) = DragOutTransferCoordinator.Shared.PrepareDragSession(descriptors);
        if (dropPaths.Length == 0) return;

        _didStartLocalDragOut = true;
        _forwardedMouseButtons.Remove(_swapMouseButtons ? MouseButton.Right : MouseButton.Left);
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
        var menu = new ContextMenu
        {
            Style = null,
            FontFamily = DisplayMenuFont,
            PlacementTarget = DisplayBtn,
            Placement = _toolbarEdge switch
            {
                ToolbarEdge.Bottom => PlacementMode.Top,
                ToolbarEdge.Left => PlacementMode.Right,
                ToolbarEdge.Right => PlacementMode.Left,
                _ => PlacementMode.Bottom,
            },
        };

        menu.Items.Add(DisplayMenuItem(
            L10n.T(_isFullscreen ? "proxy.restore" : "proxy.fullscreen"),
            ToggleFullscreen));
        menu.Items.Add(BuildScaleMenu());
        menu.Items.Add(BuildLocalWindowMenu());
        menu.Items.Add(DisplayMenuItem(
            LocalText("仅查看", "僅檢視", "View only"),
            () => SetViewOnly(!_isViewOnly),
            checkable: true,
            isChecked: _isViewOnly));
        menu.Items.Add(DisplayMenuItem(
            LocalText("保存截图...", "儲存截圖...", "Save screenshot..."),
            SaveScreenshot,
            enabled: Renderer.CurrentBitmap != null));
        menu.Items.Add(DisplayMenuItem(
            LocalText("复制截图到剪贴板", "複製截圖到剪貼簿", "Copy screenshot to clipboard"),
            CopyScreenshotToClipboard,
            enabled: Renderer.CurrentBitmap != null));
        bool isRecording = _recorder?.IsRecording == true;
        menu.Items.Add(DisplayMenuItem(
            LocalText(isRecording ? "停止录像" : "开始录像",
                      isRecording ? "停止錄影" : "開始錄影",
                      isRecording ? "Stop recording" : "Start recording"),
            ToggleRecording,
            checkable: true,
            isChecked: isRecording,
            enabled: session.IsConnected || isRecording));
        menu.Items.Add(BuildShortcutsMenu());
        menu.Items.Add(BuildRemoteShortcutsMenu(session));
        menu.Items.Add(BuildToolbarPositionMenu());
        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.toolbar_pin"),
            () => SetToolbarPinned(!_isToolbarPinned),
            checkable: true,
            isChecked: _isToolbarPinned));
        menu.Items.Add(DisplayMenuItem(
            LocalText("反向滚轮", "反向滾輪", "Reverse mouse wheel"),
            () => _reverseMouseWheel = !_reverseMouseWheel,
            checkable: true,
            isChecked: _reverseMouseWheel));
        menu.Items.Add(DisplayMenuItem(
            LocalText("交换左右键", "交換左右鍵", "Swap mouse buttons"),
            () => _swapMouseButtons = !_swapMouseButtons,
            checkable: true,
            isChecked: _swapMouseButtons));
        menu.Items.Add(new Separator());

        bool isDesktop = RemotePeerSession.IsDesktopWindowId(_currentWindowId);
        var displayMenu = isDesktop ? BuildDisplayMenu(session) : null;
        if (displayMenu != null)
            menu.Items.Add(displayMenu);
        else if (!isDesktop && _currentWindowId != 0)
        {
            menu.Items.Add(DisplayMenuItem(
                LocalText("打开完整桌面", "開啟完整桌面", "Open full desktop"),
                session.OpenFullDesktop,
                enabled: session.IsConnected));
        }

        var qualityMenu = DisplayMenuItem(L10n.T("session.video_quality"));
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
        menu.Items.Add(DisplayMenuItem(
            LocalText("AI 画质增强", "AI 畫質增強", "AI Upscaling"),
            () =>
            {
                UpdateEnhancementViewport(!Renderer.EnhancementEnabled);
                _bridge.RequestKeyframe(_currentWindowId);
            },
            checkable: true,
            isChecked: Renderer.EnhancementEnabled,
            enabled: session.IsConnected));

        var codecMenu = DisplayMenuItem(LocalText("编码器", "編碼器", "Codec"));
        foreach (var (codec, label) in new (uint, string)[] { (0, L10n.T("quality.auto")), (1, "H.264"), (2, "H.265 / HEVC"), (3, "VP8"), (4, "VP9"), (5, "AV1") })
        {
            if (codec == 2 && !session.SupportsHevc || SoftwareVideoCodecs.IsSoftware((byte)codec) &&
                (!session.SupportsSoftwareCodec((byte)codec) || !session.RemoteSupportsSoftwareCodec((byte)codec))) continue;
            codecMenu.Items.Add(DisplayMenuItem(label, () => session.SetPreferredCodec(codec),
                enabled: session.IsConnected, checkable: true, isChecked: codec == session.PreferredCodec));
        }
        menu.Items.Add(codecMenu);

        if (session.SupportsVp9 || session.SupportsSoftwareCodec(5))
        {
            menu.Items.Add(DisplayMenuItem(
                "VP9 / AV1 4:4:4",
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

        menu.Items.Add(BuildClipboardMenu(session));
        var actionsMenu = DisplayMenuItem(LocalText("会话操作", "工作階段操作", "Session actions"));
        foreach (var (action, caption) in new (DesktopSessionAction, string)[]
        {
            (DesktopSessionAction.Chat, LocalText("聊天…", "聊天…", "Chat…")),
            (DesktopSessionAction.Voice, session.IsDesktopActionEnabled(DesktopSessionAction.Voice)
                ? LocalText("结束语音通话", "結束語音通話", "End voice call")
                : LocalText("语音通话…", "語音通話…", "Voice call…")),
            (DesktopSessionAction.Lock, LocalText("锁定远端屏幕", "鎖定遠端螢幕", "Lock remote screen")),
            (DesktopSessionAction.LockOnDisconnect, LocalText("断开时锁屏", "中斷時鎖定螢幕", "Lock on disconnect")),
            (DesktopSessionAction.Restart, LocalText("重启远端…", "重新啟動遠端…", "Restart remote…")),
            (DesktopSessionAction.VirtualDisplay, LocalText("会话虚拟显示器", "工作階段虛擬顯示器", "Session virtual display")),
            (DesktopSessionAction.BlockLocalInput, LocalText("屏蔽被控端本地输入", "封鎖被控端本機輸入", "Block remote device’s local input")),
            (DesktopSessionAction.Privacy, LocalText("隐私模式", "隱私模式", "Privacy mode")),
            (DesktopSessionAction.SwitchSides, LocalText("交换控制方向…", "交換控制方向…", "Switch sides…")),
        })
        {
            if (!session.CanRunDesktopAction(action)) continue;
            actionsMenu.Items.Add(DisplayMenuItem(caption, () =>
            {
                if (action == DesktopSessionAction.Restart && MessageBox.Show(this,
                    LocalText("当前会话会断开。是否重启远端电脑？", "目前的工作階段會中斷。是否重新啟動遠端電腦？", "Restart the remote device and disconnect this session?"),
                    caption, MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) != MessageBoxResult.Yes) return;
                session.RunDesktopAction(action);
            }, enabled: !_isViewOnly || action is DesktopSessionAction.Chat or DesktopSessionAction.Voice,
                checkable: action is DesktopSessionAction.Voice or DesktopSessionAction.LockOnDisconnect or DesktopSessionAction.VirtualDisplay
                    or DesktopSessionAction.BlockLocalInput or DesktopSessionAction.Privacy,
                isChecked: session.IsDesktopActionEnabled(action)));
        }
        if (actionsMenu.Items.Count != 0) menu.Items.Add(actionsMenu);
        menu.Items.Add(new Separator());

        menu.Items.Add(DisplayMenuItem(
            L10n.T("proxy.toolbar_hud"),
            () => session.ShowDebugHud = !session.ShowDebugHud,
            checkable: true,
            isChecked: session.ShowDebugHud));

        var positionMenu = DisplayMenuItem(L10n.T("sec.hud_position"));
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
            bool nearToolbar = InteractiveSurface.IsMouseOver &&
                               IsPointerNearToolbar(Mouse.GetPosition(InteractiveSurface));
            HoverTitlebarPill.Visibility = !IsFloatingPopover && (_isToolbarPinned || nearToolbar)
                ? Visibility.Visible : Visibility.Collapsed;
            RestoreImeFocus();
        };
        _isDisplayMenuOpen = true;
        menu.IsOpen = true;
    }

    private void RequestDisplayKeyframe()
    {
        if (_currentWindowId != 0)
            _bridge.RequestKeyframe(_currentWindowId);
    }

    private MenuItem BuildScaleMenu()
    {
        var menu = DisplayMenuItem(LocalText("显示缩放", "顯示縮放", "Zoom"));
        menu.Items.Add(DisplayMenuItem(
            LocalText("原始 (100%)", "原始 (100%)", "Original (100%)"),
            () => SetScaleMode(LocalScaleMode.Original),
            checkable: true,
            isChecked: _scaleMode == LocalScaleMode.Original,
            enabled: !_isFullscreen));
        menu.Items.Add(DisplayMenuItem(
            LocalText("适应窗口", "符合視窗", "Fit to window"),
            () => SetScaleMode(LocalScaleMode.Fit),
            checkable: true,
            isChecked: _scaleMode == LocalScaleMode.Fit,
            enabled: !_isFullscreen));
        menu.Items.Add(DisplayMenuItem(
            LocalText(
                $"自定义 ({_customScale * 100:0}%)...",
                $"自訂 ({_customScale * 100:0}%)...",
                $"Custom ({_customScale * 100:0}%)..."),
            PromptCustomScale,
            checkable: true,
            isChecked: _scaleMode == LocalScaleMode.Custom,
            enabled: !_isFullscreen));
        return menu;
    }

    private void SetScaleMode(LocalScaleMode mode)
    {
        if (IsFloatingPopover || _isFullscreen) return;
        bool resizeForScale = mode == LocalScaleMode.Custom ||
                              (mode == LocalScaleMode.Original && _scaleMode == LocalScaleMode.Custom);
        CancelZoomResizeFallback();
        _scaleModeExplicit = true;
        _scaleMode = mode;
        OnScaleChanged?.Invoke(new WindowScalePreference(mode.ToString(), _customScale));
        _fitToWindow = mode != LocalScaleMode.Original;
        if (resizeForScale && UsesRemoteWindowSize) ApplySingleWindowScale();
        UpdateVideoImageSize();
    }

    private void ApplySingleWindowScale()
    {
        if (!CanResizeRemoteWindow)
        {
            SizeLocalWindowForCurrentScale();
            return;
        }
        var localSize = InteractiveSurface.RenderSize;
        if (localSize.Width <= 0 || localSize.Height <= 0) return;
        var target = RemoteWindowSizeFor(localSize);
        if (RemoteSizeMatches(target)) return;
        uint windowId = _currentWindowId;
        _bridge.SendResizeWindow(windowId, target.Width, target.Height);
        ScheduleZoomResizeFallback(target);
    }

    private void ScheduleZoomResizeFallback((float Width, float Height) target)
    {
        CancelZoomResizeFallback();
        uint windowId = _currentWindowId;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1500) };
        timer.Tick += (_, _) =>
        {
            CancelZoomResizeFallback();
            if (_currentWindowId == windowId && UsesRemoteWindowSize && !RemoteSizeMatches(target))
                SizeLocalWindowForCurrentScale();
        };
        _zoomResizeFallback = timer;
        timer.Start();
    }

    private void CancelZoomResizeFallback()
    {
        if (_zoomResizeFallback == null) return;
        _zoomResizeFallback.Stop();
        _zoomResizeFallback = null;
        UpdateVideoImageSize();
    }

    private bool RemoteSizeMatches((float Width, float Height) size) =>
        Math.Abs(RemoteLogicalSize.Width - size.Width) <= 2 && Math.Abs(RemoteLogicalSize.Height - size.Height) <= 2;

    private void SizeLocalWindowForCurrentScale()
    {
        if (_isFullscreen) return;
        double scale = _scaleMode == LocalScaleMode.Custom ? _customScale : 1.0;
        SetLocalWindowSize(RemoteLogicalSize.Width * scale + Math.Max(0, ActualWidth - InteractiveSurface.ActualWidth),
                           RemoteLogicalSize.Height * scale + Math.Max(0, ActualHeight - InteractiveSurface.ActualHeight),
                           fromZoomFallback: true);
    }

    private void PromptCustomScale()
    {
        string? raw = PromptForText(
            LocalText("自定义显示缩放", "自訂顯示縮放", "Custom display zoom"),
            LocalText("缩放百分比 (10-800)", "縮放百分比 (10-800)", "Zoom percentage (10-800)"),
            $"{_customScale * 100:0}",
            value => int.TryParse(value, out int pct) && pct is >= 10 and <= 800
                ? null
                : LocalText("请输入 10 到 800 之间的整数。", "請輸入 10 到 800 之間的整數。", "Enter an integer from 10 to 800."));
        if (raw == null || !int.TryParse(raw, out int percent)) return;
        _customScale = percent / 100.0;
        SetScaleMode(LocalScaleMode.Custom);
    }

    private MenuItem BuildLocalWindowMenu()
    {
        var menu = DisplayMenuItem(LocalText("调整本地窗口", "調整本機視窗", "Adjust local window"));
        menu.Items.Add(DisplayMenuItem(
            LocalText("匹配远端尺寸", "符合遠端尺寸", "Match remote size"),
            SizeLocalWindowForCurrentScale));
        menu.Items.Add(DisplayMenuItem(
            LocalText("适合屏幕", "適合螢幕", "Fit to screen"),
            FitLocalWindowToScreen));
        menu.Items.Add(DisplayMenuItem(
            LocalText("自定义尺寸...", "自訂尺寸...", "Custom size..."),
            PromptCustomWindowSize));
        return menu;
    }

    private void FitLocalWindowToScreen()
    {
        var work = CurrentWorkAreaDip();
        double maxW = Math.Max(MinWidth, work.Width - 24);
        double maxH = Math.Max(MinHeight, work.Height - 24);
        double scale = Math.Min(maxW / Math.Max(1.0, RemoteLogicalSize.Width),
            maxH / Math.Max(1.0, RemoteLogicalSize.Height));
        scale = Math.Min(1.0, scale);
        SetLocalWindowSize(RemoteLogicalSize.Width * scale, RemoteLogicalSize.Height * scale);
    }

    private void PromptCustomWindowSize()
    {
        string? raw = PromptForText(
            LocalText("调整本地窗口", "調整本機視窗", "Adjust local window"),
            LocalText("尺寸格式：宽 x 高", "尺寸格式：寬 x 高", "Size format: width x height"),
            $"{Math.Round(Width)} x {Math.Round(Height)}",
            value => TryParseWindowSize(value, out _, out _)
                ? null
                : LocalText("请输入类似 1280 x 720 的尺寸。", "請輸入類似 1280 x 720 的尺寸。", "Enter a size such as 1280 x 720."));
        if (raw == null || !TryParseWindowSize(raw, out double width, out double height)) return;
        SetLocalWindowSize(width, height);
    }

    private static bool TryParseWindowSize(string raw, out double width, out double height)
    {
        width = 0;
        height = 0;
        string normalized = raw.ToLowerInvariant().Replace('×', 'x').Replace('*', 'x');
        string[] parts = normalized.Split('x', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        return parts.Length == 2 &&
               double.TryParse(parts[0], out width) &&
               double.TryParse(parts[1], out height) &&
               width >= 120 &&
               height >= 80;
    }

    private void SetLocalWindowSize(double width, double height, bool fromZoomFallback = false)
    {
        if (IsFloatingPopover) return;
        if (_isFullscreen) ExitFullscreen();
        CancelZoomResizeFallback();
        var work = CurrentWorkAreaDip();
        width = Math.Clamp(width, MinWidth, Math.Max(MinWidth, work.Width - 24));
        height = Math.Clamp(height, MinHeight, Math.Max(MinHeight, work.Height - 24));
        _suppressResizeSync = true;
        _isApplyingProgrammaticSize = true;
        try
        {
            if (WindowState != WindowState.Normal)
                WindowState = WindowState.Normal;
            Width = width;
            Height = height;
            Left = fromZoomFallback ? Math.Clamp(Left, work.Left, Math.Max(work.Left, work.Right - width))
                : work.Left + Math.Max(0, (work.Width - width) / 2);
            Top = fromZoomFallback ? Math.Clamp(Top, work.Top, Math.Max(work.Top, work.Bottom - height))
                : work.Top + Math.Max(0, (work.Height - height) / 2);
        }
        finally
        {
            _isApplyingProgrammaticSize = false;
        }
        UpdateVideoImageSize();
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            _suppressResizeSync = false;
            UpdateVideoImageSize();
            if (!fromZoomFallback && _scaleMode == LocalScaleMode.Custom && CanResizeRemoteWindow)
                SendRemoteWindowSize(InteractiveSurface.RenderSize);
        });
    }

    private Rect CurrentWorkAreaDip()
    {
        var screen = _hwnd != IntPtr.Zero
            ? System.Windows.Forms.Screen.FromHandle(_hwnd)
            : System.Windows.Forms.Screen.PrimaryScreen;
        if (screen == null)
            return SystemParameters.WorkArea;
        double dpi = _hwnd != IntPtr.Zero
            ? Math.Max(1.0, Win32Interop.GetDpiScale(_hwnd))
            : Math.Max(1.0, VisualTreeHelper.GetDpi(this).DpiScaleX);
        var area = screen.WorkingArea;
        return new Rect(area.Left / dpi, area.Top / dpi, area.Width / dpi, area.Height / dpi);
    }

    private MenuItem BuildShortcutsMenu()
    {
        var menu = DisplayMenuItem(LocalText("普通快捷键", "一般快捷鍵", "Shortcuts"));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("全屏 / 还原", "全螢幕 / 還原", "Fullscreen / restore"), "F11", ToggleFullscreen));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("仅查看", "僅檢視", "View only"), "Ctrl+Shift+V", () => SetViewOnly(!_isViewOnly)));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("保存截图", "儲存截圖", "Save screenshot"), "Ctrl+Shift+S", SaveScreenshot));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("复制截图", "複製截圖", "Copy screenshot"), "Ctrl+Shift+C", CopyScreenshotToClipboard));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("原始缩放", "原始縮放", "Original zoom"), "Ctrl+Shift+0",
            () => SetScaleMode(LocalScaleMode.Original)));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("适应窗口", "符合視窗", "Fit to window"), "Ctrl+Shift+9",
            () => SetScaleMode(LocalScaleMode.Fit)));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("反向滚轮", "反向滾輪", "Reverse wheel"), "Ctrl+Shift+R",
            () => _reverseMouseWheel = !_reverseMouseWheel));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("交换左右键", "交換左右鍵", "Swap buttons"), "Ctrl+Shift+M",
            () => _swapMouseButtons = !_swapMouseButtons));
        menu.Items.Add(ShortcutMenuItem(
            LocalText("工具栏上 / 下", "工具列上 / 下", "Toolbar top / bottom"), "Ctrl+Shift+T",
            CycleToolbarPlacement));
        return menu;
    }

    private MenuItem BuildRemoteShortcutsMenu(RemotePeerSession session)
    {
        var menu = DisplayMenuItem(LocalText("远端快捷键", "遠端快捷鍵", "Remote shortcuts"));
        bool mac = session.RemoteIsMacOs;
        bool enabled = CanSendExplicitRemoteInput();

        void Add(string label, string gesture, uint keyCode, uint modifiers)
        {
            var item = ShortcutMenuItem(label, gesture, () => SendRemoteShortcut(keyCode, modifiers));
            item.IsEnabled = enabled;
            menu.Items.Add(item);
        }

        uint command = mac ? KeyCodeMapper.ModCmd : KeyCodeMapper.ModCtrl;
        Add(LocalText("复制", "複製", "Copy"), mac ? "⌘C" : "Ctrl+C", 8, command);
        Add(LocalText("粘贴", "貼上", "Paste"), mac ? "⌘V" : "Ctrl+V", 9, command);
        Add(LocalText("剪切", "剪下", "Cut"), mac ? "⌘X" : "Ctrl+X", 7, command);
        Add(LocalText("全选", "全選", "Select all"), mac ? "⌘A" : "Ctrl+A", 0, command);
        Add(LocalText("撤销", "復原", "Undo"), mac ? "⌘Z" : "Ctrl+Z", 6, command);
        if (mac)
            Add(LocalText("重做", "重做", "Redo"), "⇧⌘Z", 6, KeyCodeMapper.ModCmd | KeyCodeMapper.ModShift);
        else
            Add(LocalText("重做", "重做", "Redo"), "Ctrl+Y", 16, KeyCodeMapper.ModCtrl);
        menu.Items.Add(new Separator());
        if (mac)
        {
            Add(LocalText("关闭窗口", "關閉視窗", "Close window"), "⌘W", 13, KeyCodeMapper.ModCmd);
            Add(LocalText("切换应用", "切換應用程式", "Switch app"), "⌘Tab", 48, KeyCodeMapper.ModCmd);
            Add("Spotlight", "⌘Space", 49, KeyCodeMapper.ModCmd);
        }
        else
        {
            Add(LocalText("关闭窗口", "關閉視窗", "Close window"), "Alt+F4", 118, KeyCodeMapper.ModAlt);
            Add(LocalText("切换应用", "切換應用程式", "Switch app"), "Alt+Tab", 48, KeyCodeMapper.ModAlt);
            Add(LocalText("开始菜单", "開始功能表", "Start menu"), "Win", 55, 0);
        }
        Add("Esc", "Esc", 53, 0);
        return menu;
    }

    private void SendRemoteShortcut(uint keyCode, uint modifiers)
    {
        if (!CanSendExplicitRemoteInput()) return;
        if (keyCode == 9)
            OnBeforePasteShortcut?.Invoke();
        _bridge.SendKey(_currentWindowId, keyCode, isDown: true, isRepeat: false, modifiers: modifiers);
        _bridge.SendKey(_currentWindowId, keyCode, isDown: false, isRepeat: false, modifiers: modifiers);
    }

    private static MenuItem ShortcutMenuItem(string header, string gesture, Action action)
    {
        var item = DisplayMenuItem(header, action);
        item.InputGestureText = gesture;
        return item;
    }

    private MenuItem BuildToolbarPositionMenu()
    {
        var menu = DisplayMenuItem(LocalText("工具栏位置", "工具列位置", "Toolbar position"));
        foreach (var (edge, label) in new (ToolbarEdge, string)[]
        {
            (ToolbarEdge.Top, LocalText("顶部", "頂部", "Top")),
            (ToolbarEdge.Bottom, LocalText("底部", "底部", "Bottom")),
            (ToolbarEdge.Left, LocalText("左侧", "左側", "Left")),
            (ToolbarEdge.Right, LocalText("右侧", "右側", "Right")),
        })
        {
            menu.Items.Add(DisplayMenuItem(label, () => SetToolbarPlacement(edge), checkable: true, isChecked: _toolbarEdge == edge));
        }
        return menu;
    }

    private void CycleToolbarPlacement() => SetToolbarPlacement((ToolbarEdge)(((int)_toolbarEdge + 1) % 4));

    private void SetToolbarPlacement(ToolbarEdge edge)
    {
        _toolbarEdge = edge;
        ApplyToolbarPlacement();
    }

    private MenuItem BuildClipboardMenu(RemotePeerSession session)
    {
        var menu = DisplayMenuItem(LocalText("发送到远端", "傳送到遠端", "Send to remote"));
        menu.Items.Add(DisplayMenuItem(
            LocalText("剪贴板同步", "剪貼簿同步", "Clipboard sync"),
            () => session.ClipboardSyncEnabled = !session.ClipboardSyncEnabled,
            checkable: true,
            isChecked: session.ClipboardSyncEnabled,
            enabled: session.IsConnected));
        menu.Items.Add(new Separator());
        menu.Items.Add(DisplayMenuItem(
            LocalText("发送剪贴板文字", "傳送剪貼簿文字", "Send clipboard text"),
            SendClipboardTextToRemote,
            enabled: !_isViewOnly && session.IsConnected && _currentWindowId != 0));
        menu.Items.Add(DisplayMenuItem(
            LocalText("发送文件...", "傳送檔案...", "Send file..."),
            SendFileToRemote,
            enabled: !_isViewOnly && session.IsConnected && _currentWindowId != 0));
        return menu;
    }

    private MenuItem? BuildDisplayMenu(RemotePeerSession session)
    {
        var topology = session.DisplayTopology;
        if (topology?.Displays is not { Length: > 0 } displays ||
            topology.Capabilities is not { } capabilities ||
            (!capabilities.SelectDisplay && !capabilities.SetResolution))
            return null;

        var menu = DisplayMenuItem(LocalText("显示器", "顯示器", "Display"));
        const uint allDisplays = WindowsDisplayCatalog.AllDisplaysId;
        if (capabilities.SelectDisplay && displays.Count(display => display.Id != allDisplays) > 1)
        {
            menu.Items.Add(DisplayMenuItem(LocalText("所有显示器", "所有顯示器", "All displays"),
                () => _bridge.SelectDisplay(allDisplays), checkable: true,
                isChecked: topology.SelectedId == allDisplays, enabled: session.IsConnected && !_isViewOnly));
        }
        foreach (var display in displays)
        {
            if (display.Id == allDisplays) continue;
            bool canSelect = capabilities.SelectDisplay;
            bool canResolve = capabilities.SetResolution &&
                              (canSelect || display.Id == topology.SelectedId);
            if (!canSelect && !canResolve) continue;

            string displayName = string.IsNullOrWhiteSpace(display.Name) ? $"#{display.Id}" : display.Name;
            var displayItem = DisplayMenuItem($"{displayName} · {display.Width}×{display.Height}");
            if (canSelect)
            {
                displayItem.Items.Add(DisplayMenuItem(
                    LocalText("选择此显示器", "選擇此顯示器", "Select this display"),
                    () => _bridge.SelectDisplay(display.Id),
                    checkable: true,
                    isChecked: topology.SelectedId == display.Id,
                    enabled: session.IsConnected && !_isViewOnly));
            }
            if (canResolve && display.Modes is { Length: > 0 } modes)
            {
                var modesMenu = DisplayMenuItem(LocalText("分辨率", "解析度", "Resolution"));
                foreach (var mode in modes)
                {
                    string modeLabel = $"{mode.Width}×{mode.Height}";
                    if (mode.PixelWidth > 0 && mode.PixelHeight > 0 &&
                        (mode.PixelWidth != mode.Width || mode.PixelHeight != mode.Height))
                        modeLabel += $" · {mode.PixelWidth}×{mode.PixelHeight} px";
                    if (mode.HiDpi) modeLabel += " · HiDPI";
                    if (mode.RefreshHz > 0) modeLabel += $" · {mode.RefreshHz} Hz";
                    modesMenu.Items.Add(DisplayMenuItem(
                        modeLabel,
                        () => _bridge.SelectDisplay(display.Id, mode),
                        checkable: true,
                        isChecked: topology.SelectedId == display.Id &&
                                   display.Width == mode.Width && display.Height == mode.Height,
                        enabled: session.IsConnected && !_isViewOnly));
                }
                displayItem.Items.Add(modesMenu);
            }
            if (displayItem.Items.Count > 0)
                menu.Items.Add(displayItem);
        }
        return menu.Items.Count > 0 ? menu : null;
    }

    private void SetToolbarPinned(bool pinned)
    {
        _isToolbarPinned = pinned;
        if (IsFloatingPopover) return;
        if (pinned)
            HoverTitlebarPill.Visibility = Visibility.Visible;
        else if (!_isDisplayMenuOpen && !IsPointerNearToolbar(_lastMouseLocalPt))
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

    private static string LocalText(string zhHans, string zhHant, string en) => L10n.Current switch
    {
        ResolvedLanguage.ZhHans => zhHans,
        ResolvedLanguage.ZhHant => zhHant,
        _ => en,
    };

    private bool TryHandleLocalShortcut(Key key, System.Windows.Input.KeyEventArgs e)
    {
        if (!IsLocalShortcutGesture(key)) return false;
        _activeLocalShortcutKeys.Add(key);
        if (!e.IsRepeat)
        {
            switch (key)
            {
                case Key.V:
                    SetViewOnly(!_isViewOnly);
                    break;
                case Key.S:
                    SaveScreenshot();
                    break;
                case Key.C:
                    CopyScreenshotToClipboard();
                    break;
                case Key.D0:
                case Key.NumPad0:
                    SetScaleMode(LocalScaleMode.Original);
                    break;
                case Key.D9:
                case Key.NumPad9:
                    SetScaleMode(LocalScaleMode.Fit);
                    break;
                case Key.R:
                    _reverseMouseWheel = !_reverseMouseWheel;
                    break;
                case Key.M:
                    _swapMouseButtons = !_swapMouseButtons;
                    break;
                case Key.T:
                    CycleToolbarPlacement();
                    break;
            }
        }
        e.Handled = true;
        return true;
    }

    private static bool IsLocalShortcutGesture(Key key)
    {
        if (key is not (Key.V or Key.S or Key.C or Key.D0 or Key.NumPad0 or Key.D9 or Key.NumPad9 or Key.R or Key.M or Key.T))
            return false;
        var mods = Keyboard.Modifiers;
        return mods.HasFlag(ModifierKeys.Control) &&
               mods.HasFlag(ModifierKeys.Shift) &&
               !mods.HasFlag(ModifierKeys.Alt);
    }

    private void SetViewOnly(bool enabled)
    {
        if (_isViewOnly == enabled) return;
        if (enabled)
        {
            ReleaseForwardedRemoteInput();
            HideImePreedit();
        }
        _isViewOnly = enabled;
        ImeInputBox.IsReadOnly = enabled;
        InputMethod.SetIsInputMethodEnabled(ImeInputBox, !enabled);
        ViewOnlyBorder.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
        if (enabled)
            FileDropOverlay.Visibility = Visibility.Collapsed;
        InteractiveSurface.Cursor = enabled ? System.Windows.Input.Cursors.Arrow : _remoteCursor;
        if (!enabled)
            RestoreImeFocus();
    }

    private void ReleaseForwardedRemoteInput()
    {
        _isImeComposing = false;
        HideImePreedit();
        if (_currentWindowId != 0)
        {
            var local = _lastMouseLocalPt;
            foreach (var button in _forwardedMouseButtons.Keys.ToArray())
                ReleaseForwardedMouseButton(button, local, 1);
            ReleaseForwardedKeys();
            if (!_didStartLocalDragOut && _hoveredWindowId != 0)
                _bridge.SendMouse(_hoveredWindowId, 0, 0, type: 4, modifiers: 0);
            _hoveredWindowId = 0;
        }
        _forwardedMouseButtons.Clear();
        _isLeftMouseDown = false;
        if (InteractiveSurface.IsMouseCaptured)
            InteractiveSurface.ReleaseMouseCapture();
    }

    private void ReleaseForwardedKeys(uint? windowId = null)
    {
        foreach (var (key, targetId) in _pressedRemoteKeys.ToArray())
        {
            if (windowId.HasValue && targetId != windowId.Value) continue;
            _bridge.SendKey(targetId, key, isDown: false, isRepeat: false, modifiers: 0);
            _pressedRemoteKeys.Remove(key);
        }
    }

    private BitmapSource? CaptureCurrentFrame()
    {
        var bitmap = Renderer.CurrentBitmap;
        if (bitmap == null) return null;
        int width = bitmap.PixelWidth;
        int height = bitmap.PixelHeight;
        int stride = width * 4;
        var pixels = new byte[stride * height];
        bitmap.CopyPixels(pixels, stride, 0);
        var snapshot = BitmapSource.Create(
            width, height, bitmap.DpiX, bitmap.DpiY, PixelFormats.Bgra32, null, pixels, stride);
        snapshot.Freeze();
        return snapshot;
    }

    private void CopyScreenshotToClipboard()
    {
        var snapshot = CaptureCurrentFrame();
        if (snapshot == null)
        {
            _onDebugLog?.Invoke(LocalText("暂无可复制的远端画面。", "暫無可複製的遠端畫面。", "No remote frame is available to copy."));
            return;
        }
        try
        {
            System.Windows.Clipboard.SetImage(snapshot);
            _onDebugLog?.Invoke(LocalText("截图已复制到剪贴板。", "截圖已複製到剪貼簿。", "Screenshot copied to clipboard."));
        }
        catch (Exception ex)
        {
            _onDebugLog?.Invoke(LocalText($"复制截图失败：{ex.Message}", $"複製截圖失敗：{ex.Message}", $"Failed to copy screenshot: {ex.Message}"));
            MessageBox.Show(
                this,
                LocalText($"复制截图失败：{ex.Message}", $"複製截圖失敗：{ex.Message}", $"Failed to copy screenshot: {ex.Message}"),
                LocalText("复制截图", "複製截圖", "Copy screenshot"),
                MessageBoxButton.OK,
                MessageBoxImage.Error);
        }
    }

    private void SaveScreenshot()
    {
        var snapshot = CaptureCurrentFrame();
        if (snapshot == null)
        {
            _onDebugLog?.Invoke(LocalText("暂无可保存的远端画面。", "暫無可儲存的遠端畫面。", "No remote frame is available to save."));
            return;
        }

        string invalid = new(Path.GetInvalidFileNameChars());
        string stem = new string((Title ?? "OpenUU")
            .Select(ch => invalid.Contains(ch) ? '_' : ch)
            .ToArray()).Trim();
        if (string.IsNullOrWhiteSpace(stem))
            stem = "OpenUU";
        var dialog = new SaveFileDialog
        {
            Title = LocalText("保存远端截图", "儲存遠端截圖", "Save remote screenshot"),
            Filter = "PNG (*.png)|*.png",
            DefaultExt = ".png",
            AddExtension = true,
            FileName = $"{stem}-{DateTime.Now:yyyyMMdd-HHmmss}.png",
        };
        if (dialog.ShowDialog(this) != true) return;

        try
        {
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(snapshot));
            using var stream = File.Create(dialog.FileName);
            encoder.Save(stream);
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                this,
                LocalText($"保存截图失败：{ex.Message}", $"儲存截圖失敗：{ex.Message}", $"Failed to save screenshot: {ex.Message}"),
                LocalText("保存截图", "儲存截圖", "Save screenshot"),
                MessageBoxButton.OK,
                MessageBoxImage.Error);
        }
    }

    private void SendClipboardTextToRemote()
    {
        if (!CanSendExplicitRemoteInput()) return;
        string text;
        try
        {
            if (!System.Windows.Clipboard.ContainsText())
            {
                _onDebugLog?.Invoke(LocalText("本机剪贴板没有文字。", "本機剪貼簿沒有文字。", "Local clipboard has no text."));
                return;
            }
            text = System.Windows.Clipboard.GetText();
        }
        catch (Exception ex)
        {
            _onDebugLog?.Invoke(LocalText($"读取剪贴板失败：{ex.Message}", $"讀取剪貼簿失敗：{ex.Message}", $"Failed to read clipboard: {ex.Message}"));
            return;
        }
        if (string.IsNullOrEmpty(text)) return;
        _bridge.SendTextCommit(_currentWindowId, text);
    }

    private void SendFileToRemote()
    {
        if (!CanSendExplicitRemoteInput()) return;
        var dialog = new OpenFileDialog
        {
            Title = LocalText("选择要发送的文件（可多选）", "選擇要傳送的檔案（可多選）", "Choose files to send"),
            CheckFileExists = true,
            Multiselect = true,
        };
        if (dialog.ShowDialog(this) != true) return;

        const long maxBytes = 512L * 1024 * 1024;
        float centerX = (float)Math.Max(1.0, RemoteLogicalSize.Width / 2.0);
        float centerY = (float)Math.Max(1.0, RemoteLogicalSize.Height / 2.0);
        var rejected = new List<string>();
        int sent = 0;
        foreach (string path in dialog.FileNames)
        {
            FileInfo file;
            try
            {
                file = new FileInfo(path);
                if (!file.Exists || file.Length <= 0 || file.Length > maxBytes)
                {
                    rejected.Add(file.Name);
                    continue;
                }
            }
            catch
            {
                rejected.Add(Path.GetFileName(path));
                continue;
            }
            _bridge.SendFileBlob(_currentWindowId, centerX, centerY, file.FullName);
            sent++;
        }

        if (rejected.Count > 0)
        {
            string names = string.Join("\n", rejected.Take(8));
            if (rejected.Count > 8)
                names += $"\n... (+{rejected.Count - 8})";
            MessageBox.Show(
                this,
                LocalText(
                    $"以下文件未发送：\n{names}\n\n每个文件必须存在且不超过 512 MiB。",
                    $"以下檔案未傳送：\n{names}\n\n每個檔案必須存在且不超過 512 MiB。",
                    $"These files were not sent:\n{names}\n\nEach file must exist and be at most 512 MiB."),
                LocalText("发送文件", "傳送檔案", "Send files"),
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }
        if (sent > 0)
            _onDebugLog?.Invoke(LocalText($"已发送 {sent} 个文件。", $"已傳送 {sent} 個檔案。", $"Sent {sent} files."));
    }

    private bool CanSendExplicitRemoteInput()
    {
        if (_isViewOnly || _currentWindowId == 0 || Session?.IsConnected != true)
            return false;
        return true;
    }

    private string? PromptForText(
        string title,
        string label,
        string initial,
        Func<string, string?> validate)
    {
        var dialog = new Window
        {
            Title = title,
            Owner = IsVisible ? this : null,
            WindowStartupLocation = IsVisible ? WindowStartupLocation.CenterOwner : WindowStartupLocation.CenterScreen,
            WindowStyle = WindowStyle.ToolWindow,
            ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.WidthAndHeight,
            ShowInTaskbar = false,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(24, 24, 27)),
        };
        var root = new StackPanel { Margin = new Thickness(18), Width = 340 };
        root.Children.Add(new TextBlock
        {
            Text = label,
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(228, 228, 231)),
            FontSize = 12,
            Margin = new Thickness(0, 0, 0, 8),
        });
        var input = new TextBox
        {
            Text = initial,
            Padding = new Thickness(7, 5, 7, 5),
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(39, 39, 42)),
            Foreground = System.Windows.Media.Brushes.White,
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(82, 82, 91)),
            FontSize = 12,
        };
        var error = new TextBlock
        {
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(248, 113, 113)),
            FontSize = 11,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 6, 0, 0),
            Visibility = Visibility.Collapsed,
        };
        var buttons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right,
            Margin = new Thickness(0, 12, 0, 0),
        };
        var ok = new Button
        {
            Content = LocalText("确定", "確定", "OK"),
            IsDefault = true,
            MinWidth = 76,
            Margin = new Thickness(0, 0, 8, 0),
            Padding = new Thickness(10, 4, 10, 4),
        };
        var cancel = new Button
        {
            Content = LocalText("取消", "取消", "Cancel"),
            IsCancel = true,
            MinWidth = 76,
            Padding = new Thickness(10, 4, 10, 4),
        };
        ok.Click += (_, _) =>
        {
            string? problem = validate(input.Text.Trim());
            if (problem != null)
            {
                error.Text = problem;
                error.Visibility = Visibility.Visible;
                return;
            }
            dialog.DialogResult = true;
        };
        buttons.Children.Add(ok);
        buttons.Children.Add(cancel);
        root.Children.Add(input);
        root.Children.Add(error);
        root.Children.Add(buttons);
        dialog.Content = root;
        dialog.Loaded += (_, _) =>
        {
            input.Focus();
            input.SelectAll();
        };
        return dialog.ShowDialog() == true ? input.Text.Trim() : null;
    }

    private void HoverTitlebarPill_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton == MouseButton.Left && !_isFullscreen)
        {
            try { DragMove(); } catch { }
        }
        RestoreImeFocus();
    }

    private void CloseRemoteBtn_Click(object sender, RoutedEventArgs e)
    {
        RestoreImeFocus();
        if (_isViewOnly || _currentWindowId == 0 || RemotePeerSession.IsDesktopWindowId(_currentWindowId))
            return;
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: true, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: false, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
    }

    public void SetAudioMuted(bool muted)
    {
        _isAudioMuted = muted;
        AudioWaves.Visibility = muted ? Visibility.Collapsed : Visibility.Visible;
        AudioMuteMark.Visibility = muted ? Visibility.Visible : Visibility.Collapsed;
        MuteAudioBtn.Foreground = muted
            ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184))
            : new SolidColorBrush(System.Windows.Media.Color.FromRgb(74, 222, 128));
        MuteAudioBtn.ToolTip = muted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
    }

    private void MuteAudioBtn_Click(object sender, RoutedEventArgs e)
    {
        OnToggleAudioMute?.Invoke();
        RestoreImeFocus();
    }

    private async void ToggleRecording()
    {
        if (_recorder?.IsRecording == true)
        {
            await StopRecordingAsync();
            return;
        }
        if (Session is not { IsConnected: true } session) return;

        var dialog = new SaveFileDialog
        {
            Filter = "MP4 video (*.mp4)|*.mp4",
            DefaultExt = ".mp4",
            AddExtension = true,
            FileName = $"OpenUU-{DateTime.Now:yyyyMMdd-HHmmss}.mp4",
            Title = LocalText("保存会话录像", "儲存工作階段錄影", "Save session recording"),
        };
        if (dialog.ShowDialog(this) != true) return;

        var recorder = new SessionRecorder();
        recorder.Status += message => Dispatcher.BeginInvoke(() => _onDebugLog?.Invoke(message));
        if (!recorder.Start(dialog.FileName))
        {
            recorder.Dispose();
            MessageBox.Show(this,
                LocalText("录像需要 Windows Media Foundation 编码器。",
                          "錄影需要 Windows Media Foundation 編碼器。",
                          "Recording requires a Windows Media Foundation encoder."),
                LocalText("无法开始录像", "無法開始錄影", "Cannot start recording"),
                MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }

        _recorder = recorder;
        session.AudioPlayer.SetRecordingAudioTap(true);
        session.AudioPlayer.OnPcm16Decoded += OnRecordPcm16;
    }

    private void OnRecordPcm16(short[] samples, int sampleCount, int sampleRate, int channels)
    {
        _recorder?.WriteAudio(samples, sampleCount, sampleRate, channels);
    }

    private async Task StopRecordingAsync()
    {
        var recorder = _recorder;
        if (recorder == null) return;
        _recorder = null;
        DetachRecordingAudioTap();
        await recorder.StopAsync();
        recorder.Dispose();
    }

    private void StopRecordingBlocking()
    {
        var recorder = _recorder;
        if (recorder == null) return;
        _recorder = null;
        DetachRecordingAudioTap();
        recorder.Stop();
        recorder.Dispose();
    }

    private void DetachRecordingAudioTap()
    {
        if (Session?.AudioPlayer is not { } audio) return;
        audio.OnPcm16Decoded -= OnRecordPcm16;
        audio.SetRecordingAudioTap(false);
    }

    private void CloseStreamBtn_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }
}
