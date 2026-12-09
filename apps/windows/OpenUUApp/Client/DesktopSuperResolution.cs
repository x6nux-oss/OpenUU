using System;
using System.Collections.Concurrent;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading.Tasks;

namespace OpenUU.Client;

internal sealed class DesktopSuperResolution
{
    public const int MaxSourceSide = 1280;
    public const int MaxSourcePixels = 1280 * 720;

    private const int HiddenChannels = 2;
    private const float LumaR = 0.2126f;
    private const float LumaG = 0.7152f;
    private const float LumaB = 0.0722f;

    private static readonly float[] Spatial =
    {
        0.459649f, 0.983303f, 0.112831f, -0.17189f, -0.287861f, -0.119259f, 0.108353f, -0.081081f, 0.060908f,
        -0.043676f, -0.241423f, -0.014139f, -0.257516f, 1.127277f, -0.239997f, -0.006195f, -0.2621f, -0.053117f,
    };

    private static readonly float[] SpatialBias =
        { -0.500431f, 0.421534f };

    private static readonly float[] Subpixel =
    {
        0.999433f, 0.404032f,
        1.08869f, 0.397601f,
        -1.275411f, 0.352173f,
        -1.16888f, 0.381811f,
    };

    private static readonly float[] SubpixelBias = { -0.171591f, -0.169293f, -0.145788f, -0.159977f };

    private float[] _luma = Array.Empty<float>();
    private byte[] _output = Array.Empty<byte>();
    private readonly ConcurrentBag<RowScratch> _rowScratch = new();

    public int OutputWidth { get; private set; }
    public int OutputHeight { get; private set; }

    public static bool IsEligible(int width, int height, double targetWidth, double targetHeight)
    {
        if (width < 2 || height < 2 || width > MaxSourceSide || height > MaxSourceSide)
            return false;
        if ((long)width * height > MaxSourcePixels)
            return false;
        return targetWidth >= width * 1.5 && targetHeight >= height * 1.5;
    }

    public unsafe byte[] Enhance(ReadOnlySpan<byte> source, int width, int height, byte[]? destination = null)
    {
        if (!IsEligible(width, height, width * 2.0, height * 2.0) || source.Length < width * height * 4)
            throw new ArgumentException("Invalid source frame dimensions or length.", nameof(source));
        EnsureBuffers(width, height);
        byte[] outputBuffer = destination ?? _output;
        int required = OutputWidth * OutputHeight * 4;
        if (outputBuffer.Length < required)
            throw new ArgumentException("The destination buffer is too small.", nameof(destination));
        fixed (byte* sourcePtr = source)
        fixed (float* luma = _luma)
        fixed (byte* output = outputBuffer)
        {
            BuildLuma(sourcePtr, luma, width, height);
            nint lumaAddress = (nint)luma;
            nint sourceAddress = (nint)sourcePtr;
            nint outputAddress = (nint)output;
            Parallel.For(
                0,
                height,
                () => _rowScratch.TryTake(out var pooled) && pooled.Width == width
                    ? pooled
                    : new RowScratch(width),
                (y, _, scratch) =>
                {
                    fixed (float* rowHidden = scratch.Hidden)
                    fixed (float* rowResidual = scratch.Residual)
                    {
                        BuildHiddenRow(y, width, height, (float*)lumaAddress, rowHidden, rowResidual);
                        WriteOutputRows((byte*)sourceAddress, width, height, y,
                            (float*)lumaAddress, rowResidual, (byte*)outputAddress);
                    }
                    return scratch;
                },
                scratch => _rowScratch.Add(scratch));
        }

        return outputBuffer;
    }

    private void EnsureBuffers(int width, int height)
    {
        int sourcePixels = width * height;
        int outputWidth = width * 2;
        int outputHeight = height * 2;
        if (_luma.Length < sourcePixels)
            _luma = new float[sourcePixels];
        if (_output.Length < outputWidth * outputHeight * 4)
            _output = new byte[outputWidth * outputHeight * 4];
        OutputWidth = outputWidth;
        OutputHeight = outputHeight;
    }

    private static unsafe void BuildLuma(byte* source, float* luma, int width, int height)
    {
        const float scale = 1f / 255f;
        int pixels = width * height;
        for (int i = 0, s = 0; i < pixels; i++, s += 4)
        {
            luma[i] = (source[s] * LumaB + source[s + 1] * LumaG + source[s + 2] * LumaR) * scale;
        }
    }

