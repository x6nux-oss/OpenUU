using System.Diagnostics;
using System.Threading.Channels;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace OpenUU.Client;

using OpenUU.Shared;

/// <summary>
/// Lock-protected router that dispatches incoming QUIC video packets directly to each remote window's
/// dedicated <see cref="VideoDisplayRenderer"/> decode queue without blocking the UI thread.
/// </summary>
public sealed class FastVideoRouter : IDisposable
{
    private sealed class Entry
    {
        public required VideoDisplayRenderer Renderer { get; init; }
        public ushort Width { get; set; }
        public ushort Height { get; set; }
    }

    private readonly object _lock = new();
    private readonly Dictionary<uint, Entry> _entries = new();
    private readonly HashSet<uint> _suppressedWindowIds = new();
    private bool _isWanMode;

    public Action<uint>? OnHevcUnsupported { get; set; }
    public Action<uint, byte>? OnSoftwareCodecUnsupported { get; set; }
    public Action<uint, VideoReceiverFeedback>? OnVideoFeedback { get; set; }

    public void SetWanJitterMode(bool enabled)
    {
        List<VideoDisplayRenderer> renderers;
        lock (_lock)
        {
            _isWanMode = enabled;
            renderers = _entries.Values.Select(e => e.Renderer).ToList();
        }
        foreach (var r in renderers)
            r.SetWanJitterMode(enabled);
    }

    public VideoDisplayRenderer RendererFor(uint windowId)
    {
        lock (_lock)
        {
            _suppressedWindowIds.Remove(windowId);
            if (_entries.TryGetValue(windowId, out var existing))
                return existing.Renderer;

            var created = new VideoDisplayRenderer();
            created.SetWanJitterMode(_isWanMode);
            created.OnHevcUnsupported = wid => OnHevcUnsupported?.Invoke(wid);
            created.OnSoftwareCodecUnsupported = (wid, codec) => OnSoftwareCodecUnsupported?.Invoke(wid, codec);
            created.OnVideoFeedback = sample => OnVideoFeedback?.Invoke(windowId, sample);
            _entries[windowId] = new Entry { Renderer = created, Width = 0, Height = 0 };
            return created;
        }
    }

    public bool RouteAndEnqueue(EncodedVideoPacket packet)
    {
        VideoDisplayRenderer target;
        bool needsWindowSync = false;

        lock (_lock)
        {
            if (_suppressedWindowIds.Contains(packet.WindowId))
                return false;

            if (_entries.TryGetValue(packet.WindowId, out var existing))
            {
                if (existing.Width != packet.Width || existing.Height != packet.Height)
                {
                    existing.Width = packet.Width;
                    existing.Height = packet.Height;
                    needsWindowSync = true;
                }
                target = existing.Renderer;
            }
            else
            {
                uint windowId = packet.WindowId;
                var created = new VideoDisplayRenderer();
                created.SetWanJitterMode(_isWanMode);
                created.OnHevcUnsupported = wid => OnHevcUnsupported?.Invoke(wid);
                created.OnSoftwareCodecUnsupported = (wid, codec) => OnSoftwareCodecUnsupported?.Invoke(wid, codec);
                created.OnVideoFeedback = sample => OnVideoFeedback?.Invoke(windowId, sample);
                _entries[packet.WindowId] = new Entry
                {
                    Renderer = created,
                    Width = packet.Width,
                    Height = packet.Height
                };
                target = created;
                needsWindowSync = true;
                OpenUULogger.Shared.Debug("VIDEO", $"first_rx win={packet.WindowId} codec={packet.Codec} flags={packet.Flags} len={packet.Data.Length}");
            }
        }

        target.Enqueue(packet);
        return needsWindowSync;
    }

    public void Suppress(uint windowId)
    {
        VideoDisplayRenderer? removed = null;
        lock (_lock)
        {
            _suppressedWindowIds.Add(windowId);
            if (_entries.Remove(windowId, out var entry))
                removed = entry.Renderer;
        }
        removed?.Dispose();
    }

    public void Unsuppress(uint windowId)
    {
        lock (_lock)
        {
            _suppressedWindowIds.Remove(windowId);
        }
    }

    public void UnsuppressAll()
    {
        lock (_lock)
        {
            _suppressedWindowIds.Clear();
        }
    }

    public void Unregister(uint windowId)
    {
        VideoDisplayRenderer? removed = null;
        lock (_lock)
        {
            if (_entries.Remove(windowId, out var entry))
                removed = entry.Renderer;
        }
        removed?.Dispose();
    }

