import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Dedicated `NSWindow` subclass for remote proxy windows so `MainPanelCoordinator` can cleanly distinguish
/// remote app windows from OpenUU's own main control panel window during Dock clicks and app activation.
final class RemoteProxyNSWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            MainPanelCoordinator.shared.markRemoteWindowFocusRequested()
        default:
            break
        }
        super.sendEvent(event)
    }
}

@MainActor
private final class ProxyOverlayView: NSView {
    let windowID: UInt32
    private let bridge: any ProxyInputSink
    private let renderer: VideoDisplayRenderer
    private(set) var remoteLogicalSize: CGSize
    private(set) var relX: CGFloat
    private(set) var relY: CGFloat
    private(set) var isOverlayPreview: Bool
    private var activeButtons: Set<UInt32> = []
    private var lastRemotePoint: (x: Float, y: Float) = (0, 0)
    private var trackingArea: NSTrackingArea?
    var inputEnabled = true {
        didSet {
            if inputEnabled != oldValue {
                if !inputEnabled { releaseInput() }
                rebuildTrackingArea()
            }
        }
    }

    init(windowID: UInt32, bridge: any ProxyInputSink, renderer: VideoDisplayRenderer,
         spec: ParentToProxyWindowSpec) {
        self.windowID = windowID
        self.bridge = bridge
        self.renderer = renderer
        self.remoteLogicalSize = CGSize(width: max(1, CGFloat(spec.width)),
                                        height: max(1, CGFloat(spec.height)))
        self.relX = CGFloat(spec.relX)
        self.relY = CGFloat(spec.relY)
        self.isOverlayPreview = spec.isOverlayPreview
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        renderer.configureOnMainActor()
        layer?.addSublayer(renderer.displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateSpec(_ spec: ParentToProxyWindowSpec) {
        relX = CGFloat(spec.relX)
        relY = CGFloat(spec.relY)
        remoteLogicalSize = CGSize(width: max(1, CGFloat(spec.width)),
                                   height: max(1, CGFloat(spec.height)))
        if isOverlayPreview != spec.isOverlayPreview {
            if spec.isOverlayPreview { releaseInput() }
            isOverlayPreview = spec.isOverlayPreview
            rebuildTrackingArea()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        rebuildTrackingArea()
    }

    private func rebuildTrackingArea() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard inputEnabled, !isOverlayPreview, !isHidden else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? 1
        renderer.displayLayer.contentsScale = scale
        renderer.displayLayer.frame = bounds
        renderer.setEnhancementViewport(CGSize(width: bounds.width * scale, height: bounds.height * scale))
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard inputEnabled, !isOverlayPreview else { return nil }
        return super.hitTest(point)
    }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func modifierMask(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.shift) { mask |= 1 }
        if flags.contains(.control) { mask |= 2 }
        if flags.contains(.option) { mask |= 4 }
        if flags.contains(.command) { mask |= 8 }
        return mask
    }

    private func remotePoint(from event: NSEvent) -> (Float, Float) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return (0, 0) }
        let nx = min(max(local.x / bounds.width, 0), 1)
        let ny = min(max((bounds.maxY - local.y) / bounds.height, 0), 1)
        return (Float(nx * remoteLogicalSize.width), Float(ny * remoteLogicalSize.height))
    }

    private func sendMouse(_ event: NSEvent, type: UInt8, button: UInt32) {
        let point = remotePoint(from: event)
        lastRemotePoint = point
        bridge.sendMouse(windowID: windowID, x: point.0, y: point.1, type: type,
                         button: button, clickCount: UInt32(event.clickCount),
                         modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseMoved(with event: NSEvent) {
        guard inputEnabled, !isOverlayPreview else { return }
        sendMouse(event, type: 0, button: 0)
    }

    override func mouseExited(with event: NSEvent) {
        guard inputEnabled, !isOverlayPreview, activeButtons.isEmpty else { return }
        bridge.sendMouse(windowID: windowID, x: lastRemotePoint.x, y: lastRemotePoint.y,
                         type: 4, modifiers: 0)
    }

    override func mouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        activeButtons.insert(0)
        sendMouse(event, type: 1, button: 0)
    }

    override func mouseUp(with event: NSEvent) {
        guard activeButtons.remove(0) != nil else { return }
        sendMouse(event, type: 2, button: 0)
    }

    override func mouseDragged(with event: NSEvent) {
        guard activeButtons.contains(0) else { return }
        sendMouse(event, type: 3, button: 0)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        activeButtons.insert(1)
        sendMouse(event, type: 1, button: 1)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard activeButtons.remove(1) != nil else { return }
        sendMouse(event, type: 2, button: 1)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard activeButtons.contains(1) else { return }
        sendMouse(event, type: 3, button: 1)
    }

    override func otherMouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        activeButtons.insert(2)
        sendMouse(event, type: 1, button: 2)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard activeButtons.remove(2) != nil else { return }
        sendMouse(event, type: 2, button: 2)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard activeButtons.contains(2) else { return }
        sendMouse(event, type: 3, button: 2)
    }

    override func scrollWheel(with event: NSEvent) {
        guard inputEnabled, !isOverlayPreview else { return }
        let point = remotePoint(from: event)
        bridge.sendScroll(windowID: windowID, x: point.0, y: point.1,
                          deltaX: Float(event.scrollingDeltaX),
                          deltaY: Float(event.scrollingDeltaY),
                          isContinuous: event.hasPreciseScrollingDeltas,
                          modifiers: modifierMask(event.modifierFlags))
    }

    func releaseInput() {
        for button in activeButtons {
            bridge.sendMouse(windowID: windowID, x: lastRemotePoint.x, y: lastRemotePoint.y,
                             type: 2, button: button, clickCount: 1, modifiers: 0)
        }
        activeButtons.removeAll()
        if !isOverlayPreview {
            bridge.sendMouse(windowID: windowID, x: lastRemotePoint.x, y: lastRemotePoint.y, type: 4, modifiers: 0)
        }
    }
}

/// Native macOS proxy window that renders the remote app like a local Coherence window,
/// forwarding mouse/scroll/keyboard events and supporting native local Chinese IME input.
@MainActor
final class ProxyWindowController: NSWindowController, NSWindowDelegate {
    private static let minimumInitialContentSize = NSSize(width: 320, height: 240)
    let renderer: VideoDisplayRenderer
    private let bridge: any ProxyInputSink
    private let interactiveView: ProxyInteractiveView
    private var currentWindowID: UInt32 = 0
    private var hasAutoSized = false
    private(set) var isFloatingPopover = false
    private(set) var isOverlayPreview = false
    var remoteLogicalSize: CGSize { interactiveView.remoteLogicalSize }
    var remoteContentFrame: CGRect {
        guard let window else { return .zero }
        return window.convertToScreen(interactiveView.convert(interactiveView.remoteVideoRect, to: nil))
    }
    var usesRemoteWindowSize: Bool { interactiveView.usesRemoteWindowSize }
    var overlayWindowIDs: Set<UInt32> { interactiveView.overlayWindowIDs }

    func upsertOverlay(windowID: UInt32, renderer: VideoDisplayRenderer, spec: ParentToProxyWindowSpec) {
        interactiveView.upsertOverlay(windowID: windowID, renderer: renderer, spec: spec)
    }

    func removeOverlay(windowID: UInt32) {
        interactiveView.removeOverlay(windowID: windowID)
    }

    func refreshOverlayPlacement() {
        interactiveView.needsLayout = true
    }

    func restoreScalePreference(key: String, defaults: UserDefaults? = nil) {
        interactiveView.restoreScalePreference(key: key, defaults: defaults)
    }
    func updateTextCaret(_ rect: CGRect?) { interactiveView.updateTextCaret(rect) }
    private var popoverPlacement: (parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize, scale: CGSize)?
    var onWindowClosedByUser: ((UInt32) -> Void)?
    var onWindowMovedByUser: (() -> Void)?
    var onFirstNormalWindowShown: ((UInt32) -> Void)?
    var onToggleAudioMute: (() -> Void)? {
        get { interactiveView.onToggleAudioMute }
        set { interactiveView.onToggleAudioMute = newValue }
    }
    var onDisplayControl: ((ProxyToParentControl) -> Void)? {
        get { interactiveView.onDisplayControl }
        set { interactiveView.onDisplayControl = newValue }
    }
    var onBeforePasteShortcut: (() -> Void)? {
        get { interactiveView.onBeforePasteShortcut }
        set { interactiveView.onBeforePasteShortcut = newValue }
    }
    private var isClosingProgrammatically = false
    private var isLiveResizing = false
    private var isApplyingProgrammaticFrame = false
    private var lastRemoteResizeSentAt: CFAbsoluteTime = 0
    private var resizeStartContentSize: NSSize?
    private var lastSentRemoteResizeSize: NSSize?
    private var lastUserResizeEndedAt: CFAbsoluteTime = 0
    private var settleAspectTask: Task<Void, Never>?

