# AetherEngine 7.84.0, vendored with local patches

Upstream: <https://github.com/superuser404notfound/AetherEngine>, tag `7.84.0`
(`da31ca6ab0286ae2363c6a53b728f7379e81bd76`), LGPL-3.0 with the App Store
exception (`LICENSE`). The vendored files correspond to
`git archive 7.84.0 Package.swift Package.resolved LICENSE README.md
Sources/AetherEngine Sources/AetherEngineSMB`. `MCPlayback` depends on it by
path, with the same traits as before. This release requires FFmpegBuild
4.2.0 and LibTrueHD 3.2.1. Its experimental tvOS bitstream options remain
off by default.

Changes from upstream:

1. `Package.swift`: the `aetherctl`, `ExampleSources` and test targets are
   removed (their folders aren't copied). Nothing else in the manifest changes.
2. HDR10 static metadata from the SEI on the native route (below):
   `Sources/AetherEngine/Video/HLSVideoEngine+HDR10StaticMetadata.swift` (new)
   and one call in `HLSVideoEngine.swift`, after the framing probe in the VOD
   load (look for "MovieCollector patch").
3. An app-supplied frame processor for the picture processing route (#957):
   `VideoProcessingOptions.frameProcessor` (`PlayerState.swift`), the public
   `VideoFrameProcessor` protocol (`Video/VideoFrameProcessor.swift`, new), and
   the plumbing that hands it each frame in place of the built-in BT.2390 chain:
   `FrameToneMapper.beginExternal`, `SoftwarePlaybackHost.videoFrameProcessor`
   (set in `AetherEngine+Loading.swift`). With a processor set,
   `VideoProcessingRouteDecision.decide` also takes a source that declares no
   HDR10 metadata, or a peak at or below the target, because the processor
   measures the frames itself. It takes the kinds the host chose
   (`processesHDR10`, `processesHDR10Plus`, `processesDolbyVisionBaseLayer`):
   HDR10+, whose frames then reach the display without their HDR10+ metadata
   (`PipelinedFrameStage` drops it for a processed frame, and `FrameToneMapper`
   no longer switches off on it), and a Dolby Vision source loaded with
   `dolbyVisionHandling = .baseLayerOnly` (its HDR10 base layer; the call
   site in `AetherEngine.swift` passes `presentsDolbyVisionBaseLayer`).
   Everything else about the route stays the engine's: an HDR panel, the
   two-frames-in-flight pipeline, and the failure and frame-budget rules. Look
   for "MovieCollector patch (change 3)". MCPlayback's `MCToneMap` (dynamic tone
   mapping ported from libplacebo) is the processor. When several formats are
   enabled, `hdr10FrameProcessor` and `dolbyVisionBaseFrameProcessor` let
   the host select independent renderers after probing, including on software
   host rebuilds. Before requesting display criteria, the engine checks the
   HEVC stream's profile, base compatibility, bit depth and color tags using
   the same rules as the player's Picture menu. Only compatible Profile 7
   and 8.1 sources take the requested HDR10 base route. On hybrid titles
   that choice also governs HDR10+ metadata encountered during processing.

   For a V2 processor requesting L1, the software host shares a bounded
   DolbyVisionLevel1Table with the HEVC decoder. Both decoder paths and the
   debug still reader inspect type 62 NALs using DoviRpuGuard and libdovi.
   The optional ProbeDetail.dolbyVisionLevel1 shares the bounded enhancement
   layer scan on compatible sources. It reports a positive observation only.
   The validated L1 triplet travels to the processor by exact PTS. Mac,
   tvOS and debug builds copy bounded L2/L8 brightness, saturation gain and
   chroma weight fields alongside L1 from that same
   RPU. Duplicate pending timestamps are ambiguous. Flush clears pending
   entries. Missing data never uses the previous shot.

   The tvOS film player opts into requiresMappedFrames when the output
   encoding would make raw PQ unsafe. SoftwarePlaybackHost uses the
   pipeline’s passThroughCopy hook to withhold rejected or failed frames
   at delivery. FrameToneMapper counts repeated refusals as failures.
   On disable, AetherEngine+VideoProcessing pauses for an explicit reload
   and AetherEngine+Loading keeps the mapped path on host rebuilds.
   New stages and explicit seeks reset processor history. Other processors
   keep the protocol defaults.
   DolbyVisionBaseTests covers a synthetic RPU, corrupt data, reordered
   timestamps, a VideoToolbox decode and the independent comparison reader.

4. Annex B HEVC on the software host's VideoToolbox decoder (MPEG-TS, every
   Blu-ray m2ts), new `Video/AnnexBHardwareDecode.swift`. The engine classed
   Annex B extradata unclassifiable and decoded such a stream with libavcodec
   on the CPU: a 4K UHD disc ran at 16 to 18 fps at 250-385 % CPU on an Apple
   TV 4K. `SoftwarePlaybackHost` now installs an `hvcC` built from the Annex B
   parameter sets (`VideoConfigRecord.fromAnnexB`) as the stream's extradata
   when VideoToolbox opens a hardware session for it (and sets
   `bits_per_raw_sample` from it when the probe left it unset), and
   `HardwareVideoDecoder.decode` rewrites each Annex B packet to 4-byte
   length-prefixed NALs (`AnnexBSampleConverter`), keeping the in-band
   parameter sets. Measured after: 24 fps, about 50 % CPU, no drops. Not for
   the dual-layer decoder. Look for "MovieCollector patch (change 4)".

