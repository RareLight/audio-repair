# M2 Max parallel processing benchmarks

The app now renders the selected visualization for both A/B takes with up to two workers. It keeps progress by take and mode, then prefetches the other mode. Export, audio preview rendering, and memory pressure limit plot work to one worker. A change of passage cancels work for discarded takes.

## Measured changes

Medians from alternating or counterbalanced Release-worker trials on the 32 GiB M2 Max. Each experimental arm in this section used a temporary copy of the worker. Full export timings include verification and publication. Preview latency is measured to the worker event. The mixed-load listening measurement ends when a seek block is prepared, before the audio device plays it.

[Individual benchmark trials](benchmarks/m2-max-parallel-processing-2026-12-05.json)

| Experiment | Baseline | Candidate | Result |
| --- | ---: | ---: | --- |
| Both spectrogram takes, 30-second passage | 1.490 s | 0.768 s | Two plot workers. First plot took 0.745 s serial and 0.768 s in parallel. Four runs per arm. |
| First spectrogram, same passage | 0.762 s | 0.469 / 0.384 / 0.341 s | One, two, and four CPU lanes in the staged PCM prototype. Three runs per arm. |
| Batched stereo FFT, same passage | 0.469 / 0.384 / 0.341 s | 0.442 / 0.368 / 0.331 s | Batched vDSP vs. scalar-call FFT, at the same respective lane counts. All plot variants produced identical PNGs. |
| Preview audio ready, 30 seconds | 0.802 s | 0.708 s | Overlap Original preparation with conventional repair. Original stayed at 0.201 s. Four runs per arm. |
| Balance analysis, six-minute active fixture | 2.313 s | 1.170 / 0.600 s | Two / four CPU lanes. Whole FLAC export fell from 6.872 s to 5.720 / 5.123 s. |
| De-essing, same fixture | 2.830 s | 1.462 / 0.815 s | Two / four CPU lanes. Whole FLAC export fell from 6.872 s to 5.496 / 4.851 s. |
| Apollo, 120-second export with Balance enabled | 31.384 s | 31.007 s | Overlap CPU synthesis of one chunk with preparation and inference of the next. One prediction in flight. Worker footprint stayed near 6.46 GiB. |
| Balance analysis overlapping Apollo, same export | 31.384 s | 32.017 s | The overlapped analysis was small and the total run was slower. |
| Demucs, 500-second single-stem export | 14.345 s | 13.665 s | Helper prefetch 1 and two write workers under a 256 MiB I/O budget. GPU concurrency and child footprint were outside this measurement. |
| Collect final PCM peak during writes, six-minute fixture | 6.872 s | 7.306 s | Removed a 51 ms reread. The prototype gathered statistics in every intermediate writer and increased total time. |
| Overlap staged file digest and decoded PCM verification, four-minute MKV | 4.351 s | 4.328 s | The verification phase fell from 1.901 s to 1.821 s. The overall change is too small to justify adopting this variant. |

Each export arm had two runs unless noted. The active fixture measured a 2.60 dB Balance correction and 36 de-essing events. The separate Balance and de-esser prototypes preserved the encoded output and stage reports within this fixture. Auto EQ analysis itself took about 40 ms. Apollo, Demucs, and preview prototypes preserved output hashes on their fixtures. MKV comparisons used decoded PCM hashes and stage reports because container bytes can vary.

## Shared-resource probes

During a 30-second Apollo export, a simultaneous seek-block request took 0.208 s with one plot worker and 0.225 s with two. Export took 8.425 s and 8.544 s, respectively. Each condition had two runs. The test exercised native worker contention. GUI playback and device continuity remain unmeasured.

The CPU-only export pair used two distinct six-minute WAV inputs generated from the same repeating source and separate publication directories on local storage. Both exports completed in 13.859 s serial and 6.972 s concurrent, with two runs per condition and identical FLAC hashes. This probe did not include playback or an internally parallel DSP worker. Concurrent ML exports, stage-specific GPU admission, Metal FFT, and parallel verification across copied video streams remain unqualified.

## Production Balance and de-essing

Balance measurement and de-essing now use up to four CPU workers in the Swift worker. Each lane has private FFT scratch. Balance calibration still consumes windows in timeline order. De-essing writes bounded batches in timeline order and carries detector state across block seams when counting events.

Both columns below use Xcode Release builds and show the median of four counterbalanced FLAC exports per worker. Times include decode, analysis, processing, encode, verification, and publication. Peak RSS covers the Swift worker process.

| Six-minute input | Serial worker | Updated worker | Wall time saved | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Synthetic fixture with channel drift and sibilance | 8.301 s | 3.594 s | 57% | 22.0 → 44.0 MiB |
| Live recording excerpt starting at 45:00 | 8.187 s | 3.468 s | 58% | 22.2 → 44.1 MiB |