    init(
        bridge: any ProxyInputSink,
        renderer: VideoDisplayRenderer = VideoDisplayRenderer(),
        title: String = "OpenUU Remote App",
        origin: NSPoint = NSPoint(x: 200, y: 200),
        onDebugLog: ((String) -> Void)? = nil
    ) {
        self.bridge = bridge
        self.renderer = renderer
        self.interactiveView = ProxyInteractiveView(bridge: bridge, renderer: renderer, onDebugLog: onDebugLog)

        let window = RemoteProxyNSWindow(
            contentRect: NSRect(x: origin.x, y: origin.y, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = interactiveView
        window.initialFirstResponder = interactiveView
        super.init(window: window)
        window.delegate = self
        window.makeFirstResponder(interactiveView)
        interactiveView.updateTitle(title)
    }

    func updateWindowTitle(_ title: String) {
        window?.title = title
        interactiveView.updateTitle(title)
    }

    func refreshLocalizedStrings() {
        interactiveView.refreshLocalizedStrings()
    }

    func identifyRemoteWindowIfNeeded(_ windowID: UInt32) {
        guard MultiWindowCaptureManager.isDesktopWindowID(windowID),
              currentWindowID == 0 || currentWindowID == windowID else { return }
        currentWindowID = windowID
        interactiveView.remoteWindowID = windowID
    }

    func closeProgrammatically() {
        isClosingProgrammatically = true
        interactiveView.removeAllOverlays()
        interactiveView.stopSessionRecording()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        interactiveView.removeAllOverlays()
        interactiveView.releaseRemoteInput()
        interactiveView.cancelZoomResizeFallback()
        interactiveView.stopSessionRecording()
        if !isClosingProgrammatically, currentWindowID != 0 {
            onWindowClosedByUser?(currentWindowID)
        }
    }

    func windowDidMove(_ notification: Notification) {
        interactiveView.inputContext?.invalidateCharacterCoordinates()
        if !isFloatingPopover {
            onWindowMovedByUser?()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        interactiveView.unmarkText()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        interactiveView.needsLayout = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        interactiveView.needsLayout = true
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard !isFloatingPopover, !isApplyingProgrammaticFrame,
              !interactiveView.scalesVideoToFit || interactiveView.canResizeRemoteWindow else { return }
        interactiveView.cancelZoomResizeFallback()
        isLiveResizing = true
        resizeStartContentSize = window?.contentView?.bounds.size
        lastSentRemoteResizeSize = nil
        settleAspectTask?.cancel()
        settleAspectTask = nil
    }

    func windowDidResize(_ notification: Notification) {
        if !isFloatingPopover { onWindowMovedByUser?() }
        guard !isFloatingPopover, isLiveResizing, !isApplyingProgrammaticFrame,
              let win = window, currentWindowID != 0,
              !MultiWindowCaptureManager.isDesktopWindowID(currentWindowID) else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRemoteResizeSentAt < 0.075 {
            return
        }
        lastRemoteResizeSentAt = now
        guard let size = win.contentView?.bounds.size else { return }
        if size != resizeStartContentSize || lastSentRemoteResizeSize != nil {
            sendLiveRemoteResize(for: size)
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isFloatingPopover, isLiveResizing, let win = window, currentWindowID != 0 else { return }
        isLiveResizing = false
        lastUserResizeEndedAt = CFAbsoluteTimeGetCurrent()
        let isFullDesktop = MultiWindowCaptureManager.isDesktopWindowID(currentWindowID)
        if !isFullDesktop {
            let finalSize = win.contentView?.bounds.size ?? resizeStartContentSize
            if let finalSize, finalSize != resizeStartContentSize || lastSentRemoteResizeSize != nil {
                sendLiveRemoteResize(for: finalSize)
                interactiveView.finishLiveRemoteResize()
            }
            resizeStartContentSize = nil
            return
        }

        // Full desktop has no host window to resize: snap local preview to the remote aspect ratio.
        settleAspectTask?.cancel()
        settleAspectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard let self, !Task.isCancelled, !self.isLiveResizing,
                  !self.interactiveView.scalesVideoToFit, let win = self.window else { return }
            let remote = self.interactiveView.remoteLogicalSize
            guard remote.width > 10, remote.height > 10 else { return }
            let local = win.contentLayoutRect.size
            // If Host resized to match our dragged size (within 6pt), we are crisp 1:1 — nothing to adjust.
            if abs(local.width - remote.width) <= 6 && abs(local.height - remote.height) <= 6 {
                return
            }
            let remoteAspect = remote.width / remote.height
            let localAspect = local.width / max(1, local.height)
            guard abs(localAspect - remoteAspect) > 0.015 else { return }

            // Preserve width (or fit height to screen) and keep the top-left anchor stable.
            var fittedW = local.width
            var fittedH = round(fittedW / remoteAspect)
            if let visible = (win.screen ?? NSScreen.main)?.visibleFrame {
                let maxH = max(200, visible.height - 20)
                if fittedH > maxH {
                    fittedH = maxH
                    fittedW = round(fittedH * remoteAspect)
                }
            }
            let topY = win.frame.maxY
            let newFrame = NSRect(x: win.frame.minX, y: topY - fittedH, width: fittedW, height: fittedH)
            self.isApplyingProgrammaticFrame = true
            win.setFrame(newFrame, display: true, animate: true)
            self.isApplyingProgrammaticFrame = false
        }
    }

    private func sendLiveRemoteResize(for localSize: CGSize) {
        guard interactiveView.canResizeRemoteWindow else { return }
        let size = interactiveView.remoteWindowSize(for: localSize)
        guard size != lastSentRemoteResizeSize else { return }
        lastSentRemoteResizeSize = size
        bridge.sendResizeWindow(windowID: currentWindowID, width: Float(size.width), height: Float(size.height))
    }

    func configureFloatingPopover(isFloating: Bool, isOverlayPreview: Bool) {
        self.isFloatingPopover = isFloating
        self.isOverlayPreview = isOverlayPreview
        interactiveView.isFloatingPopover = isFloating
        guard let win = window else { return }
        win.hidesOnDeactivate = isFloating
        if isFloating {
            // Secondary hover preview popovers (e.g. WeChat sticker hover preview above the emoji picker)
            // sit at `.popUpMenu` level (above `.floating`) and ignore local mouse events so hovering inside
            // the emoji picker underneath is never interrupted.
            win.level = isOverlayPreview ? .popUpMenu : .floating
            win.ignoresMouseEvents = isOverlayPreview
        } else {
            win.level = .normal
            win.ignoresMouseEvents = false
        }
    }

    private static func clampedPopoverFrame(
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        parentFrame: NSRect,
        fallbackScreen: NSScreen?
    ) -> NSRect {
        let anchorCenter = NSPoint(x: parentFrame.midX, y: parentFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorCenter) })
            ?? fallbackScreen
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            return NSRect(x: x, y: y, width: width, height: height)
        }
        let w = min(width, max(50, visible.width - 12))
        let h = min(height, max(50, visible.height - 12))
        let cx = min(max(x, visible.minX + 6), max(visible.minX + 6, visible.maxX - w - 6))
        let cy = min(max(y, visible.minY + 6), max(visible.minY + 6, visible.maxY - h - 6))
        return NSRect(x: cx, y: cy, width: w, height: h)
    }

    func updatePopoverPlacement(parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize,
                                scale: CGSize = CGSize(width: 1, height: 1)) {
        popoverPlacement = (parentFrame, relX, relY, fallbackSize, scale)
        guard isFloatingPopover, let win = window else { return }
        let targetW = (hasAutoSized ? interactiveView.remoteLogicalSize.width : max(1, fallbackSize.width)) * scale.width
        let targetH = (hasAutoSized ? interactiveView.remoteLogicalSize.height : max(1, fallbackSize.height)) * scale.height
        let x = parentFrame.minX + relX
        let y = parentFrame.maxY - relY - targetH
        let newFrame = Self.clampedPopoverFrame(
            x: x,
            y: y,
            width: targetW,
            height: targetH,
            parentFrame: parentFrame,
            fallbackScreen: win.screen
        )
        if abs(win.frame.minX - newFrame.minX) > 0.5 ||
           abs(win.frame.minY - newFrame.minY) > 0.5 ||
           abs(win.frame.width - newFrame.width) > 0.5 ||
           abs(win.frame.height - newFrame.height) > 0.5 {
            win.setFrame(newFrame, display: true)
        }
        if isOverlayPreview {
            win.orderFront(nil)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func syncRemoteFrameSize(windowID: UInt32, width: UInt16, height: UInt16) {
        currentWindowID = windowID
        interactiveView.remoteWindowID = windowID
        let minimum: CGFloat = isFloatingPopover ? 1 : 50
        let logicalW = max(minimum, CGFloat(width) / 2.0)
        let logicalH = max(minimum, CGFloat(height) / 2.0)
        let sizeChanged = abs(interactiveView.remoteLogicalSize.width - logicalW) > 2 ||
                          abs(interactiveView.remoteLogicalSize.height - logicalH) > 2
        interactiveView.remoteLogicalSize = CGSize(width: logicalW, height: logicalH)
        guard window?.styleMask.contains(.fullScreen) != true else { return }

        let followsHostSize = !interactiveView.scalesVideoToFit &&
            (isFloatingPopover || MultiWindowCaptureManager.isDesktopWindowID(windowID))
        let recentlyResizedByUser = isLiveResizing || (CFAbsoluteTimeGetCurrent() - lastUserResizeEndedAt < 0.7)
        if (!hasAutoSized || (followsHostSize && sizeChanged && !recentlyResizedByUser)), let win = window {
            let wasFirstAutoSize = !hasAutoSized
            hasAutoSized = true
            var targetW = logicalW * (isFloatingPopover ? 1 : interactiveView.initialWindowScale)
            var targetH = logicalH * (isFloatingPopover ? 1 : interactiveView.initialWindowScale)
            isApplyingProgrammaticFrame = true
            if isFloatingPopover, let placement = popoverPlacement {
                updatePopoverPlacement(
                    parentFrame: placement.parentFrame,
                    relX: placement.relX, relY: placement.relY, fallbackSize: placement.fallbackSize,
                    scale: placement.scale
                )
            } else if let visible = (win.screen ?? NSScreen.main)?.visibleFrame {
                let maxW = max(320, visible.width - 40)
                let maxH = max(240, visible.height - 40)
                if targetW > maxW || targetH > maxH {
                    let scale = min(maxW / targetW, maxH / targetH)
                    targetW = floor(targetW * scale)
                    targetH = floor(targetH * scale)
                }
                if !followsHostSize {
                    targetW = max(targetW, Self.minimumInitialContentSize.width)
                    targetH = max(targetH, Self.minimumInitialContentSize.height)
                }
                let clampedX = min(max(win.frame.origin.x, visible.minX + 16), visible.maxX - targetW - 16)
                let clampedY = min(max(win.frame.origin.y, visible.minY + 16), visible.maxY - targetH - 16)
                win.setFrame(NSRect(x: clampedX, y: clampedY, width: targetW, height: targetH), display: true)
            } else {
                win.setContentSize(NSSize(width: targetW, height: targetH))
            }
            isApplyingProgrammaticFrame = false
            if isOverlayPreview {
                if NSApp.isActive {
                    win.orderFront(nil)
                }
            } else if wasFirstAutoSize && !isFloatingPopover {
                MainPanelCoordinator.shared.markRemoteWindowFocusRequested()
                if let onFirstNormalWindowShown {
                    onFirstNormalWindowShown(windowID)
                } else if #available(macOS 14.0, *) {
                    NSApp.activate()
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                }
                win.makeKeyAndOrderFront(nil)
                if win.firstResponder !== interactiveView {
                    win.makeFirstResponder(interactiveView)
                }
            } else if NSApp.isActive {
                win.makeKeyAndOrderFront(nil)
                if win.firstResponder !== interactiveView {
                    win.makeFirstResponder(interactiveView)
                }
            }
        }
    }

    func presentFrame(_ packet: EncodedVideoPacket) {
        syncRemoteFrameSize(windowID: packet.windowID, width: packet.width, height: packet.height)
        renderer.enqueue(packet: packet)
    }

    func applyCursor(kind: String) {
        interactiveView.applyRemoteCursor(kind: kind)
    }

    func setDebugHUDVisible(_ visible: Bool) {
        interactiveView.setDebugHUDVisible(visible)
    }

    func setDebugHUDPosition(_ position: VideoHUDPosition) {
        interactiveView.debugHUDPosition = position
    }

    func setVideoPreferences(_ quality: ClientStreamQuality, prefersChroma444: Bool) {
        interactiveView.streamQuality = quality
        interactiveView.prefersChroma444 = prefersChroma444
    }

    func setAudioMuted(_ muted: Bool) {
        interactiveView.setAudioMuted(muted)
    }

    func setClipboardSyncEnabled(_ enabled: Bool) {
        interactiveView.setClipboardSyncEnabled(enabled)
    }

    func setDisplayTopology(_ topology: HostDisplayTopology?) {
        interactiveView.displayTopology = topology
    }

    func setPreferredCodec(_ codec: UInt32) {
        interactiveView.preferredCodec = codec
    }

    func setDesktopActions(_ capabilities: UInt32, state: UInt32) {
        interactiveView.desktopCapabilities = capabilities
        interactiveView.desktopActionState = state
    }

    func deliverDragOutItems(_ items: [DragOutItemDescriptor]) -> Bool {
        interactiveView.deliverDragOutItems(items)
    }
}

@MainActor
final class ProxyInteractiveView: NSView, @preconcurrency NSTextInputClient, NSDraggingSource {
    private let bridge: any ProxyInputSink
    private let renderer: VideoDisplayRenderer
    private let onDebugLog: ((String) -> Void)?
    var onBeforePasteShortcut: (() -> Void)?
    var onToggleAudioMute: (() -> Void)?
    var onDisplayControl: ((ProxyToParentControl) -> Void)?
    var streamQuality: ClientStreamQuality = .auto
    var prefersChroma444 = false
    var displayTopology: HostDisplayTopology?
    var preferredCodec: UInt32 = 0
    var desktopCapabilities: UInt32 = 0
    var desktopActionState: UInt32 = 0
    private enum VideoScaleMode: String {
        case original
        case fit
        case custom
    }
    private enum ToolbarPlacement: CaseIterable {
        case top
        case bottom
        case left
        case right
    }
    private enum CommonShortcut: CaseIterable {
        case copy
        case paste
        case cut
        case selectAll
        case undo
        case redo
        case closeWindow
        case tabSwitcher
        case spotlight
        case escape

