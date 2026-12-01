import AudioToolbox
import Foundation
import Libavcodec
import Libavutil
import Testing
@testable import PrismCore

/// The headphone (binaural virtual surround) rendition: the route decision
/// and its master declaration (pure), the FFmpeg → Core Audio bed mapping
/// (pure), the renderer itself on synthetic audio, the bridge with the
/// renderer in its path, and the session's report. Everything that needs
/// `AUSpatialMixer` is gated on `HeadphoneVirtualizer.isAvailable`; the
/// graceful skip is what every system must get.
@Suite("Headphone rendition routing")
struct HeadphoneRoutingTests {

    private func routes(
        requested: Bool = true, base: HLSRemuxer.AudioRoute? = .init(index: 1, mode: .streamCopy),
        channels: Int, decodable: Bool = true, mixer: Bool = true
    ) -> [HLSRemuxer.AudioRoute] {
        HLSRemuxer.headphoneRoutes(
            requested: requested, base: base, trackChannelCount: channels, decodable: decodable,
            mixerAvailable: mixer
        )
    }

    private func track(channels: Int, layout: String) -> AudioTrackInfo {
        AudioTrackInfo(
            streamIndex: 1, codecName: "eac3", profileName: nil,
            channelCount: channels, channelLayoutDescription: layout,
            sampleRate: 48_000, language: "en", title: "Main",
            isObjectAudio: false, copyability: .streamCopy
        )
    }

