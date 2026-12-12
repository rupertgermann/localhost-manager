import XCTest
@testable import LokalhostManager

final class DDEVDeployerDumpTests: XCTestCase {
    func testSaveDumpCreatesPrivateCopyAndReplacesOnlyTheConfirmedDestination() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let dump = folder.appendingPathComponent(".ddev/.downloads/db.sql")
        try files.createDirectory(at: dump.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sql = Data("SELECT 'fixture';\n".utf8)
        try sql.write(to: dump)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dump.path)
        let project = try DDEVProject(row: ["name": "fixture", "approot": folder.path])
        let source = try XCTUnwrap(project.deployerDump)
        let destination = folder.appendingPathComponent("saved.sql")
        try source.save(to: destination, replacing: nil)
        XCTAssertEqual(try Data(contentsOf: destination), sql)
        XCTAssertEqual(try files.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o600)

        let oldData = Data("old export".utf8)
        try oldData.write(to: destination)
        let oldLink = folder.appendingPathComponent("old.sql")
        try files.linkItem(at: destination, to: oldLink)
        XCTAssertThrowsError(try source.save(to: destination, replacing: nil))
        XCTAssertEqual(try Data(contentsOf: destination), oldData)
        let confirmed = try XCTUnwrap(DumpFileVersion(at: destination))
        try source.save(to: destination, replacing: confirmed)
        XCTAssertEqual(try Data(contentsOf: destination), sql)
        XCTAssertEqual(try Data(contentsOf: oldLink), oldData)
        XCTAssertThrowsError(try source.save(to: destination, replacing: confirmed))
        XCTAssertThrowsError(try source.save(to: dump, replacing: DumpFileVersion(at: dump)))
        XCTAssertEqual(try Data(contentsOf: dump), sql)

        let timestamp = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970))
        for (text, offset) in [("longer export", 0.0), ("new export", 0.25)] {
            try oldData.write(to: destination)
            try files.setAttributes([.modificationDate: timestamp], ofItemAtPath: destination.path)
            let beforeEdit = try XCTUnwrap(DumpFileVersion(at: destination))
            let edited = Data(text.utf8)
            let writer = try FileHandle(forWritingTo: destination)
            try writer.write(contentsOf: edited)
            try writer.close()
            try files.setAttributes([.modificationDate: timestamp.addingTimeInterval(offset)], ofItemAtPath: destination.path)

            XCTAssertThrowsError(try source.save(to: destination, replacing: beforeEdit)) { error in
                XCTAssertTrue(error.localizedDescription.contains("Choose Save Dump As… again"))
            }
            XCTAssertEqual(try Data(contentsOf: destination), edited)
        }
    }

    func testSaveRejectsDownloadsAndItsSubdirectoriesThroughSymlinks() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let downloads = folder.appendingPathComponent(".ddev/.downloads", isDirectory: true)
        let nested = downloads.appendingPathComponent("nested", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: downloads.appendingPathComponent("db.sql"))
        let alias = folder.appendingPathComponent("alias", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: downloads)
        let project = try DDEVProject(row: ["name": "fixture", "approot": folder.path])
        let source = try XCTUnwrap(project.deployerDump)

        for parent in [downloads, nested, alias, alias.appendingPathComponent("nested")] {
            let destination = parent.appendingPathComponent("saved.sql")
            XCTAssertThrowsError(try source.save(to: destination, replacing: nil)) { error in
                XCTAssertTrue(error.localizedDescription.contains("outside this project’s .ddev/.downloads"))
            }
            XCTAssertFalse(files.fileExists(atPath: destination.path))
        }
    }
}
