import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var catalog = Catalog()
    @Published private(set) var inventory = ListenerInventory(listeners: [], warning: nil, visibility: .unavailable)
    @Published private(set) var refreshing = false
    @Published private(set) var ready = false
    @Published private(set) var saving = false
    @Published var message: String?
    let dataDirectory: URL
    @Published private(set) var managed: [UUID: ManagedStatus] = [:]
    @Published private(set) var managedErrors: [UUID: String] = [:]
    @Published private(set) var actions: [String: ServiceAction] = [:]
    @Published private(set) var excludedDirectories: Set<String> = []
    private var refreshRequested = false

    var localProjects: [Project] {
        catalog.projects.filter { !excludedDirectories.contains($0.directory) }
    }

    init(dataDirectory: URL? = nil) {
        let environment = ProcessInfo.processInfo.environment
        if let dataDirectory { self.dataDirectory = dataDirectory }
        else if let path = environment["LOKALHOST_DATA_DIR"], !path.isEmpty {
            self.dataDirectory = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            self.dataDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Lokalhost Manager", isDirectory: true)
        }
    }

    func load() async {
        let file = dataDirectory.appendingPathComponent("catalog.json")
        do {
            catalog = try await Task.detached {
                try Catalog.read(from: file)
            }.value
            ready = true
        } catch {
            message = "Could not load saved services. \(error.localizedDescription)"
        }
        await refresh()
    }

    func refresh(scan: () async throws -> ListenerInventory = ListenerInventory.scan) async {
        guard !refreshing else { refreshRequested = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshRequested = false
            let snapshot: ListenerInventory
            do { snapshot = try await scan() }
            catch {
                inventory = ListenerInventory(listeners: inventory.listeners, warning: error.localizedDescription, visibility: .unavailable)
                continue
            }
            let jobs = ManagedJobs(directory: dataDirectory), savedCatalog = catalog, listeners = snapshot.listeners
            (managed, managedErrors, excludedDirectories) = await Task.detached {
                var states: [UUID: ManagedStatus] = [:], errors: [UUID: String] = [:]
                for service in savedCatalog.services {
                    do { states[service.id] = try jobs.status(service.id, listeners: listeners) }
                    catch { errors[service.id] = error.localizedDescription }
                }
                let volumes = LocalVolumes()
                let directories = Set(savedCatalog.projects.map(\.directory) + savedCatalog.services.compactMap(\.directory))
                return (states, errors, directories.filter { volumes.resolveLocalPath($0) == nil })
            }.value
            inventory = snapshot
        } while refreshRequested
    }

    func perform(_ action: ServiceAction, row: ServiceRow) async {
        guard ready, actions[row.id] == nil else { return }
        do { try inventory.requireCurrent() }
        catch { message = error.localizedDescription; return }
        if let error = row.controlError { message = error; return }
        actions[row.id] = action
        defer { actions[row.id] = nil }
        message = nil
        let jobs = ManagedJobs(directory: dataDirectory)
        do {
            if let warning = try await jobs.perform(action, row: row, services: catalog.services) {
                message = "\(row.name): \(warning)"
            }
        } catch { message = "\(row.name): \(error.localizedDescription)" }
        while refreshing {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        await refresh()
    }

    func setHidden(_ rule: HiddenServiceRule, hidden: Bool) async {
        var next = catalog
        var rules = (next.hiddenServices ?? []).filter { $0 != rule }
        if hidden { rules.append(rule) }
        next.hiddenServices = rules
        do {
            try await save(next)
            message = nil
        } catch { message = error.localizedDescription }
    }

    func save(_ next: Catalog) async throws {
        guard ready, !saving else { throw ManagerError("The project file cannot be written right now.") }
        saving = true
        defer { saving = false }
        let file = dataDirectory.appendingPathComponent("catalog.json")
        try await Task.detached {
            try next.write(to: file)
        }.value
        catalog = next
    }
}
