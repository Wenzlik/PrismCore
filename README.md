<p align="center">
  <img src=".github/prismcore-logo.png" alt="PrismCore" width="360">
</p>

<p align="center">
  <b>A playback engine core for Apple platforms.</b><br>
  FFmpeg demuxes. Apple plays. Video is never re-encoded; Dolby Vision and EAC3 Atmos survive the trip.<br>
  No view, no controls, no state — you keep your AVPlayer and your UI.
</p>

<p align="center">
  <a href="https://github.com/Wenzlik/PrismCore/releases/latest"><img src="https://img.shields.io/github/v/release/Wenzlik/PrismCore?label=release&color=blue" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white" alt="Swift 6.0+">
  <img src="https://img.shields.io/badge/platforms-iOS%20%7C%20tvOS%20%7C%20macOS%20%7C%20visionOS-lightgrey" alt="Platforms">
  <img src="https://img.shields.io/badge/license-LGPL--2.1%2B%20%2B%20App%20Store%20Exception-lightgrey" alt="Licence">
</p>

---

## What it is

Any container libavformat can read (MKV, MPEG-TS, AVI, …) is remuxed on the fly
into **HLS-fMP4**, served from a loopback HTTP server on `127.0.0.1`, and handed
to a plain `AVPlayer` as a playlist URL. Video is never re-encoded — not a single
frame. Audio AVPlayer cannot take (TrueHD, DTS, …) is bridged, which does
re-encode it: to EAC3 5.1 by default (AAC 5.1 in a build without the `eac3`
encoder), FLAC up to 7.1 with `bridgedAudio: .lossless`, or APAC 7.1.4 with the
TrueHD-only `objectAudioRendering: .heights` (OS 26). Only EAC3+JOC Atmos is
stream-copied as object audio; TrueHD and DTS:X object metadata does not survive
the bridge. Apple's stack then does what only it can do on its own platforms:

- **hardware decode** (VideoToolbox),
- **Dolby Atmos passthrough** — EAC3+JOC is stream-copied, never decoded to PCM,
- **Dolby Vision** display engagement and the HDMI handshake,
- **Match Content** (frame rate + dynamic range) on tvOS,
- system-side HDR10 / HLG tone-mapping,
- and everything that rides along for free because it *is* AVPlayer: Picture in
  Picture, AirPlay, the Now Playing surface, spatial audio.

On Apple platforms the usual choice is between AVPlayer — deep OS integration,
but only Apple's containers — and an mpv- or VLC-derived engine, which plays
almost anything but renders its own frames and decodes audio to PCM, so Dolby
Vision and Atmos die at its door. PrismCore is the third option: FFmpeg's
container breadth in front of Apple's own playback stack.

For the handful of sources whose *video* AVPlayer cannot decode at all (VP9,
MPEG-2, VC-1, interlaced H.264), there is a software path — libavcodec into
`AVSampleBufferDisplayLayer` — so a host has one engine to call rather than two.

## Used by

