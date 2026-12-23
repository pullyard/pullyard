import Foundation

/// Compares what Tester says it did with what really ran in its session.
enum PipelineEvidenceCheck {
    struct Command: Sendable {
        let text: String
        let ok: Bool
        let output: String
    }

    struct Devices: Sendable {
        var simulators: Set<String> = []
        var real: Set<String> = []
    }

    static func commands(in items: [ChatItem]) -> [Command] {
        var out: [Command] = []
        func add(_ call: ChatToolCall) {
            if call.name == "Bash", let text = call.string("command") {
                let background = call.input["run_in_background"] as? Bool == true
                let finished = !background || call.taskStatus == "completed"
                out.append(Command(text: flat(text), ok: call.status == .done && finished, output: call.resultText ?? ""))
            }
            call.children.forEach(add)
        }
        for case .tool(let call) in items { add(call) }
        return out
    }

    /// A check counts only when its command ran in this session with the result the report gives,
    /// and when the device it names exists and was used.
    static func confirms(_ check: PipelineReport.Check, commands: [Command], devices: Devices) -> Bool {
        let wanted = flat(check.command)
        guard wanted.count >= 4, !isTrivial(wanted) else { return false }
        let hits = commands.filter { $0.text == wanted || $0.text.contains(wanted) }
        guard let last = hits.last, !check.passed || last.ok else { return false }
        guard check.claimed != .unit else { return true }
        guard let id = check.deviceID?.lowercased(), id.count >= 4 else { return false }
        let known = check.claimed == .device ? devices.real : devices.simulators
        return known.contains(id) && commands.contains { $0.text.lowercased().contains(id) || $0.output.lowercased().contains(id) }
    }

    private static func flat(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Commands that only print or read can't prove a check.
    private static func isTrivial(_ command: String) -> Bool {
        let first = command.split(separator: " ").first.map { ($0 as NSString).lastPathComponent } ?? ""
        return !command.contains("&&") && !command.contains(";") && !command.contains("|")
            && ["echo", "printf", "true", ":", "ls", "cat", "head", "tail", "pwd", "find", "sleep", "cd"].contains(first)
    }

    /// Devices this Mac knows, asked only when a check names one. Blocking.
    /// `seen` are simulators that existed during the stage and may be deleted by now.
    static func devices(for checks: [PipelineReport.Check], commands: [Command], seen: Set<String> = []) -> Devices {
        var out = Devices(simulators: seen)
        guard checks.contains(where: { $0.claimed == .simulator || $0.claimed == .device }) else { return out }
        struct Sims: Decodable { struct Device: Decodable { let udid: String }; let devices: [String: [Device]] }
        let sims = PipelineProcess.output("/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], timeout: 20)
        if let list = try? JSONDecoder().decode(Sims.self, from: Data(sims.utf8)) {
            out.simulators.formUnion(list.devices.values.flatMap { $0 }.map { $0.udid.lowercased() })
        }
        // Asking adb starts its server, so only when Tester already used it.
        if commands.contains(where: { $0.text.contains("adb") || $0.text.contains("flutter") || $0.text.contains("gradlew") }) {
            // An emulator the Tester has closed since is still in what adb printed then.
            for command in commands where command.ok && command.text.contains("adb") {
                for match in command.output.matches(of: #/(emulator-\d+)\s+device\b/#) { out.simulators.insert(String(match.1)) }
            }
            let adb = NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"
            for line in PipelineProcess.output(adb, ["devices"]).split(separator: "\n").dropFirst() {
                let f = line.split(whereSeparator: \.isWhitespace)
                guard f.count >= 2, f[1] == "device" else { continue }
                let id = f[0].lowercased()
                if id.hasPrefix("emulator-") { out.simulators.insert(id) } else { out.real.insert(id) }
            }
        }
        if checks.contains(where: { $0.claimed == .device }) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pullyard-devices-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            _ = PipelineProcess.output("/usr/bin/xcrun", ["devicectl", "list", "devices", "--json-output", file.path], timeout: 30)
            if let data = try? Data(contentsOf: file), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = (json["result"] as? [String: Any])?["devices"] as? [[String: Any]] {
                for d in list {
                    if let id = d["identifier"] as? String { out.real.insert(id.lowercased()) }
                    if let id = (d["hardwareProperties"] as? [String: Any])?["udid"] as? String { out.real.insert(id.lowercased()) }
                }
            }
        }
        return out
    }
}
