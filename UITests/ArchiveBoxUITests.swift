import XCTest
import UIKit

// Run on a fresh, disposable simulator. All preferences are changed through UI.
@MainActor
final class LocalServerUITests: XCTestCase {
    @available(iOS 27, *)
    func testLocalServer() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["setup.choose"].waitForExistence(timeout: 10))
        app.buttons["setup.choose"].tap()
        XCTAssertTrue(app.buttons["setup.local"].waitForExistence(timeout: 5))
        app.buttons["setup.local"].tap()
        let password = app.secureTextFields["localPassword"]
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        password.tap()
        password.typeText(UUID().uuidString)
        let start = ContinuousClock.now
        app.buttons["startLocalServer"].tap()
        XCTAssertTrue(app.progressIndicators["localServerProgress"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 420), app.debugDescription)
        print("ArchiveBox local setup through API verification took \(start.duration(to: .now))")
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if prompt.waitForExistence(timeout: 3), prompt.label.contains("Notifications") {
            prompt.buttons.firstMatch.tap()
        }
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'history.server.'"))
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(saved.firstMatch.label.hasPrefix("Localhost · http://127.0.0.1:"))
        let save = app.buttons["saveConnection"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Local server"; screenshot.lifetime = .keepAlways; add(screenshot)
        // API verification alone cannot detect a restored Django instance
        // advertising the wrong port to the authenticated web view.
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["sidebar.add"].waitForExistence(timeout: 5))
        app.buttons["sidebar.add"].tap()
        XCTAssertTrue(app.webViews.textViews.firstMatch.waitForExistence(timeout: 60), app.debugDescription)
        app.terminate()
        let restart = ContinuousClock.now
        app.launch()
        let connected = app.buttons.matching(NSPredicate(format: "identifier == 'sidebar.openActivity' AND label CONTAINS 'Connected'")).firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 180), app.debugDescription)
        print("ArchiveBox local restart through Connected took \(restart.duration(to: .now))")

        // A regular iPad keeps the web view open while the same search draft
        // moves between the two columns. Exercise this on the restored server.
        if UIDevice.current.userInterfaceIdiom == .pad {
            let search = app.textFields["sidebar.search"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            XCTAssertLessThan(search.frame.maxY, app.buttons["sidebar.add"].frame.minY)
            let sidebarWidth = app.buttons["sidebar.snapshots"].frame.width
            app.buttons["sidebar.importers"].tap()
            let back = app.buttons["Back"].firstMatch
            XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            back.tap()
            XCTAssertTrue(app.buttons["sidebar.snapshots"].isSelected)
            XCTAssertTrue(app.buttons["Forward"].firstMatch.isEnabled)
            app.buttons["Hide Sidebar"].tap()
            let show = app.buttons["Show Sidebar"]
            XCTAssertTrue(show.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(search.frame.width, sidebarWidth)
            search.tap()
            search.typeText("NASA")
            show.tap()
            XCTAssertTrue(app.buttons["Hide Sidebar"].waitForExistence(timeout: 5))
            XCTAssertEqual(search.value as? String, "NASA")
            XCTAssertLessThan(search.frame.width, sidebarWidth)
        }
    }
}

@MainActor
final class FirstRunUITests: XCTestCase {
    func testIntroductionChoicesAndPersistentSkip() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Keep the web that matters to you."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["serverURL"].exists)
        capture("Welcome", app: app)
        app.buttons["setup.choose"].tap()
        XCTAssertTrue(app.staticTexts["Where do you want to save pages?"].waitForExistence(timeout: 5))
        // Keep the platform choices parallel even on narrow phones. A list of
        // stacked buttons can still pass every navigation assertion below.
        XCTAssertTrue(app.buttons["setup.remote"].label.contains("Recommended"))
        let remote = app.buttons["setup.remote"].frame
        if #available(iOS 27, *) {
            XCTAssertTrue(app.buttons["setup.local"].label.contains("BETA"))
            let local = app.buttons["setup.local"].frame
            XCTAssertLessThan(local.maxX, remote.minX)
            XCTAssertEqual(local.midY, remote.midY, accuracy: 1)
            XCTAssertEqual(local.width, remote.width, accuracy: 1)
        }
        var previousBottom = remote.maxY
        for row in [["ios", "android"], ["mac", "windows"], ["python", "docker"]] {
            let cards = row.map { app.buttons["setup.\($0)"].frame }
            XCTAssertGreaterThan(cards[0].minY, previousBottom)
            XCTAssertGreaterThan(remote.height, cards[0].height)
            for (left, right) in zip(cards, cards.dropFirst()) {
                XCTAssertLessThan(left.maxX, right.minX)
                XCTAssertEqual(left.midY, right.midY, accuracy: 1)
                XCTAssertEqual(left.width, right.width, accuracy: 1)
            }
            previousBottom = cards[0].maxY
        }
        capture("Server choices", app: app)
        let routeHeadings = [
            "mac": "Keep your archive on a Mac",
            "ios": "ArchiveBox for iOS",
            "android": "ArchiveBox for Android",
            "windows": "Keep your archive on Windows",
            "docker": "Install with Docker Compose",
            "python": "Install the Python package",
        ]
        for route in ["ios", "android", "mac", "windows", "docker", "python"] {
            let choice = app.buttons["setup.\(route)"]
            let content = app.scrollViews["setup.content"]
            // At accessibility sizes a card can be taller than the viewport.
            // Bring its tap point into view, clear of the navigation and footer.
            for _ in 0..<5 {
                let center = CGPoint(x: choice.frame.midX, y: choice.frame.midY)
                if content.frame.contains(center) && center.y > app.navigationBars.firstMatch.frame.maxY { break }
                if center.y > content.frame.maxY { content.swipeUp() }
                else { content.swipeDown() }
            }
            XCTAssertTrue(choice.isHittable, app.debugDescription)
            choice.tap()
            XCTAssertTrue(app.staticTexts[routeHeadings[route]!].waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(app.buttons["setup.connect"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.textFields["serverURL"].exists)
            capture("Setup \(route)", app: app)
            app.buttons["setup.back"].tap()
            XCTAssertTrue(app.staticTexts["Where do you want to save pages?"].waitForExistence(timeout: 5), app.debugDescription)
        }
        app.buttons["setup.remote"].tap()
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["apiKey"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Keep the web that matters to you."].exists)
        let guide = app.buttons["setup.reopen"]
        for _ in 0..<5 where !guide.isHittable { app.swipeUp() }
        guide.tap()
        XCTAssertTrue(app.staticTexts["Keep the web that matters to you."].waitForExistence(timeout: 5))
        app.buttons["setup.skip"].tap()
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 5))
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
    }
}

