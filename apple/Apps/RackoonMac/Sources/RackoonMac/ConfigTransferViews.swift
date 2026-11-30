import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import RackoonAppleCrypto
import RackoonCore
import SwiftUI
import UniformTypeIdentifiers

// File > Export Configuration…, Import Configuration… and Show Configuration as QR Code… (docs/config-transfer.md, C2).

extension UTType {
    /// `.rackoon`: a plain or encrypted rackoon-config document (JSON either way).
    static let rackoonConfig = UTType(filenameExtension: "rackoon", conformingTo: .json) ?? .json
}

/// The catalog's preferences in the user's words, for the import preview.
enum ConfigPreferenceTitles {
    static let titles: [String: String] = [
        "theme": "Theme", "highlightOutput": "Highlight terminal output", "readOnly": "Read-only",
        "startReadOnly": "Start in Read-only", "autoReadOnly": "Read-only turns itself back on",
        "dockerUnlockMinutes": "How long Docker stays unlocked", "alertNotifications": "Alert notifications",
        "terminalFontSize": "Terminal font size", "servicesShowHidden": "Show hidden services",
        "filesShowHidden": "Show hidden files", "dashboardDockerShowAll": "Dashboard: show servers without Docker",
        "vulnerabilityLookupAll": "Vulnerability lookup for every server",
    ]
    static func title(_ id: String) -> String { titles[id] ?? id }
}

private struct SheetHeader: View {
    let icon: String
    let title: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Theme.accent)
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.textPrimary)
        }
    }
}

private struct Caption: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
    }
}

private struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(Theme.textMuted)
    }
}

private extension View {
    func configSheetFrame(width: CGFloat = 520) -> some View {
        padding(22)
            .frame(width: width)
            .background(Theme.background)
            .tint(Theme.accent)
            .preferredColorScheme(AppearanceStore.shared.fixedColorScheme)
    }
}

// MARK: - Export

struct ExportConfigSheet: View {
    let servers: [Server]
    let close: () -> Void
    @State private var encrypt = false
    @State private var includeKeys = false
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?
    @State private var saved: URL?
    @State private var notes: [String] = []

