import AppKit

enum DesktopSessionAction: Int32, Codable, Sendable {
    case query, capabilities, chat, lock, restart, lockOnDisconnect, virtualDisplay, result
    case voice, voiceResponse, blockLocalInput, privacy
    case switchSides, switchSidesComplete

    static let vp9Capability: UInt32 = 1 << 16
    static let vp8Capability: UInt32 = 1 << 17
    static let av1Capability: UInt32 = 1 << 18
    var capability: UInt32 { 1 << UInt32(rawValue) }

    static func lockScreen() -> Bool {
        guard AXIsProcessTrusted(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: false) else { return false }
        down.flags = [.maskControl, .maskCommand]
        up.flags = down.flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}

struct DesktopSwitchOffer: Codable, Sendable {
    let target: String
    let nonce: String

    init?(target: String) {
        guard !target.isEmpty else { return nil }
        self.target = target
        nonce = UUID().uuidString
    }

    func encode() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
final class DesktopVoiceSession: NSObject {
    private let capture = DesktopVoiceCapture()
    private let playback = AudioStreamPlayer()
    private var generation = 0
    private var outgoing = false
    private var incoming = false
    private var active = false
    private var callPanel: NSPanel?
    private weak var callBridge: OpenUUBridge?
    var engaged: Bool { outgoing || incoming || active }
    var onChange: (() -> Void)?

    func toggle(over bridge: OpenUUBridge) {
        if engaged { stop(over: bridge) }
        else {
            outgoing = bridge.sendDesktopAction(.voice, enabled: true)
            onChange?()
        }
    }

    func receive(_ packet: EncodedAudioPacket) {
        guard active, packet.codec == 1, packet.channels == 1,
              (8_000...48_000).contains(packet.sampleRate), packet.data.count <= 8192,
              packet.data.count.isMultiple(of: 2) else { return }
        playback.enqueue(packet)
    }

    func handle(_ action: DesktopSessionAction, enabled: Bool, bridge: OpenUUBridge) async {
        let current = generation
        if action == .voice, enabled {
            guard !engaged else {
                bridge.sendDesktopAction(.voiceResponse, enabled: false)
                return
            }
            incoming = true
            onChange?()
            let alert = NSAlert()
            let chinese = L10n.current == .zhHans || L10n.current == .zhHant
            alert.messageText = chinese ? "接受语音通话？" : "Accept voice call?"
            alert.informativeText = chinese ? "接受后将与对端共享麦克风。" : "Accepting shares your microphone with the peer."
            alert.addButton(withTitle: chinese ? "拒绝" : "Decline")
            alert.addButton(withTitle: chinese ? "接受" : "Accept")
            NSApp.activate(ignoringOtherApps: true)
            let accepted = alert.runModal() == .alertSecondButtonReturn
            guard generation == current else { return }
            if accepted { await start(over: bridge) }
            guard generation == current else { return }
            incoming = false
            bridge.sendDesktopAction(.voiceResponse, enabled: active)
        } else if action == .voiceResponse {
            guard outgoing else { return }
            if enabled { await start(over: bridge) }
            guard generation == current else { return }
            outgoing = false
            if enabled && !active { bridge.sendDesktopAction(.voice, enabled: false) }
        } else {
            stop()
        }
        onChange?()
    }

    func stop(over bridge: OpenUUBridge? = nil) {
        if engaged { bridge?.sendDesktopAction(.voice, enabled: false) }
        generation += 1
        active = false
        outgoing = false
        incoming = false
        capture.stop()
        playback.stop()
        callPanel?.orderOut(nil)
        callPanel = nil
        callBridge = nil
        onChange?()
    }

    private func start(over bridge: OpenUUBridge) async {
        let current = generation
        let started = await capture.start { packet in
            bridge.sendAudioFrame(codec: packet.codec, flags: packet.flags, channels: packet.channels,
                                  sampleRate: packet.sampleRate, timestampUS: packet.timestampUS, data: packet.data)
        }
        guard generation == current else { return }
        active = started
        if started { showCallPanel(over: bridge) }
    }

    private func showCallPanel(over bridge: OpenUUBridge) {
        let chinese = L10n.current == .zhHans || L10n.current == .zhHant
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 76),
                            styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.title = chinese ? "麦克风正在共享" : "Microphone is on"
        let button = NSButton(title: chinese ? "结束通话" : "End Call", target: self, action: #selector(endCall))
        panel.contentView = NSStackView(views: [button])
        panel.center()
        panel.orderFrontRegardless()
        callBridge = bridge
        callPanel = panel
    }

    @objc private func endCall() { stop(over: callBridge) }
}

@MainActor
final class DesktopSessionChat: NSObject {
    var onSend: ((String) -> Bool)?

    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = localized("会话聊天", "Session Chat")
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 270, height: 160)
        panel.center()
        transcriptView.isEditable = false
        input.placeholderString = localized("输入消息", "Enter a message")
        input.target = self
        input.action = #selector(send)
        let button = NSButton(title: localized("发送", "Send"), target: self, action: #selector(send))
        button.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [input, button])
        let content = NSStackView(views: [transcript, row])
        content.orientation = .vertical
        content.spacing = 8
        content.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        panel.contentView = content
        return panel
    }()

    private let transcript = NSTextView.scrollableTextView()
    private let input = NSTextField()
    private var transcriptView: NSTextView { transcript.documentView as! NSTextView }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
    }

    func receive(_ text: String) {
        _ = panel
        append(text, local: false)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func reset() {
        panel.orderOut(nil)
        transcriptView.string = ""
        input.stringValue = ""
    }

    @objc private func send() {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.utf8.count <= 4096, onSend?(text) == true else { NSSound.beep(); return }
        input.stringValue = ""
        append(text, local: true)
    }

    private func append(_ text: String, local: Bool) {
        let sender = local ? localized("我", "Me") : localized("对端", "Peer")
        transcriptView.string = String((transcriptView.string + "\(sender): \(text)\n").suffix(65_536))
        transcriptView.scrollToEndOfDocument(nil)
    }

    private func localized(_ chinese: String, _ english: String) -> String {
        L10n.current == .zhHans || L10n.current == .zhHant ? chinese : english
    }
}
