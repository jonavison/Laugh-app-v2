# Plan: NativeDemuxEngine — play any MKV instantly, original audio, Apple picture

Status: **P0 passed, P2 in progress** (2026-12-10)

Progress log
- P0 spike (`Spikes/NativeDemuxSpike`): DV 8.1 shows DolbyVisionRPUData on every frame; English E-AC-3 Atmos (track 6 of 6) passthrough; 200 random seeks, 0 failures; demux open 5–35 ms, seek < 1.1 ms on 2.5–8 GB files.
- P1 shortcut: the controller already had `ActivePlaybackSession` + the mpv alternate-backend paths. `AlternatePlaybackBackend` (mpv + native) replaces a full interface extraction for now.
- P2 in app (complete MKV, H.264/HEVC, AAC/AC-3/E-AC-3, text subs): Fallout S01E02 4K resume at 38:19 in 134 ms (was 21.6 s via remux); Arcane DV in 105 ms.
- In-app validation (2026-12-11, `NativeEngineValidationHarness`, `LAUGH_NATIVE_VALIDATE=<list>`): 45 files (12 synthetic codec clips + 33 real Downloads / MAIN-SN850X/Media files), 986 checks. Native engine: 0 failures across H.264, HEVC 8/10-bit, HDR10, DV 8.1, AAC 2.0/5.1, AC-3, E-AC-3 Atmos, SRT + ASS, no-audio, camera AVCHD (start 0.89 s); open 0.13–0.46 s, seek-to-playing 166–319 ms, resume exact, 0 corrupted frames, ≤1.7 % dropped (around seeks).
- Routing verified: TrueHD / DTS / FLAC / Opus / VP9 / AV1 / MPEG-2, still-downloading files, and bitmap subtitles (new rule) stay off the engine.
- Open issues on the old routes (not the engine): TrueHD and DTS re-encoded to AAC 2.0 (~85 kbps) by the remux fallback (violates original-audio rule → P4); MPEG-2 remux duration 0.54 s; VP9 WebM scrub burst does not settle; AVPlayer MP4/MTS play past reported duration without an end event.
- Engine gap: a same-language TrueHD/DTS track next to an AC-3/E-AC-3 track is hidden from the audio menu (engine plays the passthrough one) until P4.
- Found and fixed while wiring: main thread must never wait on dlopen (deadlock via `Bundle.module` privacy check); per-file clock reset (stale synchronizer time leaked into the next file's start).
Supersedes (when accepted): the "first-open remux is accepted" consequence of ADR 0003. New ADR: `docs/adr/0007-native-demux-engine.md`.

## 1. Problem

Today a complete MKV is converted to MP4 before AVPlayer can play it (**CompatibilityRemux**). The cost grows with file size:

| Source | Measured open → playing |
|---|---|
| 4.3 GB MKV (H.264, E-AC-3, 37 subs) at 25:50 | 6.3 s (3.7 s remux + 1.5 s AVFoundation open) |
| 100 GB remux (extrapolated, I/O bound ~2.3 GB/s) | ~90 s + 100 GB temporary disk |

Files still downloading use a second pipeline (progressive HLS stream via ffmpeg + localhost server) with stereo AC-3 audio, because copying E-AC-3 Atmos into that path crashed Apple's Atmos decoder on reload.

Both pipelines exist only because **AVPlayer cannot demux MKV**. The decoders (VideoToolbox, Apple audio codecs) are not the problem.

## 2. Goal and non-goals

**Goals**
1. Open any MKV/WebM (any size, complete or downloading) in **≤ 0.5 s** to first frame, at any resume position.
2. Seek (arrow keys, slider) in **≤ 0.2 s**, anywhere in the downloaded range.
3. **Original audio is the source of truth**: AAC / AC-3 / E-AC-3 (incl. Atmos) reach Apple's renderer as the original bitstream. Codecs Apple cannot decode (TrueHD, DTS, DTS-HD MA) are decoded to lossless PCM — no lossy re-encode, ever.
4. Picture quality identical to AVPlayer today (Metal, HDR10/HLG EDR, Dolby Vision where macOS supports it).
5. No conversion, no temporary media files, no localhost server.
6. A/V drift < 20 ms over a 3 h film; no periodic pauses.

**Non-goals (this plan)**
- App Store build (stays **SystemDecodeStack** only, ADR 0002).
- Replacing AVPlayer for MP4/MOV that already play natively (they keep `nativeAVFoundation`).
- PiP / AirPlay video (not shipped today; design must not block them later).

## 3. Architecture

```
            ┌──────────────────────── NativeDemuxEngine ────────────────────────┐
 file/URL → │ ByteSource ──► Demuxer (libavformat via LibavEmbed) ──► PacketRouter │
            │  (gate for       open/seek/read_frame, stream info       │   │   │  │
            │  downloading)                                    video ◄──┘   │   │  │
            │                                                  audio ◄──────┘   │  │
            │                                                  subs  ◄──────────┘  │
            │  VideoFeeder → CMSampleBuffer(compressed) → AVSampleBufferDisplayLayer │
            │  AudioFeeder → CMSampleBuffer(compressed | PCM) → AVSampleBufferAudioRenderer │
            │  Clock = AVSampleBufferRenderSynchronizer (both renderers attached)  │
            │  SubtitleFeeder → existing NativeSubtitleOverlay cue store           │
            └──────────────────────────────────────────────────────────────────────┘
```

### 3.1 LibavEmbed (C shim)
- Same pattern as `Sources/LibmpvEmbed`: `dlopen` the bundled `libavformat.62` / `libavcodec` / `libavutil`, `dlsym` a small fixed API. Swift never touches FFmpeg structs directly.
- Shim API (C, opaque handles): `lav_open(io_callbacks)`, `lav_stream_count/info` (codec id, extradata, time base, language, title, default flag, HDR/DV side data), `lav_read_packet` (stream index, pts, dts, duration, keyframe flag, data), `lav_seek(sec, backward)`, `lav_close`. Optional decode API for PCM/bitmap fallbacks (§3.5).
- **Pin headers to the bundled dylib version** (vendored under `Sources/LibavEmbed/include`). At load, compare `avformat_version()` / `avcodec_version()` against the pinned major; refuse to start the engine on mismatch (fall back to today's route). This prevents silent ABI crashes.

### 3.2 ByteSource (complete and downloading files, one code path)
- Custom `AVIOContext` read/seek callbacks backed by `pread`.
- Complete file: plain reads.
- Downloading file: reads go through the existing `DownloadedByteGate` (SEEK_HOLE + zero-block check). A read into a hole **blocks** (cancellable) instead of returning zeros → demuxer never sees garbage; playback naturally waits at the download edge.
- **Zero-run granularity must be 16 KiB** (the BitTorrent block size), not 64 KiB. Observed 2026-12-10 (Fallout S01E02, 25:00): a partly written piece mixed real and zero 16 KiB blocks, no aligned 64 KiB run was all-zero, the gate passed the zeros, ffmpeg produced a segment with corrupt HEVC and 21 missing frames, and AVPlayer dropped 71 frames (≈3 s freeze). The spike confirmed the same file region decodes cleanly once downloaded, and that libavformat silently resyncs past zeros (30:00 seek landed at 31:44) — so the gate is the only line of defence.
- Exposes `availableRanges` for the seek bar.

### 3.3 Video path
- MKV `CodecPrivate` is already `avcC` / `hvcC` → `CMVideoFormatDescription` via `SampleDescriptionExtensionAtoms` (+ `dvcC`/`dvvC` for Dolby Vision, colour/mastering-display/CLL from stream side data for HDR10).
- Packets wrapped as compressed `CMSampleBuffer` (no copy where possible: `CMBlockBuffer` with custom deallocator owning the AVPacket).
- `AVSampleBufferDisplayLayer` decodes via VideoToolbox internally (same decoder AVPlayer uses → same quality), EDR on HDR displays.
- Backpressure: `requestMediaDataWhenReady` + bounded queue (~2 s video ahead in memory, demux keeps ~10 s of packets).

### 3.4 Audio path
- AAC, AC-3, E-AC-3 (incl. JOC/Atmos), ALAC, FLAC(*), Opus(*): compressed `CMSampleBuffer` → `AVSampleBufferAudioRenderer` = original bitstream. (*) verify in spike.
- TrueHD, DTS, DTS-HD MA, MP2, Vorbis, PCM variants: libavcodec decode → float PCM with correct channel layout → renderer. Lossless; channel count preserved.
- Volume/mute on the renderer. Speed via synchronizer rate + renderer `audioTimePitchAlgorithm`.

### 3.5 Clock, seek, tracks
- `AVSampleBufferRenderSynchronizer` owns time. Play/pause = `setRate`. Seek = stop feeders → `flush` both renderers → `lav_seek` (backward to keyframe) → feed from keyframe, drop video samples before target (mark `DoNotDisplay`), drop/trim audio before target → `setRate(r, time: target)`.
- Audio track switch: flush audio renderer only, seek audio stream reader to current time, resume. Video untouched.
- End of stream: real EOF only (complete file) → existing EOS / next-episode logic.

### 3.6 Subtitles
- Text streams (SRT/ASS/WebVTT/mov_text) read by the same demuxer (no second ffmpeg process) → existing `NativeSubtitleOverlay` cue store (sidecar renderer already draws cues itself). ASS styling as today (markup stripping).
- Bitmap (PGS/VobSub): later phase via libavcodec subtitle decode → existing PGS overlay.

## 4. Integration strategy (the main risk is here, not in the engine)

`PlayerViewController.swift` is 18k lines with **164** direct `player.` uses and **104** `mpvBackendActive` branches. Adding a third engine as more `if` branches would multiply bugs.

**Step 0 — extract a playback interface first, no behaviour change.**
- Define `PlaybackSession` protocol: `load(url, startSec)`, `play/pause`, `seek(sec, precise) async`, `currentTimeSec`, `durationSec`, `availableRanges`, `rate`, `volume/muted`, `audioTracks/subtitleTracks`, `selectAudio/selectSubtitle`, event stream (`ready`, `stalled`, `waitingForDownload`, `ended`, `failed`, `videoSize`, `codecInfo`).
- Implement `AVPlayerSession` wrapping today's AVPlayer code; move call sites over **one feature at a time** (resume, timeline, seek, volume, tracks, EOS, debug panel, wake lock, render monitor). Each move ships green.
- mpv branches move behind the same protocol later (or are retired).
- Only then add `NativeDemuxSession`.

## 5. Feature parity checklist (from code inventory)

| Feature | Today | Native engine |
|---|---|---|
| Resume / PlaybackResume | AVPlayer time | session time (absolute, no offsets) |
| Seek bar, available range, arrow seeks | AVPlayer + HLS/window logic | session + ByteSource ranges |
| Audio track menu | AVMediaSelection / remux first-audio only | all tracks, instant switch |
| Subtitles (embedded, sidecar, OpenSubtitles) | legible output + sidecar overlay | cue store from demuxer + sidecar |
| Volume / mute / speed | AVPlayer | renderer + synchronizer |
| EQ | mpv only | **Not offered** (decided 2026-12-10): EQ controls disabled, as they already are on AVPlayer |
| Debug panel (Cmd+Shift+D), codec fourcc, video size | AVPlayer item | format descriptions |
| Render monitor / freeze watchdog | AVPlayerItemVideoOutput (disabled) | layer `status`/`error`, enqueue stats |
| Wake lock, EOS, next episode, recents | AVPlayer notifications | session events |
| HDR / EDR | AVPlayerLayer | display layer + format extensions |

## 6. Phases and exit criteria

**P0 — Spike (1–2 days), standalone executable, no app changes.** Go/no-go on:
1. HEVC 10-bit HDR10 (S03E01 2160p), H.264 (S03E04) and **Dolby Vision profile 8.1** (Arcane S02E01, fixture below) display correctly on `AVSampleBufferDisplayLayer` with EDR. DV must render as DV on a DV-capable display and fall back to its HDR10 base otherwise; compare against the same frame through the remux + AVPlayer path.
2. MKV packets have PTS only (no DTS) and B-frames: confirm the display layer accepts decode-order samples with PTS-only timing (or compute DTS).
3. E-AC-3 Atmos plays through `AVSampleBufferAudioRenderer`; spatial audio on AirPods; repeated flush/seek 200× without the `ACDDPAtmosDecoder` crash seen in the HLS path.
4. Open-to-first-frame ≤ 0.5 s at 1:30:00 in the largest MKV available; seek ≤ 0.2 s.
5. A/V sync: measured drift over a 60 min unattended run < 20 ms.
If 1–3 fail → fall back to option A (on-demand HLS segments) and re-plan.

**P1 — Interface extraction (Step 0).** `AVPlayerSession` + protocol; all 164 call sites routed; existing test suite + media-check matrix unchanged.

**P2 — Engine core in app behind `LAUGH_NATIVE_ENGINE=1`.** Complete MKV/WebM; H.264/HEVC/AV1(HW); AAC/AC-3/E-AC-3; text subs; seek; tracks. Parity checklist green for these.

**P3 — Downloading files.** ByteSource gate, edge wait/resume, available ranges. Retire progressive HLS stream, seek windows, tip packages (one release behind a fallback switch).

**P4 — Decode fallbacks.** TrueHD/DTS → PCM, MPEG-2/MPEG-4/VP9 software decode where VT can't, PGS/VobSub bitmaps, AVI/MPG via the same demuxer (fixes the 3 failures in the 2026-12-09 matrix).

**P5 — Default on (direct builds).** Remux route kept only as fallback for one release; then removed. Update ADR 0003 → superseded, SUPPORT.md, CONTEXT.md glossary.

## 7. Risks and mitigations

| Risk | Mitigation |
|---|---|
| A/V sync owned by us | Single synchronizer clock; drift test in P0 and in CI harness |
| PTS-only MKV timestamps / B-frames | P0 item 2; reorder buffer if needed |
| Dolby Vision / HDR metadata wrong → washed-out picture | Build format description from side data; compare screenshots vs AVPlayer remux on same frame |
| Atmos decoder crash (seen 2026-12-09) | P0 stress test; never construct two audio renderers concurrently; flush instead of recreate |
| libav ABI mismatch with bundled dylibs | Pinned headers + runtime version check → fallback route |
| Memory blow-up on 100 GB / high bitrate | Byte- and duration-bounded queues; no whole-file buffers |
| Thread-safety / Swift 6 concurrency crashes | Engine on its own serial queues; UI only via events on MainActor; no `assumeIsolated` from timers |
| Files without Cues (seek) | libavformat falls back to scan; measure; build index lazily in background |
| Regressions in an 18k-line controller | P1 interface extraction before any engine wiring |
| GPL/LGPL of bundled libs | Direct build only (already ships GPL ffmpeg); no App Store change |

## 8. Verification

- Unit: format-description builder (avcC/hvcC/dvcC/HDR side data), timestamp mapping, seek target trimming, ByteSource gate (sparse-file fixtures already exist).
- Integration: `.build/media-check/run-matrix.py` extended with engine assertions (first-frame ms, seek ms, audio codec passthrough, subtitle first cue).
- Soak: 3 h film unattended, drift log every 60 s.
- Per ADR 0001: one **PlaybackVerificationRecord** per newly claimed profile.

## 9. Decisions (2026-12-10)

1. **EQ:** dropped for the native engine. Original bitstream always wins.
2. **Dolby Vision fixture:** `~/Downloads/Arcane.S02.NF.DV.HDR.WEB-DL.1080p.by.AKTEP/Arcane.S02E01…mkv` — HEVC Main10, DV profile 8 level 3, BL+RPU, compatibility id 1 (HDR10 base); 6 audio tracks (eng E-AC-3 Atmos is stream #6, not first); 5 SRT tracks. Also the multi-audio fixture: the native engine must open with the preferred-language track (eng), which today's first-audio remux cannot.
3. **HLS stream work (uncommitted):** default — keep as the downloading-file path until P3, then delete.
4. **Targets:** default — §2 numbers (open ≤ 0.5 s, seek ≤ 0.2 s, drift < 20 ms / 3 h) unless revised.

## 10. P0 fixtures

| Profile | File |
|---|---|
| DV 8.1 + Atmos + multi-audio | Arcane S02E01 (Downloads) |
| HEVC HDR10 2160p + E-AC-3 Atmos | Rings of Power S03E01 2160p |
| H.264 + E-AC-3 + 38 SRT | Rings of Power S03E04 1080p |
| HEVC 10-bit + AAC 5.1 (largest) | Baraka 4.84 GB |
| Downloading (sparse) | `.build/media-check/partial/*` |
