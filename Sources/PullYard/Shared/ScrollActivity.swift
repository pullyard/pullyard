import AppKit
import SwiftUI

/// Whether the user is scrolling anywhere in the app (trackpad gesture, its momentum, or a wheel).
///
/// Rows slide under a resting pointer while a list scrolls, and hover effects that insert or
/// animate views on every enter/exit then cost whole frames at 120 Hz. `onScrollSafeHover`
/// skips hover-in while this is set. It is fed by one local event monitor, so every scroll view
/// is covered without opting in, and it is a plain static rather than observed state, so flipping
/// it at the start and end of each gesture never re-renders anything.
@MainActor
enum ScrollActivity {
    private(set) static var active = false
    private(set) static var last = Date.distantPast
    private static var monitor: Any?
    private static var idle: DispatchWorkItem?

    static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            note(event)
            return event
        }
    }

    private static func note(_ event: NSEvent) {
        active = true
        last = Date()
        idle?.cancel()
        let delay: TimeInterval
        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            delay = 0
        } else if event.momentumPhase.isEmpty && (event.phase == .ended || event.phase == .cancelled) {
            // Fingers lifted; momentum, if any, starts within a few milliseconds.
            delay = 0.12
        } else {
            // Mid-gesture or a wheel without phases: clear once events stop arriving.
            delay = 0.25
        }
        let item = DispatchWorkItem { active = false }
        idle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

extension View {
    /// `onHover` that ignores the pointer entering while the user is scrolling, so rows moving
    /// under a resting pointer don't run hover effects. Leaving is always delivered.
    func onScrollSafeHover(perform action: @escaping (Bool) -> Void) -> some View {
        onHover { inside in
            if inside, ScrollActivity.active { return }
            action(inside)
        }
    }
}
