import XCTest
import SwiftUI
@testable import Paladala

/// Exercise the first body evaluation, before SwiftUI runs lifecycle callbacks.
@MainActor
final class LazyTabTests: XCTestCase {
    func test_activeTabRendersOnFirstEvaluation() {
        // An empty first evaluation left the selected tab blank until
        // switching tabs on iOS 26. Construction itself should stay lazy.
        var invocations = 0
        let host = LazyTab(tag: "home", activeTag: "home") {
            invocations += 1
            return Text("home")
        }
        XCTAssertEqual(invocations, 0, "wrapper must not invoke content when first evaluated")
        _ = host.body
        XCTAssertEqual(invocations, 1)
    }

    func test_noSelectionDefersContentUntilAppearance() {
        var invocations = 0
        let host = LazyTab(tag: "home", activeTag: nil) {
            invocations += 1
            return Text("home")
        }
        _ = host.body
        XCTAssertEqual(invocations, 0)
    }

    func test_body_staysEmpty_whenActiveTagMismatches() {
        // Sanity-check the inverse: if activeTag != tag at construction,
        // the onChange handler will never arm the wrapper, so content
        // stays uncalled for the lifetime of the view.
        var invocations = 0
        let host = LazyTab(tag: "home", activeTag: "dynamic") {
            invocations += 1
            return Text("home")
        }
        // First body evaluation — armed stays false because activeTag != tag.
        _ = host.body
        XCTAssertEqual(invocations, 0)
        // Second body evaluation — still false.
        _ = host.body
        XCTAssertEqual(invocations, 0)
    }
}