| App | Platforms |
| --- | --- |
| [Aether](https://aetherplayer.com) | iOS, iPadOS, tvOS, macOS, visionOS |
| [Tentacle TV](https://github.com/Knaox/Tentacle-TV) | tvOS |

In Aether, PrismCore is the engine every non-Apple container routes through:
ahead of libmpv, behind plain AVFoundation for the files it can already open.

Shipping something on PrismCore? Open a pull request that adds one row to this
table: the app's name, a link, and its platforms.

## What it handles

| Area | Summary |
| --- | --- |
| Containers | Anything libavformat demuxes — MKV, MP4, MPEG-TS, AVI, WebM, FLV, … |
| Video (native) | H.264, HEVC (incl. Main 10), AV1 **where the device has a hardware decoder** — asked with `VTIsHardwareDecodeSupported`, not inferred from a chip name |
| Video (software) | VP9 / VP8, MPEG-2, MPEG-4 Part 2, VC-1 / WMV3, AV1 without hardware (libdav1d), interlaced H.264 with CPU `bwdif` deinterlace at field rate |
| HDR | HDR10 (PQ) and HLG, signaled honestly in the master playlist and tone-mapped by the system. Broadcast HLG behind an SDR / unspecified VUI is recognised by its `alternative_transfer_characteristics` SEI (preferred transfer 18) and served as HLG to an HDR display |
| Dolby Vision | Profile 5 (`dvh1` sample entry), 8.1 and 8.4 (`hvc1` + `SUPPLEMENTAL-CODECS`), **Profile 7 converted to single-layer 8.1** through libdovi (mode 2: the enhancement layer is dropped); 8.2's Rec.709 base plays as plain SDR because that is what it is. Dolby Vision is signalled only to a display that reports `DisplayCapabilities.isDolbyVisionCapable` — `DisplayCapabilities.current()` never does on macOS — and otherwise 8.1 and converted Profile 7 play as their HDR10 base, 8.4 as its HLG base. Profile 5 has no base layer and gets its `dvh1.05.LL` master on any HDR display (a refusal falls back once to the media playlist). A Profile 5 record over a VUI that declares a BT.2020 YCbCr HDR base — which a genuine P5 cannot — is checked against its first RPU, and served as the 7 or 8.x that RPU was authored as; `dolbyVisionPreference: .baseLayerOnly` presents the base layer of 7 / 8.x for a user who turned Dolby Vision off |
| HDR10+ | ST 2094-40 SEI is stream-copied like any other SEI. Opt-in **detection** (`hdr10Plus: .standard` on `SourceProbe.open`) reads a bounded run of video packets and reports `seen` / `notSeenWithinBudget` / `unknown` in `SourceInfo.hdr10Plus` — never "absent". Reporting only: no playlist or display-criteria signalling until a device run shows it helps |
| Dolby Atmos | EAC3+JOC **stream-copied**, and the `dec3` box's TS 103 420 type-A extension re-applied to the init segment — without it AVFoundation plays the same bitstream as plain DD+ |
| Audio (copy) | AAC (non-LATM), AC3, EAC3, FLAC, ALAC — bit-for-bit. A FLAC whose STREAMINFO declares blocks under 192 samples, which CoreMedia refuses to open, is bridged instead |
| Audio (bridge) | AAC-LATM / TrueHD / MLP / DTS / DTS-HD MA / MP3 / MP2 / Opus / Vorbis / PCM (and FLAC that CoreMedia refuses) → EAC3 5.1, 128 kbps per channel (AAC 5.1 in a build without the **`eac3` encoder**). Opt-in `bridgedAudio: .lossless`: **FLAC with the source's own channels up to 7.1, 24-bit**, for a route that takes 8 channels. A TrueHD track's whole 7.1 presentation comes through with nothing remixed or truncated whenever its layout is one FLAC carries (stereo, 5.1, 7.1). A bridged track that ends before the video plays silence to the video's end (planned shape; a stream-copied one still ends early) |
| TrueHD Atmos / DTS:X | **Objects are not preserved** — no public Apple API takes them from an app and no shippable encoder writes JOC (see *Dolby Atmos from TrueHD*). The bed is: 5.1 by default, the full 7.1 with `.lossless`. **Opt-in for TrueHD only:** `objectAudioRendering: .heights` renders its objects to 7.1.4 (or, where the render cannot place the metadata, derives 7.1.4 from the stream's 7.1, guided by its objects) and serves APAC, so the heights play (see *TrueHD Atmos with heights*; `.renderedHeights`). Each track says which in `audioTrackDeliveries[…].objectAudio` (`.preserved` / `.notPreserved` / `.none`). TrueHD Atmos is read off the stream's major sync, for every TrueHD track, selected or not. DTS:X still relies on the container's claim, because there is no bitstream reader for it yet |
| Multi-audio | Every viable track becomes an HLS alternate rendition with its language, name and channel count, so AVPlayer gets a real `AVMediaSelectionGroup` to switch on. `preferredAudioLanguage:` decides which one is `DEFAULT`, so playback starts in the right language instead of switching visibly after it. The software path switches too: `SoftwarePlaybackPipeline.selectAudioTrack(streamIndex:)` swaps the decoder mid-playback without touching the clock or the picture |
| Dialogue boost | Opt-in (`dialogueBoost:` on the session): extra "Dialogue Boost" renditions derived from the default track — which is the `preferredAudioLanguage:` track when one matched — decoded, centre channel favoured (bed −6 dB / −12 dB), re-encoded to EAC3 — marked `public.accessibility.enhances-speech-intelligibility` so hosts find them by characteristic. Engine-side because AVFoundation ignores `audioMix`/audio taps on HLS items. The base track stays bit-for-bit (Atmos included). An AC3 / EAC3 source is decoded without its dynamic range compression (`drc_scale` 0) — the full dynamics the stream-copied base plays at, as is every AC3 / EAC3 decode in the engine (software path, cached audio clips). Needs the `eac3` encoder and a centre-channel source; stereo would need `dialoguenhance`, which current builds don't ship |
| Headphones (virtual surround) | Opt-in (`headphoneVirtualizer: true` on the session, `Options.headphoneVirtualizer`): one extra rendition `"<track> (Headphones / Virtual Surround)"` derived from the default track like a dialogue-boost level — its 5.1 or 7.1 bed rendered binaurally by Apple's `AUSpatialMixer` (headphone HRTF, personalized where the system has one, no head tracking; LFE low-passed into both ears; −3 dB) and encoded AAC-LC stereo. Declared `AUTOSELECT=NO`, `DEFAULT=NO`, no characteristic, so AVFoundation never picks it: the host selects it by the exact name in `session.headphoneRenditions` when the route is wired/Bluetooth headphones, **not** on AirPods/Beats with Spatial Audio (or sets `AVPlayerItem.allowedAudioSpatializationFormats = .multichannel` while it plays — binaural stereo must not be spatialized again). Stereo/mono tracks, other layouts and systems without the mixer (`PrismCoreSession.isHeadphoneVirtualizerAvailable`) get none |
| Night mode / channel cap | Opt-in (`bridgedAudioProcessing:` on the session) for audio PrismCore re-encodes only — bridged tracks and dialogue-boost renditions; stream-copied tracks are never touched. `nightMode` compresses loud passages downward (`acompressor`, no make-up gain); `maxChannels` folds wider tracks down (`2` for stereo) and `CHANNELS` says so |
| Audio description | A track flagged visual-impaired in the container is declared `CHARACTERISTICS="public.accessibility.describes-video"` (`AudioTrackInfo.isAudioDescription`) |
| Subtitles (text) | SubRip / ASS / SSA / WebVTT / mov_text converted during the remux read into segmented WebVTT renditions, cut on the video's own boundaries — so text survives PiP and AirPlay instead of living in a host overlay. ASS inline italics / bold / underline become WebVTT tags; `\an` / `\pos` placement and a WebVTT track's own cue settings ride the timing line, so a caption authored at the top of the frame stays there. External `.srt` / `.vtt` register as first-class renditions |
| Subtitles (bitmap) | PGS / DVB / DVD read by on-device Vision OCR into the same rendition machinery. Lossy by design — typography dies, text survives — and the raw tracks stay surfaced for a host that wants to draw them pixel-accurately |
| Closed captions (CEA-608) | Captions embedded in the **video** — A/53 `cc_data` in H.264 / HEVC SEI, the form US broadcast recordings, MPEG-TS captures and many disc rips carry — decoded during the remux read into the same WebVTT rendition machinery, so CC1…CC4 appear as real `AVMediaSelectionOption`s and survive PiP, AirPlay and external display. Pop-on, roll-up and paint-on, the full basic / special / extended character sets, labelled by channel and by the video track's language where it declares one. Caption bytes are reordered from decode to presentation order before decoding, which is what keeps them from drifting on any source with B-frames. A bounded packet scan before the first segment decides whether a source has captions at all — one that does not pays nothing in the copy loop. Styling (colour, italics, underline) and cell-accurate positioning are dropped on purpose, so the system caption renderer applies the viewer's own accessibility style. The master says `CLOSED-CAPTIONS=NONE`, so AVPlayer does not also surface the raw in-band captions as a second track; `inBandClosedCaptions: true` declares the scouted services as `TYPE=CLOSED-CAPTIONS` instead |
| Closed captions (CEA-708) | **Not decoded.** DTVCC packets are recognised in `cc_data` and skipped. A 708 service decode means the window model — eight windows with their own anchors, sizes, pen states and row locks — and a partial one puts text on screen in the wrong place while presenting itself as a caption track. Because effectively every 708 encoder also emits the 608 compatibility bytes, this costs nothing on real content; a stream that carries *only* 708 gets no caption rendition rather than a broken one |
| Seek & cache | Keyframe-aligned segment plan published upfront, demand-driven production with re-anchoring, absolute-`tfdt` continuity across restarts, byte-budgeted retention (1 GiB default; an evicted segment is reproduced on demand, so the budget bounds disk, not seekability) |
| Chapters | Matroska `Chapters` / MP4 chapter tracks reported as `SourceInfo.chapters` and `PrismCoreSession.chapters` (title + start/end seconds) — HLS cannot carry them, so they are the host's to draw as timeline markers and skip controls |
| Display | tvOS HDMI handshake driven by the engine: `preferredDisplayCriteria` programmed and settled **before** the item is loaded, which is the only ordering tvOS accepts for HDR HLS |
| Scrub previews | `SeekPreviewService` decodes the keyframe covering any position into a `CGImage` for a custom player HUD — its own context, CPU-only, cached per keyframe, and independent of which engine is playing. The trick-play answer for sources with no server-generated previews |
| Streaming | HTTP headers ride the demux connection (a Plex token, a WebDAV authorization), reconnect on dropped connections. A planned session whose source fails mid-film re-opens it and carries on from the segment it was producing (up to three times a minute; see *When the source fails mid-film*) |
| Custom input | A host that holds the bytes itself — an SMB mount through its own client, a debrid/torrent session, an encrypted store, a file inside a disc image — implements `PrismCoreInput` (`read` / `seek` / `length`) and passes a factory as `input:` to the session, the probe or `SeekPreviewService`. One instance per open, so the probe, the producer and a scrub preview never share a cursor; host errors surface as `PrismCoreInputError`. An input with no `length` is refused (`.notSeekable`) rather than serving a plan it cannot honour. Omit it and the engine reads exactly as before |

## Quick start

```swift
.package(url: "https://github.com/Wenzlik/PrismCore.git", from: "4.0.12")
```

One call probes the source, picks the path and hands back something already
started:

```swift
import PrismCore

switch try await PrismCoreEngine.open(url: mkvURL) {
case .remux(let session, let playlist):
    player.replaceCurrentItem(with: AVPlayerItem(url: playlist))   // AVPlayer plays it
    …
    await session.stop()

case .software(let pipeline):
    hostView.layer.addSublayer(pipeline.displayLayer!)             // we play it
    pipeline.play()
    …
    pipeline.stop()
}
```

The remux path is the one that matters — it is what buys hardware decode, Atmos
passthrough and Dolby Vision. Drive it directly when you want the detail:

```swift
let session = try PrismCoreSession(url: mkvURL, display: .current())

// optional, before start(): a sidecar joins the WebVTT renditions
try await session.addExternalSubtitle(url: srtURL, language: "cs", name: "Čeština")

let playlistURL = try await session.start()   // .../master.m3u8 or .../index.m3u8
// hand playlistURL to your AVPlayer
…
await session.stop()
```

The URL is a **master** playlist when the source has audio (that is where the
selectable renditions live) and a media playlist when it hasn't. Treat it as
opaque: the shape is a property of the source, not of the API.

### Watching startup happen

`start()` can take seconds on a slow origin. Register **before** it and you get
the stages as they land, each with the time since the call:

```swift
let session = try PrismCoreSession(url: mkvURL, display: .current())

let checkpoints = try await session.startupCheckpoints()   // before start()
Task {
    for await mark in checkpoints {
        switch mark.phase {
        case .sourceOpened:                      status = "Opening…"
        case .streamInfoResolved(let info):      status = info.video?.codecName ?? "…"
        case .segmentPlanReady(let origin, _):   status = origin == .sequential
                                                     ? "Indexing on first play…" : "Preparing…"
        case .firstVideoSegmentWritten:          status = "Starting playback…"
        case .playlistServable:                  break
        }
        log("\(mark.elapsed) \(mark.phase)")    // where the twenty seconds went
    }
    // The stream ends here — on success, on failure, and on stop().
}

let playlistURL = try await session.start()
```

There is no percentage, on purpose: nothing can know in advance how long a probe
over a slow origin takes, and this engine does not report numbers it cannot
measure. Stages with timestamps are things that happened.

`PrismCoreEngine.decide(for:)` is exposed separately, so a host can ask which
path a source would take — and unit-test its own routing — without standing up
either engine.

### Preferred audio and subtitle language

A host that knows which language the viewer wants says so when it builds the
session, and the served master starts in it:

```swift
let session = try PrismCoreSession(
    url: mkvURL,
    display: .current(),
    preferredAudioLanguage: "cs",        // "cze", "ces", "cs-CZ" mean the same
    preferredSubtitleLanguage: "cs"
)
```

Without them the rendition that carries `DEFAULT` is whichever track the
*source* listed first, so a viewer who wants Czech mounts the item, hears
English, and switches — a visible wrong-language moment at every start, and on
the remux path a switch also costs a rendition fetch.

- **Audio.** The matching track becomes the master's `DEFAULT` rendition, above
  every other signal the engine uses to guess (the container's *original* and
  *default* flags, the demuxer's "best stream"). Because dialogue boost derives
  from the default track, it derives from this one.
- **Subtitles.** The matching rendition is the only one ever marked
  `DEFAULT=YES,AUTOSELECT=YES`, which is what makes AVKit engage it at load
  rather than starting with subtitles off. A full rendition wins the flag over
  a forced one of the same language; `FORCED` itself is untouched. Don't pass
  this together with `setTimedTextCueHandler` unless the host suppresses its
  own overlay — otherwise AVKit and the host both draw the cues.
- **Matching is tolerant.** ISO 639-2/B (`cze`), 639-2/T (`ces`) and 639-1
  (`cs`) are one language; a bare tag matches a regioned one (`pt` ↔ `pt-BR`)
  and an exact region wins over a bare one; `und` and an empty tag are not
  languages and match nothing.
- **A no-match is a no-op**, never an error and never an empty selection: the
  source's own default stands. Nothing is ever dropped — every viable track is
  still an alternate rendition — and no decode, bridge or stream-copy decision
  changes. A preferred track this build can neither copy nor bridge is passed
  over, because a rendition AVPlayer cannot play is worse than the wrong
  language.
- **Picking a track, not a language.** Two English tracks — TrueHD Atmos and
  EAC3-JOC, or a full and an SDH subtitle — cannot be told apart by language.
  A host that already chose one passes its source stream index
  (`preferredAudioStreamIndex:` / `preferredSubtitleStreamIndex:`, the
  `streamIndex` of `SourceInfo`'s track); it outranks the language, and an
  index that names nothing this build can serve falls back to the language,
  then to the source's own order.

### How much of the cue tap a session remembers

`setTimedTextCueHandler` streams every embedded cue (text, OCR'd bitmap,
CEA-608) as the remux produces it, and a handler registered late — or again,
to pick up a new `setSubtitleDelaySeconds` — is first replayed everything
produced so far. That replay means the session keeps every cue, and its dedup
key, for its whole lifetime. For a film that is a few thousand short strings;
for a long captioned stream, or a disc with many OCR'd tracks, it grows with
the text. A host that only draws a running overlay can bound it:

```swift
let session = try PrismCoreSession(
    url: mkvURL,
    display: .current(),
    subtitleCueHistory: .bounded(maxCues: 1_024, maxBytes: 1 << 20)
)
let history = session.subtitleCueHistoryStats  // retained cues/bytes, evictions
```

- **`.complete` is the default** and changes nothing.
- **Live delivery is never bounded.** Only the replay is: a late handler gets
  the newest retained cues, with the delay in force now.
- **The byte bound is UTF-8** of each cue's text *plus* its dedup key (stream,
  source times, text), so a cue costs a little over twice its text. The oldest
  cue leaves together with its key.
- **Dedup covers the retained window only.** Seek back far enough that a
  region's cues were evicted and they are delivered again — a host opting in
  must tolerate a repeated cue.
- **A single cue larger than `maxBytes`** is delivered live and never
  retained. Cues produced before the presentation origin is known wait in a
  queue bounded the same way; anything it drops was never delivered.
- **Nothing is dropped silently**: `evictedCues` counts what is no longer
  replayable, `droppedBeforeOrigin` what never went out.
- Both limits are clamped to at least 1, and `Options.subtitleCueHistory`
  reads back the bound in force. The policy rides `makeSession(changing:)` and
  both rejection fallbacks. It bounds the cue tap's history, not every byte of
  subtitle memory: WebVTT renditions are produced as before, and the software
  path has its own cache (below).

### Software track menus and captions

`SoftwarePlaybackPipeline` publishes the probe's metadata on the live player.
Audio selection works while playing or paused; the decoder is opened before
replacing the current one, the audio renderer is flushed, and the clock and
video renderer stay in place. The bounded rewind uses the playhead and the
configured audio delay. A refused rewind joins at the demux read position;
network and decoder latency can leave an audible gap. No gapless claim is made.

```swift
let audioTracks = pipeline.selectableAudioTracks   // language, title, channelCount
let subtitleTracks = pipeline.selectableSubtitleTracks // embedded text only
let audioSelection = pipeline.selectedAudioStreamIndex
let subtitleSelection = pipeline.selectedSubtitleStreamIndex // nil = Off

if let track = audioTracks.first {
    pipeline.selectAudioTrack(streamIndex: track.streamIndex) { accepted in
        // Completion is on the feed queue. Dispatch UI work to the main queue.
    }
}
pipeline.selectSubtitleTrack(streamIndex: subtitleTracks.first?.streamIndex)
pipeline.selectSubtitleTrack(streamIndex: nil)     // Off

// In the host's periodic UI update, replace the overlay with this snapshot.
// An empty array means clear it; overlapping cues can produce several entries.
let captions = pipeline.activeSubtitleCues
```

Use source **stream indices**, not positions in the menu array. Read the settled
selection after completion. A same-track selection succeeds without a flush;
invalid indices and calls outside paused/playing state are refused. An audio
open failure preserves the current track. A later read/decode failure reports
`false` and `.failed`; inspect `failureError`. Do not call synchronous `stop()`
or `load()` from feed-queue callbacks.

Text starts Off, including forced tracks: the host chooses its language policy.
All supported text packets use the existing HLS text converter and are retained
in a bounded look-ahead cache, so selecting an already-read caption (or Off)
does not seek, flush A/V, or start a paused clock. `TimedTextCue` timestamps here
use the **source axis**, matching `pipeline.currentTime`; remux cue callbacks
use the origin-rebased AVPlayer axis. Cue payloads can contain WebVTT inline tags
and entities; the host supplies rendering. `TimedTextCue.placement` carries the
placement the source asked for (`TextCuePlacement`: a numpad alignment, plus an
anchor point from `\pos` or a WebVTT `line:`/`position:` pair) — `nil` for the
host's default, which is what nearly every cue wants. Polling clears expired
cues even at EOF or while the demuxer is waiting for data.

The cache holds at most 1,024 cues / 1 MiB of UTF-8 text across all tracks;
expired cues are removed and excess incoming cues are dropped. Cues need valid
PTS and positive duration. Seeking clears the cache and repopulates from the
landing keyframe: a long caption whose packet precedes that keyframe may be
missing until the next cue. Bitmap/OCR and external subtitle selection remain
outside this software surface. ASS colours, fonts, karaoke and drawing overrides
are not preserved by the text converter — only the inline styles and placement
WebVTT has words for; drawings themselves (`{\p1}…{\p0}`) are removed from the
text since 4.0.7.

### Styled cues and ASS with libass (4.0.7)

Every text cue now carries its styling as runs next to the WebVTT string it
always had: `TimedTextCue.styled` (`StyledSubtitleText`: `runs` of
`StyledTextRun` — bold, italic, underline, strike, fill and outline colour,
font, WebVTT voice/classes — plus `placement`, the ASS style's alignment
included). `text` and `placement` are unchanged, except that ASS drawing
commands (`{\p1}m 0 0 l 10 0{\p0}`) are no longer left in `text` as dialogue
(4.0.7); `styled.withoutSourceColors()`
is the view for a viewer who turned source colours off. The same parsers are
public for subtitles PrismCore does not demux:

```swift
let cues = SubtitleTextParser.cues(from: sidecarData)            // SRT / WebVTT / ASS, sniffed
let one = SubtitleTextParser.styledText(payload: sample, format: .tx3g, tx3gSampleDescription: extradata)
```

ASS/SSA can also be drawn with the file's own fonts, colours, positioning
and karaoke, through libass (off by default):

```swift
let session = try PrismCoreSession(probed: probed)
try await session.setASSRendering(.libass)          // before start()
let playlist = try await session.start()

// On the overlay's display link, for the track the viewer picked:
if let renderer = session.assRenderer(streamIndex: track.streamIndex) {
    let canvas = SubtitleCanvas(width: Int(bounds.width * scale), height: Int(bounds.height * scale),
                                videoRect: videoRectInPixels,
                                safeAreaInsets: .init(top: 0, left: 0, bottom: 0, right: 0))
    switch renderer.frame(at: itemTime - subtitleDelay, canvas: canvas) {
    case .unchanged: break                              // keep what is on screen
    case .frame(let frame): overlay.show(frame.images)  // [SubtitleImage]: CGImage + frame, back to front
    }
}
```

- **Clock.** `frame(at:)` takes the `TimedTextCue` clock of the path that
  made the renderer (the item time on the remux path, the source axis on the
  software path — `SoftwarePlaybackPipeline.assRenderer(streamIndex:)`) and
  does **not** apply `setSubtitleDelaySeconds`: the host subtracts its own
  delay, the same one it applies to text cues.
- **Images** are premultiplied BGRA `CGImage`s positioned in canvas pixels
  (origin top-left), one per cluster of glyphs — set them as layer contents.
  An empty frame means clear.
- **Fonts** are the container's attachments (up to 96 MB per source, 64 MB
  per file; the rest are skipped) plus system faces through CoreText. They are read off the source context, so a probe opened with
  `skipAttachments: true` renders with system faces only.
- **Seeks** need nothing from the host: every event stays loaded and
  re-demuxed ones are ignored, and a jump into an unread region prerolls
  the events already running there (from the subtitle Cues, up to 30 s back).
- `ASSStyleOverride.font(name:scale:)` scales (or re-fonts) the file's styles
  for a viewer's size setting; `.none`, the default, leaves them untouched.
- For an external `.ass`, build `ASSSubtitleRenderer(script: data, fonts:)`
  yourself; `appendEvent` feeds events from any other source.
- Thread-safe; libass calls of one source serialize on one lock. Call
  `frame(at:canvas:)` at most once per displayed frame.

### TrueHD Atmos with heights (opt-in)

```swift
let session = try PrismCoreSession(
    url: url, display: .current(),
    bridgedAudio: .lossless,                   // what every other bridged track gets
    objectAudioRendering: .heights,            // default .off
    allowsAtmosOutput: userAllowsDolbyAtmos,   // the host's word that the route plays Atmos
    heightsLayout: .atmos7_1_4,                // default; .atmos7_1_2, .atmos5_1_4, .atmos5_1_2
    heightsOutput: .apac                       // default; .lpcm experimental (see below)
)
// after start(): audioTrackDeliveries[…].objectAudio == .renderedHeights
```

A TrueHD track whose bitstream says Atmos (its major sync, read before the
master is written — the probe's profile claim only where that cannot be asked) becomes 7.1.4
speaker feeds **rendered from its objects**, and is served as **Apple
Positional Audio** — a 12-channel `apac` rendition (`CODECS="apac.31.03"`,
`CHANNELS="12"`), which tvOS sends to the receiver and iOS plays as Spatial
Audio. Everything else (other codecs, TrueHD without Atmos,
DTS:X) is untouched.

- **How the heights are made.** `Rust/TrueHDObjects`, a small static library
  built from pinned source: truehdd's `truehd` crate (Apache-2.0, harletty fork
  at `5c8b880`) decodes each access unit's Atmos presentation and the object
  metadata (ETSI TS 103 420), and the objects are placed by the ETSI TS 103 448
  room-coordinate panner (size, divergence, snap, zones, trims, ramps), 3.7's
  renderer and what 3.8 measured against. Metadata the render does not place
  (intermediate spatial format, several beds, bed channel distribution, bed
  downmix metadata, objects with a distance, reserved zones or warp, no object
  metadata within half a second) hands the stream, from the next major sync,
  to the split 3.8 shipped — from the first sample when it comes before the
  first metadata is placed, so such a stream plays and reports as in 3.8, and
  after a metadata timeout, metadata arriving later brings the render back; what the split cannot read either (the
  intermediate spatial format, several beds, an object count the metadata
  does not match) goes straight to the bed. The split: the 7.1 presentation (the bed FFmpeg and
  `.lossless` play) decoded with the Atmos one, and every output a share of the 7.1: per STFT bin (2048-frame Hann
  windows, 512-frame hop) each ear-level channel is divided between itself
  and the four heights by how much of that bin's energy, in that channel,
  comes from objects above ear level. An object counts with its bin power
  times its floor-projected point-panner gain² into the channel, and goes up
  in proportion to its point-panned power on each height; positions are read
  as points (no size, snap, zones, screen anchoring, elevation switch, trims
  or ramps). No object signal reaches an output. Shares are real,
  non-negative and sum to one per channel and bin, a height fed by several
  channels is set to the energy of its shares, and estimates are smoothed
  over about 25 ms. Each floor channel's level is matched to what the objects
  put into it (averaged over about 4 s, within ±3 dB: a film's 7.1 measured
  its surrounds 1.5 dB under its objects). The LFE is the bed's own; a
  channel-based immersive presentation plays as its own feeds; a linked peak
  limiter holds the sum below −0.1 dBFS. No DTS code is linked.
- **Why the render and not the split.** On 0.25 s windows with height
  content of two TrueHD Atmos film scenes the split lands within 0.1 dB of the
  render's heights (median) and puts 1.0 % of the energy on another speaker
  (median; p90 2.4 % and 1.8 %); a synthetic eight-object scene, 0.9 % (p90
  1.2 %). But the split can only move bed signal, so where a floor object and
  a height object share a channel and a frequency bin its height feeds are not
  the objects' waveforms (on synthetic scenes they correlate 0.875–0.937 with
  the render's), and it costs 2.4 to 3.4 times the render's CPU
  (decode included, M2: 50–63 against 18–21 ms per second of audio). Method
  and full results: `docs/ObjectAudioMeasurement.md`
  (`Rust/TrueHDObjects/scripts/measure-heights.sh`).
- **Layouts.** `heightsLayout` picks the loudspeaker layout: 7.1.4 (the
  default, 12 channels, `apac.31.03`), 7.1.2 and 5.1.4 (10 channels,
  `apac.31.03`) or 5.1.2 (8 channels, `apac.31.02`) — the layouts with
  heights ETSI TS 103 448 defines (3/4/4, 3/4/2, 3/2/4, 3/2/2) — or 9.1.6
  (16 channels, `apac.31.04`, since 4.0.4), which it does not: PrismCore
  places 9.1.6 on the spec's own 22.2 targets (table A.9), 7.1.4's
  unchanged plus wides and top middles (CHANGELOG 4.0.4 has the reasoning). Objects are
  panned onto the layout's own loudspeakers (its tables A.5–A.8; the x.1.2
  layouts' heights are top middles), bed channels routed by its table 6 (a
  5.1.x surround takes the backs at −3 dB each), and the split fallback's
  7.1.4 is routed into the layout by the same table. Each is served in the
  channel order of Apple's matching `kAudioChannelLayoutTag_Atmos_*`, and
  macOS 27 encodes and decodes the four TS 103 448 layouts (the round-trip
  test runs each), and 9.1.6 too (macOS 27.0.1; elsewhere
  `HeightsLayout.isAvailable` says whether this OS's APAC encoder takes 16
  channels).
- **The encoder.** `AVAudioConverter` APAC (OS 26), 256 kbit/s per channel (3.07 Mbit/s for 7.1.4), no DRC
  (every other DRC setting holds 1.5–20 s of audio before its first packet,
  which a segmenter that cuts on video boundaries cannot absorb; Apple's
  APAC note asks for DRC metadata — the one guideline this does not meet).
  Every packet is independently decodable with these settings, so each HLS
  segment starts on an entry point, and packets are stamped as AVAssetWriter
  stamps its own APAC (the first one priming-length before the source time).
- **Muxing.** movenc has no APAC, so the rendition is muxed as an ALAC
  stand-in and the init segment's sample entry is replaced by the real
  `apac` + `dapa` one (`APACSampleEntry`, over `ISOBMFFPatch`).
- **Lossless output (`heightsOutput: .lpcm`) — experimental, opt-in;
  `.apac` stays the default.** The rendered layout as 24-bit linear PCM, muxed by movenc as an
  ISO/IEC 23003-5 `ipcm` sample entry with `pcmC` (24 bits, little-endian) and
  a `chnl` box (ISO/IEC 14496-12) of explicit ISO/IEC 23091-3 speaker
  positions in the order of the layout's `kAudioChannelLayoutTag_Atmos_*` —
  which CoreMedia reads back as exactly that tag (macOS 27, all four
  layouts). `CODECS="ipcm"`: Apple's HLS authoring spec lists no PCM format,
  so the sample entry's own code is the only value there is. No priming, no
  encoder: 48 kHz × 24 bits × channels — 9.2 Mbit/s for 5.1.2, 11.5 for
  5.1.4 and 7.1.2, **13.8 Mbit/s for 7.1.4**. Meant for HDMI and other local
  outputs; keep `.apac` for AirPlay. **The host decides**: PrismCore cannot
  reliably tell the route. **Playback is not verified anywhere.** Measured on
  macOS 27 (Mac mini, stereo output): AVFoundation opens and decodes every
  layout's `ipcm` rendition with each channel in place, but AVPlayer refuses
  LPCM whose layout has height channels (`'fmt?'` — 5.1.2 at 8 channels,
  while the same 8 channels described as 7.1 play) and anything above 8
  channels, in HLS, `.mp4` and `.caf` alike; 32-bit float (`fpcm`) changes
  nothing. HDMI carries at most 8 channels of LPCM; whether tvOS passes such
  a track to an AV receiver (as Dolby MAT) is **not verified on a device** —
  it needs an Apple TV and an AVR. Until then `.lpcm` is for that test
  (`Scripts/lpcm-heights-hls.sh`, `docs/LPCMHeightsDeviceTest.md`).
- **Seeking.** Decoding restarts at the first major sync after the demanded
  position (at most 107 ms later), the encoder is reset, and the timeline
  is re-anchored on that access unit — the same re-anchor every bridged
  rendition takes.
- **Cost.** The whole chain — decode, render, APAC encode — runs 16.3× real
  time per core on an M2 (a 3-minute film scene, 11.1 s of CPU; the split
  that shipped in 3.8 measured 10.8× on the same day), the first APAC packet
  comes after 28 input access units (77 with the split, whose analysis holds
  32 ms), worst single feed 3.0 ms. It runs on the producer's thread at
  `.userInitiated` QoS, and measures itself: under 2× real time over ten
  seconds of audio it asks the renderer for the bed (silent heights,
  `.notPreserved`) until the next seek, rather than fall behind the video.
- **When it does not happen.** `.off` (the default), `allowsAtmosOutput`
  false, an OS before 26, a build without the library
  (`ObjectAudioRendering.isAvailable == false`), a track whose
  bitstream is not Atmos, a rate other than 48 kHz: the track is bridged as before
  (`bridgedAudio`). After the master is written nothing can change the
  rendition's codec, so a stream the split has nothing to go by for (no
  objects, ISF, several beds, an object count the metadata does not match, no
  object metadata within half a second — the 7.1 plays meanwhile) plays its
  own channel presentation — the 7.1 FFmpeg would have decoded — in the same
  rendition with silent heights, and reports `.notPreserved`; a stream that
  will not decode at all plays silence of its length rather than stopping
  playback; a re-anchor so close to the end that no major sync is left
  simply ends the rendition empty. The muxed fallback shape always goes back
  to the bed.
- **Which tracks are Atmos.** `TrueHDAtmosScout` reads each TrueHD track's
  major sync before the master is written, because the probe's
  `AV_PROFILE_TRUEHD_ATMOS` is only set when `find_stream_info` got to decode
  a TrueHD frame inside its read cap. It runs only when heights can engage,
  only for tracks the claim calls non-Atmos (a `true` claim is evidence),
  only reads (the head rewind before the copy loop happens anyway), and is
  bounded to 750 ms, 8 MB and 4096 packets through the context's interrupt
  guard: a stalled source falls back to the claim instead of holding the
  master back.
- **The codec is fixed once the master has it.** A heights rendition whose
  encoder cannot be rebuilt later (a resume, a re-anchor after EOF) stays
  `apac` and produces nothing until the next re-anchor rebuilds it; it never
  switches to the bed bridge under the served `apac` entry.
- **Atmos on the receiver.** APAC alone may not switch a receiver to Atmos:
  an Apple TV 4K has been seen to do so only while a silent Dolby Digital
  Plus Atmos stream played on a second player, and a soundbar has been seen
  to need the same. PrismCore does not ship such a stream; a host that
  wants it plays one itself.
- **In the package, off at runtime.** The library is part of the default
  package (again since 3.7.2; 3.7.1 compiled it out) and stays off unless a
  host sets `objectAudioRendering: .heights`. The library's notices are in
  `Rust/TrueHDObjects/THIRD-PARTY-NOTICES.md` and travel inside the
  XCFramework.

**Building it.** `Rust/TrueHDObjects/build-xcframework.sh` (rustup stable
with the Apple targets; `--mac` for this Mac only) builds
`TrueHDObjects.xcframework` for iOS, iOS Simulator, tvOS, tvOS Simulator,
visionOS, visionOS Simulator and macOS from `Cargo.lock --locked`, each slice
prelinked so that only the C API (and a weak `rust_eh_personality`, shared
with libdovi's copy of the Rust runtime) is global, plus a zip and its SwiftPM
checksum. Hosts resolve the zip attached to the release
(`.binaryTarget(url:checksum:)` in `Package.swift`); a local build, when present,
wins for development. SwiftPM caches the evaluated manifest, so the first build
after creating or deleting it needs `swift build --manifest-cache none`. It is
not committed: built from pinned source it is reproducible, and the precedent is
MPVKit's FFmpeg, which hosts consume as a released binary, not as bytes in git.
A release that rebuilds it attaches the new zip and updates the URL and checksum.

### Host setup on tvOS

Over HDMI the panel's mode has to be programmed **before** AVPlayer sees the
playlist. tvOS validates an HDR variant's `VIDEO-RANGE` against the panel's
*current* mode synchronously, so a PQ master handed to an SDR-parked panel fails
outright (`-11848` / `-11868`) instead of switching or tone-mapping. AVKit's
`appliesPreferredDisplayCriteriaAutomatically` cannot help here: it derives
criteria from the chosen variant's format description, which only exists after
the variant passes the very validation the switch has to precede. So it must be
`false`, and the order is engine-driven:

```swift
let controller = DisplayCriteriaController(window: window)   // tvOS only
let session = try PrismCoreSession(url: source, display: .current())
let playlist = try await session.start()

if let choice = await session.displayCriteria {
    controller.apply(choice)                 // 1. program the panel
    await controller.waitForSwitch()         // 2. let the handshake settle
}
player.replaceCurrentItem(with: AVPlayerItem(url: playlist))  // 3. only then load
player.play()
// on teardown: controller.reset()
```

`session.displayCriteria` is clamped to the display the session was built for: a
non-DV panel is asked for the base layer's range, a non-HDR panel for a rate-only
switch — which is also what makes **Match Frame Rate** engage on SDR content.
After the handshake, `controller.currentPanelIsHDR()` is the value to feed back
into `DisplayCapabilities(panelIsCurrentlyHDR:)` for the next session.

The software path has the same thing, asked of the loaded pipeline:

```swift
try pipeline.load(probed: probed)            // off the main thread
if let choice = pipeline.displayCriteria(for: .current()) {
    controller.apply(choice)
    await controller.waitForSwitch()
}
pipeline.play()
```

Use it rather than building a choice from `sourceInfo`: interlaced sources come
out at field rate (25i asks for 50 Hz, 29.97i for 59.94), and Dolby Vision is
never asked for, because this path does not carry the RPU.

Built-in panels (iPhone, iPad, Mac) engage HDR on demand and skip all of this.
`PrismCoreSession.isMasterRejection(_:)` plus `makeMuxedFallbackSession()` stays
as the backstop for the one state no API can prove: Match Content switched off on
an HDR-capable panel.

### Upscaling on the host's AVPlayer (opt-in, 4.0.5)

`VideoEnhancementRenderer` draws the host's `AVPlayer` with Lanczos-2 and
contrast-adaptive sharpening. It works on any `AVPlayer`, a PrismCore
playlist or not, and leaves the host's `AVPlayerLayer` in place: its own
`CAMetalLayer` goes above the video as a sublayer, and is hidden whenever
the native picture should show.

```swift
let renderer = VideoEnhancementRenderer(
    player: player,
    playerLayer: playerLayer,          // macOS: also `displayLinkView:`
    conditions: .init(
        mode: .automatic,              // the user's Auto / On / Off
        dynamicRange: info.video?.dynamicRange,
        sourceSizeHint: displayedSize  // pixels, aspect applied
    )
)
renderer.onStatusChange = { status in /* Playback Info */ }
// Picture in Picture starting, AVFoundation drawing a subtitle track:
renderer.conditions.isPictureInPictureActive = true
// When the player goes away:
renderer.invalidate()
```

- **SDR only.** A PQ or HLG source never reaches it. One the host could not
  classify is checked on its first frame, before the renderer's layer is
  shown.
- **System surfaces stay native.** Picture in Picture and AVFoundation's
  own subtitles are the host's to report (`conditions`). AirPlay video is
  read off the player. In all three the player layer is the picture.
- **Frame-rate matching is untouched.** Nothing about the item or the layer
  it plays in changes, so the display criteria the host (or
  `DisplayCriteriaController`) wrote still apply. The display link presents
  once per vsync of whatever mode the panel is in.
- **It backs off.** Dropped frames lower the quality, then hand the item
  back to the native layer (`VideoEnhancementGovernor`).
- **Pass `sourceSizeHint`.** Without it the renderer cannot decide until
  AVPlayer knows the video size, and then has to attach its
  `AVPlayerItemVideoOutput` to an item that is already playing. That
  rebuilds the video pipeline under the picture, and a wrong frame can
  flash.
- **Pixels come from the screen.** The drawable is sized at the screen's
  `nativeScale`, found through the view whose backing layer is the player
  layer. On tvOS a view's trait and a layer's `contentsScale` read 1.0 on a
  4K panel. A player layer that is not a view's backing layer should get
  `contentsScale` set by its host, or a 4K panel is treated as 1080p.
- `status.verdict` says what is drawing and why: `.active(quality)` or
  `.native(reason)`.

### Knowing why a session failed

`PrismCoreError.classify(_:)` turns anything this engine (or the host's
`AVPlayer`) threw into one machine-readable case, so a failure can be acted on
rather than logged:

```swift
do {
    let playlist = try await session.start()
    …
} catch {
    switch PrismCoreError.classify(error) {
    case .originRefused:                     await refreshToken()
    case .originRateLimited(_, let after, _): await backOff(after ?? 5)
    case .videoCodecNotRemuxable:            routeToSoftwarePath()
    case .masterRejectedByPlayer:            try await session.makeMasterRejectionFallbackSession()
    default:                                 show(error)
    }
}
```

The cases: `originRefused` (401/403/407), `originRateLimited` (429/503/509, with
the origin's own `Retry-After`), `originUnreachable`, `noVideoStream`,
`videoCodecNotRemuxable`, `videoCodecUnplayable`, `startupBudgetExpired`,
`masterRejectedByPlayer`, `workDirectoryOutOfSpace`, `ffmpeg` (raw code and
message, for the libav* failures with no honest mapping) and `unknown`.
`retryability` is three-valued — `.retryable`, `.permanent`, `.unknown` — because
for a startup budget or a full volume this engine genuinely cannot say, and a
`Bool` would have to invent an answer. After startup, `session.remuxFailure` is
the same classification of `session.remuxError`.

Every case is something the engine observed. Where it cannot separate two
situations they share one case: an origin that never answered and one that
vanished mid-session are both `originUnreachable`, because the evidence at the
failure site is identical — the host knows which it was from whether `start()`
had returned.

For a bug report, `await session.diagnosticReport()` gathers the rest in one
`Codable` value: PrismCore and FFmpeg versions (with any ABI mismatch), the
platform, the source's description and container layout, the routing verdict
and its reason, the session's options, every startup checkpoint with its time
and the plan origin (planned or sequential), the probe's phase timings, and
the run so far: the newest 64 playback events, timestamp repairs, audio
rendition production, the object-audio and Dolby Vision conversion findings,
retention evictions and the classified failure. The session keeps the
checkpoints and events itself, so the report has them even if the host never
subscribed. A source that never got a session (declined, or sent to the
software path) gets the same report from its probe:
`PrismCoreEngine.diagnosticReport(for: probed, decision: Result { try
PrismCoreEngine.decide(for: probed.info) })`. `jsonData()` writes it with
sorted keys, so two reports diff line by line. `schemaVersion` names the shape,
and fields are only ever added.

**What a report leaves out.** It is built to be pasted into a public issue, so it
never carries HTTP headers (only how many there were), the URL's query string,
fragment or `user:password@`, the LAN access token, or any path on the
device's disk: the work directory, `keyframeIndexCacheDirectory` (reported as
on or off) and sidecar subtitle files are all left out, and a local source is
named by its file name alone. Error descriptions are also scrubbed of every one
of those values, because an error can quote the failing URL — and any URL it
quotes, a redirect target included, loses its credentials, query and fragment
too. Two things do stay
in: a remote URL's host and path, which are what a reproduction needs, and the
track titles, languages and file name the media itself carries. A host whose
URLs keep a token in the *path* should cut it before sharing.

### When the source fails mid-film

A read that fails after `start()` — a Wi-Fi roam, a host range proxy
restarting, a 5xx from a media server, a share that blinked — no longer has to
end the session. In a **planned** session (one with a keyframe plan, which is
what makes seeking demand-driven) the producer closes the source, waits, opens
it again exactly the way startup does (`avformat_find_stream_info` included),
checks that the streams are the same ones (index, codec, time base), and
re-anchors at the segment it was producing. The partial fragment is dropped and
that segment is produced again from its keyframe, as for a seek; the timeline,
the init segment and every rendition — a lazy one already armed included —
carry on. Fetches that arrive meanwhile are held the way a seek holds them, so
AVPlayer sees a slow segment, not an error.

- **What is retried**: failures whose `retryability` is `.retryable` (429/503/
  509, a 5xx, a dropped connection) and `.unknown` (how a host input's own
  error arrives). `.permanent` ones (404, 403 and the other 4xx) are not: the
  same request gets the same answer. An `.unknown` failure that recurs right
  after a successful re-open, before a segment has landed, is not retried
  either — the source is reachable and the bytes still do not read.
- **How often**: after 1, 2 and 4 s, and **at most three re-opens in any 60 s**,
  whatever the classification. `stop()` ends a backoff or a re-open at once.
- **A demuxer that skips instead of failing is caught too.** Matroska resyncs
  to the next cluster after a failed read and reports success with a hole
  behind it; a planned session reads the failure off the I/O context on every
  packet and repairs the hole instead of serving it.
- **Sequential sessions** (no plan: a live source, a Matroska whose index did
  not load) behave as before: the failure ends the remux and the playlist
  stays valid up to the last segment written.
- **A host `PrismCoreInput` factory is called again** for each re-open — see
  `PrismCoreInputFactory`: it must hand out a fresh instance over the same
  bytes, from any thread, at any time.

`playbackEvents()` reports both outcomes:

```swift
for await event in session.playbackEvents() {
    switch event {
    case .producerRecovered(let attempt, let cause): log("reconnected (\(attempt)/3) after \(cause)")
    case .producerFailed(let failure):               showError(failure)   // == session.remuxFailure
    case .audioRenditionFailed(let stream, let name, _): switchAwayFrom(stream, name)
    default: break
    }
}
```

`producerFailed` is sent exactly once per session that fails — mid-film or at
startup, planned or sequential — and never for a `stop()`; `remuxFailure` is
already set when it arrives. `prismcore-cli serve` prints both.

`audioRenditionFailed` is about one audio track, not the session: its decoder
or muxer failed, or it hit a thousand corrupt packets in a row. Video and the
other tracks play on; the failed one stays off for the rest of the session and
answers 404, so a host that has it selected should select another. Single
corrupt packets are skipped and never reported this way.

## How it works

```
                                    ┌─► video ──► fMP4 segments + index.m3u8
Source URL ──► libavformat demux ───┼─► audio 0 ─► audio0/{init.mp4,seg*.m4s,index.m3u8}
                                    ├─► audio N ─► audioN/…              │  tmp dir
                                    └─► subs  N ─► subsN/seg*.vtt        │
                                              master.m3u8 ───────────────┤
                                                                         ▼
                                                          LoopbackHTTPServer ──► AVPlayer
```

The segmentation is ours. MPVKit's libavformat is built without the `hls` muxer,
so `FMP4SegmentWriter` drives the `mp4` muxer with `frag_custom` and cuts where we
say (video keyframes at or after each 6 s boundary — `segmentTargetDuration:`
moves it, 1–10 s), and `MediaPlaylistWriter` turns those fragments into a
playlist. A planned session publishes its segmentation as
`PrismCoreSession.segmentTimeline` (each segment's start and `EXTINF` on the
playlist timeline, and the `TARGETDURATION`), so a host that proxies the
segments can map one back to a position instead of assuming a fixed stride.
Two production modes exist:

- **Planned (demand-driven)** — the default for seekable VOD. `SegmentPlan` maps
  every segment upfront from the demuxer's keyframe index (trusted only past two
  witnesses: max keyframe gap 60 s, coverage ≥ one target duration), complete
  `PLAYLIST-TYPE:VOD` playlists are published before the first packet, and a fetch
  outside the producer's window re-anchors it — `av_seek_frame` to the anchor
  keyframe, fresh muxers with `frag_discont` + `avoid_negative_ts=disabled` so
  `tfdt` carries absolute time and the produced segment sits exactly where the
  playlist promised. After EOF the producer parks and keeps answering demand for
  segments a re-anchor skipped.
- **Sequential** — an EVENT playlist growing head-to-EOF (or, opted in, a
  sliding window — see below). Used when no trustworthy plan exists (live,
  unknown duration, junk index) and for the muxed-with-bridge shape, where
  re-anchoring would reset an encoder mid-fragment.

A source whose container carries no usable index (a Matroska without Cues, any
MPEG-TS) is stuck sequential on its first play — but the producer reads every
packet anyway, so with `keyframeIndexCacheDirectory` set on the session it
harvests the keyframe map as a by-product and persists it (bounded LRU). The
next play of the same source plans on that map from its first second, as if the
file had an index — and a cache hit skips the index-load seek entirely.

A map is only as good as the proof that the file has not changed under it, so
each one is bound to an identity: the full URL **including its query** (a query
can select the media, not only carry a token), the byte size, the container
duration, and the version the open actually read — a local file's mtime, or the
**strong `ETag`** a remote origin reported through the coordinated HTTP reader
(`coordinatedHTTP`), together with the URL that served it — after a redirect,
the target, since a tag is only unique per resource. Only a SHA-256 digest of that is written; the URL and any
token in it never reach the disk. The scrub preview (`SeekPreviewService`)
derives the same identity from its own open. A remote source that cannot prove
its version neither uses a stored map nor stores one, and plans from the source
every time: an origin or proxy with no `ETag`, only a weak `W/` one, or only
`Last-Modified`; FFmpeg's own HTTP; and a host `PrismCoreInput` on a non-`file:`
URL. A file replaced on the server under the same URL (new strong `ETag`), or a
rotated query token, costs one rebuild rather than a wrong map. Sidecars written by
3.4.0 and earlier are ignored and rebuilt once.

**A host that knows what it is playing can name it.** The URL-based identity
cannot survive an address that changes while the bytes do not — a localhost
range proxy on a new port with a new token after every app launch is a miss
every time. `keyframeIndexCacheIdentity` keys the map on the host's own name
for the source instead: a namespace (the server), the item, and a **strong
`ETag`** the host has from its server's metadata.

```swift
let session = try PrismCoreSession(
    url: proxyURL,                                 // port and token change per launch
    display: .current(),
    keyframeIndexCacheDirectory: cachesDirectory,
    keyframeIndexCacheIdentity: SourceCacheIdentity(
        namespace: serverID, item: itemID, etag: item.etag
    )
)
// The scrub preview must be given the same identity to share the map.
let preview = SeekPreviewService(
    url: proxyURL, keyframeIndexCacheDirectory: cachesDirectory,
    keyframeIndexCacheIdentity: SourceCacheIdentity(namespace: serverID, item: itemID, etag: item.etag)
)
```

With it set, the URL and whatever the transport reports stop counting: it works
over FFmpeg's own HTTP and a host `PrismCoreInput` as well as `coordinatedHTTP`.
The key still includes the cache format version, the byte size and the
container duration. A weak (`W/…`) or empty `ETag`, or an empty namespace or
item, turns the cache off for that source — it does not fall back to the URL.
The host vouches for the tag, so it must change whenever the file does. A
session without it behaves exactly as before; a clone carries it.

A source that **has** an index can still play its first play sequentially:
`SegmentPlan.indexLoadBudget` (3 s) bounds the index-load seek, and behind a
range proxy one tail request for Matroska Cues can take longer than that on
its own. When the plan fell back **because the budget ran out** (not for a junk
or missing index), the session reads the index again in the background once its
first video segment is out — a second open with its own interrupt guard and a
60 s budget, cancelled by `stop()`, whose reader takes the origin only while
the producer has nothing in flight. If that open proves it read the same
version (the identity above is equal) and the index reaches the end of the
source, the map is stored as complete right away rather than at EOF, and the
session reports `PlaybackEvent.segmentPlanAvailable(segments:)`. The running
session stays sequential; a successor (`makeSession(changing:)` with the same
cache directory, then a seek to the current time) plans as VOD from the map.
This runs only where the map can be stored, over `coordinatedHTTP` (with a
strong `ETag` or a host identity) and a `keyframeIndexCacheDirectory`, and only for a container
whose framing names where its index is (a Matroska SeekHead pointing at its
Cues); anywhere else the second read would be a scan of the whole file, and the
EOF harvest gets that map for free.

### Sequential sessions: EVENT or a sliding window

A sequential segment cannot be produced a second time — there is no plan to
re-anchor on — so the byte budget (`segmentCacheBytes`) deletes old files
behind the playhead and they are gone. By default the playlist does not say
so: it is `EXT-X-PLAYLIST-TYPE:EVENT`, which may never lose an entry, so it
keeps offering the deleted segments and a seek back to one is a 404 AVPlayer
counts as a failed segment. A host can ask for a window that tells the truth
instead:

```swift
let session = try PrismCoreSession(
    url: sourceURL,
    display: .current(),
    sequentialPlaylist: .slidingWindow(seconds: 300)   // default: .event
)
```

It decides nothing about a planned session (its VOD playlist lists the whole
source), and clones and both rejection fallbacks carry it. In the window:

- **Shape.** Every media playlist — the variant, each audio and subtitle
  rendition — is written without `PLAYLIST-TYPE` from its first version, and
  entries leave the front: `EXT-X-MEDIA-SEQUENCE` advances by one per entry
  removed, segment names and media timestamps never change, and
  `TARGETDURATION` stays the longest entry ever listed. There are no
  discontinuities in this output, so no `EXT-X-DISCONTINUITY-SEQUENCE`.
- **Size.** At each cut the front moves to `seconds` of content before the
  segment AVPlayer fetched last, and further if the budget evicted beyond
  that — never past that segment itself, never so far that a playlist lists
  less than three target durations, and not at all before the first fetch.
- **One instant for every playlist.** All playlists drop the same stretch of
  time. An audio rendition folds a boundary that carried no audio into its
  next entry (and numbers its own files), so where its entry straddles the
  cut the cut moves back to that entry's start, for everyone. Media sequence
  numbers may therefore differ between renditions by those folds; the
  playlist timeline is what lines them up. A rendition whose first audio
  arrives after the window has moved starts on the window's front: its first
  entry covers only the stretch still listed elsewhere, not the whole time
  before it. That entry still sets its `TARGETDURATION`, and so its three
  target durations of minimum window, for the rest of the session. A
  rendition that stops delivering (an audio track ending early) no longer
  holds the window back once its last entry falls behind the variant's own
  three-target floor: its entries leave with everyone else's and, if it
  resumes, it rejoins on the front the same way.
- **Unlink after a grace period.** A segment leaves the playlists first. Its
  files — `.m4s` and `.vtt` alike — are deleted only after its own duration
  plus the longest any of the session's playlists has been (RFC 8216
  §6.2.2's rule, rounded up), so a client still reading an older manifest is
  not handed a 404. The period is checked at the next cut, not on a timer:
  while the producer is parked (a paused player) or finished, removed files
  wait, and whatever is still waiting at EOF goes with `stop()`.
- **The budget is soft.** It counts what the playlists offer. Files in their
  grace period are on disk on top of it, and the three-target-duration floor
  can keep an evicted segment listed (and on disk) a little longer. A
  playlist holds `seconds` plus the up to 30 s the producer runs ahead, and
  the grace period is about as long again, so size the budget for roughly
  twice `seconds` plus a minute at the source's bitrate; a smaller one wins
  over `seconds` and the window shrinks toward the segment fetched last.
- **EOF** closes whatever window is left with `EXT-X-ENDLIST`.

A segment that has left the window and been deleted still answers 404 — what
changed is that no current manifest offers it any more.

The loopback server speaks HTTP/1.1 with keep-alive (bounded per connection and by
an idle timeout), `GET` + `HEAD`, and pipelined requests. Payloads come from a
`SegmentProvider` rather than straight off disk, and a provider that answers
`.pending` gets an early `200` + `Transfer-Encoding: chunked` once a serve passes
2 s — keeping response headers inside AVPlayer's ~3.5 s media watchdog window. A
pending serve that ultimately fails aborts the connection (a truncated transfer
makes AVPlayer retry) instead of framing a cacheable empty `200`.

### AirPlay to an external receiver

The server binds `127.0.0.1` by default, which is right for playback on the
device and wrong for AirPlay: when the host routes to an Apple TV or an
AirPlay 2 TV, the **receiver** fetches the playlist and every segment itself,
and `127.0.0.1` resolves to the receiver. The master playlist — native WebVTT
renditions, alternate audio, the lot — is simply unreachable.

Opt in per session when, and only when, that is the route:

```swift
let session = try PrismCoreSession(
    url: sourceURL,
    display: .current(),
    reachability: .localNetworkUnencryptedForAirPlay
)
let playlist = try await session.start()
// http://10.0.0.7:51234/<32-char token>/master.m3u8
```

- **Interface** — `getifaddrs`, IPv4 only, up *and* running, no loopback and no
  point-to-point links; tunnels (`utun`, `ipsec`, `ppp`), the peer-to-peer
  radios (`awdl`, `llw`, `nan`), Apple silicon's internal `anpi` links and
  self-assigned `169.254/16` addresses are excluded outright. A real `en`
  interface wins, then anything unrecognized, and an Internet Sharing or VM
  `bridge` last; ties break on the interface's own number, so the choice is
  deterministic. The server binds that one address rather than `0.0.0.0`, so a
  VPN or a shared-internet bridge is never exposed. No interface left →
  `start()` throws `LoopbackHTTPServer.NoLocalNetworkInterface` instead of
  publishing a URL nobody can reach.
- **IPv6 is deliberately not supported.** A literal needs brackets in a URL, a
  link-local one needs a `%zone` receivers handle inconsistently, and the
  platform rotates temporary privacy addresses on its own schedule — which
  would make "the address changed mid-session" routine. Every AirPlay receiver
  on a home network is reachable over IPv4.
- **Token** — 192 bits from the system CSPRNG, base64url, as the first path
  component of every URL (`X-PrismCore-Token` is accepted too, for clients that
  can set headers; an AirPlay receiver cannot). Everything without it is `404`,
  ahead of the method check, and a wrong token is indistinguishable from a
  wrong path so the server is not an oracle. The token buys the session's
  namespace and nothing else: path traversal, the method restriction, the
  request-line and header caps, the per-connection budget and the idle timeout
  all behave exactly as on loopback.
- **The address changing mid-session** (Wi-Fi to Ethernet, a DHCP change, the
  radio dropping) is watched with `NWPathMonitor`. The server does **not**
  re-bind — the URL is already baked into the `AVPlayerItem` and every segment
  reference — it answers `503` and publishes `session.serviceAddress ==
  .addressLost(…)`. A host that sees that should stop the session and start a
  new one. An address that comes back resumes serving.

**The residual risk, plainly: this is cleartext HTTP on the local network.**
Anyone on that LAN who can observe the traffic sees the token, the playlist and
the media bytes, and anyone holding the token can fetch the session's segments
for as long as it runs. The token makes the server unguessable, not private.
Enable the mode for the duration of an AirPlay route on a network the user
trusts, and stop the session when the route ends. Sessions that never AirPlay
should never enable it — the default is unchanged and unreachable off-device.

### App suspension: the listener can be taken away

iOS reclaims a suspended app's listening sockets. A film paused behind an
auto-locked screen is enough: the session's server stops accepting
connections, and on resume AVPlayer reports `-1004 Could not connect to the
server`. Since 3.8.1 the session says so and can repair it — check on return
to the foreground:

```swift
if await !session.isListening {
    let url = try await session.ensureListening()   // same port when it can
    // The old item already failed against the dead server: rebuild it.
    let item = AVPlayerItem(url: url)
    player.replaceCurrentItem(with: item)
    await player.seek(to: resumeTime)
}
```

`ensureListening()` binds the listener again — the same port when the system
allows it, so the URL is unchanged, otherwise a new one — and leaves the
producer, the segments and every cache as they are. While the server is
listening it is a no-op that returns the current URL.

### Design notes

The things that were expensive to learn, kept here so the next person doesn't pay
for them twice.

**Atmos needs a box FFmpeg drops.** The `CHANNELS="16/JOC"` playlist attribute is
necessary but it is not what engages Atmos. AVFoundation takes the Dolby/MAT route
only when the **`dec3` box** in the init segment carries the TS 103 420 type-A
extension — and FFmpeg's mp4 muxer drops that extension on a stream copy (plain
`ffmpeg -c copy` does the same). So `EAC3Syncframe` reads `complexity_index_type_a`
out of the bitstream's `addbsi` and `EAC3Configuration.patch` appends it to the
produced init segment, re-framing every enclosing box's size. Field placement
follows libavcodec's `ac3_parser.c` rather than a reading of the spec, and that
mattered three times over: the JOC signal can sit in a *dependent* substream
(Blu-ray-style DD+ puts it there, behind an AC-3 core frame), a dependent substream
carries a `chanmap` field an independent one doesn't, and both the converter-sync
bit and the whole mixing-substream block exist on independent substreams only. Each
omission shifted the walk by a bit or two — and a shifted walk does not fail, it
returns a confident wrong number.