/// Run against a real, disposable ArchiveBox 0.9+ server. No intercepted requests or seeded app state.
@MainActor
final class ArchiveBoxUITests: XCTestCase {
    func testSidebarSearchKeepsSelectedTag() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let server = try XCTUnwrap(environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(environment["ARCHIVEBOX_TEST_TOKEN"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: server + "/api/v1/core/snapshots?limit=50")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let snapshots = try XCTUnwrap(page["items"] as? [[String: Any]])
        let tag = try XCTUnwrap(snapshots.compactMap { ($0["tags"] as? [String])?.first }.first)
        let outside = try XCTUnwrap(snapshots.first { !(($0["tags"] as? [String]) ?? []).contains(tag) })
        let outsideURL = try XCTUnwrap(outside["url"] as? String)
        let app = XCUIApplication()
        connectForSearch(app, server: server, token: token)
        openScreen("Snapshots", app: app)
        let tagLink = app.webViews.links[tag].firstMatch
        XCTAssertTrue(tagLink.waitForExistence(timeout: 20), app.debugDescription)
        tagLink.tap()
        // The grid link opens a tag-filtered list inside the Snapshots webview.
        // Search from the native sidebar must resume that same page and form.
        XCTAssertTrue(app.webViews.buttons["Switch to grid view"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        embeddedBack(app).tap()
        app.buttons["sidebar.search"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        submitSearch("meta:" + quoted(outsideURL), app: app)
        XCTAssertTrue(app.webViews.staticTexts["No snapshots here yet"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
    }

    func testServerSearchAndSnapshotDeepLinks() async throws {
        continueAfterFailure = false
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        var request = URLRequest(url: URL(string: server + "/api/v1/core/snapshots?limit=1")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let record = try XCTUnwrap((json["items"] as? [[String: Any]])?.first)
        let id = try XCTUnwrap(record["id"] as? String)
        let original = try XCTUnwrap(record["url"] as? String)

        let app = XCUIApplication()
        connectForSearch(app, server: server, token: token)
        var search = URLComponents(string: "archivebox://search")!
        search.queryItems = [URLQueryItem(name: "q", value: "meta:" + quoted(original))]
        app.open(search.url!)
        let url = try XCTUnwrap(URL(string: original))
        let fallback = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? url.host() : url.lastPathComponent.removingPercentEncoding
        let result = app.webViews.links.matching(NSPredicate(format: "label IN %@", [record["title"] as? String, fallback].compactMap { $0 })).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 20), app.debugDescription)
        attach("Server archive search", app: app)
        // Archive links use WebKit’s native link menu and system share sheet.
        result.press(forDuration: 1)
        let share = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Share")).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 10), app.debugDescription)
        share.tap()
        let copy = app.cells["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10), app.debugDescription)
        attach("Share archived snapshot link", app: app)
        copy.tap()
        result.tap()
        let sourceLink = app.webViews.links.matching(NSPredicate(format: "label CONTAINS %@", original)).firstMatch
        XCTAssertTrue(sourceLink.waitForExistence(timeout: 20), app.debugDescription)
        assertBackPlacement(app)
        attach("Snapshot replay with one server-owned header", app: app)
        embeddedBack(app).tap()
        XCTAssertTrue(app.buttons["sidebar.snapshots"].isHittable)

        search.queryItems = [URLQueryItem(name: "q", value: "title:archivebox-no-match-" + UUID().uuidString)]
        app.open(search.url!)
        XCTAssertTrue(app.webViews.staticTexts["No snapshots here yet"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        var link = URLComponents(string: "archivebox://snapshot")!
        link.queryItems = [URLQueryItem(name: "server", value: "https://different.example"), URLQueryItem(name: "id", value: id)]
        app.open(link.url!)
        XCTAssertTrue(app.alerts["Couldn’t open archived page"].waitForExistence(timeout: 10))
        app.alerts.buttons["OK"].tap()
        link.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "id", value: id)]
        app.terminate()
        app.open(link.url!)
        XCTAssertTrue(sourceLink.waitForExistence(timeout: 20), app.debugDescription)
        attach("Cold launch archived page", app: app)
    }

    // Safari's compact toolbar puts the native Share action under More.
    // Use the Apps list to avoid matching a website's own share button.
    private func shareFromSafari(_ url: URL) -> XCUIApplication {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.open(url)
        if safari.staticTexts["View Bookmarks, Share Menu, and Open Tabs"].exists {
            safari.buttons["xmark.circle.fill"].tap()
        }
        let share = safari.toolbars.buttons["Share"].firstMatch
        if !share.exists { safari.buttons["MoreMenuButton"].tap() }
        let nativeShare = share.exists ? share : safari.buttons["ShareButton"]
        XCTAssertTrue(nativeShare.waitForExistence(timeout: 10), safari.debugDescription)
        nativeShare.tap()
        let more = safari.cells["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), safari.debugDescription)
        more.tap()
        XCTAssertTrue(safari.navigationBars["Apps"].waitForExistence(timeout: 5), safari.debugDescription)
        let archiveBox = safari.tables.staticTexts["ArchiveBox"]
        XCTAssertTrue(archiveBox.waitForExistence(timeout: 5), safari.debugDescription)
        archiveBox.tap()
        return safari
    }

    func testShareServerUpdatesDefault() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let env = ProcessInfo.processInfo.environment
        let first = try XCTUnwrap(env["ARCHIVEBOX_TEST_SERVER"])
        let second = try XCTUnwrap(env["ARCHIVEBOX_TEST_SECOND_SERVER"])
        XCTAssertNotEqual(first, second)
        app.launch()
        skipIntroductionIfNeeded(app)
        for (server, token) in [(first, try XCTUnwrap(env["ARCHIVEBOX_TEST_TOKEN"])),
                                (second, try XCTUnwrap(env["ARCHIVEBOX_TEST_SECOND_TOKEN"]))] {
            var link = URLComponents(string: "archivebox://connect")!
            link.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "api_key", value: token)]
            app.open(try XCTUnwrap(link.url))
            if app.buttons["Use this server"].waitForExistence(timeout: 3) { app.buttons["Use this server"].tap() }
            XCTAssertTrue(app.textFields.matching(NSPredicate(format: "identifier == %@ AND value == %@", "serverURL", server)).firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20))
        }

        // The test servers can both run on this simulator's host, on distinct ports.
        func isLocal(_ address: String) -> Bool {
            let host = URL(string: address)?.host() ?? ""
            return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost")
        }
        func menuLabel(_ address: String) -> String {
            guard isLocal(address) else { return address }
            return isLocal(first) && isLocal(second) ? "Localhost · \(address)" : "Localhost"
        }
        let firstLabel = menuLabel(first), secondLabel = menuLabel(second)
        let safari = shareFromSafari(try XCTUnwrap(URL(string: env["ARCHIVEBOX_SHARE_URL"] ?? "https://archivebox.io/")))
        let picker = safari.buttons["shareServer"]
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30))
        XCTAssertEqual(picker.label, "Server: \(secondLabel)")
        picker.tap()
        attach("Share servers", app: safari)
        safari.buttons[firstLabel].tap()
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Server: \(firstLabel)", timeout: 15))
        XCTAssertTrue(picker.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let mode = safari.buttons["Sync site cookies"]
        if env["ARCHIVEBOX_SHARE_URL"] != nil {
            var destination = firstLabel
            var depths = [firstLabel: 0, secondLabel: 0]
            for round in 0..<3 {
                for action in ["server", "depth", "tags", "persona"].shuffled() {
                    XCTAssertTrue(picker.wait(for: \.isEnabled, toEqual: true, timeout: 30))
                    switch action {
                    case "server":
                        destination = destination == firstLabel ? secondLabel : firstLabel
                        picker.tap()
                        safari.buttons[destination].tap()
                        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Server: \(destination)", timeout: 20))
                    case "tags":
                        let tags = safari.textFields["shareTagInput"]
                        tags.tap()
                        tags.typeText("research-\(round)\n")
                        XCTAssertTrue(safari.buttons["Remove tag research-\(round)"].waitForExistence(timeout: 10))
                        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 20))
                    case "depth":
                        let depth = 1 - depths[destination]!
                        let crawl = safari.buttons["shareCrawl"]
                        crawl.tap()
                        safari.buttons[depth == 0 ? "Depth 0: just this page" : "Depth 1: linked pages within"].tap()
                        XCTAssertTrue(crawl.wait(for: \.label, toEqual: "Crawl: \(depth)", timeout: 30))
                        depths[destination] = depth
                    default:
                        let persona = safari.buttons["sharePersona"]
                        persona.tap()
                        XCTAssertTrue(mode.waitForExistence(timeout: 5))
                        let choice = safari.buttons["Default"].exists ? "Anonymous" : "Default"
                        mode.tap()
                        if choice == "Default" {
                            XCTAssertEqual(persona.label, "Persona: Choose persona")
                            safari.buttons[choice].tap()
                        }
                        XCTAssertTrue(persona.wait(for: \.label, toEqual: "Persona: \(choice)", timeout: 30))
                        if choice == "Anonymous" { safari.buttons[choice].tap() }
                    }
                }
                attach("Mixed share edits \(round)", app: safari)
            }
            safari.buttons["Done"].tap()
            return
        }
        safari.buttons["sharePersona"].tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        XCTAssertFalse(safari.buttons["AppleAcceptance"].exists)
        mode.tap()
        XCTAssertEqual(safari.buttons["sharePersona"].label, "Persona: Choose persona")
        XCTAssertTrue(safari.buttons["AppleAcceptance"].exists)
        XCTAssertFalse(safari.buttons["SecondServer"].exists)
        safari.buttons["Default"].tap()
        safari.buttons["Add suggested tag archivebox"].tap()
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15))
        attach("Selected share server", app: safari)
        // Returning to a saved copy restores its own tags and receipt.
        picker.tap()
        safari.buttons[secondLabel].tap()
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Server: \(secondLabel)", timeout: 5))
        XCTAssertFalse(safari.buttons["Remove tag archivebox"].exists)
        picker.tap()
        safari.buttons[firstLabel].tap()
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Server: \(firstLabel)", timeout: 5))
        XCTAssertTrue(safari.buttons["Remove tag archivebox"].exists)
        safari.buttons["Done"].tap()

        // The app was still on Settings while Safari hosted the sheet.
        app.activate()
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "identifier == %@ AND value == %@", "serverURL", first)).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20))
        let next = shareFromSafari(try XCTUnwrap(URL(string: "https://news.ycombinator.com/")))
        XCTAssertTrue(next.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30))
        XCTAssertEqual(next.buttons["shareServer"].label, "Server: \(firstLabel)")
        XCTAssertTrue(next.buttons["Add suggested tag archivebox"].exists)
        next.buttons["Done"].tap()
    }

    func testShareCaptureOptionsUsingSavedConnection() throws {
        continueAfterFailure = false
        XCUIApplication().launch()
        let safari = shareFromSafari(try XCTUnwrap(URL(string: "https://archivebox.io/")))
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30), safari.debugDescription)
        let crawl = safari.buttons["shareCrawl"]
        let persona = safari.buttons["sharePersona"]
        let agent = safari.buttons["shareAgent"]
        XCTAssertTrue(crawl.isHittable && persona.isHittable && agent.isHittable, safari.debugDescription)
        attach("Share options", app: safari)
        crawl.tap()
        for depth in 0...4 {
            XCTAssertTrue(safari.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Depth \(depth):")).firstMatch.exists, safari.debugDescription)
        }
        attach("Crawl depths", app: safari)
        safari.buttons["Crawl entire domain"].tap()
        XCTAssertTrue(safari.webViews.firstMatch.waitForExistence(timeout: 15), safari.debugDescription)
        XCTAssertTrue(safari.webViews.textViews.firstMatch.waitForExistence(timeout: 15), safari.debugDescription)
        attach("Crawl entire domain", app: safari)
        safari.navigationBars["Add URLs"].buttons["Done"].tap()
        safari.buttons["Add suggested tag archivebox"].tap()
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        let name = persona.label.contains("AppleAcceptance") ? "Default" : "AppleAcceptance"
        persona.tap()
        if !safari.buttons[name].exists { safari.buttons["Sync site cookies"].tap() }
        attach("Share personas", app: safari)
        safari.buttons[name].tap()
        XCTAssertTrue(persona.wait(for: \.label, toEqual: "Persona: \(name)", timeout: 15), safari.debugDescription)
        persona.tap()
        safari.buttons["Sync site cookies"].tap()
        // No additional tap on a persona or a confirmation dialog is needed.
        XCTAssertTrue(persona.wait(for: \.label, toEqual: "Persona: Anonymous", timeout: 15), safari.debugDescription)
        safari.buttons["Anonymous"].tap()
        XCTAssertTrue(crawl.wait(for: \.isEnabled, toEqual: true, timeout: 15), safari.debugDescription)
        crawl.tap()
        safari.buttons["Depth 2: links two hops out"].tap()
        XCTAssertTrue(crawl.wait(for: \.label, toEqual: "Crawl: 2", timeout: 15), safari.debugDescription)
        XCTAssertTrue(agent.wait(for: \.isEnabled, toEqual: true, timeout: 15), safari.debugDescription)
        XCTAssertTrue(safari.buttons["Remove tag archivebox"].exists)
        agent.tap()
        let prompt = safari.textFields["shareAgentPrompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), safari.debugDescription)
        prompt.tap()
        prompt.typeText("Reply only with the page title.")
        attach("Share AI prompt", app: safari)
        safari.buttons["Send"].tap()
        XCTAssertTrue(agent.wait(for: \.label, toEqual: "AI task submitted — open session", timeout: 120), safari.debugDescription)
        XCTAssertFalse(prompt.exists)
        attach("Share AI task submitted", app: safari)
        agent.tap()
        XCTAssertTrue(safari.webViews.firstMatch.waitForExistence(timeout: 15), safari.debugDescription)
        safari.navigationBars["AI Agent"].buttons["Done"].tap()
        safari.buttons["Done"].tap()
    }

    func testShareTagsUsingSavedConnection() throws {
        continueAfterFailure = false
        XCUIApplication().launch()
        let safari = shareFromSafari(try XCTUnwrap(URL(string: "https://archivebox.io/?archivebox-share-tags=\(UUID().uuidString)")))
        let tags = safari.textFields["shareTagInput"]
        XCTAssertTrue(tags.waitForExistence(timeout: 15), safari.debugDescription)
        XCTAssertFalse(safari.buttons["submitShare"].exists)
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30), safari.debugDescription)
        XCTAssertTrue(safari.buttons["Add suggested tag archivebox"].isHittable)
        XCTAssertTrue(safari.buttons["Add suggested tag ⭐️"].isHittable)
        XCTAssertFalse(safari.staticTexts["Save to"].exists)
        XCTAssertFalse(safari.staticTexts["Your server accepted the link for archiving."].exists)
        XCTAssertTrue(safari.buttons["sharePersona"].label.hasPrefix("Persona: "))
        attach("Compact share sheet", app: safari)
        safari.buttons["Add suggested tag ⭐️"].tap()
        XCTAssertTrue(safari.buttons["Remove tag ⭐️"].exists)
        tags.tap()
        tags.typeText("share-sheet-test, second-share-tag\n")
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        let selectedTag = safari.buttons["Remove tag share-sheet-test"]
        XCTAssertTrue(selectedTag.isHittable, safari.debugDescription)
        selectedTag.tap()
        XCTAssertFalse(selectedTag.exists, safari.debugDescription)
        safari.buttons["Remove tag second-share-tag"].tap()
        let recent = safari.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add suggested tag "))
        XCTAssertEqual(Array(recent.allElementsBoundByIndex.prefix(3)).map(\.label),
                       ["Add suggested tag second-share-tag", "Add suggested tag share-sheet-test", "Add suggested tag archivebox"])
        tags.tap()
        tags.typeText("share-sheet")
        let suggestion = safari.buttons["Add suggested tag share-sheet-test"]
        XCTAssertTrue(suggestion.waitForExistence(timeout: 15), safari.debugDescription)
        if !suggestion.isHittable { safari.swipeUp() }
        XCTAssertTrue(suggestion.isHittable, safari.debugDescription)
        attach("Share tag suggestions", app: safari)
        suggestion.tap()
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        safari.buttons["Remove from server"].tap()
        XCTAssertTrue(safari.buttons["Keep it"].waitForExistence(timeout: 5), safari.debugDescription)
        attach("Share removal confirmation", app: safari)
        safari.buttons["Keep it"].tap()
        attach("Share tags saved", app: safari)
        safari.buttons["Remove from server"].tap()
        safari.sheets.buttons["Remove from server"].tap()
        XCTAssertTrue(safari.staticTexts["Removed from server"].waitForExistence(timeout: 15), safari.debugDescription)
        attach("Share removed", app: safari)
        safari.buttons["Done"].tap()
    }

    func testSafariButtonOpensExtensionSettings() throws {
        continueAfterFailure = false
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        openScreen("Add URLs", app: app)
        let safari = app.buttons["Safari"]
        for _ in 0..<8 where !safari.isHittable { app.swipeUp() }
        XCTAssertTrue(safari.isHittable, app.debugDescription)
        safari.tap()
        let instructions = app.alerts["Enable ArchiveBox in Safari"]
        XCTAssertTrue(instructions.waitForExistence(timeout: 5))
        XCTAssertTrue(instructions.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Settings → Apps → Safari → Extensions → ArchiveBox")).firstMatch.exists)
        instructions.buttons["OK"].tap()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10), app.debugDescription)
        XCTAssertTrue(settings.navigationBars["ArchiveBox"].waitForExistence(timeout: 10), settings.debugDescription)
        XCTAssertTrue(settings.switches.firstMatch.exists, settings.debugDescription)
        attach("ArchiveBox Safari extension settings", app: settings)
    }

    func testEnableSafariExtensionThroughSettings() throws {
        continueAfterFailure = false
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        openScreen("Add URLs", app: app)
        let safari = app.buttons["Safari"]
        for _ in 0..<8 where !safari.isHittable { app.swipeUp() }
        XCTAssertTrue(safari.isHittable, app.debugDescription)
        safari.tap()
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
        if (enabled.value as? String) != "1" { enabled.switches.firstMatch.tap() }
        XCTAssertEqual(enabled.value as? String, "1", settings.debugDescription)
    }

    // Run on a disposable simulator with the Safari extension enabled and no server configured.
    func testSafariLocalSaveWithoutConfiguredServer() throws {
        continueAfterFailure = false
        // Launch the app under test so Xcode installs this build before Safari
        // invokes its native helper, rather than reusing an older installation.
        XCUIApplication().launch()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        // Use the same live page as the gallery so the popup exercises the
        // native bridge on a loaded document, outside Safari's address editor.
        let captureURL = "https://en.wikipedia.org/wiki/Web_archiving?archivebox-safari-local=\(UUID().uuidString)"
        safari.open(try XCTUnwrap(URL(string: captureURL)))
        XCTAssertTrue(safari.webViews.staticTexts["Web archiving"].firstMatch.waitForExistence(timeout: 10), safari.debugDescription)
        let pageMenu = safari.buttons["Page Menu"]
        XCTAssertTrue(pageMenu.waitForExistence(timeout: 10), safari.debugDescription)
        pageMenu.tap()
        let extensionButton = safari.buttons.containing(NSPredicate(format: "label CONTAINS %@", "ArchiveBox")).firstMatch
        XCTAssertTrue(extensionButton.waitForExistence(timeout: 10), safari.debugDescription)
        extensionButton.tap()
        let allow = safari.buttons.matching(NSPredicate(
            format: "identifier == 'AllowForOneDayButton' OR label == 'Allow for One Day'")).firstMatch
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        // With no server, the current popup confirms a local save through
        // the receipt and saved-item controls. A failed bridge is an error.
        XCTAssertTrue(safari.staticTexts["Saved"].waitForExistence(timeout: 15), safari.debugDescription)
        XCTAssertTrue(safari.staticTexts["Local"].exists, safari.debugDescription)
        XCTAssertTrue(safari.buttons["Show in Saved URLs"].isEnabled, safari.debugDescription)
        XCTAssertTrue(safari.buttons["Remove from local saved URLs"].isEnabled, safari.debugDescription)
        XCTAssertFalse(safari.buttons["View archived copy on server"].exists, safari.debugDescription)
        XCTAssertFalse(safari.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "sendNativeMessage")).firstMatch.exists)
        XCTAssertFalse(safari.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Could not access secure settings")).firstMatch.exists)
        attach("Safari local save without server", app: safari)
    }

    // Run after enabling Safari's extension and screenshot uploads in its Configuration UI.
    func testSafariCaptureWithScreenshotUpload() throws {
        continueAfterFailure = false
        XCUIApplication().launch()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        let captureURL = "https://example.com/?archivebox-safari-upload=\(UUID().uuidString)"
        print("SAFARI_CAPTURE_URL=\(captureURL)")
        let address = safari.textFields["Address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText(captureURL + "\n")
        let pageMenu = safari.buttons["Page Menu"]
        XCTAssertTrue(pageMenu.waitForExistence(timeout: 10))
        pageMenu.tap()
        let extensionButton = safari.buttons.containing(NSPredicate(format: "label CONTAINS %@", "ArchiveBox")).firstMatch
        XCTAssertTrue(extensionButton.waitForExistence(timeout: 10))
        extensionButton.tap()
        let submitted = safari.staticTexts["Submitted to ArchiveBox Server at depth 0"]
        XCTAssertTrue(submitted.waitForExistence(timeout: 30))
        safari.buttons["Screenshot"].tap()
        let uploaded = safari.staticTexts["Saved local screenshot and uploaded to ArchiveBox Server"]
        XCTAssertTrue(uploaded.waitForExistence(timeout: 30), safari.debugDescription)
        let screenshotSaved = safari.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "✓ Screenshot")).firstMatch
        XCTAssertTrue(screenshotSaved.exists)
        attach("Safari screenshot submitted", app: safari)
    }

    func testVerifiedKeyPersistsWithoutSave() async throws {
        continueAfterFailure = false
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: server + "/api/v1/core/snapshots?limit=1")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let snapshots = try XCTUnwrap(page["items"] as? [[String: Any]])
        let title = try XCTUnwrap(snapshots.first?["title"] as? String)
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        openScreen("Settings", app: app)
        // Start with no saved key so an earlier test cannot make persistence
        // appear to work. Reset only this disposable simulator through its UI.
        let reset = app.buttons["setup.reset"]
        for _ in 0..<5 where !reset.isHittable { app.swipeUp() }
        XCTAssertTrue(reset.isHittable, app.debugDescription)
        reset.tap()
        app.buttons["Reset setup"].tap()
        XCTAssertTrue(app.buttons["setup.skip"].waitForExistence(timeout: 5))
        app.buttons["setup.skip"].tap()
        let field = app.textFields["serverURL"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, field.placeholderValue)
        replace(field, with: server)
        XCTAssertEqual(field.value as? String, server)
        XCTAssertTrue(app.staticTexts["Server connected"].waitForExistence(timeout: 20), app.debugDescription)
        // A failed request must leave the real admin login reachable so users
        // can obtain a replacement key and paste it into the same form.
        replace(app.secureTextFields["apiKey"], with: "invalid-test-key")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@",
            "copy a key from Admin → API Keys and paste it here")).firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        replace(app.secureTextFields["apiKey"], with: token)
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        // Never tap Save: verification itself must durably store the key.
        app.terminate()
        app.launch()
        skipIntroductionIfNeeded(app)
        // Saved connections launch into the collection/sidebar. Inspect the key
        // through normal navigation instead of assuming Settings is still open.
        openScreen("Settings", app: app)
        XCTAssertTrue(app.secureTextFields["apiKey"].waitForExistence(timeout: 10))
        let restored = app.secureTextFields["apiKey"].value as? String ?? ""
        XCTAssertFalse(restored.isEmpty || restored == "••••••••••••••••")
        // Remembered/discovered servers expand the form above the key. Reveal
        // its status row so SwiftUI's lazy Form creates the element we assert.
        let verified = app.staticTexts["API key verified."]
        for _ in 0..<8 where !verified.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(verified.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(verified.isHittable, app.debugDescription)
        attach("Verified connection after relaunch", app: app)
        openScreen("Snapshots", app: app)
        XCTAssertTrue(app.webViews.links[title].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        attach("Authenticated snapshots after manual key entry", app: app)
        openScreen("Settings", app: app)
        let key = app.secureTextFields["apiKey"]
        for _ in 0..<5 where !key.isHittable { app.swipeUp() }
        replace(key, with: "invalid-test-key")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@",
            "copy a key from Admin → API Keys and paste it here")).firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        key.typeText("\n")
        app.buttons["getAPIKey"].tap()
        XCTAssertTrue(app.webViews.secureTextFields.firstMatch.waitForExistence(timeout: 20), app.debugDescription)
    }

    func testAutomaticConnectionAndScreens() throws {
        continueAfterFailure = false
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        let field = app.textFields["serverURL"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        replace(field, with: "http://127.0.0.1:1")
        XCTAssertTrue(app.staticTexts["Server unreachable"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["openAdmin"].isEnabled)
        XCTAssertFalse(app.buttons["getAPIKey"].isEnabled)
        replace(field, with: server + "/admin/")
        XCTAssertTrue(app.staticTexts["Server connected"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["openAdmin"].isEnabled)
        XCTAssertTrue(app.buttons["getAPIKey"].isEnabled)
        replace(app.secureTextFields["apiKey"], with: "invalid-test-key")
        XCTAssertTrue(app.staticTexts["API key rejected"].waitForExistence(timeout: 20))
        app.secureTextFields["apiKey"].typeText("\n")
        app.buttons["getAPIKey"].tap()
        XCTAssertTrue(embeddedBack(app).waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Admin"].exists)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        openScreen("Add URLs", app: app)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["More ways to add"].waitForExistence(timeout: 5))
        attach("Add URLs guide", app: app)
        openScreen("Snapshots", app: app)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        openScreen("Admin", app: app)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
    }

    func testShareSheetGuide() throws {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        let address = safari.textFields["Address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText("https://example.com\n")
        let share = safari.buttons["Share"]
        if !share.exists { safari.buttons["Page Menu"].tap() }
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        let more = safari.cells["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        XCTAssertTrue(safari.tables.staticTexts["ArchiveBox"].waitForExistence(timeout: 10))
        attach("Share sheet guide", app: safari)
    }

    func testConfigureAndShareFromSafari() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let server = try XCTUnwrap(environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(environment["ARCHIVEBOX_TEST_TOKEN"])
        XCTAssertFalse(server.isEmpty)
        XCTAssertFalse(token.isEmpty)
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        let serverField = app.textFields["serverURL"]
        XCTAssertTrue(serverField.waitForExistence(timeout: 10))
        replace(serverField, with: server + "/admin/api/apitoken/")
        let key = app.secureTextFields["apiKey"]
        replace(key, with: "invalid-test-key")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "invalid or expired")).firstMatch.waitForExistence(timeout: 20))
        replace(key, with: token)
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        app.buttons["saveConnection"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Ready to share.")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        openScreen("Add URLs", app: app)
        let picker = app.buttons["defaultPersona"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        // The native guide and web form scroll independently. Select visible
        // guide text instead of guessing where the embedded page ends.
        let content = app.descendants(matching: .any)["add.guide"].firstMatch
        for _ in 0..<10 where !picker.isHittable {
            let anchor = content.staticTexts.allElementsBoundByIndex.first { $0.isHittable }
            XCTAssertNotNil(anchor, app.debugDescription)
            anchor?.press(forDuration: 0.05, thenDragTo: embeddedBack(app))
        }
        XCTAssertTrue(picker.isHittable, app.debugDescription)
        picker.tap()
        app.buttons["AppleAcceptance"].tap()
        openScreen("Settings", app: app)
        XCTAssertTrue(app.buttons["saveConnection"].isEnabled, app.debugDescription)
        app.buttons["saveConnection"].tap()
        app.swipeUp()
        XCTAssertTrue(app.otherElements["savedConnection"].exists || app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Ready to share.")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        attach("Configured", app: app)
        app.terminate()
        app.launch()
        skipIntroductionIfNeeded(app)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)

        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.launch()
        // Safari's own address field and system sharing UI exercise the real extension host.
        let address = safari.textFields["Address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10), safari.debugDescription)
        address.tap()
        address.typeText("https://example.com/?archivebox-ios-acceptance=\(UUID().uuidString)\n")
        let share = safari.buttons["Share"]
        if !share.exists {
            let pageMenu = safari.buttons["Page Menu"]
            XCTAssertTrue(pageMenu.waitForExistence(timeout: 10), safari.debugDescription)
            pageMenu.tap()
        }
        XCTAssertTrue(share.waitForExistence(timeout: 15), safari.debugDescription)
        share.tap()
        // The Apps list avoids an off-screen horizontal share cell and makes the
        // extension selection unambiguous while the system sheet is animating.
        let more = safari.cells["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), safari.debugDescription)
        more.tap()
        XCTAssertTrue(safari.navigationBars["Apps"].waitForExistence(timeout: 5), safari.debugDescription)
        let archiveBox = safari.tables.staticTexts["ArchiveBox"]
        XCTAssertTrue(archiveBox.waitForExistence(timeout: 5), safari.debugDescription)
        archiveBox.tap()
        let tags = safari.textFields["shareTagInput"]
        XCTAssertTrue(tags.waitForExistence(timeout: 10), safari.debugDescription)
        XCTAssertTrue(safari.buttons["sharePersona"].wait(for: \.label, toEqual: "Persona: Anonymous", timeout: 15), safari.debugDescription)
        attach("Share preview", app: safari)
        // Choosing ArchiveBox starts submission, without a second Save action.
        XCTAssertTrue(safari.staticTexts["Submitted to ArchiveBox Server"].waitForExistence(timeout: 30), safari.debugDescription)
        tags.tap()
        tags.typeText("share-ui, read later\n")
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        safari.buttons["Remove tag share-ui"].tap()
        XCTAssertTrue(safari.staticTexts["Tags saved"].waitForExistence(timeout: 15), safari.debugDescription)
        attach("Share accepted", app: safari)
        safari.buttons["Done"].tap()
    }

    func testArchiveRequiresConnection() throws {
        continueAfterFailure = false
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        let settings = app.navigationBars["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(settings.exists)
        replace(app.textFields["serverURL"], with: "http://127.0.0.1:1")
        XCTAssertFalse(app.webViews.firstMatch.exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["sidebar.snapshots"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sidebar.snapshots"].isEnabled)
        openScreen("Settings", app: app)
        XCTAssertTrue(settings.exists)
        replace(app.textFields["serverURL"], with: server)
        XCTAssertTrue(app.staticTexts["Server connected"].waitForExistence(timeout: 20))
        openScreen("Snapshots", app: app)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.webViews.textFields.firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        let username = app.webViews.textFields.firstMatch
        username.tap()
        username.typeText("ios-test")
        username.typeText("\n")
        openScreen("Settings", app: app)
        openScreen("Snapshots", app: app)
        XCTAssertEqual(username.value as? String, "ios-test")
        attach("Archive admin login", app: app)
        openScreen("Settings", app: app)
        XCTAssertTrue(app.textFields["serverURL"].exists)
        replace(app.textFields["serverURL"], with: server + "/admin/")
        XCTAssertFalse(app.webViews.firstMatch.exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["sidebar.snapshots"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sidebar.snapshots"].isEnabled)
        openScreen("Settings", app: app)
        XCTAssertTrue(settings.exists)
    }

    func testSidebarReselectionResetsOnlyCurrentPage() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        // Run on a simulator configured through the app's normal connection UI.
        openScreen("Settings", app: app)
        XCTAssertTrue(app.staticTexts["Server connected"].waitForExistence(timeout: 20), app.debugDescription)
        openScreen("Snapshots", app: app)
        // Setup dialogs can also contain text fields. Scope this to the
        // search landmark so setup cannot masquerade as a loaded archive.
        let field = app.webViews.otherElements["Search Snapshots, search"].textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), app.debugDescription)
        let initialValue = field.value as? String
        field.tap()
        field.typeText("repeat-click-probe")
        openScreen("Add URLs", app: app)
        openScreen("Snapshots", app: app)
        XCTAssertEqual(field.value as? String, "repeat-click-probe")
        // Reopen the collapsed sidebar and tap the already selected destination.
        openScreen("Snapshots", app: app)
        XCTAssertTrue(field.waitForExistence(timeout: 20), app.debugDescription)
        let reset = NSPredicate { _, _ in (field.value as? String) == initialValue }
        expectation(for: reset, evaluatedWith: field)
        waitForExpectations(timeout: 10)
        field.tap()
        field.typeText("after-reset")
        openScreen("Add URLs", app: app)
        openScreen("Snapshots", app: app)
        XCTAssertEqual(field.value as? String, "after-reset")
        attach("Authenticated snapshots preserve navigation state", app: app)
    }

    func testWebviewsAuthenticateAfterRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        for _ in 0..<2 {
            app.launch()
            skipIntroductionIfNeeded(app)
            openScreen("Settings", app: app)
            XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 25), app.debugDescription)
            openScreen("Snapshots", app: app)
            XCTAssertTrue(embeddedBack(app).waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertFalse(app.navigationBars["Snapshots"].exists)
            XCTAssertTrue(app.webViews.textFields.firstMatch.waitForExistence(timeout: 30), app.debugDescription)
            // The compact header intentionally hides Logout. Verify a protected
            // administrator capability instead of depending on hidden chrome.
            openScreen("Users", app: app)
            XCTAssertTrue(app.webViews.links.matching(NSPredicate(format: "label ==[c] 'Add user'")).firstMatch.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertFalse(app.webViews.secureTextFields.firstMatch.exists)
            assertBackPlacement(app)
            openScreen("AI Agent", app: app)
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
            XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'New session'")).firstMatch.waitForExistence(timeout: 45), app.debugDescription)
            attach("Authenticated AI Agent", app: app)
            app.terminate()
        }
    }

    func testAddPageLoadingAndHelpFillViewport() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["sidebar.snapshots"])
        waitForExpectations(timeout: 25)
        app.buttons["sidebar.add"].tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.scrollViews["add.content"].frame.maxY, app.frame.maxY, accuracy: 1)
        XCTAssertFalse(app.staticTexts["Loading Add URLs…"].exists)
        XCTAssertFalse(app.staticTexts["Connecting…"].isHittable)
        XCTAssertTrue(embeddedBack(app).isHittable)
        XCTAssertTrue(app.webViews.links["Home"].firstMatch.waitForExistence(timeout: 30))
        assertBackPlacement(app)
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.staticTexts["Loading Add URLs…"])
        waitForExpectations(timeout: 30)
        XCTAssertEqual(app.scrollViews["add.content"].frame.maxY, app.frame.maxY, accuracy: 1)
        XCTAssertGreaterThan(app.staticTexts["More ways to add"].frame.minY, app.webViews.firstMatch.frame.maxY)
        XCTAssertTrue(app.staticTexts["More ways to add"].isHittable)
        attach("Add URLs form and inline help fill viewport", app: app)
        app.staticTexts["More ways to add"].press(forDuration: 0.05, thenDragTo: embeddedBack(app))
        attach("Add URLs help on neutral background", app: app)
        let guide = app.images["iPhone share sheet with ArchiveBox available in the Apps list"]
        XCTAssertTrue(guide.exists)
        XCTAssertGreaterThan(guide.frame.height, 0)
        XCTAssertTrue(app.frame.contains(guide.frame), app.debugDescription)
    }

    func testWebviewsFillBottomSafeArea() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["sidebar.snapshots"])
        waitForExpectations(timeout: 25)
        for (screen, identifier) in [("Snapshots", "snapshots"), ("AI Agent", "agent")] {
            app.buttons["sidebar.\(identifier)"].tap()
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
            if identifier == "snapshots" {
                XCTAssertTrue(app.webViews.textFields.firstMatch.waitForExistence(timeout: 30))
            } else {
                XCTAssertTrue(app.webViews.links["Home"].firstMatch.waitForExistence(timeout: 30))
            }
            XCTAssertEqual(app.webViews.firstMatch.frame.maxY, app.frame.maxY, accuracy: 1)
            XCTAssertFalse(app.staticTexts["navigation.activity.title"].exists)
            assertBackPlacement(app)
            attach("\(screen) fills bottom safe area", app: app)
            embeddedBack(app).tap()
        }
    }

    func testPhoneHomeMenuOpensServerSearchAfterScrolling() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let server = try XCTUnwrap(environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(environment["ARCHIVEBOX_TEST_TOKEN"])
        let app = XCUIApplication()
        connectForSearch(app, server: server, token: token)
        let search = app.buttons["sidebar.search"]
        let add = app.buttons["sidebar.add"]
        let progress = app.buttons["sidebar.openActivity"]
        let sidebar = app.collectionViews["sidebar"]
        XCTAssertTrue(search.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(add.isHittable)
        XCTAssertTrue(progress.isHittable)
        XCTAssertFalse(app.buttons["sidebar.serverSwitcher"].exists)
        let collection = ["snapshots", "importers", "domains", "personas", "schedules", "crawls", "tags"]
            .map { app.buttons["sidebar." + $0] }
        XCTAssertEqual(collection.map(\.label), ["Library", "Importers", "Domains", "Personas", "Scheduled Crawls", "Crawl Jobs", "Tags"])
        XCTAssertLessThan(progress.frame.maxY, app.buttons["sidebar.agent"].frame.minY)
        XCTAssertLessThan(app.buttons["sidebar.agent"].frame.minY, collection[0].frame.minY)
        for (above, below) in zip(collection, collection.dropFirst()) {
            XCTAssertLessThan(above.frame.minY, below.frame.minY)
        }
        attach("iPhone home menu", app: app)
        let bottom = add.frame.maxY
        sidebar.swipeUp()
        XCTAssertTrue(add.isHittable)
        XCTAssertEqual(add.frame.maxY, bottom, accuracy: 1)
        search.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20), "Search must focus the actual server editor on the first tap")
        attach("iPhone search focused on first tap", app: app)
        XCTAssertFalse(progress.isHittable)
        XCTAssertFalse(add.isHittable)
        // Type into the focused WKWebView as a user would. The server owns
        // the editor and suggestions, including the plain input on older servers.
        var request = URLRequest(url: try XCTUnwrap(URL(string: server + "/api/v1/core/snapshots?limit=1")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let snapshot = try XCTUnwrap((json["items"] as? [[String: Any]])?.first)
        let original = try XCTUnwrap(snapshot["url"] as? String)
        let host = try XCTUnwrap(URL(string: original)?.host())
        let title = (snapshot["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Derive a satisfiable query from the real collection so this can run
        // on any test server. Its returned row must survive form submission.
        var terms: [String] = []
        if let tag = (snapshot["tags"] as? [String])?.first { terms.append("tags:" + quoted(tag)) }
        terms.append(title.map { "title:" + quoted($0) } ?? "domain:" + quoted(host))
        let query = terms.joined(separator: " AND ")
        submitSearch(query, app: app, capture: true)
        XCTAssertTrue(app.webViews.links.matching(NSPredicate(format: "label CONTAINS[c] %@", title ?? host)).firstMatch.waitForExistence(timeout: 20))
        attach("iPhone server search results", app: app)

        embeddedBack(app).tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        search.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5),
                      "Reopening the cached search must show the keyboard without tapping the web editor again")
        XCTAssertTrue(app.webViews.links.matching(NSPredicate(format: "label CONTAINS[c] %@", title ?? host)).firstMatch.exists)
    }

    func testNativeHeadersAcrossDomainsReplayAndActivity() async throws {
        continueAfterFailure = false
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: server + "/api/v1/core/snapshots?limit=1")))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let snapshot = try XCTUnwrap((json["items"] as? [[String: Any]])?.first)
        let id = try XCTUnwrap(snapshot["id"] as? String)
        let app = XCUIApplication()
        connectForSearch(app, server: server, token: token)

        func checkHeader(_ name: String) {
            let page = app.webViews.firstMatch
            let back = page.links["Back"].firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 20), app.debugDescription)
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: back)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 15), .completed, app.debugDescription)
            XCTAssertFalse(app.buttons["navigation.sidebar"].exists)
            XCTAssertFalse(app.staticTexts["navigation.brand"].exists)
            XCTAssertTrue(page.frame.contains(back.frame))
            attach(name, app: app)
            back.tap()
            XCTAssertTrue(app.collectionViews["sidebar"].isHittable)
        }

        openScreen("Domains", app: app)
        checkHeader("Domains with the web-owned logo and Back")

        var link = URLComponents(string: "archivebox://snapshot")!
        link.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "id", value: id)]
        app.open(try XCTUnwrap(link.url))
        checkHeader("Snapshot replay with the web-owned logo and Back")

        app.buttons["sidebar.openActivity"].tap()
        XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'queued' OR label CONTAINS[c] 'RAM'")).firstMatch.waitForExistence(timeout: 30))
        checkHeader("Standalone server Activity and Back")
    }

    func testActivityUsesTheServerOwnedPage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["sidebar.snapshots"])
        waitForExpectations(timeout: 25)
        app.buttons["sidebar.openActivity"].tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'queued' OR label CONTAINS[c] 'RAM'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["navigation.activity.title"].exists)
        let back = app.webViews.links["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        XCTAssertTrue(back.isHittable)
        XCTAssertFalse(app.buttons["navigation.sidebar"].exists)
        attach("Activity on the server-owned page", app: app)
        back.tap()
        XCTAssertTrue(app.buttons["sidebar.snapshots"].isHittable)
    }

    func testWebPageBackUsesOneServerHeader() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        skipIntroductionIfNeeded(app)
        let server = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_SERVER"])
        let token = try XCTUnwrap(ProcessInfo.processInfo.environment["ARCHIVEBOX_TEST_TOKEN"])
        connectForSearch(app, server: server, token: token)
        for screen in ["Add URLs", "Snapshots", "Domains", "Users"] {
            openScreen(screen, app: app)
            if screen == "Users" {
                let addUser = app.webViews.links.matching(NSPredicate(format: "label ==[c] 'Add user'")).firstMatch
                XCTAssertTrue(addUser.waitForExistence(timeout: 20), app.debugDescription)
            } else if screen == "Add URLs" {
                XCTAssertTrue(app.webViews.staticTexts["Add URLs to Your Archive"].firstMatch.waitForExistence(timeout: 20), app.debugDescription)
                // The Add page must supply the same header as the library. A native
                // arrow laid over its logo is not a working embedded header.
                XCTAssertTrue(app.webViews.links["Back"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
                XCTAssertFalse(app.buttons["navigation.sidebar"].exists)
            } else if screen == "Snapshots" {
                let search = app.webViews.otherElements.matching(NSPredicate(format: "label == %@", "Search snapshots")).firstMatch
                XCTAssertTrue(search.waitForExistence(timeout: 20), app.debugDescription)
            } else {
                XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Domains")).firstMatch.waitForExistence(timeout: 20))
            }
            // Resolve after loading: the native loading control is replaced by the page's Back link.
            let back = embeddedBack(app)
            XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertFalse(app.webViews.staticTexts["First-time server setup"].exists)
            XCTAssertFalse(app.navigationBars[screen].exists)
            assertBackPlacement(app)
            attach("\(screen) with menu button and brand", app: app)
            let page = app.webViews.firstMatch
            page.swipeDown()
            attach("\(screen) after pulling down at top", app: app)
            if screen == "Snapshots" {
                page.swipeUp()
                XCTAssertTrue(back.isHittable)
                assertBackPlacement(app)
                attach("Back after scrolling content", app: app)
            }
            back.tap()
            XCTAssertTrue(app.buttons["sidebar.snapshots"].isHittable)
        }
        openScreen("Settings", app: app)
        XCTAssertTrue(app.navigationBars["Settings"].exists)
        XCTAssertFalse(embeddedBack(app).exists)
    }

    private func embeddedBack(_ app: XCUIApplication) -> XCUIElement {
        let webBack = app.webViews.links["Back"].firstMatch
        return webBack.exists ? webBack : app.buttons["navigation.sidebar"]
    }

    private func assertBackPlacement(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let back = embeddedBack(app)
        let page = app.webViews.firstMatch
        XCTAssertTrue(back.isHittable, file: file, line: line)
        if app.webViews.links["Back"].firstMatch.exists {
            XCTAssertTrue(page.frame.contains(back.frame), file: file, line: line)
        } else {
            // Native navigation must not cover web controls when a page has no embedded header.
            XCTAssertLessThanOrEqual(back.frame.maxY, page.frame.minY, file: file, line: line)
        }
        XCTAssertFalse(app.staticTexts["navigation.brand"].exists, file: file, line: line)
    }

    private func skipIntroductionIfNeeded(_ app: XCUIApplication) {
        let skip = app.buttons["setup.skip"]
        if skip.waitForExistence(timeout: 2) { skip.tap() }
    }

    private func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func submitSearch(_ query: String, app: XCUIApplication, capture: Bool = false) {
        let editor = app.webViews.otherElements.matching(NSPredicate(format: "label == %@", "Search snapshots")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15), app.debugDescription)
        let keyboardTip = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Speed up your typing")).firstMatch
        if keyboardTip.exists { app.buttons["Continue"].tap() }
        // WebKit exposes a contenteditable ARIA combobox as an AXOther. Use the
        // system Paste action and return key, which work with its real keyboard.
        UIPasteboard.general.string = query
        editor.press(forDuration: 0.8)
        let paste = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Paste")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        paste.tap()
        if capture { attach("iPhone server search editor", app: app) }
        app.keyboards.buttons["Search"].tap()
        // The unfiltered page can already contain the expected result. Wait
        // for the submitted search to replace the editor before checking rows.
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 20), app.debugDescription)
    }

    private func connectForSearch(_ app: XCUIApplication, server: String, token: String) {
        app.launch()
        skipIntroductionIfNeeded(app)
        openScreen("Settings", app: app)
        // Start with exactly the connection installed by this test.
        let reset = app.buttons["setup.reset"]
        for _ in 0..<5 where !reset.isHittable { app.swipeUp() }
        XCTAssertTrue(reset.isHittable, app.debugDescription)
        reset.tap()
        app.buttons["Reset setup"].tap()
        var connection = URLComponents(string: "archivebox://connect")!
        connection.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "api_key", value: token)]
        app.open(connection.url!)
        if app.buttons["Use this server"].waitForExistence(timeout: 3) { app.buttons["Use this server"].tap() }
        if app.buttons["Allow"].exists { app.buttons["Allow"].tap() }
        // The shorter cover display can leave the API key section below
        // the visible form. Scroll it into view before checking its status.
        if !app.buttons["getAPIKey"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["API key verified."].waitForExistence(timeout: 20), app.debugDescription)
        app.terminate()
        app.launch()
        let notificationPrompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if notificationPrompt.waitForExistence(timeout: 3),
           notificationPrompt.label.contains("Would Like to Send You Notifications") {
            notificationPrompt.buttons.firstMatch.tap()
        }
    }

    private func openScreen(_ name: String, app: XCUIApplication) {
        let identifiers = ["Search Archive": "search", "Add URLs": "add", "AI Agent": "agent", "Snapshots": "snapshots", "Domains": "domains", "Admin": "admin", "Users": "users", "Settings": "settings"]
        let item = app.buttons["sidebar." + identifiers[name]!]
        let sidebar = app.collectionViews.firstMatch
        if !sidebar.isHittable {
            let back = embeddedBack(app).exists ? embeddedBack(app) : app.navigationBars.buttons.firstMatch
            if back.isHittable { back.tap() }
        }
        // The connected app starts on its menu; returning from a detail keeps
        // the sidebar's scroll position. Search from the top in either case.
        XCTAssertTrue(sidebar.isHittable, app.debugDescription)
        for _ in 0..<5 where !item.isHittable { sidebar.swipeDown() }
        for _ in 0..<8 where !item.isHittable { sidebar.swipeUp() }
        XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(item.isHittable, app.debugDescription)
        XCTAssertTrue(item.isEnabled, app.debugDescription)
        item.tap()
    }

    private func replace(_ field: XCUIElement, with value: String) {
        field.tap()
        // Select-all through the keyboard rather than injecting settings or Keychain state.
        field.typeKey("a", modifierFlags: .command)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        field.typeText(value)
    }

    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Run on a fresh simulator while the real companion advertises its Tailscale origin.
