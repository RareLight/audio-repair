# Live preview implementation checklist

**Status — implemented.** The worker and Swift core suites cover cache reuse and render equivalence. The macOS UI test bundle builds. The UI test runner still requires system authentication before it can verify the interactive workflows.

**Acceptance criterion.** Starting with **Render Preview**, the user can edit an active passage and hear the latest settings without pressing Render again. The selected waveform or spectrogram describes the take being heard. Reaching a recipe through edits produces the same samples, timing, loudness measurements, stage results, and plot as a fresh render of that recipe. Instrumentation demonstrates which operations were reused.

## 1. Establish the render dependencies

- [x] Keep the current whole-recipe cache hit as the first fast path after source validation. On a miss, resolve the requested outputs back to their inputs. Stop at each compatible cached output, run the missing operations, and share an operation when multiple outputs need it.
- [x] Use the current processing order and common DSP functions for fresh previews, incremental previews, and exports. The preview path uses cached inputs and outputs. Keep whole-show analysis and publication on the full recording.
- [x] Separate audio identity from recipe and stage-report identity. A bypass or an analysis that finds no correction can reuse its input audio and artwork while still producing an accurate report for the chosen settings.
- [x] Capture an uncached reference render and per-stage execution counts for representative edits before changing DSP boundaries. Use the existing native-worker fixtures for samples, timing and stage results. [Native pipeline](../macOS/Sources/AudioRepairCore/Engine/NativeDSP.swift) · [Worker integration tests](../tests/test_native_worker.py)

| Change | Required behavior on an active preview |
| --- | --- |
| Balance on/off, strength, center reference | Measure the dry passage and reference independently. Reuse unchanged measurements, derive the strength-dependent curve, and apply it to the current mix if needed. Reevaluate enabled EQ when its input changes. Ignore the reference and stored Balance strength while Balance is off. |
| Auto EQ on/off or strength | Start with the pre-EQ mix. Reuse spectral evidence for the same input and kept range. Reevaluate band selection and gains at the requested strength. Run de-essing for the resulting audio and strength, including when EQ selects zero bands. Bypass both when Auto EQ is off. |
| Stem gains, adding another stem, Reset Gains | Separate the dry input. For interactive previews, retain the four estimated stems when storage permits. Recombine the requested gain deltas with the current dry or restored base, preserving the existing window blend and resampling order. If a needed stem is absent, perform separation. Reapply enabled downstream processing. |
| Restore on/off | Select the appropriate base and processing rate. Restore uses 44.1 kHz and bypass uses the track rate. Reuse dry measurements and stems only when the decode and model inputs still match. |
| First nonzero stem gain or last gain reset | Resolve the processing window again. The current worker requests twelve seconds of context for active stems and one second otherwise. Recheck **every** consumer of the changed dry window, including Restore and Balance analysis. |
| All repairs off | In an active preview, use the compatible dry take as the candidate, with an all-off stage report. Generate the dry take if necessary. Support this during settings comparison as well. Preserve the existing export eligibility rule. |
| Recording, track, passage start or duration | Resolve the source identity, stream, origin, exact processing frames, edge-clipped context and kept frames. A matching prior passage can hit the cache. Otherwise start at the earliest compatible input. Seeking inside the preview only moves playback. |
| Comparison listening rate | Keep compatible processing-rate results. Rebuild the audition-rate take, peak/loudness metadata, alignment check and requested plot where the listening grid changes. |
| Plot mode, listening side, zoom, loop or level matching | A mode or side change can request artwork for an existing take. Zoom uses existing artwork. Loop, level matching and preview scrubbing update the transport. |
| Delivery, output path, attenuation policy, queue inclusion, defaults or saving a passage | Leave the active audio and artwork available. Selecting a saved passage uses the passage-change rule. |

## 2. Define checkpoint contents and lifetime

- [x] Keep decoded stereo PCM with its processing rate, actual first frame, frame count, source origin and kept range. A wider dry decode may serve a narrower window only after sample-equivalence checks cover seek, resampling and file boundaries. Until then, require an exact window. Preserve filter history, FFT framing, and model window origins when reusing processed audio.
- [x] Retain the high-cost reusable products first: Restore output, Demucs estimates, Balance window measurements, EQ spectral measurements, and the inputs needed to bypass or rerun Balance and EQ. Keep final Original and Preview takes with their verified grids, peaks and loudness. Link reused audio into each trial and retain each trial's stage report.
- [x] Key each product by its actual input identities and effective parameters. Normalize default strengths, disabled stages and neutral gains. Include the relevant decode, DSP, model/helper and visualization versions, including changes to the resolved model workspace or assets. Validate source identity even on a finished-trial hit. A changed source must pass the existing import/inspection checks.
- [x] Extend the app/worker preview contract so reusable products survive an individual worker request. Keep its existing request ID, terminal result and cancellation semantics. Publish an entry only after writing and validating its files and metadata. On a missing, truncated or incompatible entry, discard it and rebuild from the nearest valid input. When none survives, launch a fresh passage render.
- [x] Use an app-owned session cache with a measured byte budget. Count PCM, stems, audition files and decoded images. Pin entries used by playback, workers, artwork and comparison. Evict unpinned checkpoints by recency and keep finished trials and plots under separate limits. Under low space, drop optional retention and allow a one-shot render when scratch space permits. Release abandoned scratch and session files on cancellation, failure and shutdown, with safe cleanup after an interrupted app session. [Preview and scratch handling](../macOS/Sources/AudioRepairCore/Engine/NativeWorker.swift) · [Worker contract](../macOS/Sources/AudioRepairCore/WorkerProtocol.swift) · [Audition encoding](../macOS/Sources/AudioRepairCore/Engine/NativePCM.swift)

## 3. Schedule edits and preserve audition state

