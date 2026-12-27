import Foundation
import NetFS

struct MountError: LocalizedError {
    let code: Int32
    /// Original tool message for errors without a specific text.
    var detail: String?

    var isAuthFailure: Bool {
        // EAUTH, EACCES, EPERM and NetAuth's "bad credentials" style codes.
        [EAUTH, EACCES, EPERM, -5045, -5023].contains(code)
    }

    /// Clears up by itself within seconds, so it is worth a quick retry instead of the slow
    /// backoff: EBUSY while macOS still releases the share's previous connection (seen after
    /// waking up), EAGAIN when the tool couldn't even be started.
    var isTransient: Bool {
        [EBUSY, EAGAIN].contains(code)
    }

    var errorDescription: String? {
        switch code {
        case EACCES, EPERM: tr("Access denied")
        case EAUTH, -5045, -5023: tr("Login failed")
        case ENOENT: tr("Share not found")
        case EEXIST: tr("Already connected elsewhere")
        case ETIMEDOUT: tr("Server not responding (timeout)")
        case ECONNREFUSED: tr("Connection refused")
        case EBUSY: tr("Busy right now – trying again shortly")
        case EHOSTUNREACH, ENETUNREACH: tr("Server not reachable")
        case -6003: tr("Cancelled")
        default:
            detail ?? (code > 0
                ? tr("Error %lld: %@", Int(code), String(cString: strerror(code)))
                : tr("Error %lld", Int(code)))
        }
    }
}

