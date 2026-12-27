import Foundation
import Testing
@testable import DriveDock

@Suite struct ToolRunnerPasswordTests {
    /// A stand-in for mount_smbfs: asks for a password and prints the bytes it received.
    private func received(_ password: String) -> String {
        let tool = "printf 'Password for server: '; IFS= read -r p; printf '\\nbytes='; printf %s \"$p\" | /usr/bin/xxd -p"
        let result = ToolRunner.runWithPassword("/bin/sh", ["-c", tool], password: password, timeout: 15)
        return result.output.components(separatedBy: "bytes=").last?.filter { !$0.isWhitespace } ?? result.output
    }

    /// A server compares bytes: the password has to arrive exactly as it was entered.
    @Test(arguments: ["plain", "Grün-Äpfel-ß", "p@ss:w;rd/ #%&\"'$x\\[a]{b}", "€ 100 \u{1F511}", "  spaces  "])
    func passwordArrivesUnchanged(_ password: String) {
        #expect(received(password) == password.utf8.map { String(format: "%02x", $0) }.joined())
    }
}
