import SwiftUI

struct DDEVConfigValues: Equatable {
    var name = ""
    var docroot = ""
    var projectType = ""
    var php = ""
    var database = ""
    var webserver = ""

    init() {}

    init(existing output: String) throws {
        // configyaml prints these processed scalars on individual lines, including any project overrides.
        var values: [String: String] = [:]
        for line in output.components(separatedBy: .newlines) {
            guard let separator = line.range(of: ": ") else { continue }
            let key = String(line[..<separator.lowerBound])
            if ["name", "type", "docroot", "php_version", "database", "webserver_type"].contains(key) {
                values[key] = String(line[separator.upperBound...])
            }
        }
        let db = (values["database"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
            .split(separator: " ")
        guard let name = values["name"], let type = values["type"], let php = values["php_version"],
              let webserver = values["webserver_type"], db.count == 2 else {
            throw ManagerError("DDEV could not read this folder’s current settings.")
        }
        self.name = name
        docroot = values["docroot"] ?? ""
        projectType = type
        self.php = php
        database = db.joined(separator: ":")
        self.webserver = webserver
    }

    private func validDocroot(in directory: URL) -> Bool {
        let components = (docroot as NSString).pathComponents
        guard components.first != "/", !docroot.contains("\0"), !components.contains("..") else { return false }
        let volumes = LocalVolumes()
        guard let root = volumes.resolveLocalPath(directory.path) else { return false }
        let project = URL(fileURLWithPath: root, isDirectory: true)
        var parent = root
        for component in components {
            guard let path = volumes.resolveLocalPath(parent + "/" + component) else { return false }

            // resolveLocalPath leaves both missing entries and dangling links unchanged.
            // Only a missing entry below the verified parent can be created safely.
            var entry = stat()
            guard lstat(path, &entry) == 0 else { return errno == ENOENT }
            guard entry.st_mode & S_IFMT == S_IFDIR else { return false }
            // A directory on the macOS data volume can have two different real paths.
            var relationship = FileManager.URLRelationship.other
            do {
                try FileManager.default.getRelationship(&relationship, ofDirectoryAt: project,
                                                        toItemAt: URL(fileURLWithPath: path, isDirectory: true))
            } catch { return false }
            guard relationship == .same || relationship == .contains else { return false }
            parent = path
        }
        return true
    }

    func arguments(comparedTo initial: Self, directory: URL) throws -> [String] {
        guard DDEVAction.validName(name) else {
            throw ManagerError("Use letters, numbers, hyphens and dots for the project name.")
        }
        guard validDocroot(in: directory) else {
            throw ManagerError("Choose a docroot inside the project folder.")
        }
        var result = ["config", "--auto"]
        let existing = !initial.projectType.isEmpty
        // Without --docroot, config searches for an index.php even in an existing root-based project.
        if docroot != initial.docroot || (existing && docroot.isEmpty) { result.append("--docroot=" + docroot) }
        if projectType != initial.projectType || (existing && projectType == "generic") {
            result.append("--project-type=" + projectType)
        }
        let folderName = directory.lastPathComponent.replacingOccurrences(of: "_", with: "-")
        if name != initial.name || (existing && name != folderName) { result.append("--project-name=" + name) }
        for (flag, value, old) in [("php-version", php, initial.php), ("database", database, initial.database),
                                   ("webserver-type", webserver, initial.webserver)] where value != old {
            result.append("--\(flag)=\(value)")
        }
        return result
    }

    static func folder(_ directory: URL) throws -> (url: URL, configured: Bool) {
        guard let local = DDEVTerminalLink.url(for: directory.absoluteString), local.isFileURL,
              let path = LocalVolumes().resolveLocalPath(local.path) else {
            throw ManagerError("Choose an existing folder on a local disk.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        var current = root
        while current.path != "/" {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".ddev/config.yaml").path) {
                guard current == root else {
                    throw ManagerError("DDEV would configure the enclosing project. Choose its folder at \(current.path).")
                }
                return (root, true)
            }
            current.deleteLastPathComponent()
        }
        return (root, false)
    }

    static func suggested(in directory: URL) -> Self {
        var values = Self()
        values.name = directory.lastPathComponent.replacingOccurrences(of: "_", with: "-")
        values.docroot = ["_www", "docroot", "htdocs", "html", "pub", "public", "web", "web/public", "webroot"]
            .first { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0 + "/index.php").path) } ?? ""
        return values
    }
}