    private var passphraseProblem: String? {
        guard encrypt else { return nil }
        if let p = ConfigTransfer.passphraseProblem(passphrase) { return p }
        return passphrase == confirm ? nil : "The two passphrases are different."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: "square.and.arrow.up", title: "Export Configuration")
            Text("Saves your \(servers.count) server\(servers.count == 1 ? "" : "s"), their trusted host keys, your preferences and each server's settings (icons, hidden services, muted alerts, vulnerability lookups) to a .rackoon file. Import it on another Mac, an iPhone or Android, or keep it as a backup. Saved sudo passwords are never included.")
                .font(.system(size: 13)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let saved {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Saved \(saved.lastPathComponent)", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.ok)
                    ForEach(notes, id: \.self) { Caption(text: $0) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }.handCursor()
                }
            } else {
                options
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger)
            }
            HStack(spacing: 10) {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                if saved == nil {
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction).buttonStyle(.bordered).handCursor()
                    Button("Save…", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .handCursor().disabled(working || passphraseProblem != nil)
                } else {
                    Button("Done", action: close).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).handCursor()
                }
            }
            .controlSize(.large).padding(.top, 4)
        }
        .configSheetFrame()
    }

    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Encrypt with a passphrase", isOn: $encrypt).toggleStyle(.checkbox)
            if encrypt {
                SecureField("Passphrase", text: $passphrase).textContentType(.newPassword).textFieldStyle(.roundedBorder)
                SecureField("Passphrase again", text: $confirm).textContentType(.newPassword).textFieldStyle(.roundedBorder)
                Caption(text: "At least \(ConfigTransfer.minPassphrase) characters. It is needed to import the file and can't be recovered.")
                Toggle("Include the private key files your servers use", isOn: $includeKeys).toggleStyle(.checkbox)
                Caption(text: "So an iPhone or Android device can sign in with the same keys. Only ever inside an encrypted file. Keys held only in ssh-agent stay on this Mac.")
            } else {
                Caption(text: "A plain file can be read by anyone who has it: it holds server addresses and host keys, but no passwords or keys.")
            }
        }
    }

    private func save() {
        guard passphraseProblem == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.rackoonConfig]
        panel.nameFieldStringValue = MacConfig.suggestedFileName()
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        working = true
        problem = nil
        let encrypt = encrypt, passphrase = passphrase, includeKeys = encrypt && includeKeys
        Task {
            defer { working = false }
            let export = await MacConfig.snapshot(servers: servers, includeKeyFiles: includeKeys)
            do {
                let doc = export.document
                let data = try await Task.detached(priority: .userInitiated) {
                    encrypt ? try ConfigTransfer.encryptedFile(doc, passphrase: passphrase, crypto: AppleConfigCrypto())
                            : try ConfigTransfer.plainFile(doc)
                }.value
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                notes = export.notes
                saved = url
            } catch {
                problem = "Could not save the file: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Import

/// One import, from the file the user picked to what changed.
@MainActor @Observable
final class ConfigImportFlow: Identifiable {
    enum Stage {
        case passphrase(problem: String?)
        case working(String)
        case preview(MacConfig.Pending)
        case done(MacConfig.Outcome)
        case failed(String)
    }

    let id = UUID()
    let name: String
    private(set) var stage: Stage = .working("Reading the file…")
    @ObservationIgnored private let data: Data
    @ObservationIgnored private let servers: () -> [Server]

    init(url: URL, servers: @escaping () -> [Server]) {
        name = url.lastPathComponent
        self.servers = servers
        data = (try? Data(contentsOf: url)) ?? Data()
        if ConfigTransfer.isEncrypted(data) { stage = .passphrase(problem: nil) } else { read(passphrase: nil) }
    }

    func read(passphrase: String?) {
        stage = .working(passphrase == nil ? "Reading the file…" : "Unlocking the file…")
        Task {
            do {
                let (doc, source) = try await MacConfig.read(data, passphrase: passphrase)
                stage = .working("Comparing with this Mac…")
                stage = .preview(await MacConfig.prepare(doc, source: source, name: name, servers: servers()))
            } catch let e as ConfigTransferError where e.code == "wrongPassphrase" {
                stage = .passphrase(problem: e.message)
            } catch {
                stage = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
        }
    }

    func apply(_ pending: MacConfig.Pending, choices: ConfigImportChoices, model: AppModel, then: @escaping (MacConfig.Outcome) -> Void) {
        stage = .working("Importing…")
        Task {
            do {
                let outcome = try await MacConfig.apply(pending, choices: choices, model: model)
                then(outcome)
                stage = .done(outcome)
            } catch {
                stage = .failed("Nothing was imported: \(error.localizedDescription)")
            }
        }
    }
}

struct ImportConfigSheet: View {
    let flow: ConfigImportFlow
    let model: AppModel
    let imported: (MacConfig.Outcome) -> Void
    let close: () -> Void
    @State private var passphrase = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: "square.and.arrow.down", title: "Import Configuration")
            switch flow.stage {
            case .passphrase(let problem):
                Text("\(flow.name) is encrypted. Enter the passphrase it was exported with.")
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                SecureField("Passphrase", text: $passphrase).textContentType(.password).textFieldStyle(.roundedBorder)
                    .onSubmit(unlock)
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger) }
                buttons(primary: "Unlock", enabled: !passphrase.isEmpty, action: unlock)
            case .working(let what):
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text(what).foregroundStyle(Theme.textSecondary) }
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                buttons(primary: nil, enabled: false) {}
            case .preview(let pending):
                ImportPreview(pending: pending, close: close) { choices in
                    flow.apply(pending, choices: choices, model: model, then: imported)
                }
            case .done(let outcome):
                done(outcome)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                buttons(primary: nil, enabled: false) {}
            }
        }
        .configSheetFrame(width: 620)
    }

    private func unlock() {
        guard !passphrase.isEmpty else { return }
        let typed = passphrase
        passphrase = ""
        flow.read(passphrase: typed)
    }

    @ViewBuilder private func done(_ outcome: MacConfig.Outcome) -> some View {
        Label("Imported.", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.ok)
        if let backup = outcome.backup {
            HStack {
                Caption(text: "The configuration that was here is saved as \(backup.lastPathComponent).")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([backup]) }.controlSize(.small).handCursor()
            }
        }
        ForEach(outcome.notes, id: \.self) { Caption(text: $0) }
        HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).handCursor() }
            .controlSize(.large)
    }

    private func buttons(primary: String?, enabled: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Spacer()
            Button(primary == nil ? "Close" : "Cancel", action: close).keyboardShortcut(.cancelAction).buttonStyle(.bordered).handCursor()
            if let primary {
                Button(primary, action: action).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).handCursor().disabled(!enabled)
            }
        }
        .controlSize(.large).padding(.top, 4)
    }
}