    private static unsafe void BuildHiddenRow(
        int y, int width, int height, float* luma, float* hidden, float* residual)
    {
        int prev = Math.Max(0, y - 1) * width;
        int current = y * width;
        int next = Math.Min(y + 1, height - 1) * width;
        int vectorWidth = Vector<float>.Count;
        BuildHiddenPixel(width, prev, current, next, 0, luma, hidden, residual);
        int x = 1;

        if (width > 2)
        {
            for (; x + vectorWidth < width; x += vectorWidth)
            {
                var half = new Vector<float>(0.5f);
                var p0 = Load(luma + prev + x - 1) - half;
                var p1 = Load(luma + prev + x) - half;
                var p2 = Load(luma + prev + x + 1) - half;
                var p3 = Load(luma + current + x - 1) - half;
                var p4 = Load(luma + current + x) - half;
                var p5 = Load(luma + current + x + 1) - half;
                var p6 = Load(luma + next + x - 1) - half;
                var p7 = Load(luma + next + x) - half;
                var p8 = Load(luma + next + x + 1) - half;

                for (int channel = 0; channel < HiddenChannels; channel++)
                {
                    int w = channel * 9;
                    var value =
                        Spatial[w] * p0 + Spatial[w + 1] * p1 + Spatial[w + 2] * p2 +
                        Spatial[w + 3] * p3 + Spatial[w + 4] * p4 + Spatial[w + 5] * p5 +
                        Spatial[w + 6] * p6 + Spatial[w + 7] * p7 + Spatial[w + 8] * p8 +
                        new Vector<float>(SpatialBias[channel]);
                    Store(hidden + channel * width + x, Vector.Max(Vector<float>.Zero, value));
                }

                for (int phase = 0; phase < 4; phase++)
                {
                    int weight = phase * HiddenChannels;
                    var value =
                        Subpixel[weight] * Load(hidden + 0 * width + x) +
                        Subpixel[weight + 1] * Load(hidden + 1 * width + x) +
                        new Vector<float>(SubpixelBias[phase]);
                    Store(residual + phase * width + x, value);
                }
            }
        }

        for (; x < width; x++)
            BuildHiddenPixel(width, prev, current, next, x, luma, hidden, residual);
    }

    private static unsafe void BuildHiddenPixel(
        int width, int prev, int current, int next, int x,
        float* luma, float* hidden, float* residual)
    {
        int left = current + Math.Max(0, x - 1);
        int center = current + x;
        int right = current + Math.Min(width - 1, x + 1);
        float p0 = luma[prev + Math.Max(0, x - 1)] - 0.5f;
        float p1 = luma[prev + x] - 0.5f;
        float p2 = luma[prev + Math.Min(width - 1, x + 1)] - 0.5f;
        float p3 = luma[left] - 0.5f;
        float p4 = luma[center] - 0.5f;
        float p5 = luma[right] - 0.5f;
        float p6 = luma[next + Math.Max(0, x - 1)] - 0.5f;
        float p7 = luma[next + x] - 0.5f;
        float p8 = luma[next + Math.Min(width - 1, x + 1)] - 0.5f;

        for (int channel = 0; channel < HiddenChannels; channel++)
        {
            int w = channel * 9;
            float value =
                Spatial[w] * p0 + Spatial[w + 1] * p1 + Spatial[w + 2] * p2 +
                Spatial[w + 3] * p3 + Spatial[w + 4] * p4 + Spatial[w + 5] * p5 +
                Spatial[w + 6] * p6 + Spatial[w + 7] * p7 + Spatial[w + 8] * p8 +
                SpatialBias[channel];
            hidden[channel * width + x] = MathF.Max(0f, value);
        }

        for (int phase = 0; phase < 4; phase++)
        {
            int weight = phase * HiddenChannels;
            residual[phase * width + x] =
                Subpixel[weight] * hidden[0 * width + x] +
                Subpixel[weight + 1] * hidden[1 * width + x] +
                SubpixelBias[phase];
        }
    }