struct DDEVConfigurationView: View {
    let cli: DDEVCLI
    let directory: URL
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var initial: DDEVConfigValues?
    @State private var initialFolder: URL?
    @State private var values = DDEVConfigValues()
    @State private var choices: [String: [String]] = [:]
    @State private var saving = false
    @State private var saved = false
    @State private var output = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Configure DDEV Project").font(.title2.bold())
            Text(verbatim: directory.path).foregroundStyle(.secondary).textSelection(.enabled)
            if initial != nil {
                Form {
                    TextField("Project name", text: $values.name)
                    TextField("Docroot", text: $values.docroot, prompt: Text("Project folder"))
                    picker("Project type and version", "project-type", $values.projectType)
                    picker("PHP version", "php-version", $values.php)
                    picker("Database and version", "database", $values.database)
                    picker("Webserver", "webserver-type", $values.webserver)
                }.disabled(saving || saved)
            } else if error.isEmpty {
                ProgressView("Reading project settings…")
            }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
            if !output.isEmpty {
                ScrollView {
                    Text(verbatim: output).font(.system(.callout, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: 145)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(saved ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                if !saved {
                    Button("Save Configuration") { Task { await save() } }
                        .keyboardShortcut(.defaultAction).disabled(initial == nil || saving || (initial?.projectType.isEmpty == false && values == initial))
                }
            }
        }.padding(20).frame(minWidth: 490, idealWidth: 560)
        .interactiveDismissDisabled(saving)
        .task { await load() }
    }

    private func picker(_ label: String, _ key: String, _ selection: Binding<String>) -> some View {
        let options = choices[key] ?? []
        return Picker(label, selection: selection) {
            if initial?.projectType.isEmpty == true { Text("Detect automatically").tag("") }
            if !selection.wrappedValue.isEmpty && !options.contains(selection.wrappedValue) {
                Text(verbatim: selection.wrappedValue).tag(selection.wrappedValue)
            }
            ForEach(options, id: \.self) { Text(verbatim: $0).tag($0) }
        }
    }

    private func options(_ flag: String, in folder: URL) async throws -> [String] {
        let result = try await cli.run(["__complete", "config", "--" + flag, ""], directory: folder)
        let options = result.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let value = String(line.prefix(while: { $0 != "\t" }))
            return value.range(of: #"\A[a-z0-9][a-z0-9.:-]*\z"#, options: .regularExpression) == nil ? nil : value
        }
        guard !options.isEmpty else { throw ManagerError("DDEV did not return choices for --" + flag + ".") }
        return options
    }

    private func readSettings(in folder: (url: URL, configured: Bool)) async throws -> DDEVConfigValues {
        guard folder.configured else { return DDEVConfigValues.suggested(in: folder.url) }
        let text = try await cli.run(["utility", "configyaml", "--omit-keys=hooks,web_environment"], directory: folder.url)
        return try DDEVConfigValues(existing: text)
    }

    private func load() async {
        do {
            let folder = try DDEVConfigValues.folder(directory)
            let current = try await readSettings(in: folder)
            // DDEV's completion API includes architecture-specific database versions.
            for flag in ["project-type", "php-version", "database", "webserver-type"] {
                try Task.checkCancellation()
                choices[flag] = try await options(flag, in: folder.url)
            }
            values = current
            initialFolder = folder.url
            initial = current
        } catch { self.error = error.localizedDescription }
    }

    private func save() async {
        guard !saving, !saved, let initial else { return }
        saving = true
        error = ""
        defer { saving = false }
        do {
            let folder = try DDEVConfigValues.folder(directory)
            guard folder.url == initialFolder, try await readSettings(in: folder) == initial else {
                throw ManagerError("The project configuration changed. Reopen this folder to review its settings.")
            }
            let args = try values.arguments(comparedTo: initial, directory: folder.url)
            output = try await cli.run(args, directory: folder.url)
            if output.isEmpty { output = "Configuration saved." }
            saved = true
            onChanged()
        } catch {
            self.error = error.localizedDescription
            onChanged()
        }
    }
}
