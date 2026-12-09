import AVFoundation
import CoreGraphics
import CoreImage
import Foundation

/// 录制 `VideoDisplayRenderer` 当前展示的画面。
///
/// 录像器不依赖传输编码器：接收展示帧并写入兼容性较好的 H.264 `.mov` 文件。
final class SessionRecorder: @unchecked Sendable {
    private enum RecorderError: LocalizedError {
        case writerUnavailable
        case appendFailed

        var errorDescription: String? {
            switch self {
            case .writerUnavailable:
                return "Unable to create the recording file."
            case .appendFailed:
                return "Unable to append a frame to the recording."
            }
        }
    }

    let outputURL: URL
    var onError: (@Sendable (String) -> Void)?
    var onFinished: (@Sendable (Bool) -> Void)?

    private static let outputTimescale: CMTimeScale = 600
    private static let maxOutputDimension: CGFloat = 3_840

    private let queue = DispatchQueue(label: "ren.onekb.openuu.session-recorder", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputSize: CGSize?
    private var firstHostTime: TimeInterval?
    private var lastPresentationTime = CMTime.invalid
    private var isFinishing = false
    private var hasCreatedOutput = false
    private var frameCount = 0
    private var droppedFrameCount = 0
    private var convertedFrameCount = 0

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    /// 追加一帧展示画面，可从任意线程调用。
    func append(_ frame: VideoDisplayRenderer.DisplayedFrame, hostTime: TimeInterval) {
        queue.async { [weak self] in
            self?.appendLocked(pixelBuffer: frame.pixelBuffer, hostTime: hostTime)
        }
    }

    /// 结束录像；写入失败时会删除未完成的输出文件。
    func finish() {
        queue.async { [weak self] in
            self?.finishLocked()
        }
    }

    private func appendLocked(pixelBuffer: CVPixelBuffer, hostTime: TimeInterval) {
        guard !isFinishing else { return }
        do {
            try ensureWriterLocked(for: pixelBuffer)
            guard let writer, let input, let adaptor, let outputSize else {
                throw RecorderError.writerUnavailable
            }
            guard writer.status == .writing else {
                throw writer.error ?? RecorderError.writerUnavailable
            }
            guard input.isReadyForMoreMediaData else {
                droppedFrameCount += 1
                return
            }

            let presentationTime = nextPresentationTime(for: hostTime)
            let outputPixelBuffer = try makeOutputPixelBuffer(
                from: pixelBuffer,
                size: outputSize,
                adaptor: adaptor
            )
            guard adaptor.append(outputPixelBuffer, withPresentationTime: presentationTime) else {
                throw writer.error ?? RecorderError.appendFailed
            }
            lastPresentationTime = presentationTime
            frameCount += 1
        } catch {
            failLocked(error)
        }
    }

    private func ensureWriterLocked(for pixelBuffer: CVPixelBuffer) throws {
        guard writer == nil else { return }

        let size = Self.outputSize(for: pixelBuffer)
        try? FileManager.default.removeItem(at: outputURL)
        hasCreatedOutput = true

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 12_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true

        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourceAttributes
        )

        guard writer.canAdd(input) else {
            throw RecorderError.writerUnavailable
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? RecorderError.writerUnavailable
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.outputSize = size
    }

    private func nextPresentationTime(for hostTime: TimeInterval) -> CMTime {
        if firstHostTime == nil {
            firstHostTime = hostTime
        }
        let elapsed = max(0, hostTime - (firstHostTime ?? hostTime))
        var presentationTime = CMTime(seconds: elapsed, preferredTimescale: Self.outputTimescale)
        if lastPresentationTime.isValid,
           CMTimeCompare(presentationTime, lastPresentationTime) <= 0 {
            presentationTime = CMTimeAdd(
                lastPresentationTime,
                CMTime(value: 1, timescale: 30)
            )
        }
        return presentationTime
    }

    private func makeOutputPixelBuffer(
        from pixelBuffer: CVPixelBuffer,
        size: CGSize,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws -> CVPixelBuffer {
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        let sourceFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let targetWidth = Int(size.width)
        let targetHeight = Int(size.height)

        if sourceWidth == targetWidth,
           sourceHeight == targetHeight,
           sourceFormat == kCVPixelFormatType_32BGRA {
            return pixelBuffer
        }

        var outputPixelBuffer: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outputPixelBuffer)
        }
        if outputPixelBuffer == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: targetWidth,
                kCVPixelBufferHeightKey as String: targetHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                targetWidth,
                targetHeight,
                kCVPixelFormatType_32BGRA,
                attributes as CFDictionary,
                &outputPixelBuffer
            )
        }
        guard let outputPixelBuffer else {
            throw RecorderError.writerUnavailable
        }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let scaleX = size.width / max(1, image.extent.width)
        let scaleY = size.height / max(1, image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        ciContext.render(
            scaled,
            to: outputPixelBuffer,
            bounds: CGRect(origin: .zero, size: size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        convertedFrameCount += 1
        return outputPixelBuffer
    }

    private func finishLocked() {
        guard !isFinishing else { return }
        isFinishing = true

        guard let writer, let input else {
            onFinished?(false)
            resetLocked()
            return
        }
        if writer.status == .writing {
            input.markAsFinished()
            writer.finishWriting { [weak self] in
                guard let self else { return }
                self.queue.async {
                    let completed = writer.status == .completed && self.frameCount > 0
                    if !completed {
                        try? FileManager.default.removeItem(at: self.outputURL)
                    }
                    self.onFinished?(completed)
                    self.resetLocked()
                }
            }
        } else {
            let completed = writer.status == .completed && frameCount > 0
            if !completed {
                try? FileManager.default.removeItem(at: outputURL)
            }
            onFinished?(completed)
            resetLocked()
        }
    }

    private func failLocked(_ error: Error) {
        guard !isFinishing else { return }
        isFinishing = true
        if let writer, writer.status == .writing {
            writer.cancelWriting()
        }
        if hasCreatedOutput {
            try? FileManager.default.removeItem(at: outputURL)
        }
        onError?(error.localizedDescription)
    }

    private func resetLocked() {
        writer = nil
        input = nil
        adaptor = nil
        outputSize = nil
        firstHostTime = nil
        lastPresentationTime = .invalid
        hasCreatedOutput = false
        isFinishing = false
    }

    private static func outputSize(for pixelBuffer: CVPixelBuffer) -> CGSize {
        let width = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let longestSide = max(width, height)
        let scale = longestSide > maxOutputDimension ? maxOutputDimension / longestSide : 1
        let scaledWidth = max(2, Int((width * scale).rounded(.down)))
        let scaledHeight = max(2, Int((height * scale).rounded(.down)))
        return CGSize(width: scaledWidth & ~1, height: scaledHeight & ~1)
    }
}
