import XCTest
@testable import LokalhostManager

final class DDEVStoreTests: XCTestCase {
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
