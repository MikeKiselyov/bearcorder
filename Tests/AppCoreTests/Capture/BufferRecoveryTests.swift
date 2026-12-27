import AppCore
import XCTest

/// Issue #17: the displays went away, the one try to restart the buffer 2 s later found no
/// display, and the buffer stayed on "Buffer error" even after the displays were back.
final class BufferRecoveryTests: XCTestCase {
    func testNothingWaitsAtFirst() {
        var recovery = BufferRecovery()
        XCTAssertFalse(recovery.isWaiting)
        XCTAssertNil(recovery.nextDelay())
    }

    func testAFailedTryKeepsWaiting() {
        var recovery = BufferRecovery()
        recovery.bufferLost()
        XCTAssertEqual(recovery.nextDelay(), 2)
        // The try found no display: the buffer is lost again, and the next try comes later.
        recovery.bufferLost()
        XCTAssertTrue(recovery.isWaiting)
        XCTAssertEqual(recovery.nextDelay(), 5)
    }

    func testTriesSlowDownAndNeverStop() {
        var recovery = BufferRecovery()
        recovery.bufferLost()
        var delays: [Double] = []
        for _ in 0..<8 {
            if let delay = recovery.nextDelay() {
                delays.append(delay)
            }
        }
        XCTAssertEqual(delays, [2, 5, 15, 30, 60, 60, 60, 60])
        XCTAssertTrue(recovery.isWaiting)
    }

    /// Seen on a Mac that slept overnight: many tries without a display, then one "Start stream
    /// failed", and the buffer stayed off for days.
    func testAnotherErrorAfterManyTriesWithoutADisplayDoesNotEndTheWait() {
        var recovery = BufferRecovery()
        recovery.bufferLost()
        for _ in 0..<50 {
            _ = recovery.nextDelay()
            recovery.startFailed(noDisplay: true)
        }
        recovery.startFailed(noDisplay: false)
        XCTAssertTrue(recovery.isWaiting)
        XCTAssertEqual(recovery.nextDelay(), 60)
    }

    func testOtherErrorsInARowSlowDownAndNeverStop() {
        var recovery = BufferRecovery()
        var delays: [Double] = []
        for _ in 0..<5 {
            recovery.startFailed(noDisplay: false)
            if let delay = recovery.nextDelay() {
                delays.append(delay)
            }
        }
        XCTAssertEqual(delays, [2, 5, 300, 300, 300])
        XCTAssertTrue(recovery.isWaiting)
        XCTAssertEqual(recovery.attempts, 5)
    }

    func testAMissingDisplayInBetweenKeepsTheTriesQuick() {
        var recovery = BufferRecovery()
        recovery.startFailed(noDisplay: false)
        recovery.startFailed(noDisplay: false)
        recovery.startFailed(noDisplay: true)
        recovery.startFailed(noDisplay: false)
        XCTAssertEqual(recovery.nextDelay(), 2)
    }

    func testADisplayThatAppearsMakesTheTriesQuickAgain() {
        var recovery = BufferRecovery()
        for _ in 0..<5 {
            recovery.startFailed(noDisplay: false)
            _ = recovery.nextDelay()
        }
        recovery.displaysChanged()
        XCTAssertTrue(recovery.isWaiting)
        XCTAssertEqual(recovery.nextDelay(), 2)
        XCTAssertEqual(recovery.nextDelay(), 5)
    }

    func testAStartOrPauseEndsTheWait() {
        var recovery = BufferRecovery()
        recovery.bufferLost()
        _ = recovery.nextDelay()
        _ = recovery.nextDelay()
        recovery.ended()
        XCTAssertFalse(recovery.isWaiting)
        XCTAssertNil(recovery.nextDelay())
        // A later loss starts from the quick tries again.
        recovery.bufferLost()
        XCTAssertEqual(recovery.nextDelay(), 2)
    }
}
