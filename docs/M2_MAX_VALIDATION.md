# M2 Max validation for the macOS app plan

**November 28–29, 2026 · local hardware measurements.** This report measures the current Python engine and selected media primitives used in the proposed Swift app. Use the results to choose the first implementation and to design the packaged-app qualification tests. [Implementation sequence](MACOS_IMPLEMENTATION_PLAN.md) · [Machine-readable trial measurements](benchmarks/m2-max-2026-11-29.json)

## Machine and method

- Apple M2 Max, 12 CPU cores, 32 GiB unified memory, arm64, macOS 27.2.1 build 26B131, AC power. Media and scratch on the internal Data volume. Normal desktop session with other applications present. The measured runs used the local GPU outside the sandbox, which did not expose Metal.
- Checkout `224c6b1`, Python 3.10.22, PyTorch 2.11.0, FFmpeg 9.1. The CLI explicitly requested MPS, checked the pinned model SHA-256 and used the cached checkpoint offline. No CPU fallback. Restore used the production 44.1 kHz, six-second chunks, one-second overlap, one second of real neighboring context and batch size one. [Backend](../audio_repair/backend.py) · [Chunking](../inference.py)
- For controlled comparisons, the same local 120-second stereo music fixture fed every export and preview. Export was full-file 24-bit FLAC. Preview used float WAV, start 20 s, duration 30 s. Each CLI invocation started a fresh process. Cache contents and other system activity were not reset. These are warm-filesystem observations.
- Each concurrent trial started the preview ten seconds after launching the export. Run order following an initial preview was solo export, paired run, solo preview, paired run, solo export, solo preview. Wall time runs from spawn to observed exit. Sampled RSS and physical footprint came from Darwin `proc_pid_rusage` approximately every 100 ms. Combined footprint is the largest simultaneous sum of the two worker processes. Child tools and the future Swift app are outside that sum. The pilot also used `/usr/bin/time -l`. File staging figures count observed logical bytes in each worker’s temporary directory. Short-lived files and peaks between samples can be missed.

## Complete two-hour Restore export

**The real Apollo checkpoint processed a continuous two-hour stereo source and published a verified FLAC in 57 min 40 s (3,459.78 s, 2.08× real time).** This was the current CLI on the M2 Max, using the 120 s music fixture repeated 60 times into a single 44.1 kHz stereo float WAV. It ran all 1,440 production chunks. One competing preview was briefly attempted during this run as described below.

| Measurement | Whole-show run |
| --- | ---: |
| Sampled peak worker physical footprint | 13.25 GiB |
| Sampled peak logical worker scratch, excluding source | 3.78 GiB |
| Published 24-bit FLAC | 1,520,269,316 bytes |
| Decoded output | 317,520,000 frames per channel, 2 channels at 44.1 kHz |
| Integrity | Complete finite readback, peak absolute sample 0.987305, source SHA-256 unchanged |

Wall time covers worker startup through successful exit, including inference, internal verification, encoding and publication. The independent full output readback and source rehash ran afterward. The supervisor sampled this worker, scratch files and system pressure roughly every two seconds. Memory pressure varied between normal and warning during the job, including later in the run after the short preview had exited. A post-exit check returned normal. Treat this as one complete run under changing desktop load. Different input decoding, source rates, EQ, video remux, storage and other applications can change the result.

**Planning consequence.** Use the existing MPS path for the first complete app export. This run establishes a two-hour 44.1 kHz Restore baseline for this Mac and workload. Keep resource estimates and measure the installed app’s end-to-end behavior before promising a broader duration or overlapping two large GPU jobs. Prioritize the demonstrated high-rate intermediate-file issue and user-facing listening latency over an immediate inference rewrite.

## Reproducing the CLI workload

From the repository root, use a new writable temporary directory for each run. These commands assume the local smoke fixture, development environment and verified checkpoint are provisioned.

