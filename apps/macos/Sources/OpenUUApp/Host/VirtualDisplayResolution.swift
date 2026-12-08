import Foundation

struct VirtualDisplayResolution: Hashable {
    static let standard = VirtualDisplayResolution(width: 1920, height: 1200)
    static let presets = [
        VirtualDisplayResolution(width: 1920, height: 1080),
        VirtualDisplayResolution(width: 2560, height: 1440),
        VirtualDisplayResolution(width: 3840, height: 2160),
        standard,
        VirtualDisplayResolution(width: 1280, height: 720),
        VirtualDisplayResolution(width: 2560, height: 1600),
        VirtualDisplayResolution(width: 1080, height: 1920),
        VirtualDisplayResolution(width: 1440, height: 2560),
        VirtualDisplayResolution(width: 2160, height: 3840),
    ]

    let width: UInt32
    let height: UInt32

    var isHiDPI: Bool { width == 1920 && height == 1080 }
    var pixelWidth: UInt32 { isHiDPI ? width * 2 : width }
    var pixelHeight: UInt32 { isHiDPI ? height * 2 : height }
    var label: String { "\(width)×\(height)" }
    var pickerLabel: String {
        switch (width, height) {
        case (1920, 1080): "1K · \(label)"
        case (2560, 1440): "2K · \(label)"
        case (3840, 2160): "4K · \(label)"
        default: label
        }
    }

    private init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }

    init?(_ text: String) {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dimensions = (input == "4k" ? "3840x2160" : input)
            .replacingOccurrences(of: "×", with: "x").components(separatedBy: "x")
        guard dimensions.count == 2,
              let width = UInt32(dimensions[0].trimmingCharacters(in: .whitespaces)),
              let height = UInt32(dimensions[1].trimmingCharacters(in: .whitespaces)),
              width >= 640, height >= 480,
              max(width, height) <= 3840, min(width, height) <= 2160 else { return nil }
        self.init(width: width, height: height)
    }
}
