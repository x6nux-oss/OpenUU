using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Media;

namespace OpenUU.Client;

using OpenUU.Host;
using OpenUU.Shared;

public enum RemoteSessionPhase
{
    Idle,
    Connecting,
    Connected,
    Error
}

public enum ClientStreamQualityMode : uint
{
    Auto = 0,
    Standard = 4,
    Hd = 3,
    SuperHd = 2,
    BluRay = 1,
    Original = 5
}

public static class ClientStreamQualityModeExtensions
{
    public static string GetLabel(this ClientStreamQualityMode quality) => quality switch
    {
        ClientStreamQualityMode.Auto => L10n.T("quality.auto"),
        ClientStreamQualityMode.Standard => L10n.T("quality.standard"),
        ClientStreamQualityMode.Hd => L10n.T("quality.hd"),
        ClientStreamQualityMode.SuperHd => L10n.T("quality.super_hd"),
        ClientStreamQualityMode.BluRay => L10n.T("quality.blu_ray"),
        ClientStreamQualityMode.Original => L10n.T("quality.original"),
        _ => quality.ToString()
    };
}

/// <summary>
/// Independent remote Host session allowing a single Windows OpenUU Client to simultaneously connect to
/// and control MULTIPLE remote Macs and/or Windows PCs side-by-side without window ID or Taskbar collisions!
/// </summary>
public sealed class RemotePeerSession : ObservableBase, IDisposable
{
    internal static bool IsDesktopWindowId(uint id) =>
        id == MultiWindowCaptureManager.FullDesktopWindowId || id is >= 0x7E00_0000 and <= 0x7EFF_FFFF;
    public string Id { get; }
    public int SessionIndex { get; }
    public OpenUUBridge Bridge { get; }
    public FastVideoRouter VideoRouter { get; } = new();
    public Func<string, WindowScalePreference?>? LoadWindowScale { get; set; }
    public Action<string, WindowScalePreference>? SaveWindowScale { get; set; }
    public AudioStreamPlayer AudioPlayer { get; } = new();

    private string _alias;
    public string Alias
    {
        get => _alias;
        set => SetField(ref _alias, value);
    }

    private string _target;
    public string Target
    {
        get => _target;
        set => SetField(ref _target, value);
    }

    private ushort _port;
    public ushort Port
    {
        get => _port;
        set => SetField(ref _port, value);
    }

    private RemoteSessionPhase _phase = RemoteSessionPhase.Idle;
    public RemoteSessionPhase Phase
    {
        get => _phase;
        private set
        {
            if (SetField(ref _phase, value))
            {
                OnPropertyChanged(nameof(IsConnected));
                OnPropertyChanged(nameof(IsConnecting));
                OnPropertyChanged(nameof(IsError));
            }
        }
    }

    public bool IsConnected => Phase == RemoteSessionPhase.Connected;
    public bool IsConnecting => Phase == RemoteSessionPhase.Connecting;
    public bool IsError => Phase == RemoteSessionPhase.Error;
    public int ConnectionGeneration { get; private set; }
    public DateTime? ConnectingStartedAtUtc { get; private set; }
    public int ElapsedConnectingSeconds => ConnectingStartedAtUtc.HasValue
        ? Math.Max(0, (int)(DateTime.UtcNow - ConnectingStartedAtUtc.Value).TotalSeconds)
        : 0;

    private string _errorMessage = "";
    public string ErrorMessage
    {
        get => _errorMessage;
        private set => SetField(ref _errorMessage, value);
    }

    private string _linkBadge = "";
    public string LinkBadge
    {
        get => _linkBadge;
        private set => SetField(ref _linkBadge, value);
    }

