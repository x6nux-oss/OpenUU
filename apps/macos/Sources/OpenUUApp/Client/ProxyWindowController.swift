import AppKit
import AVFoundation
import Foundation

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
    var usesRemoteWindowSize: Bool { interactiveView.usesRemoteWindowSize }
    private var popoverPlacement: (parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize)?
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

    func closeProgrammatically() {
        isClosingProgrammatically = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if !isClosingProgrammatically, currentWindowID != 0 {
            onWindowClosedByUser?(currentWindowID)
        }
    }

    func windowDidMove(_ notification: Notification) {
        if !isFloatingPopover {
            onWindowMovedByUser?()
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        interactiveView.needsLayout = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        interactiveView.needsLayout = true
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard !isFloatingPopover, !interactiveView.scalesVideoToFit else { return }
        isLiveResizing = true
        resizeStartContentSize = window?.contentView?.bounds.size
        lastSentRemoteResizeSize = nil
        settleAspectTask?.cancel()
        settleAspectTask = nil
    }

    func windowDidResize(_ notification: Notification) {
        guard !isFloatingPopover, isLiveResizing, !isApplyingProgrammaticFrame,
              let win = window, currentWindowID != 0,
              currentWindowID != MultiWindowCaptureManager.fullDesktopWindowID else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRemoteResizeSentAt < 0.075 {
            return
        }
        lastRemoteResizeSentAt = now
        guard let size = win.contentView?.bounds.size else { return }
        if size == resizeStartContentSize || size == lastSentRemoteResizeSize {
            return
        }
        lastSentRemoteResizeSize = size
        bridge.sendResizeWindow(windowID: currentWindowID, width: Float(size.width), height: Float(size.height))
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isFloatingPopover, isLiveResizing, let win = window, currentWindowID != 0 else { return }
        isLiveResizing = false
        lastUserResizeEndedAt = CFAbsoluteTimeGetCurrent()
        let isFullDesktop = currentWindowID == MultiWindowCaptureManager.fullDesktopWindowID
        if !isFullDesktop {
            let finalSize = win.contentView?.bounds.size ?? resizeStartContentSize
            if let finalSize, finalSize != lastSentRemoteResizeSize,
               finalSize != resizeStartContentSize || lastSentRemoteResizeSize != nil {
                lastSentRemoteResizeSize = finalSize
                bridge.sendResizeWindow(
                    windowID: currentWindowID,
                    width: Float(finalSize.width),
                    height: Float(finalSize.height)
                )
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

    func updatePopoverPlacement(parentFrame: NSRect, relX: CGFloat, relY: CGFloat, fallbackSize: CGSize) {
        popoverPlacement = (parentFrame, relX, relY, fallbackSize)
        guard isFloatingPopover, let win = window else { return }
        let targetW = hasAutoSized ? interactiveView.remoteLogicalSize.width : max(50, fallbackSize.width)
        let targetH = hasAutoSized ? interactiveView.remoteLogicalSize.height : max(50, fallbackSize.height)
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
        let logicalW = max(50, CGFloat(width) / 2.0)
        let logicalH = max(50, CGFloat(height) / 2.0)
        let sizeChanged = abs(interactiveView.remoteLogicalSize.width - logicalW) > 2 ||
                          abs(interactiveView.remoteLogicalSize.height - logicalH) > 2
        interactiveView.remoteLogicalSize = CGSize(width: logicalW, height: logicalH)
        guard window?.styleMask.contains(.fullScreen) != true else { return }

        let followsHostSize = !interactiveView.scalesVideoToFit &&
            (isFloatingPopover || windowID == MultiWindowCaptureManager.fullDesktopWindowID)
        let recentlyResizedByUser = isLiveResizing || (CFAbsoluteTimeGetCurrent() - lastUserResizeEndedAt < 0.7)
        if (!hasAutoSized || (followsHostSize && sizeChanged && !recentlyResizedByUser)), let win = window {
            let wasFirstAutoSize = !hasAutoSized
            hasAutoSized = true
            var targetW = logicalW
            var targetH = logicalH
            isApplyingProgrammaticFrame = true
            if isFloatingPopover, let placement = popoverPlacement {
                let x = placement.parentFrame.minX + placement.relX
                let y = placement.parentFrame.maxY - placement.relY - targetH
                let clamped = Self.clampedPopoverFrame(
                    x: x,
                    y: y,
                    width: targetW,
                    height: targetH,
                    parentFrame: placement.parentFrame,
                    fallbackScreen: win.screen
                )
                win.setFrame(clamped, display: true)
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
    private var fitsVideoToWindow = false
    private var isToolbarPinned = false
    private var isDisplayMenuOpen = false
    var remoteWindowID: UInt32 = 0 {
        didSet {
            hoverBar.setFullDesktopMode(remoteWindowID == MultiWindowCaptureManager.fullDesktopWindowID)
            if remoteWindowID != oldValue { needsLayout = true }
        }
    }
    var remoteLogicalSize: CGSize = CGSize(width: 960, height: 680) {
        didSet {
            if remoteLogicalSize != oldValue { needsLayout = true }
        }
    }
    var usesRemoteWindowSize: Bool {
        !isFloatingPopover && remoteWindowID != 0 && remoteWindowID != MultiWindowCaptureManager.fullDesktopWindowID
    }
    var scalesVideoToFit: Bool {
        fitsVideoToWindow || window?.styleMask.contains(.fullScreen) == true
    }
    private var remoteVideoRect: CGRect {
        if scalesVideoToFit {
            return AVMakeRect(aspectRatio: remoteLogicalSize, insideRect: bounds)
        }
        guard usesRemoteWindowSize else { return bounds }
        return CGRect(x: bounds.minX, y: bounds.maxY - remoteLogicalSize.height,
                      width: remoteLogicalSize.width, height: remoteLogicalSize.height)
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
    private var markedTextStorage = NSAttributedString()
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
    private var lastRemotePoint: (x: Float, y: Float) = (0, 0)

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

        dropOverlay.isHidden = true
        addSubview(dropOverlay)
        registerForDraggedTypes([.fileURL])

        renderer.onTelemetryUpdated = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastTelemetry = snapshot
                if self.isDebugHUDEnabled && !self.isFloatingPopover {
                    self.debugHUD.update(with: snapshot, isIdle: false)
                }
            }
        }

        hoverBar.alphaValue = 0
        hoverBar.isHidden = true
        hoverBar.onCloseClicked = { [weak self] in
            self?.window?.close()
        }
        hoverBar.onCloseRemoteClicked = { [weak self] in
            guard let self, self.remoteWindowID != 0,
                  self.remoteWindowID != MultiWindowCaptureManager.fullDesktopWindowID else { return }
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

    func refreshLocalizedStrings() {
        hoverBar.refreshLocalizedStrings()
        if let snap = lastTelemetry {
            let isIdle = (CFAbsoluteTimeGetCurrent() - snap.updatedAt) >= 0.65
            debugHUD.update(with: snap, isIdle: isIdle)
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
                let isIdle = (CFAbsoluteTimeGetCurrent() - snap.updatedAt) >= 0.65
                debugHUD.update(with: snap, isIdle: isIdle)
            }
            hudIdleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDebugHUDEnabled, !self.isFloatingPopover, let snap = self.lastTelemetry else { return }
                    if CFAbsoluteTimeGetCurrent() - snap.updatedAt >= 0.65 {
                        self.debugHUD.update(with: snap, isIdle: true)
                    }
                }
            }
        }
    }

    private enum DisplayAction {
        case fullscreen, fit, pin, refresh, stats, color
        case quality(ClientStreamQuality)
        case statsPosition(VideoHUDPosition)
    }

    private func showDisplayMenu(from button: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let qualityMenu = NSMenu()
        let positionMenu = NSMenu()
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
        add(menu, title: L10n.t("proxy.toolbar_fit"), action: .fit, checked: scalesVideoToFit, enabled: !isFullscreen)
        add(menu, title: L10n.t("proxy.toolbar_pin"), action: .pin, checked: isToolbarPinned)
        menu.addItem(.separator())
        for quality in ClientStreamQuality.allCases {
            add(qualityMenu, title: L10n.t(quality.labelKey), action: .quality(quality), checked: quality == streamQuality)
        }
        let qualityItem = menu.addItem(withTitle: L10n.t("session.video_quality"), action: nil, keyEquivalent: "")
        qualityItem.submenu = qualityMenu
        if SoftwareVideoCodecEnvironment.isAvailable {
            add(menu, title: "VP9 4:4:4", action: .color, checked: prefersChroma444)
        }
        add(menu, title: L10n.t("proxy.toolbar_refresh"), action: .refresh)
        menu.addItem(.separator())
        add(menu, title: L10n.t("settings.debug_hud"), action: .stats, checked: isDebugHUDEnabled)
        for position in VideoHUDPosition.allCases {
            add(positionMenu, title: position.label, action: .statsPosition(position), checked: position == debugHUDPosition)
        }
        let positionItem = menu.addItem(withTitle: L10n.t("settings.hud_position"), action: nil, keyEquivalent: "")
        positionItem.submenu = positionMenu
        isDisplayMenuOpen = true
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.minY - 4), in: button)
        isDisplayMenuOpen = false
        let pointer = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        setHoverBarVisible(pointer.map { bounds.contains($0) && bounds.maxY - $0.y <= 34 } ?? false)
    }

    @objc private func runDisplayAction(_ item: NSMenuItem) {
        guard let action = item.representedObject as? DisplayAction else { return }
        switch action {
        case .fullscreen:
            window?.toggleFullScreen(nil)
        case .fit:
            fitsVideoToWindow.toggle()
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
        case .color:
            onDisplayControl?(ProxyToParentControl(kind: .setVideoPreferences, windowID: remoteWindowID,
                                                   prefersChroma444: !prefersChroma444))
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
        if remoteWindowID != 0 {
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

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let scale = window?.backingScaleFactor, scale > 0 {
            renderer.displayLayer.contentsScale = scale
        }
        renderer.displayLayer.frame = remoteVideoRect
        CATransaction.commit()

        let barWidth = max(0, min(bounds.width - 16, 360))
        let barHeight: CGFloat = 28
        hoverBar.frame = NSRect(
            x: (bounds.width - barWidth) / 2,
            y: bounds.height - barHeight - 6,
            width: barWidth,
            height: barHeight
        )
        debugHUD.frame = debugHUDPosition.frame(
            in: bounds, width: debugHUD.preferredWidth, height: 24,
            topInset: isHoverBarVisible ? barHeight + 10 : 10
        )
        dropOverlay.frame = bounds
    }

    // MARK: - NSDraggingDestination (Drag-and-Drop Files/Images into Remote Window)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isFloatingPopover, remoteWindowID != 0 else { return [] }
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
        guard !isFloatingPopover, remoteWindowID != 0 else { return false }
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

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let nearTop = !isFloatingPopover && (bounds.height - local.y) <= 34
        setHoverBarVisible(nearTop)
        let now = CFAbsoluteTimeGetCurrent()
        guard remoteVideoRect.contains(local), now - lastHoverSentAt >= 0.032 else { return }
        lastHoverSentAt = now
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 0, modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        guard remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        lastClickWindowPoint = event.locationInWindow
        isLocalLeftMouseDown = true
        didStartLocalDragOut = false
        pendingDragOutItems.removeAll()
        activeDraggedOutBlobIDs.removeAll()
        lastDragEvent = event
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        activeRemoteButtons.insert(0)
        onDebugLog?(L10n.f("log.proxy_sent_click", x, y, remoteWindowID))
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 0, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        isLocalLeftMouseDown = false
        let wasForwarded = activeRemoteButtons.remove(0) != nil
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
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 0, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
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
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 0, modifiers: modifierMask(event.modifierFlags))
    }

    /// Receives drag-out file descriptor(s) from Host as soon as the user begins dragging inside the remote window.
    /// Returns `true` if this view accepted the drag-out (either queued while still inside window or started immediately).
    func deliverDragOutItems(_ descriptors: [DragOutItemDescriptor]) -> Bool {
        guard !descriptors.isEmpty, isLocalLeftMouseDown, !didStartLocalDragOut else {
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
        guard !didStartLocalDragOut, !descriptors.isEmpty else { return }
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
            b.sendMouse(windowID: winID, x: 12, y: 12, type: 3, button: 0, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
            b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0)
                b.sendKey(windowID: winID, keyCode: 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0)
                b.sendMouse(windowID: winID, x: 12, y: 12, type: 2, button: 0, clickCount: 0, modifiers: 0)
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
        guard remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        activeRemoteButtons.insert(1)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 1, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard activeRemoteButtons.remove(1) != nil else { return }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 1, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard activeRemoteButtons.contains(1) else { return }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 1, modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        guard remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        activeRemoteButtons.insert(2)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 1, button: 2, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard activeRemoteButtons.remove(2) != nil else { return }
        let (x, y) = remotePoint(from: event)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 2, button: 2, clickCount: UInt32(event.clickCount), modifiers: modifierMask(event.modifierFlags))
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard activeRemoteButtons.contains(2) else { return }
        let (x, y) = remotePoint(from: event)
        lastRemotePoint = (x, y)
        bridge.sendMouse(windowID: remoteWindowID, x: x, y: y, type: 3, button: 2, modifiers: modifierMask(event.modifierFlags))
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
        releaseActiveRemoteButtons()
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

    override func scrollWheel(with event: NSEvent) {
        guard remoteVideoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        let (x, y) = remotePoint(from: event)
        bridge.sendScroll(
            windowID: remoteWindowID,
            x: x,
            y: y,
            deltaX: Float(event.scrollingDeltaX),
            deltaY: Float(event.scrollingDeltaY),
            isContinuous: event.hasPreciseScrollingDeltas,
            modifiers: modifierMask(event.modifierFlags)
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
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
        let mods = event.modifierFlags
        // Shortcuts (Cmd/Ctrl) and control keys bypass IME and go straight as KeyEvents.
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let isControlKey = Self.nonTextControlKeyCodes.contains(event.keyCode)
        if isShortcut || (isControlKey && !hasMarkedText()) {
            // Flush any brand-new local clipboard content BEFORE forwarding Cmd+V so paste is always up-to-date.
            if mods.contains(.command) && event.keyCode == 9 /* V */ {
                onBeforePasteShortcut?()
            }
            bridge.sendKey(
                windowID: remoteWindowID,
                keyCode: Self.normalizedRemoteKeyCode(for: event.keyCode, isShortcut: isShortcut),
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
        let mods = event.modifierFlags
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let isControlKey = Self.nonTextControlKeyCodes.contains(event.keyCode)
        if isShortcut || isControlKey {
            bridge.sendKey(
                windowID: remoteWindowID,
                keyCode: Self.normalizedRemoteKeyCode(for: event.keyCode, isShortcut: isShortcut),
                isDown: false,
                isRepeat: false,
                modifiers: modifierMask(mods)
            )
        }
    }

    override func doCommand(by selector: Selector) {
        // Fallback safety net if AppKit's key-binding / IME system dispatches a newline command instead of insertText,
        // and suppress default NSResponder unhandled-command beep.
        guard !hasMarkedText(), remoteWindowID != 0 else { return }
        if selector == #selector(NSResponder.insertNewline(_:)) ||
           selector == #selector(NSResponder.insertLineBreak(_:)) ||
           selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            let mods = NSApp.currentEvent.map { modifierMask($0.modifierFlags) } ?? 0
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: true, isRepeat: false, modifiers: mods)
            bridge.sendKey(windowID: remoteWindowID, keyCode: 36, isDown: false, isRepeat: false, modifiers: mods)
        }
    }

    // MARK: - NSTextInputClient (Native Local Chinese IME Support)

    func insertText(_ string: Any, replacementRange: NSRange) {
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
        if let attr = string as? NSAttributedString {
            markedTextStorage = attr
        } else if let str = string as? String {
            markedTextStorage = NSAttributedString(string: str)
        }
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
        layer?.cornerRadius = 13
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
        muteButton.contentTintColor = .systemGreen
        muteButton.refusesFirstResponder = true
        muteButton.target = self
        muteButton.action = #selector(handleMute)
        addSubview(muteButton)

        displayButton.bezelStyle = .inline
        displayButton.isBordered = false
        displayButton.imagePosition = .imageOnly
        displayButton.refusesFirstResponder = true
        displayButton.target = self
        displayButton.action = #selector(handleDisplay)
        addSubview(displayButton)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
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

    func refreshLocalizedStrings() {
        closeRemoteButton.image = NSImage(systemSymbolName: "rectangle.badge.xmark", accessibilityDescription: L10n.t("proxy.close_remote_a11y"))
        closeRemoteButton.toolTip = L10n.t("proxy.close_remote_tip")
        closeRemoteButton.setAccessibilityLabel(L10n.t("proxy.close_remote_a11y"))
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("proxy.close_stream_a11y"))
        let displayLabel = L10n.t("proxy.toolbar_display")
        displayButton.image = NSImage(systemSymbolName: "display", accessibilityDescription: displayLabel)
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
        muteButton.image = NSImage(
            systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            accessibilityDescription: muted ? L10n.t("proxy.audio_unmute_a11y") : L10n.t("proxy.audio_mute_a11y")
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
        let buttonWidth: CGFloat = 26
        let btnH: CGFloat = 20
        if !closeRemoteButton.isHidden {
            closeRemoteButton.frame = NSRect(x: 6, y: (bounds.height - btnH) / 2, width: buttonWidth, height: btnH)
        }
        closeButton.frame = NSRect(x: bounds.width - buttonWidth - 6, y: (bounds.height - btnH) / 2, width: buttonWidth, height: btnH)
        muteButton.frame = closeButton.frame.offsetBy(dx: -buttonWidth, dy: 0)
        displayButton.frame = muteButton.frame.offsetBy(dx: -buttonWidth, dy: 0)
        let titleStartX: CGFloat = closeRemoteButton.isHidden ? 12 : buttonWidth + 10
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

    func update(with s: VideoStreamTelemetry, isIdle: Bool) {
        let fpsText = isIdle ? L10n.t("proxy.hud_fps_idle") : "\(s.fps)/\(s.hostFPS) FPS"
        let bitrateText = isIdle ? "0.00 Mbps" : String(format: "%.2f Mbps", s.bitrateMbps)
        let videoText = String(format: "%@ %d×%d %.2f×", s.codecName, s.encodedWidth, s.encodedHeight, s.scaleRatio)
        let decodeText = L10n.f("proxy.hud_decode_short", s.avgDecodeMs)
        let gapText = isIdle ? L10n.t("proxy.hud_gap_idle") : L10n.f("proxy.hud_gap_short", s.maxGapMs)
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
