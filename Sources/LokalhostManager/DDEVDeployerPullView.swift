import Accessibility
import AppKit
import SwiftUI

struct DDEVDeployerPullView: View {
    @ObservedObject var store: DDEVStore
    let project: DDEVProject

    @Environment(\.dismiss) private var dismiss
    @State private var hosts: [String] = []
    @State private var host = ""
    @State private var mode = DDEVDeployerPullMode.databaseAndFiles
    @State private var snapshot = true
    @State private var hostError: String?
    @State private var loadingHosts = true
    @State private var reloadCount = 0
    @State private var showSetup = false
    @State private var confirming = false
    @State private var phase = Phase.configure
    @State private var savingDump = false
    @State private var saveStatus: String?

    private enum Phase: Equatable { case configure, running, completed(DeployerDump?), failed }

    private var pull: DDEVDeployerPull {
        DDEVDeployerPull(project: project, host: host, mode: mode, snapshot: snapshot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pull from Deployer").font(.title2.bold())
            LabeledContent("Local target") {
                VStack(alignment: .trailing) {
                    Text(verbatim: project.name).fontWeight(.semibold)
                    Text(verbatim: project.path).font(.caption).foregroundStyle(.secondary)
                }.textSelection(.enabled)
            }
            Divider()
            if phase == .configure { configuration } else { progress }
            if let saveStatus { Text(verbatim: saveStatus).font(.callout).textSelection(.enabled) }
            Divider()
            HStack {
                if case let .completed(dump?) = phase {
                    if dump.isCurrent { dumpActions(for: dump) }
                    else { Text("The downloaded dump changed or was removed.") }
                }
                Spacer()
                if phase == .failed {
                    Button("Try Again…") { phase = .configure; reloadCount += 1 }
                }
                Button(phase == .configure ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if phase == .configure {
                    Button("Review Pull…") { confirming = true }
                        .keyboardShortcut(.defaultAction)
                        .disabled(loadingHosts || !hosts.contains(host) || !canPull)
                }
            }.disabled(savingDump)
        }
        .padding(22).frame(width: 560, height: 525)
        .interactiveDismissDisabled(savingDump)
        .task(id: reloadCount) { await loadHosts() }
        .alert(mode == .download ? "Download SQL dump?" : "Pull remote data?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(mode == .download ? "Download" : "Pull", role: mode == .download ? nil : .destructive) {
                let request = pull
                phase = .running
                saveStatus = nil
                Task {
                    if let result = await store.performDeployerPull(request) {
                        phase = .completed(result.dump)
                    } else {
                        phase = .failed
                    }
                }
            }
        } message: {
            Text(verbatim: confirmation)
        }
    }

    private var canPull: Bool {
        store.inventoryAvailable && !store.busy && store.projects.contains {
            $0.id == project.id && $0.path == project.path && $0.supportsDeployerPull
        }
    }

    private var configuration: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if loadingHosts {
                    ProgressView("Reading .hosts.yml…").controlSize(.small)
                } else if let hostError {
                    Label("Couldn’t load source hosts", systemImage: "exclamationmark.triangle").font(.headline)
                    Text(verbatim: hostError).textSelection(.enabled)
                    Button("Reload Hosts") { reloadCount += 1 }
                } else {
                    HStack {
                        Picker("Source host", selection: $host) {
                            Text("Choose a host").tag("")
                            ForEach(hosts, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        Button { reloadCount += 1 } label: {
                            Label("Reload Hosts", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        }.help("Reload hosts from .hosts.yml")
                    }
                }
                LabeledContent("SSH alias") { Text(verbatim: project.name).font(.body.monospaced()).textSelection(.enabled) }
                Divider()
                Picker("Transfer", selection: $mode) {
                    ForEach(DDEVDeployerPullMode.allCases, id: \.self) { mode in
                        Text(verbatim: mode.rawValue).tag(mode)
                    }
                }
                Text(verbatim: transferEffects).fixedSize(horizontal: false, vertical: true)
                if mode.importsDatabase {
                    Toggle("Snapshot local database before import", isOn: $snapshot)
                }
                Text("Save any existing .ddev/.downloads contents you want to keep. DDEV can clear this folder on every pull.")
                    .font(.callout).foregroundStyle(.secondary)
                if let dump = project.deployerDump {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Existing SQL dump · Source unknown").font(.callout.bold())
                        HStack { dumpActions(for: dump) }
                    }.disabled(savingDump)
                }
                if !canPull {
                    Text("A pull requires a running local TYPO3 project and an available DDEV CLI.")
                        .foregroundStyle(.secondary)
                }
                Divider()
                DisclosureGroup("Project and SSH setup", isExpanded: $showSetup) { setup }
            }.padding(.trailing, 4).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use DDEV 1.25 or later and a Composer-based TYPO3 project. Under hosts in the project’s .hosts.yml, give each source an absolute deploy_path containing the current release link. Add hostname, remote_user or port as needed.")
            Text("Configure the SSH alias \(project.name) in ~/.ssh/config for the selected server, user and port. The provider uses your Mac’s SSH key and trusts the alias to point to the correct server.")
            Text("Every transfer requires rsync on your Mac and valid DDEV upload directories.")
            if mode != .files {
                Text("For the SQL export, the server needs TYPO3 Console 8 or 9 and a compatible MySQL or MariaDB dump client.")
            }
            if mode.importsDatabase {
                Text("The import also needs TYPO3 Console locally for the database:updateschema command.")
            }
            if mode.mirrorsFiles {
                Text("To mirror uploads, install rsync on the server.")
            }
            HStack {
                if let directory = project.directory {
                    finderButton(for: directory.appendingPathComponent(".hosts.yml"), title: "Show .hosts.yml", fallback: "Open Project Folder")
                }
                finderButton(for: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config"), title: "Show SSH Config", fallback: "Open SSH Folder")
                Link("Setup Guide", destination: URL(string: "https://github.com/ErHaWeb/ddev-typo3-deployer-pull/tree/v3.0.1#quick-start")!)
            }
        }.font(.callout).textSelection(.enabled).padding(.top, 6)
    }

