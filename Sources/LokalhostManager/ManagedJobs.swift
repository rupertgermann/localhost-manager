import Darwin
import Foundation
import ManagedLogCapture

struct ManagedRun: Codable {
    let serviceID: UUID
    var id = UUID()
    var identity: ProcessIdentity?
    // Oldest first. Older versions never enrolled their runs in log retention.
    var previousLogRuns: [UUID]?
    var label: String { "de.lokalhost-manager.\(serviceID.uuidString).\(id.uuidString)" }
}

struct ManagedStatus {
    let run: ManagedRun
    let identity: ProcessIdentity?
    let loaded: Bool
    let exitCode: Int?
    var listeners: [LocalListener] = []
    var observedBindings: Set<HostBinding> = []

    var isRunning: Bool { identity != nil }
    var description: String {
        if isRunning { return "Running" }
        if let exitCode { return exitCode == 0 ? "Exited" : "Error (\(exitCode))" }
        return "Stopped"
    }

    func owns(_ listener: LocalListener) -> Bool {
        guard let root = identity, let child = listener.identity, child.uid == root.uid,
              ProcessIdentity.read(child.pid) == child else { return false }
        var pid = child.pid
        while pid > 1 {
            if pid == root.pid { return ProcessIdentity.read(pid) == root }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == root.uid, info.pbi_ppid != pid else { return false }
            pid = pid_t(info.pbi_ppid)
        }
        return false
    }
}

enum ServiceAction: String {
    case start = "Starting…"
    case stop = "Stopping…"
    case restart = "Restarting…"
}

private final class ManagedJobBundle {}

struct ManagedJobs {
    let directory: URL
    var logLimit = 5 * 1024 * 1024
    var launchctlURL = URL(fileURLWithPath: "/bin/launchctl")
    private var domain: String { "gui/\(getuid())" }
    private func folder(_ service: UUID) -> URL {
        directory.appendingPathComponent("runs/\(service.uuidString)", isDirectory: true)
    }
    private func runFolder(_ run: ManagedRun) -> URL {
        folder(run.serviceID).appendingPathComponent(run.id.uuidString, isDirectory: true)
    }
    func log(_ run: ManagedRun, stderr: Bool) -> URL {
        runFolder(run).appendingPathComponent(stderr ? MANAGED_STDERR_LOG : MANAGED_STDOUT_LOG)
    }

    // launchctl print can include environment values. Only explicit status fields leave this function.
    private func launchctl(_ arguments: [String]) throws -> (Int32, String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = launchctlURL
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }

