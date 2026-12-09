import CoreImage
import CoreMedia
import Foundation
import Metal
import VideoToolbox

final class AppleVideoEnhancement {
    struct Output {
        let sample: CMSampleBuffer
        let flush: Bool
        let enhanced: Bool
    }

    private var decoder: VTDecompressionSession?
    private var decoderFormat: CMFormatDescription?
    private var waitingForKeyframe = false
    private var lastWasCompressed = true
    private var pauseUntil: CFAbsoluteTime = 0
    private var latestWidth = 0
    private var latestHeight = 0
    private let surface: AppleSuperResolutionSurface
    var enabled = false
    private(set) var viewport = CGSize.zero
    var gpu: AppleSuperResolutionGPU?

    init(gpuWaitMilliseconds: Int = 8) {
        surface = AppleSuperResolutionSurface(waitMilliseconds: gpuWaitMilliseconds)
    }

    deinit { resetDecoder() }

    static func isEligible(width: Int, height: Int, viewport: CGSize) -> Bool {
        guard min(width, height) >= 2, max(width, height) <= 1280, width * height <= 1280 * 720 else { return false }
        return viewport.width >= CGFloat(width) * 1.5 && viewport.height >= CGFloat(height) * 1.5
    }

    func reset() {
        resetDecoder()
        waitingForKeyframe = false
        lastWasCompressed = true
        pauseUntil = 0
        latestWidth = 0
        latestHeight = 0
    }

    @discardableResult
    func setViewport(_ pixels: CGSize) -> Bool {
        let wasEligible = Self.isEligible(width: latestWidth, height: latestHeight, viewport: viewport)
        viewport = pixels
        return enabled && gpu != nil && decoder == nil && !wasEligible
            && Self.isEligible(width: latestWidth, height: latestHeight, viewport: pixels)
    }

    private func wantsEnhancement(width: Int, height: Int) -> Bool {
        enabled && gpu != nil
            && Self.isEligible(width: width, height: height, viewport: viewport)
    }

    func process(_ sample: CMSampleBuffer, keyframe: Bool) -> Output? {
        if let image = CMSampleBufferGetImageBuffer(sample) {
            resetDecoder()
            waitingForKeyframe = false
            return processImage(image, backup: sample)
        }
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        latestWidth = Int(dimensions.width)
        latestHeight = Int(dimensions.height)
        if keyframe {
            waitingForKeyframe = false
            if !wantsEnhancement(width: latestWidth, height: latestHeight) {
                resetDecoder()
            } else if decoderFormat != format {
                resetDecoder()
                openDecoder(format)
            }
        }
        guard !waitingForKeyframe else { return nil }
        guard let decoder else { return result(sample, compressed: true) }
        guard decoderFormat == format else {
            resetDecoder()
            waitingForKeyframe = true
            return nil
        }
        let frame = DecodedFrame()
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            if status == noErr { frame.image = image }
        }
        guard status == noErr, let image = frame.image else {
            resetDecoder()
            if keyframe { return result(sample, compressed: true) }
            waitingForKeyframe = true
            return nil
        }
        return processImage(image, backup: sample, decoded: true)
    }

    private func resetDecoder() {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        decoderFormat = nil
    }

    private final class DecodedFrame: @unchecked Sendable {
        var image: CVPixelBuffer?
    }

    private func openDecoder(_ format: CMFormatDescription) {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder) == noErr,
            let decoder else { return }
        VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decoderFormat = format
    }

    private func processImage(_ image: CVPixelBuffer, backup: CMSampleBuffer, decoded: Bool = false) -> Output? {
        if let gpu, wantsEnhancement(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image)),
           CFAbsoluteTimeGetCurrent() >= pauseUntil,
           ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue {
            let started = CFAbsoluteTimeGetCurrent()
            let enhanced = gpu.upscale(image, using: surface)
            if CFAbsoluteTimeGetCurrent() - started > 0.008 { pauseUntil = started + 0.75 }
            if let enhanced, let output = makeSample(enhanced, timingSample: backup) {
                return result(output, compressed: false, enhanced: true)
            }
        }
        if !decoded { return result(backup, compressed: false) }
        guard let output = makeSample(image, timingSample: backup) else { return nil }
        return result(output, compressed: false)
    }

    private func makeSample(_ image: CVPixelBuffer, timingSample: CMSampleBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(timingSample),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(timingSample), decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &output) == noErr else { return nil }
        return output
    }

    private func result(_ sample: CMSampleBuffer, compressed: Bool, enhanced: Bool = false) -> Output {
        let flush = lastWasCompressed != compressed
        lastWasCompressed = compressed
        return Output(sample: sample, flush: flush, enhanced: enhanced)
    }
}

final class AppleSuperResolutionSurface {
    fileprivate let waitMilliseconds: Int
    fileprivate var source: MTLTexture?
    fileprivate var pool: CVPixelBufferPool?

    init(waitMilliseconds: Int = 8) {
        self.waitMilliseconds = waitMilliseconds
    }
}

