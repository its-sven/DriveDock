import Foundation

/// Where the shares are really mounted, and the folder in the home folder that leads there.
///
/// Why not in the home folder itself: once a Windows server offers a search (Windows Search,
/// which macOS asks over WSP), Spotlight answers queries for the home folder with the server's
/// files. The storage overview then counted hundreds of GB of server files as "Documents" and
/// listed them under large files – where "Delete" deletes them on the server. Spotlight doesn't
/// follow a symlink, so the mounts live in /Users/Shared/DriveDock/<user>/<name> and ~/<name>
/// is a symlink to that folder. Old paths such as ~/Netzlaufwerke/Server/Share/… keep working –
/// InDesign and Illustrator store linked images with such absolute paths.
///
/// /Users/Shared rather than /Volumes: /Volumes belongs to root. A Spotlight query for
/// /Users/Shared does see the server files, but the storage overview doesn't count them under
/// "Other Users & Shared" (checked on macOS 27.2). The real folder carries the same name as the
/// link, so Finder's sidebar and window titles still say "Netzlaufwerke".
struct MountLocation: Sendable {
    /// What the user knows: ~/Netzlaufwerke (or ~/Network Drives).
    let visible: URL
    /// /Users/Shared/DriveDock/<user>: only this user may enter it.
    let userFolder: URL

    /// Profile folders and mount points: /Users/Shared/DriveDock/<user>/Netzlaufwerke.
    var real: URL { userFolder.appendingPathComponent(visible.lastPathComponent, isDirectory: true) }

    /// /Users/Shared/DriveDock, shared by all users of the Mac.
    var sharedFolder: URL { userFolder.deletingLastPathComponent() }

    static func standard(visible: URL) -> MountLocation {
        MountLocation(visible: visible,
                      userFolder: URL(fileURLWithPath: "/Users/Shared/DriveDock", isDirectory: true)
                          .appendingPathComponent(NSUserName(), isDirectory: true))
    }

    struct Problem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - The folder in the home folder

    enum State: Equatable {
        case missing
        /// A symlink, with the path it points to.
        case link(String)
        /// A real folder: the layout before 0.7, or the user replaced the link with a folder.
        case folder
        /// Something else, e.g. a file.
        case other
    }

    func visibleState() -> State {
        var info = stat()
        guard lstat(visible.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            return .link((try? FileManager.default.destinationOfSymbolicLink(atPath: visible.path)) ?? "")
        case S_IFDIR:
            return .folder
        default:
            return .other
        }
    }

    var isLinked: Bool {
        if case .link(let target) = visibleState() { return leadsToReal(target) }
        return false
    }

    /// Whether a link target means the real folder – also when written relative, with "..", or
    /// through another path to the same folder (like /System/Volumes/Data/Users/…).
    func leadsToReal(_ target: String) -> Bool {
        let resolved = URL(fileURLWithPath: target, relativeTo: visible.deletingLastPathComponent()).standardizedFileURL.path
        if resolved == real.standardizedFileURL.path { return true }
        var a = stat(), b = stat()
        return stat(resolved, &a) == 0 && stat(real.path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Creates the link, or points a wrong one at the real folder. Never touches a folder or file.
    func link() throws {
        switch visibleState() {
        case .link(let target) where leadsToReal(target):
            return
        case .link:
            guard unlink(visible.path) == 0 else { throw Problem(message: String(cString: strerror(errno))) }
        case .missing:
            break
        case .folder, .other:
            throw Problem(message: "\(visible.path) is not a link")
        }
        guard symlink(real.path, visible.path) == 0 else { throw Problem(message: String(cString: strerror(errno))) }
    }

    // MARK: - The real folder

    /// Creates /Users/Shared/DriveDock (writable for every user and sticky, like /Users/Shared
    /// itself, so nobody can remove or rename another user's folder), the user's folder in it
    /// (only for this user) and the real mount folder. Refuses folders that aren't what they
    /// must be – a link, or a folder someone else created under this user's name.
    func prepare() throws {
        try makeFolder(sharedFolder, mode: 0o1777, ownedByUs: false)
        try makeFolder(userFolder, mode: 0o700, ownedByUs: true)
        try makeFolder(real, mode: 0o755, ownedByUs: true)
    }

    private func makeFolder(_ url: URL, mode: mode_t, ownedByUs: Bool) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard mkdir(url.path, mode) == 0 || errno == EEXIST else {
                throw Problem(message: "\(url.path): \(String(cString: strerror(errno)))")
            }
            // mkdir applies the umask; set the mode exactly. Only our own folder can be changed.
            chmod(url.path, mode)
            guard lstat(url.path, &info) == 0 else { throw Problem(message: "\(url.path) is missing") }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Problem(message: "\(url.path) is not a folder") }
        if ownedByUs {
            guard info.st_uid == getuid() else { throw Problem(message: "\(url.path) belongs to another user") }
            if info.st_mode & 0o7777 != mode { chmod(url.path, mode) }
        } else {
            guard access(url.path, W_OK | X_OK) == 0 else { throw Problem(message: "\(url.path) is not writable") }
        }
    }

