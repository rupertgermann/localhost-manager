import XCTest
@testable import LokalhostManager

final class DockerActionTests: XCTestCase {
    private func simulatedDocker(_ body: String) throws -> DockerCLI {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("docker")
        try """
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        [ "$1" = --host ] && [ "$2" = unix:///fixture.sock ] || exit 2
        shift 2
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return DockerCLI(socket: "/fixture.sock", executable: script.path)
    }

    @MainActor
    func testRefreshKeepsSurvivorActionableWhenAnotherContainerDisappearsDuringInspect() async throws {
        let survivor = String(repeating: "a", count: 64)
        let removed = String(repeating: "b", count: 64)
        let cli = try simulatedDocker("""
        case "$1 $2" in
          "container ls")
            echo \(survivor)
            if [ ! -f listed ]; then echo \(removed); touch listed; fi
            ;;
          "inspect --type")
            [ "$6" = \(survivor) ] || exit 3
            if [ "$7" = \(removed) ]; then
              echo '{"id":"\(survivor)","name":"web","state":"paused"}'
              echo 'Error: No such container: \(removed)' >&2
              exit 1
            fi
            state=running
            if [ -f stopped ]; then state=exited; fi
            echo "{\\"id\\":\\"\(survivor)\\",\\"name\\":\\"web\\",\\"state\\":\\"$state\\"}"
            ;;
          "container stop") [ "$3" = \(survivor) ] && touch stopped;;
          *) exit 4;;
        esac
        """)
        let store = DockerStore(cli: cli)
        let saved = DockerRecord(socket: cli.socket, key: .container(removed), name: "db", instance: "db")
        let catalog = Catalog(docker: [saved])

        await store.refresh()
        let rows = store.inventory.rows(socket: cli.socket, catalog: catalog, showStopped: false)
        XCTAssertNil(store.inventory.error)
        XCTAssertEqual(rows.first { $0.id == saved.key }?.status, "Container missing")
        let web = try XCTUnwrap(rows.first { $0.current?.id == survivor })
        XCTAssertEqual(web.status, "Running")
        try await store.perform(.stop, on: web)
        XCTAssertEqual(store.inventory.containers.first?.state, "exited")
    }

    @MainActor
    func testRefreshSurfacesSecondDisappearanceWithoutRetryingAgain() async throws {
        let first = String(repeating: "a", count: 64)
        let second = String(repeating: "b", count: 64)
        let cli = try simulatedDocker("""
        case "$1 $2" in
          "container ls")
            for id in \(first) \(second); do
              if [ ! -f "$id" ]; then echo "$id"; break; fi
            done
            ;;
          "inspect --type")
            touch "$6"
            echo "Error response from daemon: No such object: $6" >&2
            exit 1
            ;;
          *) exit 2;;
        esac
        """)
        let store = DockerStore(cli: cli)
        await store.refresh()
        XCTAssertFalse(store.inventory.available)
        XCTAssertTrue(try XCTUnwrap(store.inventory.error).contains("No such object: \(second)"))
    }

    @MainActor
    func testConnectionFailureDuringInspectStaysVisibleEvenIfAContainerIsAlsoMissing() async throws {
        let offline = "Cannot connect to the Docker daemon"
        let id = String(repeating: "a", count: 64)
        for diagnostic in [offline, "Error: No such container: \(id)\n\(offline)"] {
            let cli = try simulatedDocker("""
            case "$1 $2" in
              "container ls") echo \(id);;
              "inspect --type")
                if [ -f failed ]; then exit 0; fi
                touch failed
                echo '\(diagnostic)' >&2
                exit 1
                ;;
              *) exit 2;;
            esac
            """)
            let store = DockerStore(cli: cli)
            await store.refresh()
            XCTAssertFalse(store.inventory.available)
            XCTAssertTrue(try XCTUnwrap(store.inventory.error).contains(offline))
        }
    }

    @MainActor
    func testRecreatedReplicaIsRereadWithoutStartingItsReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = String(repeating: "a", count: 64)
        let replacement = String(repeating: "b", count: 64)
        let state = dir.appendingPathComponent("id")
        try original.write(to: state, atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("docker")
        try """
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        [ "$1" = --host ] && [ "$2" = unix:///fixture.sock ] || exit 2
        shift 2
        id=$(cat id)
        case "$1 $2" in
          "container ls") echo "$id";;
          "inspect --type")
            for requested do :; done
            [ "$requested" = "$id" ] || { echo 'No such container' >&2; exit 1; }
            echo "{\\"id\\":\\"$id\\",\\"name\\":\\"web-1\\",\\"state\\":\\"exited\\",\\"project\\":\\"shop\\",\\"service\\":\\"web\\",\\"number\\":\\"1\\"}"
            ;;
          *) touch mutation; exit 1;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let store = DockerStore(cli: DockerCLI(socket: "/fixture.sock", executable: script.path))
        await store.refresh()
        let selected = try XCTUnwrap(store.inventory.rows(socket: store.cli.socket, catalog: Catalog(), showStopped: true).first)
        try replacement.write(to: state, atomically: true, encoding: .utf8)
        do {
            try await store.perform(.start, on: selected)
            XCTFail("Die gewählte Instanz wurde ersetzt")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mutation").path))
        }
        XCTAssertEqual(store.inventory.containers.first?.id, replacement)
    }

    func testLogTailKeepsBothStreamsInOrderAndBoundsLongLines() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = String(repeating: "f", count: 64)
        let script = dir.appendingPathComponent("docker")
        try """
        #!/bin/sh
        [ "$*" = "--host unix:///fixture.sock logs --tail 200 \(id)" ] || exit 2
        head -c 90000 /dev/zero | tr '\\000' x
        echo 'stderr marker' >&2
        echo 'stdout marker'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let cli = DockerCLI(socket: "/fixture.sock", executable: script.path)
        let tail = try await cli.logs(id: id)
        XCTAssertEqual(tail.utf8.count, 64 * 1024)
        XCTAssertTrue(tail.hasSuffix("stderr marker\nstdout marker\n"))
    }
}
