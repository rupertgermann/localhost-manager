import Combine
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

    func testDocrootUnderPrivateTmpBeforeAndAfterCreation() throws {
        let project = URL(fileURLWithPath: "/private/tmp/\(UUID().uuidString)", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: project) }
        var initial = DDEVConfigValues()
        initial.name = "shop"
        var edit = initial
        edit.docroot = "public"

        let expected = ["config", "--auto", "--docroot=public"]
        XCTAssertEqual(try edit.arguments(comparedTo: initial, directory: project), expected)
        try files.createDirectory(at: project.appendingPathComponent("public"), withIntermediateDirectories: false)
        XCTAssertEqual(try edit.arguments(comparedTo: initial, directory: project), expected)
    }

    func testDocrootLinksMustResolveInsideTheProjectEvenForNewSubfolders() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = folder.appendingPathComponent("shop")
        let web = project.appendingPathComponent("web")
        try files.createDirectory(at: web, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try files.createDirectory(at: folder.appendingPathComponent("shop-preview"), withIntermediateDirectories: false)
        try files.createSymbolicLink(atPath: project.path + "/internal", withDestinationPath: "web")
        try files.createSymbolicLink(atPath: project.path + "/external", withDestinationPath: "../shop-preview")
        try files.createSymbolicLink(atPath: project.path + "/dangling", withDestinationPath: "../shop-preview/missing")

        var initial = DDEVConfigValues()
        initial.name = "shop"
        var edit = initial
        var accepted = ["internal", "internal/public"]
        let dataVolume = "/System/Volumes/Data" + physicalDirectory(web.path)
        if files.fileExists(atPath: dataVolume) {
            try files.createSymbolicLink(atPath: project.path + "/alias", withDestinationPath: dataVolume)
            accepted += ["alias", "alias/public"]
        }
        for docroot in accepted {
            edit.docroot = docroot
            XCTAssertEqual(try edit.arguments(comparedTo: initial, directory: project),
                           ["config", "--auto", "--docroot=" + docroot])
        }
        for docroot in ["external", "external/public", "external/\u{301}public", "dangling", "dangling/public",
                        web.path, "new/../../shop-preview"] {
            edit.docroot = docroot
            XCTAssertThrowsError(try edit.arguments(comparedTo: initial, directory: project), docroot)
        }
    }

    private func logFixture(_ output: String) throws -> (URL, DDEVCLI, DDEVProject) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let config = folder.appendingPathComponent(".ddev/config.yaml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        try Data().write(to: config)
        let fixture = folder.appendingPathComponent("ddev")
        try """
        #!/usr/bin/perl
        if ($ARGV[0] eq "list") {
            open(my $list, "<", "$ENV{FIXTURE}/list") or die;
            print <$list>;
            exit;
        }
        die unless "@ARGV" eq "logs -f --tail 200 -- shop" && -e ".ddev/config.yaml";
        $| = 1;
        \(output)
        """.write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let cli = DDEVCLI(executable: fixture.path, environment: ["FIXTURE": folder.path])
        let row = ["name": "shop", "approot": folder.path, "status": "running"]
        try JSONSerialization.data(withJSONObject: ["raw": [row]]).write(to: folder.appendingPathComponent("list"))
        return (folder, cli, try DDEVProject(row: row))
    }

    @MainActor
    private func waitForEnd(_ stream: DDEVLogStream) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while stream.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(stream.running, stream.status)
    }

    @MainActor
    func testLogsBatchBurstsAndShowTheFinalLineOnExit() async throws {
        let (_, cli, project) = try logFixture("""
        my $block = "x" x 32768;
        print $block for 1..512;
        print STDERR "final marker\n";
        """)
        let stream = DDEVLogStream()
        defer { stream.stop() }
        var updates = 0
        let observation = stream.$text.dropFirst().sink { _ in updates += 1 }
        defer { observation.cancel() }
        stream.start(cli: cli, project: project)
        try await waitForEnd(stream)
        XCTAssertEqual(stream.status, "Log stream ended.")
        XCTAssertTrue(stream.text.hasSuffix("final marker\n"))
        XCTAssertEqual(stream.text.utf8.count, 512 * 1024)
        XCTAssertLessThan(updates, 32)
    }

    @MainActor
    func testLogsShowBothStreamsBeforeExitAndStopOnRequest() async throws {
        let (folder, cli, project) = try logFixture("""
        my $reconnected = -e "streams";
        open(my $calls, ">>", "streams") or die;
        print $calls "start\n";
        close $calls;
        if ($reconnected) { print "new stream\n"; exit; }
        print "stdout marker\n";
        print STDERR "stderr marker\n";
        until (-e "flush") { select undef, undef, undef, 0.001 }
        print "last batch\n";
        open(my $sent, ">", "sent") or die;
        close $sent;
        sleep 15;
        """)
        let stream = DDEVLogStream()
        defer { stream.stop() }
        stream.start(cli: cli, project: project)
        let deadline = ContinuousClock.now + .seconds(4)
        while !stream.text.contains("stderr marker") && stream.running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(stream.text.contains("stdout marker\nstderr marker"), stream.status)
        XCTAssertTrue(stream.running)
        try Data().write(to: folder.appendingPathComponent("flush"))
        // Keep the main actor occupied so Stop precedes publication of the final batch.
        let written = folder.appendingPathComponent("sent")
        let writeDeadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: written.path), ContinuousClock.now < writeDeadline { usleep(1_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
        stream.stop()
        XCTAssertFalse(stream.running)
        let stopDeadline = ContinuousClock.now + .seconds(2)
        while !stream.text.contains("last batch"), ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(stream.text.hasSuffix("last batch\n"))
        XCTAssertEqual(stream.status, "Log stream stopped.")

        stream.start(cli: cli, project: project)
        try await waitForEnd(stream)
        XCTAssertEqual(stream.text, "new stream\n")
        XCTAssertEqual(stream.status, "Log stream ended.")

        let replacement = ["name": "replacement", "approot": folder.path, "status": "running"]
        try JSONSerialization.data(withJSONObject: ["raw": [replacement]]).write(to: folder.appendingPathComponent("list"))
        stream.start(cli: cli, project: project)
        try await waitForEnd(stream)
        XCTAssertTrue(stream.status.contains("no longer available"), stream.status)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("streams")), "start\nstart\n")
    }
}