**Dolby Atmos from TrueHD.** Only one Atmos form survives an app on Apple
platforms: E-AC-3 + JOC, which this engine stream-copies. A TrueHD Atmos track
cannot be turned into it with anything public. FFmpeg's TrueHD decoder stops at
the third substream (the 7.1 presentation; `mlpdec.c` caps
`max_decoded_substream` at 2), so the 16-channel object presentation and its
metadata are never decoded. No encoder an LGPL engine can ship writes JOC
(FFmpeg's `eac3` encoder writes neither JOC nor more than 5.1; Dolby's encoders
are licensed). And no AudioToolbox format takes TrueHD or MAT from an app:
tvOS builds the MAT stream for HDMI itself. Its LPCM output stops at 7.1, and
tvOS 26's `…ContentSource_Passthrough` is a loudness/DRC hint, not bitstream
passthrough. An open-source object decoder does exist (`truehdd`, Apache-2.0),
but it is reverse-engineered, experimental and Rust, and it has no renderer.
The one public path that carries heights, APAC 7.1.4 in HLS, is what
`objectAudioRendering: .heights` builds on that decoder, deriving the heights
from the stream's 7.1 (see *TrueHD Atmos with heights*) — opt-in, and still awaiting a device run against an AVR.
Without it the engine keeps what is
keepable. The 7.1 presentation already has the objects mixed in: what is lost
is their height and placement, not their sound. With `bridgedAudio: .lossless`
it is served as FLAC 7.1 without loss (FLAC's 8-channel order is FFmpeg's
7.1, RFC 9639 §9.1.3, so nothing is remixed), which `AVPlayer` takes in fMP4 HLS
(verified on macOS and in the tvOS 26.5 simulator, not yet on an Apple TV with
an AVR). The engine says per track that the objects did not make it
(`ObjectAudioDelivery.notPreserved`), so a host can label the track honestly.
`TrueHDMajorSync` reads Atmos off the stream (four substreams, the top bit of
`substream_info`) because `AV_PROFILE_TRUEHD_ATMOS` has the same weakness as the
E-AC-3 profile: `avformat_find_stream_info` only sets it if it happened to
decode a frame.