    public void Clear()
    {
        List<VideoDisplayRenderer> all;
        lock (_lock)
        {
            all = _entries.Values.Select(e => e.Renderer).ToList();
            _entries.Clear();
            _suppressedWindowIds.Clear();
        }
        foreach (var r in all)
            r.Dispose();
    }

    public void Dispose() => Clear();
}

/// <summary>
/// Low-latency Media Foundation H.264 / HEVC Annex-B decoder (<c>openuu_win_media.dll</c>) that decodes on
/// a dedicated background worker and updates a WPF <see cref="WriteableBitmap"/> cleanly.
/// </summary>
public sealed class VideoDisplayRenderer : IDisposable
{
    private readonly Channel<EncodedVideoPacket> _channel;
    private readonly CancellationTokenSource _cts = new();
    private readonly Task _workerTask;

    private WriteableBitmap? _bitmap;
    private int _bmpWidth;
    private int _bmpHeight;
    private volatile bool _isWanMode;
    private volatile bool _disposed;
    private long _uiPresentPendingSinceTicks;
    private long _lastReceivedTicks;
    private long _lastPresentedTicks;
    private long _lastQueueRecoveryTicks;
    private int _queueGeneration;
    private bool _waitingForQueueKeyframe;

    private byte[] _bgraStaging = Array.Empty<byte>();
    private int _stagingW;
    private int _stagingH;
    private (ushort Width, ushort Height) _stagingFrameSize;
    private readonly object _stagingLock = new();
    private static readonly SemaphoreSlim EnhancementSlot = new(1);
    private readonly DesktopSuperResolution _superResolution = new();
    private byte[][] _enhancementBuffers = [Array.Empty<byte>(), Array.Empty<byte>()];
    private byte[] _enhancementInput = Array.Empty<byte>();
    private volatile bool _enhancementEnabled;
    private double _enhancementTargetWidth;
    private double _enhancementTargetHeight;
    private long _enhancementCooldownUntilTicks;
    private int _enhancementCooldownMs = 2000;
    private int _enhancementWarmupFrames = 3;
    private int _enhancementSlowStreak;
    private int _enhancementBufferIndex;
    private byte[]? _enhancementReady;
    private int _enhancementOutputWidth;
    private int _enhancementOutputHeight;
    private long _lastEnhancementLogTicks;

    private static int _hevcProbeState = -1; // -1 = unknown, 0 = unsupported, 1 = supported

    /// <summary>
    /// Probes once whether Windows Media Foundation can instantiate an HEVC (codec=2) video decoder.
    /// </summary>
    public static bool ProbeHevcDecoderSupported()
    {
        int cached = Volatile.Read(ref _hevcProbeState);
        if (cached >= 0) return cached == 1;

        bool supported = false;
        try
        {
            OpenUUNativeMethods.openuu_media_startup();
            IntPtr dec = OpenUUNativeMethods.openuu_decoder_create(2);
            if (dec != IntPtr.Zero)
            {
                OpenUUNativeMethods.openuu_decoder_destroy(dec);
                supported = true;
            }
        }
        catch
        {
            supported = false;
        }

        Volatile.Write(ref _hevcProbeState, supported ? 1 : 0);
        OpenUULogger.Shared.Info("VIDEO", $"HEVC decoder capability probe: supported={supported}");
        return supported;
    }

    public static void MarkHevcDecoderUnsupported()
    {
        Volatile.Write(ref _hevcProbeState, 0);
    }

    public static bool ProbeVp9DecoderSupported()
    {
        return SoftwareVideoCodecs.IsAvailable(4);
    }

    private long _totalDecodedFrames;
    private int _hevcFallbackActive;
    public long TotalDecodedFrames => Interlocked.Read(ref _totalDecodedFrames);
    public bool IsHevcFallbackActive => Volatile.Read(ref _hevcFallbackActive) != 0;

    public Action<WriteableBitmap>? OnBitmapReplaced { get; set; }
    public Action? OnFrameSizePresented { get; set; }
    public Action<VideoStreamTelemetry>? OnTelemetryUpdated { get; set; }
    public Action<uint>? OnRequestKeyframe { get; set; }
    public Action<uint>? OnHevcUnsupported { get; set; }
    public Action<uint, byte>? OnSoftwareCodecUnsupported { get; set; }
    public Action<VideoReceiverFeedback>? OnVideoFeedback { get; set; }

    private readonly object _feedbackLock = new();
    private long _feedbackWindowStartTicks;
    private int _feedbackReceivedPackets;
    private int _feedbackDroppedPackets;
    private int _feedbackCoalescedPresents;

