using System.Buffers;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;

namespace OpenUU.Client;

/// <summary>
/// 会话录像：复用 Windows Media Foundation Sink Writer 输出 H.264 + AAC-LC 的 MP4。
/// 视频帧来自已渲染的 WriteableBitmap；音频来自 AudioStreamPlayer 解码后的 PCM16。
/// 分辨率变化时自动结束当前分段并开启 part2，避免 Sink Writer 中途改 frame size。
/// </summary>
public sealed class SessionRecorder : IDisposable
{
    private const int DefaultAudioRate = 48_000;
    private const int DefaultAudioChannels = 2;

    private readonly BlockingCollection<RecordItem> _queue = new(new ConcurrentQueue<RecordItem>(), 180);
    private readonly Stopwatch _clock = new();
    private CancellationTokenSource? _cts;
    private Task? _worker;
    private string _basePath = "";
    private int _fps = 30;
    private int _part;
    private long _droppedFrames;
    private bool _audioDisabled;

    public bool IsRecording { get; private set; }
    public long DroppedFrames => Interlocked.Read(ref _droppedFrames);
    public event Action<string>? Status;

    public bool Start(string path, int fps = 30)
    {
        if (IsRecording) return false;
        if (string.IsNullOrWhiteSpace(path)) return false;

        try
        {
            if (NativeRecorder.openuu_recorder_available() != 1)
            {
                Status?.Invoke("Media Foundation Sink Writer is unavailable");
                return false;
            }
        }
        catch (Exception ex)
        {
            Status?.Invoke($"Recording is unavailable: {ex.Message}");
            return false;
        }

        _basePath = path;
        _fps = Math.Clamp(fps, 10, 120);
        _part = 0;
        _droppedFrames = 0;
        _audioDisabled = false;
        _clock.Restart();
        _cts = new CancellationTokenSource();
        IsRecording = true;
        _worker = Task.Factory.StartNew(
            () => WorkerLoop(_cts.Token),
            _cts.Token,
            TaskCreationOptions.LongRunning,
            TaskScheduler.Default
        );
        Status?.Invoke($"Recording started: {path}");
        return true;
    }

    public void WriteVideo(WriteableBitmap bitmap)
    {
        if (!IsRecording || bitmap.PixelWidth < 2 || bitmap.PixelHeight < 2) return;
        try
        {
            int width = bitmap.PixelWidth;
            int height = bitmap.PixelHeight;
            int stride = width * 4;
            var pixels = ArrayPool<byte>.Shared.Rent(stride * height);
            bitmap.CopyPixels(pixels, stride, 0);
            if (!_queue.TryAdd(new VideoItem(pixels, width, height, TimestampUs())))
            {
                ArrayPool<byte>.Shared.Return(pixels);
                Interlocked.Increment(ref _droppedFrames);
            }
        }
        catch
        {
            Interlocked.Increment(ref _droppedFrames);
        }
    }

    public void WriteAudio(short[] samples, int sampleCount, int sampleRate, int channels)
    {
        if (!IsRecording || _audioDisabled || samples.Length == 0 || sampleCount <= 0) return;
        int count = Math.Min(sampleCount, samples.Length);
        var copy = new short[count];
        Array.Copy(samples, copy, count);
        if (!_queue.TryAdd(new AudioItem(copy, sampleRate, channels, TimestampUs())))
            _audioDisabled = true;
    }

    public Task StopAsync()
    {
        if (!IsRecording) return Task.CompletedTask;
        IsRecording = false;
        _queue.CompleteAdding();
        return _worker ?? Task.CompletedTask;
    }

    public void Stop()
    {
        try { StopAsync().Wait(2_000); } catch { }
    }

    public void Dispose()
    {
        Stop();
        _cts?.Cancel();
        _cts?.Dispose();
        _cts = null;
        _queue.Dispose();
    }

