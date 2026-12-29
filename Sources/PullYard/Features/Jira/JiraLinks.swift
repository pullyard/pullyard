import SwiftUI

/// Links to Jira work items inside descriptions, so they open in PullYard instead of the browser.
enum JiraLinks {
    private static let keyPattern = #"^[A-Z][A-Z0-9_]+-[0-9]+$"#

    /// The work item a link points to, or nil when it isn't a Jira work item link.
    /// The site is a connected one, or any *.atlassian.net site the user has no connection for.
    static func target(of url: URL, connections: [JiraConnection]) -> (site: String, key: String)? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host?.lowercased() else { return nil }
        let connected = connections.compactMap(\.baseURL).first { base in
            base.host?.lowercased() == host && base.port == parts.port && (base.path.isEmpty || parts.path.hasPrefix(base.path + "/"))
        }
        let site: String
        if let connected {
            site = connected.absoluteString
        } else if host.hasSuffix(".atlassian.net") {
            site = "https://" + host
        } else {
            return nil
        }
        let path = parts.path.dropFirst(connected?.path.count ?? 0).split(separator: "/").map(String.init)
        guard let first = path.first, first != "wiki" else { return nil }
        var candidates: [String] = []
        if let selected = parts.queryItems?.first(where: { $0.name == "selectedIssue" })?.value { candidates.append(selected) }
        if first == "browse", path.count > 1 { candidates.append(path[1]) }
        if let i = path.lastIndex(of: "issues"), i + 1 < path.count { candidates.append(path[i + 1]) }
        guard let key = candidates.map({ $0.uppercased() }).first(where: { $0.range(of: keyPattern, options: .regularExpression) != nil }) else { return nil }
        return (site, key)
    }

    /// An empty work item for a link. The ticket view fills it in, or says there is no access.
    static func placeholder(site: String, key: String) -> JiraIssue {
        JiraIssue(key: key, summary: "", status: "", statusCategory: "", type: nil, priority: nil, assignee: nil, assigneeAvatar: nil,
                  reporter: nil, description: "", url: site + "/browse/" + key, updated: nil)
    }

    /// Every connection that can reach the work item's site, the preferred one first.
    static func connections(for issue: JiraIssue, preferred: String?, in all: [JiraConnection]) -> [JiraConnection] {
        let own = all.filter { $0.id == issue.connectionID }
        let sameSite = all.filter { $0.id != issue.connectionID && $0.baseURL?.absoluteString == issue.siteBase }
        return own + sameSite.filter { $0.id == preferred } + sameSite.filter { $0.id != preferred }
    }
}

extension View {
    /// Sends Jira work item links in this view to `open`; every other link opens as usual.
    func opensJiraLinks(_ open: @escaping (JiraIssue) -> Void) -> some View {
        environment(\.openURL, OpenURLAction { url in
            guard let target = JiraLinks.target(of: url, connections: JiraConnections.shared.connections) else { return .systemAction }
            open(JiraLinks.placeholder(site: target.site, key: target.key))
            return .handled
        })
    }
}

/// Shown in place of a ticket that none of the connected Jira accounts can open.
struct JiraNoAccessView: View {
    let issue: JiraIssue
    let onClose: () -> Void

    private var host: String { URL(string: issue.siteBase)?.host ?? issue.siteBase }

    private var reason: String {
        let connected = JiraConnections.shared.connections.contains { $0.baseURL?.absoluteString == issue.siteBase }
        return connected
            ? "Your Jira account on \(host) can’t view this work item, or it no longer exists."
            : "\(host) isn’t one of your connected Jira sites. You can add it in Settings → Integrations."
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill").font(.syTitle3).foregroundStyle(Color.syMuted)
            Text("You don’t have access to \(issue.key)").font(.syTitle3.weight(.semibold)).foregroundStyle(Color.syText)
            Text(reason)
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { openInBrowser(issue.url) } label: { Label("Open in Jira", systemImage: "arrow.up.right.square") }
                Button("Close", action: onClose)
            }
            .buttonStyle(JiraChipButtonStyle())
            .controlSize(.small)
            .padding(.top, 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 44)
        .frame(maxWidth: .infinity)
    }
}