    public WriteableBitmap? CurrentBitmap => _bitmap;
    public (ushort Width, ushort Height) PresentedFrameSize { get; private set; }
    public bool EnhancementEnabled => _enhancementEnabled;
    public bool HasRecentInput => IsRecent(Volatile.Read(ref _lastReceivedTicks));
    public bool HasRecentPicture => IsRecent(Volatile.Read(ref _lastPresentedTicks));

    private static bool IsRecent(long timestamp) =>
        timestamp != 0 && Stopwatch.GetElapsedTime(timestamp).TotalMilliseconds < 650;

    public void SetEnhancement(bool enabled, double targetWidth, double targetHeight)
    {
        lock (_stagingLock)
        {
            bool wasEnabled = _enhancementEnabled;
            _enhancementEnabled = enabled;
            _enhancementTargetWidth = Math.Max(0, targetWidth);
            _enhancementTargetHeight = Math.Max(0, targetHeight);
            if (!enabled)
            {
                _enhancementReady = null;
                _enhancementOutputWidth = 0;
                _enhancementOutputHeight = 0;
                return;
            }
            if (!wasEnabled)
            {
                _enhancementWarmupFrames = 3;
                _enhancementSlowStreak = 0;
                _enhancementCooldownMs = 2000;
                _enhancementCooldownUntilTicks = 0;
            }
        }
    }

    private bool MaybeEnhanceFrame(int width, int height)
    {
        if (!_enhancementEnabled || (_channel.Reader.CanCount && _channel.Reader.Count != 0) || !EnhancementSlot.Wait(0))
            return false;
        try
        {
            int sourceLength;
            lock (_stagingLock)
            {
                if (!_enhancementEnabled || Stopwatch.GetTimestamp() < _enhancementCooldownUntilTicks ||
                    !DesktopSuperResolution.IsEligible(width, height, _enhancementTargetWidth, _enhancementTargetHeight))
                    return false;
                sourceLength = width * height * 4;
                if (_bgraStaging.Length < sourceLength)
                    return false;
                if (_enhancementInput.Length < sourceLength)
                    _enhancementInput = new byte[sourceLength];
                Buffer.BlockCopy(_bgraStaging, 0, _enhancementInput, 0, sourceLength);
            }

            int bufferIndex = _enhancementBufferIndex;
            _enhancementBufferIndex = 1 - bufferIndex;
            int required = sourceLength * 4;
            byte[] target = _enhancementBuffers[bufferIndex];
            if (target.Length < required)
            {
                target = new byte[required];
                _enhancementBuffers[bufferIndex] = target;
            }

            long started = Stopwatch.GetTimestamp();
            _superResolution.Enhance(_enhancementInput.AsSpan(0, sourceLength), width, height, target);
            double elapsedMs = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
            lock (_stagingLock)
            {
                if (!_enhancementEnabled ||
                    !DesktopSuperResolution.IsEligible(width, height, _enhancementTargetWidth, _enhancementTargetHeight))
                    return false;
                if (_enhancementWarmupFrames > 0)
                    _enhancementWarmupFrames--;
                else
                    _enhancementSlowStreak = elapsedMs > 12 ? _enhancementSlowStreak + 1 : 0;

                if (_enhancementSlowStreak < 2)
                {
                    _enhancementReady = target;
                    _enhancementOutputWidth = width * 2;
                    _enhancementOutputHeight = height * 2;
                    return true;
                }
                _enhancementSlowStreak = 0;
            }
            DegradeEnhancement($"frame {width}x{height} took {elapsedMs:F1} ms");
        }
        catch (Exception ex)
        {
            DegradeEnhancement(ex.Message);
        }
        finally
        {
            EnhancementSlot.Release();
        }
        return false;
    }

    private void DegradeEnhancement(string reason)
    {
        lock (_stagingLock)
        {
            _enhancementReady = null;
            _enhancementOutputWidth = 0;
            _enhancementOutputHeight = 0;
            _enhancementCooldownUntilTicks =
                Stopwatch.GetTimestamp() + _enhancementCooldownMs * Stopwatch.Frequency / 1000;
            _enhancementCooldownMs = Math.Min(30000, _enhancementCooldownMs * 2);
        }
        long now = Stopwatch.GetTimestamp();
        if (now - _lastEnhancementLogTicks < Stopwatch.Frequency * 5)
            return;
        _lastEnhancementLogTicks = now;
        OpenUULogger.Shared.Warn("VIDEO", $"AI enhancement paused; showing source frames: {reason}");
    }

