@preconcurrency import AVFoundation
import RackoonCore
import SwiftUI
import UniformTypeIdentifiers

// Settings > Configuration: export to a file, import a file, scan the QR codes a Mac shows (docs/config-transfer.md, C3).

extension UTType {
    /// `.rackoon`: a plain or encrypted rackoon-config document (JSON either way); declared in Info.plist so Files and
    /// AirDrop open it with Rackoon.
    static let rackoonConfig = UTType(exportedAs: "com.bgallagher.rackoon.config", conformingTo: .json)
}

/// The catalog's preferences in the user's words, for the import preview (the Mac's wording).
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

// MARK: - Export

struct ExportConfigScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var encrypt = false
    @State private var includeSecrets = false
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?
    @State private var file: URL?
    @State private var notes: [String] = []

    private var passphraseProblem: String? {
        guard encrypt else { return nil }
        if let p = ConfigTransfer.passphraseProblem(passphrase) { return p }
        return passphrase == confirm ? nil : "The two passphrases are different."
    }

    var body: some View {
        let t = model.tokens
        let count = model.servers.servers.count
        NavigationStack {
            Form {
                Section {
                    Text("Your \(count) server\(count == 1 ? "" : "s"), their trusted host keys, your preferences and each server's settings (icons, hidden services, muted alerts, vulnerability lookups) as a .rackoon file. Import it on a Mac, another iPhone or Android, or keep it as a backup. Saved sudo passwords are never included.")
                        .font(.footnote).foregroundStyle(t.secondary)
                }
                .listRowBackground(t.card)
                if let file {
                    Section {
                        Label("\(file.lastPathComponent) is ready.", systemImage: "checkmark.circle.fill").foregroundStyle(t.ok)
                        ShareLink(item: file) { Label("Share or Save to Files…", systemImage: "square.and.arrow.up") }
                            .accessibilityIdentifier("configShare")
                        ForEach(notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(t.secondary) }
                    } footer: {
                        Text("AirDrop it to another device, or save it in Files. It is removed from this app's temporary folder when you close this screen.")
                    }
                    .listRowBackground(t.card)
                } else {
                    Section {
                        Toggle("Encrypt with a passphrase", isOn: $encrypt).accessibilityIdentifier("configEncrypt")
                        if encrypt {
                            SecureField("Passphrase", text: $passphrase).textContentType(.newPassword)
                            SecureField("Passphrase again", text: $confirm).textContentType(.newPassword)
                        }
                    } footer: {
                        Text(encrypt ? "At least \(ConfigTransfer.minPassphrase) characters. It is needed to import the file and can't be recovered."
                                     : "A plain file can be read by anyone who has it: it holds server addresses and host keys, but no passwords or keys.")
                    }
                    .listRowBackground(t.card)
                    if encrypt {
                        Section {
                            Toggle("Include passwords and keys", isOn: $includeSecrets)
                        } footer: {
                            Text("So another device can sign in the same way. Only ever inside an encrypted file.")
                        }
                        .listRowBackground(t.card)
                    }
                    Section {
                        Button {
                            create()
                        } label: {
                            HStack {
                                Text("Create File")
                                if working { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(working || passphraseProblem != nil)
                        .accessibilityIdentifier("configCreateFile")
                        if let shown = encrypt && !passphrase.isEmpty ? passphraseProblem : nil {
                            Text(shown).font(.footnote).foregroundStyle(t.warn)
                        }
                    }
                    .listRowBackground(t.card)
                }
                if let problem {
                    Text(problem).foregroundStyle(t.danger).listRowBackground(t.card)
                }
            }
            .themedList(t)
            .navigationTitle("Export Configuration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(file == nil ? "Cancel" : "Done") { dismiss() }.accessibilityIdentifier("exportClose") }
            .onDisappear { removeFile() }
        }
    }

    private func create() {
        guard passphraseProblem == nil else { return }
        working = true
        problem = nil
        let export = model.configSnapshot(includeSecrets: encrypt && includeSecrets)
        let secret = encrypt ? passphrase : nil
        let name = PhoneConfig.suggestedFileName(device: model.deviceName)
        Task {
            defer { working = false }
            do {
                let data = try await PhoneConfig.fileData(export.document, passphrase: secret)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("config-export-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent(name)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                notes = export.notes
                file = url
            } catch {
                problem = "Could not make the file: \(error.localizedDescription)"
            }
        }
    }

    private func removeFile() {
        guard let file else { return }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}

// MARK: - Import

/// One import, from the file or the scanned codes to what changed.
@MainActor @Observable
final class ConfigImportFlow: Identifiable {
    enum Stage {
        case passphrase(problem: String?)
        case unlockCode(problem: String?)
        case working(String)
        case preview(PhoneConfig.Pending)
        case done(PhoneConfig.Outcome)
        case failed(String)
    }

    let id = UUID()
    let name: String
    private(set) var stage: Stage = .working("Reading the file…")
    @ObservationIgnored private let data: Data
    @ObservationIgnored private let fromQR: Bool
    @ObservationIgnored private let model: AppModel

    /// A file's bytes.
    init(file data: Data, name: String, model: AppModel) {
        self.name = name
        self.data = data
        self.model = model
        fromQR = false
        if ConfigTransfer.isEncrypted(data) { stage = .passphrase(problem: nil) } else { read(passphrase: nil) }
    }

    /// Every scanned code's data, joined; the unlock code comes next.
    init(scanned payload: Data, model: AppModel) {
        name = "QR codes"
        data = payload
        self.model = model
        fromQR = true
        stage = .unlockCode(problem: nil)
    }

    /// Reads a file the user picked or opened (Files, AirDrop). Large files are refused before they are read.
    static func reading(_ url: URL, model: AppModel) -> ConfigImportFlow {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let data = size > 32 * 1024 * 1024 ? Data() : ((try? Data(contentsOf: url)) ?? Data())
        return ConfigImportFlow(file: data, name: url.lastPathComponent, model: model)
    }

    func read(passphrase: String?) {
        stage = .working(passphrase == nil ? "Reading the file…" : "Unlocking the file…")
        Task {
            do {
                let (doc, source) = try await PhoneConfig.read(data, passphrase: passphrase)
                stage = .preview(model.prepareImport(doc, source: source, name: name))
            } catch let e as ConfigTransferError where e.code == "wrongPassphrase" {
                stage = .passphrase(problem: e.message)
            } catch {
                stage = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
        }
    }

    func unlock(code: String) {
        guard let normal = ConfigTransfer.normalizeUnlockCode(code) else {
            stage = .unlockCode(problem: "The unlock code is 10 letters and digits, shown beside the QR codes.")
            return
        }
        stage = .working("Unlocking…")
        Task {
            do {
                let doc = try await PhoneConfig.readQR(data, code: normal)
                stage = .preview(model.prepareImport(doc, source: .qr, name: name))
            } catch let e as ConfigTransferError where e.code == "wrongCode" {
                stage = .unlockCode(problem: e.message)
            } catch {
                stage = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
        }
    }

    func apply(_ pending: PhoneConfig.Pending, choices: ConfigImportChoices) {
        stage = .working("Importing…")
        do {
            stage = .done(try model.applyImport(pending, choices: choices))
        } catch {
            stage = .failed("Nothing was imported: \(error.localizedDescription)")
        }
    }

    var isFromQR: Bool { fromQR }
}

/// A file import in its own sheet.
struct ImportConfigScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let flow: ConfigImportFlow

    var body: some View {
        NavigationStack {
            ImportConfigBody(flow: flow, close: { dismiss() })
                .navigationTitle("Import Configuration")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Every stage of an import: passphrase or unlock code, the preview with its choices, and what happened.
struct ImportConfigBody: View {
    @Environment(AppModel.self) private var model
    let flow: ConfigImportFlow
    let close: () -> Void
    @State private var secret = ""

    var body: some View {
        let t = model.tokens
        Group {
            switch flow.stage {
            case .passphrase(let problem):
                Form {
                    Section {
                        SecureField("Passphrase", text: $secret).textContentType(.password).onSubmit(unlockFile)
                            .accessibilityIdentifier("configPassphrase")
                        if let problem { Text(problem).foregroundStyle(t.danger) }
                    } footer: {
                        Text("\(flow.name) is encrypted. Enter the passphrase it was exported with.")
                    }
                    .listRowBackground(t.card)
                    Section { Button("Unlock", action: unlockFile).disabled(secret.isEmpty) }.listRowBackground(t.card)
                }
                .themedList(t)
                .toolbar { Button("Cancel", action: close) }
            case .unlockCode(let problem):
                Form {
                    Section {
                        TextField("XXXXX-XXXXX", text: $secret)
                            .font(.title3.monospaced())
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .onSubmit(unlockCode)
                            .accessibilityIdentifier("unlockCodeField")
                        if let problem { Text(problem).foregroundStyle(t.danger) }
                    } header: {
                        Text("Unlock code")
                    } footer: {
                        Text("Every code is in. Type the unlock code shown beside them on the other device."
                             + (model.isDemo && flow.isFromQR ? " The demo's is \(ConfigTransfer.formatUnlockCode(DemoTransfer.code))." : ""))
                    }
                    .listRowBackground(t.card)
                    Section {
                        Button("Unlock", action: unlockCode).disabled(secret.isEmpty).accessibilityIdentifier("unlockButton")
                    }
                    .listRowBackground(t.card)
                }
                .themedList(t)
                .toolbar { Button("Cancel", action: close) }
            case .working(let what):
                VStack(spacing: 12) {
                    ProgressView()
                    Text(what).foregroundStyle(t.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(t.background)
            case .preview(let pending):
                ImportPreview(pending: pending, close: close) { flow.apply(pending, choices: $0) }
            case .done(let outcome):
                done(outcome)
            case .failed(let message):
                Form {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(t.danger).listRowBackground(t.card)
                }
                .themedList(t)
                .toolbar { Button("Close", action: close) }
            }
        }
    }

    private func unlockFile() {
        guard !secret.isEmpty else { return }
        let typed = secret
        secret = ""
        flow.read(passphrase: typed)
    }

    private func unlockCode() {
        guard !secret.isEmpty else { return }
        let typed = secret
        secret = ""
        flow.unlock(code: typed)
    }

    private func done(_ outcome: PhoneConfig.Outcome) -> some View {
        let t = model.tokens
        return Form {
            Section {
                Label("Imported.", systemImage: "checkmark.circle.fill").foregroundStyle(t.ok).accessibilityIdentifier("importDone")
                if !outcome.removed.isEmpty { Text("Removed: \(outcome.removed.joined(separator: ", ")).").foregroundStyle(t.secondary) }
                if let backup = outcome.backup {
                    Text("What was here before is saved as \(backup.lastPathComponent)\(model.isDemo ? "." : ", in Files under On My \(model.deviceName) › Rackoon › Backups.")")
                        .font(.footnote).foregroundStyle(t.secondary)
                }
                ForEach(outcome.notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(t.secondary) }
            }
            .listRowBackground(t.card)
        }
        .themedList(t)
        .toolbar { Button("Done", action: close).accessibilityIdentifier("importClose") }
    }
}

/// What an import will do, with the user's choices: Merge or Replace everything, Update or Keep mine per matched server,
/// the file's preferences or this device's, and whether to trust the new host keys.
private struct ImportPreview: View {
    @Environment(AppModel.self) private var model
    let pending: PhoneConfig.Pending
    let close: () -> Void
    let run: (ConfigImportChoices) -> Void
    @State private var replace = false
    @State private var keep: Set<String> = []
    @State private var applyPreferences = true
    @State private var trustHostKeys: Bool
    @State private var confirmReplace = false

    init(pending: PhoneConfig.Pending, close: @escaping () -> Void, run: @escaping (ConfigImportChoices) -> Void) {
        self.pending = pending
        self.close = close
        self.run = run
        _trustHostKeys = State(initialValue: pending.source.trustsHostKeysByDefault)
    }

    private var plan: ConfigImportPlan { pending.plan }
    /// The changed preferences this device has (another platform's own settings are not applied here).
    private var ownPreferences: [String] { plan.preferences.filter { pending.local.preferences[$0] != nil } }
    private var localNames: [String: String] { Dictionary(uniqueKeysWithValues: pending.local.servers.map { ($0.id, $0.name) }) }
    private var choices: ConfigImportChoices {
        ConfigImportChoices(replace: replace, keep: keep, applyPreferences: replace || applyPreferences, trustHostKeys: trustHostKeys)
    }

    var body: some View {
        let t = model.tokens
        Form {
            Section {
                Picker("How", selection: $replace) {
                    Text("Merge").tag(false)
                    Text("Replace Everything").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("importMode")
            } header: {
                Text(origin).textCase(nil)
            } footer: {
                Text(replace
                     ? "This \(model.deviceName)'s servers, settings and preferences become the import's. A plain backup of what is here is saved first. Trusted host keys are never removed."
                     : "New servers are added. Servers already here are updated unless you keep yours. Nothing on any server changes.")
            }
            .listRowBackground(t.card)
            serversSection.listRowBackground(t.card)
            if !plan.hostKeys.isEmpty { hostKeysSection.listRowBackground(t.card) }
            if !ownPreferences.isEmpty || plan.readOnlyTurnsOn { preferencesSection.listRowBackground(t.card) }
            if !plan.secrets.isEmpty { secretsSection.listRowBackground(t.card) }
        }
        .themedList(t)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
            ToolbarItem(placement: .confirmationAction) {
                Button(replace ? "Replace" : "Import") {
                    if replace { confirmReplace = true } else { run(choices) }
                }
                .tint(replace ? t.danger : t.accent)
                .accessibilityIdentifier("importButton")
            }
        }
        .confirmationDialog("Replace everything on this \(model.deviceName)?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace Everything", role: .destructive) { run(choices) }
        } message: {
            Text(plan.removed.isEmpty ? "A plain backup of what is here is saved first."
                                      : "\(plan.removed.count) server\(plan.removed.count == 1 ? " is" : "s are") removed from this \(model.deviceName). A plain backup of what is here is saved first.")
        }
    }

    private var origin: String {
        let doc = pending.incoming
        let from = doc.sourcePlatform.map { ["mac": "a Mac", "ios": "an iPhone", "android": "an Android device", "web": "Rackoon for the web"][$0] ?? $0 }
        let when = doc.exportedAt.flatMap { ISO8601DateFormatter().date(from: $0) }.map { $0.formatted(date: .abbreviated, time: .shortened) }
        return [pending.name, from.map { "from \($0)" }, when.map { "exported \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    private var serversSection: some View {
        let t = model.tokens
        return Section("Servers") {
            if plan.servers.isEmpty { Text("The import has no servers.").foregroundStyle(t.secondary) }
            ForEach(plan.servers, id: \.incoming.id) { p in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: icon(p.kind)).foregroundStyle(p.kind == .new ? t.ok : p.kind == .change ? t.warn : t.muted)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.incoming.name).foregroundStyle(t.text)
                            Text(detail(p)).font(.footnote).foregroundStyle(t.secondary)
                        }
                    }
                    if p.kind == .change, !replace {
                        Picker("", selection: Binding(get: { !keep.contains(p.incoming.id) },
                                                      set: { if $0 { keep.remove(p.incoming.id) } else { keep.insert(p.incoming.id) } })) {
                            Text("Update").tag(true)
                            Text("Keep Mine").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                .accessibilityIdentifier("importServer-\(p.incoming.id)")
            }
            if replace, !plan.removed.isEmpty {
                Label("Removed from this \(model.deviceName): " + plan.removed.compactMap { localNames[$0] }.joined(separator: ", "), systemImage: "minus.circle")
                    .font(.footnote).foregroundStyle(t.danger)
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
            return "\(address) · changes \(p.changes.joined(separator: ", ")) of \(localNames[p.localID ?? ""] ?? "yours")"
        }
    }

    private var hostKeysSection: some View {
        let t = model.tokens
        return Section {
            ForEach(Array(plan.hostKeys.enumerated()), id: \.offset) { _, k in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Image(systemName: keyIcon(k.status)).foregroundStyle(k.status == .blocked ? t.danger : k.status == .add ? t.ok : t.muted)
                        Text(k.key.port == 22 ? k.key.host : "[\(k.key.host)]:\(k.key.port)").foregroundStyle(t.text)
                        Spacer()
                        Text(keyStatus(k.status)).font(.caption).foregroundStyle(t.muted)
                    }
                    Text(ConfigTransfer.fingerprint(k.key.key, crypto: PhoneConfig.crypto) ?? k.key.type)
                        .font(.caption.monospaced()).foregroundStyle(t.secondary).textSelection(.enabled)
                    if k.status == .blocked, let trusted = k.trusted {
                        Text("Differs from the key this \(model.deviceName) trusts (\(ConfigTransfer.fingerprint(trusted.key, crypto: PhoneConfig.crypto) ?? "")), so it is not imported. Find out why before trusting it.")
                            .font(.footnote).foregroundStyle(t.danger)
                    }
                }
            }
            if plan.hostKeys.contains(where: { $0.status == .add }) {
                Toggle("Trust the new host keys", isOn: $trustHostKeys)
            }
        } header: {
            Text("Host keys")
        } footer: {
            if pending.source == .plainFile, plan.hostKeys.contains(where: { $0.status == .add }) {
                Text("This file isn't encrypted, so anyone could have edited it. Turn this on only if you made it yourself and kept it safe; otherwise each server's key is checked on first connect, as usual.")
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

    private var preferencesSection: some View {
        let t = model.tokens
        return Section("Preferences") {
            if !replace { Toggle("Use the import's preferences", isOn: $applyPreferences) }
            if !ownPreferences.isEmpty {
                Text("Different here: " + ownPreferences.map(ConfigPreferenceTitles.title).joined(separator: ", ") + ".")
                    .font(.footnote).foregroundStyle(t.secondary)
            }
            if plan.readOnlyTurnsOn, replace || applyPreferences {
                Label("Read-only will turn on. An import never turns it off.", systemImage: "lock.fill")
                    .font(.footnote).foregroundStyle(t.warn)
            }
        }
    }

    private var secretsSection: some View {
        let t = model.tokens
        let secrets = plan.secrets.compactMap { pending.incoming.secrets[$0] }
        let keys = secrets.filter { !($0.privateKey ?? "").isEmpty }.count
        let passwords = secrets.count - keys
        let parts = [keys > 0 ? "\(keys) private key\(keys == 1 ? "" : "s")" : nil,
                     passwords > 0 ? "\(passwords) password\(passwords == 1 ? "" : "s")" : nil].compactMap { $0 }
        return Section("Keys and passwords") {
            Text("\(parts.joined(separator: " and ")) will be saved in this \(model.deviceName)'s Keychain (this device only, never synced or backed up).")
                .font(.footnote).foregroundStyle(t.secondary)
        }
    }
}

// MARK: - Scanning

/// The camera reads the codes the Mac shows (File > Show Configuration as QR Code…), in any order, then the unlock code
/// is typed and the same preview as a file follows. In demo mode the made-up transfer's codes can be fed in instead, so
/// it can be tried on the simulator.
struct ScanConfigScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var collector = QRCollector()
    @State private var problem: String?
    @State private var flow: ConfigImportFlow?
    @State private var camera = CameraAccess.current

    var body: some View {
        NavigationStack {
            Group {
                if let flow {
                    ImportConfigBody(flow: flow, close: { dismiss() })
                } else {
                    scanner
                }
            }
            .navigationTitle(flow == nil ? "Scan QR Codes" : "Import Configuration")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var scanner: some View {
        let t = model.tokens
        return VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Color.black)
                switch camera {
                case .allowed:
                    QRScannerView { scanned($0) }.clipShape(RoundedRectangle(cornerRadius: 16))
                case .notAsked:
                    ProgressView().tint(.white)
                case .denied:
                    VStack(spacing: 10) {
                        Text("Rackoon may not use the camera.").foregroundStyle(.white)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    .padding()
                case .unavailable:
                    Text("This \(model.deviceName) has no camera to scan with.").foregroundStyle(.white).padding()
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1, contentMode: .fit)

            VStack(spacing: 6) {
                if collector.total > 0 {
                    ProgressView(value: Double(collector.count), total: Double(collector.total))
                    Text("\(collector.count) of \(collector.total) codes").font(.headline).foregroundStyle(t.text)
                        .accessibilityIdentifier("scanProgress")
                } else {
                    Text("Point the camera at the codes on the other device. They change by themselves; keep it steady until every one is in.")
                        .multilineTextAlignment(.center).foregroundStyle(t.secondary)
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(t.danger).multilineTextAlignment(.center) }
            }

            if model.isDemo {
                VStack(spacing: 6) {
                    Button("Scan the Demo's Next Code") { feedDemo() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("scanDemoCode")
                    Text("Demo unlock code: \(ConfigTransfer.formatUnlockCode(DemoTransfer.code))")
                        .font(.footnote.monospaced()).foregroundStyle(t.secondary)
                        .accessibilityIdentifier("demoUnlockCode")
                }
            }
            Spacer()
        }
        .padding()
        .background(t.background)
        .toolbar { Button("Cancel") { dismiss() } }
        .task { camera = await CameraAccess.request() }
    }

    private func feedDemo() {
        let parts = DemoTransfer.parts
        guard let next = collector.missing.first.map({ parts[$0 - 1] }) ?? parts.first else { return }
        scanned(next)
    }

    private func scanned(_ text: String) {
        guard flow == nil else { return }
        do {
            if try collector.add(text) {
                problem = nil
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            if collector.isComplete {
                flow = ConfigImportFlow(scanned: try collector.payload(), model: model)
            }
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }
}

enum CameraAccess {
    case notAsked, allowed, denied, unavailable

    static var current: CameraAccess {
        guard AVCaptureDevice.default(for: .video) != nil else { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    static func request() async -> CameraAccess {
        guard current == .notAsked else { return current }
        return await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
    }
}

/// The back camera reading QR codes. Each code read is passed on (the same one is read many times a second; the
/// collector ignores repeats).
struct QRScannerView: UIViewRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.start(in: view)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) { context.coordinator.found = found }

    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        var found: (String) -> Void
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "rackoon.qr-scanner")

        init(found: @escaping (String) -> Void) { self.found = found }

        func start(in view: PreviewView) {
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            view.previewLayer.session = session
            let session = session
            queue.async { session.startRunning() }
        }

        func stop() {
            let session = session
            queue.async { session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            for case let code as AVMetadataMachineReadableCodeObject in objects {
                if let text = code.stringValue { found(text) }
            }
        }
    }
}
