import AVFoundation
import Foundation

/// macOS 控制端双向语音的本地麦克风采集。
///
/// 对外只暴露 `start/stop`；音频线程通过现有 PCM S16LE（codec=1）协议发送语音帧。
@MainActor
final class DesktopVoiceCapture {
    static let shared = DesktopVoiceCapture()

    nonisolated static let pcmS16LeCodec: UInt8 = 1
    nonisolated static let voiceFlag: UInt8 = 0x04
    nonisolated static let sampleRate: UInt32 = 48_000
    nonisolated static let channels: UInt8 = 1

    private static var permissionRequest: Task<Bool, Never>?

    private let pipeline = VoiceCapturePipeline()
    private var operationID: UInt64 = 0
    private(set) var isRunning = false

    /// 启动麦克风采集；停止或再次启动会使尚未完成的权限请求失效。
    static func start(send: @escaping @Sendable (EncodedAudioPacket) -> Void) async -> Bool {
        await shared.start(send: send)
    }

    static func stop() {
        shared.stop()
    }

    func start(send: @escaping @Sendable (EncodedAudioPacket) -> Void) async -> Bool {
        operationID &+= 1
        let operation = operationID
        isRunning = false
        pipeline.stop()

        let allowed = await Self.requestMicrophonePermission()
        guard operation == operationID else { return false }
        guard allowed else { return false }

        do {
            try pipeline.start(send: send)
        } catch {
            pipeline.stop()
            return false
        }

        guard operation == operationID else {
            pipeline.stop()
            return false
        }
        isRunning = true
        return true
    }

    func stop() {
        operationID &+= 1
        isRunning = false
        pipeline.stop()
    }

    private static func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            if let permissionRequest {
                return await permissionRequest.value
            }
            let request = Task<Bool, Never> {
                await withCheckedContinuation { continuation in
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        continuation.resume(returning: granted)
                    }
                }
            }
            permissionRequest = request
            let granted = await request.value
            permissionRequest = nil
            return granted
        @unknown default:
            return false
        }
    }
}

private final class VoiceCapturePipeline: @unchecked Sendable {
    private enum CaptureError: LocalizedError {
        case noInputDevice
        case converterUnavailable

        var errorDescription: String? {
            switch self {
            case .noInputDevice:
                return "No microphone input is available."
            case .converterUnavailable:
                return "Unable to create the microphone audio converter."
            }
        }
    }

    private let queue = DispatchQueue(label: "ren.onekb.openuu.client.voice", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Void>()
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var send: (@Sendable (EncodedAudioPacket) -> Void)?
    private var running = false
    private var streamStartHostTimeUS: UInt64 = 0
    private var emittedFrames: UInt64 = 0

    init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    func start(send: @escaping @Sendable (EncodedAudioPacket) -> Void) throws {
        let startBlock = {
            try self.startLocked(send: send)
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            try startBlock()
        } else {
            try queue.sync(execute: startBlock)
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopLocked()
        } else {
            queue.sync {
                self.stopLocked()
            }
        }
    }

    private func startLocked(send: @escaping @Sendable (EncodedAudioPacket) -> Void) throws {
        guard !running else { return }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(DesktopVoiceCapture.sampleRate),
            channels: AVAudioChannelCount(DesktopVoiceCapture.channels),
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw CaptureError.converterUnavailable
        }

        self.send = send
        self.converter = converter
        self.outputFormat = outputFormat
        streamStartHostTimeUS = UInt64(DispatchTime.now().uptimeNanoseconds / 1_000)
        emittedFrames = 0

        input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.queue.async {
                self.process(buffer: buffer)
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.send = nil
            self.converter = nil
            self.outputFormat = nil
            throw error
        }

        self.engine = engine
        running = true
    }

    private func stopLocked() {
        running = false
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        converter = nil
        outputFormat = nil
        send = nil
    }

    private func process(buffer: AVAudioPCMBuffer) {
        guard running,
              let converter,
              let outputFormat,
              let send else { return }

        let ratio = outputFormat.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 2_048
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return
        }

        var consumedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
            if consumedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumedInput = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard conversionError == nil,
              status == .haveData || status == .inputRanDry || converted.frameLength > 0,
              converted.frameLength > 0,
              let int16Samples = converted.int16ChannelData?[0] else {
            return
        }

        let payload = Data(
            bytes: int16Samples,
            count: Int(converted.frameLength) * MemoryLayout<Int16>.size
        )
        let timestampUS = streamStartHostTimeUS
            &+ emittedFrames * 1_000_000 / UInt64(DesktopVoiceCapture.sampleRate)
        emittedFrames &+= UInt64(converted.frameLength)
        send(EncodedAudioPacket(
            codec: DesktopVoiceCapture.pcmS16LeCodec,
            flags: DesktopVoiceCapture.voiceFlag,
            channels: DesktopVoiceCapture.channels,
            sampleRate: DesktopVoiceCapture.sampleRate,
            timestampUS: timestampUS,
            data: payload
        ))
    }
}
