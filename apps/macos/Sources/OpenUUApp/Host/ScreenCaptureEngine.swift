import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import VideoToolbox

enum StreamNetworkTier: String, Sendable {
    case lan = "lan"
    case wanDirect = "wan_direct"
    case wanRelay = "wan_relay"

    var prefersHEVC: Bool {
        self != .lan
    }

    var label: String {
        switch self {
        case .lan: return L10n.t("tier.lan")
        case .wanDirect: return L10n.t("tier.wan_direct")
        case .wanRelay: return L10n.t("tier.wan_relay")
        }
    }
}

enum StreamQualityMode: UInt32, Sendable, Equatable {
    case auto = 0
    case high = 1
    case balanced = 2
    case smooth = 3
    case low = 4
    case original = 5
}

enum HostVideoQuality: String, CaseIterable, Sendable {
    case auto, standard, hd, superHD, bluRay, original

    static let maxBitrateLimitMbps = 120

    var maxLongEdge: CGFloat? {
        switch self {
        case .auto, .original: nil
        case .standard: 960
        case .hd: 1280
        case .superHD: 1920
        case .bluRay: 2560
        }
    }

    var bitrateLimitMbps: Int {
        switch self {
        case .auto, .original: 0
        case .standard: 2
        case .hd: 3
        case .superHD: 6
        case .bluRay: 10
        }
    }
}

struct ClientStreamQualityConfig: Sendable, Equatable {
    var mode: StreamQualityMode = .auto
    var maxLongEdge: Int = 0
    var maxFPS: Int = 0
    var maxBitrateKbps: Int = 0
    var preferHEVC: Bool = false
    var hevcUnsupported: Bool = false
    var supportsVP9: Bool = false
    var prefer444: Bool = false
    var preferredCodec: UInt32 = 0
    var supportsVP8: Bool = false
    var supportsAV1: Bool = false

    func supports(_ codec: SoftwareVideoCodec) -> Bool {
        switch codec {
        case .vp8: supportsVP8
        case .vp9: supportsVP9
        case .av1: supportsAV1
        }
    }

    static let `default` = ClientStreamQualityConfig()
}

/// One feedback sample may carry sender-queue data, receiver stats, or both.
/// `nil` means the sender queue was not sampled, so it must not affect baseline or recovery.
struct VideoFeedbackSample: Sendable, Equatable {
    let queueDelayMs: UInt32?
    let receivedFPS: UInt32
    let renderQueueMs: UInt32
    let displayQueueMs: UInt32
    let skippedFrames: UInt32
    let rendererStalls: UInt32
    private let receiverReported: Bool

    init(
        queueDelayMs: UInt32? = nil,
        receivedFPS: UInt32 = 0,
        renderQueueMs: UInt32 = 0,
        displayQueueMs: UInt32 = 0,
        skippedFrames: UInt32 = 0,
        rendererStalls: UInt32 = 0
    ) {
        self.queueDelayMs = queueDelayMs
        self.receivedFPS = receivedFPS
        self.renderQueueMs = renderQueueMs
        self.displayQueueMs = displayQueueMs
        self.skippedFrames = skippedFrames
        self.rendererStalls = rendererStalls
        self.receiverReported = receivedFPS > 0 || renderQueueMs > 0 || displayQueueMs > 0
            || skippedFrames > 0 || rendererStalls > 0
    }

    var hasReceiverFeedback: Bool { receiverReported }
}

/// Sender-side QoS: confirmed queue excess lowers bitrate first, then FPS, then resolution.
/// Receiver backlog is handled separately and lowers FPS before touching network quality.
struct VideoQoSState: Sendable {
    static let queueExcessThresholdMs: UInt32 = 120
    static let confirmations = 3
    static let recoveryConfirmations = 3
    static let holdSamples = 6

    private(set) var bitrateScale = 1.0
    private(set) var fpsScale = 1.0
    private(set) var resolutionScale = 1.0
    private(set) var receiverFPSScale = 1.0
    private(set) var networkSampleCount = 0

    private var networkBadSamples = 0
    private var networkGoodSamples = 0
    private var holdRemaining = 0
    private var receiverBadSamples = 0
    private var receiverGoodSamples = 0

    @discardableResult
    mutating func ingest(_ sample: VideoFeedbackSample) -> Bool {
        var changed = false
        if let queueDelayMs = sample.queueDelayMs {
            networkSampleCount += 1
            if queueDelayMs >= Self.queueExcessThresholdMs {
                networkGoodSamples = 0
                networkBadSamples += 1
                if networkBadSamples >= Self.confirmations {
                    networkBadSamples = 0
                    holdRemaining = Self.holdSamples
                    changed = reduceNetworkQuality()
                }
            } else {
                networkBadSamples = 0
                if holdRemaining > 0 {
                    holdRemaining -= 1
                } else {
                    networkGoodSamples += 1
                    if networkGoodSamples >= Self.recoveryConfirmations {
                        networkGoodSamples = 0
                        changed = recoverNetworkQuality() || changed
                    }
                }
            }
        }

        guard sample.hasReceiverFeedback else { return changed }
        let receiverBad = sample.rendererStalls > 0
            || sample.skippedFrames > 0
            || sample.displayQueueMs >= 180
            || sample.renderQueueMs >= 320
        let receiverGood = sample.rendererStalls == 0
            && sample.skippedFrames == 0
            && sample.displayQueueMs < 80
            && sample.renderQueueMs < 120
        if receiverBad {
            receiverGoodSamples = 0
            receiverBadSamples += 1
            if receiverBadSamples >= Self.confirmations {
                receiverBadSamples = 0
                receiverFPSScale = max(0.5, receiverFPSScale * 0.8)
                changed = true
            }
        } else if receiverGood {
            receiverBadSamples = 0
            receiverGoodSamples += 1
            if receiverGoodSamples >= Self.recoveryConfirmations {
                receiverGoodSamples = 0
                if receiverFPSScale < 1 {
                    receiverFPSScale = min(1, receiverFPSScale / 0.8)
                    changed = true
                }
            }
        }
        return changed
    }

    private mutating func reduceNetworkQuality() -> Bool {
        if bitrateScale > 0.56 {
            bitrateScale = max(0.45, bitrateScale * 0.78)
        } else if fpsScale > 0.55 {
            fpsScale = max(0.5, fpsScale * 0.8)
        } else if resolutionScale > 0.55 {
            resolutionScale = max(0.5, resolutionScale * 0.85)
        } else {
            return false
        }
        return true
    }

    private mutating func recoverNetworkQuality() -> Bool {
        if resolutionScale < 1 {
            resolutionScale = min(1, resolutionScale / 0.85)
        } else if fpsScale < 1 {
            fpsScale = min(1, fpsScale / 0.8)
        } else if bitrateScale < 1 {
            bitrateScale = min(1, bitrateScale / 0.78)
        } else {
            return false
        }
        return true
    }
}

/// Bounded retries for cached-frame refreshes. Delivery is accepted only for the current token.
struct StaticRefreshState: Sendable {
    static let maxAttempts = 3
    private(set) var attempts = 0
    private(set) var pendingToken: UInt64?
    private var nextToken: UInt64 = 0

    var hasPending: Bool { pendingToken != nil }

    mutating func begin() -> UInt64? {
        guard pendingToken == nil, attempts < Self.maxAttempts else { return nil }
        attempts += 1
        nextToken &+= 1
        pendingToken = nextToken
        return nextToken
    }

    @discardableResult
    mutating func delivered(_ token: UInt64) -> Bool {
        guard pendingToken == token else { return false }
        pendingToken = nil
        attempts = 0
        return true
    }

    mutating func timedOut(_ token: UInt64) -> Bool {
        guard pendingToken == token else { return false }
        pendingToken = nil
        return attempts < Self.maxAttempts
    }

    mutating func cancel() {
        pendingToken = nil
        attempts = 0
    }
}

