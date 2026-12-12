import XCTest
@testable import LokalhostManager

final class DDEVDataTests: XCTestCase {
    func testDescriptionUsesReachableURLsAndCompletePortMappings() throws {
        let data = #"""
        {"name":"demo","status":"running","type":"php","webserver_type":"nginx-fpm","docroot":"","php_version":"8.3",
         "primary_url":"http://demo.ddev.site","urls":["http://demo.ddev.site","file:///tmp/test"],
         "mailpit_url":"http://demo.ddev.site:8025","mailpit_https_url":"https://demo.ddev.site:8026",
         "xhprof_mode":"xhgui","xhgui_status":"disabled","xhgui_url":"http://demo.ddev.site:8143",
         "dbinfo":{"host":"db","dbPort":"3306","published_port":33061},"database_type":"mariadb","database_version":"11.8",
         "services":{"redis":{"status":"stopped","exposed_ports":"6379"},"db":{"status":"running","exposed_ports":"3306"},
         "web":{"status":"running","http_url":"http://demo.ddev.site","https_url":"https://demo.ddev.site",
         "host_http_url":"http://127.0.0.2:30001","exposed_ports":"80,443","host_ports_mapping":[{"host_port":"30001","exposed_port":"80"}],
         "describe-url-port":"custom port","describe-info":"custom service"}}}
        """#
        let row = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any])
        let details = DDEVDetails(raw: row)
        XCTAssertEqual(details.services.map(\.name), ["web", "db", "redis"])
        XCTAssertEqual(details.services[0].url?.absoluteString, "http://demo.ddev.site")
        XCTAssertEqual(details.services[0].ports, "80 → 127.0.0.2:30001, 443 (containers only)")
        XCTAssertEqual(details.services[0].info, "custom port custom service")
        XCTAssertEqual(details.services[2].ports, "")
        XCTAssertEqual(details.settings.first { $0.label == "Database from host" }?.value, "127.0.0.2:33061")
        XCTAssertEqual(details.mailpitURL?.scheme, "http")
        XCTAssertEqual(details.urls.count, 1)
        XCTAssertTrue(details.supportsXHGui)
        XCTAssertNil(details.xhguiURL)
        var direct = row
        direct["router_disabled"] = true
        let disabled = DDEVDetails(raw: direct)
        XCTAssertNil(disabled.mailpitURL)
        XCTAssertEqual(disabled.services[0].url?.absoluteString, "http://127.0.0.2:30001")
    }

    func testRestoreUsesTheDisplayedSnapshotAcrossDDEVVersions() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let config = folder.appendingPathComponent(".ddev/config.yaml")
        try files.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "name: shop\n".write(to: config, atomically: true, encoding: .utf8)
        let ddev = folder.appendingPathComponent("ddev")
        try #"""
        #!/bin/sh
        case "$1 $2" in
          "describe -j") printf '{"raw":{"name":"shop","approot":"%s","dbinfo":{}}}\n' "$PWD" ;;
          "snapshot --list") cat snapshots.json ;;
          "snapshot restore") printf '%s\n' "$@" ;;
          "add-on list") echo '{"raw":[]}' ;;
          *) exit 1 ;;
        esac
        """#.write(to: ddev, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ddev.path)
        let project = try DDEVProject(row: ["name": "shop", "status": "stopped", "approot": folder.path])
        let cli = DDEVCLI(executable: ddev.path)
        func archive(in root: URL) throws -> String {
            let archive = root.appendingPathComponent(".ddev/db_snapshots/one-mariadb_10.11.gz")
            try files.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("snapshot".utf8).write(to: archive)
            return archive.path
        }
        let local = try archive(in: XCTUnwrap(project.directory))
        let path = try archive(in: folder.appendingPathComponent("other worktree"))
        let secondPath = try archive(in: folder.appendingPathComponent("another worktree"))
        let historical = folder.appendingPathComponent(".ddev/db_snapshots/historical")
        try files.createDirectory(at: historical, withIntermediateDirectories: false)
        try Data("10.2".utf8).write(to: historical.appendingPathComponent("db_mariadb_version.txt"))
        try Data("snapshot".utf8).write(to: historical.appendingPathComponent("ibdata1"))
        let created = "2026-12-01T10:00:00Z"
        let label = "Release backup"
        let first = ["Path": path, "Name": "one", "Label": label, "Created": created]
        let second = ["Path": secondPath, "Name": "one", "Label": label, "Created": created]
        for (entries, label, target) in [
            ([["Name": "one", "Created": created], ["Name": "older"]], "one", "one"),
            ([["Name": "historical", "Created": created], ["Name": "older"]], "historical", "historical"),
            ([first, second], label, path), ([second, first], label, secondPath),
            ([["Path": "one", "Name": "one", "Created": created], first], "one", local),
            ([["Path": path, "Name": "one", "Created": created], ["Name": "older"]], path, path)
        ] {
            let response = ["raw": ["shop": entries]]
            try JSONSerialization.data(withJSONObject: response).write(to: folder.appendingPathComponent("snapshots.json"))
            let details = try await cli.details(for: project)
            XCTAssertTrue(try XCTUnwrap(details.latestSnapshot?.description).contains(target))
            XCTAssertEqual(details.settings.first { $0.label == "Snapshots" }?.value, "2 · Latest \(label) · 2026-12-01")
            let action = DDEVAction.restore(snapshot: try XCTUnwrap(details.latestSnapshot))
            let arguments = try await cli.run(action.arguments(projectName: project.name), directory: folder)
            XCTAssertEqual(arguments, "snapshot\nrestore\n--\n\(target)")
        }
        try files.createSymbolicLink(at: historical.appendingPathComponent("linked"), withDestinationURL: URL(fileURLWithPath: local))
        var details = DDEVDetails(raw: [:])
        details.recordSnapshots([["Name": "historical", "Created": created]], in: try XCTUnwrap(project.directory))
        XCTAssertNil(details.latestSnapshot)
    }

    func testRestoreRejectsAnInvalidOrAmbiguousLatestSnapshot() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let archives = folder.appendingPathComponent(".ddev/db_snapshots")
        try files.createDirectory(at: archives, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        for name in ["shop", "duplicate"] {
            try Data("snapshot".utf8).write(to: archives.appendingPathComponent(name + "-mysql_8.gz"))
        }
        let invalid: [[String: Any]] = [
            ["Label": "no target"], ["Name": ""], ["Name": "  "], ["Name": "bad\0name"],
            ["Name": "../other"], ["Name": "duplicate"], ["Path": "", "Name": "shop"],
            ["Path": "bad\0path", "Name": "shop"], ["Path": NSNull(), "Name": "shop"]
        ]
        for latest in invalid {
            var details = DDEVDetails(raw: [:])
            details.recordSnapshots([latest, ["Name": "duplicate"]], in: folder)
            XCTAssertNil(details.latestSnapshot, "\(latest)")
        }
    }

    func testRegistryCannotOfferAnOlderRelease() {
        var addon = DDEVAddon(name: "Redis", version: "v2.10.0", repository: "ddev/ddev-redis")
        addon.checkRelease("v2.9.4")
        XCTAssertNil(addon.latestVersion)
        addon.checkRelease("v2.10.0-rc.2")
        XCTAssertNil(addon.latestVersion)
        addon.checkRelease("v2.11.0")
        XCTAssertEqual(addon.latestVersion, "v2.11.0")
        var pinned = DDEVAddon(name: "Redis", version: "main", repository: "ddev/ddev-redis")
        pinned.checkRelease("v2.1.0")
        XCTAssertEqual(pinned.latestVersion, "v2.1.0")
    }

    func testOfflineReadsPreserveStoppedRegistryEntriesAndNeverFallBackToAnotherFolder() async throws {
        let cli = DDEVCLI(executable: "/bin/sh")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let missing = folder.appendingPathComponent("missing")
        do {
            _ = try await cli.run(["-c", "exit 99"], directory: missing)
            XCTFail("Missing project directory should prevent launch")
        } catch { XCTAssertTrue(error.localizedDescription.contains("working folder")) }
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let ddev = folder.appendingPathComponent("ddev")
        try #"""
        #!/bin/sh
        case "$1" in
          list) echo '{"level":"warning","msg":"example diagnostic"}' >&2
                echo '{"raw":[{"name":"offline-demo","status":"stopped","type":"php","approot":"/missing/demo","primary_url":"https://demo.ddev.site"},{"name":"old","status":"project directory missing","approot":"/missing/old"}]}' ;;
          version) echo '{"raw":{"docker":"error"}}'; echo '{"msg":"Docker is unreachable"}' >&2; exit 1 ;;
        esac
        """#.write(to: ddev, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ddev.path)
        let rows = try await DDEVCLI(executable: ddev.path).projects()
        XCTAssertEqual(rows.map(\.status), ["unknown", "project directory missing"])
        XCTAssertNil(rows[0].primaryURL)
        XCTAssertNil(rows[0].directory)
        XCTAssertTrue(rows[0].inventoryWarning?.contains("Docker is unreachable") == true)
        XCTAssertTrue(rows[0].inventoryWarning?.contains("example diagnostic") == true)
    }

    func testCommandReportsOutputBeforeExitAndPreservesTimeoutDiagnostics() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let received = folder.appendingPathComponent("received")
        let cli = DDEVCLI(executable: "/bin/sh")
        let script = "echo waiting >&2; while [ ! -e received ]; do /bin/sleep 0.05; done; echo completed"
        let output = try await cli.run(["-c", script], directory: folder, timeout: 5) { partial in
            if partial == "waiting" { _ = FileManager.default.createFile(atPath: received.path, contents: nil) }
        }
        XCTAssertEqual(output, "waiting\ncompleted")
        do {
            _ = try await cli.run(["-c", "echo partial-diagnostic >&2; exec /bin/sleep 5"], timeout: 0.3)
            XCTFail("Expected timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
            XCTAssertTrue(error.localizedDescription.contains("partial-diagnostic"))
        }
    }

    func testBackgroundReadCancellationEndsAHungCommand() async throws {
        let cli = DDEVCLI(executable: "/bin/sleep")
        let task = Task { try await cli.run(["15"]) }
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        let start = Date()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