**`hvc1` is a promise the record has to keep.** A stream-copied HEVC track is given
an `hvc1` sample entry explicitly, because FFmpeg's mp4 muxer defaults HEVC to
`hev1` and Apple's HLS rules want `hvc1`. But `hvc1` also asserts that every
parameter set lives in that entry, and Matroska `CodecPrivate` routinely says
otherwise (`array_completeness = 0`) — so `HVCCNormalizer` rewrites the record to
VPS/SPS/PPS in order with completeness asserted. It runs **twice**: once on the
input extradata, and again on the produced init segment, because movenc doesn't
copy our record into the sample entry, it rebuilds one and re-zeroes the flag while
still naming the entry `hvc1`. Sources that keep their parameter sets in band
(`numOfArrays = 0`, common in MP4 and MPEG-TS) get them harvested off the first
keyframes and filled in, since an empty `hvcC` under an `hvc1` entry promises Apple
a decoder configuration that isn't there.

**Dolby Vision is three separate claims that must agree.** The manifest's `CODECS`,
the sample entry's fourcc, and the `dvcC`/`dvvC` box all describe the same track,
and AVPlayer checks them against each other. Profile 5 gets `dvh1` as its sample
entry — its picture is IPT-PQc2, not YCbCr, and an `hvc1` entry over P5 renders the
familiar green-and-purple; its entry also gets the profile's fixed `colr` (BT.2020 /
PQ / BT.2020nc), because P5 encoders often leave the VUI unspecified and the Dolby
Vision decoder does not engage on a `dvh1` entry without one — while 8.x deliberately keeps `hvc1`, because its base
layer really is plain-HEVC-compatible and the `dvvC` box is what upgrades it.
Claiming `dvh1` there would deny the very fallback that makes 8.1 worth having.
The boxes themselves need `-strict unofficial`: they are Dolby's specification
rather than ISO's, movenc refuses to write them by default, and a DV source without
them is HDR10 with extra bytes.

