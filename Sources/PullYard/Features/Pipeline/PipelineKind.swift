import SwiftUI

/// One stage of a pipeline, as the user sees it.
enum PipelineStep: String, CaseIterable, Identifiable {
    case plan, build, test, review, ready

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plan: return "Plan"
        case .build: return "Build"
        case .test: return "Test"
        case .review: return "Review"
        case .ready: return "Ready for you"
        }
    }

    var icon: String {
        switch self {
        case .plan: return "list.bullet.clipboard"
        case .build: return "hammer"
        case .test: return "checklist"
        case .review: return "eye"
        case .ready: return "flag.checkered"
        }
    }

    var color: Color {
        switch self {
        case .plan: return .syViolet
        case .build: return .syCoral
        case .test: return .syTeal
        case .review: return .sySky
        case .ready: return .syGreen
        }
    }

    var agent: String {
        switch self {
        case .plan: return "Planner"
        case .build: return "Builder"
        case .test: return "Tester"
        case .review: return "Reviewer"
        case .ready: return "You"
        }
    }

    /// What happens here, in plain words.
    var job: String {
        switch self {
        case .plan: return "Reads the task and the code, then writes a plan."
        case .build: return "Writes the code. The only agent that can change it."
        case .test: return "Checks the result and says how each check was done."
        case .review: return "Compares the changes with the task and looks for bugs."
        case .ready: return "You look at the diff, then commit when you are happy."
        }
    }

    var limit: String {
        switch self {
        case .plan: return "Can’t change code"
        case .build: return "Can’t commit or push"
        case .test: return "Not allowed to change code"
        case .review: return "Can’t change code"
        case .ready: return "Nothing is committed for you"
        }
    }

    var receives: String {
        switch self {
        case .plan: return "Your task"
        case .build: return "The task, the approved plan and any failed checks"
        case .test: return "The changes and the list of things to check"
        case .review: return "The changes, the task and the test results"
        case .ready: return "The changes and every report"
        }
    }
}

enum PipelineKind: String, CaseIterable, Identifiable {
    case full, quick, prototype, reviewOnly

    static let maxTestRounds = 6
    static let maxReviewRounds = 3

    var id: String { rawValue }

    var title: String {
        switch self {
        case .full: return "Full task"
        case .quick: return "Quick fix"
        case .prototype: return "Prototype"
        case .reviewOnly: return "Review only"
        }
    }

    var when: String {
        switch self {
        case .full: return "For a normal ticket"
        case .quick: return "For a small, clear change"
        case .prototype: return "To try an idea. Not tested"
        case .reviewOnly: return "To check changes you already have"
        }
    }

    var steps: [PipelineStep] {
        switch self {
        case .full: return [.plan, .build, .test, .review, .ready]
        case .quick: return [.build, .test, .review, .ready]
        case .prototype: return [.plan, .build, .ready]
        case .reviewOnly: return [.review, .ready]
        }
    }

    var asksForPlan: Bool { steps.contains(.plan) }

    /// When the run will stop and wait for the user.
    func asks(auto: Bool) -> String {
        if self == .reviewOnly { return "You get a list of findings. The code is not changed." }
        if auto { return "Agents work to the end and never wait for an answer. They stop only when they can’t get any further." }
        return (asksForPlan ? "You approve the plan before any code is written. After that you" : "You") + " are asked when an agent needs an answer or gets stuck."
    }
}

/// How a check was done. Every PASS shows this.
enum PipelineEvidence: String {
    case unit, simulator, device, unconfirmed

    var title: String {
        switch self {
        case .unit: return "Unit test"
        case .simulator: return "Simulator"
        case .device: return "Real device"
        case .unconfirmed: return "Not confirmed"
        }
    }

    var icon: String {
        switch self {
        case .unit: return "curlybraces"
        case .simulator: return "macwindow"
        case .device: return "iphone"
        case .unconfirmed: return "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .unit: return .syMuted
        case .simulator: return .sySky
        case .device: return .syGreen
        case .unconfirmed: return .syAmberInk
        }
    }
}
