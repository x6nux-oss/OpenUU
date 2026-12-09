import AppKit
import Foundation

enum RemoteSessionPhase: Equatable {
    case idle
    case connecting
    case connected
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var errorReason: String? {
        if case .error(let msg) = self { return msg }
        return nil
    }
}

enum ClientStreamQuality: UInt32, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case auto = 0
    case standard = 4
    case hd = 3
    case superHD = 2
    case bluRay = 1
    case original = 5

    var id: UInt32 { rawValue }

    var labelKey: String {
        switch self {
        case .auto: "settings.video_quality.auto"
        case .standard: "settings.video_quality.standard"
        case .hd: "settings.video_quality.hd"
        case .superHD: "settings.video_quality.superHD"
        case .bluRay: "settings.video_quality.bluRay"
        case .original: "settings.video_quality.original"
        }
    }
}

/// Represents ONE independent remote Host connection so a single OpenUU Client can simultaneously connect to,
/// monitor, and control MULTIPLE remote Macs side-by-side without window ID or Dock icon collisions!
@MainActor
final class RemotePeerSession: ObservableObject, Identifiable {
    let id: String
    let sessionIndex: Int
    let bridge: OpenUUBridge
    let dockProxyManager: DockProxyManager
    let audioPlayer = AudioStreamPlayer()

    @Published var alias: String
    @Published var target: String
    @Published var port: UInt16
    @Published var phase: RemoteSessionPhase = .idle
    @Published var connectingStartedAt: Date?
    @Published var linkBadge: String = ""
    @Published var statusMessage: String = L10n.t("status.disconnected")
    private var lastLinkTier: StreamNetworkTier?
    private var lastLinkRTT: UInt32 = 0
    @Published var remoteHostName: String = ""
    @Published var remoteApps: [RemoteAppSummary] = []
    @Published var openWindowCount: Int = 0
    @Published var isAudioMuted: Bool = false {
        didSet {
            audioPlayer.setMuted(isAudioMuted)
            broadcastToSessionProxies(ParentToProxyControl(kind: .setAudioMuted, boolValue: isAudioMuted))
            if phase.isConnected {
                bridge.sendAudioControl(enabled: !isAudioMuted, muteHost: muteHostSpeakers)
            }
        }
    }
    @Published private(set) var streamQuality: ClientStreamQuality = .auto
    @Published private(set) var prefersChroma444 = false
    private(set) var clipboardSyncEnabled = true
    private var displayTopology: HostDisplayTopology?
    private var preferredCodec: UInt32 = 0
    private var desktopCapabilities: UInt32 = 0
    private var desktopActionState: UInt32 = 0
    private var desktopChat: DesktopSessionChat?
    private let desktopVoice = DesktopVoiceSession()
    private var switchOfferNonce: String?
    var makeSwitchOffer: (() -> DesktopSwitchOffer?)?
    var onSwitchSidesConnected: (() -> Void)?
    @Published var muteHostSpeakers: Bool = true {
        didSet {
            if phase.isConnected {
                bridge.sendAudioControl(enabled: !isAudioMuted, muteHost: muteHostSpeakers)
            }
        }
    }

    var autoOpenFullDesktopOnConnect: Bool = false
    var showDebugHUD: Bool = false {
        didSet { sendDebugHUDSettings() }
    }
    var debugHUDPosition: VideoHUDPosition = .bottomLeft {
        didSet { sendDebugHUDSettings() }
    }

    private func sendDebugHUDSettings() {
        broadcastToSessionProxies(ParentToProxyControl(
            kind: .setDebugHUD, boolValue: showDebugHUD, debugHUDPosition: debugHUDPosition
        ))
    }

    private var isWanMode: Bool = false
    var knownWindows: [UInt32: WindowTopologyItem] = [:]
    var locallyClosedWindows: Set<UInt32> = []
    var compositedIcons: [String: NSImage] = [:]
    var openedBundleIDs: Set<String> = []
    var windowToBundleID: [UInt32: String] = [:]
    var windowToDockKey: [UInt32: String] = [:]
    private var primaryWindowByBundleID: [String: UInt32] = [:]
    private var lastOpenedBundleID: String?
    private var lastOpenedAtByBundleID: [String: CFAbsoluteTime] = [:]
    private var pendingActivationUntilByAppKey: [String: CFAbsoluteTime] = [:]
    private var activeDragSourceAppKey: String?
    private var earlyUnroutedVideo: [UInt32: [EncodedVideoPacket]] = [:]
    private var earlyFallbackTasks: [UInt32: Task<Void, Never>] = [:]
    private var nextCascadeSlot: Int = 0

    // Callbacks wired by AppState
    var onStateMutated: (() -> Void)?
    var onConnected: ((_ session: RemotePeerSession, _ remoteName: String, _ remoteDeviceID: String) -> Void)?
    var onStatusLog: ((String) -> Void)?
    var onDebugHUDChanged: ((Bool?, VideoHUDPosition?) -> Void)?
    var onRemoteClipboard: ((_ hash: String, _ kind: Int32, _ text: String?, _ mime: String?, _ imgB64: String?) -> Void)?
    var onRemoteClipboardFile: ((URL) -> Void)?
    var onBeforePasteShortcut: (() -> Void)?
    var onPresentNotification: ((_ session: RemotePeerSession, _ bundleID: String, _ appName: String, _ title: String, _ subtitle: String, _ body: String, _ icon: NSImage?) -> Void)?
    var onUpdateDockBadge: ((_ dockKey: String, _ badge: String) -> Void)?

    init(
        id: String,
        sessionIndex: Int,
        alias: String,
        target: String,
        port: UInt16 = 39481,
        dockProxyManager: DockProxyManager,
        wanConfig: WanConfigModel? = nil
    ) {
        self.id = id
        self.sessionIndex = sessionIndex
        self.alias = alias
        self.target = target
        self.port = port
        self.dockProxyManager = dockProxyManager
        self.bridge = OpenUUBridge()
        if let wanConfig {
            self.bridge.setWanConfig(wanConfig)
        }
        setupBridgeCallbacks()
    }

    func dockKey(for subKey: String) -> String {
        "\(id)::\(subKey)"
    }

    private var activeDockKeys: Set<String> {
        var keys = Set(windowToDockKey.values)
        for bid in openedBundleIDs {
            keys.insert(dockKey(for: bid))
        }
        return keys
    }

    private func broadcastToSessionProxies(_ msg: ParentToProxyControl) {
        for key in activeDockKeys {
            dockProxyManager.ipcServer.sendControl(msg, to: key)
        }
    }

    private func recomputeOpenWindowCount() {
        let count = windowToDockKey.keys.filter { winID in
            !locallyClosedWindows.contains(winID) && (knownWindows[winID]?.kind ?? 0) != 2
        }.count
        if openWindowCount != count {
            openWindowCount = count
            onStateMutated?()
        }
    }

