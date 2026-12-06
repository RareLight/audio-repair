# Native Swift processing engine implementation plan

**Status** · The **AudioRepair** Xcode scheme uses the native worker. Release
qualification is underway. Python remains available for CLI and reference tests.
Keep the existing queue, three independent repair toggles, separate preview
scheduling, audio-only A/B and whole-show delivery.

Compare the first Swift path against the Python reference. Qualify sound
and performance improvements as independently selectable changes once the
reference comparison is repeatable. Keep the macOS 14 deployment target
for this plan. Consider macOS 27 APIs as optional paths where a measured
benefit justifies supporting both routes.

## Implementation status

The **AudioRepair** Xcode scheme builds and embeds the Swift worker. It
continues to read the existing queue, request and receipt formats. The native path implements inspection,
audio-only audition, Balance, Auto EQ, de-essing, FLAC/WAV/MKV delivery
and journal recovery. Restore uses Core ML inference with MPSGraph and
Accelerate transforms. Swift selects the model chunks and writes the merged
output with bounded PCM buffers. The offline asset preparation script
verifies the original checkpoint before conversion.

The packaged distribution needs its pinned media tools and optional
Apollo model assets. See the [Xcode testing guide](MACOS_APP_TESTING.md) for
setup and the parity commands. The [M2 Max validation notes](M2_MAX_VALIDATION.md#native-swift-worker-validation)
record measured wall time, worker RSS, total process-tree footprint,
scratch use and the two-hour output checks.

## Runtime boundary

| Owner | Responsibilities after cutover |
| --- | --- |
| **Swift** | Inspection and stream selection policy, rational source time, repair planning, PCM storage and scanning, Balance detection and gain rendering, Auto EQ analysis and filtering, linked de-essing, preview matching orchestration, export assembly and verification, publication and recovery, progress, run stats and resource policy. |
| **FFmpeg and FFprobe** | Probe actual container, frame and packet data. Decode, resample, encode FLAC/WAV, and remux compatible video and companion streams into MKV. Keep FFmpeg's BS.1770 loudness measurement for listening. Swift makes the policy decisions and independently checks delivery evidence from the tools. |
| **Apollo** | Pinned Core ML assets reached only by Restore. The Swift worker loads one asset per request. Python and PyTorch are used offline to prepare the assets and run reference comparisons. |
| **Development and compatibility** | Keep the Python CLI, fixtures and test suite as the reference during migration. Remove them from the shipped app's general processing path. The existing Python CLI remains available as a separate tool with its current flags and behavior. A shipped native CLI, if needed, can call the same Swift worker after a separate command-compatibility pass. |

The native app's external processing tools are FFmpeg and FFprobe. Apollo
ships as optional model data. Inspection, playback, Balance, Auto EQ, and
exports with Restore off must work with the Apollo files absent.
[Native worker](../macOS/Sources/AudioRepairCore/Engine/Apollo.swift) ·
[Python comparator](../audio_repair/app_worker.py)

## Implementation sequence

### 1. Capture the reference behavior and timing

- Pin the checkout and dependency versions. Save the FFmpeg build options,
  model revision and digest, recipe, selected stream, actual source interval,
  context and analysis/render sample rates with each fixture. Keep the
  reference runnable during the entire migration.
- Extend the existing generated Balance, EQ, de-essing and media fixtures.
  Capture balance window evidence and final gains, fitted EQ bands, de-essing
  event boundaries and counts, stage findings, decoded PCM, and final receipt
  evidence. Use seeded fixtures, a decode-independent signal with known
  impulses, and representative local show excerpts. Keep recordings and
  large generated media out of Git.
- Collect stage timings and full workflow timings in Release configuration on
  the M2 Max. Include a repeated two-hour 48 kHz run and a forced-decode
  two-hour 96 kHz Balance run. The earlier 48 kHz detector and renderer took
  47.54 s and 6.32 s. The separate 96 kHz worker export took 186.52 s with
  12.03 GiB peak scratch. These are baselines from different experiments.
  Record matched runs before judging speed or memory changes.
- Use `OSSignposter` around probe, decode and rate conversion, stage
  analysis, rendering, verification, and the wait to first audible
  playback. Pair intervals with Time Profiler and allocation traces.
  Count bytes read and written, record scratch high-water and memory
  sampling cadence, and correlate simultaneous preview and export.
  Repeat the timing runs outside Instruments.
  [Apple performance recording](https://developer.apple.com/documentation/os/recording-performance-data)

**Exit check.** Both languages can consume the same fixtures and manifest.
Record expected decisions and invariants, numeric tolerances and the method
for measuring them before evaluating cutover candidates. Use the existing
shift and unity checks as starting expectations. Keep exact assertions for
frame count, routing, reference selection and stage outcomes on unambiguous
fixtures. For boundary cases, test immediately on both sides of each
threshold and investigate any changed classification.
[Balance tests](../tests/cli/test_balance.py) · [EQ and de-essing tests](../tests/cli/test_equalization.py) ·
[M2 Max baseline](M2_MAX_VALIDATION.md) · [96 kHz worker run](benchmarks/m2-max-96khz-app-worker-2026-11-29.json)

### 2. Add a Swift worker and bounded PCM I/O

- Add a SwiftPM executable to the Xcode build and share domain types with
  `AudioRepairCore`. Use the existing versioned request, progress and receipt
  boundary where practical. Keep each heavy request in an owned worker
  process. Reuse supervision, cancellation and queue persistence. Keep
  UI work on the main actor and DSP, tool waits and disk I/O in the worker.
- Reuse Foundation for Codable and file access, CryptoKit for streaming
  SHA-256, Darwin for process ownership and atomic filesystem operations,
  and Accelerate for numerical kernels. Start with seekable little-endian
  interleaved float32 scratch written by FFmpeg, with a validated descriptor
  for rate, channels, frame count and origin. Swift reads and writes bounded
  reusable blocks using checked 64-bit frame and byte offsets. Keep
  bounded float WAV audition artifacts for the existing player. Let FFmpeg
  write and read the public WAV/RF64 delivery at the supported sizes.
- Establish one resolved recipe for both export and preview. Balance
  measures the decoded input before Restore and applies its curve after
  Restore. EQ fits the resulting signal and applies its bands before
  de-essing. Trim the kept range after context-dependent rendering. With
  Restore off, retain the source rate; with it on, process at 44.1 kHz.
  The all-off recipe supports Original listening. Keep peak and finite
  checks, the 24-bit FLAC quantization and attenuation policy, and float WAV
  headroom semantics.
- Make decoded origin, kept span, real source context and conversion
  settings explicit. Carry one source-relative mapping so experiments
  with additional context, a different converter or a different block
  layout keep the same frames available to listen to or export.
- Keep per-job scratch and a bounded, separately owned audition cache.
  Version the renderer identity in the cache key so old Python PCM takes
  cannot stand in for a Swift render. Publish each ready take atomically.
  Preserve hash, file identity and receipt compatibility.

**Exit check.** A scripted client exercises bounded decode without Python.
Test partial and short reads, offset overflow, malformed metadata,
nonfinite samples, stale events, unterminated tool output, disk errors,
and cancellation while a child writes. Verify left/right ordering and
samples across different I/O block sizes and beyond the 4 GiB byte
boundary. Preserve app behavior when switching from the old worker.
[Current client](../macOS/Sources/AudioRepairCore/WorkerClient.swift) ·
[Apple CryptoKit SHA-256](https://developer.apple.com/documentation/cryptokit/sha256) ·
[Apple AVAudioFile](https://developer.apple.com/documentation/avfaudio/avaudiofile)

### 3. Port the complete stereo Balance system

- Start with real FFT, inverse FFT, Hann windows and band aggregation in
  Accelerate. Match the reference's scaling, DC and Nyquist handling,
  lag sign and tie-breaking, precision, rounding, and left/right convention.
  Test each primitive against small independently known signals.
- Port shared-power and phase-coherence measurement, lag compensation and
  octave-band reliability. Keep one-second measurement windows on the
  quarter-second grid. Process bounded audio windows and retain only the
  measurements needed to resolve the whole-show curve.
- Port the automatic anchor and centered reference, stability and consensus,
  unsupported-window handling, gap bridging, movement and return rules,
  smoothing, interpolation, and signed channel cuts capped at 3 dB. Preserve
  reference-used and unavailable-versus-unchanged outcomes. Decode an
  out-of-passage reference separately on the same processing grid.
- Port the stereo gain renderer with reusable Accelerate buffers. Preserve
  unity regions and the untouched channel sample-for-sample at the float
  stage. Keep the curve continuous across block and show boundaries.
- Reuse FFT setups and window coefficients. Compare batched and individual
  vDSP FFT calls, reusable stereo packing, and vectorized conjugate products
  and gains. Include packing, copying and I/O in the detector timing.

**Exit check.** Pass the existing stable, returning shift, persistent
movement, fixed bias, interchannel lag, incoherent material and
frequency-specific controls. Add exact-threshold, sign reversal, weak or
invalid reference, very short input and boundary fixtures. Compare curves,
per-channel trims and PCM at 44.1, 48 and 96 kHz before integer encoding.
Run a 96 kHz whole show with a real gain pass through the native export
entry point, then read all 691,200,000 output frames and verify unity
controls, unchanged source and recorded peak scratch.
[Balance behavior](STEREO_BALANCE.md) · [Python Balance](../audio_repair/balance.py) ·
[Apple Accelerate](https://developer.apple.com/documentation/accelerate)

### 4. Port the complete Auto EQ system, including de-essing

- **Analysis.** Recreate excerpt and whole-show analysis window placement,
  silence/reliability rejection, stereo power pooling, spectral averaging
  and the local third-octave comparisons. Preserve percentile conventions,
  frequency eligibility, gain/Q rules, sorting/tiebreaking, octave
  separation and limits on boosts and band count.
- **EQ render.** Implement stateful double-precision peaking biquads in
  Swift. Qualify Accelerate's double-precision biquad API against the
  existing FFmpeg `equalizer` reference. Preserve Q, gain, coefficients,
  cascade order and intermediate precision. Use a small Swift direct-form
  reference if needed to localize coefficient or state differences.
  Maintain independent channel state across I/O blocks. A test can still
  call the FFmpeg filter; the shipped Auto EQ route renders it in Swift.
- **De-ess.** Port linked stereo spectral power, local background
  estimation, short and sustained event detection, soft band edges and
  attenuation caps. Preserve periodic Hann analysis, hop, padding,
  overlapped synthesis, event continuity and stage counts inside the
  kept interval. Below 24 kHz at the processing rate, report de-essing as
  unavailable. Preserve the existing Auto EQ toggle and stage order.
- Retain real preview context and whole-show analysis. Do the first parity
  pass against separately staged outputs. Combine passes, reuse temporary
  buffers or skip a no-op write only when tests show identical behavior and
  the M2 Max measurements justify the I/O change.
- After parity, compare a stage-specific de-essing context budget at
  preview edges. Keep the preview EQ fit scoped to its requested interval
  and measure the added work when Restore precedes de-essing.

**Exit check.** Require the same band selection and report metadata on
deterministic fixtures. Test rendered impulse and frequency responses,
stereo phase/polarity, fractional-length tail blocks, silence, deep dips,
persistent coloration and low sample rates. Compare de-essing masks,
event counts, band attenuation and samples across context and render block
boundaries, including a sustained event straddling a boundary. Check
false positives on cymbals, clicks, percussion and constant brightness.
Verify continuity near the first and final samples, and level-match
listening examples on vocals and music. Test EQ-only and Balance-plus-EQ
preview and whole-show delivery with no Apollo installation.
[Python EQ](../audio_repair/equalization.py) ·
[Python de-essing](../audio_repair/deessing.py) ·
[Apple biquad API](https://developer.apple.com/documentation/accelerate/vdsp_biquadd) ·
[FFmpeg equalizer](https://ffmpeg.org/ffmpeg-filters.html#equalizer)

### 5. Replace the remaining Python media and delivery workflow

- Port inspection and per-track inventory from `media.py`, request and
  planning policy from `app_worker.py` and `planner.py`, and exact
  timeline checks from `timeline.py`. Keep passage zero tied to the first
  presented sample. Convert chapters, seek bounds, resampling, AAC
  priming and trailing padding, and receipt offsets using checked rational
  arithmetic. Keep FFmpeg passage decode and loudness analysis. Publish
  both takes with actual frame bounds, and allow one-side listening when
  identity or alignment cannot be established.
- Port encode, metadata and remux policy and verification from
  `execution.py` and `video.py`. Reuse FFmpeg commands with argument arrays,
  fixed trusted tool paths and local input protocols. Verify frame/rate,
  sample format, finite output, channels, correct replacement stream, and
  container evidence before publication. Preserve companion stream mapping,
  dispositions, covered metadata, artwork and chapters. Keep the existing
  rejection rules for unsupported streams or unverifiable timing. Verify
  eligible copied data and timing across packet or decoded frame sequences
  without loading an unbounded report into memory. Keep audio-only delivery
  available when preservation is blocked.
- Port destination preflight, scratch estimates, attenuation guidance,
  staged verification, no-overwrite publication, candidate numbering and
  recovery. Journal each candidate durably before commit. Record source
  identity, verified output identity and digest. Reopen old receipts and
  reconcile supported pending Python journals before changing the default worker.
  Preserve Run Stats and identify the engine that recorded them. Use a
  monotonic clock and label worker RSS and physical footprint as separate
  metrics. For release measurements record the whole process group's
  sampled combined footprint, including FFmpeg and Apollo as applicable.
- Keep the current export-priority policy and independent audition lane.
  Make FFmpeg and Apollo descendants inherit the owned request group, so
  Stop and timeout reap the entire request. Maintain bounded drains,
  cache pinning and late-event rejection. Verify recovery if an output was
  committed before cancellation or a crash.

**Exit check.** Pass audio-only and preservation-mode reference fixtures
with AAC padding, delayed tracks, alternate stereo mixes, variable frame
rate, subtitles, attachments, chapter offsets, over-range audio, source
mutation and unsupported media. In the normal app flow, compare a complete
export with Original/Finished at early, middle and late cues after relaunch.
Inject faults before and after a numbered no-replace commit, after the
worker's final event and before the app persists the receipt. Exercise
read-only input, low disk, missing volumes, refusal to overwrite and a
recoverable receipt from the Python build.
[Media probe](../audio_repair/media.py) · [Timeline checks](../audio_repair/timeline.py) ·
[Video preservation](../audio_repair/video.py) ·
[Current publication recovery](MACOS_IMPLEMENTATION_PLAN.md#7-finish-the-single-show-workflow-with-actual-output-ab)

### 6. Run Apollo inside the Swift worker

- Keep the original production schedule as the parity reference. Preserve
  six-second chunks, one-second overlap, one second of neighbor context,
  the final chunk's actual origin, padded phase, weights and normalization.
  Only write frames that cannot receive another contribution.
- Use a fixed Core ML asset for the eight-second request geometry and a
  flexible asset for recordings at or below six seconds. Preserve the exact
  882-point FFT and the original input duration in Swift. Keep asset load,
  prediction and PCM merge inside the supervised request worker.
- Verify the official revision and SHA-256 before conversion. Publish
  the compiled assets together after successful preparation. Verify offline
  use, a Restore-only error for missing assets, and cancellation of a real
  model request.

**Exit check.** Verify same chunk requests, coverage and frame counts on
identity models for short inputs, exact hop lengths, arbitrary tails and
multiple seams. Compare the pinned checkpoint with the existing MPS
reference on the M2 Max, including sample residuals, levels, transients,
boundaries and listening. Run Restore alone and all combined recipes,
verify the selected device, exercise a cancelled chunk, and complete a
representative whole show. Require bounded host PCM memory with the
streaming route. Verify that non-Restore requests never load the model.
[Inference schedule](../inference.py) ·
[Asset preparation](../script/prepare_apollo_coreml.py) ·
[Apollo model](../look2hear/models/apollo.py)

### 7. Qualify and switch the shipped app

1. Keep the old route as a development comparator while slice tests
   mature. Switch the default only after inspection, playback, all repair
   combinations, delivery and recovery pass through Swift worker entry
   points. Keep the same settings and queue schema unless an explicit
   migration is needed.
2. Test **all eight recipes** in Swift Testing with deterministic PCM and
   an injected model. Cover long runs and real model tests separately.
   Use XCTest for the normal app and installed-bundle workflow. Exercise import, Original listening,
   render, switching, cancel, relaunch and replacement through the real
   Swift worker. Verify explicit failure for an all-off export.
3. Build a signed Apple Silicon app with a Swift worker and pinned FFmpeg
   tools. Prove it operates without a checkout, Homebrew, a venv or runtime
   search paths from the development Mac. With Apollo absent and network
   unavailable, verify inspection/listening, Balance, EQ/de-essing,
   combined Balance plus EQ, FLAC/WAV/MKV export, and recovery. Then test
   the app with local Apollo Core ML assets, including first use,
   offline use and Restore failure. Inspect nested executable
   dependencies and confirm the running processes for each recipe. Review
   dependency terms and notices before distribution.
4. On the M2 Max, compare matched, repeated Release runs in alternating
   order. Include short cold/warm previews, representative recordings and
   the longest intended shows, including the two-hour 96 kHz fixture.
   Record stage and export wall time, first audible playback, seek/switch
   continuity, peak RSS plus physical footprint, scratch, swap and
   cancellation. Measure preview/export overlap as well as isolated runs.
   Compare each improvement with the Swift parity path on the same input
   and recipe. Save the numerical, media-safety and listening results with
   the specific renderer and converter versions used.
   Run the same packaged workflows on the oldest macOS and smallest memory
   configuration we choose to support.

**Cutover gate.** Require equivalent decisions and verified media,
acceptable level-matched listening on real shows, stable queue recovery,
and a supported performance envelope measured against the Python
baseline. Resolve material regressions or explicitly document the tradeoff
before enabling a route. Keep the development comparator available for
diagnosing defects. Remove the general Python worker from the distribution
and require the no-Apollo install check for each release. Set tighter
latency, scratch and memory targets from measured variability on the
supported hardware. [Release checks](MACOS_IMPLEMENTATION_PLAN.md#11-qualify-performance-audio-fidelity-and-recovery-for-release) ·
[Current app testing guide](MACOS_APP_TESTING.md)

## Native framework improvements to qualify

### Bounded DSP and fewer full-show passes

Test reusable planar analysis buffers, window coefficients and Accelerate
transform setups first. The prepacked stereo FFT probes returned
identical output. A 3–5% timing advantage in the first round did not
reproduce consistently on recheck. Keep individual calls as the simple
baseline and compare batched calls only with window packing, cross
spectra, I/O and the rest of the detector included.
Keep double-precision coefficients and state for EQ. Apple's
`AVAudioUnitEQ` uses octave bandwidth and a documented Butterworth
prototype. Use it as a comparison if needed in an offline `AVAudioEngine`
graph. The explicit Q-based biquads are the first native renderer because
they give us control of the response and state across blocks.
[Apple multiple-signal FFTs](https://developer.apple.com/documentation/accelerate/performing-fourier-transforms-on-multiple-signals) ·
[Apple parametric EQ](https://developer.apple.com/documentation/avfaudio/avaudiouniteqfiltertype/parametric) ·
[Apple offline rendering](https://developer.apple.com/documentation/avfaudio/performing-offline-audio-processing)

Once parity is in place, test counting frames and scanning the peak while
writing the final float blocks. Reuse the input artifact for stages that
make no change. Where analysis already fixes the gain and filter
coefficients, test applying both in one bounded render with state carried
across blocks. Keep separate analysis passes when a downstream detector
needs upstream audio. The whole-show peak still determines attenuation
before integer encoding, and independent output readback still precedes
publication. Profile `AVAudioFile` for seeking in simple validated stereo
PCM inputs if FFmpeg startup or scratch writes show up in audition. Require
exact 64-bit frame and channel agreement, including long files, before
enabling that route. For repeated settings comparisons, test reusing the
same decoded or restored preview PCM if only downstream settings changed.
Key reuse by exact source, track, processing grid, context, checkpoint
and renderer version. The M2 Max measurements showed that keeping the
model warm saved little setup time beside the forward pass, so measure
avoided inference and cache cost before keeping a process resident.
[Apple AVAudioFile](https://developer.apple.com/documentation/avfaudio/avaudiofile) ·
[Model warm-up measurements](M2_MAX_VALIDATION.md#would-a-resident-model-speed-up-audition) ·
[M2 Max timing recheck](M2_MAX_VALIDATION.md#framework-timing-recheck)

### Real context at preview edges

The current preview decodes one second of context on either side.
De-essing compares sustained events of up to roughly two seconds with
neighboring audio. A preview crop can lose the end of an event or its
background. In a local 48 kHz fixture, one second of context missed a
correction that the full-show render applied. Three seconds recovered the
same 2 dB cut on the checked band.

After parity, test a stage-specific context budget derived from the
detector and synthesis windows. Compare one and three seconds plus a
context-complete reference. Use real neighbors where the source has them.
Keep the preview's audible bounds and both A/B starts fixed. Compare
event decisions, the kept samples around both preview ends, cymbal and
crowd false positives, loop seams, and time to preview. Add a case with
a sustained event crossing the end of a normal 30-second preview.
Test EQ filter warm-up separately. Measure additional Apollo work for combined recipes,
and reuse only a matching upstream artifact. Preserve the established
analysis scopes of preview EQ and whole-show EQ.
[Preview decode](../audio_repair/execution.py) · [De-essing implementation](../audio_repair/deessing.py) ·
[M2 Max probes](M2_MAX_VALIDATION.md#swift-native-framework-probes)

### Sample-rate conversion fidelity

Keep source-rate delivery with Restore off. For required conversions,
compare today's FFmpeg default, a higher-quality FFmpeg configuration
and `AVAudioConverter` Mastering. The local 48 and 96 kHz probes found
better preservation of a 20 kHz tone using Mastering, with a higher
wall-time cost. FFmpeg's `filter_size=64` setting also improved this
test's passband and alias rejection at lower wall time than Mastering.
Its wall time still rose relative to FFmpeg's default in the recheck.
Advance both candidates to the workflow comparison. Apple's Normal
algorithm suppressed the test aliases well, and attenuated the 20 kHz
tone more than either candidate.

Measure swept passband and stopband response, alias energy, impulse delay
and ringing. Test priming and drain with nonzero starts, uneven block
lengths, AAC padding, repeated late seeks, and early, middle and late
markers. Record exact output bounds and channel order through both
Apollo and the A/B paths. Use the same converter settings and origin on
both takes when the goal is to isolate a repair. Compare real Apollo
outputs, listening and total latency before enabling a new converter.
Audibility and benefit on complete recordings remain open.
[Apple sample-rate conversion technote](https://developer.apple.com/documentation/technotes/tn3136-avaudioconverter-performing-sample-rate-conversions) ·
[Apple converter priming](https://developer.apple.com/documentation/avfaudio/avaudioconverterprimeinfo) ·
[FFmpeg resampler options](https://ffmpeg.org/ffmpeg-resampler.html) ·
[M2 Max timing recheck](M2_MAX_VALIDATION.md#framework-timing-recheck)

### Loudness and listening headroom

Keep FFmpeg `ebur128` as the reference for level matching. Evaluate
true-peak-aware shared playback headroom across both takes, starting with
FFmpeg's true-peak mode and the EBU test signals. An intersample peak in
the local fixture measured +0.6 dBTP while its largest discrete sample
was −2.42 dBFS. Keep the relative gain between A and B fixed and measure
meter latency separately from the first audible frame. Qualify any new
true-peak ceiling for exported audio as its own output policy, with
listening tests for unnecessary attenuation.
[ITU-R BS.1770](https://www.itu.int/rec/R-REC-BS.1770/en) ·
[EBU loudness test set](https://tech.ebu.ch/publications/ebu_loudness_test_set) ·
[FFmpeg loudness filter](https://ffmpeg.org/ffmpeg-filters.html#ebur128-1)

On macOS 27, Apple's Music Understanding accepts an asset or a stream of
PCM buffers and returns integrated, short-term and momentary loudness.
The local file-based probe ran successfully. Qualify the PCM route
against FFmpeg on the exact same kept passage, including silence,
short ranges, unequal levels and boundary cases. Its documented peak
field is peak amplitude in dB. Keep true-peak verification on the
reference meter unless the new API separately passes those tests.
Compare cold start, meter completion and memory during export. Keep
FFmpeg available for older macOS and unsupported cases. Music
Understanding's structure and instrument-activity analysis could
later assist passage selection or help study false positives from
crowd and cymbals. Require live-show evidence before using these
results to steer repairs.
[Apple Music Understanding](https://developer.apple.com/documentation/musicunderstanding) ·
[Apple loudness result](https://developer.apple.com/documentation/musicunderstanding/loudnessresult) ·
[M2 Max probes](M2_MAX_VALIDATION.md#swift-native-framework-probes)

### Playback and model-runtime experiments

Use the existing prepared dual-take player as the control. If overlap
tests find audible gaps, delayed switches or ramp jitter, evaluate
sample-time Audio Unit ramps on a ramp-capable gain parameter. Test rapid
reversal, uninterrupted frames and device changes before changing the
transport.
[Apple Audio Unit parameter scheduling](https://developer.apple.com/documentation/audiotoolbox/auscheduleparameterblock)

The [M2 Max Apollo runtime investigation](APOLLO_NATIVE_AND_LIVE_RESTORATION.md)
ran the pinned Apollo network in Core ML on stereo audio, with the exact
882-point transforms outside the model in Swift using MPSGraph and
Accelerate. A fixed eight-second input exported with the app's macOS 14
target gave the best result on that fixture, with warm prediction plus
analysis and synthesis around 1.14–1.29 seconds at 6.45 GiB process peak.
Compare it with PyTorch/MPS through the same worker on short recordings,
seams and whole shows. Measure compute-unit placement, memory, first
preview and cancellation, and compare level-matched output. The app
uses Core ML, with PyTorch/MPS available through the Python reference tools.
Core AI remains a separate macOS 27 experiment.
[Apple Core AI](https://developer.apple.com/videos/play/wwdc2026/324/) ·
[Apple Core AI profiling](https://developer.apple.com/documentation/coreai/inspecting-debugging-and-profiling-core-ai-models) ·
[Apple Core ML profiling](https://developer.apple.com/documentation/coreml/analyzing-a-core-ml-model-s-performance-in-xcode)

### Adoption rules

Enable a performance-only change after its decisions, timeline,
delivery and listening checks match the Swift reference and a whole
workflow improves in repeated runs. For a deliberate audio change,
declare the expected differences before testing. Use level-matched
blind listening on representative live material and controls, and
require the intended improvement plus no material regressions in
stereo image, transient quality, vocals or noisy passages. Where the
candidate trades time for quality, record the cost and pick the
default from real-show results. Version any change that affects
rendered PCM or analysis so cached A/B pairs and finished receipts
remain reproducible. The core migration can ship independently of an
unqualified experiment.
