import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testCallbackAndPollOnlyForwardNewProgress() {
    let session = OtaSession(component: 9)
    XCTAssertTrue(session.shouldForwardProgress(stage: 2, percent: 42))
    XCTAssertFalse(session.shouldForwardProgress(stage: 2, percent: 42))
    XCTAssertFalse(session.shouldForwardProgress(stage: 2, percent: nil))
    XCTAssertFalse(session.shouldForwardProgress(stage: 2, percent: 39))
    XCTAssertTrue(session.shouldForwardProgress(stage: 2, percent: 43))
  }

  func testStageChangeWithoutProgressAndFirstZeroAreForwarded() {
    let session = OtaSession(component: 9)
    XCTAssertTrue(session.shouldForwardProgress(stage: 100, percent: nil))
    XCTAssertFalse(session.shouldForwardProgress(stage: 100, percent: nil))
    XCTAssertTrue(session.shouldForwardProgress(stage: 100, percent: 0))
    XCTAssertFalse(session.observedRunning)
    XCTAssertTrue(session.shouldForwardProgress(stage: 13, percent: 0))
    XCTAssertTrue(session.observedRunning)
    XCTAssertTrue(session.shouldForwardProgress(stage: 14, percent: nil))
    XCTAssertTrue(session.shouldForwardProgress(stage: 2, percent: 96))
    XCTAssertTrue(session.shouldForwardProgress(stage: 6, percent: 96))
    XCTAssertFalse(session.shouldForwardProgress(stage: 6, percent: nil))
  }

  func testResumeSeedsStageAndNewSessionsStartIndependently() {
    let resumed = OtaSession(component: 9, resumedStage: 5)
    XCTAssertTrue(resumed.observedRunning)
    XCTAssertFalse(resumed.shouldForwardProgress(stage: 5, percent: nil))
    XCTAssertTrue(resumed.shouldForwardProgress(stage: 2, percent: 64))
    let next = OtaSession(component: 9)
    XCTAssertFalse(next.observedRunning)
    XCTAssertTrue(next.shouldForwardProgress(stage: 2, percent: 64))
  }
}