    public VideoDisplayRenderer()
    {
        _channel = Channel.CreateBounded<EncodedVideoPacket>(new BoundedChannelOptions(96)
        {
            FullMode = BoundedChannelFullMode.Wait,
            SingleReader = false,
            SingleWriter = false
        });
        _workerTask = Task.Factory.StartNew(
            DecodeLoopAsync,
            _cts.Token,
            TaskCreationOptions.LongRunning,
            TaskScheduler.Default
        ).Unwrap();
    }

    public void SetWanJitterMode(bool enabled) => _isWanMode = enabled;

    public void Enqueue(EncodedVideoPacket packet)
    {
        if (_disposed) return;
        bool requestKeyframe = false;
        lock (_feedbackLock)
        {
            long now = Stopwatch.GetTimestamp();
            Volatile.Write(ref _lastReceivedTicks, now);
            if (_feedbackWindowStartTicks == 0)
                _feedbackWindowStartTicks = packet.ReceivedAtTicks;
            _feedbackReceivedPackets++;
            if (!_waitingForQueueKeyframe)
            {
                if (_channel.Writer.TryWrite(packet) || _disposed) return;

                _waitingForQueueKeyframe = true;
                Interlocked.Increment(ref _queueGeneration);
                while (_channel.Reader.TryRead(out _))
                    _feedbackDroppedPackets++;
            }

            if ((packet.Flags & 0x01) != 0 && _channel.Writer.TryWrite(packet))
            {
                _waitingForQueueKeyframe = false;
                _lastQueueRecoveryTicks = 0;
                return;
            }

            _feedbackDroppedPackets++;
            if (_lastQueueRecoveryTicks == 0 || Stopwatch.GetElapsedTime(_lastQueueRecoveryTicks, now).TotalMilliseconds >= 500)
            {
                _lastQueueRecoveryTicks = now;
                requestKeyframe = true;
            }
        }
        if (requestKeyframe) OnRequestKeyframe?.Invoke(packet.WindowId);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _channel.Writer.TryComplete();
        _cts.Cancel();
    }

