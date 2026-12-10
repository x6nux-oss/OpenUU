import AppKit
import Darwin
import Foundation

extension Notification.Name {
    static let openuuFocusApp = Notification.Name("ren.onekb.openuu.dock.focusApp")
    static let openuuCloseApp = Notification.Name("ren.onekb.openuu.dock.closeApp")
    static let openuuUpdateBadge = Notification.Name("ren.onekb.openuu.dock.updateBadge")
    static let openuuUpdateIcon = Notification.Name("ren.onekb.openuu.dock.updateIcon")
}

/// Manages per-remote-app / per-remote-window macOS `.app` proxy processes (`OpenUUProxy`).
/// Each remote app runs as its own native `.regular` macOS application process that directly hosts its own
/// `RemoteProxyNSWindow`(s), giving every remote app (e.g. `微信`, `飞书`) genuine first-class macOS behavior in
/// `Cmd+Tab` (true MRU ordering!), the Dock, Mission Control, Stage Manager, and the Menu Bar.
@MainActor
final class DockProxyManager {
    private struct ProxyEntry {
        let process: Process
        let title: String
        let bundleID: String
        let slotDir: URL
        var iconPath: String
        let generation: UInt64
    }

    private struct PendingActivationTransfer {
        let appKey: String
        let windowID: UInt32?
        let expiresAt: CFAbsoluteTime
    }

    let ipcServer = DockProxyIPCServer()
    private var entries: [String: ProxyEntry] = [:]
    private var activeWindowsByAppKey: [String: Set<UInt32>] = [:]
    private var latestBadges: [String: String] = [:]
    private var latestIcons: [String: NSImage] = [:]
    private var pendingTitleTasks: [String: Task<Void, Never>] = [:]
    private var pendingActivationTransfer: PendingActivationTransfer?
    private var activationRetryTask: Task<Void, Never>?
    private var nextGeneration: UInt64 = 1
    private let cacheRoot: URL

    var onFocusAppRequested: ((String) -> Void)?
    var onCloseAppRequested: ((String) -> Void)?
    var onProxyConnected: ((String) -> Void)?
    var onProxyControlMessage: ((String, ProxyToParentControl) -> Void)?

    init() {
        let caches = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/OpenUU/DockProxies", isDirectory: true)
        self.cacheRoot = caches
        // Clean up any stale wrapper bundles left behind by previous app runs
        try? FileManager.default.removeItem(at: caches)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)

        ipcServer.onChildConnected = { [weak self] appKey, _ in
            Task { @MainActor [weak self] in
                self?.onProxyConnected?(appKey)
            }
        }

