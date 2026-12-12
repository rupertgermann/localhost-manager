import XCTest
@testable import LokalhostManager

@MainActor
func waitForDetails(_ store: DDEVStore) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while store.loadingDetails && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(store.loadingDetails)
}

final class DDEVStoreTests: XCTestCase {
    @MainActor
    func testFailedDescriptionInvalidatesActionsUntilFreshDetailsArrive() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select("shop")
        defer { store.select(nil) }
        let shop = try XCTUnwrap(store.selected)
        try await waitForDetails(store)
        let snapshotA = try XCTUnwrap(store.details?.latestSnapshot)
        XCTAssertEqual(snapshotA.argument, "A")
        XCTAssertEqual(store.details?.addons.first?.latestVersion, "v2")

        try fixture.setResponse("failure")
        await store.refresh()
        try await waitForDetails(store)
        XCTAssertTrue(store.inventoryAvailable)
        XCTAssertEqual(store.selected, shop)
        XCTAssertNil(store.details)
        XCTAssertEqual(store.error, "Could not describe shop")

        await store.perform(.restore(snapshot: snapshotA), project: shop)
        await store.perform(.updateAddons(names: ["org/A"]), project: shop)
        XCTAssertEqual(try fixture.commands, [])
        XCTAssertEqual(store.error, "Could not describe shop")