    // MARK: - Moving the old layout

    /// Files DriveDock itself leaves in its folders: Finder's view settings and the profile
    /// folder icon.
    static let leftovers: Set<String> = [".DS_Store", "Icon\r", ".localized"]

    /// Deletes those files in a local folder, so rmdir() can remove it. Never for a mounted
    /// share: there they belong to the server.
    static func removeLeftovers(in folder: URL) {
        leftovers.forEach { unlink(folder.appendingPathComponent($0).path) }
    }

    /// What in an old mount folder (nothing mounted anymore) is not DriveDock's own: anything
    /// but profile folders, the empty share folders in them and the leftover files above.
    /// Returns paths relative to `folder`; empty means it can be removed. Share folders listed in
    /// `mounted` are skipped: what's in them is on the server – this allows checking before
    /// anything gets disconnected.
    static func foreignItems(in folder: URL, mounted: Set<String> = []) -> [String] {
        let fm = FileManager.default
        var foreign: [String] = []
        func entries(_ url: URL) -> [String] { (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] }
        func isFolder(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }
        for profile in entries(folder) where !leftovers.contains(profile) {
            let profileURL = folder.appendingPathComponent(profile)
            guard isFolder(profileURL) else { foreign.append(profile); continue }
            for share in entries(profileURL) where !leftovers.contains(share) {
                let shareURL = profileURL.appendingPathComponent(share)
                guard isFolder(shareURL) else { foreign.append("\(profile)/\(share)"); continue }
                if mounted.contains(shareURL.path) { continue }
                for item in entries(shareURL) where !leftovers.contains(item) {
                    foreign.append("\(profile)/\(share)/\(item)")
                }
            }
        }
        return foreign.sorted()
    }

    /// Removes the old mount folder – leftovers and empty folders only: rmdir() refuses
    /// anything that still has content or is a mount point – and puts the link in its place.
    func replaceOldFolder() throws {
        let fm = FileManager.default
        func entries(_ url: URL) -> [String] { (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] }
        let old = visible
        for profile in entries(old) where !Self.leftovers.contains(profile) {
            let profileURL = old.appendingPathComponent(profile, isDirectory: true)
            for share in entries(profileURL) where !Self.leftovers.contains(share) {
                let shareURL = profileURL.appendingPathComponent(share, isDirectory: true)
                Self.removeLeftovers(in: shareURL)
                rmdir(shareURL.path)
            }
            Self.removeLeftovers(in: profileURL)
            rmdir(profileURL.path)
        }
        Self.removeLeftovers(in: old)
        guard rmdir(old.path) == 0 else {
            throw Problem(message: "\(old.path) could not be removed: \(String(cString: strerror(errno)))")
        }
        try link()
    }

    // MARK: - Paths

    /// A path below the real folder as the user knows it: ~/Netzlaufwerke/… (for copied paths).
    func visiblePath(_ path: String) -> String {
        let base = real.path
        guard path == base || path.hasPrefix(base + "/") else { return path }
        return visible.path + path.dropFirst(base.count)
    }
}
