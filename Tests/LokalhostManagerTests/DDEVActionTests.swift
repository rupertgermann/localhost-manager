import XCTest
@testable import LokalhostManager

final class DDEVActionTests: XCTestCase {
    func testDestructiveCommandsUseTheConfirmedTargetsAndSnapshotPolicy() throws {
        for omit in [false, true] {
            XCTAssertEqual(try DDEVAction.delete(omitSnapshot: omit).arguments(projectName: "shop"),
                           ["delete", "--yes", "--omit-snapshot=\(omit)", "shop"])
        }
        let snapshot = "/a different worktree/.ddev/db_snapshots/shop.zst"
        XCTAssertEqual(try DDEVAction.restore(snapshot: snapshot).arguments(projectName: "shop"),
                       ["snapshot", "restore", "--", snapshot])
        let repos = ["vendor/plugin-a", "other/plugin-b"]
        XCTAssertEqual(try DDEVAction.updateAddons(names: repos).arguments(projectName: "shop"),
                       ["add-on", "update", "--yes", "--"] + repos)
        XCTAssertThrowsError(try DDEVAction.updateAddons(names: []).arguments(projectName: "shop"))
        XCTAssertThrowsError(try DDEVAction.delete(omitSnapshot: true).arguments(projectName: "--all"))
        for (command, args) in [(DDEVAction.startAll, ["start", "--all"]), (.stopAll, ["stop", "--all"]), (.poweroff, ["poweroff"])] {
            XCTAssertTrue(command.isGlobal)
            XCTAssertEqual(try command.arguments(projectName: nil), args)
        }
    }

    func testExistingConfigurationPassesOnlyEditedValuesAndCanResetDocroot() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/shop", isDirectory: true)
        let initial = try DDEVConfigValues(existing: """
            name: shop
            type: drupal11
            docroot: web root
            php_version: 8.4
            webserver_type: nginx-fpm
            database: {postgres 16}
            """)
        XCTAssertEqual(initial.database, "postgres:16")
        var edit = initial
        edit.php = "8.5"
        edit.docroot = ""
        XCTAssertEqual(try edit.arguments(comparedTo: initial, directory: directory),
                       ["config", "--auto", "--docroot=", "--php-version=8.5"])
        var rootProject = initial
        rootProject.name = "custom-name"
        rootProject.projectType = "generic"
        rootProject.docroot = ""
        var newPHP = rootProject
        newPHP.php = "8.5"
        XCTAssertEqual(try newPHP.arguments(comparedTo: rootProject, directory: directory),
                       ["config", "--auto", "--docroot=", "--project-type=generic", "--project-name=custom-name", "--php-version=8.5"])
        edit.docroot = "../other-project"
        XCTAssertThrowsError(try edit.arguments(comparedTo: initial, directory: directory))
    }

    @MainActor
    func testLogsShowBothStreamsBeforeExitAndStopOnRequest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let config = folder.appendingPathComponent(".ddev/config.yaml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: config)
        let fixture = folder.appendingPathComponent("ddev")
        try """
        #!/usr/bin/perl
        if ($ARGV[0] eq "list") {
            open(my $list, "<", "$ENV{FIXTURE}/list") or die;
            print <$list>;
            exit;
        }
        die unless "@ARGV" eq "logs -f -- shop" && -e ".ddev/config.yaml";
        open(my $calls, ">>", "streams") or die;
        print $calls "start\n";
        close $calls;
        $| = 1;
        print "stdout marker\n";
        print STDERR "stderr marker\n";
        sleep 15;
        """.write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let stream = DDEVLogStream()
        defer { stream.stop() }
        let cli = DDEVCLI(executable: fixture.path, environment: ["FIXTURE": folder.path])
        let row: [String: String] = ["name": "shop", "approot": folder.path, "status": "running"]
        let project = try DDEVProject(row: row)
        let list = folder.appendingPathComponent("list")
        func writeInventory(name: String) throws {
            var current = row
            current["name"] = name
            try JSONSerialization.data(withJSONObject: ["raw": [current]]).write(to: list, options: .atomic)
        }
        try writeInventory(name: "shop")
        stream.start(cli: cli, project: project)
        let deadline = ContinuousClock.now + .seconds(4)
        while !stream.text.contains("stderr marker") && stream.running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(stream.text.contains("stdout marker\nstderr marker"), stream.status)
        XCTAssertTrue(stream.running)
        stream.stop()
        XCTAssertFalse(stream.running)
        XCTAssertTrue(stream.text.contains("stdout marker"))

        try writeInventory(name: "replacement")
        stream.start(cli: cli, project: project)
        let reconnectDeadline = ContinuousClock.now + .seconds(4)
        while stream.running && ContinuousClock.now < reconnectDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(stream.running)
        XCTAssertTrue(stream.status.contains("no longer available"), stream.status)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("streams")), "start\n")
    }
}
