# AetherEngine 7.78.0, vendored with three patches

Upstream: <https://github.com/superuser404notfound/AetherEngine>, tag `7.78.0`
(`be269bb8`), LGPL-3.0 with the App Store exception (`LICENSE`). Copied with
`git archive 7.78.0 Package.swift Package.resolved LICENSE README.md
Sources/AetherEngine Sources/AetherEngineSMB`. `MCPlayback` depends on it by
path, with the same traits as before.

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
   mapping ported from libplacebo) is the processor.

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

The tests for change 2 are in
`Packages/MCPlayback/Tests/MCPlaybackTests/HDR10StaticMetadataTests.swift`, for
change 3 in `Packages/MCPlayback/Tests/MCPlaybackTests/FrameProcessorRouteTests.swift`
and `PictureSetupTests.swift`, for change 4 in `AnnexBHardwareDecodeTests.swift`
(set `MC_ANNEXB_TS` to an HEVC MPEG-TS clip for the decode test).

To move to a newer engine, take the new tag the same way and re-apply changes 2
to 4, unless upstream has taken them. Then drop the vendored copy and go back to
`.package(url:exact:)`.

## Upstream issue / PR text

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
