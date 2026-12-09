import CoreVideo
import os
import VideoToolbox
import XCTest
@testable import OpenUUApp

final class AppleVideoEnhancementTests: XCTestCase {
    private struct CompressedFrame: @unchecked Sendable {
        let sample: CMSampleBuffer
    }

    func testOnlyEnhancesLowResolutionFramesThatNeedUpscaling() {
        XCTAssertTrue(AppleVideoEnhancement.isEligible(width: 960, height: 540, viewport: CGSize(width: 1440, height: 810)))
        XCTAssertTrue(AppleVideoEnhancement.isEligible(width: 720, height: 1280, viewport: CGSize(width: 1440, height: 2560)))
        XCTAssertFalse(AppleVideoEnhancement.isEligible(width: 960, height: 540, viewport: CGSize(width: 1440, height: 809)))
        XCTAssertFalse(AppleVideoEnhancement.isEligible(width: 1920, height: 1080, viewport: CGSize(width: 3840, height: 2160)))
    }

    func testMetalPreservesColorAndOrientationAtTwoTimesResolution() throws {
        guard let gpu = AppleSuperResolutionGPU.shared else { throw XCTSkip("当前环境未提供 Metal 推理设备") }
        let width = 96
        let height = 54
        var input: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &input), kCVReturnSuccess)
        let frame = try XCTUnwrap(input)
        CVPixelBufferLockBaseAddress(frame, [])
        let source = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            for column in 0..<width {
                let pixel = source + row * CVPixelBufferGetBytesPerRow(frame) + column * 4
                pixel[0] = row < height / 2 ? 0 : 255
                pixel[1] = 0
                pixel[2] = row < height / 2 ? 255 : 0
                pixel[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let surface = AppleSuperResolutionSurface(waitMilliseconds: 1_000)
        let output = try XCTUnwrap(gpu.upscale(frame, using: surface))
        XCTAssertEqual(CVPixelBufferGetWidth(output), width * 2)
        XCTAssertEqual(CVPixelBufferGetHeight(output), height * 2)
        CVPixelBufferLockBaseAddress(output, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(output)).assumingMemoryBound(to: UInt8.self)
        XCTAssertLessThan(pixels[0], 3)
        XCTAssertGreaterThan(pixels[2], 252)
        let bottom = pixels + (height * 2 - 1) * CVPixelBufferGetBytesPerRow(output)
        XCTAssertGreaterThan(bottom[0], 252)
        XCTAssertLessThan(bottom[2], 3)
    }

    func testH264SwitchesToLocalEnhancementAtKeyframeAndKeepsTiming() throws {
        guard let gpu = AppleSuperResolutionGPU.shared else { throw XCTSkip("当前环境未提供 Metal 推理设备") }
        let width = 96
        let height = 54
        var input: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &input), kCVReturnSuccess)
        let frame = try XCTUnwrap(input)
        CVPixelBufferLockBaseAddress(frame, [])
        if let address = CVPixelBufferGetBaseAddress(frame) { memset(address, 160, CVPixelBufferGetDataSize(frame)) }
        CVPixelBufferUnlockBaseAddress(frame, [])

        var encoder: VTCompressionSession?
        XCTAssertEqual(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder), noErr)
        let compressor = try XCTUnwrap(encoder)
        defer { VTCompressionSessionInvalidate(compressor) }
        VTSessionSetProperty(compressor, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(compressor, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let timestamp = CMTime(value: 15, timescale: 60)
        let result = OSAllocatedUnfairLock<CompressedFrame?>(initialState: nil)
        XCTAssertEqual(VTCompressionSessionEncodeFrame(compressor, imageBuffer: frame, presentationTimeStamp: timestamp,
            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
                if status == noErr, let sample { result.withLock { $0 = CompressedFrame(sample: sample) } }
            }, noErr)
        VTCompressionSessionCompleteFrames(compressor, untilPresentationTimeStamp: .invalid)
        let sample = try XCTUnwrap(result.withLock { $0 }).sample
        let enhancement = AppleVideoEnhancement(gpuWaitMilliseconds: 1_000)
        enhancement.gpu = gpu
        enhancement.setViewport(CGSize(width: width, height: height))
        XCTAssertTrue(enhancement.process(sample, keyframe: true)?.sample === sample)
        enhancement.enabled = true
        XCTAssertTrue(enhancement.setViewport(CGSize(width: width * 2, height: height * 2)))
        XCTAssertTrue(enhancement.process(sample, keyframe: false)?.sample === sample)
        let enhanced = try XCTUnwrap(enhancement.process(sample, keyframe: true))
        XCTAssertTrue(enhanced.enhanced)
        XCTAssertTrue(enhanced.flush)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(enhanced.sample), timestamp)
        enhancement.enabled = false
        let restored = try XCTUnwrap(enhancement.process(sample, keyframe: true))
        XCTAssertTrue(restored.flush)
        XCTAssertTrue(restored.sample === sample)
    }
}
