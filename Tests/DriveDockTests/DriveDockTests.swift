import Foundation
import Testing
@testable import DriveDock

// MARK: - Share list (smbutil view)

@Suite("Share list parsing")
struct ShareListTests {
    /// smbutil pads the share column to 48 bytes, like printf("%-48s").
    static func line(_ name: String, _ type: String, _ comment: String = "") -> String {
        let padding = max(1, 48 - name.utf8.count)
        return name + String(repeating: " ", count: padding) + type.padding(toLength: 8, withPad: " ", startingAt: 0) + comment
    }

    static let listing = ([
        "Share                                           Type    Comments",
        "-------------------------------",
        line("EDV", "Disk", "IT department"),
        line("USB Disk", "Disk"),
        line("Backup Device", "Disk", "Nightly backups"),
        line("Share", "Disk", "Common share"),
        line("Zusatztätigkeiten", "Disk"),
        line("EMAS – 14001", "Disk", "Passwords: see vault"),
        line("Printer HP", "Printer"),
        line("IPC$", "Pipe", "Remote IPC"),
        "A_really_long_share_name_that_exceeds_the_column_width Disk    overflow",
        line("C$", "Disk", "Default share"),
    ]).joined(separator: "\n")

    /// Names longer than the column push the type to the right; neither a word that merely
    /// starts like a type nor a space at the column boundary may drop the share.
    @Test func longNamesKeepTheirShare() {
        let prefixWord = "Backup of the Diskstation in the basement, second floor"
        let spaceAtColumn = String(repeating: "x", count: 47) + " archive"
        let listing = [Self.listing,
                       Self.line(prefixWord, "Disk", "overflow"),
                       Self.line(spaceAtColumn, "Disk")].joined(separator: "\n")
        let names = ShareBrowser.parse(listing).map(\.name)
        #expect(names.contains(prefixWord))
        #expect(names.contains(spaceAtColumn))
    }

    @Test func namesWithSpacesUmlautsAndTypeWords() {
        let names = ShareBrowser.parse(Self.listing).map(\.name)
        #expect(names.contains("USB Disk"))
        #expect(names.contains("Backup Device"))
        #expect(names.contains("Share"))
        #expect(names.contains("Zusatztätigkeiten"))
        #expect(names.contains("EMAS – 14001"))
        #expect(names.contains("A_really_long_share_name_that_exceeds_the_column_width"))
    }

    @Test func onlyDisksAndHiddenLast() {
        let shares = ShareBrowser.parse(Self.listing)
        #expect(!shares.map(\.name).contains("Printer HP"))
        #expect(!shares.map(\.name).contains("IPC$"))
        #expect(shares.last?.name == "C$")
        #expect(shares.last?.isHidden == true)
    }

    @Test func comments() {
        let shares = ShareBrowser.parse(Self.listing)
        #expect(shares.first { $0.name == "EDV" }?.comment == "IT department")
        #expect(shares.first { $0.name == "EMAS – 14001" }?.comment == "Passwords: see vault")
    }

    @Test func noHeaderNoShares() {
        #expect(ShareBrowser.parse("smbutil: server rejected the connection: Authentication error").isEmpty)
    }
}

// MARK: - Model

@Suite("Connection model")
struct ConnectionTests {
    @Test func folderNamesStayInsideTheMountRoot() {
        #expect(Connection.folderName("..") == "")
        #expect(Connection.folderName(".hidden") == "hidden")
        #expect(Connection.folderName("A/B") == "A - B")
        #expect(Connection.folderName("A:B") == "A-B")
        #expect(Connection.folderName("  /Data/  ") == "Data")
    }

    @Test func emptyNameFallsBackToID() {
        let c = Connection(name: "..", host: "h", shares: [], username: "u")
        #expect(c.mountFolderName == c.id.uuidString)
    }

