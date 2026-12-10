import AppKit
import XCTest
@testable import OpenUUApp

@MainActor
final class ProxyWindowInputTests: XCTestCase {
    func testSingleWindowCommitsLocalInputMethodText() throws {
        let sink = WindowInputTestSink()
        let controller = ProxyWindowController(bridge: sink)
        controller.syncRemoteFrameSize(windowID: 7, width: 1600, height: 1200)
        let view = try XCTUnwrap(controller.window?.contentView as? ProxyInteractiveView)
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertTrue(sink.text.isEmpty)
        let selectionKeyUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        view.keyUp(with: selectionKeyUp)
        view.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(sink.text, ["你好"])
        XCTAssertTrue(sink.keys.isEmpty)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertNotNil(view.inputContext)
    }

    func testMarkedTextDisplaysAtCaretUntilCommitOrCancel() throws {
        let sink = WindowInputTestSink()
        let controller = ProxyWindowController(bridge: sink)
        controller.syncRemoteFrameSize(windowID: 7, width: 1000, height: 800)
        let view = try XCTUnwrap(controller.window?.contentView as? ProxyInteractiveView)
        let replacement = NSRange(location: NSNotFound, length: 0)
        view.updateTextCaret(CGRect(x: 140, y: 120, width: 1, height: 20))
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: replacement)
        let label = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? CATextLayer }.first)

        XCTAssertFalse(label.isHidden)
        XCTAssertEqual((label.string as? NSAttributedString)?.string, "nihao")
        XCTAssertEqual(label.frame.minX, 140, accuracy: 1)
        XCTAssertEqual(label.frame.minY, 260, accuracy: 1)
        XCTAssertTrue(sink.text.isEmpty)

        view.updateTextCaret(CGRect(x: 497, y: 120, width: 1, height: 20))
        XCTAssertEqual(label.frame.maxX, view.bounds.maxX, accuracy: 1)
        view.unmarkText()
        XCTAssertTrue(label.isHidden)
        XCTAssertTrue(sink.text.isEmpty)

        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
        XCTAssertEqual((label.string as? NSAttributedString)?.string, "ni")
        view.insertText("你", replacementRange: replacement)
        XCTAssertTrue(label.isHidden)
        XCTAssertEqual(sink.text, ["你"])
    }

    func testMouseMovementAndExitAreForwarded() throws {
        let sink = WindowInputTestSink()
        let controller = ProxyWindowController(bridge: sink)
        controller.syncRemoteFrameSize(windowID: 7, width: 1600, height: 1200)
        let view = try XCTUnwrap(controller.window?.contentView as? ProxyInteractiveView)
        let movement = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: 300, y: 300), modifierFlags: [],
            timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 0, pressure: 0
        ))
        view.mouseMoved(with: movement)
        view.mouseExited(with: movement)
        XCTAssertEqual(sink.mouseTypes, [0, 4])
    }

    func testPopoverTracksScaledParentContent() throws {
        let controller = ProxyWindowController(bridge: WindowInputTestSink())
        controller.configureFloatingPopover(isFloating: true, isOverlayPreview: false)
        controller.updatePopoverPlacement(
            parentFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            relX: 160, relY: 240, fallbackSize: CGSize(width: 240, height: 30),
            scale: CGSize(width: 0.8, height: 0.8)
        )
        controller.syncRemoteFrameSize(windowID: 8, width: 480, height: 60)
        XCTAssertEqual(controller.window?.frame.minX ?? 0, 260, accuracy: 1)
        XCTAssertEqual(controller.window?.frame.maxY ?? 0, 460, accuracy: 1)
        XCTAssertEqual(controller.window?.frame.width ?? 0, 192, accuracy: 1)
        XCTAssertEqual(controller.window?.frame.height ?? 0, 24, accuracy: 1)
    }

    func testEmbeddedPopoverUsesLogicalSizeAndStaysInsideParent() throws {
        let controller = ProxyWindowController(bridge: WindowInputTestSink())
        controller.syncRemoteFrameSize(windowID: 7, width: 1000, height: 800)
        let view = try XCTUnwrap(controller.window?.contentView as? ProxyInteractiveView)
        let renderer = VideoDisplayRenderer()
        let spec = ParentToProxyWindowSpec(windowID: 8, title: "Menu", kind: 2, parentWindowID: 7,
                                           relX: 450, relY: 375, width: 120, height: 80,
                                           isOverlayPreview: false, suggestedOriginX: 0, suggestedOriginY: 0)
        controller.upsertOverlay(windowID: 8, renderer: renderer, spec: spec)
        view.layoutSubtreeIfNeeded()

        let overlay = try XCTUnwrap(view.subviews.first { $0.layer === renderer.displayLayer.superlayer })
        XCTAssertEqual(overlay.frame, CGRect(x: 380, y: 0, width: 120, height: 80))
        controller.removeOverlay(windowID: 8)
        XCTAssertNil(overlay.superview)
    }

    func testReopenedAppRestoresZoomWithoutAffectingOtherApps() throws {
        let suite = "OpenUUWindowScaleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ProxyWindowController(bridge: WindowInputTestSink())
        controller.restoreScalePreference(key: "device-a|app-a", defaults: defaults)
        controller.syncRemoteFrameSize(windowID: 7, width: 1600, height: 1200)
        let view = try XCTUnwrap(controller.window?.contentView as? ProxyInteractiveView)
        view.setCustomVideoScale(0.8)

        let reopened = ProxyWindowController(bridge: WindowInputTestSink())
        reopened.restoreScalePreference(key: "device-a|app-a", defaults: defaults)
        reopened.syncRemoteFrameSize(windowID: 9, width: 1200, height: 900)
        let reopenedView = try XCTUnwrap(reopened.window?.contentView as? ProxyInteractiveView)
        XCTAssertEqual(reopenedView.bounds.size, CGSize(width: 480, height: 360))
        XCTAssertEqual(reopenedView.remoteWindowSize(for: reopenedView.bounds.size), CGSize(width: 600, height: 450))

        let otherApp = ProxyWindowController(bridge: WindowInputTestSink())
        otherApp.restoreScalePreference(key: "device-a|app-b", defaults: defaults)
        otherApp.syncRemoteFrameSize(windowID: 10, width: 1200, height: 900)
        XCTAssertEqual(otherApp.window?.contentView?.bounds.size, CGSize(width: 600, height: 450))
    }

    func testLocalCandidateRectTracksRemoteCaretAtCustomZoom() throws {
        let controller = ProxyWindowController(bridge: WindowInputTestSink())
        controller.syncRemoteFrameSize(windowID: 7, width: 1600, height: 1200)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView as? ProxyInteractiveView)
        view.setCustomVideoScale(0.8)
        controller.syncRemoteFrameSize(windowID: 7, width: 2000, height: 1500)
        view.updateTextCaret(CGRect(x: 400, y: 300, width: 1, height: 20))

        let screenRect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let localRect = view.convert(window.convertFromScreen(screenRect), from: nil)
        XCTAssertEqual(localRect.minX, 320, accuracy: 1)
        XCTAssertEqual(localRect.minY, view.bounds.maxY - 256, accuracy: 1)
        XCTAssertEqual(localRect.height, 16, accuracy: 1)

        window.setContentSize(CGSize(width: 400, height: 300))
        let resized = view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(), actualRange: nil)), from: nil)
        XCTAssertEqual(resized.minX, 160, accuracy: 1)
        XCTAssertEqual(resized.minY, 172, accuracy: 1)
        XCTAssertEqual(resized.height, 8, accuracy: 1)
    }

    func testMissingCaretFallsBackToLastClick() throws {
        let controller = ProxyWindowController(bridge: WindowInputTestSink())
        controller.syncRemoteFrameSize(windowID: 7, width: 1600, height: 1200)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView as? ProxyInteractiveView)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 250, y: 180), modifierFlags: [],
            timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        view.mouseDown(with: click)
        view.updateTextCaret(CGRect(x: 400, y: 300, width: 1, height: 20))
        view.updateTextCaret(nil)
        let rect = window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(), actualRange: nil))
        XCTAssertEqual(rect.minX, 250, accuracy: 1)
        XCTAssertEqual(rect.minY, 162, accuracy: 1)
        view.updateTextCaret(CGRect(x: 400, y: 300, width: 1, height: 1_000_000))
        XCTAssertEqual(view.firstRect(forCharacterRange: NSRange(), actualRange: nil), window.convertToScreen(rect))
        view.releaseRemoteInput()
    }

    func testCaretPositionSurvivesProxyIPC() throws {
        let message = ParentToProxyControl(kind: .textCaret, windowID: 7,
                                          caretRect: CGRect(x: 240, y: 360, width: 1, height: 18))
        let decoded = try JSONDecoder().decode(ParentToProxyControl.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(decoded.kind, .textCaret)
        XCTAssertEqual(decoded.windowID, 7)
        XCTAssertEqual(decoded.caretRect, message.caretRect)
    }
}

private final class WindowInputTestSink: ProxyInputSink {
    private(set) var keys: [(code: UInt32, isDown: Bool)] = []
    private(set) var text: [String] = []
    private(set) var mouseTypes: [UInt8] = []

    func sendKey(windowID: UInt32, keyCode: UInt32, isDown: Bool, isRepeat: Bool, modifiers: UInt32) {
        keys.append((keyCode, isDown))
    }
    func sendTextCommit(windowID: UInt32, text: String) { self.text.append(text) }
    func sendMouse(windowID: UInt32, x: Float, y: Float, type: UInt8, button: UInt32, clickCount: UInt32, modifiers: UInt32) {
        mouseTypes.append(type)
    }
    func sendScroll(windowID: UInt32, x: Float, y: Float, deltaX: Float, deltaY: Float, isContinuous: Bool, modifiers: UInt32) {}
    func sendResizeWindow(windowID: UInt32, width: Float, height: Float) {}
    func sendFileBlob(windowID: UInt32, x: Float, y: Float, fileURL: URL) {}
}