/// Captures a single macOS window via ScreenCaptureKit and hardware-encodes frames via VideoToolbox (H.264 / HEVC Annex-B).
final class ScreenCaptureEngine: NSObject, SCStreamOutput, @unchecked Sendable {
    static let videoTraceEnabled = ProcessInfo.processInfo.environment["OPENUU_TRACE_VIDEO"] == "1"
    private struct SendableSampleBuffer: @unchecked Sendable {
        let value: CMSampleBuffer
    }
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var softwareEncoder: SoftwareVideoEncoder?
    private var softwareChroma: SoftwareVideoChroma?
    private var softwareCodec: SoftwareVideoCodec?
    private var softwareFallback = false
    private var softwareUnavailable = false
    private var lastSoftwarePTS: UInt64 = 0
    private var encoderGeneration: UInt64 = 0
    private var encoderCache: [String: VTCompressionSession] = [:]
    private var activeEncoderWidth: Int32 = 0
    private var activeEncoderHeight: Int32 = 0
    private let captureQueue = DispatchQueue(label: "ren.onekb.openuu.capture", qos: .userInteractive)
    private var targetWindowID: UInt32 = 0
    /// Always reports the 2x Retina logical-equivalent dimensions in packet headers so the Client window
    /// never resizes or shifts mouse coordinates when internal capture resolution scales down during video motion.
    private var encodedWidth: UInt16 = 0
    private var encodedHeight: UInt16 = 0
    private var forceNextKeyframe = true
    private var currentFilter: SCContentFilter?
    private var currentConfig: SCStreamConfiguration?
    private let privacyLock = NSLock()
    private var privacyExcludedWindowIDs: Set<CGWindowID> = []
    private var lastDesktopCaptureRequest: (display: SCDisplay, windowID: UInt32, fps: Int,
                                            scaleFactor: CGFloat, excludeInputHUDs: Bool)?
    private var currentFPS: Int = 60
    private var lastTrackedSize: CGSize = .zero
    var isDesktopCapture = false
    private var isFloatingPopover: Bool = false
    private var isNativeMenuPopover: Bool = false
    private var hasDetectedAlphaTrim: Bool = false
    private var captureScaleFactor: CGFloat = 2.0
    var usesVirtualDisplayHiDPI = false
    var dynamicResolutionEnabled: Bool = true
    var hiDPIDownsamplingEnabled = false
    private var hiDPIDownsampler = HiDPIDownsampler()
    var networkTier: StreamNetworkTier = .lan
    var linkRTTMs: UInt32 = 0
    var clientQuality: ClientStreamQualityConfig = .default
    var hostVideoQuality: HostVideoQuality = .auto
    var hostBitrateLimitMbps = 0
    private(set) var qosState = VideoQoSState()
    private var congestionLevel: Int = 0
    private var congestionDecayWorkItem: DispatchWorkItem?
    private var activeEncoderUsingHEVC: Bool = false
    private var pixelCropRect: (x: Int, y: Int, w: Int, h: Int)?
    private var croppedPixelBuffer: CVPixelBuffer?
    private var lastEncodedPixelBuffer: CVPixelBuffer?
    private var lastEncodedPTS: CMTime = .invalid
    private var encodedFrameCount: UInt64 = 0
    private var hasDeliveredFrame = false
    private var resizeDropBudget: Int = 0
    private var expectedEncodeWidth: Int = 0
    private var expectedEncodeHeight: Int = 0
    private var idleRefineWorkItem: DispatchWorkItem?
    private var staticRefreshWorkItem: DispatchWorkItem?
    private var staticRefreshState = StaticRefreshState()

    var onEncodedFrame: ((_ codec: UInt8, _ flags: UInt8, _ windowID: UInt32, _ ptsUS: UInt64, _ width: UInt16, _ height: UInt16, _ data: Data) -> Bool)?

    private var fallbackSoftwareCodec: SoftwareVideoCodec? {
        guard !isFloatingPopover, !softwareUnavailable else { return nil }
        return [SoftwareVideoCodec.vp9, .av1, .vp8].first {
            clientQuality.supports($0) && SoftwareVideoCodecEnvironment.isAvailable($0)
        }
    }

    private func withPrivacyLock<T>(_ body: () -> T) -> T {
        privacyLock.lock()
        defer { privacyLock.unlock() }
        return body()
    }

    private var requestedSoftwareChroma: SoftwareVideoChroma? {
        guard let codec = requestedSoftwareCodec else { return nil }
        return clientQuality.prefer444 && codec != .vp8 ? .yuv444 : .yuv420
    }

    private var requestedSoftwareCodec: SoftwareVideoCodec? {
        guard !isFloatingPopover, !softwareUnavailable else { return nil }
        if let codec = SoftwareVideoCodec(rawValue: UInt8(clamping: clientQuality.preferredCodec)) {
            return clientQuality.supports(codec) && SoftwareVideoCodecEnvironment.isAvailable(codec) ? codec : nil
        }
        guard clientQuality.preferredCodec == 0, softwareFallback || clientQuality.prefer444 else { return nil }
        return [SoftwareVideoCodec.vp9, .av1, .vp8].first {
            clientQuality.supports($0) && SoftwareVideoCodecEnvironment.isAvailable($0) &&
                (!clientQuality.prefer444 || $0 != .vp8)
        }
    }

    private var wantsHEVC: Bool {
        guard !clientQuality.hevcUnsupported, !isFloatingPopover, clientQuality.preferredCodec != 1 else { return false }
        return clientQuality.preferredCodec == 2 || networkTier.prefersHEVC || clientQuality.preferHEVC ||
            clientQuality.mode == .smooth || clientQuality.mode == .low
    }