    private async Task DecodeLoopAsync()
    {
        OpenUUNativeMethods.openuu_media_startup();

        IntPtr decoder = IntPtr.Zero;
        byte activeCodec = 0;
        bool hevcCreateFailed = false;
        bool hevcFallbackReported = false;
        int consecutiveHevcKeyframeErrors = 0;
        var softwareDisabled = new HashSet<byte>();
        int consecutiveVp9KeyframeErrors = 0;
        int vp9Width = 0;
        int vp9Height = 0;
        bool vp9Chroma444 = false;

        var sw = Stopwatch.StartNew();
        long statsWindowStartMs = 0;
        int statsFramesInWindow = 0;
        long statsBytesInWindow = 0;
        double statsDecodeMsSum = 0;
        int statsSkippedFrames = 0;
        long lastArrivalMs = 0;
        int maxGapMsInWindow = 0;
        ulong firstHostPtsUs = 0;
        ulong lastHostPtsUs = 0;
        double feedbackMaxRenderQueueMs = 0;
        int feedbackSkipped = 0;
        bool unsupportedCodecWarned = false;

        void DisableSoftwareCodec(uint windowId, byte codec)
        {
            if (!softwareDisabled.Add(codec)) return;
            if (decoder != IntPtr.Zero && activeCodec == codec)
                DestroyDecoder(ref decoder, ref activeCodec);
            OpenUULogger.Shared.Warn("VIDEO", $"{SoftwareVideoCodecs.Name(codec)} decode failed; requesting codec fallback");
            OnSoftwareCodecUnsupported?.Invoke(windowId, codec);
        }

        try
        {
            var reader = _channel.Reader;
            while (await reader.WaitToReadAsync(_cts.Token).ConfigureAwait(false))
            {
                // Drain burst queue: if a newer IDR keyframe is already queued behind old frames, jump straight to it!
                var batch = new List<EncodedVideoPacket>(8);
                int generation;
                lock (_feedbackLock)
                {
                    generation = _queueGeneration;
                    while (reader.TryRead(out var pkt))
                        batch.Add(pkt);
                }

                int startIdx = 0;
                int maxBurst = _isWanMode ? 5 : 3;
                if (batch.Count > maxBurst)
                {
                    for (int i = batch.Count - 1; i > 0; i--)
                    {
                        if ((batch[i].Flags & 0x01) != 0)
                        {
                            statsSkippedFrames += i;
                            feedbackSkipped += i;
                            startIdx = i;
                            break;
                        }
                    }
                }

                for (int i = startIdx; i < batch.Count; i++)
                {
                    if (_cts.IsCancellationRequested) break;
                    if (generation != Volatile.Read(ref _queueGeneration))
                    {
                        statsSkippedFrames += batch.Count - i;
                        feedbackSkipped += batch.Count - i;
                        break;
                    }
                    var packet = batch[i];
                    if (packet.Data.Length == 0) continue;

                    if (packet.Codec is not (1 or 2 or 3 or 4 or 5))
                    {
                        feedbackSkipped++;
                        if (!unsupportedCodecWarned)
                        {
                            unsupportedCodecWarned = true;
                            OpenUULogger.Shared.Warn("VIDEO", $"unsupported codec={packet.Codec} win={packet.WindowId}");
                        }
                        continue;
                    }
                    byte pktCodec = packet.Codec;
                    bool isSoftware = SoftwareVideoCodecs.IsSoftware(pktCodec);
                    int packetVp9Width = 0;
                    int packetVp9Height = 0;
                    bool packetVp9Chroma444 = false;
                    if (isSoftware &&
                        (!TryParseSoftwarePayload(
                            packet.Data,
                            packet.Flags,
                            out packetVp9Width,
                            out packetVp9Height,
                            out packetVp9Chroma444
                        )))
                    {
                        feedbackSkipped++;
                        OnRequestKeyframe?.Invoke(packet.WindowId);
                        continue;
                    }

                    double renderQueueMs = Math.Max(0, Stopwatch.GetElapsedTime(packet.ReceivedAtTicks).TotalMilliseconds);
                    feedbackMaxRenderQueueMs = Math.Max(feedbackMaxRenderQueueMs, renderQueueMs);

                    // Deduplicate repeated HEVC packets after decoder creation/decode fallback has already fired
                    if (pktCodec == 2 && hevcCreateFailed)
                        continue;
                    if (isSoftware && softwareDisabled.Contains(pktCodec))
                        continue;

                    if (pktCodec == 1 && hevcCreateFailed)
                    {
                        hevcCreateFailed = false;
                        consecutiveHevcKeyframeErrors = 0;
                        Volatile.Write(ref _hevcFallbackActive, 0);
                    }

                    bool keyframe = (packet.Flags & 0x01) != 0;
                    bool vp9FormatChanged = isSoftware &&
                        decoder != IntPtr.Zero &&
                        SoftwareVideoCodecs.IsSoftware(activeCodec) &&
                        (vp9Width != packetVp9Width ||
                         vp9Height != packetVp9Height ||
                         vp9Chroma444 != packetVp9Chroma444);
                    bool needsNewDecoder = decoder == IntPtr.Zero || activeCodec != pktCodec || vp9FormatChanged;
                    if (needsNewDecoder && (isSoftware || SoftwareVideoCodecs.IsSoftware(activeCodec)) && !keyframe)
                    {
                        feedbackSkipped++;
                        OnRequestKeyframe?.Invoke(packet.WindowId);
                        continue;
                    }
                    if (needsNewDecoder)
                    {
                        IntPtr newDecoder;
                        if (isSoftware)
                        {
                            if (!SoftwareVideoCodecs.IsAvailable(pktCodec))
                            {
                                DisableSoftwareCodec(packet.WindowId, pktCodec);
                                continue;
                            }
                            newDecoder = OpenUUNativeMethods.openuu_video_decoder_create(
                                pktCodec,
                                packetVp9Width,
                                packetVp9Height,
                                packetVp9Chroma444
                            );
                        }
                        else
                        {
                            newDecoder = OpenUUNativeMethods.openuu_decoder_create(pktCodec);
                        }
                        if (newDecoder == IntPtr.Zero)
                        {
                            if (isSoftware)
                            {
                                DisableSoftwareCodec(packet.WindowId, pktCodec);
                            }
                            else if (pktCodec == 2)
                            {
                                hevcCreateFailed = true;
                                Volatile.Write(ref _hevcFallbackActive, 1);
                                MarkHevcDecoderUnsupported();
                                if (!hevcFallbackReported)
                                {
                                    hevcFallbackReported = true;
                                    OpenUULogger.Shared.Warn("VIDEO", L10n.T("video.hevc_missing"));
                                    OnHevcUnsupported?.Invoke(packet.WindowId);
                                }
                            }
                            continue;
                        }
                        DestroyDecoder(ref decoder, ref activeCodec);
                        decoder = newDecoder;
                        activeCodec = pktCodec;
                        consecutiveVp9KeyframeErrors = 0;
                        if (isSoftware)
                        {
                            vp9Width = packetVp9Width;
                            vp9Height = packetVp9Height;
                            vp9Chroma444 = packetVp9Chroma444;
                        }
                    }

                    double t0 = sw.Elapsed.TotalMilliseconds;
                    int rc = isSoftware
                        ? DecodeSoftwarePacket(decoder, packet, packetVp9Width, packetVp9Height, out int decW, out int decH)
                        : DecodeNativePacket(decoder, packet, out decW, out decH);

                    double decodeMs = Math.Max(0.01, sw.Elapsed.TotalMilliseconds - t0);

                    if (rc < 0)
                    {
                        if (isSoftware && keyframe)
                        {
                            consecutiveVp9KeyframeErrors++;
                            if (consecutiveVp9KeyframeErrors >= 3)
                            {
                                DisableSoftwareCodec(packet.WindowId, pktCodec);
                                continue;
                            }
                        }
                        else if (activeCodec == 2 && Interlocked.Read(ref _totalDecodedFrames) == 0 && keyframe)
                        {
                            consecutiveHevcKeyframeErrors++;
                            if (consecutiveHevcKeyframeErrors >= 3)
                            {
                                OpenUUNativeMethods.openuu_decoder_destroy(decoder);
                                decoder = IntPtr.Zero;
                                hevcCreateFailed = true;
                                Volatile.Write(ref _hevcFallbackActive, 1);
                                MarkHevcDecoderUnsupported();
                                if (!hevcFallbackReported)
                                {
                                    hevcFallbackReported = true;
                                    OpenUULogger.Shared.Warn("VIDEO", L10n.T("video.hevc_missing"));
                                    OnHevcUnsupported?.Invoke(packet.WindowId);
                                }
                                continue;
                            }
                        }
                        OnRequestKeyframe?.Invoke(packet.WindowId);
                        feedbackSkipped++;
                        continue;
                    }

                    if (rc == 1 && decW > 0 && decH > 0)
                    {
                        consecutiveHevcKeyframeErrors = 0;
                        Volatile.Write(ref _hevcFallbackActive, 0);
                        if (isSoftware)
                            consecutiveVp9KeyframeErrors = 0;
                        long total = Interlocked.Increment(ref _totalDecodedFrames);
                        if (total == 1 || total == 5 || total % 60 == 0)
                        {
                            OpenUULogger.Shared.Debug("VIDEO", $"win={packet.WindowId} decoded_frames={total} res={decW}x{decH} decodeMs={decodeMs:F2}");
                        }

                        bool enhanced = MaybeEnhanceFrame(decW, decH);
                        ScheduleUiPresent();

                        long nowMs = sw.ElapsedMilliseconds;
                        if (statsWindowStartMs == 0)
                            statsWindowStartMs = nowMs;
                        if (lastArrivalMs > 0)
                        {
                            int gap = (int)(nowMs - lastArrivalMs);
                            if (gap is > 0 and < 1500)
                                maxGapMsInWindow = Math.Max(maxGapMsInWindow, gap);
                        }
                        lastArrivalMs = nowMs;

                        if (packet.TimestampUs > 0)
                        {
                            if (firstHostPtsUs == 0) firstHostPtsUs = packet.TimestampUs;
                            lastHostPtsUs = packet.TimestampUs;
                        }

                        statsFramesInWindow++;
                        statsBytesInWindow += packet.Data.Length;
                        statsDecodeMsSum += decodeMs;

                        double elapsedSec = (nowMs - statsWindowStartMs) / 1000.0;
                        if (elapsedSec >= 0.45)
                        {
                            int fps = (int)Math.Round(statsFramesInWindow / elapsedSec);
                            int hostFps = fps;
                            if (lastHostPtsUs > firstHostPtsUs && statsFramesInWindow > 1)
                            {
                                double hostSpan = (lastHostPtsUs - firstHostPtsUs) / 1_000_000.0;
                                if (hostSpan > 0.05)
                                    hostFps = (int)Math.Round((statsFramesInWindow - 1) / hostSpan);
                            }
                            double mbps = (statsBytesInWindow * 8.0) / (elapsedSec * 1_000_000.0);
                            double avgDec = statsDecodeMsSum / Math.Max(1, statsFramesInWindow);
                            int logW = Math.Max(1, packet.Width / 2);
                            int logH = Math.Max(1, packet.Height / 2);
                            double scale = (double)decW / logW;

                            string codecName = packet.Codec switch
                            {
                                2 => "HEVC",
                                3 or 4 or 5 => SoftwareVideoCodecs.Name(packet.Codec) + (packetVp9Chroma444 ? " 4:4:4" : ""),
                                _ => "H.264"
                            };
                            var snap = new VideoStreamTelemetry(
                                CodecName: enhanced ? $"{codecName} AI 2×" : codecName,
                                Fps: fps,
                                HostFps: hostFps,
                                MaxGapMs: maxGapMsInWindow,
                                BitrateMbps: mbps,
                                EncodedWidth: decW,
                                EncodedHeight: decH,
                                LogicalWidth: logW,
                                LogicalHeight: logH,
                                ScaleRatio: scale,
                                AvgDecodeMs: avgDec,
                                LastFrameBytes: packet.Data.Length,
                                IsLastKeyframe: (packet.Flags & 0x01) != 0,
                                SkippedBurstFrames: statsSkippedFrames
                            );

                            statsWindowStartMs = nowMs;
                            statsFramesInWindow = 0;
                            statsBytesInWindow = 0;
                            statsDecodeMsSum = 0;
                            maxGapMsInWindow = 0;
                            firstHostPtsUs = 0;
                            lastHostPtsUs = 0;

                            OnTelemetryUpdated?.Invoke(snap);
                        }

                    }
                }

                MaybeSendFeedback(ref feedbackMaxRenderQueueMs, ref feedbackSkipped);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("VIDEO", $"DecodeLoop exception: {ex}");
        }
        finally
        {
            DestroyDecoder(ref decoder, ref activeCodec);
        }
    }

    private void ScheduleUiPresent()
    {
        if (_disposed) return;
        long pendingSince = Interlocked.CompareExchange(
            ref _uiPresentPendingSinceTicks,
            Stopwatch.GetTimestamp(),
            0
        );
        if (pendingSince != 0)
        {
            if (Stopwatch.GetElapsedTime(pendingSince).TotalMilliseconds >= 80)
            {
                lock (_feedbackLock)
                    _feedbackCoalescedPresents++;
            }
            return;
        }

        var app = System.Windows.Application.Current;
        if (app?.Dispatcher == null)
        {
            Interlocked.Exchange(ref _uiPresentPendingSinceTicks, 0);
            return;
        }

        app.Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Render, () =>
        {
            Interlocked.Exchange(ref _uiPresentPendingSinceTicks, 0);
            if (_disposed) return;

            bool frameSizeChanged;
            lock (_stagingLock)
            {
                if (_stagingW <= 0 || _stagingH <= 0 || _bgraStaging.Length < _stagingW * _stagingH * 4)
                    return;

                byte[]? enhancedFrame = _enhancementEnabled ? _enhancementReady : null;
                var pixels = enhancedFrame ?? _bgraStaging;
                int width = enhancedFrame == null ? _stagingW : _enhancementOutputWidth;
                int height = enhancedFrame == null ? _stagingH : _enhancementOutputHeight;
                if (_bitmap == null || _bmpWidth != width || _bmpHeight != height)
                {
                    _bmpWidth = width;
                    _bmpHeight = height;
                    _bitmap = new WriteableBitmap(_bmpWidth, _bmpHeight, 96, 96, PixelFormats.Bgra32, null);
                    OnBitmapReplaced?.Invoke(_bitmap);
                }

                _bitmap.Lock();
                try
                {
                    unsafe
                    {
                        int srcStride = _bmpWidth * 4;
                        int dstStride = _bitmap.BackBufferStride;
                        byte* pDst = (byte*)_bitmap.BackBuffer;
                        fixed (byte* pSrc = pixels)
                        {
                            if (srcStride == dstStride)
                            {
                                Buffer.MemoryCopy(pSrc, pDst, (long)dstStride * _bmpHeight, (long)srcStride * _bmpHeight);
                            }
                            else
                            {
                                for (int y = 0; y < _bmpHeight; y++)
                                {
                                    Buffer.MemoryCopy(
                                        pSrc + (long)y * srcStride,
                                        pDst + (long)y * dstStride,
                                        dstStride,
                                        srcStride
                                    );
                                }
                            }
                        }
                    }
                    _bitmap.AddDirtyRect(new Int32Rect(0, 0, _bmpWidth, _bmpHeight));
                }
                finally
                {
                    _bitmap.Unlock();
                }
                frameSizeChanged = PresentedFrameSize != _stagingFrameSize;
                PresentedFrameSize = _stagingFrameSize;
                Volatile.Write(ref _lastPresentedTicks, Stopwatch.GetTimestamp());
            }
            if (frameSizeChanged)
                OnFrameSizePresented?.Invoke();
        });
    }

