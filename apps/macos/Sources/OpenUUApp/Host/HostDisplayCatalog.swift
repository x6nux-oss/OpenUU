import AppKit
import CoreGraphics
import Foundation

enum HostDesktopWindowIDs {
    static let fullDesktop: UInt32 = 0x7FFF_FF00
    static let allDisplays: UInt32 = 0xFFFF_FFFE
    static let syntheticBase: UInt32 = 0x7E00_0000
    static let syntheticMask: UInt32 = 0x00FF_FFFF

    static func synthetic(for displayID: CGDirectDisplayID) -> UInt32 {
        let encoded = displayID & syntheticMask
        return syntheticBase | (encoded == 0 ? 1 : encoded)
    }

    static func isSynthetic(_ windowID: UInt32) -> Bool {
        windowID >= syntheticBase && windowID <= (syntheticBase | syntheticMask)
    }

    static func isDesktop(_ windowID: UInt32) -> Bool {
        windowID == fullDesktop || isSynthetic(windowID)
    }
}

/// Host capture and input injection run on different queues, so the desktop window -> display mapping
/// lives outside MainActor. The lock only guards a tiny dictionary and is never held while capture runs.
final class HostDesktopDisplayMap: @unchecked Sendable {
    static let shared = HostDesktopDisplayMap()

    private let lock = NSLock()
    private var displayByWindowID: [UInt32: CGDirectDisplayID] = [:]

    private init() {}

    func replace(with mapping: [UInt32: CGDirectDisplayID]) {
        lock.lock()
        displayByWindowID = mapping
        lock.unlock()
    }

    func displayID(for windowID: UInt32) -> CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return displayByWindowID[windowID]
    }

    func remove(windowID: UInt32) {
        lock.lock()
        displayByWindowID.removeValue(forKey: windowID)
        lock.unlock()
    }
}

struct HostDisplayModeInfo: Codable, Hashable, Sendable {
    let width_pt: UInt32
    let height_pt: UInt32
    let pixel_width: UInt32
    let pixel_height: UInt32
    let refresh_hz: UInt32
    let hidpi: Bool
}

struct HostDisplayInfo: Codable, Hashable, Sendable {
    let display_id: UInt32
    let name: String
    let is_main: Bool
    let is_virtual: Bool
    let width_pt: UInt32
    let height_pt: UInt32
    let pixel_width: UInt32
    let pixel_height: UInt32
    let scale: Float
    let refresh_hz: UInt32
    let modes: [HostDisplayModeInfo]
}

struct HostDisplayCapabilities: Codable, Hashable, Sendable {
    let list_displays: Bool
    let select_display: Bool
    let set_resolution: Bool
    let set_hidpi: Bool
}

struct HostDisplayTopology: Codable, Hashable, Sendable {
    let displays: [HostDisplayInfo]
    let selected_display_id: UInt32
    let capabilities: HostDisplayCapabilities
}

struct HostDisplaySelectionResult: Codable, Hashable, Sendable {
    let ok: Bool
    let error: String
    let display_id: UInt32
    let width_pt: UInt32
    let height_pt: UInt32
    let pixel_width: UInt32
    let pixel_height: UInt32
    let hidpi: Bool
}

/// 只枚举 macOS 当前真实在线的显示器；能力字段按实际可切换的模式生成，不伪造远端能力。
@MainActor
enum HostDisplayCatalog {
    static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func snapshot(
        selectedDisplayID: CGDirectDisplayID,
        virtualDisplayManager: VirtualDisplayManager?
    ) -> HostDisplayTopology {
        let displays = activeDisplayIDs().compactMap {
            info(displayID: $0, virtualDisplayManager: virtualDisplayManager)
        }
        let mainID = CGMainDisplayID()
        let selected: CGDirectDisplayID
        if selectedDisplayID == HostDesktopWindowIDs.allDisplays, !displays.isEmpty {
            selected = HostDesktopWindowIDs.allDisplays
        } else if displays.contains(where: { $0.display_id == selectedDisplayID }) {
            selected = selectedDisplayID
        } else {
            selected = displays.contains(where: { $0.display_id == mainID }) ? mainID : displays.first?.display_id ?? 0
        }
        return HostDisplayTopology(
            displays: displays,
            selected_display_id: selected,
            capabilities: HostDisplayCapabilities(
                list_displays: true,
                select_display: true,
                set_resolution: displays.contains { !$0.modes.isEmpty },
                set_hidpi: virtualDisplayManager != nil || displays.contains { display in
                    display.modes.contains { $0.hidpi }
                }
            )
        )
    }

    static func info(
        displayID: CGDirectDisplayID,
        virtualDisplayManager: VirtualDisplayManager?
    ) -> HostDisplayInfo? {
        guard let current = CGDisplayCopyDisplayMode(displayID) else { return nil }
        let name = displayName(displayID)
        let isVirtual = displayID == virtualDisplayManager?.displayID
            || name.localizedCaseInsensitiveContains("OpenUU Virtual Display")
        let currentInfo = modeInfo(current)
        let modes = displayModes(displayID: displayID)
        return HostDisplayInfo(
            display_id: displayID,
            name: name,
            is_main: displayID == CGMainDisplayID(),
            is_virtual: isVirtual,
            width_pt: currentInfo.width_pt,
            height_pt: currentInfo.height_pt,
            pixel_width: currentInfo.pixel_width,
            pixel_height: currentInfo.pixel_height,
            scale: currentInfo.scale,
            refresh_hz: currentInfo.refresh_hz,
            modes: modes
        )
    }

