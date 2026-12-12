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

struct DDEVDeployerPull {
    let project: DDEVProject
    let host: String
    let mode: DDEVDeployerPullMode
    let snapshot: Bool
    var shouldSnapshot: Bool { mode.importsDatabase && snapshot }

    struct Result {
        let output: String
        let dump: DeployerDump?
    }
}

extension DDEVProject {
    var isTYPO3: Bool { type.lowercased() == "typo3" }
    var supportsDeployerPull: Bool { isRunning && isTYPO3 && directory != nil }
}

extension DDEVCLI {
    private func deployerDirectory(for project: DDEVProject) async throws -> URL {
        guard project.supportsDeployerPull, DDEVAction.validName(project.name) else {
            throw ManagerError("Select a running local TYPO3 project.")
        }
        return try await validatedDirectory(for: project, requireRunning: true, requireTYPO3: true)
    }

    private func validateHost(for pull: DDEVDeployerPull, in directory: URL) async throws {
        guard try await readDeployerHosts(project: pull.project, directory: directory).contains(pull.host) else {
            throw ManagerError("The selected environment is no longer available in .hosts.yml. Select it again.")
        }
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
    func deployerPull(_ pull: DDEVDeployerPull,
                      onOutput: @escaping @MainActor @Sendable (String) -> Void) async throws -> DDEVDeployerPull.Result {
        let project = pull.project
        let mode = pull.mode
        let directory = try await deployerDirectory(for: project)
        try await checkDeployerVersion()
        try await validateHost(for: pull, in: directory)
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
        if pull.shouldSnapshot {
            try await step("Creating a database snapshot") { update in
                let current = try await deployerDirectory(for: project)
                return try await createVerifiedSnapshot(for: project, in: current, beforePull: true, onOutput: update)
            }
        }
        var downloadedDump: DeployerDump?
        try await step("Pulling from " + pull.host) { update in
            // Installation and a large snapshot can take time. Recheck the target before replacing data.
            let current = try await deployerDirectory(for: project)
            try await validateHost(for: pull, in: current)
            let previous = mode == .download ? project.deployerDump : nil
            do {
                let output = try await run(mode.arguments(host: pull.host), directory: current, onOutput: update)
                if mode == .download {
                    guard let dump = project.deployerDump, dump.identity != previous?.identity else {
                        throw ManagerError("DDEV did not create a new, nonempty SQL dump at .ddev/.downloads/db.sql.")
                    }
                    downloadedDump = dump
                }
                return output
            } catch {
                var message = error.localizedDescription
                if mode.importsDatabase { message += "\nIf import started, the local database may have changed." }
                if mode.mirrorsFiles { message += "\nIf file synchronization started, local uploads may be partially updated or deleted." }
                throw ManagerError(message)
            }
        }
        if let downloadedDump { log += "\nSQL dump: " + downloadedDump.url.path }
        return DDEVDeployerPull.Result(output: log, dump: downloadedDump)
    }
}
