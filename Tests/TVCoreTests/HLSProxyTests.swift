import Foundation
import Testing
@testable import TVCore

/// The proxy against a stand-in upstream (`HLSUpstream`, answering `http://hlsproxy.test/...` for the shared session).
@Suite(.serialized) struct HLSProxyTests {
    private static let ts: Data = {
        var data = Data()
        for index in 0..<600 { data.append(0x47); data.append(contentsOf: [UInt8](repeating: UInt8(index % 251), count: 187)) }
        return data
    }()
    private static let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 7, count: 300)
    private let loopback = URLSession(configuration: .ephemeral)

    private func playlist(_ segment: String) -> Data {
        Data("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nhttp://hlsproxy.test/\(segment)\n#EXT-X-ENDLIST\n".utf8)
    }
    private func get(_ url: URL, range: String? = nil, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let range { request.setValue("bytes=" + range, forHTTPHeaderField: "Range") }
        let (data, response) = try await loopback.data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
    }
    private func segmentAddress(in playlist: Data) throws -> URL {
        try #require(segmentAddresses(in: playlist).first)
    }
    private func segmentAddresses(in playlist: Data) -> [URL] {
        String(decoding: playlist, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasPrefix("http://127.0.0.1") }.compactMap { URL(string: String($0)) }
    }
    private func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<250 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await condition())
    }

    @Test func detectsTransportStreamAfterAnUnalignedPrefix() {
        // A connection may begin between packets, and the prefix can itself contain a misleading sync byte.
        let bytes = Data([0x12, 0x47, 0x34]) + Self.ts.prefix(1021)
        #expect(HLSProxy.binary(bytes) == "mpeg-ts")
        #expect(PlaybackRescue.sniff(bytes) == .transportStream)
        for size in 0...4 {
            #expect(PlaybackRescue.sniff(Data(repeating: 0x47, count: size)) != .transportStream)
        }
    }

    /// An `.m3u8` address that sends an endless MPEG-TS stream: given up on at its first kilobyte, not read on.
    /// The stand-in's stream never ends and never goes quiet, so nothing but giving up on its first bytes returns
    /// `notPlaylist`: reading on would wait for an end that never comes, and the start's time budget would end it
    /// as a timeout (30 s, 45 s), not as this. No clock is read; the time limit only keeps a broken proxy from
    /// hanging the run.
    @Test(.timeLimit(.minutes(2))) func endlessStreamIsGivenUpOnAtOnce() async throws {
        for patience in [HLSProxy.Patience.retry, .opening] {
            let id = HLSUpstream.add(["/endless/index.m3u8": .endless(Self.ts)])
            let proxy = HLSProxy(headers: [:])
            await #expect(throws: HLSProxy.Failure.notPlaylist("mpeg-ts")) {
                _ = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/endless/index.m3u8")!, patience: patience)
            }
            // And the transfer was stopped, not left running into memory.
            #expect(await HLSUpstream.stopped(id))
        }
    }

    @Test(.timeLimit(.minutes(2))) func optionalAdFilteringGivesRawStreamsBackToThePlayer() async throws {
        let id = HLSUpstream.add(["/endless/index.m3u8": .endless(Self.ts)])
        let proxy = HLSProxy(headers: [:])
        await #expect(throws: HLSProxy.Failure.notPlaylist("mpeg-ts")) {
            _ = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/endless/index.m3u8")!, patience: .adFiltering)
        }
        #expect(await HLSUpstream.stopped(id))
    }

    @Test func optionalAdFilteringPreservesUpstreamRefusal() async throws {
        let id = HLSUpstream.add([:])
        let proxy = HLSProxy(headers: [:])
        await #expect(throws: HLSProxy.Failure.status(404)) {
            _ = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/missing.m3u8")!, patience: .adFiltering)
        }
    }

    @Test func optionalPlaybackRequiresAnHLSResponse() async throws {
        let id = HLSUpstream.add(["/index.m3u8": .body(Data("<html>Not a video</html>".utf8), "text/html")])
        let proxy = HLSProxy(headers: [:])
        await #expect(throws: HLSProxy.Failure.notPlaylist("non-HLS response")) {
            _ = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!, patience: .playback)
        }
    }

    @Test func optionalFilteringTimesOutStalledRootAndRendition() async throws {
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nvariant.m3u8\n".utf8)
        let id = HLSUpstream.add(["/slow.m3u8": .body(master, mime, delay: .seconds(10)),
                                  "/master.m3u8": .body(master, mime),
                                  "/variant.m3u8": .body(master, mime, delay: .seconds(10))])
        let root = HLSProxy(headers: [:])
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await root.start(url: URL(string: "http://hlsproxy.test/\(id)/slow.m3u8")!, patience: .adFiltering)
        }
        #expect(start.duration(to: .now) < .seconds(5))
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!, patience: .adFiltering)
        let variant = try segmentAddress(in: try await get(address).0)
        let renditionStart = ContinuousClock.now
        let (_, response) = try await get(variant)
        #expect(response.statusCode >= 500)
        #expect(renditionStart.duration(to: .now) < .seconds(5))
        await proxy.stop()
    }

    @Test func selectedMediaPlaylistIsCleanedWithoutDownloadingItTwice() async throws {
        let id = HLSUpstream.add([:])
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nunused.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nselected.m3u8\n".utf8)
        let film = (0..<25).map { "#EXTINF:10,\nfilm/part\($0).ts\n" }.joined()
        let selected = Data(("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nads/intro.ts\n#EXT-X-DISCONTINUITY\n"
                             + film + "#EXT-X-ENDLIST\n").utf8)
        HLSUpstream.set(id, ["/master.m3u8": .body(master, mime), "/selected.m3u8": .body(selected, mime),
                             "/unused.m3u8": .body(playlist("unused.ts"), mime)])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!, patience: .adFiltering)
        #expect(try await get(address, method: "HEAD").1.statusCode == 200)
        let localMaster = try await get(address).0
        #expect(HLSUpstream.sent(id) == master.count)
        let variants = String(decoding: localMaster, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }
        let variant = try #require(variants.last.flatMap { URL(string: String($0)) })
        #expect(try await get(variant, method: "HEAD").1.statusCode == 200)
        let (body, response) = try await get(variant)
        #expect(response.statusCode == 200)
        #expect(String(decoding: body, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("#EXTINF:") }.count == 25)
        #expect(HLSUpstream.sent(id) == master.count + selected.count)
        await proxy.stop()
    }

    @Test func simultaneousHeadAndGetShareTheFirstRenditionRequest() async throws {
        let id = HLSUpstream.add([:])
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nvariant.m3u8\n".utf8)
        let media = playlist("segment.ts")
        HLSUpstream.set(id, ["/master.m3u8": .body(master, mime), "/variant.m3u8": .body(media, mime, delay: .milliseconds(150))])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!, patience: .adFiltering)
        let variant = try segmentAddress(in: try await get(address).0)
        async let head = get(variant, method: "HEAD")
        async let body = get(variant)
        let (headResponse, bodyResponse) = try await (head, body)
        #expect(headResponse.1.statusCode == 200 && bodyResponse.1.statusCode == 200)
        #expect(HLSUpstream.sent(id) == master.count + media.count)
        await proxy.stop()
    }

    /// A certificate the system refused reaches AVPlayer as 495, not 502, and its code is in the stats.
    @Test func certificateFailureIsTold() async throws {
        let id = HLSUpstream.add(["/tls/index.m3u8": .failure(URLError(.serverCertificateUntrusted))])
        let url = URL(string: "http://hlsproxy.test/\(id)/tls/index.m3u8")!
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: url)
        let (_, response) = try await get(address)
        #expect(response.statusCode == 495)
        #expect(proxy.stats.snapshot.code == URLError.Code.serverCertificateUntrusted.rawValue)
        #expect(HLSProxy.certificate(proxy.stats.snapshot.code))
        await proxy.stop()
        await #expect(throws: URLError.self) { _ = try await HLSProxy(headers: [:]).start(url: url, patience: .retry) }
    }

    @Test func masterOnlyFetchesTheVariantThePlayerRequests() async throws {
        let id = HLSUpstream.add([:])
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("""
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=1000000
            chosen.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=2000000
            unused.m3u8

            """.utf8)
        let chosen = playlist("\(id)/chosen.ts")
        let unused = playlist("\(id)/unused.ts")
        HLSUpstream.set(id, ["/master.m3u8": .body(master, mime), "/chosen.m3u8": .body(chosen, mime),
                             "/unused.m3u8": .body(unused, mime)])
        let proxy = HLSProxy(headers: [:])
        let url = URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!
        let address = try await proxy.start(url: url)
        #expect(HLSUpstream.sent(id) == master.count)
        let localMaster = try await get(address).0
        let variant = try segmentAddress(in: localMaster)
        let (body, response) = try await get(variant)
        #expect(response.statusCode == 200)
        #expect(try segmentAddress(in: body).pathExtension == "ts")
        #expect(HLSUpstream.sent(id) == master.count + chosen.count)
        await proxy.stop()

        let recovery = HLSProxy(headers: [:])
        _ = try await recovery.start(url: url, patience: .retryRenditions)
        #expect(HLSUpstream.sent(id) == 2 * (master.count + chosen.count) + unused.count)
        await recovery.stop()
    }

    /// A playlist with CRLF line ends: its addresses are asked for without the `\r`, which Foundation would send as
    /// `%0D` and a signing server refuses (#6295).
    @Test func carriageReturnsStayOutOfAddresses() async throws {
        let id = HLSUpstream.add([:])
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\r\n#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=2084544\r\n01.m3u8\r\n".utf8)
        let media = Data("#EXTM3U\r\n#EXT-X-TARGETDURATION:10\r\n#EXTINF:10,\r\ns0.ts\r\n".utf8)
        HLSUpstream.set(id, ["/index.m3u8": .body(master, mime), "/01.m3u8": .body(media, mime), "/s0.ts": .body(Self.ts, "video/mp2t")])
        let origin = URL(string: "http://hlsproxy.test/\(id)/index.m3u8?token=1")!
        #expect(HLSProxy.addresses(in: String(decoding: master, as: UTF8.self), origin: origin).map(\.url.lastPathComponent) == ["01.m3u8"])
        // The tags keep their own line ends, so the lines are read as AVPlayer reads them.
        func local(in playlist: Data) throws -> URL {
            let line = try #require(String(decoding: playlist, as: UTF8.self).components(separatedBy: .newlines).first { $0.hasPrefix("http://127.0.0.1") })
            return try #require(URL(string: line))
        }
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: origin)
        let variant = try local(in: try await get(address).0)
        let (body, response) = try await get(variant)
        #expect(response.statusCode == 200)
        let (segment, answer) = try await get(try local(in: body))
        #expect(answer.statusCode == 200 && segment == Self.ts)
        await proxy.stop()
    }

    /// After its listener is taken back, the same stream listens again on a new port, with the same names.
    @Test func listensAgain() async throws {
        let id = HLSUpstream.add(["/index.m3u8": .body(playlist("none/s0.ts"), "application/vnd.apple.mpegurl")])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        #expect(proxy.serves(address) && !proxy.serves(URL(string: "http://127.0.0.1:1/other/x.m3u8")!))
        let fresh = try await proxy.relisten(address)
        #expect(fresh.lastPathComponent == address.lastPathComponent && fresh.port != address.port && proxy.serves(fresh))
        let (body, response) = try await get(fresh)
        #expect(response.statusCode == 200 && String(decoding: body, as: UTF8.self).contains("#EXTINF"))
        await #expect(throws: (any Error).self) { _ = try await get(address) }
        await proxy.stop()
    }

    @Test func completedDiskPrefetchServesRepeatedRanges() async throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n#EXT-X-ENDLIST\n"
        let id = HLSUpstream.add(["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl"),
                                  "/a.ts": .body(Self.ts, "video/mp2t"),
                                  "/b.ts": .body(Self.ts, "video/mp2t", delay: .milliseconds(200))])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let playlist = try await get(address).0
        let segments = segmentAddresses(in: playlist)
        try #require(segments.count == 2)
        _ = try await get(segments[0])
        #expect(HLSUpstream.sent(id) == text.utf8.count + Self.ts.count)
        // A queued item becomes current after the first segment.
        await proxy.useDiskCache(PlaybackDiskCache(bytes: Self.ts.count))
        try await eventually { await proxy.cachedSegmentCount == 1 }
        let (part, response) = try await get(segments[1], range: "10-39")
        #expect(response.statusCode == 206 && part == Self.ts[10..<40])
        let (suffix, suffixResponse) = try await get(segments[1], range: "-20")
        #expect(suffixResponse.statusCode == 206 && suffix == Self.ts.suffix(20))
        #expect(suffixResponse.value(forHTTPHeaderField: "Content-Range") == "bytes \(Self.ts.count - 20)-\(Self.ts.count - 1)/\(Self.ts.count)")
        let (empty, outside) = try await get(segments[1], range: "\(Self.ts.count)-")
        #expect(outside.statusCode == 416 && empty.isEmpty)
        #expect(outside.value(forHTTPHeaderField: "Content-Range") == "bytes */\(Self.ts.count)")
        let whole = try await get(segments[1]).0
        #expect(whole == Self.ts)
        #expect(HLSUpstream.sent(id) == text.utf8.count + 2 * Self.ts.count)
        await proxy.stop()
    }

    /// A segment whose tail is still arriving must supply its first bytes when playback catches up.
    @Test(.timeLimit(.minutes(1))) func pendingDiskPrefetchYieldsToStreamingDemand() async throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n#EXT-X-ENDLIST\n"
        let id = HLSUpstream.add(["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl"),
                                  "/a.ts": .body(Self.ts, "video/mp2t"), "/b.ts": .endless(Self.ts)])
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 1 << 20))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let segments = segmentAddresses(in: try await get(address).0)
        try #require(segments.count == 2)
        _ = try await get(segments[0])
        try await eventually { HLSUpstream.started(id, path: "/b.ts") == 1 }
        var request = URLRequest(url: segments[1])
        request.timeoutInterval = 3
        let (stream, response) = try await loopback.bytes(for: request)
        defer { stream.task.cancel() }
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        var bytes = stream.makeAsyncIterator()
        #expect(try await bytes.next() == 0x47)
        #expect(HLSUpstream.started(id, path: "/b.ts") == 2)
        try await eventually { HLSUpstream.stopped(id, path: "/b.ts") }
        await proxy.stop()
    }

    @Test func sharedSegmentCancelsAmbiguousRenditionReadAhead() async throws {
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nb.m3u8\n".utf8)
        let a = Data("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nshared.ts\n#EXTINF:10,\na1.ts\n#EXT-X-ENDLIST\n".utf8)
        let b = Data("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nshared.ts\n#EXTINF:10,\nb1.ts\n#EXTINF:10,\nb2.ts\n#EXT-X-ENDLIST\n".utf8)
        let id = HLSUpstream.add(["/master.m3u8": .body(master, mime), "/a.m3u8": .body(a, mime), "/b.m3u8": .body(b, mime),
                                  "/shared.ts": .body(Self.ts, "video/mp2t"), "/a1.ts": .endless(Self.ts),
                                  "/b1.ts": .body(Self.ts, "video/mp2t"), "/b2.ts": .body(Self.ts, "video/mp2t")])
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 1 << 20))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!)
        let renditions = segmentAddresses(in: try await get(address).0)
        try #require(renditions.count == 2)
        let first = try segmentAddress(in: try await get(renditions[0]).0)
        _ = try await get(first)
        try await eventually { HLSUpstream.started(id, path: "/a1.ts") == 1 }
        let second = segmentAddresses(in: try await get(renditions[1]).0)
        try #require(second.count == 3 && second[0] == first)
        try await eventually { HLSUpstream.stopped(id, path: "/a1.ts") }
        _ = try await get(second[0])
        #expect(await proxy.cachedSegmentCount == 0)
        #expect(HLSUpstream.started(id, path: "/a1.ts") == 1 && HLSUpstream.started(id, path: "/b1.ts") == 0)
        // A later, unique URI identifies the selected rendition and can read its following segment ahead.
        _ = try await get(second[1])
        try await eventually { await proxy.cachedSegmentCount == 1 }
        #expect(try await get(second[2]).0 == Self.ts)
        #expect(HLSUpstream.started(id, path: "/b2.ts") == 1)
        await proxy.stop()
    }

    @Test func diskRingWrapKeepsUnreadSegmentsIntact() async throws {
        let bodies = [10, 80, 60, 20, 50].enumerated().map { Data(repeating: UInt8(65 + $0.offset), count: $0.element) }
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n" + bodies.indices.map { "#EXTINF:10,\ns\($0).ts\n" }.joined() + "#EXT-X-ENDLIST\n"
        var replies: [String: HLSUpstream.Reply] = ["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl")]
        for index in bodies.indices { replies["/s\(index).ts"] = .body(bodies[index], "video/mp2t") }
        let id = HLSUpstream.add(replies)
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 150))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let segments = segmentAddresses(in: try await get(address).0)
        try #require(segments.count == bodies.count)
        #expect(try await get(segments[0]).0 == bodies[0])
        try await eventually { await proxy.cachedSegmentCount == 2 }
        #expect(try await get(segments[1]).0 == bodies[1])
        #expect(try await get(segments[2]).0 == bodies[2])
        // The 20-byte fourth segment crosses the ring boundary at byte 150.
        try await eventually { await proxy.cachedSegmentCount == 3 }
        #expect(try await get(segments[2]).0 == bodies[2])
        #expect(try await get(segments[3]).0 == bodies[3])
        #expect(try await get(segments[4]).0 == bodies[4])
        #expect(HLSUpstream.started(id, path: "/s2.ts") == 1)
        await proxy.stop()
    }

    @Test func diskCacheSeeksReadTheRequestedSegmentsAfterWrapping() async throws {
        let bodies = (0..<9).map { Data(repeating: UInt8(65 + $0), count: 64) }
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n" + bodies.indices.map { "#EXTINF:10,\ns\($0).ts\n" }.joined() + "#EXT-X-ENDLIST\n"
        var replies: [String: HLSUpstream.Reply] = ["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl")]
        for index in bodies.indices { replies["/s\(index).ts"] = .body(bodies[index], "video/mp2t") }
        let id = HLSUpstream.add(replies)
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 128))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let segments = segmentAddresses(in: try await get(address).0)
        try #require(segments.count == bodies.count)
        #expect(try await get(segments[0]).0 == bodies[0])
        try await eventually { await proxy.cachedSegmentCount == 2 }
        #expect(try await get(segments[1]).0 == bodies[1])
        for index in 2...3 {
            #expect(try await get(segments[index]).0 == bodies[index])
            try await eventually {
                let cached = await proxy.cachedSegmentCount
                return cached == 2 && HLSUpstream.started(id, path: "/s\(index + 1).ts") == 1
            }
        }
        // Segments 3 and 4 now occupy the bytes previously used by segments 1 and 2.
        #expect(try await get(segments[1]).0 == bodies[1])
        try await eventually {
            let cached = await proxy.cachedSegmentCount
            return cached == 2 && HLSUpstream.started(id, path: "/s3.ts") == 2
        }
        #expect(try await get(segments[2]).0 == bodies[2])
        #expect(HLSUpstream.started(id, path: "/s1.ts") == 2)
        #expect(HLSUpstream.started(id, path: "/s2.ts") == 2)
        // A forward seek beyond the prefetched window starts a new window at the requested segment.
        #expect(try await get(segments[7]).0 == bodies[7])
        try await eventually { await proxy.cachedSegmentCount == 1 }
        #expect(try await get(segments[8]).0 == bodies[8])
        #expect(HLSUpstream.started(id, path: "/s8.ts") == 1)
        await proxy.stop()
    }

    @Test(arguments: [false, true]) func liveOwnershipClearsDiskCacheForKnownSegments(sharedPlaylist: Bool) async throws {
        let mime = "application/vnd.apple.mpegurl"
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nvod.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nlive.m3u8\n".utf8)
        let media = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nshared.ts\n#EXTINF:10,\ncached.ts\n#EXTINF:10,\npending.ts\n#EXTINF:10,\nlater.ts\n"
        let fresh = Data(repeating: 0x43, count: 64)
        var replies: [String: HLSUpstream.Reply] = [
            "/master.m3u8": .body(master, mime),
            "/vod.m3u8": .body(Data((media + "#EXT-X-ENDLIST\n").utf8), mime),
            "/live.m3u8": .body(Data(media.utf8), mime),
            "/shared.ts": .body(Self.ts, "video/mp2t"),
            "/cached.ts": .body(Data(repeating: 0x42, count: 64), "video/mp2t"),
            "/pending.ts": .endless(Self.ts),
            "/later.ts": .body(Self.ts, "video/mp2t")
        ]
        let id = HLSUpstream.add(replies)
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 1 << 20))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/master.m3u8")!)
        let renditions = segmentAddresses(in: try await get(address).0)
        try #require(renditions.count == 2)
        let original = segmentAddresses(in: try await get(renditions[0]).0)
        try #require(original.count == 4)
        #expect(try await get(original[0]).0 == Self.ts)
        try await eventually {
            let cached = await proxy.cachedSegmentCount
            return cached == 1 && HLSUpstream.started(id, path: "/pending.ts") == 1
        }
        // Either the same playlist loses ENDLIST, or a live rendition claims the same segment URLs.
        replies["/cached.ts"] = .body(fresh, "video/mp2t")
        if !sharedPlaylist { replies["/vod.m3u8"] = .body(Data(media.utf8), mime) }
        HLSUpstream.set(id, replies)
        let live = try await get(renditions[sharedPlaylist ? 1 : 0]).0
        let segments = segmentAddresses(in: live)
        try #require(segments == original)
        #expect(!String(decoding: live, as: UTF8.self).contains("#EXT-X-ENDLIST"))
        try await eventually { HLSUpstream.stopped(id, path: "/pending.ts") }
        #expect(await proxy.cachedSegmentCount == 0)
        #expect(try await get(segments[0]).0 == Self.ts)
        #expect(try await get(segments[1]).0 == fresh)
        try await Task.sleep(for: .milliseconds(250))
        #expect(await proxy.cachedSegmentCount == 0)
        #expect(HLSUpstream.started(id, path: "/cached.ts") == 2)
        #expect(HLSUpstream.started(id, path: "/pending.ts") == 1)
        #expect(HLSUpstream.started(id, path: "/later.ts") == 0)
        await proxy.stop()
    }

    @Test func stoppingCancelsPendingDiskReadAhead() async throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n#EXT-X-ENDLIST\n"
        let id = HLSUpstream.add(["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl"),
                                  "/a.ts": .body(Self.ts, "video/mp2t"), "/b.ts": .endless(Self.ts)])
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 1 << 20))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        _ = try await get(try segmentAddress(in: try await get(address).0))
        try await eventually { HLSUpstream.started(id, path: "/b.ts") == 1 }
        await proxy.stop()
        try await eventually { HLSUpstream.stopped(id, path: "/b.ts") }
        #expect(await proxy.cachedSegmentCount == 0)
    }

    @Test func livePlaylistNeverReadsAheadOnDisk() async throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n"
        let id = HLSUpstream.add(["/index.m3u8": .body(Data(text.utf8), "application/vnd.apple.mpegurl"),
                                  "/a.ts": .body(Self.ts, "video/mp2t"), "/b.ts": .body(Self.ts, "video/mp2t")])
        let proxy = HLSProxy(headers: [:])
        await proxy.useDiskCache(PlaybackDiskCache(bytes: 1 << 20))
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let first = try segmentAddress(in: try await get(address).0)
        _ = try await get(first)
        try await Task.sleep(for: .milliseconds(250))
        #expect(HLSUpstream.sent(id) == text.utf8.count + Self.ts.count)
        await proxy.stop()
    }

    /// A segment is passed on as it comes: the picture before it dropped, its length told shortened, a byte range
    /// cut from it when the server sent the whole file.
    @Test func segmentsArePassedOn() async throws {
        let id = HLSUpstream.add([:])
        HLSUpstream.set(id, ["/index.m3u8": .body(playlist("\(id)/s0.ts"), "application/vnd.apple.mpegurl"),
                             "/s0.ts": .body(Self.picture + Self.ts, "image/png")])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/index.m3u8")!)
        let segment = try segmentAddress(in: try await get(address).0)
        let (whole, response) = try await get(segment)
        #expect(response.statusCode == 200 && whole == Self.ts)
        #expect(response.value(forHTTPHeaderField: "Content-Length") == "\(Self.ts.count)")
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "video/mp2t")
        let (part, partial) = try await get(segment, range: "70000-70999")
        #expect(partial.statusCode == 206 && part == Self.ts[70000..<71000])
        #expect(partial.value(forHTTPHeaderField: "Content-Range") == "bytes 70000-70999/\(Self.ts.count)")
        #expect(await proxy.repairs.contains("image-header"))
        await proxy.stop()
    }

    /// A live stream's names don't pile up for as long as it plays (#3783): segments that left the window are forgotten
    /// once `retiredLimit` more have, while the names in the window stay the same from one reload to the next.
    @Test func liveNamesAreForgottenBehindTheWindow() async throws {
        let id = HLSUpstream.add([:])
        let signature = String(repeating: "s", count: 300)
        func live(_ first: Int) -> HLSUpstream.Reply {
            var text = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
            for number in first..<(first + 5) { text += "#EXTINF:2,\nhttp://hlsproxy.test/\(id)/seg\(number).ts?sign=\(signature)\(number)\n" }
            return .body(Data(text.utf8), "application/vnd.apple.mpegurl")
        }
        HLSUpstream.set(id, ["/live.m3u8": live(0)])
        let proxy = HLSProxy(headers: [:])
        let address = try await proxy.start(url: URL(string: "http://hlsproxy.test/\(id)/live.m3u8")!)
        let first = try segmentAddress(in: try await get(address).0)
        var latest = first
        for number in 1...(HLSProxy.retiredLimit + 600) {
            HLSUpstream.set(id, ["/live.m3u8": live(number)])
            let listed = try segmentAddress(in: try await get(address).0)
            latest = listed
        }
        // The playlist, its window and the retired names, not one name per segment ever listed.
        #expect(await proxy.routeCount <= 1 + 5 + HLSProxy.retiredLimit)
        #expect(try await get(first).1.statusCode == 404)
        HLSUpstream.set(id, ["/live.m3u8": live(HLSProxy.retiredLimit + 600)])
        #expect(try segmentAddress(in: try await get(address).0) == latest)
        await proxy.stop()
    }

    @Test func streamsAreToldFromText() {
        #expect(HLSProxy.binary(Self.ts) == "mpeg-ts")
        #expect(HLSProxy.binary(Data("FLV".utf8) + Data([1, 5, 0, 0, 0, 9])) == "flv")
        #expect(HLSProxy.binary(Data([0, 0, 0, 0x20]) + Data("ftypisom".utf8)) == "mp4")
        #expect(HLSProxy.binary(Data("#EXTM3U\n#EXT-X-TARGETDURATION:10\n".utf8)) == nil)
        #expect(HLSProxy.binary(Data("<br />\n<b>Notice</b>\n#EXTM3U\n".utf8)) == nil)
        #expect(HLSProxy.startsPlaylist(Data([0xEF, 0xBB, 0xBF]) + Data("#EXTM3U\n".utf8)))
        #expect(!HLSProxy.startsPlaylist(Self.ts))
        #expect(HLSProxy.gatewayStatus(for: URLError(.serverCertificateHasUnknownRoot)) == 495)
        #expect(HLSProxy.gatewayStatus(for: URLError(.secureConnectionFailed)) == 495)
        #expect(HLSProxy.gatewayStatus(for: URLError(.cannotConnectToHost)) == 502)
    }
}

