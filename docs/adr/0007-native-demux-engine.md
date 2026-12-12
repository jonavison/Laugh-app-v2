# ADR 0007: NativeDemuxEngine (libavformat demux + Apple sample-buffer renderers)

## Status

Proposed (2026-12-10). Pending P0 spike — see `docs/plans/native-playback-engine.md`.

## Context

ADR 0003 chose **CompatibilityRemux** + AVPlayer and accepted that "first-open remux costs disk and time on large rips". Measured: 4.3 GB MKV → 6.3 s to first frame; a 100 GB source would need ~90 s and 100 GB of temporary disk. Downloading files need a separate progressive-HLS pipeline that cannot safely carry original E-AC-3 Atmos.

ADR 0003 rejected direct VideoToolbox because it "does not add demux". That objection does not apply when demux comes from libavformat (already bundled on direct builds) and decode/presentation stays with Apple (`AVSampleBufferDisplayLayer`, `AVSampleBufferAudioRenderer`, `AVSampleBufferRenderSynchronizer`).

## Decision (proposed)

1. Direct builds play Matroska/WebM (later AVI/MPG/TS) through **NativeDemuxEngine**: libavformat demux via a `dlopen` C shim (`LibavEmbed`, pinned headers, runtime version check), compressed samples to Apple renderers.
2. Original audio bitstream is passed through when Apple can decode it (AAC, AC-3, E-AC-3 incl. Atmos); otherwise decoded to lossless PCM. No lossy re-encode.
3. One code path for complete and downloading files (byte gate on reads).
4. **CompatibilityRemux** and the progressive HLS stream remain as fallback for one release after P5, then are removed.
5. App Store builds unchanged (ADR 0002).

## Consequences

- Instant open/seek independent of file size; no temporary media files.
- LaughPlayer owns A/V sync, buffering and seeking — covered by spike gates and soak tests.
- Requires extracting a `PlaybackSession` interface from `PlayerViewController` before wiring.

## Alternatives considered

- **On-demand HLS segments for AVPlayer:** keeps AVPlayer, but adds a segment server and keeps the Atmos-through-HLS risk. Fallback if the spike fails.
- **libmpv OpenGL render:** fastest to build, but deprecated OpenGL, weaker HDR, no Atmos spatial; previously presented black video here (ADR 0003).
