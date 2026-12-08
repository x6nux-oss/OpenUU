import AppKit
import XCTest
@testable import OpenUUApp

@MainActor
final class ClipboardSyncTests: XCTestCase {
    func testRepublishedRemoteImageDoesNotSyncBack() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let imageBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEklEQVR4nGP4z8DAAMIM/4EAAB/uBfsL2WiLAAAAAElFTkSuQmCC"
        let image = try XCTUnwrap(Data(base64Encoded: imageBase64))
        let receiver = ClipboardSyncManager(pasteboard: pasteboard)
        receiver.applyRemoteClipboard(hash: "remote-image", clipKind: 1, text: nil, mimeType: "image/png", imageBase64: imageBase64)
        XCTAssertEqual(pasteboard.data(forType: .png), image)

        let received = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        let restored = NSPasteboardItem()
        for type in received.types {
            restored.setData(try XCTUnwrap(received.data(forType: type)), forType: type)
        }

        let monitor = ClipboardSyncManager(pasteboard: pasteboard)
        var sent: [Data] = []
        monitor.onSendImage = { _, _, data in sent.append(data) }
        monitor.start()
        defer { monitor.stop() }

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([restored]))
        monitor.syncNowIfChanged()
        XCTAssertTrue(sent.isEmpty)

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setData(image, forType: .png))
        monitor.syncNowIfChanged()
        XCTAssertEqual(sent, [image])
    }
}
