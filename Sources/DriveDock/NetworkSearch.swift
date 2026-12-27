import CoreServices
import Foundation
import UniformTypeIdentifiers

/// Searches mounted shares through the file server's own search index.
///
/// Why DriveDock needs this: on current macOS (seen on 27.2) a Finder search in an SMB share
/// is answered by the server (Windows Search over WSP, Spotlight on Samba or macOS servers);
/// macOS no longer walks the share itself. Finder turns the server's hits into file-ID references
/// (`/.file/id=…`) that don't match the mount, so they show up but can't be opened
/// ("The alias … can't be opened because the original item can't be found"). The Spotlight
/// query API itself returns correct paths for the same hits, so DriveDock asks it directly
/// and opens results by path.
///
/// The server has to offer a search: on Windows the "Windows Search Service" feature with the
/// shared folders added to its index locations.
enum NetworkSearch {
    struct Hit: Identifiable, Hashable, Sendable {
        let url: URL
        let name: String
        let modified: Date?
        let size: Int?
        let contentType: String?

        var id: String { url.path }
        var folder: URL { url.deletingLastPathComponent() }
        var type: UTType? { contentType.flatMap(UTType.init) }
        var isFolder: Bool { type?.conforms(to: .folder) ?? false }
    }

    /// Whether macOS will send searches in a mount to its server (`mdutil -s`).
    enum ServerSearch: Sendable, Equatable {
        case available
        /// macOS found no search service on the server. Nothing will be found.
        case unavailable
        case unknown
    }

    static let maxResults = 1000

    /// Builds a Spotlight query: every word must appear in the file name (case and diacritic
    /// insensitive) – "klima social" finds "2024 SDK Klimaschutzbericht Socials11.png".
    /// With `content`, a word may also match the indexed text of the file.
    static func query(for text: String, content: Bool = false) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        return words.map { word in
            let w = escape(word)
            let name = "kMDItemFSName == \"*\(w)*\"cd"
            return content ? "(\(name) || kMDItemTextContent == \"\(w)*\"cdw)" : name
        }.joined(separator: " && ")
    }

    /// Escapes a word for a Spotlight query string; `*` would otherwise be a wildcard.
    static func escape(_ word: String) -> String {
        var out = ""
        for ch in word {
            if ch == "\\" || ch == "\"" || ch == "*" || ch == "?" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Blocking; call through `Blocking.run`. A synchronous MDQuery – the asynchronous
    /// NSMetadataQuery hands out server hits before their attributes have arrived (path,
    /// name and dates are nil for a few seconds), the synchronous query waits for them.
    static func search(_ text: String, in scopes: [URL], content: Bool = false) -> [Hit] {
        guard let queryString = query(for: text, content: content), !scopes.isEmpty else { return [] }
        let attributes = [kMDItemPath, kMDItemFSName, kMDItemFSContentChangeDate, kMDItemFSSize, kMDItemContentType] as CFArray
        guard let q = MDQueryCreate(kCFAllocatorDefault, queryString as CFString, attributes, nil) else { return [] }
        MDQuerySetSearchScope(q, scopes.map(\.path) as CFArray, 0)
        MDQuerySetMaxCount(q, maxResults)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        defer { MDQueryStop(q) }

        let scopePaths = scopes.map(\.path)
        var hits: [Hit] = []
        let count = MDQueryGetResultCount(q)
        hits.reserveCapacity(count)
        for i in 0..<count {
            func value<T>(_ attribute: CFString) -> T? {
                guard let raw = MDQueryGetAttributeValueOfResultAtIndex(q, attribute, i) else { return nil }
                return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? T
            }
            guard let reported: String = value(kMDItemPath) else { continue }
            let path = localPath(reported, in: scopePaths) {
                guard let raw = MDQueryGetResultAtIndex(q, i) else { return nil }
                let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
                return MDItemCopyAttribute(item, kMDItemPath) as? String
            }
            let url = URL(fileURLWithPath: path)
            hits.append(Hit(
                url: url,
                name: value(kMDItemFSName) ?? url.lastPathComponent,
                modified: value(kMDItemFSContentChangeDate),
                size: (value(kMDItemFSSize) as NSNumber?)?.intValue,
                contentType: value(kMDItemContentType)))
        }
        return hits
    }

    /// Where a hit is on this Mac. Samba servers report the path as they see it, starting with
    /// the share name ("/Data/Reports/a.txt"); such a hit was listed but couldn't be opened.
    /// The result item itself knows the local path (`itemPath`, only asked when needed).
    static func localPath(_ reported: String, in scopes: [String], itemPath: () -> String?) -> String {
        func inScope(_ path: String) -> Bool {
            scopes.contains { path == visiblePath($0) || path.hasPrefix(visiblePath($0) + "/") }
        }
        let path = visiblePath(reported)
        if inScope(path) { return path }
        if let item = itemPath().map(visiblePath), inScope(item) { return item }
        return path
    }

    /// Spotlight reports paths below the data volume ("/System/Volumes/Data/Users/…"). Same
    /// file, but the user knows it as "/Users/…" – and Finder shows it there.
    static func visiblePath(_ path: String) -> String {
        let data = "/System/Volumes/Data"
        guard path.hasPrefix(data + "/") else { return path }
        return String(path.dropFirst(data.count))
    }

    /// Blocking: asks `mdutil -s` whether macOS sends searches in `mount` to the server.
    static func serverSearch(at mount: URL) -> ServerSearch {
        let result = ToolRunner.run("/usr/bin/mdutil", ["-s", mount.path], timeout: 10)
        return parseServerSearch(result.output)
    }

    static func parseServerSearch(_ output: String) -> ServerSearch {
        let text = output.lowercased()
        if text.contains("server search enabled") { return .available }
        if text.contains("searching disabled") || text.contains("server search disabled") { return .unavailable }
        return .unknown
    }
}

/// A mounted share DriveDock can search in.
struct SearchScope: Identifiable, Hashable {
    let connection: Connection
    let share: String
    let mountPoint: URL

    var id: String { mountPoint.path }
    var title: String { share.isEmpty ? connection.name : "\(connection.name) › \(share)" }

    /// Where a hit lies, for the result list: "Fileserver › Marketing › 03_MEDIA/Logos".
    func location(of hit: NetworkSearch.Hit) -> String {
        let base = mountPoint.path
        let folder = hit.folder.path
        guard folder.hasPrefix(base) else { return folder }
        let inner = folder.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return inner.isEmpty ? title : "\(title) › \(inner)"
    }

    /// The same item as a Windows path (\\server\share\folder\file), for colleagues on Windows.
    func windowsPath(of hit: NetworkSearch.Hit) -> String? {
        guard connection.kind == .smb else { return nil }
        let base = mountPoint.path
        guard hit.url.path.hasPrefix(base) else { return nil }
        let inner = hit.url.path.dropFirst(base.count).replacingOccurrences(of: "/", with: "\\")
        let share = Connection.normalizedShare(self.share).replacingOccurrences(of: "/", with: "\\")
        return "\\\\\(connection.host)\\\(share)\(inner)"
    }
}

extension ConnectionManager {
    /// Every share DriveDock has mounted right now, in the order of the server list.
    var searchScopes: [SearchScope] {
        connections.flatMap { c in
            activeShares(of: c)
                .filter { isMounted(c, share: $0) && !isDenied(c, share: $0) }
                .map { SearchScope(connection: c, share: $0, mountPoint: mountPoint(for: c, share: $0)) }
        }
    }
}