enum Mounter {
    /// Builds e.g. smb://FIRMA;user@server/Daten. The password is passed separately.
    static func url(for c: Connection, host: String, share: String) -> URL? {
        var userAllowed = CharacterSet.urlUserAllowed
        userAllowed.remove(charactersIn: ";:@")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: userAllowed) ?? s }

        var s = "\(c.kind.scheme)://"
        if c.kind == .smb, !c.username.isEmpty {
            s += c.domain.isEmpty ? enc(c.username) : "\(enc(c.domain));\(enc(c.username))"
            s += "@"
        }
        s += host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port = c.port { s += ":\(port)" }
        let path = Connection.normalizedShare(share)
        s += "/" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
        return URL(string: s)
    }

    /// //[domain;]user@host[:port]/share as mount_smbfs and smbutil expect it. Without a user
    /// (Kerberos mode) the Mac's own ticket is used.
    static func smbURL(for c: Connection, host: String, share: String?) -> String {
        var userAllowed = CharacterSet.urlUserAllowed
        userAllowed.remove(charactersIn: ";:@")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: userAllowed) ?? s }

        // By IP the Mac's Kerberos ticket can't take over the login (see Connection.connectsByIP).
        let address = c.connectsByIP ? (resolveIPv4(host) ?? host) : host
        var s = "//"
        if c.needsPassword, !c.username.isEmpty {
            s += c.domain.isEmpty ? enc(c.username) : "\(enc(c.domain));\(enc(c.username))"
            s += "@"
        }
        s += address.contains(":") && !address.hasPrefix("[") ? "[\(address)]" : address
        if let port = c.port { s += ":\(port)" }
        if let share {
            let path = Connection.normalizedShare(share)
            s += "/" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
        }
        return s
    }

    /// Blocking; call from a background task.
    static func mount(_ c: Connection, share: String, host: String, password: String?, at mountPoint: URL) throws {
        if c.kind == .smb {
            try mountSMB(c, share: share, host: host, password: password, at: mountPoint)
            return
        }
        var host = host
        let forcePassword = c.kind == .smb && c.authMode == .password
        if c.connectsByIP {
            // A domain-joined Mac otherwise silently logs in with its Kerberos ticket
            // (the Mac user) and ignores the given credentials. Kerberos needs the
            // server's name for its service ticket, so connecting by IP forces NTLM.
            host = resolveIPv4(host) ?? host
        }
        guard let url = url(for: c, host: host, share: share) else { throw MountError(code: EINVAL) }
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let openOptions = NSMutableDictionary()
        openOptions["UIOption"] = "NoUI"                // kNAUIOptionKey / kNAUIOptionNoUI
        openOptions["ForceNewSession"] = true           // kNetFSForceNewSessionKey: separate session per user
        if forcePassword {
            openOptions["UseAuthenticationInfo"] = false // kNetFSUseAuthenticationInfoKey
            openOptions["Kerberos"] = false              // kNetFSUseKerberosKey (legacy name)
        }

        let mountOptions = NSMutableDictionary()
        mountOptions["MountAtMountDir"] = true          // kNetFSMountAtMountDirKey: mount exactly at mountPoint
        mountOptions["SoftMount"] = true                // kNetFSSoftMountKey: fail instead of hanging when the server is gone
        // Keep Finder from adding every share under "Orte"; the profile folder in the
        // sidebar is the entry point instead.
        mountOptions["MountFlags"] = MNT_DONTBROWSE     // kNetFSMountFlagsKey

        // SMB takes the user (incl. domain) from the URL; WebDAV needs it as a parameter.
        let user: String? = c.kind == .smb ? nil : c.username

        // Async + cancel instead of NetFSMountURLSync: for shares the user may not open,
        // Windows sometimes never answers and the sync call would hang forever.
        final class Outcome: @unchecked Sendable { var status: Int32 = 0 }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        var requestID: AsyncRequestID?
        let rc = NetFSMountURLAsync(
            url as CFURL,
            mountPoint as CFURL,
            user as CFString?,
            password as CFString?,
            openOptions as CFMutableDictionary,
            mountOptions as CFMutableDictionary,
            &requestID,
            DispatchQueue.global(qos: .utility)
        ) { status, _, _ in
            outcome.status = status
            done.signal()
        }
        if rc != 0 {
            removeIfEmpty(mountPoint)
            throw MountError(code: rc)
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            if let requestID { NetFSMountURLCancel(requestID) }
            removeIfEmpty(mountPoint)
            throw MountError(code: ETIMEDOUT)
        }
        if outcome.status != 0 {
            removeIfEmpty(mountPoint)
            throw MountError(code: outcome.status)
        }
    }

    static let timeout: TimeInterval = 20

    /// SMB goes through mount_smbfs instead of NetFS: NetFS hands every mount to the
    /// NetAuthSysAgent, which can hang for shares the user may not open and then blocks all
    /// further mounts on the Mac. It also silently falls back to guest when the login fails.
    /// mount_smbfs answers such cases right away with a clear error.
    private static func mountSMB(_ c: Connection, share: String, host: String, password: String?, at mountPoint: URL) throws {
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        // -s: own session, so several users can use the same server.
        // nobrowse: Finder doesn't list every share under "Orte"; the profile folder is the entry point.
        // soft: fail instead of hanging when the server goes away.
        let args = ["-s", "-o", "nobrowse,soft", smbURL(for: c, host: host, share: share), mountPoint.path]
        let result = c.needsPassword
            ? ToolRunner.runWithPassword("/sbin/mount_smbfs", args, password: password ?? "", timeout: timeout)
            : ToolRunner.run("/sbin/mount_smbfs", ["-N"] + args, timeout: timeout)
        if result.status == 0, MountTable.isMounted(mountPoint) { return }
        removeIfEmpty(mountPoint)
        throw error(from: result)
    }

    static func error(from result: ToolRunner.Result) -> MountError {
        let text = result.output.lowercased()
        if result.timedOut { return MountError(code: ETIMEDOUT) }
        if result.passwordRejected || text.contains("authentication error") { return MountError(code: EAUTH) }
        if text.contains("permission denied") || text.contains("access denied") { return MountError(code: EACCES) }
        if text.contains("no such file") || text.contains("does not exist") || text.contains("not found") {
            return MountError(code: ENOENT)
        }
        if text.contains("file exists") || text.contains("already mounted") { return MountError(code: EEXIST) }
        if text.contains("connection refused") { return MountError(code: ECONNREFUSED) }
        if text.contains("resource busy") { return MountError(code: EBUSY) }
        if text.contains("host is down") || text.contains("no route") || text.contains("unreachable") {
            return MountError(code: EHOSTUNREACH)
        }
        let line = result.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
            .map { $0.hasPrefix("mount_smbfs: ") ? String($0.dropFirst("mount_smbfs: ".count)) : $0 }
        if result.couldNotStart { return MountError(code: EAGAIN, detail: line) }
        return MountError(code: EIO, detail: line ?? tr("mount_smbfs error %lld", Int(result.status)))
    }

    static func resolveIPv4(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: buffer)
    }

    static let unmountTimeout: TimeInterval = 20

    /// Unmounts without any UI and always calls `completion` once – after `unmountTimeout`
    /// with ETIMEDOUT if the system doesn't answer.
    static func unmount(at mountPoint: URL, completion: @escaping (Error?) -> Void) {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = Once()
        DispatchQueue.global().asyncAfter(deadline: .now() + unmountTimeout) {
            guard once.claim() else { return }
            completion(MountError(code: ETIMEDOUT))
        }
        // Off the caller's thread: the call looks at the volume before it returns, and on a
        // server that stopped answering that takes minutes – on the main thread it would
        // freeze the whole app, and the timeout above could not fire.
        // At most one call per mount point: retries while one hangs would pile up blocked threads.
        let path = mountPoint.path
        var alreadyRunning = false
        unmountsRunning.modify { alreadyRunning = !$0.insert(path).inserted }
        if alreadyRunning { return }    // the timeout above reports it
        unmountQueue.async {
            FileManager.default.unmountVolume(at: mountPoint, options: [.withoutUI]) { error in
                unmountsRunning.modify { $0.remove(path) }
                if error == nil { removeIfEmpty(mountPoint) }
                guard once.claim() else { return }
                completion(error)
            }
        }
    }

    private static let unmountQueue = DispatchQueue(label: "DriveDock.unmount", qos: .userInitiated, attributes: .concurrent)
    private static let unmountsRunning = LockedValue<Set<String>>([])

    /// Removes `dir` only if it is an empty folder. rmdir() never deletes contents and
    /// refuses a mount point (EBUSY), so a share that gets mounted at the same moment is
    /// safe – unlike a "check if empty, then removeItem" sequence.
    static func removeIfEmpty(_ dir: URL) {
        rmdir(dir.path)
    }
}

