import XCTest
@testable import LokalhostManager

final class DDEVDeployerPullTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let cli: DDEVCLI
        let project: DDEVProject

        init(type: String = "typo3") throws {
            let files = FileManager.default
            directory = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Deployer \(UUID())")
            try files.createDirectory(at: directory.appendingPathComponent(".ddev/db_snapshots"), withIntermediateDirectories: true)
            let row = ["name": "shop", "type": type, "status": "running", "approot": directory.path]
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
              describe) printf '{"raw":{"name":"shop","approot":"%s","dbinfo":{}}}\n' "$FIXTURE" ;;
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
                if test "$#" -eq 1 && test "$(cat snapshot-result)" = warning; then
                  echo 'Failed to snapshot shop: Disk is full' >&2
                  exit 0
                fi
                if test "$2" = --list; then
                  test "$3" = -j
                  cat snapshots
                  exit 0
                fi
                test "$2" = --name && test "$4" = -j
                echo snapshot >> actions
                if test -f failed-snapshot; then echo 'Disk is full' >&2; exit 1; fi
                if test -f changed-hosts; then cp changed-hosts hosts; fi
                printf '{"level":"info","msg":"Creating database snapshot %s"}\n' "$3"
                archive=".ddev/db_snapshots/$3-mariadb_10.11.zst"
                printf 'snapshot' > "$archive"
                printf '{"raw":{"shop":[{"Name":"%s","Path":"%s","SourceRoot":"%s","Size":8}]}}\n' "$3" "$3" "$FIXTURE" > snapshots
                case "$(cat snapshot-result)" in
                  warning) echo '{"level":"warning","msg":"Failed to snapshot shop: Disk is full"}' >&2; exit 0 ;;
                  skipped) exit 0 ;;
                  missing) echo '{"raw":{"shop":null}}' > snapshots ;;
                  old) echo '{"raw":{"shop":[{"Name":"unrelated"}]}}' > snapshots ;;
                  sibling) printf '{"raw":{"shop":[{"Name":"%s","Path":"/other/%s","SourceRoot":"/other"}]}}' "$3" "$3" > snapshots ;;
                  empty) printf '{"raw":{"shop":[{"Name":"%s","Size":0}]}}' "$3" > snapshots ;;
                  legacy*)
                    printf '{"raw":{"shop":[{"Name":"%s","Created":"2026-12-01T10:00:00Z"}]}}' "$3" > snapshots
                    case "$(cat snapshot-result)" in
                      legacy-empty) : > "$archive" ;;
                      legacy-missing) mv "$archive" "$archive.unrelated" ;;
                      legacy-ambiguous) cp "$archive" ".ddev/db_snapshots/$3-postgres_17.gz" ;;
                      legacy-symlink) mv "$archive" unrelated.zst; ln -s "$FIXTURE/unrelated.zst" "$archive" ;;
                      legacy-bare) mv "$archive" ".ddev/db_snapshots/$3" ;;
                      legacy-directory)
                        mkdir ".ddev/db_snapshots/$3"
                        mv "$archive" ".ddev/db_snapshots/$3/ibdata1"
                        echo '10.2' > ".ddev/db_snapshots/$3/db_mariadb_version.txt" ;;
                    esac ;;
                esac
                printf '{"level":"info","msg":"Created database snapshot %s"}\n' "$3" ;;
              pull)
                test . -ef "$FIXTURE"
                printf '|%s' "$@" >> actions
                printf '\n' >> actions
                if test -f failed-pull; then echo 'rsync failed after database import' >&2; exit 23; fi
                if test "${6:-}" = --skip-import && ! test -f skip-download; then
                  mkdir -p .ddev/.downloads
                  rm -f .ddev/.downloads/db.sql
                  if test -f empty-download; then : > .ddev/.downloads/db.sql; else echo "$4" > .ddev/.downloads/db.sql; fi
                fi
                echo "Pull succeeded." ;;
              *) exit 1 ;;
            esac
            """#, to: "ddev")
            try write(#"{"raw":{"shop":[]}}"#, to: "snapshots")
            try write("success", to: "snapshot-result")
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
        let fixture = try Fixture(type: "TyPo3")
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        let hosts = try await store.cli.deployerHosts(for: fixture.project)
        XCTAssertEqual(hosts, ["production", "staging QA"])
        for mode in DDEVDeployerPullMode.allCases {
            let result = await store.performDeployerPull(.init(project: fixture.project, host: "staging QA", mode: mode, snapshot: true))
            XCTAssertNotNil(result, store.output)
            XCTAssertEqual(result?.dump != nil, mode == .download)
        }
        let pull = "|pull|typo3-deployer|-y|--environment=host=staging QA"
        XCTAssertEqual(try fixture.actions, ["install", "snapshot", pull, "snapshot", pull + "|--skip-files",
                                             pull + "|--skip-db", pull + "|--skip-files|--skip-import"])
        XCTAssertEqual(try XCTUnwrap(fixture.project.deployerDump).url.lastPathComponent, "db.sql")
        XCTAssertTrue(store.output.contains(".ddev/.downloads/db.sql"))
    }

    @MainActor
    func testManualSnapshotRequiresConfirmationAndNonemptyLocalEntryAfterReload() async throws {
        let fixture = try Fixture(type: "php")
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }

        func createSnapshot(_ outcome: String) async throws {
            try fixture.write(outcome, to: "snapshot-result")
            await store.perform(.snapshot, project: fixture.project)
            try await waitForDetails(store)
        }

        for outcome in ["warning", "skipped", "missing", "old", "sibling", "empty", "legacy-empty", "legacy-missing"] {
            try await createSnapshot(outcome)
            let error = try XCTUnwrap(store.error, outcome)
            let expected = ["warning", "skipped"].contains(outcome) ? "did not confirm" : "nonempty local snapshot"
            XCTAssertTrue(error.contains(expected), error)
            if outcome == "warning" { XCTAssertTrue(error.contains("Disk is full"), error) }
            XCTAssertEqual(store.output, "Create Snapshot · shop\n" + error)
            XCTAssertEqual(store.outputForDisplay, store.output)
            if outcome == "empty" || outcome.hasPrefix("legacy-") { XCTAssertNil(store.details?.latestSnapshot) }
            XCTAssertFalse(error.contains("Import"), error)
        }

        try await createSnapshot("success")
        XCTAssertNil(store.error, store.output)
        let snapshot = try XCTUnwrap(store.details?.latestSnapshot)
        let name = snapshot.name
        XCTAssertTrue(name.hasPrefix("manual-"), name)
        XCTAssertEqual(snapshot.description, name + "\n" + snapshot.argument)
        XCTAssertEqual(store.output, "Create Snapshot · shop\nCreated database snapshot " + name)
        store.report("Project details unavailable")
        XCTAssertEqual(store.outputForDisplay, "Project details unavailable\n\n" + store.output)
    }

    @MainActor
    func testSnapshotRequiresConfirmedCreationAndMatchingLocalEntryEvenOnExitZero() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        let pull = DDEVDeployerPull(project: fixture.project, host: "production", mode: .database, snapshot: true)
        for outcome in ["warning", "skipped", "missing", "old", "sibling", "empty",
                        "legacy-empty", "legacy-missing", "legacy-ambiguous", "legacy-symlink", "legacy-bare", "legacy-directory"] {
            try fixture.write(outcome, to: "snapshot-result")
            let result = await store.performDeployerPull(pull)
            XCTAssertNil(result, outcome)
            XCTAssertTrue(store.output.contains("Import stopped"), store.output)
            if outcome == "warning" { XCTAssertTrue(store.output.contains("Disk is full"), store.output) }
            XCTAssertFalse(try fixture.actions.contains { $0.hasPrefix("|pull") }, outcome)
        }
        try fixture.write("legacy", to: "snapshot-result")
        let success = await store.performDeployerPull(pull)
        XCTAssertNotNil(success, store.output)
        XCTAssertEqual(try fixture.actions.last, "|pull|typo3-deployer|-y|--environment=host=production|--skip-files")
    }

    @MainActor
    func testDownloadNeverReturnsAnOldOrEmptyDumpAndRejectsReplacingTheSelectedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DDEVStore(cli: fixture.cli)
        await store.refresh()
        store.select(fixture.project.id)
        defer { store.select(nil) }
        let production = await store.performDeployerPull(.init(project: fixture.project, host: "production", mode: .download, snapshot: true))
        let old = try XCTUnwrap(production?.dump)
        let staging = DDEVDeployerPull(project: fixture.project, host: "staging QA", mode: .download, snapshot: true)
        for flag in ["failed-pull", "skip-download"] {
            try fixture.write("", to: flag)
            let result = await store.performDeployerPull(staging)
            XCTAssertNil(result, flag)
            XCTAssertTrue(old.isCurrent)
            XCTAssertTrue(try String(contentsOf: old.url).contains("production"))
            try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(flag))
        }
        let success = await store.performDeployerPull(staging)
        let new = try XCTUnwrap(success?.dump)
        XCTAssertFalse(old.isCurrent)
        let saved = fixture.directory.appendingPathComponent("saved.sql")
        XCTAssertThrowsError(try old.save(to: saved, replacing: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        try new.save(to: saved, replacing: nil)
        XCTAssertTrue(try String(contentsOf: saved).contains("staging QA"))
        try fixture.write("", to: "empty-download")
        let empty = await store.performDeployerPull(staging)
        XCTAssertNil(empty)
        XCTAssertNil(fixture.project.deployerDump)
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
        let failedBackup = await store.performDeployerPull(.init(project: fixture.project, host: "production", mode: .database, snapshot: true))
        XCTAssertNil(failedBackup)
        XCTAssertTrue(store.output.contains("Disk is full"), store.output)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("failed-snapshot"))
        try fixture.write(#"["production"]"#, to: "changed-hosts")
        let staleHost = await store.performDeployerPull(.init(project: fixture.project, host: "staging QA", mode: .databaseAndFiles, snapshot: true))
        XCTAssertNil(staleHost)
        XCTAssertTrue(store.output.contains("environment is no longer available"), store.output)
        XCTAssertEqual(try fixture.actions, ["install", "snapshot", "snapshot"])

        try fixture.write("", to: "failed-pull")
        let failed = await store.performDeployerPull(.init(project: fixture.project, host: "production", mode: .databaseAndFiles, snapshot: false))
        XCTAssertNil(failed)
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
        let older = await store.performDeployerPull(.init(project: fixture.project, host: "production", mode: .files, snapshot: false))
        XCTAssertNil(older)
        XCTAssertTrue(store.output.contains("requires DDEV 1.25.0"))
        try fixture.write(#"{"raw":[{"name":"shop","approot":"/moved","type":"typo3","status":"running"}]}"#, to: "inventory")
        let moved = await store.performDeployerPull(.init(project: fixture.project, host: "production", mode: .files, snapshot: false))
        XCTAssertNil(moved)
        XCTAssertTrue(store.output.contains("moved or is no longer available"))
        XCTAssertEqual(try fixture.actions, [])
    }
}
