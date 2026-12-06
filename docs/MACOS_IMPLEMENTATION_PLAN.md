# Audio Repair for macOS — implementation plan

**Status** · The workspace-backed SwiftUI app, worker protocol and standalone Balance workflow are available for development testing. Packaged release, hardware and listening acceptance remain open. The [native engine migration plan](MACOS_NATIVE_ENGINE_PLAN.md) covers the next change to the processing backend.

Ship a local Apple Silicon app that takes one whole stereo show per job. Listen to the original, audition a repair on a short passage, process included shows, and compare the actual delivered audio with the source anywhere in the show. A saved passage never changes an export’s bounds. Apply the same workflow to audio and video inputs. Preserve compatible video and companion streams when delivering MKV. [Product design and wireframe](MACOS_APP_DESIGN.md) · [M2 Max validation and measurement methods](M2_MAX_VALIDATION.md)

## Defaults supported by the M2 Max runs

| Part of the app | Starting decision and evidence |
| --- | --- |
| Restore | Keep the validated Python/MPS schedule initially. A two-hour 44.1 kHz stereo full export completed in 57 min 40 s at 13.25 GiB sampled peak worker footprint. A 30 s trial completed in roughly 15 s. Python/Torch imports took 0.71 s in the instrumented process and model setup about a quarter second, making exact preview reuse the first optimization. |
| Concurrent work | Serial full exports plus an independent, on-demand preview. Across two short paired trials, mean export time rose 30.4% and mean preview time rose 98.2% against the isolated runs. The highest sampled worker-pair footprint was 13.85 GiB in those trials. During the two-hour export, the pair reached 19.60 GiB and the supervisor stopped the preview on sustained system memory warning. Calibrate the admission budget with the packaged app. |
| Standalone balance | Reuse the existing DSP at source rate. Detection and gain rendering together took 53.86 s for two hours at 48 kHz. Keep separate end-to-end export measurements. |
| Long-show storage | Qualify RF64 inside the worker. Native source-rate stereo at 96 kHz produced a readable 5.15 GiB intermediate for two hours. The current classic WAV guard rejected it. |
| Finished A/B | Start with FFmpeg bounded decode into one native transport. For the two-hour test files, both sides supplied their first 4,096 frames in 75–117 ms from seek on cached internal-SSD media. Measure time to first audible output and uninterrupted switching with the packaged player. |

[Hardware results, trial conditions and limits](M2_MAX_VALIDATION.md)

## Delivery sequence

Each numbered step produces a reviewable increment. Steps 1–7 produce one working show from import through finished A/B. Steps 8–11 establish the batch workflow and release evidence. Later engine migrations have their own decision gates.

**Dependencies.** Agree on the recipe and worker messages in steps 2 and 4 first. The Swift window and player can then proceed against recorded worker responses while whole-show storage is qualified. Integrate both paths in step 7. Start packaging experiments early enough to test file access and GPU availability from a signed bundle. The packaged release depends on completion of the storage, recovery and hardware gates.

**Test ownership.** Run `.venv/bin/python -m unittest discover -s tests -v` for planner, worker and media changes. Use Swift Testing for parameterized recipe, queue, cache and timing policy, independent temporary folders and event-stream tests. Use XCUITest for window, focus, keyboard and relaunch behavior. Exercise the real installed worker for media certification and real hardware for audible output and device switching.

### 1. Establish repeatable media and correctness baselines

Record the source revision, Python environment, FFmpeg build, pinned model revision/digest and M2 Max configuration with each benchmark. Run the existing Python regression suite. Preserve fixtures for aligned and offset audio, AAC padding, alternate stereo mixes, timed metadata, headroom, collision numbering and refusal to publish an unverifiable remux. Add a known stereo shift, a stable stereo control and identifiable impulses near the beginning, middle and end of a long fixture. Keep disposable outputs on the measured volume. Record expected frame counts, rates, channel order and source digests before modifying engine behavior.

