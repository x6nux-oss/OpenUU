import CoreMedia
import CoreVideo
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

    private func roundTrip(chroma: SoftwareVideoChroma) throws {
        guard SoftwareVideoCodecEnvironment.isAvailable else {
            throw XCTSkip("libvpx is not linked")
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
                chroma: chroma
            )
        )
        var packet: Data?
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
        }
        let first = try XCTUnwrap(packet)

        let decoder = try SoftwareVideoDecoder(width: width, height: height, chroma: chroma)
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
