import Foundation

struct DDEVProject: Identifiable, Hashable {
    let name: String
    var status: String
    let type: String
    let path: String
    private let canonicalPath: String?
    var primaryURL: URL?
    let routerDisabled: Bool
    var inventoryWarning: String?
    var id: String { name }
    var isRunning: Bool { status == "running" }

    var directory: URL? {
        guard let resolved = canonicalPath, LocalVolumes().resolveLocalPath(path) == resolved else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: resolved, isDirectory: true)
    }

    init(row: [String: Any]) throws {
        guard let name = row["name"] as? String, !name.isEmpty else { throw ManagerError("DDEV returned an unnamed project.") }
        self.name = name
        routerDisabled = row["router_disabled"] as? Bool == true
        status = row["status"] as? String ?? "unknown"
        path = row["approot"] as? String ?? ""
        canonicalPath = path.hasPrefix("/") && !path.contains("\0") ? LocalVolumes().resolveLocalPath(path) : nil
        type = row["type"] as? String ?? ""
        primaryURL = status == "running" ? ddevWebURL(row["primary_url"]) : nil
    }
}

private func ddevWebURL(_ value: Any?) -> URL? {
    guard let string = value as? String, let parts = URLComponents(string: string),
          ["https", "http"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false,
          parts.user == nil, parts.password == nil else { return nil }
    return parts.url
}

struct DDEVField: Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

struct DDEVService: Identifiable {
    let name: String
    let status: String
    let url: URL?
    let ports: String
    let info: String
    var id: String { name }
}

struct DDEVAddon: Identifiable {
    let name: String
    let version: String
    let repository: String
    var latestVersion: String?
    var id: String { repository.isEmpty ? name : repository }
    var githubURL: URL? {
        guard repository.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]+/#) != nil else { return nil }
        return URL(string: "https://github.com/" + repository)
    }

    mutating func checkRelease(_ latest: String?) {
        guard let latest, !latest.isEmpty, latest != version else { return }
        if let installed = DDEVRelease(version), let release = DDEVRelease(latest), release <= installed { return }
        latestVersion = latest
    }
}

// DDEV accepts optional v prefixes and shortened versions. A non-version install (branch or SHA) can update to a release.
struct DDEVRelease: Comparable {
    let numbers: [Int]
    let prerelease: [String]

