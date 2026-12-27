# AGENTS.md — guide for AI contributors

This file is the contract between PrismCore and any AI coding agent working on
it — **Claude Code**, **Codex**, **Gemini**, **Copilot**, **Cursor**, or
whatever opens this repository next. Read it in full before changing anything.
Humans: it works as onboarding too.

---

## Fast read order

1. [`README.md`](README.md) — what the engine handles and how to call it
2. `AGENTS.md` *(this file)* — how we work, and what has already bitten us
3. [`CHANGELOG.md`](CHANGELOG.md) — what actually landed, newest first

Then open Swift files, starting from `PrismCoreSession` (the front door).

### The engine in one paragraph

PrismCore turns media `AVPlayer` cannot open into media it can. The **remux
path** (the main one) demuxes with libavformat, stream-copies video and audio
into HLS-fMP4 on disk, and serves it from a loopback HTTP server — so the host
plays a plain `AVPlayer` and keeps hardware decode, PiP, AirPlay, native track
selection and the tvOS display handshake. Video is never re-encoded. Audio
AVPlayer takes is stream-copied — EAC3+JOC Atmos included, with its `dec3`
extension re-applied so it stays object audio — and the rest is bridged, i.e.
re-encoded: EAC3 5.1 by default (AAC 5.1 without the `eac3` encoder), FLAC up
to 7.1 with `.lossless`, APAC 7.1.4 from TrueHD with `.heights` (OS 26).
TrueHD and DTS:X object metadata does not survive the bridge. Dolby Vision
Profiles 5, 8.1 and 8.4 stay Dolby Vision; Profile 7 is converted to
single-layer 8.1 in flight, which drops the enhancement layer. DV is signalled
only to a display whose `DisplayCapabilities.isDolbyVisionCapable` is true,
which `current()` never reports on macOS. The **software path** is a real
player for what AVPlayer cannot decode at all (VP9, MPEG-2, VC-1, verified-interlaced H.264): libavcodec into an
`AVSampleBufferDisplayLayer` with its own clock. `PrismCoreEngine.decide` picks
between them; a host that has no surface for the software path can decline it
and route elsewhere.

---

## House rules

- **Never copy code from the referenční implementace.** It is prior art we
  study for *approach* only (LGPL-3.0 vs our LGPL-2.1+, and it is someone else's
  work). Read it, describe the mechanism in your own words, then design ours.
  Saying "convergent with the referenční implementace" in a PR is good;
  lifting a function is not.
- **Comments explain *why*, never *what*.** A comment that restates the line
  above it is noise. A comment that records the failure a line prevents is the
  most valuable thing in this repo — most of the notes below started as one.
- **Claims need evidence.** "This is faster" means a measurement in the PR body.
  "This works" means a test or a named device run. See *Measuring* below for the
  trap that already caught us once.
- **Every release gets a CHANGELOG entry**, and every changed behaviour gets its
  reasoning recorded — including the things we tried and reverted, which are
  often more useful than what shipped.

---

## Field notes — the things that cost hours

These are all real. Each one was found the hard way; none is obvious from the
API surface.

### FFmpeg / libavformat

- **`AVCodecParameters.profile` is a claim, not a fact — never gate behaviour
  on it.** `AV_PROFILE_EAC3_DDP_ATMOS` appears only when
  `avformat_find_stream_info` happened to decode an E-AC-3 frame while
  sampling, and `SourceOpenTuning` caps that sampling at 4 MB / 2 s, so a
  sparsely interleaved UHD remux can analyse clean with the flag unset. The
  JOC declaration used to be gated on it and silently downgraded real Atmos to
  DD+; `EAC3Syncframe` reads the bitstream instead, on every stream-copied
  E-AC-3 track, and `ObjectAudioFinding` publishes what it found. The same
  caution applies to any other profile-derived verdict.
- **`avformat_find_stream_info` is not optional, and not just knowledge.** It
  also fills fields the *muxer* needs — an EAC3 track's frame size most
  sharply. A context that skipped it produces a perfectly correct-looking
  manifest and then fails on `av_interleaved_write_frame` (`-22`). This is why
  the probe hands over its **context** (`ProbedSource`), never merely its
  conclusions. Tried the other way in 1.1.2; reverted the same day.
