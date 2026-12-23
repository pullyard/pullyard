import Foundation

/// Clicking through the running app is by far the slowest thing an agent does, and it doesn't stop by itself:
/// a Builder once spent 30 of its 38 minutes there with the code long finished.
/// So the Builder leaves it to the Tester, and the Tester has a fixed time for it.
enum PipelineAppDriving {
    static let testerTime: TimeInterval = 10 * 60

    static let builderReason = "The Builder doesn’t run the app on a simulator or device: the Tester does that right after you. Prove your change with the quick check and tests of the changed code, then submit your report. Name in the summary what the Tester should look at."
    static let testerReason = "The \(Int(testerTime / 60)) minutes for checks in the running app are used up. Submit your report now: FAIL if you saw the change fail, otherwise NOT_TESTED with the checks that passed and the names of the open ones. Deleting your own simulator is still possible."

    private static let simctl: Set<String> = ["boot", "bootstatus", "create", "clone", "install", "launch", "openurl", "io", "addmedia", "push", "ui"]
    private static let adb: Set<String> = ["install", "shell", "push", "exec-out"]
    private static let wrappers: Set<String> = ["env", "time", "nice", "nohup", "caffeinate", "command", "exec", "then", "do", "else", "if", "while", "until", "!", "bash", "sh", "zsh", "-c", "-lc", "timeout", "fvm", "xcrun"]

    /// These build the app themselves first.
    static func buildsItself(_ command: String) -> Bool {
        ["run_maestro", "melos", "flutter run", "flutter drive"].contains { command.contains($0) }
    }

    /// Preparing a simulator or building the app doesn't start the clock. The second run of a command that
    /// builds by itself does: by then there is a build.
    static func startsClock(_ command: String, builtBefore: Bool) -> Bool {
        if buildsItself(command) { return builtBefore }
        return ["maestro", "idb", "simctl launch", "simctl openurl", "simctl io", "adb"].contains { command.contains($0) }
    }

    /// Cleaning up (`simctl delete`, `shutdown`) and looking (`simctl list`) don't count.
    static func drives(_ command: String) -> Bool {
        let plain = command.replacingOccurrences(of: "\\\n", with: " ").filter { !"\"'\\".contains($0) }
        return plain.split(whereSeparator: { ";&|(){}`\n".contains($0) }).contains { segment in
            let words = segment.split(whereSeparator: \.isWhitespace).map { $0.split(separator: "/").last.map(String.init) ?? String($0) }
                .drop { wrappers.contains($0) || $0.contains("=") || Double($0) != nil }
            guard let tool = words.first else { return false }
            let next = words.dropFirst().first { !$0.hasPrefix("-") }
            switch tool {
            case "maestro", "run_maestro.sh", "idb": return true
            case "melos": return words.dropFirst().contains { $0.hasPrefix("maestro") }
            case "simctl": return next.map(simctl.contains) ?? false
            case "adb": return words.dropFirst().contains(where: adb.contains)
            case "flutter": return next == "run" || next == "drive"
            default: return false
            }
        }
    }
}