    var capturePixelFormat: OSType {
        !isFloatingPopover || !isNativeMenuPopover ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    private var backingScale: CGFloat {
        max(1, captureScaleFactor)
    }

    private var usesHiDPISupersampling: Bool {
        !isFloatingPopover && backingScale > 1 && (usesVirtualDisplayHiDPI || hiDPIDownsamplingEnabled)
    }

    func effectiveCaptureDimensions(for logicalSize: CGSize, encoding: (w: Int, h: Int)) -> (w: Int, h: Int) {
        guard !isFloatingPopover else { return encoding }
        return Self.ensureMinimumEncodeDimensions(
            width: Int((logicalSize.width * backingScale).rounded()),
            height: Int((logicalSize.height * backingScale).rounded()),
            isPopover: false
        )
    }

    private func applyCapturePixelFormat(_ config: SCStreamConfiguration) {
        config.pixelFormat = capturePixelFormat
        Self.applyCanonicalSRGBStreamConfig(config, isBGRA: capturePixelFormat == kCVPixelFormatType_32BGRA)
    }
    var onContentInsetDetected: ((_ windowID: UInt32, _ insetOrigin: CGPoint, _ croppedLogicalSize: CGSize) -> Void)?

    /// Ensures small floating popovers/context menus meet hardware H.264/HEVC encoder & decoder minimum dimensions.
    private static func ensureMinimumEncodeDimensions(width: Int, height: Int, isPopover: Bool) -> (w: Int, h: Int) {
        var w = max(2, width & ~1)
        var h = max(2, height & ~1)
        if isPopover && (w < 128 || h < 128) {
            let scale = max(128.0 / CGFloat(w), 128.0 / CGFloat(h))
            w = max(128, Int(ceil(CGFloat(w) * scale)) & ~1)
            h = max(128, Int(ceil(CGFloat(h) * scale)) & ~1)
        }
        return (w, h)
    }

    /// Computes steady pixel dimensions for encoding.
    /// Preserves native 2x Retina / 1x physical backing resolution up to clean tier & client-quality budgets.
    func effectiveEncodeDimensions(for logicalSize: CGSize) -> (w: Int, h: Int) {
        let baseScale = backingScale
        let nativeW = max(2.0, logicalSize.width * baseScale)
        let nativeH = max(2.0, logicalSize.height * baseScale)
        let wantsOriginal = hostVideoQuality == .original || clientQuality.mode == .original

        let rawW: Int
        let rawH: Int
        if isFloatingPopover {
            rawW = max(2, Int(nativeW.rounded()) & ~1)
            rawH = max(2, Int(nativeH.rounded()) & ~1)
        } else {
            var targetMaxPx: CGFloat
            if dynamicResolutionEnabled {
                switch networkTier {
                case .lan:
                    targetMaxPx = wantsOriginal || isDesktopCapture || usesVirtualDisplayHiDPI ? 3840.0 : 3200.0
                case .wanDirect:
                    if linkRTTMs >= 140 || congestionLevel >= 2 {
                        targetMaxPx = 1280.0
                    } else if linkRTTMs >= 65 || congestionLevel == 1 {
                        targetMaxPx = 1600.0
                    } else {
                        targetMaxPx = 2560.0
                    }
                case .wanRelay:
                    // Sweet spot for desktop text clarity + 5G relay stability:
                    // 1080p (1920px) normally, 1600px on congestion/high RTT, 1280px only on severe congestion.
                    if linkRTTMs >= 300 && congestionLevel >= 2 {
                        targetMaxPx = 1280.0
                    } else if linkRTTMs >= 180 || congestionLevel >= 1 {
                        targetMaxPx = 1600.0
                    } else {
                        targetMaxPx = 1920.0
                    }
                }
            } else {
                targetMaxPx = switch networkTier {
                case .wanRelay: 2560.0
                case .lan, .wanDirect: 3840.0
                }
            }

            switch clientQuality.mode {
            case .auto, .original:
                if congestionLevel >= 2 {
                    targetMaxPx = min(targetMaxPx, 1280.0)
                } else if congestionLevel == 1 {
                    targetMaxPx = min(targetMaxPx, 1600.0)
                }
            case .high:
                targetMaxPx = min(targetMaxPx, 2560.0)
            case .balanced:
                targetMaxPx = min(targetMaxPx, 1920.0)
            case .smooth:
                targetMaxPx = min(targetMaxPx, 1280.0)
            case .low:
                targetMaxPx = min(targetMaxPx, 960.0)
            }

            if clientQuality.maxLongEdge > 0 {
                targetMaxPx = min(targetMaxPx, CGFloat(max(640, clientQuality.maxLongEdge)))
            }
            if let hostLimit = hostVideoQuality.maxLongEdge {
                targetMaxPx = min(targetMaxPx, hostLimit)
            }

            var outputScale = min(1, targetMaxPx / max(nativeW, nativeH))
            if usesHiDPISupersampling && !usesVirtualDisplayHiDPI && !isDesktopCapture && !wantsOriginal {
                outputScale = min(outputScale, 1 / baseScale)
            }
            if qosState.resolutionScale < 1 {
                outputScale *= qosState.resolutionScale
            }
            rawW = max(2, Int((nativeW * outputScale).rounded()) & ~1)
            rawH = max(2, Int((nativeH * outputScale).rounded()) & ~1)
        }
        return Self.ensureMinimumEncodeDimensions(width: rawW, height: rawH, isPopover: isFloatingPopover)
    }

    /// Uses ScreenCaptureKit's reported scale when it already detects Retina. Only when it reports
    /// 1x do we consult the display mode, which covers CGVirtualDisplay's 2x backing store.
    private static func effectivePixelScale(containing rect: CGRect, reported: CGFloat) -> CGFloat {
        let reportedScale = max(1.0, reported)
        guard reportedScale <= 1.0 else { return reportedScale }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return reportedScale
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return reportedScale
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        for id in displays.prefix(Int(count)) where CGDisplayBounds(id).contains(center) {
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { break }
            return max(1.0, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
        }
        return reportedScale
    }

    func effectiveTargetFPS(baseFPS: Int) -> Int {
        let requested = baseFPS == 0 ? Int.max : max(20, baseFPS)
        var tierCap: Int
        switch networkTier {
        case .lan:
            tierCap = requested
        case .wanDirect:
            let cap = (linkRTTMs >= 95 || congestionLevel >= 1) ? 30 : 45
            tierCap = min(cap, requested)
        case .wanRelay:
            let cap: Int
            if linkRTTMs >= 250 || congestionLevel >= 2 {
                cap = 18
            } else if linkRTTMs >= 160 || congestionLevel >= 1 {
                cap = 20
            } else {
                cap = 24
            }
            tierCap = min(cap, requested)
        }

        if congestionLevel >= 2 {
            tierCap = min(tierCap, 24)
        }

        if clientQuality.maxFPS > 0 {
            tierCap = min(tierCap, max(15, clientQuality.maxFPS))
        }
        let qosFPSScale = qosState.fpsScale * qosState.receiverFPSScale
        if qosFPSScale < 0.999 {
            let finiteCap = tierCap == Int.max ? 120 : tierCap
            tierCap = max(15, Int((Double(finiteCap) * qosFPSScale).rounded()))
        }
        return tierCap == Int.max ? 0 : max(15, tierCap)
    }

    private func captureFrameInterval(fps: Int) -> CMTime {
        return fps == 0 ? .zero : CMTime(value: 1, timescale: CMTimeScale(fps))
    }

    func startCapture(
        window: SCWindow,
        fps: Int = 60,
        scaleFactor: CGFloat = 2.0,
        treatAsFloatingPopover: Bool? = nil
    ) async throws {
        await stopCapture()
        // Build filter first so we can read the window's true backing `pointPixelScale` (1.0 on 1x Mac mini
        // external monitors, 2.0 on Retina displays) instead of assuming 2.0 and mismatching buffer dimensions!
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let filterScale = CGFloat(max(1.0, filter.pointPixelScale))

        self.targetWindowID = window.windowID
        self.currentFPS = fps
        self.isDesktopCapture = false
        self.isFloatingPopover = treatAsFloatingPopover ?? (window.windowLayer > 0)
        // Native macOS context/popup menus (`NSMenu`, `kCGPopUpMenuWindowLevel` == 101) use `NSVisualEffectView`
        // (`CABackdropLayer`) without custom outer transparent shadow margins. Capturing them with
        // `shouldBeOpaque = true` ensures ScreenCaptureKit renders an opaque system menu material in both
        // Light Mode and Dark Mode instead of leaving the backdrop transparent black!
        self.isNativeMenuPopover = self.isFloatingPopover && (window.windowLayer >= 100)
        self.hasDetectedAlphaTrim = isNativeMenuPopover
        self.pixelCropRect = nil
        self.croppedPixelBuffer = nil
        self.lastEncodedPixelBuffer = nil
        self.lastEncodedPTS = .invalid
        self.encodedFrameCount = 0
        self.hasDeliveredFrame = false
        self.resizeDropBudget = 0
        let pixelScale = Self.effectivePixelScale(containing: window.frame, reported: filterScale)
        self.captureScaleFactor = min(scaleFactor, pixelScale)
        self.lastTrackedSize = window.frame.size

        // Wire headers always carry 2x Retina-equivalent logical dimensions so Clients compute `logical = header / 2`.
        let reportedW = max(2, Int(window.frame.width * 2.0) & ~1)
        let reportedH = max(2, Int(window.frame.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)
        self.forceNextKeyframe = true

        let (encW, encH) = effectiveEncodeDimensions(for: window.frame.size)
        self.expectedEncodeWidth = encW
        self.expectedEncodeHeight = encH
        try activateEncoder(width: Int32(encW), height: Int32(encH), fps: fps)

        let effFPS = effectiveTargetFPS(baseFPS: fps)
        let config = SCStreamConfiguration()
        let capture = effectiveCaptureDimensions(for: window.frame.size, encoding: (encW, encH))
        config.width = capture.w
        config.height = capture.h
        config.minimumFrameInterval = captureFrameInterval(fps: effFPS)
        applyCapturePixelFormat(config)
        config.showsCursor = false
        config.queueDepth = usesHiDPISupersampling ? 3 : 6
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            // Always force `.best` so ScreenCaptureKit samples from the crisp 2x Retina backing store instead of
            // dropping to 1x nominal resolution!
            config.captureResolution = .best
            config.ignoreShadowsDisplay = true
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipDisplay = true
            config.ignoreGlobalClipSingleWindow = true
            // Keep opaque backing for normal windows and native `NSMenu` context menus; keep transparent
            // only for custom app popovers (`0 < windowLayer < 100`) until shadow-trim check completes.
            config.shouldBeOpaque = !isFloatingPopover || isNativeMenuPopover
            config.presenterOverlayPrivacyAlertSetting = .never
        }
        if #available(macOS 14.2, *) {
            // Each child window / Mini Program / floating popover is captured as its own independent stream by
            // `MultiWindowCaptureManager`, so never composite child windows into the parent window's backing frame.
            config.includeChildWindows = false
        }

        self.currentFilter = filter
        self.currentConfig = config

        let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()
        self.stream = scStream

        scheduleInitialScreenshotFallbacks(scStream: scStream, filter: filter, config: config)
    }

    private func scheduleInitialScreenshotFallbacks(
        scStream: SCStream,
        filter: SCContentFilter,
        config: SCStreamConfiguration
    ) {
        // Guarantee an immediate IDR keyframe even when a newly opened window is completely static
        // (e.g. WeChat Image Viewer showing a still photo) or resides on another macOS Space where
        // SCStream may not push an initial damage frame until interacted with. Retry at 450ms in case
        // the window backing store was still initializing at 140ms.
        Task { [weak self] in
            for delayMs in [140, 450] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self else { return }
                let needsInitialFallback: Bool = self.captureQueue.sync {
                    self.stream === scStream && !self.hasDeliveredFrame
                }
                guard needsInitialFallback else { return }
                if let shotBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                    contentFilter: filter,
                    configuration: config
                ) {
                    let wrapped = SendableSampleBuffer(value: shotBuffer)
                    self.captureQueue.async { [weak self] in
                        guard let self, self.stream === scStream, !self.hasDeliveredFrame else { return }
                        self.forceNextKeyframe = true
                        self.encodeCapturedSampleBuffer(wrapped.value, ignoreIdleStatus: true)
                    }
                }
            }
        }
    }

    /// Captures an entire macOS display (Full Remote Desktop mode) using `SCContentFilter(display:excludingWindows:)`.
    func startDesktopCapture(
        display: SCDisplay,
        windowID: UInt32,
        fps: Int = 45,
        scaleFactor: CGFloat = 2.0,
        excludeInputHUDs: Bool = true
    ) async throws {
        await stopCapture()
        let privacyWindowIDs = withPrivacyLock { privacyExcludedWindowIDs }

        var excludedWindows: [SCWindow] = []
        if excludeInputHUDs || !privacyWindowIDs.isEmpty,
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            if excludeInputHUDs {
                excludedWindows = content.windows.filter { win in
                    let bid = (win.owningApplication?.bundleIdentifier ?? "").lowercased()
                    return bid.contains("cursoruiviewservice") ||
                        bid == "com.apple.textinputswitcher" ||
                        bid == "com.apple.textinputmenuagent" ||
                        bid.contains(".inputmethod.")
                }
            }
            if !privacyWindowIDs.isEmpty {
                let windowsByID = Dictionary(
                    uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) }
                )
                let overlays = privacyWindowIDs.compactMap { windowsByID[$0] }
                guard overlays.count == privacyWindowIDs.count else {
                    throw NSError(domain: "OpenUU.PrivacyScreen", code: 1)
                }
                excludedWindows.append(contentsOf: overlays)
            }
        } else if !privacyWindowIDs.isEmpty {
            throw NSError(domain: "OpenUU.PrivacyScreen", code: 1)
        }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let filterScale = CGFloat(max(1.0, filter.pointPixelScale))

        self.targetWindowID = windowID
        self.currentFPS = fps
        self.isDesktopCapture = true
        self.isFloatingPopover = false
        self.isNativeMenuPopover = false
        self.hasDetectedAlphaTrim = false
        self.pixelCropRect = nil
        self.croppedPixelBuffer = nil
        self.lastEncodedPixelBuffer = nil
        self.lastEncodedPTS = .invalid
        self.encodedFrameCount = 0
        self.hasDeliveredFrame = false
        self.resizeDropBudget = 0
        let pixelScale = Self.effectivePixelScale(
            containing: CGDisplayBounds(display.displayID),
            reported: filterScale
        )
        self.captureScaleFactor = min(scaleFactor, pixelScale)
        let logicalSize = CGDisplayBounds(display.displayID).size
        self.lastTrackedSize = logicalSize

        let reportedW = max(2, Int(logicalSize.width * 2.0) & ~1)
        let reportedH = max(2, Int(logicalSize.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)
        self.forceNextKeyframe = true

        let (encW, encH) = effectiveEncodeDimensions(for: logicalSize)
        self.expectedEncodeWidth = encW
        self.expectedEncodeHeight = encH
        try activateEncoder(width: Int32(encW), height: Int32(encH), fps: fps)

        let effFPS = effectiveTargetFPS(baseFPS: fps)
        let config = SCStreamConfiguration()
        let capture = effectiveCaptureDimensions(for: logicalSize, encoding: (encW, encH))
        config.width = capture.w
        config.height = capture.h
        config.minimumFrameInterval = captureFrameInterval(fps: effFPS)
        applyCapturePixelFormat(config)
        config.showsCursor = false
        config.queueDepth = usesHiDPISupersampling ? 3 : 6
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
            config.shouldBeOpaque = true
            config.presenterOverlayPrivacyAlertSetting = .never
        }

        self.currentFilter = filter
        self.currentConfig = config

        let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()
        self.stream = scStream
        withPrivacyLock {
            lastDesktopCaptureRequest = (display, windowID, fps, scaleFactor, excludeInputHUDs)
        }

        scheduleInitialScreenshotFallbacks(scStream: scStream, filter: filter, config: config)
    }

    /// 单窗口模式无需重建流；全桌面模式会按当前隐私黑窗 ID 重建 `SCContentFilter`。
    @discardableResult
    func setPrivacyExcludedWindowIDs(_ windowIDs: Set<CGWindowID>) async -> Bool {
        let (changed, request) = withPrivacyLock { () -> (Bool, (display: SCDisplay, windowID: UInt32, fps: Int,
                                                                  scaleFactor: CGFloat, excludeInputHUDs: Bool)?) in
            let changed = privacyExcludedWindowIDs != windowIDs
            privacyExcludedWindowIDs = windowIDs
            return (changed, lastDesktopCaptureRequest)
        }

        guard changed, let request else { return true }
        do {
            try await startDesktopCapture(
                display: request.display,
                windowID: request.windowID,
                fps: request.fps,
                scaleFactor: request.scaleFactor,
                excludeInputHUDs: request.excludeInputHUDs
            )
            return true
        } catch {
            OpenUULogger.shared.error(
                "CAPTURE",
                "privacy exclusion restart failed error=\(error.localizedDescription)"
            )
            return false
        }
    }

    func checkWindowSizeNow() {
        captureQueue.async { [weak self] in
            guard let self, self.targetWindowID != 0, !self.isFloatingPopover else { return }
            self.checkWindowSizeOnQueue(windowID: self.targetWindowID, fps: self.currentFPS)
        }
    }

    func updateWindowGeometry(_ frame: CGRect, virtualDisplayScale: CGFloat?) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let usesVirtualDisplayHiDPI = (virtualDisplayScale ?? 1) > 1
            let scale = virtualDisplayScale ?? min(2, Self.effectivePixelScale(containing: frame, reported: 1))
            let scaleChanged = self.captureScaleFactor != scale || self.usesVirtualDisplayHiDPI != usesVirtualDisplayHiDPI
            self.captureScaleFactor = scale
            self.usesVirtualDisplayHiDPI = usesVirtualDisplayHiDPI
            self.handleDetectedWindowLogicalSize(frame.size, fps: self.currentFPS, forceReconfigure: scaleChanged)
        }
    }

    private func checkWindowSizeOnQueue(windowID: UInt32, fps: Int) {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = infoList.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: boundsDict),
              rect.width >= 60, rect.height >= 60 else {
            return
        }
        handleDetectedWindowLogicalSize(rect.size, fps: fps)
    }

    private func handleDetectedWindowLogicalSize(_ newLogicalSize: CGSize, fps: Int, forceReconfigure: Bool = false) {
        let minW: CGFloat = isFloatingPopover ? 40 : 60
        let minH: CGFloat = isFloatingPopover ? 22 : 60
        guard newLogicalSize.width >= minW,
              newLogicalSize.height >= minH,
              let stream = self.stream,
              let cfg = self.currentConfig else {
            return
        }
        let sizeChanged = abs(newLogicalSize.width - self.lastTrackedSize.width) > 2 ||
                          abs(newLogicalSize.height - self.lastTrackedSize.height) > 2
        guard sizeChanged || forceReconfigure else { return }
        self.lastTrackedSize = newLogicalSize
        let reportedW = max(2, Int(newLogicalSize.width * 2.0) & ~1)
        let reportedH = max(2, Int(newLogicalSize.height * 2.0) & ~1)
        self.encodedWidth = UInt16(reportedW)
        self.encodedHeight = UInt16(reportedH)

        let (encW, encH) = effectiveEncodeDimensions(for: newLogicalSize)
        let capture = effectiveCaptureDimensions(for: newLogicalSize, encoding: (encW, encH))
        guard encW != Int(self.activeEncoderWidth) || encH != Int(self.activeEncoderHeight) ||
              capture.w != cfg.width || capture.h != cfg.height || forceReconfigure else { return }

        if isFloatingPopover {
            self.pixelCropRect = nil
            self.croppedPixelBuffer = nil
            self.hasDetectedAlphaTrim = isNativeMenuPopover
            self.resizeDropBudget = sizeChanged ? 6 : 0
        }
        self.expectedEncodeWidth = encW
        self.expectedEncodeHeight = encH
        self.forceNextKeyframe = true
        self.cancelStaticRefresh()
        cfg.width = capture.w
        self.idleRefineWorkItem?.cancel()
        self.lastEncodedPixelBuffer = nil
        cfg.height = capture.h
        cfg.queueDepth = usesHiDPISupersampling ? 3 : 6
        cfg.minimumFrameInterval = captureFrameInterval(fps: effectiveTargetFPS(baseFPS: fps))
        self.invalidateAllEncoders()
        try? self.activateEncoder(width: Int32(encW), height: Int32(encH), fps: fps)
        applyCapturePixelFormat(cfg)
        Task { [weak self] in
            if (try? await stream.updateConfiguration(cfg)) != nil {
                self?.requestKeyframe()
            }
        }
    }

    func setDynamicResolutionEnabled(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.dynamicResolutionEnabled != enabled else { return }
            self.dynamicResolutionEnabled = enabled
            self.handleDetectedWindowLogicalSize(self.lastTrackedSize, fps: self.currentFPS, forceReconfigure: true)
        }
    }

    func setHiDPIDownsamplingEnabled(_ enabled: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.hiDPIDownsamplingEnabled != enabled else { return }
            let wasSupersampling = self.usesHiDPISupersampling
            self.hiDPIDownsamplingEnabled = enabled
            if wasSupersampling != self.usesHiDPISupersampling || self.isDesktopCapture {
                self.handleDetectedWindowLogicalSize(self.lastTrackedSize, fps: self.currentFPS, forceReconfigure: true)
            }
        }
    }

    func setNetworkTier(_ tier: StreamNetworkTier, rttMs: UInt32 = 0) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let tierChanged = (self.networkTier != tier)
            let prevRttBucket = self.linkRTTMs >= 140 ? 2 : (self.linkRTTMs >= 65 ? 1 : 0)
            let nextRttBucket = rttMs >= 140 ? 2 : (rttMs >= 65 ? 1 : 0)
            self.networkTier = tier
            self.linkRTTMs = rttMs
            guard tierChanged || prevRttBucket != nextRttBucket else { return }
            self.reconcileLiveStreamParameters()
        }
    }

    func setClientQuality(_ quality: ClientStreamQualityConfig) {
        captureQueue.async { [weak self] in
            guard let self, self.clientQuality != quality else { return }
            if self.clientQuality.supportsVP9 != quality.supportsVP9 || self.clientQuality.prefer444 != quality.prefer444 ||
                self.clientQuality.preferredCodec != quality.preferredCodec ||
                self.clientQuality.supportsVP8 != quality.supportsVP8 || self.clientQuality.supportsAV1 != quality.supportsAV1 {
                self.softwareUnavailable = false
            }
            self.clientQuality = quality
            self.reconcileLiveStreamParameters()
        }
    }

    func setHostVideoQuality(_ quality: HostVideoQuality, bitrateLimitMbps: Int) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.hostVideoQuality = quality
            self.hostBitrateLimitMbps = bitrateLimitMbps
            self.reconcileLiveStreamParameters()
        }
    }

    func handleCongestion() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if !self.isFloatingPopover && self.congestionLevel < 2 {
                self.congestionLevel += 1
                self.reconcileLiveStreamParameters()
            }
            self.congestionDecayWorkItem?.cancel()
            let decayItem = DispatchWorkItem { [weak self] in
                guard let self, self.congestionLevel > 0 else { return }
                self.congestionLevel = max(0, self.congestionLevel - 1)
                self.reconcileLiveStreamParameters()
            }
            self.congestionDecayWorkItem = decayItem
            self.captureQueue.asyncAfter(deadline: .now() + .seconds(8), execute: decayItem)
            self.requestKeyframeOnQueue()
        }
    }

    func handleVideoFeedback(_ sample: VideoFeedbackSample) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if self.qosState.ingest(sample) {
                self.reconcileLiveStreamParameters()
            }
        }
    }

    private func reconcileLiveStreamParameters() {
        let effFPS = effectiveTargetFPS(baseFPS: currentFPS)
        let wantHEVC = wantsHEVC
        let (encW, encH) = effectiveEncodeDimensions(for: lastTrackedSize)
        if let cfg = currentConfig {
            cfg.minimumFrameInterval = captureFrameInterval(fps: effFPS)
        }
        let encodingModeChanged = (softwareEncoder == nil && compressionSession == nil) ||
            requestedSoftwareChroma != softwareChroma || requestedSoftwareCodec != softwareCodec
        let dimsOrCodecChanged =
            encW != expectedEncodeWidth || encH != expectedEncodeHeight ||
            encodingModeChanged ||
            (softwareEncoder == nil && wantHEVC != activeEncoderUsingHEVC)

        if dimsOrCodecChanged {
            handleDetectedWindowLogicalSize(lastTrackedSize, fps: currentFPS, forceReconfigure: true)
        } else {
            if let softwareEncoder {
                let bitrate = computeTargetBitrate(width: activeEncoderWidth, height: activeEncoderHeight, fps: effFPS)
                softwareEncoder.setBitrate(kbps: bitrate / 1_000)
            }
            if let session = compressionSession, activeEncoderWidth > 0, activeEncoderHeight > 0 {
                applyDynamicBitrateProperties(
                    session: session,
                    width: activeEncoderWidth,
                    height: activeEncoderHeight,
                    fps: effFPS
                )
            }
            if let stream, let cfg = currentConfig {
                Task {
                    try? await stream.updateConfiguration(cfg)
                }
            }
        }
    }

    func setTargetFPS(_ fps: Int) {
        let clamped = fps == 0 ? 0 : max(20, min(120, fps))
        captureQueue.async { [weak self] in
            guard let self, self.currentFPS != clamped else { return }
            self.currentFPS = clamped
            self.reconcileLiveStreamParameters()
        }
    }

    private func applyDynamicBitrateProperties(session: VTCompressionSession, width: Int32, height: Int32, fps: Int) {
        let targetBitrate = computeTargetBitrate(width: width, height: height, fps: fps)
        let peakBytesPerSec = max(60_000, Int(Double(targetBitrate) / 8.0 * 1.6))
        let dataRateLimits = [peakBytesPerSec as CFNumber, 1 as CFNumber] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: ((fps == 0 ? 120 : fps) * 60) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits)
    }

    func computeTargetBitrate(width: Int32, height: Int32, fps: Int) -> Int {
        let pixels = Int(width) * Int(height)
        let fpsFactor = 0.25 + 0.75 * (Double(fps == 0 ? 120 : max(20, min(120, fps))) / 60.0)
        let manualLimitMbps = min(HostVideoQuality.maxBitrateLimitMbps, hostBitrateLimitMbps)
        let lanCap = manualLimitMbps > 0 ? manualLimitMbps * 1_000_000 : 16_000_000
        var bps: Int
        switch networkTier {
        case .lan:
            let base60 = min(lanCap, max(6_000_000, Int(Double(pixels) * 4.2)))
            bps = min(lanCap, max(4_000_000, Int(Double(base60) * fpsFactor)))
        case .wanDirect:
            let base45 = min(6_500_000, max(2_400_000, Int(Double(pixels) * 2.1)))
            bps = max(1_800_000, Int(Double(base45) * fpsFactor))
        case .wanRelay:
            let base30 = min(2_600_000, max(1_200_000, Int(Double(pixels) * 1.35)))
            bps = max(1_200_000, min(2_600_000, base30))
        }

        switch clientQuality.mode {
        case .auto, .original:
            if networkTier == .wanRelay && linkRTTMs >= 250 {
                bps = min(bps, 1_300_000)
            } else if linkRTTMs >= 160 {
                bps = min(bps, 1_800_000)
            } else if networkTier == .wanRelay {
                bps = min(bps, 2_400_000)
            }
        case .high:
            bps = min(bps, 10_000_000)
        case .balanced:
            let bal = max(1_200_000, Int(Double(pixels) * 1.85 * fpsFactor))
            bps = min(bps, min(3_600_000, bal))
        case .smooth:
            let sm = max(750_000, Int(Double(pixels) * 1.25 * fpsFactor))
            bps = min(bps, min(1_750_000, sm))
        case .low:
            let lo = max(450_000, Int(Double(pixels) * 0.90 * fpsFactor))
            bps = min(bps, min(920_000, lo))
        }

        if congestionLevel == 1 {
            bps = Int(Double(bps) * 0.78)
        } else if congestionLevel >= 2 {
            bps = Int(Double(bps) * 0.58)
        }
        bps = Int(Double(bps) * qosState.bitrateScale)

        if clientQuality.maxBitrateKbps > 0 {
            bps = min(bps, max(350_000, clientQuality.maxBitrateKbps * 1_000))
        }
        for limit in [hostVideoQuality.bitrateLimitMbps, manualLimitMbps] where limit > 0 {
            bps = min(bps, limit * 1_000_000)
        }
        return max(350_000, bps)
    }

    deinit {
        invalidateAllEncoders()
    }

    private func invalidateAllEncoders() {
        encoderGeneration &+= 1
        cancelStaticRefresh()
        for session in encoderCache.values {
            VTCompressionSessionInvalidate(session)
        }
        encoderCache.removeAll()
        compressionSession = nil
        softwareEncoder = nil
        softwareChroma = nil
        softwareCodec = nil
        activeEncoderWidth = 0
        activeEncoderHeight = 0
    }

    @discardableResult
    private func encodeFrame(
        session: VTCompressionSession,
        imageBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        frameProperties: CFDictionary?,
        refreshToken: UInt64? = nil,
        allowRecovery: Bool = true
    ) -> OSStatus {
        let startedAt = Self.videoTraceEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let reportedWidth = encodedWidth
        let reportedHeight = encodedHeight
        let generation = encoderGeneration
        return VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            if status != noErr {
                guard allowRecovery else { return }
                self.captureQueue.async { [weak self] in
                    guard let self, self.encoderGeneration == generation,
                          let buffer = self.lastEncodedPixelBuffer else { return }
                    if let refreshToken, self.staticRefreshState.pendingToken != refreshToken { return }
                    self.recoverFromHardwareEncoderFailure(buffer, pts: self.lastEncodedPTS)
                }
                return
            }
            guard let sampleBuffer else { return }
            if startedAt != 0 {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                OpenUULogger.shared.debug("VIDEO_TRACE", "encode win=\(self.targetWindowID) pts_s=\(pts) elapsed_ms=\(elapsed)")
            }
            let wrapped = SendableSampleBuffer(value: sampleBuffer)
            self.captureQueue.async { [weak self] in
                guard let self, self.encoderGeneration == generation else { return }
                if let refreshToken, self.staticRefreshState.pendingToken != refreshToken { return }
                let delivered = self.handleEncodedSampleBuffer(wrapped.value, reportedWidth: reportedWidth, reportedHeight: reportedHeight)
                if let refreshToken, delivered {
                    self.finishStaticRefresh(refreshToken)
                }
            }
        }
    }

    func requestKeyframe() {
        captureQueue.async { [weak self] in
            self?.requestKeyframeOnQueue()
        }
    }

    private func requestKeyframeOnQueue() {
        cancelStaticRefresh()
        self.forceNextKeyframe = true
        // Static windows and right-click context menus stop emitting SCStream frames once painted (.idle).
        // Immediately re-encode the latest captured buffer as an IDR keyframe so newly attached client surfaces
        // render static menus and dialogs instantaneously without waiting for screen damage!
        if lastEncodedPixelBuffer != nil {
            startStaticRefreshAttempt()
        } else if let activeStream = self.stream,
                  let filter = self.currentFilter,
                  let cfg = self.currentConfig {
            // No frame has been delivered by SCStream yet (e.g. completely static Image Viewer): capture on demand!
            Task { [weak self] in
                guard let self,
                      let shotBuffer = try? await SCScreenshotManager.captureSampleBuffer(
                          contentFilter: filter,
                          configuration: cfg
                      ) else { return }
                let wrapped = SendableSampleBuffer(value: shotBuffer)
                self.captureQueue.async { [weak self] in
                    guard let self, self.stream === activeStream, self.lastEncodedPixelBuffer == nil else { return }
                    self.forceNextKeyframe = true
                    self.encodeCapturedSampleBuffer(wrapped.value, ignoreIdleStatus: true)
                }
            }
        }
    }

    private func cancelStaticRefresh() {
        staticRefreshWorkItem?.cancel()
        staticRefreshWorkItem = nil
        staticRefreshState.cancel()
    }

    private func beginIdleStaticRefresh() {
        cancelStaticRefresh()
        startStaticRefreshAttempt()
    }

    private func finishStaticRefresh(_ token: UInt64) {
        if staticRefreshState.delivered(token) {
            staticRefreshWorkItem?.cancel()
            staticRefreshWorkItem = nil
        }
    }

    private func startStaticRefreshAttempt() {
        guard let buffer = lastEncodedPixelBuffer, softwareEncoder != nil || compressionSession != nil,
              let token = staticRefreshState.begin() else { return }
        let baseSec = (lastEncodedPTS.isValid && lastEncodedPTS.timescale > 0)
            ? lastEncodedPTS.seconds
            : CFAbsoluteTimeGetCurrent()
        let nextPTS = CMTime(seconds: baseSec + 0.016, preferredTimescale: 1_000_000)
        lastEncodedPTS = nextPTS
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.staticRefreshState.timedOut(token) else { return }
            self.startStaticRefreshAttempt()
        }
        staticRefreshWorkItem = timeout
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(350), execute: timeout)
        forceNextKeyframe = false
        if softwareEncoder != nil {
            if encodeSoftwareFrame(buffer, pts: nextPTS, forceKeyframe: true) {
                finishStaticRefresh(token)
            }
        } else if let session = compressionSession {
            let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            encodeFrame(session: session, imageBuffer: buffer, presentationTimeStamp: nextPTS,
                        frameProperties: props, refreshToken: token)
        }
    }

    func stopCapture() async {
        withPrivacyLock {
            lastDesktopCaptureRequest = nil
        }
        currentFilter = nil
        currentConfig = nil
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        captureQueue.sync {
            self.congestionDecayWorkItem?.cancel()
            self.congestionDecayWorkItem = nil
            self.congestionLevel = 0
            self.cancelStaticRefresh()
            self.idleRefineWorkItem?.cancel()
            self.idleRefineWorkItem = nil
            self.lastEncodedPixelBuffer = nil
            self.croppedPixelBuffer = nil
            self.hiDPIDownsampler = HiDPIDownsampler()
            self.invalidateAllEncoders()
        }
    }

    private func activateEncoder(width: Int32, height: Int32, fps: Int, forceH264: Bool = false) throws {
        let effFPS = effectiveTargetFPS(baseFPS: fps)
        if let chroma = requestedSoftwareChroma, let codec = requestedSoftwareCodec {
            if activateSoftwareEncoder(width: width, height: height, fps: effFPS, chroma: chroma, codec: codec) { return }
            softwareUnavailable = true
        }
        // Always prefer universally-compatible H.264 for compact floating popovers/context menus so small
        // menu dimensions never hit hardware HEVC minimum-dimension quirks on Apple Silicon or mobile decoders.
        let wantHEVC = !forceH264 && wantsHEVC
        let codecTag = wantHEVC ? "hevc" : "h264"
        let key = "\(codecTag)-\(width)x\(height)"
        if let cached = encoderCache[key] {
            self.compressionSession = cached
            self.activeEncoderWidth = width
            self.activeEncoderHeight = height
            self.activeEncoderUsingHEVC = wantHEVC
            applyDynamicBitrateProperties(session: cached, width: width, height: height, fps: effFPS)
            return
        }

        var session: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let preferredCodec: CMVideoCodecType = wantHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var usingHEVC = wantHEVC

        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: preferredCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if status != noErr || session == nil {
            // Graceful fallback to H.264 if HEVC or hardware encoder is unavailable
            usingHEVC = false
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }
        guard status == noErr, let session else {
            if let codec = fallbackSoftwareCodec,
               activateSoftwareEncoder(width: width, height: height, fps: effFPS, chroma: .yuv420, codec: codec) {
                softwareFallback = true
                return
            }
            throw NSError(domain: "OpenUUEncoder", code: Int(status))
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Explicitly signal canonical sRGB / ITU-R BT.709 colorimetry in H.264/HEVC SPS VUI so client decoders
        // never guess Rec.709 1.96-gamma or BT.601 on desktop UI content.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if usingHEVC {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60.0 as CFNumber)
        applyDynamicBitrateProperties(session: session, width: width, height: height, fps: effFPS)
        VTCompressionSessionPrepareToEncodeFrames(session)
        let actualKey = "\(usingHEVC ? "hevc" : "h264")-\(width)x\(height)"
        encoderCache[actualKey] = session
        self.compressionSession = session
        self.activeEncoderWidth = width
        self.activeEncoderHeight = height
        self.activeEncoderUsingHEVC = usingHEVC
    }

    private func activateSoftwareEncoder(width: Int32, height: Int32, fps: Int, chroma: SoftwareVideoChroma, codec: SoftwareVideoCodec = .vp9) -> Bool {
        let bitrate = computeTargetBitrate(width: width, height: height, fps: fps)
        let config = SoftwareVideoEncoder.Configuration(width: Int(width), height: Int(height),
            fps: fps == 0 ? 60 : fps, bitrateKbps: bitrate / 1_000, chroma: chroma, codec: codec)
        guard let encoder = try? SoftwareVideoEncoder(configuration: config) else { return false }
        softwareEncoder = encoder
        softwareChroma = chroma
        softwareCodec = codec
        activeEncoderWidth = width
        activeEncoderHeight = height
        lastSoftwarePTS = 0
        return true
    }

    private func encodeSoftwareFrame(_ buffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool) -> Bool {
        guard let softwareEncoder, pts.seconds.isFinite,
              CVPixelBufferGetWidth(buffer) == Int(activeEncoderWidth),
              CVPixelBufferGetHeight(buffer) == Int(activeEncoderHeight),
              softwareChroma != .yuv444 || CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return false }
        lastSoftwarePTS = max(lastSoftwarePTS + 1, UInt64(max(0, pts.seconds * 1_000_000)))
        guard let frame = softwareEncoder.encode(pixelBuffer: buffer, presentationTimeUS: lastSoftwarePTS, forceKeyframe: forceKeyframe),
              let chroma = softwareChroma,
              let payload = SoftwareVP9Wire.payload(width: Int(activeEncoderWidth), height: Int(activeEncoderHeight),
                  bitstream: frame.data, chroma: chroma) else { return false }
        let flags = SoftwareVP9Wire.flags(chroma: chroma) | (frame.isKeyframe ? 1 : 0)
        let delivered = onEncodedFrame?(softwareCodec?.rawValue ?? SoftwareVP9Wire.codecID, flags, targetWindowID,
            frame.presentationTimeUS, encodedWidth, encodedHeight, payload) ?? false
        if delivered { hasDeliveredFrame = true }
        return delivered
    }

    func recoverFromHardwareEncoderFailure(_ buffer: CVPixelBuffer, pts: CMTime) {
        let width = activeEncoderWidth > 0 ? activeEncoderWidth : Int32(CVPixelBufferGetWidth(buffer) & ~1)
        let height = activeEncoderHeight > 0 ? activeEncoderHeight : Int32(CVPixelBufferGetHeight(buffer) & ~1)
        invalidateAllEncoders()
        forceNextKeyframe = true
        if let codec = fallbackSoftwareCodec {
            softwareFallback = true
            if activateSoftwareEncoder(width: width, height: height, fps: effectiveTargetFPS(baseFPS: currentFPS), chroma: .yuv420, codec: codec) {
                forceNextKeyframe = !encodeSoftwareFrame(buffer, pts: pts, forceKeyframe: true)
                return
            }
            softwareUnavailable = true
        }
        guard (try? activateEncoder(width: width, height: height, fps: currentFPS, forceH264: true)) != nil,
              let session = compressionSession else { return }
        let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        forceNextKeyframe = encodeFrame(session: session, imageBuffer: buffer, presentationTimeStamp: pts,
                                        frameProperties: props, allowRecovery: false) != noErr
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if Self.videoTraceEnabled {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
            let status = attachments?.first?[.status] as? Int ?? -1
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            OpenUULogger.shared.debug("VIDEO_TRACE", "capture win=\(targetWindowID) pts_s=\(pts) status=\(status)")
        }
        encodeCapturedSampleBuffer(sampleBuffer, ignoreIdleStatus: false)
    }

    private func encodeCapturedSampleBuffer(_ sampleBuffer: CMSampleBuffer, ignoreIdleStatus: Bool) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              compressionSession != nil || softwareEncoder != nil else {
            return
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]

        // Skip idle/unchanged frames (unless a keyframe was explicitly requested) to save CPU & LAN bandwidth.
        if !ignoreIdleStatus,
           !forceNextKeyframe,
           let statusRaw = attachments?.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status == .idle {
            return
        }

        // Briefly skip pre-resize frames right after a dynamic popover resize (`resizeDropBudget > 0`),
        // but NEVER drop indefinitely on 1x external monitors where SCStream delivers native 1x buffers!
        if isFloatingPopover && resizeDropBudget > 0 && expectedEncodeWidth > 0 && expectedEncodeHeight > 0 {
            let bufW = CVPixelBufferGetWidth(imageBuffer)
            let bufH = CVPixelBufferGetHeight(imageBuffer)
            if abs(bufW - expectedEncodeWidth) > 2 || abs(bufH - expectedEncodeHeight) > 2 {
                resizeDropBudget -= 1
                return
            }
            resizeDropBudget = 0
        }

        // Skip 100% transparent empty popover shells (e.g. WeChat's idle `layer = 3` placeholder overlay whose
        // `kCGWindowAlpha` is 1.0 in WindowServer metadata while every BGRA pixel has `alpha == 0`), preventing
        // a blank `50×50` floating proxy window from spawning on the Client and intercepting clicks!
        if isFloatingPopover && !isNativeMenuPopover && !Self.hasVisibleBGRAPixels(imageBuffer) {
            return
        }

        // On the first frame of a custom floating popover (e.g. WeChat emoji picker / sticker preview / search dropdown),
        // auto-detect transparent custom-shadow padding via the BGRA alpha channel and crop directly!
        if isFloatingPopover && !hasDetectedAlphaTrim {
            hasDetectedAlphaTrim = true
            detectAndTrimTransparentShadowMargin(imageBuffer)
        }

        let bufferToEncode: CVPixelBuffer
        if let crop = pixelCropRect, let cropped = cropBGRAPixelBuffer(imageBuffer, crop: crop) {
            bufferToEncode = cropped
        } else if CVPixelBufferGetWidth(imageBuffer) != Int(activeEncoderWidth) ||
                    CVPixelBufferGetHeight(imageBuffer) != Int(activeEncoderHeight) {
            guard CVPixelBufferGetPixelFormatType(imageBuffer) == currentConfig?.pixelFormat,
                  let scaled = hiDPIDownsampler.resize(imageBuffer, width: Int(activeEncoderWidth), height: Int(activeEncoderHeight)) else {
                return
            }
            bufferToEncode = scaled
        } else {
            bufferToEncode = imageBuffer
        }
        Self.tagBufferWithCanonicalSRGB(bufferToEncode)
        if staticRefreshState.attempts > 0 { forceNextKeyframe = true }
        cancelStaticRefresh()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        self.lastEncodedPixelBuffer = bufferToEncode
        self.lastEncodedPTS = pts
        let wasFirstFrame = (self.encodedFrameCount == 0)
        self.encodedFrameCount += 1
        if wasFirstFrame && Self.videoTraceEnabled {
            let frameScale = attachments?.first?[.scaleFactor] as? NSNumber
            let contentScale = attachments?.first?[.contentScale] as? NSNumber
            let sourceSize = "\(CVPixelBufferGetWidth(imageBuffer))x\(CVPixelBufferGetHeight(imageBuffer))"
            let outputSize = "\(CVPixelBufferGetWidth(bufferToEncode))x\(CVPixelBufferGetHeight(bufferToEncode))"
            OpenUULogger.shared.debug(
                "VIDEO_TRACE",
                "source win=\(targetWindowID) filter_scale=\(captureScaleFactor) frame_scale=\(frameScale?.stringValue ?? "unknown") " +
                "content_scale=\(contentScale?.stringValue ?? "unknown") captured=\(sourceSize) encoded=\(outputSize) hidpi=\(usesHiDPISupersampling)"
            )
        }

        if softwareEncoder != nil {
            let keyframe = forceNextKeyframe
            if encodeSoftwareFrame(bufferToEncode, pts: pts, forceKeyframe: keyframe) {
                forceNextKeyframe = false
            }
            if !isFloatingPopover {
                idleRefineWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in self?.beginIdleStaticRefresh() }
                idleRefineWorkItem = item
                captureQueue.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
            }
            return
        }
        guard let activeSession = compressionSession else { return }
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let encodeStatus = encodeFrame(
            session: activeSession,
            imageBuffer: bufferToEncode,
            presentationTimeStamp: pts,
            frameProperties: frameProps
        )
        if encodeStatus != noErr {
            recoverFromHardwareEncoderFailure(bufferToEncode, pts: pts)
        }

        // For static floating popovers/context menus, proactively echo a second frame shortly after Frame #1
        // so mobile decoders with 1-frame DPB latency or async Surface creation always render immediately.
        if isFloatingPopover && wasFirstFrame {
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(75)) { [weak self] in
                guard let self, self.encodedFrameCount == 1 else { return }
                self.requestKeyframe()
            }
        }

        if !isFloatingPopover {
            idleRefineWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.beginIdleStaticRefresh()
            }
            idleRefineWorkItem = item
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
        }
    }

    private static func hasVisibleBGRAPixels(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return true
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return true }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 0, h > 0 else { return false }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, w / 16)
        let stepY = max(1, h / 12)
        var y = stepY / 2
        while y < h {
            let row = y * bpr
            var x = stepX / 2
            while x < w {
                if ptr[row + x * 4 + 3] >= 16 {
                    return true
                }
                x += stepX
            }
            y += stepY
        }
        return false
    }

    private func detectAndTrimTransparentShadowMargin(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 40, h > 28 else { return }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        // Use alphaThreshold = 64 so transparent/soft-shadow outer margins (`alpha == 0..60`) are cleanly trimmed,
        // while semi-transparent vibrancy menus (`alpha ~ 170..230`) are never falsely cropped!
        let alphaThreshold: UInt8 = 64
        let midY = h / 2
        let midX = w / 2

        func alphaAt(_ x: Int, _ y: Int) -> UInt8 {
            ptr[y * bpr + x * 4 + 3]
        }

        var leftPx = 0
        while leftPx < w / 3 && alphaAt(leftPx, midY) < alphaThreshold { leftPx += 1 }
        var rightPx = 0
        while rightPx < w / 3 && alphaAt(w - 1 - rightPx, midY) < alphaThreshold { rightPx += 1 }
        var topPx = 0
        while topPx < h / 3 && alphaAt(midX, topPx) < alphaThreshold { topPx += 1 }
        var bottomPx = 0
        while bottomPx < h / 3 && alphaAt(midX, h - 1 - bottomPx) < alphaThreshold { bottomPx += 1 }

        // If there is NO custom outer shadow margin (`< 4px`) AND the interior is translucent (`alpha < 245`),
        // this popover uses macOS `CABackdropLayer` / `NSVisualEffectView` vibrancy — switch `shouldBeOpaque = true`
        // so ScreenCaptureKit composites an opaque system material backdrop!
        if max(leftPx, rightPx, topPx, bottomPx) < 4 {
            if alphaAt(midX, midY) < 245, let stream = self.stream, let cfg = self.currentConfig {
                if #available(macOS 14.0, *), !cfg.shouldBeOpaque {
                    cfg.shouldBeOpaque = true
                    self.forceNextKeyframe = true
                    Task {
                        try? await stream.updateConfiguration(cfg)
                    }
                }
            }
            return
        }

        let cropW = (w - leftPx - rightPx) & ~1
        let cropH = (h - topPx - bottomPx) & ~1
        guard cropW >= 40, cropH >= 24 else { return }

        // Compute true buffer-to-logical ratio directly from `w x h` vs `lastTrackedSize` so 1x and 2x monitors both match!
        let scaleX = lastTrackedSize.width > 1 ? (CGFloat(w) / lastTrackedSize.width) : max(1.0, captureScaleFactor)
        let scaleY = lastTrackedSize.height > 1 ? (CGFloat(h) / lastTrackedSize.height) : max(1.0, captureScaleFactor)
        let croppedLogicalW = CGFloat(cropW) / max(1.0, scaleX)
        let croppedLogicalH = CGFloat(cropH) / max(1.0, scaleY)

        self.pixelCropRect = (x: leftPx, y: topPx, w: cropW, h: cropH)
        self.encodedWidth = UInt16(max(2, Int(croppedLogicalW * 2.0) & ~1))
        self.encodedHeight = UInt16(max(2, Int(croppedLogicalH * 2.0) & ~1))
        self.forceNextKeyframe = true

        onContentInsetDetected?(
            targetWindowID,
            CGPoint(x: CGFloat(leftPx) / max(1.0, scaleX), y: CGFloat(topPx) / max(1.0, scaleY)),
            CGSize(width: croppedLogicalW, height: croppedLogicalH)
        )

        let (encW, encH) = Self.ensureMinimumEncodeDimensions(width: cropW, height: cropH, isPopover: true)
        invalidateAllEncoders()
        try? activateEncoder(width: Int32(encW), height: Int32(encH), fps: currentFPS)
    }

    private func cropBGRAPixelBuffer(_ src: CVPixelBuffer, crop: (x: Int, y: Int, w: Int, h: Int)) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA else { return nil }
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)
        guard crop.x + crop.w <= srcW, crop.y + crop.h <= srcH else { return nil }

        if croppedPixelBuffer == nil ||
            CVPixelBufferGetWidth(croppedPixelBuffer!) != crop.w ||
            CVPixelBufferGetHeight(croppedPixelBuffer!) != crop.h {
            var newBuf: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                crop.w,
                crop.h,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &newBuf
            )
            croppedPixelBuffer = newBuf
        }
        guard let dst = croppedPixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }

        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let dstBPR = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = crop.w * 4
        for row in 0..<crop.h {
            let srcPtr = srcBase.advanced(by: (crop.y + row) * srcBPR + crop.x * 4)
            let dstPtr = dstBase.advanced(by: row * dstBPR)
            memcpy(dstPtr, srcPtr, rowBytes)
        }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    private static let sRGBColorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.sRGB)

    private static func applyCanonicalSRGBStreamConfig(_ config: SCStreamConfiguration, isBGRA: Bool) {
        config.colorSpaceName = CGColorSpace.sRGB
        if !isBGRA {
            config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
    }

    private static func tagBufferWithCanonicalSRGB(_ pixelBuffer: CVPixelBuffer) {
        let isBGRA = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        if isBGRA {
            if let cs = sRGBColorSpace {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
            }
        } else {
            CVBufferSetAttachment(
                pixelBuffer,
                kCVImageBufferYCbCrMatrixKey,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                .shouldPropagate
            )
        }
    }

    @discardableResult
    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, reportedWidth: UInt16, reportedHeight: UInt16) -> Bool {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return false }

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var annexB = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer)
        let isHEVC = formatDesc.map { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC } ?? false
        if isKeyframe, Self.videoTraceEnabled, let formatDesc {
            let dimensions = CMVideoFormatDescriptionGetDimensions(formatDesc)
            OpenUULogger.shared.debug("VIDEO_TRACE", "keyframe win=\(targetWindowID) encoded=\(dimensions.width)x\(dimensions.height) codec=\(isHEVC ? "hevc" : "h264")")
        }

        // Prepend VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) on keyframes so any freshly connected client can decode immediately.
        if isKeyframe, let formatDesc {
            var paramCount: Int = 0
            if isHEVC {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        formatDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &paramCount,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }
        }

        // Convert AVCC/HVCC length-prefixed NALUs into Annex-B stream.
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let dataPointer else { return false }

        annexB.reserveCapacity(annexB.count + totalLength + 32)
        var offset = 0
        while offset + 4 <= totalLength {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, dataPointer.advanced(by: offset), 4)
            let naluLen = Int(UInt32(bigEndian: naluLenBE))
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLength else { break }
            annexB.append(contentsOf: startCode)
            dataPointer.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: naluLen) { u8Ptr in
                annexB.append(u8Ptr, count: naluLen)
            }
            offset += naluLen
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUS = pts.isValid && pts.timescale > 0 ? UInt64(max(0, pts.seconds * 1_000_000)) : 0
        let flags: UInt8 = isKeyframe ? 0x01 : 0x00
        let wireCodec: UInt8 = isHEVC ? 2 : 1
        guard let onEncodedFrame else { return false }
        let delivered = onEncodedFrame(wireCodec, flags, targetWindowID, ptsUS, reportedWidth, reportedHeight, annexB)
        if delivered { hasDeliveredFrame = true }
        return delivered
    }
}