final class AppleSuperResolutionGPU: @unchecked Sendable {
    static let shared = AppleSuperResolutionGPU()
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let context: CIContext
    private let cache: CVMetalTextureCache
    private let available = DispatchSemaphore(value: 1)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commandQueue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let function = library.makeFunction(name: "upscaleFrame"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.cache = cache
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    func upscale(_ frame: CVPixelBuffer, using surface: AppleSuperResolutionSurface) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        let transfer = CVBufferCopyAttachment(frame, kCVImageBufferTransferFunctionKey, nil) as? String
        let primaries = CVBufferCopyAttachment(frame, kCVImageBufferColorPrimariesKey, nil) as? String
        guard AppleVideoEnhancement.isEligible(width: width, height: height, viewport: CGSize(width: width * 2, height: height * 2)),
              transfer != kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String,
              transfer != kCVImageBufferTransferFunction_ITU_R_2100_HLG as String,
              primaries != kCVImageBufferColorPrimaries_ITU_R_2020 as String,
              primaries != kCVImageBufferColorPrimaries_P3_D65 as String,
              primaries != kCVImageBufferColorPrimaries_DCI_P3 as String,
              available.wait(timeout: .now()) == .success else { return nil }
        var submitted = false
        defer { if !submitted { available.signal() } }
        if surface.source?.width != width || surface.source?.height != height || surface.pool == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            surface.source = device.makeTexture(descriptor: descriptor)
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width * 2, kCVPixelBufferHeightKey: height * 2,
                kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            surface.pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &surface.pool)
        }
        guard let source = surface.source, let pool = surface.pool, let command = commandQueue.makeCommandBuffer() else { return nil }
        var output: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &output) == kCVReturnSuccess,
              let output else { return nil }
        var texture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, output, nil, .bgra8Unorm, width * 2, height * 2, 0, &texture) == kCVReturnSuccess,
              let texture, let destination = CVMetalTextureGetTexture(texture) else { return nil }
        let image = CIImage(cvPixelBuffer: frame).oriented(.downMirrored)
        context.render(image, to: source, commandBuffer: command, bounds: image.extent, colorSpace: colorSpace)
        guard let encoder = command.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 4, depth: 1))
        encoder.endEncoding()
        let complete = DispatchSemaphore(value: 0)
        let resources = FrameResources(source: frame, destination: texture)
        command.addCompletedHandler { [available] _ in
            withExtendedLifetime(resources) {
                available.signal()
                complete.signal()
            }
        }
        submitted = true
        command.commit()
        guard complete.wait(timeout: .now() + .milliseconds(surface.waitMilliseconds)) == .success,
              command.status == .completed else { return nil }
        CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        return output
    }

    private struct FrameResources: @unchecked Sendable {
        let source: CVPixelBuffer
        let destination: CVMetalTexture
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    constant float spatial[8][9] = {
        {0.58454, 0.836428, 0.205333, -0.174306, -0.30781, -0.217893, 0.054583, 0.002249, 0.068949},
        {-0.0996, -0.055069, -0.251048, 0.406139, 0.87917, -0.214716, -0.036879, 0.20062, 0.048418},
        {-0.122558, 0.003367, -0.142407, -0.153275, 0.984098, 0.298049, -0.08423, 0.06168, -0.076572},
        {-0.099349, 0.242241, -0.126607, 0.159809, 0.866165, 0.049943, -0.077032, -0.246658, -0.137204},
        {-0.005917, 0.056769, 0.246899, -0.11739, -0.716837, 0.202665, 0.298884, 0.117684, 0.769276},
        {0.140419, 0.131591, -0.065758, -0.016726, -0.767218, 0.174517, -0.161544, -0.034381, 0.103677},
        {0.066775, -0.264402, 0.286113, -0.122879, 0.566068, -0.155067, -0.392822, -0.236455, -0.136424},
        {0.030642, -0.258951, -0.100857, -0.248553, 0.555185, -0.285366, 0.017998, -0.210973, 0.083696}
    };
    constant float spatialBias[8] = {-0.565783, 0.248115, 0.224101, 0.195172, -0.382302, 0.176046, 0.154065, 0.256628};
    constant float subpixel[4][8] = {
        {1.162782, -0.038564, -0.235183, 0.479058, -0.519953, -0.105814, 0.000314, 0.372558},
        {1.083706, -0.41075, 0.279796, 0.32112, -0.087849, -0.101787, -0.1114, 0.414069},
        {-1.27159, 0.275973, -0.172302, -0.165631, -0.157134, -0.377732, 0.312608, 0.123456},
        {-1.289305, -0.034652, 0.414822, -0.293472, 0.296134, -0.176617, 0.153194, 0.270252}
    };
    constant float subpixelBias[4] = {-0.108877, -0.096155, -0.007134, -0.087249};
    kernel void upscaleFrame(texture2d<float> source [[texture(0)]], texture2d<float, access::write> target [[texture(1)]],
                             uint2 center [[thread_position_in_grid]]) {
        int2 size = int2(source.get_width(), source.get_height());
        if (any(int2(center) >= size)) return;
        constexpr float3 luma = float3(0.2126, 0.7152, 0.0722);
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float taps[9];
        float low = 1.0;
        float high = 0.0;
        for (int tap = 0; tap < 9; ++tap) {
            uint2 position = uint2(clamp(int2(center) + int2(tap % 3 - 1, tap / 3 - 1), int2(0), size - 1));
            float value = dot(source.read(position).rgb, luma);
            taps[tap] = value - 0.5;
            low = min(low, value);
            high = max(high, value);
        }
        float hidden[8];
        for (int unit = 0; unit < 8; ++unit) {
            float total = spatialBias[unit];
            for (int tap = 0; tap < 9; ++tap) total += spatial[unit][tap] * taps[tap];
            hidden[unit] = max(total, 0.0);
        }
        for (int phase = 0; phase < 4; ++phase) {
            uint2 pixel = center * 2 + uint2(phase % 2, phase / 2);
            float3 base = source.sample(bilinear, (float2(pixel) + 0.5) / float2(size * 2)).rgb;
            float brightness = dot(base, luma);
            float residual = subpixelBias[phase];
            for (int unit = 0; unit < 8; ++unit) residual += subpixel[phase][unit] * hidden[unit];
            float delta = clamp(brightness + clamp(residual, -0.16, 0.16), low, high) - brightness;
            target.write(float4(clamp(base + delta, 0.0, 1.0), 1.0), pixel);
        }
    }
    """
}
