import Foundation
import RackoonCore
import Subprocess

/// The user's ~/.ssh/known_hosts as a config transfer reads and writes it (spec/config-transfer.md). Reading goes through
/// `ssh-keygen -F`, which also finds hashed entries; writing appends plain `host type key` lines like the trust sheet does.
public struct KnownHostsFile: Sendable {
    public let path: String

    public init(path: String = NSString(string: "~/.ssh/known_hosts").expandingTildeInPath) {
        self.path = path
    }

    /// How known_hosts names an address: the host itself on port 22, else `[host]:port`.
    public static func name(host: String, port: Int) -> String { port == 22 ? host : "[\(host)]:\(port)" }

    /// The keys in `ssh-keygen -F` output, for the address that was looked up. Comment lines and marked lines
    /// (`@cert-authority`, `@revoked`) are skipped.
    public static func parse(_ output: String, host: String, port: Int) -> [ConfigHostKey] {
        var keys: [ConfigHostKey] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("@") else { continue }
            let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 3 else { continue }
            let key = ConfigHostKey(host: host, port: port, type: String(fields[1]), key: String(fields[2]))
            if Data(base64Encoded: key.key) != nil, !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// The keys this Mac trusts for an address.
    public func keys(host: String, port: Int) async -> [ConfigHostKey] {
        guard ConfigTransfer.isKeyHost(host), FileManager.default.fileExists(atPath: path) else { return [] }
        do {
            let result = try await Subprocess.run(.path("/usr/bin/ssh-keygen"),
                                                  arguments: Arguments(["-F", Self.name(host: host, port: port), "-f", path]),
                                                  input: .none, output: .bytes(limit: 1 << 20), error: .discarded)
            return Self.parse(String(decoding: result.standardOutput, as: UTF8.self), host: host, port: port)
        } catch {
            return []
        }
    }

    /// The lines `append` writes. Nil if a key could not be written safely (a host that would be a pattern, a type or key
    /// with spaces), which a document read by `ConfigTransfer.readDocument` never has.
    public static func lines(_ keys: [ConfigHostKey]) -> String? {
        var out = ""
        for k in keys {
            guard ConfigTransfer.isKeyHost(k.host), !k.type.isEmpty, !k.type.contains(where: \.isWhitespace),
                  Data(base64Encoded: k.key) != nil else { return nil }
            out += "\(name(host: k.host, port: k.port)) \(k.type) \(k.key)\n"
        }
        return out
    }

    /// Appends keys the user chose to trust in an import (never one that differs from a key already here: the import
    /// plan blocks those).
    public func append(_ keys: [ConfigHostKey]) throws {
        guard !keys.isEmpty else { return }
        guard let lines = Self.lines(keys) else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !existing.isEmpty, !existing.hasSuffix("\n") { existing += "\n" }
        try (existing + lines).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}