**Acceptance.** A fresh checkout can reproduce the reference CLI output and explain any numerical tolerance. Fixtures distinguish the original mix, the repaired mix and unrelated tracks in the same container. [CLI fixtures](../tests/cli) · [Inference fixtures](../tests/test_inference.py)

### 2. Resolve one repair recipe for preview and export

Teach the Python planner to resolve Restore, Auto EQ and Balance independently. Keep the CLI’s current defaults and meaning of existing flags, including Apollo plus Balance for an existing plain `--balance` invocation. Introduce an explicit CLI path for standalone Balance and share its underlying planner with the app. Use source rate whenever Restore is off. Restore runs at 44.1 kHz. Measure stereo balance on the source, apply its curve after any restoration, then run any EQ and de-essing. Reuse the existing detector and optional centered reference. Derive suffixes, scratch, timings and model requirements from the resolved stages. Record stage outcomes and applicable reasons. Keep all-off valid for Original playback.

**Acceptance.** Parameterized tests cover all eight toggle combinations. Standalone Balance previews and full audio/video exports work offline without weights, retain the source rate and frame count, and distinguish an applied trim, an unchanged passage and an unavailable detector. Test sources at 48 and 96 kHz, a reference outside the preview, and a stable control. Short fixtures qualify the recipe here. Step 3 qualifies whole-show delivery at 96 kHz. [Planner](../audio_repair/planner.py) · [Stage execution](../audio_repair/execution.py) · [Balance detector](../audio_repair/balance.py)

### 3. Make the storage path safe for whole shows

Inventory every classic WAV limit in decode, trim, balance, de-essing, repair output, verification and final encoding. Use the measured storage experiment to select a large-file intermediate. Carry explicit format, rate, channels and 64-bit frame counts through every participating reader and writer. Preserve ordinary WAV compatibility for short jobs. Decide the final float WAV variant for oversized delivery explicitly and verify that intended consumers can read it. Keep 24-bit FLAC and the verified MKV path as the standard deliveries. Preflight the destination volume’s free space and no-overwrite operation, then recheck at publish. Account for simultaneous temporary files and a partly written final encode.

For Apollo, profile complete-file host allocations and decouple blockwise I/O from its model context. If streaming is required for the supported show envelope, preserve the exact chunk starts, real surrounding samples, final-chunk origin, overlap weights, channel order and frame count. Finalize each region only after all overlapping contributions have arrived. Preserve global peak checks before integer encoding and whole-show adaptive analysis. Never reset a detector at a song marker.

**Acceptance.** On the M2 Max, export one continuous two-hour, 96 kHz stereo show with Balance alone to 24-bit FLAC. Use an input that exercises the full decoder and contains a known balance shift so the gain renderer writes its output. Run decode, detection, gain rendering, encoding, publication and full readback through the normal export entry point. Verify the above-4-GiB float intermediates, all 691,200,000 stereo frames at source rate, the correction in the shifted passage, unity gain on the stable control, and an intact source. Record end-to-end time and peak scratch. The existing 48 kHz DSP and separate 96 kHz RF64 encoding trials are the baselines for this test.