5. The stream's PID on `TrackInfo` (for BD-J menus, which name audio and
   subtitle streams by the disc's stream numbers, i.e. PIDs):
   `TrackInfo.streamID: Int?` in `PlayerState.swift`, set from `AVStream.id`
   in `Demuxer.trackInfo(from:index:)` (`Demuxer/Demuxer.swift`). Filled for
   every audio and subtitle track the demuxer reads; nil for tracks that are no
   demuxed stream (external subtitles, closed captions, live / remote HLS
   renditions). A TrueHD track and the AC-3 core libavformat splits off it
   share one PID.
6. `seek(to:)` after `.ended` resumes playback at the target instead of being
   ignored (upstream treats `.ended` as terminal; a disc that loops its menu
   background replays the playlist from a mark on EndOfMedia, which otherwise
   costs a full reload each loop). New file `AetherEngine+SeekFromEnd.swift`
   holds the logic; small hooks in `AetherEngine.swift` (`seek(to:exact:)`,
   the `.ended` guard in `seek(to:origin:...)`, `pause()`, a stored
   `seekFromEndPlayOwed`) and `NativeAVPlayerHost.rearmEndOfMedia()`.
   - Only a host `seek(to:)` on a VOD session with a video host still mounted
     (native AVPlayer or software). Live and audio-only sessions, and every
     other `.ended` rule (`canSeek`, `play()`, `togglePlayPause()`), are as
     upstream.
   - The native host's end latch (`didReachEnd`) is re-armed before the seek,
     so the next end is reported again; the software host already clears its
     end flags on every seek.
   - After the seek lands the host is started directly (not through `play()`,
     which on an item shorter than `endOfMediaEpsilonSeconds` reads every
     position as the end and rewinds to 0, #164). A `pause()` while the seek
     runs cancels that, and a newer seek that supersedes it settles it.
7. An end that arrives while a load or a seek is settling stands (a start or
   seek target in the last frames of a short item: the BD-J first-play
   playlist 00099 lasts 0.3 s and starts at 0.25 s).
   - Load: the autostart (`state = .playing` after `host.play()` in the
     native, software and both audio paths of `AetherEngine.swift`) no longer
     writes over an `.ended` the host's end sink published during the load
     (`autostartState(from:)`). That was device run d6: "ended", then
     "playing", and no end after it because the host reports its end once.
   - Seek: the VOD seek finalize no longer covers an `.ended` published
     during the seek with the transport's `.paused` / `.playing` or the #164
     end park.

8. Retired in 7.84.0. Upstream replaced the MetalFX spatial scaler with
   Lanczos, so the local tvOS 27.2 availability checks no longer apply.

9. MovieCollector's HDR10 still comparison runs in macOS and Debug builds. The
   independent FrameExtractor can keep a timestamped 10-bit PQ frame
   before its normal SDR thumbnail conversion (`HDRComparisonSource.swift`,
   `FrameDecodeContext.swift`, `FrameExtractor.swift`). The comparison
   records each packet only after the decoder accepts it, including after
   a retry in 7.84.0. The existing
   `AetherStillView` exposes HDR presentation and readiness for this pair.
   The Mac's native reference window uses `comparisonInterval` to read
   adjacent presentation timestamps only. AVPlayer supplies the image.
   Mac Virtual Projector uses `comparisonSequence` for up to 120 ordered
   frames from one seek. It transforms each on the extractor queue and
   retains only reduced previews. On macOS, `comparisonMeasurements`
   shares this reader for up to 960 samples. It allows a short result
   at EOF. The caller checks coverage, order and identity before reuse.
   The 120-frame rendering path still requires its full count.
   Each picture goes through the same
   HDR10 format validation and timestamp match as an isolated still.
   See the generated Main10 fixture and `HDRFrameComparisonTests.swift`.

10. Debug builds only. `Audio/TrueHDTransportTest.swift` lets the host
    swap 16-bit words in complete TrueHD bursts before buffering and inspect
    per-order counts. `SoftwareBitstreamPassthrough` owns the selection for
    the lifetime of that producer. `SoftwarePlaybackHost` exposes the active
    test. The default order leaves the bytes intact. See MCPlayback's
    `TrueHDTransportTests.swift`.

11. The macOS player can install a MacTrueHDOutput through the MovieCollector
    SPI before loading. The software host forwards a selected TrueHD track
    directly from its demux loop, bypasses the decoder and PCM renderer, and
    supplies the video clock. SampleBufferRenderer applies the optional lip-sync
    adjustment to the final video timestamp. Other tracks and hosts retain normal routing.
    See Spikes/MacPlayer for the HDMI device and offline playback checks.

12. Object audio scenes (`Audio/Spatial/ObjectAudioScene.swift`, new): a public,
    read-only view of what an object-audio presentation does, for hosts that
    show it. `ObjectAudioScene` is one 10 ms window: every element (bed
    channel, LFE, object) with its allocentric position, metadata gain and
    RMS signal level, and the level of each speaker of a `SpatialSpeakerLayout`.
    - Off by default. With `ObjectAudioScene.isRecording` set before a load,
      `SpatialAudioBridge` keeps a bounded queue (about 40 s) whose speaker
      levels are measured on the bed it renders and plays, and
      `AetherEngine.takeObjectAudioScenes()` drains it. The call goes through
      the same producer and bridge protocols as `objectAudioActivity`
      (default: empty).
    - `ObjectAudioSceneDecoder` (TrueHDObjectAudio trait) decodes packets a
      host sends elsewhere, such as bitstream passthrough, for display only.
      Its speaker levels are estimated: each element's level times its
      `AllocentricPanner` gains, summed in power.
    - `SpatialSpeaker.roomPosition` and `isLowFrequencyEffects` are public.
    Nothing changes in playback when recording is off.

The tests for change 2 are in
`Packages/MCPlayback/Tests/MCPlaybackTests/HDR10StaticMetadataTests.swift`, for
change 3 in `Packages/MCPlayback/Tests/MCPlaybackTests/FrameProcessorRouteTests.swift`
and `PictureSetupTests.swift`, for change 4 in `AnnexBHardwareDecodeTests.swift`
(set `MC_ANNEXB_TS` to an HEVC MPEG-TS clip for the decode test).

The tests for changes 5 to 7 are in `EnginePatchTests.swift`. Those play a
0.34 s m2ts fixture (`Fixtures/short-0.3s.m2ts`) through a real engine in
`swift test` on the Mac (native route): PIDs from the probe, a seek after
`.ended` that plays to the end again (twice), a pause that cancels the owed
play, and loads at 0.25 / 0.3 / 0.33 s that end with `.ended` last. The
races of change 7 don't happen on the Mac with a local file (the load
returns before the item ends), so the two decisions are covered as unit
tests of `autostartState(from:)` and the finalize guard is covered only by
reading; it needs a device run to confirm.

