using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;

namespace OpenUU.Shared;

public abstract class ObservableBase : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected void OnPropertyChanged([CallerMemberName] string? propertyName = null)
        => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));

    protected bool SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
            return false;
        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }
}

public enum SidebarTab
{
    RemoteHome,
    DeviceList,
    SecurityQuality,
    NetworkLogs
}

public static class SidebarTabExtensions
{
    public static string GetTitle(this SidebarTab tab) => tab switch
    {
        SidebarTab.RemoteHome => L10n.T("nav.remote"),
        SidebarTab.DeviceList => L10n.T("nav.devices"),
        SidebarTab.SecurityQuality => L10n.T("nav.security"),
        SidebarTab.NetworkLogs => L10n.T("nav.network"),
        _ => L10n.T("nav.remote")
    };

    public static string GetSubtitle(this SidebarTab tab) => tab switch
    {
        SidebarTab.RemoteHome => L10n.T("nav.remote_sub"),
        SidebarTab.DeviceList => L10n.T("nav.devices_sub"),
        SidebarTab.SecurityQuality => L10n.T("nav.security_sub"),
        SidebarTab.NetworkLogs => L10n.T("nav.network_sub"),
        _ => ""
    };
}

public enum StreamNetworkTier
{
    Lan,
    WanDirect,
    WanRelay
}

public static class StreamNetworkTierExtensions
{
    public static StreamNetworkTier Parse(string? raw) => raw switch
    {
        "wan_direct" => StreamNetworkTier.WanDirect,
        "wan_relay" => StreamNetworkTier.WanRelay,
        _ => StreamNetworkTier.Lan
    };

    public static string ToWireString(this StreamNetworkTier tier) => tier switch
    {
        StreamNetworkTier.WanDirect => "wan_direct",
        StreamNetworkTier.WanRelay => "wan_relay",
        _ => "lan"
    };

    public static string GetLabel(this StreamNetworkTier tier) => tier switch
    {
        StreamNetworkTier.WanDirect => L10n.T("tier.p2p"),
        StreamNetworkTier.WanRelay => L10n.T("tier.relay"),
        _ => L10n.T("tier.lan")
    };

    // Default to universal H.264 on Windows Host so all Windows/Mac/iOS/Android clients decode natively
    // without requiring the paid Microsoft Store HEVC Video Extension.
    public static bool PrefersHevc(this StreamNetworkTier _) => false;
}

public sealed class DiscoveredPeer
{
    [JsonPropertyName("device_id")]
    public string DeviceId { get; set; } = "";

    [JsonPropertyName("device_name")]
    public string DeviceName { get; set; } = "";

    [JsonPropertyName("os")]
    public string Os { get; set; } = "";

    [JsonPropertyName("addresses")]
    public List<string> Addresses { get; set; } = new();

    [JsonPropertyName("port")]
    public ushort Port { get; set; } = 39481;

    [JsonPropertyName("protocol_version")]
    public uint ProtocolVersion { get; set; } = 1;

    [JsonPropertyName("device_code")]
    public string? DeviceCode { get; set; }

    [JsonPropertyName("endpoint_id")]
    public string? EndpointId { get; set; }

    [JsonIgnore]
    public string PreferredIp =>
        Addresses.FirstOrDefault(a => !a.Contains(':'))
        ?? Addresses.FirstOrDefault()
        ?? "127.0.0.1";
}

public sealed class WanConfigModel : IEquatable<WanConfigModel>
{
    [JsonPropertyName("coord_url")]
    public string CoordUrl { get; set; } = "https://openuu.1kb.ren";

    [JsonPropertyName("relay_url")]
    public string RelayUrl { get; set; } = "https://openuu-relay.1kb.ren";

    [JsonPropertyName("relay_auth_token")]
    public string? RelayAuthToken { get; set; } = "openuu-public-relay-fair-use";

    [JsonPropertyName("enable_public_fallback")]
    public bool EnablePublicFallback { get; set; } = true;

    [JsonPropertyName("allow_insecure_tls")]
    public bool AllowInsecureTls { get; set; } = false;

