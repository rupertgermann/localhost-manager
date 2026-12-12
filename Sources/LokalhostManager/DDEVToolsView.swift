import AppKit
import SwiftUI

struct DDEVShellView: View {
    let cli: DDEVCLI
    let project: DDEVProject
    @StateObject private var session = DDEVTerminalSession()
    @State private var error: String?
    @State private var closing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Web Container Shell").font(.title2.bold())
            Text(verbatim: project.path).foregroundStyle(.secondary)
            DDEVTerminal(session: session).frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Text(error ?? session.exitMessage ?? "Interactive shell in the web service.").textSelection(.enabled)
                Spacer()
                Button("Close") { closing = true; session.stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding().frame(minWidth: 640, minHeight: 420)
        .task {
            do {
                let directory = try await cli.validatedDirectory(for: project, requireRunning: true)
                try Task.checkCancellation()
                guard !closing else { return }
                session.start(executable: cli.executable ?? "", directory: directory,
                              arguments: ["ssh", "--", project.name], environment: cli.processEnvironment)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onDisappear { session.stop() }
    }
}

@MainActor
final class DDEVLogStream: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var status = ""
    @Published private(set) var running = false
    private var process: Process?
    private var connection: Task<Void, Never>?

    func start(cli: DDEVCLI, project: DDEVProject) {
        guard !running else { return }
        guard let executable = cli.executable else { status = "DDEV CLI unavailable."; return }
        process = nil // Discard any final publication from the stopped connection on reconnect.
        running = true
        status = "Connecting to " + project.name + "…"
        connection = Task {
            do {
                let directory = try await cli.validatedDirectory(for: project, requireRunning: true)
                try Task.checkCancellation()
                try stream(executable: executable, project: project, directory: directory, environment: cli.processEnvironment)
            } catch {
                guard !Task.isCancelled else { return }
                running = false
                status = error.localizedDescription
            }
        }
    }

    private func stream(executable: String, project: DDEVProject, directory: URL, environment: [String: String]) throws {
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: executable)
        child.currentDirectoryURL = directory
        child.arguments = ["logs", "-f", "--tail", "200", "--", project.name]
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = pipe
        try child.run()
        process = child
        if !text.isEmpty { text = "" }
        status = "Streaming web logs…"

        Task.detached { [weak self] in
            var readError: String?
            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
            let handle = pipe.fileHandleForReading
            var input = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let limit = 512 * 1024
            var tail = Data()
            var publishAt: TimeInterval?
            while true {
                // A quiet pipe must flush the current batch even if no more bytes arrive.
                if let deadline = publishAt {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    let ready = remaining > 0 ? poll(&input, 1, Int32(ceil(remaining * 1000))) : 0
                    if ready == 0 {
                        await self?.publish(String(decoding: tail.suffix(limit), as: UTF8.self), from: child)
                        publishAt = nil
                        continue
                    }
                    if ready < 0 {
                        if errno == EINTR { continue }
                        readError = String(cString: strerror(errno))
                        break
                    }
                }
                // read(upToCount:) can wait for a full buffer on Darwin pipes.
                let count = read(handle.fileDescriptor, &buffer, buffer.count)
                if count > 0 {
                    tail.append(buffer, count: count)
                    // Compact in batches instead of copying the whole tail on each read.
                    if tail.count >= 2 * limit { tail = Data(tail.suffix(limit)) }
                    if publishAt == nil { publishAt = ProcessInfo.processInfo.systemUptime + 0.1 }
                } else if count == 0 { break }
                else if errno != EINTR { readError = String(cString: strerror(errno)); break }
            }
            if publishAt != nil {
                await self?.publish(String(decoding: tail.suffix(limit), as: UTF8.self), from: child)
            }
            child.waitUntilExit()
            await self?.finished(child, error: readError)
        }
    }

    private func publish(_ output: String, from child: Process) {
        guard process === child else { return }
        text = output
    }

    private func finished(_ child: Process, error: String?) {
        guard process === child else { return }
        process = nil
        guard running else { return }
        running = false
        status = error ?? (child.terminationStatus == 0 ? "Log stream ended." : "DDEV exited with status \(child.terminationStatus).")
    }

    func stop() {
        connection?.cancel()
        connection = nil
        if let child = process, child.isRunning { kill(child.processIdentifier, SIGKILL) }
        // The reader can publish the final batch on EOF until a new connection starts.
        running = false
        status = "Log stream stopped."
    }
}

struct DDEVLogsView: View {
    let cli: DDEVCLI
    let project: DDEVProject
    @StateObject private var stream = DDEVLogStream()
    @State private var follow = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Web Container Logs").font(.title2.bold())
            Text(verbatim: project.path).foregroundStyle(.secondary)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading) {
                        Text(verbatim: stream.text).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }.padding(8)
                }
                .background(.background)
                .onChange(of: stream.text) { if follow { reader.scrollTo("end", anchor: .bottom) } }
                .onChange(of: follow) { if follow { reader.scrollTo("end", anchor: .bottom) } }
            }
            HStack {
                Text(verbatim: stream.status).foregroundStyle(.secondary)
                Spacer()
                Toggle("Follow Output", isOn: $follow)
                if stream.running { Button("Stop") { stream.stop() } }
                else { Button("Reconnect") { stream.start(cli: cli, project: project) } }
                Button("Close") { stream.stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(minWidth: 620, minHeight: 400)
        .onAppear { stream.start(cli: cli, project: project) }
        .onDisappear { stream.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in stream.stop() }
    }
}
