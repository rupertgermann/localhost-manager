import XCTest
@testable import LokalhostManager

final class DDEVDeployerPullTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let cli: DDEVCLI
        let project: DDEVProject

        init() throws {
            let files = FileManager.default
            directory = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Deployer \(UUID())")
            try files.createDirectory(at: directory.appendingPathComponent(".ddev"), withIntermediateDirectories: true)
            let row = ["name": "shop", "type": "typo3", "status": "running", "approot": directory.path]
            project = try DDEVProject(row: row)
            try JSONSerialization.data(withJSONObject: ["raw": [row]]).write(to: directory.appendingPathComponent("inventory"))
            let script = directory.appendingPathComponent("ddev")
            cli = DDEVCLI(executable: script.path, environment: ["PATH": directory.path + ":/usr/bin:/bin", "FIXTURE": directory.path])
            try write("name: shop", to: ".ddev/config.yaml")
            try write("hosts: {}", to: ".hosts.yml")
            try write(#"["staging QA","production","invalid,host","invalid=host","invalid;host"]"#, to: "hosts")
            try write("ddev version v1.25.0", to: "version")
            try write("", to: "actions")
            try write(#"""
            #!/bin/sh
            set -eu
            case "$1" in
              list) cat "$FIXTURE/inventory" ;;
              --version) cat "$FIXTURE/version" ;;
              describe) printf '{"raw":{"name":"shop","approot":"%s"}}\n' "$FIXTURE" ;;
              add-on)
                case "$2" in
                  get)
                    test . -ef "$FIXTURE"
                    cp -R "$3/providers" "$3/typo3-deployer-pull" .ddev
                    echo "install" >> actions ;;
                  list) echo '{"msg":"No registered add-ons were found."}' ;;
                esac ;;
              snapshot)
                test . -ef "$FIXTURE"
                echo snapshot >> actions
                if test -f failed-snapshot; then echo 'Disk is full' >&2; exit 1; fi
                if test -f changed-hosts; then cp changed-hosts hosts; fi
                echo "Snapshot saved" ;;
              pull)
                test . -ef "$FIXTURE"
                printf '|%s' "$@" >> actions
                printf '\n' >> actions
                if test -f failed-pull; then echo 'rsync failed after database import' >&2; exit 23; fi
                if test "${6:-}" = --skip-import; then mkdir -p .ddev/.downloads; echo 'fixture dump' > .ddev/.downloads/db.sql; fi
                echo "Pull succeeded." ;;
              *) exit 1 ;;
            esac
            """#, to: "ddev")
            try write(#"""
            #!/bin/sh
            if test "$1 $2 ${3:-}" = "exec ddev-shop-web yq"; then
                test . -ef "$FIXTURE" && cat "$FIXTURE/hosts"
            fi
            """#, to: "docker")
            for name in ["docker", "ddev"] { try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(name).path) }
        }

        func write(_ value: String, to path: String) throws {
            try value.write(to: directory.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        var actions: [String] {
            get throws { try String(contentsOf: directory.appendingPathComponent("actions")).components(separatedBy: .newlines).filter { !$0.isEmpty } }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    @MainActor
    func testFourModesUseConfirmedHostAndSnapshotPolicy() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        let hosts = try await store.cli.deployerHosts(for: fixture.project)
        XCTAssertEqual(hosts, ["production", "staging QA"])
        for mode in DDEVDeployerPullMode.allCases {
            let ok = await store.performDeployerPull(project: fixture.project, host: "staging QA", mode: mode, snapshot: true)
            XCTAssertTrue(ok, store.output)
        }
        let pull = "|pull|typo3-deployer|-y|--environment=host=staging QA"
        XCTAssertEqual(try fixture.actions, ["install", "snapshot", pull, "snapshot", pull + "|--skip-files",
                                             pull + "|--skip-db", pull + "|--skip-files|--skip-import"])
        XCTAssertEqual(try XCTUnwrap(fixture.project.deployerDump).lastPathComponent, "db.sql")
        XCTAssertTrue(store.output.contains(".ddev/.downloads/db.sql"))
    }

    @MainActor
    func testSnapshotAndHostFailuresStopPullAndTransferErrorsSurviveRefresh() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        try fixture.write("", to: "failed-snapshot")
        let failedBackup = await store.performDeployerPull(project: fixture.project, host: "production", mode: .database, snapshot: true)
        XCTAssertFalse(failedBackup)
        XCTAssertTrue(store.output.contains("Disk is full"), store.output)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("failed-snapshot"))
        try fixture.write(#"["production"]"#, to: "changed-hosts")
        let staleHost = await store.performDeployerPull(project: fixture.project, host: "staging QA", mode: .databaseAndFiles, snapshot: true)
        XCTAssertFalse(staleHost)
        XCTAssertTrue(store.output.contains("environment is no longer available"), store.output)
        XCTAssertEqual(try fixture.actions, ["install", "snapshot", "snapshot"])

        try fixture.write("", to: "failed-pull")
        let failed = await store.performDeployerPull(project: fixture.project, host: "production", mode: .databaseAndFiles, snapshot: false)
        XCTAssertFalse(failed)
        XCTAssertTrue(store.error?.contains("rsync failed after database import") == true, store.output)
        XCTAssertTrue(store.output.contains("uploads may be partially updated"), store.output)
        XCTAssertEqual(try fixture.actions.last, "|pull|typo3-deployer|-y|--environment=host=production")
    }

    @MainActor
    func testUnsupportedVersionAndChangedProjectFailBeforeSetup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        try fixture.write("ddev version v1.24.9", to: "version")
        let older = await store.performDeployerPull(project: fixture.project, host: "production", mode: .files, snapshot: false)
        XCTAssertFalse(older)
        XCTAssertTrue(store.output.contains("requires DDEV 1.25.0"))
        try fixture.write(#"{"raw":[{"name":"shop","approot":"/moved","type":"typo3","status":"running"}]}"#, to: "inventory")
        let moved = await store.performDeployerPull(project: fixture.project, host: "production", mode: .files, snapshot: false)
        XCTAssertFalse(moved)
        XCTAssertTrue(store.output.contains("moved or is no longer available"))
        XCTAssertEqual(try fixture.actions, [])
    }
}
