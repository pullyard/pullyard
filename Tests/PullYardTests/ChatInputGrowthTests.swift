import SwiftUI
import XCTest
@testable import PullYard

@MainActor
final class ChatInputGrowthTests: XCTestCase {
    @Observable final class Draft { var text = ""; var caret = 0; var size: CGFloat = 14.5 }

    private struct Field: View {
        let draft: Draft
        let compact: Bool

        var body: some View {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                ChatInputView(text: Binding(get: { draft.text }, set: { draft.text = $0 }), caret: Binding(get: { draft.caret }, set: { draft.caret = $0 }),
                              focusToken: 0, onSubmit: {}, onKey: { _ in false }, onPasteImage: { _, _ in }, fontSize: draft.size, compact: compact)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private struct Frame: Equatable { let offset: CGFloat; let height: CGFloat; let text: CGFloat }

    private var window: NSWindow!
    private var draft = Draft()

    private func open(compact: Bool, width: CGFloat = 400) throws -> ChatTextView {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Field(draft: draft, compact: compact))
        settle()
        func find(_ v: NSView) -> ChatTextView? { (v as? ChatTextView) ?? v.subviews.lazy.compactMap(find).first }
        return try XCTUnwrap(find(window.contentView!))
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }

    private func turns(_ view: ChatTextView, _ edit: () -> Void) -> [Frame] {
        guard let scroll = view.enclosingScrollView else { return [] }
        var out: [Frame] = []
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 10_000_000) { _, _ in
            MainActor.assumeIsolated {
                out.append(Frame(offset: scroll.contentView.bounds.minY, height: scroll.frame.height, text: view.layoutManager!.usedRect(for: view.textContainer!).height))
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        edit()
        settle()
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        return out
    }

    private func assertSteady(_ frames: [Frame], compact: Bool, inset: CGFloat, _ label: String) {
        XCTAssertFalse(frames.isEmpty, label)
        for frame in frames where frame.text <= ChatInputMetrics.maxText {
            XCTAssertEqual(frame.offset, 0, accuracy: 0.5, label)
            XCTAssertEqual(frame.height, ChatInputMetrics.height(text: frame.text, compact: compact, inset: inset), accuracy: 1, label)
        }
    }

    func testFieldGrowsAndShrinksWithoutScrolling() throws {
        for compact in [true, false] {
            for size in [13, 21.75] as [CGFloat] {
                draft = Draft()
                draft.size = size
                let view = try open(compact: compact)
                let inset = view.textContainerInset.height
                view.insertText("first line", replacementRange: view.selectedRange())
                settle()
                for i in 0..<18 {
                    assertSteady(turns(view) { view.insertNewlineIgnoringFieldEditor(nil) }, compact: compact, inset: inset, "newline \(i) size \(size)")
                }
                XCTAssertEqual(view.enclosingScrollView!.frame.height, ChatInputMetrics.maxText + inset * 2, accuracy: 1)
                XCTAssertGreaterThan(view.enclosingScrollView!.contentView.bounds.minY, 0)
                for i in 0..<18 {
                    assertSteady(turns(view) { view.deleteBackward(nil) }, compact: compact, inset: inset, "delete \(i) size \(size)")
                }
                assertSteady(turns(view) { view.insertText("a\nb\nc\nd\ne", replacementRange: view.selectedRange()) }, compact: compact, inset: inset, "paste size \(size)")
                assertSteady(turns(view) { self.draft.text = "" }, compact: compact, inset: inset, "clear size \(size)")
                window.close()
            }
        }
    }

    func testFieldFollowsAWidthChange() throws {
        let view = try open(compact: true, width: 600)
        draft.text = String(repeating: "several words that wrap ", count: 6)
        settle()
        let wide = view.enclosingScrollView!.frame.height
        window.setContentSize(NSSize(width: 220, height: 500))
        settle()
        XCTAssertGreaterThan(view.enclosingScrollView!.frame.height, wide)
        XCTAssertEqual(view.enclosingScrollView!.frame.width, 220, accuracy: 0.5)
    }
}