    @Test func decodesFilesFromOlderVersions() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF","name":"Old","host":"srv","share":"Data","username":"anna"}]"#
        let decoded = try JSONDecoder().decode([Connection].self, from: Data(json.utf8))
        #expect(decoded[0].shares == ["Data"])
        #expect(decoded[0].authMode == .password)
        #expect(decoded[0].autoConnect)
        #expect(decoded[0].color == .blue)
    }

    @Test func roundTrip() throws {
        var c = Connection(name: "NAS", kind: .webdavs, host: "cloud.example.com", shares: ["remote.php/dav"], username: "anna")
        c.alternateHosts = ["10.0.0.2"]
        c.excludedShares = ["X"]
        let back = try JSONDecoder().decode(Connection.self, from: JSONEncoder().encode(c))
        #expect(back == c)
    }

    @Test func connectsByIPOnlyForShortDomainsWithPassword() {
        var c = Connection(name: "S", host: "fileserver", shares: ["A"], username: "anna")
        c.domain = "CORP"
        #expect(c.connectsByIP)
        c.domain = "corp.example.com"
        #expect(!c.connectsByIP)
        c.addressMode = .ipAddress
        #expect(c.connectsByIP)
        c.authMode = .kerberos
        #expect(!c.connectsByIP)
        c.kind = .webdavs
        #expect(!c.connectsByIP)
    }
}

// MARK: - URLs

@Suite("SMB URLs")
struct URLTests {
    @Test func domainUserAndEncodedShare() {
        var c = Connection(name: "S", host: "fileserver", shares: [], username: "an na@x")
        c.domain = "corp.example.com"   // by name
        #expect(Mounter.smbURL(for: c, host: "fileserver", share: "Projekte 2026/Zusatztätigkeiten")
                == "//corp.example.com;an%20na%40x@fileserver/Projekte%202026/Zusatzt%C3%A4tigkeiten")
    }

    @Test func shortDomainResolvesToIP() {
        var c = Connection(name: "S", host: "localhost", shares: [], username: "anna")
        c.domain = "CORP"
        #expect(Mounter.smbURL(for: c, host: "localhost", share: "EDV") == "//CORP;anna@127.0.0.1/EDV")
    }

    @Test func ipv6AndPort() {
        var c = Connection(name: "S", host: "fe80::1", shares: [], username: "anna")
        c.addressMode = .hostname
        c.port = 4450
        #expect(Mounter.smbURL(for: c, host: "fe80::1", share: "A") == "//anna@[fe80::1]:4450/A")
    }

    @Test func kerberosHasNoUser() {
        var c = Connection(name: "S", host: "fileserver.corp.example.com", shares: [], username: "anna")
        c.authMode = .kerberos
        #expect(Mounter.smbURL(for: c, host: c.host, share: nil) == "//fileserver.corp.example.com")
    }
}

// MARK: - Mount table

@Suite("Mount table")
struct MountTableTests {
    @Test func containsTheRootVolume() {
        #expect(MountTable.mountPoints().contains("/"))
    }

    @Test func pathComparisonWithoutFileSystemAccess() {
        let mounted: Set<String> = ["/Users/x/Network Drives/Server/Data", "/private/tmp/m"]
        #expect(MountTable.isMounted(URL(fileURLWithPath: "/Users/x/Network Drives/Server/Data"), in: mounted))
        #expect(MountTable.isMounted(URL(fileURLWithPath: "/tmp/m"), in: mounted))
        #expect(!MountTable.isMounted(URL(fileURLWithPath: "/Users/x/Network Drives/Server"), in: mounted))
    }

    /// getmntinfo() crashed when read from several threads while mounts changed (0.5.0).
    @Test func readingFromManyThreadsAtOnce() {
        let expected = MountTable.mountPoints()
        let mismatches = LockedValue(0)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            for _ in 0..<500 where !MountTable.mountPoints().isSuperset(of: ["/"]) {
                mismatches.modify { $0 += 1 }
            }
        }
        #expect(mismatches.get() == 0)
        #expect(!expected.isEmpty)
    }
}

// MARK: - Command line tools

@Suite("ToolRunner")
struct ToolRunnerTests {
    @Test func output() {
        let r = ToolRunner.run("/bin/echo", ["hello"], timeout: 5)
        #expect(r.status == 0)
        #expect(r.output == "hello\n")
    }

