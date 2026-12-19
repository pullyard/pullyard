import Foundation

/// `pullyard-mcp --remote <account id>`: a stdio MCP server that relays every request to a remote
/// MCP account (Atlassian) signed in inside PullYard. The app holds the OAuth tokens, refreshes them
/// and talks to the remote server; this helper only passes JSON-RPC lines through `AgentSocket`.
/// One helper process per account, so each account shows up to the agent as its own MCP server.
public enum RemoteMCPProxy {
    public static func run(account: String, path: String = AgentSocket.path) -> Never {
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let reply = handle(message, account: account, path: path), let out = try? JSONSerialization.data(withJSONObject: reply) {
                try? FileHandle.standardOutput.write(contentsOf: out + Data("\n".utf8))
            }
        }
        exit(0)
    }

    static func handle(_ message: [String: Any], account: String, path: String) -> [String: Any]? {
        guard let id = message["id"] else { return nil }
        let method = message["method"] as? String
        if method == "ping" { return ["jsonrpc": "2.0", "id": id, "result": [String: Any]()] }
        if let reply = AgentSocket.call(["remote": account, "rpc": message], path: path, timeout: 120),
           var rpc = reply["rpc"] as? [String: Any] {
            rpc["id"] = id
            rpc["jsonrpc"] = "2.0"
            return rpc
        }
        let offline = "PullYard isn't answering. Ask the user to open PullYard, then try again."
        switch method {
        case "initialize":
            let asked = (message["params"] as? [String: Any])?["protocolVersion"] as? String
            return ["jsonrpc": "2.0", "id": id, "result": [
                "protocolVersion": asked ?? StackNotesMCPServer.Server.versions[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "pullyard-remote", "version": "1.0"],
                "instructions": offline,
            ]]
        case "tools/call":
            return ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": offline]], "isError": true]]
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": offline]]
        }
    }
}
