import Foundation
import Testing
@testable import TVCore

struct PlaybackDiskCacheTests {
    @Test func settingsAreIndependentAndReadingNeverChangesThem() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!PlaybackDiskCache(for: .avPlayer, defaults: defaults).enabled)
        defaults.set(10240, forKey: PlaybackDiskCache.key(.mpv))
        defaults.set(150, forKey: PlaybackDiskCache.key(.avPlayer))
        #expect(PlaybackDiskCache(for: .mpv, defaults: defaults).capacity == 10 << 30)
        #expect(PlaybackDiskCache(for: .avPlayer, defaults: defaults).capacity == 150 << 20)
        #expect(PlaybackDiskCache.title(10240) == "10 GB")
        defaults.set(-1, forKey: PlaybackDiskCache.key(.avPlayer))
        #expect(!PlaybackDiskCache(for: .avPlayer, defaults: defaults).enabled)
        #expect(defaults.integer(forKey: PlaybackDiskCache.key(.avPlayer)) == -1)
        #expect(defaults.integer(forKey: PlaybackDiskCache.key(.mpv)) == 10240)
    }

    @Test func diskWrapsAndLeavesNoNamedFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try #require(PlaybackDiskFile(capacity: 8, directory: directory))
        try disk.write(Data(0..<8), at: 0)
        try disk.write(Data(14..<19), at: 14)
        #expect(try disk.read(at: 14, count: 5) == Data(14..<19))
        #expect(try disk.read(at: 3, count: 3) == Data(3..<6))
        #expect(throws: CocoaError.self) { try disk.write(Data(count: 9), at: 0) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(PlaybackDiskFile(capacity: Int.max, directory: directory) == nil)
    }
}
