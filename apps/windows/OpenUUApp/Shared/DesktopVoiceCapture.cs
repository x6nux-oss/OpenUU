using System.Runtime.InteropServices;
using System.Threading.Channels;

namespace OpenUU.Shared;

/// <summary>
/// Windows 控制端双向语音的本地麦克风采集。
///
/// 使用 WinMM 的 waveIn 回调模式，固定输出 PCM16 LE、单声道、16 kHz 的语音帧：
/// codec=1（PCM S16LE）、flags=0x04（voice）。每个 native 缓冲约 20ms，发送在独立线程完成，
/// 避免音频驱动回调被网络发送阻塞。
/// </summary>
public sealed class DesktopVoiceCapture : IDisposable
{
    private readonly object _gate = new();
    private CaptureSession? _session;
    private bool _disposed;

    public bool IsRunning
    {
        get
        {
            lock (_gate)
                return _session?.IsRunning == true;
        }
    }

    /// <summary>启动默认输入设备的麦克风采集。重复调用或设备不可用时返回 false。</summary>
    public bool Start(Action<EncodedAudioPacket> send)
    {
        ArgumentNullException.ThrowIfNull(send);

        lock (_gate)
        {
            if (_disposed || _session != null) return false;

            var session = new CaptureSession(send);
            if (!session.Start())
            {
                session.Dispose();
                return false;
            }

            _session = session;
            return true;
        }
    }

    /// <summary>停止采集；可重复调用，并会等待 native 回调退出后再释放缓冲。</summary>
    public void Stop()
    {
        CaptureSession? session;
        lock (_gate)
        {
            session = _session;
            _session = null;
        }

        session?.Dispose();
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }

