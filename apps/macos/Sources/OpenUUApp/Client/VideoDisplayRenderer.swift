import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreImage
import Foundation
import os

struct VideoFrameActivity {
    enum Status {
        case running, waitingForPicture, noNewFrames
    }

    var receivedAt: UInt64 = 0
    var submittedAt: UInt64 = 0

    func status(at now: UInt64) -> Status {
        let cutoff = now - min(now, 650_000_000)
        if submittedAt > cutoff { return .running }
        return receivedAt > cutoff ? .waitingForPicture : .noNewFrames
    }
}

struct VideoStreamTelemetry: Sendable {
    let codecName: String
    let fps: Int
    let hostFPS: Int
    let maxGapMs: Int
    let bitrateMbps: Double
    let encodedWidth: Int
    let encodedHeight: Int
    let logicalWidth: Int
    let logicalHeight: Int
    let scaleRatio: Double
    let avgDecodeMs: Double
    let lastFrameBytes: Int
    let isLastKeyframe: Bool
    let skippedBurstFrames: Int
    let aiEnhanced: Bool
}

/// Thread-safe lock-protected router that enqueues incoming QUIC video packets directly onto each window's
/// dedicated `VideoDisplayRenderer` queue without hopping through `@MainActor`.
final class FastVideoRouter: @unchecked Sendable {
    private struct Entry {
        let renderer: VideoDisplayRenderer
        var width: UInt16
        var height: UInt16
        var hasSyncedWindow: Bool
    }

    private let lock = NSLock()
    private var entries: [UInt32: Entry] = [:]
    private var suppressedWindowIDs: Set<UInt32> = []
    private var isWanMode: Bool = false

    func setWanJitterMode(_ enabled: Bool) {
        lock.lock()
        isWanMode = enabled
        let renderers = entries.values.map(\.renderer)
        lock.unlock()
        for r in renderers {
            r.setWanJitterMode(enabled)
        }
    }

    func renderer(for windowID: UInt32) -> VideoDisplayRenderer {
        lock.lock()
        defer { lock.unlock() }
        suppressedWindowIDs.remove(windowID)
        if let existing = entries[windowID] {
            return existing.renderer
        }
        let created = VideoDisplayRenderer()
        created.setWanJitterMode(isWanMode)
        entries[windowID] = Entry(renderer: created, width: 0, height: 0, hasSyncedWindow: false)
        return created
    }

    /// Enqueues the video packet directly onto the window's renderQueue in strict FIFO order.
    /// Returns `true` until `@MainActor` confirms proxy window creation via `markWindowSynced`, or whenever dimensions change.
    func routeAndEnqueue(_ packet: EncodedVideoPacket) -> Bool {
        lock.lock()
        if suppressedWindowIDs.contains(packet.windowID) {
            lock.unlock()
            return false
        }
        var needsWindowSync = false
        let targetRenderer: VideoDisplayRenderer
        if var existing = entries[packet.windowID] {
            if !existing.hasSyncedWindow || existing.width != packet.width || existing.height != packet.height {
                existing.width = packet.width
                existing.height = packet.height
                entries[packet.windowID] = existing
                needsWindowSync = true
            }
            targetRenderer = existing.renderer
        } else {
            let created = VideoDisplayRenderer()
            created.setWanJitterMode(isWanMode)
            entries[packet.windowID] = Entry(
                renderer: created,
                width: packet.width,
                height: packet.height,
                hasSyncedWindow: false
            )
            targetRenderer = created
            needsWindowSync = true
        }
        lock.unlock()

        targetRenderer.enqueue(packet: packet)
        return needsWindowSync
    }

    func markWindowSynced(windowID: UInt32, width: UInt16, height: UInt16) {
        lock.lock()
        if var existing = entries[windowID] {
            existing.hasSyncedWindow = (existing.width == width && existing.height == height)
            entries[windowID] = existing
        }
        lock.unlock()
    }

    func suppress(windowID: UInt32) {
        lock.lock()
        suppressedWindowIDs.insert(windowID)
        entries.removeValue(forKey: windowID)
        lock.unlock()
    }

