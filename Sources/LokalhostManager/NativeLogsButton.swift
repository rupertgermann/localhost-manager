import SwiftUI

struct NativeLogsButton: View {
    @EnvironmentObject private var store: AppStore
    let row: ServiceRow
    @State private var showing = false
    @State private var stderr = false

    private var managedRun: ManagedRun? {
        guard let state = row.managed, state.isRunning || row.listener == nil else { return nil }
        return state.run
    }

    var body: some View {
        Button("Logs") { showing = true }
            .sheet(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Logs · \(row.name)").font(.title2.bold())
                    if managedRun != nil {
                        Picker("Output", selection: $stderr) {
                            Text("stdout").tag(false)
                            Text("stderr").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    let path = managedRun.map {
                        ManagedJobs(directory: store.dataDirectory).log($0, stderr: stderr).path
                    } ?? row.record?.logPath
                    FileLogContents(path: path).id(path)
                    HStack {
                        Spacer()
                        Button("Close") { showing = false }.keyboardShortcut(.cancelAction)
                    }
                }.padding(20).frame(width: 620, height: 410)
            }
    }
}

private struct FileLogContents: View {
    let path: String?
    @State private var content: FileLog?
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let path { Text(path).font(.caption).textSelection(.enabled) }
                Spacer()
                Button("Refresh") { revision += 1 }
            }
            ScrollView {
                Group {
                    switch content {
                    case nil: Text("Reading log file…")
                    case .empty: Text("No output yet")
                    case .unavailable(let reason): Text(reason)
                    case .output(let text, let truncated):
                        VStack(alignment: .leading, spacing: 6) {
                            if truncated { Text("Last 64 KiB").font(.caption).foregroundStyle(.secondary) }
                            Text(verbatim: text).font(.system(.body, design: .monospaced))
                        }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: .infinity)
        }
        .task(id: revision) {
            content = nil
            let result = await Task.detached { FileLog.read(path: path) }.value
            if !Task.isCancelled { content = result }
        }
    }
}
