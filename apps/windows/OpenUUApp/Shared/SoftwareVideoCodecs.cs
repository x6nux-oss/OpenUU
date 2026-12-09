using System.Collections.Concurrent;

namespace OpenUU.Shared;

public static class SoftwareVideoCodecs
{
    private static readonly ConcurrentDictionary<byte, bool> Available = new();

    public static bool IsSoftware(byte codec) => codec is 3 or 4 or 5;

    public static string Name(byte codec) => codec switch { 3 => "VP8", 4 => "VP9", 5 => "AV1", _ => "Unknown" };

    public static uint Capability(byte codec) => codec switch { 3 => 1u << 17, 4 => 1u << 16, 5 => 1u << 18, _ => 0 };

    public static uint HostCapabilities => new byte[] { 3, 4, 5 }
        .Where(IsAvailable).Aggregate(0u, (caps, codec) => caps | Capability(codec));

    public static bool IsAvailable(byte codec) => IsSoftware(codec) && Available.GetOrAdd(codec, Probe);

    private static bool Probe(byte codec)
    {
        try
        {
            if (!OpenUUNativeMethods.openuu_video_codec_available(codec)) return false;
            foreach (bool chroma444 in codec == 3 ? new[] { false } : new[] { false, true })
            {
                IntPtr decoder = OpenUUNativeMethods.openuu_video_decoder_create(codec, 64, 64, chroma444);
                if (decoder == IntPtr.Zero) return false;
                OpenUUNativeMethods.openuu_video_decoder_destroy(decoder);
            }
            return true;
        }
        catch (Exception exception) when (exception is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            OpenUULogger.Shared.Warn("VIDEO", $"{Name(codec)} unavailable: {exception.Message}");
            return false;
        }
    }
}
