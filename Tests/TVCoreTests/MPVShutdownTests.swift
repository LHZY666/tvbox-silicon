import AVFoundation
import Foundation
import Testing
@testable import TVCore

@MainActor
struct MPVShutdownTests {
    @Test func waitersIncludeAnEarlierStopAndCloseTheSourceOnce() async {
        let source = ClosingSource()
        defer { source.releaseClose() }
        let player = MPVPlayer(layer: AVSampleBufferDisplayLayer())
        // Register a source without starting libmpv, so this checks cleanup without a video output or GPU.
        player.load(source, name: "test.mp4")
        player.stop()
        player.stop()
        #expect(await Self.until { source.closeCalls == 1 })

        let first = Task {
            source.beginWait()
            await player.stopAndWait()
            source.finishWait()
        }
        let second = Task {
            source.beginWait()
            await player.stopAndWait()
            source.finishWait()
        }
        defer { first.cancel(); second.cancel() }
        #expect(await Self.until { source.startedWaits == 2 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.completedWaits.isEmpty)

        source.releaseClose()
        #expect(await Self.until { source.completedWaits.count == 2 })
        #expect(source.completedWaits == [true, true])
        player.stop()
        #expect(source.closeCalls == 1)
    }

    @Test func cancellingAWaiterStillWaitsForTheSourceToClose() async {
        let source = ClosingSource()
        defer { source.releaseClose() }
        let player = MPVPlayer(layer: AVSampleBufferDisplayLayer())
        player.load(source, name: "test.mp4")
        let waiter = Task {
            source.beginWait()
            await player.stopAndWait()
            source.finishWait()
        }
        defer { waiter.cancel() }
        #expect(await Self.until { source.closeCalls == 1 && source.startedWaits == 1 })
        waiter.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.completedWaits.isEmpty)

        source.releaseClose()
        #expect(await Self.until { source.completedWaits.count == 1 })
        #expect(source.completedWaits == [true])
        #expect(source.closeCalls == 1)
    }

    /// A failed cleanup assertion must finish the test and release the source gate.
    private static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class ClosingSource: RemuxSource, @unchecked Sendable {
    let length: Int64 = 1
    var transfer: (received: Int64, host: String?)? { nil }
    private let lock = NSLock()
    private var calls = 0
    private var released = false
    private var closed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var started = 0
    private var completed: [Bool] = []

    var closeCalls: Int { lock.withLock { calls } }
    var startedWaits: Int { lock.withLock { started } }
    var completedWaits: [Bool] { lock.withLock { completed } }

    func read(at offset: Int64, count: Int) async throws -> Data { Data() }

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
