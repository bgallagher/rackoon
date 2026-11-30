import Foundation
import RackoonAppleCrypto
import RackoonCore
import RackoonSSHEmbedded

/// Config transfer on the iPhone (docs/config-transfer.md, stage C3): what this device's stores hold as a
/// `rackoon-config` document, and an import's planned result written back into them. The format, the merge rules and
/// the crypto are Core's (`ConfigTransfer`, `ConfigStores`) and `RackoonAppleCrypto`'s, shared with the Mac; this file
/// only knows where the iPhone keeps things.
enum PhoneConfig {
    static let platform = "ios"
    static let crypto: ConfigCrypto = AppleConfigCrypto()

    enum Source: Equatable {
        case plainFile, encryptedFile, qr

        /// Host keys from a plain file are not trusted unless the user turns it on: anyone could have edited it.
        var trustsHostKeysByDefault: Bool { self != .plainFile }
    }

    struct Export {
        var document: ConfigDocument
        /// Things the user should know about what was (not) included.
        var notes: [String] = []
    }

    struct Pending {
        let incoming: ConfigDocument
        let local: ConfigDocument
        let plan: ConfigImportPlan
        let source: Source
        let name: String
    }

    struct Outcome: Equatable {
        var removed: [String] = []
        var changed: [String] = []
        var notes: [String] = []
        var backup: URL?
    }

    static func suggestedFileName(device: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let name = device.replacingOccurrences(of: "[^A-Za-z0-9-]+", with: "-", options: .regularExpression)
        return "Rackoon-\(name.isEmpty ? "iPhone" : name)-\(f.string(from: date)).rackoon"
    }

    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }

    /// A file's document, or the passphrase it needs (`ConfigTransferError` code `needsPassphrase`, `wrongPassphrase`).
    static func read(_ data: Data, passphrase: String?) async throws -> (ConfigDocument, Source) {
        let encrypted = ConfigTransfer.isEncrypted(data)
        let doc = try await Task.detached(priority: .userInitiated) {
            try ConfigTransfer.readFile(data, passphrase: passphrase, crypto: AppleConfigCrypto())
        }.value
        return (doc, encrypted ? .encryptedFile : .plainFile)
    }

    /// The scanned codes' document, unlocked with the typed code (`wrongCode` when it doesn't open them).
    static func readQR(_ payload: Data, code: String) async throws -> ConfigDocument {
        try await Task.detached(priority: .userInitiated) {
            try ConfigTransfer.readQRPayload(payload, typedCode: code, crypto: AppleConfigCrypto())
        }.value
    }

    /// The bytes of a file to share: plain JSON, or encrypted with the passphrase.
    static func fileData(_ doc: ConfigDocument, passphrase: String?) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            if let passphrase { return try ConfigTransfer.encryptedFile(doc, passphrase: passphrase, crypto: AppleConfigCrypto()) }
            return try ConfigTransfer.plainFile(doc)
        }.value
    }
}

extension AppModel {
    // MARK: - What this device holds

    /// The catalog's iOS preferences (spec/config-transfer.json), each with the value in use (its default when unset).
    func configPreferences() -> [String: JSONValue] {
        [
            "theme": .string(appearance.selectionID),
            "highlightOutput": .bool(appearance.highlightOutput),
            "readOnly": .bool(safety.readOnly),
            "servicesShowHidden": .bool(defaults.bool(forKey: "servicesShowHidden")),
            "filesShowHidden": .bool(defaults.bool(forKey: "filesShowHidden")),
            "vulnerabilityLookupAll": .bool(vulnerabilityLookup.all),
        ]
    }

    func configFlatStores() -> ConfigStores.Flat {
        ConfigStores.Flat(icons: icons.choices.overrides, services: visibility.rules.overrides,
                          lookup: vulnerabilityLookup.servers, muted: alerts.mutedIDs)
    }

    /// The key this device trusts for an address, in the document's form.
    private func configHostKey(host: String, port: Int) -> ConfigHostKey? {
        guard let trusted = trust.knownHosts.lookup(host: host, port: port), ConfigTransfer.isKeyHost(host) else { return nil }
        return ConfigHostKey(host: host, port: port, type: trusted.keyType, key: trusted.publicKey)
    }

    private func configSignIn() -> [String: ConfigSignIn] {
        Dictionary(uniqueKeysWithValues: servers.servers.map { ($0.id, ConfigSignIn(method: signIn.method(for: $0.id).rawValue)) })
    }

