import Foundation

// ── Recent messages ───────────────────────────────────────────────────────────
//
// Messages scroll by once and are gone. The list keeps what arrived during the
// last hour, in memory only, so it can be read again from the menu. An entry is
// "unseen" until the menu has been opened or a sticky pause was acknowledged by
// click; unseen entries drive the badge on the idle icon.

let recentLifetime: TimeInterval = 3600
private let recentLimit = 50

struct RecentEntry {
    let id:   UUID
    let date: Date
    let text: String      // control codes removed
    var seen: Bool
}

final class RecentLog {
    private(set) var entries: [RecentEntry] = []   // newest first

    /// Records a message and returns its id.
    @discardableResult
    func add(_ raw: String, at date: Date = Date()) -> UUID? {
        let text = plainText(raw)
        guard !text.isEmpty else { return nil }
        let entry = RecentEntry(id: UUID(), date: date, text: text, seen: false)
        entries.insert(entry, at: 0)
        if entries.count > recentLimit { entries.removeLast(entries.count - recentLimit) }
        return entry.id
    }

    func markSeen(_ id: UUID) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].seen = true }
    }

    func markAllSeen() {
        for i in entries.indices { entries[i].seen = true }
    }

    /// Drops entries older than the lifetime.
    func prune(now: Date = Date()) {
        entries.removeAll { now.timeIntervalSince($0.date) >= recentLifetime }
    }

    var hasUnseen: Bool { entries.contains { !$0.seen } }

    var unseenCount: Int { entries.reduce(0) { $0 + ($1.seen ? 0 : 1) } }

    /// When the oldest remaining entry expires, if any.
    var nextExpiry: Date? {
        entries.last.map { $0.date.addingTimeInterval(recentLifetime) }
    }
}

/// Removes \c[…], \p[…] and \g[…] codes and collapses whitespace.
func plainText(_ raw: String) -> String {
    let stripped = raw.replacingOccurrences(of: #"\\[cpg]\[[^\]]*\]"#, with: "",
                                            options: .regularExpression)
    return stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}
