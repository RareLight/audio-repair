# Build and test Audio Repair on macOS

Open [AudioRepair.xcodeproj](../AudioRepair.xcodeproj), select **AudioRepair** and **My Mac**, then press **Command-R**. The Apple Silicon development build targets macOS 14 or later and uses ad hoc signing. Xcode 27.2 is the verified local toolchain. From the checkout, `./script/build_and_run.sh` also builds and opens the Debug app.

## Runtime setup

Install FFmpeg and FFprobe with `brew install ffmpeg`. The Swift worker searches Homebrew and standard system paths. Set `AUDIO_REPAIR_MEDIA_TOOLS` in the scheme to a directory containing both executables to select another installation.

**Restore** and **Stem Balance** require local model assets. With those controls off, Balance, Auto EQ, Manual EQ, Noise Reduction, waveform and spectrogram generation, ordinary playback, and export work with FFmpeg alone.

The app uses the checkout recorded by the Xcode build as the default model workspace. Select another workspace in **Audio Repair → Settings**, or set an explicit asset path in the scheme.

### Apollo Restore

Use an Apple Silicon Python 3.10–3.12 environment to convert the pinned official checkpoint. Provisioning checks its SHA-256 and compiles two Core ML models with Xcode. Restore then runs locally in the Swift worker.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements/apollo-conversion.txt
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  .venv/bin/python script/prepare_apollo_coreml.py
```

The default asset directory is `models/apollo-coreml-v1`. Use `--output` for a different destination and set `AUDIO_REPAIR_APOLLO_MODELS` to its absolute path. The conversion script reuses a complete installation. [Apollo provisioning](../script/prepare_apollo_coreml.py)

### Demucs Stem Balance

Run `bash script/prepare_demucs_mlx.sh`. Provisioning fetches the pinned Swift/MLX helper revision, builds it with Xcode's Metal toolchain, and verifies the downloaded HTDemucs assets. Set `DEVELOPER_DIR` to choose a specific Xcode installation. A local weights file can be supplied with `DEMUCS_PREPARED_WEIGHTS`.

The default asset directory is `models/demucs-mlx-v1`. Set `AUDIO_REPAIR_DEMUCS` to the absolute asset path to use a different installation. The helper and verified weights run locally after provisioning. [Demucs provisioning](../script/prepare_demucs_mlx.sh)

## Show workflow

1. Add audio or video and select its stereo track. Use the whole-show timeline to select a passage. Save timestamps you want to revisit.
2. Select the repairs for that show and click **Render Preview**. Edits to the active passage or repair settings refresh the preview automatically. On a wide window, use **Repair Inspector** in the toolbar to put advanced controls in a separate scrolling column. Switch between **Original** and **Preview** while playing. Use **Timeline**, **Waveform**, or **Spectrogram** to select the passage display. The preview progress indicator in the footer also tracks the visible plot. Scroll over a plot to zoom and use **Reset Zoom** to return to the entire passage. Scroll in the inspector to reach its controls, or elsewhere in the focused window to scroll the recording. Dragging the Whole Show playhead seeks through Original audio while the updated repair preview renders.
3. Click **Compare Settings** next to the audition controls after the preview is ready. A retains the queued recipe and edits render B automatically. Use **Use B Settings** to copy the current B recipe into the queue. **Cancel Comparison** returns to A.
4. Choose the delivery format and destination. **Delivery** offers 24-bit FLAC, floating-point WAV, or MKV video preservation. Timing warnings for MKV appear under the Delivery summary. If the underlying content already lines up, enable **Treat streams as already aligned** there. Process the queue and check that the finished MKV reports repaired audio timing. The override can align stream starts and rebuild the audio timeline by counting decoded samples.
5. Process included items. The export queue processes whole shows in sequence, with fresh analysis. Preview renders run separately and may wait for resources during an export.
6. After export, compare **Original** and **Finished** at several timestamps. Finished playback uses the published file. If either file moved, use the appropriate **Locate** action. If alignment cannot be verified, each available side can play independently. Expand **Run Details** to see elapsed export time and peak worker RSS.
7. With zero or one item, **Command-Q** quits without confirmation. With two or more items, a dialog offers the **Reopen queue on next launch** checkbox. The preference is on by default, is also available in Settings, and applies on the next launch. Turning it off clears the saved queue on launch.

### Repair behavior

The processing order is Restore → Stem Balance → Balance → Noise Reduction → EQ. The engine runs only enabled stages. Restore addresses codec damage. Stem Balance separates once per audio window and remixes the requested gains for Vocals, Drums, Bass, and Other. Each slider ranges from −12 to +12 dB and starts at +0 dB. Balance can run alone and can use a reference passage. Auto EQ includes de-essing where the detector finds an eligible event. Balance and Auto EQ each have five strength settings, with Regular as the default.

**Noise Reduction** is off by default. It uses FFmpeg's `afftdn` with a maximum reduction of 6 dB initially. For a recording-specific noise profile, place the start of the selected passage on an uninterrupted section of hiss, hum, or room noise, then choose **Noise Profile → Use Start of Passage as Noise Profile**. The app uses up to three seconds from that point. Choose **Clear Noise Profile** to use the built-in quiet noise floor. Listen to the result on soft music and reverb tails before exporting.

Choose **Noise Profile → Find Noise Profile…** to scan the selected track for steady, quiet sections. Listen to a suggested passage and inspect its waveform. **Prepare Comparison** lets you hear Noise Reduction alone on up to eight seconds from the start of the current preview passage, including the audio it removes. **Use This Profile** saves the reviewed passage for preview and export. Canceling review keeps the current profile.

**Manual EQ** appears below **Stem Balance** when **Auto EQ** is off. Each of the three bands has an adjustable center frequency, gain, and Q. All bands start at 0 dB. Double-click a gain slider to reset that band. Enabling Auto EQ bypasses the manual bands and retains their settings for the next time Auto EQ is off.

Previews are passage-scale estimates. The app retains temporary audio and measurements for reuse across edits during the session. A Restore toggle can change the processing rate, and activating or bypassing Stem Balance can change the surrounding audio the models see. Both can require a fresh passage decode. Listen to the real output after a whole-show run, especially when a repair depends on context. The worker's peak RSS includes memory resident in that process and excludes child processes and total system memory. [Recipe and stage definitions](../macOS/Sources/AudioRepairCore/Recording.swift)

## Run tests

Run the Swift core suite and build the Xcode test bundles from the checkout root. Set `DEVELOPER_DIR` if your command line tools point to another installation.

```sh
swift test --package-path macOS
xcodebuild -project AudioRepair.xcodeproj -scheme AudioRepair \
  -destination 'platform=macOS,arch=arm64' build-for-testing
