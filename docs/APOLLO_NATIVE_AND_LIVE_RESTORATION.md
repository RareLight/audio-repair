# Native Apollo inference and live audio restoration

December 4, 2026 · Apple Silicon M2 Max, 32 GiB · macOS 27.2.1

## Apollo inference can run without Python

The Swift proof of concept loaded the original Apollo weights
as a compiled Core ML model, processed a stereo music excerpt on the M2 Max,
and returned the original frame count with a peak sample difference of
`3.43e-6` from PyTorch/MPS. With a fixed eight-second request shape and
the app's macOS 14 target, the Swift probe took about 1.14–1.29 seconds
for warm prediction plus the two transforms, at roughly the same measured
process footprint as PyTorch/MPS. Whole-show throughput, memory and
listening parity are release qualification items. The native Xcode scheme
now runs Core ML, and the reference scheme remains available for comparison.
[Build and test](MACOS_APP_TESTING.md)

The [existing Swift worker](../macOS/Sources/AudioRepairCore/Engine/Apollo.swift)
already manages 44.1 kHz stereo PCM, model requests, six-second chunks,
one-second overlap, one second of real context on each side, and the splice.
A native model runner can use the same boundary and keep the current playback,
queue and export contracts. With Apollo packaged as a model asset, FFmpeg
would be the remaining external processing runtime.

### Where the Swift and Core ML boundary falls

1. Swift prepares the same centered, reflected windows with the reference
   periodic Hann and exact 882-point FFT at a 441-sample hop. On the tested
   stack, Apple MPSGraph produced a spectrogram identical to PyTorch/MPS.
2. Core ML runs the original 16.54-million-parameter network in Float32.
   The export takes separate real and imaginary tensors with shape
   `[2, 442, T]` and emits `[2, 2, 442, T]`. It keeps Apollo's two independent
   channel examples in the batch. The flexible export accepts 2–801 time
   frames, with 801 exercised on music and nine exercised on a short probe.
   A fixed 801-frame export covers the common long-show request, including
   the worker's existing padding. Requests for recordings at or below six
   seconds preserve their shorter model context and need separate coverage.
3. Swift reconstructs audio using an exact-length 882-point inverse transform
   with Accelerate, the matching synthesis window and overlap normalization.
   The existing Swift worker would keep responsibility for seams between
   model requests.

