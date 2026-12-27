import Foundation
import SwiftUI

/// Protocols that can be mounted natively through NetFS.
/// New services (SFTP, S3, ...) need the File Provider variant (phase 2).
enum ServiceKind: String, Codable, CaseIterable, Identifiable {
    case smb
    case webdav
    case webdavs

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smb: tr("SMB (Windows / NAS)")
        case .webdav: "WebDAV (http)"
        case .webdavs: "WebDAV (https)"
        }
    }

    var scheme: String {
        switch self {
        case .smb: "smb"
        case .webdav: "http"
        case .webdavs: "https"
        }
    }

    var defaultPort: Int {
        switch self {
        case .smb: 445
        case .webdav: 80
        case .webdavs: 443
        }
    }
}

/// Tile color of a server, so profiles of different servers/users are easy to tell apart.
enum ServerColor: String, Codable, CaseIterable, Identifiable {
    case blue, indigo, purple, pink, red, orange, yellow, green, teal, graphite

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .graphite: .gray
        }
    }

    var label: String {
        switch self {
        case .blue: tr("Blue")
        case .indigo: tr("Indigo")
        case .purple: tr("Purple")
        case .pink: tr("Pink")
        case .red: tr("Red")
        case .orange: tr("Orange")
        case .yellow: tr("Yellow")
        case .green: tr("Green")
        case .teal: tr("Teal")
        case .graphite: tr("Graphite")
        }
    }
}

/// How a password login reaches the server.
enum AddressMode: String, Codable, CaseIterable, Identifiable {
    case automatic
    /// By IP: Kerberos can't be used, so the server gets exactly the entered user (NTLM).
    case ipAddress
    /// By name: needed when the domain is a Kerberos realm; macOS then fetches a ticket
    /// for the entered user. By IP such servers often never answer.
    case hostname

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: tr("Automatic")
        case .ipAddress: tr("IP address (NTLM)")
        case .hostname: tr("Server name (Kerberos)")
        }
    }
}

enum AuthMode: String, Codable, CaseIterable, Identifiable {
    /// Always log in with the stored user and password (NTLM), never with the Kerberos ticket.
    case password
    /// Use the domain login (Kerberos ticket) of the Mac; no password needed.
    case kerberos

    var id: String { rawValue }

    var label: String {
        switch self {
        case .password: tr("User & Password")
        case .kerberos: tr("Domain Login")
        }
    }
}

