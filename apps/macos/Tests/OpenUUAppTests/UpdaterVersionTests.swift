import XCTest
@testable import OpenUUApp

final class UpdaterVersionTests: XCTestCase {
    func testStableTagNormalization() {
        XCTAssertEqual(AppVersion.normalizeBuildTag("v0.9.0"), "")
        XCTAssertEqual(AppVersion.normalizeBuildTag("0.9.0"), "")
    }

    func testChannelVersionComparison() {
        XCTAssertTrue(AppVersion.isNewer(
            currentVersion: "0.8.3-exp.1",
            currentBuildTag: "exp.1",
            latestTag: "v0.8.3-exp.2",
            channel: .beta))
        XCTAssertTrue(AppVersion.isNewer(
            currentVersion: "0.8.3-exp.2",
            currentBuildTag: "exp.2",
            latestTag: "v0.8.3",
            channel: .stable))
        XCTAssertFalse(AppVersion.isNewer(
            currentVersion: "0.8.3-exp.2",
            currentBuildTag: "exp.2",
            latestTag: "v0.8.3-exp.2",
            channel: .beta))
    }

    func testDevComparison() {
        XCTAssertTrue(AppVersion.isDevTag("dev-20261207123059"))
        XCTAssertFalse(AppVersion.isDevTag("dev-2026120712305"))
        XCTAssertTrue(AppVersion.isNewer(
            currentVersion: "0.8.3",
            currentBuildTag: "dev-20261207123059",
            latestTag: "dev-20261207123100",
            channel: .dev))
        XCTAssertFalse(AppVersion.isNewer(
            currentVersion: "0.8.3",
            currentBuildTag: "dev-20261207123100",
            latestTag: "dev-20261207123059",
            channel: .dev))
    }
}