    public bool Equals(WanConfigModel? other)
    {
        if (other is null) return false;
        return CoordUrl == other.CoordUrl &&
               RelayUrl == other.RelayUrl &&
               (RelayAuthToken ?? "") == (other.RelayAuthToken ?? "") &&
               EnablePublicFallback == other.EnablePublicFallback &&
               AllowInsecureTls == other.AllowInsecureTls;
    }

    public override bool Equals(object? obj) => Equals(obj as WanConfigModel);
    public override int GetHashCode() => HashCode.Combine(CoordUrl, RelayUrl, RelayAuthToken, EnablePublicFallback, AllowInsecureTls);
}

public sealed class TrustedPeerModel
{
    [JsonPropertyName("device_id")]
    public string DeviceId { get; set; } = "";

    [JsonPropertyName("device_name")]
    public string DeviceName { get; set; } = "";

    [JsonPropertyName("cert_fingerprint")]
    public string CertFingerprint { get; set; } = "";

    [JsonPropertyName("endpoint_id")]
    public string EndpointId { get; set; } = "";

    [JsonPropertyName("device_code")]
    public string DeviceCode { get; set; } = "";

    [JsonPropertyName("last_relay_url")]
    public string LastRelayUrl { get; set; } = "";

    [JsonPropertyName("last_ticket")]
    public string LastTicket { get; set; } = "";

    [JsonPropertyName("last_connected_ms")]
    public ulong LastConnectedMs { get; set; }

    [JsonIgnore]
    public string FormattedCode =>
        DeviceCode.Length == 9
            ? $"{DeviceCode[..3]} {DeviceCode[3..6]} {DeviceCode[6..]}"
            : DeviceCode;
}

public sealed class DeviceProbeQueryModel
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("target")]
    public string Target { get; set; } = "";

    [JsonPropertyName("pin")]
    public string Pin { get; set; } = "";

    [JsonPropertyName("endpoint_id")]
    public string EndpointId { get; set; } = "";
}

public sealed class DeviceProbeResultModel
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("online")]
    public bool Online { get; set; }

    [JsonPropertyName("via")]
    public string Via { get; set; } = "offline";

    [JsonPropertyName("remote_name")]
    public string RemoteName { get; set; } = "";
}

public sealed class IdentitySnapshotModel
{
    [JsonPropertyName("device_id")]
    public string DeviceId { get; set; } = "";

    [JsonPropertyName("device_name")]
    public string DeviceName { get; set; } = "";

    [JsonPropertyName("device_code")]
    public string DeviceCode { get; set; } = "";

    [JsonPropertyName("formatted_code")]
    public string FormattedCode { get; set; } = "--- --- ---";

    [JsonPropertyName("endpoint_id")]
    public string EndpointId { get; set; } = "";

    [JsonPropertyName("host_ticket")]
    public string HostTicket { get; set; } = "";

    [JsonPropertyName("coord_status")]
    public string CoordStatus { get; set; } = "";

    [JsonPropertyName("wan_config")]
    public WanConfigModel WanConfig { get; set; } = new();

    [JsonPropertyName("trusted_peers")]
    public List<TrustedPeerModel> TrustedPeers { get; set; } = new();
}

public sealed class RemoteAppSummary
{
    [JsonPropertyName("bundle_id")]
    public string BundleId { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("pid")]
    public uint Pid { get; set; }

    [JsonPropertyName("window_count")]
    public uint WindowCount { get; set; }

    [JsonPropertyName("icon_png_b64")]
    public string? IconPngB64 { get; set; }

    [JsonIgnore]
    public string UniqueId => $"{BundleId}-{Pid}";

    [JsonIgnore]
    public System.Windows.Media.ImageSource? DisplayIcon { get; set; }
}

public sealed class WindowTopologyItem : IEquatable<WindowTopologyItem>
{
    [JsonPropertyName("window_id")]
    public uint WindowId { get; set; }

    [JsonPropertyName("parent_window_id")]
    public uint ParentWindowId { get; set; }

