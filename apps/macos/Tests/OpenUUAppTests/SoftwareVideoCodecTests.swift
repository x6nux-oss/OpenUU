import CoreMedia
import CoreVideo
import COpenUUVPX
import XCTest
@testable import OpenUUApp

final class SoftwareVideoCodecTests: XCTestCase {
    func testVP9WirePayloadCarriesActualDimensionsAndChroma() {
        let payload = SoftwareVP9Wire.payload(
            width: 1920,
            height: 1080,
            bitstream: Data("vp9".utf8),
            chroma: .yuv444
        )
        let parsed = SoftwareVP9Wire.parse(
            payload: payload!,
            flags: SoftwareVP9Wire.flag444
        )
        XCTAssertEqual(parsed?.width, 1920)
        XCTAssertEqual(parsed?.height, 1080)
        XCTAssertEqual(parsed?.chroma, .yuv444)
        XCTAssertEqual(parsed?.bitstream, Data("vp9".utf8))
        XCTAssertEqual(SoftwareVP9Wire.codecID, 4)
    }

    func testFourFourFourRoundTripWhenLibVPXIsAvailable() throws {
        try roundTrip(chroma: .yuv444)
    }

    func testFourTwoZeroRoundTripWhenLibVPXIsAvailable() throws {
        try roundTrip(chroma: .yuv420)
    }

    func testVP8RoundTrip() throws {
        try roundTrip(chroma: .yuv420, codec: .vp8)
    }

    func testAV1FourTwoZeroRoundTrip() throws {
        try roundTrip(chroma: .yuv420, codec: .av1)
    }

    func testAV1FourFourFourRoundTrip() throws {
        try roundTrip(chroma: .yuv444, codec: .av1)
    }

    func testWindowsSoftwareCodecsEncodeAndDecodeBGRA() throws {
        let width: Int32 = 64
        let height: Int32 = 64
        var source = [UInt8](repeating: 0, count: Int(width * height * 4))
        for offset in stride(from: 0, to: source.count, by: 4) {
            source[offset] = 192
            source[offset + 1] = 96
            source[offset + 2] = 72
            source[offset + 3] = 255
        }
        for codec in SoftwareVideoCodec.allCases {
            XCTAssertTrue(SoftwareVideoCodecEnvironment.isAvailable(codec), codec.name)
            for chroma in (codec == .vp8 ? [SoftwareVideoChroma.yuv420] : [.yuv420, .yuv444]) {
                let encoder = try XCTUnwrap(openuu_video_encoder_create(codec.rawValue, width, height, 30, 3_000, chroma.is444))
                defer { openuu_video_encoder_destroy(encoder) }
                var output: UnsafePointer<UInt8>?
                var outputSize = 0
                var keyframe = false
                XCTAssertTrue(openuu_video_encoder_encode_bgra(encoder, &source, source.count, 0, true, &output, &outputSize, &keyframe))
                XCTAssertTrue(keyframe)
                let data = Data(bytes: try XCTUnwrap(output), count: outputSize)
                let payload = try XCTUnwrap(SoftwareVP9Wire.payload(width: Int(width), height: Int(height), bitstream: data, chroma: chroma))
                let decoder = try XCTUnwrap(openuu_video_decoder_create(codec.rawValue, width, height, chroma.is444))
                defer { openuu_video_decoder_destroy(decoder) }
                var decoded = [UInt8](repeating: 0, count: source.count)
                let decodedSize = decoded.count
                XCTAssertTrue(payload.withUnsafeBytes { bytes in
                    openuu_video_decoder_decode_bgra(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &decoded, decodedSize)
                }, "\(codec.name) \(chroma)")
                XCTAssertEqual(Double(decoded[0]), 192, accuracy: 8, codec.name)
                XCTAssertEqual(Double(decoded[1]), 96, accuracy: 8, codec.name)
                XCTAssertEqual(Double(decoded[2]), 72, accuracy: 8, codec.name)
                XCTAssertEqual(decoded[3], 255)
                XCTAssertFalse(openuu_video_decoder_decode(decoder, [0, 1, 2], 3, &decoded, decodedSize))
                XCTAssertTrue(openuu_video_encoder_set_bitrate(encoder, 6_000))
            }
        }
        XCTAssertNil(openuu_video_encoder_create(3, width, height, 30, 3_000, true))
        XCTAssertNil(openuu_video_decoder_create(255, width, height, false))
    }

    func testWindowsVP9DecoderPreservesFullRangeBGRA() throws {
        guard SoftwareVideoCodecEnvironment.isAvailable else {
            throw XCTSkip("libvpx is not linked")
        }
        let width = 64
        let height = 64
        let source = try makeBGRABuffer(width: width, height: height)
        let encoder = try SoftwareVideoEncoder(configuration: .init(
            width: width, height: height, fps: 30, bitrateKbps: 3_000, chroma: .yuv444
        ))
        defer { encoder.stop() }
        let encoded = try XCTUnwrap(encoder.encode(pixelBuffer: source, presentationTimeUS: 0, forceKeyframe: true))
        let payload = try XCTUnwrap(SoftwareVP9Wire.payload(width: width, height: height, bitstream: encoded.data, chroma: .yuv444))
        let decoder = try XCTUnwrap(openuu_vpx_decoder_create(Int32(width), Int32(height), true))
        defer { openuu_vpx_decoder_destroy(decoder) }
        var output = [UInt8](repeating: 0, count: width * height * 4)
        let outputSize = output.count
        var wrongSize = payload
        wrongSize[1] = 32
        XCTAssertFalse(wrongSize.withUnsafeBytes { bytes in
            openuu_win_vp9_decode_bgra(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &output, outputSize)
        })
        XCTAssertTrue(payload.withUnsafeBytes { bytes in
            openuu_win_vp9_decode_bgra(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &output, outputSize)
        })
        let offset = (24 * width + 48) * 4
        XCTAssertEqual(Double(output[offset]), 192, accuracy: 8)
        XCTAssertEqual(Double(output[offset + 1]), 96, accuracy: 8)
        XCTAssertEqual(Double(output[offset + 2]), 72, accuracy: 8)
        XCTAssertEqual(output[offset + 3], 255)
    }

