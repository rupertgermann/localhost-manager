import XCTest
@testable import LokalhostManager

final class ManagedTests: XCTestCase {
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
        defer { if let state = try? jobs.status(record.id) { try? jobs.bootout(state.run) } }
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
        XCTAssertEqual(try String(contentsOf: reopened.log(state.run, stderr: false)).trimmingCharacters(in: .whitespacesAndNewlines), "managed-start \(port)")
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-z", "-w", "1", "127.0.0.1", String(port)]
        try client.run()
        client.waitUntilExit()
        XCTAssertEqual(client.terminationStatus, 0)
        XCTAssertTrue(try String(contentsOf: reopened.log(state.run, stderr: true)).contains("after reopen"))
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
        defer { if let current = try? jobs.status(record.id) { try? jobs.bootout(current.run) } }
        let next = try await waitForListener(record, in: reopened)
        XCTAssertNotEqual(state.run.id, next.run.id)
        do {
            try await reopened.perform(.stop, row: row)
            XCTFail("Eine veraltete Zeile darf den neuen Lauf nicht beenden.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("run has changed"), error.localizedDescription) }
        XCTAssertEqual(try reopened.status(record.id)?.identity, next.identity)
        XCTAssertNil(ProcessIdentity.read(try XCTUnwrap(row.listener?.pid)))
        XCTAssertTrue(try String(contentsOf: reopened.log(next.run, stderr: false)).hasPrefix("second-run "))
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
        try await jobs.perform(.start, row: ServiceRow(record: first))
        defer { if let state = try? jobs.status(first.id) { try? jobs.bootout(state.run) } }
        let state = try await waitForListener(first, in: jobs)
        let executable = try XCTUnwrap(state.listeners.first?.executable)
        let second = ServiceRecord(name: "API", directory: directory, startCommand: command, executable: executable)
        do {
            try await jobs.perform(.start, row: ServiceRow(record: second))
            XCTFail("Ein nicht zugeordneter passender Prozess muss den Start blockieren.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("external service"), error.localizedDescription) }
        try await jobs.perform(.start, row: ServiceRow(record: second), services: [first, second])
        defer { if let state = try? jobs.status(second.id) { try? jobs.bootout(state.run) } }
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
        try await jobs.perform(.start, row: ServiceRow(record: service))
        defer { if let current = try? jobs.status(service.id) { try? jobs.bootout(current.run) } }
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
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-z", "-w", "1", "127.0.0.1", String(replacement.port)]
        try client.run()
        client.waitUntilExit()
        XCTAssertEqual(client.terminationStatus, 0)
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
        try await jobs.perform(.start, row: ServiceRow(record: original))
        defer { if let current = try? jobs.status(original.id) { try? jobs.bootout(current.run) } }
        let oldRun = try await waitForListener(original, in: jobs)
        let external = try XCTUnwrap(oldRun.listeners.first)
        let confirmed = ServiceRecord(name: "Übernommen", directory: directory.path, startCommand: command, lastIdentity: external.identity)
        try await jobs.perform(.restart, row: ServiceRow(record: confirmed, listener: external))
        defer { if let current = try? jobs.status(confirmed.id) { try? jobs.bootout(current.run) } }
        let own = try await waitForListener(confirmed, in: jobs)
        XCTAssertTrue(own.isRunning)
        XCTAssertEqual(own.listeners.count, 1)
        XCTAssertNil(ProcessIdentity.read(external.pid))
        try await jobs.perform(.stop, row: ServiceRow(record: confirmed, managed: own))
    }

}