    @Test("A 5.1 and a 7.1 default track each get one headphone rendition, declared exactly")
    func surroundIsDeclared() {
        for (channels, layout) in [(6, "5.1"), (8, "7.1")] {
            let derived = routes(channels: channels)
            #expect(derived == [HLSRemuxer.AudioRoute(index: 1, mode: .headphones)], "\(layout)")
            for route in derived {
                let writer = AudioRenditionWriter(
                    route: route, track: track(channels: channels, layout: layout), ordinal: 3,
                    parent: FileManager.default.temporaryDirectory
                )
                let rendition = writer.rendition(groupID: "aud", isDefault: false)
                #expect(rendition.name == "Main (Headphones / Virtual Surround)")
                #expect(rendition.channels == "2")
                #expect(rendition.codecString == "mp4a.40.2")
                #expect(rendition.autoselect == false)
                #expect(rendition.isDefault == false)
                #expect(rendition.characteristics.isEmpty)
                #expect(writer.headphoneInfo == HeadphoneRendition(
                    streamIndex: 1, name: "Main (Headphones / Virtual Surround)"
                ))
                #expect(writer.dialogueBoostInfo == nil)
            }
        }
    }

    @Test("Stereo and mono get none — there is no bed to place")
    func stereoAndMonoAreSkipped() {
        #expect(routes(channels: 2).isEmpty)
        #expect(routes(channels: 1).isEmpty)
    }

    @Test("Other widths are left alone in phase 1 (4.0, 6.1, 7.1.4)")
    func otherWidthsAreSkipped() {
        for channels in [4, 7, 12] {
            #expect(routes(channels: channels).isEmpty, "\(channels) channels")
        }
    }

    @Test("Off unless asked for")
    func offByDefault() {
        #expect(routes(requested: false, channels: 6).isEmpty)
    }

    @Test("No mixer on this system, no rendition — the master must not promise it")
    func mixerUnavailableIsSkipped() {
        #expect(routes(channels: 6, mixer: false).isEmpty)
    }

    @Test("No decoder or encoder, or no base to derive from, no rendition")
    func unbuildableIsSkipped() {
        #expect(routes(channels: 6, decodable: false).isEmpty)
        #expect(routes(base: nil, channels: 6).isEmpty)
    }

    @Test("The track's own rendition keeps AUTOSELECT, and a boost keeps its characteristic")
    func siblingsAreUnchanged() {
        let base = AudioRenditionWriter(
            route: .init(index: 1, mode: .streamCopy), track: track(channels: 6, layout: "5.1"), ordinal: 0,
            parent: FileManager.default.temporaryDirectory
        ).rendition(groupID: "aud", isDefault: true)
        #expect(base.autoselect)
        #expect(base.name == "Main")
        let boost = AudioRenditionWriter(
            route: .init(index: 1, mode: .boost(.medium)), track: track(channels: 6, layout: "5.1"), ordinal: 1,
            parent: FileManager.default.temporaryDirectory
        ).rendition(groupID: "aud", isDefault: false)
        #expect(boost.autoselect)
        #expect(boost.characteristics == [dialogueBoostCharacteristic])
    }

    @Test("A source track already titled like the headphone rendition keeps its NAME; the rendition moves")
    func collidingNameIsMadeUnique() {
        func writer(_ title: String, index: Int32, mode: HLSRemuxer.AudioRouteMode, ordinal: Int) -> AudioRenditionWriter {
            AudioRenditionWriter(
                route: .init(index: index, mode: mode),
                track: AudioTrackInfo(
                    streamIndex: Int(index), codecName: "eac3", profileName: nil,
                    channelCount: 6, channelLayoutDescription: "5.1",
                    sampleRate: 48_000, language: "en", title: title,
                    isObjectAudio: false, copyability: .streamCopy
                ),
                ordinal: ordinal, parent: FileManager.default.temporaryDirectory
            )
        }
        let group = [
            writer("Main", index: 1, mode: .streamCopy, ordinal: 0),
            writer("Main (Headphones / Virtual Surround)", index: 2, mode: .streamCopy, ordinal: 1),
            writer("Main", index: 1, mode: .headphones, ordinal: 2),
        ]
        AudioRenditionWriter.makeNamesUnique(group)
        let names = group.map { $0.rendition(groupID: "aud", isDefault: false).name }
        #expect(names == ["Main", "Main (Headphones / Virtual Surround)", "Main (Headphones / Virtual Surround) 2"])
        // The report names exactly what the master declares.
        #expect(group[2].headphoneInfo == HeadphoneRendition(
            streamIndex: 1, name: "Main (Headphones / Virtual Surround) 2"
        ))
        #expect(group[1].headphoneInfo == nil)
    }

    @Test("Two source tracks sharing a NAME both keep it, with or without a headphone rendition")
    func duplicateBaseNamesAreUnchanged() {
        func writer(_ codec: String, index: Int32, mode: HLSRemuxer.AudioRouteMode, ordinal: Int) -> AudioRenditionWriter {
            AudioRenditionWriter(
                route: .init(index: index, mode: mode),
                track: AudioTrackInfo(
                    streamIndex: Int(index), codecName: codec, profileName: nil,
                    channelCount: 6, channelLayoutDescription: "5.1",
                    sampleRate: 48_000, language: "en", title: "English",
                    isObjectAudio: false, copyability: .streamCopy
                ),
                ordinal: ordinal, parent: FileManager.default.temporaryDirectory
            )
        }
        // Virtualizer off: the group is base tracks only, exactly as in 4.0.9.
        let off = [
            writer("truehd", index: 1, mode: .streamCopy, ordinal: 0),
            writer("eac3", index: 2, mode: .streamCopy, ordinal: 1),
        ]
        AudioRenditionWriter.makeNamesUnique(off)
        #expect(off.map { $0.rendition(groupID: "aud", isDefault: false).name } == ["English", "English"])

        // Virtualizer on: the base tracks still keep theirs; only the derived one is settled.
        let on = [
            writer("truehd", index: 1, mode: .streamCopy, ordinal: 0),
            writer("eac3", index: 2, mode: .streamCopy, ordinal: 1),
            writer("eac3", index: 2, mode: .headphones, ordinal: 2),
        ]
        AudioRenditionWriter.makeNamesUnique(on)
        #expect(on.map { $0.rendition(groupID: "aud", isDefault: false).name }
            == ["English", "English", "English (Headphones / Virtual Surround)"])
    }
}

@Suite("Headphone rendition master")
struct HeadphoneMasterTests {