```sh
bench_dir=$(mktemp -d)
export HF_HUB_OFFLINE=1
/usr/bin/time -l .venv/bin/python -m audio_repair.cli media/smoke-tests/input-120.wav \
  --device mps --sample --start 20 --duration 30 -v -o "$bench_dir/preview.wav"
/usr/bin/time -l .venv/bin/python -m audio_repair.cli media/smoke-tests/input-120.wav \
  --device mps -v -o "$bench_dir/export.flac"
```

The local 120 s input contained twenty exact repetitions of the public six-second demo PCM. Its WAV had SHA-256 `2bb5a15905ed4c6151300641b3258723c220cab9afe9ee916fc086019a79c07b`. For the full-length condition, repeat it into a temporary WAV with `ffmpeg -stream_loop 59 -i media/smoke-tests/input-120.wav -c:a pcm_f32le` followed by a new output path. Run the full-export command against that two-hour source.

For the overlapping condition, launch the export, wait ten seconds and launch the preview in a second process. Use unused output paths for every attempt. Decode and compare the output samples as well as checking the reported device, frames, channels and sample format.

## Apollo preview and export

| Workload | Run 1 | Run 2 | Sampled worker footprint |
| --- | ---: | ---: | ---: |
| Full 120 s export alone | 47.30 s | 49.46 s | 8.43 / 8.39 GiB |
| 30 s preview alone | 15.16 s | 15.12 s | 8.33 / 6.38 GiB |
| Full export with one overlapping preview | 62.60 s | 63.56 s | 12.84 / 13.85 GiB combined |
| Preview during that export, from its own launch | 30.24 s | 29.79 s | Included in combined figure |

The independent pilot took 14.66 s and reached 7.36 GiB peak physical footprint. Across the two matched rounds, overlap increased average export time by 30% and preview time by 98%. With a request ten seconds into this short export, the preview was ready about 40 seconds after export start. Waiting for the isolated export to finish and then rendering the preview would take about 63 seconds from export start, using the measured averages. That last comparison is arithmetic from the isolated trials.

**Implementation decision.** Retain independent preview service and one full export at a time. Admit one explicit GPU trial under measured headroom and release its resources when idle. Do not trigger inference from every scrub or toggle. Use confirmed cache hits and decoded Original/Finished playback for immediate review. Two short paired successes establish feasibility on this machine. Whole-show admission still depends on the active job’s host buffers, available memory, storage and observed pressure. Use combined measured memory and current system pressure to admit overlapping work.

The observed logical staging high-water marks were approximately 64.55 MiB for these exports and 31.63 MiB for the excerpts. Input was already float stereo at the model rate. Compressed inputs, other transforms and MKV publication can require substantially different scratch. Pilot RSS was about 445 MiB despite multi-GiB physical footprint. Use physical footprint and system pressure when evaluating admission.

### Would a resident model speed up audition?

A separate four-pass experiment used the same decoded 20–50 s excerpt with real context, the production `run_model` schedule, MPS synchronization and the pinned model. In one Python process the order was fresh model, resident, resident, rebuilt model. Verifying the checkpoint, constructing the model and moving it to MPS took 0.271 and 0.243 s on the fresh passes. Forward passes took 12.95, 13.71, 13.67 and 13.65 s. The trimmed PCM had the same SHA-256 on all four runs. Initial Python/Torch imports took 0.71 s. Decoder, encoder and publication time are outside the forward measurements.

**Implementation decision.** Start with request-scoped GPU work and a byte-bounded cache of completed PCM excerpts. A resident model saved roughly a quarter second of measured setup in this process while inference took about thirteen seconds. Avoiding the repeated forward pass has the larger payoff. Revisit a warm worker if packaged cold-start or shorter-passage data changes that balance. This experiment did not measure cold model download, reboot or the memory retained by a long-lived worker.

## Stereo balance on long sources

This test called the existing Python detector and renderer directly, with no Torch inference or EQ. It establishes the DSP cost of standalone Balance. The first-release planner, worker protocol, complete standalone export and UI still require implementation.

| Input | Detector | Gain render to float WAV | Verified output frames per channel |
| --- | ---: | ---: | ---: |
| 180 s stereo at 96 kHz | 3.03 s | 0.33 s | 17,280,000 |
| Two hours stereo at 48 kHz | 47.54 s | 6.32 s | 345,600,000 |

