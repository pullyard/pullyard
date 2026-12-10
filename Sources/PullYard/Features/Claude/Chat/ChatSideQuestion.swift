import Foundation

/// One message answered by a forked, throwaway copy of a chat (`--resume … --fork-session`), so the
/// agent working in the chat is never interrupted. The fork runs with the chat's model, effort, MCP
/// servers and directories, which keeps its request prefix identical to the chat's and lets it read
/// the conversation from the prompt cache. It runs in the default permission mode without a
/// permission handler, so anything that would need approval (edits, most commands) is refused.
///
/// The fork first decides whether the message is a question or something the working agent must act
/// on. For the latter it replies with `handoff` alone; nothing is shown and `onHandoff` passes the
/// message to the agent. The answer is only revealed once its opening rules the marker out.
@MainActor
final class ChatSideQuestion {
    static let handoff = "HANDOFF"

    private enum Decision { case pending, answer, handoff }

    private let answer: ChatText
    private var process: Process?
    private let decoder = StreamLineDecoder()
    private var stderrTail = ""
    /// Text blocks already added to the answer, keyed "message id:block index".
    private var streamed: Set<String> = []
    private var cancelled = false
    private var finished = false
    private var decision = Decision.pending

    var onCost: ((Double) -> Void)?
    var onFailure: ((String) -> Void)?
    var onFinish: (() -> Void)?
    /// The fork is answering: show `answer` in the chat.
    var onReveal: (() -> Void)?
    /// The message needs the working agent: give it to the agent instead.
    var onHandoff: (() -> Void)?

    init(answer: ChatText) {
        self.answer = answer
    }

    func start(bin: String, args: [String], folder: String, environment: [String: String], message: [String: Any]) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: message) else { return false }
        line.append(0x0A)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        p.environment = environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let decoder = self.decoder
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let objects = decoder.decode(data)
            guard !objects.isEmpty else { return }
            let batch = StreamBatch(objects: objects)
            DispatchQueue.main.async { self?.handle(batch.objects) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let s = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async {
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + s).suffix(2000))
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.terminated(code: proc.terminationStatus) }
        }
        do {
            try p.run()
        } catch {
            return false
        }
        process = p
        // One message, then end of input: the fork answers it and exits.
        let input = inPipe.fileHandleForWriting
        do {
            try input.write(contentsOf: line)
            try input.close()
        } catch {
            p.terminate()
            return false
        }
        return true
    }

    func cancel() {
        cancelled = true
        process?.terminate()
    }

    private func handle(_ objects: [[String: Any]]) {
        for o in objects {
            switch o["type"] as? String {
            case "stream_event": handleStream(o)
            case "assistant": handleAssistant(o)
            case "result": handleResult(o)
            default: break
            }
        }
    }

    private func handleStream(_ o: [String: Any]) {
        guard o["parent_tool_use_id"] as? String == nil,
              let ev = o["event"] as? [String: Any], let type = ev["type"] as? String,
              let index = ev["index"] as? Int else { return }
        let key = ((o["api_message_id"] as? String) ?? "m") + ":\(index)"
        switch type {
        case "content_block_start":
            guard (ev["content_block"] as? [String: Any])?["type"] as? String == "text" else { return }
            streamed.insert(key)
            if !answer.text.isEmpty { answer.text += "\n\n" }
        case "content_block_delta":
            guard streamed.contains(key), let delta = ev["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta" else { return }
            answer.text += delta["text"] as? String ?? ""
            decide(final: false)
        default:
            break
        }
    }

    /// Falls back to the complete message when partial messages didn't arrive for it.
    private func handleAssistant(_ o: [String: Any]) {
        guard o["parent_tool_use_id"] as? String == nil,
              let msg = o["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
        let mid = (msg["id"] as? String) ?? "m"
        for (index, block) in content.enumerated() where block["type"] as? String == "text" {
            guard !streamed.contains("\(mid):\(index)"), let text = block["text"] as? String, !text.isEmpty else { continue }
            streamed.insert("\(mid):\(index)")
            answer.text += (answer.text.isEmpty ? "" : "\n\n") + text
        }
        decide(final: false)
    }

    /// Settles answer vs hand-off as soon as the opening text allows it. With `final`, whatever
    /// is still undecided settles now: a non-empty reply is an answer, nothing at all is a hand-off.
    private func decide(final: Bool) {
        guard decision == .pending else { return }
        let opening = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if opening.uppercased().hasPrefix(Self.handoff) {
            decision = .handoff
            cancelled = true
            process?.terminate()
            onHandoff?()
        } else if !opening.isEmpty, !Self.handoff.hasPrefix(opening.uppercased()) {
            decision = .answer
            onReveal?()
        } else if final {
            if opening.isEmpty {
                decision = .handoff
                onHandoff?()
            } else {
                decision = .answer
                onReveal?()
            }
        }
    }

    private func handleResult(_ o: [String: Any]) {
        if let cost = o["total_cost_usd"] as? Double, cost > 0 { onCost?(cost) }
        if o["is_error"] as? Bool == true, !cancelled, decision == .answer {
            let text = o["result"] as? String ?? (o["subtype"] as? String ?? "error")
            onFailure?("The parallel copy couldn’t answer: " + text)
        }
        finish()
    }

    private func terminated(code: Int32) {
        process?.terminationHandler = nil
        process = nil
        if !finished, !cancelled, code != 0, decision == .answer {
            let tail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            onFailure?("The parallel copy exited with code \(code)" + (tail.isEmpty ? "" : "\n" + String(tail.suffix(600))))
        }
        finish()
        onFinish?()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        // A fork that failed before deciding leaves the message to the agent rather than losing it.
        decide(final: true)
        if answer.text.isEmpty { answer.text = cancelled ? "Stopped." : "No answer." }
        answer.finalized = true
    }
}
