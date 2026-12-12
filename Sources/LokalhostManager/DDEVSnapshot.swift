import Foundation

/// The entry shown for confirmation, including the versions of its backing files.
struct DDEVSnapshot: Equatable {
    let name: String
    let argument: String
    private let sourceRoot: String
    private let listedPath: String?
    private let label: String?
    private let created: String?
    private let size: Int64
    private let fileVersion: DumpFileVersion
    private let members: [String: DumpFileVersion]

    var summary: String {
        [label ?? listedPath ?? name, created.map { String($0.prefix(10)) }].compactMap { $0 }.joined(separator: " · ")
    }

    var description: String {
        argument == (label ?? listedPath ?? name) ? summary : summary + "\n" + argument
    }

    static func latest(_ entries: [[String: Any]], in directory: URL) -> Self? {
        guard let entry = entries.first, let snapshot = Self(entry, in: directory) else { return nil }
        // A legacy name must be unique. Current DDEV can distinguish same-named worktree entries by Path.
        let ambiguous = entries.dropFirst().contains {
            snapshot.listedPath == nil ? $0["Name"] as? String == snapshot.name : $0["Path"] as? String == snapshot.listedPath
        }
        return ambiguous ? nil : snapshot
    }

    init?(_ entry: [String: Any], in directory: URL, allowDirectory: Bool = true) {
        func field(_ key: String) -> String? {
            guard let text = entry[key] as? String, !text.contains("\0"),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        guard let name = field("Name"), !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else { return nil }
        self.name = name
        listedPath = field("Path")
        guard entry["Path"] == nil || listedPath != nil else { return nil }
        label = field("Label")
        created = field("Created")
        let listedSize = entry["Size"] as? Int64
        guard entry["Size"] == nil || (listedSize ?? 0) > 0 else { return nil }

        let volumes = LocalVolumes()
        let root = field("SourceRoot").flatMap { $0.hasPrefix("/") ? volumes.resolveLocalPath($0) : nil }
        guard entry["SourceRoot"] == nil || root != nil else { return nil }
        let file: String
        if let path = listedPath, path.hasPrefix("/") {
            // DDEV supplies the exact archive for a sibling worktree.
            let archive = URL(fileURLWithPath: path, isDirectory: false)
            let folder = archive.deletingLastPathComponent()
            let source = folder.deletingLastPathComponent().deletingLastPathComponent()
            guard let localRoot = volumes.resolveLocalPath(source.path), root == nil || root == localRoot else { return nil }
            sourceRoot = localRoot
            file = localRoot + "/.ddev/db_snapshots/" + archive.lastPathComponent
            guard volumes.resolveLocalPath(path) == file else { return nil }
            argument = path
        } else {
            guard listedPath == nil || listedPath == name, root == nil || root == directory.path else { return nil }
            sourceRoot = directory.path
            let folder = directory.path + "/.ddev/db_snapshots"
            guard volumes.resolveLocalPath(folder) == folder,
                  let archive = Self.namedFile(name, in: folder, volumes: volumes, legacy: listedPath == nil && listedSize == nil)
            else { return nil }
            file = folder + "/" + archive
            // A missing bare name can fall back to another worktree. Pin modern archives to their file.
            // Legacy DDEV and directory snapshots require the original name.
            argument = listedPath != nil && archive != name ? file : name
        }
        var info = stat()
        guard volumes.resolveLocalPath(file) == file, lstat(file, &info) == 0 else { return nil }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard allowDirectory, argument == name, file == sourceRoot + "/.ddev/db_snapshots/" + name,
                  let contents = Self.directorySnapshot(at: file, volumes: volumes) else { return nil }
            size = contents.size
            members = contents.members
        } else {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
            size = info.st_size
            members = [:]
        }
        guard listedSize == nil || listedSize == size else { return nil }
        fileVersion = DumpFileVersion(info)
    }

    private static func namedFile(_ name: String, in folder: String, volumes: LocalVolumes, legacy: Bool) -> String? {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        var matches = files.filter { file in
            guard file.hasPrefix(name + "-") else { return false }
            let suffix = file.dropFirst(name.count + 1)
            if legacy && !(suffix.hasSuffix(".gz") || suffix.hasSuffix(".zst")) { return false }
            return suffix.wholeMatch(of: #/(mariadb|mysql|postgres)_[0-9.]+\.(gz|zst|mbstream|xbstream)/#) != nil
        }
        if files.contains(name) {
            let path = folder + "/" + name
            var info = stat()
            guard volumes.resolveLocalPath(path) == path, lstat(path, &info) == 0 else { return nil }
            if info.st_mode & S_IFMT == S_IFDIR { matches.append(name) }
        }
        return matches.count == 1 ? matches.first : nil
    }

    // Historical directory snapshots contain the database version marker and the InnoDB data file.
    private static func directorySnapshot(at directory: String, volumes: LocalVolumes)
        -> (size: Int64, members: [String: DumpFileVersion])? {
        var pending = [directory]
        var total: Int64 = 0
        var members: [String: DumpFileVersion] = [:]
        var required = Set(["db_mariadb_version.txt", "ibdata1"])
        while let parent = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return nil }
            for name in names {
                let path = parent + "/" + name
                var info = stat()
                guard !volumes.isNetworkPath(path), lstat(path, &info) == 0 else { return nil }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: pending.append(path)
                case S_IFREG:
                    total += info.st_size
                    members[String(path.dropFirst(directory.count + 1))] = DumpFileVersion(info)
                    if parent == directory && info.st_size > 0 { required.remove(name) }
                default: return nil
                }
            }
        }
        return required.isEmpty ? (total, members) : nil
    }
}