Both inputs repeated the deterministic 18 s PA-like fixture from the balance tests, with 1.2 dB baseline bias, a temporary 2.6 dB movement and 30 samples of lag at 48 kHz. The 96 kHz case duplicated samples onto the higher-rate grid. The full two-hour input used 400 repeats. Early, middle and late checks all measured a 2.5896 dB trim during the shift, zero trim after the return and exact preservation of the other channel at the checked intervals. The two-hour process high-water RSS was about 296 MiB. Fixture generation, final delivery encoding, full-file verification and app overhead are outside the two stage timings. [Fixture and thresholds](../tests/cli/test_balance.py) · [Detector and renderer](../audio_repair/balance.py)

**Implementation decision.** Ship the existing balance algorithm through an explicit source-rate recipe first. It analyzed and rendered this two-hour show-sized input in 53.86 s. A Swift port has to improve a measured end-to-end wait, memory or I/O issue to justify replacing it.

## Large files and finished-output seeks

Wrote an actual two-hour, 96 kHz stereo float RF64 using SoundFile 0.14.0 / libsndfile 1.2.2. Its 691,200,000 frames occupied **5,529,600,104 bytes**. The current worker’s shape check rejected it because its classic WAV ceiling is applied to decoded PCM length. The installed FFmpeg independently encoded that complete RF64 as 24-bit FLAC in 26.13 s and stream-copied the FLAC into an MKV with a small video track. FLAC frame count and subtype were verified. The test signal used 440 Hz and 721 Hz with different deterministic per-second gains for each channel. Its compressibility and the internal SSD limit how broadly that encoding time applies.

For each output, two fresh FFmpeg processes sought the RF64 original and the output to 15 s, 3,600 s and 7,150 s. Each returned 30 s of interleaved stereo float PCM. We measured wall time until **both** streams delivered their first 4,096 frames and until both finished. Each position was tested twice. The maximum absolute difference over each complete original/output pair was at most 1.20 × 10⁻⁷, consistent with the 24-bit conversion.

| Output side | Both first buffers, early / middle / late | Both 30 s buffers complete, all positions |
| --- | --- | --- |
| FLAC | 75–79 / 75–78 / 76–77 ms | 103–110 ms |
| FLAC track in MKV | 79–84 / 101–102 / 116–117 ms | 106–136 ms |

**Implementation decisions.** Qualify RF64 as an internal scratch format across each engine stage. Check sample counts, container capabilities and the public output contract independently. Removing the existing size guard alone would leave classic WAV writers in the pipeline. For finished A/B, start with bounded, on-demand FFmpeg decoding and a shared native transport. The late-show results support testing this implementation before generating full-show proxies or waveforms. These are file-to-memory timings on cached local media. First audible sample also depends on loudness analysis, scheduling, device buffers and UI. Slow external media, realistic video bitrate and offset/priming need their own app tests.

## Desktop load during the full-show run

The owner reported that other memory-intensive applications had been open. During the same uninterrupted export, the system sampled both normal and warning pressure. On recheck at 11:44:29, 11:44:34 and 11:44:39 CST, all three readings were normal. The running Apollo worker measured 12.29–12.32 GiB of physical footprint and system swap usage stayed at 3,389.06 MiB throughout that ten-second window. This is consistent with other workloads contributing to the warning. The measurements do not apportion memory use to those applications. Record the before/after host conditions alongside the worker figures and avoid attributing whole-run swap changes or runtime differences solely to Apollo.

After those normal readings, one more 30 s preview was requested on Metal while the two-hour job was in progress. The worker pair reached **19.60 GiB** sampled physical footprint. The trial's supervisor saw three consecutive one-second warning readings and interrupted only the preview. It exited at 6.92 s with code 130. Host swap usage went from 3,389.06 to 4,160.62 MiB during that interval. The show export continued. These observations establish a pressure-triggered cancellation case. They do not establish that the preview would have failed if allowed to run.

