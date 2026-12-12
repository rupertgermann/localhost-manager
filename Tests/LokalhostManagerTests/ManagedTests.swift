import XCTest
@testable import LokalhostManager

final class ManagedTests: XCTestCase {
    private let listenerUntilFinished = #"exec /usr/bin/perl -MIO::Socket::INET -e 'my $s=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>0,Listen=>1) or die; until (-e "finish") { select undef, undef, undef, 0.05 }'"#

    // A failed start can already have registered a label, even before status can verify its PID.
    private func bootoutFixture(_ service: ServiceRecord, in jobs: ManagedJobs) {
        let file = jobs.directory.appendingPathComponent("runs/\(service.id.uuidString)/current.json")
        guard let data = try? Data(contentsOf: file),
              let run = try? JSONDecoder().decode(ManagedRun.self, from: data), run.serviceID == service.id else { return }
        _ = try? jobs.bootout(run)
        // launchd can still report the exiting PID briefly after bootout returns.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let state = try? jobs.status(service.id), !state.loaded { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(try jobs.status(service.id)?.loaded, false)
    }

    private func assertReachable(_ port: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-z", "-w", "1", "127.0.0.1", String(port)]
        try client.run()
        client.waitUntilExit()
        XCTAssertEqual(client.terminationStatus, 0, file: file, line: line)
    }

