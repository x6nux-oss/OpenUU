import COpenUUVPX
import CoreVideo
import Foundation

enum SoftwareVideoChroma: String, Sendable, Equatable {
    case yuv420
    case yuv444

    var is444: Bool { self == .yuv444 }
}

enum SoftwareVideoCodecError: Error {
    case codecUnavailable
    case invalidConfiguration
    case invalidPixelBuffer
    case encodeFailed
    case decodeFailed
}

enum SoftwareVideoCodecEnvironment {
    static var isAvailable: Bool { openuu_vpx_available() }
    static func isAvailable(_ codec: SoftwareVideoCodec) -> Bool { openuu_video_codec_available(codec.rawValue) }
}

enum SoftwareVideoCodec: UInt8, CaseIterable, Sendable {
    case vp8 = 3
    case vp9 = 4
    case av1 = 5

    var name: String {
        switch self {
        case .vp8: "VP8"
        case .vp9: "VP9"
        case .av1: "AV1"
        }
    }
}

/// Wire format for the optional VP9 lane:
/// `codec = 4`, flag `0x04` means 4:4:4, payload starts with big-endian actual pixel width/height.
enum SoftwareVP9Wire {
    static let codecID: UInt8 = 4
    static let flag444: UInt8 = 0x04
    static let actualSizeHeaderBytes = 4

    static func flags(chroma: SoftwareVideoChroma) -> UInt8 {
        chroma.is444 ? flag444 : 0
    }

    static func payload(
        width: Int,
        height: Int,
        bitstream: Data,
        chroma: SoftwareVideoChroma
    ) -> Data? {
        guard width > 0, height > 0, width <= 3840, height <= 3840,
              width % 2 == 0, height % 2 == 0 else { return nil }
        var result = Data()
        result.reserveCapacity(actualSizeHeaderBytes + bitstream.count)
        result.append(UInt8((width >> 8) & 0xFF))
        result.append(UInt8(width & 0xFF))
        result.append(UInt8((height >> 8) & 0xFF))
        result.append(UInt8(height & 0xFF))
        result.append(bitstream)
        return result
    }

    static func parse(
        payload: Data,
        flags: UInt8
    ) -> (width: Int, height: Int, chroma: SoftwareVideoChroma, bitstream: Data)? {
        guard payload.count > actualSizeHeaderBytes else { return nil }
        let width = Int(payload[0]) << 8 | Int(payload[1])
        let height = Int(payload[2]) << 8 | Int(payload[3])
        guard width > 0, height > 0, width <= 3840, height <= 3840,
              width % 2 == 0, height % 2 == 0 else { return nil }
        return (
            width,
            height,
            (flags & flag444) != 0 ? .yuv444 : .yuv420,
            Data(payload.dropFirst(actualSizeHeaderBytes))
        )
    }
}

struct SoftwareVideoDecoderFrame: Sendable, Equatable {
    let width: Int
    let height: Int
    let chroma: SoftwareVideoChroma
    let data: Data

    func makePixelBuffer() -> CVPixelBuffer? {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else { return nil }
        let expected = chroma.is444 ? width * height * 3 : width * height * 3 / 2
        guard data.count == expected else { return nil }
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            chroma.is444
                ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attributes,
            &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }

        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard yStride >= width,
              uvStride >= (chroma.is444 ? width * 2 : width) else { return nil }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0..<height {
                memcpy(yBase.advanced(by: row * yStride), base.advanced(by: row * width), width)
            }
            let chromaWidth = chroma.is444 ? width : width / 2
            let chromaHeight = chroma.is444 ? height : height / 2
            let uOffset = width * height
            let vOffset = uOffset + chromaWidth * chromaHeight
            for row in 0..<chromaHeight {
                let dst = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for x in 0..<chromaWidth {
                    dst[x * 2] = base[uOffset + row * chromaWidth + x]
                    dst[x * 2 + 1] = base[vOffset + row * chromaWidth + x]
                }
            }
        }
        return buffer
    }
}

struct SoftwareEncodedFrame: Sendable, Equatable {
    let data: Data
    let presentationTimeUS: UInt64
    let isKeyframe: Bool
}

final class SoftwareVideoEncoder: @unchecked Sendable {
    struct Configuration: Sendable {
        let width: Int
        let height: Int
        let fps: Int
        let bitrateKbps: Int
        let chroma: SoftwareVideoChroma
        var codec: SoftwareVideoCodec = .vp9
    }

