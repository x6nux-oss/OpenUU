import CoreVideo
import XCTest
@testable import OpenUUApp

final class HiDPIDownsamplerTests: XCTestCase {
    func testFourKCheckerboardIsFilteredToOneKWithChromaPreserved() throws {
        let source = try makeBuffer(width: 3840, height: 2160, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        try fillCheckerboard(source)

        var downsampler = HiDPIDownsampler()
        let scaled = try XCTUnwrap(downsampler.resize(source, width: 1920, height: 1080))
        XCTAssertEqual(CVPixelBufferGetWidth(scaled), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(scaled), 1080)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(scaled), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(scaled, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(scaled, .readOnly) }

        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(scaled, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(scaled, 1)).assumingMemoryBound(to: UInt8.self)
        let centerLuma = luma[540 * CVPixelBufferGetBytesPerRowOfPlane(scaled, 0) + 960]
        let centerChroma = 270 * CVPixelBufferGetBytesPerRowOfPlane(scaled, 1) + 960
        XCTAssertEqual(Int(centerLuma), 128, accuracy: 3)
        XCTAssertEqual(chroma[centerChroma], 64)
        XCTAssertEqual(chroma[centerChroma + 1], 192)
    }

    func testBGRAChannelsSurviveDownsampling() throws {
        let source = try makeBuffer(width: 16, height: 16, format: kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(source, []), kCVReturnSuccess)
        do {
            defer { CVPixelBufferUnlockBaseAddress(source, []) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(source)).assumingMemoryBound(to: UInt8.self)
            for row in 0..<16 {
                for column in 0..<16 {
                    let offset = row * CVPixelBufferGetBytesPerRow(source) + column * 4
                    pixels[offset] = 32
                    pixels[offset + 1] = 96
                    pixels[offset + 2] = 192
                    pixels[offset + 3] = 255
                }
            }
        }

        var downsampler = HiDPIDownsampler()
        let scaled = try XCTUnwrap(downsampler.resize(source, width: 8, height: 8))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(scaled), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(scaled, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(scaled, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(scaled)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: pixels, count: 4)), [32, 96, 192, 255])
        XCTAssertNil(downsampler.resize(source, width: 32, height: 32))
    }

    func testBGRADiagonalEdgesAreAntialiasedWhenReduced() throws {
        let source = try makeBuffer(width: 128, height: 128, format: kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(source, []), kCVReturnSuccess)
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(source)).assumingMemoryBound(to: UInt8.self)
        for row in 0..<128 {
            for column in 0..<128 {
                let offset = row * CVPixelBufferGetBytesPerRow(source) + column * 4
                let value: UInt8 = column >= row ? 255 : 0
                pixels[offset] = value
                pixels[offset + 1] = value
                pixels[offset + 2] = value
                pixels[offset + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        var downsampler = HiDPIDownsampler()
        let reduced = try XCTUnwrap(downsampler.resize(source, width: 64, height: 64))
        XCTAssertEqual(CVPixelBufferLockBaseAddress(reduced, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(reduced, .readOnly) }
        let output = try XCTUnwrap(CVPixelBufferGetBaseAddress(reduced)).assumingMemoryBound(to: UInt8.self)
        let edge = output[32 * CVPixelBufferGetBytesPerRow(reduced) + 32 * 4]
        XCTAssertGreaterThan(edge, 10)
        XCTAssertLessThan(edge, 245)
    }

    private func makeBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, nil, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func fillCheckerboard(_ buffer: CVPixelBuffer) throws {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<2160 {
            for column in 0..<3840 {
                luma[row * lumaStride + column] = (row + column).isMultiple(of: 2) ? 0 : 255
            }
        }
        for row in 0..<1080 {
            for column in 0..<1920 {
                let offset = row * chromaStride + column * 2
                chroma[offset] = 64
                chroma[offset + 1] = 192
            }
        }
    }
}
