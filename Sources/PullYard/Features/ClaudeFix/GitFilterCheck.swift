import Foundation

enum GitFilterCheck {
    private static let launchers: Set<String> = [
        ".", "source", "eval", "exec", "command", "builtin", "env", "xargs", "nohup", "nice", "time", "sudo", "sh", "bash", "zsh", "dash", "ksh", "fish",
        "node", "ruby", "perl", "php", "deno", "bun", "osascript", "swift", "make", "npm", "npx", "yarn", "pnpm", "bundle", "poetry", "uv", "pipx"
    ]

    static func run(in dir: String, roots: [String]) throws {
        let config: String
        do {
            config = try PRWorktrees.output(["config", "-z", "--get-regexp", #"^filter\..*\.(clean|smudge|process)$"#], in: dir)
        } catch let error as GitError where error.status == 1 {
            return
        }
        for row in config.split(separator: "\0") {
            let parts = row.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let command = parts.count > 1 ? parts[1] : ""
            guard !isSafe(command, roots: roots) else { continue }
            let name = parts[0].split(separator: ".").dropFirst().dropLast().joined(separator: ".")
            throw GitError(message: "The git filter “\(name)” of this repository runs “\(command)”, which a pull request could change. Nothing was changed or deleted. Use a filter installed outside the repository, or handle this worktree with git yourself.")
        }
    }

    static func isSafe(_ command: String, roots: [String]) -> Bool {
        guard let words = words(command) else { return false }
        guard let program = words.first else { return true }
        let folders = roots.map(PipelineRolePolicy.real)
        func outside(_ path: String) -> Bool {
            let real = PipelineRolePolicy.real(path)
            return path.hasPrefix("/") && !folders.contains { real == $0 || real.hasPrefix($0 + "/") || path.hasPrefix($0 + "/") }
        }
        guard !program.contains("="), program.hasPrefix("/") ? outside(program) : !program.contains("/") else { return false }
        let name = (program as NSString).lastPathComponent
        if launchers.contains(name) || name.hasPrefix("python") {
            guard let script = words.dropFirst().first, outside(script) else { return false }
        }
        return words.dropFirst().allSatisfy { word in
            let value = word.hasPrefix("-") ? word.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) ?? word : word
            if value == "%f" || Double(value) != nil { return true }
            return value.hasPrefix("/") ? outside(value) : !value.contains("/") && !value.contains(".")
        }
    }

    private static func words(_ command: String) -> [String]? {
        var out: [String] = [], word = "", open = false, quote: Character?
        for c in command {
            if "$`\\\n".contains(c) { return nil }
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c
                open = true
            } else if c == " " || c == "\t" {
                if open { out.append(word) }
                word = ""
                open = false
            } else if ";|&<>(){}*?[]~#!".contains(c) {
                return nil
            } else {
                word.append(c)
                open = true
            }
        }
        guard quote == nil else { return nil }
        if open { out.append(word) }
        return out
    }
}