For other supported large-file routes, exercise each participating stage and final verification with an actual above-4-GiB intermediate. Check samples around multiple internal boundaries and the final frame. Simulate a full disk and interruption before publication. An hours-long real-checkpoint run on the target Mac is required to qualify Restore at that length. [Current limits](AUDIO_REPAIR.md#formats-timing-and-limits) · [Chunk schedule](../inference.py)

### 4. Give the local worker a typed boundary

Define four operations for inspection, preview rendering, listening-range decode and export. Use versioned JSON requests and bounded newline-delimited events, each carrying a request ID. Separate diagnostic stderr. Report one terminal outcome, resolved stream IDs, rational source time, actual frame bounds, and per-stage findings. Inspection returns stream and chapter inventory even when the delivery plan fails. A preview can emit source-ready before the repaired artifact. An export returns verified publication evidence and the final stream mapping. Keep human CLI output independent of the protocol.

Define passage time zero as the first presented audio sample of the selected source stream. Express saved cues and balance references as rational offsets from that origin. Map chapter times, source and delivery timestamps, and integer frame bounds at each rate to the same timeline, accounting for encoder priming, padding and resampling. Translate app requests at the worker boundary to preserve the CLI’s container-relative explicit start convention. Return the actual playable interval and grid for each side. [Current sample timing](../audio_repair/execution.py)

For an excerpt, the app allocates a unique cache location and the worker writes each PCM take to a temporary file there. Close and atomically rename each completed take before sending its ready event with its location, rate, channels and actual bounds. The app then owns its lifetime. Pin it while the player uses it, including across worker exit or cancellation of the other take. Reclaim partial and unclaimed files after their writer exits. For continuous listening, pass bounded blocks with frame positions and read ahead while the consumer has space. Flush obsolete blocks on a seek.

Share pipeline code between export and preview processes. Give each request a private working directory, explicit executable arguments and ownership of spawned FFmpeg processes. Use an owned process group or an equivalent tested cancellation mechanism. Keep the export attempt record available for recovery after worker termination.

**Acceptance.** A scripted client exercises all four operations. Tests cover partial lines, malformed or mismatched versions, truncated output, cancellation during decode/inference/verification and termination of owned descendants. Cancel a render after Original becomes ready and verify that the player can still open and finish that take. Repeat after normal worker exit and under cache eviction. An old ready event or decoded block cannot satisfy a newer request. [Probe and inventory](../audio_repair/media.py) · [VideoCleanup process supervision](../../VideoCleanup/Sources/VideoCleanupCore/SupervisedProcess.swift)

### 5. Build one native window and connect inspection

Create a macOS SwiftUI app target and a small testable Swift package for the job, recipe, listening range, worker client and persistence types. Use Observation for view updates, immutable request snapshots, async worker events and main-actor UI state. Adapt VideoCleanup’s file drop, selection, focus, Finder reveal and queue persistence patterns. Use an Open panel and the existing top-level folder rules. Inspect lazily with bounded work. Show three independent processing toggles and a short delivery summary. Select a sole stereo track automatically and offer a picker only for multiple stereo mixes.

**Acceptance.** Import a folder, open a show, hold another and inspect a blocked delivery using keyboard or mouse. UI tests use an injected deterministic worker. Source playback remains available when only preservation-mode delivery is blocked. [VideoCleanup window](../../VideoCleanup/Sources/VideoCleanup/MainView.swift) · [Design](MACOS_APP_DESIGN.md#the-main-window)

### 6. Build the passage player and on-demand previews

Use one AVAudioEngine clock, synchronized stereo PCM, short switch ramps, bounded decode buffers and a deliberate seek on release or Return. The native offline test confirmed exact alignment of two prepared players at 44.1, 48 and 96 kHz. Keep native Play, Loop, a full-show scrubber and one two-way selector. Use chapters and timestamped saved passages. Implement Original first, then Original/Preview. The initial range is 30 seconds. Start trial inference only when requested. Key the cache by source identity, stream, actual interval, recipe/reference and renderer/checkpoint version. Check cache validity before rendering and pin only material in use. Separate cache eviction from saved passage metadata.

Apply constant level matching over the chosen interval using the established BS.1770 path, with shared headroom and a silent/short fallback. Measure level analysis separately from first decoded audio. Render and seek off the UI thread. Keep transport position through switching. When output devices change, rebuild the playback graph and restore the source-relative position once the route is ready.

**Acceptance.** Listen to the same word or downbeat while switching sides without restart or click. Verify alignment at both ends of the range and at Apollo seams, allow Original while the preview prepares, and discard a stale trial after rapid edits. Measure audible start, seek, switch, cancellation and device changes on the M2 Max. [A/B design](MACOS_APP_DESIGN.md#one-player-for-the-whole-show)

### 7. Finish the single-show workflow with actual output A/B

Connect full export to the existing audio encode, preservation-mode remux and verification logic. Give the worker sole responsibility for publication. Before **each** atomic no-overwrite attempt, durably journal the job and attempt IDs, destination, exact candidate path, publication method, and verified staged file identity and digest. If an automatic name collides, journal the numbered candidate before trying it. An explicit-name collision returns to the user. Retain the journal until the completed receipt is durable.

On relaunch, verify the recorded candidate against that attempt’s staged identity and digest. With the current hard-link publisher, both names can survive a successful commit and must identify the same file if both exist. Also handle a verified final file after scratch cleanup. An exclusive rename, if adopted, instead consumes the staged name at commit. Ambiguous or mismatched evidence leaves the job interrupted for review. [Current publisher](../audio_repair/execution.py) · [VideoCleanup recovery pattern](../../VideoCleanup/Sources/VideoCleanupCore/PublicationRecovery.swift)

In the receipt, save the actual published path, source/output identities, selected and published stream IDs, rate, presented bounds, offsets, attenuation and stage results. Treat verified publication as success even if cancellation races the worker’s final event.

On a completed job, reopen the same player at the saved passage and decode the published audio. Present Original/Finished. Implement seek, loop and continuous play past the previous preview’s bounds. Hold relative A/B gain fixed during continuous play. Use read-ahead peaks from both sides to reduce their common playback gain smoothly before a louder passage. Recalculate the match on a deliberate passage jump. Check identity before accepting relinked media. When one side is missing, offer playback of the available side and a specific Locate action. If timing evidence cannot establish alignment, explain it inline and allow single-side playback with switching disabled.

**Acceptance.** Export a continuous show after auditioning only 30 seconds. Verify the complete output and A/B it near the start, middle and encore, including after relaunch and cache eviction. Include a multi-stream MKV and a case where whole-show processing differs from the excerpt. Exercise two cases explicitly.

- Use offset-start 48 kHz AAC with known timing markers and encoder padding. Export with Restore to a 44.1 kHz FLAC and separately to a preservation-mode MKV. After relaunch, compare the same saved cues near the start, middle and end against independently known marker times within the documented frame and container tolerances. Play across several read-ahead blocks into a louder passage while switching. Check for gaps, clipping and drift in the relative level match.
- Inject cancellation or a crash immediately before and after publication. Force a default-name collision, then kill the worker just after the numbered file is committed and before its final event. Relaunch must recover exactly that delivery once, preserve the file that caused the collision and avoid repeating the export. Also exercise a crash before the numbered commit and a final file with mismatched identity. [Video verification](../audio_repair/video.py)

### 8. Add batches and independent preview scheduling

Persist lightweight queue records and saved passages atomically. Freeze included, eligible jobs at batch start. Run full exports serially. New and held jobs remain editable. Lock edits and removal for jobs in the active snapshot. On Stop Batch, cancel its active export, return unstarted jobs to Ready and keep preview controls independent. Ordinary item failures allow later batch jobs to continue. Recover completed work from receipts and show actionable failures. Queue Again creates another job and preserves both deliveries.

Run at most one requested preview alongside the export, under a combined resource budget to be calibrated with the packaged app on the M2 Max. Give the preview its own cancellation, scratch directory and progress. Service only the latest request. Allow original, cached and finished listening during a full export within the decode budget. Reassess system pressure, combined expected footprint and free space at each preview or export start, including when a batch advances to its next job. Monitor pressure through startup. If an incoming export needs the active preview’s resources, cancel the preview, wait for its worker to release them, then start the eligible export. If sustained pressure develops during overlap, cancel the preview and keep the export running. Show waiting status in the player. Retry the latest request once headroom has stabilized or the export completes. Avoid repeated launch/cancel cycles.

**Acceptance.** With an active batch, preview a held show, scrub repeatedly, stop each operation separately, try to remove a job in the frozen snapshot and relaunch. Check resource ownership, independent outcomes, stable membership, preserved files and successful later jobs. Exercise export-first and preview-first launches, and a batch advancing from Balance-only to Restore while an Apollo preview is active. Under pressure, verify the export takes priority, playback remains usable and only the latest pending preview resumes once safe. Measure concurrent throughput and sample combined physical footprint and disk use. [Queue design](MACOS_APP_DESIGN.md#queue-behavior-and-recovery) · [VideoCleanup queue store](../../VideoCleanup/Sources/VideoCleanupCore/QueueStore.swift)

### 9. Add optional comparison between repair settings

Reuse the player to pin one rendered passage as A and request one temporary B. Show the settings that differ and commit them only through Use These Settings. Dismissal restores the existing recipe. For comparisons involving different render rates, convert to a common listening grid and verify time alignment. Share only artifacts with matching upstream settings. Keep the ordinary player at two choices.

**Acceptance.** Compare Restore with Restore plus EQ, two balance references, and Restore on/off for a 48 kHz source. Confirm the chosen version is the one frozen into the batch. A later full export cannot accidentally consume the audition cache as its input. [Comparison behavior](MACOS_APP_DESIGN.md#compare-individual-transforms)

### 10. Package and exercise the actual installation

Choose the deployment floor from supported machines. Start with direct Apple Silicon distribution. Bundle and sign the intended worker, Python runtime and media tools, verify pinned weights before deserialization and surface first-use model acquisition as an explicit state. Keep standalone Balance and EQ usable offline. Validate any security-scoped bookmark access in the signed build, including child-process access and restored removable volumes. Review Apollo code and checkpoint notices, FFmpeg build options and dependency notices before distribution. If distributing outside the development Mac, notarize the release candidate and run it on a clean account or Mac.

**Acceptance.** Import, preview, export, stop, recover and reopen finished A/B using the installed app and its shipped paths. Exercise offline cached and missing-model cases, a read-only source directory, destination collision and removed volume. Confirm keyboard focus, VoiceOver labels and output-device changes.

### 11. Qualify performance, audio fidelity and recovery for release

Run the M2 Max matrix from the linked report with the packaged app. Repeat isolated and overlapping runs in alternating order. Include the longest intended show at its native rate and a representative real recording. Measure from Play or committed seek to first audible output on that recording. Time both decoders’ first buffers and source-ready and candidate-ready events separately. Capture switch latency, audible interruptions during sustained playback, export duration, combined physical footprint, swap and scratch occupancy. Record host load, power, storage and versions with the samples. Verify channel order, frames, timeline, no-op cases, attenuation, untouched inputs and companion-stream evidence. Listen to level-matched vocals, crowd, cymbals, stereo movement, quiet passages and chunk seams. Keep listening acceptance distinct from numerical alignment.

**Acceptance.** Publish the measured operating envelope for each mode and document remaining limits. Require complete exports and verified receipts, clean cancellation/relaunch, seamless aligned A/B in listening checks, and sustained UI responsiveness under admitted concurrency. Derive numeric budgets for the shipped player from measured repeated app runs and the owner’s listening acceptance. A missing hardware result stays open on the release checklist.

Use the [Swift framework probes](M2_MAX_VALIDATION.md#swift-native-framework-probes) and [instrumented timing recheck](M2_MAX_VALIDATION.md#framework-timing-recheck) to choose targeted follow-ups. Establish the Swift parity baseline first. Test de-essing preview context, qualified resamplers and fewer full-show PCM passes as separate changes. Compare each on the same passages and complete shows, including timeline, output fidelity, wall time and resource use. Sample GPU and system load before and during each set of timed comparisons. Keep the default route on older macOS and test macOS 27 enhancements separately.

## After the first release

Use the [native engine migration plan](MACOS_NATIVE_ENGINE_PLAN.md) to port Balance, Auto EQ, de-essing and the remaining general worker code. Capture the Python reference and profile user-visible waits and scratch I/O before choosing optimizations. Use the packaging and qualification gates above for each release candidate. Keep FFmpeg for container and codec work and Apollo for model inference. Later Core ML and Core AI experiments and strength controls have their own parity and listening gates. [Native migration criteria](MACOS_APP_DESIGN.md#migration-and-release-criteria)