/// What an import will do, with the user's choices: Merge or Replace everything, Update or Keep mine per matched server,
/// the file's preferences or this Mac's, and whether to trust the new host keys.
private struct ImportPreview: View {
    let pending: MacConfig.Pending
    let close: () -> Void
    let run: (ConfigImportChoices) -> Void
    @State private var replace = false
    @State private var keep: Set<String> = []
    @State private var applyPreferences = true
    @State private var trustHostKeys: Bool

    init(pending: MacConfig.Pending, close: @escaping () -> Void, run: @escaping (ConfigImportChoices) -> Void) {
        self.pending = pending
        self.close = close
        self.run = run
        _trustHostKeys = State(initialValue: pending.source.trustsHostKeysByDefault)
    }

    private var plan: ConfigImportPlan { pending.plan }
    /// The changed preferences this Mac has (another platform's own settings, like Android's font size, are not applied here).
    private var macPreferences: [String] { plan.preferences.filter { pending.local.preferences[$0] != nil } }
    private var localNames: [String: String] { Dictionary(uniqueKeysWithValues: pending.local.servers.map { ($0.id, $0.name) }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(origin).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
            Picker("", selection: $replace) {
                Text("Merge with this Mac").tag(false)
                Text("Replace everything").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            Caption(text: replace
                ? "This Mac's servers, settings and preferences become the file's. A plain backup of what is here is saved first. Trusted host keys are never removed."
                : "New servers are added. Servers this Mac already has are updated unless you keep yours. Nothing on any server changes.")
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    serversSection
                    if !plan.hostKeys.isEmpty { hostKeysSection }
                    if !macPreferences.isEmpty || plan.readOnlyTurnsOn { preferencesSection }
                    if !plan.secrets.isEmpty { secretsSection }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 380)
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).buttonStyle(.bordered).handCursor()
                Button(replace ? "Replace Everything" : "Import") {
                    run(ConfigImportChoices(replace: replace, keep: keep, applyPreferences: replace || applyPreferences, trustHostKeys: trustHostKeys))
                }
                .buttonStyle(.borderedProminent).tint(replace ? Theme.danger : Theme.accent).handCursor()
            }
            .controlSize(.large).padding(.top, 4)
        }
    }

    private var origin: String {
        let doc = pending.incoming
        let from = doc.sourcePlatform.map { ["mac": "a Mac", "ios": "an iPhone", "android": "an Android device", "web": "Rackoon for the web"][$0] ?? $0 }
        let when = doc.exportedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
            .map { $0.formatted(date: .abbreviated, time: .shortened) }
        return [pending.name, from.map { "from \($0)" }, when.map { "exported \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var serversSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Servers")
            if plan.servers.isEmpty { Caption(text: "The file has no servers.") }
            ForEach(plan.servers, id: \.incoming.id) { p in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: icon(p.kind)).foregroundStyle(p.kind == .new ? Theme.ok : p.kind == .change ? Theme.warn : Theme.textMuted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.incoming.name).foregroundStyle(Theme.textPrimary)
                        Caption(text: detail(p))
                    }
                    Spacer()
                    if p.kind != .new, !replace {
                        Picker("", selection: Binding(get: { !keep.contains(p.incoming.id) },
                                                      set: { if $0 { keep.remove(p.incoming.id) } else { keep.insert(p.incoming.id) } })) {
                            Text("Update").tag(true)
                            Text("Keep mine").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 170).controlSize(.small)
                    }
                }
            }
            if replace, !plan.removed.isEmpty {
                Label("Removed from this Mac: " + plan.removed.compactMap { localNames[$0] }.joined(separator: ", "), systemImage: "minus.circle")
                    .font(.system(size: 12)).foregroundStyle(Theme.danger)
            }
        }
    }

    private func icon(_ kind: ConfigServerPlan.Kind) -> String {
        switch kind {
        case .new: "plus.circle.fill"
        case .change: "pencil.circle.fill"
        case .identical: "equal.circle"
        }
    }

    private func detail(_ p: ConfigServerPlan) -> String {
        let address = [p.incoming.user.map { "\($0)@" } ?? "", p.incoming.host, p.incoming.port.map { ":\($0)" } ?? ""].joined()
        switch p.kind {
        case .new: return "\(address) · new"
        case .identical: return "\(address) · same as \(localNames[p.localID ?? ""] ?? "yours")"
        case .change:
            let fields = p.changes.map { ["name": "name", "host": "host", "user": "user", "port": "port", "sshConfigAlias": "ssh config link", "identityFile": "key file"][$0] ?? $0 }
            return "\(address) · changes \(fields.joined(separator: ", ")) of \(localNames[p.localID ?? ""] ?? "yours")"
        }
    }

    @ViewBuilder private var hostKeysSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Host keys")
            ForEach(Array(plan.hostKeys.enumerated()), id: \.offset) { _, k in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: keyIcon(k.status)).foregroundStyle(k.status == .blocked ? Theme.danger : k.status == .add ? Theme.ok : Theme.textMuted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(KnownHostsFileName.name(k.key)) · \(k.key.type)").foregroundStyle(Theme.textPrimary)
                        Text(ConfigTransfer.fingerprint(k.key.key, crypto: MacConfig.crypto) ?? "")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        if k.status == .blocked, let trusted = k.trusted {
                            Caption(text: "Differs from the key this Mac trusts (\(ConfigTransfer.fingerprint(trusted.key, crypto: MacConfig.crypto) ?? "")), so it is not imported. Find out why before trusting it.")
                        }
                    }
                    Spacer()
                    Text(keyStatus(k.status)).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                }
            }
            if plan.hostKeys.contains(where: { $0.status == .add }) {
                Toggle("Trust the new host keys (written to ~/.ssh/known_hosts)", isOn: $trustHostKeys).toggleStyle(.checkbox)
                if pending.source == .plainFile {
                    Caption(text: "This file isn't encrypted, so anyone could have edited it. Tick this only if you made it yourself and kept it safe; otherwise each server's key is checked on first connect, as usual.")
                }
            }
        }
    }

    private func keyIcon(_ s: ConfigHostKeyPlan.Status) -> String {
        switch s {
        case .add: "key.fill"
        case .trusted: "checkmark.seal"
        case .blocked: "exclamationmark.octagon.fill"
        case .skipped: "minus.circle"
        }
    }

    private func keyStatus(_ s: ConfigHostKeyPlan.Status) -> String {
        switch s {
        case .add: "new"
        case .trusted: "already trusted"
        case .blocked: "blocked"
        case .skipped: "not needed"
        }
    }

    @ViewBuilder private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Preferences")
            if !replace {
                Toggle("Use the file's preferences", isOn: $applyPreferences).toggleStyle(.checkbox)
            }
            Caption(text: "Different here: " + macPreferences.map(ConfigPreferenceTitles.title).joined(separator: ", ") + ".")
            if plan.readOnlyTurnsOn, replace || applyPreferences {
                Label("Read-only will turn on. An import never turns it off.", systemImage: "lock.fill")
                    .font(.system(size: 12)).foregroundStyle(Theme.warn)
            }
        }
    }

    @ViewBuilder private var secretsSection: some View {
        let secrets = plan.secrets.compactMap { pending.incoming.secrets[$0] }
        let keys = secrets.filter { !($0.privateKey ?? "").isEmpty }.count
        let passwords = secrets.count - keys
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Keys and passwords")
            if keys > 0 { Caption(text: "\(keys) private key\(keys == 1 ? "" : "s") will be saved in ~/.ssh/rackoon (readable only by you) for the servers that use \(keys == 1 ? "it" : "them").") }
            if passwords > 0 { Caption(text: "\(passwords) password\(passwords == 1 ? "" : "s") can't be used on the Mac, which signs in with keys, ssh-agent and ~/.ssh/config.") }
        }
    }
}