/// A server profile: one server + one login. Its shares are mounted as subfolders of
/// the mount root (e.g. ~/Network Drives/<name>), which is a plain folder and keeps the profile's name in Finder.
struct Connection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var kind: ServiceKind = .smb
    /// Primary address, e.g. the LAN hostname.
    var host: String
    /// Fallback addresses tried in order, e.g. an address that only works over VPN.
    var alternateHosts: [String] = []
    var port: Int?
    /// SMB share names (optionally with subfolder) or WebDAV paths.
    var shares: [String]
    var domain: String = ""
    var username: String
    var authMode: AuthMode = .password
    var autoConnect: Bool = true
    /// Mount every share the server offers to this login (like Windows' server view),
    /// except the excluded ones; `shares` is then ignored.
    var mountAllShares = false
    var includeHiddenShares = false
    var excludedShares: [String] = []
    var color: ServerColor = .blue
    var addressMode: AddressMode = .automatic

    init(name: String, kind: ServiceKind = .smb, host: String, shares: [String], username: String) {
        self.name = name
        self.kind = kind
        self.host = host
        self.shares = shares
        self.username = username
    }

    private enum LegacyKeys: String, CodingKey {
        case share
    }

    /// Tolerant decoding so connections saved by older versions keep loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(ServiceKind.self, forKey: .kind) ?? .smb
        host = try c.decode(String.self, forKey: .host)
        alternateHosts = try c.decodeIfPresent([String].self, forKey: .alternateHosts) ?? []
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        if let shares = try c.decodeIfPresent([String].self, forKey: .shares) {
            self.shares = shares
        } else {
            // Versions up to 0.2 had exactly one share per connection.
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            shares = [try legacy.decodeIfPresent(String.self, forKey: .share)].compactMap { $0 }
        }
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        username = try c.decode(String.self, forKey: .username)
        authMode = try c.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .password
        autoConnect = try c.decodeIfPresent(Bool.self, forKey: .autoConnect) ?? true
        mountAllShares = try c.decodeIfPresent(Bool.self, forKey: .mountAllShares) ?? false
        includeHiddenShares = try c.decodeIfPresent(Bool.self, forKey: .includeHiddenShares) ?? false
        excludedShares = try c.decodeIfPresent([String].self, forKey: .excludedShares) ?? []
        color = try c.decodeIfPresent(ServerColor.self, forKey: .color) ?? .blue
        addressMode = try c.decodeIfPresent(AddressMode.self, forKey: .addressMode) ?? .automatic
    }

    var mountsAll: Bool { kind == .smb && mountAllShares }

    /// Whether a password login should go to the server's IP instead of its name.
    /// A domain with a dot (corp.example) is a Kerberos realm: macOS gets a ticket for the
    /// entered user, which only works with the server name. A short NetBIOS domain (CORP)
    /// can't do that, and by name the Mac's own ticket would take over – so use the IP.
    var connectsByIP: Bool {
        guard kind == .smb, authMode == .password else { return false }
        switch addressMode {
        case .ipAddress: return true
        case .hostname: return false
        case .automatic: return !domain.contains(".")
        }
    }

    /// Kerberos only exists for SMB; everything else always needs a password.
    var needsPassword: Bool { kind != .smb || authMode == .password }

    static func blank() -> Connection {
        Connection(name: tr("New Server"), host: "", shares: [], username: "")
    }

    /// Copy with a new identity, e.g. to add a second user on the same server.
    func duplicate() -> Connection {
        var copy = self
        copy.id = UUID()
        copy.name = tr("%@ Copy", name)
        return copy
    }

    var effectivePort: Int { port ?? kind.defaultPort }

    var allHosts: [String] {
        ([host] + alternateHosts)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var displayUser: String {
        if !needsPassword { return tr("Domain Login") }
        return domain.isEmpty ? username : "\(domain)\\\(username)"
    }

    var summary: String { "\(displayUser) @ \(host)" }

    /// Folder name of the profile below the mount root; unique per connection.
    var mountFolderName: String {
        let cleaned = Self.folderName(name)
        return cleaned.isEmpty ? id.uuidString : cleaned
    }

    static func folderName(_ s: String) -> String {
        let cleaned = s.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            .replacingOccurrences(of: "/", with: " - ")
            .replacingOccurrences(of: ":", with: "-")
        // "." and ".." would point at the mount root or the home folder; leading dots would
        // make the folder invisible in Finder.
        return String(cleaned.drop(while: { $0 == "." }))
    }

    static func normalizedShare(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
    }

    /// "CORP\\user" typed into the user field: the server would look for an account with that
    /// whole name, so the domain moves to its own field. A domain that was entered there wins.
    func splittingDomain() -> Connection {
        guard kind == .smb, domain.isEmpty, let split = username.firstIndex(of: "\\") else { return self }
        let user = String(username[username.index(after: split)...])
        guard split != username.startIndex, !user.isEmpty else { return self }
        var c = self
        c.domain = String(username[..<split])
        c.username = user
        return c
    }

    /// Whether anything the login depends on differs: server, account, how to connect. (The
    /// password is stored separately.)
    func loginDiffers(from other: Connection) -> Bool {
        kind != other.kind || allHosts != other.allHosts || port != other.port || domain != other.domain
            || username != other.username || authMode != other.authMode || addressMode != other.addressMode
    }

    struct PastedAddress: Equatable {
        var kind: ServiceKind
        var host: String
        var port: Int?
        var username: String?
        var domain: String?
        /// Share (SMB, optionally with subfolder) or WebDAV path.
        var path: String?
    }

    /// Splits what people paste into the server field: Finder's "smb://user@server:445/Share/Folder",
    /// Windows' "\\server\Share\Folder", "https://server/dav". nil for a plain server name or
    /// address. A password in the address is dropped – it belongs in the keychain.
    static func parseAddress(_ text: String) -> PastedAddress? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\\\\") || trimmed.hasPrefix("//") {
            let parts = trimmed.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
            guard let host = parts.first else { return nil }
            let path = parts.dropFirst().joined(separator: "/")
            return PastedAddress(kind: .smb, host: host, path: path.isEmpty ? nil : path)
        }
        guard let separator = trimmed.range(of: "://") else { return nil }
        let kind: ServiceKind
        switch trimmed[..<separator.lowerBound].lowercased() {
        case "smb", "cifs": kind = .smb
        case "http", "webdav": kind = .webdav
        case "https", "webdavs", "davs": kind = .webdavs
        default: return nil
        }
        var rest = String(trimmed[separator.upperBound...])
        var path: String?
        if let slash = rest.firstIndex(of: "/") {
            let raw = String(rest[rest.index(after: slash)...])
            path = normalizedShare(raw.removingPercentEncoding ?? raw)
            rest = String(rest[..<slash])
        }
        var address = PastedAddress(kind: kind, host: rest, path: path?.isEmpty == false ? path : nil)
        if let at = rest.lastIndex(of: "@") {
            let rawUser = String(rest[..<at])
            var user = rawUser.removingPercentEncoding ?? rawUser
            if let colon = user.firstIndex(of: ":") { user = String(user[..<colon]) }
            if let split = user.firstIndex(where: { $0 == ";" || $0 == "\\" }) {
                address.domain = String(user[..<split])
                user = String(user[user.index(after: split)...])
            }
            address.username = user.isEmpty ? nil : user
            rest = String(rest[rest.index(after: at)...])
            address.host = rest
        }
        if let colon = rest.lastIndex(of: ":"), let port = Int(rest[rest.index(after: colon)...]) {
            address.host = String(rest[..<colon])
            address.port = port
        }
        return address.host.isEmpty ? nil : address
    }
}

