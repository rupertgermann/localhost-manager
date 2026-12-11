import Foundation

enum DDEVDeployerPullMode: String, CaseIterable {
    case databaseAndFiles = "Database and files"
    case database = "Database only"
    case files = "Files only"
    case download = "Download SQL dump"

    var importsDatabase: Bool { self == .database || self == .databaseAndFiles }
    var mirrorsFiles: Bool { self == .files || self == .databaseAndFiles }

    fileprivate func arguments(host: String) -> [String] {
        var args = ["pull", "typo3-deployer", "-y", "--environment=host=" + host]
        if !mirrorsFiles { args.append("--skip-files") }
        if self == .files { args.append("--skip-db") }
        if self == .download { args.append("--skip-import") }
        return args
    }
}

extension DDEVProject {
    var supportsDeployerPull: Bool { isRunning && type == "typo3" && directory != nil }

    var deployerDump: URL? {
        guard let dump = directory?.appendingPathComponent(".ddev/.downloads/db.sql"),
              LocalVolumes().resolveLocalPath(dump.path) == dump.path,
              (try? dump.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return dump
    }
}

extension DDEVCLI {
    private func deployerDirectory(for project: DDEVProject) async throws -> URL {
        guard project.supportsDeployerPull, DDEVAction.validName(project.name) else {
            throw ManagerError("Select a running local TYPO3 project.")
        }
        return try await validatedDirectory(for: project, requireRunning: true, requiredType: "typo3")
    }

    func deployerHosts(for project: DDEVProject) async throws -> [String] {
        let directory = try await deployerDirectory(for: project)
        try await checkDeployerVersion()
        return try await readDeployerHosts(project: project, directory: directory)
    }

    private func checkDeployerVersion() async throws {
        let version = try await run(["--version"], timeout: 10)
        guard let tag = version.split(whereSeparator: \.isWhitespace).last,
              let installed = DDEVRelease(String(tag)), installed >= DDEVRelease("1.25.0")! else {
            throw ManagerError("TYPO3 Deployer Pull requires DDEV 1.25.0 or later. Installed: " + version)
        }
    }

    private func readDeployerHosts(project: DDEVProject, directory: URL) async throws -> [String] {
        let inventory = directory.appendingPathComponent(".hosts.yml")
        guard let path = LocalVolumes().resolveLocalPath(inventory.path),
              (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: path) else {
            throw ManagerError("Add a readable .hosts.yml inventory in \(directory.path) with an absolute deploy_path for each environment.")
        }
        // Use the provider's YAML implementation, including its merge-key semantics. Return names only.
        let expression = #"""
        .hosts | select(kind == "map") | explode(.) | to_entries |
        map(select(.key | tag == "!!str") | select(.value | kind == "map") |
            select(.value.deploy_path | tag == "!!str") | select(.value.deploy_path | test("^/.+")) | .key)
        """#
        let json = try await runInWebContainer(["yq", "--yaml-fix-merge-anchor-to-spec=true", "-o=json", "-I=0",
                                                expression, "/var/www/html/.hosts.yml"], project: project)
        guard let names = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else {
            throw ManagerError("Expected one hosts mapping in the project’s .hosts.yml inventory.")
        }
        // DDEV passes provider environment values through a host shell, escaping only literal spaces.
        let hosts = names.filter { name in
            name.wholeMatch(of: #/[a-zA-Z0-9_./@+:% -]+/#) != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty
        }.sorted()
        guard !hosts.isEmpty else {
            throw ManagerError("No selectable environments in .hosts.yml. Each needs an absolute deploy_path and a name containing letters, digits, spaces or ._/@+:%-.")
        }
        return hosts
    }

    @MainActor
    func deployerPull(project: DDEVProject, host: String, mode: DDEVDeployerPullMode, snapshot: Bool,
                      onOutput: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        let directory = try await deployerDirectory(for: project)
        try await checkDeployerVersion()
        guard try await readDeployerHosts(project: project, directory: directory).contains(host) else {
            throw ManagerError("The selected environment is no longer available in .hosts.yml. Select it again.")
        }
        var log = ""
        func step(_ title: String, _ operation: (@escaping @MainActor @Sendable (String) -> Void) async throws -> String) async throws {
            let prefix = log.isEmpty ? title : log + "\n\n" + title
            onOutput(prefix + "…")
            do {
                let result = try await operation { text in onOutput(prefix + "\n" + text) }
                log = result.isEmpty ? prefix : prefix + "\n" + result
            } catch {
                throw ManagerError(prefix + "\n" + error.localizedDescription)
            }
        }

        try await step("Preparing the Deployer provider") { update in
            try await ensureDeployerProvider(in: directory, onOutput: update)
            return "Provider ready."
        }
        if snapshot && mode.importsDatabase {
            try await step("Creating a database snapshot") { update in
                let current = try await deployerDirectory(for: project)
                return try await run(["snapshot"], directory: current, onOutput: update)
            }
        }
        try await step("Pulling from " + host) { update in
            // Installation and a large snapshot can take time. Recheck the target before replacing data.
            let current = try await deployerDirectory(for: project)
            guard try await readDeployerHosts(project: project, directory: current).contains(host) else {
                throw ManagerError("The selected environment is no longer available in .hosts.yml. Select it again.")
            }
            do {
                return try await run(mode.arguments(host: host), directory: current, onOutput: update)
            } catch {
                var message = error.localizedDescription
                if mode.importsDatabase { message += "\nIf import started, the local database may have changed." }
                if mode.mirrorsFiles { message += "\nIf file synchronization started, local uploads may be partially updated or deleted." }
                throw ManagerError(message)
            }
        }
        if mode == .download {
            guard let dump = project.deployerDump else {
                throw ManagerError(log + "\nDDEV finished, but the expected SQL dump is missing from .ddev/.downloads/db.sql.")
            }
            log += "\nSQL dump: " + dump.path
        }
        return log
    }
}
