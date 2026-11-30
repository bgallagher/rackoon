import Foundation
import RackoonCore
import RackoonSSHEmbedded
@testable import RackoonIOS
import XCTest

/// Config transfer on the iPhone (docs/config-transfer.md, C3): what this device exports, and an import written into
/// its stores. Two sandboxes stand for two devices; nothing touches the app's real settings, servers or Keychain.
@MainActor
final class ConfigTransferTests: XCTestCase {
    private let hostKey = HostKeyInfo(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEyGyUFkH3BGs3cx7DNxG9/1PKihMHs6TGgFyU01Qpz9")!

    private func key(_ name: String) throws -> String {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return try String(contentsOf: url.appendingPathComponent("android/ssh/src/test/resources/keys/\(name)"), encoding: .utf8)
    }

    private func draft(_ name: String, _ host: String, user: String = "", port: String = "") -> ServersModel.Draft {
        var d = ServersModel.Draft()
        d.name = name
        d.host = host
        d.user = user
        d.port = port
        return d
    }

    /// A device with three servers, a trusted key, every sign-in method and a few settings.
    private func source(_ sandbox: Sandbox) throws -> AppModel {
        let app = sandbox.app()
        app.servers.add(draft("web", "web.example.net", user: "andy"), id: "web")
        app.servers.add(draft("db", "10.0.0.5", user: "root", port: "2222"), id: "db")
        app.servers.add(draft("ts", "ts-box"), id: "ts")
        app.trust.knownHosts.trust(host: "web.example.net", port: 22, key: hostKey)
        try app.signIn.useKey(try key("t_ed25519_pass"), passphrase: "correct horse", for: "web")
        try app.signIn.usePassword("hunter2", for: "db")
        app.appearance.select("rackoon-light")
        app.appearance.setHighlight(false)
        sandbox.defaults.set(true, forKey: "filesShowHidden")
        app.vulnerabilityLookup.set(true, server: "db")
        app.visibility.replaceRules(["web|nginx.service": false, "*|cron.service": true])
        app.icons.replaceChoices(["web|blog": "wordpress"])
        app.alerts.setMuted(["db|services|x"])
        return app
    }

    private func roundTrip(_ data: Data, passphrase: String?, into app: AppModel) async throws -> PhoneConfig.Pending {
        let (doc, source) = try await PhoneConfig.read(data, passphrase: passphrase)
        return app.prepareImport(doc, source: source, name: "test.rackoon")
    }

    func testAnEncryptedFileMovesEverythingToAnotherDevice() async throws {
        let a = Sandbox(), b = Sandbox()
        let from = try source(a)
        let export = from.configSnapshot(includeSecrets: true)
        XCTAssertEqual(export.document.sourcePlatform, "ios")
        XCTAssertEqual(Set(export.document.secrets.keys), ["web", "db"], "Tailscale needs no secret")
        let data = try await PhoneConfig.fileData(export.document, passphrase: "a long passphrase")

        let to = b.app()
        let pending = try await roundTrip(data, passphrase: "a long passphrase", into: to)
        XCTAssertEqual(pending.source, .encryptedFile)
        XCTAssertTrue(pending.source.trustsHostKeysByDefault)
        XCTAssertEqual(pending.plan.servers.map(\.kind), [.new, .new, .new])
        XCTAssertEqual(pending.plan.hostKeys.map(\.status), [.add])

        let outcome = try to.applyImport(pending, choices: ConfigImportChoices())
        XCTAssertEqual(to.servers.servers.map(\.id), ["web", "db", "ts"])
        XCTAssertEqual(to.servers.server(id: "db")?.port, 2222)
        XCTAssertEqual(to.trust.knownHosts.lookup(host: "web.example.net", port: 22)?.publicKey, hostKey.blob.base64EncodedString())
        guard case .trusted = to.trust.state(for: to.servers.server(id: "web")!) else { return XCTFail("the key is trusted at once") }
        XCTAssertEqual(to.signIn.method(for: "web"), .key)
        guard case .privateKey(_, let passphrase) = to.signIn.auth(for: "web") else { return XCTFail("the key is in the Keychain") }
        XCTAssertEqual(passphrase, "correct horse")
        guard case .password("hunter2") = to.signIn.auth(for: "db") else { return XCTFail("the password is in the Keychain") }
        XCTAssertEqual(to.signIn.method(for: "ts"), .tailscale)
        XCTAssertEqual(to.appearance.selectionID, "rackoon-light")
        XCTAssertFalse(to.appearance.highlightOutput)
        XCTAssertTrue(b.defaults.bool(forKey: "filesShowHidden"))
        XCTAssertEqual(to.vulnerabilityLookup.servers, ["db"])
        XCTAssertEqual(to.visibility.rules.overrides, ["web|nginx.service": false, "*|cron.service": true])
        XCTAssertEqual(to.icons.choices.overrides, ["web|blog": "wordpress"])
        XCTAssertEqual(to.alerts.mutedIDs, ["db|services|x"])
        XCTAssertTrue(outcome.notes.isEmpty, "\(outcome.notes)")
    }

    func testAPlainFileHasNoSecretsAndAsksForThem() async throws {
        let a = Sandbox(), b = Sandbox()
        let from = try source(a)
        let data = try await PhoneConfig.fileData(from.configSnapshot(includeSecrets: false).document, passphrase: nil)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("hunter2"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("PRIVATE KEY"))

        let to = b.app()
        let pending = try await roundTrip(data, passphrase: nil, into: to)
        XCTAssertEqual(pending.source, .plainFile)
        XCTAssertFalse(pending.source.trustsHostKeysByDefault, "anyone could have edited a plain file")
        let outcome = try to.applyImport(pending, choices: ConfigImportChoices(trustHostKeys: false))
        XCTAssertNil(to.trust.knownHosts.lookup(host: "web.example.net", port: 22), "not trusted without the user's yes")
        XCTAssertEqual(to.signIn.method(for: "web"), .key)
        XCTAssertNil(to.signIn.auth(for: "web"), "the key is asked for")
        XCTAssertNil(to.signIn.auth(for: "db"), "the password is asked for")
        XCTAssertTrue(outcome.notes.contains { $0.contains("web, db still need a key or password") }, "\(outcome.notes)")
    }

    func testAWrongPassphraseIsAskedAgain() async throws {
        let from = try source(Sandbox())
        let data = try await PhoneConfig.fileData(from.configSnapshot(includeSecrets: true).document, passphrase: "a long passphrase")
        do {
            _ = try await PhoneConfig.read(data, passphrase: "not the passphrase")
            XCTFail("a wrong passphrase must not open the file")
        } catch let e as ConfigTransferError {
            XCTAssertEqual(e.code, "wrongPassphrase")
        }
    }

    func testMergeKeepsWhatTheUserChoseAndOnlyTurnsReadOnlyOn() async throws {
        let a = Sandbox(), b = Sandbox()
        let from = try source(a)
        from.safety.setReadOnly(false)
        let to = b.app()
        to.servers.add(draft("my web", "web.example.net", user: "andy"), id: "local-web")
        to.safety.setReadOnly(true)
        let data = try await PhoneConfig.fileData(from.configSnapshot(includeSecrets: false).document, passphrase: nil)
        let pending = try await roundTrip(data, passphrase: nil, into: to)
        let web = try XCTUnwrap(pending.plan.servers.first { $0.incoming.id == "web" })
        XCTAssertEqual(web.kind, .change)
        XCTAssertEqual(web.localID, "local-web", "matched by address")

        _ = try to.applyImport(pending, choices: ConfigImportChoices(keep: ["web"], trustHostKeys: false))
        XCTAssertEqual(to.servers.servers.map(\.id), ["local-web", "db", "ts"])
        XCTAssertEqual(to.servers.server(id: "local-web")?.name, "my web", "kept mine")
        XCTAssertTrue(to.safety.readOnly, "an import never turns Read-only off")
    }

    func testReplaceEverythingSavesABackupFirst() async throws {
        let a = Sandbox(), b = Sandbox()
        let from = try source(a)
        let to = b.app()
        to.servers.add(draft("old", "old.example.net"), id: "old")
        let data = try await PhoneConfig.fileData(from.configSnapshot(includeSecrets: false).document, passphrase: nil)
        let pending = try await roundTrip(data, passphrase: nil, into: to)
        XCTAssertEqual(pending.plan.removed, ["old"])

        let outcome = try to.applyImport(pending, choices: ConfigImportChoices(replace: true, trustHostKeys: false))
        XCTAssertEqual(outcome.removed, ["old"])
        XCTAssertEqual(to.servers.servers.map(\.id), ["web", "db", "ts"])
        let backup = try XCTUnwrap(outcome.backup)
        XCTAssertTrue(backup.path.hasPrefix(b.directory.path), "tests keep the backup in their own folder")
        let saved = try ConfigTransfer.readFile(Data(contentsOf: backup), crypto: PhoneConfig.crypto)
        XCTAssertEqual(saved.servers.map(\.id), ["old"])
    }

    func testAChangedHostKeyIsNeverImported() async throws {
        let a = Sandbox(), b = Sandbox()
        let from = try source(a)
        let to = b.app()
        let other = HostKeyInfo(keyType: "ssh-ed25519", blob: Data(repeating: 7, count: 51))
        to.trust.knownHosts.trust(host: "web.example.net", port: 22, key: other)
        let data = try await PhoneConfig.fileData(from.configSnapshot(includeSecrets: false).document, passphrase: "a long passphrase")
        let pending = try await roundTrip(data, passphrase: "a long passphrase", into: to)
        XCTAssertEqual(pending.plan.hostKeys.map(\.status), [.blocked])
        _ = try to.applyImport(pending, choices: ConfigImportChoices())
        XCTAssertEqual(to.trust.knownHosts.lookup(host: "web.example.net", port: 22)?.blob, other.blob, "the trusted key stays")
    }

    func testAKeyThisDeviceCannotReadIsExplainedAndAskedFor() async throws {
        let to = Sandbox().app()
        var doc = ConfigDocument()
        doc.servers = [ConfigServer(id: "s", name: "s", host: "s.example.net")]
        doc.signIn = ["s": ConfigSignIn(method: "key")]
        doc.secrets = ["s": ConfigSecret(privateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nnot a key\n-----END OPENSSH PRIVATE KEY-----\n")]
        let pending = to.prepareImport(doc, source: .encryptedFile, name: "x")
        let outcome = try to.applyImport(pending, choices: ConfigImportChoices())
        XCTAssertEqual(to.signIn.method(for: "s"), .key)
        XCTAssertNil(to.signIn.auth(for: "s"))
        XCTAssertTrue(outcome.notes.contains { $0.hasPrefix("s: the key could not be used here") }, "\(outcome.notes)")
    }

    func testAMacsServersArriveWithTheirRealAddress() throws {
        let to = Sandbox().app()
        var doc = ConfigDocument()
        doc.sourcePlatform = "mac"
        doc.servers = [ConfigServer(id: "m", name: "nas", host: "nas", sshConfigAlias: "nas", identityFile: "~/.ssh/id_ed25519",
                                    resolved: ResolvedAddress(host: "192.168.1.20", user: "admin", port: 2200))]
        doc.signIn = ["m": ConfigSignIn(method: "system")]
        let outcome = try to.applyImport(to.prepareImport(doc, source: .qr, name: "x"), choices: ConfigImportChoices())
        let s = try XCTUnwrap(to.servers.server(id: "m"))
        XCTAssertEqual([s.host, s.user, s.port.map(String.init)], ["192.168.1.20", "admin", "2200"])
        XCTAssertNil(s.sshConfigAlias)
        XCTAssertNil(s.identityFile)
        XCTAssertEqual(to.signIn.method(for: "m"), .tailscale, "a Mac's own ssh setup means nothing here")
        XCTAssertTrue(outcome.notes.isEmpty, "\(outcome.notes)")
    }

    func testTheDemoTransferScansAndUnlocks() async throws {
        let app = Sandbox().app(demo: true)
        var collector = QRCollector()
        let parts = DemoTransfer.parts
        XCTAssertGreaterThan(parts.count, 1, "several codes to collect")
        for part in parts.reversed() { try collector.add(part) }
        XCTAssertTrue(collector.isComplete)
        let doc = try await PhoneConfig.readQR(try collector.payload(), code: DemoTransfer.code)
        let pending = app.prepareImport(doc, source: .qr, name: "QR codes")
        XCTAssertEqual(pending.plan.servers.map(\.kind), [.change, .new])
        _ = try app.applyImport(pending, choices: ConfigImportChoices())
        XCTAssertEqual(app.servers.servers.map(\.name), ["homelab (rack)", "garage-nuc", "backup-nas"])
    }

    func testSuggestedFileName() {
        let date = ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z")!
        XCTAssertEqual(PhoneConfig.suggestedFileName(device: "iPhone", date: date), "Rackoon-iPhone-2026-11-30.rackoon")
        XCTAssertEqual(PhoneConfig.suggestedFileName(device: "iPad mini", date: date), "Rackoon-iPad-mini-2026-11-30.rackoon")
    }
}