    init?(_ tag: String) {
        guard let match = tag.wholeMatch(of: #/^v?([0-9]+)(?:\.([0-9]+))?(?:\.([0-9]+))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/#),
              let major = Int(match.1) else { return nil }
        numbers = [major, match.2.flatMap { Int($0) } ?? 0, match.3.flatMap { Int($0) } ?? 0]
        prerelease = match.4?.split(separator: ".").map(String.init) ?? []
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
        if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            switch (Int(left), Int(right)) {
            case let (a?, b?): return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct DDEVDetails {
    var settings: [DDEVField]
    let primaryURL: URL?
    let mailpitURL: URL?
    let xhguiURL: URL?
    let urls: [URL]
    let services: [DDEVService]
    let supportsXHGui: Bool
    let hasDatabase: Bool
    var xdebugEnabled: Bool?
    var addons: [DDEVAddon] = []
    var addonUpdates: [(repository: String, installed: String, latest: String)] {
        addons.compactMap { addon in
            addon.latestVersion.map { (addon.repository, addon.version, $0) }
        }
    }
    var latestSnapshot: String?
    var latestSnapshotDescription: String?
    var warnings: [String] = []

    init(raw: [String: Any]) {
        func string(_ key: String) -> String { raw[key] as? String ?? "" }
        primaryURL = ddevWebURL(raw["primary_url"])
        let httpOnly = primaryURL?.scheme == "http"
        let routerDisabled = raw["router_disabled"] as? Bool == true
        func preferredURL(_ data: [String: Any], http: String, https: String) -> URL? {
            let plain = ddevWebURL(data[http]), secure = ddevWebURL(data[https])
            return httpOnly ? plain ?? secure : secure ?? plain
        }
        urls = (raw["urls"] as? [String] ?? []).compactMap(ddevWebURL)
        mailpitURL = routerDisabled ? nil : preferredURL(raw, http: "mailpit_url", https: "mailpit_https_url")
        supportsXHGui = string("xhprof_mode") == "xhgui"
        xhguiURL = routerDisabled || string("xhgui_status") != "enabled" ? nil : preferredURL(raw, http: "xhgui_url", https: "xhgui_https_url")
        let serviceRows = raw["services"] as? [String: [String: Any]] ?? [:]
        let web = serviceRows["web"] ?? [:]
        let host = (ddevWebURL(web["host_https_url"]) ?? ddevWebURL(web["host_http_url"]))?.host ?? "127.0.0.1"
        let hostAddress = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let first = ["web", "db"]
        let names = first.filter { serviceRows[$0] != nil } + serviceRows.keys.filter { !first.contains($0) }.sorted()
        services = names.map { name in
            let row = serviceRows[name] ?? [:]
            let status = row["status"] as? String ?? "unknown"
            let bindings = row["host_ports_mapping"] as? [[String: String]] ?? []
            let ports = (row["exposed_ports"] as? String ?? "").split(separator: ",").map { part in
                let port = part.trimmingCharacters(in: .whitespaces)
                if let mapped = bindings.first(where: { $0["exposed_port"] == port })?["host_port"] {
                    return "\(port) → \(hostAddress):\(mapped)"
                }
                return "\(port) (containers only)"
            }
            let url = routerDisabled
                ? ddevWebURL(row["host_https_url"]) ?? ddevWebURL(row["host_http_url"])
                : preferredURL(row, http: "http_url", https: "https_url")
            let info = [row["describe-url-port"], row["describe-info"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
            return DDEVService(name: name, status: status, url: url, ports: status == "stopped" ? "" : ports.joined(separator: ", "), info: info.joined(separator: " "))
        }
        let db = raw["dbinfo"] as? [String: Any]
        hasDatabase = db != nil
        let mode = string("performance_mode")
        let performance = [mode.isEmpty ? "none" : mode, string("mutagen_status")].filter { !$0.isEmpty }.joined(separator: " · ")
        let fields = [("Type", string("type")), ("PHP", string("php_version")), ("Webserver", string("webserver_type")),
                      ("Node.js", string("nodejs_version")), ("Docroot", string("docroot").isEmpty ? "(project root)" : string("docroot")),
                      ("Performance mode", performance), ("XHProf mode", string("xhprof_mode")), ("Router", string("router")),
                      ("Router status", string("router_status")), ("SSH agent", string("ssh_agent_status"))]
        settings = fields.filter { !$0.1.isEmpty }.map { DDEVField(label: $0.0, value: $0.1) }
        if let db {
            let kind = [string("database_type"), string("database_version")].filter { !$0.isEmpty }.joined(separator: " ")
            settings.append(DDEVField(label: "Database", value: kind + " · db/db or root/root"))
            if let port = db["dbPort"] as? String, !port.isEmpty {
                settings.append(DDEVField(label: "Database in this project", value: "db:\(port)"))
                settings.append(DDEVField(label: "Database from other projects", value: "ddev-\(string("name"))-db:\(port)"))
            }
            let published = db["published_port"] as? Int ?? 0
            settings.append(DDEVField(label: "Database from host", value: published > 0 ? "\(hostAddress):\(published)" : "No published port"))
        } else {
            settings.append(DDEVField(label: "Database", value: "None"))
        }
        for key in ["router_status_log", "ssh_agent_status_log"] {
            if !string(key).isEmpty, string(key.replacingOccurrences(of: "_log", with: "")) != "healthy" {
                warnings.append(string(key))
            }
        }
    }

    mutating func recordSnapshots(_ snapshots: [[String: Any]]) {
        let latest = snapshots.first
        func field(_ key: String) -> String? {
            guard let value = latest?[key] as? String, !value.contains("\0"),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }

        // Only older DDEV versions omit Path. A malformed worktree path must never resolve to a local name.
        if let latest, !Self.snapshotHasContent(latest) {
            latestSnapshot = nil
        } else if latest?["Path"] != nil {
            latestSnapshot = field("Path")
        } else if let name = field("Name"), !name.contains("/"), name != ".", name != "..",
                  !snapshots.dropFirst().contains(where: { $0["Name"] as? String == name }) {
            latestSnapshot = name
        } else {
            latestSnapshot = nil
        }
        let label = field("Label")
        let summary = latestSnapshot.map { target in
            let date = field("Created").map { String($0.prefix(10)) }
            return [label ?? target, date].compactMap { $0 }.joined(separator: " · ")
        }
        if let summary, let target = latestSnapshot, let label, label != target {
            latestSnapshotDescription = summary + "\n" + target
        } else {
            latestSnapshotDescription = summary
        }
        let value = snapshots.isEmpty ? "None" : "\(snapshots.count) · Latest \(summary ?? "unavailable")"
        settings.append(DDEVField(label: "Snapshots", value: value))
    }

    static func snapshotHasContent(_ entry: [String: Any]) -> Bool {
        guard let size = entry["Size"] else { return true } // Older responses omit the size.
        return (size as? Int ?? 0) > 0
    }
}