    func status(_ service: UUID, listeners: [LocalListener] = []) throws -> ManagedStatus? {
        let bytes: Data
        do { bytes = try Data(contentsOf: folder(service).appendingPathComponent("current.json")) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let run = try JSONDecoder().decode(ManagedRun.self, from: bytes)
        guard run.serviceID == service else { throw ManagerError("This run belongs to a different service.") }
        var state = try inspect(run)
        let portsFile = runFolder(run).appendingPathComponent("ports.json")
        do { state.observedBindings = try JSONDecoder().decode(Set<HostBinding>.self, from: Data(contentsOf: portsFile)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { }
        if state.isRunning {
            state.listeners = listeners.filter(state.owns)
            let active = Set(state.listeners.flatMap(\.bindings))
            if !active.isSubset(of: state.observedBindings) {
                state.observedBindings.formUnion(active)
                try JSONEncoder().encode(state.observedBindings).write(to: portsFile, options: .atomic)
            }
        }
        return state
    }

    private func inspect(_ run: ManagedRun, retryPID: Bool = true) throws -> ManagedStatus {
        let (code, output) = try launchctl(["print", "\(domain)/\(run.label)"])
        if code == 113 { return ManagedStatus(run: run, identity: nil, loaded: false, exitCode: nil) }
        guard code == 0 else { throw ManagerError("Could not read launchd status (code \(code)).") }
        let lines = output.components(separatedBy: "\n")
        func field(_ name: String) -> String? {
            let prefix = "\t\(name) = "
            return lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        var root: ProcessIdentity?
        if let pid = field("pid").flatMap(pid_t.init) {
            guard let identity = ProcessIdentity.read(pid), identity.uid == getuid(),
                  run.identity == nil || run.identity == identity else {
                // A short command can exit between launchctl print and proc_pidinfo.
                if retryPID { return try inspect(run, retryPID: false) }
                throw ManagerError("Could not verify the identity of the running process.")
            }
            root = identity
        } else if field("state") == "running" {
            throw ManagerError("launchd reports a running job without a verified process identity.")
        }
        return ManagedStatus(run: run, identity: root, loaded: true, exitCode: field("last exit code").flatMap(Int.init))
    }

    func bootout(_ run: ManagedRun) throws {
        let (code, _) = try launchctl(["bootout", "\(domain)/\(run.label)"])
        guard code == 0 || code == 113 else { throw ManagerError("launchd could not remove this job (code \(code)).") }
    }

    private func save(_ run: ManagedRun, in home: URL) throws {
        try JSONEncoder().encode(run).write(to: home.appendingPathComponent("current.json"), options: .atomic)
    }

    /// Returns a warning if the action finished with a port conflict or a stale predecessor record.
    @discardableResult
    func perform(_ action: ServiceAction, row: ServiceRow, services: [ServiceRecord] = []) async throws -> String? {
        if let error = row.controlError { throw ManagerError(error) }
        guard let service = row.record else {
            guard action == .stop, let listener = row.listener else { throw ManagerError("No confirmed start profile.") }
            try await ExternalProcess.stop(listener)
            return nil
        }
        let (home, homeFD) = try openServiceFolder(service.id)
        defer { close(homeFD) }
        let lock = openat(homeFD, "action.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw ManagerError("Could not acquire the action lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("Another action is in progress for this service.") }
        let guardFile = home.appendingPathComponent("predecessor.json")
        let listeners = try await ListenerInventory.currentListeners(includeDirectories: action == .start)
        let state = try status(service.id, listeners: listeners)
        let configuration = action == .stop ? nil : try configuration(for: service)
        let predecessor: Predecessor
        if action == .start {
            guard state?.isRunning != true else { throw ManagerError("This service is already running.") }
            predecessor = try previousExecution(service, state, listeners, services: services, file: guardFile)
        } else if let shown = row.managed, shown.isRunning {
            predecessor = try await stopManaged(shown, current: state, listeners: listeners, restarting: action == .restart, file: guardFile)
        } else {
            guard state?.isRunning != true, let listener = row.listener, let identity = listener.identity,
                  identity == service.lastIdentity else {
                throw ManagerError("The process identity is unclear. Confirm the current service again.")
            }
            predecessor = try await stopExternal(listener, identity, restarting: action == .restart, file: guardFile)
        }
        try predecessor.checkEnded()
        do { try predecessor.checkPorts(try await ListenerInventory.currentListeners()) }
        catch where action == .stop && row.managed?.isRunning == true {
            return "Run stopped. \(error.localizedDescription)"
        }
        guard let configuration else { return nil }
        if action == .start {
            try JSONEncoder().encode(predecessor).write(to: guardFile, options: .atomic)
        }
        if let state, state.loaded, !state.isRunning { try bootout(state.run) }
        try launch(service.id, configuration, previous: state?.run, home: home, homeFD: homeFD)
        // The established run's own observed bindings now guard the next start.
        if unlinkat(homeFD, guardFile.lastPathComponent, 0) != 0 && errno != ENOENT {
            return "Run started. Could not clear the previous run’s port checks."
        }
        return nil
    }

    private func previousExecution(_ service: ServiceRecord, _ state: ManagedStatus?, _ listeners: [LocalListener], services: [ServiceRecord], file: URL) throws -> Predecessor {
        var previous: Predecessor
        do { previous = try JSONDecoder().decode(Predecessor.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            previous = Predecessor(processes: [], ports: [])
        }
        if let identity = service.lastIdentity { previous.processes.insert(identity) }
        if let adopted = service.externalSupervisor, ProcessIdentity.read(adopted.pid) == adopted {
            throw ManagerError("The parent process or watcher is still running.")
        }
        previous.ports.formUnion(service.externalPorts ?? [])
        previous.ports.formUnion(state?.observedBindings ?? [])
        if let executable = service.executable {
            var candidates = listeners.filter {
                guard !$0.hasNetworkDirectory else { return false }
                return ($0.directory == service.directory && ($0.executable == nil || $0.executable == executable)) ||
                ($0.directory == nil && $0.executable == executable)
            }
            for other in services where other.id != service.id && !candidates.isEmpty {
                let run = try status(other.id)
                candidates.removeAll { listener in
                    if run?.owns(listener) == true { return true }
                    guard let identity = listener.identity, identity == other.lastIdentity else { return false }
                    return ProcessIdentity.read(identity.pid) == identity
                }
            }
            if !candidates.isEmpty {
                throw ManagerError("A matching external service is running in this project. Confirm its identity first.")
            }
        }
        return previous
    }

    private func stopManaged(_ shown: ManagedStatus, current state: ManagedStatus?, listeners: [LocalListener],
                             restarting: Bool, file: URL) async throws -> Predecessor {
        guard let state, let root = state.identity, root == shown.identity, shown.run.id == state.run.id else {
            throw ManagerError("The displayed run has changed.")
        }
        if state.listeners.contains(where: { LocalListener.isDockerForwarder($0.executable) }) {
            throw ManagerError(LocalListener.dockerControlError)
        }
        let owned = Set(state.listeners.compactMap(\.identity))
        var previous = Predecessor(processes: try Predecessor.tree(root).union(owned), ports: shown.observedBindings.union(state.observedBindings))
        if getpgid(root.pid) == root.pid { previous.processGroup = root.pid }
        if restarting {
            for listener in shown.listeners {
                guard state.listeners.contains(where: { $0.identity == listener.identity && Set($0.bindings) == Set(listener.bindings) }) else {
                    throw ManagerError("The listener or its bindings have changed.")
                }
            }
            try previous.checkPorts(listeners, excluding: owned)
        }
        try JSONEncoder().encode(previous).write(to: file, options: .atomic)
        try bootout(state.run)
        let deadline = ContinuousClock.now + .seconds(8)
        while previous.hasLiveProcesses, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard !(try inspect(state.run)).loaded else { throw ManagerError("launchd has not yet removed the previous run.") }
        return previous
    }

    private func stopExternal(_ listener: LocalListener, _ identity: ProcessIdentity, restarting: Bool, file: URL) async throws -> Predecessor {
        var previous = Predecessor(processes: try Predecessor.tree(identity), ports: Set(listener.bindings),
                                   supervisor: try Predecessor.supervisor(of: identity))
        try JSONEncoder().encode(previous).write(to: file, options: .atomic)
        if restarting { try previous.checkSupervisor() }
        try await ExternalProcess.stop(listener)
        if !restarting { previous.supervisor = nil }
        return previous
    }

    private func configuration(for service: ServiceRecord) throws -> [String: Any] {
        guard let path = service.directory, path.hasPrefix("/"),
              let command = service.startCommand, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ManagerError("Confirm the working directory and start command.")
        }
        let volumes = LocalVolumes()
        guard let workingDirectory = volumes.resolveLocalPath(path) else {
            throw ManagerError("Choose a working directory on a local filesystem.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ManagerError("Working directory not found: \(path)")
        }
        var env = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        if let envFile = service.envFile, !envFile.isEmpty {
            let url = URL(fileURLWithPath: envFile, isDirectory: false,
                          relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true))
            guard let localPath = volumes.resolveLocalPath(url.path) else {
                throw ManagerError("Choose an environment file on a local filesystem.")
            }
            let data: String
            do { data = try String(contentsOfFile: localPath, encoding: .utf8) }
            catch { throw ManagerError("Environment file missing, unreadable or not UTF-8: \(url.path)") }
            env.merge(try ManagedEnvironment.parse(data)) { _, custom in custom }
        }

        let bundle = Bundle(for: ManagedJobBundle.self)
        let app = bundle.bundleURL.pathExtension == "xctest"
            ? bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("LokalhostManager") : bundle.executableURL
        guard let app, FileManager.default.isExecutableFile(atPath: app.path) else {
            throw ManagerError("Could not locate the Localhost Manager executable.")
        }
        return ["ProgramArguments": [app.path, Application.captureArgument, String(logLimit), command], "WorkingDirectory": workingDirectory,
                "EnvironmentVariables": env, "RunAtLoad": false, "KeepAlive": false]
    }

    /// Only unlink regular files carrying this run's capture marker. A directory can also
    /// contain port snapshots or user files, so never remove a run directory recursively.
    private func removeCapturedLogs(in homeFD: Int32, run: UUID) -> Bool {
        let folder = openat(homeFD, run.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { return errno == ENOENT }
        defer { close(folder) }
        let marker = Array(run.uuidString.utf8)
        var complete = true
        for name in [MANAGED_STDOUT_LOG, MANAGED_STDERR_LOG] {
            var entry = stat()
            guard fstatat(folder, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { complete = false }
                continue
            }
            guard entry.st_mode & S_IFMT == S_IFREG else { continue }
            let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { complete = false; continue }
            defer { close(file) }
            var value = [UInt8](repeating: 0, count: marker.count)
            let count = fgetxattr(file, MANAGED_CAPTURE_MARKER, &value, value.count, 0, 0)
            guard count == marker.count, value == marker else {
                if count < 0 && errno != ENOATTR && errno != ERANGE { complete = false }
                continue
            }
            if unlinkat(folder, name, 0) != 0 && errno != ENOENT { complete = false }
        }
        return complete
    }

    // The configured data directory may be an alias. Capture and retention use the same
    // physical base, and neither follows links within the managed runs hierarchy.
    private func openServiceFolder(_ service: UUID) throws -> (URL, Int32) {
        let volumes = LocalVolumes()
        guard let configured = volumes.resolveLocalPath(directory.path) else {
            throw ManagerError("Choose a data directory on a local filesystem.")
        }
        if !FileManager.default.fileExists(atPath: configured) {
            try FileManager.default.createDirectory(atPath: configured, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard let physical = volumes.resolveLocalPath(configured) else { throw ManagerError("Could not resolve the data directory.") }
        var path = URL(fileURLWithPath: physical, isDirectory: true)
        var fd = open(physical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw ManagerError("Could not open the data directory.") }
        for component in ["runs", service.uuidString] {
            guard mkdirat(fd, component, 0o700) == 0 || errno == EEXIST else {
                close(fd)
                throw ManagerError("Could not create the run directory.")
            }
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(fd)
            guard child >= 0 else { throw ManagerError("Could not open the run directory.") }
            fd = child
            path.appendPathComponent(component, isDirectory: true)
        }
        return (path, fd)
    }

    private func launch(_ service: UUID, _ configuration: [String: Any], previous: ManagedRun?, home: URL, homeFD: Int32) throws {
        let fm = FileManager.default
        var history = previous?.previousLogRuns ?? []
        var entry = stat()
        if let previous, previous.previousLogRuns != nil,
           lstat(log(previous, stderr: false).path, &entry) == 0 || lstat(log(previous, stderr: true).path, &entry) == 0 {
            // A recorded launch interrupted before capture started has no logs to retain.
            history.append(previous.id)
        }
        var run = ManagedRun(serviceID: service, previousLogRuns: history)
        let jobFolder = home.appendingPathComponent(run.id.uuidString, isDirectory: true)
        guard mkdirat(homeFD, run.id.uuidString, 0o700) == 0 else { throw ManagerError("Could not create the new run directory.") }
        let plist = jobFolder.appendingPathComponent("job.plist")
        var job = configuration
        job["Label"] = run.label
        guard let arguments = job["ProgramArguments"] as? [String] else { throw ManagerError("Missing start command.") }
        job["ProgramArguments"] = arguments + [jobFolder.path]
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist, options: .atomic)
        defer { try? fm.removeItem(at: plist) }
        try save(run, in: home) // Write the label before launchd can start a process, including on app termination.
        let expired = history.dropLast(3)
        if !expired.isEmpty {
            // Publish the new run first. Interrupted cleanup can safely retry on the next start.
            let retry = expired.filter { !removeCapturedLogs(in: homeFD, run: $0) }
            run.previousLogRuns = retry + history.suffix(3)
            try save(run, in: home)
        }
        let (bootstrap, _) = try launchctl(["bootstrap", domain, plist.path])
        guard bootstrap == 0 else { throw ManagerError("launchd could not load the user job (code \(bootstrap)).") }
        let (kickstart, output) = try launchctl(["kickstart", "-p", "\(domain)/\(run.label)"])
        guard kickstart == 0 else { throw ManagerError("launchd could not start the service (code \(kickstart)).") }
        let pid = pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines))
        let deadline = ContinuousClock.now + .seconds(8)
        let stderr = jobFolder.appendingPathComponent(MANAGED_STDERR_LOG)
        // The dyld startup of a cold executable can outlast the shell's early-exit window.
        // Capture creates stderr last. Wait for this startup milestone before checking for an early exit.
        while !fm.fileExists(atPath: stderr.path), ContinuousClock.now < deadline {
            if let pid, kill(pid, 0) < 0 && errno == ESRCH { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.35)
        let state = try inspect(run)
        if let identity = state.identity {
            guard pid == nil || pid == identity.pid else { throw ManagerError("The launchd process has changed.") }
            run.identity = identity
            try save(run, in: home)
            guard fm.fileExists(atPath: stderr.path) else {
                throw ManagerError("launchd started the run, but its log capture is still initializing. Check the service status.")
            }
        }
        if let code = state.exitCode, !state.isRunning, code != 0 {
            let reason = code == 127 ? "Program not found" : code == 126 ? "Program is not executable" : "Command exited early"
            throw ManagerError("Start failed: \(reason) (exit code \(code)).")
        }
    }
}
