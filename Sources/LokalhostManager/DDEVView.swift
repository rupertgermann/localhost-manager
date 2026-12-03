import AppKit
import SwiftUI

struct DDEVView: View {
    @ObservedObject var session: DDEVTerminalSession
    @State private var missingExecutable = false
    @State private var configurationCLIUnavailable = false
    @State private var configuration: Configuration?
    private let directory = FileManager.default.homeDirectoryForCurrentUser

    private struct Configuration: Identifiable {
        let executable: String
        let directory: URL
        var id: URL { directory }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("DDEV Projects").font(.largeTitle.bold())
                    Text("Dashboard folder: \(directory.path)")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Configure Folder…", action: chooseFolder)
                    .disabled(missingExecutable)
                    .help("Run interactive ddev config in a folder you choose")
            }.padding(20)
            Divider()
            if missingExecutable {
                ContentUnavailableView {
                    Label("DDEV CLI unavailable", systemImage: "terminal")
                } description: {
                    Text("Install DDEV to open the interactive project dashboard.")
                } actions: {
                    Link("Install DDEV", destination: URL(string: "https://ddev.com/get-started/")!)
                    Button("Check Again", action: launch)
                }
            } else {
                DDEVTerminal(session: session)
                Divider()
                HStack {
                    if let message = session.exitMessage {
                        Text(verbatim: message).textSelection(.enabled)
                        Spacer()
                        Button("Reopen Dashboard", action: launch)
                    } else {
                        Text("↑ ↓ Select    Return Details    / Filter    ? Actions and shortcuts    Esc Back")
                    }
                }.font(.callout).padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear {
            if !session.isRunning && session.exitMessage == nil { launch() }
        }
        .sheet(item: $configuration) { request in
            DDEVConfigurationView(executable: request.executable, directory: request.directory)
        }
        .alert("Install DDEV before configuring a folder.", isPresented: $configurationCLIUnavailable) {}
    }

    private func launch() {
        guard let executable = DDEVTerminalSession.executable else {
            missingExecutable = true
            return
        }
        missingExecutable = false
        session.start(executable: executable, directory: directory)
    }

    private func chooseFolder() {
        guard let executable = DDEVTerminalSession.executable else {
            configurationCLIUnavailable = true
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Configure"
        panel.message = "Choose the project folder for ddev config."
        if panel.runModal() == .OK, let url = panel.url {
            configuration = Configuration(executable: executable, directory: url)
        }
    }
}

private struct DDEVConfigurationView: View {
    let executable: String
    let directory: URL
    @StateObject private var session = DDEVTerminalSession()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Configure DDEV Project").font(.title2.bold()).padding([.horizontal, .top])
            Text(verbatim: directory.path).foregroundStyle(.secondary).padding([.horizontal, .bottom])
            DDEVTerminal(session: session)
            HStack {
                Text(session.exitMessage ?? "Answer the prompts or press Control-C to cancel.")
                    .textSelection(.enabled)
                Spacer()
                Button("Close") { dismiss() }.disabled(session.isRunning)
            }.padding()
        }
        .frame(minWidth: 680, minHeight: 410)
        .interactiveDismissDisabled(session.isRunning)
        .onAppear {
            if !session.isRunning && session.exitMessage == nil {
                session.start(executable: executable, directory: directory, arguments: ["config"])
            }
        }
    }
}
