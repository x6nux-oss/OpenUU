import AppKit
import XCTest
@testable import OpenUUApp

@MainActor
final class ProxyWindowSizingTests: XCTestCase {
    func testToolbarSettingsSurviveProxyIPC() throws {
        let request = ProxyToParentControl(kind: .setVideoPreferences, windowID: 7, streamQuality: .original)
        let decodedRequest = try JSONDecoder().decode(ProxyToParentControl.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decodedRequest.kind, .setVideoPreferences)
        XCTAssertEqual(decodedRequest.windowID, 7)
        XCTAssertEqual(decodedRequest.streamQuality, .original)

        let settings = ParentToProxyControl(kind: .syncInitialState, debugHUDPosition: .topCenter,
                                            streamQuality: .original, prefersChroma444: true)
        let decodedSettings = try JSONDecoder().decode(ParentToProxyControl.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decodedSettings.debugHUDPosition, .topCenter)
        XCTAssertEqual(decodedSettings.streamQuality, .original)
        XCTAssertEqual(decodedSettings.prefersChroma444, true)
    }

    func testVideoStatsRespectAllSixPositionsAndFitNarrowWindows() {
        let bounds = CGRect(x: 0, y: 0, width: 700, height: 400)
        let positions = VideoHUDPosition.allCases.map {
            $0.frame(in: bounds, width: 300, height: 24, topInset: 10).origin
        }
        XCTAssertEqual(positions, [
            CGPoint(x: 10, y: 366), CGPoint(x: 200, y: 366), CGPoint(x: 390, y: 366),
            CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 10), CGPoint(x: 390, y: 10),
        ])
        let narrow = CGRect(x: 0, y: 0, width: 120, height: 80)
        let frame = VideoHUDPosition.topRight.frame(in: narrow, width: 300, height: 24, topInset: 38)
        XCTAssertEqual(frame, CGRect(x: 10, y: 18, width: 100, height: 24))
    }

    func testRemoteSizeChangesOnlyUpdateVideoAfterInitialFit() throws {
        let controller = ProxyWindowController(bridge: SizingTestSink())

        controller.syncRemoteFrameSize(windowID: 7, width: 800, height: 600)
        let window = try XCTUnwrap(controller.window)
        let initialFrameSize = window.frame.size

        controller.syncRemoteFrameSize(windowID: 7, width: 1000, height: 760)
        window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.remoteLogicalSize.width, 500, accuracy: 0.5)
        XCTAssertEqual(controller.remoteLogicalSize.height, 380, accuracy: 0.5)
        XCTAssertEqual(window.frame.width, initialFrameSize.width, accuracy: 1)
        XCTAssertEqual(window.frame.height, initialFrameSize.height, accuracy: 1)
        XCTAssertEqual(controller.renderer.displayLayer.frame.size, CGSize(width: 500, height: 380))
    }

    func testInitialFitClampsExtremeRemoteSize() {
        let controller = ProxyWindowController(bridge: SizingTestSink())
        controller.syncRemoteFrameSize(windowID: 7, width: 80, height: 60)

        XCTAssertGreaterThanOrEqual(controller.window?.frame.width ?? 0, 320)
        XCTAssertGreaterThanOrEqual(controller.window?.frame.height ?? 0, 240)
    }

    func testFloatingPopoverStillFollowsHostSize() {
        let controller = ProxyWindowController(bridge: SizingTestSink())
        controller.configureFloatingPopover(isFloating: true, isOverlayPreview: false)
        controller.updatePopoverPlacement(
            parentFrame: NSRect(x: 100, y: 100, width: 500, height: 400),
            relX: 20,
            relY: 20,
            fallbackSize: CGSize(width: 160, height: 120)
        )

        controller.syncRemoteFrameSize(windowID: 7, width: 320, height: 240)
        let initialSize = try! XCTUnwrap(controller.window?.frame.size)
        controller.syncRemoteFrameSize(windowID: 7, width: 640, height: 480)

        XCTAssertGreaterThan(abs((controller.window?.frame.width ?? 0) - initialSize.width), 1)
        XCTAssertEqual(controller.window?.frame.width ?? 0, 320, accuracy: 1)
        XCTAssertEqual(controller.window?.frame.height ?? 0, 240, accuracy: 1)
    }

    func testFullDesktopStillFollowsHostSize() {
        let controller = ProxyWindowController(bridge: SizingTestSink())

        controller.syncRemoteFrameSize(
            windowID: MultiWindowCaptureManager.fullDesktopWindowID,
            width: 800,
            height: 600
        )
        controller.syncRemoteFrameSize(
            windowID: MultiWindowCaptureManager.fullDesktopWindowID,
            width: 1200,
            height: 800
        )

        XCTAssertEqual(controller.window?.frame.width ?? 0, 600, accuracy: 1)
        XCTAssertEqual(controller.window?.frame.height ?? 0, 400, accuracy: 1)
    }

    func testSingleWindowResizeDoesNotSnapBackAfterHostFrameUpdate() async throws {
        let sink = SizingTestSink()
        let controller = ProxyWindowController(bridge: sink)
        controller.syncRemoteFrameSize(windowID: 7, width: 800, height: 600)
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        let targetFrame = NSRect(
            origin: controller.window?.frame.origin ?? .zero,
            size: NSSize(width: 640, height: 480)
        )
        controller.window?.setFrame(targetFrame, display: false)

        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))

        XCTAssertEqual(sink.resizeCalls.count, 1)
        XCTAssertEqual(sink.resizeCalls[0].width, 640, accuracy: 0.5)
        XCTAssertEqual(sink.resizeCalls[0].height, 480, accuracy: 0.5)

        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(controller.window?.frame.width ?? 0, 640, accuracy: 0.5)
        XCTAssertEqual(controller.window?.frame.height ?? 0, 480, accuracy: 0.5)
    }

    func testUnchangedLiveResizeDoesNotSendWindowSize() {
        let sink = SizingTestSink()
        let controller = ProxyWindowController(bridge: sink)
        controller.syncRemoteFrameSize(windowID: 7, width: 800, height: 600)

        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))

        XCTAssertTrue(sink.resizeCalls.isEmpty)
    }
}

private final class SizingTestSink: ProxyInputSink {
    private(set) var resizeCalls: [(width: Float, height: Float)] = []
    func sendMouse(
        windowID: UInt32,
        x: Float,
        y: Float,
        type: UInt8,
        button: UInt32,
        clickCount: UInt32,
        modifiers: UInt32
    ) {}

    func sendScroll(
        windowID: UInt32,
        x: Float,
        y: Float,
        deltaX: Float,
        deltaY: Float,
        isContinuous: Bool,
        modifiers: UInt32
    ) {}

    func sendKey(
        windowID: UInt32,
        keyCode: UInt32,
        isDown: Bool,
        isRepeat: Bool,
        modifiers: UInt32
    ) {}

    func sendTextCommit(windowID: UInt32, text: String) {}

    func sendResizeWindow(windowID: UInt32, width: Float, height: Float) {
        resizeCalls.append((width, height))
    }

    func sendFileBlob(windowID: UInt32, x: Float, y: Float, fileURL: URL) {}
}