        var title: String {
            switch self {
            case .copy: return "⌘C"
            case .paste: return "⌘V"
            case .cut: return "⌘X"
            case .selectAll: return "⌘A"
            case .undo: return "⌘Z"
            case .redo: return "⇧⌘Z"
            case .closeWindow: return "⌘W"
            case .tabSwitcher: return "⌘Tab"
            case .spotlight: return "⌘Space"
            case .escape: return "Esc"
            }
        }

        var keyCode: UInt32 {
            switch self {
            case .copy: return 8
            case .paste: return 9
            case .cut: return 7
            case .selectAll: return 0
            case .undo, .redo: return 6
            case .closeWindow: return 13
            case .tabSwitcher: return 48
            case .spotlight: return 49
            case .escape: return 53
            }
        }

        var modifiers: UInt32 {
            switch self {
            case .redo: return 8 | 1
            case .escape: return 0
            default: return 8
            }
        }
    }

    private var videoScaleMode: VideoScaleMode = .original
    private var customVideoScale: CGFloat = 1.0
    private var scalePreferenceKey: String?
    private var scaleDefaults: UserDefaults?
    var initialWindowScale: CGFloat { videoScaleMode == .custom ? customVideoScale : 1 }

    func restoreScalePreference(key: String, defaults: UserDefaults? = nil) {
        guard scalePreferenceKey != key else { return }
        scalePreferenceKey = key
        scaleDefaults = defaults ?? UserDefaults(suiteName: "ren.onekb.openuu.window-preferences")
        guard let saved = scaleDefaults?.dictionary(forKey: key),
              let rawMode = saved["mode"] as? String, let mode = VideoScaleMode(rawValue: rawMode),
              let scale = saved["scale"] as? Double, scale.isFinite, (0.25...4).contains(scale) else { return }
        videoScaleMode = mode
        customVideoScale = CGFloat(scale)
        needsLayout = true
        if mode == .custom, usesRemoteWindowSize { adjustLocalWindowToRemote(animated: false) }
    }

    private func saveScalePreference() {
        guard let scalePreferenceKey else { return }
        scaleDefaults?.set(["mode": videoScaleMode.rawValue, "scale": Double(customVideoScale)], forKey: scalePreferenceKey)
    }
    private var zoomResizeFallback: Task<Void, Never>?
    private var toolbarPlacement: ToolbarPlacement = .top
    private(set) var isViewOnly = false
    private var clipboardSyncEnabled = true
    private var reverseScrollWheel = false
    private var swapMouseButtons = false
    private var isToolbarPinned = false
    private var isDisplayMenuOpen = false
    var remoteWindowID: UInt32 = 0 {
        didSet {
            hoverBar.setFullDesktopMode(MultiWindowCaptureManager.isDesktopWindowID(remoteWindowID))
            if remoteWindowID != oldValue { needsLayout = true }
        }
    }
    var remoteLogicalSize: CGSize = CGSize(width: 960, height: 680) {
        didSet {
            if remoteLogicalSize != oldValue { needsLayout = true }
        }
    }
    var usesRemoteWindowSize: Bool {
        !isFloatingPopover && remoteWindowID != 0 &&
            !MultiWindowCaptureManager.isDesktopWindowID(remoteWindowID)
    }
    var scalesVideoToFit: Bool {
        videoScaleMode != .original || window?.styleMask.contains(.fullScreen) == true
    }
    var canResizeRemoteWindow: Bool {
        usesRemoteWindowSize && !isViewOnly && videoScaleMode != .fit && window?.styleMask.contains(.fullScreen) != true
    }
    private var singleWindowScale: CGFloat { videoScaleMode == .custom ? customVideoScale : 1 }

    func remoteWindowSize(for localSize: CGSize) -> CGSize {
        CGSize(width: (localSize.width / singleWindowScale).rounded(),
               height: (localSize.height / singleWindowScale).rounded())
    }

    fileprivate var remoteVideoRect: CGRect {
        if window?.styleMask.contains(.fullScreen) == true {
            return AVMakeRect(aspectRatio: remoteLogicalSize, insideRect: bounds)
        }
        if usesRemoteWindowSize && (videoScaleMode == .custom || zoomResizeFallback != nil) { return bounds }
        switch videoScaleMode {
        case .original:
            guard usesRemoteWindowSize else { return bounds }
            return CGRect(x: bounds.minX, y: bounds.maxY - remoteLogicalSize.height,
                          width: remoteLogicalSize.width, height: remoteLogicalSize.height)
        case .fit:
            return AVMakeRect(aspectRatio: remoteLogicalSize, insideRect: bounds)
        case .custom:
            let width = max(1, remoteLogicalSize.width * customVideoScale)
            let height = max(1, remoteLogicalSize.height * customVideoScale)
            return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                          width: width, height: height)
        }
    }
    var isFloatingPopover: Bool = false {
        didSet {
            if isFloatingPopover != oldValue { needsLayout = true }
            if isFloatingPopover {
                setHoverBarVisible(false)
                debugHUD.isHidden = true
            } else {
                debugHUD.isHidden = !isDebugHUDEnabled
            }
        }
    }
    private let markedTextLayer = CATextLayer()
    private var markedTextStorage = NSAttributedString() {
        didSet { layoutMarkedText() }
    }
    private var remoteTextCaret: CGRect?

    func updateTextCaret(_ rect: CGRect?) {
        if let rect, rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
           rect.width >= 0, rect.height > 0,
           rect.width <= remoteLogicalSize.width + 2, rect.height <= remoteLogicalSize.height + 2,
           rect.minX >= -2, rect.minY >= -2,
           rect.minX <= remoteLogicalSize.width + 2, rect.minY <= remoteLogicalSize.height + 2 {
            remoteTextCaret = rect
        } else { remoteTextCaret = nil }
        layoutMarkedText()
        inputContext?.invalidateCharacterCoordinates()
    }
    private var currentRemoteCursor: NSCursor = .arrow
    private var isMouseInside = false
    private var trackingArea: NSTrackingArea?
    private let hoverBar = HoverTitlebarView()
    private let debugHUD = DebugStatsHUDView()
    private let dropOverlay = FileDropOverlayView()
    private var isDebugHUDEnabled = false
    var debugHUDPosition: VideoHUDPosition = .bottomLeft {
        didSet { needsLayout = true }
    }
    private var lastTelemetry: VideoStreamTelemetry?
    private var hudIdleTimer: Timer?
    private var isHoverBarVisible = false
    private var lastHoverSentAt: CFAbsoluteTime = 0
    private var pendingDragOutItems: [DragOutItemDescriptor] = []
    private var activeDraggedOutBlobIDs: [String] = []
    private var lastDragEvent: NSEvent?
    private var lastClickWindowPoint: NSPoint?
    private var isLocalLeftMouseDown = false
    private var didStartLocalDragOut = false
    private var activeRemoteButtons: Set<UInt32> = []
    private var activeRemoteKeys: [UInt32: UInt32] = [:]
    private var lastRemotePoint: (x: Float, y: Float) = (0, 0)
    private var overlayViews: [UInt32: ProxyOverlayView] = [:]
    var overlayWindowIDs: Set<UInt32> { Set(overlayViews.keys) }
    private var sessionRecorder: SessionRecorder?
    private var recordingSampleTimer: Timer?
    private var isSamplingRecordingFrame = false
    private(set) var isRecording = false

    init(bridge: any ProxyInputSink, renderer: VideoDisplayRenderer, onDebugLog: ((String) -> Void)? = nil) {
        self.bridge = bridge
        self.renderer = renderer
        self.onDebugLog = onDebugLog
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        renderer.configureOnMainActor()
        layer?.addSublayer(renderer.displayLayer)

        debugHUD.isHidden = true
        addSubview(debugHUD)

        markedTextLayer.isHidden = true
        markedTextLayer.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.96).cgColor
        markedTextLayer.cornerRadius = 4
        markedTextLayer.alignmentMode = .center
        markedTextLayer.truncationMode = .end
        markedTextLayer.zPosition = 1
        layer?.addSublayer(markedTextLayer)

        dropOverlay.isHidden = true
        addSubview(dropOverlay)
        registerForDraggedTypes([.fileURL])

