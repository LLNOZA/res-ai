import AppKit
import SwiftUI
import XCTest
@testable import ResponseAi

@MainActor
final class SettingsWindowControllerTests: XCTestCase {
    private var environments: [AppEnvironment] = []

    override func tearDown() async throws {
        for environment in environments {
            environment.discard()
        }
        environments.removeAll()
        try await super.tearDown()
    }

    func testClosingReleasesWindowControllerAndHostingView() throws {
        let controller = makeController()
        defer { controller.shutDown() }

        weak var weakWindowController: SettingsWindowController?
        weak var weakHostingController: NSViewController?
        var closeCount = 0
        autoreleasepool {
            var holder: SettingsWindowController?
            holder = SettingsWindowController(controller: controller) { closed in
                closeCount += 1
                if holder === closed { holder = nil }
            }
            weakWindowController = holder
            weakHostingController = holder?.window?.contentViewController
            XCTAssertNotNil(weakHostingController)
            holder?.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: holder?.window))
        }

        XCTAssertEqual(closeCount, 1)
        XCTAssertNil(weakWindowController)
        XCTAssertNil(weakHostingController)
    }

    func testWindowSizeIsNotDrivenByContent() throws {
        let controller = makeController()
        defer { controller.shutDown() }
        let windowController = SettingsWindowController(controller: controller)
        let window = try XCTUnwrap(windowController.window)
        XCTAssertTrue(window.delegate === windowController)
        XCTAssertFalse(window.isReleasedWhenClosed)
        let hosting = try XCTUnwrap(window.contentViewController as? NSHostingController<SettingsView>)
        XCTAssertEqual(hosting.sizingOptions, [])
    }

    private func makeController() -> AppController {
        let environment = AppEnvironment.isolated()
        environments.append(environment)
        return AppController(environment: environment)
    }
}
