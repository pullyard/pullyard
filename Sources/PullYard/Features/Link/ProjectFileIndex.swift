import Foundation

@MainActor
final class ProjectFileIndex {
    static let shared = ProjectFileIndex()

    private var cache: [String: (files: [String], at: Date)] = [:]
    private var running: [String: Task<[String], Never>] = [:]

    func files(in folder: String) async -> [String] {
        if let hit = cache[folder], Date().timeIntervalSince(hit.at) < 60 { return hit.files }
        if let task = running[folder] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { Self.list(folder) }
        running[folder] = task
        let files = await task.value
        running[folder] = nil
        cache[folder] = (files, Date())
        return files
    }

    nonisolated static func match(_ files: [String], query: String, limit: Int) -> [String] {
        let q = query.lowercased()
        guard !q.isEmpty else { return Array(files.prefix(limit)) }
        var ranked: [(Int, Int, String)] = []
        for path in files {
            let lower = path.lowercased()
            let name = (lower as NSString).lastPathComponent
            let rank: Int
            if name.hasPrefix(q) { rank = 0 } else if name.contains(q) { rank = 1 } else if lower.contains(q) { rank = 2 } else { continue }
            ranked.append((rank, path.count, path))
        }
        return ranked.sorted { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }.prefix(limit).map(\.2)
    }

    nonisolated private static func list(_ folder: String) -> [String] {
        if let tracked = gitFiles(folder), !tracked.isEmpty { return tracked }
        let root = URL(fileURLWithPath: folder)
        let skipped: Set<String> = ["node_modules", ".git", ".build", "build", "Pods", "DerivedData", ".next", "dist"]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        for case let url as URL in enumerator {
            if skipped.contains(url.lastPathComponent) { enumerator.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            out.append(String(url.path.dropFirst(root.path.count + 1)))
            if out.count >= 50_000 { break }
        }
        return out
    }

    nonisolated private static func gitFiles(_ folder: String) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder, "ls-files", "--cached", "--others", "--exclude-standard"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(50_000).map(String.init)
    }
}