**WebVTT timing states a fact, not a convention.** HLS bridges cue times to the
media timeline with `X-TIMESTAMP-MAP=MPEGTS:<t>,LOCAL:<local>`. Our fMP4 segments
carry the source's own stream-copied timestamps, so the media timeline starts at the
first video PTS — there is no MPEG-TS 10 s convention to honour, and assuming one is
exactly what makes fMP4 subtitles render ten seconds late in other implementations.
PrismCore writes cue times relative to the presentation origin and repeats
`MPEGTS:round(origin × 90000),LOCAL:00:00:00.000` in every segment.

**A flagged interlaced source is often lying.** Broadcast H.264 is routinely flagged
interlaced around progressive frames, so the probe decodes a handful of frames before
believing the flag. Evicting those from the native path would trade hardware decode
and Atmos passthrough for deinterlacing nothing.

### Probe hints: describing a source, and being told about one

Two read-only additions for hosts whose media comes from a server that has
already analysed the same file. Both are opt-in and both default to today's
behaviour exactly.

**Exporting.** `SourceProbe.open(url:structure:)` fills
`ProbedSource.structure` with the container's byte layout and seek index —
where the metadata region ends, where the first media element starts, whether
the container's index lives at the head or the tail, and (at `.full`) the
index itself with a verdict on whether it reaches the end of the file. The
export is for an out-of-process probe reading a local descriptor: `.layout`
re-reads the head and `.full` also pays an index-load seek, which is why
`.none` is the default and a routing probe over a network pays neither.

