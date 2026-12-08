import AppKit
import CoreGraphics
import Foundation

/// Host 本地隐私屏：在当前显示器上驻留黑色无边框窗口，遮挡本机画面。
///
/// - 单窗口远控：黑色窗口只需覆盖目标窗口所在显示器；`SCContentFilter(desktopIndependentWindow:)`
///   不会把该窗口合成进目标应用窗口画面。
/// - 全桌面远控：把 `overlayWindowIDs` 交给 `ScreenCaptureEngine.setPrivacyExcludedWindowIDs(_:)`，
///   让 `SCContentFilter(display:excludingWindows:)` 排除黑窗。
///
/// 隐私屏不直接处理输入；建议与 `LocalInputBlocker` 一起使用，并把两者的
/// `onEmergencyExit` 接到同一个关闭回调。
@MainActor
final class PrivacyScreenController {
    static let shared = PrivacyScreenController()

    private var windows: [NSWindow] = []
    private(set) var isVisible = false
    private(set) var overlayWindowIDs: Set<CGWindowID> = []

    private init() {}

    @discardableResult
    static func show(on screens: [NSScreen]) -> Set<CGWindowID> {
        shared.show(on: screens)
    }

    static func hide() {
        shared.hide()
    }

    @discardableResult
    func show(on screens: [NSScreen]) -> Set<CGWindowID> {
        hide()
        let targets = screens.isEmpty ? NSScreen.screens : screens
        guard !targets.isEmpty else { return [] }

        for screen in targets {
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.hasShadow = false
            window.isOpaque = true
            window.backgroundColor = .black
            window.level = .screenSaver
            window.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle,
            ]
            window.ignoresMouseEvents = true
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true

            let shieldView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            shieldView.wantsLayer = true
            shieldView.layer?.backgroundColor = NSColor.black.cgColor
            window.contentView = shieldView
            window.orderFrontRegardless()
            windows.append(window)
        }

        overlayWindowIDs = Set(windows.compactMap { window in
            guard window.windowNumber > 0 else { return nil }
            return CGWindowID(window.windowNumber)
        })
        isVisible = true
        return overlayWindowIDs
    }

    /// 全桌面模式使用：只覆盖当前被远控的显示器。
    @discardableResult
    func showForFullDesktop(displayID: CGDirectDisplayID) -> Set<CGWindowID> {
        let screen = NSScreen.screens.first { Self.displayID(of: $0) == displayID }
            ?? NSScreen.main
        return show(on: screen.map { [$0] } ?? [])
    }

    /// 单窗口模式使用：覆盖目标窗口实际所在的显示器。
    @discardableResult
    func showForWindow(frame: CGRect) -> Set<CGWindowID> {
        let screens = NSScreen.screens.filter { $0.frame.intersects(frame) }
        if !screens.isEmpty {
            return show(on: screens)
        }
        return show(on: NSScreen.main.map { [$0] } ?? [])
    }

    func hide() {
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        overlayWindowIDs.removeAll()
        isVisible = false
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