    private void WorkerLoop(CancellationToken token)
    {
        IntPtr recorder = IntPtr.Zero;
        int recorderWidth = 0;
        int recorderHeight = 0;
        ulong partStartUs = 0;
        try
        {
            foreach (var item in _queue.GetConsumingEnumerable(token))
            {
                if (item is VideoItem video)
                {
                    if (recorder == IntPtr.Zero || recorderWidth != video.Width || recorderHeight != video.Height)
                    {
                        if (recorder != IntPtr.Zero)
                        {
                            NativeRecorder.openuu_recorder_destroy(recorder);
                            recorder = IntPtr.Zero;
                        }
                        recorderWidth = video.Width;
                        recorderHeight = video.Height;
                        partStartUs = video.TimestampUs;
                        string partPath = NextPartPath();
                        int bitrate = Math.Clamp(
                            video.Width * video.Height * _fps / 6,
                            4_000_000,
                            40_000_000
                        );
                        recorder = NativeRecorder.openuu_recorder_create(
                            partPath,
                            video.Width,
                            video.Height,
                            _fps,
                            bitrate,
                            DefaultAudioRate,
                            DefaultAudioChannels
                        );
                        if (recorder == IntPtr.Zero)
                        {
                            Status?.Invoke("Failed to create recording output");
                            ArrayPool<byte>.Shared.Return(video.Pixels);
                            continue;
                        }
                        Status?.Invoke($"Recording segment: {partPath}");
                    }

                    int rc = NativeRecorder.openuu_recorder_write_video(
                        recorder,
                        video.Pixels,
                        video.Width * 4,
                        video.Width,
                        video.Height,
                        video.TimestampUs >= partStartUs ? video.TimestampUs - partStartUs : 0
                    );
                    if (rc < 0)
                        Status?.Invoke($"Video write failed: {rc}");
                    ArrayPool<byte>.Shared.Return(video.Pixels);
                }
                else if (item is AudioItem audio && recorder != IntPtr.Zero)
                {
                    int rc = NativeRecorder.openuu_recorder_write_audio(
                        recorder,
                        audio.Samples,
                        audio.Samples.Length,
                        audio.SampleRate,
                        audio.Channels,
                        audio.TimestampUs >= partStartUs ? audio.TimestampUs - partStartUs : 0
                    );
                    if (rc == -3)
                    {
                        _audioDisabled = true;
                        Status?.Invoke("Recording audio format is unsupported; continuing video-only");
                    }
                    else if (rc < 0)
                    {
                        _audioDisabled = true;
                        Status?.Invoke($"Audio write failed: {rc}; continuing video-only");
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            Status?.Invoke($"Recording stopped: {ex.Message}");
        }
        finally
        {
            if (recorder != IntPtr.Zero)
                NativeRecorder.openuu_recorder_destroy(recorder);
            Status?.Invoke("Recording finished");
        }
    }

    private string NextPartPath()
    {
        _part++;
        if (_part == 1) return _basePath;
        string directory = Path.GetDirectoryName(_basePath) ?? "";
        string name = Path.GetFileNameWithoutExtension(_basePath);
        string extension = Path.GetExtension(_basePath);
        if (string.IsNullOrEmpty(extension)) extension = ".mp4";
        return Path.Combine(directory, $"{name}-part{_part}{extension}");
    }

    private ulong TimestampUs() =>
        (ulong)Math.Max(0, _clock.Elapsed.TotalMilliseconds * 1_000.0);

    private abstract record RecordItem(ulong TimestampUs);
    private sealed record VideoItem(byte[] Pixels, int Width, int Height, ulong TimestampUs)
        : RecordItem(TimestampUs);
    private sealed record AudioItem(short[] Samples, int SampleRate, int Channels, ulong TimestampUs)
        : RecordItem(TimestampUs);

    private static class NativeRecorder
    {
        private const string Dll = "openuu_win_media";
        private const CallingConvention Cdecl = CallingConvention.Cdecl;

        [DllImport(Dll, CallingConvention = Cdecl)]
        internal static extern int openuu_recorder_available();

        [DllImport(Dll, CallingConvention = Cdecl, CharSet = CharSet.Unicode, ExactSpelling = true)]
        internal static extern IntPtr openuu_recorder_create(
            string path,
            int width,
            int height,
            int fps,
            int videoBitrateBps,
            int audioSampleRate,
            int audioChannels
        );

        [DllImport(Dll, CallingConvention = Cdecl)]
        internal static extern int openuu_recorder_write_video(
            IntPtr recorder,
            byte[] bgra,
            int stride,
            int width,
            int height,
            ulong timestampUs
        );

        [DllImport(Dll, CallingConvention = Cdecl)]
        internal static extern int openuu_recorder_write_audio(
            IntPtr recorder,
            short[] pcm16,
            int sampleCount,
            int sampleRate,
            int channels,
            ulong timestampUs
        );

        [DllImport(Dll, CallingConvention = Cdecl)]
        internal static extern void openuu_recorder_destroy(IntPtr recorder);
    }
}