    /// This device's configuration as a document. `includeSecrets` adds each server's key or password (only for an
    /// encrypted file; the caller decides).
    func configSnapshot(includeSecrets: Bool) -> PhoneConfig.Export {
        var doc = ConfigDocument()
        doc.exportedAt = ISO8601DateFormatter().string(from: Date())
        doc.sourcePlatform = PhoneConfig.platform
        doc.sourceApp = PhoneConfig.appVersion
        var notes: [String] = []
        let list = servers.servers
        doc.servers = list.map { ConfigServer($0) }
        for s in list {
            if let key = configHostKey(host: s.host, port: HostTrustModel.port(s)), !doc.hostKeys.contains(key) { doc.hostKeys.append(key) }
        }
        doc.signIn = configSignIn()
        doc.preferences = configPreferences()
        doc.serverSettings = ConfigStores.settings(configFlatStores(), servers: list.map(\.id))
        for id in icons.customIcons {
            if let png = icons.customPNG(id) { doc.customIcons[String(id.dropFirst("custom:".count))] = png.base64EncodedString() }
        }
        if includeSecrets {
            var missing: [String] = []
            for s in list where signIn.method(for: s.id) != .tailscale {
                if let secret = signIn.exportSecret(for: s.id) { doc.secrets[s.id] = secret } else { missing.append(s.name) }
            }
            if !missing.isEmpty {
                notes.append("No saved key or password for \(missing.joined(separator: ", ")), so none was included.")
            }
        }
        // What this device writes, it must be able to read.
        if (try? ConfigTransfer.readDocument(ConfigTransfer.documentJSON(doc), secrets: true)) == nil {
            notes.append("Some of this configuration could not be written in the shared format.")
        }
        return PhoneConfig.Export(document: doc, notes: notes)
    }

    // MARK: - Importing

    /// This device's side of the comparison: its servers, settings and preferences, and the keys it trusts for every
    /// address the document has a key for.
    func prepareImport(_ incoming: ConfigDocument, source: PhoneConfig.Source, name: String) -> PhoneConfig.Pending {
        var local = ConfigDocument()
        local.servers = servers.servers.map { ConfigServer($0) }
        local.signIn = configSignIn()
        local.preferences = configPreferences()
        local.serverSettings = ConfigStores.settings(configFlatStores(), servers: servers.servers.map(\.id))
        var seen = Set<String>()
        for key in incoming.hostKeys where seen.insert("\(key.host.lowercased()):\(key.port)").inserted {
            if let here = configHostKey(host: key.host, port: key.port) { local.hostKeys.append(here) }
        }
        let plan = ConfigTransfer.planImport(local: local, incoming: incoming, platform: PhoneConfig.platform)
        return PhoneConfig.Pending(incoming: incoming, local: local, plan: plan, source: source, name: name)
    }

