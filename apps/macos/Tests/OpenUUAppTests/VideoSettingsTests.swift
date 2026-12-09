import CoreGraphics
import CoreVideo
import XCTest
@testable import OpenUUApp

final class VideoSettingsTests: XCTestCase {
    func testVirtualDisplayKeepsRetinaWithinItsExistingPixelBudget() throws {
        XCTAssertEqual(VirtualDisplayResolution.presets.prefix(3).map(\.pickerLabel), [
            "1K · 1920×1080", "2K · 2560×1440", "4K · 3840×2160",
        ])
        let fullHD = try XCTUnwrap(VirtualDisplayResolution("1920×1080"))
        XCTAssertFalse(fullHD.isHiDPI)
        XCTAssertEqual(fullHD.pixelWidth, 1920)
        XCTAssertEqual(fullHD.pixelHeight, 1080)
        let retina = try XCTUnwrap(VirtualDisplayResolution("4k-hidpi"))
        XCTAssertTrue(retina.isHiDPI)
        XCTAssertEqual(retina.width, 1920)
        XCTAssertEqual(retina.height, 1080)
        XCTAssertEqual(retina.pixelWidth, 3840)
        XCTAssertEqual(retina.pixelHeight, 2160)
        XCTAssertTrue(VirtualDisplayResolution.presets.contains(retina))
        XCTAssertNotEqual(fullHD, retina)
        XCTAssertFalse(VirtualDisplayResolution.presets[1].isHiDPI)
        XCTAssertFalse(VirtualDisplayResolution.standard.isHiDPI)

        let uhd = try XCTUnwrap(VirtualDisplayResolution(" 4K "))
        XCTAssertEqual(uhd.label, "3840×2160")
        XCTAssertFalse(uhd.isHiDPI)
        XCTAssertEqual(uhd.pixelWidth, 3840)
        XCTAssertEqual(uhd.pixelHeight, 2160)
        XCTAssertEqual(uhd, VirtualDisplayResolution("3840 x 2160"))
        XCTAssertEqual(VirtualDisplayResolution("2160×3840")?.pixelHeight, 3840)
        XCTAssertNil(VirtualDisplayResolution("3841×2160"))
    }

