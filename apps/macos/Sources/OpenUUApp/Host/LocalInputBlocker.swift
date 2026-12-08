import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 屏蔽 Host 本机硬件输入，同时放行输入注入器创建的 CGEvent。
///
/// `InputInjector` 创建的事件使用 nil source（`eventSourceStateID == 0`），
/// 真实键盘/鼠标事件来自 HID 系统事件源（`eventSourceStateID == 1`）。
/// 因此本地输入被拦截，而远端注入事件继续落入目标应用。
@MainActor
final class LocalInputBlocker {
    static let shared = LocalInputBlocker()

    private let state = LocalInputTapState()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private(set) var isBlocking = false

    /// 本机用户连续按三次 Escape 后触发；调用方应同时关闭隐私屏。
    var onEmergencyExit: (() -> Void)?

    private init() {
        state.onEmergency = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stop()
                self.onEmergencyExit?()
            }
        }
    }

    @discardableResult
    static func start() -> Bool {
        shared.start()
    }

    static func stop() {
        shared.stop()
    }

    @discardableResult
    func start() -> Bool {
        guard !isBlocking else { return true }
        guard AXIsProcessTrusted() else { return false }

        state.setBlocking(true)
        let mask = Self.eventMask
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: localInputTapCallback,
            userInfo: Unmanaged.passUnretained(state).toOpaque()
        ) else {
            state.setBlocking(false)
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            state.setBlocking(false)
            return false
        }

        self.tap = tap
        self.runLoopSource = source
        state.setTapPort(tap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isBlocking = true
        return true
    }

    func stop() {
        guard isBlocking || tap != nil || runLoopSource != nil else { return }
        isBlocking = false
        state.setBlocking(false)
        state.setTapPort(nil)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        tap = nil
    }

    private static var eventMask: CGEventMask {
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel, .tabletPointer, .tabletProximity,
        ]
        return types.reduce(CGEventMask(0)) { mask, type in
            mask | (CGEventMask(1) << CGEventMask(type.rawValue))
        }
    }
}

private enum LocalInputTapDecision {
    case pass
    case block
    case emergency
}

private final class LocalInputTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var blocking = false
    private var tapPort: CFMachPort?
    private var escapeCount = 0
    private var lastEscapeAt: TimeInterval = 0
    var onEmergency: (@Sendable () -> Void)?

    func setBlocking(_ value: Bool) {
        lock.lock()
        blocking = value
        if !value {
            escapeCount = 0
        }
        lock.unlock()
    }

    func setTapPort(_ port: CFMachPort?) {
        lock.lock()
        tapPort = port
        lock.unlock()
    }

    func reEnableTap() {
        lock.lock()
        let port = tapPort
        lock.unlock()
        if let port {
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    func decision(for type: CGEventType, event: CGEvent) -> LocalInputTapDecision {
        lock.lock()
        guard blocking else {
            lock.unlock()
            return .pass
        }

        let sourceState = event.getIntegerValueField(.eventSourceStateID)
        guard sourceState == Int64(CGEventSourceStateID.hidSystemState.rawValue) else {
            // 远端注入事件（以及其它合成事件）放行。
            lock.unlock()
            return .pass
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyDown && keyCode == 53 /* Escape */ {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastEscapeAt <= 2.0 {
                escapeCount += 1
            } else {
                escapeCount = 1
            }
            lastEscapeAt = now
            if escapeCount >= 3 {
                blocking = false
                escapeCount = 0
                let emergency = onEmergency
                lock.unlock()
                emergency?()
                return .emergency
            }
            lock.unlock()
            return .pass
        }

        // 放行抬键/抬鼠标和修饰键变化，避免屏蔽生效或解除时留下卡住的按键状态。
        switch type {
        case .keyUp, .flagsChanged, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            lock.unlock()
            return .pass
        default:
            lock.unlock()
            return .block
        }
    }
}

private func localInputTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let state = Unmanaged<LocalInputTapState>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        state.reEnableTap()
        return nil
    }

    switch state.decision(for: type, event: event) {
    case .pass, .emergency:
        return Unmanaged.passUnretained(event)
    case .block:
        return nil
    }
}