    func unsuppress(windowID: UInt32) {
        lock.lock()
        suppressedWindowIDs.remove(windowID)
        if var existing = entries[windowID] {
            existing.hasSyncedWindow = false
            entries[windowID] = existing
        }
        lock.unlock()
    }

    func unsuppressAll() {
        lock.lock()
        suppressedWindowIDs.removeAll()
        for key in Array(entries.keys) {
            if var existing = entries[key] {
                existing.hasSyncedWindow = false
                entries[key] = existing
            }
        }
        lock.unlock()
    }

    func unregister(windowID: UInt32) {
        lock.lock()
        entries.removeValue(forKey: windowID)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        suppressedWindowIDs.removeAll()
        lock.unlock()
    }
}

/// Hardware-accelerated H.264 / HEVC renderer backed by `AVSampleBufferDisplayLayer`.
/// - Uses the existing Client-clock VSync pacer and smooths network bursts across display intervals.
/// - Drives `displayLayer.controlTimebase` strictly from the Client Mac's local `CMClockGetHostTimeClock()` (rate = 1.0),
///   completely decoupling playback from the Host Mac's boot clock (zero clock-drift stalls).
/// - Smoothly micro-paces Wi-Fi / QUIC packet bursts across consecutive VSync intervals (`+12ms` spacing, capped at `38ms` max lead)
///   so burst frames are never overwritten before VSync by `DisplayImmediately`.
final class VideoDisplayRenderer: @unchecked Sendable {
    /// 持有一帧已展示的画面，截图和录像只读取像素。
    struct DisplayedFrame: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    private nonisolated(unsafe) var sbRenderer: AVSampleBufferVideoRenderer?
    private nonisolated(unsafe) var controlTimebase: CMTimebase?
    private var lastScheduledPTS: Double = 0
    private var formatDescription: CMVideoFormatDescription?
    private var lastVPS: Data?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var lastCodec: UInt8 = 0
    private var lastHostTimestampUS: UInt64 = 0
    private var inputFrameIntervalSec = 1.0 / 60.0
    private var maxJitterLeadSec: Double = 0.038
    private let renderQueue = DispatchQueue(label: "ren.onekb.openuu.render", qos: .userInteractive)
    private let frameActivity = OSAllocatedUnfairLock(initialState: VideoFrameActivity())
    private let enhancement = AppleVideoEnhancement()

    var onTelemetryUpdated: ((VideoStreamTelemetry) -> Void)?
    private var onVideoFeedback: (@Sendable (VideoReceiverFeedback) -> Void)?
    private var onVideoRecovery: (@Sendable () -> Void)?
    private var lastRecoveryRequestNS: UInt64 = 0
    private var softwareDecoder: SoftwareVideoDecoder?
    private var softwareFormat: (width: Int, height: Int, chroma: SoftwareVideoChroma, codec: UInt8)?
    private var feedbackStartNS: UInt64 = 0
    private var feedbackFirstArrivalNS: UInt64 = 0
    private var feedbackFrames: UInt32 = 0
    private var feedbackSkipped: UInt32 = 0
    private var feedbackRendererStalls: UInt32 = 0
    private var feedbackRenderQueueMs: UInt32 = 0
    private var feedbackDisplayQueueMs: UInt32 = 0
    private var statsWindowStartAt: CFAbsoluteTime = 0
    private var statsFramesInWindow: Int = 0
    private var statsBytesInWindow: Int = 0
    private var statsDecodeMsSum: Double = 0
    private var statsSkippedFrames: Int = 0
    private var lastFrameArrivalAt: CFAbsoluteTime = 0
    private var maxGapMsInWindow: Int = 0
    private var windowFirstHostPTSUS: UInt64 = 0
    private var windowLastHostPTSUS: UInt64 = 0
    private var lastTelemetrySnapshot: VideoStreamTelemetry?

    init() {
        displayLayer.backgroundColor = CGColor.clear
        displayLayer.minificationFilter = .trilinear
        displayLayer.magnificationFilter = .linear
        displayLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        let sel = NSSelectorFromString("sampleBufferRenderer")
        if displayLayer.responds(to: sel),
           let unmanaged = displayLayer.perform(sel) {
            sbRenderer = unmanaged.takeUnretainedValue() as? AVSampleBufferVideoRenderer
        }
        setupClientClockTimebase()
    }