    func testPresetsAndManualBitrateReachEncoder() {
        let engine = ScreenCaptureEngine()
        XCTAssertEqual(HostVideoQuality.maxBitrateLimitMbps, 120)
        let size = CGSize(width: 1920, height: 1080)
        for (preset, expectedWidth) in [(HostVideoQuality.standard, 960), (.hd, 1280), (.superHD, 1920), (.bluRay, 2560), (.original, 3840)] {
            engine.hostVideoQuality = preset
            XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, expectedWidth)
        }
        engine.hiDPIDownsamplingEnabled = true
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 3840)
        engine.hiDPIDownsamplingEnabled = false

        engine.hostVideoQuality = .hd
        engine.clientQuality.mode = .original
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 1280)
        engine.clientQuality.mode = .low
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 960)
        engine.clientQuality = .default

        engine.hostVideoQuality = .standard
        XCTAssertEqual(engine.computeTargetBitrate(width: 960, height: 540, fps: 60), 2_000_000)
        engine.hostBitrateLimitMbps = 3
        XCTAssertEqual(engine.computeTargetBitrate(width: 960, height: 540, fps: 60), 2_000_000)
        engine.networkTier = .wanRelay
        XCTAssertEqual(engine.computeTargetBitrate(width: 960, height: 540, fps: 60), 1_200_000)
    }

    func testManualBitrateRaisesLanCapWithoutChangingAuto() {
        let engine = ScreenCaptureEngine()
        engine.hostVideoQuality = .original
        engine.clientQuality.mode = .original

        XCTAssertEqual(engine.computeTargetBitrate(width: 3840, height: 2160, fps: 120), 16_000_000)
        engine.hostBitrateLimitMbps = 120
        XCTAssertGreaterThan(engine.computeTargetBitrate(width: 3840, height: 2160, fps: 120), 16_000_000)
        XCTAssertLessThanOrEqual(engine.computeTargetBitrate(width: 3840, height: 2160, fps: 120), 120_000_000)
        engine.hostBitrateLimitMbps = 10
        XCTAssertLessThanOrEqual(engine.computeTargetBitrate(width: 3840, height: 2160, fps: 120), 10_000_000)
    }

    func testUncappedFPSStillHonorsNetworkAndClientLimits() {
        let engine = ScreenCaptureEngine()
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 120), 120)
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 0), 0)
        engine.clientQuality.maxFPS = 60
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 0), 60)
        engine.networkTier = .wanRelay
        XCTAssertEqual(engine.effectiveTargetFPS(baseFPS: 0), 24)
    }

    func testHiDPIDownsamplingEncodesAtLogicalSizeWithDynamicResolutionDisabled() {
        let engine = ScreenCaptureEngine()
        let size = CGSize(width: 1202, height: 750)
        engine.dynamicResolutionEnabled = false
        engine.hiDPIDownsamplingEnabled = true

        let downsampled = engine.effectiveEncodeDimensions(for: size)
        XCTAssertEqual(downsampled.w, 1202)
        XCTAssertEqual(downsampled.h, 750)
        let capture = engine.effectiveCaptureDimensions(for: size, encoding: downsampled)
        XCTAssertEqual(capture.w, 2404)
        XCTAssertEqual(capture.h, 1500)

        engine.hiDPIDownsamplingEnabled = false
        let native = engine.effectiveEncodeDimensions(for: size)
        XCTAssertEqual(native.w, 2404)
        XCTAssertEqual(native.h, 1500)
    }

    func testSingleWindowSupersamplingPreservesLogicalSizeAbove1080p() {
        let engine = ScreenCaptureEngine()
        let size = CGSize(width: 2400, height: 1350)
        engine.hiDPIDownsamplingEnabled = true

        let encoding = engine.effectiveEncodeDimensions(for: size)
        let capture = engine.effectiveCaptureDimensions(for: size, encoding: encoding)
        XCTAssertEqual(encoding.w, 2400)
        XCTAssertEqual(encoding.h, 1350)
        XCTAssertEqual(capture.w, 4800)
        XCTAssertEqual(capture.h, 2700)
    }

    func testSingleWindowOnHiDPIVirtualDisplayPreservesNativePixels() {
        let engine = ScreenCaptureEngine()
        engine.usesVirtualDisplayHiDPI = true
        engine.hiDPIDownsamplingEnabled = true
        engine.hostVideoQuality = .original
        let size = CGSize(width: 1920, height: 1080)

        let encoding = engine.effectiveEncodeDimensions(for: size)
        let capture = engine.effectiveCaptureDimensions(for: size, encoding: encoding)
        XCTAssertEqual(encoding.w, 3840)
        XCTAssertEqual(encoding.h, 2160)
        XCTAssertEqual(capture.w, 3840)
        XCTAssertEqual(capture.h, 2160)

        engine.hostVideoQuality = .auto
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 3840)

        engine.hostVideoQuality = .hd
        let cappedEncoding = engine.effectiveEncodeDimensions(for: size)
        let nativeCapture = engine.effectiveCaptureDimensions(for: size, encoding: cappedEncoding)
        XCTAssertEqual(cappedEncoding.w, 1280)
        XCTAssertEqual(cappedEncoding.h, 720)
        XCTAssertEqual(nativeCapture.w, 3840)
        XCTAssertEqual(nativeCapture.h, 2160)
    }

    func testOriginalSingleWindowPreservesRetinaPixelsWithSupersamplingEnabled() {
        let engine = ScreenCaptureEngine()
        engine.hiDPIDownsamplingEnabled = true
        engine.dynamicResolutionEnabled = false
        engine.hostVideoQuality = .original
        let size = CGSize(width: 1202, height: 750)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 2404)
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).h, 1500)

        engine.hostVideoQuality = .hd
        engine.clientQuality.mode = .original
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 1280)
    }

    func testRemovedRawQualityMigratesToOriginal() {
        XCTAssertEqual(HostVideoQuality.allCases.map(\.rawValue), [
            "auto", "standard", "hd", "superHD", "bluRay", "original",
        ])
        XCTAssertEqual(AppState.migratedHostVideoQuality("raw"), .original)
        XCTAssertNil(AppState.migratedHostVideoQuality("unknown"))
    }

    func testOriginalDesktopPreservesNativeHiDPIPixelsBeforeEncoding() {
        let engine = ScreenCaptureEngine()
        engine.isDesktopCapture = true
        engine.usesVirtualDisplayHiDPI = true
        engine.hiDPIDownsamplingEnabled = true
        engine.hostVideoQuality = .original
        engine.clientQuality.mode = .original
        let size = CGSize(width: 1920, height: 1080)

        let encoding = engine.effectiveEncodeDimensions(for: size)
        XCTAssertEqual(encoding.w, 3840)
        XCTAssertEqual(encoding.h, 2160)
        XCTAssertEqual(engine.capturePixelFormat, kCVPixelFormatType_32BGRA)

        engine.hostVideoQuality = .auto
        engine.clientQuality.mode = .auto
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 3840)

        engine.hostVideoQuality = .superHD
        engine.clientQuality.mode = .balanced
        XCTAssertEqual(engine.effectiveEncodeDimensions(for: size).w, 1920)
        XCTAssertEqual(engine.effectiveCaptureDimensions(for: size, encoding: (1920, 1080)).w, 3840)
    }

    func testQualityCapsKeepNativeRGBCaptureForFilteredDownsampling() {
        let engine = ScreenCaptureEngine()
        engine.hostVideoQuality = .hd
        let size = CGSize(width: 1920, height: 1080)
        let encoding = engine.effectiveEncodeDimensions(for: size)
        XCTAssertEqual(encoding.w, 1280)
        XCTAssertEqual(engine.effectiveCaptureDimensions(for: size, encoding: encoding).w, 3840)
        XCTAssertEqual(engine.effectiveCaptureDimensions(for: size, encoding: encoding).h, 2160)
        XCTAssertEqual(engine.capturePixelFormat, kCVPixelFormatType_32BGRA)
    }
}