    private func setupBridgeCallbacks() {
        desktopVoice.onChange = { [weak self] in
            self?.updateDesktopAction(.voice, enabled: self?.desktopVoice.engaged == true)
        }
        bridge.onStatus = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.statusMessage = L10n.translateCoreMessage(msg)
                self.onStatusLog?("[\(self.alias)] \(L10n.translateCoreMessage(msg))")
                if msg.hasPrefix("connected to host:") {
                    let rawName = msg
                        .replacingOccurrences(of: "connected to host:", with: "")
                        .components(separatedBy: " (")
                        .first?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? self.alias
                    self.remoteHostName = rawName
                    self.connectingStartedAt = nil
                    self.phase = .connected
                    self.audioPlayer.setMuted(self.isAudioMuted)
                    self.bridge.sendAudioControl(enabled: !self.isAudioMuted, muteHost: self.muteHostSpeakers)
                    self.sendVideoPreferences()
                    self.bridge.requestAppList()
                    self.bridge.requestDisplayList()
                    self.bridge.sendDesktopAction(.query)
                    let remoteDevID = self.bridge.getIdentitySnapshot()?.trusted_peers.first?.device_id ?? ""
                    self.onConnected?(self, rawName, remoteDevID)
                    self.onSwitchSidesConnected?()
                    self.onSwitchSidesConnected = nil
                    if self.autoOpenFullDesktopOnConnect {
                        self.autoOpenFullDesktopOnConnect = false
                        self.openFullDesktop()
                    }
                } else if msg.hasPrefix("connect failed:") {
                    let rawReason = msg.replacingOccurrences(of: "connect failed:", with: "").trimmingCharacters(in: .whitespaces)
                    let reason = L10n.translateCoreMessage(rawReason)
                    self.cleanupSessionWindows()
                    self.connectingStartedAt = nil
                    self.phase = .error(reason)
                    self.onStateMutated?()
                } else if msg.contains("disconnected") {
                    self.cleanupSessionWindows()
                    self.connectingStartedAt = nil
                    self.phase = .idle
                    self.resetQualityState()
                    self.onStateMutated?()
                } else if self.phase.isConnecting {
                    self.onStateMutated?()
                }
            }
        }

        bridge.onControlEvent = { [weak self] evt in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                guard let self else { return }
                switch evt.type {
                case "display_topology":
                    if let topology = evt.topology {
                        self.displayTopology = topology
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .setDisplayTopology, displayTopology: topology))
                    }
                case "display_selection_result":
                    if let result = evt.result, !result.ok { self.onStatusLog?(result.error) }
                case "desktop_action":
                    self.handleDesktopAction(evt)
                case "link_quality":
                    let modeRaw = evt.link_mode ?? "lan"
                    let rtt = evt.rtt_ms ?? 0
                    let tier = StreamNetworkTier(rawValue: modeRaw) ?? .lan
                    let wan = tier != .lan
                    if self.isWanMode != wan {
                        self.isWanMode = wan
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .setWanJitterMode, boolValue: wan))
                    }
                    self.lastLinkTier = tier
                    self.lastLinkRTT = rtt
                    self.linkBadge = rtt > 0 ? "\(tier.label) · \(rtt)ms" : tier.label
                    self.onStateMutated?()
                case "cursor":
                    if let kind = evt.kind {
                        self.broadcastToSessionProxies(ParentToProxyControl(kind: .cursorUpdate, cursorKind: kind))
                    }
                case "text_caret":
                    if let windowID = evt.window_id, let appKey = self.windowToDockKey[windowID] {
                        let rect: CGRect?
                        if evt.visible == true, let x = evt.x, let y = evt.y, let width = evt.width, let height = evt.height,
                           x.isFinite, y.isFinite, width.isFinite, height.isFinite, width >= 0, height > 0 {
                            rect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
                        } else { rect = nil }
                        self.dockProxyManager.ipcServer.sendControl(
                            ParentToProxyControl(kind: .textCaret, windowID: windowID, caretRect: rect), to: appKey
                        )
                    }
                case "window_topology":
                    if let windows = evt.windows {
                        let summary = windows.map { "\($0.window_id)(k\($0.kind),\(Int($0.width))x\(Int($0.height)))" }.joined(separator: ",")
                        OpenUULogger.shared.debug("TOPO", "[\(self.alias)] window_topology count=\(windows.count) [\(summary)]")
                        self.reconcileRemoteWindows(windows)
                    }
                case "list_apps_resp":
                    if let apps = evt.apps {
                        self.remoteApps = apps
                        for app in apps {
                            let rawIcon = IconCompositor.decodeBase64PNG(app.icon_png_b64 ?? "")
                            self.compositedIcons[app.bundle_id] = IconCompositor.compositeWithOpenUUBadge(rawIcon)
                        }
                        self.onStateMutated?()
                    }
                case "clipboard_sync":
                    self.onRemoteClipboard?(
                        evt.content_hash ?? "",
                        evt.clip_kind ?? 0,
                        evt.text,
                        evt.mime_type,
                        evt.image_b64
                    )
                case "notification":
                    let bid = evt.app_bundle_id ?? ""
                    let appName = self.remoteApps.first(where: { $0.bundle_id == bid })?.name ?? bid
                    let icon = self.compositedIcons[bid]
                    self.onPresentNotification?(
                        self,
                        bid,
                        "\(appName) · \(self.alias)",
                        evt.title ?? "",
                        evt.subtitle ?? "",
                        evt.body ?? "",
                        icon
                    )
                case "badge_update":
                    let bid = evt.app_bundle_id ?? ""
                    let badge = evt.badge_text ?? ""
                    if !bid.isEmpty {
                        self.onUpdateDockBadge?(self.dockKey(for: bid), badge)
                    }
                case "file_transfer_progress":
                    let winID = evt.window_id ?? 0
                    let blobID = evt.blob_id ?? ""
                    let name = evt.filename ?? "file.bin"
                    let received = evt.received_bytes ?? 0
                    let total = evt.total_bytes ?? 0
                    let state = evt.transfer_state ?? 0
                    if winID == 0xFFFF_FFFE, !blobID.isEmpty,
                       let targetKey = self.activeDragSourceAppKey ?? self.windowToDockKey.values.first {
                        if state == 1 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(
                                    kind: .dragOutStarted,
                                    blobID: blobID,
                                    filename: name,
                                    totalBytes: total
                                ),
                                to: targetKey
                            )
                        } else if state == 2 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(
                                    kind: .dragOutProgress,
                                    blobID: blobID,
                                    filename: name,
                                    receivedBytes: received,
                                    totalBytes: total
                                ),
                                to: targetKey
                            )
                        } else if state == 3 {
                            self.dockProxyManager.ipcServer.sendControl(
                                ParentToProxyControl(kind: .dragOutFailed, blobID: blobID),
                                to: targetKey
                            )
                        }
                    }
                case "file_drop":
                    if let path = evt.local_path, !path.isEmpty {
                        let url = URL(fileURLWithPath: path)
                        let winID = evt.window_id ?? 0
                        let blobID = evt.blob_id ?? ""
                        let total = evt.total_bytes ?? 0
                        if winID == 0xFFFF_FFFE {
                            if let targetKey = self.activeDragSourceAppKey ?? self.windowToDockKey.values.first {
                                self.dockProxyManager.ipcServer.sendControl(
                                    ParentToProxyControl(
                                        kind: .dragOutCompleted,
                                        blobID: blobID,
                                        filePath: path,
                                        totalBytes: total
                                    ),
                                    to: targetKey
                                )
                            } else {
                                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                            }
                        } else {
                            self.onRemoteClipboardFile?(url)
                        }
                    }
                default:
                    break
                }
                }
            }
        }

        let ipc = dockProxyManager.ipcServer
        let sid = self.id
        bridge.onVideoFrame = { [weak self] packet in
            // Lock-only direct forwarding onto the child proxy's Unix socket (zero `@MainActor` hop at 60fps).
            if ipc.forwardVideoPacketFast(sessionID: sid, packet: packet) {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleUnroutedVideoPacket(packet)
            }
        }

        let player = audioPlayer
        bridge.onAudioFrame = { [weak self] packet in
            if packet.flags & 0x04 != 0 {
                Task { @MainActor in self?.desktopVoice.receive(packet) }
            } else {
                player.enqueue(packet)
            }
        }
    }

    // MARK: - Child Proxy IPC Lifecycle & Input Forwarding

    func handleProxyConnected(appKey: String) {
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(
                kind: .syncInitialState,
                boolValue: showDebugHUD,
                secondBoolValue: isAudioMuted,
                thirdBoolValue: isWanMode,
                debugHUDPosition: debugHUDPosition,
                streamQuality: streamQuality,
                prefersChroma444: prefersChroma444,
                clipboardSyncEnabled: clipboardSyncEnabled,
                displayTopology: displayTopology,
                preferredCodec: preferredCodec,
                desktopCapabilities: desktopCapabilities,
                desktopActionState: desktopActionState
            ),
            to: appKey
        )
        for (winID, boundKey) in windowToDockKey where boundKey == appKey && !locallyClosedWindows.contains(winID) {
            if let item = knownWindows[winID] {
                sendTopologySpec(for: item, to: appKey)
            }
        }
        if let until = pendingActivationUntilByAppKey[appKey], CFAbsoluteTimeGetCurrent() <= until {
            let hasHostedWindow = windowToDockKey.values.contains(appKey)
            if hasHostedWindow {
                pendingActivationUntilByAppKey.removeValue(forKey: appKey)
            }
            if dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                dockProxyManager.activateAndFocus(appKey: appKey, retryUntilFrontmost: true)
            }
        }
    }

    func handleProxyControlMessage(appKey: String, msg: ProxyToParentControl) {
        switch msg.kind {
        case .videoFeedback:
            guard phase.isConnected, let windowID = msg.windowID,
                  windowToDockKey[windowID] == appKey, let feedback = msg.videoFeedback else { return }
            bridge.sendVideoFeedback(windowID: windowID, feedback)
        case .requestVideoKeyframe:
            guard phase.isConnected, let windowID = msg.windowID,
                  windowToDockKey[windowID] == appKey else { return }
            bridge.requestKeyframe(windowID: windowID)
        case .mouse:
            guard let winID = msg.windowID, let mType = msg.mouseType else { return }
            if mType == 1 {
                activeDragSourceAppKey = appKey
            }
            bridge.sendMouse(
                windowID: winID,
                x: msg.x ?? 0,
                y: msg.y ?? 0,
                type: mType,
                button: msg.button ?? 0,
                clickCount: msg.clickCount ?? 1,
                modifiers: msg.modifiers ?? 0
            )

        case .scroll:
            guard let winID = msg.windowID else { return }
            bridge.sendScroll(
                windowID: winID,
                x: msg.x ?? 0,
                y: msg.y ?? 0,
                deltaX: msg.deltaX ?? 0,
                deltaY: msg.deltaY ?? 0,
                isContinuous: msg.isContinuous ?? true,
                modifiers: msg.modifiers ?? 0
            )

        case .key:
            guard let winID = msg.windowID, let keyCode = msg.keyCode else { return }
            bridge.sendKey(
                windowID: winID,
                keyCode: keyCode,
                isDown: msg.isDown ?? false,
                isRepeat: msg.isRepeat ?? false,
                modifiers: msg.modifiers ?? 0
            )

        case .textCommit:
            guard let winID = msg.windowID, let text = msg.text, !text.isEmpty else { return }
            bridge.sendTextCommit(windowID: winID, text: text)

        case .resizeWindow:
            guard let winID = msg.windowID, let w = msg.width, let h = msg.height else { return }
            bridge.sendResizeWindow(windowID: winID, width: w, height: h)

        case .fileDrop:
            guard let winID = msg.windowID, let paths = msg.filePaths else { return }
            let rx = msg.x ?? 0
            let ry = msg.y ?? 0
            for path in paths {
                bridge.sendFileBlob(windowID: winID, x: rx, y: ry, fileURL: URL(fileURLWithPath: path))
            }

        case .beforePasteShortcut:
            if clipboardSyncEnabled { onBeforePasteShortcut?() }

        case .toggleAudioMute:
            isAudioMuted.toggle()

        case .setDebugHUD:
            guard let windowID = msg.windowID, windowToDockKey[windowID] == appKey else { return }
            onDebugHUDChanged?(msg.debugHUDVisible, msg.debugHUDPosition)

        case .setVideoPreferences:
            guard phase.isConnected, let windowID = msg.windowID, windowToDockKey[windowID] == appKey else { return }
            if let quality = msg.streamQuality { setStreamQuality(quality) }
            if let prefer444 = msg.prefersChroma444,
               SoftwareVideoCodecEnvironment.isAvailable || SoftwareVideoCodecEnvironment.isAvailable(.av1) {
                setPrefersChroma444(prefer444)
            }
            if let codec = msg.preferredCodec, [UInt32(0), 1, 2, 3, 4, 5].contains(codec),
               SoftwareVideoCodec(rawValue: UInt8(clamping: codec)).map({ SoftwareVideoCodecEnvironment.isAvailable($0) }) ?? true {
                preferredCodec = codec
                sendVideoPreferences()
            }

        case .selectDisplay:
            guard phase.isConnected, let requestWindowID = msg.windowID,
                  MultiWindowCaptureManager.isDesktopWindowID(requestWindowID),
                  windowToDockKey[requestWindowID] == appKey,
                  let id = msg.displayID, let displayTopology else { return }
            if id == MultiWindowCaptureManager.allDisplaysSelectionID {
                guard displayTopology.capabilities.select_display, msg.displayMode == nil else { return }
                bridge.selectDisplay(id)
                return
            }
            guard let display = displayTopology.displays.first(where: { $0.display_id == id }) else { return }
            if let mode = msg.displayMode {
                guard displayTopology.capabilities.set_resolution, display.modes.contains(mode) else { return }
            } else if !displayTopology.capabilities.select_display { return }
            bridge.selectDisplay(id, mode: msg.displayMode)

        case .openFullDesktop:
            guard phase.isConnected, let id = msg.windowID, windowToDockKey[id] == appKey else { return }
            openFullDesktop()

        case .desktopAction:
            guard phase.isConnected, let id = msg.windowID, windowToDockKey[id] == appKey,
                  let action = msg.desktopAction, desktopCapabilities & action.capability != 0 else { return }
            switch action {
            case .chat:
                sessionChat().show()
            case .voice:
                desktopVoice.toggle(over: bridge)
            case .switchSides:
                if let offer = makeSwitchOffer?(), let text = offer.encode(), bridge.sendDesktopAction(.switchSides, text: text) {
                    switchOfferNonce = offer.nonce
                }
            case .lock, .restart, .lockOnDisconnect, .virtualDisplay, .blockLocalInput, .privacy:
                bridge.sendDesktopAction(action, enabled: msg.desktopActionEnabled == true)
            default:
                break
            }

        case .setClipboardSync:
            guard phase.isConnected, let windowID = msg.windowID, windowToDockKey[windowID] == appKey,
                  let enabled = msg.clipboardSyncEnabled else { return }
            clipboardSyncEnabled = enabled
            broadcastToSessionProxies(ParentToProxyControl(kind: .setClipboardSync, clipboardSyncEnabled: enabled))

        case .cancelIncomingBlob:
            if let blobID = msg.blobID, !blobID.isEmpty {
                OpenUUBridge.cancelIncomingBlob(blobID: blobID)
            }

        case .debugLog:
            if let text = msg.text, !text.isEmpty {
                onStatusLog?("[\(alias)] \(text)")
            }

        case .windowClosedByUser:
            guard let closedID = msg.windowID else { return }
            handleWindowClosedByUser(closedID: closedID)

        case .firstWindowShown:
            let hasPending = (pendingActivationUntilByAppKey[appKey] ?? 0) >= CFAbsoluteTimeGetCurrent()
            if hasPending || dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                pendingActivationUntilByAppKey.removeValue(forKey: appKey)
                dockProxyManager.activateAndFocus(
                    appKey: appKey,
                    windowID: msg.windowID,
                    retryUntilFrontmost: hasPending
                )
            }

        default:
            break
        }
    }

    private func handleWindowClosedByUser(closedID: UInt32) {
        locallyClosedWindows.insert(closedID)
        unbindWindow(closedID, sendCloseToChild: false)
        dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(closedID)"))

        let childIDs = knownWindows.values
            .filter { $0.parent_window_id == closedID }
            .map(\.window_id)
        for childID in childIDs {
            locallyClosedWindows.insert(childID)
            windowToBundleID.removeValue(forKey: childID)
            unbindWindow(childID, sendCloseToChild: true)
            dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(childID)"))
        }

        bridge.stopRemoteSession(windowID: closedID)
        if let bid = windowToBundleID.removeValue(forKey: closedID) {
            if primaryWindowByBundleID[bid] == closedID {
                primaryWindowByBundleID.removeValue(forKey: bid)
            }
            let bidStillHasOpenWindows = windowToBundleID.contains { (wid, mappedBid) in
                mappedBid == bid && !locallyClosedWindows.contains(wid)
            }
            if !bidStillHasOpenWindows {
                primaryWindowByBundleID.removeValue(forKey: bid)
                openedBundleIDs.remove(bid)
                dockProxyManager.removeDockIcon(for: dockKey(for: bid))
            }
        }
        if MultiWindowCaptureManager.isDesktopWindowID(closedID),
           !windowToDockKey.keys.contains(where: { MultiWindowCaptureManager.isDesktopWindowID($0) }) {
            openedBundleIDs.remove(MultiWindowCaptureManager.fullDesktopBundleID)
            dockProxyManager.removeDockIcon(for: dockKey(for: MultiWindowCaptureManager.fullDesktopBundleID))
        }
        recomputeOpenWindowCount()
    }

    private func handleUnroutedVideoPacket(_ packet: EncodedVideoPacket) {
        let winID = packet.windowID
        guard !locallyClosedWindows.contains(winID) else { return }

        if let existingKey = windowToDockKey[winID] {
            dockProxyManager.ipcServer.sendVideoPacket(packet, to: existingKey, sessionID: id)
            return
        }

        if MultiWindowCaptureManager.isDesktopWindowID(winID) {
            let desktopBid = MultiWindowCaptureManager.fullDesktopBundleID
            let desktopKey = dockKey(for: desktopBid)
            let desktopTitle = remoteApps.first(where: { $0.bundle_id == desktopBid })?.name ?? L10n.f("device.full_desktop_short", alias)
            let icon = compositedIcons[desktopBid] ?? IconCompositor.compositeWithOpenUUBadge(
                NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: L10n.t("device.full_desktop_a11y"))
            )
            compositedIcons[desktopBid] = icon
            openedBundleIDs.insert(desktopBid)
            windowToBundleID[winID] = desktopBid
            dockProxyManager.ensureDockIcon(for: desktopKey, title: desktopTitle, compositedIcon: icon)
            bindWindow(winID, to: desktopKey)
            dockProxyManager.ipcServer.sendVideoPacket(packet, to: desktopKey, sessionID: id)
            recomputeOpenWindowCount()
            return
        }

        // Hold early packets briefly (~0–150ms) until `window_topology` announces exact window kind/title/icon.
        let isKeyframe = (packet.flags & 1) != 0
        var list = earlyUnroutedVideo[winID] ?? []
        if isKeyframe {
            list.removeAll(keepingCapacity: true)
        }
        if list.count < 60 {
            list.append(packet)
        }
        earlyUnroutedVideo[winID] = list

        if earlyFallbackTasks[winID] == nil {
            earlyFallbackTasks[winID] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled else { return }
                self.earlyFallbackTasks.removeValue(forKey: winID)
                guard !self.locallyClosedWindows.contains(winID),
                      self.windowToDockKey[winID] == nil,
                      let queued = self.earlyUnroutedVideo.removeValue(forKey: winID),
                      !queued.isEmpty else {
                    return
                }
                let fallbackBid = self.lastOpenedBundleID
                    ?? self.openedBundleIDs.first
                    ?? "remote"
                let appKey = self.dockKey(for: fallbackBid)
                let appTitle = self.remoteApps.first(where: { $0.bundle_id == fallbackBid })?.name ?? L10n.t("device.remote_window")
                let icon = self.compositedIcons[fallbackBid] ?? IconCompositor.compositeWithOpenUUBadge(nil)
                self.dockProxyManager.ensureDockIcon(for: appKey, title: appTitle, compositedIcon: icon)
                self.windowToBundleID[winID] = fallbackBid
                self.bindWindow(winID, to: appKey)
                for pkt in queued {
                    self.dockProxyManager.ipcServer.sendVideoPacket(pkt, to: appKey, sessionID: self.id)
                }
                self.recomputeOpenWindowCount()
            }
        }
    }

    private func bindWindow(_ windowID: UInt32, to appKey: String) {
        if let prevKey = windowToDockKey[windowID], prevKey != appKey {
            dockProxyManager.ipcServer.sendControl(
                ParentToProxyControl(kind: .closeWindow, windowID: windowID),
                to: prevKey
            )
            dockProxyManager.noteWindowUnbound(windowID: windowID, from: prevKey)
        }
        windowToDockKey[windowID] = appKey
        dockProxyManager.noteWindowBound(windowID: windowID, to: appKey)
        dockProxyManager.ipcServer.bindWindowRoute(sessionID: id, windowID: windowID, to: appKey)
    }

    private func unbindWindow(_ windowID: UInt32, sendCloseToChild: Bool) {
        earlyFallbackTasks.removeValue(forKey: windowID)?.cancel()
        earlyUnroutedVideo.removeValue(forKey: windowID)
        dockProxyManager.ipcServer.unbindWindowRoute(sessionID: id, windowID: windowID)
        if let appKey = windowToDockKey.removeValue(forKey: windowID) {
            dockProxyManager.noteWindowUnbound(windowID: windowID, from: appKey)
            if sendCloseToChild {
                dockProxyManager.ipcServer.sendControl(
                    ParentToProxyControl(kind: .closeWindow, windowID: windowID),
                    to: appKey
                )
            }
        }
    }

    // MARK: - Session Connection & App Launch API

    func connect(password: String, autoOpenDesktop: Bool = false) {
        autoOpenFullDesktopOnConnect = autoOpenDesktop
        resetQualityState()
        displayTopology = nil
        connectingStartedAt = Date()
        phase = .connecting
        lastLinkTier = nil
        lastLinkRTT = 0
        statusMessage = L10n.f("status.connecting_target", DeviceCodeFormatter.formatInput(target))
        linkBadge = L10n.t("status.handshaking")
        onStateMutated?()
        _ = bridge.connectSmart(target: target, defaultPort: port, pin: password)
    }

    func disconnect() {
        bridge.disconnect()
        cleanupSessionWindows()
        connectingStartedAt = nil
        phase = .idle
        resetQualityState()
        lastLinkTier = nil
        lastLinkRTT = 0
        linkBadge = ""
        onStatusLog?(L10n.f("log.session_disconnected", alias))
    }

    func refreshLocalizedStrings() {
        if let tier = lastLinkTier {
            linkBadge = lastLinkRTT > 0 ? "\(tier.label) · \(lastLinkRTT)ms" : tier.label
        } else if phase.isConnecting {
            linkBadge = L10n.t("status.handshaking")
        }
        if case .idle = phase {
            statusMessage = L10n.t("status.disconnected")
        }
        broadcastToSessionProxies(ParentToProxyControl(kind: .setLanguage, stringValue: AppLanguageManager.shared.selection.rawValue))
    }

    func setStreamQuality(_ quality: ClientStreamQuality) {
        guard streamQuality != quality else { return }
        streamQuality = quality
        guard phase.isConnected else { return }
        sendVideoPreferences()
    }

    func setPrefersChroma444(_ enabled: Bool) {
        guard prefersChroma444 != enabled else { return }
        prefersChroma444 = enabled
        if phase.isConnected {
            sendVideoPreferences()
        }
    }

    private func sendVideoPreferences() {
        bridge.sendStreamQuality(qualityMode: streamQuality.rawValue, prefer444: prefersChroma444, preferredCodec: preferredCodec)
        broadcastToSessionProxies(ParentToProxyControl(
            kind: .setVideoPreferences, streamQuality: streamQuality, prefersChroma444: prefersChroma444,
            preferredCodec: preferredCodec
        ))
    }

    private func resetQualityState() {
        streamQuality = .auto
        preferredCodec = 0
        desktopCapabilities = 0
        desktopActionState = 0
        desktopChat?.reset()
        desktopChat = nil
        desktopVoice.stop()
        switchOfferNonce = nil
        onSwitchSidesConnected = nil
    }

    private func sessionChat() -> DesktopSessionChat {
        if let desktopChat { return desktopChat }
        let chat = DesktopSessionChat()
        chat.onSend = { [weak self] in self?.bridge.sendDesktopAction(.chat, text: $0) == true }
        desktopChat = chat
        return chat
    }

    private func handleDesktopAction(_ event: ControlEventMessage) {
        guard phase.isConnected, let action = event.action_kind else { return }
        switch action {
        case .capabilities:
            desktopCapabilities = event.action_capabilities ?? 0
        case .lockOnDisconnect, .virtualDisplay, .blockLocalInput, .privacy:
            if event.action_enabled == true { desktopActionState |= action.capability }
            else { desktopActionState &= ~action.capability }
        case .chat:
            if let text = event.action_text, !text.isEmpty { sessionChat().receive(text) }
            return
        case .voice, .voiceResponse:
            let enabled = event.action_enabled == true
            Task { await desktopVoice.handle(action, enabled: enabled, bridge: bridge) }
            return
        case .switchSidesComplete:
            guard let switchOfferNonce, switchOfferNonce == event.action_text else { return }
            self.switchOfferNonce = nil
            if event.action_enabled == true { disconnect() }
            return
        case .result:
            if let text = event.action_text, !text.isEmpty { onStatusLog?(text) }
            return
        default:
            return
        }
        broadcastToSessionProxies(ParentToProxyControl(kind: .desktopCapabilities,
            desktopCapabilities: desktopCapabilities, desktopActionState: desktopActionState))
    }

    private func updateDesktopAction(_ action: DesktopSessionAction, enabled: Bool) {
        if enabled { desktopActionState |= action.capability }
        else { desktopActionState &= ~action.capability }
        broadcastToSessionProxies(ParentToProxyControl(kind: .desktopCapabilities,
            desktopCapabilities: desktopCapabilities, desktopActionState: desktopActionState))
    }

    func clearError() {
        if case .error = phase {
            phase = .idle
            onStateMutated?()
        }
    }

    func elapsedConnectingSeconds(at now: Date = Date()) -> Int {
        guard let start = connectingStartedAt else { return 0 }
        return max(0, Int(now.timeIntervalSince(start)))
    }

    func refreshApps() {
        bridge.requestAppList()
    }

    func findRemoteApp(bundleID: String) -> RemoteAppSummary? {
        if let exact = remoteApps.first(where: { $0.bundle_id == bundleID }) {
            return exact
        }
        return remoteApps.first(where: { $0.bundle_id.caseInsensitiveCompare(bundleID) == .orderedSame })
    }

    func openAppByBundleID(_ bundleID: String, fallbackName: String = "", fromNotification: Bool = false) {
        if let existing = findRemoteApp(bundleID: bundleID) {
            openApp(existing, fromNotification: fromNotification)
            return
        }
        let cleanTitle = fallbackName
            .replacingOccurrences(of: " · \(alias)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = RemoteAppSummary(
            bundle_id: bundleID,
            name: cleanTitle.isEmpty ? bundleID : cleanTitle,
            pid: 0,
            window_count: 1,
            icon_png_b64: nil
        )
        openApp(fallback, fromNotification: fromNotification)
        refreshApps()
    }

    func openApp(_ app: RemoteAppSummary, fromNotification: Bool = false) {
        locallyClosedWindows.removeAll()
        openedBundleIDs.insert(app.bundle_id)
        lastOpenedBundleID = app.bundle_id
        lastOpenedAtByBundleID[app.bundle_id] = CFAbsoluteTimeGetCurrent()
        let icon = compositedIcons[app.bundle_id] ?? IconCompositor.compositeWithOpenUUBadge(
            IconCompositor.decodeBase64PNG(app.icon_png_b64 ?? "")
        )
        compositedIcons[app.bundle_id] = icon

        let appKey = dockKey(for: app.bundle_id)
        pendingActivationUntilByAppKey[appKey] = CFAbsoluteTimeGetCurrent() + (fromNotification ? 5.0 : 3.5)
        dockProxyManager.ensureDockIcon(for: appKey, title: app.name, compositedIcon: icon)
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(
                kind: .syncInitialState,
                boolValue: showDebugHUD,
                stringValue: "clear_suppressed",
                secondBoolValue: isAudioMuted,
                thirdBoolValue: isWanMode,
                debugHUDPosition: debugHUDPosition,
                streamQuality: streamQuality,
                prefersChroma444: prefersChroma444,
                clipboardSyncEnabled: clipboardSyncEnabled,
                displayTopology: displayTopology,
                preferredCodec: preferredCodec,
                desktopCapabilities: desktopCapabilities,
                desktopActionState: desktopActionState
            ),
            to: appKey
        )
        dockProxyManager.activateAndFocus(appKey: appKey, retryUntilFrontmost: true)
        bridge.startRemoteSession(bundleID: app.bundle_id, windowID: 0)
        onStatusLog?(L10n.f("log.session_opening_app", alias, app.name))
    }

    func openFullDesktop() {
        if let desktopApp = remoteApps.first(where: { $0.bundle_id == MultiWindowCaptureManager.fullDesktopBundleID }) {
            openApp(desktopApp)
        } else {
            let icon = IconCompositor.compositeWithOpenUUBadge(
                NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: L10n.t("device.full_desktop_a11y"))
            )
            compositedIcons[MultiWindowCaptureManager.fullDesktopBundleID] = icon
            let fallback = RemoteAppSummary(
                bundle_id: MultiWindowCaptureManager.fullDesktopBundleID,
                name: L10n.f("device.full_desktop_short", alias),
                pid: 0,
                window_count: 1,
                icon_png_b64: nil
            )
            openApp(fallback)
        }
    }

    func cleanupSessionWindows() {
        audioPlayer.stop()
        remoteApps = []
        linkBadge = ""
        isWanMode = false
        for task in earlyFallbackTasks.values {
            task.cancel()
        }
        earlyFallbackTasks.removeAll()
        earlyUnroutedVideo.removeAll()
        dockProxyManager.ipcServer.unbindAllRoutes(forSession: id)

        let allKeysToClose = activeDockKeys.union(
            knownWindows.keys.map { dockKey(for: "win-\($0)") }
        )
        for key in allKeysToClose {
            dockProxyManager.removeDockIcon(for: key)
        }

        windowToDockKey.removeAll()
        knownWindows.removeAll()
        windowToBundleID.removeAll()
        primaryWindowByBundleID.removeAll()
        openedBundleIDs.removeAll()
        lastOpenedBundleID = nil
        lastOpenedAtByBundleID.removeAll()
        pendingActivationUntilByAppKey.removeAll()
        activeDragSourceAppKey = nil
        nextCascadeSlot = 0
        openWindowCount = 0
    }

    // MARK: - Window Topology & Per-App Proxy Routing

    private func displayWindowTitle(_ rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("device.remote_window") : trimmed
    }

    private func resolveCompositedIcon(for item: WindowTopologyItem) -> NSImage {
        if let customB64 = item.icon_png_b64, !customB64.isEmpty,
           let raw = IconCompositor.decodeBase64PNG(customB64) {
            return IconCompositor.compositeWithOpenUUBadge(raw)
        }
        if let bid = windowToBundleID[item.window_id],
           let icon = compositedIcons[bid] {
            return icon
        }
        if item.parent_window_id != 0,
           let bid = windowToBundleID[item.parent_window_id],
           let icon = compositedIcons[bid] {
            return icon
        }
        if let app = remoteApps.first(where: { !$0.name.isEmpty && (item.title == $0.name || item.title.hasPrefix($0.name)) }),
           let icon = compositedIcons[app.bundle_id] {
            return icon
        }
        if let first = compositedIcons.values.first {
            return first
        }
        return IconCompositor.compositeWithOpenUUBadge(nil)
    }

    private func bindBundleID(for item: WindowTopologyItem) {
        if windowToBundleID[item.window_id] != nil { return }
        if MultiWindowCaptureManager.isDesktopWindowID(item.window_id) {
            windowToBundleID[item.window_id] = MultiWindowCaptureManager.fullDesktopBundleID
            return
        }
        if item.parent_window_id != 0, let parentBid = windowToBundleID[item.parent_window_id] {
            windowToBundleID[item.window_id] = parentBid
            return
        }
        if let app = remoteApps.first(where: {
            openedBundleIDs.contains($0.bundle_id) && !$0.name.isEmpty &&
            (item.title == $0.name || item.title.hasPrefix($0.name))
        }) {
            windowToBundleID[item.window_id] = app.bundle_id
            return
        }
        let nonDesktopOpened = openedBundleIDs.subtracting([MultiWindowCaptureManager.fullDesktopBundleID])
        if nonDesktopOpened.count == 1, let sole = nonDesktopOpened.first {
            windowToBundleID[item.window_id] = sole
            return
        }
        if openedBundleIDs.count == 1, let sole = openedBundleIDs.first {
            windowToBundleID[item.window_id] = sole
            return
        }
        if let last = lastOpenedBundleID, openedBundleIDs.contains(last) {
            let alreadyBound = windowToBundleID.values.contains(last)
            if !alreadyBound || item.kind == 0 {
                windowToBundleID[item.window_id] = last
            }
        }
    }

    private func pickPreferredClientPrimaryWindow(candidates: [WindowTopologyItem], bundleID: String) -> WindowTopologyItem? {
        guard !candidates.isEmpty else { return nil }
        let appName = remoteApps.first(where: { $0.bundle_id == bundleID })?.name ?? ""
        return candidates.max { a, b in
            let aMainApp = (a.icon_png_b64 ?? "").isEmpty
            let bMainApp = (b.icon_png_b64 ?? "").isEmpty
            if aMainApp != bMainApp { return !aMainApp && bMainApp }

            if !appName.isEmpty {
                let aTitle = a.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let bTitle = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let aExact = aTitle == appName
                let bExact = bTitle == appName
                if aExact != bExact { return !aExact && bExact }
                let aPrefix = aTitle.hasPrefix(appName)
                let bPrefix = bTitle.hasPrefix(appName)
                if aPrefix != bPrefix { return !aPrefix && bPrefix }
            }

            return (a.width * a.height) < (b.width * b.height)
        }
    }

    private func sendTopologySpec(for item: WindowTopologyItem, to appKey: String) {
        let myArea = item.width * item.height
        let isOverlayPreview = (item.kind == 2) && knownWindows.values.contains { other in
            other.window_id != item.window_id &&
            other.kind == 2 &&
            other.parent_window_id == item.parent_window_id &&
            (other.width * other.height) > myArea + 100
        }
        let hostOffset = Float((sessionIndex % 5) * 48)
        let winOffset = Float((nextCascadeSlot % 8) * 32)
        let spec = ParentToProxyWindowSpec(
            windowID: item.window_id,
            title: displayWindowTitle(item.title),
            kind: item.kind,
            parentWindowID: item.parent_window_id,
            relX: item.rel_x,
            relY: item.rel_y,
            width: item.width,
            height: item.height,
            isOverlayPreview: isOverlayPreview,
            suggestedOriginX: 180 + hostOffset + winOffset,
            suggestedOriginY: 220 - winOffset,
            scalePreferenceKey: item.kind != 2 && !MultiWindowCaptureManager.isDesktopWindowID(item.window_id)
                ? windowToBundleID[item.window_id].map { "\(id)|\($0)" } : nil
        )
        dockProxyManager.ipcServer.sendControl(
            ParentToProxyControl(kind: .windowTopologyItem, windowSpec: spec),
            to: appKey
        )
    }

    private func reconcileRemoteWindows(_ remoteWindows: [WindowTopologyItem]) {
        let activeIDs = Set(remoteWindows.map(\.window_id))
        locallyClosedWindows = locallyClosedWindows.intersection(activeIDs)

        let trackedIDs = Set(knownWindows.keys).union(windowToDockKey.keys)
        for winID in trackedIDs where !activeIDs.contains(winID) {
            knownWindows.removeValue(forKey: winID)
            unbindWindow(winID, sendCloseToChild: true)
            dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(winID)"))
            if let bid = windowToBundleID.removeValue(forKey: winID) {
                if primaryWindowByBundleID[bid] == winID {
                    primaryWindowByBundleID.removeValue(forKey: bid)
                }
                if !windowToBundleID.values.contains(bid) {
                    primaryWindowByBundleID.removeValue(forKey: bid)
                    openedBundleIDs.remove(bid)
                    dockProxyManager.removeDockIcon(for: dockKey(for: bid))
                }
            }
        }

        // Bind primary windows first so child/secondary windows inherit `parent_window_id`'s bundle ID.
        for item in remoteWindows where item.kind == 0 {
            bindBundleID(for: item)
        }
        for item in remoteWindows where item.kind != 0 {
            bindBundleID(for: item)
        }

        let prevPrimaryByBundle = primaryWindowByBundleID
        let normalByBundle = Dictionary(grouping: remoteWindows.filter { $0.kind == 0 || $0.kind == 1 }) { item in
            windowToBundleID[item.window_id] ?? ""
        }
        for existingBid in Array(primaryWindowByBundleID.keys) {
            if (normalByBundle[existingBid] ?? []).isEmpty {
                primaryWindowByBundleID.removeValue(forKey: existingBid)
            }
        }
        for (bid, normals) in normalByBundle where !bid.isEmpty && bid != MultiWindowCaptureManager.fullDesktopBundleID {
            let bundleAppKey = dockKey(for: bid)
            // Keep an already-hosted bundle primary sticky so a live window never hops between proxy processes!
            if let sticky = normals.first(where: { windowToDockKey[$0.window_id] == bundleAppKey }) {
                primaryWindowByBundleID[bid] = sticky.window_id
                continue
            }
            let unhostedNormals = normals.filter { windowToDockKey[$0.window_id] == nil }
            if let explicitPrimary = unhostedNormals.first(where: { $0.kind == 0 }) {
                primaryWindowByBundleID[bid] = explicitPrimary.window_id
            } else if let elected = pickPreferredClientPrimaryWindow(candidates: unhostedNormals, bundleID: bid) {
                primaryWindowByBundleID[bid] = elected.window_id
            }
        }

        // First pass: normal windows (`kind == 0 || kind == 1` and full desktop)
        var newlyAnnouncedNormalIDs: [UInt32] = []
        for item in remoteWindows where item.kind != 2 {
            let prevItem = knownWindows[item.window_id]
            let wasPreviouslyKnown = prevItem != nil
            knownWindows[item.window_id] = item

            guard !locallyClosedWindows.contains(item.window_id) else { continue }

            let dockTitle = displayWindowTitle(item.title)
            let bid = windowToBundleID[item.window_id]

            if MultiWindowCaptureManager.isDesktopWindowID(item.window_id) {
                let desktopBid = MultiWindowCaptureManager.fullDesktopBundleID
                let key = dockKey(for: desktopBid)
                let icon = compositedIcons[desktopBid] ?? resolveCompositedIcon(for: item)
                openedBundleIDs.insert(desktopBid)
                dockProxyManager.ensureDockIcon(for: key, title: dockTitle, compositedIcon: icon)
                if windowToDockKey[item.window_id] == nil {
                    nextCascadeSlot += 1
                }
                bindWindow(item.window_id, to: key)
                sendTopologySpec(for: item, to: key)
                flushEarlyVideoIfAny(for: item.window_id, to: key)
                continue
            }

            let targetKey: String
            if let stickyKey = windowToDockKey[item.window_id] {
                targetKey = stickyKey
            } else if let bid, primaryWindowByBundleID[bid] == item.window_id {
                targetKey = dockKey(for: bid)
            } else {
                targetKey = dockKey(for: "win-\(item.window_id)")
            }

            if let bid, targetKey == dockKey(for: bid) {
                dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(item.window_id)"))
                let prevPrimaryID = prevPrimaryByBundle[bid]
                openedBundleIDs.insert(bid)
                if let b64 = item.icon_png_b64, !b64.isEmpty {
                    let icon = resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                    if b64 != prevItem?.icon_png_b64 || prevPrimaryID != item.window_id {
                        dockProxyManager.updateIcon(icon, for: targetKey)
                    }
                    if !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        dockProxyManager.updateTitle(dockTitle, for: targetKey)
                    }
                } else if bid.localizedCaseInsensitiveContains("AppEx") {
                    let icon = resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                    if !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        dockProxyManager.updateTitle(dockTitle, for: targetKey)
                    }
                } else {
                    let appSummary = remoteApps.first(where: { $0.bundle_id == bid })
                    let canonicalTitle = (appSummary?.name.isEmpty == false) ? appSummary!.name : dockTitle
                    let canonicalIcon = compositedIcons[bid] ?? resolveCompositedIcon(for: item)
                    dockProxyManager.ensureDockIcon(for: targetKey, title: canonicalTitle, compositedIcon: canonicalIcon)
                    if !(prevItem?.icon_png_b64 ?? "").isEmpty || (prevPrimaryID != nil && prevPrimaryID != item.window_id) {
                        dockProxyManager.updateIcon(canonicalIcon, for: targetKey)
                    }
                }
            } else {
                let icon = resolveCompositedIcon(for: item)
                dockProxyManager.ensureDockIcon(for: targetKey, title: dockTitle, compositedIcon: icon)
                if let b64 = item.icon_png_b64, !b64.isEmpty, b64 != prevItem?.icon_png_b64 {
                    dockProxyManager.updateIcon(icon, for: targetKey)
                }
                if prevItem != nil && item.title != prevItem?.title && !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    dockProxyManager.updateTitle(dockTitle, for: targetKey)
                }
            }

            if windowToDockKey[item.window_id] == nil {
                nextCascadeSlot += 1
            }
            bindWindow(item.window_id, to: targetKey)
            sendTopologySpec(for: item, to: targetKey)
            flushEarlyVideoIfAny(for: item.window_id, to: targetKey)

            if !wasPreviouslyKnown {
                newlyAnnouncedNormalIDs.append(item.window_id)
                let hasPending = (pendingActivationUntilByAppKey[targetKey] ?? 0) >= CFAbsoluteTimeGetCurrent()
                if hasPending || dockProxyManager.isOpenUUOrProxyFrontmost(forSessionPrefix: "\(id)::") {
                    pendingActivationUntilByAppKey[targetKey] = CFAbsoluteTimeGetCurrent() + 2.5
                    if dockProxyManager.ipcServer.childPID(for: targetKey) != nil {
                        dockProxyManager.activateAndFocus(
                            appKey: targetKey,
                            windowID: item.window_id,
                            retryUntilFrontmost: hasPending
                        )
                    }
                }
            }
        }

        // Second pass: floating popovers (`kind == 2`) route into the EXACT same proxy process as their parent window!
        for item in remoteWindows where item.kind == 2 {
            knownWindows[item.window_id] = item
            guard !locallyClosedWindows.contains(item.window_id) else { continue }

            let parentKey: String? = {
                if item.parent_window_id != 0, let pk = windowToDockKey[item.parent_window_id] {
                    return pk
                }
                if let bid = windowToBundleID[item.window_id] {
                    let bundleKey = dockKey(for: bid)
                    if windowToDockKey.values.contains(bundleKey) {
                        return bundleKey
                    }
                    if let anyWinForBid = windowToBundleID.first(where: { $0.value == bid && windowToDockKey[$0.key] != nil })?.key {
                        return windowToDockKey[anyWinForBid]
                    }
                }
                return windowToDockKey.values.first
            }()

            if let targetKey = parentKey {
                bindWindow(item.window_id, to: targetKey)
                sendTopologySpec(for: item, to: targetKey)
                flushEarlyVideoIfAny(for: item.window_id, to: targetKey)
            }
        }

        // Proactively request IDR keyframes for newly announced normal windows (e.g. static photo viewer) if needed.
        for pendingID in newlyAnnouncedNormalIDs {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, self.phase.isConnected,
                      self.knownWindows[pendingID] != nil,
                      !self.locallyClosedWindows.contains(pendingID),
                      !self.dockProxyManager.ipcServer.hasSeenVideo(sessionID: self.id, windowID: pendingID) else { return }
                self.bridge.requestKeyframe(windowID: pendingID)
                try? await Task.sleep(for: .milliseconds(420))
                guard self.phase.isConnected,
                      self.knownWindows[pendingID] != nil,
                      !self.locallyClosedWindows.contains(pendingID),
                      !self.dockProxyManager.ipcServer.hasSeenVideo(sessionID: self.id, windowID: pendingID) else { return }
                self.bridge.requestKeyframe(windowID: pendingID)
            }
        }

        // Clean up any bundle-level Dock icon whose primary window closed while only a sticky secondary `win-<id>` remained
        // (unless the user just clicked `openApp` within the last 3.5 seconds and Host is still launching it).
        let now = CFAbsoluteTimeGetCurrent()
        for bid in Array(openedBundleIDs) {
            let bundleKey = dockKey(for: bid)
            let hasBoundWindow = windowToDockKey.values.contains(bundleKey)
            let recentlyOpened = (now - (lastOpenedAtByBundleID[bid] ?? 0)) < 3.5
            if !hasBoundWindow && !recentlyOpened {
                dockProxyManager.removeDockIcon(for: bundleKey)
                if !windowToBundleID.values.contains(bid) {
                    openedBundleIDs.remove(bid)
                }
            }
        }

        if remoteWindows.isEmpty {
            for bid in Array(openedBundleIDs) where (now - (lastOpenedAtByBundleID[bid] ?? 0)) >= 3.5 {
                dockProxyManager.removeDockIcon(for: dockKey(for: bid))
                openedBundleIDs.remove(bid)
            }
            primaryWindowByBundleID.removeAll()
        }

        recomputeOpenWindowCount()
    }

    private func flushEarlyVideoIfAny(for windowID: UInt32, to appKey: String) {
        earlyFallbackTasks.removeValue(forKey: windowID)?.cancel()
        guard let queued = earlyUnroutedVideo.removeValue(forKey: windowID), !queued.isEmpty else {
            return
        }
        for pkt in queued {
            dockProxyManager.ipcServer.sendVideoPacket(pkt, to: appKey, sessionID: id)
        }
    }

    func focusWindows(subKey: String, fallbackAppName: String = "", fromNotification: Bool = false) {
        if subKey.hasPrefix("win-"),
           let winID = UInt32(subKey.dropFirst(4)) {
            let key = windowToDockKey[winID] ?? dockKey(for: subKey)
            if dockProxyManager.hasRunningProxy(for: key) {
                dockProxyManager.activateAndFocus(
                    appKey: key,
                    windowID: winID,
                    retryUntilFrontmost: fromNotification
                )
                return
            }
        }

        let bundleKey = dockKey(for: subKey)
        if windowToDockKey.values.contains(bundleKey),
           dockProxyManager.hasRunningProxy(for: bundleKey) {
            dockProxyManager.activateAndFocus(
                appKey: bundleKey,
                windowID: primaryWindowByBundleID[subKey],
                retryUntilFrontmost: fromNotification
            )
            return
        }

        // Fallback: focus any secondary window belonging to this bundle ID
        for (winID, bid) in windowToBundleID where bid.caseInsensitiveCompare(subKey) == .orderedSame && !locallyClosedWindows.contains(winID) {
            if let key = windowToDockKey[winID], dockProxyManager.hasRunningProxy(for: key) {
                dockProxyManager.activateAndFocus(
                    appKey: key,
                    windowID: winID,
                    retryUntilFrontmost: fromNotification
                )
                return
            }
        }

        if let app = findRemoteApp(bundleID: subKey) {
            openApp(app, fromNotification: fromNotification)
        } else if !subKey.isEmpty, !subKey.hasPrefix("win-") {
            openAppByBundleID(subKey, fallbackName: fallbackAppName, fromNotification: fromNotification)
        }
    }

    func closeWindows(subKey: String) {
        if subKey.hasPrefix("win-"),
           let winID = UInt32(subKey.dropFirst(4)) {
            dockProxyManager.removeDockIcon(for: dockKey(for: subKey))
            locallyClosedWindows.insert(winID)
            unbindWindow(winID, sendCloseToChild: true)
            bridge.sendKey(windowID: winID, keyCode: 13, isDown: true, isRepeat: false, modifiers: 8 | 256)
            bridge.sendKey(windowID: winID, keyCode: 13, isDown: false, isRepeat: false, modifiers: 8 | 256)
            recomputeOpenWindowCount()
            return
        }

        openedBundleIDs.remove(subKey)
        primaryWindowByBundleID.removeValue(forKey: subKey)
        dockProxyManager.removeDockIcon(for: dockKey(for: subKey))
        let appName = remoteApps.first(where: { $0.bundle_id == subKey })?.name ?? ""
        for (winID, _) in Array(windowToDockKey) {
            let winTitle = knownWindows[winID]?.title ?? ""
            if windowToBundleID[winID] == subKey || (!appName.isEmpty && winTitle.hasPrefix(appName)) {
                unbindWindow(winID, sendCloseToChild: true)
                windowToBundleID.removeValue(forKey: winID)
                dockProxyManager.removeDockIcon(for: dockKey(for: "win-\(winID)"))
                bridge.stopRemoteSession(windowID: winID)
            }
        }
        recomputeOpenWindowCount()
    }
}