        ipcServer.onControlMessage = { [weak self] appKey, msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch msg.kind {
                case .reopenRequested:
                    self.onFocusAppRequested?(appKey)
                case .openMainPanel:
                    MainPanelCoordinator.shared.showMainPanel()
                case .willTerminate:
                    let gen = msg.generation
                    if let gen, let current = self.entries[appKey], current.generation != gen {
                        return
                    }
                    guard let removed = self.entries.removeValue(forKey: appKey) else {
                        return
                    }
                    self.activeWindowsByAppKey.removeValue(forKey: appKey)
                    self.ipcServer.removeAppChannel(for: appKey)
                    try? FileManager.default.removeItem(at: removed.slotDir)
                    self.pendingTitleTasks.removeValue(forKey: appKey)?.cancel()
                    self.onCloseAppRequested?(appKey)
                default:
                    self.onProxyControlMessage?(appKey, msg)
                }
            }
        }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .openuuFocusApp, object: nil, queue: .main) { [weak self] note in
            guard let key = note.object as? String else { return }
            Task { @MainActor in
                self?.onFocusAppRequested?(key)
            }
        }
        dnc.addObserver(forName: .openuuCloseApp, object: nil, queue: .main) { [weak self] note in
            guard let key = note.object as? String else { return }
            let gen = (note.userInfo?["generation"] as? NSNumber)?.uint64Value
            Task { @MainActor in
                guard let self else { return }
                if let gen, let current = self.entries[key], current.generation != gen {
                    return
                }
                guard let removed = self.entries.removeValue(forKey: key) else {
                    return
                }
                self.activeWindowsByAppKey.removeValue(forKey: key)
                self.ipcServer.removeAppChannel(for: key)
                try? FileManager.default.removeItem(at: removed.slotDir)
                self.pendingTitleTasks.removeValue(forKey: key)?.cancel()
                self.onCloseAppRequested?(key)
            }
        }
    }

    @discardableResult
    func ensureDockIcon(for appKey: String, title: String, compositedIcon: NSImage) -> Bool {
        let cleanTitle = Self.sanitizedDockTitle(title)
        latestIcons[appKey] = compositedIcon

        if let existing = entries[appKey], existing.process.isRunning {
            if existing.title != cleanTitle {
                updateTitle(cleanTitle, for: appKey)
            }
            return true
        }

        return launchProxy(for: appKey, title: cleanTitle, icon: compositedIcon)
    }

    func noteWindowBound(windowID: UInt32, to appKey: String) {
        activeWindowsByAppKey[appKey, default: []].insert(windowID)
    }

    func noteWindowUnbound(windowID: UInt32, from appKey: String) {
        activeWindowsByAppKey[appKey]?.remove(windowID)
    }

    func hasRunningProxy(for appKey: String) -> Bool {
        if let entry = entries[appKey], entry.process.isRunning {
            return true
        }
        return ipcServer.childPID(for: appKey) != nil
    }

    func isOpenUUOrProxyFrontmost(forSessionPrefix prefix: String? = nil) -> Bool {
        if NSApp.isActive {
            return true
        }
        guard let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID > 0 else {
            return false
        }
        for (key, entry) in entries where entry.process.isRunning && entry.process.processIdentifier == frontPID {
            if let prefix {
                if key.hasPrefix(prefix) { return true }
            } else {
                return true
            }
        }
        return false
    }

    func clearPendingActivationTransfer() {
        pendingActivationTransfer = nil
        activationRetryTask?.cancel()
        activationRetryTask = nil
    }

    func noteParentResignedActive() {
        guard let pending = pendingActivationTransfer else { return }
        let targetPID = entries[pending.appKey]?.process.processIdentifier ?? ipcServer.childPID(for: pending.appKey) ?? 0
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if targetPID > 0, frontPID == targetPID {
            clearPendingActivationTransfer()
        }
    }

    /// Called by `MainPanelCoordinator` the moment `OpenUU` becomes active so any notification-click
    /// activation transfer queued *before* `NSApp.isActive` turned `true` completes immediately.
    @discardableResult
    func completePendingActivationTransferIfNeeded() -> Bool {
        guard let pending = pendingActivationTransfer else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        guard now <= pending.expiresAt else {
            pendingActivationTransfer = nil
            activationRetryTask?.cancel()
            activationRetryTask = nil
            return false
        }
        performActivationTransfer(appKey: pending.appKey, windowID: pending.windowID)
        return true
    }

    /// Cooperatively transfers macOS foreground activation from `OpenUU` (or whichever sibling `OpenUUProxy` process
    /// currently holds foreground focus, such as `微信.app` when opening an image/link child window) to `appKey`
    /// and instructs it to surface its window(s).
    func activateAndFocus(appKey: String, windowID: UInt32? = nil, retryUntilFrontmost: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        let pid = entries[appKey]?.process.processIdentifier ?? ipcServer.childPID(for: appKey) ?? 0
        let shouldArmPending = retryUntilFrontmost || !NSApp.isActive || pid <= 0
        if shouldArmPending {
            pendingActivationTransfer = PendingActivationTransfer(
                appKey: appKey,
                windowID: windowID,
                expiresAt: now + 2.5
            )
            scheduleActivationTransferRetries(appKey: appKey, windowID: windowID)
        }
        performActivationTransfer(appKey: appKey, windowID: windowID)
    }

    private func performActivationTransfer(appKey: String, windowID: UInt32?) {
        let entry = entries[appKey]
        let pid = entry?.process.processIdentifier ?? ipcServer.childPID(for: appKey) ?? 0
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        var yieldingPID: Int32 = ProcessInfo.processInfo.processIdentifier

        if pid > 0 {
            if let runningApp = NSRunningApplication(processIdentifier: pid) {
                if runningApp.isHidden {
                    _ = runningApp.unhide()
                }
                if #available(macOS 14.0, *) {
                    if frontPID > 0, frontPID != pid,
                       let frontKey = entries.first(where: { $0.value.process.isRunning && $0.value.process.processIdentifier == frontPID })?.key {
                        yieldingPID = frontPID
                        ipcServer.sendControl(
                            ParentToProxyControl(kind: .yieldActivation, targetPID: pid),
                            to: frontKey
                        )
                    }
                    NSApp.yieldActivation(to: runningApp)
                    _ = runningApp.activate(options: [.activateAllWindows])
                } else {
                    _ = runningApp.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                }
            } else if #available(macOS 14.0, *), let bundleID = entry?.bundleID {
                NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
            }
        } else if #available(macOS 14.0, *), let bundleID = entry?.bundleID {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }

        ipcServer.sendControl(
            ParentToProxyControl(kind: .focusWindows, windowID: windowID, targetPID: yieldingPID),
            to: appKey
        )
    }

    private func scheduleActivationTransferRetries(appKey: String, windowID: UInt32?) {
        activationRetryTask?.cancel()
        activationRetryTask = Task { @MainActor [weak self] in
            for delayMs in [60, 140, 260, 480] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled else { return }
                guard let pending = self.pendingActivationTransfer,
                      pending.appKey == appKey,
                      CFAbsoluteTimeGetCurrent() <= pending.expiresAt else {
                    return
                }
                let targetPID = self.entries[appKey]?.process.processIdentifier ?? self.ipcServer.childPID(for: appKey) ?? 0
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                if targetPID > 0, frontPID == targetPID {
                    self.pendingActivationTransfer = nil
                    return
                }
                if self.isOpenUUOrProxyFrontmost() {
                    self.performActivationTransfer(appKey: appKey, windowID: windowID)
                }
            }
            if self?.pendingActivationTransfer?.appKey == appKey {
                self?.pendingActivationTransfer = nil
            }
        }
    }

    func updateBadge(_ badgeText: String, for appKey: String) {
        latestBadges[appKey] = badgeText
        ipcServer.sendControl(
            ParentToProxyControl(kind: .updateBadge, stringValue: badgeText),
            to: appKey
        )
    }

    func updateIcon(_ compositedIcon: NSImage, for appKey: String) {
        latestIcons[appKey] = compositedIcon
        guard var existing = entries[appKey], existing.process.isRunning else {
            return
        }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let newIconURL = existing.slotDir.appendingPathComponent("icon-\(stamp).png")
        guard Self.writePNG(compositedIcon, to: newIconURL) else {
            return
        }
        let oldIconPath = existing.iconPath
        existing.iconPath = newIconURL.path
        entries[appKey] = existing

        ipcServer.sendControl(
            ParentToProxyControl(kind: .updateIcon, stringValue: newIconURL.path),
            to: appKey
        )

        if oldIconPath != newIconURL.path {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                try? FileManager.default.removeItem(atPath: oldIconPath)
            }
        }
    }

    /// Updates the Dock wrapper bundle's display name if no live window is hosted inside it yet.
    /// Once a proxy process owns active `RemoteProxyNSWindow` windows, window titles update seamlessly via IPC
    /// (`windowTopologyItem`) without ever restarting the live window-hosting process.
    func updateTitle(_ newTitle: String, for appKey: String) {
        let cleanTitle = Self.sanitizedDockTitle(newTitle)
        guard let existing = entries[appKey], existing.process.isRunning else { return }
        guard existing.title != cleanTitle else { return }
        if !(activeWindowsByAppKey[appKey]?.isEmpty ?? true) {
            return
        }

        pendingTitleTasks[appKey]?.cancel()
        pendingTitleTasks[appKey] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.pendingTitleTasks.removeValue(forKey: appKey)
            guard let oldEntry = self.entries[appKey], oldEntry.process.isRunning else { return }
            guard oldEntry.title != cleanTitle else { return }
            guard self.activeWindowsByAppKey[appKey]?.isEmpty ?? true else { return }

            let icon = self.latestIcons[appKey]
                ?? NSImage(contentsOfFile: oldEntry.iconPath)
                ?? IconCompositor.compositeWithOpenUUBadge(nil)

            if self.launchProxy(for: appKey, title: cleanTitle, icon: icon) {
                try? await Task.sleep(for: .milliseconds(120))
                if oldEntry.process.isRunning {
                    oldEntry.process.terminate()
                }
                try? FileManager.default.removeItem(at: oldEntry.slotDir)
            }
        }
    }

    func removeDockIcon(for appKey: String) {
        pendingTitleTasks.removeValue(forKey: appKey)?.cancel()
        if pendingActivationTransfer?.appKey == appKey {
            pendingActivationTransfer = nil
            activationRetryTask?.cancel()
            activationRetryTask = nil
        }
        latestIcons.removeValue(forKey: appKey)
        activeWindowsByAppKey.removeValue(forKey: appKey)
        if let entry = entries.removeValue(forKey: appKey) {
            ipcServer.sendControl(ParentToProxyControl(kind: .terminate), to: appKey)
            ipcServer.removeAppChannel(for: appKey)
            if entry.process.isRunning {
                entry.process.terminate()
            }
            try? FileManager.default.removeItem(at: entry.slotDir)
        } else {
            ipcServer.removeAppChannel(for: appKey)
        }
    }

    func terminateAll() {
        for task in pendingTitleTasks.values {
            task.cancel()
        }
        pendingTitleTasks.removeAll()
        pendingActivationTransfer = nil
        activationRetryTask?.cancel()
        activationRetryTask = nil
        activeWindowsByAppKey.removeAll()
        for (appKey, entry) in entries {
            ipcServer.sendControl(ParentToProxyControl(kind: .terminate), to: appKey)
            if entry.process.isRunning {
                entry.process.terminate()
            }
        }
        entries.removeAll()
        latestBadges.removeAll()
        latestIcons.removeAll()
        ipcServer.stop()
        try? FileManager.default.removeItem(at: cacheRoot)
    }

    // MARK: - Lightweight Dynamic .app Bundle Wrapper

    @discardableResult
    private func launchProxy(for appKey: String, title: String, icon: NSImage) -> Bool {
        guard let execPath = Bundle.main.executablePath ?? CommandLine.arguments.first else {
            return false
        }
        let gen = nextGeneration
        nextGeneration += 1

        let fm = FileManager.default
        let safeKey = appKey.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
        let slotDir = cacheRoot.appendingPathComponent("\(safeKey)-g\(gen)", isDirectory: true)
        let bundleDir = slotDir.appendingPathComponent("\(title).app", isDirectory: true)
        let macosDir = bundleDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let symlinkExec = macosDir.appendingPathComponent("OpenUUProxy")
        let iconURL = slotDir.appendingPathComponent("icon.png")
        let proxyBundleID = "ren.onekb.openuu.dockproxy.\(safeKey).g\(gen)"

        do {
            try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: symlinkExec.path, withDestinationPath: execPath)
            let plist = Self.buildInfoPlist(
                bundleID: proxyBundleID,
                displayName: title
            )
            try plist.write(
                to: bundleDir.appendingPathComponent("Contents/Info.plist"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? fm.removeItem(at: slotDir)
            return false
        }

        guard Self.writePNG(icon, to: iconURL) else {
            try? fm.removeItem(at: slotDir)
            return false
        }

        let proc = Process()
        proc.executableURL = symlinkExec
        proc.arguments = [
            "--dock-proxy",
            "--app-key", appKey,
            "--title", title,
            "--icon", iconURL.path,
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
            "--badge", latestBadges[appKey] ?? "",
            "--generation", "\(gen)",
            "--ipc-socket", ipcServer.socketPath,
            "--lang", AppLanguageManager.shared.selection.rawValue,
        ]
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let current = self.entries[appKey], current.generation == gen {
                    self.entries.removeValue(forKey: appKey)
                    self.activeWindowsByAppKey.removeValue(forKey: appKey)
                    self.ipcServer.removeAppChannel(for: appKey)
                    try? FileManager.default.removeItem(at: slotDir)
                    // If the user force-quit or terminated the proxy app externally, stop Host streaming too.
                    self.onCloseAppRequested?(appKey)
                }
            }
        }
        do {
            try proc.run()
            entries[appKey] = ProxyEntry(
                process: proc,
                title: title,
                bundleID: proxyBundleID,
                slotDir: slotDir,
                iconPath: iconURL.path,
                generation: gen
            )
            return true
        } catch {
            try? fm.removeItem(at: slotDir)
            return false
        }
    }

    private static func sanitizedDockTitle(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "/", with: "／")
            .replacingOccurrences(of: ":", with: "：")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") {
            s.removeFirst()
        }
        if s.count > 64 {
            s = String(s.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.isEmpty ? L10n.t("device.remote_window") : s
    }

    private static func xmlEscaped(_ str: String) -> String {
        str
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func buildInfoPlist(bundleID: String, displayName: String) -> String {
        let escapedName = xmlEscaped(displayName)
        let escapedBID = xmlEscaped(bundleID)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>OpenUUProxy</string>
            <key>CFBundleIdentifier</key>
            <string>\(escapedBID)</string>
            <key>CFBundleName</key>
            <string>\(escapedName)</string>
            <key>CFBundleDisplayName</key>
            <string>\(escapedName)</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
            <key>CFBundleVersion</key>
            <string>1</string>
            <key>LSMinimumSystemVersion</key>
            <string>14.0</string>
            <key>NSHighResolutionCapable</key>
            <true/>
            <key>NSMicrophoneUsageDescription</key>
            <string>OpenUU needs microphone access for two-way voice during a remote session.</string>
        </dict>
        </plist>
        """
    }

    private static func writePNG(_ image: NSImage, to url: URL) -> Bool {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Child App Entry Point (`--dock-proxy`) Hosting Native Coherence Windows

@MainActor
final class DockProxyRunner: NSObject, NSApplicationDelegate {
    private let appKey: String
    private let title: String
    private let iconPath: String
    private let parentPID: pid_t
    private let initialBadge: String
    private let generation: UInt64
    private let ipcClient: DockProxyIPCClient
    private let inputSink: IPCProxyInputSink
    private let fastVideoRouter = FastVideoRouter()

    private var proxyWindows: [UInt32: ProxyWindowController] = [:]
    private var knownWindows: [UInt32: ParentToProxyWindowSpec] = [:]
    private var videoWindowSizes: [UInt32: (width: UInt16, height: UInt16)] = [:]
    private var locallyClosedWindows: Set<UInt32> = []
    private var showDebugHUD = false
    private var debugHUDPosition: VideoHUDPosition = .bottomLeft
    private var streamQuality: ClientStreamQuality = .auto
    private var clipboardSyncEnabled = true
    private var displayTopology: HostDisplayTopology?
    private var preferredCodec: UInt32 = 0
    private var desktopCapabilities: UInt32 = 0
    private var desktopActionState: UInt32 = 0
    private var prefersChroma444 = false
    private var isAudioMuted = false
    private var isTerminatingProgrammatically = false
    private var parentWatchTimer: Timer?
    private var hasLaunched = false
    private var hasEverHostedNormalWindow = false

    init(
        appKey: String,
        title: String,
        iconPath: String,
        parentPID: pid_t,
        initialBadge: String,
        generation: UInt64,
        socketPath: String
    ) {
        self.appKey = appKey
        self.title = title
        self.iconPath = iconPath
        self.parentPID = parentPID
        self.initialBadge = initialBadge
        self.generation = generation
        let client = DockProxyIPCClient(socketPath: socketPath, appKey: appKey, generation: generation)
        self.ipcClient = client
        self.inputSink = IPCProxyInputSink(client: client)
        super.init()
    }

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.contains("--dock-proxy") else { return false }

        func argValue(_ flag: String) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        let appKey = argValue("--app-key") ?? "remote"
        let title = argValue("--title") ?? "OpenUU Remote"
        let iconPath = argValue("--icon") ?? ""
        let parentPID = pid_t(argValue("--parent-pid") ?? "0") ?? 0
        let initialBadge = argValue("--badge") ?? ""
        let generation = UInt64(argValue("--generation") ?? "0") ?? 0
        let socketPath = argValue("--ipc-socket") ?? ""
        if let langRaw = argValue("--lang"), !langRaw.isEmpty {
            AppLanguageManager.shared.applyExternalLanguage(langRaw)
        }

        let app = NSApplication.shared
        let runner = DockProxyRunner(
            appKey: appKey,
            title: title,
            iconPath: iconPath,
            parentPID: parentPID,
            initialBadge: initialBadge,
            generation: generation,
            socketPath: socketPath
        )
        app.delegate = runner
        app.setActivationPolicy(.regular)
        if let img = NSImage(contentsOfFile: iconPath) {
            app.applicationIconImage = img
        }
        app.run()
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        if let img = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = img
        }
        if !initialBadge.isEmpty {
            NSApp.dockTile.badgeLabel = initialBadge
            NSApp.dockTile.display()
        }
        hasLaunched = true

        DragOutTransferCoordinator.shared.onCancelIncomingBlob = { [weak self] blobID in
            self?.ipcClient.sendControl(
                ProxyToParentControl(kind: .cancelIncomingBlob, blobID: blobID)
            )
        }

        let router = fastVideoRouter
        ipcClient.onVideoPacket = { [weak self] packet in
            let needsWindowSync = router.routeAndEnqueue(packet)
            if needsWindowSync {
                let winID = packet.windowID
                let w = packet.width
                let h = packet.height
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.locallyClosedWindows.contains(winID) {
                        return
                    }
                    self.videoWindowSizes[winID] = (w, h)
                    self.syncHostedSurface(for: winID)
                    router.markWindowSynced(windowID: winID, width: w, height: h)
                }
            }
        }

        ipcClient.onControlMessage = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.handleParentControl(msg)
            }
        }

        ipcClient.onDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTerminatingProgrammatically = true
                NSApp.terminate(nil)
            }
        }

        ipcClient.start()

        // Auto-exit if parent OpenUU process terminates
        if parentPID > 0 {
            parentWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                if kill(self.parentPID, 0) != 0 {
                    Task { @MainActor [weak self] in
                        self?.isTerminatingProgrammatically = true
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // Application Menu (`微信` / remote app name)
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: title)

        let openMainItem = NSMenuItem(
            title: L10n.t("menu.open_main_panel"),
            action: #selector(handleOpenMainPanel),
            keyEquivalent: "0"
        )
        openMainItem.keyEquivalentModifierMask = [.command]
        openMainItem.target = self
        appMenu.addItem(openMainItem)

        appMenu.addItem(NSMenuItem.separator())

        let hideItem = NSMenuItem(
            title: L10n.f("menu.hide_app", title),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: L10n.t("menu.hide_others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: L10n.t("menu.show_all"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(showAllItem)

        appMenu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: L10n.f("menu.quit_remote_app", title),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        // Window Menu (intentionally omits `⌘W` so `ProxyInteractiveView` forwards `⌘W` to remote window!)
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L10n.t("menu.window"))

        let minimizeItem = NSMenuItem(
            title: L10n.t("menu.minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(minimizeItem)

        let zoomItem = NSMenuItem(
            title: L10n.t("menu.zoom"),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(zoomItem)
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func handleOpenMainPanel() {
        if #available(macOS 14.0, *), parentPID > 0,
           let parentApp = NSRunningApplication(processIdentifier: parentPID) {
            NSApp.yieldActivation(to: parentApp)
        }
        ipcClient.sendControl(ProxyToParentControl(kind: .openMainPanel))
    }

    // MARK: - Parent -> Child Control Dispatch

    private func handleParentControl(_ msg: ParentToProxyControl) {
        if let capabilities = msg.desktopCapabilities {
            desktopCapabilities = capabilities
            desktopActionState = msg.desktopActionState ?? 0
            for ctrl in proxyWindows.values { ctrl.setDesktopActions(capabilities, state: desktopActionState) }
        }
        if let topology = msg.displayTopology {
            displayTopology = topology
            for ctrl in proxyWindows.values { ctrl.setDisplayTopology(topology) }
        }
        if let codec = msg.preferredCodec {
            preferredCodec = codec
            for ctrl in proxyWindows.values { ctrl.setPreferredCodec(codec) }
        }
        if let enabled = msg.clipboardSyncEnabled {
            clipboardSyncEnabled = enabled
            for ctrl in proxyWindows.values { ctrl.setClipboardSyncEnabled(enabled) }
        }
        if let position = msg.debugHUDPosition {
            debugHUDPosition = position
            for ctrl in proxyWindows.values { ctrl.setDebugHUDPosition(position) }
        }
        if let quality = msg.streamQuality { streamQuality = quality }
        if let prefer444 = msg.prefersChroma444 { prefersChroma444 = prefer444 }
        if msg.streamQuality != nil || msg.prefersChroma444 != nil {
            for ctrl in proxyWindows.values { ctrl.setVideoPreferences(streamQuality, prefersChroma444: prefersChroma444) }
        }
        switch msg.kind {
        case .syncInitialState:
            if let hud = msg.boolValue {
                showDebugHUD = hud
                for ctrl in proxyWindows.values {
                    ctrl.setDebugHUDVisible(hud)
                }
            }
            if let muted = msg.secondBoolValue {
                isAudioMuted = muted
                for ctrl in proxyWindows.values {
                    ctrl.setAudioMuted(muted)
                }
            }
            if let wan = msg.thirdBoolValue {
                fastVideoRouter.setWanJitterMode(wan)
            }
            if msg.stringValue == "clear_suppressed" {
                locallyClosedWindows.removeAll()
                fastVideoRouter.unsuppressAll()
            }

        case .windowTopologyItem:
            guard let spec = msg.windowSpec else { return }
            let previous = knownWindows.updateValue(spec, forKey: spec.windowID)
            if let previous, let oldParent = overlayParent(of: previous), oldParent != overlayParent(of: spec) {
                proxyWindows[oldParent]?.removeOverlay(windowID: spec.windowID)
            }
            if overlayParent(of: spec) == nil, let controller = proxyWindows[spec.windowID] {
                applyWindowSpec(spec, to: controller)
            } else {
                syncHostedSurface(for: spec.windowID)
            }

        case .closeWindow:
            guard let winID = msg.windowID else { return }
            let closingSpec = knownWindows[winID]
            knownWindows.removeValue(forKey: winID)
            videoWindowSizes.removeValue(forKey: winID)
            locallyClosedWindows.remove(winID)
            fastVideoRouter.unregister(windowID: winID)
            if let closingSpec, let parentID = overlayParent(of: closingSpec) {
                proxyWindows[parentID]?.removeOverlay(windowID: winID)
            } else if let ctrl = proxyWindows.removeValue(forKey: winID) {
                ctrl.closeProgrammatically()
            }

        case .focusWindows:
            locallyClosedWindows.removeAll()
            fastVideoRouter.unsuppressAll()
            focusHostedWindows(preferredWindowID: msg.windowID, fromPID: msg.targetPID)

        case .cursorUpdate:
            if let kind = msg.cursorKind {
                for ctrl in proxyWindows.values {
                    ctrl.applyCursor(kind: kind)
                }
            }
        case .textCaret:
            if let windowID = msg.windowID {
                proxyWindows[windowID]?.updateTextCaret(msg.caretRect)
            }

        case .setDebugHUD:
            if let visible = msg.boolValue {
                showDebugHUD = visible
                for ctrl in proxyWindows.values {
                    ctrl.setDebugHUDVisible(visible)
                }
            }

        case .setVideoPreferences, .setClipboardSync, .setDisplayTopology, .desktopCapabilities:
            break

        case .setAudioMuted:
            if let muted = msg.boolValue {
                isAudioMuted = muted
                for ctrl in proxyWindows.values {
                    ctrl.setAudioMuted(muted)
                }
            }

        case .setWanJitterMode:
            if let wan = msg.boolValue {
                fastVideoRouter.setWanJitterMode(wan)
            }

        case .setLanguage:
            if let langRaw = msg.stringValue {
                AppLanguageManager.shared.applyExternalLanguage(langRaw)
                setupMainMenu()
                for ctrl in proxyWindows.values {
                    ctrl.refreshLocalizedStrings()
                }
            }

        case .updateBadge:
            let badge = msg.stringValue ?? ""
            NSApp.dockTile.badgeLabel = badge.isEmpty ? nil : badge
            NSApp.dockTile.display()

        case .updateIcon:
            if let path = msg.stringValue, let img = NSImage(contentsOfFile: path) {
                NSApp.applicationIconImage = img
                NSApp.dockTile.display()
            }

        case .dragOutStarted:
            guard let blobID = msg.blobID else { return }
            let desc = DragOutTransferCoordinator.shared.registerTransferStarted(
                blobID: blobID,
                filename: msg.filename ?? "file.bin",
                totalBytes: msg.totalBytes ?? 0
            )
            for ctrl in proxyWindows.values {
                if ctrl.deliverDragOutItems([desc]) {
                    break
                }
            }

        case .dragOutProgress:
            guard let blobID = msg.blobID else { return }
            DragOutTransferCoordinator.shared.updateTransferProgress(
                blobID: blobID,
                filename: msg.filename ?? "file.bin",
                receivedBytes: msg.receivedBytes ?? 0,
                totalBytes: msg.totalBytes ?? 0
            )

        case .dragOutCompleted:
            guard let path = msg.filePath, !path.isEmpty else { return }
            let url = URL(fileURLWithPath: path)
            let effectiveID = (msg.blobID?.isEmpty == false) ? msg.blobID! : UUID().uuidString
            let total = msg.totalBytes ?? 0
            let wasClaimed = DragOutTransferCoordinator.shared.markTransferCompleted(
                blobID: effectiveID,
                inboxURL: url,
                totalBytes: total
            )
            if !wasClaimed {
                let desc = DragOutItemDescriptor(
                    blobID: effectiveID,
                    filename: url.lastPathComponent,
                    totalBytes: total
                )
                var handedOff = false
                for ctrl in proxyWindows.values {
                    if ctrl.deliverDragOutItems([desc]) {
                        handedOff = true
                        break
                    }
                }
                if !handedOff {
                    DragOutTransferCoordinator.shared.abandonUnclaimedDragOut(blobID: effectiveID)
                }
            }

        case .dragOutFailed:
            if let blobID = msg.blobID {
                DragOutTransferCoordinator.shared.markTransferFailed(blobID: blobID)
            }

        case .yieldActivation:
            if #available(macOS 14.0, *), let targetPID = msg.targetPID, targetPID > 0,
               let targetApp = NSRunningApplication(processIdentifier: targetPID) {
                NSApp.yieldActivation(to: targetApp)
                _ = targetApp.activate(options: [.activateAllWindows])
            }

        case .terminate:
            isTerminatingProgrammatically = true
            for (_, ctrl) in proxyWindows {
                ctrl.closeProgrammatically()
            }
            proxyWindows.removeAll()
            fastVideoRouter.clear()
            ipcClient.stop()
            NSApp.terminate(nil)
        }
    }

    // MARK: - Hosted Window Management

    private func configureRendererFeedback(windowID: UInt32, renderer: VideoDisplayRenderer) {
        let feedbackClient = ipcClient
        renderer.setVideoFeedbackHandler { [weak feedbackClient] sample in
            feedbackClient?.sendControl(ProxyToParentControl(kind: .videoFeedback, windowID: windowID, videoFeedback: sample))
        }
        renderer.setVideoRecoveryHandler { [weak feedbackClient] in
            feedbackClient?.sendControl(ProxyToParentControl(kind: .requestVideoKeyframe, windowID: windowID))
        }
    }

    private func overlayParent(of spec: ParentToProxyWindowSpec) -> UInt32? {
        guard spec.kind == 2, spec.parentWindowID != 0, spec.parentWindowID != spec.windowID else { return nil }
        return spec.parentWindowID
    }

    private func syncHostedSurface(for windowID: UInt32) {
        guard let size = videoWindowSizes[windowID], !locallyClosedWindows.contains(windowID) else { return }
        if let spec = knownWindows[windowID], let parentID = overlayParent(of: spec) {
            guard let parent = proxyWindows[parentID],
                  spec.width.isFinite, spec.height.isFinite, spec.width > 0, spec.height > 0,
                  spec.relX.isFinite, spec.relY.isFinite else { return }
            if let standalone = proxyWindows.removeValue(forKey: windowID) {
                standalone.closeProgrammatically()
            }
            let renderer = fastVideoRouter.renderer(for: windowID)
            if !parent.overlayWindowIDs.contains(windowID) {
                configureRendererFeedback(windowID: windowID, renderer: renderer)
            }
            parent.upsertOverlay(windowID: windowID, renderer: renderer, spec: spec)
            return
        }
        let isNewWindow = proxyWindows[windowID] == nil
        let controller = ensureProxyWindow(for: windowID)
        controller.syncRemoteFrameSize(windowID: windowID, width: size.width, height: size.height)
        if isNewWindow {
            for child in knownWindows.values.filter({ overlayParent(of: $0) == windowID }) {
                syncHostedSurface(for: child.windowID)
            }
        }
    }

    private func ensureProxyWindow(for windowID: UInt32) -> ProxyWindowController {
        if let existing = proxyWindows[windowID] {
            return existing
        }

        let spec = knownWindows[windowID]
        var initialOrigin = NSPoint(
            x: CGFloat(spec?.suggestedOriginX ?? 220),
            y: CGFloat(spec?.suggestedOriginY ?? 200)
        )
        if let spec, spec.parentWindowID != 0,
           let parentWin = proxyWindows[spec.parentWindowID]?.window {
            let parentTopY = parentWin.frame.maxY
            let x = parentWin.frame.minX + CGFloat(spec.relX)
            let y = parentTopY - CGFloat(spec.relY) - CGFloat(spec.height)
            initialOrigin = NSPoint(x: x, y: y)
        }

        let winTitle = (spec?.title.isEmpty == false) ? spec!.title : title
        let renderer = fastVideoRouter.renderer(for: windowID)
        configureRendererFeedback(windowID: windowID, renderer: renderer)
        let controller = ProxyWindowController(
            bridge: inputSink,
            renderer: renderer,
            title: winTitle,
            origin: initialOrigin,
            onDebugLog: { [weak self] logMsg in
                self?.ipcClient.sendControl(
                    ProxyToParentControl(kind: .debugLog, text: logMsg)
                )
            }
        )
        controller.setDebugHUDVisible(showDebugHUD)
        controller.setDebugHUDPosition(debugHUDPosition)
        controller.setVideoPreferences(streamQuality, prefersChroma444: prefersChroma444)
        controller.setClipboardSyncEnabled(clipboardSyncEnabled)
        controller.setDisplayTopology(displayTopology)
        controller.setPreferredCodec(preferredCodec)
        controller.setDesktopActions(desktopCapabilities, state: desktopActionState)
        controller.onDisplayControl = { [weak self] message in self?.ipcClient.sendControl(message) }
        controller.setAudioMuted(isAudioMuted)
        controller.onToggleAudioMute = { [weak self] in
            self?.ipcClient.sendControl(ProxyToParentControl(kind: .toggleAudioMute))
        }
        controller.onBeforePasteShortcut = { [weak self] in
            self?.ipcClient.sendControl(ProxyToParentControl(kind: .beforePasteShortcut))
        }
        controller.onWindowMovedByUser = { [weak self] in
            self?.refreshFloatingPopoversPlacement()
        }
        controller.onFirstNormalWindowShown = { [weak self] winID in
            guard let self else { return }
            self.hasEverHostedNormalWindow = true
            self.activateCurrentProcessCooperatively(fromPID: nil)
            if let win = self.proxyWindows[winID]?.window {
                win.makeKeyAndOrderFront(nil)
            }
            self.ipcClient.sendControl(
                ProxyToParentControl(kind: .firstWindowShown, windowID: winID)
            )
        }
        controller.onWindowClosedByUser = { [weak self] closedID in
            guard let self else { return }
            self.locallyClosedWindows.insert(closedID)
            self.proxyWindows.removeValue(forKey: closedID)
            self.videoWindowSizes.removeValue(forKey: closedID)
            self.fastVideoRouter.suppress(windowID: closedID)

            // Close any floating child popovers anchored to this window locally as well.
            let childIDs = self.knownWindows.values
                .filter { $0.parentWindowID == closedID }
                .map(\.windowID)
            for childID in childIDs {
                self.locallyClosedWindows.insert(childID)
                self.videoWindowSizes.removeValue(forKey: childID)
                self.fastVideoRouter.suppress(windowID: childID)
            }
            self.ipcClient.sendControl(
                ProxyToParentControl(kind: .windowClosedByUser, windowID: closedID)
            )
        }

        proxyWindows[windowID] = controller
        if let spec {
            applyWindowSpec(spec, to: controller)
        }
        return controller
    }

    private func applyWindowSpec(_ spec: ParentToProxyWindowSpec, to controller: ProxyWindowController) {
        if MultiWindowCaptureManager.isDesktopWindowID(spec.windowID) {
            controller.identifyRemoteWindowIfNeeded(spec.windowID)
        }
        if !spec.title.isEmpty {
            controller.updateWindowTitle(spec.title)
        }
        let isFloatingPopover = spec.kind == 2
        controller.configureFloatingPopover(
            isFloating: isFloatingPopover,
            isOverlayPreview: spec.isOverlayPreview
        )
        if let key = spec.scalePreferenceKey {
            controller.restoreScalePreference(key: key)
        }
        if isFloatingPopover, spec.parentWindowID != 0,
           let parentCtrl = proxyWindows[spec.parentWindowID], parentCtrl.window != nil {
            let parentRemote = parentCtrl.remoteLogicalSize
            let parentContent = parentCtrl.remoteContentFrame
            let scaleX = parentRemote.width > 10 ? parentContent.width / parentRemote.width : 1.0
            let scaleY = parentRemote.height > 10 ? parentContent.height / parentRemote.height : 1.0
            controller.updatePopoverPlacement(
                parentFrame: parentContent,
                relX: CGFloat(spec.relX) * scaleX,
                relY: CGFloat(spec.relY) * scaleY,
                fallbackSize: CGSize(width: CGFloat(spec.width), height: CGFloat(spec.height)),
                scale: CGSize(width: scaleX, height: scaleY)
            )
        }
    }

    private func refreshFloatingPopoversPlacement() {
        for ctrl in proxyWindows.values where !ctrl.overlayWindowIDs.isEmpty {
            ctrl.refreshOverlayPlacement()
        }
    }

    private func activateCurrentProcessCooperatively(fromPID: Int32?) {
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        if #available(macOS 14.0, *) {
            var activated = false
            if let srcPID = fromPID, srcPID > 0,
               let srcApp = NSRunningApplication(processIdentifier: srcPID) {
                activated = NSRunningApplication.current.activate(from: srcApp, options: [.activateAllWindows])
            }
            if !activated, parentPID > 0,
               let parentApp = NSRunningApplication(processIdentifier: parentPID) {
                activated = NSRunningApplication.current.activate(from: parentApp, options: [.activateAllWindows])
            }
            if !activated {
                NSApp.activate()
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func focusHostedWindows(preferredWindowID: UInt32?, fromPID: Int32? = nil) {
        activateCurrentProcessCooperatively(fromPID: fromPID)
        let hostWindowID: UInt32? = preferredWindowID.flatMap { winID in
            if let spec = knownWindows[winID], spec.kind == 2, spec.parentWindowID != 0 {
                return spec.parentWindowID
            }
            return winID
        }
        if let winID = hostWindowID, let ctrl = proxyWindows[winID], let win = ctrl.window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            return
        }
        let normalControllers = proxyWindows.values.filter { !$0.isFloatingPopover }
        if !normalControllers.isEmpty {
            for ctrl in normalControllers {
                if let win = ctrl.window {
                    if win.isMiniaturized {
                        win.deminiaturize(nil)
                    }
                    win.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    // MARK: - NSApplicationDelegate Lifecycle

    func applicationDidBecomeActive(_ notification: Notification) {
        guard hasLaunched else { return }
        let normals = proxyWindows.values.filter { !$0.isFloatingPopover }
        if normals.isEmpty {
            if hasEverHostedNormalWindow {
                ipcClient.sendControl(ProxyToParentControl(kind: .reopenRequested))
            }
            return
        }
        // If all windows of this remote app were minimized into the Dock, restore the first one on Cmd+Tab.
        let hasVisible = normals.contains { ($0.window?.isVisible == true) && ($0.window?.isMiniaturized == false) }
        if !hasVisible, let firstWin = normals.first?.window {
            if firstWin.isMiniaturized {
                firstWin.deminiaturize(nil)
            }
            firstWin.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let normals = proxyWindows.values.filter { !$0.isFloatingPopover }
        if normals.isEmpty {
            ipcClient.sendControl(ProxyToParentControl(kind: .reopenRequested))
            return false
        }
        focusHostedWindows(preferredWindowID: nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isTerminatingProgrammatically else {
            ipcClient.stop()
            return
        }
        if parentPID > 0, kill(parentPID, 0) == 0 {
            ipcClient.sendControlSynchronously(
                ProxyToParentControl(kind: .willTerminate, appKey: appKey, generation: generation)
            )
        }
        ipcClient.stop()
    }
}