**Implementation decision.** Check pressure and combined headroom before admission *and during startup*. Starting at normal pressure proved insufficient in this test. Under sustained warning, release the trial worker first and retain the user's latest request. Require stable headroom or a meaningful change such as export completion before retrying, to avoid repeatedly starting the same GPU job. Keep source, cached and finished playback independent. The three-reading rule protected this experiment. Tune the shipped policy using repeated packaged-app runs rather than adopting that number as a product threshold.

## Correctness and cancellation

- Four controlled previews matched the pilot sample-for-sample after float decode. Four controlled exports matched the first export sample-for-sample after FLAC decode. Each preview held exactly 1,323,000 frames per channel. Each export held 5,292,000. All were finite stereo at 44.1 kHz.
- A separate CLI run used a two-hour 44.1 kHz stereo fixture and the real checkpoint. The supervisor sent SIGINT to its dedicated process group when the sixth chunk completed, 13.37 s after launch. It exited with status 130 in 0.29 s, left no published output or job scratch, and retained the source SHA-256. Sampled worker physical footprint had already reached 12.28 GiB. Use this evidence for cancellation during inference. Cancellation during decode, remux or publication and forced app termination remain separate cases.
- The offline Python regression suite passed **106 tests** in 37.37 s on this checkout. The benchmark suite used real model passes for the explicitly identified MPS runs. The product’s actual AVAudioEngine graph, SwiftUI queue, packaging and subjective listening are later acceptance steps.

## Native transport feasibility

A disposable, optimized Swift probe used one AVAudioEngine and two AVAudioPlayerNodes in offline manual rendering mode, in 512-frame blocks. The two players received opposite-polarity copies of the same deterministic stereo signal. Their sum was exactly zero in the first half of each 30 s render. After muting one player and allowing mixer smoothing to settle, the other matched its reference sample-for-sample. This passed at 44.1, 48 and 96 kHz. The sandbox could not instantiate the player Audio Unit. The identical binary passed with host Core Audio access. This establishes alignment of prepared buffers on one graph. Actual device latency, seeks, click-free ramps, underruns and listening remain app tests.

## Hardware qualification in the implementation plan

| Decision to revisit | Run on the M2 Max | Evidence required before changing the default |
| --- | --- | --- |
| Concurrent preview admission | Packaged whole-show export with/without one short preview, across source rates, free memory and typical volumes | Compare latency, export slowdown, peak combined footprint, swap change and dropout/cancel behavior against isolated runs. Preserve export completion and usable listening under pressure. |
| Player read-ahead and level matching | Loop and switch on speakers, headphones and after device changes, near the beginning, middle and end of a real show | Time to both aligned buffers, first audible frame, continuity at switch and loop, loudness-match availability, and human acceptance. |
| Whole-show support | Full exports at intended maximum duration and source rate, all applicable transforms and real delivery formats | Verify input/output identity, frames and sync, available scratch, physical footprint through final encode, source preservation and recovery. |
| Swift/Accelerate or Core ML replacement | Same assets, pinned model, stage settings, chunk schedule, isolation and paired workload | Compare complete workflows for latency, throughput and memory. Require parity and level-matched listening around seams before switching. |

## Swift-native framework probes

