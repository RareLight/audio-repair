# Build and test Audio Repair on macOS

Open [AudioRepair.xcodeproj](../AudioRepair.xcodeproj), choose the shared
**AudioRepair** scheme and **My Mac**, then press **Command-R**. The project
builds for Apple Silicon and has a macOS 14 deployment target. It was built
with Xcode 27.2. It has no remote Swift package dependencies and uses ad hoc
signing for development.

From the checkout, `./script/build_and_run.sh` builds and opens the native
Debug app. It uses `/Applications/Xcode.app` when `xcode-select` points at the
Command Line Tools. Set `DEVELOPER_DIR` to select another Xcode.

## Native engine setup

**AudioRepair** runs the embedded Swift worker in Xcode and when the app
is launched directly. Install
FFmpeg and FFprobe locally or set `AUDIO_REPAIR_MEDIA_TOOLS` in the scheme
to the directory containing both executables. Inspection, Original
listening, Balance, Auto EQ, delivery and recovery can run with the Apollo
model files absent. Restore runs Apollo in the Swift worker using Core ML,
MPSGraph and Accelerate. The worker finds prepared model files under the
selected workspace at `models/apollo-coreml-v1`. Use
`AUDIO_REPAIR_APOLLO_MODELS` in the scheme to point at another directory.
Stem Balance uses the Swift/MLX helper and verified HTDemucs weights at
`models/demucs-mlx-v1`. The scheme variable `AUDIO_REPAIR_DEMUCS` can
point to another prepared directory.

## Xcode warning about worker stripping

Xcode may report `not stripping binary because it is signed` while
embedding `audio-repair-worker`. The copy step received a signed
executable. The app target signs the embedded worker and then the app.
Keep **Code Sign On Copy** enabled.