    [JsonPropertyName("kind")]
    public int Kind { get; set; } // 0=MAIN, 1=POPUP/SECONDARY, 2=MENU/FLOATING_POPOVER

    [JsonPropertyName("rel_x")]
    public float RelX { get; set; }

    [JsonPropertyName("rel_y")]
    public float RelY { get; set; }

    [JsonPropertyName("width")]
    public float Width { get; set; }

    [JsonPropertyName("height")]
    public float Height { get; set; }

    [JsonPropertyName("title")]
    public string Title { get; set; } = "";

    [JsonPropertyName("icon_png_b64")]
    public string? IconPngB64 { get; set; }

    public bool Equals(WindowTopologyItem? other)
    {
        if (other is null) return false;
        return WindowId == other.WindowId &&
               ParentWindowId == other.ParentWindowId &&
               Kind == other.Kind &&
               MathF.Abs(RelX - other.RelX) < 0.5f &&
               MathF.Abs(RelY - other.RelY) < 0.5f &&
               MathF.Abs(Width - other.Width) < 0.5f &&
               MathF.Abs(Height - other.Height) < 0.5f &&
               Title == other.Title &&
               (IconPngB64 ?? "") == (other.IconPngB64 ?? "");
    }

    public override bool Equals(object? obj) => Equals(obj as WindowTopologyItem);
    public override int GetHashCode() => HashCode.Combine(WindowId, ParentWindowId, Kind, Title);
}

public sealed record RemoteDisplayMode(
    [property: JsonPropertyName("width_pt")] uint Width,
    [property: JsonPropertyName("height_pt")] uint Height,
    [property: JsonPropertyName("pixel_width")] uint PixelWidth,
    [property: JsonPropertyName("pixel_height")] uint PixelHeight,
    [property: JsonPropertyName("refresh_hz")] uint RefreshHz,
    [property: JsonPropertyName("hidpi")] bool HiDpi);

public sealed record RemoteDisplayInfo(
    [property: JsonPropertyName("display_id")] uint Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("width_pt")] uint Width,
    [property: JsonPropertyName("height_pt")] uint Height,
    [property: JsonPropertyName("modes")] RemoteDisplayMode[]? Modes,
    [property: JsonPropertyName("pixel_width")] uint PixelWidth = 0,
    [property: JsonPropertyName("pixel_height")] uint PixelHeight = 0,
    [property: JsonPropertyName("scale")] float Scale = 1,
    [property: JsonPropertyName("refresh_hz")] uint RefreshHz = 0,
    [property: JsonPropertyName("is_main")] bool IsMain = false,
    [property: JsonPropertyName("is_virtual")] bool IsVirtual = false);

public sealed record RemoteDisplayCapabilities(
    [property: JsonPropertyName("select_display")] bool SelectDisplay,
    [property: JsonPropertyName("set_resolution")] bool SetResolution,
    [property: JsonPropertyName("list_displays")] bool ListDisplays = true,
    [property: JsonPropertyName("set_hidpi")] bool SetHiDpi = false);

public sealed record RemoteDisplayTopology(
    [property: JsonPropertyName("displays")] RemoteDisplayInfo[] Displays,
    [property: JsonPropertyName("selected_display_id")] uint SelectedId,
    [property: JsonPropertyName("capabilities")] RemoteDisplayCapabilities Capabilities);

public sealed record RemoteDisplaySelectionResult(
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("error")] string? Error,
    [property: JsonPropertyName("display_id")] uint DisplayId = 0,
    [property: JsonPropertyName("width_pt")] uint Width = 0,
    [property: JsonPropertyName("height_pt")] uint Height = 0,
    [property: JsonPropertyName("pixel_width")] uint PixelWidth = 0,
    [property: JsonPropertyName("pixel_height")] uint PixelHeight = 0,
    [property: JsonPropertyName("hidpi")] bool HiDpi = false);

public sealed class ControlEventMessage
{
    [JsonPropertyName("type")]
    public string Type { get; set; } = "";

    [JsonPropertyName("topology")]
    public RemoteDisplayTopology? DisplayTopology { get; set; }