    private func waitForListener(_ service: ServiceRecord, in jobs: ManagedJobs) async throws -> ManagedStatus {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let inventory = try await ListenerInventory.scan()
            let state = try XCTUnwrap(try jobs.status(service.id, listeners: inventory.listeners))
            if !state.listeners.isEmpty { return state }
            guard state.isRunning, ContinuousClock.now < deadline else {
                let stderr = try? String(contentsOf: jobs.log(state.run, stderr: true))
                throw ManagerError("No listener for \(service.name) (\(state.description), \(inventory.visibility)). \(inventory.warning ?? "") \(stderr ?? "")")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @discardableResult
    private func waitForOutput(_ expected: String, at file: URL) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            if case let .output(output, _) = FileLog.read(path: file.path), output.contains(expected) { return output }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw ManagerError("Timed out waiting for \(expected) in \(file.lastPathComponent).")
    }

    private func waitForExit(_ service: ServiceRecord, in jobs: ManagedJobs) async throws -> ManagedStatus {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let state = try XCTUnwrap(try jobs.status(service.id))
            if !state.isRunning { return state }
            guard ContinuousClock.now < deadline else { throw ManagerError("Timed out waiting for \(service.name) to exit.") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testManagedLogsStayBoundedWithoutManagerAndKeepFinalOutputAndExitCode() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt launchd.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Log Capture \(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = #"""
        while [ ! -f go ]; do /bin/sleep 0.05; done
        /usr/bin/perl -e 'for (1..200) { print STDOUT "o" x 65536; print STDERR "e" x 65536 }'
        printf 'live stdout\n'
        printf 'live stderr\n' >&2
        touch ready
        while [ ! -f finish ]; do /bin/sleep 0.05; done
        printf 'final stdout\n'
        printf 'final stderr\n' >&2
        exit 42
        """#
        let service = ServiceRecord(name: "Output", directory: folder.path, startCommand: script)
        defer { bootoutFixture(service, in: ManagedJobs(directory: folder)) }
        try await ManagedJobs(directory: folder).perform(.start, row: ServiceRow(record: service))
        try Data().write(to: folder.appendingPathComponent("go"))
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("ready").path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let reopened = ManagedJobs(directory: folder)
        let live = try XCTUnwrap(try reopened.status(service.id))
        XCTAssertTrue(live.isRunning)
        for stderr in [false, true] {
            let file = reopened.log(live.run, stderr: stderr)
            let tail = stderr ? "live stderr\n" : "live stdout\n"
            let visible = try await waitForOutput(tail, at: file)
            XCTAssertTrue(visible.hasSuffix(tail))
            XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 5 * 1024 * 1024)
        }
        try Data().write(to: folder.appendingPathComponent("finish"))
        let state = try await waitForExit(service, in: reopened)
        XCTAssertEqual(state.exitCode, 42)
        for stderr in [false, true] {
            let path = reopened.log(state.run, stderr: stderr)
            let size = try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber
            XCTAssertLessThanOrEqual(try XCTUnwrap(size).intValue, 5 * 1024 * 1024)
            let tail = stderr ? "live stderr\nfinal stderr\n" : "live stdout\nfinal stdout\n"
            guard case let .output(output, _) = FileLog.read(path: path.path) else { return XCTFail("Missing output") }
            XCTAssertTrue(output.hasSuffix(tail))
            XCTAssertTrue(output.dropLast(tail.count).allSatisfy { $0 == (stderr ? "e" : "o") })
        }
    }

    func testFailedBootstrapKeepsFormerPortsAfterServiceExitsOnItsOwn() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt launchd.")
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Port history \(UUID())")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let service = ServiceRecord(name: "Port history", directory: folder.path, startCommand: listenerUntilFinished)
        let jobs = ManagedJobs(directory: folder)
        defer { bootoutFixture(service, in: jobs) }
        try await jobs.perform(.start, row: ServiceRow(record: service))
        let state = try await waitForListener(service, in: jobs)
        let port = try XCTUnwrap(state.observedBindings.first?.port)
        try Data().write(to: folder.appendingPathComponent("finish"))
        let exited = try await waitForExit(service, in: jobs)
        XCTAssertEqual(exited.exitCode, 0)

        let shim = folder.appendingPathComponent("launchctl")
        try "#!/bin/sh\n[ \"$1\" = bootstrap ] && exit 5\nexec /bin/launchctl \"$@\"\n"
            .write(to: shim, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)
        do {
            try await ManagedJobs(directory: folder, launchctlURL: shim).perform(.start, row: ServiceRow(record: service))
            XCTFail("Bootstrap should have failed")
        } catch { XCTAssertTrue(error.localizedDescription.contains("could not load the user job (code 5)"), error.localizedDescription) }

        let replacement = try ListenerFixture(port: port)
        defer { replacement.close() }
        do {
            try await ManagedJobs(directory: folder).perform(.start, row: ServiceRow(record: service))
            XCTFail("A different process now owns the port")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Port \(port) still in use"), error.localizedDescription) }
        try assertReachable(port)
    }

    func testEstablishedRunRetiresPortsFromEarlierRuns() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt launchd.")
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Changing ports \(UUID())")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let jobs = ManagedJobs(directory: folder)
        var service = ServiceRecord(name: "Changing ports", directory: folder.path, startCommand: listenerUntilFinished)
        defer { bootoutFixture(service, in: jobs) }
        try await jobs.perform(.start, row: ServiceRow(record: service))
        let first = try await waitForListener(service, in: jobs)
        let firstPort = try XCTUnwrap(first.observedBindings.first?.port)
        let finish = folder.appendingPathComponent("finish")
        try Data().write(to: finish)
        _ = try await waitForExit(service, in: jobs)
        try files.removeItem(at: finish)

        service.startCommand = "while [ ! -f bind ]; do /bin/sleep 0.05; done\n" + listenerUntilFinished
        try await jobs.perform(.start, row: ServiceRow(record: service))
        let newOwner = try ListenerFixture(port: firstPort)
        defer { newOwner.close() }
        try Data().write(to: folder.appendingPathComponent("bind"))
        let second = try await waitForListener(service, in: jobs)
        XCTAssertNotEqual(try XCTUnwrap(second.observedBindings.first?.port), firstPort)
        try Data().write(to: finish)
        _ = try await waitForExit(service, in: jobs)
        service.startCommand = "exit 0"
        do {
            try await ManagedJobs(directory: folder).perform(.start, row: ServiceRow(record: service))
        } catch { XCTFail("An earlier run's port still blocked Start: \(error.localizedDescription)") }
        try assertReachable(firstPort)
    }

    func testManagedRunsKeepThreeCompletedLogsAndPreserveUnownedFiles() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt launchd.")
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Log retention \(UUID())")
        let external = folder.appendingPathComponent("external.log")
        let service = ServiceRecord(name: "History", directory: folder.path,
                                    startCommand: "printf '%01024dout' 1; printf '%01024derr' 2 >&2")
        let storage = folder.appendingPathComponent("storage")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        let alias = folder.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: storage)
        let jobs = ManagedJobs(directory: alias, logLimit: 256)
        let legacy = ManagedRun(serviceID: service.id)
        let legacyLog = jobs.log(legacy, stderr: false)
        try fm.createDirectory(at: legacyLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        defer { bootoutFixture(service, in: jobs) }
        let current = legacyLog.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("current.json")
        try JSONEncoder().encode(legacy).write(to: current)
        try Data("legacy".utf8).write(to: legacyLog)
        try Data("external".utf8).write(to: external)
        var runs: [ManagedRun] = []
        for iteration in 0..<7 {
            try await jobs.perform(.start, row: ServiceRow(record: service))
            let finished = try await waitForExit(service, in: jobs)
            XCTAssertEqual(finished.exitCode, 0)
            let run = finished.run
            runs.append(run)
            let out = jobs.log(run, stderr: false), err = jobs.log(run, stderr: true)
            XCTAssertTrue(try String(contentsOf: out).hasSuffix("out"))
            XCTAssertTrue(try String(contentsOf: err).hasSuffix("err"))
            XCTAssertLessThanOrEqual(try Data(contentsOf: out).count, 256)
            XCTAssertLessThanOrEqual(try Data(contentsOf: err).count, 256)
            if iteration == 0 {
                try fm.removeItem(at: out)
                try fm.createSymbolicLink(at: out, withDestinationURL: external)
                try Data("user data".utf8).write(to: err.deletingLastPathComponent().appendingPathComponent("notes"))
                try Data("[]".utf8).write(to: err.deletingLastPathComponent().appendingPathComponent("ports.json"))
            } else if iteration == 1 {
                try fm.removeItem(at: out)
                try Data("replacement".utf8).write(to: out)
            } else if iteration == 3 {
                let first = jobs.log(runs[0], stderr: false).deletingLastPathComponent()
                let moved = folder.appendingPathComponent("moved run")
                try fm.moveItem(at: first, to: moved)
                try fm.createSymbolicLink(at: first, withDestinationURL: moved)
            } else if iteration == 4 {
                let first = jobs.log(runs[0], stderr: false).deletingLastPathComponent()
                let moved = folder.appendingPathComponent("moved run")
                XCTAssertTrue(fm.fileExists(atPath: moved.appendingPathComponent("stderr.log").path))
                try fm.removeItem(at: first)
                try fm.moveItem(at: moved, to: first)
            } else if iteration == 5 {
                // A quit between saving the next label and bootstrapping it produces no output.
                try jobs.bootout(run)
                let interrupted = ManagedRun(serviceID: service.id, previousLogRuns: runs.suffix(4).map(\.id))
                try JSONEncoder().encode(interrupted).write(to: current, options: .atomic)
            }
        }
        XCTAssertEqual(try String(contentsOf: legacyLog), "legacy")
        XCTAssertEqual(try String(contentsOf: external), "external")
        let first = jobs.log(runs[0], stderr: false)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: first.path), external.path)
        XCTAssertEqual(try String(contentsOf: first.deletingLastPathComponent().appendingPathComponent("notes")), "user data")
        XCTAssertEqual(try String(contentsOf: first.deletingLastPathComponent().appendingPathComponent("ports.json")), "[]")
        XCTAssertEqual(try String(contentsOf: jobs.log(runs[1], stderr: false)), "replacement")
        for (index, run) in runs.enumerated() {
            XCTAssertEqual(fm.fileExists(atPath: jobs.log(run, stderr: true).path), index >= 3)
            if index >= 2 { XCTAssertEqual(fm.fileExists(atPath: jobs.log(run, stderr: false).path), index >= 3) }
        }
        let reopened = ManagedJobs(directory: storage)
        let last = try XCTUnwrap(try reopened.status(service.id))
        XCTAssertEqual(last.run.id, runs.last?.id)
        XCTAssertEqual(last.exitCode, 0)
    }

    func testEnvValuesAreLiteralAndParseErrorsHideSecrets() throws {
        let env = try ManagedEnvironment.parse("# local\nTOKEN='$(echo abc)'\nEMPTY=\nWITH_EQUALS=a=b\n")
        XCTAssertEqual(env, ["TOKEN": "$(echo abc)", "EMPTY": "", "WITH_EQUALS": "a=b"])
        XCTAssertThrowsError(try ManagedEnvironment.parse("A=ok\nSECRET VALUE")) {
            XCTAssertTrue($0.localizedDescription.contains("line 2"))
            XCTAssertFalse($0.localizedDescription.contains("SECRET"))
        }
    }

    func testMissingEnvAndMissingProgramHaveDistinctStartErrors() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt eine lokale macOS-GUI-Anmeldung mit launchd.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Start Errors \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let jobs = ManagedJobs(directory: folder)
        var record = ServiceRecord(name: "Fehlstart", directory: folder.path, startCommand: "./missing-program", envFile: "missing.env")
        do {
            try await jobs.perform(.start, row: ServiceRow(record: record))
            XCTFail("Start sollte fehlschlagen.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("missing.env"), error.localizedDescription) }
        XCTAssertNil(try jobs.status(record.id))
        record.envFile = nil
        defer { bootoutFixture(record, in: jobs) }
        do {
            try await jobs.perform(.start, row: ServiceRow(record: record))
            XCTFail("Start sollte fehlschlagen.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Program not found"), error.localizedDescription) }
        XCTAssertEqual(try jobs.status(record.id)?.exitCode, 127)
    }

    func testTransientJobSurvivesManagerRecreationAndDoesNotAutostart() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt eine lokale macOS-GUI-Anmeldung mit launchd.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Managed Test \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let interpreter = folder.appendingPathComponent("project interpreter")
        let script = #"""
        #!/usr/bin/perl
        use IO::Socket::INET;
        $|=1;
        my $s=IO::Socket::INET->new(LocalAddr=>'127.0.0.1', LocalPort=>0, Listen=>1) or die;
        print "$ENV{MARK} ".$s->sockport."\n";
        while (my $client=$s->accept) { print STDERR "after reopen\n"; close $client }
        """#
        try script.write(to: interpreter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: interpreter.path)
        try "MARK=managed-start".write(to: folder.appendingPathComponent("test.env"), atomically: true, encoding: .utf8)
        let record = ServiceRecord(name: "API", directory: folder.path, startCommand: "'./project interpreter'; exit $?", envFile: "test.env")
        let data = folder.appendingPathComponent("Private Data", isDirectory: true)
        let jobs = ManagedJobs(directory: data)
        defer { bootoutFixture(record, in: jobs) }
        try await jobs.perform(.start, row: ServiceRow(record: record))
        let state = try XCTUnwrap(try jobs.status(record.id))
        defer { _ = try? jobs.bootout(state.run) }
        XCTAssertTrue(state.isRunning)
        do {
            try await jobs.perform(.start, row: ServiceRow(record: record))
            XCTFail("Der Dienst läuft bereits")
        } catch { XCTAssertTrue(error.localizedDescription.contains("running")) }
        let reopened = ManagedJobs(directory: data)
        let ready = try await waitForListener(record, in: reopened)
        let rows = Catalog(services: [record]).rows(for: ready.listeners, managed: [record.id: ready])
        let row = try XCTUnwrap(rows.first { $0.record?.id == record.id })
        let port = try XCTUnwrap(row.listener?.bindings.first?.port)
        XCTAssertNotEqual(state.identity?.pid, row.listener?.pid)
        let started = try await waitForOutput("managed-start \(port)", at: reopened.log(state.run, stderr: false))
        XCTAssertEqual(started.trimmingCharacters(in: .whitespacesAndNewlines), "managed-start \(port)")
        try assertReachable(port)
        try await waitForOutput("after reopen", at: reopened.log(state.run, stderr: true))
        try "MARK=second-run".write(to: folder.appendingPathComponent("test.env"), atomically: true, encoding: .utf8)
        let attempts = await withTaskGroup(of: Result<Void, Error>.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { try await reopened.perform(.restart, row: row); return .success(()) }
                    catch { return .failure(error) }
                }
            }
            var outcomes: [Result<Void, Error>] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        XCTAssertEqual(attempts.filter { if case .success = $0 { return true }; return false }.count, 1)
        XCTAssertTrue(attempts.contains { if case let .failure(error) = $0 { return error.localizedDescription.contains("action") }; return false })
        let next = try await waitForListener(record, in: reopened)
        XCTAssertNotEqual(state.run.id, next.run.id)
        do {
            try await reopened.perform(.stop, row: row)
            XCTFail("Eine veraltete Zeile darf den neuen Lauf nicht beenden.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("run has changed"), error.localizedDescription) }
        XCTAssertEqual(try reopened.status(record.id)?.identity, next.identity)
        XCTAssertNil(ProcessIdentity.read(try XCTUnwrap(row.listener?.pid)))
        let restarted = try await waitForOutput("second-run ", at: reopened.log(next.run, stderr: false))
        XCTAssertTrue(restarted.hasPrefix("second-run "))
        XCTAssertTrue(try String(contentsOf: reopened.log(state.run, stderr: false)).hasPrefix("managed-start "))
        let nextRow = ServiceRow(record: record, listener: next.listeners.first, managed: next)
        try await reopened.perform(.stop, row: nextRow)
        XCTAssertNil(ProcessIdentity.read(try XCTUnwrap(next.identity?.pid)))
        XCTAssertNil(ProcessIdentity.read(try XCTUnwrap(nextRow.listener?.pid)))
        let cold = try XCTUnwrap(try reopened.status(record.id))
        XCTAssertFalse(cold.isRunning)
        XCTAssertEqual(cold.run.id, next.run.id)
        let conflict = try ListenerFixture(port: try XCTUnwrap(nextRow.bindings.first?.port))
        defer { conflict.close() }
        do {
            try await reopened.perform(.start, row: ServiceRow(record: record, managed: cold))
            XCTFail("Port wurde inzwischen anderweitig belegt")
        } catch { XCTAssertTrue(error.localizedDescription.contains("in use"), error.localizedDescription) }
        XCTAssertTrue(conflict.process.isRunning)
        XCTAssertEqual(try reopened.status(record.id)?.run.id, next.run.id)
        XCTAssertTrue(try String(contentsOf: reopened.log(state.run, stderr: true)).contains("after reopen"))
    }
    func testTwoProfilesWithSameExecutableAndFolderCanRunIndependently() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt launchd.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = physicalDirectory(folder.deletingLastPathComponent().path) + "/" + folder.lastPathComponent
        let jobs = ManagedJobs(directory: folder)
        let command = #"exec /usr/bin/perl -MIO::Socket::INET -e 'my $s=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>0,Listen=>1) or die; sleep 60'"#
        let first = ServiceRecord(name: "Frontend", directory: directory, startCommand: command)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { bootoutFixture(first, in: jobs) }
        try await jobs.perform(.start, row: ServiceRow(record: first))
        let state = try await waitForListener(first, in: jobs)
        let executable = try XCTUnwrap(state.listeners.first?.executable)
        let second = ServiceRecord(name: "API", directory: directory, startCommand: command, executable: executable)
        defer { bootoutFixture(second, in: jobs) }
        do {
            try await jobs.perform(.start, row: ServiceRow(record: second))
            XCTFail("Ein nicht zugeordneter passender Prozess muss den Start blockieren.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("external service"), error.localizedDescription) }
        try await jobs.perform(.start, row: ServiceRow(record: second), services: [first, second])
        let api = try await waitForListener(second, in: jobs)
        XCTAssertEqual(api.listeners.count, 1)
        XCTAssertNotEqual(try XCTUnwrap(api.identity), state.identity)
        try await jobs.perform(.stop, row: ServiceRow(record: second, managed: api))
        XCTAssertEqual(try jobs.status(first.id)?.identity, state.identity)
    }

    @MainActor
    func testRefreshedRowAllowsStopButRefusesRestartWhenChildPortWasTakenOver() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt eine lokale macOS-GUI-Anmeldung mit launchd.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = ManagedJobs(directory: directory)
        let script = #"/usr/bin/perl -MIO::Socket::INET -e 'my $s=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>0,Listen=>1) or die; sleep 90'; sleep 90"#
        let service = ServiceRecord(name: "Starter", directory: directory.path, startCommand: script)
        defer { bootoutFixture(service, in: jobs) }
        try await jobs.perform(.start, row: ServiceRow(record: service))
        let state = try await waitForListener(service, in: jobs)
        let child = try XCTUnwrap(state.listeners.first)
        try await ExternalProcess.stop(child)
        let replacement = try ListenerFixture(port: try XCTUnwrap(child.bindings.first?.port))
        defer { replacement.close() }
        try Catalog(services: [service]).write(to: directory.appendingPathComponent("catalog.json"))
        let store = AppStore(dataDirectory: directory)
        await store.load()
        let rows = store.catalog.rows(for: store.inventory.listeners, managed: store.managed)
        let row = try XCTUnwrap(rows.first { $0.record?.id == service.id })
        XCTAssertEqual(row.managed?.identity, state.identity)
        XCTAssertTrue(row.bindings.isEmpty)
        do {
            try await jobs.perform(.restart, row: row)
            XCTFail("Portübernahme muss Neustart sperren.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("in use"), error.localizedDescription) }
        let after = try XCTUnwrap(try jobs.status(service.id))
        XCTAssertEqual(after.identity, state.identity)
        XCTAssertTrue(replacement.process.isRunning)

        await store.perform(.stop, row: row)
        XCTAssertEqual(store.managed[service.id]?.isRunning, false)
        XCTAssertEqual(store.managed[service.id]?.loaded, false)
        XCTAssertNil(ProcessIdentity.read(try XCTUnwrap(state.identity?.pid)))
        let message = try XCTUnwrap(store.message)
        XCTAssertTrue(message.contains("Run stopped"), message)
        XCTAssertTrue(message.contains("Port \(replacement.port) still in use"), message)
        XCTAssertTrue(replacement.process.isRunning)
        try assertReachable(replacement.port)
    }

    func testConfirmedStandaloneListenerCanRestartAsManagedService() async throws {
        guard ProcessInfo.processInfo.environment["LOKALHOST_TEST_LAUNCHD"] == "1" else {
            throw XCTSkip("Benötigt eine lokale macOS-GUI-Anmeldung mit launchd.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = ManagedJobs(directory: directory)
        let command = #"exec /usr/bin/perl -MIO::Socket::INET -e 'my $s=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>0,Listen=>1) or die; sleep 90'"#
        let original = ServiceRecord(name: "Terminalersatz", directory: directory.path, startCommand: command)
        // A standalone launchd listener has no live supervisor between it and launchd.
        // This is also the on-disk layout produced by older versions of the app.
        let legacy = ManagedRun(serviceID: original.id)
        let runDirectory = jobs.log(legacy, stderr: false).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(legacy).write(to: runDirectory.deletingLastPathComponent().appendingPathComponent("current.json"))
        let plist = directory.appendingPathComponent("standalone.plist")
        let config: [String: Any] = ["Label": legacy.label, "ProgramArguments": ["/bin/sh", "-c", command], "RunAtLoad": true]
        try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0).write(to: plist)
        let bootstrap = Process()
        bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootstrap.arguments = ["bootstrap", "gui/\(getuid())", plist.path]
        try bootstrap.run()
        bootstrap.waitUntilExit()
        XCTAssertEqual(bootstrap.terminationStatus, 0)
        defer { try? jobs.bootout(legacy) }
        let oldRun = try await waitForListener(original, in: jobs)
        let external = try XCTUnwrap(oldRun.listeners.first)
        let confirmed = ServiceRecord(name: "Übernommen", directory: directory.path, startCommand: command, lastIdentity: external.identity)
        defer { bootoutFixture(confirmed, in: jobs) }
        try await jobs.perform(.restart, row: ServiceRow(record: confirmed, listener: external))
        let own = try await waitForListener(confirmed, in: jobs)
        XCTAssertTrue(own.isRunning)
        XCTAssertEqual(own.listeners.count, 1)
        XCTAssertNil(ProcessIdentity.read(external.pid))
        try await jobs.perform(.stop, row: ServiceRow(record: confirmed, managed: own))
    }

}
