import Foundation
import XCTest
import RackoonCore
@testable import RackoonSSHSystem

final class KnownHostsFileTests: XCTestCase {
    private let ed = "AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB"
    private let ed2 = "AAAAC3NzaC1lZDI1NTE5AAAAIAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIC"

    func testParseReadsKeysAndSkipsCommentsAndMarkers() {
        let output = """
        # Host homelab found: line 3
        homelab ssh-ed25519 \(ed)
        |1|abc=|def= ssh-ed25519 \(ed2) comment here
        @cert-authority *.lan ssh-ed25519 \(ed)
        broken-line
        """
        XCTAssertEqual(KnownHostsFile.parse(output, host: "homelab", port: 22), [
            ConfigHostKey(host: "homelab", port: 22, type: "ssh-ed25519", key: ed),
            ConfigHostKey(host: "homelab", port: 22, type: "ssh-ed25519", key: ed2),
        ])
    }

    func testLinesNameNonStandardPortsInBrackets() {
        XCTAssertEqual(KnownHostsFile.lines([ConfigHostKey(host: "a.lan", port: 22, type: "ssh-ed25519", key: ed),
                                             ConfigHostKey(host: "b.lan", port: 2222, type: "ssh-ed25519", key: ed)]),
                       "a.lan ssh-ed25519 \(ed)\n[b.lan]:2222 ssh-ed25519 \(ed)\n")
    }

    /// A pattern or list in the host would trust the key for other hosts too; such keys are never written.
    func testPatternsAreNeverWritten() {
        for host in ["*", "a.lan,b.lan", "!a.lan", "a b", "|1|x"] {
            XCTAssertNil(KnownHostsFile.lines([ConfigHostKey(host: host, port: 22, type: "ssh-ed25519", key: ed)]), host)
        }
        XCTAssertNil(KnownHostsFile.lines([ConfigHostKey(host: "a.lan", port: 22, type: "ssh ed25519", key: ed)]))
    }

    /// Appends, then reads back through the real ssh-keygen -F (which also finds hashed entries).
    func testAppendThenReadBackThroughSSHKeygen() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw XCTSkip("no ssh-keygen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rk-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = KnownHostsFile(path: dir.appendingPathComponent("known_hosts").path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // An existing hashed entry, as Debian's HashKnownHosts writes them.
        try "|1|AAAAAAAAAAAAAAAAAAAAAAAAAAA=|AAAAAAAAAAAAAAAAAAAAAAAAAAA= ssh-ed25519 \(ed2)".write(toFile: file.path, atomically: true, encoding: .utf8)
        try file.append([ConfigHostKey(host: "a.lan", port: 22, type: "ssh-ed25519", key: ed),
                         ConfigHostKey(host: "b.lan", port: 2222, type: "ssh-ed25519", key: ed2)])
        let a = await file.keys(host: "a.lan", port: 22)
        XCTAssertEqual(a, [ConfigHostKey(host: "a.lan", port: 22, type: "ssh-ed25519", key: ed)])
        let b = await file.keys(host: "b.lan", port: 2222)
        XCTAssertEqual(b, [ConfigHostKey(host: "b.lan", port: 2222, type: "ssh-ed25519", key: ed2)])
        let none = await file.keys(host: "b.lan", port: 22)
        XCTAssertEqual(none, [])
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(try String(contentsOfFile: file.path, encoding: .utf8).hasPrefix("|1|"), "the existing entry is kept")
    }
}
