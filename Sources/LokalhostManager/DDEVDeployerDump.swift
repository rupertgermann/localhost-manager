import Foundation

extension DDEVProject {
    // Stage on the destination volume so even a failed multi-GB copy leaves the previous file intact.
    func saveDeployerDump(to destination: URL, replaceExisting: Bool) throws {
        guard let source = deployerDump else { throw ManagerError("The SQL dump is no longer available.") }
        guard let target = LocalVolumes().resolveLocalPath(destination.path), target != source.path else {
            throw ManagerError("Choose a different file on a local volume.")
        }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ManagerError("The SQL dump is no longer available.")
        }
        var existing = stat()
        if stat(destination.path, &existing) == 0, info.st_dev == existing.st_dev, info.st_ino == existing.st_ino {
            throw ManagerError("Choose a different file for the saved copy.")
        }
        let files = FileManager.default
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("db.sql")
        let output = open(copy.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
              renamex_np(copy.path, destination.path, replaceExisting ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