- **`interrupt_callback` must be set BEFORE `avformat_open_input`.** The read
  path checks `URLContext.interrupt_callback` (`libavformat/avio.c:515`), which
  is populated when the context is created (`avio.c:189`). Setting it on the
  `AVFormatContext` afterwards reaches only the few places that read
  `s->interrupt_callback` directly — *not* the blocking reads. 1.1.1's bounded
  index-load seek made exactly this mistake and bounded nothing; since 1.3.1
  every open site installs a permanent, disarmed `ReadInterruptGuard` at
  `avformat_alloc_context` time, armed around the bounded operations — the
  index-load seek, thumbnail seeks, and (since 1.8.2) the whole probe and the
  remuxer's fallback open, because a server that accepts and then starves the
  reads had left the host with neither a verdict nor an error for minutes.
  Three corollaries: the guard must travel with an adopted context
  (`ProbedSource` carries it); an aborted read latches `AVERROR_EXIT` in
  `AVIOContext.error`, which has to be cleared before the context can read
  again; and `avformat_find_stream_info` SWALLOWS aborted reads — cut off
  mid-analysis it returns success with half-filled parameters, so an expired
  budget has to be checked on the clock, not inferred from the return code.
- **Container-level aspect ratio lives on `AVStream.sample_aspect_ratio`**, not
  in codecpar. An MKV's `DisplayWidth`/`Height` — how anamorphic DVD rips are
  tagged — is dropped by a codecpar-only copy. FFmpeg's *own* hls demuxer has
  the same bug (`hls.c:2040`), which is why the SAR test asserts on the `pasp`
  box bytes of the served init segment rather than re-probing the playlist.
- **A Matroska without Cues turns any timestamp seek into a linear scan** of
  the whole container. On a 5.4 GB file over SMB that is 66 s for one seek. Do
  not assume a seek is bounded because the file is "local".
- **`AV_FRAME_FLAG_INTERLACED` is `1 << 3`.** `1 << 2` is `DISCARD`. Using the
  wrong one makes every stream look progressive and the mistake is invisible
  without a test.
- **`yadif`/`bwdif` stamp their output in half the input's time base**
  (`ff_yadif_config_output_common`), so a second field can sit between two
  frames. Take `av_buffersink_get_time_base`, never the stream's: read as
  stream ticks, deinterlaced video ran at half speed, and a test that only
  asserted rising PTS did not notice.
- **A subtitle codec context needs `pkt_timebase` set before `avcodec_open2`**,
  or `AVSubtitle.pts` stays `NOPTS` and every decoded event is silently
  dropped. Cost: 2000 PGS packets, 0 cues, no error anywhere.
- **`av_seek_frame` trips assertions in `matroskadec.c`** with nested elements;
  prefer `avformat_seek_file`, and flush after seeking.
- **There is no libavformat API for a container's byte layout.** Where a
  header ends and where the first media element starts are not derivable from
  an `AVFormatContext`: `avio_tell` after the open is the *probe buffer's*
  position, not the header's length, and a first packet's `pos` is a
  per-demuxer convention (the cluster for one format, the block for another).
  `ContainerLayoutScanner` walks the top-level element framing by hand for
  exactly this reason — IDs and declared lengths only, never a payload — and
  the numbers it produces cross a network to a process that cannot check
  them, which is why the export says `unknown` for everything it did not
  measure. `IndexLocation.none` and `IndexCompleteness.absent` need positive
  evidence that a container declares no index; **an empty index table at open
  is not that evidence** (a Matroska's Cues are at the tail and nothing has
  read them yet), and reporting `none` from silence sends a consumer straight
  past a real index.

### Building the FFmpeg xcframeworks

- **A build can succeed and silently ship without the feature you built it
  for.** FFmpeg's configure does not fail on an unmet filter dependency — it
  logs `WARNING: Disabled <x> because not all dependencies are satisfied: …`
  and carries on. Check `config_components.h` for the `CONFIG_*` define (filter
  and codec defines live there, not in `config.h`) **before** publishing
  anything. Two full builds were published-ready and useless before this rule
  existed.
