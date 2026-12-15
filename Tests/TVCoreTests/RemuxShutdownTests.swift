import Foundation
import Testing
@testable import TVCore

struct RemuxShutdownTests {
    @Test func anUnstartedSessionClosesOnceAndEveryWaiterIncludesCleanup() async {
        let source = RemuxClosingSource()
        defer { source.releaseClose() }
        let session = RemuxSession(source: source, device: .init(hdr: false))
        session.close()
        session.close()
        #expect(await Self.until { source.closeCalls == 1 })

        let first = Task {
            source.beginWait()
            await session.closeAndWait()
            source.finishWait()
        }
        let second = Task {
            source.beginWait()
            await session.closeAndWait()
            source.finishWait()
        }
        defer { first.cancel(); second.cancel() }
        #expect(await Self.until { source.startedWaits == 2 })
        first.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.completedWaits.isEmpty)
        await #expect(throws: CancellationError.self) { try await session.open() }

        source.releaseClose()
        #expect(await Self.until { source.completedWaits.count == 2 })
        #expect(source.completedWaits == [true, true])
        session.close()
        #expect(source.closeCalls == 1)
    }

    @Test func aStoppedFileRemainsAvailableToWaitForUntilItsSourceCloses() async throws {
        let source = try Self.fileSource()
        let session = RemuxSession(source: source, device: .init(hdr: false))
        defer { session.close(); source.releaseClose() }
        try await session.open()
        #expect(session.master.contains("#EXTM3U"))

        let store = RemuxStore()
        store.add(session)
        #expect(store.stop(session.id) === session)
        #expect(!store.contains(session.id))
        #expect(await Self.until { source.closeCalls == 1 })
        let closing = try #require(store.stop(session.id))
        #expect(closing === session)
        let waiter = Task {
            source.beginWait()
            await closing.closeAndWait()
            source.finishWait()
        }
        defer { waiter.cancel() }
        #expect(await Self.until { source.startedWaits == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.completedWaits.isEmpty)

        source.releaseClose()
        #expect(await Self.until { source.completedWaits == [true] })
        #expect(await Self.until { store.stop(session.id) == nil })
        #expect(source.closeCalls == 1)
    }

    @Test func aFailedOpenFinishesClosingItsSourceBeforeItThrows() async {
        let source = RemuxClosingSource(data: Data([0x1A, 0x45, 0xDF, 0xA3, 0, 0, 0, 0]))
        defer { source.releaseClose() }
        let opening = Task {
            await #expect(throws: (any Error).self) {
                _ = try await Remux.open(source, subtitles: [], headers: [:], session: .shared, translator: nil,
                                         device: .init(hdr: false))
            }
            source.finishWait()
        }
        defer { opening.cancel() }
        #expect(await Self.until { source.closeCalls == 1 })
        #expect(source.completedWaits.isEmpty)

        source.releaseClose()
        #expect(await Self.until { source.completedWaits == [true] })
        #expect(source.closeCalls == 1)
    }

    @Test func waitingForAHandedOffSessionLeavesItsSourceForTheNewOwner() async throws {
        let source = try Self.fileSource()
        let session = RemuxSession(source: source, device: .init(hdr: false))
        defer { session.close(); source.releaseClose() }
        try await session.open()
        let handedOff = session.handOff()
        let waiter = Task {
            await session.closeAndWait()
            source.finishWait()
        }
        defer { waiter.cancel() }
        #expect(await Self.until { source.completedWaits == [false] })
        #expect(source.closeCalls == 0)
        #expect(try await handedOff.read(at: 0, count: 4) == Data([0x1A, 0x45, 0xDF, 0xA3]))
        source.releaseClose()
        await handedOff.close()
        #expect(source.closeCalls == 1)
    }

    private static func fileSource() throws -> RemuxClosingSource {
        let url = try #require(Bundle.module.url(forResource: "remux-copy", withExtension: "mkv", subdirectory: "Fixtures"))
        return RemuxClosingSource(data: try Data(contentsOf: url))
    }

    /// Keep regression failures bounded, including a missing close continuation.
    private static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class RemuxClosingSource: RemuxSource, @unchecked Sendable {
    private let data: Data
    private let lock = NSLock()
    private var calls = 0
    private var released = false
    private var closed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var started = 0
    private var completed: [Bool] = []

    init(data: Data = Data()) { self.data = data }
    var length: Int64 { Int64(data.count) }
    var transfer: (received: Int64, host: String?)? { nil }
    var closeCalls: Int { lock.withLock { calls } }
    var startedWaits: Int { lock.withLock { started } }
    var completedWaits: [Bool] { lock.withLock { completed } }

    func read(at offset: Int64, count: Int) async throws -> Data {
        guard !lock.withLock({ closed }) else { throw CancellationError() }
        guard offset >= 0, offset < length, count > 0 else { return Data() }
        let start = Int(offset)
        return data.subdata(in: start..<(start + min(count, data.count - start)))
    }

    func close() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock {
                calls += 1
                if released { return true }
                waiting.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
        lock.withLock { closed = true }
    }

    func releaseClose() {
        let continuations = lock.withLock {
            released = true
            defer { waiting = [] }
            return waiting
        }
        continuations.forEach { $0.resume() }
    }

    func beginWait() { lock.withLock { started += 1 } }
    func finishWait() { lock.withLock { completed.append(closed) } }
}
