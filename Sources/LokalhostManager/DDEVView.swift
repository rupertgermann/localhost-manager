import AppKit
import SwiftUI

struct DDEVView: View {
    @ObservedObject var store: DDEVStore
    @State private var panel: Panel?
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool

    private enum Panel: Identifiable {
        case configuration(URL), logs(DDEVProject), shell(DDEVProject), deployerPull(DDEVProject), output
        case confirmation(DDEVAction, DDEVProject?, String)

        var id: String {
            switch self {
            case .configuration: "configuration"
            case .logs: "logs"
            case .shell: "shell"
            case .deployerPull: "deployerPull"
            case .output: "output"
            case .confirmation: "confirmation"
            }
        }
    }

    private var confirmationExpired: Bool {
        guard case let .confirmation(action, project, _) = panel else { return false }
        return !store.confirmationIsCurrent(action, project: project)
    }

    private var filteredProjects: [DDEVProject] {
        let term = store.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.projects.filter { project in
            term.isEmpty || [project.name, project.type, project.status, project.path]
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !store.available {
                ContentUnavailableView {
                    Label("DDEV CLI unavailable", systemImage: "terminal")
                } description: {
                    Text("Install DDEV to manage projects on this Mac.")
                } actions: {
                    Link("Install DDEV", destination: URL(string: "https://ddev.com/get-started/")!)
                    Button("Check Again") { Task { await store.refresh() } }
                }
            } else {
                HSplitView {
                    sidebar.frame(minWidth: 225, idealWidth: 290, maxWidth: 390)
                    detail.frame(minWidth: 395, maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                statusBar
            }
        }
        .background(.background)
        .onChange(of: filteredProjects.map(\.id)) {
            if let selected = store.selectedID, !filteredProjects.contains(where: { $0.id == selected }) {
                store.select(filteredProjects.first?.id)
            }
        }
        .task {
            let firstVisit = !store.inventoryAvailable && store.projects.isEmpty
            await store.refresh()
            if firstVisit, !Task.isCancelled, store.selectedID == nil {
                store.select(filteredProjects.first?.id)
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
                await store.refresh()
            }
        }
        .onChange(of: confirmationExpired) {
            if confirmationExpired { panel = nil }
        }
        .sheet(item: $panel) { panel in
            switch panel {
            case let .configuration(directory):
                DDEVConfigurationView(cli: store.cli, directory: directory) {
                    Task {
                        await store.refresh()
                        if let path = LocalVolumes().resolveLocalPath(directory.path),
                           let project = filteredProjects.first(where: { $0.path == path || $0.path == directory.path }) {
                            store.select(project.id)
                        }
                    }
                }
            case let .logs(project): DDEVLogsView(cli: store.cli, project: project)
            case let .shell(project): DDEVShellView(cli: store.cli, project: project)
            case let .deployerPull(project): DDEVDeployerPullView(store: store, project: project)
            case .output: outputPanel
            case let .confirmation(action, project, message):
                DDEVConfirmation(action: action, subject: project?.name, message: message) { confirmed in
                    Task { await store.perform(confirmed, project: project) }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 26, weight: .medium)).foregroundStyle(.teal)
                .frame(width: 46, height: 46)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("DDEV Projects").font(.largeTitle.bold())
                if store.inventoryAvailable {
                    let count = store.projects.count
                    if store.filter.isEmpty {
                        Text("\(count) \(count == 1 ? "project" : "projects") · \(store.projects.filter(\.isRunning).count) running")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(filteredProjects.count) of \(count) projects").foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button(action: chooseFolder) { Label("Configure Folder…", systemImage: "folder.badge.plus") }
                .disabled(!store.available || store.busy)
            Menu {
                Button("Start All Projects…") { request(.startAll) }
                Button("Stop All Projects…") { request(.stopAll) }
                Divider()
                Button("Power Off DDEV…") { request(.poweroff) }
            } label: { Label("Global Actions", systemImage: "globe") }
            .fixedSize()
            .disabled(!store.inventoryAvailable || store.busy)
            Button { Task { await store.refresh() } } label: {
                Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }
            .keyboardShortcut("r").help("Refresh DDEV projects and details")
            .disabled(store.loading || store.busy)
        }
        .padding(.horizontal, 20).padding(.vertical, 15)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Button { searchFocused = true } label: {
                    Label("Find projects", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut("f")
                    .help("Find projects")
                TextField("Filter projects", text: $store.filter)
                    .textFieldStyle(.plain).focused($searchFocused)
                    .help("Filter by name, type, status or project folder")
                    .onSubmit {
                        store.select(filteredProjects.first?.id)
                        listFocused = true
                    }
                if !store.filter.isEmpty {
                    Button { store.filter = "" } label: {
                        Label("Clear filter", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).help("Clear filter")
                }
            }
            .padding(7).background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            .padding(12)
            Divider()
            List(selection: Binding(get: { store.selectedID }, set: { store.select($0) })) {
                ForEach(filteredProjects) { project in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle().fill(project.isRunning ? Color.teal : Color.secondary)
                                .frame(width: 7, height: 7)
                            Text(verbatim: project.name).fontWeight(.semibold).lineLimit(1)
                        }
                        Text([project.status, project.type].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.callout)
                        Text(verbatim: project.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    .contentShape(Rectangle()).help(project.path).tag(project.id)
                }
            }
            .listStyle(.sidebar).focused($listFocused).onAppear { listFocused = true }
            .accessibilityLabel("DDEV projects")
            .overlay {
                if filteredProjects.isEmpty {
                    if store.loading { ProgressView("Loading projects…") }
                    else { Text(store.filter.isEmpty ? "No projects" : "No matching projects").foregroundStyle(.secondary) }
                }
            }
            if !store.sharedHealth.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(store.sharedHealth) { field in
                        LabeledContent(field.label) {
                            Text(verbatim: field.value).lineLimit(1).help(field.value)
                        }.accessibilityElement(children: .combine)
                    }
                }
                .font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder private var detail: some View {
        if let project = store.selected {
            DDEVDetailsView(project: project, details: store.details, loading: store.loading || store.loadingDetails,
                            canRun: store.inventoryAvailable && !store.busy,
                            back: { store.select(nil); listFocused = true },
                            perform: { request($0, project: project) },
                            showLogs: { panel = .logs(project) },
                            showShell: { panel = .shell(project) },
                            showDeployerPull: { panel = .deployerPull(project) },
                            report: store.report)
                .id(project.id)
        } else if !store.inventoryAvailable && !store.loading && store.error != nil {
            ContentUnavailableView("Couldn’t load projects", systemImage: "exclamationmark.triangle",
                                   description: Text("Use Refresh to try again, or Show Output to read the DDEV error."))
        } else {
            ContentUnavailableView {
                Label(store.inventoryAvailable && store.projects.isEmpty ? "No DDEV projects" : "Select a project",
                      systemImage: "square.3.layers.3d")
            } description: {
                if store.projects.isEmpty && store.inventoryAvailable {
                    Text("Choose Configure Folder to set up a project.")
                } else {
                    Text("Select a project in the list to see its services and actions.")
                }
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if store.busy || store.loading || store.loadingDetails {
                ProgressView().controlSize(.small)
                Text(store.busy ? "Running DDEV command…" : "Refreshing…")
            } else if let error = store.error {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(verbatim: error).lineLimit(1).help(error)
            } else if !store.output.isEmpty {
                Image(systemName: "text.alignleft")
                Text(verbatim: String(store.output.split(separator: "\n").first ?? "")).lineLimit(1)
            } else {
                Label("DDEV", systemImage: "terminal")
            }
            Spacer()
            Button("Show Output") { panel = .output }
                .disabled(store.output.isEmpty && store.error == nil)
        }
        .font(.callout).padding(.horizontal, 14).padding(.vertical, 6)
    }

    private var outputPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("DDEV Output").font(.title2.bold())
            DDEVOutputText(text: [store.error, store.output].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n"))
            HStack { Spacer(); Button("Close") { panel = nil }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(minWidth: 570, minHeight: 340)
    }

    private func chooseFolder() {
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.prompt = "Configure"
        chooser.message = "Choose the DDEV project folder."
        if chooser.runModal() == .OK, let directory = chooser.url { panel = .configuration(directory) }
    }

    private func request(_ action: DDEVAction, project: DDEVProject? = nil) {
        guard store.confirmationIsCurrent(action, project: project) else { return }
        let scope = "This applies to all \(store.projects.count) registered DDEV projects, including any hidden by your filter."
        let message: String
        switch action {
        case .startAll, .stopAll: message = scope
        case .poweroff: message = scope + " DDEV will also stop its shared containers."
        case .delete:
            var explanation = "DDEV will remove the project registration, containers and database. Your project files will stay in their folder."
            if let project, project.directory == nil {
                explanation += "\n\nThe registered folder is unavailable: " + project.path
            }
            message = explanation
        case .restore(let snapshot):
            message = "Replace this project’s database with the snapshot “\(store.details?.latestSnapshotDescription ?? snapshot)”?"
        case .updateAddons:
            let updates = store.details?.addons.compactMap { addon in
                addon.latestVersion.map { "\(addon.repository)  \(addon.version) → \($0)" }
            } ?? []
            message = updates.joined(separator: "\n") + "\n\nRestart the project after updating to use the new versions."
        default:
            Task { await store.perform(action, project: project) }
            return
        }
        panel = .confirmation(action, project, message)
    }
}

struct DDEVOutputText: View {
    let text: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: text).font(.callout.monospaced()).textSelection(.enabled).padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct DDEVConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    @State private var omitSnapshot = false
    let action: DDEVAction
    let subject: String?
    let message: String
    let perform: (DDEVAction) -> Void

    private var isDelete: Bool {
        if case .delete = action { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(action.title + (subject.map { " · " + $0 } ?? "")).font(.title2.bold())
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
            if isDelete {
                Picker("Database snapshot", selection: $omitSnapshot) {
                    Text("Create a snapshot before deleting").tag(false)
                    Text("Delete without a snapshot").tag(true)
                }.pickerStyle(.radioGroup)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isDelete ? "Delete Project" : action.title, role: isDelete ? .destructive : nil) {
                    dismiss()
                    perform(isDelete ? .delete(omitSnapshot: omitSnapshot) : action)
                }
            }
        }.padding(24).frame(width: 465)
    }
}
