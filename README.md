# Audio Repair

Audio Repair is a native macOS app for improving stereo recordings of live shows. Import audio or video, audition repairs on a short passage, and process whole shows in a queue. Compare Original and Preview during playback, or compare Original and Finished after export. Preview passages have scrubbable waveform and spectrogram views.

## Get started

1. Use an Apple Silicon Mac and open [AudioRepair.xcodeproj](AudioRepair.xcodeproj) in Xcode. Development builds are verified with Xcode 27.2 and target macOS 14 or later.
2. Install FFmpeg and FFprobe, for example with `brew install ffmpeg`.
3. Select the **AudioRepair** scheme and **My Mac**, then press **Command-R**. Turn off **Restore** and select **Balance** for a first preview without model assets.

The app uses an embedded Swift worker, Apple frameworks, and the local FFmpeg tools. Apollo Restore runs through Core ML. Stem Balance runs through a local Swift/MLX Demucs helper. Both models use assets prepared once and run locally. The build guide covers installation, model setup, and tests. [Build and test Audio Repair](docs/MACOS_APP_TESTING.md)

## Project layout

| Path | Purpose |
| --- | --- |
| [macOS/App](macOS/App/) | SwiftUI queue, repair controls, and audio playback |
| [macOS/Sources](macOS/Sources/) | Swift worker, processing engine, and request protocol |
| [macOS/Tests](macOS/Tests/) | Swift core tests and macOS UI workflows |
| [tests](tests/) | FFmpeg integration tests against the Swift worker |
| [script](script/) | Local build and one-time model provisioning |
| [docs](docs/) | Setup, workflow, testing, and engine behavior |

## Credits and license

Restore uses Apollo by Kai Li and Yi Luo. This checkout retains the Apollo model definition for converting the official checkpoint to Core ML. [Apollo source](https://github.com/JusperLee/Apollo) · [Paper](https://arxiv.org/abs/2409.08514)

Stem Balance uses HTDemucs through the separately built Swift/MLX helper and its published weights. [Demucs](https://github.com/facebookresearch/demucs) · [Swift/MLX implementation](https://github.com/ssmall256/demucs-mlx-swift)

See the repository license and the licenses distributed with the model assets and tools. [LICENSE](LICENSE)
