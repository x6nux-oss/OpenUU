import Accelerate
import CoreVideo

struct HiDPIDownsampler {
    private var pool: CVPixelBufferPool?
    private var poolFormat: (width: Int, height: Int, pixelFormat: OSType)?

    mutating func resize(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        guard width > 0, height > 0, width <= sourceWidth, height <= sourceHeight,
              format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        if sourceWidth == width, sourceHeight == height { return source }

        if poolFormat?.width != width || poolFormat?.height != height || poolFormat?.pixelFormat != format {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool) == kCVReturnSuccess else { return nil }
            pool = newPool
            poolFormat = (width, height, format)
        }

        var resized: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &resized) == kCVReturnSuccess,
              let resized, CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(resized, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(resized, []) }

        let flags = vImage_Flags(kvImageHighQualityResampling)
        if format == kCVPixelFormatType_32BGRA {
            guard var input = Self.buffer(source), var output = Self.buffer(resized),
                  vImageScale_ARGB8888(&input, &output, nil, flags) == kvImageNoError else { return nil }
        } else {
            guard var inputLuma = Self.buffer(source, plane: 0), var outputLuma = Self.buffer(resized, plane: 0),
                  var inputChroma = Self.buffer(source, plane: 1), var outputChroma = Self.buffer(resized, plane: 1),
                  vImageScale_Planar8(&inputLuma, &outputLuma, nil, flags) == kvImageNoError,
                  vImageScale_CbCr8(&inputChroma, &outputChroma, nil, flags) == kvImageNoError else { return nil }
        }
        return resized
    }

    private static func buffer(_ pixelBuffer: CVPixelBuffer, plane: Int? = nil) -> vImage_Buffer? {
        if let plane {
            guard plane < CVPixelBufferGetPlaneCount(pixelBuffer),
                  let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) else { return nil }
            return vImage_Buffer(
                data: base,
                height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)),
                width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
            )
        }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        return vImage_Buffer(
            data: base,
            height: vImagePixelCount(CVPixelBufferGetHeight(pixelBuffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(pixelBuffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer)
        )
    }
}
