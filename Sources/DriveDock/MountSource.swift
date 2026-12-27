import Foundation

/// What is mounted where. Only mounts of a profile's own server, account and share count as its
/// own: anything else that sits on one of its folders is left alone.
enum MountSource {
    /// `source` as the mount table has it: "//[domain;]user@host[:port]/share/folder" for SMB,
    /// the URL for WebDAV. `folder` is the name of the folder it is mounted on.
    static func belongs(_ source: String, to c: Connection, folder: String) -> Bool {
        let isSMB = source.hasPrefix("//")
        guard isSMB == (c.kind == .smb) else { return false }
        var rest = Substring(source)
        if let scheme = rest.range(of: "//") { rest = rest[scheme.upperBound...] }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var server = String(rest[..<slash])
        let path = decoded(String(rest[slash...]))

        if let at = server.lastIndex(of: "@") {
            let user = account(decoded(String(server[..<at].split(separator: ";").last ?? "")))
            if isSMB, c.needsPassword, !c.username.isEmpty, user != account(c.username) { return false }
            server = String(server[server.index(after: at)...])
        }
        guard isSameServer(decoded(server), c) else { return false }

        let share = Connection.folderName(Connection.normalizedShare(path))
        let expected = share.isEmpty ? Connection.folderName(c.host) : share
        return expected.precomposedStringWithCanonicalMapping.lowercased()
            == folder.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func decoded(_ s: String) -> String { s.removingPercentEncoding ?? s }

    /// The bare account name: "CORP\user", "user@corp.example" and "User" are the same person.
    private static func account(_ user: String) -> String {
        let name = user.split(separator: "\\").last.map(String.init) ?? user
        return (name.split(separator: "@").first.map(String.init) ?? name)
            .precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isSameServer(_ server: String, _ c: Connection) -> Bool {
        var host = server.lowercased()
        if host.hasPrefix("["), let end = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.filter({ $0 == ":" }).count == 1 {
            host = String(host.prefix { $0 != ":" })
        }
        let own = c.allHosts.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
        if own.contains(host) { return true }
        // Mounted by IP (see Connection.connectsByIP): which name it stood for can't be told
        // without asking DNS, so it only counts as foreign if the profile has no name at all.
        return isAddress(host) && !own.allSatisfy(isAddress)
    }

    private static func isAddress(_ host: String) -> Bool {
        host.contains(":") || (!host.isEmpty && host.allSatisfy { $0.isNumber || $0 == "." })
    }

    /// Selected shares the server offered before and doesn't offer anymore (renamed or removed).
    /// A share that was never listed may just be hidden from the list, so it stays.
    static func vanished(_ selected: [String], before: Set<String>, now: [String]) -> [String] {
        let offered = Set(now.map { $0.lowercased() })
        let earlier = Set(before.map { $0.lowercased() })
        return selected.filter {
            let top = String(Connection.normalizedShare($0).split(separator: "/").first ?? "").lowercased()
            return earlier.contains(top) && !offered.contains(top)
        }
    }
}
