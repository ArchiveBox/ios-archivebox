import XCTest
#if os(macOS)
import Synchronization
#endif
#if os(iOS)
import UIKit
import Vision
#endif

/// Captures the shipping app through the real system UI test runner.
@MainActor
final class ArchiveBoxScreenshotTests: XCTestCase {
    private var application: XCUIApplication {
        #if os(macOS)
        if let path = ProcessInfo.processInfo.environment["ARCHIVEBOX_MAC_APP"] {
            return XCUIApplication(url: URL(fileURLWithPath: path))
        }
        return XCUIApplication()
        #else
        return XCUIApplication(bundleIdentifier: "io.archivebox.ArchiveBox")
        #endif
    }

    func testLaunchScreenshot() throws {
        continueAfterFailure = false
        let interruption = addUIInterruptionMonitor(withDescription: "ArchiveBox system permissions") { [self] alert in
            approvePermission(alert)
        }
        defer { removeUIInterruptionMonitor(interruption) }
        let app = application
        app.launch()
        let skip = app.buttons["setup.skip"]
        if skip.waitForExistence(timeout: 2) { press(skip) }
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 20), app.debugDescription)
        #if os(macOS)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), app.debugDescription)
        #endif
        resolveSystemPermissions()
        XCTAssertFalse(app.alerts.firstMatch.exists, app.debugDescription)
        XCTAssertTrue(app.textFields["serverURL"].isHittable, app.debugDescription)
        capture("connection-settings", app: app)
    }
    private func connect(_ app: XCUIApplication, server: String, token: String, first: Bool) {
        let field = app.textFields["serverURL"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        if first { capture("connection-disconnected", app: app) }
        replace(field, with: server)
        #if os(iOS)
        // Nearby servers can fill the visible form above the keyboard. Use the
        // form's keyboard action instead of dragging through the discovery list.
        press(app.buttons["connection.keyboardDone"])
        #endif
        waitForConnectionFormReady(app)
        enterAPIKey(token, after: field, in: app)
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        press(app.buttons["saveConnection"])
        XCTAssertTrue(app.staticTexts["Testing connection…"].waitForNonExistence(timeout: 20), app.debugDescription)
    }

    func testServerSwitcher() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let local = try XCTUnwrap(env["ARCHIVEBOX_TEST_SERVER"])
        let remote = try XCTUnwrap(env["ARCHIVEBOX_TEST_SECOND_SERVER"])
        let remoteHost = try XCTUnwrap(URL(string: remote)?.host())
        XCTAssertNotEqual(local, remote)
        let app = application
        app.launch()
        let skip = app.buttons["setup.skip"]
        if skip.waitForExistence(timeout: 3) { press(skip) }
        for (address, token) in [(local, try XCTUnwrap(env["ARCHIVEBOX_TEST_TOKEN"])),
                                 (remote, try XCTUnwrap(env["ARCHIVEBOX_TEST_SECOND_TOKEN"]))] {
            #if os(iOS)
            // Pair through the same link that a server's QR code opens.
            var link = URLComponents(string: "archivebox://connect")!
            link.queryItems = [URLQueryItem(name: "server", value: address), URLQueryItem(name: "api_key", value: token)]
            app.open(try XCTUnwrap(link.url))
            if address == remote {
                let confirm = app.buttons["Use this server"]
                XCTAssertTrue(confirm.waitForExistence(timeout: 10))
                press(confirm)
            }
            XCTAssertTrue(app.textFields.matching(NSPredicate(format: "identifier == %@ AND value == %@", "serverURL", address)).firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["saveConnection"].wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
            #else
            connect(app, server: address, token: token, first: false)
            #endif
        }
        // Save requires both verified API credentials and a working browser session.
        // Its toolbar button remains visible even when the second row moves the key below the fold.
        let picker = app.descendants(matching: .any)["sidebar.serverSwitcher"]
        showSidebar(app)
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        press(picker)
        #if os(macOS)
        let choices = app.menuItems
        #else
        let choices = app.buttons
        #endif
        XCTAssertTrue(choices["Localhost"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(choices[remote].exists)
        press(choices["Localhost"])
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Localhost", timeout: 10))
        // Reopening the app must restore the active server without forgetting the other one.
        app.terminate()
        app.launch()
        showSidebar(app)
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Localhost", timeout: 10))
        press(picker)
        XCTAssertTrue(choices[remote].waitForExistence(timeout: 5))
        XCTAssertTrue(choices["Localhost"].exists)
        // First connection can request notification access over the menu.
        // Capture the restored selection after that interaction has finished.
        #if os(iOS)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists)
        #endif
        capture("servers", app: app)
        press(choices[remote])
        XCTAssertTrue(picker.wait(for: \.label, toEqual: remoteHost, timeout: 10))
        openScreen("settings", app: app)
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "identifier == %@ AND value == %@", "serverURL", remote)).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["saveConnection"].wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
    }

    /// Product tour using the shipping onboarding, saved connection and real backend.
    /// The exhaustive testAllScreens remains available separately.
    func testGalleryScreens() throws {
        continueAfterFailure = false
        let interruption = addUIInterruptionMonitor(withDescription: "ArchiveBox system permissions") { [self] alert in
            approvePermission(alert)
        }
        defer { removeUIInterruptionMonitor(interruption) }
        #if os(iOS)
        // Passwords can raise this sheet after a sidebar button passes the
        // normal hittability check; handle the interrupted tap as in the full tour.
        let passwordInterruption = addUIInterruptionMonitor(withDescription: "Decline saving the disposable API key") { [self] alert in
            guard alert.staticTexts["Save Password?"].exists, alert.buttons["Not Now"].exists else { return false }
            declinePasswordPrompt()
            return true
        }
        defer { removeUIInterruptionMonitor(passwordInterruption) }
        #endif
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        #if os(iOS)
        // A host-side HTTP check can't tell us when a fresh Simulator can
        // render ArchiveBox. Exercise WebKit before timing the app's first
        // login. Safari stays signed out and the app uses its own cookie store.
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        if let prepared = ProcessInfo.processInfo.environment["ARCHIVEBOX_SIMULATOR_UDID"] {
            // Reuse the page opened by the capture script on this exact device.
            XCTAssertEqual(prepared, ProcessInfo.processInfo.environment["SIMULATOR_UDID"])
            safari.activate()
        } else {
            let login = try XCTUnwrap(URL(string: server)).appending(path: "admin/login/")
            safari.open(login)
        }
        dismissSafariTip(safari)
        // assertPage enforces an authenticated document. Here we expect
        // the signed-out form, including its password field.
        let prompt = safari.webViews.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Log in to add, edit, and remove links")
        ).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 30), safari.debugDescription)
        XCTAssertTrue(prompt.wait(for: \.isHittable, toEqual: true, timeout: 10), safari.debugDescription)
        XCTAssertTrue(safari.webViews.secureTextFields.firstMatch.exists, safari.debugDescription)
        #endif
        let app = application
        app.launch()
        XCTAssertTrue(app.buttons["setup.choose"].waitForExistence(timeout: 20), "Use a fresh capture runner")
        capture("onboarding", app: app)
        press(app.buttons["setup.choose"])
        XCTAssertTrue(app.buttons["setup.mac"].waitForExistence(timeout: 5))
        capture("setup-choices", app: app)
        press(app.buttons["setup.mac"])
        XCTAssertTrue(app.buttons["setup.connect"].waitForExistence(timeout: 5))
        capture("setup-mac", app: app)
        press(app.buttons["setup.back"])
        XCTAssertTrue(app.staticTexts["Where do you want to save pages?"].waitForExistence(timeout: 5), app.debugDescription)
        press(app.buttons["setup.docker"])
        XCTAssertTrue(app.staticTexts["Install with Docker Compose"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["setup.connect"].waitForExistence(timeout: 5), app.debugDescription)
        capture("setup-docker", app: app)
        press(app.buttons["setup.connect"])
        connect(app, server: server, token: token, first: true)
        capture("connection-connected", app: app)
        #if os(iOS)
        let homeHeader = app.staticTexts["ArchiveBox"].firstMatch
        let homeProgress = app.buttons["sidebar.openActivity"]
        let homeSearch = app.buttons["sidebar.search"]
        let homeAdd = app.buttons["sidebar.add"]
        // Passwords suspends sidebar polling. Finish the normal Back and
        // dismissal sequence before checking Home's first live sample.
        showSidebar(app)
        let homeReady = {
            guard homeProgress.exists else { return false }
            let activity = homeProgress.label
            return activity.contains("active crawls") && activity.contains("snapshots ·")
                && homeHeader.exists && homeSearch.exists && homeAdd.exists
                && homeHeader.isHittable && homeProgress.isHittable && homeSearch.isHittable && homeAdd.isHittable
        }
        // Passwords can finish presenting after Home is already hittable.
        // While it is up the app is inactive and cannot publish a sample.
        // Observe both events within the original Home deadline, with taps
        // outside the predicate and a separate check for real data afterward.
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        let firstEvent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.savePasswordPromptIsVisible(in: app) || homeReady()
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [firstEvent], timeout: 20), .completed, app.debugDescription)
        if savePasswordPromptIsVisible(in: app) {
            declinePasswordPrompt()
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in homeReady() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: max(0, deadline - ProcessInfo.processInfo.systemUptime)), .completed,
                           "Connected Home must show live activity, collection size, Search and Add. Activity showed \(homeProgress.exists ? homeProgress.label : "no card")")
        }
        XCTAssertTrue(homeReady(), app.debugDescription)
        XCTAssertLessThan(homeHeader.frame.midY, homeProgress.frame.minY)
        XCTAssertLessThan(homeProgress.frame.maxY, app.buttons["sidebar.crawls"].frame.midY)
        XCTAssertGreaterThan(homeSearch.frame.midY, app.frame.minY + app.frame.height * 0.75)
        XCTAssertGreaterThan(homeAdd.frame.midY, app.frame.minY + app.frame.height * 0.75)
        capture("home", app: app)
        let snapshotMarkerType = XCUIElement.ElementType.link
        let pageTextType = XCUIElement.ElementType.staticText
        #else
        // macOS WebKit exposes the card title through its text value, not a Link.
        let snapshotMarkerType = XCUIElement.ElementType.any
        let pageTextType = XCUIElement.ElementType.any
        #endif
        // Match the committed web heading, not a count that varies with the collection.
        let crawlsMarker = "Crawl Jobs"
        for (id, marker, type) in [("add", "Add URLs to Your Archive", pageTextType),
                                   ("snapshots", "Spacecraft - NASA Science", snapshotMarkerType),
                                   ("crawls", crawlsMarker, pageTextType),
                                   ("importers", "Collect from your sources", pageTextType)] {
            openScreen(id, app: app)
            assertPage(marker, app: app, type: type, screen: id)
            if id == "add" { fillAddForm(app) }
            capture(id, app: app)
            if id == "snapshots" {
                #if os(macOS)
                // Keep keyboard focus in the app throughout. Clicking either
                // field would hide a shortcut that opened it without focus.
                app.typeKey("f", modifierFlags: .command)
                let done = app.buttons["Done"].firstMatch
                XCTAssertTrue(done.waitForExistence(timeout: 5))
                app.typeText("Spacecraft")
                XCTAssertTrue(app.searchFields.matching(NSPredicate(format: "value == %@", "Spacecraft")).firstMatch.exists)
                app.typeKey("s", modifierFlags: .command)
                XCTAssertTrue(done.waitForNonExistence(timeout: 5))
                let search = app.textFields["sidebar.search"]
                XCTAssertTrue(search.isHittable)
                XCTAssertLessThanOrEqual(search.frame.maxY, app.buttons["sidebar.add"].frame.minY)
                XCTAssertLessThanOrEqual(search.frame.maxX, app.buttons["sidebar.add"].frame.maxX)
                app.typeText("Voyager")
                XCTAssertEqual(search.value as? String, "Voyager")
                app.typeKey(.return, modifierFlags: [])
                let clear = app.webViews.buttons["Clear search"].firstMatch
                // WebKit exposes Clear as soon as the query changes, before
                // the filtered page can receive mouse events.
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: clear)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
                press(clear)
                // Clear refocuses the query menu. Voyager remains in both lists
                // but moves down a row when the unfiltered results arrive.
                app.typeKey(.escape, modifierFlags: [])
                assertPage("Webb", app: app)
                // WKWebView can expose the anchor as text, so do not require a Link.
                // A partial title also matches the separate "Select snapshot" checkbox.
                let title = "Spacecraft - NASA Science"
                let matches = NSPredicate(format: "label ==[c] %@ OR CAST(value, 'NSString') ==[c] %@", title, title)
                let links = app.webViews.links.matching(matches)
                let titles = app.webViews.descendants(matching: .any).matching(matches)
                func visibleTitle() -> XCUIElement? {
                    links.allElementsBoundByIndex.first(where: \.isHittable)
                        ?? titles.allElementsBoundByIndex.first(where: \.isHittable)
                }
                var visibleSnapshot = visibleTitle()
                // Scroll the WebKit document containing the search results.
                for _ in 0..<8 where visibleSnapshot == nil {
                    app.webViews.firstMatch.scroll(byDeltaX: 0, deltaY: -280)
                    visibleSnapshot = visibleTitle()
                }
                let snapshot = try XCTUnwrap(visibleSnapshot,
                    "The Voyager snapshot title must be visible and clickable")
                #else
                let snapshot = app.webViews.descendants(matching: snapshotMarkerType).matching(NSPredicate(
                    format: "label CONTAINS %@ OR CAST(value, 'NSString') CONTAINS %@",
                    "Spacecraft", "Spacecraft")).firstMatch
                scrollTo(snapshot, app: app)
                #endif
                press(snapshot)
                #if os(macOS)
                // Show the replay at full width. Its original URL otherwise sits in
                // the window's drag region on compact Mac windows.
                press(app.buttons["Hide Sidebar"])
                XCTAssertTrue(app.buttons["Show Sidebar"].waitForExistence(timeout: 5))
                assertPage("science.nasa.gov/mission/voyager/spacecraft", app: app, screen: "snapshot-detail")
                // The URL is in the parent header and appears before the saved
                // document loads. Require actual article text, not that header,
                // so an unfinished WebView cannot become a gallery screenshot.
                assertPage("The Voyager spacecraft are identical twins", app: app)
                capture("snapshot-detail", app: app)
                #else
                assertPage("science.nasa.gov/mission/voyager/spacecraft", app: app)
                XCTAssertTrue(app.descendants(matching: .any)["webview.loadingProgress"].firstMatch.waitForNonExistence(timeout: 30),
                              "The saved page must finish loading before capture")
                // WebKit can render the cross-origin replay without exposing
                // the iframe text to XCTest. Check the actual pixels being saved.
                let screen = XCUIScreen.main.screenshot()
                let request = VNRecognizeTextRequest()
                try VNImageRequestHandler(data: screen.pngRepresentation).perform([request])
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                XCTAssertTrue(text.contains("The Voyager spacecraft are identical twins"), text)
                let attachment = XCTAttachment(screenshot: screen)
                attachment.name = "snapshot-detail"
                attachment.lifetime = .keepAlways
                add(attachment)
                #endif
                #if os(macOS)
                // The collapsed toolbar can report its button as unhittable
                // under the tooltip. Use View > Show Sidebar via SidebarCommands.
                app.typeKey("s", modifierFlags: [.command, .control])
                XCTAssertTrue(app.buttons["Hide Sidebar"].waitForExistence(timeout: 5))
                app.typeKey("n", modifierFlags: .command)
                let draft = app.webViews.textViews["URLs:"].firstMatch
                XCTAssertTrue(draft.waitForExistence(timeout: 10))
                XCTAssertEqual(draft.value as? String, "https://science.nasa.gov/mission/voyager/spacecraft/")
                #endif
            }
            if id == "add" {
                // Exercise the separate native guide scroll area on both
                // platforms; the gallery above still shows the initial form.
                reveal(app.descendants(matching: .any)["defaultPersona"].firstMatch, app: app)
            }
        }
        #if os(macOS)
        // The sidebar wordmark should leave Importers and open the snapshot
        // admin list even when Library was last showing a saved page.
        press(app.buttons["sidebar.title"])
        assertPage("Webb", app: app)
        assertPage("Spacecraft - NASA Science", app: app)
        #endif
        openScreen("agent", app: app)
        captureAgentWelcome(app: app)
        assertPage("New session", app: app, type: pageTextType, screen: "agent")
        capture("agent", app: app)
        openScreen("openActivity", app: app)
        // Both gallery crawls have finished. Check the actual idle rate,
        // since Live Progress only displays RAM when memory is under pressure.
        assertPage("queued", app: app, type: pageTextType, screen: "activity")
        assertPage("0 URLs/hr", app: app, type: pageTextType, screen: "activity")
        capture("activity", app: app)
        openScreen("settings", app: app)
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 20), app.debugDescription)
        #if os(macOS)
        // Saving the connection moves this real server into remembered history.
        // Wait for that row to expand the form before measuring where to scroll.
        let remembered = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.server.")).firstMatch
        XCTAssertTrue(remembered.waitForExistence(timeout: 20), app.debugDescription)
        #endif
        let guide = app.buttons["network.guide"]
        scrollTo(guide, app: app)
        press(guide)
        XCTAssertTrue(app.buttons["network.discover"].waitForExistence(timeout: 10), app.debugDescription)
        capture("tailscale", app: app)
        press(app.buttons["Done"])
        let discover = app.buttons["network.discover"]
        scrollTo(discover, app: app)
        press(discover)
        XCTAssertTrue(app.buttons["discovery.search"].waitForExistence(timeout: 10), app.debugDescription)
        capture("discovery", app: app)
        #if os(iOS)
        press(app.buttons["Done"])
        captureShareScreens()
        captureSafariExtension(app: app)
        #endif
    }

    private func fillAddForm(_ app: XCUIApplication) {
        // Show a real URL ready to archive instead of the empty placeholder.
        // Dismiss the tip through its own control so the form remains usable.
        let tip = app.webViews.buttons["Dismiss tip"].firstMatch
        if tip.exists {
            // The tip follows the form now. Scroll the web content itself,
            // keeping the native sidebar and the URL editor in place.
            let web = app.webViews.firstMatch
            for _ in 0..<8 where !tip.isHittable {
                #if os(macOS)
                web.scroll(byDeltaX: 0, deltaY: -280)
                #else
                web.swipeUp()
                #endif
            }
            press(tip)
            XCTAssertTrue(tip.waitForNonExistence(timeout: 5))
            #if os(macOS)
            web.scroll(byDeltaX: 0, deltaY: 2400)
            #else
            web.swipeDown()
            #endif
        }
        let urls = app.webViews.textViews["URLs:"].firstMatch
        let url = "https://science.nasa.gov/mission/voyager/spacecraft/"
        press(urls)
        urls.typeText(url)
        #if os(iOS)
        if app.keyboards.firstMatch.exists {
            let hide = app.keyboards.buttons["Hide keyboard"]
            press(hide.exists ? hide : app.buttons["Done"].firstMatch)
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        // Editing scrolls the field above the keyboard. Restore the page's
        // heading after dismissal instead of capturing a clipped introduction.
        app.webViews.firstMatch.swipeDown()
        #else
        urls.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: [])
        #endif
        XCTAssertEqual(urls.value as? String, url)
        // Focusing a small field can zoom WebKit without changing the native
        // webview frame. Keep both editor edges inside that visible viewport.
        let viewport = app.webViews.firstMatch.frame
        XCTAssertGreaterThanOrEqual(urls.frame.minX, viewport.minX)
        XCTAssertLessThanOrEqual(urls.frame.maxX, viewport.maxX)
        XCTAssertTrue(app.webViews.buttons["1 URL detected"].firstMatch.waitForExistence(timeout: 5))
        capture("add-top", app: app)
        #if os(iOS)
        // Show the useful capture controls after checking the complete URL
        // editor. Drag the page margin so the textarea does not consume it.
        let web = app.webViews.firstMatch
        let tags = web.staticTexts["Tags:"].firstMatch
        for _ in 0..<8 where tags.frame.minY > web.frame.midY {
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(tags.isHittable)
        #endif
    }

    private func captureAgentWelcome(app: XCUIApplication) {
        let button = app.webViews.buttons["Start using Agent"]
        XCTAssertTrue(button.waitForExistence(timeout: 30), app.debugDescription)
        #if os(iOS)
        scrollTo(button, app: app)
        #endif
        Thread.sleep(forTimeInterval: 10)
        capture("agent-welcome", app: app)

        // WebKit reports the button as hittable even when clipped by the welcome
        // panel. Scroll inside that panel so the click reaches the real button.
        #if os(macOS)
        let welcome = app.webViews.groups["ArchiveBox AI Agent"].firstMatch
        XCTAssertTrue(welcome.isHittable, app.debugDescription)
        welcome.scroll(byDeltaX: 0, deltaY: -280)
        #else
        app.webViews.firstMatch.swipeUp()
        #endif
        press(button)
        XCTAssertTrue(button.waitForNonExistence(timeout: 10), app.debugDescription)
    }

    private func scrollTo(_ element: XCUIElement, app: XCUIApplication) {
        for _ in 0..<8 {
            if element.isHittable { break }
            #if os(macOS)
            let pane = app.scrollViews.containing(.any, identifier: element.identifier).firstMatch
            XCTAssertTrue(pane.exists, "Missing scroll pane for \(element.identifier)")
            pane.scroll(byDeltaX: 0, deltaY: -280)
            #else
            app.swipeUp()
            #endif
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }

    func testAllScreens() throws {
        continueAfterFailure = false
        let interruption = addUIInterruptionMonitor(withDescription: "ArchiveBox system permissions") { [self] alert in
            approvePermission(alert)
        }
        defer { removeUIInterruptionMonitor(interruption) }
        #if os(iOS)
        let passwordInterruption = addUIInterruptionMonitor(withDescription: "Decline saving the disposable API key") { [self] alert in
            guard alert.staticTexts["Save Password?"].exists, alert.buttons["Not Now"].exists else { return false }
            declinePasswordPrompt()
            return true
        }
        defer { removeUIInterruptionMonitor(passwordInterruption) }
        #endif
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        XCTAssertFalse(server.isEmpty)
        XCTAssertFalse(token.isEmpty)
        let app = application
        app.launch()
        let skip = app.buttons["setup.skip"]
        if skip.waitForExistence(timeout: 2) { press(skip) }
        let field = app.textFields["serverURL"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Server not connected"].exists, "Capture requires a fresh disposable simulator/runner")
        capture("connection-disconnected", app: app)
        replace(field, with: server)
        #if os(iOS)
        press(app.buttons["connection.keyboardDone"])
        #endif
        waitForConnectionFormReady(app)
        enterAPIKey(token, after: field, in: app)
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        let save = app.buttons["saveConnection"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
        waitForExpectations(timeout: 20)
        press(save)
        XCTAssertTrue(app.staticTexts["Testing connection…"].waitForNonExistence(timeout: 20), app.debugDescription)
        capture("connection-connected", app: app)
        showSidebar(app)
        capture("sidebar", app: app)

        let screens: [(String, String)] = [
            ("add", "Add URLs to Your Archive"), ("agent", "New session"),
            ("crawls", "Crawl Jobs"), ("schedules", "Search Scheduled Crawls"),
            ("snapshots", "Spacecraft - NASA Science"), ("results", "Search Archive Results"),
            ("tags", "All tags"), ("admin", "Recent Actions"),
            ("users", "Search users"), ("personas", "Search personas"),
            ("keys", "Search API Keys"), ("webhooks", "Find a rule"),
            ("processes", "Search Processes"), ("machines", "Search machines"),
            ("interfaces", "Search network interfaces"), ("binaries", "Search Binaries"),
            ("plugins", "Hooks"), ("workers", "Exit Status"), ("logs", "Most Recent Lines")
        ]
        for (id, marker) in screens {
            openScreen(id, app: app)
            if id == "agent" {
                captureAgentWelcome(app: app)
            }
            assertPage(marker, app: app, screen: id)

            capture(id, app: app)
        }
        for (id, marker) in [("domains", "clone the entire site"), ("importers", "Collect from your sources")] {
            openScreen(id, app: app)
            assertPage(marker, app: app, screen: id)
        }
        openScreen("openActivity", app: app)
        assertPage("queued", app: app, screen: "activity")
        assertPage("0 URLs/hr", app: app, screen: "activity")
        capture("activity", app: app)

        openScreen("add", app: app)
        let persona = app.descendants(matching: .any)["defaultPersona"].firstMatch
        reveal(persona, app: app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@ OR CAST(value, 'NSString') == %@", "More ways to add", "More ways to add")).firstMatch.exists, app.debugDescription)
        capture("add-guide", app: app)
        press(persona)
        let choice = app.descendants(matching: .any)["Research Browser"].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 10), app.debugDescription)
        capture("persona-picker", app: app)
        press(choice)
        let safari = app.buttons["Safari"]
        reveal(safari, app: app)
        press(safari)
        #if os(macOS)
        let setup = app.sheets.containing(NSPredicate(format: "CAST(value, 'NSString') == %@", "Enable ArchiveBox in Safari")).firstMatch
        #else
        let setup = app.alerts["Enable ArchiveBox in Safari"]
        #endif
        XCTAssertTrue(setup.waitForExistence(timeout: 5), app.debugDescription)
        capture("safari-setup", app: app)
        press(setup.buttons["Cancel"])

        #if os(macOS)
        openScreen("settings", app: app)
        let local = app.radioButtons["This Mac"]
        XCTAssertTrue(local.waitForExistence(timeout: 5), app.debugDescription)
        press(local)
        XCTAssertTrue(app.buttons["Download Helper App…"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["configuredBaseURL"].exists)
        XCTAssertFalse(app.secureTextFields["apiKey"].exists)
        XCTAssertFalse(app.buttons["network.discover"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.server.")).firstMatch.exists)
        capture("connection-local", app: app)
        press(app.radioButtons["Another device"])
        press(app.menuBars.menuBarItems["ArchiveBox"])
        press(app.menuItems["About ArchiveBox"])
        let credits = NSPredicate(format: "label CONTAINS %@ OR CAST(value, 'NSString') CONTAINS %@",
            "Save URLs from your apps and browsers to ArchiveBox", "Save URLs from your apps and browsers to ArchiveBox")
        let about = app.dialogs.containing(credits).firstMatch
        XCTAssertTrue(about.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(about.descendants(matching: .any).matching(credits).firstMatch.exists, app.debugDescription)
        let aboutAttachment = XCTAttachment(screenshot: about.screenshot())
        aboutAttachment.name = "about"
        aboutAttachment.lifetime = .keepAlways
        add(aboutAttachment)
        press(about.buttons[XCUIIdentifierCloseWindow])
        captureMacShareScreens(app: app)
        #else
        captureShareScreens()
        #endif
    }

    #if os(macOS)
    /// Exercise Safari's standard Share menu with the connection configured above.
    private func captureMacShareScreens(app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        let safari = XCUIApplication(bundleIdentifier: "com.apple.Safari")
        safari.launch()
        safari.typeKey("l", modifierFlags: .command)
        safari.typeText("https://example.com/?native-gallery-share=\(UUID().uuidString)\n")
        assertPage("Example Domain", app: safari)
        let share = safari.buttons["Share"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), safari.debugDescription)
        press(share)
        let picker = share.popovers.firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), safari.debugDescription)
        // Safari first presents a spinner while its remote sharing service loads.
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: picker.activityIndicators.firstMatch)
        waitForExpectations(timeout: 10)
        let sharePickerDescription = safari.debugDescription
        let sharePickerHierarchy = XCTAttachment(string: sharePickerDescription)
        sharePickerHierarchy.name = "share-picker-hierarchy"
        sharePickerHierarchy.lifetime = .keepAlways
        add(sharePickerHierarchy)
        print(sharePickerDescription)
        let shareSheet = XCUIApplication(url: URL(fileURLWithPath:
            "/System/Library/PrivateFrameworks/ShareKit.framework/Versions/A/PlugIns/ShareSheetUI.appex"))
        guard shareSheet.wait(for: .runningBackground, timeout: 5) else {
            XCTFail("Safari's sharing service did not start.\n\(safari.debugDescription)")
            return
        }
        let shareSheetDescription = shareSheet.debugDescription
        let shareSheetHierarchy = XCTAttachment(string: shareSheetDescription)
        shareSheetHierarchy.name = "share-service-hierarchy"
        shareSheetHierarchy.lifetime = .keepAlways
        add(shareSheetHierarchy)
        print(shareSheetDescription)
        let sharePickerScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sharePickerScreenshot.name = "share-picker-diagnostic"
        sharePickerScreenshot.lifetime = .keepAlways
        add(sharePickerScreenshot)
        // The remote sharing service exposes its controls in Safari's popover.
        capture("share-picker", app: safari)
        let extensionItem = picker.buttons["ArchiveBox"]
        if !extensionItem.exists {
            press(picker.buttons["Edit Extensions…"])
            let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")
            XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10), safari.debugDescription)
            let description = settings.debugDescription
            let hierarchy = XCTAttachment(string: description)
            hierarchy.name = "share-extension-settings-hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            print(description)
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "share-extension-settings-diagnostic"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTFail("ArchiveBox is absent from Safari's Share picker; inspect the actual extension settings UI.")
            return
        }
        XCTAssertTrue(extensionItem.waitForExistence(timeout: 5), safari.debugDescription)
        press(extensionItem)
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30),
            "Safari:\n\(safari.debugDescription)\nShareSheetUI:\n\(shareSheet.debugDescription)")
        capture("share-accepted", app: safari)
        let tags = safari.textFields["shareTagInput"]
        press(tags)
        tags.typeText("read later, research\n")
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        XCTAssertTrue(safari.buttons["Remove tag research"].exists, safari.debugDescription)
        capture("share-tags", app: safari)
        press(safari.buttons["Remove from server"])
        XCTAssertTrue(safari.buttons["Keep it"].waitForExistence(timeout: 5), safari.debugDescription)
        capture("share-removal-confirmation", app: safari)
        let confirmation = safari.popovers.buttons["Remove from server"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), safari.debugDescription)
        press(confirmation)
        XCTAssertTrue(safari.staticTexts["Removed from server"].waitForExistence(timeout: 15), safari.debugDescription)
        capture("share-removed", app: safari)
        press(safari.buttons["Done"])
    }
    #endif

    /// The local-network prompt belongs to the system, not app.alerts. XCTest's
    /// default monitor does not recognize the macOS 27 "Allow … to find" wording.
    private func approvePermission(_ alert: XCUIElement) -> Bool {
        // debugDescription truncates AXValue, including the permission's name.
        let text = alert.staticTexts.allElementsBoundByIndex.map {
            $0.label + " " + ($0.value as? String ?? "")
        }.joined(separator: " ").lowercased()
        guard text.contains("archivebox"),
              text.contains("local network") || text.contains("notifications") else { return false }
        let allow = alert.buttons["Allow"]
        guard allow.exists else { return false }
        #if os(macOS)
        allow.click()
        #else
        allow.tap()
        #endif
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: alert)
        waitForExpectations(timeout: 5)
        return true
    }

    private func resolveSystemPermissions() {
        #if os(macOS)
        let system = XCUIApplication(bundleIdentifier: "com.apple.UserNotificationCenter")
        // On a fresh runner the system process starts only when a prompt appears.
        guard system.state != .notRunning else { return }
        for dialog in system.dialogs.allElementsBoundByIndex {
            _ = approvePermission(dialog)
        }
        // Fail instead of publishing an overlay, including an unfamiliar prompt.
        XCTAssertFalse(system.dialogs.firstMatch.exists, system.debugDescription)
        #endif
    }

    private func press(_ element: XCUIElement) {
        resolveSystemPermissions()
        #if os(iOS)
        if !element.isHittable { declinePasswordPrompt() }
        #endif
        XCTAssertTrue(element.isHittable, element.debugDescription)
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    private func replace(_ field: XCUIElement, with value: String) {
        scrollTo(field, app: application)
        let current = field.value as? String
        let isEmpty = current == "" || (field.placeholderValue != nil && current == field.placeholderValue)
        press(field)
        if !isEmpty {
            field.typeKey("a", modifierFlags: .command)
            field.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        }
        field.typeText(value)
    }

    private func waitForConnectionFormReady(_ app: XCUIApplication) {
        // Enter the API key before waiting for an authenticated connection.
        // Without the key, the connection screen correctly shows the server as
        // disconnected even when its OpenAPI endpoint is reachable.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.secureTextFields["apiKey"].exists
                && !app.keyboards.firstMatch.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed, app.debugDescription)
    }

    private func enterAPIKey(_ token: String, after serverField: XCUIElement, in app: XCUIApplication) {
        #if os(macOS)
        // The URL field remains focused after editing. Navigate as a keyboard
        // user: macOS 27 can expose the visible SecureField to AX yet report
        // its enclosing SwiftUI ScrollView as the hit target for every point.
        serverField.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: [])
        app.typeText(token)
        #else
        replace(app.secureTextFields["apiKey"], with: token)
        #endif
    }

    private func embeddedBack(_ app: XCUIApplication) -> XCUIElement {
        let webBack = app.webViews.links["Back"].firstMatch
        return webBack.exists ? webBack : app.buttons["navigation.sidebar"]
    }

    private func showSidebar(_ app: XCUIApplication) {
        #if os(iOS)
        declinePasswordPrompt()
        let sidebar = app.collectionViews["sidebar"]
        let hideSidebar = app.buttons["Hide Sidebar"]
        // The iPad list can extend under its navigation bar while its rows remain usable.
        let sidebarVisible = { (sidebar.exists && sidebar.isHittable) || (hideSidebar.exists && hideSidebar.isHittable) }
        if !sidebarVisible() {
            let leavingConnectionSettings = app.secureTextFields["apiKey"].exists
            let embedded = embeddedBack(app)
            // The Add guide scrolls the web header offscreen. Return through
            // that same native scroll area before pressing its Back link.
            let addContent = app.scrollViews["add.content"]
            for _ in 0..<8 where addContent.exists && !addContent.frame.contains(embedded.frame) { addContent.swipeDown() }
            let back = embedded.exists ? embedded : app.navigationBars.buttons.firstMatch
            XCTAssertTrue(back.exists, app.debugDescription)
            press(back)
            // Passwords starts presenting when the credentials view leaves
            // the hierarchy. On a freshly booted phone this can happen after
            // Back returns. First observe the destination, then check the sheet
            // in its own process before requiring unobstructed controls.
            XCTAssertTrue(sidebar.waitForExistence(timeout: 5), app.debugDescription)
            declinePasswordPrompt(waitForPresentation: leavingConnectionSettings)
            XCTAssertTrue(sidebarVisible(), app.debugDescription)
        }
        #endif
    }

    private func openScreen(_ id: String, app: XCUIApplication) {
        showSidebar(app)
        let item = app.buttons["sidebar." + id]
        #if os(macOS)
        if id == "openActivity" || id == "add" {
            // The Mac activity summary and Add button sit outside the list.
            press(item)
            return
        }
        let list = app.outlines["sidebar"]
        // AppKit reports a row as hittable with one pixel visible. Clicking
        // its center in that position opens the fixed activity card instead.
        func visible() -> Bool {
            guard item.isHittable else { return false }
            let row = item.frame, viewport = list.frame
            return row.minY >= viewport.minY && row.maxY <= viewport.maxY
        }
        for _ in 0..<6 {
            if visible() { break }
            list.scroll(byDeltaX: 0, deltaY: 450)
        }
        for _ in 0..<10 {
            if visible() { break }
            list.scroll(byDeltaX: 0, deltaY: -450)
        }
        XCTAssertTrue(visible(), "Sidebar item is outside the visible list: \(item.debugDescription)")
        #else
        let surface = app.collectionViews["sidebar"]
        // The persistent sidebar puts Search in the header on web pages.
        // On phones Search and Add are pinned below the list instead.
        let tabletTitle = app.staticTexts["sidebar.title"]
        let tabletSearch = app.textFields["sidebar.search"]
        let persistent = tabletTitle.exists || tabletSearch.exists
        let header = tabletTitle.exists ? tabletTitle : persistent ? tabletSearch : app.staticTexts["ArchiveBox"].firstMatch
        let visibleTop = header.frame.maxY
        let visibleBottom = app.buttons[persistent ? "sidebar.openActivity" : "sidebar.add"].frame.minY
        let visible = {
            // Passwords can present after returning from Settings. Scrolling
            // cannot uncover the list while that system sheet intercepts input.
            self.declinePasswordPrompt()
            guard item.exists, item.isHittable else { return false }
            // Add and activity can be pinned outside the scrollable menu rows.
            if id == "openActivity" || (id == "add" && !persistent) { return true }
            let frame = item.frame
            return frame.minY >= visibleTop && frame.maxY <= visibleBottom
        }
        // Scroll the actual sidebar surface in both compact and regular split views.
        if id != "add" || persistent {
            for _ in 0..<6 {
                if visible() { break }
                surface.swipeDown()
            }
            for _ in 0..<10 {
                if visible() { break }
                surface.swipeUp()
            }
        }
        XCTAssertTrue(visible(), "Sidebar item is outside the visible list: \(item.debugDescription)")
        #endif
        XCTAssertTrue(item.isEnabled, app.debugDescription)
        #if os(iOS)
        // The section header's accessibility frame spans the row; its clickable label does not.
        let tapTarget = id == "admin" ? item.staticTexts["Admin"] : item
        press(tapTarget)
        // The Passwords sheet can arrive while XCTest synthesizes this tap. If it
        // intercepted navigation, dismiss it and finish the same user action.
        if savePasswordPromptIsVisible(in: app) {
            declinePasswordPrompt()
            if surface.isHittable {
                XCTAssertTrue(visible(), "Password sheet interrupted sidebar navigation: \(item.debugDescription)")
                press(tapTarget)
            }
        }
        #else
        press(item)
        #endif
    }

    private func reveal(_ element: XCUIElement, app: XCUIApplication) {
        for _ in 0..<10 {
            if element.isHittable { break }
            // Scroll visible native guide content, outside the embedded web
            // page. Selecting its text survives window and device size changes.
            // AppKit exposes this container as Group, UIKit as OtherElement.
            let guide = app.descendants(matching: .any)["add.guide"].firstMatch
            let anchor = guide.staticTexts.allElementsBoundByIndex.first { $0.isHittable }
            XCTAssertNotNil(anchor, "Missing visible Add guide content: \(app.debugDescription)")
            #if os(macOS)
            anchor?.scroll(byDeltaX: 0, deltaY: -250)
            #else
            // The web Back link scrolls away with the form. Start in the native
            // guide and drag toward a visible point instead of targeting it.
            let visibleGuide = guide.frame.intersection(app.frame.insetBy(dx: 0, dy: 80))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: visibleGuide.midX, dy: visibleGuide.maxY - 10))
            let destination = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            start.press(forDuration: 0.05, thenDragTo: destination)
            #endif
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }

    private func assertPage(_ marker: String, app: XCUIApplication, type: XCUIElement.ElementType = .any, screen: String? = nil,
                            restorePageTop: Bool = false) {
        resolveSystemPermissions()
        // Buttons expose labels while macOS text exposes AXValue. Select a
        // visible matching element, not an offscreen accessibility group.
        let predicate = NSPredicate(format: "label CONTAINS[c] %@ OR CAST(value, 'NSString') CONTAINS[c] %@", marker, marker)
        #if os(iOS)
        // "CRAWLS" also appears in the Snapshots progress summary. While the
        // old page remains visible during navigation, matching its text can
        // fulfill the wait and then disappear when the new page commits.
        // Require the requested cached page before checking its real content.
        let pages = screen.map { screen in
            app.webViews.matching(NSPredicate(format: "identifier BEGINSWITH %@", "server-page.\(screen)-"))
        } ?? app.webViews
        #else
        // AppKit's remote web content did not expose the native WKWebView ID
        // in real CI, even with the page visibly rendered. Preserve its
        // existing content query rather than altering the accessibility tree.
        // The original URL also appears on the grid. Wait for WebKit to
        // expose the replay before testing the link or scrolling the article.
        let pages = screen == "snapshot-detail"
            ? app.webViews.containing(.button, identifier: "Toggle saved outputs")
            : app.webViews
        #endif
        let content = pages.descendants(matching: type).matching(predicate)
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        let rendered = NSPredicate { _, _ in
            #if os(iOS)
            // Observe the system prompt here; XCTest UI actions must run outside
            // the expectation's predicate evaluation.
            return self.savePasswordPromptIsVisible(in: app) || content.firstMatch.exists
            #else
            return content.firstMatch.exists
            #endif
        }
        expectation(for: rendered, evaluatedWith: app)
        waitForExpectations(timeout: 30)
        #if os(iOS)
        if savePasswordPromptIsVisible(in: app) {
            declinePasswordPrompt(dismissalTimeout: min(5, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
        }
        #endif
        if !content.firstMatch.exists {
            expectation(for: NSPredicate { _, _ in content.firstMatch.exists }, evaluatedWith: app)
            waitForExpectations(timeout: max(0, deadline - ProcessInfo.processInfo.systemUptime))
        }
        XCTAssertTrue(content.firstMatch.exists, "Expected rendered page: \(marker)\n\(app.debugDescription)")
        #if os(iOS)
        declinePasswordPrompt()
        if restorePageTop {
            let web = pages.firstMatch
            // Visiting Add again reuses the WebKit scroll position from the form capture.
            for _ in 0..<8 {
                let headings = content.allElementsBoundByIndex
                if headings.contains(where: \.isHittable) { break }
                guard web.isHittable, headings.contains(where: { $0.frame.maxY <= web.frame.minY }) else { break }
                web.swipeDown()
            }
        }
        #else
        // The snapshot grid can sit below the live progress panel. Scroll the
        // page a user would scroll before requiring its existing row to be visible.
        for _ in 0..<8 {
            if content.allElementsBoundByIndex.contains(where: { $0.isHittable }) { break }
            app.webViews.firstMatch.scroll(byDeltaX: 0, deltaY: -280)
        }
        #endif
        expectation(for: NSPredicate { _, _ in
            content.allElementsBoundByIndex.contains { $0.isHittable }
        }, evaluatedWith: app)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.webViews.secureTextFields.firstMatch.exists, "Unexpected login page")
        // AX can expose hittable content before WebKit finishes painting it.
        // Keep this guard until a replacement is verified against actual captures;
        // the accessibility waits above alone do not cover that rendering gap.
        Thread.sleep(forTimeInterval: 10)
    }

    #if os(iOS)
    private var passwordService: XCUIApplication {
        XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
    }

    private func savePasswordPromptIsVisible(in app: XCUIApplication) -> Bool {
        let service = passwordService
        guard service.state != .notRunning, service.buttons["Not Now"].exists else { return false }
        // The system sheet can cover ArchiveBox without projecting its title
        // into ArchiveBox's AX tree. Look in the process that owns the buttons.
        if service.staticTexts["Save Password?"].exists { return true }
        // Older layouts can expose the title in the foreground app instead.
        return app.state == .runningForeground && app.staticTexts["Save Password?"].exists
    }

    private func declinePasswordPrompt(dismissalTimeout: TimeInterval = 5, waitForPresentation: Bool = false) {
        let app = application
        let visible = { self.savePasswordPromptIsVisible(in: app) }
        if waitForPresentation {
            let appeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in visible() }, object: nil)
            _ = XCTWaiter.wait(for: [appeared], timeout: dismissalTimeout)
        }
        guard visible() else { return }
        let notNow = passwordService.buttons["Not Now"]
        // The remote sheet enters AX before its presentation finishes.
        // Wait on its button before tapping: iOS drops touches during that
        // transition (UIKit logs ignoreInteractionEvents=1).
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: notNow)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: dismissalTimeout), .completed)
        guard visible() else { return }
        notNow.tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !visible() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: dismissalTimeout), .completed,
                       "The disposable API key must not be saved to Passwords")
    }
    #endif

    private func capture(_ name: String, app: XCUIApplication) {
        resolveSystemPermissions()
        #if os(iOS)
        declinePasswordPrompt()
        #endif
        #if os(macOS)
        XCTAssertEqual(app.state, .runningForeground, "Cannot capture \(name): another app covers the target window")
        guard let png = captureMacWindow(name) else { return }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        #else
        // A full-page WKWebView can make XCUIApplication's accessibility
        // snapshot time out even though the simulator has rendered the screen.
        // Capture the visible device display directly for reliable gallery
        // images, as the share-flow captures already do below.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        #endif
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    #if os(macOS)
    private func captureMacWindow(_ name: String) -> Data? {
        let environment = ProcessInfo.processInfo.environment
        if let address = environment["ARCHIVEBOX_MAC_CAPTURE_URL"] {
            // Xcode's runner has outbound network access but no permission to
            // write in the separate shell's directory. Only call its loopback broker.
            guard let url = URL(string: address), url.scheme == "http", url.host == "127.0.0.1",
                  url.port != nil, url.path == "/capture",
                  let token = environment["ARCHIVEBOX_MAC_CAPTURE_TOKEN"], !token.isEmpty else {
                XCTFail("Invalid native window capture broker configuration")
                return nil
            }
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let done = DispatchSemaphore(value: 0)
            let result = Mutex<(Data?, Int, String?)>((nil, 0, nil))
            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                result.withLock { $0 = (data, (response as? HTTPURLResponse)?.statusCode ?? 0, error?.localizedDescription) }
                done.signal()
            }
            task.resume()
            guard done.wait(timeout: .now() + 30) == .success else {
                task.cancel()
                XCTFail("The runner did not finish capturing \(name)")
                return nil
            }
            let (bytes, status, error) = result.withLock { $0 }
            guard status == 200, let png = bytes else {
                let detail = bytes.flatMap { String(data: $0, encoding: .utf8) } ?? error ?? "HTTP \(status)"
                XCTFail("Native window capture failed for \(name): \(detail)")
                return nil
            }
            return png
        }

        // Direct invocations keep using the same ScreenCaptureKit renderer
        // with the local host's existing permission. Neither path flattens alpha.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        guard let executable = environment["ARCHIVEBOX_MAC_CAPTURE"], !executable.isEmpty else {
            XCTFail("Native window capture executable is missing")
            return nil
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [output.path]
        do { try process.run() } catch { XCTFail("Window capture failed: \(error)"); return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            XCTFail("Native window capture failed (\(process.terminationStatus))")
            return nil
        }
        return readNativePNG(output, name: name)
    }

    private func readNativePNG(_ output: URL, name: String) -> Data? {
        guard let png = try? Data(contentsOf: output) else {
            XCTFail("Missing original window PNG for \(name)")
            return nil
        }
        return png
    }
    #endif

    #if os(iOS)
    private func captureSafariExtension(app: XCUIApplication) {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        app.activate()
        openScreen("add", app: app)
        // Wait for the form before scrolling its native guide; the loading
        // cover otherwise intercepts gestures intended for the Safari link.
        assertPage("Add URLs to Your Archive", app: app, screen: "add", restorePageTop: true)
        let safari = app.buttons["Safari"]
        reveal(safari, app: app)
        XCTAssertTrue(safari.isHittable, app.debugDescription)
        press(safari)
        let instructions = app.alerts["Enable ArchiveBox in Safari"]
        XCTAssertTrue(instructions.waitForExistence(timeout: 5), app.debugDescription)
        instructions.buttons["OK"].tap()
        if !settings.navigationBars["ArchiveBox"].waitForExistence(timeout: 5) {
            let apps = settings.buttons["Apps"]
            for _ in 0..<12 where !apps.isHittable { settings.swipeUp() }
            XCTAssertTrue(apps.isHittable, settings.debugDescription)
            apps.tap()
            let safariSettings = settings.buttons["Safari"]
            for _ in 0..<30 where !safariSettings.isHittable { settings.swipeUp() }
            XCTAssertTrue(safariSettings.isHittable, settings.debugDescription)
            safariSettings.tap()
            let extensions = settings.cells["WEB_EXTENSIONS"]
            for _ in 0..<20 where !extensions.isHittable {
                if extensions.frame.minY < 116 { settings.swipeDown(velocity: .slow) }
                else { settings.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(extensions.isHittable, settings.debugDescription)
            extensions.tap()
            let archiveBox = settings.cells["io.archivebox.ArchiveBox.Safari"]
            XCTAssertTrue(archiveBox.waitForExistence(timeout: 5), settings.debugDescription)
            archiveBox.tap()
        }
        XCTAssertTrue(settings.navigationBars["ArchiveBox"].waitForExistence(timeout: 5), settings.debugDescription)
        let enabled = settings.switches.firstMatch
        XCTAssertTrue(enabled.exists, settings.debugDescription)
        if (enabled.value as? String) != "1" { press(enabled.switches.firstMatch) }
        XCTAssertEqual(enabled.value as? String, "1", settings.debugDescription)
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        // This capture exercises the extension, not Safari's address editor.
        // Let iOS open the same real page before interacting with the native menu.
        browser.open(URL(string: "https://en.wikipedia.org/wiki/Web_archiving")!)
        assertPage("Web archiving", app: browser)
        press(browser.buttons["Page Menu"])
        // Safari exposes extension actions as either buttons or menu cells.
        let action = browser.buttons["ArchiveBox"].firstMatch
        let extensionButton = action.exists ? action : browser.cells["ArchiveBox"].firstMatch
        XCTAssertTrue(extensionButton.waitForExistence(timeout: 10), browser.debugDescription)
        press(extensionButton)
        // Safari 26 exposes the one-day action by label alone. Query it
        // again after Sync because host access is a separate permission.
        let allow = browser.buttons.matching(NSPredicate(
            format: "identifier == 'AllowForOneDayButton' OR label == 'Allow for One Day'")).firstMatch
        if allow.waitForExistence(timeout: 3) { press(allow) }
        // Opening the current popup saves the actual page. Do not publish an
        // empty extension host or a success state from a previous navigation.
        XCTAssertTrue(browser.staticTexts["Saved"].waitForExistence(timeout: 30), browser.debugDescription)
        XCTAssertTrue(browser.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Web archiving")).firstMatch.exists, browser.debugDescription)
        // Saving locally precedes permission to contact the ArchiveBox host.
        // Complete that real permission flow before capturing server success.
        let remoteCopy = browser.buttons["View archived copy on server"]
        if !remoteCopy.exists {
            let sync = browser.buttons["↑"]
            XCTAssertTrue(sync.waitForExistence(timeout: 10), browser.debugDescription)
            XCTAssertTrue(sync.isEnabled, browser.debugDescription)
            press(sync)
            if allow.waitForExistence(timeout: 3) { press(allow) }
            XCTAssertTrue(remoteCopy.waitForExistence(timeout: 30), browser.debugDescription)
            // Reopen the popup so its initial persona lookup uses the newly
            // granted host permission as it would on the next normal visit.
            press(browser.buttons["Done"])
            press(browser.buttons["Page Menu"])
            press(extensionButton)
        }
        XCTAssertTrue(remoteCopy.waitForExistence(timeout: 30), browser.debugDescription)
        XCTAssertFalse(browser.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Unable to load personas")).firstMatch.exists)
        capture("safari-extension", app: browser)
    }

    private func dismissSafariTip(_ safari: XCUIApplication) {
        // On first launch Safari points a tip at More. The button is
        // already in the accessibility tree but the tip intercepts taps.
        let closeTip = safari.buttons.matching(NSPredicate(
            format: "identifier == 'xmark.circle.fill' AND label == 'Close'")).firstMatch
        if closeTip.exists {
            press(closeTip)
            XCTAssertTrue(closeTip.waitForNonExistence(timeout: 5))
        }
    }

    private func captureShareScreens() {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        // Safari restores focus to the login form on iOS 26. The keyboard
        // collapses Address to a label until we navigate to the article.
        safari.open(URL(string: "https://en.wikipedia.org/wiki/Web_archiving")!)
        let address = safari.textFields["Address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10), safari.debugDescription)
        assertPage("Web archiving", app: safari)
        // Website share buttons also appear under Safari. Target Safari's native
        // toolbar/menu so Wikipedia's own Share dialog cannot intercept the flow.
        let share = safari.toolbars.buttons["Share"].firstMatch
        if !share.exists {
            dismissSafariTip(safari)
            press(safari.buttons["MoreMenuButton"])
        }
        let nativeShare = share.exists ? share : safari.buttons["ShareButton"]
        XCTAssertTrue(nativeShare.waitForExistence(timeout: 15), safari.debugDescription)
        press(nativeShare)
        let more = safari.cells["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), safari.debugDescription)
        press(more)
        let archiveBox = safari.tables.staticTexts["ArchiveBox"]
        XCTAssertTrue(archiveBox.waitForExistence(timeout: 5), safari.debugDescription)
        press(archiveBox)
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30), safari.debugDescription)
        capture("share-accepted", app: safari)
        let tags = safari.textFields["shareTagInput"]
        press(tags)
        tags.typeText("read later, research\n")
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        XCTAssertTrue(safari.buttons["Remove tag research"].exists, safari.debugDescription)
        capture("share-tags", app: safari)
        press(safari.buttons["Remove from server"])
        XCTAssertTrue(safari.buttons["Keep it"].waitForExistence(timeout: 5), safari.debugDescription)
        capture("share-removal-confirmation", app: safari)
        let confirmation = UIDevice.current.userInterfaceIdiom == .pad
            ? safari.popovers.buttons["Remove from server"]
            : safari.sheets.buttons["Remove from server"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), safari.debugDescription)
        press(confirmation)
        XCTAssertTrue(safari.staticTexts["Removed from server"].waitForExistence(timeout: 15), safari.debugDescription)
        capture("share-removed", app: safari)
        press(safari.buttons["Done"])
    }
    #endif
}
