import Foundation

enum ConversationBots {
    static let key = "conversation.hideBots"
    static let known: Set<String> = ["coderabbitai", "copilot", "copilot-pull-request-reviewer", "copilot-swe-agent", "github-actions", "dependabot", "renovate", "codecov", "sonarcloud", "vercel", "netlify"]

    static var hidden: Bool { UserDefaults.standard.bool(forKey: key) }

    static func isBot(_ actor: Actor?) -> Bool {
        if actor?.typename == "Bot" { return true }
        return isBot(actor?.login)
    }

    static func isBot(_ login: String?) -> Bool {
        guard var name = login?.lowercased(), !name.isEmpty else { return false }
        if name.hasSuffix("[bot]") { return true }
        if name.hasSuffix("-bot") { name.removeLast(4) }
        return known.contains(name)
    }

    static func count(_ pr: PullRequestDetail) -> Int {
        pr.timelineItems.nodes.filter { item in
            switch item.typename {
            case "IssueComment", "PullRequestReview": return isBot(item.author)
            default: return false
            }
        }.count
    }
}
