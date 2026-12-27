import Foundation

/// When the next automatic attempt of a failing profile is due.
struct RetrySchedule {
    static let longestDelay: TimeInterval = 300
    /// Pause after a server didn't answer. That check is a plain TCP connection without a
    /// login, so there is no account to lock and no reason to wait longer each time: a server
    /// that comes back is noticed by the next timer pass. Shorter than the timer interval on
    /// purpose, otherwise the check's own duration would make every other pass skip it.
    static let unreachableDelay: TimeInterval = 10

    private var retryAfter: [UUID: Date] = [:]
    private var failureCount: [UUID: Int] = [:]

    /// A failed login or mount: doubles the delay with every failure in a row and returns it.
    mutating func failed(_ id: UUID, firstDelay: TimeInterval, now: Date = Date()) -> TimeInterval {
        let count = (failureCount[id] ?? 0) + 1
        failureCount[id] = count
        let delay = min(firstDelay * pow(2, Double(count - 1)), Self.longestDelay)
        retryAfter[id] = now.addingTimeInterval(delay)
        return delay
    }

    /// The server didn't answer. Leaves the count of failed logins and mounts as it is, so an
    /// outage neither lengthens nor forgets their backoff.
    mutating func unreachable(_ id: UUID, now: Date = Date()) {
        retryAfter[id] = now.addingTimeInterval(Self.unreachableDelay)
    }

    mutating func succeeded(_ id: UUID) {
        failureCount[id] = nil
        retryAfter[id] = nil
    }

    mutating func reset() {
        self = RetrySchedule()
    }

    func mayRetry(_ id: UUID, now: Date = Date()) -> Bool {
        guard let after = retryAfter[id] else { return true }
        return now >= after
    }
}
