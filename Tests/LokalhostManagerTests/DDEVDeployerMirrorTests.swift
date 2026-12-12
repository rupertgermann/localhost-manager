import XCTest
@testable import LokalhostManager

final class DDEVDeployerMirrorTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("Deployer mirror \(UUID())")
    private var project: URL { root.appendingPathComponent("project") }
    private var bin: URL { root.appendingPathComponent("bin") }

    override func setUpWithError() throws {
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        for directory in [".ddev/providers", ".git/hooks", "uploads/images", "other"] {
            try files.createDirectory(at: project.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try Data().write(to: project.appendingPathComponent(".hosts.yml"))
        // Keep real ddev, ssh and rsync off PATH even if a fixture fails.
        for utility in ["/usr/bin/mktemp", "/bin/cat", "/bin/rm", "/bin/realpath"] {
            let url = URL(fileURLWithPath: utility)
            try files.createSymbolicLink(at: bin.appendingPathComponent(url.lastPathComponent), withDestinationURL: url)
        }
        try command("ddev", #"printf '\n/srv\n\n\nstage.invalid\n'"#)
        try command("ssh", #"""
        if [ "$1" = -G ]; then
            printf 'hostname stage.invalid\nuser test\nport 22\n'
        elif [ -n "$MISSING_SOURCE" ]; then
            case "$*" in *"test -d /srv/current/$MISSING_SOURCE "*) exit 1 ;; esac
        fi
        """#)
        try command("rsync", #"printf '%s\n' "$PWD" >> "$MIRRORS""#)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    private func command(_ name: String, _ body: String) throws {
        let path = bin.appendingPathComponent(name)
        try ("#!/bin/sh\nset -eu\n" + body + "\n").write(to: path, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    private func mirror(_ paths: [String], missingSource: String = "", expecting destinations: [String] = []) throws {
        let helper = try DDEVDeployerProvider.resourceDirectory().appendingPathComponent(DDEVDeployerProvider.helper)
        let log = root.appendingPathComponent("mirrors")
        try Data().write(to: log)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [helper.path, "mirror-files"]
        process.environment = [
            "PATH": bin.path, "TMPDIR": root.path, "MIRRORS": log.path, "DDEV_APPROOT": project.path,
            "DDEV_PROJECT": "shop", "host": "stage", "MISSING_SOURCE": missingSource,
            "DDEV_FILES_DIRS": paths.map { "/var/www/html/" + $0 }.joined(separator: ",")
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus == 0, !destinations.isEmpty, "\(paths) \(message)")
        let mirrored = try String(contentsOf: log).components(separatedBy: .newlines).filter { !$0.isEmpty }
        let actual = mirrored.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let expected = destinations.map { project.appendingPathComponent($0).resolvingSymlinksInPath().path }
        XCTAssertEqual(actual, expected, "\(paths) \(message)")
    }

    func testCaseAliasesOfMetadataOrOverlappingDirectoriesStopBeforeFirstMirror() throws {
        guard files.fileExists(atPath: project.appendingPathComponent(".DDEV").path) else {
            throw XCTSkip("Requires a case-insensitive volume.")
        }
        for target in [".DDEV", ".Ddev/providers", ".Git", ".GIT/hooks", "UPLOADS", "Uploads/images"] {
            try mirror(["uploads", target])
        }
        try mirror(["Uploads/images", "uploads"])
    }

    func testProtectedAndOverlappingDirectoriesThroughLinksStopBeforeFirstMirror() throws {
        let aliases = [
            "root": project, "external": root,
            "git": project.appendingPathComponent(".git"),
            "config": project.appendingPathComponent(".ddev"),
            "files": project.appendingPathComponent("uploads")
        ]
        for (alias, target) in aliases {
            try files.createSymbolicLink(at: project.appendingPathComponent(alias), withDestinationURL: target)
        }
        for target in ["root", "external", ".ddev", ".git", "git/hooks", "config/providers", "uploads", "files", "files/images"] {
            try mirror(["uploads", target])
        }
        try mirror(["files/images", "uploads"])
        try mirror(["files", "other"], expecting: ["uploads", "other"])
    }

    func testBothSourcesMustExistBeforeMirroringSeparateDirectories() throws {
        try mirror(["uploads", "other"], missingSource: "uploads")
        try mirror(["uploads", "other"], missingSource: "other")
        try mirror(["uploads", "other"], expecting: ["uploads", "other"])
    }

    func testDestinationContainingLinkedMetadataStopsBeforeFirstMirror() throws {
        for name in [".git", ".ddev"] {
            let metadata = project.appendingPathComponent(name)
            let nested = project.appendingPathComponent("uploads/metadata")
            try files.moveItem(at: metadata, to: nested)
            try files.createSymbolicLink(at: metadata, withDestinationURL: nested)
            try mirror(["other", "uploads"])
            try files.removeItem(at: metadata)
            try files.moveItem(at: nested, to: metadata)
        }
    }
}