Core ML Tools rejected the original waveform graph when TorchScript handed
it a `complex64` slice. Exporting the spectral network required real-valued
tensor arithmetic and replacing a transpose shorthand with the equivalent
explicit operation. The checkpoint stayed the same. Python and Core ML
Tools are needed to make the artifact in this workflow. A deployed `.mlmodelc`
loaded through Swift requires neither Python nor PyTorch. Both the source
model package and the compiled model occupied about 65 MiB each. The public
checkpoint card carries CC BY-SA 4.0. Record the source checkpoint revision,
digest, converter version, model digest and redistribution terms before
shipping an artifact. [Apollo model card](https://huggingface.co/JusperLee/Apollo) ·
[Core ML Tools 9.0](https://github.com/apple/coremltools/releases/tag/9.0) ·
[PyTorch 2.11 MPS FFT implementation](https://github.com/pytorch/pytorch/blob/v2.11.0/aten/src/ATen/native/mps/operations/FastFourierTransform.mm)

### Measurements on the M2 Max

The fixture was the first eight seconds of a public Apollo stereo demo at
44.1 kHz (`352,800` stereo frames, `801` spectral frames), available in the
local checkout at `media/smoke-tests/input-12.wav`. The runs were
sequential and used the pinned checkpoint with PyTorch 2.11.0 and Core ML
Tools 9.0. The converter warns that it has tested PyTorch only through 2.7.
`Signal-to-difference` is the level of the PyTorch waveform relative to the
level of the sample residual. It measures implementation agreement.

| Route | Timed operation, three calls | Model load | Process peak footprint | Signal-to-difference vs PyTorch/MPS |
| --- | ---: | ---: | ---: | ---: |
| PyTorch/MPS, two processes | 1.61–2.53 s, waveform in/out | Untimed | 6.42 GiB | Byte-identical repeats |
| Swift with flexible Core ML, macOS 14 target | 1.89–2.03 s, model only | 8.90 s | 7.91 GiB | 124.77 dB |
| Swift with flexible Core ML, macOS 15 target | 1.89–2.09 s, model only | 10.63 s | 7.95 GiB | 124.77 dB |
| Swift with fixed Core ML, macOS 15 target | 1.59 s first, 0.93 s next two, model only | 1.25 s | 6.45 GiB | 124.77 dB |
| Swift with fixed Core ML, macOS 14 target, two processes | 1.43–1.49 s first, 0.93–1.08 s subsequent, model only | 1.27 s initial run, 0.02 s recheck | 6.45 GiB | 124.77 dB |

The Swift probe measured an additional 0.20 s for analysis and synthesis in
these runs. It times model loading, prediction and transforms separately and
excludes some tensor copy and I/O work. Footprint is macOS `time -l` process
peak, including setup and diagnostic work. Running the fixed macOS 14
asset before and after the PyTorch recheck confirmed the clip-scale
advantage. Startup time can vary across process launches, and the harnesses
measure different work. Whole-show speed and app-wide RAM need a shared
end-to-end harness. The Core ML runs allowed CPU and GPU. Per-operation
placement and Neural Engine suitability remain unmeasured. A CPU-only flexible export terminated
abnormally on the eight-second input after 62 seconds with 11.16 GiB maximum
resident set size. A brief 80 ms CPU-only probe succeeded.

The forward transform mattered more than expected. A Swift Accelerate FFT
implementation using Bluestein was within about 129 dB of the reference
spectrum, but the resulting waveform agreed with PyTorch/MPS by only 64 dB.
Feeding the exact reference spectrum into Core ML produced 124.77 dB
agreement. The native MPSGraph forward transform reproduced the reference
spectrum exactly on this fixture and recovered the same 124.77 dB result.
The inverse Accelerate transform alone reproduced the PyTorch waveform from
its predicted spectrum at 127.85 dB. Preserve the reference Hann coefficients,
padding and transform arithmetic when reproducing the MPS path. The
[measurement record](benchmarks/m2-max-apollo-coreml-2026-12-04.json) includes
the timing samples and diagnostic comparisons. The local test sources and
logs are in `build/apollo-coreml-spike/`.

### Follow-up gate for a shipping engine

1. Start with the fixed 801-frame asset for normal app requests and test
   how to cover short recordings with their original context and frame count.
   Use the current app's macOS 14 target unless a measured benefit justifies
   a newer optional route. Test the actual oldest supported OS and a
   lower-memory Apple Silicon Mac. Confirm compute placement and first-use
   specialization with Apple's Core ML tools. Core AI is a separate macOS 27
   experiment. MLX Swift would require a larger port of Apollo's learned
   layers and weight mapping. [Core ML profiling](https://developer.apple.com/documentation/coreml/analyzing-a-core-ml-model-s-performance-in-xcode) ·
   [Core AI conversion and profiling](https://developer.apple.com/videos/play/wwdc2026/324/) ·
   [MLX Swift](https://github.com/ml-explore/mlx-swift)
2. Run both engines through the same worker harness with short input,
   nonaligned tails, seam transients, left/right asymmetry and several real
   passages. Add a whole show through the existing queue and measure cold
   preview time, steady throughput, combined footprint, preview/export
   contention, cancellation and offline launch. Use level-matched listening
   for the retained recordings and verify sample count and time origin.
3. Promote a single native Restore route only after the tests establish an
   acceptable footprint and user-visible latency in exchange for the
   simpler runtime. Model loading, cache and cancellation belong in the
   existing worker path so the GPU work stays out of the UI process.

## Additional repairs for live stereo material

Codec restoration, automatic EQ and stereo balance address distinct
problems. The most useful new candidates target an audible defect while
keeping one stereo show as the deliverable. Native integration effort and
audio quality are separate decisions.

| Candidate | What it could improve | Swift fit and evidence |
| --- | --- | --- |
| **SCNet with CrowdioSet and PaRIRset** | Nearby audience events and ambiences obscuring the performance | First listening candidate. The authors provide a stereo `noisy` checkpoint with an audience estimate, and a `noisyrev` variant trained with PA room responses. Their listening observations report that real sing-alongs were rarely isolated reliably. Use the research runtime for a local trial. Core ML conversion or a Swift/MLX port would follow a successful trial. Verify weight redistribution terms separately from the repo's MIT code. [Paper](https://arxiv.org/html/2607.27828v1) · [Author checkpoints](https://github.com/enricguso/guso_ismir26#models) |
| **Restore, Separate, Restore, stage 1** | Broader analog and acoustic degradation, including the study's simulated live recordings | The authors fine-tuned Apollo on several degradations, so a verified stage-one checkpoint could reuse the native export pattern. Stage one takes and returns a stereo mix. The reported task emphasizes stem metrics, and the linked public setup documents initialization and training but I did not find a downloadable fine-tuned stage-one checkpoint. Recheck availability or request weights before spending time on conversion. [Paper](https://arxiv.org/html/2610.08284v1) · [Setup and checkpoints](https://github.com/theMoro/music_source_restoration/blob/main/SETUP.md#2-pretrained-checkpoints) |
| **Demucs / HTDemucs** | Modest vocal, bass or drum rebalancing of a difficult show | There are existing Apple Silicon macOS 14 Swift entry points. `StemCore` implements Demucs-family models in MLX Swift and documents a local MLX/Xcode build requirement. `demucs-swift` offers a packaged Swift SDK with Rust/Metal inference. Standard Demucs stems are instruments and vocals. Trial a modest change to one aligned stem at a time and keep a single stereo output. Neither port was run for this investigation. [MLX Swift port](https://github.com/ericlewis/swift-demucs-mlx) · [Swift SDK](https://github.com/SplitFireAI/demucs-swift) · [Upstream Demucs](https://github.com/facebookresearch/demucs) |
| **Music-trained denoising** | Persistent hiss or broadband noise on genuinely noisy recordings | MusicFilterNet-MS is a better research fit than speech denoisers. Its authors describe music-specific models and export work. A redistributable stereo checkpoint and native runtime parity were unverified. MusicECAN's published inference averages channels to mono. Speech models such as DeepFilterNet are better candidates for isolated spoken material than for the whole show. [MusicFilterNet-MS](https://arxiv.org/html/2607.12872v1) · [MusicECAN inference](https://github.com/slliugit/slliugit.github.io/blob/main/inference.py) · [DeepFilterNet](https://github.com/Rikorose/DeepFilterNet) |
| **SonicMaster** | More general de-reverberation, clipping, tone and dynamics repair | The authors publish stereo examples and a long-audio path. The inference code separately depends on a gated Stable Audio Open autoencoder, and a native port would need multiple model pieces plus long-file validation. Use the samples to inform listening criteria if broad restoration becomes a priority. [Model and examples](https://huggingface.co/amaai-lab/SonicMaster) · [Autoencoder and terms](https://huggingface.co/stabilityai/stable-audio-open-1.0) |

Apple's Music Understanding and Sound Analysis are useful for locating
sections or suggesting passages with relevant sounds for an A/B check.
They provide analysis rather than repaired audio. Logic Pro ships Stem
Splitter, and no documented public API for that feature was identified.
[Music Understanding](https://developer.apple.com/documentation/musicunderstanding) ·
[Sound Analysis](https://developer.apple.com/documentation/soundanalysis/) ·
[Logic Pro Stem Splitter](https://support.apple.com/guide/logicpro/lgcp61bae908/mac)

### DSP controls and listening trials

Use a targeted DSP control for hard clips, clicks, steady hum or hiss before
trying a learned repair. FFmpeg 9.1 is already available in the worker. In a
6.53 s synthetic degradation check on a stereo music fixture, default
`adeclip` dropped signal-to-error from 27.07 dB to 21.84 dB and altered the
clean control. Default `afftdn` improved a white-noise example by 0.05 dB
after alignment and shifted it by 1,102 samples (25 ms), despite preserving
frame count. These defaults failed to demonstrate useful improvement on
this example. Any tuned repair needs clean controls, stereo image checks
and explicit timeline validation. [FFmpeg audio filters](https://ffmpeg.org/ffmpeg-filters.html#adeclip)

For audience attenuation, start with short passages where a cough, nearby
talker or room ambience is clearly audible. Test subtracting a modest,
stereo-linked amount of the aligned audience estimate from the original
mix. Audition it with the established audio-only A/B, including clean
controls, sung choruses, cymbals, applause transitions and quiet intros.
Listen for lead-vocal loss, image movement and unstable ambience. Only a
clear benefit on several real shows warrants a native port and a single
optional repair in the current workflow. Test previews outside the full
processing queue and retain comparison to the finished whole-show render.