    private let configuration: Configuration
    private let lock = NSLock()
    private var encoder: OpaquePointer?
    private var closed = false

    init(configuration: Configuration) throws {
        guard configuration.width >= 2, configuration.height >= 2,
              configuration.width % 2 == 0, configuration.height % 2 == 0,
              configuration.fps > 0, configuration.bitrateKbps > 0 else {
            throw SoftwareVideoCodecError.invalidConfiguration
        }
        guard SoftwareVideoCodecEnvironment.isAvailable(configuration.codec),
              configuration.codec != .vp8 || !configuration.chroma.is444 else {
            throw SoftwareVideoCodecError.codecUnavailable
        }
        guard let created = openuu_video_encoder_create(
            configuration.codec.rawValue,
            Int32(configuration.width),
            Int32(configuration.height),
            Int32(configuration.fps),
            Int32(configuration.bitrateKbps),
            configuration.chroma.is444
        ) else {
            throw SoftwareVideoCodecError.codecUnavailable
        }
        self.configuration = configuration
        self.encoder = created
    }

    @discardableResult
    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeUS: UInt64,
        forceKeyframe: Bool
    ) -> SoftwareEncodedFrame? {
        guard let frame = SoftwarePixelBufferConverter.planarData(
            from: pixelBuffer,
            chroma: configuration.chroma
        ) else { return nil }

        lock.lock()
        defer { lock.unlock() }
        guard !closed, let encoder else { return nil }
        var output: UnsafePointer<UInt8>?
        var outputLength = 0
        var keyframe = false
        let ok = frame.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            return openuu_video_encoder_encode(
                encoder,
                base,
                frame.count,
                Int64(presentationTimeUS),
                forceKeyframe,
                &output,
                &outputLength,
                &keyframe
            )
        }
        guard ok else { return nil }
        if let output, outputLength > 0 {
            return SoftwareEncodedFrame(
                data: Data(bytes: output, count: outputLength),
                presentationTimeUS: presentationTimeUS,
                isKeyframe: keyframe
            )
        }
        return nil
    }

    @discardableResult
    func setBitrate(kbps: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let encoder, kbps > 0 else { return false }
        return openuu_video_encoder_set_bitrate(encoder, Int32(kbps))
    }

    func stop() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let old = encoder
        encoder = nil
        lock.unlock()
        if let old {
            openuu_video_encoder_destroy(old)
        }
    }

    deinit {
        stop()
    }
}

final class SoftwareVideoDecoder: @unchecked Sendable {
    private let width: Int
    private let height: Int
    private let chroma: SoftwareVideoChroma
    private let lock = NSLock()
    private var decoder: OpaquePointer?
    private var closed = false

    init(width: Int, height: Int, chroma: SoftwareVideoChroma, codec: SoftwareVideoCodec = .vp9) throws {
        guard width >= 2, height >= 2, width % 2 == 0, height % 2 == 0 else {
            throw SoftwareVideoCodecError.invalidConfiguration
        }
        guard SoftwareVideoCodecEnvironment.isAvailable(codec), codec != .vp8 || !chroma.is444 else {
            throw SoftwareVideoCodecError.codecUnavailable
        }
        guard let created = openuu_video_decoder_create(
            codec.rawValue,
            Int32(width),
            Int32(height),
            chroma.is444
        ) else {
            throw SoftwareVideoCodecError.codecUnavailable
        }
        self.width = width
        self.height = height
        self.chroma = chroma
        self.decoder = created
    }

    func decode(
        data: Data,
        presentationTimeUS: UInt64,
        isKeyframe: Bool
    ) -> SoftwareVideoDecoderFrame? {
        let frameBytes = chroma.is444 ? width * height * 3 : width * height * 3 / 2
        guard !data.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let decoder else { return nil }
        var output = [UInt8](repeating: 0, count: frameBytes)
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            return output.withUnsafeMutableBufferPointer { dst in
                openuu_video_decoder_decode(
                    decoder,
                    base,
                    data.count,
                    dst.baseAddress,
                    frameBytes
                )
            }
        }
        guard ok else { return nil }
        return SoftwareVideoDecoderFrame(
            width: width,
            height: height,
            chroma: chroma,
            data: Data(output)
        )
    }

    func stop() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let old = decoder
        decoder = nil
        lock.unlock()
        if let old {
            openuu_video_decoder_destroy(old)
        }
    }

    deinit {
        stop()
    }
}

