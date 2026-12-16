import XCTest

@MainActor final class SettingsScreens: XCTestCase {
    func testPlaybackSettings() throws {
        continueAfterFailure = false
        let revision = "__QA_REVISION__"
        let app = XCUIApplication()
        let disabled = String(
            decoding: try PropertyListSerialization.data(
                fromPropertyList: false,
                format: .xml,
                options: 0
            ),
            as: UTF8.self
        )
        app.launchArguments = [
            "-qaSection", "settings", "-qaIsolatedData", "1",
            "-qaVersion", "999.0", "-updates.announcedVersion", "999.0",
            "-qaAppearance", "light", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-player.engine", "mpv", "-player.diskCache.avplayerMB", "10240",
            "-player.diskCache.mpvMB", "150",
            "-playOnReceives", disabled, "-bilibiliCastEnabled", disabled
        ]
        #if os(iOS)
        app.launchArguments += ["-qaPage", "playback",
                                "-qaSubscription", "http://127.0.0.1:8776/empty-config.json"]
        #elseif os(macOS)
        let anchor = revision == "before" ? "settings.search playURL" : "settings.search playback.diskCache"
        let windowImage = FileManager.default.temporaryDirectory.appendingPathComponent("disk-cache-\(revision)-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: windowImage) }
        app.launchArguments += ["-qaScrollTo", anchor,
                                "-qaWindowSnapshot", windowImage.path, "-qaWindowSize", "1230x830",
                                "-qaSnapshotDelay", "10"]
        #endif
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        #if os(macOS)
        app.activate()
        if !app.windows.firstMatch.waitForExistence(timeout: 5) {
            app.typeKey("n", modifierFlags: .command)
        }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15), "The app did not open a main window")
        #endif
        sleep(7)
        #if os(tvOS)
        let remote = XCUIRemote.shared
        remote.press(.right)
        sleep(1)
        let row = revision == "before"
            ? app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Play a URL")).firstMatch
            : app.buttons["settings.playerEngine"].firstMatch
        for _ in 0..<65 {
            if row.exists && row.hasFocus { break }
            remote.press(.down)
            usleep(600_000)
        }
        attachTree(app, name: revision + "-settings-tree")
        XCTAssertTrue(row.exists && row.hasFocus, "The playback row did not take focus")
        snapshot(app, name: revision + "-playback-settings")
        if revision == "after" {
            let cache = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND hasFocus == true", "Cache Size")).firstMatch
            for _ in 0..<8 {
                remote.press(.down)
                usleep(600_000)
                if cache.exists { break }
            }
            XCTAssertTrue(cache.exists, "The AVPlayer cache size did not take focus after the engine row")
            XCTAssertTrue(cache.label.contains("10 GB") || (cache.value as? String)?.contains("10 GB") == true)
            snapshot(app, name: "after-avplayer-cache-settings")
            remote.press(.down)
            sleep(2)
            XCTAssertTrue(cache.exists, "Down from AVPlayer did not focus the mpv cache size")
            XCTAssertTrue(cache.label.contains("150 MB") || (cache.value as? String)?.contains("150 MB") == true)
            snapshot(app, name: "after-mpv-cache-settings")
        }
        #else
        attachTree(app, name: revision + "-settings-tree")
        if revision == "after" {
            XCTAssertTrue(app.descendants(matching: .any)["settings.playerEngine"].firstMatch.waitForExistence(timeout: 30))
        }
        #if os(iOS)
        if revision == "before" {
            XCTAssertTrue(app.descendants(matching: .any)["settings.skipIntros"].firstMatch.waitForExistence(timeout: 30))
        }
        #endif
        #if os(macOS)
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: windowImage.path) { break }
            sleep(1)
        }
        let image = XCTAttachment(data: try Data(contentsOf: windowImage), uniformTypeIdentifier: "public.png")
        image.name = "pr-" + revision + "-playback-settings"
        image.lifetime = .keepAlways
        add(image)
        #else
        snapshot(app, name: revision + "-playback-settings")
        #endif
        #endif
    }

    private func snapshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "pr-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachTree(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