**December 4, 2026** · M2 Max with AC power, macOS 27.2.1, Xcode 27.2,
and FFmpeg 9.1. These were disposable optimized Swift tools and synthetic
fixtures, alongside one existing music fixture for loudness. They measure
specific candidates ahead of the app's [native engine work](MACOS_NATIVE_ENGINE_PLAN.md#native-framework-improvements-to-qualify).
A GPU-heavy task was running during this first round. Its exact activity
was unavailable for those samples. Use the [instrumented timing recheck](#framework-timing-recheck) for performance decisions.

### Accelerate FFT calls

Compared individual `vDSP_fft_zripD` calls with one `vDSP_fftm_zripD` call
over 90 prepacked double-precision real signals. This approximates the
number of half-overlapped stereo windows in one second of Balance
analysis. Both configurations reused a transform setup. Copying input
and packing windows were outside the timer. Medians are from 60
alternating pairs per FFT length after a warm-up.

| FFT length | Individual calls | Batched | Maximum absolute difference |
| --- | ---: | ---: | ---: |
| 2,048 | 311.54 µs | 301.71 µs | 0 |
| 4,096 | 574.08 µs | 546.33 µs | 0 |

The first round showed a 3–5% reduction in isolated FFT time. That
advantage did not reproduce consistently. Measure packing, windowing,
cross spectra, block reuse, storage and end-to-end Balance before
choosing a path. [Apple multiple-signal FFTs](https://developer.apple.com/documentation/accelerate/performing-fourier-transforms-on-multiple-signals)

### Sample-rate conversion to 44.1 kHz

Generated 12 s stereo float WAVs at 48 and 96 kHz. The first eight seconds
carried 1 and 20 kHz in the left channel and a single out-of-band tone in
the right channel. The out-of-band tone was 23.4 kHz at 48 kHz and 30 kHz
at 96 kHz. Measured the 20 kHz amplitude and aliased component over
seconds 2–6 relative to their input tones. Both channels had a signed
impulse at 9 s. FFmpeg used `aresample` with either its defaults or
`filter_size=64`. The Apple probe converted with `AVAudioConverter`
Normal or Mastering at quality 127, in blocks up to 4,096 output frames.
Wall time includes process startup, WAV read and WAV write. Medians
come from five timed runs with warm filesystem caches and alternating
order after a warm-up.

| Input | Converter | 20 kHz amplitude change | Folded tone relative to input | Median wall |
| --- | --- | ---: | ---: | ---: |
| 48 kHz | FFmpeg default | −1.28 dB | −25.53 dB | 46.84 ms |
| 48 kHz | FFmpeg `filter_size=64` | −0.09 dB | −90.74 dB | 48.59 ms |
| 48 kHz | Apple Normal | −8.05 dB | −140.14 dB | 21.89 ms |
| 48 kHz | Apple Mastering | 0.00 dB | −162.01 dB | 154.46 ms |
| 96 kHz | FFmpeg default | −1.28 dB | −99.68 dB | 49.92 ms |
| 96 kHz | FFmpeg `filter_size=64` | −0.09 dB | −122.46 dB | 62.09 ms |
| 96 kHz | Apple Normal | −7.08 dB | −136.82 dB | 24.73 ms |
| 96 kHz | Apple Mastering | 0.00 dB | −185.19 dB | 285.61 ms |

Each output contained 529,200 stereo frames. The 1 kHz amplitude matched
to the reported precision and the 9 s impulse peaks appeared at the
expected indices in both channels. The fold values measure one tone per
rate and do not establish broadband rejection. The formats and impulse
position were deliberately simple. Seek phase, AAC edits, converter
drain and audible differences on music still need workflow tests.
[Apple sample-rate conversion](https://developer.apple.com/documentation/technotes/tn3136-avaudioconverter-performing-sample-rate-conversions) ·
[FFmpeg resampler](https://ffmpeg.org/ffmpeg-resampler.html)

### De-essing context

Ran the existing Python de-esser against the 48 kHz voiced bed and
seeded treble-noise fixtures in the test suite. Inserted one event from
3 to 5 s in an eight-second stereo fixture. Kept 3.1–3.6 s and compared
the whole source with preview inputs using one or three seconds of
decoded context on either side. Measured 5–9.5 kHz energy over
3.25–3.35 s. This test isolates de-essing from EQ fitting and Apollo.

| Input presented to the detector | Events in kept span | Band change |
| --- | ---: | ---: |
| Entire eight-second fixture | 1 | −2.00 dB |
| Preview plus 1 s of context per side | 0 | 0.00 dB |
| Preview plus 3 s of context per side | 1 | −2.00 dB |

This fixture identifies a preview-context difference in the current
pipeline. It gives the Swift port a concrete follow-up after parity.
[Seeded test fixtures](../tests/cli/test_equalization.py) ·
[De-essing implementation](../audio_repair/deessing.py)

### Music Understanding and true peak

Compared the macOS 27 file-based `MusicUnderstandingSession` loudness
analysis with FFmpeg `ebur128`. FFmpeg was run both with and without
true-peak estimation. Each timing is a median of three warm-filesystem
fresh-process runs. The Apple and FFmpeg true-peak runs were interleaved.
The Apple tests used host media services after the sandboxed executable
returned `invalidAsset`. The streaming PCM API was outside this probe.

| Input | Apple integrated | FFmpeg integrated | Apple peak | FFmpeg true peak | Wall time, Apple / FFmpeg loudness only / FFmpeg with true peak |
| --- | ---: | ---: | ---: | ---: | ---: |
| Synthetic 12 s stereo PCM | −4.41 LUFS | −4.4 LUFS | −6.02 dB | −6.0 dBTP | 217 / 70 / 131 ms |
| 120 s music fixture | −14.51 LUFS | −14.5 LUFS | −2.72 dB | −0.9 dBTP | 393 / 111 / 615 ms |
| Tapered 4 s intersample fixture | +3.12 LUFS | +3.1 LUFS | −2.42 dB | +0.6 dBTP | 240 / 37 / 54 ms |

The intersample fixture used a 48 kHz stereo sine at one quarter the
sample rate, with 45° phase offset, amplitude 1.07 and tapered ends.
The largest discrete sample measured −2.423 dBFS. This trial supports
keeping FFmpeg for true peak and the current faster loudness-only
preview route. Further tests can evaluate incremental delivery without
opening a second decoded file.
[Apple loudness result](https://developer.apple.com/documentation/musicunderstanding/loudnessresult) ·
[EBU loudness test set](https://tech.ebu.ch/publications/ebu_loudness_test_set)

### Framework timing recheck

Repeated the three timing probes on the same M2 Max on December 4.
The first repeat started with a busy GPU. A second started after five
consecutive 0% driver samples. A third checked reproducibility. Sampled
IOAccelerator Device Utilization about every 1.5 seconds and at phase
boundaries. The figures are whole-device samples and include work from
any app or system service. The second run stayed at 0% through FFT, with
values of 0–21% later in the run. GPU values during the first and
third runs were 0–45% and 0–30%, respectively. Reported system
memory free percentage was 74–77% across the three runs. These are
comparisons at observed load levels. They cannot isolate the causal
effect of the background GPU job.
[Raw timings and host samples](benchmarks/m2-max-framework-recheck-2026-12-04.json)

**FFT.** Each set used five fresh processes, each repeating the original
60 alternating pairs. The median paired advantage was below 1% in each
set and some individual runs favored separate calls. FFT output still
matched exactly. The earlier 3–5% advantage should carry no weight in
choosing the kernel.

| Size | First repeat, individual / batch | Lower-load start, individual / batch | Third repeat, individual / batch |
| --- | ---: | ---: | ---: |
| 2,048 | 226.50 / 227.96 µs | 218.08 / 217.42 µs | 228.75 / 225.46 µs |
| 4,096 | 505.58 / 500.79 µs | 480.71 / 480.42 µs | 497.50 / 500.08 µs |

Values are medians of the five independent process medians for each mode.

**Resampling.** Each set used seven measured fresh-process trials per
rate and converter, in alternating order after a warm-up. Ranges below
are the lowest and highest medians from the three sets.

| Converter | 48 → 44.1 kHz | 96 → 44.1 kHz |
| --- | ---: | ---: |
| FFmpeg default | 39.64–43.47 ms | 44.33–46.62 ms |
| FFmpeg `filter_size=64` | 43.64–44.23 ms | 56.14–59.77 ms |
| Apple Normal | 21.67–23.85 ms | 23.12–26.04 ms |
| Apple Mastering | 151.79–153.11 ms | 278.07–286.92 ms |

Passband and fold measurements reproduced to the original precision,
with all 529,200 output frames and both impulse positions preserved.
Apple Mastering took roughly 3.5–3.8× FFmpeg default at 48 kHz and
6.2–6.3× at 96 kHz. The larger FFmpeg filter added about 2–10% at
48 kHz and 26–29% at 96 kHz against the same-run defaults. These are
12-second conversion comparisons. Whole-show cost and whether the
difference matters on real recordings remain release tests.

**Loudness.** Each set used seven timed fresh processes for each meter
and fixture after warming up. On the 120-second track, medians ranged
from 271 to 294 ms for Music Understanding, 109 to 112 ms for FFmpeg
loudness only, and 577 to 593 ms for FFmpeg including true peak.
The integrated values and intersample peak comparison reproduced.
Keep FFmpeg's loudness-only and true-peak measurements distinct when
comparing these APIs.

## Native Swift worker validation

The native and Python workers received the same stereo PCM MOV in each
pair. The fixture repeats the 18-second Balance test signal and includes
stable and returning-shift passages. Restore was off. Times include
a fresh worker, the source timing check, decode, Balance, 24-bit FLAC
encoding, complete verification and publication. The comparison tool
verifies the output digest and probes decoded excerpts from both outputs.
Scratch and process-tree memory values are sampled peaks. They are
separate from the worker's recorded peak RSS.

The first native two-hour run exposed excess memory and scratch use.
The revised worker reads interleaved PCM into bounded buffers and scans
the final decoded stream through a pipe. It verifies every sample and
frame while avoiding a second whole-show PCM file in scratch.

### Export measurements

| Workload | Swift wall time | Python wall time | Swift peak worker RSS | Python peak worker RSS |
| --- | ---: | ---: | ---: | ---: |
| 90 seconds at 48 kHz, three alternating pairs | 1.29 s median | 1.50 s median | 10.0–10.5 MiB | 96–121 MiB |
| Two hours at 48 kHz, two alternating pairs | 80.74 s median | 87.57 s median | 13.8–14.3 MiB | 115–138 MiB |
| Two hours at 96 kHz | 163.40 s | 216.12 s | 14.3 MiB | 225 MiB |
| 90 seconds at 48 kHz with Balance and Auto EQ enabled, three alternating pairs | 2.45 s median | 2.35 s median | 23.6–24.1 MiB | 236–250 MiB |

The two-hour Swift result is the fixed-buffer follow-up. The paired Swift
run before that change took 164.94 s and used 1.18 GiB peak worker RSS.
Both Swift deliveries had the same SHA-256, with all 691,200,000 stereo
frames at 96 kHz. The Python output and the paired Swift output differed by
at most one 24-bit step in four checked excerpts. Sampled scratch peaked
at 12.67 GiB for the final Swift run and the paired Python run. The first
Swift implementation used 17.82 GiB because it wrote a separate decoded
verification file. The final Swift process tree peaked at 22.9 MiB
physical footprint. GPU utilization and swap were recorded with the
timings, and conditions varied across processes. At 48 kHz, both
two-hour runs retained 345,600,000 stereo frames and used about
6.63 GiB of scratch per export. The four inspected excerpts in each
pair differed by at most one 24-bit step.

The combined EQ fixture produced the same fitted band and 25 de-essing
events in both workers. The sampled FLAC excerpts were identical. The
Swift path took about 0.10 s longer on that workload and used roughly a
tenth of the worker RSS. In five alternating fresh-worker audition pairs
on a 14-second excerpt, median Original and Preview ready times were
0.21 s and 0.68 s for Swift, compared with 0.22 s and 0.62 s for Python.
These timings stop at the worker events. They leave the application and
audio device's contribution for the manual playback check.

[Raw measurements](benchmarks/m2-max-native-worker-2026-12-04.json) ·
[Benchmark script](../script/benchmark_native_worker.py)

Condition checks also include seeded Python/Swift PCM comparisons at
44.1, 48 and 96 kHz, multi-track Matroska preservation, publication
recovery and Finished listening. The pinned Apollo model passed the
real-model comparison across a chunk seam on MPS. The Swift suite
also checks the identity-model schedule at the exact chunk and hop
boundaries. GUI listening, bundled media tools and a clean-install
test are part of release qualification.
