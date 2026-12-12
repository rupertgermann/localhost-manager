import Darwin
import Foundation

struct DDEVCLI {
    let processEnvironment: [String: String]
    private let executableOverride: String?

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        var paths = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for path in ["/opt/homebrew/bin", "/usr/local/bin", "/Applications/Docker.app/Contents/Resources/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !paths.contains(path) {
            paths.append(path)
        }
        env["PATH"] = paths.joined(separator: ":")
        return env
    }

    init(executable: String? = nil, environment: [String: String] = Self.environment) {
        executableOverride = executable
        processEnvironment = environment
    }

    var executable: String? {
        if let executableOverride {
            return executableOverride.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: executableOverride) ? executableOverride : nil
        }
        return findExecutable("ddev")
    }

    private func findExecutable(_ name: String) -> String? {
        (processEnvironment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
            .map { $0 + "/" + name }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    func run(_ arguments: [String], directory: URL? = nil, timeout: TimeInterval? = nil,
             onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        guard let executable else { throw ManagerError("DDEV was not found. Install DDEV or check its location in PATH.") }
        return try await execute(executable, arguments, directory: directory, timeout: timeout, onOutput: onOutput)
    }

    private func execute(_ path: String, _ arguments: [String], directory: URL?, timeout: TimeInterval?,
                         onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = processEnvironment
        process.standardInput = FileHandle.nullDevice
        if let directory {
            guard directory.isFileURL, let local = LocalVolumes().resolveLocalPath(directory.path), local.hasPrefix("/") else {
                throw ManagerError("The DDEV working folder must be local.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: local, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ManagerError("The DDEV working folder is unavailable: \(directory.path)")
            }
            process.currentDirectoryURL = URL(fileURLWithPath: local, isDirectory: true)
        } else {
            process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        }

        // An anonymous file drains both streams even when child processes inherit their descriptors.
        guard let file = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { fclose(file) }
        let output = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        process.standardOutput = output
        process.standardError = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        let fd = output.fileDescriptor
        let progress = onOutput.map { receive in
            Task {
                var lastSize: Int64 = 0
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    if let tail = try? Self.outputTail(fd, after: lastSize) {
                        lastSize = tail.size
                        await receive(tail.text)
                    }
                }
            }
        }
        let timedOut = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let timedOut = finished.wait(timeout: timeout.map { .now() + $0 } ?? .distantFuture) == .timedOut
                    if timedOut {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        finished.wait()
                    }
                    continuation.resume(returning: timedOut)
                }
            }
        } onCancel: {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        progress?.cancel()
        await progress?.value
        try Task.checkCancellation()
        if timedOut || process.terminationStatus != 0 || onOutput != nil {
            let tail = try Self.outputTail(fd)?.text ?? ""
            let diagnostic = arguments.contains("-j") ? Self.records(tail).last?["msg"] as? String ?? tail : tail
            if timedOut {
                let message = "\(URL(fileURLWithPath: path).lastPathComponent) \(arguments.first ?? "") timed out."
                throw ManagerError([message, diagnostic].filter { !$0.isEmpty }.joined(separator: "\n"))
            }
            guard process.terminationStatus == 0 else {
                throw ManagerError(diagnostic.isEmpty ? "Command exited with status \(process.terminationStatus)." : diagnostic)
            }
            return tail
        }
        try output.seek(toOffset: 0)
        return String(decoding: try output.readToEnd() ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func outputTail(_ fd: Int32, after previousSize: Int64 = -1) throws -> (size: Int64, text: String)? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let size = info.st_size
        guard size != previousSize else { return nil }
        let length = Int(min(size, 64 * 1024))
        let offset = size - Int64(length)
        var bytes = [UInt8](repeating: 0, count: length)
        // pread leaves the child's stdout/stderr write position intact.
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, offset) }
        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let text = String(decoding: bytes.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (size, offset > 0 ? "[Earlier output omitted]\n" + text : text)
    }

    private static func records(_ output: String) -> [[String: Any]] {
        output.split(whereSeparator: \.isNewline).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    private static func payload<T>(_ text: String, as type: T.Type) throws -> T {
        let records = records(text)
        if let record = records.last(where: { $0["raw"] != nil }), let value = record["raw"] as? T { return value }
        throw ManagerError((records.last?["msg"] as? String) ?? "DDEV returned an unreadable response.")
    }

    func projects() async throws -> [DDEVProject] {
        let output = try await run(["list", "-j", "--skip-hooks"], timeout: 30)
        let rows = try Self.payload(output, as: [[String: Any]].self)
        var projects = try rows.map(DDEVProject.init(row:)).sorted { $0.name < $1.name }
        var warnings = Self.records(output).filter { ["warning", "error"].contains($0["level"] as? String) }.compactMap { $0["msg"] as? String }
        // DDEV reports every project stopped when Docker is unreachable. Keep the registered rows visible.
        if projects.contains(where: { $0.status == "stopped" }), !projects.contains(where: { $0.isRunning }) {
            do {
                let version = try await run(["version", "-j"], timeout: 10)
                let info = try Self.payload(version, as: [String: Any].self)
                guard let docker = info["docker"] as? String, docker != "error", !docker.isEmpty else { throw ManagerError("Docker is unavailable.") }
            } catch {
                try Task.checkCancellation()
                warnings.append("Docker status unavailable: " + error.localizedDescription)
                for i in projects.indices where projects[i].status == "stopped" { projects[i].status = "unknown" }
            }
        }
        if !warnings.isEmpty {
            for i in projects.indices { projects[i].inventoryWarning = warnings.joined(separator: "\n") }
            if projects.isEmpty { throw ManagerError(warnings.joined(separator: "\n")) }
        }
        return projects
    }

    func details(for project: DDEVProject, includeExtras: Bool = true) async throws -> DDEVDetails {
        let directory = try projectDirectory(project)
        let text = try await run(["describe", "-j", "--skip-hooks"], directory: directory, timeout: 30)
        let raw = try Self.payload(text, as: [String: Any].self)
        guard raw["name"] as? String == project.name, let path = raw["approot"] as? String,
              LocalVolumes().resolveLocalPath(path) == directory.path else { throw ManagerError("The selected DDEV project has moved or changed.") }
        var base = DDEVDetails(raw: raw)
        base.warnings += Self.records(text).filter { ["warning", "error"].contains($0["level"] as? String) }.compactMap { $0["msg"] as? String }
        return includeExtras ? try await supplements(for: project, details: base) : base
    }

    func validatedDirectory(for project: DDEVProject, requireRunning: Bool = false, requireTYPO3: Bool = false) async throws -> URL {
        let projects = try await projects()
        guard let fresh = projects.first(where: { $0.id == project.id }),
              let original = project.directory, fresh.directory == original else {
            throw ManagerError("This DDEV project has moved or is no longer available. Select it again.")
        }
        guard !requireRunning || fresh.isRunning else { throw ManagerError("This DDEV project is no longer running.") }
        guard !requireTYPO3 || fresh.isTYPO3 else { throw ManagerError("This action requires a running TYPO3 project.") }
        return try projectDirectory(fresh)
    }

    private func projectDirectory(_ project: DDEVProject) throws -> URL {
        guard let directory = project.directory,
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(".ddev/config.yaml").path) else {
            throw ManagerError("The project folder or .ddev/config.yaml is no longer available: " + project.path)
        }
        return directory
    }

    private func snapshots(for project: DDEVProject, in directory: URL) async throws -> [[String: Any]] {
        let text = try await run(["snapshot", "--list", "-j"], directory: directory, timeout: 12)
        let rows = try Self.payload(text, as: [String: Any].self)
        guard let entries = rows[project.name] else { throw ManagerError("DDEV returned snapshots for a different project.") }
        if entries is NSNull { return [] }
        guard let snapshots = entries as? [[String: Any]] else { throw ManagerError("DDEV returned unreadable snapshots.") }
        return snapshots
    }

    func createVerifiedSnapshot(for project: DDEVProject, in directory: URL, beforePull: Bool,
                                onOutput: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        guard DDEVAction.validName(project.name) else { throw ManagerError("Select a registered DDEV project.") }
        let name = (beforePull ? "before-pull-" : "manual-") + UUID().uuidString.lowercased()
        let consequence = beforePull ? " Import stopped." : ""
        let success = "Created database snapshot " + name
        let output = try await run(["snapshot", "--name", name, "-j"], directory: directory) { text in
            if let message = Self.records(text).last?["msg"] as? String { onOutput(message) }
        }
        // A failed snapshot can exit zero and leave a partial file in the list.
        let records = Self.records(output)
        guard records.contains(where: { $0["level"] as? String == "info" && $0["msg"] as? String == success }) else {
            let reason = records.last?["msg"] as? String ?? output
            throw ManagerError("DDEV did not confirm the database snapshot.\(consequence)\n" + reason)
        }
        let entries = try await snapshots(for: project, in: directory)
        guard entries.contains(where: { entry in
            guard entry["Name"] as? String == name else { return false }
            // Newer DDEV versions also list snapshots belonging to sibling worktrees.
            if let path = entry["Path"], path as? String != name { return false }
            if let root = entry["SourceRoot"], LocalVolumes().resolveLocalPath(root as? String ?? "") != directory.path { return false }
            if let size = entry["Size"], (size as? Int ?? 0) <= 0 { return false }
            return true
        }) else {
            throw ManagerError("DDEV did not list a nonempty local snapshot named \(name) for \(project.name).\(consequence)")
        }
        return success
    }

    func supplements(for project: DDEVProject, details base: DDEVDetails) async throws -> DDEVDetails {
        var details = base
        let directory = try projectDirectory(project)
        if project.isRunning {
            do {
                let status = try await xdebug("status", project: project)
                details.xdebugEnabled = status.contains("xdebug enabled")
            } catch { details.warnings.append("Xdebug: " + error.localizedDescription) }
        } else if project.status == "stopped" {
            details.xdebugEnabled = false
        }
        if let enabled = details.xdebugEnabled {
            details.settings.append(DDEVField(label: "Xdebug", value: enabled ? "On" : "Off"))
        }
        try Task.checkCancellation()
        if details.hasDatabase && project.status != "unknown" {
            do {
                details.recordSnapshots(try await snapshots(for: project, in: directory))
            } catch { details.warnings.append("Snapshots: " + error.localizedDescription) }
        }
        try Task.checkCancellation()
        do {
            let text = try await run(["add-on", "list", "--installed", "-j"], directory: directory, timeout: 12)
            if !Self.records(text).contains(where: { ($0["msg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "No registered add-ons were found." }) {
                let list = try Self.payload(text, as: [[String: Any]].self)
                details.addons = list.compactMap { row in
                    guard let name = row["Name"] as? String else { return nil }
                    return DDEVAddon(name: name, version: row["Version"] as? String ?? "", repository: row["Repository"] as? String ?? "")
                }
            }
            if details.addons.contains(where: { $0.githubURL != nil }) {
                let catalog = try await run(["add-on", "list", "-j"], timeout: 12)
                let releases = try Self.payload(catalog, as: [[String: Any]].self)
                var versions: [String: String] = [:]
                for row in releases {
                    if let owner = row["user"] as? String, let repo = row["repo"] as? String, let tag = row["tag_name"] as? String {
                        versions[(owner + "/" + repo).lowercased()] = tag
                    }
                }
                for i in details.addons.indices where details.addons[i].githubURL != nil {
                    details.addons[i].checkRelease(versions[details.addons[i].repository.lowercased()])
                }
            }
        } catch { details.warnings.append("Add-ons: " + error.localizedDescription) }
        try Task.checkCancellation()
        return details
    }

    func setXdebug(_ enabled: Bool, for project: DDEVProject, onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        try await xdebug(enabled ? "on" : "off", project: project, onOutput: onOutput)
    }

    private func xdebug(_ mode: String, project: DDEVProject, onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        try await runInWebContainer(["/usr/local/lib/ddev/global-commands/web/xdebug", mode], project: project, onOutput: onOutput)
    }

    func runInWebContainer(_ arguments: [String], project: DDEVProject, onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        guard let docker = findExecutable("docker") else { throw ManagerError("Docker CLI not found.") }
        // Unlike ddev exec, Docker exec cannot implicitly start a project that stopped during the refresh.
        let directory = try projectDirectory(project)
        return try await execute(docker, ["exec", "ddev-\(project.name)-web"] + arguments, directory: directory, timeout: 15, onOutput: onOutput)
    }

    func sharedHealth(for projects: [DDEVProject]) async throws -> [DDEVField] {
        let text: String
        let docker: String
        do {
            guard let executable = findExecutable("docker") else { throw ManagerError("Docker CLI not found.") }
            docker = executable
            text = try await execute(docker, ["ps", "--all", "--filter", "name=^/ddev-router$", "--filter", "name=^/ddev-ssh-agent$",
                                              "--format", "{{.Names}}\t{{.Status}}"], directory: nil, timeout: 10)
        } catch {
            try Task.checkCancellation()
            return ["Router", "SSH agent"].map { DDEVField(label: $0, value: "Unknown · " + error.localizedDescription) }
        }
        var states: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2 { states[String(parts[0])] = String(parts[1]) }
        }
        for name in ["ddev-router", "ddev-ssh-agent"] {
            guard let state = states[name], state.contains("(unhealthy)") else { continue }
            let log = try? await execute(docker, ["inspect", "--format", "{{with .State.Health}}{{json .Log}}{{end}}", name], directory: nil, timeout: 5)
            if let log, let checks = (try? JSONSerialization.jsonObject(with: Data(log.utf8))) as? [[String: Any]],
               let message = checks.last?["Output"] as? String, !message.isEmpty {
                states[name] = state + " · " + message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        try Task.checkCancellation()
        let routerDisabled = !projects.isEmpty && projects.allSatisfy(\.routerDisabled)
        return [DDEVField(label: "Router", value: routerDisabled ? "disabled" : states["ddev-router"] ?? "stopped"),
                DDEVField(label: "SSH agent", value: states["ddev-ssh-agent"] ?? "No container")]
    }
}