### Not patched: "paused" with no "ended" (device run d7)

On the device the engine once went `.paused` on 00099 and never published
`.ended`. That could not be reproduced on the Mac (every load of a 0.34 s
item at 0.1 to 0.33 s ended `loading → playing → paused → ended`), and
no log of d7 exists, so there is no engine fix for it. What the reading of
the engine found:

- `.paused` just before `.ended` is the normal order on the native route:
  AVPlayer's `timeControlStatus` goes `.paused` at the item's end (published
  as `.paused` once the transport has rolled), and `didPlayToEndTime` follows
  through an async hop (`recoverFromPrematureEnd`). `.paused` with no
  `.ended` therefore means the end notification never became `didReachEnd`.
- `recoverFromPrematureEnd` (AE#287) returns "handled" without publishing
  the end when a seek started while it read the item off the main actor
  (`seekGeneration` changed). If that seek also lands at the end, AVPlayer
  is parked there with rate 0 and won't fire `didPlayToEndTime` again, so the
  session stays `.paused`. A seek right after a load (the BD-J resume SEEK)
  fits this shape.
- `endOfMediaEpsilonSeconds` is 0.5 s, longer than the whole item. So every
  position of a short playlist counts as "at the end": a seek finalize
  publishes the #164 park (`.paused`), and `play()` from `.paused` rewinds to
  0 first. A bridge must not use `play()` to resume a short playlist.
- The #169 tail-park synthesis (`synthesizeEndOfMediaFromTailPark`) only
  covers a player waiting to minimize stalls, not one paused at the end, and
  runs from the telemetry sampler once per session.

A fix that turns "paused at the end with play intent" into `.ended` would
contradict upstream's #164 rule (a scrub to the end parks, it doesn't end),
so it is left to the bridge: the spike's FALLBACK (clock frozen near the end
for 3 s while not user-paused → go on by the wall clock) stays.