Nothing in it is inferred. Every field is optional or has an `unknown` case,
and `IndexLocation.none` / `IndexCompleteness.absent` need positive evidence
that a container declares no index — an empty index table at open is not that
evidence. A consumer across a network cannot tell a measurement from a
plausible guess, so this side does not make guesses.

```swift
let probed = try SourceProbe.open(url: url, structure: .full)
probed.structure.firstClusterOffset   // Int64?  — where media begins
probed.structure.indexLocation        // .head / .tail / .none / .unknown
probed.structure.index?.completeness  // .complete / .partial / .absent / .unknown
```

**HDR10+.** No container declares it, so the only honest answer comes from
the bitstream, and it costs reads — which is why it is asked for, like the
structure export, and never paid by a routing probe by default.

```swift
let probed = try SourceProbe.open(url: url, hdr10Plus: .standard)
probed.info.hdr10Plus?.verdict        // .seen / .notSeenWithinBudget / .unknown(reason)
probed.info.hdr10Plus?.applicationVersion
```

`notSeenWithinBudget` means exactly that. The finding changes nothing about
how the source is played: `VIDEO-RANGE` stays PQ, and HDR10+ rides the
stream-copy whether or not anyone asked.

**Consuming.** `SourceProbe.open(_:hints:)` takes what a caller already knows.
`hints: nil` is the unhinted open, unchanged.

