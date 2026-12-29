import Foundation

/// Stable and server-safe identity for ingress link names.
enum LinkIdentity {
    /// Same contract as rulesd/sshkeys.ValidName: 1..32 chars, first [A-Za-z0-9], then [A-Za-z0-9_-].
    private static let valid = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$")

    static func isValid(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return valid.firstMatch(in: name, options: [], range: range) != nil
    }

    /// Deterministic name derived from server id. 27 chars max: "eg-" + 24 hex chars.
    static func stableName(for serverID: UUID) -> String {
        let hex = serverID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "eg-" + String(hex.prefix(24))
    }

    /// Returns a stable name; if it collides in the current plan, appends a short numeric suffix.
    static func allocate(serverID: UUID, used: inout Set<String>) -> String {
        let base = stableName(for: serverID)
        if !used.contains(base) {
            used.insert(base)
            return base
        }
        var index = 2
        while true {
            let suffix = "-\(index)"
            let room = max(1, 32 - suffix.count)
            let candidate = String(base.prefix(room)) + suffix
            if !used.contains(candidate) {
                used.insert(candidate)
                return candidate
            }
            index += 1
        }
    }
}
