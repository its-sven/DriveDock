import Foundation
import Network

enum Reachability {
    /// True if a TCP connection to host:port can be opened within the timeout.
    static func check(host: String, port: Int, timeout: TimeInterval = 3) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock()
            var finished = false
            let finish: (Bool) -> Void = { reachable in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: reachable)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                // Not .waiting: right after waking up or a network change the route (Wi-Fi, VPN)
                // may still be coming up, and the connection retries by itself as soon as it is.
                // Giving up there made a server that answers a moment later count as unreachable.
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// First address (in configured order) that answers, e.g. LAN name first, then VPN address.
    /// All addresses are tried at the same time, so one that doesn't answer costs no extra wait.
    static func firstReachable(hosts: [String], port: Int) async -> String? {
        guard hosts.count > 1 else {
            guard let host = hosts.first else { return nil }
            return await check(host: host, port: port) ? host : nil
        }
        return await withCheckedContinuation { continuation in
            struct State { var answers: [Bool?]; var done = false }
            let state = LockedValue(State(answers: Array(repeating: nil, count: hosts.count)))
            for (index, host) in hosts.enumerated() {
                Task.detached {
                    let reachable = await check(host: host, port: port)
                    var result: String??
                    state.modify { s in
                        guard !s.done else { return }
                        s.answers[index] = reachable
                        switch decision(s.answers) {
                        case .pending: return
                        case .host(let i): result = .some(hosts[i])
                        case .none: result = .some(nil)
                        }
                        s.done = true
                    }
                    if let result { continuation.resume(returning: result) }
                }
            }
        }
    }

    enum Decision: Equatable {
        /// An address before the first reachable one hasn't answered yet.
        case pending
        case host(Int)
        case none
    }

    /// Decides as soon as the answers allow it: the first reachable address wins once every
    /// address before it has failed.
    static func decision(_ answers: [Bool?]) -> Decision {
        for (index, answer) in answers.enumerated() {
            guard let answer else { return .pending }
            if answer { return .host(index) }
        }
        return .none
    }
}