```swift
let probed = try SourceProbe.open(url, hints: SourceOpenHints(
    headerBytes: 4312, firstClusterOffset: 5184, indexLocation: .tail
))
probed.hints.firstReadBytes   // what the first read was actually bounded to
probed.hints.rejections       // why a hint was not used — never an error
```

A hint may make this engine do *less* work; it may never make it skip a check.
`headerBytes` and `firstClusterOffset` size the first read and nothing else, so
a stale value costs a read rather than a wrong parse. `expectedValidator` and
`keyframes` exist and are validated in full — the transport's `ETag` is checked
once before any byte is delivered, and a supplied map is checked against the
stream, its exact time base, monotonicity, a cap and the container's bounds —
but a surviving map is carried on `ProbedSource.hints`, not yet consumed by the
planner, and is **never** written into the local keyframe sidecar. A map
computed elsewhere and a map harvested by this machine's own read of the file
are the same numbers with different provenance, and the disk must not lose the
difference.

## Non-goals

Deliberate omissions, so you don't have to read the source to find them:

- **No UI.** No view, no transport bar, no controls, no HUD.
- **No published playback state.** The remux path is a service: it hands you a URL
  and gets out of the way. Your `AVPlayer` remains the source of truth for time,
  rate and status.
- **No subtitle overlay.** Text becomes WebVTT renditions AVPlayer selects
  itself, and every text cue also carries its styling (`TimedTextCue.styled`)
  for a host that draws its own. ASS/SSA can be rendered with libass
  (`setASSRendering(.libass)`, opt-in), but what comes back is images for the
  host's overlay — PrismCore never puts them on screen. Bitmap tracks are
  OCR'd into text renditions; the raw tracks stay surfaced for a host that
  wants to draw them.
- **No playlist or queue management.** Make a new session for the next title.
- **No analytics.** Nothing leaves the device, and nothing phones anywhere.
- **No re-encoding of video, ever.** If a frame would have to be touched, that
  source belongs on the software path or somewhere else entirely.

## Requirements

| | Min |
| --- | --- |
| iOS | 16.0 |
| tvOS | 17.0 |
| macOS | 14.0 |
| visionOS | 1.0 |
| Swift | 6.0 |

