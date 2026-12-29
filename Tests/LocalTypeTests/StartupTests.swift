import AppKit
import XCTest
@testable import LocalType

final class StartupTests: XCTestCase {
    func testStartupCanCreateEmptyModelAndHistoryViews() async {
        await MainActor.run {
            // AppDelegate initializes ModelsWindow before setup or model selection.
            // Both controllers construct an EmptyStateView even with no window open.
            let app = NSApplication.shared
            let visible = app.windows.filter(\.isVisible)
            _ = ModelsWindow.shared
            _ = HistoryWindow.shared
            XCTAssertEqual(app.windows.filter(\.isVisible), visible)
        }
    }

    func testEmptyStateSetsSpacingOnTheArrangedTitle() async throws {
        try await MainActor.run {
            _ = NSApplication.shared
            let view = EmptyStateView(symbol: "tray", title: "No models", message: "Choose a model.")
            let stack = try XCTUnwrap(view.subviews.compactMap { $0 as? NSStackView }.first)
            let title = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "No models" })
            XCTAssertEqual(stack.customSpacing(after: title), LT.Space.sm)
        }
    }
}
