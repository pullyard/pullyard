import AppKit
import SwiftUI

enum CloneRoot {
    static let key = "clone.root"

    static var path: String {
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        return FileManager.default.homeDirectoryForCurrentUser.path + "/Developer"
    }

    static func display(_ path: String) -> String {
        path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    static func remote(fromPR url: String) -> String? {
        for marker in ["/pull/", "/-/merge_requests/", "/pull-requests/", "/pulls/"] {
            if let r = url.range(of: marker) { return String(url[..<r.lowerBound]) + ".git" }
        }
        return nil
    }

    @MainActor
    static func choose() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: path)
        panel.message = "Choose the folder new clones go into"
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let picked = panel.url?.path else { return nil }
        UserDefaults.standard.set(picked, forKey: key)
        return picked
    }
}

@Observable
@MainActor
final class RepoCloner {
    enum Phase: Equatable {
        case idle, running, failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var progress = ""

    nonisolated static func command(repo: RepoRef, remote: String, destination: String, gh: String?, isGitHub: Bool) -> (String, [String]) {
        if isGitHub, let gh { return (gh, ["repo", "clone", repo.full, destination, "--", "--progress"]) }
        return ("/usr/bin/git", ["clone", "--progress", remote, destination])
    }

    func clone(repo: RepoRef, remote: String, isGitHub: Bool, into root: String = CloneRoot.path) async -> String? {
        let destination = (root as NSString).appendingPathComponent(repo.name)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination) {
            if fm.fileExists(atPath: destination + "/.git") {
                LocalRepoStore.save(repo, path: destination)
                return destination
            }
            phase = .failed("\(CloneRoot.display(destination)) already exists and isn’t a git clone. Choose another folder.")
            return nil
        }
        phase = .running
        progress = "Starting…"
        do {
            try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        } catch {
            phase = .failed("Couldn’t create \(CloneRoot.display(root)). \(error.localizedDescription)")
            return nil
        }
        let (exe, args) = Self.command(repo: repo, remote: remote, destination: destination, gh: GHCLI.binary, isGitHub: isGitHub)
        let result = await Self.run(exe, args) { [weak self] line in
            Task { @MainActor in self?.progress = line }
        }
        switch result {
        case .success:
            LocalRepoStore.save(repo, path: destination)
            phase = .idle
            progress = ""
            return destination
        case .failure(let message):
            phase = .failed(message)
            return nil
        }
    }

    enum RunResult {
        case success
        case failure(String)
    }

    nonisolated static func run(_ exe: String, _ args: [String], onLine: @escaping @Sendable (String) -> Void) async -> RunResult {
        await withCheckedContinuation { continuation in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["GIT_TERMINAL_PROMPT"] = "0"
            env["GH_PROMPT_DISABLED"] = "1"
            env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
            p.environment = env
            let err = Pipe()
            p.standardError = err
            p.standardOutput = FileHandle.nullDevice
            let tail = TailBuffer()
            err.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                if let line = tail.append(text) { onLine(line) }
            }
            p.terminationHandler = { proc in
                err.fileHandleForReading.readabilityHandler = nil
                if proc.terminationStatus == 0 {
                    continuation.resume(returning: .success)
                } else {
                    let last = tail.lastError ?? "git exited with code \(proc.terminationStatus)"
                    continuation.resume(returning: .failure("Clone failed: \(last)"))
                }
            }
            do {
                try p.run()
            } catch {
                err.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: .failure("Couldn’t start the clone. \(error.localizedDescription)"))
            }
        }
    }
}

final class TailBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ text: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let parts = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        lines.append(contentsOf: parts)
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
        return parts.last
    }

    var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return lines.last { $0.lowercased().hasPrefix("fatal") || $0.lowercased().contains("error") } ?? lines.last
    }
}
