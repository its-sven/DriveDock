import AppKit
import Foundation
import Network

/// Keeps every auto-connect share mounted: retries periodically and right after
/// wake, network changes (Wi-Fi/VPN) and unmounts.
@MainActor
final class ConnectionManager: ObservableObject {
    /// Folder that holds one subfolder per server profile. Its name follows the system
    /// language on first launch ("Network Drives", German "Netzlaufwerke") and is then kept,
    /// so mounts and Finder favorites don't move when the language changes.
    nonisolated static let mountRoot: URL = {
        let key = "mountRootName"
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaults = UserDefaults.standard
        if let name = defaults.string(forKey: key) {
            return home.appendingPathComponent(name, isDirectory: true)
        }
        // Installations before 0.5 always used the German name.
        let legacy = "Netzlaufwerke"
        let name: String
        if FileManager.default.fileExists(atPath: home.appendingPathComponent(legacy).path) {
            name = legacy
        } else {
            name = Bundle.main.preferredLocalizations.first == "de" ? legacy : "Network Drives"
        }
        defaults.set(name, forKey: key)
        return home.appendingPathComponent(name, isDirectory: true)
    }()

    nonisolated private static let retryInterval: TimeInterval = 20
    /// How often "all shares" profiles look for shares that were added or removed on the server.
    private static let rediscoveryInterval: TimeInterval = 15 * 60
    /// Mounts per profile that run at the same time.
    private static let parallelMounts = 4

    @Published private(set) var connections: [Connection] = []
    @Published private(set) var status: [UUID: ConnectionStatus] = [:]
    /// Shares the server offered at the last discovery.
    @Published private(set) var discovered: [UUID: [ShareBrowser.Share]] = [:]
    /// Shares the login may see but not open (Windows lists those too); not retried until the next discovery.
    @Published private(set) var denied: [UUID: Set<String>] = [:]
    /// Snapshot of the mount table for the UI, refreshed after every change we make and on
    /// every reconcile – views must not query the system on each render.
    @Published private(set) var mountedPaths: Set<String> = []

    private var discoveredAt: [UUID: Date] = [:]
    /// Disconnected via the app; stays disconnected until connected again or the app restarts.
    /// Published, so switches and buttons flip the moment the user clicks.
    @Published private(set) var paused: Set<UUID> = []
    /// Profiles with a saved password. Kept in the preferences, so the editor knows it without
    /// asking the keychain – which can be blocked by a pending keychain prompt.
    @Published private(set) var storedPasswords: Set<UUID> = []
    private static let storedPasswordsKey = "profilesWithPassword"
    private static let hiddenForeignKey = "oldMountFolderHasHiddenFiles"
    /// Wrong credentials: no automatic retries, so Windows/AD accounts don't get locked out.
    private var authBlocked: Set<UUID> = []
    /// Of those, the ones whose password the server refused: their shares get disconnected.
    private var rejected: Set<UUID> = []
    /// Selected shares that disappeared from the server, per profile.
    private var vanished: [UUID: Set<String>] = [:]
    private var inFlight: Set<UUID> = []
    /// A connect was requested while another one was running; run it when that one ends.
    private var pendingConnect: Set<UUID> = []
    /// Bumped by disconnect, save and delete. A connect attempt that finds a newer
    /// generation after one of its waits is outdated and takes back what it mounted.
    private var generation: [UUID: Int] = [:]
    private var unmounting: Set<String> = []
    /// Automatic retries of a failing profile wait longer each time (20 s … 5 min), so a server
    /// that is gone doesn't cost a login and a log line every 20 seconds. Reset by a manual
    /// connect, waking up and network changes.
    private var retryAfter: [UUID: Date] = [:]
    private var failureCount: [UUID: Int] = [:]
    /// The last check didn't reach the server, though the mount table may still list its shares
    /// (macOS keeps them while it waits for the server). They don't work meanwhile, so the
    /// profile stays "unreachable" until a check gets through – instead of flipping back to
    /// "connected" on every pass because the mount table still lists them.
    private var serverDown: Set<UUID> = []
    /// Per profile: listed shares that timed out in consecutive attempts while others mounted.
    private var timeoutStrikes: [UUID: [String: Int]] = [:]
    private static let timeoutsBeforeNoAccess = 3
    private var pendingReconcile: Task<Void, Never>?
    private var pendingReconcileDeadline: Date?

    private let store = ConnectionStore()
    private let pathMonitor = NWPathMonitor()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var volumeEvents: VolumeEvents?
    /// Where the mounts really live (see MountLocation) and the folder they are in right now:
    /// the real folder outside the home folder, or ~/<name> itself while the old layout
    /// couldn't be moved yet. All mount paths – and so all comparisons with the mount table,
    /// which lists real paths – are built from `mountBase`.
    private let location: MountLocation
    @Published private(set) var mountBase: URL
    /// False until the mount folder is in place at launch: no reconcile and no connect may
    /// mount anything into a folder that is about to be moved.
    private var started = false
    private var connectsWhileStarting: Set<UUID> = []
    private var lastUnresponsiveNote = Date.distantPast

    init() {
        location = .standard(visible: Self.mountRoot)
        mountBase = location.isLinked ? location.real : Self.mountRoot
        connections = store.load()
        start()
    }

    /// Demo instance for screenshots and UI tests: shows the given state and never starts
    /// timers, mounts, keychain access or Finder changes.
    init(demo connections: [Connection], status: [UUID: ConnectionStatus], discovered: [UUID: [ShareBrowser.Share]],
         denied: [UUID: Set<String>], mountedShares: [UUID: [String]]) {
        // Paths only: the demo never creates or moves folders.
        location = .standard(visible: Self.mountRoot)
        mountBase = Self.mountRoot
        self.connections = connections
        self.status = status
        self.discovered = discovered
        self.denied = denied
        storedPasswords = Set(connections.filter(\.needsPassword).map(\.id))
        mountedPaths = Set(connections.flatMap { c in
            (mountedShares[c.id] ?? []).map { mountPoint(for: c, share: $0).path }
        })
    }

    // MARK: - Lifecycle

