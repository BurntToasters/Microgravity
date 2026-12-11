import XCTest
@testable import Microgravity

@MainActor
final class SamplingActivityGuardTests: XCTestCase {
    @MainActor
    private final class Recorder {
        var begun: [(options: ProcessInfo.ActivityOptions, reason: String, token: NSObject)] = []
        var ended: [NSObject] = []

        var live: Int { begun.count - ended.count }

        func makeGuard() -> SamplingActivityGuard {
            SamplingActivityGuard(
                begin: { [self] options, reason in
                    let token = NSObject()
                    begun.append((options, reason, token))
                    return token
                },
                end: { [self] token in
                    ended.append(token as! NSObject)
                })
        }
    }

    func testSamplingBeginsOneActivityThatAllowsIdleSystemSleep() {
        let recorder = Recorder()
        let activityGuard = recorder.makeGuard()

        activityGuard.update(isSampling: true)

        XCTAssertEqual(recorder.begun.count, 1)
        XCTAssertEqual(recorder.begun.first?.options, .userInitiatedAllowingIdleSystemSleep)
        XCTAssertFalse(recorder.begun.first?.reason.isEmpty ?? true)
        XCTAssertTrue(activityGuard.isActive)
        XCTAssertFalse(recorder.begun.first!.options.contains(.idleSystemSleepDisabled))
        XCTAssertFalse(recorder.begun.first!.options.contains(.idleDisplaySleepDisabled))
    }

    func testRepeatedUpdatesWithTheSameValueChangeNothing() {
        let recorder = Recorder()
        let activityGuard = recorder.makeGuard()

        activityGuard.update(isSampling: false)
        XCTAssertEqual(recorder.begun.count, 0)
        XCTAssertEqual(recorder.ended.count, 0)

        for _ in 0..<5 { activityGuard.update(isSampling: true) }
        XCTAssertEqual(recorder.begun.count, 1)
        XCTAssertEqual(recorder.ended.count, 0)

        for _ in 0..<5 { activityGuard.update(isSampling: false) }
        XCTAssertEqual(recorder.begun.count, 1)
        XCTAssertEqual(recorder.ended.count, 1)
    }

    func testPausingOrStoppingEndsTheActivity() {
        let recorder = Recorder()
        let activityGuard = recorder.makeGuard()

        activityGuard.update(isSampling: true)
        activityGuard.update(isSampling: false)

        XCTAssertEqual(recorder.live, 0)
        XCTAssertFalse(activityGuard.isActive)
        XCTAssertTrue(recorder.ended.first === recorder.begun.first?.token, "the token that began must be the one ended")
    }

    func testRepeatedPauseResumeNeverLeavesMoreThanOneLiveActivity() {
        let recorder = Recorder()
        let activityGuard = recorder.makeGuard()

        for _ in 0..<10 {
            activityGuard.update(isSampling: true)
            XCTAssertLessThanOrEqual(recorder.live, 1)
            activityGuard.update(isSampling: true)
            XCTAssertEqual(recorder.live, 1)
            activityGuard.update(isSampling: false)
            XCTAssertEqual(recorder.live, 0)
        }

        XCTAssertEqual(recorder.begun.count, 10)
        XCTAssertEqual(recorder.ended.count, 10)
        XCTAssertEqual(Set(recorder.begun.map { ObjectIdentifier($0.token) }).count, 10,
                       "each resume begins a fresh activity")
    }
}