    private func setupClientClockTimebase() {
        var tb: CMTimebase?
        let hostClock = CMClockGetHostTimeClock()
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: hostClock,
            timebaseOut: &tb
        ) == noErr, let tb {
            CMTimebaseSetTime(tb, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(tb, rate: 1.0)
            controlTimebase = tb
        }
    }

    @MainActor
    func configureOnMainActor() {
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = CGColor.clear
        displayLayer.minificationFilter = .trilinear
        displayLayer.magnificationFilter = .linear
        displayLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        sbRenderer = displayLayer.sampleBufferRenderer
        if let tb = controlTimebase {
            displayLayer.controlTimebase = tb
        }
    }

    /// Copies the frame currently presented by the VideoToolbox renderer for local screenshot actions.
    func makeSnapshotImage() async -> CGImage? {
        guard let frame = await copyDisplayedFrame() else { return nil }
        let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(image, from: image.extent)
    }

    func copyDisplayedFrame() async -> DisplayedFrame? {
        await withCheckedContinuation { continuation in
            renderQueue.async {
                guard #available(macOS 14.4, *),
                      let pixelBuffer = self.sbRenderer?.displayedPixelBuffer() else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: DisplayedFrame(pixelBuffer: pixelBuffer))
            }
        }
    }

    func setWanJitterMode(_ enabled: Bool) {
        renderQueue.async { [weak self] in
            // Allow up to 75ms pacing buffer on WAN/Relay to absorb cellular & cross-ISP packet bursts cleanly
            self?.maxJitterLeadSec = enabled ? 0.075 : 0.038
        }
    }

    func setVideoEnhancement(_ enabled: Bool) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.enhancement.enabled = enabled
            if !enabled || self.enhancement.gpu != nil { self.onVideoRecovery?() }
        }
        if enabled {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let gpu = AppleSuperResolutionGPU.shared
                self?.renderQueue.async { [weak self] in
                    guard let self, self.enhancement.enabled else { return }
                    self.enhancement.gpu = gpu
                    self.onVideoRecovery?()
                }
            }
        }
    }

    func setEnhancementViewport(_ pixels: CGSize) {
        renderQueue.async { [weak self] in
            guard let self, self.enhancement.setViewport(pixels) else { return }
            self.onVideoRecovery?()
        }
    }

    var frameStatus: VideoFrameActivity.Status {
        frameActivity.withLock { $0.status(at: DispatchTime.now().uptimeNanoseconds) }
    }

    func enqueue(packet: EncodedVideoPacket) {
        frameActivity.withLock { $0.receivedAt = max($0.receivedAt, packet.receivedAtNS) }
        renderQueue.async { [weak self] in
            guard let self else { return }
            let nowNS = DispatchTime.now().uptimeNanoseconds
            self.collectFeedback(packet: packet, nowNS: nowNS)
            defer { self.reportFeedbackIfDue(nowNS: nowNS, arrivalNS: packet.receivedAtNS) }
            if SoftwareVideoCodec(rawValue: packet.codec) != nil {
                if !self.processVP9(packet) {
                    self.feedbackSkipped += 1
                    if nowNS - self.lastRecoveryRequestNS >= 1_000_000_000 {
                        self.lastRecoveryRequestNS = nowNS
                        self.onVideoRecovery?()
                    }
                }
                return
            }
            guard packet.codec == 1 || packet.codec == 2 else {
                self.statsSkippedFrames += 1
                self.feedbackSkipped += 1
                return
            }
            if self.softwareFormat != nil {
                guard (packet.flags & 1) != 0 else { return }
                self.softwareDecoder = nil
                self.softwareFormat = nil
                self.sbRenderer?.flush()
                self.formatDescription = nil
                self.lastScheduledPTS = 0
            }
            self.processAnnexB(packet: packet)
        }
    }

    func setVideoFeedbackHandler(_ handler: @escaping @Sendable (VideoReceiverFeedback) -> Void) {
        renderQueue.async { [weak self] in
            self?.onVideoFeedback = handler
        }
    }

    func setVideoRecoveryHandler(_ handler: @escaping @Sendable () -> Void) {
        renderQueue.async { [weak self] in
            self?.onVideoRecovery = handler
        }
    }

    private func processVP9(_ packet: EncodedVideoPacket) -> Bool {
        let started = CFAbsoluteTimeGetCurrent()
        let keyframe = (packet.flags & 1) != 0
        guard let frame = SoftwareVP9Wire.parse(payload: packet.data, flags: packet.flags) else { return false }
        if softwareDecoder == nil || softwareFormat?.width != frame.width || softwareFormat?.height != frame.height
            || softwareFormat?.chroma != frame.chroma || softwareFormat?.codec != packet.codec {
            guard keyframe, let codec = SoftwareVideoCodec(rawValue: packet.codec),
                  let decoder = try? SoftwareVideoDecoder(width: frame.width, height: frame.height, chroma: frame.chroma, codec: codec) else {
                return false
            }
            softwareDecoder = decoder
            softwareFormat = (frame.width, frame.height, frame.chroma, packet.codec)
            sbRenderer?.flush()
        }
        guard let decoded = softwareDecoder?.decode(data: frame.bitstream, presentationTimeUS: packet.timestampUS, isKeyframe: keyframe),
              let pixelBuffer = decoded.makePixelBuffer() else { return false }
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &description) == noErr,
              let description else { return false }
        let now = controlTimebase.map(CMTimebaseGetTime) ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: description,
              sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return false }
        guard let output = enhancement.process(sample, keyframe: keyframe) else { return false }
        if let renderer = sbRenderer {
            if renderer.status == .failed { renderer.flush() }
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(output.sample)
                frameActivity.withLock { $0.submittedAt = DispatchTime.now().uptimeNanoseconds }
            } else {
                feedbackRendererStalls += 1
                feedbackSkipped += 1
            }
        }
        let finished = CFAbsoluteTimeGetCurrent()
        recordFrameTelemetry(packet: packet, formatDesc: description, decodeMs: (finished - started) * 1_000,
                             wasSuppressed: false, aiEnhanced: output.enhanced, now: finished)
        return true
    }

    private func collectFeedback(packet: EncodedVideoPacket, nowNS: UInt64) {
        if feedbackStartNS == 0 {
            feedbackStartNS = nowNS
        }
        if feedbackFrames == 0 {
            feedbackFirstArrivalNS = packet.receivedAtNS
        }
        feedbackFrames += 1
        if nowNS >= packet.receivedAtNS {
            let waitMs = UInt32(clamping: (nowNS - packet.receivedAtNS) / 1_000_000)
            feedbackRenderQueueMs = max(feedbackRenderQueueMs, waitMs)
        }
    }

    private func reportFeedbackIfDue(nowNS: UInt64, arrivalNS: UInt64) {
        let elapsedNS = nowNS - feedbackStartNS
        guard elapsedNS >= 2_000_000_000 else { return }
        let arrivalSpanNS = arrivalNS > feedbackFirstArrivalNS ? arrivalNS - feedbackFirstArrivalNS : 0
        let fps = arrivalSpanNS > 0 ? Double(feedbackFrames - 1) * 1_000_000_000 / Double(arrivalSpanNS) : 0
        onVideoFeedback?(VideoReceiverFeedback(
            receivedFPS: UInt32(min(1_000, fps)),
            renderQueueMs: feedbackRenderQueueMs,
            displayQueueMs: feedbackDisplayQueueMs,
            skippedFrames: feedbackSkipped,
            rendererStalls: feedbackRendererStalls
        ))
        feedbackStartNS = nowNS
        feedbackFrames = 0
        feedbackSkipped = 0
        feedbackRendererStalls = 0
        feedbackRenderQueueMs = 0
        feedbackDisplayQueueMs = 0
    }

    private func updateInputFrameInterval(_ packet: EncodedVideoPacket) {
        guard packet.timestampUS > lastHostTimestampUS else { return }
        let delta = Double(packet.timestampUS - lastHostTimestampUS) / 1_000_000.0
        if delta >= 0.002, delta <= 0.2 {
            inputFrameIntervalSec = delta
        }
        lastHostTimestampUS = packet.timestampUS
    }

    private func processAnnexB(packet: EncodedVideoPacket) {
        updateInputFrameInterval(packet)
        let startTime = CFAbsoluteTimeGetCurrent()
        let data = packet.data
        let ranges = splitAnnexBRanges(data)
        guard !ranges.isEmpty else { return }

        let isHEVC = (packet.codec == 2)
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var sliceRanges: [Range<Int>] = []
        sliceRanges.reserveCapacity(ranges.count)
        var totalAVCCLen = 0

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for range in ranges {
                let firstByte = base[range.lowerBound]
                if isHEVC {
                    let naluType = (firstByte >> 1) & 0x3F
                    switch naluType {
                    case 32:
                        vps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 33:
                        sps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 34:
                        pps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 0...9, 16...21:
                        sliceRanges.append(range)
                        totalAVCCLen += 4 + range.count
                    default:
                        break
                    }
                } else {
                    let naluType = firstByte & 0x1F
                    switch naluType {
                    case 7:
                        sps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 8:
                        pps = Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
                    case 1, 5:
                        sliceRanges.append(range)
                        totalAVCCLen += 4 + range.count
                    default:
                        break
                    }
                }
            }
        }

        if isHEVC {
            if let vps, let sps, let pps,
               (vps != lastVPS || sps != lastSPS || pps != lastPPS || lastCodec != 2 || formatDescription == nil) {
                lastVPS = vps
                lastSPS = sps
                lastPPS = pps
                lastCodec = 2
                formatDescription = makeHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            }
        } else {
            if let sps, let pps,
               (sps != lastSPS || pps != lastPPS || lastCodec != 1 || formatDescription == nil) {
                lastVPS = nil
                lastSPS = sps
                lastPPS = pps
                lastCodec = 1
                formatDescription = makeH264FormatDescription(sps: sps, pps: pps)
            }
        }

        guard let formatDesc = formatDescription,
              !sliceRanges.isEmpty,
              totalAVCCLen > 0 else {
            return
        }

        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalAVCCLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalAVCCLen,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        var dstPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &dstPtr
        ) == kCMBlockBufferNoErr, let dstPtr else { return }

        data.withUnsafeBytes { rawBuf in
            guard let srcBase = rawBuf.baseAddress else { return }
            var writeOffset = 0
            for range in sliceRanges {
                let naluLen = range.count
                var lenBE = UInt32(naluLen).bigEndian
                memcpy(dstPtr.advanced(by: writeOffset), &lenBE, 4)
                writeOffset += 4
                memcpy(dstPtr.advanced(by: writeOffset), srcBase.advanced(by: range.lowerBound), naluLen)
                writeOffset += naluLen
            }
        }

        let isFirstFrame = (lastScheduledPTS == 0)
        let isKeyframe = (packet.flags & 0x01) != 0
        let nowSec = controlTimebase.map { CMTimebaseGetTime($0).seconds }
            ?? CMClockGetTime(CMClockGetHostTimeClock()).seconds

        let scheduledSec: Double
        var shouldFlushBeforeEnqueue = false
        let flushThreshold = maxJitterLeadSec * 0.72
        if isFirstFrame || lastScheduledPTS <= nowSec {
            scheduledSec = nowSec + 0.002
        } else {
            let backlog = lastScheduledPTS - nowSec
            if isKeyframe && backlog > flushThreshold {
                // Fresh IDR keyframe arrived while old burst frames are queued: jump directly to present.
                shouldFlushBeforeEnqueue = true
                scheduledSec = nowSec + 0.002
            } else {
                let nominalStep = max(0.004, min(0.033, inputFrameIntervalSec * 0.85))
                let catchUpStep = max(0.003, min(nominalStep, inputFrameIntervalSec * 0.55))
                let step = backlog > (maxJitterLeadSec * 0.52) ? catchUpStep : nominalStep
                scheduledSec = min(nowSec + maxJitterLeadSec, lastScheduledPTS + step)
            }
        }
        lastScheduledPTS = scheduledSec
        if scheduledSec.isFinite && nowSec.isFinite {
            feedbackDisplayQueueMs = max(feedbackDisplayQueueMs, UInt32(max(0, (scheduledSec - nowSec) * 1_000)))
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: scheduledSec, preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = totalAVCCLen
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        guard let output = enhancement.process(sampleBuffer, keyframe: isKeyframe) else {
            let nowNS = DispatchTime.now().uptimeNanoseconds
            if nowNS - lastRecoveryRequestNS >= 1_000_000_000 {
                lastRecoveryRequestNS = nowNS
                onVideoRecovery?()
            }
            return
        }
        if isFirstFrame || output.flush,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(output.sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if let renderer = sbRenderer {
            if !renderer.isReadyForMoreMediaData || renderer.status == .failed {
                feedbackRendererStalls += 1
            }
            if renderer.status == .failed || shouldFlushBeforeEnqueue || output.flush {
                renderer.flush()
            }
            let canRender = renderer.isReadyForMoreMediaData && renderer.status != .failed
            renderer.enqueue(output.sample)
            if canRender {
                frameActivity.withLock { $0.submittedAt = DispatchTime.now().uptimeNanoseconds }
            }
        }

        let endTime = CFAbsoluteTimeGetCurrent()
        let decodeMs = max(0, (endTime - startTime) * 1000.0)
        recordFrameTelemetry(
            packet: packet,
            formatDesc: formatDesc,
            decodeMs: decodeMs,
            wasSuppressed: false,
            aiEnhanced: output.enhanced,
            now: endTime
        )
    }

    private func recordFrameTelemetry(
        packet: EncodedVideoPacket,
        formatDesc: CMVideoFormatDescription,
        decodeMs: Double,
        wasSuppressed: Bool,
        aiEnhanced: Bool,
        now: CFAbsoluteTime
    ) {
        if statsWindowStartAt == 0 {
            statsWindowStartAt = now
        }
        if lastFrameArrivalAt > 0 {
            let gapMs = Int(round(max(0, (now - lastFrameArrivalAt) * 1000.0)))
            if gapMs < 1500 {
                maxGapMsInWindow = max(maxGapMsInWindow, gapMs)
            }
        }
        lastFrameArrivalAt = now
        if packet.timestampUS > 0 {
            if windowFirstHostPTSUS == 0 {
                windowFirstHostPTSUS = packet.timestampUS
            }
            windowLastHostPTSUS = packet.timestampUS
        }
        statsFramesInWindow += 1
        statsBytesInWindow += packet.data.count
        statsDecodeMsSum += decodeMs
        if wasSuppressed {
            statsSkippedFrames += 1
        }

        let elapsed = now - statsWindowStartAt
        guard elapsed >= 0.45 else { return }

        let fps = Int(round(Double(statsFramesInWindow) / elapsed))
        let hostFPS: Int
        if windowLastHostPTSUS > windowFirstHostPTSUS && statsFramesInWindow > 1 {
            let hostSpanSec = Double(windowLastHostPTSUS - windowFirstHostPTSUS) / 1_000_000.0
            hostFPS = hostSpanSec > 0.05 ? Int(round(Double(statsFramesInWindow - 1) / hostSpanSec)) : fps
        } else {
            hostFPS = fps
        }
        let bitrateMbps = (Double(statsBytesInWindow) * 8.0) / (elapsed * 1_000_000.0)
        let avgDecodeMs = statsFramesInWindow > 0 ? (statsDecodeMsSum / Double(statsFramesInWindow)) : decodeMs
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let encW = Int(dims.width)
        let encH = Int(dims.height)
        let logW = max(1, Int(packet.width) / 2)
        let logH = max(1, Int(packet.height) / 2)
        let scale = Double(encW) / Double(logW)

        let snapshot = VideoStreamTelemetry(
            codecName: SoftwareVideoCodec(rawValue: packet.codec).map { $0.name + ((packet.flags & SoftwareVP9Wire.flag444) != 0 ? " 4:4:4" : "") }
                ?? (packet.codec == 2 ? "HEVC" : "H.264"),
            fps: fps,
            hostFPS: hostFPS,
            maxGapMs: maxGapMsInWindow,
            bitrateMbps: bitrateMbps,
            encodedWidth: encW,
            encodedHeight: encH,
            logicalWidth: logW,
            logicalHeight: logH,
            scaleRatio: scale,
            avgDecodeMs: avgDecodeMs,
            lastFrameBytes: packet.data.count,
            isLastKeyframe: (packet.flags & 0x01) != 0,
            skippedBurstFrames: statsSkippedFrames,
            aiEnhanced: aiEnhanced
        )
        lastTelemetrySnapshot = snapshot
        statsWindowStartAt = now
        statsFramesInWindow = 0
        statsBytesInWindow = 0
        statsDecodeMsSum = 0
        maxGapMsInWindow = 0
        windowFirstHostPTSUS = 0
        windowLastHostPTSUS = 0

        if let cb = onTelemetryUpdated {
            cb(snapshot)
        }
    }

    /// Scans Annex-B start codes (`00 00 00 01` or `00 00 01`) directly over the raw buffer pointer
    /// without allocating intermediate `[UInt8]` or `[Data]` slices.
    private func splitAnnexBRanges(_ data: Data) -> [Range<Int>] {
        var result: [Range<Int>] = []
        result.reserveCapacity(4)
        data.withUnsafeBytes { rawBuf in
            guard let bytes = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var i = 0
            var naluStart: Int?

            while i + 2 < count {
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    let is4Byte = (i + 3 < count) && bytes[i + 2] == 0 && bytes[i + 3] == 1
                    let is3Byte = !is4Byte && bytes[i + 2] == 1
                    if is4Byte || is3Byte {
                        if let start = naluStart, start < i {
                            result.append(start..<i)
                        }
                        i += is4Byte ? 4 : 3
                        naluStart = i
                        continue
                    }
                }
                i += 1
            }
            if let start = naluStart, start < count {
                result.append(start..<count)
            }
        }
        return result
    }

    private func makeHEVCFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let ptrs: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }
        guard status == noErr, let desc else { return nil }
        return ensureColorSpaceExtensions(desc, codecType: kCMVideoCodecType_HEVC)
    }

    private func makeH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let ptrs: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let desc else { return nil }
        return ensureColorSpaceExtensions(desc, codecType: kCMVideoCodecType_H264)
    }

    /// Preserves VUI-signaled colorimetry & range when present (from updated Hosts), and fills in canonical
    /// sRGB / ITU-R BT.709 / Full-Range metadata when connecting to an older Host whose SPS lacks VUI tags.
    private func ensureColorSpaceExtensions(
        _ baseDesc: CMVideoFormatDescription,
        codecType: CMVideoCodecType
    ) -> CMVideoFormatDescription {
        let rawExts = (CMFormatDescriptionGetExtensions(baseDesc) as? [CFString: Any]) ?? [:]
        let hadExplicitVUI = rawExts[kCMFormatDescriptionExtension_ColorPrimaries] != nil &&
            rawExts[kCMFormatDescriptionExtension_TransferFunction] != nil &&
            rawExts[kCMFormatDescriptionExtension_YCbCrMatrix] != nil
        if hadExplicitVUI {
            return baseDesc
        }

        var merged = rawExts
        if merged[kCMFormatDescriptionExtension_ColorPrimaries] == nil {
            merged[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        }
        if merged[kCMFormatDescriptionExtension_TransferFunction] == nil {
            merged[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_sRGB
        }
        if merged[kCMFormatDescriptionExtension_YCbCrMatrix] == nil {
            merged[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }

        let dims = CMVideoFormatDescriptionGetDimensions(baseDesc)
        var enriched: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: dims.width,
            height: dims.height,
            extensions: merged as CFDictionary,
            formatDescriptionOut: &enriched
        )
        return (status == noErr && enriched != nil) ? enriched! : baseDesc
    }
}
