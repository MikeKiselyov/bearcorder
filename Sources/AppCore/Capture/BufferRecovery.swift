/// The screen buffer stopped on its own: the displays went away (the lid closed, a monitor was
/// unplugged, the Mac went to sleep) or macOS did not start the capture. It comes back by itself:
/// soon after the stop, then less often, and at once when a display appears or the Mac wakes up.
/// It never gives up: only turning the buffer off or a successful start ends the wait.
public struct BufferRecovery: Equatable {
    /// Seconds before each try; the last one repeats until the buffer is back.
    public static let delays: [Double] = [2, 5, 15, 30, 60]

    /// Tries in a row that fail for another reason than a missing display before they slow down. The
    /// reason may stay (a setting the capture refuses) or pass (macOS right after a wake up).
    public static let quickTriesForOtherErrors = 3
    /// Seconds between the tries after that.
    public static let slowDelay: Double = 300

    public private(set) var isWaiting = false
    public private(set) var attempts = 0
    /// Failed starts in a row that had a display and still did not work.
    private var otherErrors = 0
    /// Where the next pause is in `delays`; a display that appears starts it over.
    private var pace = 0

    public init() {}

    /// The buffer stopped, or could not start because no display was there. Waiting already, the
    /// tries keep their pace.
    public mutating func bufferLost() {
        if isWaiting { return }
        ended()
        isWaiting = true
    }

    /// A start failed. A missing display and other errors are counted apart: a night without a
    /// display must not use up the quick tries of the first other error in the morning.
    public mutating func startFailed(noDisplay: Bool) {
        bufferLost()
        if noDisplay {
            otherErrors = 0
        } else {
            otherErrors += 1
        }
    }

    /// A display appeared or the Mac woke up: whatever failed before may work now, so the tries are
    /// quick again.
    public mutating func displaysChanged() {
        pace = 0
        otherErrors = 0
    }

    /// Seconds until the next try, nil when nothing is waiting.
    public mutating func nextDelay() -> Double? {
        if !isWaiting { return nil }
        attempts += 1
        if otherErrors >= BufferRecovery.quickTriesForOtherErrors {
            return BufferRecovery.slowDelay
        }
        let index = min(pace, BufferRecovery.delays.count - 1)
        pace += 1
        return BufferRecovery.delays[index]
    }

    /// The buffer runs again, or the person turned it off.
    public mutating func ended() {
        isWaiting = false
        attempts = 0
        otherErrors = 0
        pace = 0
    }
}
