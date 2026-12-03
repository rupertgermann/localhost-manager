import AppKit
import Darwin
import SwiftTerm
import SwiftUI

@MainActor
final class DDEVTerminalSession: NSObject, ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var exitMessage: String?
    private(set) var terminal: DDEVTerminalView?

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        var paths = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for path in ["/opt/homebrew/bin", "/usr/local/bin", "/Applications/Docker.app/Contents/Resources/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !paths.contains(path) {
            paths.append(path)
        }
        env["PATH"] = paths.joined(separator: ":")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        return env
    }

    static var executable: String? {
        (environment["PATH"] ?? "").split(separator: ":").map { $0 + "/ddev" }
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit {
        let view = terminal
        DispatchQueue.main.async { view?.stop() }
    }

    func start(executable: String, directory: URL, arguments: [String] = ["tui"]) {
        guard !isRunning else { return }
        guard executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executable) else {
            exitMessage = "The DDEV executable is unavailable."
            return
        }
        guard directory.isFileURL, let path = LocalVolumes().resolveLocalPath(directory.path), path.hasPrefix("/") else {
            exitMessage = "Choose a local working folder for DDEV."
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            exitMessage = "The DDEV working folder is unavailable."
            return
        }
        let view = DDEVTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        view.linkReporting = .explicit
        view.linkHighlightMode = .hover
        view.getTerminal().registerOscHandler(code: 52) { _ in } // Terminal output cannot read or replace the system clipboard.
        view.onExit = { [weak self] status in
            self?.isRunning = false
            if let status, status == 0 { self?.exitMessage = "DDEV exited." }
            else if let status, status & 0x7f == 0 { self?.exitMessage = "DDEV exited with status \(status >> 8)." }
            else { self?.exitMessage = "DDEV was interrupted." }
        }
        exitMessage = nil
        isRunning = true
        terminal = view
        // SwiftTerm ignores chdir errors in the child. Check it again there before DDEV can write config.
        view.startProcess(executable: "/bin/sh", args: ["-c", "cd -- \"$1\" || exit 1; shift; exec \"$@\"", "ddev", path, executable] + arguments,
                          environment: Self.environment.map { "\($0.key)=\($0.value)" })
        if view.process.shellPid == 0 {
            isRunning = false
            exitMessage = "Could not open a terminal for DDEV."
        }
    }

    @objc func stop() { terminal?.stop() }
}

@MainActor
final class DDEVTerminalView: LocalProcessTerminalView, @unchecked Sendable {
    var onExit: ((Int32?) -> Void)?
    private weak var observedWindow: NSWindow?
    // The delegate and process monitor hold weak references until waitpid runs.
    private var heldUntilExit: DDEVTerminalView?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            if window !== observedWindow {
                if let observedWindow {
                    NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
                }
                NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification, object: window)
                observedWindow = window
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        let callback = onExit
        onExit = nil
        callback?(exitCode)
        heldUntilExit = nil
        super.processTerminated(source, exitCode: exitCode)
    }

    @objc func stop() {
        guard heldUntilExit == nil, onExit != nil, process.shellPid > 0 else { return }
        heldUntilExit = self
        let pid = process.shellPid
        let fd = process.childfd
        func signalJobs(_ signal: Int32) {
            // SwiftTerm reaps this child on the main queue, so its PID stays reserved throughout stop().
            let bytes = proc_listpids(UInt32(PROC_RUID_ONLY), getuid(), nil, 0)
            var members = [pid_t](repeating: 0, count: max(1, Int(bytes) / MemoryLayout<pid_t>.stride))
            let used = members.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_RUID_ONLY), getuid(), $0.baseAddress, Int32($0.count)) }
            var groups: Set<pid_t> = []
            for member in members.prefix(max(0, Int(used)) / MemoryLayout<pid_t>.stride) {
                let group = getpgid(member)
                if group > 0, !groups.contains(group), getsid(member) == pid {
                    kill(-group, signal)
                    groups.insert(group)
                }
            }
            if !groups.contains(pid), kill(-pid, signal) != 0 { kill(pid, signal) }
        }
        signalJobs(SIGTERM)
        // AppKit's quit notification is the last chance to signal. A closed PTY ends the grace period early.
        var terminal = pollfd(fd: fd, events: 0, revents: 0)
        _ = poll(&terminal, 1, 300)
        signalJobs(SIGKILL)
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = DDEVTerminalLink.url(for: link) else { return }
        let opened = url.isFileURL
            ? NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
            : NSWorkspace.shared.open(url)
        if !opened, let window {
            let alert = NSAlert()
            alert.messageText = "Couldn’t open this DDEV link."
            alert.informativeText = "Check that an app is installed for \(url.scheme ?? "this link")."
            alert.beginSheetModal(for: window)
        }
    }
}

enum DDEVTerminalLink {
    static func url(for link: String) -> URL? {
        guard let parts = URLComponents(string: link), let url = parts.url,
              parts.user == nil, parts.password == nil, let scheme = parts.scheme?.lowercased() else { return nil }
        if ["http", "https"].contains(scheme) { return parts.host?.isEmpty == false ? url : nil }
        guard parts.port == nil, parts.fragment == nil else { return nil }
        let path: String
        switch (scheme, parts.host?.lowercased()) {
        case ("file", nil), ("file", ""), ("file", "localhost"):
            guard parts.query == nil else { return nil }
            path = parts.path
        case ("vscode", "file"):
            guard parts.query == nil || parts.query == "windowId=_blank" else { return nil }
            path = parts.path
        case ("phpstorm", "open"):
            guard parts.path.isEmpty, let query = parts.queryItems, query.count == 1,
                  query[0].name == "file", let file = query[0].value else { return nil }
            path = file
        default: return nil
        }
        guard path.hasPrefix("/"), !path.contains("\0"), let local = LocalVolumes().resolveLocalPath(path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: local, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return scheme == "file" ? URL(fileURLWithPath: local, isDirectory: true) : url
    }
}

struct DDEVTerminal: View {
    @ObservedObject var session: DDEVTerminalSession

    var body: some View {
        if let view = session.terminal {
            EmbeddedDDEVTerminal(view: view).id(ObjectIdentifier(view))
        }
    }
}

private struct EmbeddedDDEVTerminal: NSViewRepresentable {
    let view: DDEVTerminalView
    func makeNSView(context: Context) -> DDEVTerminalView { view }
    func updateNSView(_ nsView: DDEVTerminalView, context: Context) {}
}