- [x] Make **Render Preview** activate automatic updates for the selected recording, including its first in-flight render. Track the active session independently of plot visibility or possession of a finished take. Route recipe, effective reference, track and passage changes through one request path. End the session on switching recordings, entering Finished playback, or quitting.
- [x] Apply toggles promptly. During a slider drag, coalesce distinct stepped values after a short pause and issue the final value immediately on release. Support keyboard and accessibility adjustments. Keep transient slider values separate from saved queue settings and deduplicate the final request when it matches one already running.
- [x] Maintain one latest desired result. Share compatible in-flight work by its input key. For example, moving the EQ slider during Restore should let that Restore finish once and continue with the newest EQ value. Put a scheduling boundary around expensive operations so obsolete downstream work can stop. Guard worker progress, early Original events, final results, artwork and player-load callbacks against superseded requests.
- [x] Preserve export scheduling, frozen queue items, and memory/disk pressure handling. Base the conflict decision on work still needed where practical. Keep only the newest pending edit while waiting for resources. An explicit **Cancel Preview** stops pending and running work for that edit and suppresses automatic retry until another edit or explicit render.
- [x] Keep the previous matching audio/plot pair available and mark it as updating. On success publish the new take and stage report together. Restore the user's current listening side, play/pause intent, loop, and passage-relative playhead where valid. For a new passage, use its requested position and bounds. Honor transport changes made while a render was running.
- [x] Freeze A's recipe in **Compare Settings**. Edits to B refresh B and leave the queue untouched until **Use B Settings**. Enable Apply only for the latest ready B. If the passage changes, render A and B on that passage and verify alignment before enabling switching. Cancel Comparison returns to A. Preserve the ordinary Original/Preview and Original/Finished playback paths. [Preview scheduling and comparison](../macOS/App/RepairModel.swift) · [Strength control](../macOS/App/RepairStrengthSlider.swift) · [Stem controls](../macOS/App/StemGainControls.swift)

## 4. Connect artwork and progress

- [x] Identify a plot by the verified audition audio and visualization mode/version. Retain Original or A artwork across candidate edits when its samples and grid match. Generate the selected side and visible mode first. Defer the other side or mode during active edits and under resource pressure. The plain scrubber requires audio only.
- [x] Once new audio is playable, allow playback immediately. If its plot is pending, present the plain scrubber or a plotting placeholder. Preserve zoom on a compatible passage. Mode/side changes during generation must redirect visible work to the newly selected plot.
- [x] Drive the existing preview generation indicator from the current request through audio preparation and visible artwork. Show the current operation or resource wait. Use determinate progress when measurable and phase text otherwise. A full hit should display immediately. Hidden plot prefetch must never hold the indicator open. Handle switching to the plain scrubber mid-render.
- [x] Keep the last successful pair on audio failure, identify the pending settings as unapplied, and expose a retry. On artwork failure, keep the current audio playable and retry just the plot. A superseded request must never clear a newer status or display an old error. [Player and progress UI](../macOS/App/PassagePlayer.swift) · [Artwork scheduling](../macOS/App/TimelineArtwork.swift) · [Plot worker](../macOS/Sources/AudioRepairCore/Engine/AudioVisualization.swift)

## 5. Verify correctness, avoided work and responsiveness

- [x] Compare cold and warm worker renders for EQ, Balance, gain-only Stem Balance edits, a Restore checkpoint reused by EQ, a dry bypass, and a change of listening rate. Verify starts, rates, frame counts, stage reports, loudness, peak and samples. The cold/warm DSP tests compare samples exactly, and the real-model tests use the existing 2e-6 sample tolerance.
- [x] Assert stage progress events for work performed and skipped. Cover exact prior recipes, changed references, rate and context changes, checkpoint corruption, live checkpoint eviction protection, and a superseded Demucs request that publishes its separation for the next request. Compare waveform and spectrogram output after rebuilding a damaged checkpoint.
- [x] Extend the macOS workflow tests to cover all three displays, a playing and paused audition, dry bypass, and automatic comparison updates. Build the test bundles.
- [ ] Run the macOS UI workflows after system authentication and verify real playback continuity, rapid slider edits, progress during recovery, and plot-only retry. Exercise resource deferral during export and low-disk recovery on the app.
- [x] Record synthetic 10- and 120-second preview timings, including time through a spectrogram and retained checkpoint bytes.

### Local measurements

These single runs used the Release worker and synthetic stereo recordings. Audio time includes launching the worker. The combined time includes a fresh spectrogram worker for each result. The app can reuse both the finished take and its plot when it returns to a cached recipe. The table does not include drag debounce or player loading.

| Passage and edit | Audio | Audio and fresh spectrogram | Retained checkpoints |
| --- | ---: | ---: | ---: |
| 10 seconds, cold Balance and Auto EQ | 0.51 s | 1.31 s | 21 MiB |
| 10 seconds, Auto EQ strength | 0.25 s | 1.05 s | 29 MiB |
| 10 seconds, Balance strength | 0.27 s | 1.06 s | 41 MiB |
| 120 seconds, cold Balance and Auto EQ | 1.47 s | 2.24 s | 223 MiB |
| 120 seconds, Auto EQ strength | 0.79 s | 1.56 s | 311 MiB |
| 120 seconds, Balance strength | 0.87 s | 1.64 s | 444 MiB |
| 10 seconds, cold Stem Balance | 1.01 s | 1.67 s | 36 MiB |
| 10 seconds, stem-gain edit | 0.24 s | 0.91 s | 44 MiB |

Returning to a previous recipe took 0.07 seconds of worker time in each run and performed no repair stages. The current defaults use a 180 ms pause during slider drags, 768 MiB for worker checkpoints, and 96 MiB for decoded artwork. The app retains up to three finished trials separately.
