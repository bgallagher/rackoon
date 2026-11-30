import Foundation

/// How the apps' own stores map to a config document's per-server settings (spec/config-transfer.md). The Mac and the
/// iPhone keep these the same way: icon choices as `IconChoices.overrides` (`<server>|<stack>[|<service>]`,
/// `<server>|service:<id>`), service visibility as `ServiceVisibility.overrides` (`<server or *>|<service>`), the
/// vulnerability lookup opt-in as a set of server ids, and muted alerts as `AlertBook` ids (`<server>|<source>|<key>`).
public enum ConfigStores {
    public struct Flat: Sendable, Equatable {
        public var icons: [String: String]
        public var services: [String: Bool]
        public var lookup: Set<String>
        public var muted: Set<String>

        public init(icons: [String: String] = [:], services: [String: Bool] = [:], lookup: Set<String> = [], muted: Set<String> = []) {
            self.icons = icons; self.services = services; self.lookup = lookup; self.muted = muted
        }
    }

    private static func owned<V>(_ map: [String: V], by owner: String) -> [String: V] {
        let prefix = owner + "|"
        return Dictionary(uniqueKeysWithValues: map.compactMap { key, value in
            key.hasPrefix(prefix) && key.count > prefix.count ? (String(key.dropFirst(prefix.count)), value) : nil
        })
    }

    /// The document's settings for `servers` (and the every-server `"*"` rules) from the flat stores. Entries of servers
    /// not listed are left out. The lookup opt-in is only ever written as on: off is the default.
    public static func settings(_ flat: Flat, servers: [String]) -> [String: ConfigServerSettings] {
        var out: [String: ConfigServerSettings] = [:]
        for id in servers where id != ConfigTransfer.everywhere {
            let s = ConfigServerSettings(icons: owned(flat.icons, by: id), services: owned(flat.services, by: id),
                                         vulnerabilityLookup: flat.lookup.contains(id) ? true : nil,
                                         mutedAlerts: Array(owned(Dictionary(uniqueKeysWithValues: flat.muted.map { ($0, true) }), by: id).keys))
            if !s.isEmpty { out[id] = s }
        }
        let everywhere = ConfigServerSettings(services: owned(flat.services, by: ConfigTransfer.everywhere))
        if !everywhere.isEmpty { out[ConfigTransfer.everywhere] = everywhere }
        return out
    }

    /// Writes the document's settings back into the flat stores: every entry of the servers in `owners` (and of `"*"`
    /// when it is listed) is replaced by what `settings` says, so a setting the document dropped goes too. Entries of
    /// other servers are kept as they are.
    public static func apply(_ settings: [String: ConfigServerSettings], owners: Set<String>, to flat: Flat) -> Flat {
        func ownedByAny(_ key: String) -> Bool {
            guard let bar = key.firstIndex(of: "|") else { return false }
            return owners.contains(String(key[..<bar]))
        }
        var out = Flat(icons: flat.icons.filter { !ownedByAny($0.key) }, services: flat.services.filter { !ownedByAny($0.key) },
                       lookup: flat.lookup.subtracting(owners), muted: flat.muted.filter { !ownedByAny($0) })
        for (owner, s) in settings where owners.contains(owner) {
            for (k, v) in s.services { out.services["\(owner)|\(k)"] = v }
            guard owner != ConfigTransfer.everywhere else { continue }
            for (k, v) in s.icons { out.icons["\(owner)|\(k)"] = v }
            if s.vulnerabilityLookup == true { out.lookup.insert(owner) }
            for m in s.mutedAlerts { out.muted.insert("\(owner)|\(m)") }
        }
        return out
    }
}