enum MountTable {
    /// Current mount points, read from the kernel's mount table without touching the
    /// (possibly unreachable) network file systems themselves.
    ///
    /// Uses getfsstat() with a buffer of our own: getmntinfo() keeps one buffer per process
    /// and frees it on the next call, which crashes (double free) when mounts running in
    /// parallel read the table at the same moment.
    static func mountPoints() -> Set<String> {
        if let current = readMountTable() {
            lastKnown.set(current)
            return current
        }
        // Treating everything as unmounted would remount on top of live mounts.
        return lastKnown.get()
    }

    private static let lastKnown = LockedValue<Set<String>>([])

    /// Mount point → what is mounted there.
    static func sources() -> [String: String] {
        Dictionary((readEntries() ?? []).map { (mountPath($0), mountSource($0)) }, uniquingKeysWith: { _, last in last })
    }

    private static func mountSource(_ entry: statfs) -> String {
        var entry = entry
        return withUnsafePointer(to: &entry.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    private static func readMountTable() -> Set<String>? {
        readEntries().map { Set($0.map(mountPath)) }
    }

    private static func readEntries() -> [statfs]? {
        for _ in 0..<3 {
            let needed = getfsstat(nil, 0, MNT_NOWAIT)
            guard needed > 0 else { return nil }
            // Some slack in case mounts appear between the two calls.
            let capacity = Int(needed) + 8
            let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let count = Int(getfsstat(buffer, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT))
            guard count >= 0 else { return nil }
            // A completely filled buffer may have been too small – read again.
            if count < capacity {
                return (0..<count).map { buffer[$0] }
            }
        }
        return nil
    }

    /// The mount points among `paths` on which a process of this user has a file, a folder or
    /// its working directory open – a normal unmount fails there. One pass over the kernel's
    /// process tables, never touching the (possibly unreachable) shares. Event-only handles
    /// (Finder or fseventsd watching a folder) don't stop an unmount and don't count.
    static func busy(_ paths: Set<String>) -> Set<String> {
        let key = { (id: fsid_t) in UInt64(UInt32(bitPattern: id.val.0)) << 32 | UInt64(UInt32(bitPattern: id.val.1)) }
        var byFsid: [UInt64: String] = [:]
        for entry in readEntries() ?? [] where paths.contains(mountPath(entry)) {
            byFsid[key(entry.f_fsid)] = mountPath(entry)
        }
        guard !byFsid.isEmpty else { return [] }
        var found = Set<String>()
        let note = { (id: fsid_t) in if let path = byFsid[key(id)] { found.insert(path) } }

        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard size > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 32)
        let used = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        for pid in pids.prefix(max(Int(used), 0) / MemoryLayout<pid_t>.stride) where pid > 0 {
            var dirs = proc_vnodepathinfo()
            if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &dirs, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 {
                note(dirs.pvi_cdir.vip_vi.vi_fsid)
            }
            let fdSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdSize > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(fdSize) / MemoryLayout<proc_fdinfo>.stride + 16)
            let fdUsed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
            for fd in fds.prefix(max(Int(fdUsed), 0) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                var info = vnode_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &info, Int32(MemoryLayout<vnode_fdinfo>.size)) > 0,
                      info.pfi.fi_openflags & UInt32(O_EVTONLY) == 0 else { continue }
                note(info.pvi.vi_fsid)
            }
        }
        return found
    }

    private static func mountPath(_ entry: statfs) -> String {
        var entry = entry
        return withUnsafePointer(to: &entry.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    static func isMounted(_ url: URL) -> Bool {
        isMounted(url, in: mountPoints())
    }

    /// Pure string comparison. Resolving symlinks or even URL.standardizedFileURL touches the
    /// file system (a reachability check on the network mount point), which costs a network
    /// round trip per share on every UI render and can hang when the server is gone.
    static func isMounted(_ url: URL, in mounted: Set<String>) -> Bool {
        let path = url.path
        return mounted.contains(path) || mounted.contains("/private" + path)
    }
}

/// A value guarded by a lock, for state shared between threads.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }

    func modify(_ body: (inout Value) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&value)
    }
}