@MainActor
final class NetworkSetupUITests: XCTestCase {
    // Requires a real ArchiveBox Server.app advertising on this Mac's network.
    func testAutomaticDiscoveryAboveServerURL() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Local network access") { alert in
            guard alert.buttons["Allow"].exists else { return false }
            alert.buttons["Allow"].tap()
            return true
        }
        app.launch()
        if app.buttons["setup.skip"].waitForExistence(timeout: 5) { app.buttons["setup.skip"].tap() }
        let nearby = app.staticTexts["discovery.inline.heading"]
        XCTAssertTrue(nearby.waitForExistence(timeout: 5), app.debugDescription)
        app.tap() // Handle the real system Local Network permission prompt.
        let bonjour = app.buttons.matching(identifier: "discovery.inline.result")
            .matching(NSPredicate(format: "label CONTAINS 'Bonjour'")).firstMatch
        XCTAssertTrue(bonjour.waitForExistence(timeout: 25), app.debugDescription)
        let url = app.textFields["serverURL"]
        XCTAssertLessThan(bonjour.frame.minY, url.frame.minY)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Automatic discovery in Settings"
        attachment.lifetime = .keepAlways
        add(attachment)
        bonjour.tap()
        XCTAssertTrue(app.staticTexts["Connected to ArchiveBox."].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse((url.value as? String ?? "").isEmpty)
        let getKey = app.buttons["getAPIKey"]
        for _ in 0..<6 where !getKey.isHittable { app.swipeUp() }
        getKey.tap()
        XCTAssertTrue(app.webViews.textFields.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.webViews.secureTextFields.firstMatch.exists, app.debugDescription)
        let login = XCTAttachment(screenshot: app.screenshot())
        login.name = "Get Key opens the real server login"
        login.lifetime = .keepAlways
        add(login)
    }

    func testDiscoverPrivateServerAndReadAdvancedGuide() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        addUIInterruptionMonitor(withDescription: "Local network access") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        let find = app.buttons["setup.discover"].exists ? app.buttons["setup.discover"] : app.buttons["network.discover"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        find.tap()
        let server = app.buttons.matching(identifier: "discovery.result").matching(NSPredicate(format: "label CONTAINS 'http://100.'")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 35), app.debugDescription)
        capture("Discovered private ArchiveBox server", app)
        server.tap()
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Connected to ArchiveBox."].waitForExistence(timeout: 15), app.debugDescription)
        let key = app.secureTextFields["apiKey"]
        for _ in 0..<5 where !key.isHittable { app.swipeUp() }
        XCTAssertEqual(key.value as? String, "Paste your API key")
        let guide = app.buttons["network.guide"]
        for _ in 0..<5 where !guide.isHittable { app.swipeDown() }
        guide.tap()
        XCTAssertTrue(app.staticTexts["Network access"].waitForExistence(timeout: 5))
        capture("Tailscale client guide", app)
        let setup = app.buttons["network.serverSteps"]
        for _ in 0..<6 where !setup.isHittable { app.swipeUp() }
        setup.tap()
        let worldwide = app.buttons["network.audience.internet"]
        for _ in 0..<8 where !worldwide.isHittable { app.swipeUp() }
        worldwide.tap()
        let full = app.switches["network.fullReplay"]
        for _ in 0..<4 where !full.isHittable { app.swipeUp() }
        XCTAssertTrue(full.exists)
        capture("Public access options", app)
        full.tap()
        let domain = app.textFields["network.wildcardDomain"]
        for _ in 0..<8 where !domain.isHittable { app.swipeUp() }
        XCTAssertTrue(domain.isHittable, app.debugDescription)
        capture("Wildcard DNS guide", app)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 5))
        let address = app.textFields["serverURL"].value as! String
        var link = URLComponents()
        link.scheme = "archivebox"; link.host = "connect"
        link.queryItems = [URLQueryItem(name: "server", value: address)]
        app.terminate()
        app.open(link.url!)
        XCTAssertTrue(app.textFields["serverURL"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["serverURL"].value as? String, address)
        XCTAssertTrue(app.staticTexts["Connected to ArchiveBox."].waitForExistence(timeout: 15))
        capture("Cold launch from connection QR link", app)
    }
    private func capture(_ title: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = title; attachment.lifetime = .keepAlways; add(attachment)
    }
}
