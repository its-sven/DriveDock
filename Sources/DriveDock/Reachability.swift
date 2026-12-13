import Foundation
import Network

enum Reachability {
    enum Answer: Equatable {
        case reachable
        case unreachable
        /// macOS blocks the connection: Local Network access is off for DriveDock (System
        /// Settings › Privacy & Security › Local Network).
        case localNetworkDenied
    }

    /// Whether a TCP connection to host:port can be opened within the timeout.
    static func check(host: String, port: Int, timeout: TimeInterval = 3) async -> Answer {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .unreachable }
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock()
            var finished = false
            let finish: (Answer) -> Void = { answer in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: answer)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.reachable)
                // Otherwise not .waiting: right after waking up or a network change the route
                // (Wi-Fi, VPN) may still be coming up, and the connection retries by itself as
                // soon as it is. Giving up there made a server that answers a moment later count
                // as unreachable. A denied permission doesn't come back by itself, though.
                case .waiting, .failed:
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        finish(.localNetworkDenied)
                    } else if case .failed = state {
                        finish(.unreachable)
                    }
                case .cancelled: finish(.unreachable)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(.unreachable) }
        }
    }

    enum Outcome: Equatable {
        case host(String)
        case unreachable
        case localNetworkDenied
    }

    /// First address (in configured order) that answers, e.g. LAN name first, then VPN address.
    /// All addresses are tried at the same time, so one that doesn't answer costs no extra wait.
    static func firstReachable(hosts: [String], port: Int) async -> Outcome {
        guard !hosts.isEmpty else { return .unreachable }
        return await withCheckedContinuation { continuation in
            struct State { var answers: [Answer?]; var done = false }
            let state = LockedValue(State(answers: Array(repeating: nil, count: hosts.count)))
            for (index, host) in hosts.enumerated() {
                Task.detached {
                    let answer = await check(host: host, port: port)
                    var result: Outcome?
                    state.modify { s in
                        guard !s.done else { return }
                        s.answers[index] = answer
                        switch decision(s.answers.map { $0.map { $0 == .reachable } }) {
                        case .pending: return
                        case .host(let i): result = .host(hosts[i])
                        case .none: result = s.answers.contains(.localNetworkDenied) ? .localNetworkDenied : .unreachable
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
