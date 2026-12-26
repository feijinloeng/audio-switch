import AppKit

struct AudioApp: Identifiable, Hashable {
    let id: pid_t
    let name: String
    let icon: NSImage
    let bundleID: String?

    var persistenceIdentifier: String {
        bundleID ?? "name:\(name)"
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(bundleID)
    }

    static func == (lhs: AudioApp, rhs: AudioApp) -> Bool {
        lhs.id == rhs.id && lhs.bundleID == rhs.bundleID
    }
}
