import XCTest

/// Drives the real app in a simulator against ci/mock_gateway.py: saves a movie for offline
/// play, plays it in the full-screen player, checks the player's title and controls go away
/// by themselves, and opens the download again with the gateway unreachable.
final class SmokeTests: XCTestCase {
    private let gateway = "http://127.0.0.1:8765"
    private let shots = URL(fileURLWithPath: "/tmp/novastorm-shots")
    private var lines: [String] = []

    override func setUp() {
        continueAfterFailure = false
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
    }

    override func tearDown() {
        let text = lines.joined(separator: "\n")
        try? text.write(to: shots.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
        let a = XCTAttachment(string: text)
        a.name = "smoke-log"
        a.lifetime = .keepAlways
        add(a)
    }

    private func note(_ s: String) {
        lines.append(s)
        print("SMOKE \(s)")
    }

    private func shot(_ name: String) {
        let image = XCUIScreen.main.screenshot()
        try? image.pngRepresentation.write(to: shots.appendingPathComponent("\(name).png"))
        let a = XCTAttachment(screenshot: image)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", s)).firstMatch
    }

    private func closePlayer(_ app: XCUIApplication) {
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for name in ["Close", "Done", "Dismiss"] {
            var b = app.buttons[name]
            if !b.exists {
                middle.tap()   // bring the controls back
                b = app.buttons[name]
                _ = b.waitForExistence(timeout: 2)
            }
            if b.exists {
                note("closing the player with its \"\(name)\" button")
                b.tap()
                return
            }
        }
        note("no close button found; swiping the player down. Hierarchy:\n\(app.debugDescription)")
        app.swipeDown(velocity: .fast)
    }

    func testDownloadPlayAndOffline() {
        let app = XCUIApplication()
        app.launchEnvironment["NOVASTORM_TEST_GATEWAY"] = gateway
        app.launch()

        // Movies -> first country folder -> the test category -> the movie.
        let movies = app.tabBars.buttons["Movies"]
        XCTAssertTrue(movies.waitForExistence(timeout: 60), "the app never reached its tabs")
        movies.tap()
        let country = app.collectionViews.cells.firstMatch
        XCTAssertTrue(country.waitForExistence(timeout: 30), "no movie folders listed")
        shot("01-movies")
        country.tap()
        let category = text(app, containing: "test movies")
        XCTAssertTrue(category.waitForExistence(timeout: 20), "category list did not open")
        category.tap()
        let movie = text(app, containing: "Smoke Reel")
        XCTAssertTrue(movie.waitForExistence(timeout: 20), "movie grid did not open")
        movie.tap()

        // Save it for offline play.
        let download = app.buttons["Download"]
        XCTAssertTrue(download.waitForExistence(timeout: 20), "no download button on an MKV movie")
        shot("02-movie-page")
        download.tap()
        let preparing = text(app, containing: "Getting it ready")
        note("preparing line shown: \(preparing.waitForExistence(timeout: 6))")
        shot("03-preparing")
        let saving = text(app, containing: "Saving to this device")
        note("saving line shown: \(saving.waitForExistence(timeout: 30))")
        shot("04-saving")
        let saved = text(app, containing: "Saved on this device")
        if !saved.waitForExistence(timeout: 120) {
            let failure = text(app, containing: "failed")
            note("download did not finish; failure line: \(failure.exists ? failure.label : "none")")
            shot("05-not-saved")
        }
        XCTAssertTrue(saved.exists, "the download never finished")
        XCTAssertTrue(app.buttons["Delete download"].exists, "the button did not turn into the saved tick")
        shot("05-saved")

        // Play it: the full-screen player, whose title and controls fade out by themselves.
        app.buttons["Play"].firstMatch.tap()
        sleep(2)
        shot("06-player-just-opened")
        let title = text(app, containing: "Smoke Reel")
        note("title visible right after opening: \(title.exists)")
        note("tab bar visible in the player: \(app.tabBars.firstMatch.exists)")
        note("navigation bar visible in the player: \(app.navigationBars.firstMatch.exists)")
        note("player hierarchy just opened:\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "the tab bar is still on screen in the player")
        XCTAssertFalse(app.navigationBars.firstMatch.exists, "the title bar is still on screen in the player")
        sleep(9)
        shot("07-player-after-11s")
        note("title visible after 11 s: \(title.exists)")
        XCTAssertFalse(title.isHittable, "the movie title is still on screen 11 s into playback")
        closePlayer(app)
        XCTAssertTrue(app.buttons["Delete download"].waitForExistence(timeout: 10),
                      "closing the player did not return to the movie page")
        shot("08-back-on-movie-page")

        // The gateway is unreachable (a flight): the saved movie must still be there and play.
        app.terminate()
        app.launchEnvironment["NOVASTORM_TEST_GATEWAY"] = "http://127.0.0.1:9"
        app.launch()
        let offline = app.buttons.containing(NSPredicate(format: "label CONTAINS[c] %@", "Watch your download")).firstMatch
        XCTAssertTrue(offline.waitForExistence(timeout: 90), "no way to reach downloads without the gateway")
        shot("09-no-gateway")
        offline.tap()
        XCTAssertTrue(text(app, containing: "Smoke Reel").waitForExistence(timeout: 10), "the download is not listed")
        shot("10-downloads-list")
        app.buttons["Play download"].firstMatch.tap()
        sleep(4)
        shot("11-offline-playback")
        XCTAssertFalse(app.navigationBars.firstMatch.exists, "the title bar is on screen during offline playback")
        closePlayer(app)
        XCTAssertTrue(text(app, containing: "Smoke Reel").waitForExistence(timeout: 10),
                      "closing the player did not return to the downloads list")
    }
}
