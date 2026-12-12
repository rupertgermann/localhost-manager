import AppKit
import SwiftUI

struct DDEVDetailsView: View {
    let project: DDEVProject
    let details: DDEVDetails?
    let loading: Bool
    let canRun: Bool
    let back: () -> Void
    let perform: (DDEVAction) -> Void
    let showLogs: () -> Void
    let showShell: () -> Void
    let showDeployerPull: () -> Void
    let report: (String) -> Void

    @State private var copied = false

    private var primaryURL: URL? { details?.primaryURL ?? project.primaryURL }
    private var canRunHere: Bool { canRun && project.directory != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Button(action: back) { Label("Projects", systemImage: "chevron.left") }
                        .buttonStyle(.link).keyboardShortcut(.escape, modifiers: [])
                        .accessibilityLabel("Back to projects")
                    Spacer()
                    Label(project.status, systemImage: project.isRunning ? "circle.fill" : "stop.circle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(project.isRunning ? Color.teal : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: project.name).font(.title.bold()).textSelection(.enabled)
                    if !project.type.isEmpty { Text(verbatim: project.type).foregroundStyle(.secondary) }
                }
                HStack {
                    Button { perform(.launch) } label: { Label("Open Site", systemImage: "safari") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRunHere)
                    if project.isRunning {
                        Button("Stop") { perform(.stop) }.disabled(!canRunHere)
                    } else {
                        Button("Start") { perform(.start) }.disabled(!canRunHere)
                    }
                    Menu("Project Actions") {
                        Group {
                            Button("Start") { perform(.start) }
                            Button("Stop") { perform(.stop) }
                            Button("Restart") { perform(.restart) }
                        }.disabled(!canRunHere)
                        Divider()
                        Button("Open Mailpit") { perform(.launchMailpit) }.disabled(!canRunHere)
                        Button("Open XHGui") { perform(.launchXHGui) }
                            .disabled(!canRunHere || details?.supportsXHGui != true)
                        Divider()
                        Button("Delete Project…", role: .destructive) { perform(.delete(omitSnapshot: false)) }
                    }.fixedSize()
                }.disabled(!canRun)

                section("Project Folder", icon: "folder") {
                    Button { openFolder() } label: {
                        Text(verbatim: project.path).multilineTextAlignment(.leading)
                    }.buttonStyle(.link).help("Open project folder in Finder")
                        .accessibilityLabel("Open project folder in Finder").accessibilityValue(project.path)
                    HStack {
                        Button("VS Code") { openFolder(editor: "VS Code", bundleID: "com.microsoft.VSCode") }
                        Button("PhpStorm") { openFolder(editor: "PhpStorm", bundleID: "com.jetbrains.PhpStorm") }
                    }.controlSize(.small)
                }.disabled(project.directory == nil)

                if project.isTYPO3 {
                    section("Remote Data", icon: "arrow.down.to.line") {
                        HStack {
                            Button("Pull from Deployer…", action: showDeployerPull)
                                .disabled(!canRun || !project.supportsDeployerPull)
                            if !project.isRunning {
                                Text("Start this project to pull remote data.").foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let details {
                    urls(details)
                    developerTools(details)
                    services(details)
                    if !details.settings.isEmpty {
                        section("Configuration", icon: "slider.horizontal.3") {
                            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                                ForEach(details.settings) { field in
                                    GridRow {
                                        Text(verbatim: field.label).foregroundStyle(.secondary)
                                        Text(verbatim: field.value).textSelection(.enabled)
                                    }
                                }
                            }.font(.callout)
                        }
                    }
                    addons(details)
                    ForEach(Array(details.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.callout).textSelection(.enabled)
                    }
                } else if loading {
                    ProgressView("Loading project details…").controlSize(.small)
                } else {
                    Text("Project details unavailable.").foregroundStyle(.secondary)
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(nsColor: .underPageBackgroundColor))
    }

    private func urls(_ details: DDEVDetails) -> some View {
        let sites = (primaryURL.map { [$0] } ?? []) + details.urls.filter { $0 != primaryURL }
        return section("Web Addresses", icon: "globe") {
            if sites.isEmpty && details.mailpitURL == nil && details.xhguiURL == nil {
                Text("No addresses reported.").foregroundStyle(.secondary)
            }
            ForEach(sites, id: \.self) { url in
                HStack {
                    Link(url.absoluteString, destination: url)
                        .multilineTextAlignment(.leading)
                    if primaryURL == url {
                        Spacer()
                        Button {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            copied = pasteboard.setString(url.absoluteString, forType: .string)
                            if !copied { report("Could not copy the project URL.") }
                        } label: {
                            Label(copied ? "Copied" : "Copy URL", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }.controlSize(.small)
                    }
                }
            }
            if let url = details.mailpitURL { namedURL("Mailpit", url) }
            if let url = details.xhguiURL { namedURL("XHGui", url) }
        }
        .onChange(of: primaryURL) { copied = false }
    }

    private func namedURL(_ name: String, _ url: URL) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).font(.callout.weight(.medium))
            Link(url.absoluteString, destination: url).multilineTextAlignment(.leading)
        }
    }

    private func developerTools(_ details: DDEVDetails) -> some View {
        section("Developer Tools", icon: "wrench.and.screwdriver") {
            HStack {
                Button(action: showShell) { Label("Shell", systemImage: "terminal") }
                    .disabled(!project.isRunning)
                Button(action: showLogs) { Label("Logs", systemImage: "text.alignleft") }
                    .disabled(!project.isRunning)
                Button(details.xdebugEnabled == true ? "Disable Xdebug" : "Enable Xdebug") {
                    if let enabled = details.xdebugEnabled { perform(.xdebug(enabled: !enabled)) }
                }.disabled(!project.isRunning || details.xdebugEnabled == nil)
            }
            HStack {
                Button("Create Snapshot") { perform(.snapshot) }
                    .disabled(!project.isRunning || !details.hasDatabase)
                Button("Restore Latest Snapshot…") {
                    if let name = details.latestSnapshot { perform(.restore(snapshot: name)) }
                }.disabled(loading || details.latestSnapshot == nil || !details.hasDatabase)
            }
        }.disabled(!canRunHere)
    }

    private func services(_ details: DDEVDetails) -> some View {
        section("Services", icon: "server.rack") {
            if details.services.isEmpty {
                Text("No services running.").foregroundStyle(.secondary)
            }
            ForEach(details.services) { service in
                if service.id != details.services.first?.id { Divider() }
                HStack {
                    Text(verbatim: service.name).fontWeight(.semibold)
                    Spacer()
                    Text(verbatim: service.status).font(.caption).foregroundStyle(.secondary)
                }
                if let url = service.url { Link(url.absoluteString, destination: url) }
                if !service.ports.isEmpty {
                    Text("Ports (container → host)  \(service.ports)").font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                if !service.info.isEmpty {
                    Text(verbatim: service.info).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private func addons(_ details: DDEVDetails) -> some View {
        let updates = details.addons.filter { $0.latestVersion != nil }
        return section("Add-ons", icon: "puzzlepiece.extension") {
            if details.addons.isEmpty {
                Text(loading ? "Checking installed add-ons…" : "None installed.").foregroundStyle(.secondary)
            }
            ForEach(details.addons) { addon in
                LabeledContent {
                    Text(verbatim: [addon.version, addon.latestVersion].compactMap { $0 }.joined(separator: " → "))
                } label: {
                    if let url = addon.githubURL {
                        Link(addon.repository, destination: url)
                    } else {
                        Text(verbatim: addon.name)
                    }
                }.font(.callout)
            }
            HStack {
                Link("Browse DDEV Add-ons", destination: URL(string: "https://addons.ddev.com")!)
                Spacer()
                if !updates.isEmpty {
                    Button("Update Add-ons…") { perform(.updateAddons(names: updates.map(\.repository))) }
                        .disabled(loading || !canRunHere)
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    private func openFolder(editor: String = "Finder", bundleID: String? = nil) {
        guard let url = project.directory else {
            report("The project folder is unavailable on this Mac.")
            return
        }
        if let bundleID {
            guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                report("\(editor) is unavailable. Install it to open this project.")
                return
            }
            NSWorkspace.shared.open([url], withApplicationAt: application, configuration: .init()) { _, error in
                if let error { Task { @MainActor in report(error.localizedDescription) } }
            }
        } else if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path) {
            report("Could not open this project folder in Finder.")
        }
    }
}