enum ConnectionStatus: Equatable {
    case disconnected
    case paused
    case connecting
    case connected
    /// Unmounting after the user switched the profile off.
    case disconnecting
    /// Some shares mounted, others failed (e.g. one share no longer exists).
    case partial(mounted: Int, total: Int, detail: String)
    case unreachable
    case needsPassword
    case authFailed
    /// Refused password, but these shares are still mounted because files on them are open.
    case authFailedInUse(String)
    case error(String)

    var label: String {
        switch self {
        case .disconnected: tr("Not connected")
        case .paused: tr("Disconnected (manually)")
        case .connecting: tr("Connecting …")
        case .connected: tr("Connected")
        case .disconnecting: tr("Disconnecting …")
        case .partial(let mounted, let total, let detail): tr("%lld of %lld shares connected – %@", mounted, total, detail)
        case .unreachable: tr("Server not reachable – still trying")
        case .needsPassword: tr("No password saved")
        case .authFailed: tr("Login failed – please check the credentials")
        case .authFailedInUse(let shares):
            tr("Login failed. Still connected because files are open: %@ – close them, DriveDock then disconnects", shares)
        case .error(let message): message
        }
    }

    var isLoginFailure: Bool {
        switch self {
        case .authFailed, .authFailedInUse: true
        default: false
        }
    }

    var color: Color {
        switch self {
        case .connected: .green
        case .connecting, .disconnecting: .yellow
        case .unreachable, .partial: .orange
        case .disconnected, .paused: .gray
        case .needsPassword, .authFailed, .authFailedInUse, .error: .red
        }
    }

    var isProblem: Bool {
        switch self {
        case .needsPassword, .authFailed, .authFailedInUse, .error: true
        default: false
        }
    }
}
