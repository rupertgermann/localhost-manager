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
        let destination = folder.appendingPathComponent("saved.sql")
        try project.saveDeployerDump(to: destination, replaceExisting: false)
        XCTAssertEqual(try Data(contentsOf: destination), sql)
        XCTAssertEqual(try files.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o600)

        let oldData = Data("old export".utf8)
        try oldData.write(to: destination)
        let oldLink = folder.appendingPathComponent("old.sql")
        try files.linkItem(at: destination, to: oldLink)
        XCTAssertThrowsError(try project.saveDeployerDump(to: destination, replaceExisting: false))
        XCTAssertEqual(try Data(contentsOf: destination), oldData)
        try project.saveDeployerDump(to: destination, replaceExisting: true)
        XCTAssertEqual(try Data(contentsOf: destination), sql)
        XCTAssertEqual(try Data(contentsOf: oldLink), oldData)
        XCTAssertThrowsError(try project.saveDeployerDump(to: dump, replaceExisting: true))
        XCTAssertEqual(try Data(contentsOf: dump), sql)
    }
}
