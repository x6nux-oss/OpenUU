import XCTest
@testable import OpenUUApp

final class VideoFeedbackTests: XCTestCase {
    func testProxyPreservesLocalVideoArrivalTime() throws {
        let packet = EncodedVideoPacket(
            codec: 1, flags: 1, windowID: 17, timestampUS: 123,
            width: 1920, height: 1080, data: Data([1, 2, 3]), receivedAtNS: 456
        )
        let framed = DockProxyWireCodec.encodeVideo(packet)
        let decoded = try XCTUnwrap(DockProxyWireCodec.decodeVideo(Data(framed.dropFirst(5))))
        XCTAssertEqual(decoded.receivedAtNS, 456)
        XCTAssertEqual(decoded.timestampUS, 123)
        XCTAssertEqual(decoded.data, packet.data)
    }
}