    [JsonPropertyName("result")]
    public RemoteDisplaySelectionResult? DisplaySelectionResult { get; set; }

    [JsonPropertyName("display_id")]
    public uint? DisplayId { get; set; }

    [JsonPropertyName("width_pt")]
    public uint? WidthPt { get; set; }

    [JsonPropertyName("height_pt")]
    public uint? HeightPt { get; set; }

    [JsonPropertyName("refresh_hz")]
    public uint? RefreshHz { get; set; }

    [JsonPropertyName("hidpi")]
    public bool? HiDpi { get; set; }

    [JsonPropertyName("preferred_codec")]
    public uint? PreferredCodec { get; set; }

    [JsonPropertyName("supports_vp8")]
    public bool? SupportsVp8 { get; set; }

    [JsonPropertyName("supports_vp9")]
    public bool? SupportsVp9 { get; set; }

    [JsonPropertyName("supports_av1")]
    public bool? SupportsAv1 { get; set; }

    [JsonPropertyName("prefer_444")]
    public bool? Prefer444 { get; set; }

    [JsonPropertyName("action_kind")]
    public DesktopSessionAction? ActionKind { get; set; }

    [JsonPropertyName("action_enabled")]
    public bool? ActionEnabled { get; set; }

    [JsonPropertyName("action_text")]
    public string? ActionText { get; set; }

    [JsonPropertyName("action_capabilities")]
    public uint? ActionCapabilities { get; set; }

    [JsonPropertyName("window_id")]
    public uint? WindowId { get; set; }

    [JsonPropertyName("bundle_id")]
    public string? BundleId { get; set; }

    [JsonPropertyName("x")]
    public float? X { get; set; }

    [JsonPropertyName("y")]
    public float? Y { get; set; }

    [JsonPropertyName("width")]
    public float? Width { get; set; }

    [JsonPropertyName("height")]
    public float? Height { get; set; }

    [JsonPropertyName("visible")]
    public bool? Visible { get; set; }

    [JsonPropertyName("event_type")]
    public int? EventType { get; set; }

    [JsonPropertyName("button")]
    public uint? Button { get; set; }

    [JsonPropertyName("click_count")]
    public uint? ClickCount { get; set; }

    [JsonPropertyName("modifiers")]
    public uint? Modifiers { get; set; }

    [JsonPropertyName("delta_x")]
    public float? DeltaX { get; set; }

    [JsonPropertyName("delta_y")]
    public float? DeltaY { get; set; }

    [JsonPropertyName("is_continuous")]
    public bool? IsContinuous { get; set; }

    [JsonPropertyName("key_code")]
    public uint? KeyCode { get; set; }

    [JsonPropertyName("is_down")]
    public bool? IsDown { get; set; }

    [JsonPropertyName("is_repeat")]
    public bool? IsRepeat { get; set; }

    [JsonPropertyName("text")]
    public string? Text { get; set; }

    [JsonPropertyName("app_bundle_id")]
    public string? AppBundleId { get; set; }

    [JsonPropertyName("title")]
    public string? Title { get; set; }

    [JsonPropertyName("subtitle")]
    public string? Subtitle { get; set; }

    [JsonPropertyName("body")]
    public string? Body { get; set; }

    [JsonPropertyName("badge_text")]
    public string? BadgeText { get; set; }

    [JsonPropertyName("kind")]
    public string? Kind { get; set; }

    [JsonPropertyName("hotspot_x")]
    public float? HotspotX { get; set; }

    [JsonPropertyName("hotspot_y")]
    public float? HotspotY { get; set; }

    [JsonPropertyName("content_hash")]
    public string? ContentHash { get; set; }

    [JsonPropertyName("clip_kind")]
    public int? ClipKind { get; set; }

    [JsonPropertyName("mime_type")]
    public string? MimeType { get; set; }

    [JsonPropertyName("image_b64")]
    public string? ImageB64 { get; set; }

    [JsonPropertyName("blob_id")]
    public string? BlobId { get; set; }

    [JsonPropertyName("local_path")]
    public string? LocalPath { get; set; }

    [JsonPropertyName("filename")]
    public string? Filename { get; set; }