    @Test func hardTimeout() {
        let start = Date()
        let r = ToolRunner.run("/bin/sleep", ["30"], timeout: 1)
        #expect(r.timedOut)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func childKeepingThePipeOpenDoesNotHang() {
        let start = Date()
        let r = ToolRunner.run("/bin/sh", ["-c", "sleep 30 & echo hi"], timeout: 10)
        #expect(r.output == "hi\n")
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func largeOutput() {
        let r = ToolRunner.run("/bin/sh", ["-c", "head -c 1000000 /dev/zero | tr '\\\\0' a"], timeout: 10)
        #expect(r.output.count == 1_000_000)
    }

    @Test func answersThePasswordPromptOnce() {
        let script = "printf 'Password for srv: '; read pw; echo \"got $pw\"; echo 'Passwords: comment'"
        let r = ToolRunner.runWithPassword("/bin/sh", ["-c", script], password: "secret", timeout: 10)
        #expect(r.status == 0)
        #expect(!r.passwordRejected)
        #expect(r.output.contains("got secret"))
    }

    /// A share list longer than expect's default buffer (2000 bytes) must arrive complete.
    @Test func longOutputAfterThePasswordIsComplete() {
        let script = "printf 'Password for srv: '; read pw; echo 'Share  Type'; "
            + "i=0; while [ $i -lt 200 ]; do echo \"Share$i                                 Disk\"; i=$((i+1)); done; echo END"
        let r = ToolRunner.runWithPassword("/bin/sh", ["-c", script], password: "secret", timeout: 10)
        #expect(r.status == 0)
        #expect(r.output.contains("Share  Type"))
        #expect(r.output.contains("Share0 "))
        #expect(r.output.hasSuffix("END\n"))
    }

    @Test func secondPromptMeansRejected() {
        let script = "printf 'Password: '; read a; printf 'Password: '; read b"
        let r = ToolRunner.runWithPassword("/bin/sh", ["-c", script], password: "wrong", timeout: 10)
        #expect(r.passwordRejected)
    }
}

// MARK: - Store

@Suite("Connection store")
struct StoreTests {
    @Test func unreadableEntriesDontLoseTheOthers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drivedock-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("connections.json")
        let json = #"""
        [{"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF","name":"Good","host":"srv","shares":["A"],"username":"u"},
         {"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FE","name":"Future","host":"srv","shares":["A"],"username":"u","kind":"sftp"}]
        """#
        try Data(json.utf8).write(to: file)

        let loaded = ConnectionStore(fileURL: file).load()
        #expect(loaded.map(\.name) == ["Good"])
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("connections-") }
        #expect(backups.count == 1)
    }
}

// MARK: - Connection handling

@Suite("Connection handling")
struct ConnectionHandlingTests {
    @Test func busyAndUnstartableToolAreTransient() {
        let busy = Mounter.error(from: .init(status: 64, output: "mount_smbfs: mount error: //d;u@10.0.0.1/EDV: Resource busy\n", timedOut: false))
        #expect(busy.code == EBUSY)
        #expect(busy.isTransient)
        let unstartable = Mounter.error(from: .init(status: 126, output: "could not start mount_smbfs: no more ptys\n", timedOut: false))
        #expect(unstartable.code == EAGAIN)
        #expect(unstartable.isTransient)
        #expect(unstartable.localizedDescription == "could not start mount_smbfs: no more ptys")
        let timeout = Mounter.error(from: .init(status: 124, output: "", timedOut: true))
        #expect(!timeout.isTransient)
    }

    /// A share that times out only now and then must not end up as "no access".
    @Test func onlyRepeatedTimeoutsMeanNoAccess() {
        var strikes: [String: Int] = [:]
        var never: [String] = []
        for _ in 0..<2 {
            (strikes, never) = ConnectionManager.countTimeouts(strikes, timedOut: ["C$", "Data"], mounted: ["Public"], limit: 3)
            #expect(never.isEmpty)
        }
        // "Data" mounts this time, "C$" times out a third time.
        (strikes, never) = ConnectionManager.countTimeouts(strikes, timedOut: ["C$"], mounted: ["Public", "Data"], limit: 3)
        #expect(never == ["C$"])
        #expect(strikes["Data"] == nil)
        // Nothing mounted: the server as a whole is slow, no strike.
        (strikes, never) = ConnectionManager.countTimeouts([:], timedOut: ["Data"], mounted: [], limit: 1)
        #expect(never.isEmpty && strikes.isEmpty)
    }

    @Test func failuresWithTheSameErrorAreGrouped() {
        let timeout = "Server not responding (timeout)"
        let summary = ConnectionManager.summarize(
            ["A", "B", "C", "D", "E"].map { ($0, timeout) } + [("F", "Access denied")])
        #expect(summary == "A, B, C +2: \(timeout); F: Access denied")
        #expect(ConnectionManager.summarize([]) == "")
        #expect(ConnectionManager.summarize([("", "Login failed")]) == "Login failed")
    }

    @Test func firstReachableWaitsOnlyForEarlierAddresses() {
        #expect(Reachability.decision([nil, true]) == .pending)
        #expect(Reachability.decision([false, true]) == .host(1))
        #expect(Reachability.decision([true, nil]) == .host(0))
        #expect(Reachability.decision([false, false]) == .none)
        #expect(Reachability.decision([]) == .none)
    }

    @Test func reachabilityAgainstALocalPort() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        try #require(bound && listen(listener, 4) == 0)
        let port = Int(UInt16(bigEndian: address.sin_port))

        let start = Date()
        #expect(await Reachability.firstReachable(hosts: ["127.0.0.1", "nothing-here.invalid"], port: port) == .host("127.0.0.1"))
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(await Reachability.firstReachable(hosts: ["nothing-here.invalid", "127.0.0.1"], port: port) == .host("127.0.0.1"))
    }
}

// MARK: - Retries

@Suite("Retry schedule")
struct RetryScheduleTests {
    let id = UUID()
    let start = Date(timeIntervalSinceReferenceDate: 0)

    /// Failed logins and mounts keep the long backoff: it protects accounts from lockout.
    @Test func failuresWaitLongerEachTime() {
        var retries = RetrySchedule()
        let delays = (0..<6).map { _ in retries.failed(id, firstDelay: 20, now: start) }
        #expect(delays == [20, 40, 80, 160, 300, 300])
        #expect(!retries.mayRetry(id, now: start + 299))
        #expect(retries.mayRetry(id, now: start + 300))
    }

    /// A server that stays away for long must not end up being checked only every 5 minutes.
    @Test func anUnreachableServerIsCheckedAtEveryTimerPass() {
        var retries = RetrySchedule()
        var now = start
        for _ in 0..<30 {
            retries.unreachable(id, now: now)
            #expect(!retries.mayRetry(id, now: now + 1))
            now += 15   // the shortest time to the next pass
            #expect(retries.mayRetry(id, now: now))
        }
        // The first failure after the outage starts at the beginning.
        #expect(retries.failed(id, firstDelay: 20, now: now) == 20)
    }

    @Test func anOutageKeepsTheBackoffOfEarlierFailures() {
        var retries = RetrySchedule()
        _ = retries.failed(id, firstDelay: 20, now: start)
        _ = retries.failed(id, firstDelay: 20, now: start)
        retries.unreachable(id, now: start)
        #expect(retries.mayRetry(id, now: start + 15))
        #expect(retries.failed(id, firstDelay: 20, now: start) == 80)
        #expect(!retries.mayRetry(id, now: start + 79))
    }

    @Test func successAndResetStartOver() {
        var retries = RetrySchedule()
        _ = retries.failed(id, firstDelay: 20, now: start)
        retries.succeeded(id)
        #expect(retries.mayRetry(id, now: start))
        #expect(retries.failed(id, firstDelay: 20, now: start) == 20)
        retries.reset()
        #expect(retries.mayRetry(id, now: start))
        #expect(retries.failed(id, firstDelay: 20, now: start) == 20)
    }
}

// MARK: - Network search

@Suite("Network search")
struct NetworkSearchTests {
    @Test func everyWordMustBeInTheName() {
        #expect(NetworkSearch.query(for: "klima  social") ==
            #"kMDItemFSName == "*klima*"cd && kMDItemFSName == "*social*"cd"#)
        #expect(NetworkSearch.query(for: "   ") == nil)
    }

    @Test func contentSearchMatchesNameOrText() {
        #expect(NetworkSearch.query(for: "bericht", content: true) ==
            #"(kMDItemFSName == "*bericht*"cd || kMDItemTextContent == "bericht*"cdw)"#)
    }

    @Test func wildcardsAndQuotesAreEscaped() {
        #expect(NetworkSearch.escape(#"a*b?"c\d"#) == #"a\*b\?\"c\\d"#)
    }

    @Test func dataVolumePathsBecomeVisiblePaths() {
        #expect(NetworkSearch.visiblePath("/System/Volumes/Data/Users/sven/Network Drives/x.png") == "/Users/sven/Network Drives/x.png")
        #expect(NetworkSearch.visiblePath("/Volumes/Marketing/x.png") == "/Volumes/Marketing/x.png")
    }

    @Test func hitsWithServerPathsGetTheirLocalPath() {
        let scopes = ["/Users/a/Drives/Server/Data", "/Users/a/Drives/Server/Projects"]
        let local = "/Users/a/Drives/Server/Data/Reports/a.txt"
        // Samba: starts with the share name, the result item knows the local path.
        #expect(NetworkSearch.localPath("/Data/Reports/a.txt", in: scopes) { "/System/Volumes/Data" + local } == local)
        // Already local: the item isn't asked.
        var asked = false
        #expect(NetworkSearch.localPath("/System/Volumes/Data" + local, in: scopes) { asked = true; return nil } == local)
        #expect(!asked)
        // No usable answer: unchanged, and never a path outside the searched shares.
        #expect(NetworkSearch.localPath("/Data/x", in: scopes) { nil } == "/Data/x")
        #expect(NetworkSearch.localPath("/Data/x", in: scopes) { "/Users/a/Drives/Server/Data2/x" } == "/Data/x")
    }

    @Test func serverSearchStatusFromMdutil() {
        #expect(NetworkSearch.parseServerSearch("/Users/a/M:\n\tServer search enabled.") == .available)
        #expect(NetworkSearch.parseServerSearch("/Users/a/M:\n\tIndexing and searching disabled.") == .unavailable)
        #expect(NetworkSearch.parseServerSearch("Error: unable to perform operation. (-403)") == .unknown)
    }

    @Test func locationAndWindowsPath() {
        var c = Connection(name: "Fileserver", host: "srvfs1.example.lu", shares: ["Marketing"], username: "sven")
        c.domain = "SDK"
        let scope = SearchScope(connection: c, share: "Marketing", mountPoint: URL(fileURLWithPath: "/Users/sven/Network Drives/Fileserver/Marketing"))
        let hit = NetworkSearch.Hit(
            url: URL(fileURLWithPath: "/Users/sven/Network Drives/Fileserver/Marketing/03 Logos/2024/logo.png"),
            name: "logo.png", modified: nil, size: nil, contentType: "public.png")
        #expect(scope.location(of: hit) == "Fileserver › Marketing › 03 Logos/2024")
        #expect(scope.windowsPath(of: hit) == #"\\srvfs1.example.lu\Marketing\03 Logos\2024\logo.png"#)
    }
}

// MARK: - Mount folder

@Suite("Mount folder outside the home folder")
struct MountLocationTests {
    /// A fake home folder and a fake /Users/Shared in a temporary folder – nothing outside it is touched.
    private func makeLocation() throws -> (location: MountLocation, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-location-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("home"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Shared"), withIntermediateDirectories: true)
        let location = MountLocation(visible: dir.appendingPathComponent("home/Netzlaufwerke", isDirectory: true),
                                     userFolder: dir.appendingPathComponent("Shared/DriveDock/tester", isDirectory: true))
        return (location, dir)
    }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        lstat(url.path, &info)
        return info.st_mode & 0o7777
    }

    @Test func pathsOnly() {
        let location = MountLocation.standard(visible: URL(fileURLWithPath: "/Users/a/Netzlaufwerke", isDirectory: true))
        #expect(location.real.path == "/Users/Shared/DriveDock/\(NSUserName())/Netzlaufwerke")
        #expect(location.sharedFolder.path == "/Users/Shared/DriveDock")
        let file = "/srvfs1 - Sven/Marketing/Links/Logo.tif"
        #expect(location.visiblePath(location.real.path + file) == "/Users/a/Netzlaufwerke" + file)
        #expect(location.visiblePath(location.real.path + "X/a") == location.real.path + "X/a")
        #expect(location.visiblePath("/Volumes/Marketing/a") == "/Volumes/Marketing/a")
    }

    @Test func firstLaunchCreatesFoldersAndLink() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(location.visibleState() == .missing)
        try location.prepare()
        try location.link()
        #expect(location.isLinked)
        #expect(mode(location.sharedFolder) == 0o1777)
        #expect(mode(location.userFolder) == 0o700)
        // Old paths resolve through the link.
        try FileManager.default.createDirectory(at: location.real.appendingPathComponent("Server/Share"), withIntermediateDirectories: true)
        #expect(FileManager.default.fileExists(atPath: location.visible.path + "/Server/Share"))
        // Again: nothing changes.
        try location.prepare()
        try location.link()
        #expect(location.isLinked)
    }

    @Test func wrongOrDeletedLinkIsRepaired() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        try location.prepare()
        try FileManager.default.createSymbolicLink(atPath: location.visible.path, withDestinationPath: dir.path)
        #expect(location.visibleState() == .link(dir.path))
        try location.link()
        #expect(location.isLinked)
        unlink(location.visible.path)
        try location.link()
        #expect(location.isLinked)
    }

    @Test func refusesALinkInPlaceOfTheUserFolder() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: location.sharedFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: location.userFolder.path, withDestinationPath: dir.path)
        #expect(throws: MountLocation.Problem.self) { try location.prepare() }
    }

    @Test func oldLayoutWithOnlyLeftoversBecomesTheLink() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let profile = location.visible.appendingPathComponent("srvfs1 - Sven", isDirectory: true)
        try fm.createDirectory(at: profile.appendingPathComponent("Marketing"), withIntermediateDirectories: true)
        try fm.createDirectory(at: profile.appendingPathComponent("EDV"), withIntermediateDirectories: true)
        try Data().write(to: profile.appendingPathComponent("Icon\r"))
        try Data().write(to: profile.appendingPathComponent("EDV/.DS_Store"))
        try Data().write(to: location.visible.appendingPathComponent(".DS_Store"))
        #expect(location.visibleState() == .folder)
        #expect(MountLocation.foreignItems(in: location.visible).isEmpty)

        try location.prepare()
        try location.replaceOldFolder()
        #expect(location.isLinked)
        #expect(!fm.fileExists(atPath: location.real.appendingPathComponent("srvfs1 - Sven/EDV").path))
    }

    @Test func filesOfTheUserStopTheMove() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let share = location.visible.appendingPathComponent("srvfs1 - Sven/Marketing", isDirectory: true)
        try fm.createDirectory(at: share, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: share.appendingPathComponent("Draft.indd"))
        try Data("x".utf8).write(to: location.visible.appendingPathComponent("notes.txt"))
        #expect(MountLocation.foreignItems(in: location.visible) == ["notes.txt", "srvfs1 - Sven/Marketing/Draft.indd"])

        try location.prepare()
        #expect(throws: MountLocation.Problem.self) { try location.replaceOldFolder() }
        #expect(location.visibleState() == .folder)
        #expect(fm.fileExists(atPath: share.appendingPathComponent("Draft.indd").path))
        #expect(fm.fileExists(atPath: location.visible.appendingPathComponent("notes.txt").path))
    }

    /// Checked before disconnecting: what lies in a mounted share is on the server, not the user's.
    @Test func mountedSharesAreNotForeign() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        let share = location.visible.appendingPathComponent("srvfs1 - Sven/Marketing", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: share.appendingPathComponent("Draft.indd"))
        #expect(MountLocation.foreignItems(in: location.visible, mounted: [share.path]).isEmpty)
        #expect(MountLocation.foreignItems(in: location.visible) == ["srvfs1 - Sven/Marketing/Draft.indd"])
    }

    /// A link the user wrote relative to the home folder still leads to the real folder.
    @Test func relativeLinkCountsAsCorrect() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        try location.prepare()
        let relative = "../" + location.real.path.dropFirst(dir.path.count + 1)
        #expect(symlink(relative, location.visible.path) == 0)
        #expect(location.isLinked)
        try location.link()
        #expect(location.visibleState() == .link(relative))
    }

    /// A link through another path to the same folder (like /System/Volumes/Data/Users/…) counts too.
    @Test func linkThroughOtherPathCountsAsCorrect() throws {
        let (location, dir) = try makeLocation()
        defer { try? FileManager.default.removeItem(at: dir) }
        try location.prepare()
        let alias = dir.appendingPathComponent("alias")
        #expect(symlink(dir.path, alias.path) == 0)
        let target = alias.path + location.real.path.dropFirst(dir.path.count)
        #expect(symlink(target, location.visible.path) == 0)
        #expect(location.isLinked)
        try location.link()
        #expect(location.visibleState() == .link(target))
    }

    /// getfsstat lists where a share really is mounted; the link path never shows up there.
    @Test func mountTableComparesRealPaths() {
        let location = MountLocation.standard(visible: URL(fileURLWithPath: "/Users/a/Netzlaufwerke", isDirectory: true))
        let real = location.real.appendingPathComponent("srvfs1 - Sven/Marketing", isDirectory: true)
        let table: Set<String> = [real.path]
        #expect(MountTable.isMounted(real, in: table))
        #expect(!MountTable.isMounted(URL(fileURLWithPath: "/Users/a/Netzlaufwerke/srvfs1 - Sven/Marketing"), in: table))
    }
}

@Suite("Pasted server addresses")
struct PastedAddressTests {
    @Test func domainTypedIntoTheUserField() {
        func split(_ user: String, domain: String = "", kind: ServiceKind = .smb) -> [String] {
            var c = Connection(name: "x", host: "files.example.com", shares: [], username: user)
            c.domain = domain
            c.kind = kind
            let r = c.splittingDomain()
            return [r.domain, r.username]
        }
        #expect(split(#"CORP\anna"#) == ["CORP", "anna"])
        #expect(split("anna@corp.example.com") == ["", "anna@corp.example.com"])
        #expect(split(#"CORP\anna"#, domain: "OTHER") == ["OTHER", #"CORP\anna"#])
        #expect(split(#"CORP\anna"#, kind: .webdav) == ["", #"CORP\anna"#])
        #expect(split(#"\anna"#) == ["", #"\anna"#])
        #expect(split(#"CORP\"#) == ["", #"CORP\"#])
    }

    @Test func finderAddressWithUserPortAndShare() {
        let a = Connection.parseAddress("smb://CORP;anna@files.example.com:4450/Projects/2024")
        #expect(a == Connection.PastedAddress(kind: .smb, host: "files.example.com", port: 4450,
                                              username: "anna", domain: "CORP", path: "Projects/2024"))
    }

    @Test func windowsPathAndPercentEncoding() {
        #expect(Connection.parseAddress(#"\\fileserver\Data\Team"#)
                == Connection.PastedAddress(kind: .smb, host: "fileserver", path: "Data/Team"))
        #expect(Connection.parseAddress("smb://nas/My%20Share")?.path == "My Share")
    }

    @Test func webDAVAndPasswordIsDropped() {
        let a = Connection.parseAddress("https://bob:secret@cloud.example.com/remote.php/dav/")
        #expect(a?.kind == .webdavs)
        #expect(a?.username == "bob")
        #expect(a?.host == "cloud.example.com")
        #expect(a?.path == "remote.php/dav")
    }

    @Test func plainNamesAreLeftAlone() {
        #expect(Connection.parseAddress("fileserver.local") == nil)
        #expect(Connection.parseAddress("192.168.1.10") == nil)
        #expect(Connection.parseAddress("ftp://server") == nil)
        #expect(Connection.parseAddress("smb://") == nil)
    }
}

@Suite("Saving and switches")
@MainActor
struct SavingAndSwitchTests {
    @Test func onlyLoginFieldsCountAsLoginChange() {
        let a = Connection(name: "Files", host: "files", shares: ["Data"], username: "anna")
        var b = a
        b.color = .green
        b.shares = ["Other"]
        b.name = "Renamed"
        #expect(!b.loginDiffers(from: a))
        b.username = "bob"
        #expect(b.loginDiffers(from: a))
        var c = a
        c.alternateHosts = ["vpn.files"]
        #expect(c.loginDiffers(from: a))
    }

    /// A profile without automatic connect: the switch follows what is mounted, also when only
    /// some shares are (it must be able to disconnect them).
    @Test func manualProfileSwitchFollowsMounts() {
        var manual = Connection(name: "Manual", host: "files", shares: ["A", "B"], username: "anna")
        manual.autoConnect = false
        var idle = Connection(name: "Idle", host: "files", shares: ["A"], username: "anna")
        idle.autoConnect = false
        let auto = Connection(name: "Auto", host: "files", shares: ["A"], username: "anna")
        let manager = ConnectionManager(demo: [manual, idle, auto],
                                        status: [manual.id: .partial(mounted: 1, total: 2, detail: "")],
                                        discovered: [:], denied: [:], mountedShares: [manual.id: ["A"]])
        #expect(manager.isKeptConnected(manual))
        #expect(!manager.isKeptConnected(idle))
        #expect(manager.isKeptConnected(auto))
    }
}
