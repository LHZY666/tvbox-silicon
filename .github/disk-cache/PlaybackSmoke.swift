import AppKit
import XCTest

@MainActor final class PlaybackSmoke: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment

    func testAVPlayerDiskCache() throws { try exercise(engine: "avplayer", avCache: 150, mpvCache: 0) }
    func testAVPlayerIgnoresMPVCache() throws { try exercise(engine: "avplayer", avCache: 0, mpvCache: 300) }
    func testMPVDiskCache() throws { try exercise(engine: "mpv", avCache: 0, mpvCache: 300) }
    func testMPVIgnoresAVPlayerCache() throws { try exercise(engine: "mpv", avCache: 150, mpvCache: 0) }
    func testAetherUsesMPVCache() throws { try exercise(engine: "aether", avCache: 0, mpvCache: 300) }
    func testAetherIgnoresAVPlayerCache() throws { try exercise(engine: "aether", avCache: 150, mpvCache: 0) }
    func testLiveBypassesDiskCacheAndPreservesSettings() throws { try exercise(engine: "mpv", avCache: 150, mpvCache: 300, live: true) }
    func testAetherLiveBypassesDiskCacheAndPreservesSettings() throws { try exercise(engine: "aether", avCache: 150, mpvCache: 300, live: true) }

    private func exercise(engine: String, avCache: Int, mpvCache: Int, live: Bool = false) throws {
        continueAfterFailure = false
        let appPath = try XCTUnwrap(environment["SMOKE_APP"])
        let output = URL(fileURLWithPath: try XCTUnwrap(environment["SMOKE_OUTPUT"]))
        let base = try XCTUnwrap(environment["SMOKE_BASE"])
        let bundle = try XCTUnwrap(Bundle(path: appPath)?.bundleIdentifier)
        let capacity = engine == "avplayer" ? avCache : mpvCache
        let expectsDisk = !live && capacity > 0
        let activeEngine = live && engine == "mpv" ? "avplayer" : engine
        let name = live ? (engine == "aether" ? "live-aether" : "live")
            : engine + (expectsDisk ? "-enabled" : "-disabled")
        try validateDiskObservation()
        let expected = ["player.engine": engine, "player.diskCache.avplayerMB": String(avCache), "player.diskCache.mpvMB": String(mpvCache)]
        for (key, value) in expected {
            let type = key == "player.engine" ? "-string" : "-int"
            let result = try command("/usr/bin/defaults", ["write", bundle, key, type, value])
            XCTAssertEqual(result.status, 0, result.text)
        }
        let app = XCUIApplication(url: URL(fileURLWithPath: appPath))
        app.launchArguments = [
            "-qaSection", live ? "live" : "home", "-qaIsolatedData", "1",
            "-qaPlaybackProbe", "1", "-qaMPVTrace", "1", "-qaMute", "1",
            "-qaVersion", "999.0", "-updates.announcedVersion", "999.0",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-playOnReceives", "NO", "-bilibiliCastEnabled", "NO",
            "-player.engine", engine, "-player.diskCache.avplayerMB", String(avCache),
            "-player.diskCache.mpvMB", String(mpvCache)
        ]
        if live {
            app.launchArguments += ["-qaSubscription", base + "/config.json",
                                    "-qaPlayChannel", engine == "aether" ? "1" : "0"]
        } else {
            let path = engine == "aether" ? "/clip.mkv" : "/clip.mp4"
            app.launchArguments += ["-qaPlayURL", base + path]
            if engine == "avplayer" {
                app.launchArguments += ["-qaPlayCloud", try XCTUnwrap(environment["SMOKE_MP4_BYTES"])]
            }
        }
        let started = Date()
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        let process = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first)
        let position = app.descendants(matching: .any)["player.qa.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 40), "The real player did not open")
        var samples: [[String: Any]] = []
        var descriptors = ""
        var positiveDiskFile = false
        var hasDiskFile = false
        var largestDiskFile: Int64 = 0
        var positions: [Double] = []
        var messages: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(70)
        while Date() < deadline {
            let value = Double(position.value as? String ?? "") ?? -1
            if value > 0 { positions.append(value) }
            let visibility = try command("/usr/sbin/lsof", ["-a", "-p", String(process.processIdentifier), "-Fp"])
            XCTAssertEqual(visibility.status, 0, "Cannot inspect the app's file descriptors: \(visibility.text)")
            XCTAssertTrue(visibility.text.split(separator: "\n").contains(Substring("p" + String(process.processIdentifier))),
                          "The app process is not observable: \(visibility.text)")
            let files = try command("/usr/sbin/lsof", ["-a", "-p", String(process.processIdentifier), "+L1", "-Ffns"])
            XCTAssertTrue(files.status == 0 || (files.status == 1 && files.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                          "Open-file observation failed: \(files.text)")
            descriptors += "\n--- \(Date().timeIntervalSince(started)) s ---\n" + files.text
            let sizes = diskFileSizes(files.text)
            if !sizes.isEmpty { hasDiskFile = true }
            if let maximum = sizes.max() {
                largestDiskFile = max(largestDiskFile, maximum)
                positiveDiskFile = positiveDiskFile || maximum > 0
            }
            messages = diagnostics(since: started, bundle: bundle)
            samples.append(["elapsed": Date().timeIntervalSince(started), "position": value, "diskFileSizes": sizes])
            let elapsed = (positions.last ?? 0) - (positions.first ?? 0)
            let hasFrame = firstFrame(messages, engine: activeEngine)
            if positions.count >= 10 && elapsed >= 5 && hasFrame && (!expectsDisk || positiveDiskFile) { break }
            Thread.sleep(forTimeInterval: 1)
        }
        let report: [String: Any] = [
            "requestedEngine": engine, "activeEngine": activeEngine, "live": live,
            "avCacheMB": avCache, "mpvCacheMB": mpvCache,
            "samples": samples, "logs": messages,
            "positiveDiskFile": positiveDiskFile, "largestDiskFile": largestDiskFile,
            "firstFrame": firstFrame(messages, engine: activeEngine)
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(name + ".json"))
        try descriptors.write(to: output.appendingPathComponent(name + "-open-files.txt"), atomically: true, encoding: .utf8)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-player-tree"
        tree.lifetime = .keepAlways
        add(tree)
        XCTAssertTrue(firstFrame(messages, engine: activeEngine), "No first frame from the expected active engine")
        XCTAssertGreaterThanOrEqual((positions.last ?? 0) - (positions.first ?? 0), 5, "The real playback clock did not advance")
        XCTAssertFalse(messages.contains { ($0["message"] as? String ?? "").contains("failed, playing with") }, "An engine fallback would hide a playback failure")
        if expectsDisk {
            XCTAssertTrue(positiveDiskFile, "No nonempty playback disk file was observed")
            XCTAssertLessThanOrEqual(largestDiskFile, Int64(capacity) << 20)
        } else {
            XCTAssertFalse(hasDiskFile, live ? "Live playback opened a new disk precache file" : "Disabled engine used the other engine's disk capacity")
        }
        app.terminate()
        for (key, value) in expected {
            let saved = try command("/usr/bin/defaults", ["read", bundle, key])
            XCTAssertEqual(saved.status, 0, saved.text)
            XCTAssertEqual(saved.text.trimmingCharacters(in: .whitespacesAndNewlines), value, "Saved playback setting changed")
        }
    }

    private func firstFrame(_ entries: [[String: Any]], engine: String) -> Bool {
        entries.contains { entry in
            let category = entry["category"] as? String ?? ""
            let text = entry["message"] as? String ?? ""
            if engine == "avplayer" {
                return category == "player" && text.contains("picture after=") && text.contains("frame=true") && !text.contains("engine=")
            }
            return category == engine && text.contains("first frame ms=")
        }
    }

    private func diskFileSizes(_ text: String) -> [Int64] {
        var sizes: [Int64] = []
        var name = ""
        var size: Int64 = 0
        for line in (text + "\nf").split(separator: "\n") {
            if line.first == "f" {
                if name.contains("playback-") { sizes.append(size) }
                name = ""
                size = 0
            } else if line.first == "n" { name = String(line.dropFirst()) }
            else if line.first == "s" { size = Int64(line.dropFirst()) ?? 0 }
        }
        return sizes
    }

    private func diagnostics(since date: Date, bundle: String) -> [[String: Any]] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [
            home.appendingPathComponent("Library/Application Support/com.tvbox.yingxia/Logs"),
            home.appendingPathComponent("Library/Containers/" + bundle + "/Data/Library/Application Support/com.tvbox.yingxia/Logs")
        ]
        return roots.flatMap { root -> [[String: Any]] in
            let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return files.filter { $0.lastPathComponent.hasPrefix("runtime-") && $0.pathExtension == "jsonl" }.flatMap { file in
                ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line -> [String: Any]? in
                    guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let time = entry["date"] as? Double, time >= date.timeIntervalSinceReferenceDate else { return nil }
                    return entry
                }
            }
        }
    }

    private func validateDiskObservation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("playback-smoke-observer-" + UUID().uuidString)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 4096)))
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        try FileManager.default.removeItem(at: url)
        let probe = try command("/usr/sbin/lsof", ["-a", "-p", String(ProcessInfo.processInfo.processIdentifier), "+L1", "-Ffns"])
        XCTAssertTrue(diskFileSizes(probe.text).contains(4096), "The runner cannot observe open unlinked cache files: \(probe.text)")
    }

    private func command(_ path: String, _ arguments: [String]) throws -> (status: Int32, text: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
