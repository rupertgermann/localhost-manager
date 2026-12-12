import XCTest
@testable import LokalhostManager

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
        XCTAssertEqual(store.details?.latestSnapshot, "A")
        XCTAssertEqual(store.details?.addons.first?.latestVersion, "v2")

        try fixture.setResponse("failure")
        await store.refresh()
        try await waitForDetails(store)
        XCTAssertTrue(store.inventoryAvailable)
        XCTAssertEqual(store.selected, shop)
        XCTAssertNil(store.details)
        XCTAssertEqual(store.error, "Could not describe shop")

        await store.perform(.restore(snapshot: "A"), project: shop)
        await store.perform(.updateAddons(names: ["org/A"]), project: shop)
        XCTAssertEqual(try fixture.commands, [])
        XCTAssertEqual(store.error, "Could not describe shop")

        try fixture.setResponse("B")
        await store.refresh()
        try await waitForDetails(store)
        XCTAssertEqual(store.details?.latestSnapshot, "B")
        XCTAssertEqual(store.details?.addons.first?.repository, "org/B")
        XCTAssertNil(store.error)
        await store.perform(.restore(snapshot: "A"), project: shop)
        await store.perform(.updateAddons(names: ["org/A"]), project: shop)
        await store.perform(.restore(snapshot: "B"), project: shop)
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

        try fixture.setResponse("waiting")
        await store.refresh()
        let marker = fixture.directory.appendingPathComponent("waiting")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(store.confirmationIsCurrent(.restore(snapshot: "A"), project: shop))

        try fixture.setResponse("A")
        store.select("blog")
        try await waitForDetails(store)
        XCTAssertEqual(store.selectedID, "blog")
        XCTAssertEqual(store.details?.primaryURL?.host, "blog.test")
        XCTAssertNil(store.error)
        XCTAssertEqual(store.details?.latestSnapshot, "A")
        XCTAssertTrue(store.confirmationIsCurrent(.restore(snapshot: "A"), project: store.selected))
        await store.perform(.restore(snapshot: "A"), project: shop)
        XCTAssertEqual(try fixture.commands, [])
    }

    @MainActor
    private func waitForDetails(_ store: DDEVStore) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while store.loadingDetails && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.loadingDetails)
    }

    private struct DetailFixture {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let cli: DDEVCLI

        init() throws {
            for name in ["shop", "blog"] {
                let config = directory.appendingPathComponent("\(name)/.ddev/config.yaml")
                try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "name: \(name)".write(to: config, atomically: true, encoding: .utf8)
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
              "snapshot --list") printf '{"raw":{"%s":[{"Name":"%s"}]}}\n' "$(basename "$PWD")" "$response" ;;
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