On December 4, 2026, the Debug app and its embedded worker passed strict
signature verification. A local Release archive stripped the worker
target before signing, then emitted the same warning during the copy.
The archived app and worker passed strict signature verification, the
worker's dSYM UUID matched, and the archived worker inspected a stereo
fixture successfully. The warning requires no build setting change for
local builds. Developer ID signing and notarization are separate release
checks. [Apple's Xcode build settings](https://developer.apple.com/documentation/xcode/build-settings-reference) ·
[Apple's nested signing guidance](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html)

## Local worker setup

The Xcode build records the checkout path and searches for FFmpeg and
FFprobe in the usual Homebrew and system paths. You can select another
workspace in **Audio Repair → Settings**. See the [Apple Silicon setup guide](MACOS_ARM64.md)
for preparing the separate Python environment used by model preparation and reference tests.

For a fresh workspace, prepare Apollo once from that Python environment.
Select the full Xcode development directory if the machine defaults to
Command Line Tools. Preparation verifies the official pinned checkpoint and
compiles both model shapes for macOS 14. The native app reads the resulting
local files and runs Restore offline.

```sh
.venv/bin/python -m pip install 'coremltools==9.0'
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  .venv/bin/python script/prepare_apollo_coreml.py
```

The generated model assets occupy about 130 MiB and are ignored by Git.
Use `--output` to provision a different directory. On this development
checkout, the model assets are already prepared for Xcode validation.

For Stem Balance in a fresh workspace, prepare the pinned helper and
weights once with `bash script/prepare_demucs_mlx.sh`. The script selects
an installed Xcode with the Metal Toolchain, or you can set `DEVELOPER_DIR`.
The resulting local helper runs offline. It is already prepared in this
development checkout. **Stem Balance** has separate Vocals, Drums, Bass
and Other sliders from −12 to +12 dB in 1 dB steps. Each starts at +0 dB.
Change as many sliders as the recording needs. The worker separates each
audio window once and mixes in the requested gain changes. **Reset Gains**
returns all sliders to +0 dB, which skips Stem Balance.
[Stage order and design](MACOS_DEMUCS_PIPELINE_PLAN.md)

## A first pass through the app

1. Add a stereo show and select it. On video, choose audio-only FLAC if the
   inspector shows a preservation blocker.
2. Turn off Restore and turn on Balance for an offline check. Move the
   scrubber or enter a timestamp and save the passage. Render Preview and
   switch between Original and Preview while it plays.
3. Turn on Restore, render Preview on a passage with audible codec damage,
   and switch during playback. Export the show and compare the same section
   on Original and Finished. Check an early passage, one in the middle, and
   one near the end. Try a short stereo file as well as a full show.
4. Start processing the included items. Hold a second show to keep it out
   of the batch. Select the held show and request a preview during the
   export. The current development admission policy defers simultaneous
   machine-learning preview and export requests and prioritizes export during sustained
   memory pressure.
5. After export, play Finished from the verified delivery. Jump to a saved
   passage or a late timestamp. Reopen the app and repeat the comparison
   from the saved queue.
6. Try **Queue Again** and verify that the first delivery remains in place.
   Stop a batch during processing and check that unstarted items return to
   Ready.
7. With zero or one item in the queue, press **Command-Q** and verify that
   the app quits without confirmation with either setting for **Reopen queue
   on next launch**. With one item, launch again and verify that the setting
   determines whether the item reappears. With two or more items, check that
   the confirmation still offers the checkbox and reflects the saved setting.

The app reads the selected stereo track from either audio or video and
plays audio only. The preview is a passage-scale estimate. Full export
reanalyzes the whole show from the source. Finished playback reads the
actual export. If the worker cannot prove alignment, either available side
can play alone.

Expand **Run Stats** on a finished item for elapsed export time through
verification and peak resident memory (RSS) of the repair worker. The
memory figure covers the worker process, including resident Apollo memory
when the Swift worker uses Restore. Child processes and total GPU or system
memory are outside its scope. Swift runs also show their engine in the
disclosure. Measurements are saved with new exports and reopen with the queue.

## Automated checks

The SwiftPM core tests cover PCM bounds beyond 4 GiB, FFT scaling, exact
time arithmetic, recipe routing, Apollo chunk seams, and the worker
protocol. To run the native/reference media comparisons against a locally
built executable:

```sh
swift test --package-path macOS
swift build --package-path macOS -c release
AUDIO_REPAIR_NATIVE_WORKER="$(swift build --package-path macOS -c release --show-bin-path)/audio-repair-worker"   .venv/bin/python -m unittest -v tests.cli.test_native_worker
```

The reference comparison uses the local Python environment to generate
fixtures and check PCM. Its conventional Swift requests deliberately leave
Apollo unavailable. To also run the real-checkpoint tests for native
preview, export and PyTorch parity, set `AUDIO_REPAIR_APOLLO_MODELS` to the
absolute path of `models/apollo-coreml-v1` and run on a Mac with GPU access.
Use `AUDIO_REPAIR_DEMUCS` to include the real-model Stem Balance cases.

In Xcode, **Command-U** runs the Swift Testing core tests and the macOS
XCTest workflows. They use disposable 48 kHz stereo recordings and queues.
The whole-show and Compare Settings tests use the embedded Swift worker and FFmpeg.
macOS can request authentication when the UI runner starts. Select **AudioRepairCoreTests**
in Xcode's Test navigator to run the Swift core checks alone. To run the
Python suite separately, use `.venv/bin/python -m unittest discover -s tests`.

### UI refinement checks

Run the **AudioRepair** scheme. The [UI refinement plan](MACOS_UI_REFINEMENT_PLAN.md)
describes the expected behavior and the order of changes.

1. Render a preview, open **Compare Settings** from Playback Options, and edit B.
   Move to another passage and render **A and B**. Listen to A, then apply
   **Use B Settings** and verify that the queued repairs reflect B. Repeat and
   use **Cancel Comparison** to confirm the queued settings stay as they were.
2. Play while resizing to the minimum window size with a wide sidebar. Verify
   that the player and batch action stay visible, that changing the layout keeps
   the same take playing, and that keyboard focus stays with the same control.
   Try long recording and destination names and check the playback and gain
   controls with VoiceOver.
3. Expand **Stem Balance**, adjust two gains, and check the summary when
   collapsed. Expand **Delivery** and choose an explicit file in another folder.
   Check that the collapsed summary follows the explicit folder, then the queue
   folder or original folder after clearing the override.
4. Process the show and expand **Run Details**. Spot-check the finished audio at
   several passages. Move the finished file within the same volume, jump to
   another passage, and verify that Original still plays. Use **Locate Output…**
   to select the moved file and verify that aligned switching returns.

### Timeline and strength checks

1. In **AudioRepair**, render a 30-second preview well into a show. Scrub
   from 00:00 to 00:30 while playing and paused, including the right edge. Switch
   takes and test Loop. Use the whole-show timeline to select a new passage.
2. Switch among the three preview display icons. Select Spectrogram on Preview,
   then switch to Original as soon as the first plot appears. Check that Original
   shows render progress or displays its completed plot. Switch to Waveform and
   back. Scroll over the plot to zoom around the pointer. Verify that switching
   takes and plot modes keeps the zoom and that clicking still seeks to the time
   under the pointer. Use **Reset Zoom** to restore the full passage. At the
   minimum window size, check access to the repair controls. Check the icon
   names and both scrubbers with VoiceOver and the keyboard.
3. Expand **Repair Strength** with Balance and Auto EQ enabled. Start at Regular
   and audition Min and Max on a passage with audible drift or harshness. Render
   again after each change. Verify **Previous settings** stays visible until the
   new render and that Compare Settings isolates its B draft.
   Confirm that Repair Strength and Stem Balance expand immediately and their
   sliders align to the leading edge in the recording view and Settings.

[Implementation and M2 Max timings](MACOS_TIMELINE_AND_STRENGTH_PLAN.md)

### Native Apollo validation on the M2 Max

The signed Release worker rendered a 12-second preview in 4.15 seconds.
Its complete two-minute stereo fixture export took 30.82 seconds, compared
with 50.19 seconds for the offline PyTorch/MPS reference. The native and
reference processes peaked at 6.46 GiB and 7.43 GiB of physical footprint,
respectively. Both deliveries retained all 5,292,000 frames at 44.1 kHz,
with a peak sample difference of `7.15e-7`. Finished comparison prepared
aligned takes at the start, middle and end. Cancelling during native
inference and recovering the journal removed scratch and left no delivery.
These are single sequential command-line runs on the demo fixture. Xcode
listening on representative shows remains the manual validation step.
[Raw run](benchmarks/m2-max-apollo-native-worker-2026-12-04.json)

### Earlier application validation

The first SwiftUI app smoke test, using the Python worker, passed Balance preview, A/B switching,
whole-show export, saved-position restore on reopening, and Finished
playback past its first read-ahead block. A short offline Apollo test on
the M2 Max used MPS for preview and export. Its delayed 48 kHz AAC source
produced a 44.1 kHz FLAC with matching source and finished excerpt lengths
near the start, middle, and end. The preservation check correctly blocked
MKV for that fixture because the audio starts after the video.

For the Python worker on the M2 Max, one end-to-end Balance export of a synthetic two-hour 96 kHz
stereo MOV took **186.5 seconds** with an observed **12.03 GiB** peak scratch
occupancy. Both float intermediates exceeded 4 GiB and used RF64. The 24-bit
FLAC retained all **691,200,000 stereo frames** at source rate. The measured
trim in the test shift was **2.606 dB**, with unity in the stable passage.
The worker completed its full output scan, and both source and published
checksums verified. The timing covers the worker export and its verification.
[Raw run](benchmarks/m2-max-96khz-app-worker-2026-11-29.json)

The app is a workspace-backed development build. It is ready for testing in
Xcode with local dependencies. Signed distribution with a bundled runtime,
clean-account validation, physical audio-device checks, and repeated
packaged-app performance qualification remain release work. See the
[implementation plan](MACOS_IMPLEMENTATION_PLAN.md) and the
[M2 Max baseline measurements](M2_MAX_VALIDATION.md).
