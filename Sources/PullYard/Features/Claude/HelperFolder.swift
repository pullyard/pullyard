import Foundation

enum HelperFolder {
    static let settings = ["--setting-sources", "user"]
    static let location = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PullYard/helper-runs", isDirectory: true)

    static func prepare(_ folder: URL = location) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        if mkdir(folder.path, 0o700) != 0, errno != EEXIST { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), chmod(folder.path, 0o700) == 0 else {
            throw APIError(message: "\(folder.path) is not a private folder of PullYard.")
        }
        for name in try fm.contentsOfDirectory(atPath: folder.path) { try fm.removeItem(at: folder.appendingPathComponent(name)) }
        return folder
    }
}
