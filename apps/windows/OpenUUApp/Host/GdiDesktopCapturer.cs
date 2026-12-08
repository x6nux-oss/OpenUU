using System.Runtime.InteropServices;

namespace OpenUU.Host;

/// <summary>
/// Reusable GDI screen capture for a specific monitor rectangle. Used for non-primary displays because
/// the native DXGI capturer only exposes adapter output 0.
/// </summary>
internal sealed unsafe class GdiDesktopCapturer : IDisposable
{
    private const int SrcCopy = 0x00CC0020;
    private const int CaptureBlt = 0x40000000;
    private const int Halftone = 4;
    private const int ColorOnColor = 3;
    private const uint DibRgbColors = 0;

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        public uint Size;
        public int Width;
        public int Height;
        public ushort Planes;
        public ushort BitCount;
        public uint Compression;
        public uint SizeImage;
        public int XPelsPerMeter;
        public int YPelsPerMeter;
        public uint ClrUsed;
        public uint ClrImportant;
    }

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateDIBSection(
        IntPtr hdc, ref BitmapInfoHeader header, uint usage, out IntPtr bits, IntPtr section, uint offset);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr obj);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool BitBlt(
        IntPtr destDc, int destX, int destY, int width, int height,
        IntPtr srcDc, int srcX, int srcY, int rop);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool StretchBlt(
        IntPtr destDc, int destX, int destY, int destW, int destH,
        IntPtr srcDc, int srcX, int srcY, int srcW, int srcH, int rop);

    [DllImport("gdi32.dll")]
    private static extern int SetStretchBltMode(IntPtr hdc, int mode);

    [DllImport("gdi32.dll")]
    private static extern bool SetBrushOrgEx(IntPtr hdc, int x, int y, out int previous);

    private readonly int _sourceLeft;
    private readonly int _sourceTop;
    private readonly int _sourceWidth;
    private readonly int _sourceHeight;

    private IntPtr _sourceDc;
    private IntPtr _sourceBitmap;
    private IntPtr _sourceBits;
    private IntPtr _destDc;
    private IntPtr _destBitmap;
    private IntPtr _destBits;
    private int _destWidth;
    private int _destHeight;
    private bool _disposed;

    public GdiDesktopCapturer(WindowsDisplayTarget target)
    {
        _sourceLeft = target.Left;
        _sourceTop = target.Top;
        _sourceWidth = Math.Max(1, target.Width);
        _sourceHeight = Math.Max(1, target.Height);

        _sourceDc = CreateCompatibleDC(IntPtr.Zero);
        if (_sourceDc == IntPtr.Zero)
            throw new InvalidOperationException("CreateCompatibleDC failed");
        _sourceBitmap = CreateDib(_sourceDc, _sourceWidth, _sourceHeight, out _sourceBits);
        if (_sourceBitmap == IntPtr.Zero)
            throw new InvalidOperationException("CreateDIBSection failed for source display");
        SelectObject(_sourceDc, _sourceBitmap);
    }

    public int Grab(int destWidth, int destHeight, byte* destination, int destinationStride, out ulong hash)
    {
        hash = 0;
        if (_disposed || destination == null || destWidth <= 0 || destHeight <= 0)
            return -3;
        if (!EnsureDestination(destWidth, destHeight))
            return -3;

        IntPtr screenDc = GetDC(IntPtr.Zero);
        if (screenDc == IntPtr.Zero)
            return -2;
        try
        {
            // ponytail: 聚合桌面每帧整块 BitBlt（多 4K 屏可达上百 MB/帧）；若成为瓶颈可改为按显示器分块采集再合成。
            bool copied = BitBlt(
                _sourceDc, 0, 0, _sourceWidth, _sourceHeight,
                screenDc, _sourceLeft, _sourceTop, SrcCopy | CaptureBlt);
            if (!copied)
            {
                int error = Marshal.GetLastWin32Error();
                return error == 5 ? -10 : -2;
            }

            bool scaled;
            if (destWidth == _sourceWidth && destHeight == _sourceHeight)
            {
                scaled = BitBlt(_destDc, 0, 0, destWidth, destHeight, _sourceDc, 0, 0, SrcCopy);
            }
            else
            {
                SetStretchBltMode(_destDc, Halftone);
                SetBrushOrgEx(_destDc, 0, 0, out _);
                scaled = StretchBlt(
                    _destDc, 0, 0, destWidth, destHeight,
                    _sourceDc, 0, 0, _sourceWidth, _sourceHeight, SrcCopy);
                if (!scaled)
                {
                    SetStretchBltMode(_destDc, ColorOnColor);
                    scaled = StretchBlt(
                        _destDc, 0, 0, destWidth, destHeight,
                        _sourceDc, 0, 0, _sourceWidth, _sourceHeight, SrcCopy);
                }
            }
            if (!scaled)
                return -4;

            int sourceStride = destWidth * 4;
            Buffer.MemoryCopy((void*)_destBits, destination, (long)destinationStride * destHeight, (long)sourceStride * destHeight);
            hash = SampleHash(destination, destWidth, destHeight, destinationStride);
            return 1;
        }
        finally
        {
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    private bool EnsureDestination(int width, int height)
    {
        if (_destDc != IntPtr.Zero && _destWidth == width && _destHeight == height)
            return true;

        ReleaseDestination();
        _destDc = CreateCompatibleDC(IntPtr.Zero);
        if (_destDc == IntPtr.Zero)
            return false;
        _destBitmap = CreateDib(_destDc, width, height, out _destBits);
        if (_destBitmap == IntPtr.Zero)
        {
            ReleaseDestination();
            return false;
        }
        SelectObject(_destDc, _destBitmap);
        _destWidth = width;
        _destHeight = height;
        return true;
    }

    private static IntPtr CreateDib(IntPtr dc, int width, int height, out IntPtr bits)
    {
        var header = new BitmapInfoHeader
        {
            Size = (uint)Marshal.SizeOf<BitmapInfoHeader>(),
            Width = width,
            Height = -height,
            Planes = 1,
            BitCount = 32,
            Compression = 0,
        };
        return CreateDIBSection(dc, ref header, DibRgbColors, out bits, IntPtr.Zero, 0);
    }

    private static ulong SampleHash(byte* pixels, int width, int height, int stride)
    {
        ulong hash = 1469598103934665603UL;
        int stepX = Math.Max(1, width / 64);
        int stepY = Math.Max(1, height / 64);
        for (int y = 0; y < height; y += stepY)
        {
            uint* row = (uint*)(pixels + (long)y * stride);
            for (int x = 0; x < width; x += stepX)
            {
                hash ^= row[x] & 0x00FFFFFFu;
                hash *= 1099511628211UL;
            }
        }
        hash ^= ((ulong)width << 32) | (uint)height;
        return hash;
    }

    private void ReleaseDestination()
    {
        if (_destBitmap != IntPtr.Zero)
        {
            DeleteObject(_destBitmap);
            _destBitmap = IntPtr.Zero;
        }
        if (_destDc != IntPtr.Zero)
        {
            DeleteDC(_destDc);
            _destDc = IntPtr.Zero;
        }
        _destBits = IntPtr.Zero;
        _destWidth = 0;
        _destHeight = 0;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        ReleaseDestination();
        if (_sourceBitmap != IntPtr.Zero)
        {
            DeleteObject(_sourceBitmap);
            _sourceBitmap = IntPtr.Zero;
        }
        if (_sourceDc != IntPtr.Zero)
        {
            DeleteDC(_sourceDc);
            _sourceDc = IntPtr.Zero;
        }
        _sourceBits = IntPtr.Zero;
    }
}