    static func findMode(
        displayID: CGDirectDisplayID,
        widthPT: UInt32,
        heightPT: UInt32,
        refreshHz: UInt32,
        hidpi: Bool
    ) -> CGDisplayMode? {
        guard let current = CGDisplayCopyDisplayMode(displayID) else { return nil }
        let width = widthPT > 0 ? Int(widthPT) : current.width
        let height = heightPT > 0 ? Int(heightPT) : current.height
        guard width > 0, height > 0 else { return nil }
        let modes = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode] ?? []
        return modes
            .filter { mode in
                guard mode.isUsableForDesktopGUI(), mode.width == width, mode.height == height else {
                    return false
                }
                if hidpi {
                    guard mode.pixelWidth == width * 2, mode.pixelHeight == height * 2 else {
                        return false
                    }
                } else if mode.pixelWidth != width || mode.pixelHeight != height {
                    return false
                }
                guard refreshHz == 0 else {
                    return abs(mode.refreshRate - Double(refreshHz)) < 0.5
                }
                return true
            }
            .max { $0.refreshRate < $1.refreshRate }
    }

    static func result(
        displayID: CGDirectDisplayID,
        virtualDisplayManager: VirtualDisplayManager?
    ) -> HostDisplaySelectionResult {
        guard let info = info(displayID: displayID, virtualDisplayManager: virtualDisplayManager) else {
            return failure("display is no longer online")
        }
        return HostDisplaySelectionResult(
            ok: true,
            error: "",
            display_id: info.display_id,
            width_pt: info.width_pt,
            height_pt: info.height_pt,
            pixel_width: info.pixel_width,
            pixel_height: info.pixel_height,
            hidpi: info.pixel_width == info.width_pt * 2
                && info.pixel_height == info.height_pt * 2
        )
    }

    static func allDisplaysResult(
        primaryDisplayID: CGDirectDisplayID,
        virtualDisplayManager: VirtualDisplayManager?
    ) -> HostDisplaySelectionResult {
        guard let info = info(displayID: primaryDisplayID, virtualDisplayManager: virtualDisplayManager) else {
            return failure("display is no longer online", displayID: HostDesktopWindowIDs.allDisplays)
        }
        return HostDisplaySelectionResult(
            ok: true,
            error: "",
            display_id: HostDesktopWindowIDs.allDisplays,
            width_pt: info.width_pt,
            height_pt: info.height_pt,
            pixel_width: info.pixel_width,
            pixel_height: info.pixel_height,
            hidpi: info.pixel_width == info.width_pt * 2
                && info.pixel_height == info.height_pt * 2
        )
    }

    static func failure(_ message: String, displayID: UInt32 = 0) -> HostDisplaySelectionResult {
        HostDisplaySelectionResult(
            ok: false,
            error: message,
            display_id: displayID,
            width_pt: 0,
            height_pt: 0,
            pixel_width: 0,
            pixel_height: 0,
            hidpi: false
        )
    }

    private struct ModeInfo {
        let width_pt: UInt32
        let height_pt: UInt32
        let pixel_width: UInt32
        let pixel_height: UInt32
        let refresh_hz: UInt32
        let scale: Float
        let hidpi: Bool
    }

    private static func displayModes(displayID: CGDirectDisplayID) -> [HostDisplayModeInfo] {
        let raw = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode] ?? []
        var seen = Set<String>()
        var result: [HostDisplayModeInfo] = []
        for mode in raw where mode.isUsableForDesktopGUI() && mode.width >= 640 && mode.height >= 480 {
            let info = modeInfo(mode)
            guard info.hidpi || (info.width_pt == info.pixel_width && info.height_pt == info.pixel_height) else { continue }
            let key = "\(info.width_pt)x\(info.height_pt)/\(info.hidpi)/\(info.refresh_hz)"
            guard seen.insert(key).inserted else { continue }
            result.append(HostDisplayModeInfo(
                width_pt: info.width_pt,
                height_pt: info.height_pt,
                pixel_width: info.pixel_width,
                pixel_height: info.pixel_height,
                refresh_hz: info.refresh_hz,
                hidpi: info.hidpi
            ))
        }
        return result.sorted { lhs, rhs in
            let lhsRank = presetRank(lhs.width_pt, lhs.height_pt)
            let rhsRank = presetRank(rhs.width_pt, rhs.height_pt)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            let lhsArea = lhs.pixel_width * lhs.pixel_height
            let rhsArea = rhs.pixel_width * rhs.pixel_height
            if lhsArea != rhsArea { return lhsArea < rhsArea }
            return lhs.refresh_hz < rhs.refresh_hz
        }
    }

    private static func modeInfo(_ mode: CGDisplayMode) -> ModeInfo {
        let width = UInt32(max(1, mode.width))
        let height = UInt32(max(1, mode.height))
        let pixelWidth = UInt32(max(1, mode.pixelWidth))
        let pixelHeight = UInt32(max(1, mode.pixelHeight))
        return ModeInfo(
            width_pt: width,
            height_pt: height,
            pixel_width: pixelWidth,
            pixel_height: pixelHeight,
            refresh_hz: UInt32(max(0, mode.refreshRate.rounded())),
            scale: Float(pixelWidth) / Float(width),
            hidpi: pixelWidth == width * 2 && pixelHeight == height * 2
        )
    }

    private static func displayName(_ displayID: CGDirectDisplayID) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
        }) {
            return screen.localizedName
        }
        return "Display \(displayID)"
    }

    private static func presetRank(_ width: UInt32, _ height: UInt32) -> Int {
        switch (width, height) {
        case (1920, 1080): return 0
        case (2560, 1440): return 1
        case (3840, 2160): return 2
        default: return 3
        }
    }
}
