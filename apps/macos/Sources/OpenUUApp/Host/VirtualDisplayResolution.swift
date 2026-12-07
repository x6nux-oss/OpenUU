import Foundation

struct VirtualDisplayResolution: Equatable {
    static let standard = VirtualDisplayResolution(width: 1920, height: 1200)

    let width: UInt32
    let height: UInt32

    var pixelWidth: UInt32 { width * 2 }
    var pixelHeight: UInt32 { height * 2 }
    var label: String { "\(width)×\(height)" }

    private init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }

    init?(_ text: String) {
        let dimensions = text.lowercased().replacingOccurrences(of: "×", with: "x").components(separatedBy: "x")
        guard dimensions.count == 2,
              let width = UInt32(dimensions[0].trimmingCharacters(in: .whitespaces)),
              let height = UInt32(dimensions[1].trimmingCharacters(in: .whitespaces)),
              width >= 640, height >= 480,
              max(width, height) <= 2560, min(width, height) <= 1600 else { return nil }
        self.init(width: width, height: height)
    }
}
