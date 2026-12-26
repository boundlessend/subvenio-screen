import XCTest

@MainActor
private final class StreamProbe: CaptureDriver {
    var starts: [StreamOptions] = []
    var updates: [StreamOptions] = []
    var refreshes: [Bool] = []
    var stops = 0
    var started: (() -> Void)?
    var updated: (() -> Void)?
    var continueStart: CheckedContinuation<Void, Never>?
    var failure: CaptureSession.Failure?
    var failStart = false

    func start(_ options: StreamOptions) async throws {
        starts.append(options)
        if failStart { throw CaptureError.overlayMissing }
        if let started {
            await withCheckedContinuation { continuation in
                continueStart = continuation
                started()
            }
        }
    }

    func update(_ options: StreamOptions, refreshFilter: Bool) async throws {
        updates.append(options)
        refreshes.append(refreshFilter)
        updated?()
    }

    func stop() { stops += 1 }
}

final class CaptureSessionTests: XCTestCase {
    private func options(scale: Double = 1, hz: Int = 120, lowPower: Bool = false) -> StreamOptions {
        StreamOptions(
            profile: DisplayProfile(size: CGSize(width: 800, height: 600), scale: 2, framesPerSecond: hz),
            showsCursor: false,
            quality: CaptureQuality(scale: scale, frameRateCap: 60),
            lowPower: lowPower
        )
    }

    func testRateHonoursDisplayCapAndLowPower() {
        let uncapped = StreamOptions(
            profile: options().profile, showsCursor: false,
            quality: CaptureQuality(scale: 1, frameRateCap: 0), lowPower: false
        )
        XCTAssertEqual(uncapped.queueDepth, 5)
        XCTAssertEqual(options().queueDepth, 4)
        XCTAssertEqual(options().framesPerSecond, 60)
        XCTAssertEqual(options(hz: 24).framesPerSecond, 24)
        XCTAssertEqual(options(lowPower: true).framesPerSecond, 30)
    }

    func testOnlyNewestFrameSurvivesContention() {
        var queue = LatestFrameQueue<Int>()
        XCTAssertTrue(queue.submit(1).start)
        for frame in 2...100 {
            let accepted = queue.submit(frame)
            XCTAssertFalse(accepted.start)
            XCTAssertEqual(accepted.replaced, frame == 2 ? nil : frame - 1)
        }
        XCTAssertEqual(queue.finish(), 100)
        XCTAssertNil(queue.finish())
        XCTAssertTrue(queue.submit(101).start)
        XCTAssertNil(queue.finish())
    }

    @MainActor
    func testCancellationBeforeStartAndDuringStart() async {
        let entered = expectation(description: "driver reached start")
        let probe = StreamProbe()
        probe.started = { entered.fulfill() }
        let session = CaptureSession(
            options: options(), makeDriver: { _ in probe },
            onReady: { XCTFail("stale start") }, onStop: { _ in XCTFail("stale failure") }
        )
        for _ in 0..<100 {
            session.resume()
            session.pause()
        }
        session.resume()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(probe.starts.count, 1)
        session.pause()
        probe.continueStart?.resume()
        await Task.yield()
        XCTAssertEqual(probe.stops, 1)
    }

    @MainActor
    func testWakeReportsItsOwnErrorButIgnoresOldStop() async {
        let first = StreamProbe()
        let second = StreamProbe()
        second.failStart = true
        let ready = expectation(description: "ready")
        let failed = expectation(description: "wake failure")
        let session = CaptureSession(options: options(), makeDriver: { failure in
            if !first.starts.isEmpty { return second }
            first.failure = failure
            return first
        }, onReady: { ready.fulfill() }, onStop: { error in
            guard case CaptureError.overlayMissing = error else { return XCTFail("wrong session") }
            failed.fulfill()
        })
        session.resume()
        await fulfillment(of: [ready], timeout: 3)
        session.pause()
        session.configure(options(scale: 0.5))
        session.resume()
        first.failure?(CaptureError.noDisplay)
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertEqual(second.starts, [options(scale: 0.5)])
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.stops, 1)
    }

    @MainActor
    func testBurstDuringStartUpdatesOnlyLastConfiguration() async {
        let entered = expectation(description: "starting")
        let updated = expectation(description: "updated")
        let probe = StreamProbe()
        probe.started = { entered.fulfill() }
        probe.updated = { updated.fulfill() }
        let session = CaptureSession(
            options: options(), makeDriver: { _ in probe },
            onReady: {}, onStop: { _ in XCTFail("unexpected stop") }
        )
        session.resume()
        await fulfillment(of: [entered], timeout: 3)
        session.configure(options(scale: 0.75))
        session.configure(options(scale: 0.5))
        probe.continueStart?.resume()
        await fulfillment(of: [updated], timeout: 3)
        XCTAssertEqual(probe.starts.count, 1)
        XCTAssertEqual(probe.updates, [options(scale: 0.5)])
        XCTAssertEqual(probe.refreshes, [false])
        let refreshed = expectation(description: "display changed")
        probe.updated = { refreshed.fulfill() }
        session.configure(options(hz: 60))
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertEqual(probe.refreshes, [false, true])
        session.pause()
    }

    @MainActor
    func testMissingWindowReportedOnFirstPoll() {
        var calls = 0
        let tracker = WindowTracker(windowID: 123, lookup: { _ in nil }, onChange: { frame in
            XCTAssertNil(frame)
            calls += 1
        })
        XCTAssertEqual(calls, 0)
        tracker.resume()
        XCTAssertEqual(calls, 1)
    }
}