    private void MaybeSendFeedback(ref double maxRenderQueueMs, ref int skipped)
    {
        int received;
        int dropped;
        int coalesced;
        double elapsed;
        lock (_feedbackLock)
        {
            if (_feedbackWindowStartTicks == 0) return;
            elapsed = Stopwatch.GetElapsedTime(_feedbackWindowStartTicks).TotalSeconds;
            if (elapsed < 2) return;

            received = _feedbackReceivedPackets;
            dropped = _feedbackDroppedPackets;
            coalesced = _feedbackCoalescedPresents;
            _feedbackReceivedPackets = 0;
            _feedbackDroppedPackets = 0;
            _feedbackCoalescedPresents = 0;
            _feedbackWindowStartTicks = 0;
        }

        if (received < 2)
        {
            maxRenderQueueMs = 0;
            skipped = 0;
            return;
        }

        OnVideoFeedback?.Invoke(new VideoReceiverFeedback(
            ReceivedFps: (uint)Math.Clamp((int)Math.Round(received / elapsed), 0, 1000),
            RenderQueueMs: (uint)Math.Clamp((int)Math.Round(maxRenderQueueMs), 0, int.MaxValue),
            DisplayQueueMs: 0,
            SkippedFrames: (uint)Math.Min(uint.MaxValue, (long)skipped + dropped),
            RendererStalls: (uint)Math.Min(uint.MaxValue, coalesced)
        ));

        maxRenderQueueMs = 0;
        skipped = 0;
    }

