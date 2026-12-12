import Foundation

struct DumpFileIdentity: Equatable {
    private let device: dev_t
    private let inode: ino_t
    private let createdSeconds: time_t
    private let createdNanos: Int

    init?(at url: URL) {
        var entry = stat()
        guard LocalVolumes().resolveLocalPath(url.path) != nil, lstat(url.path, &entry) == 0 else { return nil }
        self.init(entry)
    }

    fileprivate init(_ entry: stat) {
        device = entry.st_dev
        inode = entry.st_ino
        createdSeconds = entry.st_birthtimespec.tv_sec
        createdNanos = entry.st_birthtimespec.tv_nsec
    }
}

extension DDEVProject {
    var deployerDump: DeployerDump? {
        guard let url = directory?.appendingPathComponent(".ddev/.downloads/db.sql") else { return nil }
        return DeployerDump(at: url)
    }
}

// The provider creates db.sql exclusively. Keep the specific file selected by the user
// even if another pull replaces the same path while the save panel is open.
struct DeployerDump: Equatable {
    let url: URL
    let identity: DumpFileIdentity
    private let size: off_t
    private let modifiedSeconds: time_t
    private let modifiedNanos: Int

    fileprivate init?(at url: URL) {
        var entry = stat()
        guard LocalVolumes().resolveLocalPath(url.path) == url.path, lstat(url.path, &entry) == 0,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_size > 0 else { return nil }
        self.init(url: url, entry: entry)
    }

    private init(url: URL, entry: stat) {
        self.url = url
        identity = DumpFileIdentity(entry)
        size = entry.st_size
        modifiedSeconds = entry.st_mtimespec.tv_sec
        modifiedNanos = entry.st_mtimespec.tv_nsec
    }

    var isCurrent: Bool { Self(at: url) == self }

    // Stage on the destination volume so even a failed multi-GB copy leaves the previous file intact.
    func save(to destination: URL, replacing confirmed: DumpFileIdentity?) throws {
        guard isCurrent else { throw ManagerError("The SQL dump changed or is no longer available.") }
        let volumes = LocalVolumes()
        guard let parentPath = volumes.resolveLocalPath(destination.deletingLastPathComponent().path),
              volumes.resolveLocalPath(destination.path) != nil else {
            throw ManagerError("Choose a different file on a local volume.")
        }
        let files = FileManager.default
        let parent = URL(fileURLWithPath: parentPath, isDirectory: true)
        var relationship = FileManager.URLRelationship.other
        try files.getRelationship(&relationship, ofDirectoryAt: url.deletingLastPathComponent(), toItemAt: parent)
        guard relationship == .other else {
            throw ManagerError("Choose a folder outside this project’s .ddev/.downloads. DDEV clears that folder on a pull.")
        }
        let target = parent.appendingPathComponent(destination.lastPathComponent)
        let input = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Self(url: url, entry: info) == self else {
            throw ManagerError("The SQL dump changed or is no longer available.")
        }
        var existing = stat()
        if stat(target.path, &existing) == 0, info.st_dev == existing.st_dev, info.st_ino == existing.st_ino {
            throw ManagerError("Choose a different file for the saved copy.")
        }
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: target, create: true)
        defer { try? files.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("db.sql")
        let output = open(copy.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard fstat(input, &info) == 0, Self(url: url, entry: info) == self else {
            throw ManagerError("The SQL dump changed during the copy.")
        }
        let mayReplace = confirmed != nil && confirmed == DumpFileIdentity(at: target)
        guard renamex_np(copy.path, target.path, mayReplace ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw ManagerError("The destination file changed. Choose Save Dump As… again to review it.") }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
