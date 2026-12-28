import CoreGraphics

struct ShellLayout: Equatable {
    static let compactBelow: CGFloat = 1180
    static let railWidth: CGFloat = 60
    static let sidebarRange: ClosedRange<CGFloat> = 180...320
    static let listRange: ClosedRange<CGFloat> = 280...560
    static let compactListMax: CGFloat = 320
    static let detailMin: CGFloat = 420

    struct Input: Equatable {
        var window: CGFloat
        var sidebar: CGFloat
        var list: CGFloat
        var showsList: Bool
        var hidden = false
        var glass: Bool
        var inspector = false
    }

    let compact: Bool
    let sidebar: CGFloat
    let list: CGFloat
    let listCollapsed: Bool
    let sideGap: CGFloat
    let listGap: CGFloat
    let detail: CGFloat
    let sidebarLimit: CGFloat
    let listLimit: CGFloat

    var columns: CGFloat { sidebar + sideGap + (list > 0 ? list + listGap : 0) }

    static func detailMinimum(inspector: Bool, glass: Bool) -> CGFloat {
        inspector ? detailMin + InspectorLayout.minimum + InspectorLayout.gap(glass: glass) : detailMin
    }

    static func resolve(_ input: Input) -> ShellLayout {
        let measured = input.window > 0
        let outer: CGFloat = input.glass ? GlassChrome.gutter * 2 : 0
        let room = measured ? input.window - outer : .greatestFiniteMagnitude
        let need = detailMinimum(inspector: input.inspector, glass: input.glass)
        let listGap: CGFloat = input.glass ? 0 : 1

        func sideGap(list: Bool) -> CGFloat { input.glass ? (list ? 0 : GlassChrome.gutter) : 1 }
        func free(list: Bool) -> CGFloat { room - need - sideGap(list: list) - (list ? listGap : 0) }
        func made(compact: Bool, sidebar: CGFloat, list: CGFloat, collapsed: Bool) -> ShellLayout {
            let shown = list > 0
            let side = sideGap(list: shown)
            let used = input.hidden ? 0 : sidebar + side + (shown ? list + listGap : 0)
            let space = free(list: shown)
            return ShellLayout(
                compact: compact, sidebar: sidebar, list: list, listCollapsed: collapsed,
                sideGap: side, listGap: listGap, detail: room - used,
                sidebarLimit: max(sidebarRange.lowerBound, min(sidebarRange.upperBound, space - (shown ? listRange.lowerBound : 0))),
                listLimit: max(listRange.lowerBound, min(compact ? compactListMax : listRange.upperBound, space - sidebar))
            )
        }

        let wantedSidebar = input.sidebar.clamped(to: sidebarRange)
        let wantedList = input.showsList ? input.list.clamped(to: listRange) : 0
        let leastList = input.showsList ? listRange.lowerBound : 0
        let space = free(list: input.showsList)

        if !measured || input.window >= compactBelow, input.hidden || sidebarRange.lowerBound + leastList <= space {
            let list = min(wantedList, max(leastList, space - wantedSidebar))
            let sidebar = min(wantedSidebar, max(sidebarRange.lowerBound, space - list))
            return made(compact: false, sidebar: sidebar, list: list, collapsed: false)
        }
        let railList = min(wantedList, compactListMax)
        if !input.showsList || input.hidden || railWidth + leastList <= space {
            let list = min(railList, max(leastList, space - railWidth))
            return made(compact: true, sidebar: railWidth, list: list, collapsed: false)
        }
        return made(compact: true, sidebar: railWidth, list: 0, collapsed: true)
    }
}

enum InspectorLayout {
    static let minimum: CGFloat = 280
    static let share: CGFloat = 0.6

    static func gap(glass: Bool) -> CGFloat { glass ? GlassChrome.gutter : 1 }

    static func limit(available: CGFloat, glass: Bool) -> CGFloat {
        max(minimum, min(available * share, available - ShellLayout.detailMin - gap(glass: glass)))
    }

    static func width(stored: CGFloat, available: CGFloat, glass: Bool) -> CGFloat {
        min(max(stored, minimum), limit(available: available, glass: glass))
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat { Swift.min(range.upperBound, Swift.max(range.lowerBound, self)) }
}
