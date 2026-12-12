import XCTest
@testable import LokalhostManager

final class ExternalLogTests: XCTestCase {
    func testReadingDuringCompactionKeepsTheAvailableTail() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let chunk = Data(repeating: 65, count: 64 * 1024)
        try chunk.write(to: file)
        let writer = Task.detached {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            for _ in 0..<2_000 {
                try handle.seekToEnd()
                try handle.write(contentsOf: chunk)
                usleep(100)
                try handle.truncate(atOffset: UInt64(chunk.count))
                usleep(100)
            }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("final message".utf8))
        }
        var shortReads = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if case let .output(text, _) = FileLog.read(path: file.path) {
                if text.hasSuffix("final message") { break }
                if text.utf8.count == chunk.count { continue }
            }
            shortReads += 1
        }
        try await writer.value
        XCTAssertEqual(shortReads, 0, "The file always contained at least 64 KiB")
        guard case let .output(text, _) = FileLog.read(path: file.path) else { return XCTFail("Missing final output") }
        XCTAssertTrue(text.hasSuffix("final message"))
    }

    func testLogDisplaysMissingEmptyAndLatestOutputFromConfiguredFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        guard case .unavailable = FileLog.read(path: nil),
              case .unavailable = FileLog.read(path: file.path) else { return XCTFail("Missing source") }
        try Data().write(to: file)
        XCTAssertEqual(FileLog.read(path: file.path), .empty)
        let output = String(repeating: "a", count: 100_000) + "\nNeueste Ausgabe"
        try Data(output.utf8).write(to: file)
        guard case .output(let text, true) = FileLog.read(path: file.path) else { return XCTFail("Expected a bounded tail") }
        XCTAssertTrue(text.hasSuffix("\nNeueste Ausgabe"))
        XCTAssertLessThan(text.utf8.count, output.utf8.count)
    }
}