    private static bool TryParseSoftwarePayload(byte[] data, byte flags, out int width, out int height, out bool chroma444)
    {
        width = 0;
        height = 0;
        chroma444 = false;
        if (data.Length <= 4) return false;
        width = data[0] << 8 | data[1];
        height = data[2] << 8 | data[3];
        chroma444 = (flags & 0x04) != 0;
        return width is >= 2 and <= 3840 &&
               height is >= 2 and <= 3840 &&
               width % 2 == 0 &&
               height % 2 == 0;
    }

    private static void DestroyDecoder(ref IntPtr decoder, ref byte codec)
    {
        if (decoder == IntPtr.Zero) return;
        if (SoftwareVideoCodecs.IsSoftware(codec))
            OpenUUNativeMethods.openuu_video_decoder_destroy(decoder);
        else
            OpenUUNativeMethods.openuu_decoder_destroy(decoder);
        decoder = IntPtr.Zero;
        codec = 0;
    }

    private int DecodeSoftwarePacket(
        IntPtr decoder,
        EncodedVideoPacket packet,
        int width,
        int height,
        out int decW,
        out int decH
    )
    {
        decW = width;
        decH = height;
        int required = width * height * 4;
        lock (_stagingLock)
        {
            byte[] target = _bgraStaging;
            bool replaceStaging = _stagingW != width || _stagingH != height || _bgraStaging.Length != required;
            if (replaceStaging)
                target = new byte[required];

            if (!OpenUUNativeMethods.openuu_video_decoder_decode_bgra(
                    decoder,
                    packet.Data,
                    (nuint)packet.Data.Length,
                    target,
                    (nuint)target.Length
                ))
            {
                return -1;
            }

            if (replaceStaging)
            {
                _bgraStaging = target;
                _stagingW = width;
                _stagingH = height;
            }
            _enhancementReady = null;
            _stagingFrameSize = (
                packet.Width > 0 ? packet.Width : (ushort)width,
                packet.Height > 0 ? packet.Height : (ushort)height
            );
        }
        return 1;
    }