Both workers produced byte-identical FLACs and identical processing reports. The synthetic fixture applied 2.60 dB of peak Balance correction and counted 36 de-essing events. Balance analysis left the live excerpt unchanged and the de-esser counted 23 events.

## Four-worker spectrogram follow-up

These Release-worker experiments used the original and processed takes from 30- and 120-second excerpts at 45:00 in the supplied recording. Each arm had four counterbalanced runs. The A/B runs launched two plot processes together and timed completion of both. The CPU worker count is per spectrogram. The existing renderer and all staged PCM prototypes produced byte-identical PNGs for each take.

| Workload | Existing renderer | Staged PCM, one CPU worker | Two CPU workers | Four CPU workers |
| --- | ---: | ---: | ---: | ---: |
| 30-second excerpt, one take | 0.803 s | 0.473 s | 0.396 s | 0.352 s |
| 120-second excerpt, one take | 0.807 s | 0.480 s | 0.395 s | 0.357 s |
| 30-second excerpt, both takes | 0.798 s | — | 0.395 s | 0.360 s |
| 120-second excerpt, both takes | 0.799 s | — | 0.411 s | 0.370 s |

For one take, four workers cut FFT and spectral power time from 84 ms to 44–45 ms. Rasterization and PNG encoding still took 245–257 ms. Both excerpts used the same number of image columns, and both were long enough to take two FFT windows per column. Increasing from two to four workers saved 35–44 ms across the single-take and A/B trials. Four-worker staged runs used 125–128 MiB peak RSS per plot process, versus 77–78 MiB for the existing renderer.

The staged renderer remains experimental. If adopting it, start with two analysis workers per plot, retain the app's existing limit on simultaneous takes, and recheck playback and export contention.

## Spectrogram image generation

The profiling run used the same 30- and 120-second excerpts. Unmodified Xcode Debug and Release workers established current latency. Temporary instrumented builds timed the input and analysis, bitmap population, ImageIO encoding and writing, and eager ImageIO decode. Decode used the same ImageIO calls as the app and ran separately from the worker. Each spectrogram had 12,288 × 464 pixels and retained the full-resolution image for zoom.

### Original renderer

Xcode's Run action builds Debug with Swift optimization disabled. The same 30-second take reached the worker result in 18.06 s in Debug and 0.80 s in Release, using medians of four runs. Both builds produced identical PNGs.

| Phase, 30-second take | Debug | Release |
| --- | ---: | ---: |
| Input and spectral analysis | 17.12 s | 0.529 s |
| Rasterization | 1.075 s | 0.046 s |
| ImageIO PNG encoding and writing | 0.200 s | 0.201 s |
| Eager ImageIO decode | 0.060 s | 0.060 s |

Additional timings separated approximately 12.5 s of Debug FFT preparation and power extraction from 4.8 s of frequency-row mapping. Accelerate already executed the FFT itself. The surrounding Swift loops copied channel samples, applied the taper, unpacked the FFT bins, and mapped the powers into display rows.

A tiled bitmap write produced identical images and left Release raster time at about 45 ms. An uncompressed TIFF experiment reduced encoding and eager decode together by about 240 ms. It produced the same decoded pixels and used 22.8 MB per temporary image, up from 6.7–8.1 MB for PNG. The renderer uses PNG.

The app can begin the plot only when the preview take is available. It also reduces artwork concurrency to one during an export, preview processing, or elevated memory pressure. The worker timings begin with a prepared take and exclude both the wait for preview audio and SwiftUI canvas drawing.

### Updated renderer

Accelerate now converts and tapers the stereo samples in vectors before the existing FFT. The renderer maps frequency rows and rasterizes with scoped buffers, avoiding repeated Swift array access in the inner loops. The normal Xcode Debug configuration still uses `-Onone`.

| Workload | Updated Debug | Updated Release |
| --- | ---: | ---: |
| 30-second take, worker result | 0.901 s | 0.420 s |
| 120-second take, worker result | 0.913 s | 0.419 s |
| Both 30-second A/B images ready, parallel | 1.035 s | 0.551 s |
| Both 30-second A/B images ready, one slot | 1.966 s | 0.986 s |

Worker medians use four runs per arm. The A/B medians use three headless runs of the app's scheduler and include eager decode. They start with prepared takes and end when both images are available to the view. All matched PNGs remained byte-identical across the renderer change. Updated Debug spends about 0.50 s on input and analysis and 0.39 s generating and writing the PNG. Updated Release spends about 0.15 s and 0.26 s, respectively.

## Remaining candidates

1. Consider overlapping Original preparation with preview audio repair. Recheck on short, interactive ML previews and during playback.
2. Keep the Apollo pipeline, Demucs prefetch, peak-scan fusion, and MKV verification changes behind further evidence. Compare queue-level CPU parallelism against a single internally parallel export before changing batch admission.