- **The Metal toolchain is registered to one Xcode.** `yadif_videotoolbox`
  needs Metal, which in Xcode 26 is a separate download
  (`xcodebuild -downloadComponent MetalToolchain`) installed as a *cryptex
  mount* tied to a single Xcode installation. Point `DEVELOPER_DIR` at a
  different one and `xcrun metal` fails — which is easy to do, because
  `DEVELOPER_DIR` also has to be set for an unrelated reason (below). Check
  with `xcrun -sdk macosx metal --version` **under the same `DEVELOPER_DIR` the
  build will use**.
- **MPVKit's build scripts sanitize their subprocess environment**, dropping
  `DEVELOPER_DIR` — so every `xcrun --sdk …` resolves against `xcode-select`,
  which on a machine with Command Line Tools installed means no tvOS/xrOS SDK
  and a build that dies partway through. Patch `Utility.launch` to propagate it.

- **FFmpeg's `configure` refuses a source path containing whitespace**
  ("Out of tree builds are impossible with whitespace in source path"), and
  MPVKit always builds out of tree. A volume named `T5 500GB` cannot host the
  build directly; a sparse bundle on it, mounted at a space-free path
  (`hdiutil attach -mountpoint /Volumes/mpvbuild …`), can.
- **Where the shipped build comes from.** `Package.swift` resolves
  `Wenzlik/MPVKit`: MPVKit's tag with one commit on its build scripts (the
  `eac3` encoder, `yadif_videotoolbox`, `DEVELOPER_DIR`, a `VERSION` stamp so
  `av_version_info()` names the build) and one on its `Package.swift` (the
  seven FFmpeg binary targets point at the fork's release). Rebuild with
  `make build version=<tag>` from that checkout; libmpv stays upstream's, so
  FFmpeg's source tag and configure line must stay the ones upstream's libmpv
  was built against.

### Muxing to fMP4 (`FMP4SegmentWriter`, `HLSRemuxer`)

- **movenc defaults HEVC to `hev1`, not `hvc1`.** Apple's HLS rules want
  `hvc1`, and `HVCCNormalizer` asserts `array_completeness = 1`, which
  contradicts `hev1` — movenc resolves that by writing **no `hvcC` box at
  all**. Set the fourcc explicitly.
- **The `hvcC` is normalized twice on purpose**: on the input extradata, and
  again on the produced init segment, because the muxer rebuilds the record
  when it writes the sample entry.
- **`delay_moov` is mandatory for EAC3.** movenc builds the `dec3` sample entry
  from parsed packets and refuses an up-front moov.
- Dolby Vision Profile 5 needs the `dvh1` fourcc — an `hvc1` entry over P5
  decodes to green-and-purple. Profile 8.x deliberately keeps `hvc1`, because
  its base layer *is* the fallback.
- **A user's "Dolby Vision off" is `dolbyVisionPreference`, never a lie in
  `DisplayCapabilities`.** Profile 5 has no base layer, ignores the
  preference, and gets its `dvh1.05.LL` master on any HDR display; a refused
  P5 master falls back once to the media playlist, never to a DV-less master
  (there is no claim to drop), and a refused media playlist ends the chain
  (`PrismCoreSession.NoMasterToFallBackFrom`).
- A Profile 5 record over a BT.2020 YCbCr PQ/HLG VUI contradicts itself; the
  first RPU decides (`DolbyVisionRecordAudit`). No `dvh1`/`colr`/playlist
  detail can fix a picture whose record is wrong, so don't look for one there.

### TrueHD Atmos heights (`HeightsBridge`, `Rust/TrueHDObjects`)

- **SwiftPM caches the evaluated manifest, filesystem checks included.**
  `Package.swift` always links `TrueHDObjects` (part of the default package
  again since 3.7.2; the release zip by URL + checksum), and a local
  `Rust/TrueHDObjects/build/TrueHDObjects.xcframework` wins when it exists. A
  manifest evaluated before the local build ran keeps resolving the release
  zip, so the first build after creating (or deleting) the framework needs
  `--manifest-cache none`. Runtime stays opt-in: `objectAudioRendering`
  defaults to `.off`.
- **APAC's DRC setting is its latency.** Every configuration but `.none`
  holds audio before its first packet — 1.51 s (`.capture`, the default),
  10 s (`.music`, `.voice`), 20 s (`.movie`) — and a rendition cut on the
  video's boundaries would ship every segment short by that much. `.none` is
  why it works; it is also the one Apple guideline (DRC metadata) it misses.
- **Stamp APAC like AVAssetWriter does: priming before the source time.**
  AVAssetWriter's own HLS fragments start at T − 2048 frames for a session
  started at T. Stamped from T instead, every sample plays 43 ms late. The
  round-trip test decodes the served fMP4 with AVFoundation and pins the
  onset to within 2 ms.
- **With `.none`, every APAC packet is an entry point** — decoding from any
  packet is bit-identical to decoding from the first, and the encoder flags
  each one independent — so segments need no sync-packet grid. (AVAssetWriter
  with its default DRC marks only every 75th packet sync; don't copy its
  sample flags.)
- **FFmpeg's experimental TrueHD encoder rotates the front three channels**
  (asked for L/R/C, both FFmpeg's decoder and the truehd crate read R/C/L).
  The tones fixture's expectations follow the decoders.
- **ffmpeg treats a `.mlp` file as MLP** ("only supports up to 2
  substreams") even when it is TrueHD; pass `-f truehd` for truehd's test
  streams.
- **`producedNoAudio` is not an error for the heights bridge.** It skips
  packets until a major sync on purpose, so a re-anchor into the last
  ~107 ms of a stream has input and no output; thrown from `flush`, that
  ended the producer — video included (review r1).
- **A rendition's codec is a promise once the master read it.** Fallbacks
  that change the encoder (`makeBridge`) are allowed only before
  `rendition(groupID:)` was called; after that a failed rebuild produces
  nothing rather than foreign fragments under the served init (review r2).
- **Every pre-master read needs a budget.** `TrueHDAtmosScout` arms the
  context's `ReadInterruptGuard` (750 ms) and checks bytes; unbounded, a
  30 KB/s source held it 17.5 s in the regression test.
- **The TrueHD profile is not evidence for heights either.** Gate on the
  bitstream (`TrueHDAtmosScout`, before the master), as the E-AC-3 JOC
  note above says for E-AC-3.
- **The exact object render is what `.heights` plays; the split is its
  fallback.** `truehd_objects_open` renders the objects (TS 103 448, `render.rs`)
  and hands the stream to the bed split (`split.rs`, what 3.8 shipped) at the
  next major sync (at once while the 7.1 is still decoded beside the objects)
  when it meets metadata it does not place; the split has its
  own bed fallback. Until its first metadata the render holds the audio and
  decodes the 7.1 beside it, so when no metadata comes within 0.5 s (or the
  first is refused, by the render or by both) the split plays from the first
  sample and reports exactly as 3.8 did, never silence; metadata the render places brings it back at the
  next major sync. Switch the decoder between its one- and two-presentation
  calls only with a restart at a major sync: carried over, the PCM differs.
  Measured, the render keeps the objects' waveforms (the
  split's height feeds correlate ~0.9 with it where floor and height objects
  share bins) at a third of the split's CPU. `truehd_objects_open_exact` and
  `truehd_objects_open_split` open either alone, for measurement and
  listening. The Cargo feature `exact-render` is a no-op kept for old
  commands.
- **The renderer's frame is wider than most outputs.** `render::CHANNELS` is
  the widest layout (9.1.6, 16) and every layout renders into that frame, its
  own channels first; the session hands out only `Layout::channels()` (12 for
  7.1.4). The split and `point_gains` stay 7.1.4 (the frame's first 12) and
  are routed into the layout after. Count output frames by the layout's
  channels, never by `CHANNELS`. 9.1.6 is not a TS 103 448 layout: its targets
  are a subset of table A.9 (22.2) keeping every 7.1.4 target, so nothing
  7.1.4 places on a speaker moves (CHANGELOG 4.0.4).
- **Do not fall back to the split under load.** It costs 2.4–3.4× the render.
  `HeightsBridge` asks for the bed (`truehd_objects_request_bed`) when its
  chain runs under 2× real time over 10 s of audio, one way per epoch; it
  applies at the next major sync, gaplessly.
- **Every sample stays on its index.** `HeightsBridge` stamps by sample
  count from one anchor, so no path or switch may drop, add or move a sample
  (`switches_keep_every_sample_in_place`). The split's 32 ms delay is hidden
  (its first outputs are dropped, its tail flushed): a mid-stream switch
  delays delivery, not timestamps.
- **The bed's levels are not the objects'.** A film's 7.1 measured its four
  surrounds 1.5 dB under the objects' floor projection; the split matches each
  channel's level adaptively (±3 dB). Without that, ~4 % of the energy
  landed on the wrong speaker against the exact render; with it, ~1 %.
- **Do not rebuild the decoder after a seek from the middle of a stream.**
  It can only start at a major sync, and the renderer's output is anchored
  on the first access unit fed; packets before the first restart unit are
  skipped on the Swift side (`TrueHDMajorSync.startsWithMajorSync`) so the
  anchor is that unit's own PTS.

### Threading

- **The producer owns a thread; never put it back on the pool.**
  `HLSRemuxer.run()` blocks in FFmpeg reads and then parks at EOF for the whole
  session, so it runs on a `ProducerThread`, not a `Task.detached`. On the
  cooperative pool it holds a thread for the length of a film, and several
  sessions at once park enough producers to saturate the pool — at which point
  the async work that would release them (`stop()`, a demand fetch) cannot run
  and everything deadlocks. That was a suite hang, once in four runs (#44).
  Tests that drive `HLSRemuxer` directly use `ProducerThread` for the same
  reason.
- **A condition signal needs a state change behind it.** `DemandCoordinator`'s
  park is woken by `requestProduction` (which sets `requestedAnchor` under the
  lock) or by `cancel()` — which sets its flag *first* and then calls `wake()`.
  A bare `wake()` can be lost to a producer that has not yet reached its wait,
  which is what the one-second backstop in `waitForAnchorRequest` is for: a
  safety net, not the mechanism.

### tvOS display handshake (`DisplayCriteriaController`)

- Criteria must be programmed and settled **before** the host loads the
  playlist. tvOS validates an HDR variant's `VIDEO-RANGE` against the panel's
  *current* mode, synchronously — a PQ master handed to an SDR-parked panel
  fails outright (`-11868`), it does not switch or tone-map.
- **The in-progress flag clearing is ambiguous on an HDR target.** A panel that
  finished quietly and one that aborted the switch look identical at that
  moment. Since 1.1.0 the settle keeps watching for a real HDR signal and
  reports `clearedWithoutHDRSignal` if none comes.
- Panels advertise HDR they cannot usefully *display*. One 1080p set in the
  field accepts HDR10 and shows it washed out; the honest answer there is SDR,
  and the rejection fallback already produces it.

---

## Measuring

There is an opt-in harness: `StartupCostBenchmark`, enabled by pointing
`PRISMCORE_BENCH` at real media (a path **or an `http://` URL`**). It breaks
startup into probe / second open / `start()` / first fetch.

**Measure over HTTP, not a mounted share.** This already caught us out: an
SMB-mounted file reads locally and cached, so the double-open measured as 21 ms
of noise and the conclusion ("not worth fixing") was wrong. The same work over
HTTP was hundreds of milliseconds, twice per playback. Hosts reach media over
the network; benchmark the transport they actually use.

Byte-counting through a toy HTTP server is unreliable for the same class of
reason: an open-ended range means the server keeps writing until the client
hangs up, so "bytes served" includes socket slack and varies run to run. Prefer
repeated timings with a warm cache, and report the spread, not one number.

**Model the host's proxy, not just the origin.** Aether does not hand this
engine a server URL — it hands it a localhost range proxy, and that proxy
fetches each forwarded window *whole* before it writes a byte (8 MB bites).
FFmpeg's HTTP asks for `bytes=N-`, so every open and every backward seek waits
for a full bite: on the 2026-09-19 field log, 10.5 s for the open and another
for the plan's rewind, from a source whose header is a few kilobytes. A
Range-capable server that answers immediately hides this completely.
`Scripts/proxy-model-server.py` is that origin, and
`StartupCheckpointBenchmark` prints the host's own log line against it; the
number that matters is **requests × bite**, not bytes.

**The benchmark server must support Range requests.** `python3 -m http.server`
does not — it answers every Range with a 200 and the whole file, libavformat
concludes the stream cannot seek, the Matroska Cues at the tail never load, and
every plan silently degrades to the uniform basis (no demand mode at all). The
same file over a Range-capable server plans on the keyframe index. If a
benchmark shows `basis=uniform` on a file that has Cues, suspect the server
before the planner.

### Reproducing with `prismcore-cli`

A field report no longer needs a device build for the first questions.
`swift run prismcore-cli <command> <url-or-path>` (macOS only):

- `probe`: `SourceInfo`, the container structure (`--structure
  none|layout|full`), the probe's phase timings, and the `decide` verdict
  with its reason. A decline is a verdict, so it exits 0. Exit 2 means the
  source could not be read at all.
- `serve`: a remux session built the way a host builds one (probe → decide →
  `PrismCoreSession(probed:)`). It prints the loopback playlist URL and runs
  until Enter, Ctrl-C or `--for SECONDS`, then calls `stop()`. Open the URL
  in Safari or QuickTime Player.
- `bench`: `StartupCheckpointRun`, the **same code** the opt-in
  `StartupCheckpointBenchmark` prints through, so a CLI line and a harness
  line compare term by term. `--runs N` prints the spread.
- `segverify`: fetches every served segment over HTTP, as a player would, and
  decodes init + that one fragment with a fresh libavformat/libavcodec pair
  (`SegmentVerifier`). It names each segment that does not open on a
  keyframe, fails to demux or decode, is listed but not served, or loses
  pictures. An open GOP's leading pictures and an `#EXTINF` far from the
  media's length are warnings. `--hls` verifies an existing playlist
  without remuxing, sending `-H` on every request (master, media playlists,
  init, fragments). Byte-range segments (`EXT-X-BYTERANGE`, `EXT-X-MAP`
  `BYTERANGE`) are fetched as ranges, each map applies to the segments after
  it, and a playlist that has not ended is followed by **media sequence**,
  not position — a sliding window re-indexed by position skips whatever
  slid in. A check that could not be made — a stream this build has no
  decoder for, a segment that left the window before it was fetched,
  encrypted segments — is an `unverified` finding and **exit 69, never
  `ok`**: nothing was found wrong, and nothing was shown right.
- `validate`: serves, then runs Apple's `mediastreamvalidator` in `--out
  DIR`, and `hlsreport` over its JSON when that tool is present too. **Opt-in
  on Apple's HTTP Live Streaming Tools**, which CI and most machines do not
  have: the tools come from `PATH` or `$PRISMCORE_MEDIASTREAMVALIDATOR` /
  `$PRISMCORE_HLSREPORT`, and a missing validator prints a notice and exits 0.
  `--require-validator` turns that into exit 69. The hermetic suite never
  runs it.

Ctrl-C / SIGTERM reach every phase, the probe and `start()` included —
neither observes task cancellation, so each is raced against the stop
(`untilStopped`) and the session is stopped under a `start()` that lost.
An interrupt exits 130, except `serve` once its URL is printed, where
Ctrl-C is the intended end and exits 0.

The shared options are `-H "Name: value"` (repeatable), `--coordinated-http`,
`--budget SECONDS` and `--display sdr|hdr|dv`, and `-v` turns on libav*
warnings and engine notices. Everything in *Measuring* applies unchanged:
point it at an **HTTP** origin, and at `Scripts/proxy-model-server.py` when
the question is what the integrating host's range proxy costs.

**What the CLI cannot tell you.** It runs on a Mac. libavcodec judges the
segments and a loopback server serves them, and neither of those is a tvOS
player or a TV. The tvOS display
handshake (criteria, settle, `-11868` on an SDR-parked panel), Dolby Vision
presentation on a real panel, and Atmos passthrough to a receiver are still
decided only on the device. A clean `segverify` / `validate` makes those
runs shorter. It does not replace them.

---

## Testing

- Swift Testing. `swift test --filter` matches **function names**, not the
  display strings in `@Test("…")`. Filtering on a suite title silently runs
  nothing ("No matching test cases were run").
- Some tests need Xcode's toolchain rather than the Command Line Tools —
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`. A
  missing `Testing.framework` at *runtime* is this, not a broken test.
- **Opt-in harnesses for what a fixture cannot carry**, gated on an environment
  variable so CI stays hermetic:
  - `PRISMCORE_MEDIA` — real-media probe/DV verification
  - `PRISMCORE_PGS_MEDIA` — the OCR subtitle pipeline (no FFmpeg build can
    *encode* PGS, so there is no committable fixture)
  - `PRISMCORE_HDR10PLUS_MEDIA` — the HDR10+ scout on a real encode (the
    fixtures' SEI is script-injected; see `generate_hdr10plus.sh`)
  - `PRISMCORE_BENCH` — startup cost
  - `PRISMCORE_HW_DECODE=1` — the real hardware-decode query (iOS 17+; the
    routing rules are pinned on an injected device answer)
  - `PRISMCORE_TRUEHD_VECTORS` — real Atmos through a whole heights session
    (the truehd crate's test streams in Cargo's checkout, not redistributable
    here); `TRUEHD_OBJECTS_VECTORS` is the same for `cargo test`
  - `PRISMCORE_HEIGHTS_BENCH` — heights chain throughput on a TrueHD Atmos file
  - `PRISMCORE_HEIGHTS_EXPORT` — a file's heights to 7.1.4 CAF and APAC `.mp4`
    for listening (`heightsListeningExport`: `.heights.*` and the split's
    `.split.*`); `TRUEHD_OBJECTS_COMPARE` compares the split with the exact
    render on raw `.thd` in `cargo test --features exact-render`
    (`Rust/TrueHDObjects/scripts/measure-heights.sh` runs the full measurement:
    synthetic scenes plus any `.thd` given; `docs/ObjectAudioMeasurement.md`)
- Fixtures are synthetic (`testsrc2` + `sine`), generated with system `ffmpeg`
  and committed under `Tests/PrismCoreTests/Fixtures/`. They prove the
  pipeline, never the premium claims — Atmos and Dolby Vision need real media
  and a device.

### Fuzzing

Every hand-written bitstream parser (JOC walk, `dec3`, HEVC NAL framing,
`hvcC` normalization, ISO-BMFF splice, text subtitles, A/53 captions, the
HDR10+ T.35 walk, the Dolby Vision RPU peak patch) is wired into
`FuzzTargets` (`Sources/PrismCore/Fuzz/`) — uniform `bytes in → invariants
checked` entry points, `package` access so the test target and the fuzzer
executable share them. A target checks *wrong-answer* invariants, not just
crashes: rewrite round-trips, normalize idempotence, splice re-locatability,
WebVTT safety. New parser → new target + seed in `FuzzSeeds.corpus`, and the
`seedsAreAccepted` test must prove the seed reaches the deep path.

Three ways to run it:

- `FuzzSmokeTests` — always on, deterministic, sub-second. CI-grade floor.
- `swift run prismcore-fuzz hunt <target|all> [seconds] [rng-seed]` — blind
  mutation of the seed corpus, bounded by time. Prints its rng-seed so any
  crash reproduces. This found the `<i-->` cue escape in under a minute.
- `swift run prismcore-fuzz run <target> <files…>` — replay saved inputs
  (crash artifacts, corpus files).

**Xcode's Swift toolchain cannot build the coverage-guided shape** — it ships
no fuzzer runtime, and `-sanitize=fuzzer` is rejected outright ("unsupported
option"), which is why `hunt` exists. On a swift.org toolchain the libFuzzer
entry point builds with:

```
swift build --product prismcore-fuzz \
  -Xswiftc -DLIBFUZZER -Xswiftc -parse-as-library \
  -Xswiftc -sanitize=fuzzer,address
PRISMCORE_FUZZ_TARGET=<target> .build/debug/prismcore-fuzz corpus/
```

(The `LIBFUZZER` define swaps out the CLI `main` — libFuzzer brings its own.)

---

## Releasing

1. Land the change with a CHANGELOG entry under a new version heading, plus the
   link at the bottom of the file, and bump `PrismCoreVersion.current` to the
   same number — diagnostic reports name it, and a test fails while the two
   disagree.
2. `git tag X.Y.Z` — **always three components**. SPM only resolves full semver
   tags; a `1.2` tag is invisible to consumers. (Release *titles* may drop a
   trailing zero if you like; tags may not.)
3. `gh release create X.Y.Z` with notes that say what changed and why. Since
   1.0.0 this project follows full semver: breaking → major, feature → minor,
   fix → patch.
4. **`TrueHDObjects.xcframework.zip` only when it was rebuilt.** A release
   that changes `Rust/TrueHDObjects` builds it with
   `Rust/TrueHDObjects/build-xcframework.sh`, attaches the zip to the GitHub
   release, and points the `.binaryTarget(url:checksum:)` in `Package.swift` at
   that release with the new checksum (the script writes it next to the zip).
   A release that leaves the Rust sources alone keeps the URL of the last
   release that attached one and uploads nothing.
5. **Bump each host pin in all of its places or not at all.** Aether pins
   PrismCore exactly, in `project.yml` (`exactVersion:`) *and*
   `ci_scripts/Package.resolved.pinned` (pin PR against `staging`). Bumping one
   silently gives devices and TestFlight different engines — that happened
   (local 0.1.11, cloud 0.1.6) and is why the pin is exact. Wellspring (Nexus)
   pins it exactly too: `Package.swift` (`exact:`), `Package.resolved` and
   `PrismProbeReport.pinnedVersion` together (pin PR against `main`).

---

## Repository shape

```
Sources/PrismCore/
  PrismCoreSession.swift     the front door: start() → playlist URL, stop()
  PrismCoreEngine.swift      decide(for:) — remux vs software vs decline
  Probe/                     SourceProbe, ProbedSource, DisplayCapabilities,
                             SourceOpenTuning (read caps)
  Remux/                     HLSRemuxer (the producer), FMP4SegmentWriter,
                             AudioBridge, SegmentPlan, DemandCoordinator
  Loopback/                  LoopbackHTTPServer + segment providers
  Subtitles/                 WebVTT renditions, bitmap decode + OCR
  Display/                   tvOS criteria + settle
  DolbyVision/               DolbyVisionRPUConverter (P7 → 8.1 via libdovi),
                             HEVC NAL framing
  HLS/                       MasterPlaylistBuilder, MediaPlaylistWriter
  Preview/                   SeekPreviewService, resident segment store,
                             cached audio clips
  Fuzz/                      FuzzTargets + seed corpus (package access)
  Software/                  the decode-and-render path
  Diagnostics/               SessionDiagnosticReport (public); package-only
                             StartupCheckpointRun, SegmentVerifier (shared by
                             the CLI and the tests)
Sources/prismcore-cli/       macOS repro tool: probe, serve, validate, bench, segverify
Sources/prismcore-fuzz/      fuzzer executable: hunt / run, libFuzzer entry
Rust/TrueHDObjects/          TrueHD object renderer behind `.heights`, shipped
                             as an xcframework (build-xcframework.sh)
Scripts/                     proxy-model-server.py, the host-proxy origin for
                             benchmarks
Tests/PrismCoreTests/        Swift Testing, fixtures, opt-in harnesses
```

The host contract is deliberately small: build a session, `start()`, play the
URL, `stop()`. Everything else is the engine's business.