/// A stand-in upstream for `URLSession.shared`, for host `hlsproxy.test` only: `/<id>/<path>` answers from the routes
/// added under `id`.
final class HLSUpstream: URLProtocol, @unchecked Sendable {
    /// `endless` sends its data, then one more MPEG-TS packet every 20 ms until the client stops it: it never ends and
    /// never goes quiet (so no idle timeout fires), and it can't outrun a slow reader into memory.
    enum Reply { case body(Data, String, delay: DispatchTimeInterval = .milliseconds(0)), endless(Data), failure(URLError) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: [String: Reply]] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var stops: Set<String> = []
    nonisolated(unsafe) private static var startsByPath: [String: [String: Int]] = [:]
    nonisolated(unsafe) private static var stopsByPath: [String: Set<String>] = [:]
    private static let registered: Void = { URLProtocol.registerClass(HLSUpstream.self) }()
    private let stopped = NSLock()
    nonisolated(unsafe) private var running = true
    nonisolated(unsafe) private var id = ""

    static func add(_ replies: [String: Reply]) -> String {
        _ = registered
        let id = UUID().uuidString
        lock.withLock { routes[id] = replies; counts[id] = 0 }
        return id
    }
    static func set(_ id: String, _ replies: [String: Reply]) { lock.withLock { routes[id] = replies } }
    static func sent(_ id: String) -> Int { lock.withLock { counts[id] ?? 0 } }
    static func started(_ id: String, path: String) -> Int { lock.withLock { startsByPath[id]?[path] ?? 0 } }
    static func stopped(_ id: String, path: String) -> Bool { lock.withLock { stopsByPath[id]?.contains(path) == true } }
    /// Whether a client stopped a transfer of `id` (waiting up to 30 s for URLSession to say so; it does it on its
    /// own queue, after the task was cancelled).
    static func stopped(_ id: String) async -> Bool {
        for _ in 0..<600 {
            if lock.withLock({ stops.contains(id) }) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "hlsproxy.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let parts = url.path.split(separator: "/", maxSplits: 1)
        let id = parts.first.map(String.init) ?? ""
        stopped.withLock { self.id = id }
        let path = "/" + (parts.count > 1 ? String(parts[1]) : "")
        Self.lock.withLock { Self.startsByPath[id, default: [:]][path, default: 0] += 1 }
        guard let reply = Self.lock.withLock({ Self.routes[id]?[path] }) else {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self); return
        }
        switch reply {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .body(let data, let mime, let delay):
            if delay == .milliseconds(0) { send(data, mime: mime, url: url, id: id) }
            else { DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.send(data, mime: mime, url: url, id: id) } }
        case .endless(let chunk):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/vnd.apple.mpegurl"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: chunk)
            Self.lock.withLock { Self.counts[id, default: 0] += chunk.count }
            let packet = chunk.prefix(188)
            Thread.detachNewThread { [self] in
                while stopped.withLock({ running }) {
                    usleep(20_000)
                    guard stopped.withLock({ running }) else { break }
                    client?.urlProtocol(self, didLoad: packet)
                    Self.lock.withLock { Self.counts[id, default: 0] += packet.count }
                }
            }
        }
    }
    private func send(_ data: Data, mime: String, url: URL, id: String) {
        guard stopped.withLock({ running }) else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        Self.lock.withLock { Self.counts[id, default: 0] += data.count }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        let id = stopped.withLock { running = false; return self.id }
        let parts = request.url?.path.split(separator: "/", maxSplits: 1) ?? []
        let path = "/" + (parts.count > 1 ? String(parts[1]) : "")
        Self.lock.withLock {
            Self.stops.insert(id)
            Self.stopsByPath[id, default: []].insert(path)
        }
    }
}
