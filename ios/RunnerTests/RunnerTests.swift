import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testNetworkStatusUsesSDKChannels() {
    for type: UInt in [1, 2, 5, 6] {
      XCTAssertTrue(DeviceNetworkStatus.online(
        aggregate: true, type: type, cloud: false, lan: false, ble: true
      ))
    }
    // 蓝牙独占时忽略陈旧的云端和 LAN 标记。
    XCTAssertFalse(DeviceNetworkStatus.online(
      aggregate: true, type: 4, cloud: true, lan: true, ble: true
    ))
    XCTAssertFalse(DeviceNetworkStatus.online(
      aggregate: false, type: 0, cloud: true, lan: true, ble: false
    ))
  }

  func testNetworkStatusWithoutChannelDetail() {
    XCTAssertTrue(DeviceNetworkStatus.online(
      aggregate: true, type: 0, cloud: true, lan: false, ble: true
    ))
    XCTAssertTrue(DeviceNetworkStatus.online(
      aggregate: true, type: 0, cloud: false, lan: true, ble: nil
    ))
    for ble: Bool? in [false, true, nil] {
      XCTAssertEqual(DeviceNetworkStatus.online(
        aggregate: true, type: 0, cloud: false, lan: false, ble: ble
      ), ble == false)
    }
  }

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