        Stop();
    }

    private sealed class CaptureSession : IDisposable
    {
        private const uint WaveMapper = 0xFFFF_FFFF;
        private const uint CallbackFunction = 0x0003_0000;
        private const ushort WaveFormatPcm = 1;
        private const uint WimData = 0x03C0;
        private const uint NoError = 0;

        private const byte PcmS16LeCodec = 1;
        private const byte VoiceFlag = 0x04;
        private const uint SampleRate = 16_000;
        private const ushort Channels = 1;
        private const ushort BitsPerSample = 16;
        private const int BytesPerSample = BitsPerSample / 8;
        private const int SamplesPerChunk = (int)(SampleRate / 50); // 20ms
        private const int BytesPerChunk = SamplesPerChunk * BytesPerSample;
        private const int BufferCount = 5;

        private static readonly int HeaderSize = Marshal.SizeOf<WaveHeader>();
        private static readonly WaveInProc Callback = OnWaveIn;

        private readonly Action<EncodedAudioPacket> _send;
        private readonly Channel<EncodedAudioPacket> _sendQueue =
            Channel.CreateBounded<EncodedAudioPacket>(new BoundedChannelOptions(20)
            {
                FullMode = BoundedChannelFullMode.DropOldest,
                SingleReader = true,
                SingleWriter = false,
                AllowSynchronousContinuations = false,
            });
        private readonly CancellationTokenSource _sendCts = new();
        private readonly Task _sendTask;
        private readonly ReaderWriterLockSlim _callbackGate = new();

        private GCHandle _selfHandle;
        private IntPtr _waveIn;
        private IntPtr[] _headers = Array.Empty<IntPtr>();
        private IntPtr[] _buffers = Array.Empty<IntPtr>();
        private bool[] _prepared = Array.Empty<bool>();
        private bool[] _unprepared = Array.Empty<bool>();
        private volatile bool _running;
        private int _stopped;
        private long _samplesObserved;

        public CaptureSession(Action<EncodedAudioPacket> send)
        {
            _send = send;
            _sendTask = Task.Run(SendLoopAsync);
        }

        public bool IsRunning => _running;

        public bool Start()
        {
            try
            {
                _selfHandle = GCHandle.Alloc(this, GCHandleType.Normal);
                var format = new WaveFormatEx
                {
                    FormatTag = WaveFormatPcm,
                    Channels = Channels,
                    SamplesPerSec = SampleRate,
                    AvgBytesPerSec = SampleRate * Channels * BytesPerSample,
                    BlockAlign = (ushort)(Channels * BytesPerSample),
                    BitsPerSample = BitsPerSample,
                    Size = 0,
                };

                uint result = waveInOpen(
                    out var handle,
                    WaveMapper,
                    ref format,
                    Marshal.GetFunctionPointerForDelegate(Callback),
                    GCHandle.ToIntPtr(_selfHandle),
                    CallbackFunction
                );
                _waveIn = handle;
                if (result != NoError || handle == IntPtr.Zero)
                    return FailStart();

                _headers = new IntPtr[BufferCount];
                _buffers = new IntPtr[BufferCount];
                _prepared = new bool[BufferCount];
                _unprepared = new bool[BufferCount];

                for (int i = 0; i < BufferCount; i++)
                {
                    var headerPtr = Marshal.AllocHGlobal(HeaderSize);
                    var bufferPtr = Marshal.AllocHGlobal(BytesPerChunk);
                    _headers[i] = headerPtr;
                    _buffers[i] = bufferPtr;

                    var header = new WaveHeader
                    {
                        Data = bufferPtr,
                        BufferLength = BytesPerChunk,
                        BytesRecorded = 0,
                        User = IntPtr.Zero,
                        Flags = 0,
                        Loops = 0,
                        Next = IntPtr.Zero,
                        Reserved = IntPtr.Zero,
                    };
                    Marshal.StructureToPtr(header, headerPtr, false);

                    if (waveInPrepareHeader(handle, headerPtr, (uint)HeaderSize) != NoError)
                        return FailStart();
                    _prepared[i] = true;

                    if (waveInAddBuffer(handle, headerPtr, (uint)HeaderSize) != NoError)
                        return FailStart();
                }

                _running = true;
                if (waveInStart(handle) != NoError)
                {
                    _running = false;
                    return FailStart();
                }

                return true;
            }
            catch
            {
                _running = false;
                ReleaseNative();
                return false;
            }
        }

        private bool FailStart()
        {
            _running = false;
            ReleaseNative();
            return false;
        }

        private async Task SendLoopAsync()
        {
            try
            {
                while (await _sendQueue.Reader.WaitToReadAsync(_sendCts.Token).ConfigureAwait(false))
                {
                    while (_sendQueue.Reader.TryRead(out var packet))
                    {
                        if (!_running || _sendCts.IsCancellationRequested) return;
                        try
                        {
                            _send(packet);
                        }
                        catch
                        {
                        }
                    }
                }
            }
            catch (OperationCanceledException)
            {
            }
            catch
            {
            }
        }

        private static void OnWaveIn(
            IntPtr waveIn,
            uint message,
            IntPtr instance,
            IntPtr param1,
            IntPtr param2
        )
        {
            if (message != WimData || param1 == IntPtr.Zero) return;

            CaptureSession? session;
            try
            {
                session = GCHandle.FromIntPtr(instance).Target as CaptureSession;
            }
            catch
            {
                return;
            }

            session?.OnData(waveIn, param1);
        }

        private void OnData(IntPtr handle, IntPtr headerPtr)
        {
            _callbackGate.EnterReadLock();
            try
            {
                if (!_running) return;

                var header = Marshal.PtrToStructure<WaveHeader>(headerPtr);
                if (header.Data == IntPtr.Zero) return;

                int bytes = (int)Math.Min(header.BytesRecorded, header.BufferLength);
                bytes -= bytes % BytesPerSample;
                if (bytes > 0)
                {
                    int sampleCount = bytes / BytesPerSample;
                    var data = new byte[bytes];
                    Marshal.Copy(header.Data, data, 0, bytes);

                    long endSample = Interlocked.Add(ref _samplesObserved, sampleCount);
                    long startSample = endSample - sampleCount;
                    ulong timestampUs = (ulong)startSample * 1_000_000UL / SampleRate;
                    _sendQueue.Writer.TryWrite(new EncodedAudioPacket
                    {
                        Codec = PcmS16LeCodec,
                        Flags = VoiceFlag,
                        Channels = (byte)Channels,
                        SampleRate = SampleRate,
                        TimestampUs = timestampUs,
                        Data = data,
                    });
                }

                if (!_running) return;
                header.BytesRecorded = 0;
                Marshal.StructureToPtr(header, headerPtr, false);
                waveInAddBuffer(handle, headerPtr, (uint)HeaderSize);
            }
            catch
            {
            }
            finally
            {
                _callbackGate.ExitReadLock();
            }
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _stopped, 1) != 0) return;

            _running = false;
            _sendCts.Cancel();
            _sendQueue.Writer.TryComplete();
            ReleaseNative();

            try
            {
                _sendTask.Wait(TimeSpan.FromSeconds(2));
            }
            catch
            {
            }
        }

        private void ReleaseNative()
        {
            var handle = Interlocked.Exchange(ref _waveIn, IntPtr.Zero);
            if (handle != IntPtr.Zero)
            {
                waveInReset(handle);
                waveInStop(handle);

                _callbackGate.EnterWriteLock();
                try
                {
                    for (int i = 0; i < _headers.Length; i++)
                    {
                        if (!_prepared[i] || _unprepared[i] || _headers[i] == IntPtr.Zero)
                            continue;
                        _unprepared[i] = TryUnprepare(handle, _headers[i]);
                    }
                }
                finally
                {
                    _callbackGate.ExitWriteLock();
                }

                waveInClose(handle);
            }

            _callbackGate.EnterWriteLock();
            try
            {
                for (int i = 0; i < _headers.Length; i++)
                {
                    bool canFree = handle == IntPtr.Zero || !_prepared[i] || _unprepared[i];
                    if (canFree)
                    {
                        if (_buffers[i] != IntPtr.Zero)
                            Marshal.FreeHGlobal(_buffers[i]);
                        if (_headers[i] != IntPtr.Zero)
                            Marshal.FreeHGlobal(_headers[i]);
                    }

                    _buffers[i] = IntPtr.Zero;
                    _headers[i] = IntPtr.Zero;
                }

                if (_selfHandle.IsAllocated)
                    _selfHandle.Free();
            }
            finally
            {
                _callbackGate.ExitWriteLock();
            }
        }

        private static bool TryUnprepare(IntPtr handle, IntPtr headerPtr)
        {
            for (int i = 0; i < 100; i++)
            {
                if (waveInUnprepareHeader(handle, headerPtr, (uint)HeaderSize) == NoError)
                    return true;
                Thread.Sleep(1);
            }

            return false;
        }

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        private struct WaveFormatEx
        {
            public ushort FormatTag;
            public ushort Channels;
            public uint SamplesPerSec;
            public uint AvgBytesPerSec;
            public ushort BlockAlign;
            public ushort BitsPerSample;
            public ushort Size;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct WaveHeader
        {
            public IntPtr Data;
            public uint BufferLength;
            public uint BytesRecorded;
            public IntPtr User;
            public uint Flags;
            public uint Loops;
            public IntPtr Next;
            public IntPtr Reserved;
        }

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        private delegate void WaveInProc(
            IntPtr waveIn,
            uint message,
            IntPtr instance,
            IntPtr param1,
            IntPtr param2
        );

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInOpen(
            out IntPtr waveIn,
            uint deviceId,
            ref WaveFormatEx format,
            IntPtr callback,
            IntPtr instance,
            uint flags
        );

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInPrepareHeader(
            IntPtr waveIn,
            IntPtr header,
            uint headerSize
        );

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInUnprepareHeader(
            IntPtr waveIn,
            IntPtr header,
            uint headerSize
        );

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInAddBuffer(
            IntPtr waveIn,
            IntPtr header,
            uint headerSize
        );

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInStart(IntPtr waveIn);

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInStop(IntPtr waveIn);

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInReset(IntPtr waveIn);

        [DllImport("winmm.dll", SetLastError = true)]
        private static extern uint waveInClose(IntPtr waveIn);
    }
}
