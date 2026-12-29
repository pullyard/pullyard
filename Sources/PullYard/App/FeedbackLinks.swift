import AppKit
import SwiftUI

enum FeedbackKind {
    case problem, feature
}

enum FeedbackLinks {
    static let newIssue = "https://github.com/pullyard/pullyard/issues/new"

    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func url(_ kind: FeedbackKind, appVersion: String, macOS: String, forge: String) -> URL? {
        let footer = "---\nPullYard \(appVersion) · macOS \(macOS) · \(forge)"
        let body: String
        let label: String
        switch kind {
        case .problem:
            label = "bug"
            body = "**What happened**\n\n\n**What you expected**\n\n\n**Steps to reproduce**\n1. \n\n\(footer)"
        case .feature:
            label = "enhancement"
            body = "**What would help**\n\n\n**Why it matters to you**\n\n\n\(footer)"
        }
        var c = URLComponents(string: newIssue)
        c?.queryItems = [URLQueryItem(name: "labels", value: label), URLQueryItem(name: "body", value: body)]
        return c?.url
    }

    @MainActor
    static func open(_ kind: FeedbackKind, provider: GitProvider) {
        guard let url = url(kind, appVersion: Updater.shared.currentDisplayVersion, macOS: macOSVersion, forge: provider.title) else { return }
        NSWorkspace.shared.open(url)
    }
}
