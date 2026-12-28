import AppKit
import XCTest

@MainActor
final class SettingsWindowUITests: XCTestCase {
    func testSwitchingPanesKeepsWindowWidthAndShowsControls() async throws {
        try await checkPanes(appearance: .aqua)
        try await checkPanes(appearance: .darkAqua)
    }

    private func checkPanes(appearance: NSAppearance.Name) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launchEnvironment.removeValue(forKey: "FRAME_REVIEW_UI_SIDECAR")
        app.launchEnvironment["FRAME_REVIEW_UI_APPEARANCE"] = appearance.rawValue
        try await fixture.start(openPreview: false)
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.containing(.any, identifier: "Keyboard Shortcuts").firstMatch
        try await fixture.wait { window.exists }
        let width = window.frame.width
        let panes = [
            ("Review", window.descendants(matching: .any)["lightTableLayout"].firstMatch),
            ("Metadata", window.checkBoxes["metadataEmbedRAW"]),
            ("Location Data", window.buttons["Import File…"]),
            ("Creator Details", window.buttons["Edit Fields…"]),
            ("Keyboard Shortcuts", window.textFields["Search keyboard shortcuts"])
        ]

        for (name, control) in panes {
            let tab = window.descendants(matching: .any)[name].firstMatch
            try await fixture.wait { tab.exists && tab.isHittable }
            if name != "Review" { tab.click() }
            try await fixture.wait { control.exists && control.isHittable }
            XCTAssertEqual(window.frame.width, width, name)
            if name == "Creator Details" {
                let country = window.textFields["Country"]
                try await fixture.wait { country.exists && country.isHittable }
                XCTAssertEqual(window.textFields["Credit"].label, "Credit")
                XCTAssertLessThan(country.frame.maxY, control.frame.minY)
            }
            let image = XCTAttachment(screenshot: window.screenshot())
            image.name = "\(appearance == .aqua ? "Light" : "Dark")-\(name)"
            image.lifetime = .keepAlways
            add(image)
        }
    }
}
