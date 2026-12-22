import Testing
import Foundation
@testable import PrismCore

/// An audio track that cannot go on costs itself, never the picture or the
/// other tracks (`HLSRemuxer.run`'s `isolating`).
///
/// `h264_ac3_dts_20s.mkv` carries a stream-copied AC3 track (1) and a bridged
/// DTS one (2) of 1875 frames. With the sync words zeroed from some frame on,
/// the DTS decoder refuses every later packet, and past
/// `AudioBridge.corruptPacketLimit` (1000 frames, ~10.7 s) the bridge throws:
/// a real failure on the real path, in the middle of the 8–14 s segment.
@Suite("Audio rendition isolation", .serialized)
struct AudioRenditionIsolationTests {

    private func damagedCopy(fromFrame first: Int) throws -> URL {
        let media = CorruptMedia.muteDTS(
            in: try Data(contentsOf: try CorruptMedia.fixture("h264_ac3_dts_20s.mkv")), fromFrame: first
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismCoreDamagedDTS-\(UUID().uuidString).mkv")
        try media.write(to: url)
        return url
    }

    private func outputDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismCoreIsolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(_ timeout: Duration = .seconds(20), _ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The streams `audioRenditionFailed` was sent for, in order.
    private func failedStreams(_ events: [PlaybackEvent]) -> [Int] {
        events.compactMap { if case .audioRenditionFailed(let stream, _, _) = $0 { stream } else { nil } }
    }

    @Test("A rendition that dies mid-film answers 404 at once; video and the other track play to the end")
    func deadRenditionDoesNotEndTheSession() async throws {
        let source = try damagedCopy(fromFrame: 100)
        defer { try? FileManager.default.removeItem(at: source) }
        let session = try PrismCoreSession(url: source)
        let events = EventLog(await session.playbackEvents())
        let playlist = try await session.start()
        let base = playlist.deletingLastPathComponent()

        // Selects the DTS track from the head. Its first second is intact, so
        // segment 0 is real audio.
        let (_, first) = try await URLSession.uncached.data(from: base.appendingPathComponent("audio1/seg00000.m4s"))
        #expect((first as? HTTPURLResponse)?.statusCode == 200)

        await waitUntil { !failedStreams(events.snapshot).isEmpty }
        #expect(failedStreams(events.snapshot) == [2], "\(events.snapshot)")

        // A slot that never got made: refused at once, not after the 15 s
        // production window, and it neither re-arms nor revives the rendition.
        for path in ["audio1/seg00003.m4s", "audio1/seg00002.m4s"] {
            let asked = ContinuousClock.now
            let answer = try? await URLSession.uncached.data(from: base.appendingPathComponent(path))
            #expect((answer?.1 as? HTTPURLResponse)?.statusCode != 200, "\(path)")
            #expect(ContinuousClock.now - asked < .seconds(5), "\(path) was waited out")
        }

        for index in 0..<4 {
            for prefix in ["", "audio0/"] {
                let path = prefix + String(format: "seg%05d.m4s", index)
                let (_, response) = try await URLSession.uncached.data(from: base.appendingPathComponent(path))
                #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(path)")
            }
        }
        #expect(await session.remuxFailure == nil)
        #expect(session.audioTrackDeliveries.first { $0.streamIndex == 1 }?.delivery == .streamCopy)
        #expect(session.audioTrackDeliveries.first { $0.streamIndex == 2 }?.delivery == .unavailable)
        // Said once, however many boundaries and re-anchors passed since.
        #expect(failedStreams(events.snapshot) == [2])
        await session.stop()
    }

    @Test("A fetch already waiting on the rendition when it dies is released, not timed out")
    func pendingFetchIsReleased() async throws {
        let source = try damagedCopy(fromFrame: 100)
        defer { try? FileManager.default.removeItem(at: source) }
        let session = try PrismCoreSession(url: source)
        let events = EventLog(await session.playbackEvents())
        let playlist = try await session.start()
        let base = playlist.deletingLastPathComponent()

        // Anchored at 2 s, the bridge hears nothing but corrupt frames from
        // its first packet on and dies at ~12.7 s of the film, with this
        // fetch waiting for the segment it is making.
        let asked = ContinuousClock.now
        let answer = try? await URLSession.uncached.data(from: base.appendingPathComponent("audio1/seg00001.m4s"))
        #expect((answer?.1 as? HTTPURLResponse)?.statusCode != 200)
        #expect(ContinuousClock.now - asked < .seconds(10))
        await waitUntil { !failedStreams(events.snapshot).isEmpty }
        #expect(failedStreams(events.snapshot) == [2])
        #expect(!events.contains { if case .serveTimedOut = $0 { true } else { false } }, "\(events.snapshot)")
        #expect(await session.remuxFailure == nil)
        await session.stop()
    }

    @Test("A DEFAULT track dead from its first packet leaves the master before anyone reads it")
    func deadDefaultLeavesTheMaster() throws {
        // Only an E-AC-3 init waits for encoded audio; an AAC one is minted by
        // the first cut, with or without it, and is then the player's.
        guard AudioBridge.defaultTargetCodecName == "eac3" else { return }
        let source = try damagedCopy(fromFrame: 0)
        let output = try outputDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        let remuxer = HLSRemuxer(
            sourceURL: source, outputDirectory: output, preferredAudioStreamIndex: 2, indexLoadBudget: .zero
        )
        let events = PlaybackEventSink()
        remuxer.events = events
        try remuxer.run()

        #expect(failedStreams(events.retained.events.map { $0.event }) == [2])
        let master = try String(contentsOf: output.appendingPathComponent("master.m3u8"), encoding: .utf8)
        let audio = master.split(separator: "\n").filter { $0.contains("TYPE=AUDIO") }
        #expect(audio.count == 1, "\(audio)")
        #expect(audio.first?.contains("URI=\"audio1/") == true, "the AC3 track takes over")
        #expect(audio.first?.contains("DEFAULT=YES") == true)
        #expect(remuxer.audioRenditionDirectories.map { $0.directory } == ["audio1"])
        // What `start()` waits for is all there.
        #expect(PrismCoreSession.readyPlaylistName(in: output) == HLSRemuxer.masterPlaylistFileName)
        // Both live tracks ran to the end; the dead one says it is over.
        for playlist in ["index.m3u8", "audio0/index.m3u8", "audio1/index.m3u8"] {
            let text = try String(contentsOf: output.appendingPathComponent(playlist), encoding: .utf8)
            #expect(text.contains("#EXT-X-ENDLIST"), "\(playlist)")
        }
        let video = try String(contentsOf: output.appendingPathComponent("index.m3u8"), encoding: .utf8)
        #expect(video.components(separatedBy: "#EXTINF").count - 1 == 4, "\(video)")
    }

    @Test("Muxed with the video, a dead bridge costs the sound and not the picture")
    func deadMuxedBridgeKeepsTheVideo() throws {
        let source = try damagedCopy(fromFrame: 100)
        let output = try outputDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        let remuxer = HLSRemuxer(
            sourceURL: source, outputDirectory: output, forceMuxed: true,
            preferredAudioStreamIndex: 2, indexLoadBudget: .zero
        )
        let events = PlaybackEventSink()
        remuxer.events = events
        try remuxer.run()

        #expect(failedStreams(events.retained.events.map { $0.event }) == [2])
        #expect(remuxer.audioDeliveryStore.snapshot.first { $0.streamIndex == 2 }?.delivery == .unavailable)
        let text = try String(contentsOf: output.appendingPathComponent("index.m3u8"), encoding: .utf8)
        #expect(text.contains("#EXT-X-ENDLIST"))
        let seconds = text.split(separator: "\n").filter { $0.hasPrefix("#EXTINF:") }
            .compactMap { Double($0.dropFirst(8).dropLast()) }.reduce(0, +)
        #expect(abs(seconds - 20) < 0.2, "\(seconds) s listed")
    }

    @Test("A switched-off directory stays unproducible through a new audio offset; its neighbours do not")
    func deadDirectoryOutlivesSlotMarks() {
        let demand = DemandCoordinator()
        demand.markUnproducible(path: "audio0/seg00001.m4s")
        demand.markUnproducible(directory: "audio1")
        demand.clearUnproducible()
        #expect(!demand.isUnproducible(path: "audio0/seg00001.m4s"))
        #expect(demand.isUnproducible(path: "audio1/seg00007.m4s"))
        #expect(demand.isUnproducible(path: "audio1/init.mp4"))
        #expect(!demand.isUnproducible(path: "audio10/seg00007.m4s"))
        #expect(!demand.isUnproducible(path: "seg00007.m4s"))
    }
}
