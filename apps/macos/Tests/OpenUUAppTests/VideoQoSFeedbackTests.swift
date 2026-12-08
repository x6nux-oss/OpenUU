import XCTest
@testable import OpenUUApp

final class VideoQoSFeedbackTests: XCTestCase {
    func testInitialBacklogReducesQualityAndEmptyQueueAllowsRecovery() {
        var state = VideoQoSState()
        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 400))
        }
        XCTAssertLessThan(state.bitrateScale, 1)
        for _ in 0..<12 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 0))
        }
        XCTAssertEqual(state.bitrateScale, 1)
    }

    func testNetworkCongestionReducesBitrateBeforeFPSOrResolution() {
        var state = VideoQoSState()
        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 20))
        }

        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 300))
        }
        XCTAssertLessThan(state.bitrateScale, 1)
        XCTAssertEqual(state.fpsScale, 1)
        XCTAssertEqual(state.resolutionScale, 1)

        for _ in 0..<30 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 300))
        }
        XCTAssertLessThan(state.fpsScale, 1)
        XCTAssertLessThan(state.resolutionScale, 1)
    }

    func testReceiverOnlySamplesDoNotTouchNetworkQualityOrRecovery() {
        var state = VideoQoSState()
        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 20))
        }
        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(queueDelayMs: 300))
        }
        let reduced = state.bitrateScale

        for _ in 0..<10 {
            state.ingest(VideoFeedbackSample(receivedFPS: 60))
        }
        XCTAssertEqual(state.bitrateScale, reduced)
        XCTAssertEqual(state.networkSampleCount, 6)
    }

    func testRendererBacklogLimitsFPSWithoutReducingNetworkQuality() {
        var state = VideoQoSState()
        for _ in 0..<3 {
            state.ingest(VideoFeedbackSample(displayQueueMs: 300, rendererStalls: 1))
        }

        XCTAssertLessThan(state.receiverFPSScale, 1)
        XCTAssertEqual(state.bitrateScale, 1)
        XCTAssertEqual(state.networkSampleCount, 0)
    }

    func testStaticRefreshStopsAfterDeliveryAndBoundsRetries() {
        var state = StaticRefreshState()
        let first = state.begin()
        XCTAssertNotNil(first)
        XCTAssertTrue(state.delivered(first!))
        XCTAssertFalse(state.hasPending)

        guard let retry = state.begin() else { return XCTFail("second refresh must start") }
        XCTAssertFalse(state.delivered(retry + 1))
        XCTAssertTrue(state.timedOut(retry))
        let third = state.begin()
        XCTAssertNotNil(third)
        XCTAssertNotEqual(third, retry)
        XCTAssertTrue(state.timedOut(third!))
        let fourth = state.begin()
        XCTAssertNotNil(fourth)
        XCTAssertFalse(state.timedOut(fourth!))
        XCTAssertNil(state.begin())
        state.cancel()
        XCTAssertNotNil(state.begin())
    }
}