    func testHighBitrateVP9KeyframeFitsVideoPacket() throws {
        guard SoftwareVideoCodecEnvironment.isAvailable else {
            throw XCTSkip("libvpx is not linked")
        }
        let width = 3840
        let height = 2160
        var random: UInt64 = 1
        let pixels = (0..<(width * height * 3 / 8)).map { _ in
            random = random &* 6_364_136_223_846_793_005 &+ 1
            return random
        }
        for fps: Int32 in [20, 60, 120] {
            let encoder = try XCTUnwrap(openuu_vpx_encoder_create(Int32(width), Int32(height), fps, 120_000, true))
            defer { openuu_vpx_encoder_destroy(encoder) }
            var output: UnsafePointer<UInt8>?
            var outputSize = 0
            var keyframe = false
            XCTAssertTrue(pixels.withUnsafeBytes { bytes in
                openuu_vpx_encoder_encode(encoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                         0, true, &output, &outputSize, &keyframe)
            })
            XCTAssertTrue(keyframe)
            XCTAssertGreaterThan(outputSize, 0)
            XCTAssertLessThanOrEqual(outputSize + SoftwareVP9Wire.actualSizeHeaderBytes, 16 * 1024 * 1024, "\(fps) FPS")
        }
    }

    func testHardwareEncoderFailureProducesSoftwareKeyframe() throws {
        guard SoftwareVideoCodecEnvironment.isAvailable else {
            throw XCTSkip("libvpx is not linked")
        }
        let source = try makeBGRABuffer(width: 128, height: 128)
        let engine = ScreenCaptureEngine()
        engine.clientQuality.supportsVP9 = true
        var packet: (codec: UInt8, flags: UInt8, data: Data)?
        engine.onEncodedFrame = { codec, flags, _, _, _, _, data in
            packet = (codec, flags, data)
            return true
        }
        engine.recoverFromHardwareEncoderFailure(source, pts: CMTime(value: 1, timescale: 30))
        let recovered = try XCTUnwrap(packet)
        XCTAssertEqual(recovered.codec, SoftwareVP9Wire.codecID)
        XCTAssertEqual(recovered.flags & 1, 1)
        let frame = try XCTUnwrap(SoftwareVP9Wire.parse(payload: recovered.data, flags: recovered.flags))
        let decoder = try SoftwareVideoDecoder(width: frame.width, height: frame.height, chroma: frame.chroma)
        XCTAssertNotNil(decoder.decode(data: frame.bitstream, presentationTimeUS: 0, isKeyframe: true))
    }

    private func roundTrip(chroma: SoftwareVideoChroma, codec: SoftwareVideoCodec = .vp9) throws {
        guard SoftwareVideoCodecEnvironment.isAvailable(codec) else {
            throw XCTSkip("\(codec.name) is not linked")
        }
        let width = 64
        let height = 64
        let source = try makeBGRABuffer(width: width, height: height)
        let encoder = try SoftwareVideoEncoder(
            configuration: .init(
                width: width,
                height: height,
                fps: 30,
                bitrateKbps: 1_200,
                chroma: chroma,
                codec: codec
            )
        )
        var packet: Data?
        var frames: [SoftwareEncodedFrame] = []
        for index in 0..<3 {
            let encoded = encoder.encode(
                pixelBuffer: source,
                presentationTimeUS: UInt64(index) * 33_333,
                forceKeyframe: index == 0
            )
            if index == 0 {
                XCTAssertEqual(encoded?.isKeyframe, true)
                packet = encoded?.data
            }
            frames.append(try XCTUnwrap(encoded))
        }
        let first = try XCTUnwrap(packet)

        let decoder = try SoftwareVideoDecoder(width: width, height: height, chroma: chroma, codec: codec)
        let decoded = try XCTUnwrap(decoder.decode(
            data: first,
            presentationTimeUS: 0,
            isKeyframe: true
        ))
        XCTAssertEqual(decoded.width, width)
        XCTAssertEqual(decoded.height, height)
        XCTAssertEqual(decoded.chroma, chroma)
        XCTAssertEqual(
            decoded.data.count,
            chroma.is444 ? width * height * 3 : width * height * 3 / 2
        )
        let pixelBuffer = try XCTUnwrap(decoded.makePixelBuffer())
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        XCTAssertGreaterThanOrEqual(uvStride, chroma.is444 ? width * 2 : width)

        for frame in frames.dropFirst() {
            XCTAssertNotNil(decoder.decode(data: frame.data, presentationTimeUS: frame.presentationTimeUS, isKeyframe: frame.isKeyframe))
        }

        encoder.stop()
        decoder.stop()
    }

    private func makeBGRABuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &buffer
        )
        let pixelBuffer = try XCTUnwrap(buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixelBuffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw XCTSkip("BGRA buffer is not accessible")
        }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                bytes[offset] = UInt8((x * 4) & 0xFF)
                bytes[offset + 1] = UInt8((y * 4) & 0xFF)
                bytes[offset + 2] = UInt8((x + y) & 0xFF)
                bytes[offset + 3] = 0xFF
            }
        }
        return pixelBuffer
    }
}
