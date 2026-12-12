import SwiftUI

@MainActor
final class DDEVStore: ObservableObject {
    let cli: DDEVCLI
    @Published private(set) var projects: [DDEVProject] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var details: DDEVDetails?
    @Published private(set) var sharedHealth: [DDEVField] = []
    @Published var filter = ""
    @Published private(set) var loading = false
    @Published private(set) var loadingDetails = false
    @Published private(set) var busy = false
    @Published private(set) var inventoryAvailable = false
    @Published private(set) var error: String?
    @Published private(set) var output = ""
    private var selectionRevision = 0
    private var inventoryRevision = 0
    private var detailTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?

    init(cli: DDEVCLI = DDEVCLI()) { self.cli = cli }

    var available: Bool { cli.executable != nil }
    var selected: DDEVProject? { projects.first { $0.id == selectedID } }

    func select(_ id: String?) {
        guard id != selectedID else { return }
        selectionRevision += 1
        selectedID = id
        details = nil
        if inventoryAvailable { error = projects.compactMap(\.inventoryWarning).first }
        loadDetails()
    }

    func refresh() async {
        guard !busy, !loading else { return }
        await reload()
    }

    private func reload() async {
        inventoryRevision += 1
        let revision = inventoryRevision
        loading = true
        defer { if revision == inventoryRevision { loading = false } }
        do {
            let latest = try await cli.projects()
            guard revision == inventoryRevision, !Task.isCancelled else { return }
            let previous = selected
            projects = latest
            inventoryAvailable = true
            error = latest.compactMap(\.inventoryWarning).first
            healthTask?.cancel()
            healthTask = Task { [weak self, cli] in
                let fields = (try? await cli.sharedHealth(for: latest)) ?? []
                guard !Task.isCancelled, self?.inventoryRevision == revision else { return }
                self?.sharedHealth = fields
            }
            if selected?.path != previous?.path { select(nil) }
            else { loadDetails() }
        } catch {
            guard revision == inventoryRevision, !Task.isCancelled else { return }
            inventoryAvailable = false
            details = nil
            sharedHealth = []
            detailTask?.cancel()
            loadingDetails = false
            self.error = error.localizedDescription
        }
    }

    private func loadDetails() {
        detailTask?.cancel()
        guard let project = selected, inventoryAvailable else {
            loadingDetails = false
            return
        }
        loadingDetails = true
        detailTask = Task { [weak self, cli] in
            do {
                let base = try await cli.details(for: project, includeExtras: false)
                guard !Task.isCancelled else { return }
                self?.details = base
                let full = try await cli.supplements(for: project, details: base)
                guard !Task.isCancelled else { return }
                self?.details = full
                self?.loadingDetails = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.details = nil
                self.loadingDetails = false
                self.error = [self.error, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
            }
        }
    }

    func report(_ message: String) { error = message }

    var outputForDisplay: String {
        guard let error, !error.isEmpty, !output.contains(error) else { return output }
        return output.isEmpty ? error : error + "\n\n" + output
    }

    // A confirmation can outlive the details that supplied its arguments.
    func confirmationIsCurrent(_ action: DDEVAction, project: DDEVProject?) -> Bool {
        let ready = inventoryAvailable && !loading && !loadingDetails && project != nil && project == selected
        switch action {
        case .restore(let snapshot):
            return ready && details?.hasDatabase == true && details?.latestSnapshot == snapshot
        case .updateAddons(let names):
            return ready && !names.isEmpty && details?.addonUpdates.map(\.repository) == names
        default:
            return true
        }
    }

    func perform(_ action: DDEVAction, project: DDEVProject?) async {
        guard confirmationIsCurrent(action, project: project) else { return }
        let confirmedSelection = selectionRevision
        let title = [action.title, project?.name].compactMap { $0 }.joined(separator: " · ")
        await runAction(title) { [cli] update in
            let directory: URL?
            if action.isGlobal {
                directory = nil
            } else if case .delete = action, let project {
                // DDEV can unlist a registered project even after its folder has disappeared.
                guard !project.path.isEmpty, try await cli.projects().contains(where: {
                    $0.name == project.name && $0.path == project.path
                }) else {
                    throw ManagerError("This DDEV project has moved or is no longer available. Select it again.")
                }
                directory = nil
            } else if let project {
                directory = try await cli.validatedDirectory(for: project, requireRunning: action == .snapshot)
            } else { throw ManagerError("Select a DDEV project first.") }
            if action == .snapshot, let project, let directory {
                return try await cli.createVerifiedSnapshot(for: project, in: directory, beforePull: false, onOutput: update)
            }
            if case let .xdebug(enabled) = action, let project {
                return try await cli.setXdebug(enabled, for: project, onOutput: update)
            }
            if case let .restore(confirmed) = action, let project, let directory {
                let latest = try await cli.latestSnapshot(for: project, in: directory)
                guard latest == confirmed, self.selectionRevision == confirmedSelection else {
                    throw ManagerError("The snapshot changed or is no longer available. Review the latest snapshot and try again.")
                }
            }
            guard self.confirmationIsCurrent(action, project: project) else {
                throw ManagerError("The selected DDEV project changed. Review its details and try again.")
            }
            let arguments = try action.arguments(projectName: project?.name)
            return try await cli.run(arguments, directory: directory, onOutput: update)
        }
    }

    func performDeployerPull(_ pull: DDEVDeployerPull) async -> DDEVDeployerPull.Result? {
        let project = pull.project
        var result: DDEVDeployerPull.Result?
        await runAction("TYPO3 Deployer Pull · \(project.name) · \(pull.host) · \(pull.mode.rawValue)") { [self] update in
            guard let selected, selected.id == project.id, selected.directory == project.directory else {
                throw ManagerError("Select the project again before pulling.")
            }
            let completed = try await cli.deployerPull(pull, onOutput: update)
            result = completed
            return completed.output
        }
        return result
    }

    private func runAction(_ title: String, operation: (@escaping @MainActor @Sendable (String) -> Void) async throws -> String) async {
        guard !busy, inventoryAvailable else { return }
        busy = true
        defer { busy = false }
        inventoryRevision += 1
        loading = false
        detailTask?.cancel()
        loadingDetails = false
        error = nil
        output = title + "…"
        var failure: String?
        do {
            let result = try await operation { [weak self] text in self?.output = title + "\n" + text }
            output = result.isEmpty ? title + " completed." : title + "\n" + result
        } catch {
            failure = error.localizedDescription
            output = title + "\n" + error.localizedDescription
        }
        await reload()
        if let failure { error = failure }
    }
}