    private unsafe int DecodeNativePacket(IntPtr decoder, EncodedVideoPacket packet, out int decW, out int decH)
    {
        decW = 0;
        decH = 0;
        int rc;
        lock (_stagingLock)
        {
            fixed (byte* pIn = packet.Data)
            fixed (byte* pOut = _bgraStaging)
            {
                rc = OpenUUNativeMethods.openuu_decoder_decode_annexb(
                    decoder,
                    pIn,
                    packet.Data.Length,
                    packet.TimestampUs,
                    _bgraStaging.Length > 0 ? pOut : null,
                    _stagingW * 4,
                    _bgraStaging.Length,
                    out decW,
                    out decH
                );
            }

            if (decW > 0 && decH > 0 &&
                (rc == 2 || (rc == 1 && (_stagingW != decW || _stagingH != decH))))
            {
                _stagingW = decW;
                _stagingH = decH;
                _bgraStaging = new byte[decW * decH * 4];
                fixed (byte* pOut2 = _bgraStaging)
                {
                    rc = OpenUUNativeMethods.openuu_decoder_copy_last_bgra(
                        decoder,
                        pOut2,
                        decW * 4,
                        _bgraStaging.Length
                    );
                }
            }
            if (rc == 1 && decW > 0 && decH > 0)
            {
                _enhancementReady = null;
                _stagingFrameSize = (packet.Width, packet.Height);
            }
        }
        return rc;
    }
}
