import Foundation

/// A project's long check that its CI repeats on every pull request. Agents were told to leave it to CI and
/// ran it anyway, so it is refused. Known only when the project itself has a quick version of the same
/// script (`verify` and `verify:quick`) and a pull request workflow that names the full one.
struct PipelineFullCheck: Equatable {
    /// Script name to command; nil for a command over several lines.
    let scripts: [String: String?]
    let full: String
    let quick: String

    private static let runners: Set<String> = ["melos", "dart", "flutter", "fvm", "pnpm", "npm", "npx", "yarn", "bun", "bunx", "node", "tsx", "deno", "python", "python3", "ruby", "make"]
    private static let packageRunners: Set<String> = ["melos", "pnpm", "npm", "yarn", "bun"]

    static func find(in root: String) -> PipelineFullCheck? {
        func read(_ name: String) -> String? { try? String(contentsOfFile: root + "/" + name, encoding: .utf8) }
        var scripts: [String: String?] = [:]
        if let data = read("package.json")?.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (name, body) in json["scripts"] as? [String: String] ?? [:] { scripts[name] = .some(body) }
        }
        for file in ["melos.yaml", "pubspec.yaml"] { scripts.merge(yamlScripts(read(file) ?? "")) { a, _ in a } }
        let pairs = scripts.keys.sorted().flatMap { name in
            [":quick", ":fast", "-quick", "-fast"].filter { name.hasSuffix($0) }.map { (String(name.dropLast($0.count)), name) }
        }.filter { scripts[$0.0] != nil }
        guard !pairs.isEmpty else { return nil }

        let folder = root + "/.github/workflows"
        var ci = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }
            .compactMap { read(".github/workflows/" + $0) }
            .filter { $0.contains("pull_request") }
        ci += [".gitlab-ci.yml", "bitbucket-pipelines.yml"].compactMap(read)
        guard let pair = pairs.first(where: { pair in
            let word = #"(?<![\w:-])"# + NSRegularExpression.escapedPattern(for: pair.0) + #"(?!:?[\w-])"#
            return ci.contains { $0.range(of: word, options: .regularExpression) != nil }
        }) else { return nil }
        return PipelineFullCheck(scripts: scripts, full: pair.0, quick: pair.1)
    }

    /// The `scripts:` block of a melos.yaml or pubspec.yaml.
    static func yamlScripts(_ text: String) -> [String: String?] {
        var out: [String: String?] = [:]
        var block: Int?, level: Int?, name: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let indent = line.prefix { $0 == " " }.count
            guard let start = block else { if trimmed == "scripts:" { block = indent }; continue }
            if indent <= start { block = nil; level = nil; continue }
            guard let m = trimmed.firstMatch(of: #/^"?([A-Za-z0-9_:.\-]+)"?:(?:\s+(.*))?$/#) else { continue }
            let value = m.2.map(String.init).flatMap { $0.isEmpty || $0 == "|" || $0 == ">" ? nil : $0 }
            if indent == level ?? indent {
                level = indent
                name = String(m.1)
                out[String(m.1)] = .some(value)
            } else if m.1 == "run", let name { out[name] = .some(value) }
        }
        return out
    }

    /// Why the command is refused, or nil when it is something else.
    func problem(in command: String, cwd: String?, root: String) -> String? {
        let plain = command.replacingOccurrences(of: "\\\n", with: " ").filter { !"\"'\\".contains($0) }
        var folder = cwd ?? root
        for segment in plain.split(whereSeparator: { ";&|(){}`\n".contains($0) }) {
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.first == "cd", let to = words.dropFirst().first {
                folder = ActiveWorktree.absolute(to.replacingOccurrences(of: "$HOME", with: "~"), base: folder)
                continue
            }
            if let redirect = words.firstIndex(where: { $0.contains(">") || $0.contains("<") }) { words = Array(words[..<redirect]) }
            if isFull(words) || runsEverything(words) && PipelineRolePolicy.real(folder) == PipelineRolePolicy.real(root) {
                return "The full check is not run in a pipeline: this project’s CI runs it on the pull request. Run “\(quick)” and only the test files that cover the changed code. That is enough for your report; say there that the full check is left to CI. Don’t run it another way or in parts."
            }
        }
        return nil
    }

    private func isFull(_ all: [String], depth: Int = 0) -> Bool {
        let words = Array(all.drop { ["env", "time", "nice", "nohup", "caffeinate", "command", "exec", "then", "do", "bash", "sh", "zsh", "-c", "-lc"].contains(Self.name($0)) || $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil })
        guard let first = words.first else { return false }
        let file = Self.file(scripts[full] ?? nil)
        guard Self.runners.contains(Self.name(first)) || file.map({ Self.same(first, $0) }) == true else { return false }
        // Through a script runner: `melos run verify`, `pnpm verify`, `dart run melos run verify`.
        if let i = words.firstIndex(where: { Self.packageRunners.contains(Self.name($0)) }),
           let script = words.dropFirst(i + 1).first(where: { !$0.hasPrefix("-") && $0 != "run" }) {
            if script == full { return true }
            if depth == 0, script != quick, let body = scripts[script] ?? nil,
               body.split(whereSeparator: { ";&|".contains($0) }).contains(where: { isFull($0.split(separator: " ").map(String.init), depth: 1) }) { return true }
        }
        // The same tool directly: only what the quick check does as well.
        guard let file, let i = words.firstIndex(where: { Self.same($0, file) }) else { return false }
        let asked = Self.arguments(words.dropFirst(i + 1))
        if asked.contains("--help") { return false }
        let quickWords = (scripts[quick] ?? nil)?.split(separator: " ").map(String.init) ?? []
        guard let q = quickWords.firstIndex(where: { Self.same($0, file) }) else { return asked.isEmpty }
        return asked.isEmpty || !asked.isSubset(of: Self.arguments(quickWords.dropFirst(q + 1)))
    }

    /// `flutter test` without a file, folder or name runs every test of the project.
    private func runsEverything(_ all: [String]) -> Bool {
        let words = all.drop { Self.name($0) == "fvm" || $0.contains("=") && !$0.hasPrefix("-") }
        guard let tool = words.first, ["flutter", "dart"].contains(Self.name(tool)), words.dropFirst().first == "test" else { return false }
        let rest = words.dropFirst(2)
        let filters = ["--name", "--plain-name", "--tags", "-n", "-N", "-t", "-h", "--help"]
        return !rest.contains { word in
            word.hasPrefix("-") ? filters.contains { word == $0 || word.hasPrefix($0 + "=") }
                : word.hasSuffix(".dart") || word.contains("/") && !word.contains(":") || word.contains("$") || word.contains("*")
        }
    }

    private static func arguments(_ words: ArraySlice<String>) -> Set<String> {
        Set(words.flatMap { $0.split(whereSeparator: { ",=".contains($0) }).map(String.init) })
    }

    /// The script file a command runs, e.g. scripts/verify.ts.
    private static func file(_ command: String?) -> String? {
        command?.split(separator: " ").map(String.init).first { $0.range(of: #"\.(ts|js|mjs|cjs|py|sh|dart|rb)$"#, options: .regularExpression) != nil }
    }

    private static func same(_ word: String, _ file: String) -> Bool { word == file || word.hasSuffix("/" + (file.hasPrefix("./") ? String(file.dropFirst(2)) : file)) }
    private static func name(_ word: String) -> String { word.split(separator: "/").last.map(String.init) ?? word }
}