    private static unsafe void WriteOutputRows(
        byte* source, int width, int height, int y,
        float* luma, float* residual, byte* output)
    {
        int outputWidth = width * 2;
        int row0 = y * 2 * outputWidth * 4;
        int row1 = row0 + outputWidth * 4;
        int yPrev = Math.Max(0, y - 1);
        int yNext = Math.Min(height - 1, y + 1);
        int sourceRowCurrent = y * width;
        int sourceRowPrev = yPrev * width;
        int sourceRowNext = yNext * width;

        for (int x = 0; x < width; x++)
        {
            int xPrev = Math.Max(0, x - 1);
            int xNext = Math.Min(width - 1, x + 1);
            float low = MathF.Min(
                MathF.Min(luma[sourceRowPrev + xPrev], MathF.Min(luma[sourceRowPrev + x], luma[sourceRowPrev + xNext])),
                MathF.Min(luma[sourceRowCurrent + xPrev], MathF.Min(luma[sourceRowCurrent + x], luma[sourceRowCurrent + xNext])));
            low = MathF.Min(low, MathF.Min(
                luma[sourceRowNext + xPrev],
                MathF.Min(luma[sourceRowNext + x], luma[sourceRowNext + xNext])));
            float high = MathF.Max(
                MathF.Max(luma[sourceRowPrev + xPrev], MathF.Max(luma[sourceRowPrev + x], luma[sourceRowPrev + xNext])),
                MathF.Max(luma[sourceRowCurrent + xPrev], MathF.Max(luma[sourceRowCurrent + x], luma[sourceRowCurrent + xNext])));
            high = MathF.Max(high, MathF.Max(
                luma[sourceRowNext + xPrev],
                MathF.Max(luma[sourceRowNext + x], luma[sourceRowNext + xNext])));

            int sourceCenter = (sourceRowCurrent + x) * 4;
            int sourcePrevX = (sourceRowCurrent + xPrev) * 4;
            int sourceNextX = (sourceRowCurrent + xNext) * 4;
            int sourcePrevY = (sourceRowPrev + x) * 4;
            int sourceNextY = (sourceRowNext + x) * 4;
            int sourcePrevXY = (sourceRowPrev + xPrev) * 4;
            int sourcePrevNextX = (sourceRowPrev + xNext) * 4;
            int sourceNextPrevX = (sourceRowNext + xPrev) * 4;
            int sourceNextNextX = (sourceRowNext + xNext) * 4;

            for (int phase = 0; phase < 4; phase++)
            {
                int dx = phase & 1;
                int dy = phase >> 1;
                int sideX = dx == 0 ? sourcePrevX : sourceNextX;
                int sideY = dy == 0 ? sourcePrevY : sourceNextY;
                int diagonal = dx == 0
                    ? (dy == 0 ? sourcePrevXY : sourceNextPrevX)
                    : (dy == 0 ? sourcePrevNextX : sourceNextNextX);

                const float byteScale = 1f / 255f;
                float baselineB = (source[sourceCenter] * 0.5625f +
                    source[sideX] * 0.1875f +
                    source[sideY] * 0.1875f +
                    source[diagonal] * 0.0625f) * byteScale;
                float baselineG = (
                    source[sourceCenter + 1] * 0.5625f +
                    source[sideX + 1] * 0.1875f +
                    source[sideY + 1] * 0.1875f +
                    source[diagonal + 1] * 0.0625f) * byteScale;
                float baselineR = (
                    source[sourceCenter + 2] * 0.5625f +
                    source[sideX + 2] * 0.1875f +
                    source[sideY + 2] * 0.1875f +
                    source[diagonal + 2] * 0.0625f) * byteScale;
                float baselineLuma = baselineB * LumaB + baselineG * LumaG + baselineR * LumaR;
                float model = Math.Clamp(residual[phase * width + x], -0.16f, 0.16f);
                float delta = Math.Clamp(baselineLuma + model, low, high) - baselineLuma;

                int destination = (dy == 0 ? row0 : row1) + (x * 2 + dx) * 4;
                output[destination] = ToByte(baselineB + delta);
                output[destination + 1] = ToByte(baselineG + delta);
                output[destination + 2] = ToByte(baselineR + delta);
                output[destination + 3] = 255;
            }
        }
    }

    private static unsafe Vector<float> Load(float* source) =>
        Unsafe.ReadUnaligned<Vector<float>>(ref *(byte*)source);

    private static unsafe void Store(float* destination, Vector<float> value) =>
        Unsafe.WriteUnaligned(ref *(byte*)destination, value);

    private static byte ToByte(float value) =>
        (byte)Math.Clamp((int)(value * 255f + 0.5f), 0, 255);

    private sealed class RowScratch
    {
        public RowScratch(int width)
        {
            Width = width;
            Hidden = new float[HiddenChannels * width];
            Residual = new float[4 * width];
        }

        public int Width { get; }
        public float[] Hidden { get; }
        public float[] Residual { get; }
    }
}
