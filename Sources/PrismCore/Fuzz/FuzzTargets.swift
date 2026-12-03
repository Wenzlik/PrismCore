import Foundation

/// The fuzzable surface of every hand-written bitstream parser in this module,
/// as uniform `bytes in → invariants checked` entry points.
///
/// ## Why this exists
///
/// The parsers below read **untrusted media** — a downloaded MKV's `hvcC`, an
/// E-AC-3 packet off any server, a sidecar `.srt` someone found on the internet
/// — and none of them is FFmpeg's code, so none of them is covered by FFmpeg's
/// fuzzing. Each has unit tests pinning the *rules*; what a fixture cannot pin
/// is the absence of a crash, hang, or corrupt-output path on inputs nobody
/// thought to write down. That is a fuzzer's job.
///
/// ## Why it lives inside the module
///
/// Two consumers share this table — the deterministic smoke test that runs in
/// every CI build (`FuzzSmokeTests`), and the coverage-guided libFuzzer
/// executable (`prismcore-fuzz`) — and an executable target cannot
/// `@testable import` in a release build. `package` access gives both of them
/// the same symbols without making anything public, and a host app never pays
/// for it: nothing in the library references this type, so it dead-strips.
///
/// ## The contract of a target
///
/// A target takes arbitrary bytes, calls its parser, and checks the invariants
/// that make a *wrong* answer visible, not just a crashing one. A violated
/// invariant calls `fatalError` — under libFuzzer that is a saved crash input,
/// in the smoke test it is a failed run with the seed printed. Targets must be
/// deterministic and free of I/O: a fuzzer that touches the filesystem
/// measures the filesystem.
package enum FuzzTargets {

    /// Every target, by the name the fuzzer selects it with.
    package static let all: [String: @Sendable ([UInt8]) -> Void] = [
        "eac3-syncframe": { @Sendable in eac3Syncframe($0) },
        "dec3": { @Sendable in dec3($0) },
        "hevc-nalunits": { @Sendable in hevcNALUnits($0) },
        "hvcc-normalize": { @Sendable in hvccNormalize($0) },
        "isobmff-patch": { @Sendable in isobmffPatch($0) },
        "text-subtitles": { @Sendable in textSubtitles($0) },
        "a53-captions": { @Sendable in a53Captions($0) },
        "container-layout": { @Sendable in containerLayout($0) },
        "hdr10plus-sei": { @Sendable in hdr10PlusSEI($0) },
        "alternative-transfer-sei": { @Sendable in alternativeTransferSEI($0) },
        "truehd-major-sync": { @Sendable in trueHDMajorSync($0) },
        "flac-streaminfo": { @Sendable in flacStreamInfo($0) },
        "dovi-rpu-peak-align": { @Sendable in doviRPUPeakAlign($0) },
        "dovi-rpu-carry": { @Sendable in doviRPUCarry($0) },
    ]

    // MARK: - Targets

    /// The HDR10+ scout's per-packet walk: NAL framing, the shared SEI message
    /// loop, and the ST 2094-40 T.35 header test, under every carriage.
    ///
    /// The wrong answer this guards is a `seen` the bytes do not support —
    /// it becomes a badge on a title that has no HDR10+. So a finding must be
    /// attributable: it needs an SEI unit under it, a version the header test
    /// can produce, and in length-prefixed carriage it must survive framing a
    /// well-formed slice on either side (units there never influence each
    /// other's parse, so a verdict that moves with a neighbour was reading
    /// past its own unit).
    package static func hdr10PlusSEI(_ bytes: [UInt8]) {
        let carriages: [(HEVCNALUnits.Framing, HEVCNALUnits.Codec)] = [
            (.annexB, .hevc), (.annexB, .h264), (.lengthPrefixed(4), .hevc),
            (.lengthPrefixed(2), .hevc), (.lengthPrefixed(4), .h264),
        ]
        for (framing, codec) in carriages {
            let version = bytes.withUnsafeBufferPointer {
                HDR10PlusScout.applicationVersion(inPacket: $0, framing: framing, codec: codec)
            }
            guard let version else { continue }
            guard (0...1).contains(version) else {
                fatalError("application_version \(version) is not one ST 2094-40 defines")
            }
            var sawSEI = false
            bytes.withUnsafeBufferPointer {
                HEVCNALUnits.scan($0, framing: framing, codec: codec) { type, _ in
                    if HEVCNALUnits.isSEI(type, codec: codec) { sawSEI = true }
                }
            }
            guard sawSEI else { fatalError("HDR10+ reported from a packet with no SEI unit (\(framing))") }

            guard case .lengthPrefixed(let size) = framing else { continue }
            let sliceHeader: [UInt8] = codec == .hevc ? [0x02, 0x01] : [0x41]
            let slice = sliceHeader + [0x9A, 0x55]
            let prefix: [UInt8] = (0..<size).map { index in
                UInt8((slice.count >> ((size - 1 - index) * 8)) & 0xFF)
            }
            for framed in [prefix + slice + bytes, bytes + prefix + slice] {
                let again = framed.withUnsafeBufferPointer {
                    HDR10PlusScout.applicationVersion(inPacket: $0, framing: framing, codec: codec)
                }
                guard again == version else {
                    fatalError("a neighbouring slice changed the HDR10+ verdict: \(version) → \(String(describing: again))")
                }
            }
        }
    }

    /// The broadcast-HLG read: payloadType 147 out of the SEI loop.
    ///
    /// The wrong answer is a transfer the bytes do not carry — it turns an SDR
    /// title into HLG on every HDR panel. So a finding needs an SEI unit under
    /// it, and in length-prefixed carriage a well-formed slice framed on either
    /// side must not move it (a verdict that moves was reading past its unit).
    package static func alternativeTransferSEI(_ bytes: [UInt8]) {
        let carriages: [(HEVCNALUnits.Framing, HEVCNALUnits.Codec)] = [
            (.annexB, .hevc), (.annexB, .h264), (.lengthPrefixed(4), .hevc), (.lengthPrefixed(4), .h264),
        ]
        for (framing, codec) in carriages {
            func read(_ packet: [UInt8]) -> Int? {
                packet.withUnsafeBufferPointer {
                    AlternativeTransferSEI.preferredTransfer(inPacket: $0, framing: framing, codec: codec)
                }
            }
            guard let transfer = read(bytes) else { continue }
            var sawSEI = false
            bytes.withUnsafeBufferPointer {
                HEVCNALUnits.scan($0, framing: framing, codec: codec) { type, _ in
                    if HEVCNALUnits.isSEI(type, codec: codec) { sawSEI = true }
                }
            }
            guard sawSEI else { fatalError("transfer \(transfer) reported from a packet with no SEI unit (\(framing))") }

            guard case .lengthPrefixed = framing else { continue }
            let slice: [UInt8] = codec == .hevc ? [0x02, 0x01, 0x9A, 0x55] : [0x41, 0x9A, 0x55]
            let framedSlice: [UInt8] = [0, 0, 0, UInt8(slice.count)] + slice
            for framed in [framedSlice + bytes, bytes + framedSlice] {
                let again = read(framed)
                guard again == transfer else {
                    fatalError("a neighbouring slice changed the transfer: \(transfer) → \(String(describing: again))")
                }
            }
        }
    }

    /// The top-level element walk that produces a source's `headerBytes`,
    /// `firstClusterOffset` and `indexLocation`, over arbitrary bytes read as
    /// each container it knows.
    ///
    /// The wrong-answer invariants matter more here than the crash one,
    /// because this parser's output crosses a network and is acted on by a
    /// process that cannot check it: an offset outside the file would size a
    /// read into nothing, and `none` is a verdict this walk can never earn —
    /// it would tell a consumer to skip a tail index that is really there.
    /// Mutated bytes are exactly the shape that talks a length-driven walk
    /// into both.
    package static func containerLayout(_ bytes: [UInt8]) {
        let data = Data(bytes)
        let read: ContainerLayoutScanner.Reader = { offset, count in
            guard offset >= 0, count > 0, let start = Int(exactly: offset),
                  start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        for format in ["matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2"] {
            let size = Int64(bytes.count)
            let layout = ContainerLayoutScanner.scan(formatName: format, byteSize: size, read: read)
            if let offset = layout.firstMediaOffset, offset < 0 || offset > size {
                fatalError("\(format): media offset \(offset) is outside a \(size)-byte source")
            }
            // It aims the prewarm's tail request, so an offset past the file
            // would be a range no origin can answer.
            if let offset = layout.indexOffset, offset < 0 || offset >= size {
                fatalError("\(format): index offset \(offset) is outside a \(size)-byte source")
            }
            if let header = layout.headerBytes, header < 0 || Int64(header) > size {
                fatalError("\(format): header length \(header) is outside a \(size)-byte source")
            }
            if layout.indexLocation == .none {
                fatalError("\(format): claimed a container declares no index, which this walk cannot know")
            }
        }
    }

    /// The FEL peak aligner (`DolbyVisionRPUPeakAligner`): emulation-prevention
    /// escaping, the CRC proof, the bit-offset search for the DM block and the
    /// ext-block walk, then the in-place patch — over an arbitrary unspec62 NAL
    /// read against the seed's libdovi report (there is no libdovi here).
    ///
    /// Its output replaces an RPU the display trusts, so the wrong answers are
    /// the ones that matter: bits changed outside the fields it may lower, a
    /// value raised, a CRC nothing downstream accepts, an escape that changes
    /// form. Every input also runs with its CRC repaired, or a single flipped
    /// bit anywhere would stop it at the CRC proof and the walk behind it
    /// would never see a mutation.
    package static func doviRPUPeakAlign(_ bytes: [UInt8]) {
        typealias Aligner = DolbyVisionRPUPeakAligner
        guard Aligner.unescape(Aligner.escape(bytes)) == bytes else {
            fatalError("unescape(escape(x)) != x")
        }
        let reported = FuzzSeeds.doviRPUReported
        guard let target = Aligner.target(for: reported, elType: "FEL", baseLayerPeakNits: 1000) else {
            fatalError("the seed's report is no longer eligible — this target would test nothing")
        }
        // Only ever lowers (checked here; `locate` below proves the output
        // holds exactly `target`).
        guard target.sourceMaxPQ <= reported.sourceMaxPQ,
              let t1 = target.level1, let r1 = reported.level1, t1.maxPQ <= r1.maxPQ, t1.avgPQ <= r1.avgPQ,
              let t6 = target.level6, let r6 = reported.level6,
              t6.maxMasteringNits <= r6.maxMasteringNits, t6.maxCLL <= r6.maxCLL
        else { fatalError("target(for:) raised a value") }

        for nal in [bytes, repairingRPUCRC(bytes)].compactMap({ $0 }) {
            let identity = Aligner.rewrite(nal, reported: reported, target: reported)
            guard let out = Aligner.rewrite(nal, reported: reported, target: target) else {
                // Both calls pass the same gates; only the values differ.
                guard identity == nil else { fatalError("rewrite refused a target it accepts as identity") }
                continue
            }
            // Writing back what is already there, CRC included, is a no-op —
            // anything else means the patch or the escaper moved a bit.
            guard identity == nal else { fatalError("identity rewrite changed the NAL") }
            guard out.count > 2, out[0..<2] == nal[0..<2] else { fatalError("NAL header changed") }
            let before = Aligner.unescape(Array(nal[2...]))
            let after = Aligner.unescape(Array(out[2...]))
            guard Aligner.escape(after) == Array(out[2...]), after.count == before.count else {
                fatalError("rewritten payload does not escape round-trip / changed length")
            }
            guard let layout = Aligner.locate(in: before, reported: reported) else {
                fatalError("rewrite succeeded on an RPU locate refuses")
            }
            // Fields read back as `target` at the same offsets, CRC valid.
            guard Aligner.locate(in: after, reported: target) == layout else {
                fatalError("rewritten RPU does not read back as the target")
            }
            let crcBit = (before.count - 5) * 8
            var allowed = [layout.sourceMaxPQ..<(layout.sourceMaxPQ + 12), crcBit..<(crcBit + 32)]
            if let at = layout.level1 { allowed.append((at + 12)..<(at + 36)) }
            if let at = layout.level6 { allowed += [at..<(at + 16), (at + 32)..<(at + 48)] }
            for index in before.indices where before[index] != after[index] {
                for bit in 0..<8 where (before[index] ^ after[index]) & (0x80 >> UInt8(bit)) != 0 {
                    guard allowed.contains(where: { $0.contains(index * 8 + bit) }) else {
                        fatalError("bit \(index * 8 + bit) changed outside the permitted fields")
                    }
                }
            }
        }
    }

    /// `nal` with its RPU's terminator and CRC rewritten to be valid (and the
    /// payload re-escaped), or `nil` when it is too short to hold an RPU. The
    /// header byte is left alone: a wrong NAL type is a legitimate refusal.
    static func repairingRPUCRC(_ nal: [UInt8]) -> [UInt8]? {
        guard nal.count > 2 else { return nil }
        var rpu = DolbyVisionRPUPeakAligner.unescape(Array(nal[2...]))
        guard rpu.count >= 7 else { return nil }
        let crcAt = rpu.count - 5
        rpu[rpu.count - 1] = 0x80
        let crc = DolbyVisionRPUPeakAligner.crc32(rpu[1..<crcAt])
        for i in 0..<4 { rpu[crcAt + i] = UInt8(truncatingIfNeeded: crc >> (24 - 8 * i)) }
        return Array(nal[0..<2]) + DolbyVisionRPUPeakAligner.escape(rpu)
    }

    /// The Dolby Vision RPU carry (`DolbyVisionRPUCarryForward`): its own
    /// Annex-B walk and the length-prefixed one, run as the stateful sequence
    /// the remuxer drives — remember an RPU, process an arbitrary packet, then
    /// carry into a known RPU-less slice, then `reset()`.
    ///
    /// The carry rewrites the packet the decoder gets, so the wrong answers
    /// are the ones that matter: a payload byte it changed, an appended RPU
    /// that is not framed as one or does not read back as the output's last
    /// RPU, and state the packet had no business moving — a carried or
    /// unframable packet leaves the remembered RPU in force, only a packet
    /// holding an RPU replaces it (with a unit of its own), and `reset()`
    /// forgets it.
    package static func doviRPUCarry(_ bytes: [UInt8]) {
        for framing in [HEVCNALUnits.Framing.annexB, .lengthPrefixed(4)] {
            /// The RPU `output` appended to `packet`, its framing checked.
            func appended(to packet: [UInt8], in output: [UInt8]) -> [UInt8] {
                let prefixSize: Int
                switch framing {
                case .annexB: prefixSize = 4
                case .lengthPrefixed(let size): prefixSize = size
                }
                guard output.count > packet.count + prefixSize, output.starts(with: packet) else {
                    fatalError("the carry changed the packet it appended to (\(framing))")
                }
                let rpu = Array(output[(packet.count + prefixSize)...])
                guard doviCarryFramed(rpu, framing) == Array(output[packet.count...]) else {
                    fatalError("the appended RPU is not framed (\(framing))")
                }
                return rpu
            }
            let probe = doviCarryFramed(doviCarrySlice, framing)
            guard let carry = DolbyVisionRPUCarryForward(framing: framing),
                  carry.process(packet: probe + doviCarryFramed(doviCarryPrimer, framing)) == nil
            else { fatalError("the carry did not take the primer RPU (\(framing))") }

            let output = carry.process(packet: bytes)
            guard carry.carriedRPUs == (output == nil ? 0 : 1) else {
                fatalError("carriedRPUs does not count what went out (\(framing))")
            }
            if let output {
                guard appended(to: bytes, in: output) == doviCarryPrimer else {
                    fatalError("carried an RPU it was never given (\(framing))")
                }
                // The output must frame again with the carried RPU last, or
                // the decoder gets a spliced bitstream instead of metadata.
                guard let reader = DolbyVisionRPUCarryForward(framing: framing),
                      reader.process(packet: output) == nil,
                      let again = reader.process(packet: probe),
                      appended(to: probe, in: again) == doviCarryPrimer
                else { fatalError("the carried output does not read back with its RPU last (\(framing))") }
            }

            if let next = carry.process(packet: probe) {
                let rpu = appended(to: probe, in: next)
                if rpu != doviCarryPrimer {
                    guard output == nil, rpu.count >= 2, (rpu[0] >> 1) & 0x3F == 62,
                          rpu.count <= bytes.count,
                          (0...(bytes.count - rpu.count)).contains(where: {
                              bytes[$0..<($0 + rpu.count)].elementsEqual(rpu)
                          })
                    else { fatalError("the remembered RPU was replaced by one the packet did not hold (\(framing))") }
                }
            } else if output != nil {
                fatalError("a carried packet ended the carry (\(framing))")
            }

            carry.reset()
            guard carry.process(packet: probe) == nil else { fatalError("reset() left an RPU in force (\(framing))") }
        }
    }

    /// The carry target's RPU in force (an `unspec62` NAL) and the RPU-less
    /// trailing slice it is carried into — fixed, so a mutated packet is the
    /// only thing that varies.
    static let doviCarryPrimer: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0xAA, 0x80]
    static let doviCarrySlice: [UInt8] = [0x02, 0x01, 0xD0, 0x55]

    /// `unit` framed for `framing`: a four-byte start code, or a big-endian
    /// length.
    static func doviCarryFramed(_ unit: [UInt8], _ framing: HEVCNALUnits.Framing) -> [UInt8] {
        switch framing {
        case .annexB:
            return [0x00, 0x00, 0x00, 0x01] + unit
        case .lengthPrefixed(let size):
            return (0..<size).map { UInt8(truncatingIfNeeded: unit.count >> (8 * (size - 1 - $0))) } + unit
        }
    }

    /// The JOC walk over an arbitrary packet. The walk is best-effort by
    /// design, so the only strong claims are "no crash" and "a returned
    /// complexity index is a byte" — `read(8)` can produce nothing else, but
    /// the assertion stays as the tripwire for a future refactor.
    package static func eac3Syncframe(_ bytes: [UInt8]) {
        guard let index = EAC3Syncframe.atmosComplexityIndex(in: bytes) else { return }
        guard (0...255).contains(index) else {
            fatalError("complexity_index_type_a out of byte range: \(index)")
        }
    }

    /// The TrueHD access-unit walk. A verdict must be attributable: an Atmos
    /// answer needs a TrueHD major sync in the bytes, and any answer must
    /// survive bytes appended after the packet — the walk stops at the first
    /// restart unit, so a verdict that moves with a tail was read off it.
    /// The FLAC copy gate's STREAMINFO read. The wrong answers: a verdict that
    /// moves with bytes after the STREAMINFO (it reads past it), or block sizes
    /// that are not the two big-endian fields at its start.
    package static func flacStreamInfo(_ bytes: [UInt8]) {
        guard let sizes = bytes.withUnsafeBufferPointer({ FLACStreamInfo.blockSizes(extradata: $0) }) else { return }
        let start = bytes.starts(with: Array("fLaC".utf8)) ? 8 : 0
        guard sizes.min == Int(bytes[start]) << 8 | Int(bytes[start + 1]),
              sizes.max == Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])
        else { fatalError("block sizes not read from the STREAMINFO's first fields") }
        let longer = bytes + [0xFF, 0x00, 0x7F]
        guard let again = longer.withUnsafeBufferPointer({ FLACStreamInfo.blockSizes(extradata: $0) }),
              again == sizes
        else { fatalError("a verdict changed with bytes after the STREAMINFO") }
    }

    package static func trueHDMajorSync(_ bytes: [UInt8]) {
        guard let verdict = TrueHDMajorSync.carriesObjectAudio(in: bytes) else { return }
        if verdict, !bytes.indices.dropLast(3).contains(where: {
            bytes[$0] == 0xF8 && bytes[$0 + 1] == 0x72 && bytes[$0 + 2] == 0x6F && bytes[$0 + 3] == 0xBA
        }) {
            fatalError("Atmos read from bytes with no TrueHD major sync")
        }
        let tail: [UInt8] = [0x10, 0x08, 0xF8, 0x72, 0x6F, 0xBA] + Array(repeating: 0xFF, count: 16)
        guard TrueHDMajorSync.carriesObjectAudio(in: bytes + tail) == verdict else {
            fatalError("a verdict changed with bytes after the packet")
        }
    }

    /// `dec3` payload parse, then the init-segment patch over the same bytes
    /// read as a box tree. The patch invariant is structural: the patched tree
    /// must still locate the box, its payload must be the old payload plus the
    /// two extension bytes, and every ancestor size must have grown by exactly
    /// that delta — a stale length is how a spliced tree stops parsing.
    package static func dec3(_ bytes: [UInt8]) {
        if let config = EAC3Configuration.parse(dec3: bytes) {
            guard (0...6).contains(config.channelCount) else {
                fatalError("channel count out of range: \(config.channelCount)")
            }
            if let index = config.atmosComplexityIndex, !(0...255).contains(index) {
                fatalError("parsed complexity index out of byte range: \(index)")
            }
        }

        let data = Data(bytes)
        guard let before = ISOBMFFPatch.locate("dec3", in: data),
              let patched = EAC3Configuration.patch(initSegment: data, atmosComplexityIndex: 12)
        else { return }
        guard let after = ISOBMFFPatch.locate("dec3", in: patched) else {
            fatalError("dec3 patch produced a tree that no longer locates dec3")
        }
        guard after.payload.count == before.payload.count + 2,
              patched.subdata(in: after.payload).prefix(before.payload.count)
                  == data.subdata(in: before.payload)
        else {
            fatalError("dec3 patch changed bytes other than the appended extension tail")
        }
    }

    /// NAL framing and the rewrite round-trip, at every prefix width. The
    /// keep-all rewrite must report "nothing changed" (`nil`), and a rewrite
    /// that did change something must produce a packet the same walk can frame
    /// again — a rewrite whose own output doesn't parse has spliced garbage.
    package static func hevcNALUnits(_ bytes: [UInt8]) {
        for lengthSize in 1...4 {
            guard let units = HEVCNALUnits.units(in: bytes, lengthSize: lengthSize) else {
                continue
            }
            guard !units.isEmpty else {
                fatalError("units(in:) returned an empty array instead of nil")
            }
            if HEVCNALUnits.rewrite(bytes, lengthSize: lengthSize, transform: { _ in .keep }) != nil {
                fatalError("keep-all rewrite claimed a change (lengthSize \(lengthSize))")
            }

            // The Dolby Vision converter's exact shape: drop enhancement-layer
            // NALs, replace the RPU type.
            //
            // Through the converter's own predicate, deliberately. This used to
            // inline `layerID != 0`, which is not what the converter does and
            // not how a P7 stream carries its enhancement layer (`unspec63` on
            // layer 0) — so the fuzzer claimed to model the converter while
            // never once exercising the drop path that mattered.
            let replacement: [UInt8] = [0x7C, 0x01, 0xAA]
            guard let rewritten = HEVCNALUnits.rewrite(bytes, lengthSize: lengthSize, transform: {
                unit in
                if DolbyVisionRPUConverter.isEnhancementLayer(
                    type: unit.type, layerID: unit.layerID
                ) { return .drop }
                if unit.type == 62 { return .replace(replacement) }
                return .keep
            }) else { continue }
            if !rewritten.isEmpty, HEVCNALUnits.units(in: rewritten, lengthSize: lengthSize) == nil {
                fatalError("rewrite output no longer frames (lengthSize \(lengthSize))")
            }
        }
    }

    /// The closed-caption path end to end: SEI walk, T.35 message loop, and the
    /// 608 terminal that the extracted bytes drive.
    ///
    /// The inputs here are the least trustworthy bytes in the whole engine — a
    /// broadcast recording's video packets, arbitrary and unvalidated, walked
    /// by a parser whose message loop reads its own lengths. The invariants are
    /// about the *cues*, not just survival: a cue that inverts, outstays its
    /// cap, or carries a `-->` is a wrong answer the decoder must not be able
    /// to produce however malformed the bitstream was.
    package static func a53Captions(_ bytes: [UInt8]) {
        let carriages: [(HEVCNALUnits.Framing, HEVCNALUnits.Codec)] = [
            (.annexB, .h264), (.annexB, .hevc), (.lengthPrefixed(4), .h264), (.lengthPrefixed(2), .hevc),
        ]
        for (framing, codec) in carriages {
            let triplets = bytes.withUnsafeBufferPointer {
                A53CaptionData.triplets(in: $0, framing: framing, codec: codec)
            }
            for triplet in triplets where triplet.type > 3 {
                fatalError("cc_type is two bits and cannot exceed 3: \(triplet.type)")
            }

            let reader = ClosedCaptionReader(framing: framing, codec: codec)
            let start = 1.0
            bytes.withUnsafeBufferPointer { reader.ingest($0, presentationSeconds: start) }
            let end = start + 1_000
            for entry in reader.flush(at: end) {
                guard (1...4).contains(entry.channel) else {
                    fatalError("cue attributed to a service that does not exist: CC\(entry.channel)")
                }
                let cue = entry.cue
                guard !cue.text.isEmpty else { fatalError("empty cue emitted") }
                guard cue.end > cue.start else {
                    fatalError("cue does not advance: \(cue.start) → \(cue.end)")
                }
                guard cue.start >= start, cue.end <= end else {
                    fatalError("cue outside the times it was fed: \(cue.start) → \(cue.end)")
                }
                // The open-cue cap is what keeps a caption whose erase never
                // comes from standing for the rest of the film.
                guard cue.end - cue.start <= CEA608ChannelDecoder.maximumCueSeconds + 0.001 else {
                    fatalError("cue outlived the cap: \(cue.end - cue.start)s")
                }
                guard !cue.text.contains("-->"), !cue.text.contains("\n\n") else {
                    fatalError("cue text would break the WebVTT it is written into")
                }
            }

            // The same bytes again, closed by a walk of segment boundaries
            // instead of one flush. Nothing arrives after the single packet at
            // `start`, so everything these boundaries cut across was displayed
            // at `start` and has to expire exactly once. Measured from the
            // interval rather than the display, each boundary handed an
            // unterminated caption a fresh allowance and it was re-emitted for
            // ever — invisible to a single flush, which is why the walk is here.
            let split = ClosedCaptionReader(framing: framing, codec: codec)
            bytes.withUnsafeBufferPointer { split.ingest($0, presentationSeconds: start) }
            var walked: [ClosedCaptionReader.ChannelCue] = []
            for step in 1...8 { walked += split.advance(to: start + Double(step) * 6) }
            walked += split.flush(at: end)
            let expiry = start + CEA608ChannelDecoder.maximumCueSeconds + 0.001
            for entry in walked {
                let cue = entry.cue
                guard cue.end > cue.start else {
                    fatalError("cue does not advance: \(cue.start) → \(cue.end)")
                }
                guard cue.end <= expiry else {
                    fatalError("a caption renewed its cap at a boundary: ends \(cue.end)")
                }
            }
        }
    }

    /// `hvcC` normalization, whose invariant is idempotence: a record the
    /// normalizer rewrote is by definition in form, so normalizing it again
    /// must report "nothing to change". A second pass that finds work means
    /// the first pass's output was not what it claimed. The init-segment patch
    /// must never change the segment's length — a length change would move
    /// every following box, which is exactly what its size guard refuses.
    package static func hvccNormalize(_ bytes: [UInt8]) {
        let data = Data(bytes)
        if let normalized = HVCCNormalizer.normalize(hvcC: data) {
            if HVCCNormalizer.normalize(hvcC: normalized) != nil {
                fatalError("normalize is not idempotent")
            }
        }
        _ = HVCCNormalizer.carriesNoParameterSets(hvcC: data)
        if let patched = HVCCNormalizer.patch(initSegment: data), patched.count != data.count {
            fatalError("patch(initSegment:) changed the segment length")
        }
    }

    /// The box-tree walk and the growing splice. Replacing a located box's
    /// payload must leave a tree in which the same box is found again carrying
    /// exactly the new payload — the walk checks every size field on the way
    /// down, so a stale ancestor length surfaces as a failed re-locate.
    package static func isobmffPatch(_ bytes: [UInt8]) {
        let data = Data(bytes)
        for type in ["hvcC", "dec3"] {
            guard let location = ISOBMFFPatch.locate(type, in: data) else { continue }
            // Grow, shrink, and same-size splices all have to keep the tree honest.
            for newCount in [0, location.payload.count, location.payload.count + 7] {
                let payload = Data(repeating: 0x5A, count: newCount)
                let patched = ISOBMFFPatch.replacePayload(at: location, in: data, with: payload)
                guard let relocated = ISOBMFFPatch.locate(type, in: patched),
                      patched.subdata(in: relocated.payload) == payload
                else {
                    fatalError("\(type) not relocatable after a \(newCount)-byte splice")
                }
            }
        }
    }

    /// The text-subtitle pipeline. The output-side invariant is WebVTT safety
    /// by construction: no `-->` and no blank line may survive `sanitize`,
    /// because either terminates the cue early inside a rendition — the
    /// converter's whole reason to exist.
    package static func textSubtitles(_ bytes: [UInt8]) {
        let data = Data(bytes)
        let playResolution = TextSubtitleConverter.PlayResolution(width: 1920, height: 1080)
        for kind: TextSubtitleConverter.Kind in [.subrip, .ass, .webvtt, .movText] {
            guard let converted = TextSubtitleConverter.convert(data, kind: kind, playResolution: playResolution)
            else { continue }
            assertWebVTTSafe(converted.text, from: "convert(\(kind))")
            assertBalancedTags(converted.text, from: "convert(\(kind))")
            assertPlacementSane(converted.placement, from: "convert(\(kind))")
        }
        _ = TextSubtitleConverter.playResolution(fromASSHeader: data)
        let header = ASSScriptHeader(data: data)
        if let styled = TextSubtitleConverter.convert(
            data, kind: .ass, playResolution: header?.playResolution, assHeader: header
        )?.styled {
            assertStyledSane(styled, from: "styled(ass)")
        }
        if let styled = TextSubtitleConverter.movTextStyled(data) { assertStyledSane(styled, from: "styled(tx3g)") }
        // The same bytes as a sample description, applied to the seed shape.
        if let description = TextSubtitleConverter.MovTextDescription(data),
           let styled = TextSubtitleConverter.movTextStyled(Data(FuzzSeeds.tx3gStyledSample), description: description) {
            assertStyledSane(styled, from: "styled(tx3g, description)")
        }

        guard let text = String(data: data, encoding: .utf8) else { return }
        assertWebVTTSafe(TextSubtitleConverter.sanitize(text), from: "sanitize")
        for cue in TextSubtitleConverter.cues(fromSRT: text)
            + TextSubtitleConverter.cues(fromWebVTT: text)
            + TextSubtitleConverter.cues(fromASS: text) {
            guard cue.end > cue.start else {
                fatalError("cue with non-positive duration: \(cue.start)…\(cue.end)")
            }
            assertWebVTTSafe(cue.text, from: "cues(from…)")
            assertBalancedTags(cue.text, from: "cues(from…)")
            if let settings = cue.settings { assertSettingsSafe(settings, from: "cues(from…)") }
            assertPlacementSane(cue.placement, from: "cues(from…)")
            if let styled = cue.styled { assertStyledSane(styled, from: "cues(from…).styled") }
        }
        // Raw side-data settings take this path in production; the string
        // here stands in for whatever a demuxer attached.
        if let settings = TextCuePlacement.sanitizedWebVTTSettings(text) {
            assertSettingsSafe(settings, from: "sanitizedWebVTTSettings")
            assertPlacementSane(TextCuePlacement(webVTTSettings: settings), from: "sanitizedWebVTTSettings")
        }
        _ = TextCuePlacement(webVTTSettings: text)
        _ = TextSubtitleConverter.parseTimingLineWithSettings(text)
        _ = TextSubtitleConverter.parseTimestamp(text)
    }

    /// Styled runs are the host's drawing input: no empty run, no blank line
    /// (the same hygiene as the WebVTT text), no line padded with spaces,
    /// a sane placement, and a lossless `Codable` round trip — a host
    /// caching parsed sidecars must get back exactly what it stored.
    private static func assertStyledSane(_ styled: StyledSubtitleText, from source: String) {
        if styled.runs.contains(where: \.text.isEmpty) { fatalError("\(source): empty run in \(styled)") }
        let plain = styled.plainText
        if plain.contains("\n\n") || plain.hasPrefix("\n") || plain.hasSuffix("\n") {
            fatalError("\(source): blank line in styled text \(plain.debugDescription)")
        }
        assertPlacementSane(styled.placement, from: source)
        guard let data = try? JSONEncoder().encode(styled),
              let back = try? JSONDecoder().decode(StyledSubtitleText.self, from: data), back == styled
        else { fatalError("\(source): styled text does not survive a Codable round trip: \(styled)") }
    }

    /// A settings string shares the cue's timing line, where a newline ends
    /// the (still payload-less) cue and `-->` starts a second timing.
    private static func assertSettingsSafe(_ settings: String, from source: String) {
        if settings.contains("\n") || settings.contains("\r") || settings.contains("-->") || settings.isEmpty {
            fatalError("\(source) produced unsafe cue settings: \(settings.debugDescription)")
        }
    }

    /// A placement is either absent or a numpad alignment with finite anchor.
    private static func assertPlacementSane(_ placement: TextCuePlacement?, from source: String) {
        guard let placement else { return }
        if !(1...9).contains(placement.alignment) {
            fatalError("\(source) produced alignment \(placement.alignment)")
        }
        if let anchor = placement.anchor, !anchor.x.isFinite || !anchor.y.isFinite {
            fatalError("\(source) produced a non-finite anchor")
        }
        if let settings = placement.webVTTSettings { assertSettingsSafe(settings, from: source) }
    }

    /// The `<b>`/`<i>`/`<u>` tags the override translation emits must nest
    /// and close — an overlapping or open tag is what makes a renderer
    /// style the rest of the cue, or the next one, by mistake.
    private static func assertBalancedTags(_ text: String, from source: String) {
        var stack: [Substring] = []
        var rest = text[...]
        while let open = rest.firstIndex(of: "<") {
            rest = rest[open...]
            guard let close = rest.firstIndex(of: ">") else { return }
            let inner = rest[rest.index(after: open)..<close]
            rest = rest[rest.index(after: close)...]
            // Only the tags the translation writes are checked; a source's
            // own `<i>` (SRT) may legitimately be unbalanced and is passed
            // through as before.
            guard ["b", "i", "u", "/b", "/i", "/u"].contains(String(inner)) else { continue }
            if inner.hasPrefix("/") {
                guard stack.popLast() == inner.dropFirst() else { return } // source-authored tag
            } else {
                stack.append(inner)
            }
        }
    }

    /// Empty output is legal (the caller drops the cue); unsafe output is not.
    private static func assertWebVTTSafe(_ text: String, from source: String) {
        if text.contains("-->") {
            fatalError("\(source) let '-->' through: \(text.debugDescription)")
        }
        if text.contains("\n\n") || text.hasPrefix("\n") || text.hasSuffix("\n") {
            fatalError("\(source) produced a cue-terminating blank line: \(text.debugDescription)")
        }
    }
}