```

For headless worker tests, install the fixture dependencies and build the Release executable. FFmpeg and FFprobe must be on the test shell's path. The suite generates its own temporary recordings.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements/worker-tests.txt
swift build --package-path macOS -c release
AUDIO_REPAIR_NATIVE_WORKER="$(swift build --package-path macOS -c release --show-bin-path)/audio-repair-worker" \
  .venv/bin/python -m unittest discover -s tests -v
```

Set `AUDIO_REPAIR_APOLLO_MODELS` and `AUDIO_REPAIR_DEMUCS` to enable the corresponding real-model tests on an Apple Silicon Mac with GPU access. The default run covers local media, DSP, publication and recovery, and visualization without model downloads. GitHub Actions runs the headless checks and compiles the Xcode test bundles. [macOS workflow](../.github/workflows/macos-tests.yml)

In Xcode, **Command-U** runs the core and macOS UI tests. UI tests launch the app with disposable recordings, preferences, and queue storage, and macOS may request authentication. Use the Test navigator to select only the desired suite. Validate live listening, A/B switching, zoom at the display's backing scale, and device continuity in the app. [UI workflows](../macOS/Tests/AudioRepairUITests/ShowWorkflowTests.swift)

## Xcode warning about worker stripping

Xcode may report `not stripping binary because it is signed` while copying the signed Swift worker into the app bundle. Keep **Code Sign On Copy** enabled. A local Release archive passed strict app and worker signature verification and retained its matching worker dSYM. For distribution, verify signing and notarization with a Developer ID identity and test on a clean account. [Apple signing guidance](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html)

Store recordings and local outputs under the ignored `media/` directory. Generated models, build outputs, benchmarks, coverage data, and Xcode test results are local artifacts.