    private func finderButton(for url: URL, title: String, fallback: String) -> some View {
        let parent = url.deletingLastPathComponent()
        let fileExists = FileManager.default.fileExists(atPath: url.path)
        let parentExists = FileManager.default.fileExists(atPath: parent.path)
        return Button(fileExists ? title : parentExists ? fallback : "Open Home Folder") {
            if fileExists { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { NSWorkspace.shared.open(parentExists ? parent : FileManager.default.homeDirectoryForCurrentUser) }
        }
    }

    @ViewBuilder private func dumpActions(for dump: DeployerDump) -> some View {
        Button("Save Dump As…") { saveDump(dump) }
        Button("Show Dump in Finder") {
            guard dump.isCurrent else {
                saveStatus = "The SQL dump changed or is no longer available."
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([dump.url])
        }
    }

    private func saveDump(_ dump: DeployerDump) {
        let panel = NSSavePanel()
        panel.title = "Save SQL Dump"
        panel.message = "Choose a local folder outside .ddev/.downloads to keep this copy across pulls."
        panel.nameFieldStringValue = project.name + ".sql"
        let selection = DumpSavePanelDelegate()
        panel.delegate = selection
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let replacement = selection.replacement
        savingDump = true
        saveStatus = "Saving dump…"
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try dump.save(to: destination, replacing: replacement)
                }.value
                saveStatus = "Saved dump to " + destination.path
            } catch {
                let message = "Couldn’t save dump. " + error.localizedDescription
                saveStatus = message
                AccessibilityNotification.Announcement(message).post()
            }
            savingDump = false
        }
    }

    private var transferEffects: String {
        var effects: [String] = []
        if mode.importsDatabase { effects.append("Replaces the local database with the remote TYPO3 database.") }
        if mode.mirrorsFiles { effects.append("Mirrors upload directories (fileadmin by default). Local files can be overwritten or deleted. Back up uploads separately.") }
        if mode == .download { effects.append("Saves the validated SQL dump to .ddev/.downloads/db.sql. The local database and uploads stay in place.") }
        return effects.joined(separator: " ")
    }

    private var confirmation: String {
        var parts = ["\(mode.rawValue) from “\(host)” via SSH alias “\(project.name)” to \(project.path).", transferEffects]
        if mode.importsDatabase {
            parts.append(pull.shouldSnapshot ? "DDEV will snapshot the local database before importing. The snapshot covers the database only." : "You chose to import without a database snapshot.")
        }
        parts.append("The app prepares the bundled provider in this project’s .ddev folder if needed. DDEV may clear previous downloads. Remote data is copied without anonymization.")
        return parts.joined(separator: "\n\n")
    }

    @ViewBuilder private var progress: some View {
        if phase == .running {
            ProgressView("Pulling from \(host)…").controlSize(.small)
        } else {
            Label(phase == .failed ? "Pull failed" : "Pull completed",
                  systemImage: phase == .failed ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.headline)
            if phase == .failed, project.deployerDump != nil {
                Text("An existing SQL dump remains. Its source is unknown. Choose Try Again… to review it.")
                    .font(.callout)
            }
        }
        DDEVOutputText(text: store.output)
    }

    private func loadHosts() async {
        loadingHosts = true
        hosts = []
        host = ""
        hostError = nil
        do {
            let list = try await store.cli.deployerHosts(for: project)
            try Task.checkCancellation()
            hosts = list
        } catch {
            guard !Task.isCancelled else { return }
            hostError = error.localizedDescription
            showSetup = true
        }
        loadingHosts = false
    }
}

private final class DumpSavePanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private(set) var replacement: DumpFileIdentity?

    // AppKit sends this before checking whether it should ask the user to replace the file.
    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        if confirmed, let directory = (sender as? NSSavePanel)?.directoryURL {
            replacement = DumpFileIdentity(at: directory.appendingPathComponent(filename))
        }
        return filename
    }
}