    /// Where Replace everything saves what was here first: Documents/Backups (shown in the Files app under
    /// On My iPhone › Rackoon); a temporary folder in demo mode, the test's own folder in tests.
    var configBackupsFolder: URL {
        if isDemo { return FileManager.default.temporaryDirectory.appendingPathComponent("rackoon-demo-backups", isDirectory: true) }
        if !network { return dataDirectory.appendingPathComponent("backups", isDirectory: true) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Backups", isDirectory: true)
    }

    /// Writes the import into this device. Replace everything saves a plain backup first and stops if it can't. Nothing
    /// on any server changes.
    func applyImport(_ pending: PhoneConfig.Pending, choices: ConfigImportChoices) throws -> PhoneConfig.Outcome {
        var outcome = PhoneConfig.Outcome()
        if choices.replace {
            let backup = configSnapshot(includeSecrets: false)
            try FileManager.default.createDirectory(at: configBackupsFolder, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd-HHmmss"
            let url = configBackupsFolder.appendingPathComponent("Rackoon-before-import-\(f.string(from: Date())).rackoon")
            try ConfigTransfer.plainFile(backup.document).write(to: url, options: [.atomic, .completeFileProtection])
            outcome.backup = url
        }
        let result = ConfigTransfer.applyImport(local: pending.local, incoming: pending.incoming, plan: pending.plan,
                                                choices: choices, platform: PhoneConfig.platform)
        let list = result.servers.map(\.server)

        // Host keys first, so a server whose key arrived is trusted the moment it is listed.
        var touched = Set<String>()
        if choices.trustHostKeys {
            for key in pending.plan.hostKeys where key.status == .add {
                guard let blob = Data(base64Encoded: key.key.key) else { continue }
                trust.knownHosts.trust(host: key.key.host, port: key.key.port, key: HostKeyInfo(keyType: key.key.type, blob: blob))
                for s in list where s.host.lowercased() == key.key.host.lowercased() && HostTrustModel.port(s) == key.key.port {
                    touched.insert(s.id)
                }
            }
        }

        let (removed, changed) = importServers(list)
        outcome.removed = removed.map(\.name)
        outcome.changed = changed.map(\.name)

        // Sign-in: a key or password that came in the file goes to the Keychain; otherwise the method is kept and the
        // server asks for its secret.
        var needSecret: [String] = []
        for s in list {
            let secret = result.secrets[s.id]
            let wanted = result.signIn[s.id].flatMap { SignInMethod(rawValue: $0.method) }
            do {
                if let key = secret?.privateKey, !key.isEmpty {
                    try signIn.useKey(key, passphrase: secret?.passphrase, for: s.id)
                    touched.insert(s.id)
                } else if let password = secret?.password, !password.isEmpty {
                    try signIn.usePassword(password, for: s.id)
                    touched.insert(s.id)
                } else if let wanted, wanted != signIn.method(for: s.id) {
                    signIn.importMethod(wanted, for: s.id)
                    touched.insert(s.id)
                }
            } catch {
                outcome.notes.append("\(s.name): the key could not be used here (\(error.localizedDescription)). Choose one under Edit.")
                if let wanted { signIn.importMethod(wanted, for: s.id) }
            }
            if signIn.method(for: s.id) != .tailscale, !signIn.hasSecret(for: s.id) { needSecret.append(s.name) }
        }
        for id in touched { fleet.reset(id) }
        if !needSecret.isEmpty, !isDemo {   // demo servers never sign in
            outcome.notes.append("\(needSecret.joined(separator: ", ")) still need\(needSecret.count == 1 ? "s" : "") a key or password: open \(needSecret.count == 1 ? "it" : "each") and choose Edit.")
        }

        let owners = Set(list.map(\.id)).union([ConfigTransfer.everywhere])
        let flat = ConfigStores.apply(result.serverSettings, owners: owners, to: configFlatStores())
        icons.replaceChoices(flat.icons)
        visibility.replaceRules(flat.services)
        vulnerabilityLookup.replaceServers(flat.lookup)
        alerts.setMuted(flat.muted)
        var unreadable = 0
        for (hex, base64) in result.customIcons.sorted(by: { $0.key < $1.key }) where !icons.customIcons.contains("custom:" + hex) {
            guard let png = Data(base64Encoded: base64), icons.addCustom(hex: hex, png: png) else { unreadable += 1; continue }
        }
        if unreadable > 0 { outcome.notes.append("\(unreadable) icon image\(unreadable == 1 ? " was" : "s were") not readable and left out.") }
        let missingImages = Set(result.serverSettings.values.flatMap { $0.icons.values }.filter { $0.hasPrefix("custom:") && !icons.customIcons.contains($0) })
        if !missingImages.isEmpty {
            outcome.notes.append(pending.source == .qr
                ? "Icon images people chose don't travel in QR codes, so those apps show their automatic icon. A file carries them."
                : "\(missingImages.count) chosen icon image\(missingImages.count == 1 ? " is" : "s are") missing, so those apps show their automatic icon.")
        }
        if choices.replace || choices.applyPreferences {
            outcome.notes += applyConfigPreferences(result.preferences)
        }
        return outcome
    }

    /// Sets each preference that differs from what is in use. Read-only is only ever turned on (the plan already made
    /// it `local OR incoming`). Settings of other platforms are not in this app's catalog and are ignored.
    func applyConfigPreferences(_ prefs: [String: JSONValue]) -> [String] {
        var notes: [String] = []
        let current = configPreferences()
        for (id, value) in prefs.sorted(by: { $0.key < $1.key }) where current[id] != nil && current[id] != value {
            switch (id, value) {
            case ("theme", .string(let theme)):
                appearance.select(theme)
                if appearance.selectionID != theme { notes.append("The theme \(theme) isn't available here, so the current one was kept.") }
            case ("highlightOutput", .bool(let on)):
                appearance.setHighlight(on)
                terminals.setHighlight(on)
            case ("readOnly", .bool(true)): safety.setReadOnly(true)
            case ("servicesShowHidden", .bool(let on)): defaults.set(on, forKey: "servicesShowHidden")
            case ("filesShowHidden", .bool(let on)): defaults.set(on, forKey: "filesShowHidden")
            case ("vulnerabilityLookupAll", .bool(let on)): vulnerabilityLookup.setAll(on)
            default: break
            }
        }
        return notes
    }
}

/// A made-up transfer for demo mode, so the scanner can be tried (and UI-tested) on the simulator, which has no camera:
/// a new server and a renamed homelab, with a fixed unlock code shown on the scan screen.
enum DemoTransfer {
    static let code = "R4CC00NDEM"

    /// Made once: the key derivation is deliberately slow.
    static let parts: [String] = make()

    private static func make() -> [String] {
        var doc = ConfigDocument()
        doc.exportedAt = "2026-11-30T09:00:00Z"
        doc.sourcePlatform = "mac"
        doc.sourceApp = "demo"
        doc.servers = [
            ConfigServer(id: "demo-homelab", name: "homelab (rack)", host: "homelab.demo"),
            ConfigServer(id: "demo-nas", name: "backup-nas", host: "backup-nas.demo", user: "admin"),
        ]
        doc.signIn = ["demo-nas": ConfigSignIn(method: "password")]
        doc.preferences = ["highlightOutput": .bool(true)]
        // Small parts, so the scan has several codes to collect.
        guard let payload = try? ConfigTransfer.qrPayload(doc, code: code, crypto: PhoneConfig.crypto),
              let parts = try? ConfigTransfer.qrParts(payload, transferID: "DEM001", maxPartBytes: 120) else { return [] }
        return parts
    }
}
