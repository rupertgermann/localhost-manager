import XCTest
@testable import LokalhostManager

final class CatalogTests: XCTestCase {
    func testCatalogReplacesAnExistingFileWithOwnerOnlyPermissions() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? files.removeItem(at: directory) }
        let file = directory.appendingPathComponent("catalog.json")
        let old = Catalog()
        try JSONEncoder().encode(old).write(to: file)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        let updated = Catalog(services: [ServiceRecord(name: "Example", startCommand: "npm run dev")])
        try updated.write(to: file)

        XCTAssertEqual(try Catalog.read(from: file).services.first?.name, "Example")
        let attributes = try files.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testHiddenServiceRulesPersistAndMatchExactNamesOrHostPorts() throws {
        let old = try JSONDecoder().decode(Catalog.self, from: Data(#"{"projects":[],"services":[]}"#.utf8))
        XCTAssertFalse(old.hides(name: "node", ports: [3000]))
        var catalog = old
        catalog.hiddenServices = [.name("node"), .port(3000)]
        catalog = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(catalog))
        XCTAssertTrue(catalog.hides(name: "Node", ports: [3001]))
        XCTAssertTrue(catalog.hides(name: "python", ports: [3000, 8000]))
        XCTAssertFalse(catalog.hides(name: "node-helper", ports: [13000]))

        catalog.hiddenServices?.removeAll { $0 == .name("node") }
        XCTAssertFalse(catalog.hides(name: "node", ports: [3001]))
        XCTAssertTrue(catalog.hides(name: "node", ports: [3000]))
    }

    func testCategoryFollowsTheProcessRatherThanTheSavedLabel() {
        let saved = ServiceRecord(name: "Python API", executable: "/opt/homebrew/bin/node")
        let cases: [(LocalListener?, ProcessCategory)] = [
            (nil, .node),
            (LocalListener(pid: 10, name: "next-server (v16.0.0)", executable: "/usr/local/bin/node"), .node),
            (LocalListener(pid: 11, name: "python3.13"), .python),
            (LocalListener(pid: 12, name: "redis-server"), .database),
            (LocalListener(pid: 13, name: "com.docker.backend"), .docker),
            (LocalListener(pid: 14, name: "my-node-tools"), .other)
        ]
        for (listener, expected) in cases {
            XCTAssertEqual(ServiceRow(record: saved, listener: listener).category, expected)
        }
    }

    func testListDistinguishesSameNamedProcessesByTheirWorkingDirectory() {
        let first = LocalListener(pid: 10, name: "node", directory: "/projects/frontend")
        let second = LocalListener(pid: 11, name: "node", directory: "/projects/api")
        let hidden = LocalListener(pid: 12, name: "node")
        let rows = Catalog().rows(for: [first, second, hidden])
        XCTAssertEqual(rows.first { $0.listener?.pid == 10 }?.workingDirectories, ["/projects/frontend"])
        XCTAssertEqual(rows.first { $0.listener?.pid == 11 }?.workingDirectories, ["/projects/api"])
        XCTAssertEqual(rows.first { $0.listener?.pid == 12 }?.workingDirectories, [])
    }

    func testAddProjectRejectsDuplicateFoldersAndPreservesServiceAssignments() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Website")
        let child = folder.appendingPathComponent("Frontend")
        let link = root.appendingPathComponent("Link")
        let file = root.appendingPathComponent("catalog.json")
        try files.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(at: link, withDestinationURL: folder)

        let service = ServiceRecord(name: "Web", directory: child.path)
        let catalog = try Catalog(services: [service]).addingProject(name: "Site", directory: folder.path)
        try catalog.write(to: file)
        let site = try XCTUnwrap(catalog.projects.first)
        var duplicates = [folder, link]
        let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data" + site.directory)
        if files.fileExists(atPath: dataVolume.path) { duplicates.append(dataVolume) }
        for directory in duplicates {
            XCTAssertThrowsError(try catalog.addingProject(name: "Copy", directory: directory.path).write(to: file)) {
                XCTAssertTrue($0.localizedDescription.contains(site.name))
            }
        }

        let saved = try Catalog.read(from: file)
        XCTAssertEqual(saved.projects.map(\.id), [site.id])
        XCTAssertEqual(saved.rows(for: []).first?.projectID, site.id)
        let nested = try saved.addingProject(name: "Frontend", directory: child.path)
        XCTAssertEqual(nested.projects.count, 2)
        XCTAssertEqual(nested.rows(for: []).first?.projectID, nested.projects.last?.id)
    }

    func testExistingProjectAndServiceUseTheSamePhysicalDirectoryAsTheListener() throws {
        let name = "lokalhost-path-" + UUID().uuidString
        let folder = URL(fileURLWithPath: "/private/tmp/" + name)
        let child = folder.appendingPathComponent("Frontend")
        let alias = "/tmp/" + name
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let project = Project(name: "Website", directory: alias)
        let saved = ServiceRecord(name: "Gespeichertes Frontend", directory: alias + "/Frontend", executable: "/bin/node")
        let container = DockerRecord(socket: "/local.sock", key: .container("test"), name: "db",
                                     instance: "db", directory: alias)
        let old = Catalog(projects: [project], services: [saved], docker: [container])
        let file = folder.appendingPathComponent("catalog.json")
        try JSONEncoder().encode(old).write(to: file)
        let catalog = try Catalog.read(from: file)
        let listener = LocalListener(pid: 42, name: "node", directory: child.path, executable: "/bin/node")
        let rows = catalog.rows(for: [listener])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.record?.id, saved.id)
        XCTAssertEqual(rows.first?.projectID, project.id)
        XCTAssertEqual(catalog.docker?.first?.directory, folder.path)
    }

    func testNewServerOnDifferentPortDoesNotTakeOverSavedService() throws {
        let api = ServiceRecord(name: "API", directory: "/work/site", executable: "/bin/node",
                                lastIdentity: ProcessIdentity(pid: 42, uid: 501, seconds: 10, microseconds: 2),
                                externalPorts: [HostBinding(family: "IPv4", host: "127.0.0.1", port: 3000)])
        let storybook = LocalListener(pid: 43, name: "Storybook",
                                      identity: ProcessIdentity(pid: 43, uid: 501, seconds: 11, microseconds: 0),
                                      directory: api.directory, executable: api.executable,
                                      bindings: [HostBinding(family: "IPv4", host: "127.0.0.1", port: 6006)])

        let rows = Catalog(services: [api]).rows(for: [storybook])
        XCTAssertEqual(rows.count, 2)
        let saved = try XCTUnwrap(rows.first { $0.record?.id == api.id })
        XCTAssertEqual(saved.name, "API")
        XCTAssertNil(saved.listener)
        let other = try XCTUnwrap(rows.first { $0.listener?.identity == storybook.identity })
        XCTAssertEqual(other.name, "Storybook")
        XCTAssertNil(other.record)
        XCTAssertEqual(other.bindings.map(\.port), [6006])
    }

    func testConfirmedProcessKeepsItsServiceWhenAnotherProcessUsesItsOldDirectoryAndPort() throws {
        let binding = HostBinding(family: "IPv4", host: "127.0.0.1", port: 3000)
        let identity = ProcessIdentity(pid: 42, uid: getuid(), seconds: 10, microseconds: 2)
        let api = ServiceRecord(name: "API", directory: "/work/site", executable: "/bin/node",
                                lastIdentity: identity, externalPorts: [binding])
        let other = LocalListener(pid: 43, name: "node",
                                  identity: ProcessIdentity(pid: 43, uid: getuid(), seconds: 11, microseconds: 0),
                                  directory: api.directory, executable: api.executable, bindings: [binding])
        let current = LocalListener(pid: 42, name: "node", identity: identity,
                                    directory: "/work/site/api", executable: api.executable,
                                    bindings: [HostBinding(family: "IPv4", host: "127.0.0.1", port: 3100)])

        let rows = Catalog(services: [api]).rows(for: [other, current])
        let saved = try XCTUnwrap(rows.first { $0.record?.id == api.id })
        XCTAssertEqual(saved.listener?.identity, identity)
        XCTAssertNil(saved.controlError)
    }

    func testManualAssignmentSurvivesRefreshAndDoesNotClaimAnotherServiceSharingItsPort() throws {
        let project = Project(name: "Website", directory: "/work/site")
        let alternate = Project(name: "Werkzeuge", directory: "/tools")
        let identity = ProcessIdentity(pid: 42, uid: 501, seconds: 10, microseconds: 2)
        let listener = LocalListener(pid: 42, name: "Frontend", identity: identity, directory: "/work/site/client", executable: "/bin/node", bindings: [HostBinding(family: "IPv4", host: "*", port: 8080)])
        var catalog = Catalog(projects: [project, alternate])
        let initial = try XCTUnwrap(catalog.rows(for: [listener]).first)
        XCTAssertEqual(initial.projectID, project.id)
        var record = initial.editableRecord
        record.projectID = alternate.id
        catalog.services = [record]
        let assigned = try XCTUnwrap(catalog.rows(for: [listener]).first)
        XCTAssertEqual(assigned.projectID, alternate.id)
        var other = listener
        other.identity?.seconds += 1
        other.directory = "/work/site-copy"
        let result = catalog.rows(for: [other])
        XCTAssertNil(result.first { $0.listener != nil }?.projectID)
        XCTAssertNil(result.first { $0.record?.id == record.id }?.listener)
    }
}