To move to a newer engine, compare the vendored sources with the current
upstream tag and reapply changes 1 through 7, 9 and 10 to the new tag wherever
they still apply. Update the FFmpegBuild requirement in `MCPlayback` as
well. Once all local changes are upstream, drop the vendored copy and go
back to `.package(url:exact:)`.

## Upstream issue / PR text (change 2)

**Title:** Native route: HDR10 static metadata from the SEI when the container
declares none (m2ts, some MKV)

**Problem.** On the native route the fMP4 init segment gets `mdcv` / `clli` only
from the source stream's coded side data. Only a container declaration fills
that side data: Matroska colour metadata, or `mdcv` / `clli` in MP4. An MPEG-TS
stream never has one (every Blu-ray m2ts), and some Matroska remuxes leave it
out. Yet the HEVC SEI carries both values (payload types 137 and 144) in every
IRAP. AVPlayer then has no static metadata for the HDMI infoframe, and tvOS
sends generic values.

Measured on an Apple TV 4K (A15, tvOS 27.2.1) through an HDFury VRROOM, on
2026-12-16:

| Source | SEI | Infoframe sent |
|---|---|---|
| The Bourne Identity UHD remux (MKV, no Matroska mastering metadata) | P3 D65, 1000 / 0 nit, MaxCLL/FALL 1000/73 | BT.2020, 3999 / 0.005 nit, 4000/1000 |
| Dunkirk UHD Blu-ray (m2ts) | P3 D65, 4000 / 0.005 nit, 323/144 | (same generic values) |

A display that tone-maps from the static metadata (a projector here) maps a
1000-nit, MaxFALL 73 film as if it were a 4000-nit master, and the picture comes
out much darker. AE#957 fixed this on the software path. Routing these sources
to the software path isn't a way round it: an m2ts (Annex B extradata) can't open
`HardwareVideoDecoder` there and decodes on libavcodec, which stutters at 4K.

**Change.** In the VOD load, after `normalizeVideoFraming`, for HEVC PQ on a
seekable source whose `HDR10StaticMetadataSEI.declared(by:)` isn't complete:

- scan the first key frames' SEI (`HDR10StaticMetadataSEI.scan`, at most 3 key
  frames or 48 video packets, with the measured framing, else the extradata's);
- add what the container left out as `AV_PKT_DATA_MASTERING_DISPLAY_METADATA` /
  `AV_PKT_DATA_CONTENT_LIGHT_LEVEL` coded side data on the source stream. The
  container's own values are never replaced.

movenc then writes `mdcv` / `clli`, and every other reader of the stream (the
hardware decoder's format description, the processing decision) sees the same
values. The SEI-to-`AVMasteringDisplayMetadata` conversion is the inverse of
`HDR10StaticMetadataSEI.masteringDisplay(_:)`.

**Result (same setup, 2026-12-16).** Infoframes read from the VRROOM, native
route, VideoToolbox, no dropped frames:

| Source | Infoframe sent |
|---|---|
| Dunkirk (m2ts) | P3 D65, 4000 / 0.005 nit, 323/144 |
| The Bourne Identity (MKV) | P3 D65, 1000 / 0 nit, 1000/73 |
| No Time to Die (Dolby Vision P7, m2ts) | LLDV, unchanged |