    private func start() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.retryInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconcile() }
        }
        timer?.tolerance = 5

        // A new network (Wi-Fi, VPN up) or waking up is a good moment to try everything again.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                self?.resetBackoff()
                self?.reconcile(after: 2)
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.resetBackoff()
                self?.reconcile(after: 3)
            }
        })
        // A share ejected in Finder or dropped by the system: put it back. (Kernel events
        // instead of NSWorkspace's mount notifications – see VolumeEvents.)
        volumeEvents = VolumeEvents { [weak self] flags in
            MainActor.assumeIsolated { self?.volumesChanged(flags) }
        }

        loadStoredPasswordFlags()

        migrateLegacyMounts { [weak self] in
            guard let self else { return }
            let root = mountBase
            FinderSidebar.perform { FinderSidebar.migrateToProfileFolders(root: root) }
            placeMountFolder { [weak self] in
                guard let self else { return }
                started = true
                let base = mountBase
                FinderSidebar.perform { FinderSidebar.addOnFirstLaunch(base) }
                connections.forEach { self.prepareFinderEntry($0, addToSidebar: true) }
                reconcile()
                let waiting = connectsWhileStarting
                connectsWhileStarting = []
                connections.filter { waiting.contains($0.id) }.forEach { self.connect($0) }
            }
        }
    }

    // MARK: - Mount folder

    /// Puts the mount folder outside the home folder (see MountLocation) and ~/<name> as a link
    /// to it, moving the layout of older versions. Idempotent: with the link in place it only
    /// checks the folders. Whatever fails, DriveDock keeps working – in the old folder if need be.
    private func placeMountFolder(then done: @escaping () -> Void) {
        let location = location
        do {
            try location.prepare()
        } catch {
            // Shares from before a relaunch may still be mounted there: switching folders would
            // mount them a second time (which fails) and cut the link old paths rely on.
            let real = location.real.path + "/"
            if location.isLinked, MountTable.mountPoints().contains(where: { $0.hasPrefix(real) }) {
                ActivityLog.write("Mount folder \(location.real.path): \(error.localizedDescription) – kept, shares are mounted there")
                mountBase = location.real
                return done()
            }
            ActivityLog.write("Mount folder \(location.real.path) not available (\(error.localizedDescription)) – using \(location.visible.path)")
            useHomeFolder()
            return done()
        }
        switch location.visibleState() {
        case .link(let target) where location.leadsToReal(target):
            mountBase = location.real
            done()
        case .missing, .link:
            // First launch, or the user deleted the link or pointed it elsewhere.
            let state = location.visibleState()
            do {
                try location.link()
                if state != .missing { ActivityLog.write("Repaired the link \(location.visible.path) → \(location.real.path)") }
            } catch {
                ActivityLog.write("Could not create the link \(location.visible.path): \(error.localizedDescription)")
            }
            mountBase = location.real
            done()
        case .other:
            ActivityLog.write("\(location.visible.path) is a file, not touched – the shares are in \(location.real.path)")
            mountBase = location.real
            done()
        case .folder:
            moveOldMountFolder(then: done)
        }
    }

    /// Falls back to mounting in ~/<name> itself, as before 0.7.
    private func useHomeFolder() {
        if case .link = location.visibleState() { unlink(location.visible.path) }
        try? FileManager.default.createDirectory(at: location.visible, withIntermediateDirectories: true)
        mountBase = location.visible
    }

    /// The layout before 0.7 (or a folder the user put in place of the link): disconnects
    /// what is mounted there, then replaces the folder by the link. Never moves or deletes
    /// content – only empty folders and DriveDock's own leftover files. If something can't be
    /// disconnected (a file is open) or the folder holds files of the user, it stays as it is
    /// for this session and the next launch tries again.
    private func moveOldMountFolder(then done: @escaping () -> Void) {
        let location = location
        let old = location.visible
        let inside = { MountTable.mountPoints().filter { $0.hasPrefix(old.path + "/") } }
        let mountedPaths = inside()
        let mounted = mountedPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Files of the user stop the move anyway: find out before disconnecting anything.
        let foreignBefore = MountLocation.foreignItems(in: old, mounted: mountedPaths)
        guard foreignBefore.isEmpty else {
            let names = foreignBefore.prefix(3).joined(separator: ", ") + (foreignBefore.count > 3 ? " …" : "")
            ActivityLog.write("Mount folder not moved: \(old.path) contains files that aren't DriveDock's (\(names)) – move them elsewhere, the next launch tries again")
            mountBase = old
            return done()
        }
        // Files inside a share folder only show while the share is disconnected. Once found, a
        // relaunch with shares mounted doesn't cut them all again – a launch with nothing mounted
        // (login) checks completely.
        if mountedPaths.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.hiddenForeignKey)
        } else if UserDefaults.standard.bool(forKey: Self.hiddenForeignKey) {
            ActivityLog.write("Mount folder not moved: \(old.path) had files that aren't DriveDock's below the shares – nothing disconnected, the next login checks again")
            mountBase = old
            return done()
        }
        // Open files stop it as well: otherwise every launch would disconnect all other shares
        // only to give up at the busy one.
        let busy = MountTable.busy(Set(mountedPaths))
        guard busy.isEmpty else {
            let names = busy.sorted().prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (busy.count > 3 ? " …" : "")
            ActivityLog.write("Mount folder not moved: files are open on \(busy.count) share(s) (\(names)) – nothing disconnected, the next launch tries again")
            mountBase = old
            return done()
        }
        ActivityLog.write("Moving the mount folder out of the home folder to \(location.real.path)"
            + (mounted.isEmpty ? "" : " – disconnecting \(mounted.count) share(s) first"))
        unmountAll(mounted) { [weak self] errors in
            guard let self else { return }
            let stillMounted = inside()
            if !stillMounted.isEmpty {
                let reason = errors.first.map { " (\($0.localizedDescription))" } ?? ""
                ActivityLog.write("Mount folder not moved: \(stillMounted.count) share(s) could not be disconnected\(reason) – next launch tries again")
                mountBase = old
                return done()
            }
            let foreign = MountLocation.foreignItems(in: old)
            guard foreign.isEmpty else {
                UserDefaults.standard.set(true, forKey: Self.hiddenForeignKey)
                let names = foreign.prefix(3).joined(separator: ", ") + (foreign.count > 3 ? " …" : "")
                ActivityLog.write("Mount folder not moved: \(old.path) contains files that aren't DriveDock's (\(names)) – move them elsewhere, the next launch tries again")
                mountBase = old
                return done()
            }
            // The new profile folders first: the Finder sidebar entries are pointed at them while
            // the old folders still exist and can be resolved.
            let fm = FileManager.default
            let profiles = Set(((try? fm.contentsOfDirectory(atPath: old.path)) ?? []).filter { !$0.hasPrefix(".") && $0 != "Icon\r" })
                .union(connections.map(\.mountFolderName))
            for name in profiles {
                try? fm.createDirectory(at: location.real.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
            }
            let real = location.real
            let finish: @MainActor () -> Void = {
                do {
                    try location.replaceOldFolder()
                    self.mountBase = location.real
                    ActivityLog.write("Mount folder moved to \(location.real.path); \(old.path) now leads there")
                } catch {
                    ActivityLog.write("Mount folder not moved: \(error.localizedDescription) – next launch tries again")
                    self.mountBase = old
                    FinderSidebar.perform { FinderSidebar.moveEntries(from: real, to: old) }
                }
                done()
            }
            FinderSidebar.perform {
                FinderSidebar.moveEntries(from: old, to: real)
                DispatchQueue.main.async { MainActor.assumeIsolated { finish() } }
            }
        }
    }

    /// A path below the mount folder as the user knows it (~/Netzlaufwerke/…), e.g. for copying.
    func visiblePath(_ url: URL) -> String {
        mountBase == location.real ? location.visiblePath(url.path) : url.path
    }

    private func volumesChanged(_ flags: UInt32) {
        if flags & UInt32(VQ_NOTRESP | VQ_DEAD) != 0, Date().timeIntervalSince(lastUnresponsiveNote) > 300 {
            lastUnresponsiveNote = Date()
            ActivityLog.write(flags & UInt32(VQ_DEAD) != 0
                ? "The system reports a dead network volume"
                : "The system reports a network volume that isn't responding")
        }
        if flags & UInt32(VQ_UNMOUNT | VQ_DEAD) != 0 {
            reconcile(after: 3)
        }
    }

    func hasStoredPassword(_ id: UUID) -> Bool {
        storedPasswords.contains(id)
    }

    private func loadStoredPasswordFlags() {
        if let ids = UserDefaults.standard.stringArray(forKey: Self.storedPasswordsKey) {
            storedPasswords = Set(ids.compactMap(UUID.init(uuidString:)))
            return
        }
        // First launch of 0.5.2: older versions kept one keychain item per profile; checking
        // that they exist reads attributes only and never shows a prompt.
        let ids = connections.map(\.id)
        Task {
            let found = await Blocking.run { Set(ids.filter { Keychain.legacyItemExists(for: $0) }) }
            found.forEach { self.setPasswordStored(true, for: $0) }
            if found.isEmpty { UserDefaults.standard.set([String](), forKey: Self.storedPasswordsKey) }
        }
    }

    private func setPasswordStored(_ stored: Bool, for id: UUID) {
        if stored { storedPasswords.insert(id) } else { storedPasswords.remove(id) }
        UserDefaults.standard.set(storedPasswords.map(\.uuidString), forKey: Self.storedPasswordsKey)
    }

    /// Coalesces bursts (a network change sends several events, a dropped server one unmount
    /// event per share) into a single reconcile at the earliest requested time.
    func reconcile(after delay: TimeInterval) {
        let deadline = Date().addingTimeInterval(delay)
        if let pending = pendingReconcileDeadline, pending <= deadline { return }
        pendingReconcile?.cancel()
        pendingReconcileDeadline = deadline
        pendingReconcile = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            pendingReconcileDeadline = nil
            reconcile()
        }
    }

    private func resetBackoff() {
        retryAfter.removeAll()
        failureCount.removeAll()
    }

    /// A delay shorter than the timer interval (transient errors) also schedules that retry.
    /// Not through reconcile(after:): a reconcile already pending for an earlier moment would
    /// absorb it and run before the retry is due.
    private func noteFailure(_ id: UUID, firstDelay: TimeInterval = retryInterval) {
        let count = (failureCount[id] ?? 0) + 1
        failureCount[id] = count
        let delay = min(firstDelay * pow(2, Double(count - 1)), 300)
        retryAfter[id] = Date().addingTimeInterval(delay)
        if delay < Self.retryInterval {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay + 0.1))
                self?.reconcile()
            }
        }
    }

    private func noteSuccess(_ id: UUID) {
        failureCount[id] = nil
        retryAfter[id] = nil
    }

    private func mayRetry(_ id: UUID) -> Bool {
        guard let after = retryAfter[id] else { return true }
        return Date() >= after
    }

    /// Compares the desired state with the mount table and connects what is missing.
    func reconcile() {
        guard started else { return }
        let mounted = refreshMountTable()
        cleanUpOrphanMounts(mounted)
        for c in connections where !inFlight.contains(c.id) {
            if paused.contains(c.id) {
                // Keep a disconnected profile disconnected, also against mounts that finished late.
                let leftovers = mountsInside(c, mounted: mounted).filter { !unmounting.contains($0.path) }
                if leftovers.isEmpty {
                    if !mountsInside(c, mounted: mounted).isEmpty { continue }   // still unmounting
                    setStatus(.paused, for: c.id)
                } else {
                    unmount(leftovers) { [weak self] errors in
                        guard let self, paused.contains(c.id) else { return }
                        setStatus(errors.first.map { .error(tr("Disconnecting failed: %@", $0.localizedDescription)) } ?? .paused, for: c.id)
                    }
                }
                continue
            }
            if rejected.contains(c.id) {
                releaseShares(of: c)
                continue
            }
            pruneMounts(of: c, mounted: mounted)
            let wanted = targets(of: c)
            let own = Set(mountsInside(c, mounted: mounted).map(\.path))
            let mountedCount = wanted.filter { MountTable.isMounted(mountPoint(for: c, share: $0), in: own) }.count

            if !wanted.isEmpty, mountedCount == wanted.count {
                // A rejected login stays rejected until the user connects again or changes the
                // login – also while the shares keep working over their existing sessions.
                // (The rediscovery below would otherwise log in again on every pass.)
                if authBlocked.contains(c.id) { continue }
                if serverDown.contains(c.id) {
                    if mayRetry(c.id) { connect(c, manual: false) }
                    continue
                }
                setStatus(.connected, for: c.id)
                // Look at the server's share list now and then, without showing "Connecting":
                // new or removed shares, and whether the password is still accepted.
                if needsDiscovery(c), mayRetry(c.id) { connect(c, manual: false) }
                continue
            }
            if authBlocked.contains(c.id) { continue }
            if c.mountsAll, !needsDiscovery(c), wanted.isEmpty {
                setStatus(.error(tr("No accessible shares found")), for: c.id)
                continue
            }
            guard c.autoConnect else {
                // After a relaunch a connected "all shares" profile only knows its shares once
                // it has looked them up again – until then it would count as not connected.
                if c.mountsAll, needsDiscovery(c), mayRetry(c.id), !mountsInside(c, mounted: mounted).isEmpty {
                    connect(c, manual: false)
                    continue
                }
                // Manual profiles keep what the last manual connect reported (error, password
                // missing, unreachable …); only plain states are updated here.
                if mountedCount > 0 {
                    setStatus(.partial(mounted: mountedCount, total: wanted.count, detail: tr("the rest is not connected")), for: c.id)
                } else if [nil, .connected, .connecting].contains(status[c.id]) || status(of: c).isPartial {
                    setStatus(.disconnected, for: c.id)
                }
                continue
            }
            guard mayRetry(c.id) else { continue }
            if !wanted.isEmpty || c.mountsAll { connect(c, manual: false) }
        }
    }

    /// Mounts below the mount root that belong to no profile (left over after a rename or a
    /// delete while a share was busy) are unmounted, and their empty folders removed.
    private func cleanUpOrphanMounts(_ mounted: Set<String>) {
        let root = mountBase.path + "/"
        let owned = connections.map { profileFolder(for: $0).path + "/" }
        let orphans = mounted
            .filter { $0.hasPrefix(root) && !owned.contains(where: $0.hasPrefix) && !unmounting.contains($0) }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        // A share that stays busy is tried again on every pass – logged only once.
        let paths = Set(orphans.map(\.path))
        if paths != loggedOrphans {
            loggedOrphans = paths
            if !orphans.isEmpty { ActivityLog.write("Unmounting \(orphans.count) share(s) that belong to no server anymore") }
        }
        guard !orphans.isEmpty else { return }
        unmount(orphans) { _ in
            for folder in Set(orphans.map { $0.deletingLastPathComponent() }) where folder.path + "/" != root {
                MountLocation.removeLeftovers(in: folder)
                Mounter.removeIfEmpty(folder)
            }
        }
    }

    private var loggedOrphans: Set<String> = []

    /// Publishes only real changes: every assignment to a @Published property re-renders
    /// all open views, and the reconcile timer would otherwise do that every 20 seconds.
    private func setStatus(_ new: ConnectionStatus?, for id: UUID) {
        guard status[id] != new else { return }
        status[id] = new
        if let new {
            let name = connections.first { $0.id == id }?.name ?? id.uuidString
            ActivityLog.write("\(name): \(new.label)")
        }
    }

    private var refreshScheduled = false

    /// Coalesces refreshes while many shares mount: every publish re-renders all open views,
    /// so at most about three updates per second instead of one per share.
    private func scheduleMountTableRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            refreshScheduled = false
            refreshMountTable()
        }
    }

    @discardableResult
    private func refreshMountTable() -> Set<String> {
        let current = MountTable.mountPoints()
        if current != mountedPaths { mountedPaths = current }
        return current
    }

    // MARK: - Shares

    /// Shares the profile should have mounted, before permission problems.
    func activeShares(of c: Connection) -> [String] {
        // WebDAV without a path mounts the server root.
        if c.kind != .smb, c.shares.isEmpty { return [""] }
        guard c.mountsAll else { return c.shares }
        return (discovered[c.id] ?? [])
            .filter { c.includeHiddenShares || !$0.isHidden }
            .map(\.name)
            .filter { !c.excludedShares.contains($0) }
    }

    private func targets(of c: Connection) -> [String] {
        let deniedShares = denied[c.id] ?? []
        return activeShares(of: c).filter { !deniedShares.contains($0) }
    }

    private func needsDiscovery(_ c: Connection) -> Bool {
        guard c.kind == .smb else { return false }
        guard let last = discoveredAt[c.id] else { return true }
        return Date().timeIntervalSince(last) > Self.rediscoveryInterval
    }

    /// For the UI: answers from the cached mount table.
    func isMounted(_ c: Connection, share: String) -> Bool {
        let point = mountPoint(for: c, share: share)
        return MountTable.isMounted(point, in: Set(mountsInside(c, mounted: mountedPaths).map(\.path)))
    }

    func isDenied(_ c: Connection, share: String) -> Bool {
        denied[c.id]?.contains(share) ?? false
    }

    /// The profile's own mounts below its folder. A share of another server or account that
    /// someone mounted there is not one of them – it is never counted or unmounted.
    private func mountsInside(_ c: Connection, mounted: Set<String>) -> [URL] {
        let prefix = profileFolder(for: c).path + "/"
        let inside = mounted.filter { $0.hasPrefix(prefix) }
        guard !inside.isEmpty else { return [] }
        let sources = MountTable.sources()
        return inside
            .filter { path in
                sources[path].map { MountSource.belongs($0, to: c, folder: (path as NSString).lastPathComponent) } ?? true
            }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// After the server refused the password: disconnect the profile's shares, so macOS doesn't
    /// log in again with the old password for each of them when it reconnects. Never by force –
    /// shares with open files stay, and go on the next pass after the files are closed.
    private func releaseShares(of c: Connection) {
        let mounted = mountsInside(c, mounted: MountTable.mountPoints())
        let busy = MountTable.busy(Set(mounted.map(\.path)))
        let settle = { [weak self] in
            guard let self, rejected.contains(c.id), !paused.contains(c.id) else { return }
            let left = mountsInside(c, mounted: MountTable.mountPoints()).map(\.lastPathComponent).sorted()
            setStatus(left.isEmpty ? .authFailed : .authFailedInUse(left.joined(separator: ", ")), for: c.id)
        }
        let free = mounted.filter { !busy.contains($0.path) }
        if free.isEmpty { settle() } else { unmount(free) { _ in settle() } }
    }

    private func rejectLogin(of c: Connection) {
        authBlocked.insert(c.id)
        rejected.insert(c.id)
        releaseShares(of: c)
    }

    /// Unmounts shares that were deselected, excluded or removed on the server.
    private func pruneMounts(of c: Connection, mounted: Set<String>) {
        // Without a discovery the wanted list of an "all shares" profile is still unknown – and
        // an empty one is never a reason to unmount everything.
        if c.mountsAll, discovered[c.id]?.isEmpty ?? true { return }
        let wanted = Set(targets(of: c).map { mountPoint(for: c, share: $0).path })
        let stale = mountsInside(c, mounted: mounted).filter { !wanted.contains($0.path) }
        if !stale.isEmpty { unmount(stale) }
    }

    // MARK: - Paths

    /// The profile's folder, e.g. ~/Network Drives/Fileserver (Admin). A plain folder, so Finder
    /// shows the profile name; the shares inside are mount points.
    func profileFolder(for c: Connection) -> URL {
        // No .standardizedFileURL: it checks reachability on disk, and this runs for every
        // row of the UI on every render.
        mountBase.appendingPathComponent(c.mountFolderName, isDirectory: true)
    }

    func mountPoint(for c: Connection, share: String) -> URL {
        let name = Connection.folderName(Connection.normalizedShare(share))
        return profileFolder(for: c).appendingPathComponent(name.isEmpty ? Connection.folderName(c.host) : name, isDirectory: true)
    }

    private func prepareFinderEntry(_ c: Connection, addToSidebar: Bool = false) {
        let folder = profileFolder(for: c)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("Icon\r").path),
           let icon = NSImage(contentsOfFile: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericFileServerIcon.icns") {
            NSWorkspace.shared.setIcon(icon, forFile: folder.path)
        }
        if addToSidebar {
            let id = c.id
            FinderSidebar.perform { FinderSidebar.addOnce(folder, for: id) }
        }
    }

    /// Removes the profile's (empty) folders and its sidebar entry. rmdir() only, so nothing
    /// that is still mounted or has content can be deleted.
    private func removeFinderEntry(_ c: Connection) {
        let folder = profileFolder(for: c)
        let id = c.id
        // The sidebar entry first: once the folder is gone it can no longer be matched.
        FinderSidebar.perform {
            FinderSidebar.remove(folder)
            FinderSidebar.forget(id)
            // Finder's .DS_Store would keep the folders from being removed. Share folders that
            // are still mounted are left alone: their .DS_Store is the server's.
            let mounted = MountTable.mountPoints()
            if let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for item in items where !MountTable.isMounted(item, in: mounted) {
                    MountLocation.removeLeftovers(in: item)
                    Mounter.removeIfEmpty(item)
                }
            }
            MountLocation.removeLeftovers(in: folder)
            Mounter.removeIfEmpty(folder)
        }
    }

    /// Up to 0.2 the share was mounted directly on the profile folder; move such mounts.
    /// Runs once at launch – a failure leaves the profile in an error state instead of retrying.
    private func migrateLegacyMounts(then: @escaping () -> Void) {
        let legacy = connections.map { profileFolder(for: $0) }.filter { MountTable.isMounted($0) }
        unmountAll(legacy) { _ in then() }
    }

    // MARK: - Actions

    func status(of c: Connection) -> ConnectionStatus {
        status[c.id] ?? .disconnected
    }

    static var localNetworkHint: String {
        tr("DriveDock may not access the local network – allow it in System Settings › Privacy & Security › Local Network")
    }

    /// The switch and the Connect/Disconnect button. A profile without automatic connect counts
    /// as on while it connects or has any share mounted – also when some shares failed, so the
    /// switch can disconnect what is there.
    func isKeptConnected(_ c: Connection) -> Bool {
        guard !paused.contains(c.id) else { return false }
        return c.autoConnect || status(of: c) == .connecting || !mountsInside(c, mounted: mountedPaths).isEmpty
    }

    private func bumpGeneration(_ id: UUID) {
        generation[id, default: 0] += 1
    }

    func connect(_ requested: Connection, manual: Bool = true) {
        // Always the current version: callers may hold a copy from before an edit.
        guard let c = connections.first(where: { $0.id == requested.id }) else { return }
        guard started else {
            // The mount folder is still being put in place; connect right after.
            if manual { connectsWhileStarting.insert(c.id) }
            return
        }
        if manual {
            paused.remove(c.id)
            authBlocked.remove(c.id)
            rejected.remove(c.id)
            noteSuccess(c.id)
        }
        guard !inFlight.contains(c.id) else {
            // Don't drop it: run it as soon as the current attempt ends.
            if manual { pendingConnect.insert(c.id) }
            return
        }
        // Never create share folders while something is mounted on the profile folder
        // itself (old layout or a manual mount): they would end up on that server.
        if MountTable.isMounted(profileFolder(for: c)) {
            setStatus(.error(tr("The folder “%@” is itself a network drive – please disconnect it", c.mountFolderName)), for: c.id)
            return
        }

        inFlight.insert(c.id)
        let attempt = generation[c.id, default: 0]
        // Automatic retries keep showing a settled status (connected, unreachable, partial …)
        // instead of flickering to "Connecting" and back every time.
        let unsettled: [ConnectionStatus?] = [nil, .disconnected, .paused, .connecting]
        if manual || unsettled.contains(status[c.id]) { setStatus(.connecting, for: c.id) }
        prepareFinderEntry(c)

        Task { @MainActor in
            // Only profiles that log in with a password need the keychain. Off the main thread:
            // it may show a prompt and block. Automatic retries don't ask again after a denial.
            var password: String?
            if c.needsPassword {
                let id = c.id
                let lookup = await Blocking.run { Keychain.password(for: id, allowPrompt: manual) }
                guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
                switch lookup {
                case .found(let found):
                    password = found
                case .missing:
                    setStatus(.needsPassword, for: c.id)
                    noteFailure(c.id)
                    return finishConnect(c, attempt: attempt, mounted: [])
                case .unavailable:
                    // Like a failed login: no automatic retries until the user connects again.
                    authBlocked.insert(c.id)
                    setStatus(.error(tr("The keychain didn't release the password – try again to be asked once more")), for: c.id)
                    return finishConnect(c, attempt: attempt, mounted: [])
                }
            }
            let reach = await Reachability.firstReachable(hosts: c.allHosts, port: c.effectivePort)
            guard case .host(let host) = reach else {
                if isCurrent(c.id, attempt: attempt) {
                    serverDown.insert(c.id)
                    setStatus(reach == .localNetworkDenied ? .error(Self.localNetworkHint) : .unreachable, for: c.id)
                    noteFailure(c.id)
                }
                return finishConnect(c, attempt: attempt, mounted: [])
            }
            guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
            serverDown.remove(c.id)

            // Listing the shares is also a single login check. If it works, a share that later
            // refuses access is a permission problem and not a wrong password – no lockout risk.
            // Always for SMB: macOS falls back to guest access when a mount's login fails, so a
            // wrong password would go unnoticed on servers that allow guests. smbutil doesn't.
            var loginVerified = false
            if c.kind == .smb {
                do {
                    let login = password
                    let shares = try await Blocking.run { try ShareBrowser.list(c, host: host, password: login) }
                    guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
                    if !c.mountsAll {
                        let known = Set((discovered[c.id] ?? []).map(\.name)).union(vanished[c.id] ?? [])
                        let gone = MountSource.vanished(c.shares, before: known, now: shares.map(\.name))
                        vanished[c.id] = Set(gone.map { String(Connection.normalizedShare($0).split(separator: "/").first ?? "") })
                        let paths = Set(gone.map { mountPoint(for: c, share: $0).path })
                        let stale = mountsInside(c, mounted: MountTable.mountPoints()).filter { paths.contains($0.path) }
                        if !stale.isEmpty {
                            await withCheckedContinuation { done in unmount(stale) { _ in done.resume() } }
                            guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
                        }
                    }
                    if discovered[c.id] != shares { discovered[c.id] = shares }
                    discoveredAt[c.id] = Date()
                    if denied[c.id]?.isEmpty == false { denied[c.id] = [] }
                    loginVerified = true
                } catch let error as ShareBrowser.BrowseError where error.isAuthFailure {
                    guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
                    if c.needsPassword {
                        // A stored password was rejected: stop, so the account doesn't get locked.
                        rejectLogin(of: c)
                    } else {
                        // Domain login: usually an expired Kerberos ticket (e.g. after sleeping
                        // until VPN or SSO renews it). No lockout risk – keep retrying, slower.
                        setStatus(.error(tr("The domain login (Kerberos) was refused – DriveDock keeps trying")), for: c.id)
                        noteFailure(c.id)
                        // Shares that are still mounted keep working: ask the server again at the
                        // next regular rediscovery, not at the backoff pace.
                        if discovered[c.id] != nil { discoveredAt[c.id] = Date() }
                    }
                    return finishConnect(c, attempt: attempt, mounted: [])
                } catch {
                    guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: []) }
                    // Without any share list there is nothing to mount yet: retry with the
                    // backoff. (Marking it as discovered here made the profile report "no
                    // accessible shares" and wait for the next regular rediscovery, 15 minutes.)
                    if c.mountsAll, discovered[c.id] == nil {
                        setStatus(.error(tr("Could not load the shares: %@", error.localizedDescription)), for: c.id)
                        noteFailure(c.id)
                        return finishConnect(c, attempt: attempt, mounted: [])
                    }
                    // Keep using the last share list; ask the server again only at the next
                    // regular rediscovery instead of on every retry.
                    discoveredAt[c.id] = Date()
                }
            }

            let wanted = targets(of: c)
            if wanted.isEmpty {
                setStatus(c.mountsAll ? .error(tr("No accessible shares found")) : .disconnected, for: c.id)
                return finishConnect(c, attempt: attempt, mounted: [])
            }
            let alreadyMounted = MountTable.mountPoints()
            let own = Set(mountsInside(c, mounted: alreadyMounted).map(\.path))
            var todo = wanted
                .map { ($0, mountPoint(for: c, share: $0)) }
                .filter { !MountTable.isMounted($0.1, in: own) }
            // Never mount on top of someone else's network drive: it would be hidden.
            let occupied = todo.filter { MountTable.isMounted($0.1, in: alreadyMounted) }.map(\.0)
            todo.removeAll { occupied.contains($0.0) }

            // Show shares as they come in, not only once all of them are done.
            var results = await Self.mount(todo, of: c, host: host, password: password,
                                           parallel: c.kind == .smb ? Self.parallelMounts : 1) {
                await self.scheduleMountTableRefresh()
            }
            let blocked = occupied.map {
                (share: $0, error: MountError(code: EIO, detail: tr("Another network drive is mounted on this folder")) as Error?)
            }
            let mountedByThisAttempt = results.filter { $0.error == nil }.map { mountPoint(for: c, share: $0.share) }
            guard isCurrent(c.id, attempt: attempt) else { return finishConnect(c, attempt: attempt, mounted: mountedByThisAttempt) }
            results += blocked

            for result in results {
                if let error = result.error as? MountError {
                    ActivityLog.write("  \(c.name) / \(result.share): error \(error.code) – \(error.localizedDescription)")
                } else if let error = result.error {
                    ActivityLog.write("  \(c.name) / \(result.share): \(error.localizedDescription)")
                }
            }

            let authFailures = results.filter { ($0.error as? MountError)?.isAuthFailure == true }.map(\.share)
            // Windows answers "not found" instead of "access denied" for e.g. C$ when the user
            // lacks rights; a share the server just listed does exist, so that means no access.
            // Compared by top-level share, case-insensitively ("Data/Projects" belongs to "DATA").
            let listed = Set((discovered[c.id] ?? []).map { $0.name.lowercased() })
            func isListed(_ share: String) -> Bool {
                listed.contains(String(share.split(separator: "/").first ?? "").lowercased())
            }
            let nowMounted = Set(mountsInside(c, mounted: MountTable.mountPoints()).map(\.path))
            let mountedNow = wanted.filter { MountTable.isMounted(mountPoint(for: c, share: $0), in: nowMounted) }
            func failed(with code: Int32) -> [String] {
                results.filter { ($0.error as? MountError)?.code == code && isListed($0.share) }.map(\.share)
            }
            // Same for shares that never answer while other shares of the same login do mount
            // (a successful listing is not enough: then the whole server may be the problem) –
            // but only after several attempts: a single timeout is just as often a slow network.
            let (strikes, neverAnswering) = Self.countTimeouts(timeoutStrikes[c.id] ?? [:], timedOut: failed(with: ETIMEDOUT),
                                                               mounted: mountedNow, limit: Self.timeoutsBeforeNoAccess)
            timeoutStrikes[c.id] = strikes.isEmpty ? nil : strikes
            let hiddenFromUser = failed(with: ENOENT) + neverAnswering
            if !authFailures.isEmpty {
                if loginVerified || !mountedNow.isEmpty {
                    addDenied(authFailures, for: c.id)
                } else if c.needsPassword {
                    rejectLogin(of: c)
                    return finishConnect(c, attempt: attempt, mounted: [])
                } else {
                    setStatus(.error(tr("The domain login (Kerberos) was refused – DriveDock keeps trying")), for: c.id)
                    noteFailure(c.id)
                    return finishConnect(c, attempt: attempt, mounted: [])
                }
            }
            addDenied(hiddenFromUser, for: c.id)
            let noAccess = Set(authFailures + hiddenFromUser)
            let failures = results.compactMap { result -> (share: String, error: Error)? in
                guard let error = result.error, !noAccess.contains(result.share) else { return nil }
                return (result.share, error)
            }
            let summary = Self.summarize(failures.map { ($0.share, $0.error.localizedDescription) })

            let total = targets(of: c).count
            if total == 0, !results.isEmpty {
                noteFailure(c.id)
                let names = (denied[c.id] ?? []).sorted().joined(separator: ", ")
                setStatus(.error(failures.isEmpty
                    ? tr("No access to %@ – the login works, but the server refuses these shares", names)
                    : summary), for: c.id)
            } else if mountedNow.count == total {
                setStatus(.connected, for: c.id)
                noteSuccess(c.id)
            } else {
                // No failure of its own: a share that was mounted went away meanwhile.
                if !mountedNow.isEmpty {
                    setStatus(.partial(mounted: mountedNow.count, total: total,
                                       detail: failures.isEmpty ? tr("the rest is not connected") : summary), for: c.id)
                } else {
                    setStatus(.error(failures.isEmpty ? tr("No share connected") : summary), for: c.id)
                }
                let transient = failures.allSatisfy { ($0.error as? MountError)?.isTransient == true }
                noteFailure(c.id, firstDelay: transient ? 5 : Self.retryInterval)
            }
            finishConnect(c, attempt: attempt, mounted: [])
        }
    }

    /// Windows doesn't answer at all for some shares the user may not open. Counts, per share,
    /// the attempts in a row in which it timed out while others of the same login mounted, and
    /// returns the shares that reached `limit`. A share that mounts starts again from zero.
    nonisolated static func countTimeouts(_ strikes: [String: Int], timedOut: [String], mounted: [String],
                                          limit: Int) -> (strikes: [String: Int], neverAnswering: [String]) {
        var strikes = strikes
        mounted.forEach { strikes[$0] = nil }
        // Nothing mounted: the whole server may be slow – that says nothing about a single share.
        guard !mounted.isEmpty else { return (strikes, []) }
        timedOut.forEach { strikes[$0, default: 0] += 1 }
        return (strikes, timedOut.filter { strikes[$0, default: 0] >= limit })
    }

    /// One entry per error instead of one per share, so a server that times out for twenty
    /// shares doesn't fill the menu: "A, B, C +17: Server not responding (timeout)".
    nonisolated static func summarize(_ failures: [(share: String, message: String)], namesShown: Int = 3) -> String {
        var messages: [String] = []
        var shares: [String: [String]] = [:]
        for failure in failures {
            if shares[failure.message] == nil { messages.append(failure.message) }
            shares[failure.message, default: []].append(failure.share)
        }
        return messages.map { message in
            let names = shares[message] ?? []
            var list = names.prefix(namesShown).joined(separator: ", ")
            if names.count > namesShown { list += " +\(names.count - namesShown)" }
            return list.isEmpty ? message : "\(list): \(message)"
        }.joined(separator: "; ")
    }

    private func addDenied(_ shares: [String], for id: UUID) {
        let current = denied[id] ?? []
        guard !Set(shares).isSubset(of: current) else { return }
        denied[id] = current.union(shares)
    }

    /// Still the attempt the user wants: not disconnected, edited or deleted meanwhile.
    private func isCurrent(_ id: UUID, attempt: Int) -> Bool {
        generation[id, default: 0] == attempt && !paused.contains(id) && connections.contains { $0.id == id }
    }

    /// Ends a connect attempt. An outdated one first takes back what it mounted; then a
    /// connect that was requested meanwhile (or the one for the new settings) runs.
    private func finishConnect(_ c: Connection, attempt: Int, mounted: [URL]) {
        let outdated = !isCurrent(c.id, attempt: attempt)
        let done = { [weak self] in
            guard let self else { return }
            inFlight.remove(c.id)
            refreshMountTable()
            if outdated, !connections.contains(where: { $0.id == c.id }) {
                removeFinderEntry(c)
            }
            // Only manual requests wait in pendingConnect: run them as manual again (keychain
            // prompt allowed, "Connecting" shown).
            let requested = pendingConnect.remove(c.id) != nil
            if requested || outdated,
               let current = connections.first(where: { $0.id == c.id }), !paused.contains(c.id) {
                connect(current, manual: requested)
            }
        }
        if outdated, !mounted.isEmpty {
            unmount(mounted) { _ in done() }
        } else {
            done()
        }
    }

    /// Mounts with limited parallelism. The blocking work runs on the Blocking queue, so the
    /// child tasks only wait and never hold a thread of the cooperative pool.
    nonisolated private static func mount(
        _ todo: [(String, URL)], of c: Connection, host: String, password: String?, parallel: Int,
        progress: @escaping @Sendable () async -> Void
    ) async -> [(share: String, error: Error?)] {
        await withTaskGroup(of: (share: String, error: Error?).self) { group in
            var pending = todo[...]
            var results: [(share: String, error: Error?)] = []
            func addNext() {
                guard let (share, url) = pending.popFirst() else { return }
                group.addTask {
                    do {
                        try await Blocking.run { try Mounter.mount(c, share: share, host: host, password: password, at: url) }
                        return (share, nil)
                    } catch {
                        return (share, error)
                    }
                }
            }
            for _ in 0..<parallel { addNext() }
            while let result = await group.next() {
                results.append(result)
                addNext()
                if result.error == nil { await progress() }
            }
            return results
        }
    }

    func disconnect(_ c: Connection, then: (() -> Void)? = nil) {
        paused.insert(c.id)
        pendingConnect.remove(c.id)
        connectsWhileStarting.remove(c.id)
        bumpGeneration(c.id)
        let mounted = mountsInside(c, mounted: MountTable.mountPoints())
        setStatus(mounted.isEmpty ? .paused : .disconnecting, for: c.id)
        unmount(mounted) { [weak self] errors in
            guard let self else { return }
            // The user may have reconnected meanwhile – then that attempt owns the status.
            if paused.contains(c.id) {
                // A late timeout doesn't count if the shares are gone meanwhile.
                if let error = errors.first, !mountsInside(c, mounted: MountTable.mountPoints()).isEmpty {
                    setStatus(.error(tr("Disconnecting failed: %@", error.localizedDescription)), for: c.id)
                } else {
                    setStatus(.paused, for: c.id)
                }
            }
            then?()
        }
    }

    /// Unmounts `urls` (skipping those already being unmounted) and reports on the main actor.
    private func unmount(_ urls: [URL], completion: (([Error]) -> Void)? = nil) {
        let fresh = urls.filter { !unmounting.contains($0.path) }
        fresh.forEach { unmounting.insert($0.path) }
        unmountAll(fresh) { [weak self] errors in
            guard let self else { return }
            fresh.forEach { self.unmounting.remove($0.path) }
            refreshMountTable()
            completion?(errors)
        }
    }

    /// Unmounts all at once (each with its own timeout) and reports all errors on the main actor.
    private func unmountAll(_ urls: [URL], completion: @escaping ([Error]) -> Void) {
        guard !urls.isEmpty else { return completion([]) }
        var remaining = urls.count
        var errors: [Error] = []
        for url in urls {
            Mounter.unmount(at: url) { error in
                Task { @MainActor in
                    if let error { errors.append(error) }
                    remaining -= 1
                    if remaining == 0 { completion(errors) }
                }
            }
        }
    }

    func connectAll() {
        connections.forEach { connect($0) }
    }

    func openInFinder(_ c: Connection, share: String? = nil) {
        prepareFinderEntry(c)
        let url = share.map { mountPoint(for: c, share: $0) } ?? profileFolder(for: c)
        // Off the main thread: opening checks the folder, and a share whose server is gone
        // would block until the SMB timeout.
        Task { await Blocking.run { _ = NSWorkspace.shared.open(url) } }
    }

    // MARK: - Editing

    /// Adds or updates a profile. A non-empty password replaces the stored one.
    func save(_ connection: Connection, password: String?) {
        var c = connection
        c.name = uniqueName(c.name.trimmingCharacters(in: .whitespaces), excluding: c.id)
        c.shares = c.shares.map(Connection.normalizedShare).filter { !$0.isEmpty }
        let old = connections.first { $0.id == c.id }
        noteSuccess(c.id)
        serverDown.remove(c.id)
        // A changed login may work now. Anything else keeps a rejected login blocked – no new
        // attempt with the same password – and a disconnected profile disconnected.
        if old.map({ c.loginDiffers(from: $0) }) ?? true || !(password ?? "").isEmpty {
            authBlocked.remove(c.id)
            rejected.remove(c.id)
        }
        if !paused.contains(c.id), !authBlocked.contains(c.id), status(of: c) != .connected {
            setStatus(nil, for: c.id)
        }

        if let index = connections.firstIndex(where: { $0.id == c.id }) {
            connections[index] = c
        } else {
            connections.append(c)
            prepareFinderEntry(c, addToSidebar: true)
        }
        store.save(connections)

        guard let password, !password.isEmpty else {
            return applySaved(c, old: old, passwordChanged: false)
        }
        // The keychain write may wait for a prompt, so it runs off the main thread – and the
        // connect only afterwards, so it already finds the new password.
        let id = c.id
        Task {
            let stored = await Blocking.run { Keychain.setPassword(password, for: id) }
            if stored { setPasswordStored(true, for: id) }
            // The profile may have been edited again or removed meanwhile.
            guard let current = connections.first(where: { $0.id == id }) else { return }
            applySaved(current, old: old, passwordChanged: true)
        }
    }

    /// Connects or remounts after a save.
    private func applySaved(_ c: Connection, old: Connection?, passwordChanged: Bool) {
        guard let old else {
            if c.autoConnect { connect(c) } else { reconcile() }
            return
        }

        // Share selection alone can be applied live; anything about server or login needs a remount.
        var comparable = old
        comparable.shares = c.shares
        comparable.mountAllShares = c.mountAllShares
        comparable.includeHiddenShares = c.includeHiddenShares
        comparable.excludedShares = c.excludedShares
        comparable.autoConnect = c.autoConnect
        comparable.color = c.color
        let remountNeeded = comparable != c || passwordChanged

        guard remountNeeded else {
            pruneMounts(of: c, mounted: MountTable.mountPoints())
            // Not connect(): that is a login of its own and would reconnect a profile the user
            // disconnected. The reconcile mounts newly selected shares (the backoff was reset).
            reconcile()
            return
        }

        // A connect still running with the old settings is now outdated.
        bumpGeneration(c.id)
        discovered[c.id] = nil
        discoveredAt[c.id] = nil
        denied[c.id] = nil
        timeoutStrikes[c.id] = nil
        unmount(mountsInside(old, mounted: MountTable.mountPoints())) { [weak self] _ in
            guard let self, let current = connections.first(where: { $0.id == c.id }) else { return }
            if old.mountFolderName != current.mountFolderName {
                removeFinderEntry(old)
                prepareFinderEntry(current, addToSidebar: true)
            }
            if current.autoConnect, !paused.contains(current.id), !authBlocked.contains(current.id) {
                connect(current)
            } else {
                reconcile()
            }
        }
    }

    func delete(_ c: Connection) {
        disconnect(c) { [weak self] in
            guard let self else { return }
            let id = c.id
            Task { await Blocking.run { Keychain.delete(for: id) } }
            setPasswordStored(false, for: c.id)
            connections.removeAll { $0.id == c.id }
            removeFinderEntry(c)
            setStatus(nil, for: c.id)
            discovered[c.id] = nil
            discoveredAt[c.id] = nil
            denied[c.id] = nil
            timeoutStrikes[c.id] = nil
            serverDown.remove(c.id)
            paused.remove(c.id)
            authBlocked.remove(c.id)
            rejected.remove(c.id)
            vanished[c.id] = nil
            pendingConnect.remove(c.id)
            generation[c.id] = nil
            store.save(connections)
        }
    }

    /// Unique by folder name, not just by display name: "A/B" and "A - B" would share a folder,
    /// and the two profiles would then unmount each other's shares forever.
    private func uniqueName(_ name: String, excluding id: UUID) -> String {
        let base = name.isEmpty ? "Server" : name
        let taken = Set(connections.filter { $0.id != id }.map { $0.mountFolderName.lowercased() })
        var candidate = base
        var n = 2
        while taken.contains(Connection.folderName(candidate).lowercased()) {
            candidate = "\(base) \(n)"
            n += 1
        }
        return candidate
    }

    // MARK: - Overview

    var mountedShareCount: Int {
        connections.reduce(0) { $0 + mountsInside($1, mounted: mountedPaths).count }
    }

    var menuBarSymbol: String {
        let states = connections.map { status(of: $0) }
        if states.contains(where: \.isProblem) { return "externaldrive.badge.exclamationmark" }
        if !states.isEmpty, states.allSatisfy({ $0 == .connected }) { return "externaldrive.badge.checkmark" }
        return "externaldrive.connected.to.line.below"
    }
}
