import AppKit
import Darwin
import XCTest
@testable import LokalhostManager

final class DDEVTerminalTests: XCTestCase {
    func testLinksOpenOnlyDDEVProjectDirectoriesAndExpectedHandlers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DDEV test & + \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var vscode = URLComponents()
        vscode.scheme = "vscode"
        vscode.host = "file"
        vscode.path = folder.path
        vscode.query = "windowId=_blank"
        var phpstorm = URLComponents()
        phpstorm.scheme = "phpstorm"
        phpstorm.host = "open"
        phpstorm.queryItems = [URLQueryItem(name: "file", value: folder.path)]
        for link in [folder.absoluteString, try XCTUnwrap(vscode.string), try XCTUnwrap(phpstorm.string), "https://example.ddev.site:8443"] {
            XCTAssertNotNil(DDEVTerminalLink.url(for: link))
        }
        for link in ["file://nas/private/tmp", "file:///bin/sh", "vscode://command/do-anything", "phpstorm://open?file=/bin/sh", "javascript:alert(1)", "https://user@example.com"] {
            XCTAssertNil(DDEVTerminalLink.url(for: link))
        }
    }

    @MainActor
    func testTerminalUsesSelectedFolderReadsInputResizesAndRetainsExitOutput() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DDEV '$ test \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = DDEVTerminalSession()
        defer { session.stop() }
        session.start(executable: "/bin/sh", directory: folder, arguments: ["-c", "test -t 0 && test -t 1 || exit 6; pwd > cwd; read -r answer; stty size > size; echo output-$answer; exit 7"])
        let view = try XCTUnwrap(session.terminal)
        view.setFrameSize(NSSize(width: 940, height: 520))
        let size = view.getWindowSize()
        view.send(source: view, data: Array("fixture\r".utf8)[...])
        try await waitUntil { !session.isRunning && String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("output-fixture") }
        XCTAssertEqual(session.exitMessage, "DDEV exited with status 7.")
        let recordedDirectory = try String(contentsOf: folder.appendingPathComponent("cwd")).trimmingCharacters(in: .newlines)
        XCTAssertEqual(recordedDirectory, LocalVolumes().resolveLocalPath(folder.path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("size")).trimmingCharacters(in: .whitespacesAndNewlines), "\(size.ws_row) \(size.ws_col)")
    }

    @MainActor
    func testStoppingTerminalReapsItsProcessAndStopsItsChild() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = DDEVTerminalSession()
        defer { session.stop() }
        session.start(executable: "/bin/sh", directory: folder, arguments: ["-c", "sleep 30 & echo $! > child; wait"])
        let pid = try XCTUnwrap(session.terminal?.process.shellPid)
        let file = folder.appendingPathComponent("child")
        try await waitUntil { (try? String(contentsOf: file)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } != nil }
        let child = try XCTUnwrap(Int32(String(contentsOf: file).trimmingCharacters(in: .whitespacesAndNewlines)))
        session.stop()
        try await waitUntil { !session.isRunning && kill(pid, 0) == -1 && kill(child, 0) == -1 }
        XCTAssertEqual(waitpid(pid, nil, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !condition() {
            if Date() > deadline { throw ManagerError("Timed out waiting for the fixture terminal.") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