    private string _statusMessage = L10n.T("sess.disconnected");
    private StreamNetworkTier? _lastLinkTier;
    private uint _lastLinkRttMs;
    private volatile bool _hevcWarnLoggedThisSession;
    private volatile bool _videoFeedbackEnabled;
    private volatile bool _disposed;
    private bool _hevcDecoderUnsupported;
    private readonly HashSet<byte> _unsupportedSoftwareCodecs = new();
    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetField(ref _statusMessage, value);
    }

    private string _remoteHostName = "";
    public string RemoteHostName
    {
        get => _remoteHostName;
        private set => SetField(ref _remoteHostName, value);
    }

    private int _openWindowCount;
    public int OpenWindowCount
    {
        get => _openWindowCount;
        private set => SetField(ref _openWindowCount, value);
    }

    public bool AutoOpenFullDesktopOnConnect { get; set; }
    public bool ClipboardSyncEnabled { get; set; } = true;
    public RemoteDisplayTopology? DisplayTopology { get; private set; }
    private uint _desktopCapabilities;
    private uint _desktopActionState;
    private DesktopSessionChat? _desktopChat;
    private readonly DesktopVoiceSession _desktopVoice = new();
    private string? _switchOfferNonce;
    public Func<DesktopSwitchOffer?>? MakeSwitchOffer { get; set; }
    public Action? OnSwitchSidesConnected { get; set; }

    public bool CanRunDesktopAction(DesktopSessionAction action) =>
        IsConnected && (_desktopCapabilities & DesktopSessionChat.Capability(action)) != 0;

    public bool IsDesktopActionEnabled(DesktopSessionAction action) =>
        action == DesktopSessionAction.Voice ? _desktopVoice.Engaged :
            (_desktopActionState & DesktopSessionChat.Capability(action)) != 0;

    public void RunDesktopAction(DesktopSessionAction action)
    {
        if (!CanRunDesktopAction(action)) return;
        if (action == DesktopSessionAction.Chat) GetDesktopChat().Show();
        else if (action == DesktopSessionAction.Voice) _desktopVoice.Toggle(Bridge);
        else if (action == DesktopSessionAction.SwitchSides)
        {
            if (MakeSwitchOffer?.Invoke() is { } offer && Bridge.SendDesktopAction(action,
                text: System.Text.Json.JsonSerializer.Serialize(offer))) _switchOfferNonce = offer.Nonce;
        }
        else Bridge.SendDesktopAction(action, enabled: !IsDesktopActionEnabled(action));
    }

    private DesktopSessionChat GetDesktopChat() => _desktopChat ??= new DesktopSessionChat(
        text => IsConnected && Bridge.SendDesktopAction(DesktopSessionAction.Chat, text: text));

    private void HandleDesktopAction(ControlEventMessage evt)
    {
        if (!IsConnected || evt.ActionKind is not { } action) return;
        switch (action)
        {
            case DesktopSessionAction.Capabilities:
                _desktopCapabilities = evt.ActionCapabilities ?? 0;
                break;
            case DesktopSessionAction.Chat when !string.IsNullOrEmpty(evt.ActionText):
                GetDesktopChat().Receive(evt.ActionText);
                break;
            case DesktopSessionAction.Voice:
            case DesktopSessionAction.VoiceResponse:
                _desktopVoice.Handle(action, evt.ActionEnabled == true, Bridge);
                break;
            case DesktopSessionAction.SwitchSidesComplete when _switchOfferNonce != null && _switchOfferNonce == evt.ActionText:
                _switchOfferNonce = null;
                if (evt.ActionEnabled == true) Disconnect();
                break;
            case DesktopSessionAction.LockOnDisconnect:
            case DesktopSessionAction.VirtualDisplay:
            case DesktopSessionAction.BlockLocalInput:
            case DesktopSessionAction.Privacy:
                uint mask = DesktopSessionChat.Capability(action);
                if (evt.ActionEnabled == true) _desktopActionState |= mask;
                else _desktopActionState &= ~mask;
                break;
            case DesktopSessionAction.Result when !string.IsNullOrEmpty(evt.ActionText):
                OnStatusLog?.Invoke(evt.ActionText);
                break;
        }
    }

    private ClientStreamQualityMode _streamQuality = ClientStreamQualityMode.Auto;
    public ClientStreamQualityMode StreamQuality
    {
        get => _streamQuality;
        set
        {
            if (!SetField(ref _streamQuality, value)) return;
            foreach (var win in _proxyWindows.Values)
                win.RefreshSessionToolbar();
            if (!IsConnected) return;
            SendVideoPreferences();
        }
    }

    private bool _prefersChroma444;
    public bool PrefersChroma444 => _prefersChroma444;
    public bool SupportsVp9 => SupportsSoftwareCodec(4);
    public bool SupportsSoftwareCodec(byte codec) => !_unsupportedSoftwareCodecs.Contains(codec) && SoftwareVideoCodecs.IsAvailable(codec);
    public bool RemoteSupportsSoftwareCodec(byte codec) => (_desktopCapabilities & SoftwareVideoCodecs.Capability(codec)) != 0;
    public bool SupportsHevc => !_hevcDecoderUnsupported;
    public uint PreferredCodec { get; private set; }

    public void SetPreferredCodec(uint codec)
    {
        if (codec is not (0 or 1 or 2 or 3 or 4 or 5) || (codec == 2 && !SupportsHevc) ||
            SoftwareVideoCodecs.IsSoftware((byte)codec) && (!SupportsSoftwareCodec((byte)codec) || !RemoteSupportsSoftwareCodec((byte)codec))) return;
        PreferredCodec = codec;
        if (IsConnected) SendVideoPreferences();
    }

    public void SetPrefersChroma444(bool enabled)
    {
        if (_prefersChroma444 == enabled) return;
        _prefersChroma444 = enabled;
        OnPropertyChanged(nameof(PrefersChroma444));
        foreach (var win in _proxyWindows.Values)
            win.RefreshSessionToolbar();
        if (IsConnected)
            SendVideoPreferences();
    }

    private bool _remoteIsMacOs = true;
    public bool RemoteIsMacOs => _remoteIsMacOs;
    public bool RemoteSupportsVp9 => (_desktopCapabilities & DesktopSessionChat.Vp9Capability) != 0;
    private bool _mapCtrlToMacCommandPref = true;
    public bool MapCtrlToMacCommandPref
    {
        get => _mapCtrlToMacCommandPref;
        set
        {
            _mapCtrlToMacCommandPref = value;
            SyncCtrlMappingOnWindows();
        }
    }

    private bool _showDebugHud;
    public event Action<bool>? DebugHudVisibilityChanged;
    public bool ShowDebugHud
    {
        get => _showDebugHud;
        set
        {
            _showDebugHud = value;
            foreach (var win in _proxyWindows.Values)
            {
                win.SetDebugHudVisible(value);
                win.RefreshSessionToolbar();
            }
            DebugHudVisibilityChanged?.Invoke(value);
        }
    }

    private DebugHudPosition _debugHudPlacement = DebugHudPosition.BottomLeft;
    public event Action<DebugHudPosition>? DebugHudPositionChanged;
    public DebugHudPosition DebugHudPlacement
    {
        get => _debugHudPlacement;
        set
        {
            _debugHudPlacement = value;
            foreach (var win in _proxyWindows.Values)
            {
                win.SetDebugHudPlacement(value);
                win.RefreshSessionToolbar();
            }
            DebugHudPositionChanged?.Invoke(value);
        }
    }

    private bool _isAudioMuted;
    public bool IsAudioMuted
    {
        get => _isAudioMuted;
        set
        {
            if (SetField(ref _isAudioMuted, value))
            {
                AudioPlayer.SetMuted(value);
                foreach (var win in _proxyWindows.Values)
                    win.SetAudioMuted(value);
                if (IsConnected)
                    Bridge.SendAudioControl(enabled: !value, muteHost: _muteHostSpeakers);
                OnStateMutated?.Invoke();
            }
        }
    }

    private bool _muteHostSpeakers = true;
    public bool MuteHostSpeakers
    {
        get => _muteHostSpeakers;
        set
        {
            if (SetField(ref _muteHostSpeakers, value))
            {
                if (IsConnected)
                    Bridge.SendAudioControl(enabled: !_isAudioMuted, muteHost: value);
                OnStateMutated?.Invoke();
            }
        }
    }

    public ObservableCollection<RemoteAppSummary> RemoteApps { get; } = new();

    private readonly Dictionary<uint, ProxyWindow> _proxyWindows = new();
    private readonly Dictionary<uint, ProxyWindow> _embeddedPopoverOwners = new();
    private readonly Dictionary<uint, (ushort Width, ushort Height)> _latestWindowFrames = new();
    private readonly Dictionary<uint, WindowTopologyItem> _knownWindows = new();
    private readonly HashSet<uint> _locallyClosedWindows = new();
    private readonly Dictionary<string, ImageSource> _compositedIcons = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, string> _latestBadges = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _openedBundleIds = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<uint, string> _windowToBundleId = new();
    private string? _lastOpenedBundleId;

    // AppState callbacks
    public Action? OnStateMutated { get; set; }
    public Action<RemotePeerSession, string, string>? OnConnected { get; set; }
    public Action<string>? OnStatusLog { get; set; }
    public Action<string, int, string?, string?, string?>? OnRemoteClipboard { get; set; }
    public Action<string>? OnRemoteClipboardFile { get; set; }
    public Action? OnBeforePasteShortcut { get; set; }
    public Action<RemotePeerSession, string, string, string, string, string, ImageSource?>? OnPresentNotification { get; set; }

    public RemotePeerSession(
        string id,
        int sessionIndex,
        string alias,
        string target,
        ushort port = 39481,
        WanConfigModel? wanConfig = null,
        string? configDir = null
    )
    {
        Id = id;
        SessionIndex = sessionIndex;
        _alias = alias;
        _target = target;
        _port = port;
        Bridge = new OpenUUBridge(configDir: configDir);
        if (wanConfig != null)
            Bridge.SetWanConfig(wanConfig);

        SetupCallbacks();
    }

    public string CompositeKey(string subKey) => $"{Id}::{subKey}";

    public void RefreshLocalizedState()
    {
        if (Phase == RemoteSessionPhase.Idle)
            StatusMessage = L10n.T("sess.disconnected");
        if (_lastLinkTier is { } tier && IsConnected)
            LinkBadge = _lastLinkRttMs > 0 ? $"{tier.GetLabel()} · {_lastLinkRttMs}ms" : tier.GetLabel();
        else if (IsConnecting)
            LinkBadge = L10n.T("sess.handshaking");
        foreach (var pw in _proxyWindows.Values)
            pw.RefreshLocalizedUi();
    }

    private void SetupCallbacks()
    {
        // Warm up one-time HEVC decoder capability probe in background so `connected to host` has zero stall.
        _ = Task.Run(() => VideoDisplayRenderer.ProbeHevcDecoderSupported());

        VideoRouter.OnHevcUnsupported = windowId =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (IsConnected)
                {
                    _hevcDecoderUnsupported = true;
                    SendVideoPreferences();
                    if (windowId != 0)
                        Bridge.RequestKeyframe(windowId);
                }
                if (!_hevcWarnLoggedThisSession)
                {
                    _hevcWarnLoggedThisSession = true;
                    OnStatusLog?.Invoke($"[{Alias}] {L10n.T("video.hevc_missing")}");
                }
                if (windowId != 0 && _proxyWindows.TryGetValue(windowId, out var pw))
                {
                    pw.ShowHevcUnsupportedNotice();
                }
                else
                {
                    foreach (var win in _proxyWindows.Values)
                        win.ShowHevcUnsupportedNotice();
                }
            });
        };

        VideoRouter.OnSoftwareCodecUnsupported = (windowId, codec) =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (_disposed || !IsConnected || !_unsupportedSoftwareCodecs.Add(codec)) return;
                if (PreferredCodec == codec) PreferredCodec = 0;
                SendVideoPreferences();
                if (windowId != 0)
                    Bridge.RequestKeyframe(windowId);
                OnStatusLog?.Invoke($"[{Alias}] {SoftwareVideoCodecs.Name(codec)} decode failed; switched to a compatible codec");
                OnPropertyChanged(nameof(SupportsVp9));
                OnStateMutated?.Invoke();
                foreach (var win in _proxyWindows.Values)
                    win.RefreshSessionToolbar();
            });
        };

        VideoRouter.OnVideoFeedback = (windowId, feedback) =>
        {
            if (_videoFeedbackEnabled && !_disposed && IsConnected)
                Bridge.SendVideoFeedback(windowId, feedback);
        };

        Bridge.OnStatus = msg =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                string localizedMsg = L10n.TranslateCoreMessage(msg);
                StatusMessage = localizedMsg;
                OnStatusLog?.Invoke($"[{Alias}] {localizedMsg}");
                OpenUULogger.Shared.Info("CLIENT", $"[{Alias}] {msg}");

                if (msg.StartsWith("connected to host:", StringComparison.OrdinalIgnoreCase))
                {
                    string rawName = msg["connected to host:".Length..]
                        .Split(" (", StringSplitOptions.None)[0]
                        .Trim();
                    if (string.IsNullOrEmpty(rawName)) rawName = Alias;
                    RemoteHostName = rawName;
                    ConnectingStartedAtUtc = null;
                    ErrorMessage = "";
                    _hevcWarnLoggedThisSession = false;
                    _videoFeedbackEnabled = true;
                    Phase = RemoteSessionPhase.Connected;
                    AudioPlayer.SetMuted(_isAudioMuted);
                    Bridge.SendAudioControl(enabled: !_isAudioMuted, muteHost: _muteHostSpeakers);
                    // Always send a real Auto preference so a reused Host session cannot keep stale quality.
                    _hevcDecoderUnsupported = !VideoDisplayRenderer.ProbeHevcDecoderSupported();
                    SendVideoPreferences();
                    if (_hevcDecoderUnsupported)
                    {
                        OpenUULogger.Shared.Info("VIDEO", $"[{Alias}] HEVC decoder unavailable; requested H.264 stream from host");
                    }
                    Bridge.RequestAppList();
                    Bridge.RequestDisplayList();
                    Bridge.SendDesktopAction(DesktopSessionAction.Query);

                    string remoteDevId = Bridge.GetIdentitySnapshot()?.TrustedPeers.FirstOrDefault()?.DeviceId ?? "";
                    OnConnected?.Invoke(this, rawName, remoteDevId);
                    OnSwitchSidesConnected?.Invoke();
                    OnSwitchSidesConnected = null;

                    if (AutoOpenFullDesktopOnConnect)
                    {
                        AutoOpenFullDesktopOnConnect = false;
                        OpenFullDesktop();
                    }
                }
                else if (msg.StartsWith("connect failed:", StringComparison.OrdinalIgnoreCase))
                {
                    string reason = L10n.TranslateCoreMessage(msg["connect failed:".Length..].Trim());
                    CleanupSessionWindows();
                    ConnectingStartedAtUtc = null;
                    ErrorMessage = reason;
                    Phase = RemoteSessionPhase.Error;
                    OnStateMutated?.Invoke();
                }
                else if (msg.Contains("disconnected", StringComparison.OrdinalIgnoreCase))
                {
                    CleanupSessionWindows();
                    ConnectingStartedAtUtc = null;
                    _lastLinkTier = null;
                    _lastLinkRttMs = 0;
                    Phase = RemoteSessionPhase.Idle;
                    StreamQuality = ClientStreamQualityMode.Auto;
                    OnStateMutated?.Invoke();
                }
                else if (IsConnecting)
                {
                    OnStateMutated?.Invoke();
                }
            });
        };

        Bridge.OnControlEvent = evt =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                switch (evt.Type)
                {
                    case "link_quality":
                    {
                        var tier = StreamNetworkTierExtensions.Parse(evt.LinkMode);
                        uint rtt = evt.RttMs ?? 0;
                        _lastLinkTier = tier;
                        _lastLinkRttMs = rtt;
                        VideoRouter.SetWanJitterMode(tier != StreamNetworkTier.Lan);
                        LinkBadge = rtt > 0 ? $"{tier.GetLabel()} · {rtt}ms" : tier.GetLabel();
                        OnStateMutated?.Invoke();
                        break;
                    }
                    case "cursor":
                    {
                        if (!string.IsNullOrEmpty(evt.Kind))
                        {
                            foreach (var win in _proxyWindows.Values)
                                win.ApplyRemoteCursor(evt.Kind);
                        }
                        break;
                    }
                    case "text_caret":
                    {
                        if (evt.WindowId is { } windowId && _proxyWindows.TryGetValue(windowId, out var proxy))
                        {
                            System.Windows.Rect? caret = null;
                            if (evt.Visible == true && evt.X is { } x && evt.Y is { } y &&
                                evt.Width is { } width && evt.Height is { } height &&
                                float.IsFinite(x) && float.IsFinite(y) && float.IsFinite(width) && float.IsFinite(height) &&
                                width >= 0 && height > 0)
                                caret = new System.Windows.Rect(x, y, width, height);
                            proxy.UpdateTextCaret(caret);
                        }
                        break;
                    }
                    case "window_topology":
                    {
                        if (evt.Windows != null)
                        {
                            OpenUULogger.Shared.Debug("TOPO", $"window_topology count={evt.Windows.Count} ids=[{string.Join(",", evt.Windows.Select(w => w.WindowId))}]");
                            ReconcileRemoteWindows(evt.Windows);
                        }
                        break;
                    }
                    case "display_topology":
                        DisplayTopology = evt.DisplayTopology;
                        break;
                    case "desktop_action":
                        HandleDesktopAction(evt);
                        break;
                    case "display_selection_result":
                        if (evt.DisplaySelectionResult is { Ok: false, Error: { Length: > 0 } error })
                            OnStatusLog?.Invoke(error);
                        Bridge.RequestDisplayList();
                        break;
                    case "list_apps_resp":
                    {
                        if (evt.Apps != null)
                        {
                            OpenUULogger.Shared.Info("CLIENT", $"list_apps_resp count={evt.Apps.Count}");
                            // Auto-detect whether remote Host is Windows (win.app.*) vs macOS (com.*)
                            bool anyWindowsApp = evt.Apps.Any(a => a.BundleId.StartsWith("win.app.", StringComparison.OrdinalIgnoreCase));
                            _remoteIsMacOs = !anyWindowsApp;
                            OnPropertyChanged(nameof(RemoteIsMacOs));
                            SyncCtrlMappingOnWindows();

                            RemoteApps.Clear();
                            foreach (var app in evt.Apps)
                            {
                                var comp = IconCompositor.CompositeWithOpenUUBadge(app.IconPngB64);
                                _compositedIcons[app.BundleId] = comp;
                                app.DisplayIcon = comp;
                                RemoteApps.Add(app);
                            }
                            OnStateMutated?.Invoke();
                        }
                        break;
                    }
                    case "clipboard_sync":
                    {
                        OnRemoteClipboard?.Invoke(
                            evt.ContentHash ?? "",
                            evt.ClipKind ?? 0,
                            evt.Text,
                            evt.MimeType,
                            evt.ImageB64
                        );
                        break;
                    }
                    case "notification":
                    {
                        string bid = evt.AppBundleId ?? "";
                        string appName = RemoteApps.FirstOrDefault(a => a.BundleId == bid)?.Name ?? bid;
                        _compositedIcons.TryGetValue(bid, out var icon);
                        OnPresentNotification?.Invoke(
                            this,
                            bid,
                            $"{appName} · {Alias}",
                            evt.Title ?? "",
                            evt.Subtitle ?? "",
                            evt.Body ?? "",
                            icon
                        );
                        break;
                    }
                    case "badge_update":
                    {
                        string bid = evt.AppBundleId ?? "";
                        string badge = evt.BadgeText ?? "";
                        if (!string.IsNullOrEmpty(bid))
                        {
                            _latestBadges[bid] = badge;
                            foreach (var (winId, pw) in _proxyWindows)
                            {
                                if (_windowToBundleId.TryGetValue(winId, out var wBid) &&
                                    string.Equals(wBid, bid, StringComparison.OrdinalIgnoreCase))
                                {
                                    pw.UpdateTaskbarBadge(badge);
                                }
                            }
                        }
                        break;
                    }
                    case "file_transfer_progress":
                    {
                        uint winId = evt.WindowId ?? 0;
                        string blobId = evt.BlobId ?? "";
                        string name = evt.Filename ?? "file.bin";
                        ulong received = evt.ReceivedBytes ?? 0;
                        ulong total = evt.TotalBytes ?? 0;
                        uint state = evt.TransferState ?? 0;
                        if (winId == 0xFFFF_FFFE && !string.IsNullOrEmpty(blobId))
                        {
                            if (state == 1)
                            {
                                var desc = DragOutTransferCoordinator.Shared.RegisterTransferStarted(blobId, name, total);
                                foreach (var pw in _proxyWindows.Values)
                                {
                                    if (pw.DeliverDragOutItems(new[] { desc }))
                                        break;
                                }
                            }
                            else if (state == 2)
                            {
                                DragOutTransferCoordinator.Shared.UpdateTransferProgress(blobId, name, received, total);
                            }
                            else if (state == 3)
                            {
                                DragOutTransferCoordinator.Shared.MarkTransferFailed(blobId);
                            }
                        }
                        break;
                    }
                    case "file_drop":
                    {
                        if (!string.IsNullOrEmpty(evt.LocalPath) && System.IO.File.Exists(evt.LocalPath))
                        {
                            uint winId = evt.WindowId ?? 0;
                            string blobId = evt.BlobId ?? "";
                            ulong total = evt.TotalBytes ?? 0;
                            if (winId == 0xFFFF_FFFE)
                            {
                                string effectiveId = string.IsNullOrEmpty(blobId) ? Guid.NewGuid().ToString("N") : blobId;
                                bool wasClaimed = DragOutTransferCoordinator.Shared.MarkTransferCompleted(
                                    effectiveId,
                                    evt.LocalPath,
                                    total
                                );
                                if (!wasClaimed)
                                {
                                    var desc = new DragOutItemDescriptor(
                                        effectiveId,
                                        System.IO.Path.GetFileName(evt.LocalPath),
                                        total
                                    );
                                    bool handedOff = false;
                                    foreach (var pw in _proxyWindows.Values)
                                    {
                                        if (pw.DeliverDragOutItems(new[] { desc }))
                                        {
                                            handedOff = true;
                                            break;
                                        }
                                    }
                                    if (!handedOff)
                                    {
                                        DragOutTransferCoordinator.Shared.AbandonUnclaimedDragOut(effectiveId);
                                    }
                                }
                            }
                            else
                            {
                                OnRemoteClipboardFile?.Invoke(evt.LocalPath);
                            }
                        }
                        break;
                    }
                }
            });
        };

        Bridge.OnVideoFrame = packet =>
        {
            bool needsSync = VideoRouter.RouteAndEnqueue(packet);
            if (needsSync)
            {
                uint winId = packet.WindowId;
                ushort w = packet.Width;
                ushort h = packet.Height;
                System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    if (_locallyClosedWindows.Contains(winId))
                        return;
                    _latestWindowFrames[winId] = (w, h);
                    SyncWindowFrame(winId);
                });
            }
        };

        Bridge.OnAudioFrame = pkt =>
        {
            if ((pkt.Flags & 0x04) != 0) _desktopVoice.Receive(pkt);
            else AudioPlayer.Enqueue(pkt);
        };
    }

    private void SyncCtrlMappingOnWindows()
    {
        bool effectiveMap = _mapCtrlToMacCommandPref && _remoteIsMacOs;
        foreach (var pw in _proxyWindows.Values)
            pw.MapCtrlToMacCommand = effectiveMap;
    }

    private void SendVideoPreferences()
    {
        Bridge.SendStreamQuality(
            qualityMode: (uint)StreamQuality,
            maxLongEdge: 0,
            maxFps: 0,
            maxBitrateKbps: 0,
            preferHevc: true,
            hevcUnsupported: _hevcDecoderUnsupported,
            supportsVp9: SupportsVp9,
            prefer444: _prefersChroma444,
            preferredCodec: PreferredCodec == 2 && !SupportsHevc ? 0u : PreferredCodec,
            supportsVp8: SupportsSoftwareCodec(3),
            supportsAv1: SupportsSoftwareCodec(5)
        );
    }

    public void Connect(
        string password,
        bool autoOpenDesktop = false,
        Action? onSwitchSidesConnected = null)
    {
        ConnectionGeneration++;
        OnSwitchSidesConnected = null;
        AutoOpenFullDesktopOnConnect = autoOpenDesktop;
        ConnectingStartedAtUtc = DateTime.UtcNow;
        Phase = RemoteSessionPhase.Connecting;
        DisplayTopology = null;
        PreferredCodec = 0;
        StreamQuality = ClientStreamQualityMode.Auto;
        _hevcDecoderUnsupported = false;
        _unsupportedSoftwareCodecs.Clear();
        ErrorMessage = "";
        StatusMessage = L10n.F("sess.connecting_to", DeviceCodeFormatter.FormatInput(Target));
        LinkBadge = L10n.T("sess.handshaking");
        OnStateMutated?.Invoke();
        OnSwitchSidesConnected = onSwitchSidesConnected;
        Bridge.ConnectSmart(Target, Port, password);
    }

    public void Disconnect()
    {
        ConnectionGeneration++;
        Bridge.Disconnect();
        CleanupSessionWindows();
        ConnectingStartedAtUtc = null;
        _lastLinkTier = null;
        _lastLinkRttMs = 0;
        Phase = RemoteSessionPhase.Idle;
        StreamQuality = ClientStreamQualityMode.Auto;
        LinkBadge = "";
        OnStatusLog?.Invoke(L10n.F("sess.log_disconnected", Alias));
    }

    public void ClearError()
    {
        if (Phase == RemoteSessionPhase.Error)
        {
            ErrorMessage = "";
            Phase = RemoteSessionPhase.Idle;
            OnStateMutated?.Invoke();
        }
    }

    public void RefreshApps() => Bridge.RequestAppList();

    public void OpenApp(RemoteAppSummary app)
    {
        _locallyClosedWindows.Clear();
        VideoRouter.UnsuppressAll();
        _openedBundleIds.Add(app.BundleId);
        _lastOpenedBundleId = app.BundleId;
        if (!_compositedIcons.ContainsKey(app.BundleId))
            _compositedIcons[app.BundleId] = IconCompositor.CompositeWithOpenUUBadge(app.IconPngB64);

        Bridge.StartRemoteSession(app.BundleId, 0);
        OnStatusLog?.Invoke(L10n.F("sess.log_opening_app", Alias, app.Name));
    }

    public void OpenFullDesktop()
    {
        var desktop = RemoteApps.FirstOrDefault(a => a.BundleId == MultiWindowCaptureManager.FullDesktopBundleId)
            ?? new RemoteAppSummary
            {
                BundleId = MultiWindowCaptureManager.FullDesktopBundleId,
                Name = L10n.F("sess.full_desktop_alias", Alias),
                Pid = 0,
                WindowCount = 1,
                IconPngB64 = IconCompositor.GenerateDesktopIconBase64()
            };
        OpenApp(desktop);
    }

    public void CleanupSessionWindows()
    {
        _desktopCapabilities = 0;
        _desktopActionState = 0;
        _desktopChat?.Close();
        _desktopChat = null;
        _desktopVoice.Stop();
        _switchOfferNonce = null;
        OnSwitchSidesConnected = null;
        DisplayTopology = null;
        _videoFeedbackEnabled = false;
        AudioPlayer.Stop();
        RemoteApps.Clear();
        LinkBadge = "";
        VideoRouter.SetWanJitterMode(false);
        foreach (var pw in _proxyWindows.Values)
            pw.CloseProgrammatically();
        _proxyWindows.Clear();
        _embeddedPopoverOwners.Clear();
        _latestWindowFrames.Clear();
        OpenWindowCount = 0;
        VideoRouter.Clear();
        _knownWindows.Clear();
        _windowToBundleId.Clear();
        _openedBundleIds.Clear();
        _lastOpenedBundleId = null;
    }

    private void BindBundleId(WindowTopologyItem item)
    {
        if (_windowToBundleId.ContainsKey(item.WindowId)) return;
        if (IsDesktopWindowId(item.WindowId))
        {
            _windowToBundleId[item.WindowId] = MultiWindowCaptureManager.FullDesktopBundleId;
            return;
        }
        if (item.ParentWindowId != 0 && _windowToBundleId.TryGetValue(item.ParentWindowId, out var parentBid))
        {
            _windowToBundleId[item.WindowId] = parentBid;
            return;
        }
        var matchedApp = RemoteApps.FirstOrDefault(a =>
            _openedBundleIds.Contains(a.BundleId) &&
            !string.IsNullOrEmpty(a.Name) &&
            (item.Title == a.Name || item.Title.StartsWith(a.Name, StringComparison.CurrentCultureIgnoreCase)));
        if (matchedApp != null)
        {
            _windowToBundleId[item.WindowId] = matchedApp.BundleId;
            return;
        }
        var nonDesktopOpened = _openedBundleIds
            .Where(b => !string.Equals(b, MultiWindowCaptureManager.FullDesktopBundleId, StringComparison.OrdinalIgnoreCase))
            .ToList();
        if (nonDesktopOpened.Count == 1)
        {
            _windowToBundleId[item.WindowId] = nonDesktopOpened[0];
            return;
        }
        if (_openedBundleIds.Count == 1)
        {
            _windowToBundleId[item.WindowId] = _openedBundleIds.First();
            return;
        }
        if (_lastOpenedBundleId != null && _openedBundleIds.Contains(_lastOpenedBundleId))
        {
            _windowToBundleId[item.WindowId] = _lastOpenedBundleId;
        }
    }

    private ImageSource ResolveCompositedIcon(WindowTopologyItem item)
    {
        if (!string.IsNullOrEmpty(item.IconPngB64))
            return IconCompositor.CompositeWithOpenUUBadge(item.IconPngB64);
        if (_windowToBundleId.TryGetValue(item.WindowId, out var bid) && _compositedIcons.TryGetValue(bid, out var icon))
            return icon;
        if (item.ParentWindowId != 0 &&
            _windowToBundleId.TryGetValue(item.ParentWindowId, out var pBid) &&
            _compositedIcons.TryGetValue(pBid, out var pIcon))
            return pIcon;
        return _compositedIcons.Values.FirstOrDefault() ?? IconCompositor.CompositeWithOpenUUBadge(null);
    }

    private void ReconcileRemoteWindows(IReadOnlyList<WindowTopologyItem> remoteWindows)
    {
        var activeIds = remoteWindows.Select(w => w.WindowId).ToHashSet();
        foreach (var id in _locallyClosedWindows.Where(id => !activeIds.Contains(id)).ToList())
        {
            VideoRouter.Unsuppress(id);
            _locallyClosedWindows.Remove(id);
        }

        foreach (var id in _knownWindows.Keys.Where(id => !activeIds.Contains(id)).ToList())
        {
            _knownWindows.Remove(id);
            _latestWindowFrames.Remove(id);
            if (_embeddedPopoverOwners.Remove(id, out var owner))
            {
                owner.RemoveEmbeddedPopover(id);
                VideoRouter.Unregister(id);
                _windowToBundleId.Remove(id);
            }
            else if (!_proxyWindows.ContainsKey(id))
            {
                VideoRouter.Unregister(id);
                _windowToBundleId.Remove(id);
            }
        }

        foreach (var item in remoteWindows.Where(w => w.Kind == 0))
            BindBundleId(item);
        foreach (var item in remoteWindows.Where(w => w.Kind != 0))
            BindBundleId(item);

        foreach (var item in remoteWindows)
            _knownWindows[item.WindowId] = item;
        foreach (var item in remoteWindows)
        {
            if (_proxyWindows.TryGetValue(item.WindowId, out var pw) && !IsEmbeddedPopover(item))
                ApplyTopologyToProxyWindow(item, pw);
        }

        foreach (var kv in _proxyWindows.Where(kv => !activeIds.Contains(kv.Key)).ToList())
        {
            _proxyWindows.Remove(kv.Key);
            VideoRouter.Unregister(kv.Key);
            if (_windowToBundleId.Remove(kv.Key, out var bid) && !_windowToBundleId.Values.Contains(bid))
                _openedBundleIds.Remove(bid);
            kv.Value.CloseProgrammatically();
        }

        foreach (var item in remoteWindows)
        {
            if (IsEmbeddedPopover(item) || !_proxyWindows.ContainsKey(item.WindowId))
                SyncWindowFrame(item.WindowId);
        }

        if (remoteWindows.Count == 0)
            _openedBundleIds.Clear();

        OpenWindowCount = _proxyWindows.Count;
        OnStateMutated?.Invoke();
    }

    private static bool IsEmbeddedPopover(WindowTopologyItem item) =>
        item.Kind == 2 && item.ParentWindowId != 0 && item.ParentWindowId != item.WindowId;

    private void SyncWindowFrame(uint windowId)
    {
        if (!_latestWindowFrames.TryGetValue(windowId, out var size) ||
            _locallyClosedWindows.Contains(windowId))
            return;

        if (!_knownWindows.TryGetValue(windowId, out var item))
        {
            if (IsDesktopWindowId(windowId))
                EnsureProxyWindow(windowId).SyncRemoteFrameSize(windowId, size.Width, size.Height);
            return;
        }

        if (IsEmbeddedPopover(item))
        {
            if (!TryAttachEmbeddedPopover(item))
            {
                if (_embeddedPopoverOwners.Remove(windowId, out var staleOwner))
                    staleOwner.RemoveEmbeddedPopover(windowId);
                if (HasValidPopoverTopology(item) && _proxyWindows.Remove(windowId, out var staleStandalone))
                    staleStandalone.CloseProgrammatically();
            }
            return;
        }

        if (_embeddedPopoverOwners.Remove(windowId, out var owner))
            owner.RemoveEmbeddedPopover(windowId);
        bool isNewWindow = !_proxyWindows.ContainsKey(windowId);
        EnsureProxyWindow(windowId).SyncRemoteFrameSize(windowId, size.Width, size.Height);
        if (isNewWindow)
        {
            foreach (var child in _knownWindows.Values.Where(child => child.ParentWindowId == windowId && IsEmbeddedPopover(child)).ToArray())
                SyncWindowFrame(child.WindowId);
        }
    }

    private static bool HasValidPopoverTopology(WindowTopologyItem item) =>
        item.Width > 0 && item.Height > 0 &&
        float.IsFinite(item.Width) && float.IsFinite(item.Height) &&
        float.IsFinite(item.RelX) && float.IsFinite(item.RelY);

    private bool TryAttachEmbeddedPopover(WindowTopologyItem item)
    {
        if (!IsEmbeddedPopover(item) || !HasValidPopoverTopology(item) ||
            !_proxyWindows.TryGetValue(item.ParentWindowId, out var owner) ||
            _locallyClosedWindows.Contains(item.WindowId)) return false;
        if (_embeddedPopoverOwners.TryGetValue(item.WindowId, out var previousOwner) && previousOwner != owner)
            previousOwner.RemoveEmbeddedPopover(item.WindowId);
        if (_proxyWindows.Remove(item.WindowId, out var standalone))
            standalone.CloseProgrammatically();
        owner.SetEmbeddedPopover(item, VideoRouter.RendererFor(item.WindowId), IsPopoverPreview(item));
        _embeddedPopoverOwners[item.WindowId] = owner;
        return true;
    }

    private ProxyWindow EnsureProxyWindow(uint windowId)
    {
        if (_proxyWindows.TryGetValue(windowId, out var existing))
            return existing;

        _knownWindows.TryGetValue(windowId, out var info);
        double hostOffset = (SessionIndex % 5) * 44.0;
        double winOffset = _proxyWindows.Count * 28.0;
        var origin = new System.Windows.Point(160 + hostOffset + winOffset, 120 + winOffset);

        if (info is { ParentWindowId: not 0 } && _proxyWindows.TryGetValue(info.ParentWindowId, out var parentWin))
        {
            origin = new System.Windows.Point(parentWin.Left + info.RelX, parentWin.Top + info.RelY);
        }

        string title = string.IsNullOrWhiteSpace(info?.Title) ? L10n.T("proxy.default_title") : info!.Title;
        string subId = _windowToBundleId.TryGetValue(windowId, out var bid) ? bid : $"win-{windowId}";
        string appUserModelId = $"ren.onekb.openuu.proxy.{Id}.{subId}.{windowId}";
        var icon = info != null ? ResolveCompositedIcon(info) : (_compositedIcons.Values.FirstOrDefault() ?? IconCompositor.CompositeWithOpenUUBadge(null));

        var renderer = VideoRouter.RendererFor(windowId);
        var pw = new ProxyWindow(
            Bridge,
            renderer,
            title,
            appUserModelId,
            origin,
            icon,
            msg => OnStatusLog?.Invoke($"[{Alias}] {msg}")
        )
        {
            MapCtrlToMacCommand = _mapCtrlToMacCommandPref && _remoteIsMacOs
        };
        if (renderer.IsHevcFallbackActive)
            pw.ShowHevcUnsupportedNotice();

        pw.Session = this;
        pw.SetDebugHudVisible(_showDebugHud);
        pw.SetDebugHudPlacement(_debugHudPlacement);
        pw.SetAudioMuted(_isAudioMuted);
        pw.OnToggleAudioMute = () => IsAudioMuted = !IsAudioMuted;
        if (_windowToBundleId.TryGetValue(windowId, out var badgeBid) &&
            _latestBadges.TryGetValue(badgeBid, out var badgeText) &&
            !string.IsNullOrEmpty(badgeText))
        {
            pw.UpdateTaskbarBadge(badgeText);
        }

        pw.OnWindowMovedByUser = RefreshFloatingPopoversPlacement;
        pw.OnBeforePasteShortcut = () => OnBeforePasteShortcut?.Invoke();
        pw.OnWindowClosedByUser = closedId =>
        {
            _locallyClosedWindows.Add(closedId);
            _proxyWindows.Remove(closedId);
            VideoRouter.Suppress(closedId);

            var childIds = _knownWindows.Values
                .Where(w => w.Kind == 2 && w.ParentWindowId == closedId)
                .Select(w => w.WindowId)
                .ToList();
            foreach (var cid in childIds)
            {
                _locallyClosedWindows.Add(cid);
                _latestWindowFrames.Remove(cid);
                if (_embeddedPopoverOwners.Remove(cid, out var owner)) owner.RemoveEmbeddedPopover(cid);
                VideoRouter.Suppress(cid);
                _windowToBundleId.Remove(cid);
                if (_proxyWindows.Remove(cid, out var childPw))
                    childPw.CloseProgrammatically();
            }

            Bridge.StopRemoteSession(closedId);
            _latestWindowFrames.Remove(closedId);
            if (_windowToBundleId.Remove(closedId, out var closedBid) && !_windowToBundleId.Values.Contains(closedBid))
                _openedBundleIds.Remove(closedBid);

            OpenWindowCount = _proxyWindows.Count;
            OnStateMutated?.Invoke();
        };

        _proxyWindows[windowId] = pw;
        OpenWindowCount = _proxyWindows.Count;
        if (info != null)
            ApplyTopologyToProxyWindow(info, pw);

        OnStateMutated?.Invoke();
        return pw;
    }

    private void ApplyTopologyToProxyWindow(WindowTopologyItem item, ProxyWindow pw)
    {
        if (item.Kind != 2 && !IsDesktopWindowId(item.WindowId) &&
            _windowToBundleId.TryGetValue(item.WindowId, out var scaleAppId))
        {
            string scaleKey = $"{Id}|{scaleAppId}";
            if (pw.ScalePreferenceKey != scaleKey)
            {
                pw.ScalePreferenceKey = scaleKey;
                pw.RestoreWindowScale(LoadWindowScale?.Invoke(scaleKey));
                pw.OnScaleChanged = preference => SaveWindowScale?.Invoke(scaleKey, preference);
            }
        }
        pw.UpdateWindowTitle(item.Title);
        if (item.Kind != 2)
        {
            pw.UpdateTaskbarIcon(ResolveCompositedIcon(item));
        }

        bool isPopover = item.Kind == 2;
        pw.ConfigureFloatingPopover(isPopover, isPopover && IsPopoverPreview(item));
        if (isPopover && item.ParentWindowId != 0 && _proxyWindows.TryGetValue(item.ParentWindowId, out var parentPw))
        {
            var parentRemote = parentPw.RemoteLogicalSize;
            var parentBounds = parentPw.RemoteContentBounds;
            double scaleX = parentRemote.Width > 10 ? parentBounds.Width / parentRemote.Width : 1.0;
            double scaleY = parentRemote.Height > 10 ? parentBounds.Height / parentRemote.Height : 1.0;
            pw.UpdatePopoverPlacement(parentBounds, item.RelX * scaleX, item.RelY * scaleY,
                new System.Windows.Size(item.Width, item.Height), scaleX, scaleY);
        }
    }

    private bool IsPopoverPreview(WindowTopologyItem item) => _knownWindows.Values.Any(other =>
            other.WindowId != item.WindowId &&
            other.Kind == 2 &&
            other.ParentWindowId == item.ParentWindowId &&
            (other.Width * other.Height) > item.Width * item.Height + 100f);

    private void RefreshFloatingPopoversPlacement()
    {
        foreach (var (wid, pw) in _proxyWindows)
        {
            if (_knownWindows.TryGetValue(wid, out var item) && item.Kind == 2)
                ApplyTopologyToProxyWindow(item, pw);
        }
    }

    public void FocusWindows(string subKey)
    {
        bool matched = false;
        foreach (var (winId, pw) in _proxyWindows)
        {
            if ((_windowToBundleId.TryGetValue(winId, out var bid) && string.Equals(bid, subKey, StringComparison.OrdinalIgnoreCase)) ||
                subKey == $"win-{winId}")
            {
                if (pw.WindowState == WindowState.Minimized)
                    pw.WindowState = WindowState.Normal;
                pw.Activate();
                matched = true;
            }
        }
        if (!matched)
        {
            foreach (var pw in _proxyWindows.Values)
            {
                if (pw.WindowState == WindowState.Minimized)
                    pw.WindowState = WindowState.Normal;
                pw.Activate();
            }
        }
    }

    public long TotalDecodedFramesAcrossWindows()
        => _proxyWindows.Values.Sum(pw => pw.Renderer.TotalDecodedFrames);

    public IReadOnlyDictionary<uint, WindowTopologyItem> SnapshotKnownWindows()
        => new Dictionary<uint, WindowTopologyItem>(_knownWindows);

    public void Dispose()
    {
        _disposed = true;
        _videoFeedbackEnabled = false;
        VideoRouter.OnVideoFeedback = null;
        VideoRouter.OnHevcUnsupported = null;
        CleanupSessionWindows();
        AudioPlayer.Dispose();
        VideoRouter.Dispose();
        Bridge.Dispose();
    }
}