        renderer.onTelemetryUpdated = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastTelemetry = snapshot
                if self.isDebugHUDEnabled && !self.isFloatingPopover {
                    self.debugHUD.update(with: snapshot, status: self.renderer.frameStatus)
                }
            }
        }

        hoverBar.alphaValue = 0
        hoverBar.isHidden = true
        hoverBar.onCloseClicked = { [weak self] in
            self?.window?.close()
        }
        hoverBar.onCloseRemoteClicked = { [weak self] in
            guard let self, !self.isViewOnly, self.remoteWindowID != 0,
                  !MultiWindowCaptureManager.isDesktopWindowID(self.remoteWindowID) else { return }
            // Bit 256 (`0x100`) marks an explicit "Close THIS Window" button click (backward-compatible with `8` = Cmd).
            self.bridge.sendKey(windowID: self.remoteWindowID, keyCode: 13 /* W */, isDown: true, isRepeat: false, modifiers: 8 | 256)
            self.bridge.sendKey(windowID: self.remoteWindowID, keyCode: 13 /* W */, isDown: false, isRepeat: false, modifiers: 8 | 256)
        }
        hoverBar.onMuteClicked = { [weak self] in
            self?.onToggleAudioMute?()
        }
        hoverBar.onDisplayClicked = { [weak self] button in self?.showDisplayMenu(from: button) }
        addSubview(hoverBar)
    }

    func updateTitle(_ title: String) {
        hoverBar.setTitle(title)
    }

    func setAudioMuted(_ muted: Bool) {
        hoverBar.setAudioMuted(muted)
    }

    func setClipboardSyncEnabled(_ enabled: Bool) {
        clipboardSyncEnabled = enabled
    }

    func setViewOnly(_ enabled: Bool) {
        guard enabled != isViewOnly else { return }
        isViewOnly = enabled
        for overlay in overlayViews.values {
            overlay.inputEnabled = !enabled
        }
        if enabled {
            releaseRemoteInput()
            markedTextStorage = NSAttributedString()
            pendingDragOutItems.removeAll()
            dropOverlay.isHidden = true
        }
    }

    func upsertOverlay(windowID: UInt32, renderer: VideoDisplayRenderer, spec: ParentToProxyWindowSpec) {
        if let overlay = overlayViews[windowID] {
            overlay.updateSpec(spec)
        } else {
            let overlay = ProxyOverlayView(windowID: windowID, bridge: bridge, renderer: renderer, spec: spec)
            overlay.inputEnabled = !isViewOnly
            addSubview(overlay, positioned: .below, relativeTo: hoverBar)
            overlayViews[windowID] = overlay
        }
        needsLayout = true
    }

    func removeOverlay(windowID: UInt32) {
        guard let overlay = overlayViews.removeValue(forKey: windowID) else { return }
        overlay.releaseInput()
        overlay.removeFromSuperview()
    }

    func removeAllOverlays() {
        let overlays = Array(overlayViews.values)
        overlayViews.removeAll()
        for overlay in overlays {
            overlay.releaseInput()
            overlay.removeFromSuperview()
        }
    }

    private func layoutOverlays() {
        guard !overlayViews.isEmpty else { return }
        let videoRect = remoteVideoRect
        let visibleRect = videoRect.intersection(bounds)
        guard !visibleRect.isEmpty else { return }
        let parentW = max(1, remoteLogicalSize.width)
        let parentH = max(1, remoteLogicalSize.height)
        let scaleX = videoRect.width / parentW
        let scaleY = videoRect.height / parentH
        for overlay in overlayViews.values {
            let width = overlay.remoteLogicalSize.width * scaleX
            let height = overlay.remoteLogicalSize.height * scaleY
            let x = videoRect.minX + overlay.relX * scaleX
            let y = videoRect.maxY - overlay.relY * scaleY - height
            overlay.frame = NSRect(
                x: min(max(x, visibleRect.minX), max(visibleRect.minX, visibleRect.maxX - width)),
                y: min(max(y, visibleRect.minY), max(visibleRect.minY, visibleRect.maxY - height)),
                width: width,
                height: height
            )
        }
    }

    func stopSessionRecording() {
        guard isRecording || sessionRecorder != nil else { return }
        let recorder = sessionRecorder
        finishRecordingState()
        recorder?.finish()
    }

    private func toggleSessionRecording() {
        if isRecording {
            stopSessionRecording()
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = localized("保存会话录像", "Save Session Recording")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "OpenUU-\(formatter.string(from: Date())).mov"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startSessionRecording(to: url)
    }

    private func startSessionRecording(to url: URL) {
        stopSessionRecording()

        let recorder = SessionRecorder(outputURL: url)
        recorder.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.finishRecordingState()
                self.onDebugLog?("Recording error: \(message)")
            }
        }
        recorder.onFinished = { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.finishRecordingState()
                self.onDebugLog?(completed
                    ? "Recording saved: \(url.path)"
                    : "Recording failed: \(url.path)")
            }
        }

        sessionRecorder = recorder
        isRecording = true
        onDebugLog?("Recording started: \(url.path)")
        recordingSampleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleRecordingFrame()
            }
        }
    }

    private func sampleRecordingFrame() {
        guard isRecording, !isSamplingRecordingFrame, let recorder = sessionRecorder else { return }
        isSamplingRecordingFrame = true
        let hostTime = ProcessInfo.processInfo.systemUptime
        Task { @MainActor [weak self] in
            guard let self, self.sessionRecorder === recorder else { return }
            let frame = await self.renderer.copyDisplayedFrame()
            guard self.sessionRecorder === recorder else { return }
            self.isSamplingRecordingFrame = false
            guard self.isRecording, let frame else { return }
            recorder.append(frame, hostTime: hostTime)
        }
    }

    private func finishRecordingState() {
        recordingSampleTimer?.invalidate()
        recordingSampleTimer = nil
        isSamplingRecordingFrame = false
        isRecording = false
        sessionRecorder = nil
    }

    private func localized(_ chinese: String, _ english: String) -> String {
        switch L10n.current {
        case .zhHans, .zhHant:
            return chinese
        default:
            return english
        }
    }

    func refreshLocalizedStrings() {
        hoverBar.refreshLocalizedStrings()
        if let snap = lastTelemetry {
            debugHUD.update(with: snap, status: renderer.frameStatus)
        }
    }

    func setDebugHUDVisible(_ visible: Bool) {
        isDebugHUDEnabled = visible
        let shouldShow = visible && !isFloatingPopover
        debugHUD.isHidden = !shouldShow
        hudIdleTimer?.invalidate()
        hudIdleTimer = nil
        if shouldShow {
            if let snap = lastTelemetry {
                debugHUD.update(with: snap, status: renderer.frameStatus)
            }
            hudIdleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDebugHUDEnabled, !self.isFloatingPopover, let snap = self.lastTelemetry else { return }
                    self.debugHUD.update(with: snap, status: self.renderer.frameStatus)
                }
            }
        }
    }

    private enum DisplayAction {
        case fullscreen, fit, pin, refresh, stats, color
        case quality(ClientStreamQuality)
        case videoEnhancement
        case statsPosition(VideoHUDPosition)
        case scaleMode(VideoScaleMode)
        case customScale
        case adjustWindow
        case viewOnly(Bool)
        case screenshot
        case toggleRecording
        case shortcut(CommonShortcut)
        case toolbarPlacement(ToolbarPlacement)
        case reverseScroll(Bool)
        case swapMouseButtons(Bool)
        case clipboardSync(Bool)
        case sendClipboardText
        case sendFile
        case openFullDesktop
        case selectDisplay(UInt32, HostDisplayModeInfo?)
        case codec(UInt32)
        case desktopAction(DesktopSessionAction, Bool)
    }

    private var videoEnhancementEnabled = false

    private func showDisplayMenu(from button: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let qualityMenu = NSMenu()
        let positionMenu = NSMenu()
        let scaleMenu = NSMenu()
        let shortcutMenu = NSMenu()
        let toolbarMenu = NSMenu()
        func add(_ menu: NSMenu, title: String, action: DisplayAction, checked: Bool = false, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: #selector(runDisplayAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        let isFullscreen = window?.styleMask.contains(.fullScreen) == true
        add(menu, title: L10n.t(isFullscreen ? "proxy.toolbar_exit_fullscreen" : "proxy.toolbar_fullscreen"), action: .fullscreen)
        add(menu, title: L10n.t("proxy.toolbar_pin"), action: .pin, checked: isToolbarPinned)
        menu.addItem(.separator())
        add(scaleMenu, title: localized("原始大小", "Original Size"), action: .scaleMode(.original),
            checked: videoScaleMode == .original)
        add(scaleMenu, title: localized("适应窗口", "Fit to Window"), action: .scaleMode(.fit),
            checked: videoScaleMode == .fit)
        add(scaleMenu, title: localized("自定义…", "Custom…"), action: .customScale,
            checked: videoScaleMode == .custom)
        let scaleItem = menu.addItem(withTitle: localized("显示缩放", "Display Scaling"), action: nil, keyEquivalent: "")
        scaleItem.submenu = scaleMenu
        add(menu, title: localized("调整本地窗口", "Adjust Local Window"), action: .adjustWindow, enabled: !isFullscreen)
        if MultiWindowCaptureManager.isDesktopWindowID(remoteWindowID) {
            if let topology = displayTopology, !topology.displays.isEmpty {
                let displayMenu = NSMenu()
                if topology.displays.count > 1, topology.capabilities.select_display {
                    add(displayMenu, title: localized("所有显示器", "All Displays"),
                        action: .selectDisplay(MultiWindowCaptureManager.allDisplaysSelectionID, nil),
                        checked: topology.selected_display_id == MultiWindowCaptureManager.allDisplaysSelectionID,
                        enabled: !isViewOnly)
                    displayMenu.addItem(.separator())
                }
                for display in topology.displays where display.display_id != MultiWindowCaptureManager.allDisplaysSelectionID {
                    let name = "\(display.name) · \(display.width_pt)×\(display.height_pt)"
                    let modes = NSMenu()
                    if topology.capabilities.select_display {
                        add(modes, title: localized("切换到此显示器", "Switch to this Display"),
                            action: .selectDisplay(display.display_id, nil), checked: display.display_id == topology.selected_display_id,
                            enabled: !isViewOnly)
                    }
                    if topology.capabilities.set_resolution {
                        for mode in display.modes {
                            let rate = mode.refresh_hz > 0 ? " · \(mode.refresh_hz) Hz" : ""
                            let hidpi = mode.hidpi ? " · HiDPI" : ""
                            add(modes, title: "\(mode.width_pt)×\(mode.height_pt)\(rate)\(hidpi)",
                                action: .selectDisplay(display.display_id, mode), enabled: !isViewOnly)
                        }
                    }
                    if !modes.items.isEmpty {
                        displayMenu.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = modes
                    }
                }
                if !displayMenu.items.isEmpty {
                    menu.addItem(withTitle: localized("远端显示器", "Remote Displays"), action: nil, keyEquivalent: "").submenu = displayMenu
                }
            }
        } else {
            add(menu, title: localized("打开远程桌面", "Open Remote Desktop"), action: .openFullDesktop, enabled: !isViewOnly)
        }
        menu.addItem(.separator())
        add(menu, title: localized("仅查看（拦截远端输入）", "View Only (Block Remote Input)"), action: .viewOnly(!isViewOnly),
            checked: isViewOnly)
        add(menu, title: localized("截图并复制到剪贴板", "Screenshot to Clipboard"), action: .screenshot)
        add(menu, title: localized(isRecording ? "停止会话录像" : "开始会话录像",
                                   isRecording ? "Stop Session Recording" : "Start Session Recording"),
            action: .toggleRecording)
        add(menu, title: localized("剪贴板同步", "Clipboard Sync"), action: .clipboardSync(!clipboardSyncEnabled),
            checked: clipboardSyncEnabled)
        add(menu, title: localized("发送本机剪贴板文字", "Send Local Clipboard Text"), action: .sendClipboardText,
            enabled: !isViewOnly)
        add(menu, title: localized("选择文件并传输", "Choose Files to Transfer"), action: .sendFile,
            enabled: !isViewOnly)
        let sessionMenu = NSMenu()
        let actions: [(DesktopSessionAction, String)] = [
            (.chat, localized("聊天…", "Chat…")),
            (.voice, desktopActionState & DesktopSessionAction.voice.capability != 0
                ? localized("结束语音通话", "End Voice Call") : localized("语音通话…", "Voice Call…")),
            (.lock, localized("锁定远端屏幕", "Lock Remote Screen")),
            (.lockOnDisconnect, localized("断开时锁屏", "Lock on Disconnect")),
            (.restart, localized("重启远端…", "Restart Remote…")),
            (.virtualDisplay, localized("会话虚拟显示器", "Session Virtual Display")),
            (.blockLocalInput, localized("屏蔽被控端本地输入", "Block Remote Device’s Local Input")),
            (.privacy, localized("隐私模式", "Privacy Mode")),
            (.switchSides, localized("交换控制方向…", "Switch Sides…")),
        ]
        for (action, title) in actions where desktopCapabilities & action.capability != 0 {
            let selected = desktopActionState & action.capability != 0
            add(sessionMenu, title: title, action: .desktopAction(action, !selected), checked: selected,
                enabled: !isViewOnly || action == .chat || action == .voice)
        }
        if !sessionMenu.items.isEmpty {
            menu.addItem(withTitle: localized("会话操作", "Session Actions"), action: nil, keyEquivalent: "").submenu = sessionMenu
        }
        menu.addItem(.separator())
        for quality in ClientStreamQuality.allCases {
            add(qualityMenu, title: L10n.t(quality.labelKey), action: .quality(quality), checked: quality == streamQuality)
        }
        let qualityItem = menu.addItem(withTitle: L10n.t("session.video_quality"), action: nil, keyEquivalent: "")
        qualityItem.submenu = qualityMenu
        add(menu, title: L10n.t("session.video_enhancement"), action: .videoEnhancement, checked: videoEnhancementEnabled)
        let codecMenu = NSMenu()
        let codecs: [(UInt32, String)] = [(0, L10n.t(ClientStreamQuality.auto.labelKey)), (1, "H.264"), (2, "H.265 / HEVC"), (3, "VP8"), (4, "VP9"), (5, "AV1")]
        for (codec, title) in codecs {
            if let software = SoftwareVideoCodec(rawValue: UInt8(codec)) {
                let capability: UInt32 = switch software {
                case .vp8: DesktopSessionAction.vp8Capability
                case .vp9: DesktopSessionAction.vp9Capability
                case .av1: DesktopSessionAction.av1Capability
                }
                if desktopCapabilities & capability == 0 || !SoftwareVideoCodecEnvironment.isAvailable(software) { continue }
            }
            add(codecMenu, title: title, action: .codec(codec), checked: preferredCodec == codec)
        }
        menu.addItem(withTitle: localized("编码器", "Codec"), action: nil, keyEquivalent: "").submenu = codecMenu
        if SoftwareVideoCodecEnvironment.isAvailable || SoftwareVideoCodecEnvironment.isAvailable(.av1) {
            add(menu, title: "VP9 / AV1 4:4:4", action: .color, checked: prefersChroma444)
        }
        add(menu, title: L10n.t("proxy.toolbar_refresh"), action: .refresh)
        menu.addItem(.separator())
        add(menu, title: L10n.t("settings.debug_hud"), action: .stats, checked: isDebugHUDEnabled)
        for position in VideoHUDPosition.allCases {
            add(positionMenu, title: position.label, action: .statsPosition(position), checked: position == debugHUDPosition)
        }
        let positionItem = menu.addItem(withTitle: L10n.t("settings.hud_position"), action: nil, keyEquivalent: "")
        positionItem.submenu = positionMenu
        menu.addItem(.separator())
        for shortcut in CommonShortcut.allCases {
            add(shortcutMenu, title: shortcut.title, action: .shortcut(shortcut), enabled: !isViewOnly)
        }
        let shortcutItem = menu.addItem(withTitle: localized("普通快捷键", "Common Shortcuts"), action: nil, keyEquivalent: "")
        shortcutItem.submenu = shortcutMenu
        for placement in ToolbarPlacement.allCases {
            let title: String
            switch placement {
            case .top: title = localized("顶部", "Top")
            case .bottom: title = localized("底部", "Bottom")
            case .left: title = localized("左侧", "Left")
            case .right: title = localized("右侧", "Right")
            }
            add(toolbarMenu, title: title, action: .toolbarPlacement(placement), checked: placement == toolbarPlacement)
        }
        let toolbarItem = menu.addItem(withTitle: localized("工具栏位置", "Toolbar Position"), action: nil, keyEquivalent: "")
        toolbarItem.submenu = toolbarMenu
        add(menu, title: localized("反向滚轮", "Reverse Scroll Wheel"), action: .reverseScroll(!reverseScrollWheel),
            checked: reverseScrollWheel)
        add(menu, title: localized("交换左右键", "Swap Left/Right Buttons"), action: .swapMouseButtons(!swapMouseButtons),
            checked: swapMouseButtons)
        isDisplayMenuOpen = true
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.minY - 4), in: button)
        isDisplayMenuOpen = false
        let pointer = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        setHoverBarVisible(pointer.map { shouldRevealToolbar(at: $0) } ?? false)
    }

    @objc private func runDisplayAction(_ item: NSMenuItem) {
        guard let action = item.representedObject as? DisplayAction else { return }
        switch action {
        case .fullscreen:
            window?.toggleFullScreen(nil)
        case .fit:
            cancelZoomResizeFallback()
            videoScaleMode = .fit
            needsLayout = true
        case .pin:
            isToolbarPinned.toggle()
            setHoverBarVisible(isToolbarPinned)
        case .refresh:
            onDisplayControl?(ProxyToParentControl(kind: .requestVideoKeyframe, windowID: remoteWindowID))
        case .stats:
            onDisplayControl?(ProxyToParentControl(kind: .setDebugHUD, windowID: remoteWindowID, debugHUDVisible: !isDebugHUDEnabled))
        case .statsPosition(let position):
            onDisplayControl?(ProxyToParentControl(kind: .setDebugHUD, windowID: remoteWindowID, debugHUDVisible: true,
                                                   debugHUDPosition: position))
        case .quality(let quality):
            onDisplayControl?(ProxyToParentControl(kind: .setVideoPreferences, windowID: remoteWindowID, streamQuality: quality))
        case .videoEnhancement:
            videoEnhancementEnabled.toggle()
            renderer.setVideoEnhancement(videoEnhancementEnabled)
        case .color:
            onDisplayControl?(ProxyToParentControl(kind: .setVideoPreferences, windowID: remoteWindowID,
                                                   prefersChroma444: !prefersChroma444))
        case .codec(let codec):
            onDisplayControl?(ProxyToParentControl(kind: .setVideoPreferences, windowID: remoteWindowID, preferredCodec: codec))
        case .selectDisplay(let id, let mode):
            guard !isViewOnly else { return }
            onDisplayControl?(ProxyToParentControl(kind: .selectDisplay, windowID: remoteWindowID, displayID: id, displayMode: mode))
        case .openFullDesktop:
            guard !isViewOnly else { return }
            onDisplayControl?(ProxyToParentControl(kind: .openFullDesktop, windowID: remoteWindowID))
        case .scaleMode(let mode):
            let restoreOriginalSize = videoScaleMode == .custom && mode == .original
            cancelZoomResizeFallback()
            videoScaleMode = mode
            saveScalePreference()
            needsLayout = true
            if restoreOriginalSize { applySingleWindowScale() }
        case .customScale:
            promptForCustomScale()
        case .adjustWindow:
            adjustLocalWindowToRemote()
        case .viewOnly(let enabled):
            setViewOnly(enabled)
        case .screenshot:
            copyScreenshotToPasteboard()
        case .toggleRecording:
            toggleSessionRecording()
        case .shortcut(let shortcut):
            sendShortcut(shortcut)
        case .toolbarPlacement(let placement):
            toolbarPlacement = placement
            needsLayout = true
            setHoverBarVisible(true)
        case .reverseScroll(let enabled):
            reverseScrollWheel = enabled
        case .swapMouseButtons(let enabled):
            releaseActiveRemoteButtons()
            swapMouseButtons = enabled
        case .clipboardSync(let enabled):
            clipboardSyncEnabled = enabled
            onDisplayControl?(ProxyToParentControl(kind: .setClipboardSync, windowID: remoteWindowID,
                                                   clipboardSyncEnabled: enabled))
        case .sendClipboardText:
            sendLocalClipboardText()
        case .sendFile:
            chooseAndSendFiles()
        case .desktopAction(let action, let enabled):
            guard !isViewOnly || action == .chat || action == .voice else { return }
            if action == .restart {
                let alert = NSAlert()
                alert.messageText = localized("重启远端电脑？", "Restart the remote computer?")
                alert.informativeText = localized("当前会话会断开。", "The current session will disconnect.")
                alert.addButton(withTitle: localized("取消", "Cancel"))
                alert.addButton(withTitle: localized("重启", "Restart"))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            onDisplayControl?(ProxyToParentControl(kind: .desktopAction, windowID: remoteWindowID,
                                                     desktopAction: action, desktopActionEnabled: enabled))
        }
    }

    private func promptForCustomScale() {
        let alert = NSAlert()
        alert.messageText = localized("自定义显示缩放", "Custom Display Scale")
        alert.informativeText = localized("输入 25–400 的缩放百分比。", "Enter a scale percentage from 25 to 400.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.stringValue = "\(Int(customVideoScale * 100))"
        alert.accessoryView = field
        alert.addButton(withTitle: localized("应用", "Apply"))
        alert.addButton(withTitle: localized("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let percentage = Double(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              percentage.isFinite else { return }
        setCustomVideoScale(CGFloat(percentage / 100))
    }

    func setCustomVideoScale(_ scale: CGFloat) {
        guard scale.isFinite else { return }
        customVideoScale = min(max(scale, 0.25), 4)
        videoScaleMode = .custom
        saveScalePreference()
        needsLayout = true
        applySingleWindowScale()
    }

    func cancelZoomResizeFallback() {
        guard let zoomResizeFallback else { return }
        zoomResizeFallback.cancel()
        self.zoomResizeFallback = nil
        needsLayout = true
    }

    private func applySingleWindowScale() {
        cancelZoomResizeFallback()
        guard usesRemoteWindowSize, window?.styleMask.contains(.fullScreen) != true else { return }
        guard !isViewOnly else {
            adjustLocalWindowToRemote(animated: false)
            return
        }
        let target = remoteWindowSize(for: bounds.size)
        if remoteSizeMatches(target) { return }
        let windowID = remoteWindowID
        bridge.sendResizeWindow(windowID: windowID, width: Float(target.width), height: Float(target.height))
        scheduleZoomResizeFallback(for: target)
    }

    func finishLiveRemoteResize() {
        guard canResizeRemoteWindow, videoScaleMode == .custom else { return }
        scheduleZoomResizeFallback(for: remoteWindowSize(for: bounds.size))
    }

    private func scheduleZoomResizeFallback(for target: CGSize) {
        cancelZoomResizeFallback()
        let windowID = remoteWindowID
        zoomResizeFallback = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard let self, !Task.isCancelled else { return }
            self.zoomResizeFallback = nil
            self.needsLayout = true
            guard self.remoteWindowID == windowID, !self.remoteSizeMatches(target) else { return }
            self.adjustLocalWindowToRemote(animated: false)
        }
    }

    private func remoteSizeMatches(_ size: CGSize) -> Bool {
        abs(remoteLogicalSize.width - size.width) < 4 && abs(remoteLogicalSize.height - size.height) < 4
    }

    private func adjustLocalWindowToRemote(animated: Bool = true) {
        cancelZoomResizeFallback()
        guard let window, !window.styleMask.contains(.fullScreen),
              remoteLogicalSize.width > 1, remoteLogicalSize.height > 1 else { return }
        let scale = videoScaleMode == .custom ? customVideoScale : 1.0
        let contentSize = NSSize(
            width: max(1, remoteLogicalSize.width * scale),
            height: max(1, remoteLogicalSize.height * scale)
        )
        let contentRect = NSRect(origin: .zero, size: contentSize)
        let frameRect = window.frameRect(forContentRect: contentRect)
        var target = NSRect(
            x: window.frame.minX,
            y: window.frame.maxY - frameRect.height,
            width: frameRect.width,
            height: frameRect.height
        )
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            target.origin.x = min(max(target.minX, visible.minX + 8), max(visible.minX + 8, visible.maxX - target.width - 8))
            target.origin.y = min(max(target.minY, visible.minY + 8), max(visible.minY + 8, visible.maxY - target.height - 8))
        }
        window.setFrame(target, display: true, animate: animated)
    }

    private func copyScreenshotToPasteboard() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let image = await self.renderer.makeSnapshotImage() else {
                self.onDebugLog?("Screenshot unavailable")
                return
            }
            let nsImage = NSImage(cgImage: image,
                                  size: NSSize(width: image.width, height: image.height))
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([nsImage])
            self.onDebugLog?("Screenshot copied to clipboard")
        }
    }

    private func sendShortcut(_ shortcut: CommonShortcut) {
        guard !isViewOnly, remoteWindowID != 0 else { return }
        bridge.sendKey(windowID: remoteWindowID, keyCode: shortcut.keyCode, isDown: true,
                       isRepeat: false, modifiers: shortcut.modifiers)
        bridge.sendKey(windowID: remoteWindowID, keyCode: shortcut.keyCode, isDown: false,
                       isRepeat: false, modifiers: shortcut.modifiers)
    }

    private func sendLocalClipboardText() {
        guard !isViewOnly, remoteWindowID != 0 else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            onDebugLog?("Local clipboard has no text")
            return
        }
        bridge.sendTextCommit(windowID: remoteWindowID, text: text)
    }

    private func chooseAndSendFiles() {
        guard !isViewOnly, remoteWindowID != 0 else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = localized("选择要传输到远端的文件", "Choose Files to Transfer to Remote")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let x = Float(remoteLogicalSize.width / 2)
        let y = Float(remoteLogicalSize.height / 2)
        for url in panel.urls {
            bridge.sendFileBlob(windowID: remoteWindowID, x: x, y: y, fileURL: url)
        }
        onDebugLog?(L10n.f("log.proxy_sending_files", panel.urls.count))
    }

    private func shouldRevealToolbar(at local: NSPoint) -> Bool {
        guard bounds.contains(local), !isFloatingPopover else { return false }
        switch toolbarPlacement {
        case .top:
            return bounds.maxY - local.y <= HoverTitlebarView.revealHeight
        case .bottom:
            return local.y - bounds.minY <= HoverTitlebarView.revealHeight
        case .left:
            return local.x - bounds.minX <= HoverTitlebarView.revealHeight
        case .right:
            return bounds.maxX - local.x <= HoverTitlebarView.revealHeight
        }
    }

    private func setHoverBarVisible(_ requested: Bool) {
        let visible = !isFloatingPopover && (requested || isToolbarPinned || isDisplayMenuOpen)
        guard visible != isHoverBarVisible else { return }
        isHoverBarVisible = visible
        needsLayout = true
        if visible {
            hoverBar.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                hoverBar.animator().alphaValue = 1.0
            }
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                hoverBar.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isHoverBarVisible else { return }
                    self.hoverBar.isHidden = true
                }
            })
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func applyRemoteCursor(kind: String) {
        let cursor: NSCursor
        switch kind {
        case "ibeam": cursor = .iBeam
        case "pointing_hand": cursor = .pointingHand
        case "resize_lr": cursor = .resizeLeftRight
        case "resize_ud": cursor = .resizeUpDown
        case "resize_left": cursor = .resizeLeft
        case "resize_right": cursor = .resizeRight
        case "resize_up": cursor = .resizeUp
        case "resize_down": cursor = .resizeDown
        case "open_hand": cursor = .openHand
        case "closed_hand": cursor = .closedHand
        case "crosshair": cursor = .crosshair
        default: cursor = .arrow
        }
        currentRemoteCursor = cursor
        if isMouseInside {
            cursor.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        currentRemoteCursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        setHoverBarVisible(false)
        NSCursor.arrow.set()
        if !isViewOnly, remoteWindowID != 0 {
            bridge.sendMouse(windowID: remoteWindowID, x: 0, y: 0, type: 4, modifiers: 0)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isMouseInside {
            currentRemoteCursor.set()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? 1
        renderer.displayLayer.contentsScale = scale
        let videoRect = remoteVideoRect
        renderer.displayLayer.frame = videoRect
        renderer.setEnhancementViewport(CGSize(width: videoRect.width * scale, height: videoRect.height * scale))
        CATransaction.commit()

        let barWidth = max(0, min(bounds.width - 16, 360))
        let barHeight = HoverTitlebarView.barHeight
        let barFrame: NSRect
        switch toolbarPlacement {
        case .top:
            barFrame = NSRect(
                x: (bounds.width - barWidth) / 2,
                y: bounds.height - barHeight - HoverTitlebarView.topMargin,
                width: barWidth,
                height: barHeight
            )
        case .bottom:
            barFrame = NSRect(
                x: (bounds.width - barWidth) / 2,
                y: HoverTitlebarView.topMargin,
                width: barWidth,
                height: barHeight
            )
        case .left:
            barFrame = NSRect(
                x: HoverTitlebarView.topMargin,
                y: (bounds.height - barHeight) / 2,
                width: barWidth,
                height: barHeight
            )
        case .right:
            barFrame = NSRect(
                x: bounds.width - barWidth - HoverTitlebarView.topMargin,
                y: (bounds.height - barHeight) / 2,
                width: barWidth,
                height: barHeight
            )
        }
        hoverBar.frame = barFrame
        debugHUD.frame = debugHUDPosition.frame(
            in: bounds, width: debugHUD.preferredWidth, height: 24,
            topInset: isHoverBarVisible && toolbarPlacement == .top ? HoverTitlebarView.barHeight + 10 : 10
        )
        dropOverlay.frame = bounds
        layoutOverlays()
        layoutMarkedText()
        if remoteTextCaret != nil { inputContext?.invalidateCharacterCoordinates() }
    }

    // MARK: - NSDraggingDestination (Drag-and-Drop Files/Images into Remote Window)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isFloatingPopover, !isViewOnly, remoteWindowID != 0 else { return [] }
        // Never allow a drag-out initiated from this same proxy window to loop back into itself!
        if (sender.draggingSource as? ProxyInteractiveView) === self {
            return []
        }
        let urls = extractRegularFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        dropOverlay.setCount(urls.count, targetTitle: window?.title)
        dropOverlay.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropOverlay.isHidden = true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        dropOverlay.isHidden = true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropOverlay.isHidden = true
        guard !isFloatingPopover, !isViewOnly, remoteWindowID != 0 else { return false }
        if (sender.draggingSource as? ProxyInteractiveView) === self {
            return false
        }
        let urls = extractRegularFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }

        let point = convert(sender.draggingLocation, from: nil)
        guard remoteVideoRect.contains(point) else { return false }
        let (rx, ry) = remotePoint(from: point)

        let maxBytes: Int64 = 512 * 1024 * 1024
        var sentCount = 0
        for url in urls {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if size > maxBytes {
                onDebugLog?(L10n.f("log.proxy_skip_large_file", url.lastPathComponent))
                continue
            }
            bridge.sendFileBlob(windowID: remoteWindowID, x: rx, y: ry, fileURL: url)
            sentCount += 1
        }
        if sentCount > 0 {
            onDebugLog?(L10n.f("log.proxy_sending_files", sentCount))
            return true
        }
        return false
    }

    private func extractRegularFileURLs(from pb: NSPasteboard) -> [URL] {
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return []
        }
        let fm = FileManager.default
        return urls.filter { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private func remotePoint(from event: NSEvent) -> (Float, Float) {
        remotePoint(from: convert(event.locationInWindow, from: nil))
    }

    private func remotePoint(from local: NSPoint) -> (Float, Float) {
        let imageRect = remoteVideoRect
        guard imageRect.width > 0, imageRect.height > 0 else { return (0, 0) }
        // AppKit origin is bottom-left; macOS CGEvent / SCWindow origin is top-left.
        // Clamp to [0, 1] so dragging past the Client proxy window edge never leaks onto the Host's own desktop!
        let normX = min(max((local.x - imageRect.minX) / imageRect.width, 0.0), 1.0)
        let normY = min(max((imageRect.maxY - local.y) / imageRect.height, 0.0), 1.0)
        return (Float(normX * remoteLogicalSize.width), Float(normY * remoteLogicalSize.height))
    }

    private func modifierMask(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.shift) { mask |= 1 }
        if flags.contains(.control) { mask |= 2 }
        if flags.contains(.option) { mask |= 4 }
        if flags.contains(.command) { mask |= 8 }
        return mask
    }

    private func remoteButton(for localButton: UInt32) -> UInt32 {
        guard swapMouseButtons else { return localButton }
        if localButton == 0 { return 1 }
        if localButton == 1 { return 0 }
        return localButton
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        setHoverBarVisible(shouldRevealToolbar(at: local))
        guard !isViewOnly else { return }
        let overInteractiveOverlay = overlayViews.values.contains {
            !$0.isOverlayPreview && $0.frame.contains(local)
        }
        guard !overInteractiveOverlay else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard remoteVideoRect.contains(local), now - lastHoverSentAt >= 0.032 else { return }
        lastHoverSentAt = now
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 0, modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        guard !isViewOnly, remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        lastClickWindowPoint = event.locationInWindow
        updateTextCaret(nil)
        isLocalLeftMouseDown = true
        didStartLocalDragOut = false
        pendingDragOutItems.removeAll()
        activeDraggedOutBlobIDs.removeAll()
        lastDragEvent = event
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        let button = remoteButton(for: 0)
        activeRemoteButtons.insert(button)
        onDebugLog?(L10n.f("log.proxy_sent_click", x, y, remoteWindowID))
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        isLocalLeftMouseDown = false
        let button = remoteButton(for: 0)
        let wasForwarded = activeRemoteButtons.remove(button) != nil
        lastDragEvent = nil
        if didStartLocalDragOut {
            didStartLocalDragOut = false
            pendingDragOutItems.removeAll()
            return
        }
        guard wasForwarded else { return }
        if !pendingDragOutItems.isEmpty {
            let unclaimed = pendingDragOutItems
            pendingDragOutItems.removeAll()
            for item in unclaimed {
                DragOutTransferCoordinator.shared.abandonUnclaimedDragOut(blobID: item.blobID)
            }
        }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isViewOnly else { return }
        lastDragEvent = event
        if didStartLocalDragOut {
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        // As soon as Host notifies drag-out metadata (or finishes streaming) and cursor reaches the window edge,
        // hand off immediately to a native local macOS NSDraggingSession onto Client Desktop / Finder!
        if !pendingDragOutItems.isEmpty && !bounds.insetBy(dx: 2, dy: 2).contains(local) {
            beginNativeLocalDragOut(with: pendingDragOutItems, event: event)
            return
        }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3,
                         button: remoteButton(for: 0), modifiers: modifierMask(event.modifierFlags))
    }

    /// Receives drag-out file descriptor(s) from Host as soon as the user begins dragging inside the remote window.
    /// Returns `true` if this view accepted the drag-out (either queued while still inside window or started immediately).
    func deliverDragOutItems(_ descriptors: [DragOutItemDescriptor]) -> Bool {
        guard !isViewOnly, !descriptors.isEmpty, isLocalLeftMouseDown, !didStartLocalDragOut else {
            return false
        }
        for desc in descriptors where !pendingDragOutItems.contains(where: { $0.blobID == desc.blobID }) {
            pendingDragOutItems.append(desc)
        }
        if let ev = lastDragEvent {
            let local = convert(ev.locationInWindow, from: nil)
            if !bounds.insetBy(dx: 2, dy: 2).contains(local) {
                beginNativeLocalDragOut(with: pendingDragOutItems, event: ev)
            }
        }
        return true
    }

    private func beginNativeLocalDragOut(with descriptors: [DragOutItemDescriptor], event: NSEvent) {
        guard !isViewOnly, !didStartLocalDragOut, !descriptors.isEmpty else { return }
        let localPt = convert(event.locationInWindow, from: nil)
        var dragItems: [NSDraggingItem] = []
        var claimedIDs: [String] = []
        for (idx, desc) in descriptors.enumerated() {
            if let item = DragOutTransferCoordinator.shared.makeDraggingItem(
                for: desc,
                localPoint: localPt,
                offsetIndex: idx
            ) {
                dragItems.append(item)
                claimedIDs.append(desc.blobID)
            }
        }
        guard !dragItems.isEmpty else { return }

        didStartLocalDragOut = true
        activeDraggedOutBlobIDs = claimedIDs
        pendingDragOutItems.removeAll()

        // Cancel the remote Host-side drag safely: move the remote drag cursor to the non-drop-target top-left
        // titlebar corner `(12, 12)` and send Esc BEFORE releasing `leftMouseUp` 45ms later, so WeChat never
        // treats the release as dropping the file back into the active conversation or opening a file preview!
        if remoteWindowID != 0 {
            let winID = remoteWindowID
            let b = bridge
            let remoteLeftButton = remoteButton(for: 0)
            b.sendMouse(windowID: winID, x: 12, y: 12, type: 3, button: remoteLeftButton, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
                b.sendMouse(windowID: winID, x: 12, y: 12, type: 2, button: remoteLeftButton, clickCount: 0, modifiers: 0)
            }
        }

        onDebugLog?(L10n.f("log.proxy_dragout_ready", dragItems.count))
        let session = beginDraggingSession(with: dragItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // AppKit consumes the final mouseUp inside NSDraggingSession, so reset drag state cleanly here!
        let finishedIDs = activeDraggedOutBlobIDs
        activeDraggedOutBlobIDs.removeAll()
        isLocalLeftMouseDown = false
        didStartLocalDragOut = false
        lastDragEvent = nil
        pendingDragOutItems.removeAll()
        DragOutTransferCoordinator.shared.noteDraggingSessionEnded(blobIDs: finishedIDs, operation: operation)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isViewOnly, remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        let button = remoteButton(for: 1)
        activeRemoteButtons.insert(button)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        let button = remoteButton(for: 1)
        guard activeRemoteButtons.remove(button) != nil else { return }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard !isViewOnly else { return }
        let button = remoteButton(for: 1)
        guard activeRemoteButtons.contains(button) else { return }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: button, modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        guard !isViewOnly, remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        let button = remoteButton(for: 2)
        activeRemoteButtons.insert(button)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        let button = remoteButton(for: 2)
        guard activeRemoteButtons.remove(button) != nil else { return }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: button, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard !isViewOnly else { return }
        let button = remoteButton(for: 2)
        guard activeRemoteButtons.contains(button) else { return }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: button, modifiers: modifierMask(event.modifierFlags))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRemoteDragCancellation),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRemoteDragCancellation),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @objc private func handleRemoteDragCancellation() {
        releaseRemoteInput()
    }

    func releaseRemoteInput() {
        releaseActiveRemoteButtons()
        releaseActiveRemoteKeys()
        if remoteWindowID != 0 {
            bridge.sendMouse(windowID: remoteWindowID, x: 0, y: 0, type: 4, modifiers: 0)
        }
    }

    private func releaseActiveRemoteButtons() {
        guard !activeRemoteButtons.isEmpty else { return }
        for button in activeRemoteButtons {
            bridge.sendMouse(
                windowID: remoteWindowID,
                x: lastRemotePoint.x,
                y: lastRemotePoint.y,
                type: 2,
                button: button,
                clickCount: 1,
                modifiers: 0
            )
        }
        activeRemoteButtons.removeAll()
        isLocalLeftMouseDown = false
        didStartLocalDragOut = false
        lastDragEvent = nil
        pendingDragOutItems.removeAll()
    }

    private func releaseActiveRemoteKeys() {
        guard remoteWindowID != 0 else {
            activeRemoteKeys.removeAll()
            return
        }
        for (keyCode, modifiers) in activeRemoteKeys {
            bridge.sendKey(windowID: remoteWindowID, keyCode: keyCode,
                           isDown: false, isRepeat: false, modifiers: modifiers)
        }
        activeRemoteKeys.removeAll()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isViewOnly, remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        let (x, y) = remotePoint(from: event)
        let direction: CGFloat = reverseScrollWheel ? -1 : 1
        bridge.sendScroll(
            windowID: remoteWindowID,
            x: x,
            y: y,
            deltaX: Float(event.scrollingDeltaX * direction),
            deltaY: Float(event.scrollingDeltaY * direction),
            isContinuous: event.hasPreciseScrollingDeltas,
            modifiers: modifierMask(event.modifierFlags)
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isViewOnly {
            if event.type == .keyDown, event.keyCode == 13 /* W */,
               event.modifierFlags.contains(.command) {
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
        // Intercept `⌘W` / `⇧⌘W` BEFORE AppKit's Menu Bar `File -> Close` calls `NSWindow.performClose(_:)`,
        // which would otherwise close ONLY the local proxy window (`stop_session` -> Host `suppressedWindows`)
        // while leaving singleton remote child windows (like WeChat Image Viewer / Built-in Browser) open & suppressed!
        if event.type == .keyDown, remoteWindowID != 0 {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (mods == .command || mods == [.command, .shift]) && event.keyCode == 13 /* W */ {
                let mask = modifierMask(mods)
                bridge.sendKey(windowID: remoteWindowID, keyCode: 13, isDown: true, isRepeat: event.isARepeat, modifiers: mask)
                bridge.sendKey(windowID: remoteWindowID, keyCode: 13, isDown: false, isRepeat: false, modifiers: mask)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Normalizes macOS hardware keyCodes to OpenUU's canonical cross-platform wire keyCodes:
    /// - Numeric keypad Enter (`76`) -> Return (`36`) so Enter, Shift+Enter, and Cmd/Ctrl+Enter work identically everywhere.
    /// - When Cmd/Ctrl is held (`isShortcut`), numeric keypad digits & operators (`+`, `-`, `=`, `/`, `0..9`) map to
    ///   their main-keyboard equivalents so `⌘+`/`⌘-`/`⌘0` zoom and `⌘1..9` tab switching work in browsers/IDEs/WeChat.
    private static func normalizedRemoteKeyCode(for rawKeyCode: UInt16, isShortcut: Bool) -> UInt32 {
        if rawKeyCode == 76 /* kVK_ANSI_KeypadEnter */ {
            return 36 /* kVK_Return */
        }
        if isShortcut {
            switch rawKeyCode {
            case 69, 81: return 24 // Keypad + / = -> = (+)
            case 78: return 27     // Keypad -     -> -
            case 75: return 44     // Keypad /     -> /
            case 65: return 47     // Keypad .     -> .
            case 82: return 29     // Keypad 0     -> 0
            case 83: return 18     // Keypad 1     -> 1
            case 84: return 19     // Keypad 2     -> 2
            case 85: return 20     // Keypad 3     -> 3
            case 86: return 21     // Keypad 4     -> 4
            case 87: return 23     // Keypad 5     -> 5
            case 88: return 22     // Keypad 6     -> 6
            case 89: return 26     // Keypad 7     -> 7
            case 91: return 28     // Keypad 8     -> 8
            case 92: return 25     // Keypad 9     -> 9
            default: break
            }
        }
        return UInt32(rawKeyCode)
    }

    private static let nonTextControlKeyCodes: Set<UInt16> = [
        36,  // Return
        76,  // Keypad Enter
        71,  // Keypad Clear / NumLock
        48,  // Tab
        51,  // Delete (Backspace)
        117, // Forward Delete
        53,  // Escape
        123, 124, 125, 126, // Left, Right, Down, Up
        115, 119, 116, 121, // Home, End, PageUp, PageDown
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1..F12
        105, 107, 113, 106, 64, 79, 80 // F13..F19 (Extended Keyboard)
    ]

    override func keyDown(with event: NSEvent) {
        guard !isViewOnly else { return }
        let mods = event.modifierFlags
        // Shortcuts (Cmd/Ctrl) and control keys bypass IME and go straight as KeyEvents.
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let isControlKey = Self.nonTextControlKeyCodes.contains(event.keyCode)
        if isShortcut || (isControlKey && !hasMarkedText()) {
            // Flush any brand-new local clipboard content BEFORE forwarding Cmd+V so paste is always up-to-date.
            if mods.contains(.command) && event.keyCode == 9 /* V */ {
                onBeforePasteShortcut?()
            }
            let remoteKey = Self.normalizedRemoteKeyCode(for: event.keyCode, isShortcut: isShortcut)
            activeRemoteKeys[remoteKey] = modifierMask(mods)
            bridge.sendKey(
                windowID: remoteWindowID,
                keyCode: remoteKey,
                isDown: true,
                isRepeat: event.isARepeat,
                modifiers: modifierMask(mods)
            )
            return
        }
        // Route normal typing through macOS local Chinese/English IME!
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        guard !isViewOnly else { return }
        let mods = event.modifierFlags
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let isControlKey = Self.nonTextControlKeyCodes.contains(event.keyCode)
        if isShortcut || isControlKey {
            let remoteKey = Self.normalizedRemoteKeyCode(for: event.keyCode, isShortcut: isShortcut)
            guard let upModifiers = activeRemoteKeys.removeValue(forKey: remoteKey) else { return }
            bridge.sendKey(
                windowID: remoteWindowID,
                keyCode: remoteKey,
                isDown: false,
                isRepeat: false,
                modifiers: upModifiers
            )
        }
    }

    override func doCommand(by selector: Selector) {
        // Fallback safety net if AppKit's key-binding / IME system dispatches a newline command instead of insertText,
        // and suppress default NSResponder unhandled-command beep.
        guard !isViewOnly, !hasMarkedText(), remoteWindowID != 0 else { return }
        if selector == #selector(NSResponder.insertNewline(_:)) ||
           selector == #selector(NSResponder.insertLineBreak(_:)) ||
           selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            let mods = NSApp.currentEvent.map { modifierMask($0.modifierFlags) } ?? 0
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: true, isRepeat: false, modifiers: mods)
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: false, isRepeat: false, modifiers: mods)
        }
    }

    // MARK: - NSTextInputClient (Native Local Chinese IME Support)

    private func layoutMarkedText() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard hasMarkedText(), let window, bounds.width > 0, bounds.height > 0 else {
            markedTextLayer.isHidden = true
            markedTextLayer.string = nil
            return
        }
        let caret = convert(window.convertFromScreen(firstRect(forCharacterRange: markedRange(), actualRange: nil)), from: nil)
        let font = NSFont.systemFont(ofSize: min(max(caret.height * 0.8, 12), 24))
        let text = NSAttributedString(string: markedTextStorage.string, attributes: [
            .font: font, .foregroundColor: NSColor.white, .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        let size = text.size()
        let width = min(bounds.width, ceil(size.width) + 12)
        let height = min(bounds.height, max(caret.height, ceil(size.height) + 4))
        markedTextLayer.string = text
        markedTextLayer.contentsScale = window.backingScaleFactor
        markedTextLayer.frame = CGRect(x: min(max(caret.minX, bounds.minX), bounds.maxX - width),
                                       y: min(max(caret.minY, bounds.minY), bounds.maxY - height),
                                       width: width, height: height)
        markedTextLayer.isHidden = false
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isViewOnly else { return }
        markedTextStorage = NSAttributedString()
        let text: String
        if let str = string as? String {
            text = str
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        if !text.isEmpty {
            bridge.sendTextCommit(windowID: remoteWindowID, text: text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !isViewOnly else { return }
        if let attr = string as? NSAttributedString {
            markedTextStorage = attr
        } else if let str = string as? String {
            markedTextStorage = NSAttributedString(string: str)
        }
        inputContext?.invalidateCharacterCoordinates()
    }

    func unmarkText() {
        markedTextStorage = NSAttributedString()
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        markedTextStorage.length > 0 ? NSRange(location: 0, length: markedTextStorage.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { markedTextStorage.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    /// Hides macOS 14+ (`Sonoma`/`Sequoia`/`Tahoe`) `CursorUIViewService`'s round floating input-source / CapsLock
    /// pill (`中`/`A`/`⇪`) over remote windows while keeping the normal Chinese Pinyin candidate bar intact.
    func preferredTextAccessoryPlacement() -> NSTextCursorAccessoryPlacement { .invisible }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window else { return .zero }
        actualRange?.pointee = range
        if let caret = remoteTextCaret, remoteLogicalSize.width > 0, remoteLogicalSize.height > 0 {
            let video = remoteVideoRect
            let scaleX = video.width / remoteLogicalSize.width
            let scaleY = video.height / remoteLogicalSize.height
            let local = CGRect(x: video.minX + caret.minX * scaleX, y: video.maxY - caret.maxY * scaleY,
                               width: max(1, caret.width * scaleX), height: max(1, caret.height * scaleY))
            if bounds.intersects(local) {
                return win.convertToScreen(convert(local, to: nil))
            }
        }
        if let clickPt = lastClickWindowPoint {
            let screenPt = win.convertPoint(toScreen: clickPt)
            let rect = NSRect(x: screenPt.x, y: max(win.frame.minY + 8, screenPt.y - 18), width: 1, height: 18)
            if !rect.intersection(win.frame).isEmpty {
                return rect
            }
        }
        let mouseScreen = NSEvent.mouseLocation
        return NSRect(x: mouseScreen.x, y: mouseScreen.y, width: 1, height: 18).intersection(win.frame).isEmpty
            ? NSRect(x: win.frame.midX, y: win.frame.minY + 40, width: 1, height: 18)
            : NSRect(x: mouseScreen.x, y: mouseScreen.y, width: 1, height: 18)
    }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}

/// Translucent floating titlebar capsule that appears only when hovering the top edge of a proxy window.
/// Dragging anywhere on the pill moves the window; includes buttons to close the remote window (Cmd+W) or close the local proxy window.
@MainActor
private final class HoverTitlebarView: NSVisualEffectView {
    static let barHeight: CGFloat = 40
    static let topMargin: CGFloat = 6
    static let revealHeight: CGFloat = barHeight + topMargin

    private static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
    private static let preferredButtonWidth: CGFloat = 34
    private static let buttonHeight: CGFloat = 28
    private static let buttonGap: CGFloat = 2
    private static let edgeMargin: CGFloat = 6

    private let titleLabel = NSTextField(labelWithString: "")
    private let closeRemoteButton = NSButton()
    private let muteButton = NSButton()
    private let displayButton = NSButton()
    private let closeButton = NSButton()
    var onCloseClicked: (() -> Void)?
    var onCloseRemoteClicked: (() -> Void)?
    var onMuteClicked: (() -> Void)?
    var onDisplayClicked: ((NSView) -> Void)?

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = Self.barHeight / 2
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.alignment = .center
        addSubview(titleLabel)

        closeRemoteButton.bezelStyle = .inline
        closeRemoteButton.isBordered = false
        closeRemoteButton.imagePosition = .imageOnly
        closeRemoteButton.imageScaling = .scaleProportionallyDown
        closeRemoteButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        closeRemoteButton.contentTintColor = .systemRed
        closeRemoteButton.refusesFirstResponder = true
        closeRemoteButton.target = self
        closeRemoteButton.action = #selector(handleCloseRemote)
        addSubview(closeRemoteButton)

        muteButton.bezelStyle = .inline
        muteButton.isBordered = false
        muteButton.title = ""
        muteButton.imagePosition = .imageOnly
        muteButton.imageScaling = .scaleProportionallyDown
        muteButton.contentTintColor = .systemGreen
        muteButton.refusesFirstResponder = true
        muteButton.target = self
        muteButton.action = #selector(handleMute)
        addSubview(muteButton)

        displayButton.bezelStyle = .inline
        displayButton.isBordered = false
        displayButton.imagePosition = .imageOnly
        displayButton.imageScaling = .scaleProportionallyDown
        displayButton.refusesFirstResponder = true
        displayButton.target = self
        displayButton.action = #selector(handleDisplay)
        addSubview(displayButton)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.refusesFirstResponder = true
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        addSubview(closeButton)

        refreshLocalizedStrings()
    }

    private var currentMuted = false
    private var currentIsDesktop = false

    private static func symbolImage(named name: String, description: String?) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(Self.symbolConfiguration)
    }

    func refreshLocalizedStrings() {
        closeRemoteButton.image = Self.symbolImage(
            named: "rectangle.badge.xmark",
            description: L10n.t("proxy.close_remote_a11y")
        )
        closeRemoteButton.toolTip = L10n.t("proxy.close_remote_tip")
        closeRemoteButton.setAccessibilityLabel(L10n.t("proxy.close_remote_a11y"))
        closeButton.image = Self.symbolImage(
            named: "xmark.circle.fill",
            description: L10n.t("proxy.close_stream_a11y")
        )
        let displayLabel = L10n.t("proxy.toolbar_display")
        displayButton.image = Self.symbolImage(named: "display", description: displayLabel)
        displayButton.toolTip = displayLabel
        displayButton.setAccessibilityLabel(displayLabel)
        setAudioMuted(currentMuted)
        setFullDesktopMode(currentIsDesktop)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ title: String) {
        titleLabel.stringValue = title
    }

    func setAudioMuted(_ muted: Bool) {
        currentMuted = muted
        muteButton.image = Self.symbolImage(
            named: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            description: muted ? L10n.t("proxy.audio_unmute_a11y") : L10n.t("proxy.audio_mute_a11y")
        )
        muteButton.contentTintColor = muted ? .secondaryLabelColor : .systemGreen
        muteButton.setAccessibilityLabel(L10n.t(muted ? "proxy.audio_unmute_a11y" : "proxy.audio_mute_a11y"))
        muteButton.toolTip = muted ? L10n.t("proxy.audio_off_tip") : L10n.t("proxy.audio_on_tip")
    }

    func setFullDesktopMode(_ isDesktop: Bool) {
        currentIsDesktop = isDesktop
        closeRemoteButton.isHidden = isDesktop
        closeButton.setAccessibilityLabel(L10n.t(isDesktop ? "proxy.exit_remote" : "proxy.close_stream_a11y"))
        closeButton.toolTip = isDesktop
            ? L10n.t("proxy.exit_remote_tip")
            : L10n.t("proxy.close_stream_tip")
        closeButton.contentTintColor = isDesktop ? .systemRed : .secondaryLabelColor
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let visibleButtonCount = closeRemoteButton.isHidden ? 3 : 4
        let availableWidth = max(0, bounds.width - Self.edgeMargin * 2 - Self.buttonGap * CGFloat(visibleButtonCount - 1))
        let buttonWidth = min(Self.preferredButtonWidth, availableWidth / CGFloat(visibleButtonCount))
        let buttonY = (bounds.height - Self.buttonHeight) / 2
        if !closeRemoteButton.isHidden {
            closeRemoteButton.frame = NSRect(
                x: Self.edgeMargin,
                y: buttonY,
                width: buttonWidth,
                height: Self.buttonHeight
            )
        }
        closeButton.frame = NSRect(
            x: bounds.width - Self.edgeMargin - buttonWidth,
            y: buttonY,
            width: buttonWidth,
            height: Self.buttonHeight
        )
        muteButton.frame = closeButton.frame.offsetBy(dx: -(buttonWidth + Self.buttonGap), dy: 0)
        displayButton.frame = muteButton.frame.offsetBy(dx: -(buttonWidth + Self.buttonGap), dy: 0)
        let titleStartX = closeRemoteButton.isHidden ? Self.edgeMargin + 6 : closeRemoteButton.frame.maxX + 8
        let titleEndX = displayButton.frame.minX - 4
        titleLabel.frame = NSRect(x: titleStartX, y: (bounds.height - 15) / 2, width: max(0, titleEndX - titleStartX), height: 15)
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    @objc private func handleClose() {
        onCloseClicked?()
    }

    @objc private func handleCloseRemote() {
        onCloseRemoteClicked?()
    }

    @objc private func handleMute() {
        onMuteClicked?()
    }

    @objc private func handleDisplay() {
        onDisplayClicked?(displayButton)
    }
}

@MainActor
private final class DebugStatsHUDView: NSView {
    private let textLabel = NSTextField(labelWithString: L10n.t("proxy.hud_waiting"))
    var preferredWidth: CGFloat { ceil(textLabel.intrinsicContentSize.width) + 16 }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        textLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        textLabel.textColor = NSColor(calibratedRed: 0.45, green: 0.98, blue: 0.65, alpha: 1.0)
        textLabel.maximumNumberOfLines = 1
        textLabel.lineBreakMode = .byTruncatingTail
        addSubview(textLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let labelHeight = textLabel.intrinsicContentSize.height
        textLabel.frame = NSRect(x: 8, y: floor((bounds.height - labelHeight) / 2),
                                 width: max(0, bounds.width - 16), height: labelHeight)
    }

    func update(with s: VideoStreamTelemetry, status: VideoFrameActivity.Status) {
        let fpsText: String
        switch status {
        case .running: fpsText = "\(s.fps)/\(s.hostFPS) FPS"
        case .waitingForPicture: fpsText = L10n.t("proxy.hud_waiting_picture")
        case .noNewFrames: fpsText = L10n.t("proxy.hud_no_new_frames")
        }
        let bitrateText = status == .running ? String(format: "%.2f Mbps", s.bitrateMbps) : "– Mbps"
        let videoText = String(format: "%@ %d×%d %.2f×", s.codecName, s.encodedWidth, s.encodedHeight, s.scaleRatio)
            + (s.aiEnhanced ? " AI 2×" : "")
        let decodeText = L10n.f("proxy.hud_decode_short", s.avgDecodeMs)
        let gapText = status == .running ? L10n.f("proxy.hud_gap_short", s.maxGapMs) : L10n.t("proxy.hud_gap_idle")
        let frameKB = max(1, s.lastFrameBytes / 1024)
        let frameKind = s.isLastKeyframe ? "I" : "P"
        let text = [fpsText, bitrateText, videoText, decodeText, gapText,
                    "\(s.logicalWidth)×\(s.logicalHeight) pt", "\(frameKB) KB \(frameKind)"].joined(separator: " · ")
        guard textLabel.stringValue != text else { return }
        textLabel.stringValue = text
        superview?.needsLayout = true
    }
}

/// Translucent drop-zone overlay shown while dragging files/images over a remote proxy window.
@MainActor
private final class FileDropOverlayView: NSView {
    private let pill = NSVisualEffectView()
    private let label = NSTextField(labelWithString: L10n.t("proxy.drop_default"))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.14).cgColor
        layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.85).cgColor
        layer?.borderWidth = 2.5
        layer?.cornerRadius = 10

        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 14
        pill.layer?.masksToBounds = true
        addSubview(pill)

        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        pill.addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCount(_ count: Int, targetTitle: String? = nil) {
        let trimmed = (targetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDesc: String
        if trimmed.isEmpty {
            targetDesc = L10n.t("proxy.drop_target_fallback")
        } else {
            targetDesc = L10n.current == .en ? "\"\(trimmed)\"" : "「\(trimmed)」"
        }
        label.stringValue = count > 1 ? L10n.f("proxy.drop_multi", count, targetDesc) : L10n.f("proxy.drop_single", targetDesc)
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let fittingW = ceil(label.intrinsicContentSize.width) + 32
        let pw: CGFloat = min(max(220, fittingW), max(220, bounds.width - 40))
        let ph: CGFloat = 42
        pill.frame = NSRect(x: (bounds.width - pw) / 2, y: (bounds.height - ph) / 2, width: pw, height: ph)
        label.frame = NSRect(x: 12, y: (ph - 20) / 2, width: pw - 24, height: 20)
    }
}
