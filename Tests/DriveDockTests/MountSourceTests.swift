import Testing
@testable import DriveDock

@Suite struct MountSourceTests {
    private func profile(_ host: String = "files.example.com", _ user: String = "alice") -> Connection {
        Connection(name: "F", host: host, shares: [], username: user)
    }

    @Test func ownMounts() {
        #expect(MountSource.belongs("//alice@files.example.com:445/%C3%9Cbersicht%20B%C3%BCro", to: profile(), folder: "Übersicht Büro"))
        #expect(MountSource.belongs("//CORP;Alice@192.0.2.7/Daten/Sub%20%C3%96", to: profile(), folder: "Daten - Sub Ö"))
        #expect(MountSource.belongs("//alice@files.example.com/hidden%24", to: profile(), folder: "hidden$"))
        var dav = profile(); dav.kind = .webdav
        #expect(MountSource.belongs("http://files.example.com:8080/a%20b/", to: dav, folder: "a b"))
    }

    @Test func foreignMounts() {
        // Another account, another share on this folder, another server, another protocol.
        #expect(!MountSource.belongs("//bob@files.example.com/Daten", to: profile(), folder: "Daten"))
        #expect(!MountSource.belongs("//alice@files.example.com/Other", to: profile(), folder: "Daten"))
        #expect(!MountSource.belongs("//alice@nas.example.com/Daten", to: profile(), folder: "Daten"))
        #expect(!MountSource.belongs("//alice@192.0.2.8/Daten", to: profile("192.0.2.7"), folder: "Daten"))
        #expect(!MountSource.belongs("http://files.example.com/Daten", to: profile(), folder: "Daten"))
    }

    @Test func vanishedShares() {
        let gone = MountSource.vanished(["Daten", "Old/Sub", "Hidden"], before: ["daten", "Old"], now: ["Daten", "New"])
        #expect(gone == ["Old/Sub"])
    }
}
