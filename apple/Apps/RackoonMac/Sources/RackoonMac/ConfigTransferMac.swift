import AppKit
import RackoonAppleCrypto
import RackoonCore
import RackoonSSHSystem

/// Config transfer on the Mac (docs/config-transfer.md, stage C2): what this Mac's stores hold as a `rackoon-config`
/// document, and an import's planned result written back into them. The format, the merge rules and the crypto live in
/// Core (`ConfigTransfer`, `ConfigStores`) and `RackoonAppleCrypto`; this file only knows where the Mac keeps things.
@MainActor
enum MacConfig {
    static let crypto: ConfigCrypto = AppleConfigCrypto()
    static let platform = "mac"

    /// Where private keys that arrive in an encrypted file are written (never over an existing file).
    static var keysFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/rackoon", isDirectory: true)
    }

    /// A plain backup is saved here before Replace everything changes anything.
    static var backupsFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rackoon/backups", isDirectory: true)
    }

    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }

    static func suggestedFileName(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let host = (Host.current().localizedName ?? "Mac").replacingOccurrences(of: "[^A-Za-z0-9-]+", with: "-", options: .regularExpression)
        return "Rackoon-\(host)-\(f.string(from: date)).rackoon"
    }

    // MARK: - What the Mac holds

    /// The catalog's Mac preferences (spec/config-transfer.json), each with the value in use (its default when unset).
    static func preferences() -> [String: JSONValue] {
        let d = UserDefaults.standard
        return [
            "theme": .string(AppearanceStore.shared.selectionID),
            "highlightOutput": .bool(AppearanceStore.shared.highlightOutput),
            "readOnly": .bool(SafetyStore.shared.readOnly),
            "dockerUnlockMinutes": .int(DockerElevation.shared.lasting.rawValue),
            "alertNotifications": .bool(d.object(forKey: AlertNotifier.enabledKey) as? Bool ?? true),
            "servicesShowHidden": .bool(d.bool(forKey: "servicesShowHidden")),
            "dashboardDockerShowAll": .bool(d.bool(forKey: "dashboardDockerShowAll")),
            "vulnerabilityLookupAll": .bool(VulnerabilityLookupSettings.shared.all),
        ]
    }

    static func flatStores() -> ConfigStores.Flat {
        ConfigStores.Flat(icons: AppIconStore.shared.choices.overrides, services: ServiceVisibilityStore.shared.rules.overrides,
                          lookup: VulnerabilityLookupSettings.shared.servers, muted: AlertMonitor.shared.mutedIDs)
    }

    /// What `ssh -G` says each server connects to (after ~/.ssh/config). Demo servers are made up: nothing is run.
    static func resolveAll(_ servers: [Server]) async -> [String: SSHResolved] {
        guard !Demo.isOn else { return [:] }
        return await withTaskGroup(of: (String, SSHResolved?).self) { group in
            for server in servers { group.addTask { (server.id, await OpenSSHTransport.resolve(server)) } }
            var out: [String: SSHResolved] = [:]
            for await (id, resolved) in group { if let resolved { out[id] = resolved } }
            return out
        }
    }

    static func signIn(_ server: Server) -> ConfigSignIn {
        guard let file = server.identityFile else { return ConfigSignIn(method: "system") }
        return ConfigSignIn(method: "key", keyName: URL(fileURLWithPath: file).lastPathComponent)
    }

    struct Export {
        var document: ConfigDocument
        /// Things the user should know about what was (not) included.
        var notes: [String] = []
    }

    /// This Mac's configuration as a document. `includeKeyFiles` adds the private key file each server names (only for
    /// an encrypted file; the caller decides).
    static func snapshot(servers: [Server], includeKeyFiles: Bool) async -> Export {
        var doc = ConfigDocument()
        doc.exportedAt = ISO8601DateFormatter().string(from: Date())
        doc.sourcePlatform = platform
        doc.sourceApp = appVersion
        var notes: [String] = []

        let resolved = await resolveAll(servers)
        doc.servers = servers.map { s in
            ConfigServer(s, resolved: resolved[s.id].map { ResolvedAddress(host: $0.hostname, user: $0.user, port: $0.port) })
        }
        let knownHosts = KnownHostsFile()
        for s in doc.servers {
            let host = s.resolved?.host ?? s.host, port = s.resolved?.port ?? s.port ?? 22
            for key in await knownHosts.keys(host: host, port: port) where !doc.hostKeys.contains(key) { doc.hostKeys.append(key) }
        }
        doc.signIn = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, signIn($0)) })
        doc.preferences = preferences()
        doc.serverSettings = ConfigStores.settings(flatStores(), servers: servers.map(\.id))
        for id in AppIconStore.shared.customIcons {
            if let png = AppIconStore.shared.customPNG(id) { doc.customIcons[String(id.dropFirst("custom:".count))] = png.base64EncodedString() }
        }

        if includeKeyFiles {
            for s in servers {
                guard let file = s.identityFile else { continue }
                let path = NSString(string: file).expandingTildeInPath
                guard let text = try? String(contentsOfFile: path, encoding: .utf8), text.contains("PRIVATE KEY") else {
                    notes.append("\(s.name): \(file) could not be read as a private key, so it was left out.")
                    continue
                }
                doc.secrets[s.id] = ConfigSecret(privateKey: text, keyName: URL(fileURLWithPath: path).lastPathComponent)
            }
            if !servers.contains(where: { $0.identityFile != nil }) {
                notes.append("No server names a key file: they sign in with ssh-agent or ~/.ssh/config, which stay on this Mac.")
            }
        }
        // What this Mac writes, it must be able to read: a server address ssh accepts may still be one the format refuses.
        if (try? ConfigTransfer.readDocument(ConfigTransfer.documentJSON(doc), secrets: true)) == nil {
            notes.append("Some of this configuration could not be written in the shared format.")
        }
        return Export(document: doc, notes: notes)
    }

    // MARK: - Importing

    enum Source: Equatable {
        case plainFile, encryptedFile, qr

        /// Host keys from a plain file are not trusted unless the user ticks the box: anyone could have edited it.
        var trustsHostKeysByDefault: Bool { self != .plainFile }
    }

    struct Pending {
        let incoming: ConfigDocument
        let local: ConfigDocument
        let plan: ConfigImportPlan
        let source: Source
        let name: String
    }

    /// This Mac's side of the comparison: its servers, settings and preferences, and the keys it trusts for every address
    /// the document has a key for.
    static func prepare(_ incoming: ConfigDocument, source: Source, name: String, servers: [Server]) async -> Pending {
        var local = ConfigDocument()
        // With what each one resolves to, so a phone's server matches this Mac's ~/.ssh/config alias for it.
        let resolved = await resolveAll(servers)
        local.servers = servers.map { s in
            ConfigServer(s, resolved: resolved[s.id].map { ResolvedAddress(host: $0.hostname, user: $0.user, port: $0.port) })
        }
        local.signIn = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, signIn($0)) })
        local.preferences = preferences()
        local.serverSettings = ConfigStores.settings(flatStores(), servers: servers.map(\.id))
        let knownHosts = KnownHostsFile()
        var seen = Set<String>()
        for key in incoming.hostKeys where seen.insert("\(key.host.lowercased()):\(key.port)").inserted {
            local.hostKeys += await knownHosts.keys(host: key.host, port: key.port)
        }
        let plan = ConfigTransfer.planImport(local: local, incoming: incoming, platform: platform)
        return Pending(incoming: incoming, local: local, plan: plan, source: source, name: name)
    }

    struct Outcome {
        var removed: [Server] = []
        var changed: [Server] = []
        var notes: [String] = []
        var backup: URL?
    }

    /// Writes the import into this Mac. Replace everything saves a plain backup first and stops if it can't. Nothing on
    /// any server changes.
    static func apply(_ pending: Pending, choices: ConfigImportChoices, model: AppModel) async throws -> Outcome {
        var outcome = Outcome()
        if choices.replace {
            let backup = await snapshot(servers: model.servers, includeKeyFiles: false)
            try FileManager.default.createDirectory(at: backupsFolder, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd-HHmmss"
            let url = backupsFolder.appendingPathComponent("Rackoon-before-import-\(f.string(from: Date())).rackoon")
            try ConfigTransfer.plainFile(backup.document).write(to: url, options: .atomic)
            outcome.backup = url
        }
        let result = ConfigTransfer.applyImport(local: pending.local, incoming: pending.incoming, plan: pending.plan,
                                                choices: choices, platform: platform)
        var servers = result.servers.map(\.server)

        // Keys that came in the file become key files the servers point at; the Mac has no use for passwords.
        var passwords = 0
        for (id, secret) in result.secrets.sorted(by: { $0.key < $1.key }) {
            guard let i = servers.firstIndex(where: { $0.id == id }) else { continue }
            if let key = secret.privateKey, !key.isEmpty {
                let path = try writeKey(key, name: secret.keyName ?? servers[i].name)
                servers[i].identityFile = path
                if !(secret.passphrase ?? "").isEmpty {
                    outcome.notes.append("The key for \(servers[i].name) has a passphrase. Add it to ssh-agent once: ssh-add --apple-use-keychain \(path)")
                }
            } else if !(secret.password ?? "").isEmpty {
                passwords += 1
            }
        }
        if passwords > 0 {
            outcome.notes.append("\(passwords) saved password\(passwords == 1 ? " was" : "s were") not used: the Mac signs in with keys, ssh-agent and ~/.ssh/config.")
        }

        if choices.trustHostKeys {
            let added = pending.plan.hostKeys.filter { $0.status == .add }.map(\.key)
            if Demo.isOn { if !added.isEmpty { outcome.notes.append("Demo mode: host keys were not written to known_hosts.") } }
            else { try KnownHostsFile().append(added) }
        }

        (outcome.removed, outcome.changed) = model.importServers(servers)

        let owners = Set(servers.map(\.id)).union([ConfigTransfer.everywhere])
        let flat = ConfigStores.apply(result.serverSettings, owners: owners, to: flatStores())
        AppIconStore.shared.replaceChoices(flat.icons)
        ServiceVisibilityStore.shared.replaceRules(flat.services)
        VulnerabilityLookupSettings.shared.replaceServers(flat.lookup)
        AlertMonitor.shared.setMuted(flat.muted)
        for (hex, base64) in result.customIcons {
            if let png = Data(base64Encoded: base64) { AppIconStore.shared.addCustom(hex: hex, png: png) }
        }
        outcome.notes += applyPreferences(result.preferences)
        return outcome
    }

    /// Sets each preference that differs from what is in use. Read-only is only ever turned on (the plan already made it
    /// `local OR incoming`). Settings of other platforms are not in the Mac's catalog and are ignored.
    static func applyPreferences(_ prefs: [String: JSONValue]) -> [String] {
        var notes: [String] = []
        let current = preferences()
        for (id, value) in prefs where current[id] != nil && current[id] != value {
            switch (id, value) {
            case ("theme", .string(let theme)):
                AppearanceStore.shared.select(theme)
                if AppearanceStore.shared.selectionID != theme { notes.append("The theme \(theme) isn't available here, so the current one was kept.") }
            case ("highlightOutput", .bool(let on)): AppearanceStore.shared.setHighlight(on)
            case ("readOnly", .bool(true)): SafetyStore.shared.setReadOnly(true)
            case ("dockerUnlockMinutes", .int(let minutes)):
                if let lasting = ElevationWindow.Lasting(rawValue: minutes) { DockerElevation.shared.lasting = lasting }
            case ("alertNotifications", .bool(let on)): UserDefaults.standard.set(on, forKey: AlertNotifier.enabledKey)
            case ("servicesShowHidden", .bool(let on)): UserDefaults.standard.set(on, forKey: "servicesShowHidden")
            case ("dashboardDockerShowAll", .bool(let on)): UserDefaults.standard.set(on, forKey: "dashboardDockerShowAll")
            case ("vulnerabilityLookupAll", .bool(let on)): VulnerabilityLookupSettings.shared.setAll(on)
            default: break
            }
        }
        return notes
    }

    /// Writes a private key to ~/.ssh/rackoon (folder 700, file 600) and returns its path, as `~/…` there. The same key
    /// already there is reused; another file of that name is never overwritten.
    static func writeKey(_ text: String, name: String, in folder: URL = keysFolder) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let shown = folder.standardizedFileURL == keysFolder.standardizedFileURL ? "~/.ssh/rackoon" : folder.path
        let base = name.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        let stem = base.isEmpty ? "key" : String(base.prefix(60))
        var body = text
        if !body.hasSuffix("\n") { body += "\n" }
        for n in 1...100 {
            let fileName = n == 1 ? stem : "\(stem)-\(n)"
            let url = folder.appendingPathComponent(fileName)
            if let existing = try? String(contentsOf: url, encoding: .utf8) {
                if existing == body { return "\(shown)/\(fileName)" }
                continue
            }
            guard fm.createFile(atPath: url.path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return "\(shown)/\(fileName)"
        }
        throw CocoaError(.fileWriteFileExists)
    }

    // MARK: - Reading what the user picked

    /// A file's document, or the passphrase it needs (`ConfigTransferError` code `needsPassphrase`).
    static func read(_ data: Data, passphrase: String?) async throws -> (ConfigDocument, Source) {
        let encrypted = ConfigTransfer.isEncrypted(data)
        let doc = try await Task.detached(priority: .userInitiated) {
            try ConfigTransfer.readFile(data, passphrase: passphrase, crypto: AppleConfigCrypto())
        }.value
        return (doc, encrypted ? .encryptedFile : .plainFile)
    }
}