/// How a host key's address reads in the preview (known_hosts style).
private enum KnownHostsFileName {
    static func name(_ k: ConfigHostKey) -> String { k.port == 22 ? k.host : "[\(k.host)]:\(k.port)" }
}

// MARK: - QR

/// The configuration as QR codes shown in turn, for a phone to scan, with the unlock code beside them. No secrets and
/// no custom icons go in (spec/config-transfer.md).
struct ConfigQRSheet: View {
    let servers: [Server]
    let close: () -> Void
    @State private var code: String?
    @State private var images: [CGImage] = []
    @State private var index = 0
    @State private var paused = false
    @State private var problem: String?
    private let tick = Timer.publish(every: 0.9, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: "qrcode", title: "Show Configuration as QR Code")
            Text("Scan these codes with Rackoon on your iPhone, then type the unlock code. Your servers, host keys, preferences and settings go across; passwords, keys and your own icons don't (use an encrypted file for those).")
                .font(.system(size: 13)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger)
            } else if let code, !images.isEmpty {
                HStack(alignment: .top, spacing: 22) {
                    Image(decorative: images[index % images.count], scale: 1).resizable().interpolation(.none)
                        .frame(width: 340, height: 340)
                        .padding(14)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 10) {
                        SectionTitle(text: "Unlock code")
                        Text(ConfigTransfer.formatUnlockCode(code)).font(.system(size: 26, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        Caption(text: "Type it on the phone once every code is scanned. It is made new each time this window opens.")
                        Divider().padding(.vertical, 4)
                        Text("Code \(index % images.count + 1) of \(images.count)").foregroundStyle(Theme.textSecondary)
                        HStack(spacing: 8) {
                            Button { step(-1) } label: { Image(systemName: "chevron.left") }.handCursor()
                            Button(paused ? "Play" : "Pause") { paused.toggle() }.handCursor()
                            Button { step(1) } label: { Image(systemName: "chevron.right") }.handCursor()
                        }
                        .disabled(images.count < 2)
                    }
                    .frame(width: 200, alignment: .leading)
                }
            } else {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Making the codes…").foregroundStyle(Theme.textSecondary) }
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
            HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).handCursor() }
                .controlSize(.large)
        }
        .configSheetFrame(width: 640)
        .task { await generate() }
        .onReceive(tick) { _ in if !paused, images.count > 1 { index = (index + 1) % images.count } }
    }

    private func step(_ by: Int) {
        paused = true
        index = (index + by + images.count) % images.count
    }

    private func generate() async {
        let export = await MacConfig.snapshot(servers: servers, includeKeyFiles: false)
        let doc = export.document
        do {
            let (code, parts) = try await Task.detached(priority: .userInitiated) {
                try ConfigTransfer.qrExport(doc, crypto: AppleConfigCrypto())
            }.value
            let rendered = parts.compactMap(QRImage.make)
            guard rendered.count == parts.count else { problem = "Could not draw the QR codes."; return }
            images = rendered
            self.code = code
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }
}

enum QRImage {
    /// One QR code, one module per pixel (drawn without smoothing). Medium error correction.
    static func make(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