    [JsonPropertyName("received_bytes")]
    public ulong? ReceivedBytes { get; set; }

    [JsonPropertyName("total_bytes")]
    public ulong? TotalBytes { get; set; }

    [JsonPropertyName("transfer_state")]
    public uint? TransferState { get; set; }

    [JsonPropertyName("link_mode")]
    public string? LinkMode { get; set; }

    [JsonPropertyName("rtt_ms")]
    public uint? RttMs { get; set; }

    [JsonPropertyName("remote_addr")]
    public string? RemoteAddr { get; set; }

    [JsonPropertyName("audio_enabled")]
    public bool? AudioEnabled { get; set; }

    [JsonPropertyName("mute_host")]
    public bool? MuteHost { get; set; }

    [JsonPropertyName("quality_mode")]
    public uint? QualityMode { get; set; }

    [JsonPropertyName("max_long_edge")]
    public uint? MaxLongEdge { get; set; }

    [JsonPropertyName("max_fps")]
    public uint? MaxFps { get; set; }

    [JsonPropertyName("max_bitrate_kbps")]
    public uint? MaxBitrateKbps { get; set; }

    [JsonPropertyName("prefer_hevc")]
    public bool? PreferHevc { get; set; }

    [JsonPropertyName("hevc_unsupported")]
    public bool? HevcUnsupported { get; set; }

    [JsonPropertyName("windows")]
    public List<WindowTopologyItem>? Windows { get; set; }

    [JsonPropertyName("apps")]
    public List<RemoteAppSummary>? Apps { get; set; }
}

public sealed class EncodedVideoPacket
{
    public byte Codec { get; init; }
    public byte Flags { get; init; }
    public uint WindowId { get; init; }
    public ulong TimestampUs { get; init; }
    public ushort Width { get; init; }
    public ushort Height { get; init; }
    public byte[] Data { get; init; } = Array.Empty<byte>();
    public long ReceivedAtTicks { get; init; } = Stopwatch.GetTimestamp();
}

public sealed record VideoReceiverFeedback(
    uint ReceivedFps,
    uint RenderQueueMs,
    uint DisplayQueueMs,
    uint SkippedFrames,
    uint RendererStalls
);

public sealed class EncodedAudioPacket
{
    public byte Codec { get; init; }
    public byte Flags { get; init; }
    public byte Channels { get; init; }
    public uint SampleRate { get; init; }
    public ulong TimestampUs { get; init; }
    public byte[] Data { get; init; } = Array.Empty<byte>();
}

public sealed record VideoStreamTelemetry(
    string CodecName,
    int Fps,
    int HostFps,
    int MaxGapMs,
    double BitrateMbps,
    int EncodedWidth,
    int EncodedHeight,
    int LogicalWidth,
    int LogicalHeight,
    double ScaleRatio,
    double AvgDecodeMs,
    int LastFrameBytes,
    bool IsLastKeyframe,
    int SkippedBurstFrames,
    long UpdatedAtTicks
);

public enum DebugHudPosition
{
    TopLeft,
    TopCenter,
    TopRight,
    BottomLeft,
    BottomCenter,
    BottomRight,
}

public static class DebugHudPositionExtensions
{
    public static string ToCode(this DebugHudPosition position) => position switch
    {
        DebugHudPosition.TopLeft => "top_left",
        DebugHudPosition.TopCenter => "top_center",
        DebugHudPosition.TopRight => "top_right",
        DebugHudPosition.BottomCenter => "bottom_center",
        DebugHudPosition.BottomRight => "bottom_right",
        _ => "bottom_left",
    };

    public static DebugHudPosition FromCode(string? code) => code?.ToLowerInvariant() switch
    {
        "top_left" => DebugHudPosition.TopLeft,
        "top_center" => DebugHudPosition.TopCenter,
        "top_right" => DebugHudPosition.TopRight,
        "bottom_center" => DebugHudPosition.BottomCenter,
        "bottom_right" => DebugHudPosition.BottomRight,
        _ => DebugHudPosition.BottomLeft,
    };
}