        try fixture.setResponse("B")
        await store.refresh()
        try await waitForDetails(store)
        let snapshotB = try XCTUnwrap(store.details?.latestSnapshot)
        XCTAssertEqual(snapshotB.argument, "B")
        XCTAssertEqual(store.details?.addons.first?.repository, "org/B")
        XCTAssertNil(store.error)
        await store.perform(.restore(snapshot: snapshotA), project: shop)
        await store.perform(.updateAddons(names: ["org/A"]), project: shop)
        await store.perform(.restore(snapshot: snapshotB), project: shop)
        try await waitForDetails(store)
        await store.perform(.updateAddons(names: ["org/B"]), project: shop)
        XCTAssertEqual(try fixture.commands, ["snapshot restore -- B", "add-on update --yes -- org/B"])
    }

    @MainActor
    func testDetailFailureAfterACommandKeepsTheCommandErrorVisible() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select("shop")
        defer { store.select(nil) }
        try await waitForDetails(store)

        try fixture.setResponse("failure")
        await store.perform(.stop, project: store.selected)
        try await waitForDetails(store)
        XCTAssertNil(store.details)
        XCTAssertEqual(store.error, "Stop failed\nCould not describe shop")
    }

    @MainActor
    func testSwitchWhileDescribingDiscardsPriorProjectAndConfirmation() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select("shop")
        defer { store.select(nil) }
        let shop = try XCTUnwrap(store.selected)
        try await waitForDetails(store)

        let snapshotA = try XCTUnwrap(store.details?.latestSnapshot)
        try fixture.setResponse("waiting")
        await store.refresh()
        let marker = fixture.directory.appendingPathComponent("waiting")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(store.confirmationIsCurrent(.restore(snapshot: snapshotA), project: shop))

        try fixture.setResponse("A")
        store.select("blog")
        try await waitForDetails(store)
        XCTAssertEqual(store.selectedID, "blog")
        XCTAssertEqual(store.details?.primaryURL?.host, "blog.test")
        XCTAssertNil(store.error)
        let blogSnapshot = try XCTUnwrap(store.details?.latestSnapshot)
        XCTAssertEqual(blogSnapshot.argument, "A")
        XCTAssertTrue(store.confirmationIsCurrent(.restore(snapshot: blogSnapshot), project: store.selected))
        await store.perform(.restore(snapshot: snapshotA), project: shop)
        XCTAssertEqual(try fixture.commands, [])
    }

    @MainActor
    func testRestoreRejectsChangedSnapshotBeforeDispatch() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let root = fixture.directory.appendingPathComponent("shop")
        let archive = root.appendingPathComponent(".ddev/db_snapshots/A-mariadb_10.11.zst")
        let sibling = fixture.directory.appendingPathComponent("blog")
        let siblingArchive = sibling.appendingPathComponent(".ddev/db_snapshots/A-mariadb_10.11.zst")
        let local: [String: Any] = ["Name": "A", "Path": "A", "SourceRoot": root.path, "Created": "2026-12-01T10:00:00Z", "Size": 8]
        var other = local
        other["Path"] = siblingArchive.path
        other["SourceRoot"] = sibling.path
        func list(_ entries: [[String: Any]]) throws {
            try JSONSerialization.data(withJSONObject: ["raw": ["shop": entries]]).write(to: root.appendingPathComponent("snapshots"))
        }
        let store = DDEVStore(cli: fixture.cli)
        defer { store.select(nil) }
        try list([local, other])
        await store.refresh()
        store.select("shop")
        let shop = try XCTUnwrap(store.selected)
        for change in ["removed", "replaced", "same-size replacement", "truncated"] {
            try Data("snapshot".utf8).write(to: archive, options: .atomic)
            try list([local, other])
            await store.refresh()
            try await waitForDetails(store)
            let confirmed = DDEVAction.restore(snapshot: try XCTUnwrap(store.details?.latestSnapshot))
            switch change {
            case "removed":
                try FileManager.default.removeItem(at: archive)
                try list([other])
            case "replaced":
                var replacement = local
                replacement["Created"] = "2026-12-01T11:00:00Z"
                try list([replacement, other])
            case "same-size replacement":
                try Data("replaced".utf8).write(to: archive, options: .atomic)
            default:
                try Data().write(to: archive)
            }
            await store.perform(confirmed, project: shop)
            XCTAssertEqual(try fixture.commands, [], change)
            try await waitForDetails(store)
        }
        try Data("snapshot".utf8).write(to: archive, options: .atomic)
        try list([local, other])
        await store.refresh()
        try await waitForDetails(store)
        let valid = DDEVAction.restore(snapshot: try XCTUnwrap(store.details?.latestSnapshot))
        await store.perform(valid, project: shop)
        let target = try XCTUnwrap(shop.directory).appendingPathComponent(".ddev/db_snapshots/A-mariadb_10.11.zst")
        XCTAssertEqual(try fixture.commands, ["snapshot restore -- " + target.path])
    }

    @MainActor
    func testRestoreRejectsSameLengthEditsInsideDirectorySnapshot() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let backup = fixture.directory.appendingPathComponent("shop/.ddev/db_snapshots/historical")
        try FileManager.default.createDirectory(at: backup.appendingPathComponent("db"), withIntermediateDirectories: true)
        try Data("10.2".utf8).write(to: backup.appendingPathComponent("db_mariadb_version.txt"))
        let data = backup.appendingPathComponent("ibdata1")
        let table = backup.appendingPathComponent("db/table.ibd")
        for file in [data, table] {
            try Data("snapshot".utf8).write(to: file)
        }
        try fixture.setResponse("historical")
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select("shop")
        defer { store.select(nil) }
        let shop = try XCTUnwrap(store.selected)
        for file in [data, table] {
            try await waitForDetails(store)
            let confirmed = DDEVAction.restore(snapshot: try XCTUnwrap(store.details?.latestSnapshot))
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("modified".utf8))
            try handle.close()
            await store.perform(confirmed, project: shop)
            XCTAssertEqual(try fixture.commands, [], file.lastPathComponent)
        }
    }

    @MainActor
    func testSwitchWhileCheckingRestoreInvalidatesConfirmationEvenAfterReturning() async throws {
        let fixture = try DetailFixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select("shop")
        defer { store.select(nil) }
        try await waitForDetails(store)
        let shop = try XCTUnwrap(store.selected)
        let confirmed = DDEVAction.restore(snapshot: try XCTUnwrap(store.details?.latestSnapshot))
        try Data().write(to: fixture.directory.appendingPathComponent("block-list"))
        let action = Task { await store.perform(confirmed, project: shop) }
        let waiting = fixture.directory.appendingPathComponent("listing")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: waiting.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: waiting.path))
        store.select("blog")
        store.select("shop")
        try await waitForDetails(store)
        try Data().write(to: fixture.directory.appendingPathComponent("release-list"))
        await action.value
        XCTAssertEqual(try fixture.commands, [])
    }

    private struct DetailFixture {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let cli: DDEVCLI

        init() throws {
            for name in ["shop", "blog"] {
                let config = directory.appendingPathComponent("\(name)/.ddev/config.yaml")
                try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "name: \(name)".write(to: config, atomically: true, encoding: .utf8)
                let snapshots = config.deletingLastPathComponent().appendingPathComponent("db_snapshots")
                try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: false)
                for snapshot in ["A", "B"] {
                    try Data("snapshot".utf8).write(to: snapshots.appendingPathComponent("\(snapshot)-mariadb_10.11.zst"))
                }
            }
            let executable = directory.appendingPathComponent("ddev")
            try #"""
            #!/bin/sh
            set -eu
            response=$(cat "$FIXTURE/response")
            case "$1 $2" in
              "list -j") printf '{"raw":[{"name":"shop","approot":"%s/shop","status":"running"},{"name":"blog","approot":"%s/blog","status":"running"}]}\n' "$FIXTURE" "$FIXTURE" ;;
              "describe -j")
                if test "$response" = failure; then echo 'Could not describe shop' >&2; exit 1; fi
                if test "$response" = waiting; then touch "$FIXTURE/waiting"; exec /bin/sleep 15; fi
                name=$(basename "$PWD")
                printf '{"raw":{"name":"%s","approot":"%s","dbinfo":{},"primary_url":"https://%s.test"}}\n' "$name" "$PWD" "$name" ;;
              "snapshot --list")
                if test -f "$FIXTURE/block-list"; then
                  mv "$FIXTURE/block-list" "$FIXTURE/listing"
                  while ! test -f "$FIXTURE/release-list"; do sleep 0.02; done
                fi
                if test -f snapshots; then cat snapshots
                else printf '{"raw":{"%s":[{"Name":"%s","Created":"2026-12-01T10:00:00Z"}]}}\n' "$(basename "$PWD")" "$response"; fi ;;
              "add-on list")
                if test "$3" = --installed; then
                  printf '{"raw":[{"Name":"addon","Version":"v1","Repository":"org/%s"}]}\n' "$response"
                else
                  printf '{"raw":[{"user":"org","repo":"%s","tag_name":"v2"}]}\n' "$response"
                fi ;;
              "stop shop") echo 'Stop failed' >&2; exit 1 ;;
              "snapshot restore"|"add-on update") echo "$*" >> "$FIXTURE/commands" ;;
              *) exit 1 ;;
            esac
            """#.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            cli = DDEVCLI(executable: executable.path, environment: ["PATH": "/usr/bin:/bin", "FIXTURE": directory.path])
            try setResponse("A")
            try "".write(to: directory.appendingPathComponent("commands"), atomically: true, encoding: .utf8)
        }

        var commands: [String] {
            get throws { try String(contentsOf: directory.appendingPathComponent("commands")).split(separator: "\n").map(String.init) }
        }

        func setResponse(_ response: String) throws {
            try response.write(to: directory.appendingPathComponent("response"), atomically: true, encoding: .utf8)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    @MainActor
    func testDeleteRequiresMatchingRegistrationEvenWhenTheFolderIsMissing() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let original = folder.appendingPathComponent("Original site")
        let replacement = folder.appendingPathComponent("Replacement site")
        for root in [original, replacement] {
            let config = root.appendingPathComponent(".ddev/config.yaml")
            try files.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "name: example\n".write(to: config, atomically: true, encoding: .utf8)
        }
        let list = folder.appendingPathComponent("list.json")
        func register(_ root: URL) throws {
            let item = ["name": "example", "approot": root.path, "type": "php", "status": "stopped"]
            try JSONSerialization.data(withJSONObject: ["level": "info", "raw": [item]]).write(to: list)
        }
        let executable = folder.appendingPathComponent("ddev")
        try """
            #!/bin/sh
            case " $* " in
              *' list '*) cat "$TEST_DIR/list.json" ;;
              *' version '*) echo '{"raw":{"docker":"27.4.0"},"level":"info"}' ;;
              *' delete '*) pwd > "$TEST_DIR/deleted"; echo "$*" >> "$TEST_DIR/deleted" ;;
              *) exit 1 ;;
            esac
            """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var environment = DDEVCLI.environment
        environment["TEST_DIR"] = folder.path
        environment["DOCKER_HOST"] = "unix://" + folder.appendingPathComponent("no-daemon.sock").path
        environment["DOCKER_CONFIG"] = folder.path
        environment.removeValue(forKey: "DOCKER_CONTEXT")
        let store = DDEVStore(cli: DDEVCLI(executable: executable.path, environment: environment))
        try register(original)
        await store.refresh()
        let confirmed = try XCTUnwrap(store.projects.first)
        try register(replacement)
        await store.perform(.delete(omitSnapshot: false), project: confirmed)
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("deleted").path))
        XCTAssertTrue(store.output.contains("no longer available"), store.output)
        XCTAssertEqual(store.projects.first?.path, replacement.path)

        let current = try XCTUnwrap(store.projects.first)
        try files.moveItem(at: replacement, to: folder.appendingPathComponent("Moved"))
        await store.perform(.delete(omitSnapshot: true), project: current)
        let call = try String(contentsOf: folder.appendingPathComponent("deleted"))
        XCTAssertEqual(call, "/\ndelete --yes --omit-snapshot=true example\n")
    }
}