    @Test("AUTOSELECT=NO on the headphone rendition only; every other line is as before")
    func autoselectIsPerRendition() throws {
        let variant = MasterPlaylistBuilder.VariantDescription(
            bandwidth: 8_000_000,
            videoCodec: .explicit("avc1.640028"),
            audioRenditions: [
                .init(name: "Main", codecString: "ec-3", channels: "6",
                      uri: "audio0/index.m3u8", isDefault: true),
                .init(name: "Main (Dialogue Boost)", codecString: "ec-3", channels: "6",
                      uri: "audio1/index.m3u8", isDefault: false,
                      characteristics: [dialogueBoostCharacteristic]),
                .init(name: "Main (Headphones / Virtual Surround)", codecString: "mp4a.40.2", channels: "2",
                      uri: "audio2/index.m3u8", isDefault: false, autoselect: false),
            ]
        )
        let master = try MasterPlaylistBuilder.build(variant)
        let lines = master.split(separator: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") }
        #expect(lines.count == 3)
        let headphones = try #require(lines.first(where: { $0.contains("Headphones") }))
        #expect(headphones == """
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Main (Headphones / Virtual Surround)",\
            DEFAULT=NO,AUTOSELECT=NO,CHANNELS="2",URI="audio2/index.m3u8"
            """)
        for line in lines where !line.contains("Headphones") {
            #expect(line.contains("AUTOSELECT=YES"), "\(line)")
        }
        #expect(master.split(separator: "\n").filter { $0.contains("AUTOSELECT=NO") }.count == 1)
    }
}

@Suite("Headphone bed layout")
struct HeadphoneBedLayoutTests {

    private func bed(_ name: String) -> HeadphoneVirtualizer.Bed? {
        var layout = AVChannelLayout()
        defer { av_channel_layout_uninit(&layout) }
        // A name this FFmpeg does not know is no bed either.
        guard av_channel_layout_from_string(&layout, name) == 0 else { return nil }
        return HeadphoneVirtualizer.bed(for: layout)
    }

    /// The label each SOURCE channel (FFmpeg order) gets — what the mapping
    /// means for the audio, independent of the bus order.
    private func sourceLabels(_ bed: HeadphoneVirtualizer.Bed) -> [AudioChannelLabel] {
        var labels = [AudioChannelLabel](repeating: kAudioChannelLabel_Unknown, count: bed.channelCount)
        for (bus, source) in bed.busChannelSources.enumerated() { labels[source] = bed.labels[bus] }
        return labels
    }

    private let fiveOne: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    @Test("FFmpeg 5.1 (back pair) plays its surrounds as Ls/Rs, not behind the head")
    func fiveOneBack() throws {
        let bed = try #require(bed("5.1"))
        #expect(bed.layoutTag == kAudioChannelLayoutTag_AudioUnit_5_1)
        #expect(bed.labels == fiveOne)
        #expect(bed.busChannelSources == [0, 1, 2, 3, 4, 5])
        #expect(bed.lfeSource == 3)
    }

    @Test("FFmpeg 5.1(side) is the same bed")
    func fiveOneSide() throws {
        let bed = try #require(bed("5.1(side)"))
        #expect(bed.layoutTag == kAudioChannelLayoutTag_AudioUnit_5_1)
        #expect(sourceLabels(bed) == fiveOne)
        #expect(bed.lfeSource == 3)
    }

    @Test("FFmpeg 7.1 (L R C LFE BL BR SL SR) → L R C LFE Rls Rrs Ls Rs, on the AU 7.1 bus order")
    func sevenOne() throws {
        let bed = try #require(bed("7.1"))
        #expect(bed.layoutTag == kAudioChannelLayoutTag_AudioUnit_7_1)
        #expect(sourceLabels(bed) == [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
            kAudioChannelLabel_LFEScreen, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        ])
        #expect(bed.busChannelSources == [0, 1, 2, 3, 6, 7, 4, 5])
    }

    @Test("A custom channel order maps by channel, not by position")
    func customOrder() throws {
        let reversed = [AV_CHAN_SIDE_RIGHT, AV_CHAN_SIDE_LEFT, AV_CHAN_LOW_FREQUENCY, AV_CHAN_FRONT_CENTER,
                        AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_LEFT]
        let bed = try #require(HeadphoneVirtualizer.bed(for: reversed))
        #expect(bed.busChannelSources == [5, 4, 3, 2, 1, 0])
        #expect(bed.lfeSource == 2)
    }

    @Test("Everything else is not a bed this phase places")
    func othersAreRefused() throws {
        for name in ["mono", "stereo", "5.0", "6.1", "7.1(wide)", "7.1.4", "hexagonal"] {
            #expect(bed(name) == nil, "\(name)")
        }
        // Six channels with one duplicated: no bijection, no bed.
        #expect(HeadphoneVirtualizer.bed(for: [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_CENTER,
                                               AV_CHAN_LOW_FREQUENCY, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT]) == nil)
    }
}

/// The renderer on synthetic signals. Measures relations (which ear is
/// louder, how symmetric), never absolute HRTF levels: those differ between
/// OS versions and with a personalized HRTF.
@Suite("Headphone virtualizer render", .enabled(if: HeadphoneVirtualizer.isAvailable))
struct HeadphoneRenderTests {

    private static let sampleRate = 48_000.0
    /// Longer than two `maxFramesPerSlice`, so the slicing is exercised.
    private static let frames = 2 * HeadphoneVirtualizer.maxFramesPerSlice + 808

    private func sine(_ hertz: Double, amplitude: Float = 0.5) -> [Float] {
        (0..<Self.frames).map { amplitude * Float(sin(2 * Double.pi * hertz * Double($0) / Self.sampleRate)) }
    }

    /// One source channel (FFmpeg order) carries `signal`; the rest are silent.
    private func bed(channel: Int, of count: Int = 6, signal: [Float]) -> [[Float]] {
        (0..<count).map { $0 == channel ? signal : [Float](repeating: 0, count: Self.frames) }
    }

    private func render(
        _ virtualizer: HeadphoneVirtualizer, _ channels: [[Float]]
    ) throws -> (left: [Float], right: [Float]) {
        let frames = channels[0].count
        let inputs = channels.map { samples -> UnsafeMutablePointer<Float> in
            let plane = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            plane.initialize(from: samples, count: frames)
            return plane
        }
        // One sentinel past the end: the renderer must write exactly `frames`.
        let outputs = (0..<2).map { _ -> UnsafeMutablePointer<Float> in
            let plane = UnsafeMutablePointer<Float>.allocate(capacity: frames + 1)
            plane.initialize(repeating: .nan, count: frames + 1)
            return plane
        }
        defer { (inputs + outputs).forEach { $0.deallocate() } }
        let inputPlanes: [UnsafeMutablePointer<UInt8>?] = inputs.map {
            UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
        }
        let outputPlanes: [UnsafeMutablePointer<UInt8>?] = outputs.map {
            UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
        }
        try inputPlanes.withUnsafeBufferPointer { input in
            try outputPlanes.withUnsafeBufferPointer { output in
                try virtualizer.render(input.baseAddress!, into: output.baseAddress!, frames: frames)
            }
        }
        for plane in outputs {
            #expect(plane[frames].isNaN, "wrote past the input's frame count")
        }
        let left = Array(UnsafeBufferPointer(start: outputs[0], count: frames))
        let right = Array(UnsafeBufferPointer(start: outputs[1], count: frames))
        #expect(!left.contains(where: \.isNaN) && !right.contains(where: \.isNaN), "fewer frames out than in")
        return (left, right)
    }

    /// RMS past the first slice's onset, where the HRTF filters have filled.
    private func rms(_ samples: [Float]) -> Float {
        let tail = samples.dropFirst(1024)
        return (tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count)).squareRoot()
    }

    private func virtualizer(_ layout: String = "5.1") throws -> HeadphoneVirtualizer {
        var channelLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&channelLayout) }
        _ = av_channel_layout_from_string(&channelLayout, layout)
        let bed = try #require(HeadphoneVirtualizer.bed(for: channelLayout))
        return try HeadphoneVirtualizer(bed: bed, sampleRate: Self.sampleRate)
    }

    @Test("A left surround is louder in the left ear, a right surround in the right")
    func surroundsLateralize() throws {
        let left = try render(try virtualizer(), bed(channel: 4, signal: sine(1_000)))
        #expect(rms(left.left) > 1.4 * rms(left.right), "Ls: \(rms(left.left)) vs \(rms(left.right))")
        let right = try render(try virtualizer(), bed(channel: 5, signal: sine(1_000)))
        #expect(rms(right.right) > 1.4 * rms(right.left), "Rs: \(rms(right.right)) vs \(rms(right.left))")
    }

    @Test("The centre lands about equally in both ears")
    func centreIsSymmetric() throws {
        let out = try render(try virtualizer(), bed(channel: 2, signal: sine(1_000)))
        let (left, right) = (rms(out.left), rms(out.right))
        #expect(left > 0.01, "the centre was not rendered")
        // ~2 dB: a personalized HRTF is not perfectly symmetric.
        #expect(abs(left / right - 1) < 0.25, "C: \(left) vs \(right)")
    }

    @Test("The LFE reaches both ears, equally, under the trim")
    func lfeIsKept() throws {
        let out = try render(try virtualizer(), bed(channel: 3, signal: sine(40)))
        let (left, right) = (rms(out.left), rms(out.right))
        // 0.5-amplitude sine (RMS 0.354) through a 120 Hz low-pass and the −3 dB trim: ~0.25.
        #expect(left > 0.15, "LFE: \(left)")
        #expect(abs(left - right) < 1e-3, "LFE: \(left) vs \(right)")
    }

    @Test("The 7.1 bed renders its rear pair to its own side")
    func sevenOneRearsLateralize() throws {
        let out = try render(try virtualizer("7.1"), bed(channel: 4, of: 8, signal: sine(1_000)))
        #expect(rms(out.left) > 1.4 * rms(out.right), "BL: \(rms(out.left)) vs \(rms(out.right))")
    }

    @Test("reset() drops the tail of the old position")
    func resetForgetsTheTail() throws {
        let virtualizer = try virtualizer()
        _ = try render(virtualizer, bed(channel: 4, signal: sine(1_000)))
        virtualizer.reset()
        let after = try render(virtualizer, bed(channel: 4, signal: [Float](repeating: 0, count: Self.frames)))
        let peak = (after.left + after.right).map(abs).max() ?? 0
        #expect(peak < 1e-3, "after reset: \(peak)")
    }
}

/// The bridge with the renderer in its path, on synthetic 5.1 LPCM.
@Suite("Headphone bridge")
struct HeadphoneBridgeTests {

    private static let sampleRate: Int32 = 48_000

    private func makeCodecpar(channels: Int32) -> UnsafeMutablePointer<AVCodecParameters> {
        let par = avcodec_parameters_alloc()!
        par.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        par.pointee.codec_id = AV_CODEC_ID_PCM_S16LE
        par.pointee.format = AV_SAMPLE_FMT_S16.rawValue
        par.pointee.sample_rate = Self.sampleRate
        par.pointee.bits_per_coded_sample = 16
        par.pointee.block_align = channels * 2
        av_channel_layout_default(&par.pointee.ch_layout, channels)
        return par
    }

    private func makePacket(samples: Int32, channels: Int32, pts: Int64) -> UnsafeMutablePointer<AVPacket> {
        let packet = av_packet_alloc()!
        av_new_packet(packet, samples * channels * 2)
        packet.pointee.data.withMemoryRebound(to: Int16.self, capacity: Int(samples * channels)) {
            for index in 0..<Int(samples * channels) {
                $0[index] = Int16(truncatingIfNeeded: index * 17)
            }
        }
        packet.pointee.pts = pts
        packet.pointee.dts = pts
        packet.pointee.duration = Int64(samples)
        return packet
    }

    @Test("5.1 in, AAC stereo out, anchored on the source and monotonic",
          .enabled(if: HeadphoneVirtualizer.isAvailable && AudioBridge.hasAACEncoder))
    func surroundBecomesStereo() throws {
        let par = makeCodecpar(channels: 6)
        defer { var par: UnsafeMutablePointer<AVCodecParameters>? = par; avcodec_parameters_free(&par) }
        let bridge = try AudioBridge(
            codecpar: par, timeBase: AVRational(num: 1, den: Self.sampleRate), globalHeader: true,
            virtualizesForHeadphones: true, targetCodec: AV_CODEC_ID_AAC
        )
        defer { bridge.close() }
        #expect(bridge.outputChannelCount == 2)
        #expect(bridge.outputCodecName == "aac")
        #expect(bridge.routeDescription.contains("headphone virtualizer"))

        let startPTS: Int64 = 96_000
        var timestamps: [Int64] = []
        for index in 0..<20 {
            let packet = makePacket(samples: 1_000, channels: 6, pts: startPTS + Int64(index) * 1_000)
            defer { var packet: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&packet) }
            try bridge.feed(packet) { timestamps.append($0.pointee.pts) }
        }
        try bridge.reset()
        for index in 0..<10 {
            let packet = makePacket(samples: 1_000, channels: 6, pts: Int64(index) * 1_000)
            defer { var packet: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&packet) }
            try bridge.feed(packet) { _ in }
        }
        try bridge.flush { _ in }

        #expect(!timestamps.isEmpty, "the headphone bridge produced no packets")
        // AAC's encoder delay may stamp the first packet up to one frame early;
        // anything else means the renderer cost the source anchor.
        let first = try #require(timestamps.first)
        #expect(first <= startPTS && first >= startPTS - 1024, "first PTS \(first)")
        #expect(timestamps == timestamps.sorted())
    }

    @Test("A stereo source refuses the virtualizer at setup, so the rendition is skipped")
    func stereoRefusedAtSetup() throws {
        let par = makeCodecpar(channels: 2)
        defer { var par: UnsafeMutablePointer<AVCodecParameters>? = par; avcodec_parameters_free(&par) }
        #expect {
            try AudioBridge(
                codecpar: par, timeBase: AVRational(num: 1, den: Self.sampleRate), globalHeader: true,
                virtualizesForHeadphones: true, targetCodec: AV_CODEC_ID_AAC
            )
        } throws: { error in
            guard case AudioBridge.Failure.headphonesIneligible = error else { return false }
            return true
        }
    }
}

/// What the host sees: `headphoneRenditions` names exactly what the master
/// declares, on any system.
@Suite("Headphone rendition session", .serialized)
struct HeadphoneSessionTests {

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    @Test("A 5.1 default track: one lazy rendition, its exact NAME reported, AUTOSELECT=NO")
    func surroundSessionReportsName() async throws {
        let session = try PrismCoreSession(url: try fixture("h264_ac3_51_20s.mkv"), headphoneVirtualizer: true)
        _ = try await session.start()
        defer { Task { await session.stop() } }
        let master = try String(
            contentsOf: await session.workDirectory.appendingPathComponent("master.m3u8"), encoding: .utf8
        )
        let reported = await session.headphoneRenditions
        let productions = await session.audioRenditionProductions
        guard PrismCoreSession.isHeadphoneVirtualizerAvailable else {
            #expect(reported.isEmpty)
            #expect(!master.contains(HeadphoneRendition.nameSuffix))
            #expect(!productions.contains(where: { $0.headphones }))
            return
        }
        let rendition = try #require(reported.first)
        #expect(reported.count == 1)
        #expect(rendition.name.hasSuffix("(\(HeadphoneRendition.nameSuffix))"))
        let line = try #require(master.split(separator: "\n").first(where: { $0.contains("NAME=\"\(rendition.name)\"") }))
        #expect(line.contains("AUTOSELECT=NO"))
        #expect(line.contains("DEFAULT=NO"))
        #expect(line.contains("CHANNELS=\"2\""))
        #expect(!line.contains("CHARACTERISTICS"))
        // The track's own rendition is untouched.
        let others = master.split(separator: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") && $0 != line }
        #expect(!others.isEmpty)
        for other in others { #expect(other.contains("AUTOSELECT=YES"), "\(other)") }
        // Derived from the DEFAULT track, and lazy: nothing runs until a fetch arms it.
        let derived = try #require(productions.first(where: { $0.headphones }))
        #expect(derived.streamIndex == rendition.streamIndex)
        #expect(derived.streamIndex == productions.first?.streamIndex)
        #expect(derived.production == .lazy)
        #expect(derived.encodes)
    }

    @Test("A stereo default track gets none, and the master says so too")
    func stereoSessionReportsNone() async throws {
        let session = try PrismCoreSession(url: try fixture("h264_multi_audio.mkv"), headphoneVirtualizer: true)
        _ = try await session.start()
        defer { Task { await session.stop() } }
        let master = try String(
            contentsOf: await session.workDirectory.appendingPathComponent("master.m3u8"), encoding: .utf8
        )
        #expect(await session.headphoneRenditions.isEmpty)
        #expect(!master.contains(HeadphoneRendition.nameSuffix))
    }
}