private enum SoftwarePixelBufferConverter {
    static func planarData(from buffer: CVPixelBuffer, chroma: SoftwareVideoChroma) -> Data? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 2, height >= 2, width % 2 == 0, height % 2 == 0 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_32BGRA:
            return fromBGRA(buffer, width: width, height: height, chroma: chroma)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return fromPlanar(buffer, width: width, height: height, source: .yuv420, target: chroma)
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            return fromPlanar(buffer, width: width, height: height, source: .yuv444, target: chroma)
        default:
            return nil
        }
    }

    private static func fromBGRA(
        _ buffer: CVPixelBuffer,
        width: Int,
        height: Int,
        chroma: SoftwareVideoChroma
    ) -> Data? {
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let pixels = width * height
        var y = [UInt8](repeating: 0, count: pixels)
        let chromaWidth = chroma.is444 ? width : width / 2
        let chromaHeight = chroma.is444 ? height : height / 2
        var u = [UInt8](repeating: 128, count: chromaWidth * chromaHeight)
        var v = [UInt8](repeating: 128, count: chromaWidth * chromaHeight)

        for row in 0..<height {
            for x in 0..<width {
                let offset = row * stride + x * 4
                let b = Double(bytes[offset])
                let g = Double(bytes[offset + 1])
                let r = Double(bytes[offset + 2])
                let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                y[row * width + x] = UInt8(clamping: Int(luminance.rounded()))
                guard chroma.is444 else { continue }
                u[row * width + x] = UInt8(clamping: Int((128.0 + (b - luminance) / 1.8556).rounded()))
                v[row * width + x] = UInt8(clamping: Int((128.0 + (r - luminance) / 1.5748).rounded()))
            }
        }

        if !chroma.is444 {
            for cy in 0..<chromaHeight {
                for cx in 0..<chromaWidth {
                    var r = 0.0, g = 0.0, b = 0.0
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let offset = (cy * 2 + dy) * stride + (cx * 2 + dx) * 4
                            b += Double(bytes[offset])
                            g += Double(bytes[offset + 1])
                            r += Double(bytes[offset + 2])
                        }
                    }
                    b /= 4; g /= 4; r /= 4
                    let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    u[cy * chromaWidth + cx] = UInt8(clamping: Int((128.0 + (b - luminance) / 1.8556).rounded()))
                    v[cy * chromaWidth + cx] = UInt8(clamping: Int((128.0 + (r - luminance) / 1.5748).rounded()))
                }
            }
        }
        return Data(y + u + v)
    }

    private static func fromPlanar(
        _ buffer: CVPixelBuffer,
        width: Int,
        height: Int,
        source: SoftwareVideoChroma,
        target: SoftwareVideoChroma
    ) -> Data? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard yStride >= width,
              uvStride >= (source.is444 ? width * 2 : width) else { return nil }
        guard !(source == .yuv420 && target == .yuv444) else { return nil }
        let yBytes = yBase.assumingMemoryBound(to: UInt8.self)
        let uvBytes = uvBase.assumingMemoryBound(to: UInt8.self)
        let targetChromaWidth = target.is444 ? width : width / 2
        let targetChromaHeight = target.is444 ? height : height / 2

        var y = [UInt8](repeating: 0, count: width * height)
        y.withUnsafeMutableBufferPointer { destination in
            guard let base = destination.baseAddress else { return }
            for row in 0..<height {
                memcpy(base.advanced(by: row * width), yBytes.advanced(by: row * yStride), width)
            }
        }
        var u = [UInt8](repeating: 128, count: targetChromaWidth * targetChromaHeight)
        var v = [UInt8](repeating: 128, count: targetChromaWidth * targetChromaHeight)
        for row in 0..<targetChromaHeight {
            let sourceRow = source == target ? row : (source.is444 ? row * 2 : row / 2)
            let sourceOffset = sourceRow * uvStride
            for x in 0..<targetChromaWidth {
                let sourceX = source == target ? x : (source.is444 ? x * 2 : x / 2)
                u[row * targetChromaWidth + x] = uvBytes[sourceOffset + sourceX * 2]
                v[row * targetChromaWidth + x] = uvBytes[sourceOffset + sourceX * 2 + 1]
            }
        }
        return Data(y + u + v)
    }
}