FFmpeg arrives as prebuilt xcframeworks through
[Wenzlik/MPVKit](https://github.com/Wenzlik/MPVKit) 1.0.2, a fork of
[MPVKit](https://github.com/mpvkit/MPVKit) 1.0.0 that rebuilds FFmpeg alone —
n8.1.3 with 1.0.0's configure line, plus the **`eac3` encoder** (the
audio bridge's EAC3 5.1, and dialogue boost; stock MPVKit falls back to AAC),
`yadif_videotoolbox`, and the Matroska demuxer's **`skip_attachments`** (so
re-opens of an MKV don't re-read its embedded fonts; without it they are read
in full, which is slower but still correct). libmpv and every other library
are upstream's 1.0.0 binaries. No FFmpeg source is redistributed here and nothing needs building.
Those xcframeworks are static libraries, so FFmpeg ends up linked statically into
the app; a host that supplies dynamic FFmpeg frameworks instead links it
dynamically.
Dolby Vision RPU conversion goes through
[libdovi](https://github.com/quietvoid/dovi_tool), which MPVKit already links.

A host that already ships MPVKit adds **one new binary dependency**:
`TrueHDObjects.xcframework` for TrueHD Atmos heights (see *TrueHD Atmos with
heights*), built here from pinned Rust source and attached to the release; it is
used only when a host turns height rendering on. One gotcha
if that host vendors its own MPVKit fork: SPM derives a path dependency's identity
from its *directory name*, so the fork's directory has to be called `MPVKit` for it
to override the `mpvkit` identity PrismCore asks for. The fork keeps that identity
for the same reason — SwiftPM holds one package per identity, so a host that also
uses MPVKit for libmpv still links a single FFmpeg. Whichever URL the **root**
package names for `mpvkit` wins, so a host that depends on MPVKit directly should
name `https://github.com/Wenzlik/MPVKit.git` (from `1.0.2`). Naming upstream's
fails to resolve against PrismCore's `1.0.2` floor only for as long as upstream
has no 1.0.2 — the version is not what tells the two apart, the URL is. Two
non-root packages that disagree are settled by declaration order, so don't
leave it to them, and assert `FFmpegBuild.capabilities.hasEAC3Encoder` once at
launch if the AAC fallback would matter. A committed `Package.resolved` pins
`mpvkit` by location too: regenerate it (`swift package resolve`, or Xcode's
*Resolve Package Versions*) when taking this version: a resolve restricted to
an older lockfile (a 1.0.0 or 1.0.1 pin) fails against the `1.0.2` floor.

### Which FFmpeg answered

`FFmpegBuild` reports the build that is actually loaded — a line per linked
library with the header version beside it whenever the two disagree, FFmpeg's own
version string, and the capability answers that change what this engine does with
a source: the `eac3` encoder (without it the audio bridge encodes AAC 5.1, which
keeps the remux but cannot be passed through to a receiver), the AV1
decoder and whether this device has hardware for it, dialogue boost, the
headphone virtualizer (an OS answer: `AUSpatialMixer`), the GPU deinterlacer, and whether re-opens can skip Matroska attachments:

```swift
print(FFmpegBuild.summary)
// FFmpeg n8.1.3-eac3-vt-sa.1
//   libavutil 60.26.102
//   libavcodec 62.28.102
//   …
//   eac3 encoder: yes
//   audio bridge: eac3
//   av1 decoder: libdav1d (hardware: no)
//   dialogue boost: yes
//   headphone virtualizer: yes
//   gpu deinterlacer: yadif_videotoolbox
//   mkv attachment skip: yes
```

Worth a line in a host's launch log and worth attaching to a bug report: half of
what this engine decides is a question about the build rather than the media, so
"audio track is missing" is often unreproducible until you know which FFmpeg was
asked. A host that vendors its own fork should also assert `FFmpegBuild.isABIMatched`
once — a **major** version apart from the headers PrismCore compiled against means
the public structs this engine walks on every packet may be laid out differently,
which surfaces as wrong pixels and wrong timestamps rather than as an error.
PrismCore logs and reports that state but does not refuse to run on it.
`FFmpegBuild.configuration` carries libavcodec's full `configure` line for the
report.

### Reproducing from a terminal

`prismcore-cli` is a macOS tool in this package (not a product a host needs to
link) that runs the engine on one source from the command line:

```
swift run prismcore-cli probe     <url-or-path>   # SourceInfo, structure, routing verdict + reason
                                                  # (--json: the diagnostic report, alone on stdout)
swift run prismcore-cli serve     <url-or-path>   # loopback playlist URL for Safari / QuickTime
swift run prismcore-cli bench     <url-or-path>   # the startup checkpoint line a host logs
swift run prismcore-cli segverify <url-or-path>   # decode every served segment on its own
swift run prismcore-cli validate  <url-or-path>   # Apple's mediastreamvalidator, if installed
```

`serve` and `segverify` take `--report FILE` and write the session's diagnostic
report there on exit, a failed start included.

`validate` is opt-in. It needs Apple's HTTP Live Streaming Tools, and without
them it prints a notice and exits 0 (unless you pass `--require-validator`).
The CLI does not replace a device run. The tvOS display handshake, Dolby
Vision on a real panel and Atmos passthrough can only be checked on hardware.
`--help` lists the options, and AGENTS.md *Measuring* explains how to benchmark
honestly.

## Stability and versioning

PrismCore follows [Semantic Versioning](https://semver.org). Every `public`
declaration in `Sources/PrismCore/` is the stability contract; `internal` types are
not. Since 1.0.0 that contract is a promise: breaking changes bump the major,
features the minor, fixes the patch — so the ordinary pin is the right one:

```swift
.package(url: "https://github.com/Wenzlik/PrismCore.git", from: "4.0.12")
```

Hosts that archive through Xcode Cloud (or any CI with automatic resolution
disabled) should pin an exact version and keep their committed `Package.resolved` in
step with it. A `from:` range lets local resolution ride ahead to a newer tag while
the pinned file stays put, and then a device build and a TestFlight build are quietly
running different engines.

Every release is listed in **[CHANGELOG.md](CHANGELOG.md)**.

## Integrating it

PrismCore is **LGPL-2.1-or-later with an Application Store Exception** (see
[`LICENSE`](LICENSE) and [`NOTICE.md`](NOTICE.md)). In practice, for the two cases
that come up:

**Shipping a closed-source app through the App Store, TestFlight or a comparable
store.** Add the package, use it, ship it. The exception exists precisely for this:
LGPL section 6 asks that your users be able to relink your app against a modified
PrismCore (and that your terms permit modifying and reverse-engineering it for
that), which a signed `.ipa` cannot allow, and the exception releases you from
those requirements for store distribution only — anywhere else, plain LGPL
applies. Two things are asked of you in return:

1. If you **modify PrismCore itself**, those modifications stay LGPL and have to be
   published. Using it unmodified — the normal case — carries no such obligation for
   your own code.
2. Say so somewhere a user can find it (an About screen, an acknowledgements page):
   that your app includes PrismCore, with a copy of its licence, and where the
   source lives. Aether's About screen is a worked example.

**FFmpeg is a separate obligation, and it is not new.** The exception covers
PrismCore's own code only. FFmpeg stays under its own plain LGPL — version 3 or
later for MPVKit's builds, which are configured `--enable-version3` (this package's
fork included), 2.1-or-later for a build without that flag — the same terms every
FFmpeg-based app already ships under. Whether it is linked statically (MPVKit's
prebuilt xcframeworks) or dynamically depends on the FFmpeg build your app uses,
and how the LGPL's combined-work section (3.0 §4, 2.1 §6) is met depends on that
choice; see
[`NOTICE.md`](NOTICE.md).

Why LGPL rather than something permissive: `Sources/PrismCore/Remux/EAC3Syncframe.swift`
was written by reading FFmpeg's `ac3_parser.c`, because the placement of the Atmos
signal in `addbsi` cannot be derived reliably from the specification alone — three
attempts from the spec produced a confidently *wrong* answer. That makes the file
realistically a derivative of LGPL code, and [`NOTICE.md`](NOTICE.md) says so out
loud rather than hoping nobody looks.

## Status

Shipping, and stable under semantic versioning since 1.0.0 (see *Stability and
versioning*). Two headline claims are still proven by construction rather than by a
lab.

The test suite is 1111 tests across 146 suites, hermetic apart from an opt-in
real-media harness. It exercises the playlists, the loopback server, the subtitle
renditions and the audio bridge's decode → resample → FIFO → encode chain, plus
end-to-end remuxes of synthetic fixtures: a two-language master (AAC eng + AC3 ces)
is served over the loopback, re-probed through libavformat's `hls` demuxer with both
codecs and both languages intact, and reaches `.readyToPlay` in a real `AVPlayer`.
Bitmap-subtitle OCR is verified against a real Blu-ray remux, where the served
segments read back the film's own SDH cues.

Being precise about the two headline claims, because "implemented" and "proven" are
not the same thing. **Atmos**: EAC3+JOC stream-copies (proved on a fixture — the
codec survives the round-trip), the rendition declares `CHANNELS="16/JOC"` (the rule
is unit-tested), and the served `dec3` declares complexity index 16 on Dolby's own
demo file. Whether the objects reach a receiver over HDMI is a device question.
**Dolby Vision**: the whole signaling path exists and every rule is pinned by a unit
test. For Profile 7 → 8.1, a parity test (since 3.8.4) pins that the enhancement
layer is dropped and that the converted stream's master declares a PQ base with
`dvh1.08.06/db1p`, the same signalling a native 8.1 title gets; the RPU rewrite
itself was checked offline on a real Profile 7 title with the shipped libdovi
(3.8.3), because a synthetic fixture cannot carry a real RPU. Both claims still
want a device and real media, and that is what the Aether integration is
currently buying.

The software path is exercised headless as far as it can be — the VP9 fixture decodes
to `CVPixelBuffer`s of the right shape on a monotonic, source-anchored timeline, and
the pipeline runs demux → decode → stamp → back-pressure → enqueue against renderer
stand-ins, including the case where a stalled video renderer must not starve audio.
Audio track switching is proven the same way: the multi-audio fixture's tracks differ
in channel count (AAC stereo vs AC-3 5.1), so the renderer-side buffers *show* which
track is playing, and the video assertions show the switch never touched the picture.
Text selection is tested against embedded full/forced subtitle tracks, including
paused switching, Off, expiry and a backward seek. What no headless test can
assert is that a frame reached a display or an audio switch was inaudible on a
device. Caption rendering belongs to the host; frame-accurate seek remains open.

## Cache, audio diagnostics and HTTP policy

```swift
let session = try PrismCoreSession(
    url: sourceURL,
    display: .current(),
    audioDelaySeconds: 0.150,       // present audio 150 ms later
    coordinatedHTTP: true          // optional; finite HTTP(S) Range files only
)
let playlist = try await session.start()
let ranges = session.residentRanges
let routes = session.audioTrackDeliveries
let preview = try await session.cachedThumbnail(at: sourceSeconds)
let clip = try await session.cachedAudio(from: sourceSeconds - 10, duration: 10)
```

`residentRanges` and `cachedThumbnail` use **source timestamps**, including a
nonzero source origin where present. A host must map these onto its player
timeline. These are video-cache ranges, not AVPlayer's loaded ranges or a
promise that a seek has no latency. Cache misses return `nil` without asking
the source for data; previews show the segment's opening picture. Fragments
above 64 MiB also return `nil`. The image cache holds at most 16 MiB / 32 images.

`cachedAudio(from:duration:renditionName:)` is the same contract for sound:
the resident audio of the playing rendition (`renditionName` is the master's
`NAME`; `nil` means the DEFAULT one) decoded to 48 kHz mono Float32, at most
30 s, with the audio offset applied so a clip is what was heard at that time.
It never fetches, seeks, re-anchors or arms a lazy rendition, so it is safe
to call while the title plays; `nil` means some of the interval is not on
disk, and an unknown `renditionName` throws `CachedAudioError.unknownRendition`.

`audioDelivery` summarizes available base routes, while `audioTrackDeliveries`
lists each source track, including an unavailable one. The host owns actual
AVPlayer track selection. A `.bridged` route describes its constructed pipeline;
its `bridge` counters show whether output has actually been produced. Zero
output during priming is normal. A terminal, completely drained silent bridge
fails that track with `AudioBridgeFailure.producedNoAudio`
(`audioRenditionFailed`); only muxed audio that fails before its init segment
is served still ends the session.
The software pipeline exposes `.decoded` only after its decoder opens.
Each entry's `objectAudio` says what became of Dolby Atmos on that track.
`.preserved` means the served bits carry the objects (stream-copied E-AC-3 +
JOC). `.notPreserved` means the source has them (TrueHD Atmos, DTS:X) and the
rendition carries only the channel bed. `.none` means nothing found object
audio. The answer comes from the bitstream once a track has been read, and from
the container's metadata until then.

Only the DEFAULT audio rendition and stream-copied ones are produced from the
first packet. A bridged track that is not the DEFAULT, and every dialogue-boost
level, is declared in the master and started by AVPlayer's first fetch under
its directory (a track switch re-anchors production at the demanded segment).
A sequential session — no keyframe plan, so no demand seam — leaves those
renditions out of the master instead of encoding them for the whole film.
`audioRenditionProductions` lists which was which, and
`AudioRenditionProduction.summary(_:)` is its one-line form for a startup log.
In a planned session an encoded rendition — the bridged DEFAULT included — is
also stopped once the player has switched away from it (three audio segment
fetches in a row under other renditions), and started again by the next fetch
under its directory, which re-anchors production exactly like a first
selection. Stream copies keep running, and a sequential session keeps its
bridged DEFAULT for the whole film (nothing to re-anchor on). The diagnostic
report counts each rendition's `suspensions` and `resumptions`;
`cachedAudio` has nothing to return for a stopped rendition's time after it
stopped.

Audio delay can be changed while the title plays — it is a lip-sync control —
and is preserved by fallback factories. Both positive and negative offsets are
bounded to two seconds, and a non-finite value becomes zero. The two paths take
a new value up differently, and each reports which:

```swift
switch session.setAudioDelaySeconds(0.2) {        // remux path
case .pendingReanchor: break   // accepted; in force at the producer's re-anchor
case .inForce: break           // only before start()
case .unsupported: break       // no plan (live, or no usable index): unchanged
case .sessionStopped: break
}
session.audioDelaySeconds          // what is being SERVED right now
session.pendingAudioDelaySeconds   // a request not yet in force, else nil

pipeline.setAudioDelaySeconds(0.2) // software path: in force when it has run
```

On the remux path the engine is serving fMP4 segments written with the previous
offset, and the offset moves audio dts — which cannot step backwards inside a
fragment the muxer is already writing. So the call asks the producer to
re-anchor at the playhead; at that re-anchor the new offset goes in force and
every segment written with the old one is discarded, so a later seek cannot
serve audio at the offset the viewer corrected away from. The picture re-buffers
while production catches up, and AVPlayer plays whatever it had already buffered
at the old offset first — the host should say so in its UI. `audioDelaySeconds`
names only what is in force.

On the software path the offset is applied where a decoded buffer reaches the
renderer: the call flushes the audio renderer and refills it from the source at
the playhead, so the new value is in force as soon as the call has run. The cost
is a gap of decode-to-playhead time, not a re-buffer. The clock, the picture and
the subtitles are untouched on both paths; this does not add an AVPlayer
transport controller to PrismCore.

`coordinatedHTTP` is also available on `PrismCoreEngine.open`,
`SourceProbe.open/openDetached`, `SeekPreviewService` and software `load(url:)`.
Enable it consistently for the readers that should share a server's request
budget. The default remains native FFmpeg I/O. The optional reader uses bounded
1 MiB Range requests and requires valid `206`/`Content-Range` replies; it is not
for live streams, nested HLS playlists or Range-less servers. A redirected
request gets its destination's budget, drops caller headers on a cross-origin
redirect, and refuses HTTPS-to-HTTP downgrade. Thus an authenticated redirect
requiring forwarded custom headers should use the default transport or a final
URL supplied by the host. CDN performance has not been benchmarked.

To run the picture-based seek check on a Mac with AVFoundation rendering:

```sh
PRISMCORE_RENDERED_SEEK=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --filter pictureMatchesPlayerClockAfterSeeks
```

The committed `seek_clock.mkv` has a reproducible generator beside it and runs
through a throttled, Range-capable test origin. The check reads actual decoded
frame numbers after seeks; it does not infer success from muxer timestamps.

## Changing a setting mid-title

A session is single-use: the served shape is decided before the first packet and
the output layout follows from it. "Play this differently" — the viewer turns
dialogue boost on, a smaller disk budget, a refused master — therefore means a
new session over the same source. `makeSession(changing:)` mints one from what
this session was built with, so the host does not have to restate it:

```swift
let boosted = try await session.makeSession { $0.dialogueBoost = [.medium] }
let playlist = try await boosted.start()
player.replaceCurrentItem(with: AVPlayerItem(url: playlist))
await player.seek(to: resumeTime)
await session.stop()                       // the caller's job
```

`PrismCoreSession.Options` carries everything the initializers take. Registered
external subtitles and the timed-text cue handler are replayed onto the
successor, and every option the closure leaves alone — the audio delay included
— is carried verbatim. `sourceURL` and `httpHeaders` are read-only: the replay
is what makes them part of a session's identity, and attaching one title's
captions to another file is not a clone.

Three rules, enforced rather than merely documented:

- **Nothing is seamless.** The successor starts from zero. There is no shared
  playhead and no continuity of playback; the host replaces its `AVPlayerItem`
  and seeks to where it wants to resume.
- **The caller still stops the predecessor.** Nothing is stopped for you — at
  the moment of the call the player may still be drawing frames off it. Stop it
  as soon as the successor's playlist is loaded: every live session carries a
  producer reading the source, a server on its own port, and its own
  `segmentCacheBytes` budget.
- **A session mints one successor**; a second call throws
  `SessionError.alreadySuperseded`. Clone the session you are playing, not the
  one you left behind. The successor never inherits the predecessor's work
  directory, which is what keeps two producers from writing the same segment
  names — and keeps `stop()` from deleting a directory somebody is still
  serving from.

`makeMuxedFallbackSession()` and `makeMasterRejectionFallbackSession()` are the
same mechanism with the option preset, and count as that session's one
successor.

## Contact / Support

Bugs and feature requests:
**[GitHub Issues](https://github.com/Wenzlik/PrismCore/issues)**. Anything else:
[support@aetherplayer.com](mailto:support@aetherplayer.com).

## Author

**Václav Zmrhal** — [zmrhal.cz](https://zmrhal.cz)

Written for [Aether](https://aetherplayer.com), where PrismCore is the engine that
lets an MKV keep its Dolby Atmos and Dolby Vision instead of losing both on the way
to the screen.

Built in close pair-programming with **Claude** (Anthropic); the commit log carries
the receipts.

## Licence

Copyright © 2026 Václav Zmrhal.

PrismCore is licensed under the GNU Lesser General Public License, version 2.1
or later, with the **PrismCore Application Store Exception** — see
[`LICENSE`](LICENSE). The exception lets a combined work be distributed through
the App Store, TestFlight or a comparable store without section 6's requirements
to permit modification and reverse engineering of that work and to supply what a
recipient needs to relink it against a modified PrismCore, on two conditions:

1. Your app gives notice, somewhere a user can find it (an About screen, an
   acknowledgements page, or the accompanying documentation), that it
   incorporates PrismCore, with a copy of the licence and a reference to where
   PrismCore's source can be obtained.
2. If you modify PrismCore itself, the modified library stays under the LGPL and
   you make your modifications available under it.

The exception covers PrismCore's own code only, not FFmpeg or any other
third-party component. See [Integrating it](#integrating-it) for what that means
in practice, and [`NOTICE.md`](NOTICE.md) for the third-party components and
their terms.
