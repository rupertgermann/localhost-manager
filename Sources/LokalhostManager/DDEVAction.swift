import Foundation

enum DDEVAction: Hashable {
    case start, stop, restart, delete(omitSnapshot: Bool)
    case launch, launchMailpit, launchXHGui
    case xdebug(enabled: Bool), snapshot, restore(snapshot: String), updateAddons(names: [String])
    case startAll, stopAll, poweroff

    var title: String {
        switch self {
        case .start: return "Start Project"
        case .stop: return "Stop Project"
        case .restart: return "Restart Project"
        case .delete: return "Delete Project"
        case .launch: return "Open Website"
        case .launchMailpit: return "Open Mailpit"
        case .launchXHGui: return "Open XHGui"
        case .xdebug(let enabled): return enabled ? "Enable Xdebug" : "Disable Xdebug"
        case .snapshot: return "Create Snapshot"
        case .restore: return "Restore Latest Snapshot"
        case .updateAddons: return "Update Add-ons"
        case .startAll: return "Start All Projects"
        case .stopAll: return "Stop All Projects"
        case .poweroff: return "Power Off DDEV"
        }
    }

    var isGlobal: Bool {
        self == .startAll || self == .stopAll || self == .poweroff
    }

    func arguments(projectName: String?) throws -> [String] {
        let name = projectName ?? ""
        guard isGlobal || Self.validName(name) else { throw ManagerError("Select a registered DDEV project.") }
        switch self {
        case .startAll: return ["start", "--all"]
        case .stopAll: return ["stop", "--all"]
        case .poweroff: return ["poweroff"]
        case .start: return ["start", name]
        case .stop: return ["stop", name]
        case .restart: return ["restart", name]
        case .delete(let omit): return ["delete", "--yes", "--omit-snapshot=\(omit)", name]
        case .launch: return ["launch"]
        case .launchMailpit: return ["mailpit"]
        case .launchXHGui: return ["xhgui"]
        case .snapshot: throw ManagerError("Database snapshots require verification after creation.")
        case .restore(let snapshot):
            guard !snapshot.isEmpty, !snapshot.contains("\0") else { throw ManagerError("Select a database snapshot.") }
            return ["snapshot", "restore", "--", snapshot]
        case .updateAddons(let names):
            guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
                throw ManagerError("Select the installed add-ons to update.")
            }
            return ["add-on", "update", "--yes", "--"] + names
        case .xdebug: throw ManagerError("Xdebug requires a running web container.")
        }
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"\A([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)*[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\z"#,
                   options: .regularExpression) != nil
    }
}
