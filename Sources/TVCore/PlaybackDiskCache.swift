import Foundation

/// Read-ahead for the video being played. The engine is the one actually reading the file, including after fallback.
public struct PlaybackDiskCache: Sendable {
    public static let sizesMB = [0, 150, 300, 500, 750, 1024, 2048, 4096, 6144, 10240, 20480]

    public static func key(_ engine: PlayerEngine, cellular: Bool) -> String {
        "player.diskCache.\(engine.rawValue).\(cellular ? "cellular" : "wifi")MB"
    }

    public static func title(_ size: Int) -> String {
        guard sizesMB.contains(size), size > 0 else { return L10n.text("Disabled") }
        return size < 1024 ? "\(size) MB" : "\(size / 1024) GB"
    }

    private let wifi: Int
    private let cellular: Int

    public init(for engine: PlayerEngine, defaults: UserDefaults = .standard) {
        func bytes(cellular: Bool) -> Int {
            let mb = defaults.integer(forKey: Self.key(engine, cellular: cellular))
            return Self.sizesMB.contains(mb) ? mb << 20 : 0
        }
        wifi = bytes(cellular: false)
        cellular = bytes(cellular: true)
        if wifi != cellular { _ = MusicNetworkPath.shared }
    }

    init(bytes: Int) {
        wifi = bytes
        cellular = bytes
    }

    public var enabled: Bool { wifi > 0 || cellular > 0 }

    /// Until the first path arrives, only use a budget allowed on either network.
    func capacity(expensive: Bool?) -> Int {
        guard let expensive else { return min(wifi, cellular) }
        return expensive ? cellular : wifi
    }

    var capacity: Int {
        wifi == cellular ? wifi : capacity(expensive: MusicNetworkPath.shared.current)
    }
}

/// A ring owned by one stream actor. The file grows on demand and is unlinked as soon as it opens, so closing
/// the last handle (also on process exit) returns the space. A write never extends the file past the chosen size.
final class PlaybackDiskFile {
    let capacity: Int
    private let file: FileHandle
    private let directory: URL
    private var untilSpaceCheck = 64 << 20
    private static let reserve = 256 << 20

    init?(capacity: Int, directory: URL = FileManager.default.temporaryDirectory) {
        guard capacity > 0, let available = DownloadLibrary.availableCapacity(at: directory),
              available - Int64(Self.reserve) >= Int64(capacity) else { return nil }
        self.directory = directory
        self.capacity = capacity
        let url = directory.appendingPathComponent("playback-" + UUID().uuidString)
        let manager = FileManager.default
        guard manager.createFile(atPath: url.path, contents: nil) else { return nil }
        do {
            file = try FileHandle(forUpdating: url)
            try manager.removeItem(at: url)
        } catch {
            try? manager.removeItem(at: url)
            return nil
        }
    }

    func write(_ data: Data, at position: Int) throws {
        guard data.count <= capacity else { throw CocoaError(.fileWriteOutOfSpace) }
        untilSpaceCheck -= data.count
        if untilSpaceCheck <= 0 {
            guard let available = DownloadLibrary.availableCapacity(at: directory), available >= Int64(Self.reserve) else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            untilSpaceCheck = 64 << 20
        }
        let offset = position % capacity
        let first = min(data.count, capacity - offset)
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: data.prefix(first))
        if first < data.count {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: data.dropFirst(first))
        }
    }

    func read(at position: Int, count: Int) throws -> Data {
        let offset = position % capacity
        let first = min(count, capacity - offset)
        try file.seek(toOffset: UInt64(offset))
        var bytes = try file.read(upToCount: first) ?? Data()
        if first < count {
            try file.seek(toOffset: 0)
            bytes.append(try file.read(upToCount: count - first) ?? Data())
        }
        guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }
}
