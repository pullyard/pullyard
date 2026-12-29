import Foundation

/// Source code of dependencies outside the worktree. Agents read it all the time, so it needs no question.
/// Only folders that hold downloaded packages are listed: sign-in files live next to some of them.
enum PipelinePackageCaches {
    private static let inHome = [
        ".pub-cache/hosted", ".pub-cache/git", ".pub-cache/global_packages", "fvm/versions",
        ".gradle/caches", ".m2/repository", ".cocoapods/repos", "Library/Caches/CocoaPods", "Library/Caches/org.swift.swiftpm",
        ".cargo/registry", ".cargo/git/checkouts", "go/pkg/mod", "Library/pnpm/store", ".bun/install/cache",
    ]
    /// The folders around them, where a search for a package often starts. Glob only returns file names, never contents.
    private static let namesInHome = [".pub-cache", "fvm", ".gradle", ".m2", ".cocoapods", ".cargo", "go/pkg", "Library/pnpm", ".bun"]
    /// Not in git, so a worktree doesn't have them; the project it was made from does.
    private static let inProject: Set<String> = ["node_modules", "Pods"]

    /// True when a Read, Grep or Glob call stays inside those folders.
    static func covers(tool: String, input: [String: Any], cwd: String?, place: PipelineStagePlace, home: String = NSHomeDirectory()) -> Bool {
        let key = tool == "Read" ? "file_path" : "path"
        guard ["Read", "Grep", "Glob"].contains(tool), let path = input[key] as? String, !path.isEmpty else { return false }
        // A pattern can point out of the folder it starts in.
        for pattern in [tool == "Glob" ? input["pattern"] : nil, input["glob"]].compactMap({ $0 as? String }) {
            if pattern.contains("..") || pattern.hasPrefix("/") || pattern.hasPrefix("~") { return false }
        }
        let expanded = path.hasPrefix("~/") ? home + path.dropFirst(1) : path
        let target = PipelineRolePolicy.real(ActiveWorktree.absolute(expanded, base: cwd ?? place.worktree))
        guard !(target as NSString).lastPathComponent.hasPrefix(".env") else { return false }
        if inHome.contains(where: { PipelineRolePolicy.inside(target, PipelineRolePolicy.real(home + "/" + $0)) }) { return true }
        if tool == "Glob", namesInHome.contains(where: { PipelineRolePolicy.inside(target, PipelineRolePolicy.real(home + "/" + $0)) }) { return true }
        // Grep shows contents. Old Dart versions kept the sign-in file here; without it there are only packages.
        let pub = PipelineRolePolicy.real(home + "/.pub-cache")
        if tool == "Grep", target == pub, !FileManager.default.fileExists(atPath: pub + "/credentials.json") { return true }
        guard let mark = place.worktree.range(of: "/.claude/worktrees/") else { return false }
        let project = PipelineRolePolicy.real(String(place.worktree[..<mark.lowerBound]))
        guard PipelineRolePolicy.inside(target, project) else { return false }
        return target.dropFirst(project.count).split(separator: "/").contains { inProject.contains(String($0)) }
    }
}
